import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Optional user-supplied Reddit "installed app" OAuth client.
///
/// Clean-room implementation combining open-source Reddit client best practices:
/// - Installed-app OAuth grant (https://oauth.reddit.com/grants/installed_client)
///   with privacy-respecting device_id sentinel ("DO_NOT_TRACK_THIS_DEVICE")
///   (technique from Continuum & RedReader).
/// - Bearer auth against https://oauth.reddit.com with proper User-Agent format
///   (technique from Infinity for Reddit & RedReader).
/// - X-Ratelimit-Remaining / X-Ratelimit-Reset / X-Ratelimit-Used tracking and
///   x-reddit-loid / x-reddit-session header preservation (technique from Redlib).
///
/// Hobee NEVER embeds another app's OAuth client ID or secret. Users who create
/// their own free Reddit installed app (redirect URI: hobee://oauth) get a
/// dedicated OAuth route placed first in RouteSelector.
class UserAppOAuth {
  static final UserAppOAuth i = UserAppOAuth._();
  UserAppOAuth._();

  static const String redirectUri = 'hobee://oauth';
  static const String _kClientIdPref = 'user_reddit_client_id';
  static const String _deviceIdSentinel = 'DO_NOT_TRACK_THIS_DEVICE';
  static const String _userAgent = 'android:com.alok.hobee:v1.7.5 (by /u/hobee_app)';

  /// User-configured Reddit installed-app Client ID (empty = disabled).
  static final ValueNotifier<String> clientId = ValueNotifier<String>('');

  @visibleForTesting
  http.Client Function() clientFactory = http.Client.new;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  String? _accessToken;
  DateTime _tokenExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  String? _redditLoid;
  String? _redditSessionHeader;
  double? _rateLimitRemaining;
  int? _rateLimitResetSec;
  int? _rateLimitUsed;
  DateTime? _rateLimitedUntil;

  bool get isConfigured => clientId.value.trim().isNotEmpty;
  double? get rateLimitRemaining => _rateLimitRemaining;
  int? get rateLimitResetSec => _rateLimitResetSec;
  int? get rateLimitUsed => _rateLimitUsed;

  Future<void> load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      clientId.value = (sp.getString(_kClientIdPref) ?? '').trim();
    } catch (_) {}
  }

  Future<void> setClientId(String raw) async {
    final clean = raw.trim();
    clientId.value = clean;
    clearToken();
    try {
      final sp = await SharedPreferences.getInstance();
      if (clean.isEmpty) {
        await sp.remove(_kClientIdPref);
      } else {
        await sp.setString(_kClientIdPref, clean);
      }
    } catch (_) {}
  }

  void clearToken() {
    _accessToken = null;
    _tokenExpiry = DateTime.fromMillisecondsSinceEpoch(0);
    _redditLoid = null;
    _redditSessionHeader = null;
    _rateLimitRemaining = null;
    _rateLimitResetSec = null;
    _rateLimitUsed = null;
    _rateLimitedUntil = null;
  }

  bool get _hasFreshToken =>
      _accessToken != null &&
      _accessToken!.isNotEmpty &&
      now().isBefore(_tokenExpiry.subtract(const Duration(seconds: 60)));

  void _recordRateLimits(Map<String, String> headers, {required bool was429}) {
    final lower = <String, String>{
      for (final e in headers.entries) e.key.toLowerCase(): e.value.trim(),
    };
    final rem = double.tryParse(lower['x-ratelimit-remaining'] ?? '');
    final reset = int.tryParse(lower['x-ratelimit-reset'] ?? '') ??
        int.tryParse(lower['retry-after'] ?? '');
    final used = int.tryParse(lower['x-ratelimit-used'] ?? '');
    if (rem != null) _rateLimitRemaining = rem;
    if (reset != null) _rateLimitResetSec = reset;
    if (used != null) _rateLimitUsed = used;

    if (lower['x-reddit-loid']?.isNotEmpty == true) {
      _redditLoid = lower['x-reddit-loid'];
    }
    if (lower['x-reddit-session']?.isNotEmpty == true) {
      _redditSessionHeader = lower['x-reddit-session'];
    }

    if (was429 || (rem != null && rem <= 1.0)) {
      final waitSec = (reset ?? 60).clamp(5, 300);
      _rateLimitedUntil = now().add(Duration(seconds: waitSec));
    }
  }

  Future<String> _obtainToken({bool force = false}) async {
    final cid = clientId.value.trim();
    if (cid.isEmpty) {
      throw StateError('No user Reddit API client ID configured');
    }
    if (!force && _hasFreshToken) return _accessToken!;

    final basic = base64Encode(utf8.encode('$cid:'));
    final client = clientFactory();
    try {
      final resp = await client.post(
        Uri.https('www.reddit.com', '/api/v1/access_token'),
        headers: {
          'Authorization': 'Basic $basic',
          'User-Agent': _userAgent,
          'Accept': '*/*',
          'Accept-Language': 'en-US,en;q=0.5',
          'Content-Type': 'application/x-www-form-urlencoded',
          'Sec-GPC': '1',
        },
        body: 'grant_type=https%3A%2F%2Foauth.reddit.com%2Fgrants%2Finstalled_client&device_id=$_deviceIdSentinel',
      ).timeout(const Duration(seconds: 12));

      _recordRateLimits(resp.headers, was429: resp.statusCode == 429);
      if (resp.statusCode != 200) {
        throw Exception('User API app token HTTP ${resp.statusCode}');
      }
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map || decoded['access_token'] is! String) {
        throw Exception('User API app token missing access_token');
      }
      final tok = (decoded['access_token'] as String).trim();
      final expSec = (decoded['expires_in'] as num?)?.toInt() ?? 3600;
      _accessToken = tok;
      _tokenExpiry = now().add(Duration(seconds: expSec));
      return tok;
    } finally {
      client.close();
    }
  }

  /// GET JSON from https://oauth.reddit.com using the user's own Reddit installed app.
  Future<Map<String, dynamic>> getJson(
    String path, {
    Map<String, String>? query,
    bool includeOver18 = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!isConfigured) {
      throw StateError('User Reddit API app not configured');
    }
    final tNow = now();
    if (_rateLimitedUntil != null && tNow.isBefore(_rateLimitedUntil!)) {
      final left = _rateLimitedUntil!.difference(tNow).inSeconds;
      throw Exception('User API app rate-limited (retry in ${left}s)');
    }

    final normPath = path.startsWith('/') ? path : '/$path';
    final q = <String, String>{
      'raw_json': '1',
      if (includeOver18) 'include_over_18': 'on',
      ...?query,
    };

    for (var attempt = 0; attempt < 2; attempt++) {
      final tok = await _obtainToken(force: attempt == 1);
      final client = clientFactory();
      try {
        final resp = await client.get(
          Uri.https('oauth.reddit.com', normPath, q),
          headers: {
            'Authorization': 'bearer $tok',
            'User-Agent': _userAgent,
            'Accept': '*/*',
            'Sec-GPC': '1',
            'x-reddit-loid': ?_redditLoid,
            'x-reddit-session': ?_redditSessionHeader,
            if (includeOver18) 'Cookie': 'over18=1',
          },
        ).timeout(timeout);

        _recordRateLimits(resp.headers, was429: resp.statusCode == 429);
        if ((resp.statusCode == 401 || resp.statusCode == 403) && attempt == 0) {
          clearToken();
          continue;
        }
        if (resp.statusCode != 200) {
          throw Exception('User API app HTTP ${resp.statusCode} from oauth.reddit.com');
        }
        final decoded = jsonDecode(resp.body);
        if (decoded is! Map) {
          throw Exception('User API app unexpected JSON payload');
        }
        return Map<String, dynamic>.from(decoded);
      } finally {
        client.close();
      }
    }
    throw Exception('User API app failed after token refresh');
  }
}
