import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive_ui.dart';
import 'package:hobee/backend/arctic_shift.dart';
import 'package:hobee/backend/independent_archives.dart';
import 'package:hobee/backend/reddit_routes.dart';
import 'package:hobee/backend/user_oauth.dart';
import 'package:hobee/models.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('Hobee 1.7.5 Full Arctic Shift API Client', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      ArcticShiftClient.i.scheduleBackgroundProbes = false;
      ArcticShiftClient.i.resetHealth();
      ArcticShiftClient.host.value = ArcticShiftClient.defaultHost;
      ArcticShiftClient.i.onRecovered = null;
    });

    tearDown(() {
      ArcticShiftClient.i.clientFactory = http.Client.new;
      ArcticShiftClient.i.stopBackgroundChecks();
      ArcticShiftClient.i.onRecovered = null;
    });

    test('supports posts/ids, comments/ids, search, comments/tree, users, subreddits & media fields', () async {
      final seenPaths = <String>[];
      ArcticShiftClient.i.clientFactory = () => MockClient((req) async {
            seenPaths.add(req.url.path);
            final headers = {'x-ratelimit-remaining': '42', 'x-ratelimit-reset': '10'};
            switch (req.url.path) {
              case '/api/posts/ids':
                expect(req.url.queryParameters['ids'], 'ei30r4,eitwb3');
                return http.Response(
                  jsonEncode({
                    'data': [
                      {
                        'id': 'ei30r4',
                        'subreddit': 'pics',
                        'author': 'alice',
                        'title': 'Mountain View',
                        'created_utc': 1762000000,
                        'permalink': '/r/pics/comments/ei30r4/mountain_view/',
                        'url': 'https://v.redd.it/vid777',
                        'score': 120,
                        'num_comments': 14,
                        'over_18': false,
                        'media_metadata': {'img1': {'s': {'u': 'https://i.redd.it/img1.jpg'}}},
                      }
                    ]
                  }),
                  200,
                  headers: headers,
                );
              case '/api/comments/ids':
                return http.Response(
                  jsonEncode({'data': [{'id': 'dppum98', 'author': 'bob', 'body': 'Nice photo!'}]}),
                  200,
                  headers: headers,
                );
              case '/api/posts/search':
                expect(req.url.queryParameters['subreddit'], 'worldnews');
                expect(req.url.queryParameters['query'], 'climate');
                expect(req.url.queryParameters['after'], '2026-11-01');
                return http.Response(
                  jsonEncode({
                    'data': [
                      {
                        'id': 'p100',
                        'subreddit': 'worldnews',
                        'author': 'reporter',
                        'title': 'Climate summit',
                        'created_utc': 1762500000,
                        'url': 'https://i.redd.it/summit.jpg',
                      }
                    ]
                  }),
                  200,
                  headers: headers,
                );
              case '/api/comments/search':
                return http.Response(
                  jsonEncode({'data': [{'id': 'c1', 'author': 'alice', 'body': 'Great thread'}]}),
                  200,
                  headers: headers,
                );
              case '/api/comments/tree':
                expect(req.url.queryParameters['link_id'], 't3_7cff0b');
                return http.Response(
                  jsonEncode({
                    'data': [
                      {'kind': 't1', 'data': {'id': 'dppum98', 'body': 'Top comment'}},
                      {'kind': 'more', 'data': {'children': ['c2', 'c3']}},
                    ]
                  }),
                  200,
                  headers: headers,
                );
              case '/api/users/search':
                return http.Response(
                  jsonEncode({'data': [{'author': 'alice', 'total_karma': 9900}]}),
                  200,
                  headers: headers,
                );
              case '/api/subreddits/search':
                return http.Response(
                  jsonEncode({'data': [{'display_name': 'pics', 'subscribers': 30000000}]}),
                  200,
                  headers: headers,
                );
              default:
                return http.Response('{"data":[]}', 200, headers: headers);
            }
          });

      final posts = await ArcticShiftClient.i.postsByIds(['t3_ei30r4', 'eitwb3']);
      expect(posts, hasLength(1));
      expect(posts.first['is_video'], isTrue);
      expect(posts.first['is_gallery'], isTrue);
      expect(posts.first['secure_media']['reddit_video']['hls_url'], 'https://v.redd.it/vid777/HLSPlaylist.m3u8');
      expect(ArcticShiftClient.i.rateLimit.remaining, 42);

      final comments = await ArcticShiftClient.i.commentsByIds(['t1_dppum98']);
      expect(comments.first['body'], 'Nice photo!');

      final searched = await ArcticShiftClient.i.searchPosts(subreddit: 'r/worldnews', query: 'climate', after: '2026-11-01');
      expect(searched.first['id'], 'p100');

      final cSearch = await ArcticShiftClient.i.searchComments(author: 'u/alice', linkId: 't3_p100');
      expect(cSearch.first['id'], 'c1');

      final tree = await ArcticShiftClient.i.commentsTree('7cff0b', limit: 100);
      expect(tree, hasLength(2));
      expect(tree[1]['kind'], 'more');

      final u = await ArcticShiftClient.i.userInfo('u/alice');
      expect(u?['total_karma'], 9900);

      final s = await ArcticShiftClient.i.subredditInfo('r/pics');
      expect(s?['subscribers'], 30000000);

      expect(seenPaths, containsAll(['/api/posts/ids', '/api/comments/ids', '/api/posts/search', '/api/comments/search', '/api/comments/tree', '/api/users/search', '/api/subreddits/search']));
    });

    test('detects 301 redirect loop & 500 outages, backs off, and auto-recovers on 200', () async {
      var mode = 301;
      var recoveredCalled = false;
      ArcticShiftClient.i.onRecovered = () => recoveredCalled = true;

      ArcticShiftClient.i.clientFactory = () => MockClient((req) async {
            if (mode == 301) {
              return http.Response('', 301, headers: {'location': req.url.toString()});
            }
            if (mode == 500) {
              return http.Response('{"data":null,"error":"Technical difficulties"}', 500);
            }
            return http.Response(jsonEncode({'data': [{'id': 'ok1'}]}), 200);
          });

      expect(await ArcticShiftClient.i.checkHealth(), isFalse);
      expect(ArcticShiftClient.i.isDown, isTrue);
      expect(ArcticShiftClient.i.consecutiveFailures, 1);

      mode = 500;
      expect(await ArcticShiftClient.i.checkHealth(), isFalse);
      expect(ArcticShiftClient.i.consecutiveFailures, 2);

      // API comes back online -> auto-recovery fires callback
      mode = 200;
      expect(await ArcticShiftClient.i.checkHealth(), isTrue);
      expect(ArcticShiftClient.i.isUp, isTrue);
      expect(ArcticShiftClient.i.consecutiveFailures, 0);
      expect(recoveredCalled, isTrue);
    });

    test('respects HTTP 429 X-RateLimit-Reset header and configurable host', () async {
      await ArcticShiftClient.i.setHost('archive.myhobee.example');
      expect(ArcticShiftClient.host.value, 'https://archive.myhobee.example');

      ArcticShiftClient.i.clientFactory = () => MockClient((req) async {
            expect(req.url.host, 'archive.myhobee.example');
            return http.Response('Too Many Requests', 429, headers: {'x-ratelimit-reset': '45'});
          });

      await expectLater(
        ArcticShiftClient.i.searchPosts(subreddit: 'pics'),
        throwsA(isA<ArcticShiftException>().having((e) => e.statusCode, 'statusCode', 429)),
      );
      // Immediate second call is short-circuited locally by rate-limit window
      await expectLater(
        ArcticShiftClient.i.searchPosts(subreddit: 'pics'),
        throwsA(isA<ArcticShiftException>().having((e) => e.message, 'msg', contains('Rate-limited'))),
      );
    });
  });

  group('Hobee 1.7.5 Optional UserAppOAuth (open-source client techniques)', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      UserAppOAuth.clientId.value = '';
      UserAppOAuth.i.clearToken();
    });

    tearDown(() {
      UserAppOAuth.i.clientFactory = http.Client.new;
      UserAppOAuth.clientId.value = '';
      UserAppOAuth.i.clearToken();
    });

    test('exchanges installed_client token with DO_NOT_TRACK_THIS_DEVICE and tracks ratelimit headers', () async {
      await UserAppOAuth.i.setClientId('my_free_reddit_id');
      expect(UserAppOAuth.i.isConfigured, isTrue);

      var tokenCalls = 0;
      UserAppOAuth.i.clientFactory = () => MockClient((req) async {
            if (req.url.path == '/api/v1/access_token') {
              tokenCalls++;
              expect(req.headers['authorization'], 'Basic ${base64Encode(utf8.encode('my_free_reddit_id:'))}');
              expect(req.body, contains('DO_NOT_TRACK_THIS_DEVICE'));
              return http.Response(jsonEncode({'access_token': 'tok_user_123', 'expires_in': 3600}), 200);
            }
            expect(req.url.host, 'oauth.reddit.com');
            expect(req.headers['authorization'], 'bearer tok_user_123');
            return http.Response(
              jsonEncode({'data': {'children': []}}),
              200,
              headers: {
                'x-ratelimit-remaining': '98.0',
                'x-ratelimit-reset': '540',
                'x-ratelimit-used': '2',
                'x-reddit-loid': 'loid_abc',
              },
            );
          });

      final res = await UserAppOAuth.i.getJson('/r/pics/hot');
      expect(res['data'], isA<Map>());
      expect(tokenCalls, 1);
      expect(UserAppOAuth.i.rateLimitRemaining, 98.0);
      expect(UserAppOAuth.i.rateLimitUsed, 2);

      // Default RouteSelector places user_app_oauth FIRST and includes arctic_shift + wayback_cdx
      final ids = buildDefaultRouteSelector().routes.map((r) => r.id).toList();
      expect(ids.first, 'user_app_oauth');
      expect(ids, containsAll(['arctic_shift', 'wayback_cdx']));
    });
  });

  group('Hobee 1.7.5 Independent Archives & Clean Banner', () {
    tearDown(() {
      IndependentArchives.i.clientFactory = null;
    });

    test('parseWaybackCdxJson rebuilds Post models from archived Reddit URLs', () {
      const cdxJson = '''
      [
        ["timestamp","original","statuscode"],
        ["20261115120000","https://www.reddit.com/r/pics/comments/nov123/autumn_leaves_in_kyoto/","200"],
        ["20261120183000","https://www.reddit.com/r/EarthPorn/comments/nov456/snowy_alps_sunrise/","200"]
      ]
      ''';
      final posts = IndependentArchives.parseWaybackCdxJson(cdxJson, fallbackAuthor: 'Used_Product_3520');
      expect(posts, hasLength(2));
      expect(posts.first.id, 'nov456');
      expect(posts.first.title, 'snowy alps sunrise');
      expect(posts.first.subreddit, 'EarthPorn');
      expect(posts.first.raw['_hobee_source'], 'wayback_cdx');
    });

    test('waybackAvailable & archiveTodaySnapshot parse valid responses cleanly', () async {
      IndependentArchives.i.clientFactory = () => MockClient((req) async {
            if (req.url.host == 'archive.org') {
              return http.Response(
                jsonEncode({
                  'archived_snapshots': {
                    'closest': {
                      'available': true,
                      'status': '200',
                      'timestamp': '20261227084211',
                      'url': 'http://web.archive.org/web/20261227084211/https://i.redd.it/pic99.jpg',
                    }
                  }
                }),
                200,
              );
            }
            if (req.url.host == 'archive.ph') {
              return http.Response(
                jsonEncode({'mementos': {'last': {'uri': 'https://archive.ph/20261220/https://www.reddit.com/r/pics/comments/x1/'}}}),
                200,
              );
            }
            return http.Response('', 404);
          });

      final deleted = Post.fromJson({
        'id': 'x1',
        'title': '[deleted by user]',
        'subreddit': 'pics',
        'author': '[deleted]',
        'permalink': '/r/pics/comments/x1/',
        'url': 'https://i.redd.it/pic99.jpg',
        'removed_by_category': 'deleted',
      })!;

      final rec = await IndependentArchives.i.recoverPostViaWayback(deleted);
      expect(rec, isNotNull);
      expect(rec!.raw['url'], contains('web.archive.org/web/20261227084211id_/https://i.redd.it/pic99.jpg'));

      final ph = await IndependentArchives.i.archiveTodaySnapshot('https://www.reddit.com/r/pics/comments/x1/');
      expect(ph, contains('archive.ph/20261220/'));
    });

    testWidgets('LiveBlockedNote shows clean one-line message when all archives are down', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LiveBlockedNote(
              newest: null,
              detail: 'Very long technical stack of errors that should not flood the banner',
            ),
          ),
        ),
      );
      expect(find.textContaining('Live Reddit and public archives are temporarily unavailable'), findsOneWidget);
      expect(find.textContaining('Very long technical stack'), findsNothing);
    });
  });
}
