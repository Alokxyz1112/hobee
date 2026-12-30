import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'http_client.dart';

/// Snapshot of currently active and completed background jobs for observability.
class SchedulerStats {
  final int activeJobs;
  final int completedJobs;
  final int failedJobs;
  final Set<String> runningKeys;
  const SchedulerStats({
    this.activeJobs = 0,
    this.completedJobs = 0,
    this.failedJobs = 0,
    this.runningKeys = const {},
  });
}

/// Single coordinated background worker/scheduler for route health rechecks,
/// local archive ingest batching, lazy media recovery, and feed prefetch.
///
/// Guarantees:
/// - Deduplicates concurrent jobs by key (never spawns duplicate concurrent loops).
/// - Bounded retries with exponential backoff + jitter (never spins forever).
/// - Clean cancellation on screen/app dispose.
class BackendScheduler {
  static final BackendScheduler i = BackendScheduler._();
  BackendScheduler._();

  final ValueNotifier<SchedulerStats> stats = ValueNotifier<SchedulerStats>(const SchedulerStats());

  final Map<String, CancelToken> _active = {};
  final Map<String, Timer> _timers = {};
  final Random _rng = Random();
  int _completed = 0;
  int _failed = 0;

  @visibleForTesting
  Future<void> Function(Duration) sleep = Future.delayed;

  bool isRunning(String key) => _active.containsKey(key);

  void _emit() {
    stats.value = SchedulerStats(
      activeJobs: _active.length,
      completedJobs: _completed,
      failedJobs: _failed,
      runningKeys: Set<String>.unmodifiable(_active.keys),
    );
  }

  /// Runs [task] under [key] with bounded retries and exponential backoff + jitter.
  /// If a job with [key] is already running, returns false without starting a duplicate.
  Future<bool> runOnce(
    String key,
    Future<void> Function(CancelToken token) task, {
    int maxRetries = 2,
    Duration baseDelay = const Duration(milliseconds: 400),
    Duration maxDelay = const Duration(seconds: 15),
  }) async {
    if (_active.containsKey(key)) return false;
    final token = CancelToken();
    _active[key] = token;
    _emit();

    final attempts = (maxRetries + 1).clamp(1, 5);
    try {
      for (var attempt = 0; attempt < attempts; attempt++) {
        if (token.isCancelled) return false;
        try {
          await task(token);
          _completed++;
          return true;
        } catch (e) {
          if (e is CancelledException || token.isCancelled) return false;
          if (attempt + 1 >= attempts) {
            _failed++;
            return false;
          }
          final expMs = baseDelay.inMilliseconds * (1 << attempt.clamp(0, 6));
          final capped = min(expMs, maxDelay.inMilliseconds);
          final jitter = 0.75 + _rng.nextDouble() * 0.5;
          await sleep(Duration(milliseconds: (capped * jitter).round()));
        }
      }
      return false;
    } finally {
      _active.remove(key);
      _emit();
    }
  }

  /// Schedules a debounced/batched task under [key]. Calling again before [delay]
  /// resets the timer so bursts (e.g. archive ingest) coalesce into one write.
  void scheduleDebounced(
    String key,
    Duration delay,
    Future<void> Function(CancelToken token) task, {
    int maxRetries = 1,
  }) {
    _timers[key]?.cancel();
    _timers[key] = Timer(delay, () {
      _timers.remove(key);
      unawaited(runOnce(key, task, maxRetries: maxRetries));
    });
  }

  /// Cancels a single scheduled or active job by key.
  void cancel(String key) {
    _timers.remove(key)?.cancel();
    _active.remove(key)?.cancel();
    _emit();
  }

  /// Cancels all active jobs and pending timers (e.g. on app close or reset).
  void cancelAll() {
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    for (final tok in _active.values) {
      tok.cancel();
    }
    _active.clear();
    _emit();
  }
}
