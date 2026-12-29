import 'dart:convert';
import 'dart:io';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:hobee/api.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/main.dart';
import 'package:hobee/archive_ui.dart';
import 'package:hobee/download.dart';
import 'package:hobee/embeds.dart';
import 'package:hobee/guest_reddit.dart';
import 'package:hobee/models.dart';
import 'package:hobee/player.dart';
import 'package:hobee/public_sources.dart';
import 'package:hobee/web_session.dart';

class _MemStore implements SessionStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

String _fakeJwt(int expSeconds) {
  final h = base64Url.encode(utf8.encode('{"alg":"RS256"}'));
  final p = base64Url.encode(utf8.encode('{"exp":$expSeconds,"sub":"t2_abc"}'));
  return '$h.$p.sig';
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  setUpAll(() => databaseFactory.setDatabasesPath(Directory.systemTemp.createTempSync('hobee_v172_test').path));
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GuestReddit (eddrit MIT port)', () {
    tearDown(() {
      GuestReddit.reset();
      GuestReddit.clientFactory = http.Client.new;
      GuestReddit.now = DateTime.now;
    });

    test('fetches anonymous LOID token and queries oauth.reddit.com with Android headers', () async {
      var authCalls = 0;
      GuestReddit.clientFactory = () => MockClient((req) async {
            if (req.url.path == '/auth/v2/oauth/access-token/loid') {
              authCalls++;
              expect(req.headers['Authorization'], startsWith('Basic '));
              expect(req.headers['User-Agent'], startsWith('Reddit/Version 2026.'));
              return http.Response(
                jsonEncode({'access_token': 'guest_tok_1', 'expires_in': 3600}),
                200,
                headers: {'x-reddit-loid': 'loid_xyz', 'x-reddit-session': 'sess_xyz'},
              );
            }
            if (req.url.host == 'oauth.reddit.com') {
              expect(req.headers['Authorization'], 'Bearer guest_tok_1');
              expect(req.headers['x-reddit-loid'], 'loid_xyz');
              if (req.url.path == '/r/pics/hot.json') expect(req.url.queryParameters['include_over_18'], 'on');
              return http.Response(
                jsonEncode({
                  'kind': 'Listing',
                  'data': {
                    'children': [
                      {'kind': 't3', 'data': {'id': 'p1', 'title': 'Live Post'}}
                    ],
                    'after': 't3_p1',
                  }
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            return http.Response('not found', 404);
          });

      final j = await GuestReddit.getJson('/r/pics/hot.json', includeOver18: true);
      expect(authCalls, 1);
      expect(GuestReddit.hasValidToken, isTrue);
      expect((j['data']['children'] as List).length, 1);

      // Second call reuses cached token
      await GuestReddit.getJson('/r/pics/new.json');
      expect(authCalls, 1);
    });

    test('reshapes gql-fed postInfoById into Hobee Post + comments', () {
      final reshaped = GuestReddit.reshapeGqlPost({
        'data': {
          'postInfoById': {
            'id': 't3_gql1',
            'title': 'GraphQL Video Post',
            'authorInfo': {'name': 'alice'},
            'subreddit': {'name': 'videos'},
            'permalink': '/r/videos/comments/gql1/graphql_video/',
            'createdAt': '2026-12-28T10:00:00Z',
            'score': 420,
            'commentCount': 12,
            'isNsfw': true,
            'flair': {'text': 'OC'},
            'content': {'markdown': 'Hello **world**'},
            'url': 'https://v.redd.it/abc123',
            'media': {
              'hlsUrl': 'https://v.redd.it/abc123/HLSPlaylist.m3u8',
              'dashUrl': 'https://v.redd.it/abc123/DASHPlaylist.mpd',
              'fallbackUrl': 'https://v.redd.it/abc123/DASH_720.mp4',
            },
            'commentForest': {
              'trees': [
                {
                  'depth': 0,
                  'node': {
                    'id': 't1_c1',
                    'authorInfo': {'name': 'bob'},
                    'content': {'markdown': 'Nice video!'},
                    'score': 15,
                  },
                }
              ],
            },
          }
        }
      });

      final postMap = reshaped['post'] as Map<String, dynamic>;
      final post = Post.fromJson(postMap)!;
      expect(post.id, 'gql1');
      expect(post.author, 'alice');
      expect(post.subreddit, 'videos');
      expect(post.raw['over_18'], isTrue);
      expect(post.raw['link_flair_text'], 'OC');
      expect(post.media.single.type, MediaType.video);
      expect(post.media.single.hls, 'https://v.redd.it/abc123/HLSPlaylist.m3u8');
      expect((reshaped['comments'] as List).single['body'], 'Nice video!');
    });
  });

  group('RedditWebSession (indirect login)', () {
    late _MemStore store;
    var cookiesCleared = 0;

    setUp(() {
      store = _MemStore();
      cookiesCleared = 0;
      RedditWebSession.i.store = store;
      RedditWebSession.i.clearWebViewCookies = () async {
        cookiesCleared++;
      };
      RedditWebSession.i.now = () => DateTime.fromMillisecondsSinceEpoch(1800000000 * 1000);
    });

    tearDown(() async {
      await RedditWebSession.i.signOut();
      RedditWebSession.i.clientFactory = http.Client.new;
      RedditWebSession.i.now = DateTime.now;
    });

    test('parses cookies, decodes JWT expiry, refreshes expired token_v2, falls back to old.reddit, and signs out cleanly', () async {
      final expiredJwt = _fakeJwt(1799999000);
      final freshJwt = _fakeJwt(1800050000);
      var refreshed = false;
      var oldRedditHit = false;

      RedditWebSession.i.clientFactory = () => MockClient((req) async {
            if (req.method == 'HEAD' && req.url.host == 'www.reddit.com') {
              refreshed = true;
              return http.Response('', 200, headers: {
                'set-cookie': 'token_v2=$freshJwt; Path=/; HttpOnly, reddit_session=sess_new; Path=/; HttpOnly',
              });
            }
            if (req.url.host == 'oauth.reddit.com' && req.url.path == '/api/v1/me') {
              return http.Response(jsonEncode({'name': 'alok_test'}), 200, headers: {'content-type': 'application/json'});
            }
            if (req.url.host == 'oauth.reddit.com' && req.url.path == '/r/pics/hot') {
              return http.Response('<html>blocked</html>', 403, headers: {'content-type': 'text/html'});
            }
            if (req.url.host == 'old.reddit.com' && req.url.path == '/r/pics/hot.json') {
              oldRedditHit = true;
              expect(req.headers['Cookie'], contains('reddit_session=sess_new'));
              expect(req.headers['Cookie'], contains('over18=1'));
              return http.Response(jsonEncode({'kind': 'Listing', 'data': {'children': []}}), 200,
                  headers: {'content-type': 'application/json'});
            }
            return http.Response('not found', 404);
          });

      final parsed = RedditWebSession.parseCookieHeader('reddit_session=sess_old; token_v2=$expiredJwt; loid=abc');
      expect(parsed['reddit_session'], 'sess_old');
      expect(RedditWebSession.jwtExpiry(freshJwt), isNotNull);

      final saved = await RedditWebSession.i.saveFromCookies(parsed);
      expect(saved, isTrue);
      await RedditWebSession.i.fetchUsername();
      expect(refreshed, isTrue);
      expect(RedditWebSession.i.signedIn, isTrue);
      expect(RedditWebSession.i.username, 'alok_test');

      // oauth 403 gracefully falls back to old.reddit.com with cookies + over18=1
      final listing = await RedditWebSession.i.getJson('/r/pics/hot', includeOver18: true);
      expect(oldRedditHit, isTrue);
      expect(listing['kind'], 'Listing');

      // Sign out wipes secure storage and WebView cookies
      await RedditWebSession.i.signOut();
      expect(RedditWebSession.i.signedIn, isFalse);
      expect(RedditWebSession.i.username, isNull);
      expect(store.data, isEmpty);
      expect(cookiesCleared, 1);
    });
  });

  group('Web-to-app parsers (Redlib, OldRedditHtml, RSS, instance discovery)', () {
    test('Redlib.parse unproxies full-res images, galleries, HLS videos, flair, score, selftext and over_18', () {
      const sampleHtml = '''
<div id="posts">
  <div class="post post_nsfw" id="vid1">
    <h2 class="post_title"><span class="post_flair">Video</span><a href="/r/clips/comments/vid1/my_clip/">My Clip</a></h2>
    <a class="post_author" href="/u/maker">u/maker</a>
    <span class="created" title="Dec 28 2026, 12:00:00 UTC">2h</span>
    <video poster="/preview/pre/thumb1.jpg"><source src="/vid/xyz987/HLSPlaylist.m3u8"></video>
    <div class="post_body"><p>First line<br/>Second line</p></div>
    <div class="post_footer"><span class="post_score" title="1250">1.2k</span><a class="post_comments">48 comments</a></div>
  </div>
  <div class="post" id="gal1">
    <h2 class="post_title"><a href="/r/art/comments/gal1/my_gallery/">My Gallery</a></h2>
    <a class="post_author" href="/u/artist">u/artist</a>
    <span class="created" title="Dec 28 2026, 13:00:00 UTC">1h</span>
    <a href="/img/one.jpg" class="gallery_item">1</a>
    <a href="/img/two.png" class="gallery_item">2</a>
    <div class="post_footer"><span class="post_score" title="99">99</span><a class="post_comments">5 comments</a></div>
  </div>
</div>
<a href="?after=t3_gal1">Next</a>
''';
      final page = Redlib.parse('https://redlib.catsarch.com', sampleHtml, 'fallback');
      expect(page.rows, hasLength(2));
      expect(page.after, 't3_gal1');

      final p0 = Post.fromJson(page.rows[0])!;
      expect(p0.raw['over_18'], isTrue);
      expect(p0.raw['score'], 1250);
      expect(p0.raw['num_comments'], 48);
      expect(p0.raw['link_flair_text'], 'Video');
      expect(p0.raw['selftext'], 'First line\nSecond line');
      expect(p0.media.single.type, MediaType.video);
      expect(p0.media.single.hls, 'https://v.redd.it/xyz987/HLSPlaylist.m3u8');

      final p1 = Post.fromJson(page.rows[1])!;
      expect(p1.media, hasLength(2));
      expect(p1.media[0].url, 'https://i.redd.it/one.jpg');
      expect(p1.media[1].url, 'https://i.redd.it/two.png');
    });

    test('OldRedditHtml.parse extracts full metadata and media from old.reddit HTML', () {
      const sample = '''
<div class="thing id-t3_old1 odd link" data-fullname="t3_old1" data-subreddit="pics" data-author="bob" data-permalink="/r/pics/comments/old1/sunset/" data-url="https://i.redd.it/sunset.jpg" data-timestamp="1798460000000" data-score="345" data-comments-count="19" data-nsfw="false">
  <a class="thumbnail" href="https://i.redd.it/sunset.jpg"><img src="//b.thumbs.redditmedia.com/sun.jpg"/></a>
  <p class="title"><span class="linkflairlabel">Photo</span><a class="title may-blank" href="https://i.redd.it/sunset.jpg">Golden Sunset</a></p>
</div>
<a rel="nofollow next" href="https://old.reddit.com/r/pics/?count=25&amp;after=t3_old1">next</a>
''';
      final page = OldRedditHtml.parse(sample, 'fallback');
      expect(page.rows, hasLength(1));
      expect(page.after, 't3_old1');
      final p = Post.fromJson(page.rows.single)!;
      expect(p.id, 'old1');
      expect(p.title, 'Golden Sunset');
      expect(p.subreddit, 'pics');
      expect(p.author, 'bob');
      expect(p.raw['score'], 345);
      expect(p.raw['num_comments'], 19);
      expect(p.raw['link_flair_text'], 'Photo');
      expect(p.media.single.url, 'https://i.redd.it/sunset.jpg');
    });

    test('RedlibConfig.parseInstancesJson filters HTTPS non-retired mirrors', () {
      const raw = '''
{
  "instances": [
    {"url": "https://redlib.catsarch.com"},
    {"url": "https://redlib.cow.rip/"},
    {"url": "https://redlib.ducks.party"},
    {"onion": "http://example.onion"}
  ]
}
''';
      final urls = RedlibConfig.parseInstancesJson(raw);
      expect(urls, ['https://redlib.catsarch.com', 'https://redlib.cow.rip']);
    });
  });

  group('ArchiveHealth & Arctic Shift cooldown', () {
    tearDown(() {
      ArchiveHealth.reset();
      ArchiveHealth.now = DateTime.now;
      ArchiveHealth.probeOverride = null;
    });

    test('marks Arctic Shift down for cooldown, auto-expires, and resets with resetAllLiveGates', () {
      var clock = DateTime(2026, 12, 29, 7, 0);
      ArchiveHealth.now = () => clock;
      expect(ArchiveHealth.isDown(ArchiveProvider.arcticShift), isFalse);

      ArchiveHealth.markDown(ArchiveProvider.arcticShift, 'temporarily down', scheduleRecheck: false);
      expect(ArchiveHealth.isDown(ArchiveProvider.arcticShift), isTrue);

      clock = clock.add(ArchiveHealth.cooldown + const Duration(seconds: 1));
      expect(ArchiveHealth.isDown(ArchiveProvider.arcticShift), isFalse);

      ArchiveHealth.markDown(ArchiveProvider.arcticShift, 'temporarily down', scheduleRecheck: false);
      LiveGate.markBlocked();
      resetAllLiveGates();
      expect(ArchiveHealth.isDown(ArchiveProvider.arcticShift), isFalse);
      expect(LiveGate.skip, isFalse);
    });

    test('ArchiveConfig.setArcticShiftHost normalizes URL and persists', () async {
      SharedPreferences.setMockInitialValues({});
      await ArchiveConfig.setArcticShiftHost('https://mirror.arctic-shift.example/api/');
      expect(ArchiveConfig.arcticShiftHost.value, 'mirror.arctic-shift.example');
      await ArchiveConfig.setArcticShiftHost('');
      expect(ArchiveConfig.arcticShiftHost.value, ArchiveConfig.defaultArcticShiftHost);
    });
  });

  group('Player & Downloader audio/SAF', () {
    test('videoSources prioritizes HLS then DASH then mp4 for v.redd.it and normalizes .gifv', () async {
      final vItem = MediaItem(MediaType.video, 'https://v.redd.it/abc123/DASH_720.mp4', '', redditVideo: true);
      final srcs = await videoSources(vItem);
      expect(srcs[0], ('https://v.redd.it/abc123/HLSPlaylist.m3u8', VideoFormat.hls));
      expect(srcs[1], ('https://v.redd.it/abc123/DASHPlaylist.mpd', VideoFormat.dash));
      expect(srcs[2].$1, 'https://v.redd.it/abc123/DASH_720.mp4');

      expect(Embeds.normalizeGifv('https://i.imgur.com/cat123.gifv'), 'https://i.imgur.com/cat123.mp4');
      expect(safeAspectRatio(0), closeTo(16 / 9, 0.01));
      expect(safeAspectRatio(double.nan), closeTo(16 / 9, 0.01));
      expect(safeAspectRatio(0.75), 0.75);
    });

    test('dashAudioCandidates handles CMAF and legacy DASH audio manifests', () {
      const mpd = '''
<MPD>
  <AdaptationSet contentType="audio">
    <Representation bandwidth="64000"><BaseURL>CMAF_AUDIO_64.mp4</BaseURL></Representation>
    <Representation bandwidth="128000"><BaseURL>CMAF_AUDIO_128.mp4</BaseURL></Representation>
  </AdaptationSet>
</MPD>
''';
      final cands = dashAudioCandidates(mpd, 'https://v.redd.it/vid9');
      expect(cands, ['https://v.redd.it/vid9/CMAF_AUDIO_128.mp4', 'https://v.redd.it/vid9/CMAF_AUDIO_64.mp4']);
    });

    test('DownloadConfig asks on first download, remembers folder, and re-asks if permission lost or askEveryTime', () async {
      SharedPreferences.setMockInitialValues({});
      await DownloadConfig.clearFolder();
      await DownloadConfig.setAskEveryTime(false);

      var picks = 0;
      var folderValid = true;
      DownloadConfig.pickFolderOverride = () async {
        picks++;
        return {'uri': 'content://tree/hobee_$picks', 'label': 'Download/MyHobee'};
      };
      DownloadConfig.checkFolderOverride = (_) async => folderValid;

      // First download prompts
      final f1 = await DownloadConfig.ensureFolder();
      expect(picks, 1);
      expect(f1.label, 'Download/MyHobee');

      // Second download reuses remembered folder
      final f2 = await DownloadConfig.ensureFolder();
      expect(picks, 1);
      expect(f2.uri, f1.uri);

      // Permission lost -> prompts again
      folderValid = false;
      final f3 = await DownloadConfig.ensureFolder();
      expect(picks, 2);
      expect(f3.uri, 'content://tree/hobee_2');

      // Ask every time -> prompts again even when valid
      folderValid = true;
      await DownloadConfig.setAskEveryTime(true);
      await DownloadConfig.ensureFolder();
      expect(picks, 3);

      // User cancels -> throws DownloadCancelledException
      DownloadConfig.pickFolderOverride = () async => null;
      expect(() => DownloadConfig.ensureFolder(), throwsA(isA<DownloadCancelledException>()));
    });
  });

  testWidgets('LiveBlockedNote shows Sign in to Reddit button next to Try live again when signed out', (t) async {
    await RedditWebSession.i.signOut();
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: LiveBlockedNote(onTryAgain: () {}),
      ),
    ));
    expect(find.text('Sign in to Reddit for live posts'), findsOneWidget);
    expect(find.text('Try live again'), findsOneWidget);
  });

  test('browserUserAgent has clean mobile Chrome UA without WebView markers', () {
    expect(browserUserAgent, contains('Chrome/'));
    expect(browserUserAgent, isNot(contains('; wv')));
    expect(browserUserAgent, isNot(contains('Version/4.0')));
    expect(browserUserAgent, isNot(contains('Reddit')));
  });

  test('isLoggedInTokenV2 distinguishes guest loid JWT from logged-in user JWT', () {
    String mkJwt(Map<String, dynamic> payload) {
      final h = base64Url.encode(utf8.encode('{"alg":"HS256","typ":"JWT"}')).replaceAll('=', '');
      final p = base64Url.encode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');
      return '$h.$p.sig';
    }

    final guestLoid = mkJwt({'sub': 'loid', 'loid': '000000000abc', 'exp': 1999999999});
    final guestExplicit = mkJwt({'sub': 't2_xyz', 'logged_in': false, 'exp': 1999999999});
    final guestSameAsLoid = mkJwt({'sub': '000000000abc', 'loid': '000000000abc', 'exp': 1999999999});
    final loggedInSub = mkJwt({'sub': 't2_realuser', 'exp': 1999999999});
    final loggedInFlag = mkJwt({'logged_in': true, 'exp': 1999999999});

    expect(RedditWebSession.isLoggedInTokenV2(guestLoid), isFalse);
    expect(RedditWebSession.isLoggedInTokenV2(guestExplicit), isFalse);
    expect(RedditWebSession.isLoggedInTokenV2(guestSameAsLoid), isFalse);
    expect(RedditWebSession.isLoggedInTokenV2('not-a-jwt'), isFalse);
    expect(RedditWebSession.isLoggedInTokenV2(loggedInSub), isTrue);
    expect(RedditWebSession.isLoggedInTokenV2(loggedInFlag), isTrue);
  });

  test('saveFromCookies accepts logged-in token_v2 without reddit_session and verifies lazily', () async {
    final s = RedditWebSession.i;
    final mem = _MemStore();
    s.store = mem;
    s.clearWebViewCookies = () async {};
    // Simulate a network that blocks /api/v1/me completely.
    s.clientFactory = () => MockClient((_) async => http.Response('blocked', 403));

    final h = base64Url.encode(utf8.encode('{"alg":"HS256"}')).replaceAll('=', '');
    final loggedInTok = '$h.${base64Url.encode(utf8.encode(jsonEncode({'sub': 't2_realuser', 'exp': 1999999999}))).replaceAll('=', '')}.sig';
    final guestTok = '$h.${base64Url.encode(utf8.encode(jsonEncode({'sub': 'loid', 'exp': 1999999999}))).replaceAll('=', '')}.sig';

    expect(await s.saveFromCookies({'token_v2': guestTok}), isFalse);
    expect(s.signedIn, isFalse);

    expect(await s.saveFromCookies({'token_v2': loggedInTok}), isTrue);
    expect(s.signedIn, isTrue);
    expect(s.tokenV2, equals(loggedInTok));

    await s.signOut();
    expect(s.signedIn, isFalse);
  });

  test('importSessionString accepts cookie header, raw token_v2, or raw reddit_session', () async {
    final s = RedditWebSession.i;
    s.store = _MemStore();
    s.clearWebViewCookies = () async {};
    s.clientFactory = () => MockClient((_) async => http.Response('blocked', 403));

    final h = base64Url.encode(utf8.encode('{"alg":"HS256"}')).replaceAll('=', '');
    final loggedInTok = '$h.${base64Url.encode(utf8.encode(jsonEncode({'sub': 't2_abc123', 'exp': 1999999999}))).replaceAll('=', '')}.sig';

    expect(await s.importSessionString('short'), isFalse);
    expect(await s.importSessionString('reddit_session=123456%2C2026-12-29%2Cabcdef'), isTrue);
    expect(s.signedIn, isTrue);
    await s.signOut();

    expect(await s.importSessionString(loggedInTok), isTrue);
    expect(s.signedIn, isTrue);
    await s.signOut();
  });

  test('post-login resetAllLiveGates hides live-blocked status and bumps liveRefreshNonce', () {
    final before = liveRefreshNonce.value;
    archiveStatus.value = [const ProviderStatus(null, name: 'Reddit (live)', error: liveBlocked, detail: 'HTTP 403')];
    expect(archiveStatus.value.any(isLiveBlockedStatus), isTrue);

    resetAllLiveGates();
    expect(archiveStatus.value.any(isLiveBlockedStatus), isFalse);
    expect(liveRefreshNonce.value, greaterThan(before));
  });

  test('Home pathFor uses signed-in /best or /hot front page and tracks cache staleness', () async {
    final s = RedditWebSession.i;
    s.store = _MemStore();
    s.clearWebViewCookies = () async {};
    s.clientFactory = () => MockClient((_) async => http.Response('blocked', 403));

    await s.signOut();
    expect(Api.pathFor('home'), '/r/popular/hot');
    expect(Api.pathFor('home|hot'), '/r/popular/hot');

    await s.saveFromCookies({'reddit_session': 'sess_1234567890'});
    expect(Api.pathFor('home'), '/best');
    expect(Api.pathFor('home|hot'), '/hot');

    // Freshness tracking: stale on cold start, fresh right after fetch, stale after 5 min.
    var clock = DateTime(2026, 12, 29, 8, 0);
    Api.now = () => clock;
    Api.clearFreshness();
    expect(Api.isCacheStale('home'), isTrue);
    Api.markFetched('home');
    expect(Api.isCacheStale('home'), isFalse);
    clock = clock.add(const Duration(minutes: 6));
    expect(Api.isCacheStale('home'), isTrue);

    // Signed-in personal feed failure surfaces real HTTP status instead of masking with guest error.
    expect(() => Api.get('/best'), throwsA(predicate((e) => e.toString().contains('403'))));

    // Session survives cold start via init().
    final persisted = s.store;
    await s.init();
    expect(s.signedIn, isTrue);
    expect(persisted, isNotNull);

    await s.signOut();
    Api.now = DateTime.now;
  });

  test('Api.fetchMore(fromStart: true) replaces stale cached posts with fresh live posts', () async {
    final s = RedditWebSession.i;
    s.store = _MemStore();
    s.clearWebViewCookies = () async {};
    final h = base64Url.encode(utf8.encode('{"alg":"HS256"}')).replaceAll('=', '');
    final freshTok = '$h.${base64Url.encode(utf8.encode(jsonEncode({'sub': 't2_me', 'exp': 1999999999}))).replaceAll('=', '')}.sig';
    s.clientFactory = () => MockClient((req) async {
      if (req.url.host == 'oauth.reddit.com' && req.url.path == '/best') {
        return http.Response(jsonEncode({
          'kind': 'Listing',
          'data': {
            'after': 't3_fresh1',
            'children': [
              {
                'kind': 't3',
                'data': {
                  'id': 'fresh1',
                  'title': 'Fresh Live Post',
                  'subreddit': 'pics',
                  'author': 'alice',
                  'created_utc': 1798500000,
                  'permalink': '/r/pics/comments/fresh1/fresh/',
                },
              }
            ],
          },
        }), 200, headers: {'content-type': 'application/json'});
      }
      return http.Response('nope', 404);
    });

    await s.saveFromCookies({'reddit_session': 'sess_live_test', 'token_v2': freshTok});
    // Seed a stale archive post into SQLite cache for 'home'.
    final stale = Post.fromJson({
      'id': 'stale_old',
      'title': 'Stale Archive Post',
      'subreddit': 'pics',
      'author': 'old',
      'created_utc': 1700000000,
      'permalink': '/r/pics/comments/stale_old/old/',
    })!;
    await Db.savePosts('home', [stale]);
    expect((await Db.load('home')).map((p) => p.id), contains('stale_old'));

    final count = await Api.fetchMore('home', fromStart: true);
    expect(count, 1);
    final afterRefresh = await Db.load('home');
    expect(afterRefresh.map((p) => p.id).toList(), equals(['fresh1']));

    await s.signOut();
  });

  testWidgets('Home switches immediately from LoginPrompt to PostsView on RedditWebSession sign-in', (t) async {
    final s = RedditWebSession.i;
    s.store = _MemStore();
    s.clearWebViewCookies = () async {};
    s.clientFactory = () => MockClient((_) async => http.Response('blocked', 403));
    await s.signOut();

    await t.pumpWidget(const MaterialApp(home: Home()));
    expect(find.byType(LoginPrompt), findsOneWidget);

    await s.saveFromCookies({'reddit_session': 'sess_home_switch'});
    await t.pump();
    expect(find.byType(LoginPrompt), findsNothing);

    await s.signOut();
    await t.pump();
    expect(find.byType(LoginPrompt), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 150));
  });
}
