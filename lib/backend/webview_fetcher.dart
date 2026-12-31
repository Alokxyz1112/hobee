import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models.dart';
import '../web_session.dart';
import 'reddit_urls.dart';

const _wvChannel = MethodChannel('hobee/cookies');

class WebViewFetchException implements Exception {
  final int statusCode;
  final String message;
  const WebViewFetchException(this.statusCode, this.message);
  @override
  String toString() => 'WebView HTTP $statusCode: $message';
}

class _CachedPage {
  final List<Post> posts;
  final String? after;
  final DateTime expiresAt;
  const _CachedPage(this.posts, this.after, this.expiresAt);
}

/// Hidden Android WebView fetcher using the real Chromium engine and shared
/// Reddit sign-in cookie jar. Tries same-origin fetch() for .json first, then
/// falls back to parsing rendered `<shreddit-post>` elements on www.reddit.com.
class WebViewFetcher {
  static final WebViewFetcher i = WebViewFetcher._();
  WebViewFetcher._();

  final Map<String, _CachedPage> _cache = {};
  Future<void> _serial = Future.value();

  @visibleForTesting
  Future<Map<String, dynamic>?> Function(String jsonUrl, String pageUrl)? platformFetch;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  void clearCache() => _cache.clear();

  /// Fetch a Reddit listing (home, subreddit, user profile, search) through the
  /// pooled hidden Android WebView with caching and serialized execution.
  Future<({List<Post> posts, String? after})> fetchListing({
    required String path,
    Map<String, String> query = const {},
    String? fallbackAuthor,
    Duration cacheTtl = const Duration(seconds: 60),
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final normPath = path.startsWith('/') ? path : '/$path';
    final jsonPath = normPath.endsWith('.json') || normPath.startsWith('/api/') ? normPath : '$normPath.json';
    final jsonUri = Uri.https(canonicalRedditHost, jsonPath, {'raw_json': '1', ...query});
    final pagePath = normPath.endsWith('.json') ? normPath.substring(0, normPath.length - 5) : normPath;
    final pageUri = Uri.https(canonicalRedditHost, pagePath.isEmpty ? '/' : pagePath, query);
    final cacheKey = jsonUri.toString();

    if (platformFetch == null && (kIsWeb || !Platform.isAndroid)) {
      throw const WebViewFetchException(0, 'WebView fetcher only available on Android');
    }

    final hit = _cache[cacheKey];
    if (hit != null && now().isBefore(hit.expiresAt)) {
      return (posts: hit.posts, after: hit.after);
    }

    // Serialize Dart callers so the WebView never hammers Reddit concurrently.
    final done = Completer<({List<Post> posts, String? after})>();
    final prev = _serial;
    _serial = prev.catchError((_) {}).then((_) async {
      try {
        final raw = platformFetch != null
            ? await platformFetch!(jsonUri.toString(), pageUri.toString())
            : await _invokeNative(jsonUri.toString(), pageUri.toString(), timeout);
        if (raw == null) {
          throw const WebViewFetchException(0, 'WebView unavailable');
        }
        final status = (raw['status'] as num?)?.toInt() ?? 0;
        final kind = (raw['kind'] ?? '').toString();
        final body = (raw['body'] ?? '').toString();

        if (kind == 'json' && status == 200) {
          final decoded = jsonDecode(body);
          if (decoded is Map) {
            final data = decoded['data'];
            if (data is Map && data['children'] is List) {
              final posts = (data['children'] as List)
                  .where((c) => c is Map && c['kind'] == 't3' && c['data'] is Map)
                  .map((c) => Post.fromJson(Map<String, dynamic>.from(c['data'] as Map)))
                  .whereType<Post>()
                  .toList();
              final after = data['after'] is String && (data['after'] as String).isNotEmpty ? data['after'] as String : null;
              _cache[cacheKey] = _CachedPage(posts, after, now().add(cacheTtl));
              done.complete((posts: posts, after: after));
              return;
            }
          }
          throw const WebViewFetchException(500, 'Unexpected JSON listing from WebView');
        }

        if (kind == 'shreddit_html' && status == 200 && body.isNotEmpty) {
          final parsed = parseShredditHtml(body, fallbackAuthor: fallbackAuthor);
          if (parsed.posts.isNotEmpty) {
            _cache[cacheKey] = _CachedPage(parsed.posts, parsed.after, now().add(cacheTtl));
            done.complete(parsed);
            return;
          }
          throw const WebViewFetchException(404, 'No shreddit-post elements parsed');
        }

        throw WebViewFetchException(status, body.isNotEmpty ? body : 'WebView request failed');
      } catch (e, s) {
        done.completeError(e, s);
      }
    });
    return done.future;
  }

  Future<Map<String, dynamic>?> _invokeNative(String jsonUrl, String pageUrl, Duration timeout) async {
    try {
      final res = await _wvChannel.invokeMethod<Object?>('webViewFetch', {
        'jsonUrl': jsonUrl,
        'pageUrl': pageUrl,
        'userAgent': browserUserAgent,
        'timeoutMs': timeout.inMilliseconds,
      }).timeout(timeout + const Duration(seconds: 2));
      if (res is Map) return Map<String, dynamic>.from(res);
    } catch (_) {}
    return null;
  }

  /// Pure: parses `<shreddit-post ...>` HTML elements from www.reddit.com into native Hobee Post models.
  static ({List<Post> posts, String? after}) parseShredditHtml(String html, {String? fallbackAuthor}) {
    final posts = <Post>[];
    final tagRe = RegExp(r'<shreddit-post\b([^>]*)>([\s\S]*?)</shreddit-post>', caseSensitive: false);
    final attrRe = RegExp(r'([a-zA-Z0-9_-]+)="([^"]*)"');

    for (final m in tagRe.allMatches(html)) {
      final attrStr = m.group(1) ?? '';
      final inner = m.group(2) ?? '';
      final attrs = <String, String>{};
      for (final am in attrRe.allMatches(attrStr)) {
        attrs[am.group(1)!.toLowerCase()] = unesc(am.group(2)!);
      }

      final rawId = (attrs['id'] ?? '').replaceFirst(RegExp(r'^t3_'), '').trim();
      final title = (attrs['post-title'] ?? '').trim();
      if (rawId.isEmpty || title.isEmpty) continue;

      final subPrefixed = attrs['subreddit-prefixed-name'] ?? '';
      final subreddit = subPrefixed.replaceFirst(RegExp(r'^r/'), '').trim();
      final author = (attrs['author'] ?? fallbackAuthor ?? '').replaceFirst(RegExp(r'^u/'), '').trim();
      final permalink = attrs['permalink'] ?? '/r/$subreddit/comments/$rawId/';
      final contentHref = attrs['content-href'] ?? '';
      final score = int.tryParse(attrs['score'] ?? '') ?? 0;
      final numComments = int.tryParse(attrs['comment-count'] ?? '') ?? 0;
      final over18 = attrs.containsKey('nsfw') && attrs['nsfw'] != 'false';
      final postType = (attrs['post-type'] ?? '').toLowerCase();

      var createdSec = 0;
      final tsStr = attrs['created-timestamp'] ?? '';
      if (tsStr.isNotEmpty) {
        final dt = DateTime.tryParse(tsStr);
        if (dt != null) createdSec = dt.millisecondsSinceEpoch ~/ 1000;
      }

      // Extract best media / thumbnail URL from content-href or inner HTML tags.
      var mediaUrl = contentHref;
      String? thumb;
      final imgMatch = RegExp(r'src="(https?://(?:i|preview)\.redd\.it/[^"]+)"', caseSensitive: false).firstMatch(inner);
      if (imgMatch != null) {
        thumb = unesc(imgMatch.group(1)!);
        if (mediaUrl.isEmpty || mediaUrl.contains('reddit.com/r/')) mediaUrl = thumb;
      }
      final vidMatch = RegExp(r'https?://v\.redd\.it/([A-Za-z0-9]+)', caseSensitive: false).firstMatch('$contentHref $inner');

      final raw = <String, dynamic>{
        'id': rawId,
        'name': 't3_$rawId',
        'title': title,
        'subreddit': subreddit,
        'author': author,
        'permalink': permalink,
        'created_utc': createdSec,
        'score': score,
        'num_comments': numComments,
        'over_18': over18,
        'url': mediaUrl.isNotEmpty ? mediaUrl : normalizeRedditUrl(permalink),
        'url_overridden_by_dest': mediaUrl,
        '_hobee_live': true,
      };
      if (thumb != null && thumb.isNotEmpty) {
        raw['thumbnail'] = thumb;
        raw['preview'] = {
          'images': [
            {
              'source': {'url': thumb, 'width': 800, 'height': 600},
              'resolutions': [],
            }
          ]
        };
      }
      if (vidMatch != null || postType == 'video') {
        raw['is_video'] = true;
        raw['post_hint'] = 'hosted:video';
        final vidId = vidMatch?.group(1);
        if (vidId != null) {
          raw['secure_media'] = {
            'reddit_video': {
              'fallback_url': 'https://v.redd.it/$vidId/DASH_720.mp4',
              'hls_url': 'https://v.redd.it/$vidId/HLSPlaylist.m3u8',
            }
          };
        }
      }
      final post = Post.fromJson(raw);
      if (post != null) posts.add(post);
    }

    final after = posts.isNotEmpty ? 't3_${posts.last.id}' : null;
    return (posts: posts, after: after);
  }
}
