import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../models.dart';

/// Exception thrown by [ArcticShiftClient] with HTTP status and rate-limit metadata.
class ArcticShiftException implements Exception {
  final int statusCode;
  final String message;
  final Duration? retryAfter;
  final bool isOutage;

  const ArcticShiftException(
    this.statusCode,
    this.message, {
    this.retryAfter,
    this.isOutage = false,
  });

  @override
  String toString() => 'Arctic Shift HTTP $statusCode: $message';
}

/// Snapshot of the latest Arctic Shift rate-limit headers.
class ArcticShiftRateLimit {
  final int? remaining;
  final DateTime? resetAt;
  final int? resetSeconds;

  const ArcticShiftRateLimit({this.remaining, this.resetAt, this.resetSeconds});

  bool isLimited(DateTime now) =>
      remaining != null && remaining! <= 0 && resetAt != null && now.isBefore(resetAt!);
}

/// Health status for auto-detect recovery.
enum ArcticShiftStatus { unknown, up, down }

/// Full Arctic Shift API client (https://github.com/ArthurHeitmann/arctic_shift/tree/master/api)
/// with rate-limit header handling, configurable host, media field normalization,
/// and exponential-backoff background health recovery.
class ArcticShiftClient {
  static final ArcticShiftClient i = ArcticShiftClient._();
  ArcticShiftClient._();

  static const String defaultHost = 'https://arctic-shift.photon-reddit.com';
  static const String _kHostPref = 'arctic_shift_host';
  static const String _ua = 'android:com.alok.hobee:v1.7.5 (gallery app)';

  /// Configurable base URL (persisted in SharedPreferences).
  static final ValueNotifier<String> host = ValueNotifier<String>(defaultHost);

  /// Live health status updated automatically by requests and background probes.
  static final ValueNotifier<ArcticShiftStatus> status = ValueNotifier<ArcticShiftStatus>(ArcticShiftStatus.unknown);

  /// Human-readable reason for the last outage or recovery check.
  static final ValueNotifier<String> lastStatusDetail = ValueNotifier<String>('Not checked yet');

  /// Called when Arctic Shift recovers from down -> up so RouteSelector & AdaptiveLoop can promote it.
  void Function()? onRecovered;

  @visibleForTesting
  http.Client Function() clientFactory = http.Client.new;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// Disabled in unit tests if needed so no pending Timer lingers after test teardown.
  @visibleForTesting
  bool scheduleBackgroundProbes = true;

  ArcticShiftRateLimit _rateLimit = const ArcticShiftRateLimit();
  DateTime? _rateLimitedUntil;
  DateTime? _nextProbeAt;
  int _consecutiveFailures = 0;
  Timer? _probeTimer;
  Future<bool>? _inFlightProbe;

  ArcticShiftRateLimit get rateLimit => _rateLimit;
  bool get isUp => status.value == ArcticShiftStatus.up;
  bool get isDown => status.value == ArcticShiftStatus.down;
  int get consecutiveFailures => _consecutiveFailures;
  DateTime? get nextProbeAt => _nextProbeAt;

  /// Backoff schedule when Arctic Shift is returning 301 loops / 5xx / timeouts.
  static const List<Duration> _backoffSteps = [
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 10),
    Duration(minutes: 20),
    Duration(minutes: 30),
  ];

  static String normalizeHost(String raw) {
    var h = raw.trim();
    if (h.isEmpty) return defaultHost;
    if (!h.startsWith('http://') && !h.startsWith('https://')) {
      h = 'https://$h';
    }
    while (h.endsWith('/')) {
      h = h.substring(0, h.length - 1);
    }
    return h;
  }

  Future<void> loadConfig() async {
    try {
      final sp = await SharedPreferences.getInstance();
      host.value = normalizeHost(sp.getString(_kHostPref) ?? defaultHost);
    } catch (_) {}
  }

  Future<void> setHost(String raw) async {
    final clean = normalizeHost(raw);
    host.value = clean;
    resetHealth();
    try {
      final sp = await SharedPreferences.getInstance();
      if (clean == defaultHost) {
        await sp.remove(_kHostPref);
      } else {
        await sp.setString(_kHostPref, clean);
      }
    } catch (_) {}
  }

  void stopBackgroundChecks() {
    _probeTimer?.cancel();
    _probeTimer = null;
  }

  void resetHealth() {
    stopBackgroundChecks();
    _consecutiveFailures = 0;
    _nextProbeAt = null;
    _rateLimitedUntil = null;
    _rateLimit = const ArcticShiftRateLimit();
    status.value = ArcticShiftStatus.unknown;
    lastStatusDetail.value = 'Ready';
  }

  /// Mark Arctic Shift as down and schedule an exponential-backoff recovery probe.
  void markDown(String reason) {
    _consecutiveFailures++;
    status.value = ArcticShiftStatus.down;
    lastStatusDetail.value = reason;
    final step = _backoffSteps[(_consecutiveFailures - 1).clamp(0, _backoffSteps.length - 1)];
    _nextProbeAt = now().add(step);
    if (scheduleBackgroundProbes) {
      _probeTimer?.cancel();
      _probeTimer = Timer(step, () {
        unawaited(checkHealth());
      });
    }
  }

  /// Mark Arctic Shift as healthy and trigger [onRecovered] if it was previously down.
  void markUp([String detail = 'Healthy (HTTP 200)']) {
    final wasDown = status.value == ArcticShiftStatus.down;
    _consecutiveFailures = 0;
    _nextProbeAt = null;
    stopBackgroundChecks();
    status.value = ArcticShiftStatus.up;
    lastStatusDetail.value = detail;
    if (wasDown) {
      onRecovered?.call();
    }
  }

  /// Lightweight health probe against /api/posts/search?subreddit=pics&limit=1.
  /// Detects 301 redirect loops, 5xx, timeouts, and HTML error pages.
  Future<bool> checkHealth({Duration timeout = const Duration(seconds: 8)}) {
    if (_inFlightProbe != null) return _inFlightProbe!;
    final f = _doHealthCheck(timeout: timeout).whenComplete(() => _inFlightProbe = null);
    _inFlightProbe = f;
    return f;
  }

  Future<bool> _doHealthCheck({required Duration timeout}) async {
    try {
      final res = await _getJson(
        '/api/posts/search',
        {'subreddit': 'pics', 'limit': '1'},
        timeout: timeout,
        isHealthProbe: true,
      );
      if (res['data'] is List) {
        markUp('Recovered (HTTP 200)');
        return true;
      }
      markDown('Unexpected response payload');
      return false;
    } on ArcticShiftException catch (e) {
      if (e.isOutage) {
        markDown(e.message);
      } else {
        lastStatusDetail.value = e.message;
      }
      return false;
    } catch (e) {
      markDown('$e');
      return false;
    }
  }

  /// Parse X-RateLimit-* and Retry-After headers from any Arctic Shift response.
  void _updateRateLimit(Map<String, String> headers, {required bool was429}) {
    final lower = <String, String>{
      for (final e in headers.entries) e.key.toLowerCase(): e.value.trim(),
    };
    final rem = int.tryParse(lower['x-ratelimit-remaining'] ?? '');
    final resetSec = int.tryParse(lower['x-ratelimit-reset'] ?? '') ??
        int.tryParse(lower['retry-after'] ?? '');
    DateTime? resetAt;

    final resetAtRaw = lower['x-ratelimit-reset-at'];
    if (resetAtRaw != null && resetAtRaw.isNotEmpty) {
      final asEpoch = int.tryParse(resetAtRaw);
      if (asEpoch != null) {
        resetAt = asEpoch > 1000000000000
            ? DateTime.fromMillisecondsSinceEpoch(asEpoch, isUtc: true)
            : DateTime.fromMillisecondsSinceEpoch(asEpoch * 1000, isUtc: true);
      } else {
        resetAt = DateTime.tryParse(resetAtRaw);
      }
    }
    if (resetAt == null && resetSec != null && resetSec > 0) {
      resetAt = now().add(Duration(seconds: resetSec));
    }

    _rateLimit = ArcticShiftRateLimit(
      remaining: rem ?? _rateLimit.remaining,
      resetAt: resetAt ?? _rateLimit.resetAt,
      resetSeconds: resetSec ?? _rateLimit.resetSeconds,
    );

    if (was429 || (rem != null && rem <= 0)) {
      final wait = resetAt != null
          ? resetAt.difference(now())
          : Duration(seconds: (resetSec ?? 60).clamp(5, 300));
      if (wait > Duration.zero) {
        _rateLimitedUntil = now().add(wait);
      }
    }
  }

  /// Core GET helper with no-redirect-loop detection, rate-limit backoff, and outage classification.
  Future<Map<String, dynamic>> _getJson(
    String path,
    Map<String, String> query, {
    Duration timeout = const Duration(seconds: 15),
    bool isHealthProbe = false,
  }) async {
    final tNow = now();
    if (!isHealthProbe && _rateLimitedUntil != null && tNow.isBefore(_rateLimitedUntil!)) {
      final left = _rateLimitedUntil!.difference(tNow);
      throw ArcticShiftException(
        429,
        'Rate-limited; retry in ${left.inSeconds}s',
        retryAfter: left,
      );
    }

    final cleanQuery = <String, String>{
      for (final e in query.entries)
        if (e.value.isNotEmpty) e.key: e.value,
    };
    final base = Uri.parse(host.value);
    final uri = base.replace(
      path: path.startsWith('/') ? path : '/$path',
      queryParameters: cleanQuery.isEmpty ? null : cleanQuery,
    );

    final client = clientFactory();
    try {
      final req = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'User-Agent': _ua,
          'Accept': 'application/json',
        });
      final streamed = await client.send(req).timeout(timeout);
      final resp = await http.Response.fromStream(streamed).timeout(timeout);
      _updateRateLimit(resp.headers, was429: resp.statusCode == 429);

      // Detect 301/302 redirect loops (known Arctic Shift outage symptom)
      if (resp.statusCode == 301 || resp.statusCode == 302 || resp.statusCode == 307 || resp.statusCode == 308) {
        final loc = resp.headers['location'] ?? '';
        final msg = 'Redirect loop (HTTP ${resp.statusCode}${loc.isNotEmpty ? ' -> $loc' : ''})';
        if (!isHealthProbe) markDown(msg);
        throw ArcticShiftException(resp.statusCode, msg, isOutage: true);
      }

      if (resp.statusCode == 429) {
        final wait = _rateLimitedUntil != null ? _rateLimitedUntil!.difference(now()) : const Duration(seconds: 60);
        throw ArcticShiftException(429, 'Rate-limited (HTTP 429)', retryAfter: wait);
      }

      if (resp.statusCode >= 500) {
        final msg = 'Server error (HTTP ${resp.statusCode})';
        if (!isHealthProbe) markDown(msg);
        throw ArcticShiftException(resp.statusCode, msg, isOutage: true);
      }

      if (resp.statusCode != 200) {
        throw ArcticShiftException(resp.statusCode, 'HTTP ${resp.statusCode} for $path');
      }

      final trimmed = resp.body.trimLeft();
      if (trimmed.isEmpty || trimmed.startsWith('<')) {
        const msg = 'HTML or empty body instead of JSON';
        if (!isHealthProbe) markDown(msg);
        throw const ArcticShiftException(502, msg, isOutage: true);
      }

      final decoded = jsonDecode(resp.body);
      if (decoded is! Map) {
        throw const ArcticShiftException(502, 'Unexpected non-object JSON payload', isOutage: true);
      }

      if (!isHealthProbe) markUp('Healthy (HTTP 200)');
      return Map<String, dynamic>.from(decoded);
    } on TimeoutException {
      const msg = 'Timed out contacting Arctic Shift';
      if (!isHealthProbe) markDown(msg);
      throw const ArcticShiftException(504, msg, isOutage: true);
    } finally {
      client.close();
    }
  }

  static String _stripPrefix(String value, String prefix) {
    final v = value.trim();
    if (v.toLowerCase().startsWith(prefix)) return v.substring(prefix.length);
    return v;
  }

  static String _normalizeId(String id, {String? prefix}) {
    final v = id.trim();
    if (prefix != null && v.startsWith(prefix)) return v.substring(prefix.length);
    return v;
  }

  /// Preserve and normalize Arctic Shift media fields so archived posts render identically to live Reddit posts.
  static Map<String, dynamic> normalizePostMedia(Map<String, dynamic> raw) {
    final d = Map<String, dynamic>.from(raw);
    d['_hobee_source'] = 'arctic_shift';

    // Ensure url is populated from url_overridden_by_dest if missing
    final url = (d['url'] ?? d['url_overridden_by_dest'] ?? '').toString().trim();
    if (url.isNotEmpty) {
      d['url'] = url;
      d['url_overridden_by_dest'] ??= url;
    }

    // Normalize Reddit video fields from secure_media or media
    final secMedia = d['secure_media'] is Map ? d['secure_media'] as Map : (d['media'] is Map ? d['media'] as Map : null);
    if (secMedia != null && secMedia['reddit_video'] is Map) {
      final rv = Map<String, dynamic>.from(secMedia['reddit_video'] as Map);
      d['is_video'] = true;
      d['post_hint'] ??= 'hosted:video';
      d['secure_media'] = {'reddit_video': rv};
    } else if (url.contains('v.redd.it/')) {
      final m = RegExp(r'https?://v.redd.it/([A-Za-z0-9]+)').firstMatch(url);
      if (m != null) {
        final base = 'https://v.redd.it/${m.group(1)}';
        d['is_video'] = true;
        d['post_hint'] ??= 'hosted:video';
        d['secure_media'] = {
          'reddit_video': {
            'fallback_url': '$base/DASH_720.mp4',
            'dash_url': '$base/DASHPlaylist.mpd',
            'hls_url': '$base/HLSPlaylist.m3u8',
          }
        };
      }
    }

    // Normalize gallery / media_metadata image URLs
    if (d['media_metadata'] is Map && (d['media_metadata'] as Map).isNotEmpty) {
      d['is_gallery'] = true;
    }

    // Normalize preview source URL if present
    if (d['preview'] is Map) {
      final imgs = (d['preview'] as Map)['images'];
      if (imgs is List && imgs.isNotEmpty && imgs.first is Map) {
        final src = (imgs.first as Map)['source'];
        if (src is Map && src['url'] is String) {
          final cleanPreview = (src['url'] as String).replaceAll('&amp;', '&');
          if ((d['thumbnail'] ?? '').toString().isEmpty || d['thumbnail'] == 'default') {
            d['thumbnail'] = cleanPreview;
          }
        }
      }
    }

    return d;
  }

  List<Map<String, dynamic>> _extractList(Map<String, dynamic> json) {
    final data = json['data'];
    if (data is! List) return const [];
    return [
      for (final item in data)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  // ---------------------------------------------------------------------------
  // 1. ID Lookups (limit 500 per request)
  // ---------------------------------------------------------------------------

  /// GET /api/posts/ids?ids=...
  Future<List<Map<String, dynamic>>> postsByIds(
    List<String> ids, {
    List<String>? fields,
    bool md2html = false,
  }) async {
    final clean = ids.map((e) => _normalizeId(e, prefix: 't3_')).where((e) => e.isNotEmpty).toSet().toList();
    if (clean.isEmpty) return const [];
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < clean.length; i += 500) {
      final chunk = clean.sublist(i, (i + 500).clamp(0, clean.length));
      final j = await _getJson('/api/posts/ids', {
        'ids': chunk.join(','),
        if (fields != null && fields.isNotEmpty) 'fields': fields.join(','),
        if (md2html) 'md2html': 'true',
      });
      out.addAll(_extractList(j).map(normalizePostMedia));
    }
    return out;
  }

  /// GET /api/comments/ids?ids=...
  Future<List<Map<String, dynamic>>> commentsByIds(
    List<String> ids, {
    List<String>? fields,
    bool md2html = false,
  }) async {
    final clean = ids.map((e) => _normalizeId(e, prefix: 't1_')).where((e) => e.isNotEmpty).toSet().toList();
    if (clean.isEmpty) return const [];
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < clean.length; i += 500) {
      final chunk = clean.sublist(i, (i + 500).clamp(0, clean.length));
      final j = await _getJson('/api/comments/ids', {
        'ids': chunk.join(','),
        if (fields != null && fields.isNotEmpty) 'fields': fields.join(','),
        if (md2html) 'md2html': 'true',
      });
      out.addAll(_extractList(j));
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 2. Post Search
  // ---------------------------------------------------------------------------

  /// GET /api/posts/search
  Future<List<Map<String, dynamic>>> searchPosts({
    String? subreddit,
    String? author,
    String? query,
    String? title,
    String? selftext,
    String? url,
    bool? urlExact,
    bool? over18,
    bool? spoiler,
    String? after,
    String? before,
    String limit = '100',
    String sort = 'desc',
    List<String>? fields,
    bool md2html = false,
  }) async {
    final q = <String, String>{
      if (subreddit != null && subreddit.trim().isNotEmpty) 'subreddit': _stripPrefix(subreddit, 'r/'),
      if (author != null && author.trim().isNotEmpty) 'author': _stripPrefix(author, 'u/'),
      if (query != null && query.trim().isNotEmpty) 'query': query.trim(),
      if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
      if (selftext != null && selftext.trim().isNotEmpty) 'selftext': selftext.trim(),
      if (url != null && url.trim().isNotEmpty) 'url': url.trim(),
      if (urlExact == true) 'url_exact': 'true',
      if (over18 != null) 'over_18': over18 ? 'true' : 'false',
      if (spoiler != null) 'spoiler': spoiler ? 'true' : 'false',
      if (after != null && after.trim().isNotEmpty) 'after': after.trim(),
      if (before != null && before.trim().isNotEmpty) 'before': before.trim(),
      'limit': limit,
      'sort': sort,
      if (fields != null && fields.isNotEmpty) 'fields': fields.join(','),
      if (md2html) 'md2html': 'true',
    };
    final j = await _getJson('/api/posts/search', q);
    return _extractList(j).map(normalizePostMedia).toList();
  }

  /// Convenience: fetch Post models for a subreddit or author.
  Future<List<Post>> fetchPostModels({
    String? subreddit,
    String? author,
    String? query,
    String? after,
    String? before,
    int limit = 100,
    String sort = 'desc',
    bool? over18,
  }) async {
    final rows = await searchPosts(
      subreddit: subreddit,
      author: author,
      query: query,
      after: after,
      before: before,
      limit: '${limit.clamp(1, 100)}',
      sort: sort,
      over18: over18,
    );
    return rows.map((d) => Post.fromJson(d)).whereType<Post>().toList();
  }

  // ---------------------------------------------------------------------------
  // 3. Comment Search & Comments Tree
  // ---------------------------------------------------------------------------

  /// GET /api/comments/search
  Future<List<Map<String, dynamic>>> searchComments({
    String? subreddit,
    String? author,
    String? body,
    String? linkId,
    String? parentId,
    String? after,
    String? before,
    String limit = '100',
    String sort = 'desc',
    List<String>? fields,
    bool md2html = false,
  }) async {
    final q = <String, String>{
      if (subreddit != null && subreddit.trim().isNotEmpty) 'subreddit': _stripPrefix(subreddit, 'r/'),
      if (author != null && author.trim().isNotEmpty) 'author': _stripPrefix(author, 'u/'),
      if (body != null && body.trim().isNotEmpty) 'body': body.trim(),
      if (linkId != null && linkId.trim().isNotEmpty) 'link_id': _normalizeId(linkId, prefix: 't3_'),
      if (parentId != null) 'parent_id': parentId.trim(),
      if (after != null && after.trim().isNotEmpty) 'after': after.trim(),
      if (before != null && before.trim().isNotEmpty) 'before': before.trim(),
      'limit': limit,
      'sort': sort,
      if (fields != null && fields.isNotEmpty) 'fields': fields.join(','),
      if (md2html) 'md2html': 'true',
    };
    final j = await _getJson('/api/comments/search', q);
    return _extractList(j);
  }

  /// GET /api/comments/tree?link_id=...
  /// Returns Reddit-like comment tree nodes (including recursive replies & kind="more").
  Future<List<Map<String, dynamic>>> commentsTree(
    String linkId, {
    String? parentId,
    int limit = 500,
    int? startBreadth,
    int? startDepth,
    bool md2html = false,
  }) async {
    final cleanLink = linkId.trim().startsWith('t3_') ? linkId.trim() : 't3_${linkId.trim()}';
    final q = <String, String>{
      'link_id': cleanLink,
      if (parentId != null && parentId.trim().isNotEmpty) 'parent_id': parentId.trim(),
      'limit': '${limit.clamp(1, 25000)}',
      if (startBreadth != null) 'start_breadth': '$startBreadth',
      if (startDepth != null) 'start_depth': '$startDepth',
      if (md2html) 'md2html': 'true',
    };
    final j = await _getJson('/api/comments/tree', q);
    return _extractList(j);
  }

  // ---------------------------------------------------------------------------
  // 4. User Info, User Posts & User Comments
  // ---------------------------------------------------------------------------

  /// GET /api/users/search?author=... (or author_prefix=...)
  Future<List<Map<String, dynamic>>> searchUsers({
    String? author,
    String? authorPrefix,
    int? minNumPosts,
    int? minNumComments,
    String? sortType,
    String? sort,
    int limit = 25,
  }) async {
    final q = <String, String>{
      if (author != null && author.trim().isNotEmpty) 'author': _stripPrefix(author, 'u/'),
      if (authorPrefix != null && authorPrefix.trim().isNotEmpty) 'author_prefix': _stripPrefix(authorPrefix, 'u/'),
      if (minNumPosts != null) 'min_num_posts': '$minNumPosts',
      if (minNumComments != null) 'min_num_comments': '$minNumComments',
      if (sortType != null && sortType.isNotEmpty) 'sort_type': sortType,
      if (sort != null && sort.isNotEmpty) 'sort': sort,
      'limit': '${limit.clamp(1, 100)}',
    };
    final j = await _getJson('/api/users/search', q);
    return _extractList(j);
  }

  Future<Map<String, dynamic>?> userInfo(String author) async {
    final rows = await searchUsers(author: author, limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  Future<List<Map<String, dynamic>>> userPosts(
    String author, {
    String? before,
    String? after,
    int limit = 100,
    String sort = 'desc',
    bool? over18,
  }) =>
      searchPosts(
        author: author,
        before: before,
        after: after,
        limit: '${limit.clamp(1, 100)}',
        sort: sort,
        over18: over18,
      );

  Future<List<Map<String, dynamic>>> userComments(
    String author, {
    String? before,
    String? after,
    int limit = 100,
    String sort = 'desc',
  }) =>
      searchComments(
        author: author,
        before: before,
        after: after,
        limit: '${limit.clamp(1, 100)}',
        sort: sort,
      );

  // ---------------------------------------------------------------------------
  // 5. Subreddit Info & Search
  // ---------------------------------------------------------------------------

  /// GET /api/subreddits/search
  Future<List<Map<String, dynamic>>> searchSubreddits({
    String? subreddit,
    String? subredditPrefix,
    int? minSubscribers,
    int? maxSubscribers,
    String? sortType,
    String? sort,
    int limit = 25,
  }) async {
    final q = <String, String>{
      if (subreddit != null && subreddit.trim().isNotEmpty) 'subreddit': _stripPrefix(subreddit, 'r/'),
      if (subredditPrefix != null && subredditPrefix.trim().isNotEmpty) 'subreddit_prefix': _stripPrefix(subredditPrefix, 'r/'),
      if (minSubscribers != null) 'min_subscribers': '$minSubscribers',
      if (maxSubscribers != null) 'max_subscribers': '$maxSubscribers',
      if (sortType != null && sortType.isNotEmpty) 'sort_type': sortType,
      if (sort != null && sort.isNotEmpty) 'sort': sort,
      'limit': '${limit.clamp(1, 100)}',
    };
    final j = await _getJson('/api/subreddits/search', q);
    return _extractList(j);
  }

  Future<Map<String, dynamic>?> subredditInfo(String subreddit) async {
    final rows = await searchSubreddits(subreddit: subreddit, limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  /// GET /api/subreddits/ids?ids=...
  Future<List<Map<String, dynamic>>> subredditsByIds(List<String> ids) async {
    final clean = ids.map((e) => _normalizeId(e, prefix: 't5_')).where((e) => e.isNotEmpty).toSet().toList();
    if (clean.isEmpty) return const [];
    final j = await _getJson('/api/subreddits/ids', {'ids': clean.take(500).join(',')});
    return _extractList(j);
  }
}
