import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Per-route EWMA telemetry persisted locally on device (never uploaded).
class RouteTelemetry {
  final String routeId;
  int attempts;
  int successes;
  double ewmaSuccess; // 0.0..1.0
  double ewmaLatencyMs; // smoothed latency in ms
  double ewmaMediaPerPage; // average media items yielded per page
  String? lastError;
  DateTime? lastUpdated;

  RouteTelemetry({
    required this.routeId,
    this.attempts = 0,
    this.successes = 0,
    this.ewmaSuccess = 0.85,
    this.ewmaLatencyMs = 900.0,
    this.ewmaMediaPerPage = 25.0,
    this.lastError,
    this.lastUpdated,
  });

  /// Bandit-style composite score (higher = tried earlier).
  /// Rewards high success rate, low latency, and rich media yield, with a tiny
  /// exploration bonus for routes with very few samples.
  double score([DateTime? at]) {
    final latencyScore = (1500.0 / (ewmaLatencyMs.clamp(150.0, 15000.0) + 500.0)).clamp(0.0, 1.0);
    final yieldScore = (ewmaMediaPerPage / 50.0).clamp(0.0, 1.0);
    // Minimum exploration floor + time-decay recovery so primary routes (OAuth, WebView)
    // can never be permanently buried after a temporary burst of failures.
    final isPrimary = routeId == 'signed_in_oauth' || routeId == 'webview_reddit' || routeId == 'guest_oauth';
    final effectiveSuccess = isPrimary ? ewmaSuccess.clamp(0.25, 1.0) : ewmaSuccess.clamp(0.10, 1.0);
    final exploreBonus = attempts < 3 ? 0.08 : 0.0;
    var decayBonus = 0.0;
    if (at != null && lastUpdated != null && lastError != null) {
      final mins = at.difference(lastUpdated!).inMinutes;
      if (mins >= 3) decayBonus = (mins * 0.04).clamp(0.0, 0.35);
    }
    return (effectiveSuccess * 0.65) + (latencyScore * 0.25) + (yieldScore * 0.10) + exploreBonus + decayBonus;
  }

  Map<String, dynamic> toJson() => {
        'id': routeId,
        'a': attempts,
        's': successes,
        'es': ewmaSuccess,
        'el': ewmaLatencyMs,
        'em': ewmaMediaPerPage,
        'err': lastError,
        'u': lastUpdated?.millisecondsSinceEpoch,
      };

  static RouteTelemetry fromJson(Map<String, dynamic> j) => RouteTelemetry(
        routeId: (j['id'] ?? '').toString(),
        attempts: (j['a'] as num?)?.toInt() ?? 0,
        successes: (j['s'] as num?)?.toInt() ?? 0,
        ewmaSuccess: (j['es'] as num?)?.toDouble() ?? 0.85,
        ewmaLatencyMs: (j['el'] as num?)?.toDouble() ?? 900.0,
        ewmaMediaPerPage: (j['em'] as num?)?.toDouble() ?? 25.0,
        lastError: j['err'] as String?,
        lastUpdated: j['u'] is num ? DateTime.fromMillisecondsSinceEpoch((j['u'] as num).toInt()) : null,
      );
}

/// Bounded auto-tuned parameters derived from measured latency & media yield.
class TunedParams {
  final int pageSize; // 50..100
  final double prefetchDistancePx; // 900..2200
  final Duration requestTimeout; // 10s..30s
  final bool preferHighQualityMedia;

  const TunedParams({
    this.pageSize = 100,
    this.prefetchDistancePx = 1400,
    this.requestTimeout = const Duration(seconds: 15),
    this.preferHighQualityMedia = true,
  });
}

/// Self-improving on-device adaptive feedback loop:
/// - Records EWMA latency, success rate, media yield and error types per route.
/// - Re-ranks routes continuously so the fastest working source is tried first.
/// - Auto-tunes page size, prefetch distance, timeout and media quality hint.
/// - Learns which recovery source works best per media host.
class AdaptiveLoop extends ChangeNotifier {
  static final AdaptiveLoop i = AdaptiveLoop._();
  AdaptiveLoop._();

  static const _kTelemetry = 'adaptive_telemetry_v1';
  static const _kRecoveryHost = 'adaptive_recovery_host_v1';
  static const _alpha = 0.30; // EWMA smoothing factor

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  final Map<String, RouteTelemetry> _routes = {};
  // mediaHost (e.g. 'i.redd.it', 'imgur.com') -> { recoverySourceId -> ewmaSuccess }
  final Map<String, Map<String, double>> _recoveryScores = {};
  TunedParams _tuned = const TunedParams();

  TunedParams get tuned => _tuned;
  List<RouteTelemetry> get allTelemetry =>
      (_routes.values.toList()..sort((a, b) => b.score().compareTo(a.score())));

  RouteTelemetry telemetryFor(String routeId) =>
      _routes.putIfAbsent(routeId, () => RouteTelemetry(routeId: routeId));

  Future<void> load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final raw = sp.getString(_kTelemetry);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _routes.clear();
          for (final item in decoded) {
            if (item is Map) {
              final t = RouteTelemetry.fromJson(Map<String, dynamic>.from(item));
              if (t.routeId.isNotEmpty) _routes[t.routeId] = t;
            }
          }
        }
      }
      final recRaw = sp.getString(_kRecoveryHost);
      if (recRaw != null && recRaw.isNotEmpty) {
        final decoded = jsonDecode(recRaw);
        if (decoded is Map) {
          _recoveryScores.clear();
          decoded.forEach((host, val) {
            if (val is Map) {
              _recoveryScores[host.toString()] = {
                for (final e in val.entries) e.key.toString(): (e.value as num).toDouble(),
              };
            }
          });
        }
      }
      _recomputeTuned();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _persist() async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_kTelemetry, jsonEncode([for (final t in _routes.values) t.toJson()]));
      await sp.setString(_kRecoveryHost, jsonEncode(_recoveryScores));
    } catch (_) {}
  }

  /// Record a route attempt outcome and update EWMA metrics + auto-tuned parameters.
  void recordRoute({
    required String routeId,
    required bool ok,
    required int latencyMs,
    int mediaCount = 0,
    String? error,
  }) {
    final t = telemetryFor(routeId);
    t.attempts++;
    if (ok) t.successes++;
    final sVal = ok ? 1.0 : 0.0;
    t.ewmaSuccess = t.attempts == 1 ? sVal : ((1 - _alpha) * t.ewmaSuccess + _alpha * sVal);
    final clampedLat = latencyMs.clamp(50, 30000).toDouble();
    t.ewmaLatencyMs = t.attempts == 1 ? clampedLat : ((1 - _alpha) * t.ewmaLatencyMs + _alpha * clampedLat);
    if (ok) {
      t.ewmaMediaPerPage = t.successes == 1
          ? mediaCount.toDouble()
          : ((1 - _alpha) * t.ewmaMediaPerPage + _alpha * mediaCount.toDouble());
      t.lastError = null;
    } else if (error != null && error.isNotEmpty) {
      t.lastError = error;
    }
    t.lastUpdated = now();
    _recomputeTuned();
    notifyListeners();
    _persist();
  }

  /// Rank [routeIds] by learned EWMA score (ties keep original priority order).
  List<String> rankRoutes(List<String> routeIds) {
    final indexed = [for (var i = 0; i < routeIds.length; i++) (routeIds[i], i)];
    indexed.sort((a, b) {
      final ta = _routes[a.$1];
      final tb = _routes[b.$1];
      // Routes with no samples keep their default priority order relative to each other.
      if (ta == null && tb == null) return a.$2.compareTo(b.$2);
      final tNow = now();
      final sa = ta?.score(tNow) ?? 0.85;
      final sb = tb?.score(tNow) ?? 0.85;
      final cmp = sb.compareTo(sa);
      return cmp != 0 ? cmp : a.$2.compareTo(b.$2);
    });
    return [for (final e in indexed) e.$1];
  }

  /// Record whether [recoverySource] succeeded for [mediaHost].
  void recordRecovery(String mediaHost, String recoverySource, bool ok) {
    final host = mediaHost.toLowerCase().trim();
    if (host.isEmpty) return;
    final map = _recoveryScores.putIfAbsent(host, () => {});
    final prev = map[recoverySource] ?? 0.5;
    map[recoverySource] = (1 - _alpha) * prev + _alpha * (ok ? 1.0 : 0.0);
    notifyListeners();
    _persist();
  }

  /// Re-orders [sources] for [mediaHost] so previously successful recovery sources run first.
  List<String> rankRecoverySources(String mediaHost, List<String> sources) {
    final map = _recoveryScores[mediaHost.toLowerCase().trim()];
    if (map == null || map.isEmpty) return List<String>.from(sources);
    final indexed = [for (var i = 0; i < sources.length; i++) (sources[i], i)];
    indexed.sort((a, b) {
      final sa = map[a.$1] ?? 0.5;
      final sb = map[b.$1] ?? 0.5;
      final cmp = sb.compareTo(sa);
      return cmp != 0 ? cmp : a.$2.compareTo(b.$2);
    });
    return [for (final e in indexed) e.$1];
  }

  void _recomputeTuned() {
    if (_routes.isEmpty) {
      _tuned = const TunedParams();
      return;
    }
    final healthy = _routes.values.where((t) => t.successes > 0).toList();
    if (healthy.isEmpty) {
      _tuned = const TunedParams();
      return;
    }
    final avgLat = healthy.map((t) => t.ewmaLatencyMs).reduce((a, b) => a + b) / healthy.length;
    final avgYield = healthy.map((t) => t.ewmaMediaPerPage).reduce((a, b) => a + b) / healthy.length;

    // Fast network -> larger prefetch & high quality; slow network -> slightly longer timeout & smaller prefetch.
    final pageSize = avgYield < 15 ? 100 : (avgLat > 4000 ? 50 : 100);
    final prefetchPx = avgLat < 1200 ? 1800.0 : (avgLat < 3000 ? 1400.0 : 1000.0);
    final timeoutSec = (avgLat / 1000.0 * 3.5).round().clamp(12, 30);
    final hq = avgLat < 3500;
    _tuned = TunedParams(
      pageSize: pageSize,
      prefetchDistancePx: prefetchPx,
      requestTimeout: Duration(seconds: timeoutSec),
      preferHighQualityMedia: hq,
    );
  }

  /// Clear failure penalties on "Try live again" or pull-to-refresh so OAuth and WebView
  /// immediately get a fresh shot without losing measured speed baselines.
  void clearPenalties() {
    for (final t in _routes.values) {
      if (t.ewmaSuccess < 0.75) t.ewmaSuccess = 0.75;
      t.lastError = null;
    }
    notifyListeners();
    _persist();
  }

  /// Plain-text diagnostics report for "Copy diagnostics" in Settings.
  String formatDiagnosticsReport() {
    final buf = StringBuffer();
    buf.writeln('Hobee Backend Diagnostics (${now().toIso8601String()})');
    buf.writeln('Auto-tuned: page=${_tuned.pageSize}, prefetch=${_tuned.prefetchDistancePx.round()}px, timeout=${_tuned.requestTimeout.inSeconds}s');
    final list = allTelemetry;
    if (list.isEmpty) {
      buf.writeln('No route attempts recorded yet.');
    } else {
      for (final t in list) {
        buf.writeln(
          '- ${t.routeId}: score=${t.score(now()).toStringAsFixed(2)}, '
          'ok=${(t.ewmaSuccess * 100).round()}% (${t.successes}/${t.attempts}), '
          'latency=${t.ewmaLatencyMs.round()}ms, media/pg=${t.ewmaMediaPerPage.toStringAsFixed(1)}'
          '${t.lastError != null ? ', lastError=${t.lastError}' : ''}',
        );
      }
    }
    return buf.toString().trim();
  }

  Future<void> reset() async {
    _routes.clear();
    _recoveryScores.clear();
    _tuned = const TunedParams();
    notifyListeners();
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.remove(_kTelemetry);
      await sp.remove(_kRecoveryHost);
    } catch (_) {}
  }
}
