import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Guest (logged-out, no API key) Reddit client using Reddit's anonymous mobile
/// OAuth identity (ported from corenting/eddrit, MIT license) plus the
/// gql-fed.reddit.com persisted-query GraphQL route for post comments.
class GuestReddit {
  static const _oauthClientId = 'ohXpoqrZYub1kg';
  static const _postCommentsGqlHash = '314f29c2494fd78c7844ef2c6b09acb4bef5b37ab50b4ddc01691d6d5c8433f8';

  static const _appVersions = [
    'Version 2026.42.0/Build 2642021',
    'Version 2026.42.0/Build 2642020',
    'Version 2026.41.0/Build 2641081',
    'Version 2026.40.0/Build 2640091',
    'Version 2026.39.1/Build 2639070',
    'Version 2026.38.0/Build 2638050',
  ];

  static const _deviceNames = [
    'Google;Pixel 8',
    'Google;Pixel 9 Pro',
    'samsung;SM-S921B',
    'samsung;SM-A556B',
    'OnePlus;CPH2581',
  ];

  static final _rng = Random();
  static Map<String, String>? _headers;
  static DateTime _expiry = DateTime.fromMillisecondsSinceEpoch(0);
  static Future<Map<String, String>>? _inflight;

  @visibleForTesting
  static http.Client Function() clientFactory = http.Client.new;

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// Clear cached guest token so the next call obtains a fresh device identity.
  static void reset() {
    _headers = null;
    _expiry = DateTime.fromMillisecondsSinceEpoch(0);
    _inflight = null;
  }

  static bool get hasValidToken => _headers != null && now().isBefore(_expiry);

  static String _uuidV4() {
    final b = List<int>.generate(16, (_) => _rng.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    String h(int v) => v.toRadixString(16).padLeft(2, '0');
    return '${h(b[0])}${h(b[1])}${h(b[2])}${h(b[3])}-${h(b[4])}${h(b[5])}-'
        '${h(b[6])}${h(b[7])}-${h(b[8])}${h(b[9])}-'
        '${h(b[10])}${h(b[11])}${h(b[12])}${h(b[13])}${h(b[14])}${h(b[15])}';
  }

  static Future<Map<String, String>> _ensureHeaders({bool force = false}) {
    if (!force && hasValidToken) return Future.value(_headers!);
    if (!force && _inflight != null) return _inflight!;
    final f = _authenticate().whenComplete(() => _inflight = null);
    _inflight = f;
    return f;
  }

  static Future<Map<String, String>> _authenticate() async {
    final uuid = _uuidV4();
    final adId = _uuidV4();
    final appVer = _appVersions[_rng.nextInt(_appVersions.length)];
    final androidVer = 13 + _rng.nextInt(4);
    final qos = (10 + _rng.nextDouble() * 80).toStringAsFixed(3);
    final codecs = _rng.nextBool()
        ? 'available-codecs=video/avc, video/hevc, video/x-vnd.on2.vp9'
        : 'available-codecs=video/avc, video/hevc';

    final common = <String, String>{
      'User-Agent': 'Reddit/$appVer/Android $androidVer',
      'x-reddit-retry': 'attempt=0, max=3',
      'x-reddit-compression': '1',
      'x-reddit-qos': 'down-rate-mbps=$qos',
      'x-reddit-media-codecs': codecs,
      'Client-Vendor-Id': uuid,
      'X-Reddit-Device-Id': uuid,
      'X-Dev-Ad-Id': adId,
      'Device-Name': _deviceNames[_rng.nextInt(_deviceNames.length)],
      'Accept-Language': 'en-US',
      'X-Reddit-Http-QoS': 'GOOD',
    };

    final basic = base64Encode(utf8.encode('$_oauthClientId:'));
    final client = clientFactory();
    try {
      final r = await client
          .post(
            Uri.https('www.reddit.com', '/auth/v2/oauth/access-token/loid'),
            headers: {
              ...common,
              'Authorization': 'Basic $basic',
              'Content-Type': 'application/json; charset=UTF-8',
            },
            body: jsonEncode({
              'scopes': ['*', 'email', 'pii', 'adsread', 'adsedit'],
            }),
          )
          .timeout(const Duration(seconds: 12));
      if (r.statusCode != 200) {
        throw GuestRedditException('guest token HTTP ${r.statusCode}', r.statusCode);
      }
      final j = jsonDecode(r.body);
      if (j is! Map || j['access_token'] is! String) {
        throw GuestRedditException('unexpected guest token response', r.statusCode);
      }
      final token = j['access_token'] as String;
      final expiresIn = (j['expires_in'] is num ? (j['expires_in'] as num).toInt() : 3600).clamp(600, 86400);
      final out = <String, String>{
        ...common,
        'Authorization': 'Bearer $token',
        if (r.headers['x-reddit-loid'] != null) 'x-reddit-loid': r.headers['x-reddit-loid']!,
        if (r.headers['x-reddit-session'] != null) 'x-reddit-session': r.headers['x-reddit-session']!,
      };
      _headers = out;
      _expiry = now().add(Duration(seconds: expiresIn - 300));
      return out;
    } finally {
      client.close();
    }
  }

  /// GET JSON from oauth.reddit.com using the anonymous mobile OAuth identity.
  static Future<Map<String, dynamic>> getJson(
    String path, {
    Map<String, String>? query,
    bool includeOver18 = false,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    final q = <String, String>{
      'raw_json': '1',
      if (includeOver18) 'include_over_18': 'on',
      ...?query,
    };
    for (var attempt = 0; attempt < 2; attempt++) {
      final hdrs = await _ensureHeaders(force: attempt == 1);
      final client = clientFactory();
      try {
        final r = await client
            .get(
              Uri.https('oauth.reddit.com', normalizedPath, q),
              headers: {
                ...hdrs,
                'Accept': 'application/json',
              },
            )
            .timeout(timeout);
        if ((r.statusCode == 401 || r.statusCode == 429) && attempt == 0) {
          reset();
          continue;
        }
        if (r.statusCode != 200) {
          throw GuestRedditException('HTTP ${r.statusCode}', r.statusCode, r.body);
        }
        if ((r.headers['content-type'] ?? '').contains('html') || r.body.trimLeft().startsWith('<')) {
          throw GuestRedditException('HTML block page', 403, r.body);
        }
        final j = jsonDecode(r.body);
        if (j is! Map) throw GuestRedditException('unexpected JSON', r.statusCode, r.body);
        return Map<String, dynamic>.from(j);
      } finally {
        client.close();
      }
    }
    throw GuestRedditException('guest token refresh failed', 401);
  }

  /// Fetch post details + comments via Reddit's gql-fed persisted query (MIT-ported from eddrit).
  static Future<Map<String, dynamic>> getPostCommentsGql(
    String postId, {
    String sort = 'CONFIDENCE',
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final fullId = postId.startsWith('t3_') ? postId : 't3_$postId';
    final hdrs = await _ensureHeaders();
    final client = clientFactory();
    try {
      final r = await client
          .post(
            Uri.https('gql-fed.reddit.com', '/'),
            headers: {
              ...hdrs,
              'Content-Type': 'application/json; charset=UTF-8',
              'Accept': 'application/json',
            },
            body: jsonEncode({
              'id': _postCommentsGqlHash,
              'variables': {
                'postId': fullId,
                'commentSort': sort,
                'includeComments': true,
                'includeCrosspostParent': true,
              },
            }),
          )
          .timeout(timeout);
      if (r.statusCode != 200) {
        throw GuestRedditException('GraphQL HTTP ${r.statusCode}', r.statusCode, r.body);
      }
      if ((r.headers['content-type'] ?? '').contains('html') || r.body.trimLeft().startsWith('<')) {
        throw GuestRedditException('GraphQL HTML block page', 403, r.body);
      }
      final j = jsonDecode(r.body);
      if (j is! Map) throw GuestRedditException('unexpected GraphQL response', r.statusCode, r.body);
      return reshapeGqlPost(Map<String, dynamic>.from(j));
    } finally {
      client.close();
    }
  }

  /// Pure: reshape a gql-fed postInfoById payload into Hobee's standard Reddit JSON post map.
  static Map<String, dynamic> reshapeGqlPost(Map<String, dynamic> payload) {
    final data = payload['data'];
    final post = (data is Map ? data['postInfoById'] : null) as Map?;
    if (post == null) return {'post': null, 'comments': const <Map<String, dynamic>>[]};
    final rawId = '${post['id'] ?? ''}'.replaceFirst('t3_', '');
    final author = (post['authorInfo'] is Map ? post['authorInfo']['name'] : null) ?? '[deleted]';
    final sub = (post['subreddit'] is Map ? post['subreddit']['name'] : null) ?? '';
    final createdIso = '${post['createdAt'] ?? ''}';
    final createdUtc = (DateTime.tryParse(createdIso)?.millisecondsSinceEpoch ?? 0) ~/ 1000;
    final content = post['content'] is Map ? post['content'] as Map : const {};
    final selftext = '${content['markdown'] ?? ''}';
    final media = post['media'] is Map ? post['media'] as Map : const {};
    final url = '${post['url'] ?? ''}';

    final mapped = <String, dynamic>{
      'id': rawId,
      'name': 't3_$rawId',
      'title': '${post['title'] ?? ''}',
      'author': '$author',
      'subreddit': '$sub',
      'permalink': '${post['permalink'] ?? ''}',
      'created_utc': createdUtc,
      'score': (post['score'] is num) ? (post['score'] as num).toInt() : 0,
      'num_comments': (post['commentCount'] is num) ? (post['commentCount'] as num).toInt() : 0,
      'over_18': post['isNsfw'] == true,
      'selftext': selftext,
      'url': url,
      if (post['flair'] is Map && post['flair']['text'] != null) 'link_flair_text': '${post['flair']['text']}',
      '_hobee_live': true,
      '_hobee_src': 'gql',
    };

    final hls = media['hlsUrl'] as String?;
    final dash = media['dashUrl'] as String?;
    if (hls != null || dash != null) {
      mapped['is_video'] = true;
      mapped['secure_media'] = {
        'reddit_video': {
          'hls_url': hls,
          'dash_url': dash,
          'fallback_url': media['fallbackUrl'] ?? url,
        },
      };
    }

    final comments = <Map<String, dynamic>>[];
    final tree = post['commentForest'] is Map ? post['commentForest']['trees'] : null;
    if (tree is List) {
      for (final t in tree) {
        final node = t is Map ? t['node'] : null;
        if (node is! Map) continue;
        final cAuthor = (node['authorInfo'] is Map ? node['authorInfo']['name'] : null) ?? '[deleted]';
        final cContent = node['content'] is Map ? node['content']['markdown'] : '';
        comments.add({
          'id': '${node['id'] ?? ''}'.replaceFirst('t1_', ''),
          'author': '$cAuthor',
          'body': '${cContent ?? ''}',
          'score': (node['score'] is num) ? (node['score'] as num).toInt() : 0,
          'depth': (t['depth'] is num) ? (t['depth'] as num).toInt() : 0,
        });
      }
    }
    return {'post': mapped, 'comments': comments};
  }
}

class GuestRedditException implements Exception {
  final String message;
  final int statusCode;
  final String body;
  const GuestRedditException(this.message, this.statusCode, [this.body = '']);
  @override
  String toString() => message;
}
