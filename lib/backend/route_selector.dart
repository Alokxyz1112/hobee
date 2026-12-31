import 'package:flutter/foundation.dart';
import '../models.dart';
import 'adaptive_loop.dart';
import 'http_client.dart';
import 'local_archive.dart';
import 'media_recovery.dart';

class FeedRequest {
  final String source;
  final String path;
  final Map<String, String> query;
  final String? after;
  final int limit;
  final bool includeOver18;
  final CancelToken? cancel;

  const FeedRequest({
    required this.source,
    required this.path,
    this.query = const {},
    this.after,
    this.limit = 100,
    this.includeOver18 = true,
    this.cancel,
  });
}

class RedditPageResult {
  final List<Post> posts;
  final String? after;
  final String routeId;
  final bool isFallbackArchive;

  const RedditPageResult({
    required this.posts,
    required this.after,
    required this.routeId,
    this.isFallbackArchive = false,
  });
}

/// Pluggable Reddit data source route (OAuth signed-in, www.reddit.com web session,
/// guest OAuth, Redlib, RSS, or archive fallback).
abstract class RedditRoute {
  String get id;
  String get label;
  bool get isArchive => false;
  bool canHandle(FeedRequest req);
  Future<RedditPageResult> fetchPage(FeedRequest req);
}

class RouteHealth {
  int consecutiveFailures = 0;
  DateTime? downUntil;
  String? lastError;

  bool isCoolingDown(DateTime now) => downUntil != null && now.isBefore(downUntil!);
}

/// Adaptive route selector with per-route health tracking and per-route cooldowns
/// (never global lockouts). Always tries live routes first (ranked by AdaptiveLoop)
/// and falls back to archive routes only if every live route fails.
class RouteSelector {
  final List<RedditRoute> routes;
  final Map<String, RouteHealth> _health = {};

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  RouteSelector(this.routes);

  RouteHealth healthOf(String routeId) => _health.putIfAbsent(routeId, RouteHealth.new);

  void resetCooldowns() {
    for (final h in _health.values) {
      h.consecutiveFailures = 0;
      h.downUntil = null;
      h.lastError = null;
    }
  }

  void _markFailed(String routeId, Object err) {
    final h = healthOf(routeId);
    h.consecutiveFailures++;
    final msg = err.toString();
    h.lastError = msg;
    // Per-route bounded cooldown: 403 -> 2 min, 429/5xx/other -> 30s..5m capped.
    final is403 = msg.contains('403') || msg.toLowerCase().contains('blocked');
    final secs = is403 ? 120 : (30 * h.consecutiveFailures).clamp(30, 300);
    h.downUntil = now().add(Duration(seconds: secs));
  }

  void _markOk(String routeId) {
    final h = healthOf(routeId);
    h.consecutiveFailures = 0;
    h.downUntil = null;
    h.lastError = null;
  }

  /// Selects eligible routes in live-first adaptive order and falls through on any
  /// failure (including HTTP 403) until a route succeeds.
  Future<RedditPageResult> fetchPage(
    FeedRequest req, {
    bool recoverDeleted = true,
    bool ingestLocalArchive = true,
  }) async {
    final eligible = [for (final r in routes) if (r.canHandle(req)) r];
    final live = [for (final r in eligible) if (!r.isArchive) r];
    final archives = [for (final r in eligible) if (r.isArchive) r];

    List<RedditRoute> orderGroup(List<RedditRoute> group) {
      final rankedIds = AdaptiveLoop.i.rankRoutes([for (final r in group) r.id]);
      final byId = {for (final r in group) r.id: r};
      final t = now();
      final ready = <RedditRoute>[];
      final cooling = <RedditRoute>[];
      for (final id in rankedIds) {
        final r = byId[id]!;
        if (healthOf(id).isCoolingDown(t)) {
          cooling.add(r);
        } else {
          ready.add(r);
        }
      }
      // Try healthy routes first; if all in group are cooling down, still allow a
      // last-chance retry instead of failing without trying.
      return [...ready, ...cooling];
    }

    final ordered = [...orderGroup(live), ...orderGroup(archives)];
    if (ordered.isEmpty) {
      throw Exception('No route available for ${req.source}');
    }

    final errors = <String>[];
    for (final route in ordered) {
      req.cancel?.throwIfCancelled();
      final sw = Stopwatch()..start();
      try {
        final rawPage = await route.fetchPage(req);
        sw.stop();
        _markOk(route.id);

        // Save genuine live posts into Hobee's on-device local archive asynchronously.
        if (ingestLocalArchive && !route.isArchive && rawPage.posts.isNotEmpty) {
          LocalArchive.i.enqueuePosts(rawPage.posts);
        }

        // Filter out unrecoverable deleted/removed shells; lazily recover if enabled.
        final cleanPosts = await MediaRecovery.i.filterAndRecover(
          rawPage.posts,
          recoverDeleted: recoverDeleted,
          cancel: req.cancel,
        );

        final mediaCount = cleanPosts.fold<int>(0, (sum, p) => sum + p.media.length);
        AdaptiveLoop.i.recordRoute(
          routeId: route.id,
          ok: true,
          latencyMs: sw.elapsedMilliseconds,
          mediaCount: mediaCount,
        );

        return RedditPageResult(
          posts: cleanPosts,
          after: rawPage.after,
          routeId: route.id,
          isFallbackArchive: route.isArchive || rawPage.isFallbackArchive,
        );
      } catch (e) {
        sw.stop();
        if (e is CancelledException) rethrow;
        _markFailed(route.id, e);
        AdaptiveLoop.i.recordRoute(
          routeId: route.id,
          ok: false,
          latencyMs: sw.elapsedMilliseconds,
          error: e.toString(),
        );
        errors.add('${route.label}: $e');
      }
    }

    throw Exception(errors.isNotEmpty ? errors.join('\n') : 'All routes failed for ${req.source}');
  }
}
