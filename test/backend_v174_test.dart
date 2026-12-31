import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/backend/adaptive_loop.dart';
import 'package:hobee/backend/reddit_routes.dart';
import 'package:hobee/backend/webview_fetcher.dart';
import 'package:hobee/public_sources.dart';
import 'package:hobee/web_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String _fakeJwt(String sub) {
  final h = base64Url.encode(utf8.encode('{"alg":"HS256","typ":"JWT"}')).replaceAll('=', '');
  final p = base64Url.encode(utf8.encode('{"sub":"$sub","logged_in":true,"exp":2000000000}')).replaceAll('=', '');
  return '$h.$p.sig';
}

void main() {
  group('Hobee 1.7.4 WebViewFetcher', () {
    setUp(() {
      WebViewFetcher.i.clearCache();
      WebViewFetcher.i.platformFetch = null;
    });

    tearDown(() {
      WebViewFetcher.i.platformFetch = null;
      WebViewFetcher.i.clearCache();
    });

    test('parseShredditHtml extracts posts, media, and author from shreddit-post elements', () {
      const html = '''
      <html><body>
        <shreddit-post
          id="t3_abc123"
          permalink="/r/pics/comments/abc123/sunset_over_lake/"
          post-title="Sunset &amp; Lake"
          author="Used_Product_3520"
          subreddit-prefixed-name="r/pics"
          content-href="https://i.redd.it/sunset123.jpg"
          score="42"
          comment-count="7"
          created-timestamp="2026-12-30T10:00:00.000+0000"
        ></shreddit-post>
        <shreddit-post
          id="t3_vid456"
          permalink="/r/videos/comments/vid456/cool_clip/"
          post-title="Cool Clip"
          subreddit-prefixed-name="r/videos"
          content-href="https://v.redd.it/clip999"
          score="15"
          comment-count="2"
        ></shreddit-post>
      </body></html>
      ''';

      final parsed = WebViewFetcher.parseShredditHtml(html, fallbackAuthor: 'Used_Product_3520');
      final posts = parsed.posts;
      expect(posts, hasLength(2));
      expect(posts[0].id, 'abc123');
      expect(posts[0].title, 'Sunset & Lake');
      expect(posts[0].author, 'Used_Product_3520');
      expect(posts[0].subreddit, 'pics');
      expect(posts[0].raw['url'], 'https://i.redd.it/sunset123.jpg');
      expect(posts[0].raw['score'], 42);
      expect(posts[0].raw['num_comments'], 7);

      expect(posts[1].id, 'vid456');
      expect(posts[1].author, 'Used_Product_3520');
      expect(posts[1].raw['is_video'], isTrue);
      expect(posts[1].raw['secure_media']['reddit_video']['hls_url'], 'https://v.redd.it/clip999/HLSPlaylist.m3u8');
    });

    test('fetchListing uses same-origin JSON and caches results', () async {
      var calls = 0;
      WebViewFetcher.i.platformFetch = (jsonUrl, pageUrl) async {
        calls++;
        return {
          'kind': 'json',
          'status': 200,
          'body': jsonEncode({
            'data': {
              'after': 't3_next1',
              'children': [
                {
                  'kind': 't3',
                  'data': {
                    'id': 'p1',
                    'title': 'Live From WebView',
                    'author': 'Used_Product_3520',
                    'subreddit': 'pics',
                    'url': 'https://i.redd.it/p1.jpg',
                    'created_utc': 1767000000,
                  }
                }
              ]
            }
          }),
        };
      };

      final first = await WebViewFetcher.i.fetchListing(path: '/user/Used_Product_3520/submitted');
      expect(first.posts, hasLength(1));
      expect(first.posts.first.title, 'Live From WebView');
      expect(first.after, 't3_next1');
      expect(calls, 1);

      // Second call hits 60s cache
      final second = await WebViewFetcher.i.fetchListing(path: '/user/Used_Product_3520/submitted');
      expect(second.posts, hasLength(1));
      expect(calls, 1);

      // clearCache forces a fresh fetch
      WebViewFetcher.i.clearCache();
      await WebViewFetcher.i.fetchListing(path: '/user/Used_Product_3520/submitted');
      expect(calls, 2);
    });

    test('fetchListing falls back to shreddit HTML when JSON is blocked', () async {
      WebViewFetcher.i.platformFetch = (jsonUrl, pageUrl) async {
        return {
          'kind': 'shreddit_html',
          'status': 200,
          'body':
              '<shreddit-post id="t3_h99" permalink="/r/art/comments/h99/sketch/" post-title="Sketch" author="Used_Product_3520" subreddit-prefixed-name="r/art" content-href="https://i.redd.it/sketch.png"></shreddit-post>',
        };
      };

      final res = await WebViewFetcher.i.fetchListing(path: '/user/Used_Product_3520/submitted');
      expect(res.posts, hasLength(1));
      expect(res.posts.first.id, 'h99');
      expect(res.posts.first.title, 'Sketch');
    });
  });

  group('Hobee 1.7.4 AdaptiveLoop & Diagnostics', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await AdaptiveLoop.i.reset();
    });

    test('primary routes keep a minimum exploration floor after repeated failures', () {
      for (var i = 0; i < 10; i++) {
        AdaptiveLoop.i.recordRoute(routeId: 'signed_in_oauth', ok: false, latencyMs: 500, error: 'HTTP 403');
        AdaptiveLoop.i.recordRoute(routeId: 'webview_reddit', ok: false, latencyMs: 800, error: 'HTTP 403');
      }
      expect(AdaptiveLoop.i.telemetryFor('signed_in_oauth').score(), greaterThanOrEqualTo(0.25));
      expect(AdaptiveLoop.i.telemetryFor('webview_reddit').score(), greaterThanOrEqualTo(0.25));

      final report = AdaptiveLoop.i.formatDiagnosticsReport();
      expect(report, contains('Hobee Backend Diagnostics'));
      expect(report, contains('signed_in_oauth'));
      expect(report, contains('HTTP 403'));

      // clearPenalties restores routes immediately
      AdaptiveLoop.i.clearPenalties();
      expect(AdaptiveLoop.i.telemetryFor('signed_in_oauth').score(), greaterThan(0.5));
    });
  });

  group('Hobee 1.7.4 RouteSelector, RSS backoff & 403 token refresh', () {
    test('default RouteSelector includes webview_reddit in canonical order', () {
      final sel = buildDefaultRouteSelector();
      final ids = sel.routes.map((r) => r.id).toList();
      expect(ids, containsAllInOrder(['signed_in_oauth', 'signed_in_www', 'webview_reddit', 'guest_oauth', 'redlib', 'rss']));
    });

    test('RedditRss backoff respects Retry-After and clears on clearCooldown', () {
      RedditRss.clearCooldown();
      expect(RedditRss.isBackedOff, isFalse);
      RedditRss.backoff(const Duration(seconds: 90));
      expect(RedditRss.isBackedOff, isTrue);
      RedditRss.clearCooldown();
      expect(RedditRss.isBackedOff, isFalse);
    });

    test('RedditWebSession refreshes token_v2 on 403 and retries oauth.reddit.com once', () async {
      final oldTok = _fakeJwt('t2_old');
      final newTok = _fakeJwt('t2_new');
      var oauthCalls = 0;
      var refreshCalls = 0;

      RedditWebSession.i.clientFactory = () => MockClient((req) async {
            if (req.url.host == 'oauth.reddit.com' && req.url.path.contains('Used_Product_3520')) {
              oauthCalls++;
              if (oauthCalls == 1) {
                return http.Response('{"message":"Forbidden"}', 403);
              }
              expect(req.headers['authorization'], 'Bearer $newTok');
              return http.Response(jsonEncode({'data': {'children': []}}), 200);
            }
            if (req.url.host == 'www.reddit.com') {
              refreshCalls++;
              return http.Response('', 200, headers: {'set-cookie': 'token_v2=$newTok; Path=/; Secure'});
            }
            return http.Response('', 200);
          });

      final mem = <String, String>{};
      RedditWebSession.i.store = _MemStore(mem);
      RedditWebSession.i.clearWebViewCookies = () async {};
      try {
        await RedditWebSession.i.saveFromCookies({'reddit_session': 'abc', 'token_v2': oldTok});
        final json = await RedditWebSession.i.getOAuthJson('/user/Used_Product_3520/submitted');
        expect(json['data'], isA<Map>());
        expect(oauthCalls, 2);
        expect(refreshCalls, greaterThanOrEqualTo(1));
      } finally {
        await RedditWebSession.i.signOut();
        RedditWebSession.i.clientFactory = http.Client.new;
      }
    });
  });
}

class _MemStore implements SessionStore {
  final Map<String, String> m;
  _MemStore(this.m);
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}
