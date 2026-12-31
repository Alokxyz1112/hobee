import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

const _cookieChannel = MethodChannel('hobee/cookies');

/// Mobile browser User-Agent matching Android Chrome so Reddit treats web-session
/// requests identically to the user's own browser.
const browserUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Mobile Safari/537.36';

/// Minimal key-value secure storage abstraction (defaults to FlutterSecureStorage,
/// swappable in unit tests).
abstract class SessionStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class _SecureSessionStore implements SessionStore {
  const _SecureSessionStore();
  static const _s = FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
}

/// Optional indirect Reddit sign-in (no API key, never sees or stores the user's
/// password). Captures Reddit's own web session cookies (reddit_session & token_v2)
/// from an in-app WebView login, stores them in FlutterSecureStorage, refreshes
/// token_v2 automatically on expiry, and uses them for live Reddit reads.
class RedditWebSession extends ChangeNotifier {
  static final RedditWebSession i = RedditWebSession._();
  RedditWebSession._();

  static const _kSession = 'web_reddit_session';
  static const _kToken = 'web_token_v2';
  static const _kUser = 'web_username';

  @visibleForTesting
  SessionStore store = const _SecureSessionStore();

  @visibleForTesting
  http.Client Function() clientFactory = http.Client.new;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  @visibleForTesting
  Future<void> Function() clearWebViewCookies = _clearPlatformCookies;

  String? _redditSession;
  String? _tokenV2;
  String? _username;
  DateTime _tokenExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void>? _refreshing;

  bool get signedIn =>
      (_redditSession != null && _redditSession!.isNotEmpty) ||
      (_tokenV2 != null && isLoggedInTokenV2(_tokenV2));
  String? get username => _username;
  String? get tokenV2 => _tokenV2;
  String? get redditSession => _redditSession;

  static Future<void> _clearPlatformCookies() async {
    try {
      await _cookieChannel.invokeMethod('clearCookies');
    } catch (_) {}
  }

  /// Read HttpOnly cookies for [url] from Android WebView's CookieManager.
  static Future<Map<String, String>> readPlatformCookies([String url = 'https://www.reddit.com']) async {
    try {
      final raw = await _cookieChannel.invokeMethod<String>('getCookies', {'url': url}) ?? '';
      return parseCookieHeader(raw);
    } catch (_) {
      return const {};
    }
  }

  /// Pure: parse a "k1=v1; k2=v2" Cookie header string into a map.
  static Map<String, String> parseCookieHeader(String raw) {
    final out = <String, String>{};
    for (final part in raw.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final k = part.substring(0, eq).trim();
      final v = part.substring(eq + 1).trim();
      if (k.isNotEmpty) out[k] = v;
    }
    return out;
  }

  /// Pure: extract the exp claim from a JWT token_v2, or null if unreadable.
  static DateTime? jwtExpiry(String? jwt) {
    if (jwt == null || jwt.isEmpty) return null;
    final parts = jwt.split('.');
    if (parts.length < 2) return null;
    try {
      final payload = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      if (payload is Map && payload['exp'] is num) {
        return DateTime.fromMillisecondsSinceEpoch((payload['exp'] as num).toInt() * 1000);
      }
    } catch (_) {}
    return null;
  }

  /// Pure: returns true if [jwt] is a logged-in Reddit token_v2 (not a guest/loid token).
  static bool isLoggedInTokenV2(String? jwt) {
    if (jwt == null || jwt.trim().isEmpty) return false;
    final parts = jwt.trim().split('.');
    if (parts.length < 2) return false;
    try {
      final payload = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      if (payload is! Map) return false;
      if (payload.containsKey('logged_in')) {
        return payload['logged_in'] == true;
      }
      final loid = (payload['loid'] ?? '').toString().trim();
      final sub = (payload['sub'] ?? '').toString().trim();
      if (sub.isNotEmpty &&
          sub != 'loid' &&
          !sub.startsWith('loid') &&
          sub != 't2_0' &&
          !sub.startsWith('guest') &&
          (loid.isEmpty || sub != loid)) {
        return true;
      }
      for (final k in const ['user', 'username', 'user_id']) {
        final v = (payload[k] ?? '').toString().trim();
        if (v.isNotEmpty) return true;
      }
    } catch (_) {}
    return false;
  }

  /// Pure: extract a cookie value from a Set-Cookie header string.
  static String? extractSetCookie(String? setCookieHeader, String name) {
    if (setCookieHeader == null || setCookieHeader.isEmpty) return null;
    final m = RegExp('(?:^|,\\s*)$name=([^;]+)').firstMatch(setCookieHeader);
    return m?.group(1)?.trim();
  }

  Future<void> init() async {
    _redditSession = await store.read(_kSession);
    _tokenV2 = await store.read(_kToken);
    _username = await store.read(_kUser);
    _tokenExpiry = jwtExpiry(_tokenV2) ?? DateTime.fromMillisecondsSinceEpoch(0);
    notifyListeners();
  }

  /// Save cookies captured after the user signs into reddit.com in the WebView.
  /// Accepts either a valid reddit_session cookie or a logged-in token_v2 JWT,
  /// saves immediately without blocking on network checks, and verifies lazily.
  Future<bool> saveFromCookies(Map<String, String> cookies) async {
    final rawSess = cookies['reddit_session']?.trim() ?? '';
    final hasSess = rawSess.isNotEmpty && rawSess != 'deleted' && rawSess != '""';
    final rawTok = cookies['token_v2']?.trim() ?? '';
    final hasLoggedInTok = isLoggedInTokenV2(rawTok);
    final hasAnyTok = rawTok.isNotEmpty;

    if (!hasSess && !hasLoggedInTok) return false;

    if (hasSess) {
      _redditSession = rawSess;
      await store.write(_kSession, rawSess);
    } else {
      _redditSession = null;
      await store.delete(_kSession);
    }

    if (hasLoggedInTok || (hasSess && hasAnyTok)) {
      _tokenV2 = rawTok;
      _tokenExpiry = jwtExpiry(rawTok) ?? now().add(const Duration(hours: 12));
      await store.write(_kToken, rawTok);
    } else {
      _tokenV2 = null;
      _tokenExpiry = DateTime.fromMillisecondsSinceEpoch(0);
      await store.delete(_kToken);
    }

    notifyListeners();

    // Verify lazily in the background so a slow or blocked network never rejects a valid login.
    unawaited(() async {
      if (_tokenV2 == null && _redditSession != null) {
        try {
          await refreshToken();
        } catch (_) {}
      }
      try {
        await fetchUsername();
      } catch (_) {}
    }());

    return true;
  }

  /// Last-resort manual session import from a Cookie header or raw reddit_session / token_v2 string.
  Future<bool> importSessionString(String raw) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.contains('=')) {
      return saveFromCookies(parseCookieHeader(trimmed));
    }
    if (isLoggedInTokenV2(trimmed)) {
      return saveFromCookies({'token_v2': trimmed});
    }
    if (trimmed.length >= 16 && !trimmed.contains(RegExp(r'\s'))) {
      return saveFromCookies({'reddit_session': trimmed});
    }
    return false;
  }

  bool get _tokenFresh =>
      _tokenV2 != null && _tokenV2!.isNotEmpty && now().isBefore(_tokenExpiry.subtract(const Duration(minutes: 3)));

  /// Refresh token_v2 using the stored reddit_session cookie.
  Future<void> refreshToken() {
    if (_refreshing != null) return _refreshing!;
    final f = _doRefresh().whenComplete(() => _refreshing = null);
    _refreshing = f;
    return f;
  }

  Future<void> _doRefresh() async {
    final sess = _redditSession;
    if (sess == null || sess.isEmpty) throw const WebSessionException('Not signed in');
    final client = clientFactory();
    try {
      final r = await client.head(
        Uri.https('www.reddit.com', '/'),
        headers: {
          'User-Agent': browserUserAgent,
          'Cookie': 'reddit_session=$sess',
        },
      ).timeout(const Duration(seconds: 12));

      final setCookie = r.headers['set-cookie'];
      var newTok = extractSetCookie(setCookie, 'token_v2');
      var newSess = extractSetCookie(setCookie, 'reddit_session');

      if (newTok == null || newTok.isEmpty) {
        // Try Reddit's shreddit token endpoint first, then graphql fallback
        try {
          final rt = await client.post(
            Uri.https('www.reddit.com', '/svc/shreddit/token'),
            headers: {
              'User-Agent': browserUserAgent,
              'Cookie': 'reddit_session=${newSess ?? sess}',
              'Accept': 'application/json',
            },
          ).timeout(const Duration(seconds: 10));
          final scT = rt.headers['set-cookie'];
          newTok = extractSetCookie(scT, 'token_v2') ?? newTok;
          newSess = extractSetCookie(scT, 'reddit_session') ?? newSess;
        } catch (_) {}
      }

      if (newTok == null || newTok.isEmpty) {
        final r2 = await client.post(
          Uri.https('www.reddit.com', '/svc/shreddit/graphql'),
          headers: {
            'User-Agent': browserUserAgent,
            'Cookie': 'reddit_session=${newSess ?? sess}',
            'Content-Type': 'application/json',
          },
          body: '{}',
        ).timeout(const Duration(seconds: 12));
        final sc2 = r2.headers['set-cookie'];
        newTok = extractSetCookie(sc2, 'token_v2') ?? newTok;
        newSess = extractSetCookie(sc2, 'reddit_session') ?? newSess;
      }

      if (newSess != null && newSess.isNotEmpty) {
        _redditSession = newSess;
        await store.write(_kSession, newSess);
      }
      if (newTok != null && newTok.isNotEmpty) {
        _tokenV2 = newTok;
        _tokenExpiry = jwtExpiry(newTok) ?? now().add(const Duration(hours: 12));
        await store.write(_kToken, newTok);
      }
    } finally {
      client.close();
    }
  }

  /// Resolve the signed-in Reddit username via oauth.reddit.com/api/v1/me or www.reddit.com/api/me.json.
  Future<String?> fetchUsername() async {
    if (!signedIn) return null;
    try {
      final j = await getJson('/api/v1/me');
      final n = j['name'] as String?;
      if (n != null && n.isNotEmpty) {
        _username = n;
        await store.write(_kUser, n);
        notifyListeners();
        return n;
      }
    } catch (_) {}
    try {
      final j = await getWwwJson('/api/me.json', includeOver18: false);
      final d = j['data'];
      final n = d is Map ? d['name'] as String? : null;
      if (n != null && n.isNotEmpty) {
        _username = n;
        await store.write(_kUser, n);
        notifyListeners();
        return n;
      }
    } catch (_) {}
    return _username;
  }

  String _cookieHeader({bool includeOver18 = false}) {
    final parts = <String>[
      if (_redditSession != null && _redditSession!.isNotEmpty) 'reddit_session=$_redditSession',
      if (_tokenV2 != null && _tokenV2!.isNotEmpty) 'token_v2=$_tokenV2',
      if (includeOver18) 'over18=1',
    ];
    return parts.join('; ');
  }

  /// Fetch Reddit JSON from oauth.reddit.com with Bearer token_v2 (auto-refreshing on 401).
  Future<Map<String, dynamic>> getOAuthJson(
    String path, {
    Map<String, String>? query,
    bool includeOver18 = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!signedIn) throw const WebSessionException('Not signed in');
    final normPath = path.startsWith('/') ? path : '/$path';
    final q = <String, String>{
      'raw_json': '1',
      if (includeOver18) 'include_over_18': 'on',
      ...?query,
    };

    if (!_tokenFresh && _redditSession != null && _redditSession!.isNotEmpty) {
      try {
        await refreshToken();
      } catch (_) {}
    }

    if (_tokenV2 == null || _tokenV2!.isEmpty) {
      throw const WebSessionException('No OAuth bearer token available');
    }

    final client = clientFactory();
    try {
      final r = await client.get(
        Uri.https('oauth.reddit.com', normPath, q),
        headers: {
          'Authorization': 'Bearer $_tokenV2',
          'User-Agent': 'android:com.alok.hobee:v1.7.4 (by /u/hobee_app)',
          'Accept': 'application/json',
          if (includeOver18) 'Cookie': 'over18=1',
        },
      ).timeout(timeout);
      if ((r.statusCode == 401 || r.statusCode == 403) && _redditSession != null && _redditSession!.isNotEmpty) {
        await refreshToken();
        if (_tokenV2 != null && _tokenV2!.isNotEmpty) {
          final r2 = await client.get(
            Uri.https('oauth.reddit.com', normPath, q),
            headers: {
              'Authorization': 'Bearer $_tokenV2',
              'User-Agent': 'android:com.alok.hobee:v1.7.4 (by /u/hobee_app)',
              'Accept': 'application/json',
              if (includeOver18) 'Cookie': 'over18=1',
            },
          ).timeout(timeout);
          if (r2.statusCode == 200 && !r2.body.trimLeft().startsWith('<')) {
            final j = jsonDecode(r2.body);
            if (j is Map) return Map<String, dynamic>.from(j);
          }
          throw WebSessionException('HTTP ${r2.statusCode} from oauth.reddit.com');
        }
      }
      if (r.statusCode != 200) {
        throw WebSessionException('HTTP ${r.statusCode} from oauth.reddit.com');
      }
      if (r.body.trimLeft().startsWith('<')) {
        throw const WebSessionException('HTML page instead of JSON from oauth.reddit.com');
      }
      final j = jsonDecode(r.body);
      if (j is! Map) throw const WebSessionException('Unexpected JSON from oauth.reddit.com');
      return Map<String, dynamic>.from(j);
    } finally {
      client.close();
    }
  }

  /// Fetch Reddit JSON from normal www.reddit.com using session cookies (never old.reddit.com).
  Future<Map<String, dynamic>> getWwwJson(
    String path, {
    Map<String, String>? query,
    bool includeOver18 = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!signedIn) throw const WebSessionException('Not signed in');
    final normPath = path.startsWith('/') ? path : '/$path';
    final jsonPath = normPath.endsWith('.json') || normPath.startsWith('/api/')
        ? normPath
        : '$normPath.json';
    final q = <String, String>{
      'raw_json': '1',
      if (includeOver18) 'include_over_18': 'on',
      ...?query,
    };
    final client = clientFactory();
    try {
      final r = await client.get(
        Uri.https('www.reddit.com', jsonPath, q),
        headers: {
          'User-Agent': browserUserAgent,
          'Accept': 'application/json',
          'Cookie': _cookieHeader(includeOver18: includeOver18),
        },
      ).timeout(timeout);
      if (r.statusCode != 200) {
        throw WebSessionException('HTTP ${r.statusCode} from www.reddit.com');
      }
      if ((r.headers['content-type'] ?? '').contains('html') || r.body.trimLeft().startsWith('<')) {
        throw const WebSessionException('HTML page instead of JSON from www.reddit.com');
      }
      final j = jsonDecode(r.body);
      if (j is! Map) throw const WebSessionException('Unexpected JSON from www.reddit.com');
      return Map<String, dynamic>.from(j);
    } finally {
      client.close();
    }
  }

  /// Fetch Reddit JSON using the signed-in web session:
  /// 1) oauth.reddit.com with Bearer token_v2 (auto-refreshing if expired)
  /// 2) normal www.reddit.com with session cookies + over18 cookie
  Future<Map<String, dynamic>> getJson(
    String path, {
    Map<String, String>? query,
    bool includeOver18 = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    try {
      return await getOAuthJson(path, query: query, includeOver18: includeOver18, timeout: timeout);
    } catch (_) {
      return getWwwJson(path, query: query, includeOver18: includeOver18, timeout: timeout);
    }
  }

  /// Fetch raw HTML from old.reddit.com with the signed-in session cookies.
  Future<String> getOldRedditHtml(
    String path, {
    Map<String, String>? query,
    bool includeOver18 = false,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (!signedIn) throw const WebSessionException('Not signed in');
    final client = clientFactory();
    try {
      final r = await client.get(
        Uri.https('old.reddit.com', path, query),
        headers: {
          'User-Agent': browserUserAgent,
          'Accept': 'text/html',
          'Cookie': _cookieHeader(includeOver18: includeOver18),
        },
      ).timeout(timeout);
      if (r.statusCode != 200) throw WebSessionException('HTTP ${r.statusCode}');
      if (r.request?.url.path.contains('/login') == true) {
        throw const WebSessionException('Session expired');
      }
      return r.body;
    } finally {
      client.close();
    }
  }

  /// Clear stored session and wipe WebView cookies.
  Future<void> signOut() async {
    _redditSession = null;
    _tokenV2 = null;
    _username = null;
    _tokenExpiry = DateTime.fromMillisecondsSinceEpoch(0);
    await store.delete(_kSession);
    await store.delete(_kToken);
    await store.delete(_kUser);
    await clearWebViewCookies();
    notifyListeners();
  }
}

class WebSessionException implements Exception {
  final String message;
  const WebSessionException(this.message);
  @override
  String toString() => message;
}

/// Opens Reddit's own login page inside a themed, native-feeling in-app WebView
/// (progress bar, back, Classic login toggle, and close). Returns true on sign-in.
Future<bool> showRedditLogin(BuildContext context, {bool classic = false}) async {
  String? errorMessage;
  try {
    final res = await _cookieChannel.invokeMethod<Object?>('openRedditLogin', {
      'userAgent': browserUserAgent,
      'initialUrl': classic ? 'https://old.reddit.com/login' : 'https://www.reddit.com/login/',
    });
    if (res == null) return false;

    String? rawCookies;
    if (res is Map) {
      final status = (res['status'] ?? '').toString();
      if (status == 'cancelled') return false;
      if (status == 'error') {
        errorMessage = (res['message'] ?? 'Sign-in could not be completed.').toString();
      } else {
        rawCookies = res['cookies']?.toString();
      }
    } else if (res is String) {
      rawCookies = res;
    }

    if (rawCookies != null && rawCookies.isNotEmpty) {
      final cookies = RedditWebSession.parseCookieHeader(rawCookies);
      final saved = await RedditWebSession.i.saveFromCookies(cookies);
      if (saved) {
        // Brief non-blocking wait so the snackbar can greet u/<name> when /api/v1/me is fast.
        if (RedditWebSession.i.username == null) {
          try {
            await RedditWebSession.i.fetchUsername().timeout(const Duration(milliseconds: 1500));
          } catch (_) {}
        }
        if (context.mounted) {
          final u = RedditWebSession.i.username;
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(u != null && u.isNotEmpty ? 'Signed in as u/$u' : 'Signed in to Reddit'),
          ));
        }
        return true;
      }
      errorMessage = 'Reddit did not return a signed-in session cookie. Try Classic login or Import session.';
    }
  } catch (e) {
    errorMessage = 'Sign-in failed: $e';
  }

  if (errorMessage != null && context.mounted) {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Sign-in did not complete'),
        content: Text(errorMessage!),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'cancel'), child: const Text('Close')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'import'), child: const Text('Import session')),
          if (!classic)
            FilledButton(onPressed: () => Navigator.pop(ctx, 'classic'), child: const Text('Classic login')),
        ],
      ),
    );
    if (!context.mounted) return false;
    if (action == 'classic') return showRedditLogin(context, classic: true);
    if (action == 'import') return showImportSessionDialog(context);
  }
  return false;
}

/// Last-resort dialog to paste a Reddit session cookie (reddit_session or token_v2).
Future<bool> showImportSessionDialog(BuildContext context) async {
  final ctrl = TextEditingController();
  String? err;
  final saved = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: const Text('Import Reddit session'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'If Reddit blocks the in-app login on your network, paste a reddit_session or token_v2 cookie from your browser.',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                maxLines: 3,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: 'Session cookie',
                  hintText: 'reddit_session=... or token_v2=...',
                  errorText: err,
                  border: const OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              final ok = await RedditWebSession.i.importSessionString(ctrl.text);
              if (ok) {
                if (ctx.mounted) Navigator.pop(ctx, true);
              } else {
                setState(() => err = 'Could not read a signed-in reddit_session or token_v2 cookie.');
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
  ctrl.dispose();
  return saved == true;
}
