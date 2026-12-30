import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Cooperative cancellation token for in-flight HTTP requests and background loops.
class CancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
  void throwIfCancelled() {
    if (_cancelled) throw const CancelledException();
  }
}

class CancelledException implements Exception {
  const CancelledException();
  @override
  String toString() => 'Request cancelled';
}

/// Rate-limit snapshot parsed from Reddit's x-ratelimit-* / retry-after headers.
class RateLimitState {
  final double remaining;
  final DateTime resetAt;
  const RateLimitState({required this.remaining, required this.resetAt});
}

/// Central HTTP client with timeouts, User-Agent management, Reddit rate-limit
/// header tracking, and bounded exponential backoff with jitter.
class HobeeHttp {
  static final HobeeHttp i = HobeeHttp._();
  HobeeHttp._();

  static const defaultBrowserUa =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Mobile Safari/537.36';
  static const defaultOAuthUa = 'android:com.alok.hobee:v1.7.3 (by /u/hobee_app)';

  @visibleForTesting
  http.Client Function() clientFactory = http.Client.new;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  @visibleForTesting
  Future<void> Function(Duration) sleep = Future.delayed;

  final Map<String, RateLimitState> _limits = {};
  final Random _rng = Random();

  RateLimitState? rateLimitFor(String host) => _limits[host];

  void clearRateLimits() => _limits.clear();

  void _recordRateLimit(String host, Map<String, String> headers) {
    final remStr = headers['x-ratelimit-remaining'];
    final resetStr = headers['x-ratelimit-reset'];
    final retryStr = headers['retry-after'];
    final rem = remStr != null ? double.tryParse(remStr) : null;
    final resetSec = resetStr != null
        ? double.tryParse(resetStr)
        : (retryStr != null ? double.tryParse(retryStr) : null);
    if (rem != null && resetSec != null && resetSec > 0) {
      _limits[host] = RateLimitState(
        remaining: rem,
        resetAt: now().add(Duration(milliseconds: (resetSec * 1000).round().clamp(500, 60000))),
      );
    } else if (retryStr != null && resetSec != null && resetSec > 0) {
      _limits[host] = RateLimitState(
        remaining: 0,
        resetAt: now().add(Duration(milliseconds: (resetSec * 1000).round().clamp(500, 60000))),
      );
    }
  }

  /// Computes bounded exponential backoff with jitter: base * 2^attempt +/- 25%, capped at maxDelay.
  Duration backoffDelay(int attempt, {Duration base = const Duration(milliseconds: 500), Duration maxDelay = const Duration(seconds: 15)}) {
    final expMs = base.inMilliseconds * (1 << attempt.clamp(0, 6));
    final capped = min(expMs, maxDelay.inMilliseconds);
    final jitterFactor = 0.75 + _rng.nextDouble() * 0.5;
    return Duration(milliseconds: (capped * jitterFactor).round());
  }

  Future<http.Response> get(
    Uri uri, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 15),
    int maxRetries = 1,
    CancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    final host = uri.host;
    final lim = _limits[host];
    if (lim != null && lim.remaining <= 1 && now().isBefore(lim.resetAt)) {
      final wait = lim.resetAt.difference(now());
      if (wait <= const Duration(seconds: 5)) {
        await sleep(wait);
      }
    }

    Object? lastErr;
    final attempts = (maxRetries + 1).clamp(1, 4);
    for (var attempt = 0; attempt < attempts; attempt++) {
      cancel?.throwIfCancelled();
      final client = clientFactory();
      try {
        final r = await client.get(uri, headers: headers).timeout(timeout);
        _recordRateLimit(host, r.headers);
        if ((r.statusCode == 429 || (r.statusCode >= 500 && r.statusCode < 600)) && attempt + 1 < attempts) {
          final retryAfter = double.tryParse(r.headers['retry-after'] ?? '');
          final delay = retryAfter != null && retryAfter > 0 && retryAfter <= 10
              ? Duration(milliseconds: (retryAfter * 1000).round())
              : backoffDelay(attempt);
          await sleep(delay);
          continue;
        }
        return r;
      } catch (e) {
        if (e is CancelledException) rethrow;
        lastErr = e;
        if (attempt + 1 < attempts) {
          await sleep(backoffDelay(attempt));
        }
      } finally {
        client.close();
      }
    }
    throw lastErr ?? Exception('Request failed for $uri');
  }
}
