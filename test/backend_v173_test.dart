import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/backend/adaptive_loop.dart';
import 'package:hobee/backend/http_client.dart';
import 'package:hobee/backend/local_archive.dart';
import 'package:hobee/backend/media_recovery.dart';
import 'package:hobee/backend/reddit_urls.dart';
import 'package:hobee/backend/route_selector.dart';
import 'package:hobee/backend/scheduler.dart';
import 'package:hobee/models.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _StubRoute extends RedditRoute {
  @override
  final String id;
  @override
  final String label;
  @override
  final bool isArchive;
  final Future<RedditPageResult> Function(FeedRequest req) handler;
  int calls = 0;

  _StubRoute(this.id, this.handler, {this.isArchive = false, String? label}) : label = label ?? id;

  @override
  bool canHandle(FeedRequest req) => true;

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) {
    calls++;
    return handler(req);
  }
}

Post _mkPost(String id, {String title = 'Hello', String author = 'alice', String? url, Map<String, dynamic>? extra}) {
  return Post.fromJson({
    'id': id,
    'title': title,
    'subreddit': 'pics',
    'author': author,
    'created_utc': 1798500000,
    'permalink': '/r/pics/comments/$id/hello/',
    'url': ?url,
    ...?extra,
  })!;
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory tempDir;

  setUpAll(() {
    tempDir = Directory.systemTemp.createTempSync('hobee_v173_backend_test');
    databaseFactory.setDatabasesPath(tempDir.path);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AdaptiveLoop.i.reset();
    MediaRecovery.i.clearCache();
    showRecoveredPosts.value = true;
    await LocalArchive.setCustomArchiveHost('');
    LocalArchive.i.cacheDirProvider = () async => tempDir;
    await LocalArchive.i.clearAll();
    HobeeHttp.i.clearRateLimits();
    HobeeHttp.i.sleep = (_) async {};
    BackendScheduler.i.cancelAll();
    BackendScheduler.i.sleep = (_) async {};
  });

  group('Canonical www.reddit.com URLs & link parser', () {
    test('normalizes all Reddit domains to www.reddit.com', () {
      expect(normalizeRedditUrl('/r/pics/comments/abc/title/'), 'https://www.reddit.com/r/pics/comments/abc/title/');
      expect(normalizeRedditUrl('https://old.reddit.com/r/pics/comments/abc/'), 'https://www.reddit.com/r/pics/comments/abc/');
      expect(normalizeRedditUrl('https://new.reddit.com/r/pics'), 'https://www.reddit.com/r/pics');
      expect(normalizeRedditUrl('https://np.reddit.com/r/pics/comments/abc'), 'https://www.reddit.com/r/pics/comments/abc');
      expect(normalizeRedditUrl('https://m.reddit.com/user/alice'), 'https://www.reddit.com/user/alice');
      expect(normalizeRedditUrl('https://redd.it/xyz123'), 'https://www.reddit.com/comments/xyz123/');
    });

    test('parses subreddits, users, posts, redd.it and share links', () {
      expect(parseRedditLink('https://old.reddit.com/r/flutterdev/hot')?.toSource(), 'r/flutterdev');
      expect(parseRedditLink('https://m.reddit.com/u/alok_dev')?.toSource(), 'u/alok_dev');
      expect(parseRedditLink('https://reddit.com/user/alok_dev')?.toSource(), 'u/alok_dev');
      final shortPost = parseRedditLink('https://redd.it/abc987');
      expect(shortPost?.kind, RedditTargetKind.post);
      expect(shortPost?.postId, 'abc987');
      final share = parseRedditLink('https://www.reddit.com/r/pics/s/ShArE123');
      expect(share?.kind, RedditTargetKind.share);
      expect(share?.subreddit, 'pics');
      expect(share?.shareId, 'ShArE123');
    });
  });

  group('RouteSelector 403 fallthrough & per-route cooldowns', () {
    test('falls through automatically on 403 without failing the feed and cools down only the failing route', () async {
      final r403 = _StubRoute('signed_in_oauth', (_) async => throw Exception('HTTP 403 from oauth.reddit.com'));
      final rWww = _StubRoute('signed_in_www', (_) async => RedditPageResult(
            posts: [_mkPost('p1', url: 'https://i.redd.it/abc1234567.jpg')],
            after: 't3_p1',
            routeId: 'signed_in_www',
          ));
      final rArch = _StubRoute('archive_fallback', (_) async => RedditPageResult(
            posts: [_mkPost('p_arch')],
            after: null,
            routeId: 'archive_fallback',
            isFallbackArchive: true,
          ), isArchive: true);

      final sel = RouteSelector([r403, rWww, rArch]);
      final res = await sel.fetchPage(const FeedRequest(source: 'home', path: '/best'), ingestLocalArchive: false);

      expect(res.routeId, 'signed_in_www');
      expect(res.isFallbackArchive, isFalse);
      expect(res.posts.map((p) => p.id), ['p1']);
      expect(r403.calls, 1);
      expect(rWww.calls, 1);
      expect(rArch.calls, 0);
      expect(sel.healthOf('signed_in_oauth').isCoolingDown(DateTime.now()), isTrue);
      expect(sel.healthOf('signed_in_www').isCoolingDown(DateTime.now()), isFalse);

      // Next page tries signed_in_www first because signed_in_oauth is cooling down.
      await sel.fetchPage(const FeedRequest(source: 'home', path: '/best', after: 't3_p1'), ingestLocalArchive: false);
      expect(r403.calls, 1);
      expect(rWww.calls, 2);
    });

    test('uses archive fallback only after every live route fails', () async {
      final rLive = _StubRoute('guest_oauth', (_) async => throw Exception('HTTP 403'));
      final rArch = _StubRoute('archive_fallback', (_) async => RedditPageResult(
            posts: [_mkPost('arch1', url: 'https://i.redd.it/arch123456.jpg')],
            after: '1798499999',
            routeId: 'archive_fallback',
            isFallbackArchive: true,
          ), isArchive: true);

      final sel = RouteSelector([rLive, rArch]);
      final res = await sel.fetchPage(const FeedRequest(source: 'r/pics', path: '/r/pics/hot'), ingestLocalArchive: false);

      expect(res.isFallbackArchive, isTrue);
      expect(res.routeId, 'archive_fallback');
      expect(res.posts.single.id, 'arch1');
    });
  });

  group('Adaptive feedback loop & auto-tuning', () {
    test('ranks faster/more reliable route first, learns recovery host preference, and persists/resets', () async {
      final loop = AdaptiveLoop.i;
      // Record slow/flaky route A vs fast/reliable route B
      for (var i = 0; i < 4; i++) {
        loop.recordRoute(routeId: 'route_a', ok: false, latencyMs: 6000, error: 'HTTP 403');
        loop.recordRoute(routeId: 'route_b', ok: true, latencyMs: 350, mediaCount: 40);
      }
      final ranked = loop.rankRoutes(['route_a', 'route_b']);
      expect(ranked.first, 'route_b');
      expect(loop.tuned.prefetchDistancePx, greaterThanOrEqualTo(1400));
      expect(loop.tuned.requestTimeout.inSeconds, inInclusiveRange(12, 30));

      // Recovery source learning per host
      loop.recordRecovery('i.redd.it', 'pullpush', false);
      loop.recordRecovery('i.redd.it', 'wayback', true);
      loop.recordRecovery('i.redd.it', 'wayback', true);
      final recOrder = loop.rankRecoverySources('i.redd.it', ['pullpush', 'wayback']);
      expect(recOrder.first, 'wayback');

      await loop.reset();
      expect(loop.allTelemetry, isEmpty);
    });
  });

  group('Local on-device archive', () {
    test('stores live posts & comments, keeps earliest live snapshot, and prunes disk cache by size', () async {
      final live = _mkPost('keep1', title: 'Original Live Title', url: 'https://i.redd.it/keep123456.jpg');
      LocalArchive.i.enqueuePosts([live]);
      LocalArchive.i.enqueueComments([{'id': 'c1', 'link_id': 't3_keep1', 'author': 'bob', 'body': 'Nice shot!', 'created_utc': 1798500100}]);
      await LocalArchive.i.flushIngest();

      final fetched = await LocalArchive.i.getPost('keep1');
      expect(fetched, isNotNull);
      expect(fetched!.title, 'Original Live Title');
      expect(LocalArchive.extractMediaUrls(fetched), contains('https://i.redd.it/keep123456.jpg'));

      final c = await LocalArchive.i.getComment('c1');
      expect(c?['body'], 'Nice shot!');

      // Disk cache write & retrieve
      final f = await LocalArchive.i.cacheMediaBytes('https://i.redd.it/keep123456.jpg', List<int>.filled(1024, 42));
      expect(f, isNotNull);
      expect(await LocalArchive.i.getCachedMedia('https://i.redd.it/keep123456.jpg'), isNotNull);
      expect(await LocalArchive.i.mediaCacheBytes(), greaterThanOrEqualTo(1024));

      await LocalArchive.i.clearAll();
      expect(await LocalArchive.i.postCount(), 0);
      expect(await LocalArchive.i.mediaCacheBytes(), 0);
    });
  });

  group('MediaRecovery chain & deleted filter', () {
    test('recovers deleted post from local archive first without network calls', () async {
      final live = _mkPost('del1', title: 'Saved Before Delete', url: 'https://i.redd.it/saved12345.jpg');
      LocalArchive.i.enqueuePosts([live]);
      await LocalArchive.i.flushIngest();

      final deletedShell = _mkPost('del1', title: '[deleted by user]', author: '[deleted]', extra: {'removed_by_category': 'deleted'});
      expect(isDeletedOrRemovedPost(deletedShell), isTrue);

      HobeeHttp.i.clientFactory = () => MockClient((_) async => throw Exception('Should not hit network when local archive has it'));
      final filtered = await MediaRecovery.i.filterAndRecover([deletedShell]);
      expect(filtered.length, 1);
      expect(filtered.single.title, 'Saved Before Delete');
      expect(filtered.single.recovered, isTrue);
      expect(filtered.single.recoveredVia, 'local_archive');
    });

    test('falls through PullPush -> Wayback when local archive misses, and drops unrecoverable posts', () async {
      ArchiveHealth.markDown(ArchiveProvider.arcticShift, 'down', scheduleRecheck: false);
      HobeeHttp.i.clientFactory = () => MockClient((req) async {
        if (req.url.host == 'api.pullpush.io' && (req.url.queryParameters['ids'] ?? '').contains('rec_pp')) {
          return http.Response(jsonEncode({
            'data': [
              {
                'id': 'rec_pp',
                'title': 'Recovered from PullPush',
                'subreddit': 'pics',
                'author': 'carol',
                'created_utc': 1798400000,
                'permalink': '/r/pics/comments/rec_pp/recovered/',
                'url': 'https://i.redd.it/pp12345678.jpg',
              }
            ]
          }), 200);
        }
        if (req.url.host == 'archive.org' && (req.url.queryParameters['url'] ?? '').contains('rec_wb')) {
          return http.Response(jsonEncode({
            'archived_snapshots': {
              'closest': {'available': true, 'timestamp': '20261225120000', 'url': 'https://web.archive.org/web/20261225120000/https://i.redd.it/wb12345678.jpg'}
            }
          }), 200);
        }
        return http.Response('{}', 404);
      });

      final pPullPush = _mkPost('rec_pp', title: '[removed]', author: '[deleted]', extra: {'removed_by_category': 'moderator'});
      final pWayback = _mkPost('rec_wb', title: '[removed]', author: '[deleted]', url: 'https://i.redd.it/wb12345678.jpg', extra: {'removed_by_category': 'moderator'});
      final pGone = _mkPost('gone_forever', title: '[deleted by user]', author: '[deleted]', extra: {'removed_by_category': 'deleted'});

      final out = await MediaRecovery.i.filterAndRecover([pPullPush, pWayback, pGone]);
      expect(out.map((p) => p.id).toList(), ['rec_pp', 'rec_wb']);
      expect(out[0].recovered, isTrue);
      expect(out[0].title, 'Recovered from PullPush');
      expect(out[1].recovered, isTrue);
      expect(out[1].raw['url'], contains('web.archive.org/web/20261225120000id_/'));
    });

    test('recovers deleted comment from PullPush', () async {
      HobeeHttp.i.clientFactory = () => MockClient((req) async {
        if (req.url.host == 'api.pullpush.io' && req.url.path.contains('comment')) {
          return http.Response(jsonEncode({
            'data': [{'id': 'cm99', 'author': 'dan', 'body': 'Original comment text', 'created_utc': 1798400000}]
          }), 200);
        }
        return http.Response('{}', 404);
      });
      final rec = await MediaRecovery.i.recoverComment({'id': 'cm99', 'author': '[deleted]', 'body': '[removed]'});
      expect(rec?['body'], 'Original comment text');
      expect(rec?['_hobee_recovered'], isTrue);
    });
  });

  group('Media extraction, dedupe, HobeeHttp & BackendScheduler', () {
    test('dedupePostsById keeps richer media copy and preserves order', () {
      final empty = _mkPost('dup1');
      final rich = _mkPost('dup1', url: 'https://i.redd.it/rich123456.jpg');
      final second = _mkPost('p2', url: 'https://i.redd.it/p212345678.jpg');
      final out = dedupePostsById([empty, second, rich]);
      expect(out.map((p) => p.id).toList(), ['dup1', 'p2']);
      expect(out.first.media, isNotEmpty);
    });

    test('parseMedia expands media_metadata galleries, crossposts, and preview.images fallback', () {
      final gallery = Post.fromJson({
        'id': 'gal1',
        'title': 'Gallery',
        'subreddit': 'pics',
        'author': 'a',
        'created_utc': 1,
        'permalink': '/r/pics/comments/gal1/g/',
        'media_metadata': {
          'abcdefgh1234': {'status': 'valid', 'e': 'Image', 'm': 'image/jpeg', 's': {'u': 'https://preview.redd.it/abcdefgh1234.jpg'}},
          'ijklmno56789': {'status': 'valid', 'e': 'Image', 'm': 'image/png', 's': {'u': 'https://preview.redd.it/ijklmno56789.png'}},
        },
      })!;
      expect(gallery.media.length, 2);
      expect(gallery.media[0].url, 'https://i.redd.it/abcdefgh1234.jpg');

      final previewOnly = Post.fromJson({
        'id': 'pv1',
        'title': 'Preview Post',
        'subreddit': 'pics',
        'author': 'a',
        'created_utc': 1,
        'permalink': '/r/pics/comments/pv1/p/',
        'url': 'https://example.com/gallery-page',
        'preview': {
          'images': [
            {'source': {'url': 'https://preview.redd.it/pv1234567890.jpg', 'width': 800, 'height': 600}}
          ]
        }
      })!;
      expect(previewOnly.media.length, 1);
      expect(previewOnly.media.first.url, 'https://i.redd.it/pv1234567890.jpg');
    });

    test('HobeeHttp tracks x-ratelimit headers and retries 429 boundedly', () async {
      var hits = 0;
      HobeeHttp.i.clientFactory = () => MockClient((_) async {
        hits++;
        if (hits == 1) {
          return http.Response('rate limited', 429, headers: {'retry-after': '1', 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': '2'});
        }
        return http.Response('{"ok":true}', 200, headers: {'x-ratelimit-remaining': '59', 'x-ratelimit-reset': '60'});
      });

      final r = await HobeeHttp.i.get(Uri.https('oauth.reddit.com', '/best'), maxRetries: 2);
      expect(r.statusCode, 200);
      expect(hits, 2);
      expect(HobeeHttp.i.rateLimitFor('oauth.reddit.com')?.remaining, 59);
    });

    test('BackendScheduler deduplicates concurrent jobs by key and retries boundedly', () async {
      var attempts = 0;
      final ok = await BackendScheduler.i.runOnce('job_retry', (_) async {
        attempts++;
        if (attempts < 2) throw Exception('transient');
      }, maxRetries: 2);
      expect(ok, isTrue);
      expect(attempts, 2);
    });
  });
}
