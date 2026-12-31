import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'archive.dart';
import 'auth.dart';
import 'backend/adaptive_loop.dart';
import 'backend/http_client.dart';
import 'backend/media_recovery.dart';
import 'backend/reddit_routes.dart';
import 'backend/route_selector.dart';
import 'backend/user_oauth.dart';
import 'db.dart';
import 'filters.dart';
import 'guest_reddit.dart';
import 'sub_search.dart';
import 'web_session.dart';

class Api {
  /// Adaptive, live-first RouteSelector with per-route health & cooldowns.
  static RouteSelector selector = buildDefaultRouteSelector();

  /// Tracks when each source was last refreshed from live Reddit during this run.
  static final Map<String, DateTime> lastFetched = {};

  /// Observable state so the UI can show a subtle fallback indicator only when all live routes failed.
  static final ValueNotifier<bool> lastRouteWasArchive = ValueNotifier<bool>(false);
  static final ValueNotifier<String> lastRouteId = ValueNotifier<String>('');

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// True if [source] has not been refreshed in this session or is older than [maxAge].
  static bool isCacheStale(String source, {Duration maxAge = const Duration(minutes: 5)}) {
    final t = lastFetched[source];
    if (t == null) return true;
    return now().difference(t) >= maxAge;
  }

  static void markFetched(String source) {
    lastFetched[source] = now();
  }

  static void clearFreshness([String? source]) {
    if (source == null) {
      lastFetched.clear();
    } else {
      lastFetched.remove(source);
    }
  }

  /// Direct JSON lookup (used by search, user/subreddit metadata, etc.):
  /// 1) Signed-in OAuth (oauth.reddit.com)
  /// 2) Signed-in normal www.reddit.com JSON
  /// 3) Legacy API-key OAuth (Auth)
  /// 4) Guest mobile OAuth (oauth.reddit.com)
  /// Always falls through on 403 to the next working route instead of failing on one host.
  static Future<Map<String, dynamic>> get(String path, [Map<String, String>? q]) async {
    final includeOver18 = !hideAdult.value;
    Object? lastErr;

    if (UserAppOAuth.i.isConfigured) {
      try {
        return await UserAppOAuth.i.getJson(path, query: q, includeOver18: includeOver18);
      } catch (e) {
        lastErr = e;
      }
    }

    if (RedditWebSession.i.signedIn) {
      try {
        return await RedditWebSession.i.getOAuthJson(path, query: q, includeOver18: includeOver18);
      } catch (e) {
        lastErr = e;
      }
      try {
        return await RedditWebSession.i.getWwwJson(path, query: q, includeOver18: includeOver18);
      } catch (e) {
        lastErr = e;
      }
    }

    final a = Auth.i;
    if (a.loggedIn) {
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final t = await a.token(force: attempt == 1);
          final r = await http.get(
            Uri.https('oauth.reddit.com', path, {'raw_json': '1', if (includeOver18) 'include_over_18': 'on', ...?q}),
            headers: {'Authorization': 'bearer $t', 'User-Agent': a.userAgent},
          ).timeout(const Duration(seconds: 25));
          if (r.statusCode == 401 && attempt == 0) continue;
          if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode} for $path');
          final j = jsonDecode(r.body);
          if (j is! Map<String, dynamic>) throw Exception('Unexpected response for $path');
          return j;
        } catch (e) {
          lastErr = e;
        }
      }
    }

    // Guest mobile OAuth (works without login or API key; map personal home paths to /r/popular).
    try {
      var guestPath = path;
      if (const {'/best', '/hot', '/new', '/top', '/rising'}.contains(guestPath)) {
        final s = guestPath.substring(1);
        guestPath = '/r/popular/${s == 'best' ? 'hot' : s}';
      }
      final gp = guestPath.endsWith('.json') || guestPath.startsWith('/api/') ? guestPath : '$guestPath.json';
      return await GuestReddit.getJson(gp, query: q, includeOver18: includeOver18);
    } catch (e) {
      lastErr = e;
    }

    throw lastErr;
  }

  /// source examples: "home", "home|hot", "submitted", "saved", "upvoted", "r/pics"
  static String pathFor(String source) {
    final parts = source.split('|');
    final defaultSort = source.startsWith('home') ? 'best' : 'new';
    final sort = (parts.length > 1 ? parts[1] : defaultSort).split(':')[0];
    if (source.startsWith('home')) {
      if (RedditWebSession.i.signedIn || Auth.i.loggedIn) return '/$sort';
      return '/r/popular/${sort == 'best' ? 'hot' : sort}';
    }
    if (source.startsWith('r/')) return '/${parts[0]}/${sort == 'best' ? 'hot' : sort}';
    if (source.startsWith('u/')) return '/user/${parts[0].substring(2)}/submitted';
    final me = RedditWebSession.i.username ?? Auth.i.username ?? '';
    return '/user/$me/$source';
  }

  static String? _timeFor(String source) {
    final parts = source.split('|');
    if (parts.length < 2) return null;
    final st = parts[1].split(':');
    return st.length > 1 ? st[1] : null;
  }

  /// Fetch next page for source through the adaptive live-first RouteSelector,
  /// deduplicate by post id, filter/recover deleted posts, cache in SQLite,
  /// and return number of posts loaded (-1 if end of feed).
  static Future<int> fetchMore(String source, {bool fromStart = false, CancelToken? cancel}) async {
    if (isSubSearch(source)) return SubSearch.fetchMore(source, fromStart: fromStart);
    if (isDeep(source)) return Archive.fetchMore(source, fromStart: fromStart);
    final (after, done) = await Db.cursor(source);
    if (done && !fromStart) return -1;

    final req = FeedRequest(
      source: source,
      path: pathFor(source),
      query: {
        if (source == 'saved') 'type': 'links',
        if (source.startsWith('u/') && source.contains('|')) 'sort': source.split('|')[1].split(':')[0],
        if (_timeFor(source) != null) 't': _timeFor(source)!,
      },
      after: fromStart ? null : after,
      limit: AdaptiveLoop.i.tuned.pageSize,
      includeOver18: !hideAdult.value,
      cancel: cancel,
    );

    final page = await selector.fetchPage(req);
    lastRouteWasArchive.value = page.isFallbackArchive;
    lastRouteId.value = page.routeId;

    final clean = dedupePostsById(page.posts);
    if (fromStart && clean.isNotEmpty) {
      // Replace stale cached/archive rows so old posts don't linger when live works.
      await Db.clearSource(source);
    }
    if (clean.isNotEmpty) {
      await Db.savePosts(source, clean);
    }
    if (fromStart || !done) {
      await Db.setCursor(source, page.after);
    }
    markFetched(source);
    return clean.length;
  }
}
