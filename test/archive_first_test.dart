import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/archive_ui.dart';
import 'package:hobee/models.dart';
import 'package:hobee/public_sources.dart';

Post _post(String id) => Post.fromJson({
      'id': id, 'name': 't3_$id', 'title': 'Post $id', 'subreddit': 'pics', 'author': 'someone',
      'permalink': '/r/pics/comments/$id/x/', 'created_utc': 1790000000, 'url': 'https://i.redd.it/$id.jpg', 'post_hint': 'image',
    })!;

void main() {
  group('live sources collapse into one calm row', () {
    test('every live source refused: one Live Reddit row that keeps the raw reasons', () {
      final out = collapseLive(const [
        ProviderStatus(null, name: 'Reddit JSON', error: 'unavailable (HTTP 403)', detail: 'HTTP 403 from reddit'),
        ProviderStatus(null, name: 'Reddit RSS', error: 'rate-limited (HTTP 429)'),
        ProviderStatus(null, name: 'Redlib', error: 'all instances failed', detail: 'a: bot check page'),
      ]);
      expect(out, hasLength(1));
      expect(out.single.label, liveLabel);
      expect(out.single.error, liveBlocked);
      expect(out.single.detail, allOf(contains('HTTP 403 from reddit'), contains('Reddit RSS'), contains('bot check page')));
      expect(isLiveBlockedStatus(out.single), isTrue);
      expect(sourceLine(out.single, true), 'Live Reddit: blocked by Reddit for now, using archives');
    });
    test('a working live source hides the failed ones', () {
      final out = collapseLive(const [
        ProviderStatus(null, name: 'Reddit JSON', error: 'unavailable (HTTP 403)'),
        ProviderStatus(null, name: 'Reddit RSS', count: 25),
      ]);
      expect(out.single.label, 'Reddit RSS');
      expect(out.single.ok, isTrue);
    });
    test('paused row passes through, empty stays empty', () {
      const paused = ProviderStatus(null, name: liveLabel, error: livePaused);
      expect(collapseLive(const [paused]).single.error, livePaused);
      expect(collapseLive(const []), isEmpty);
    });
  });

  group('LiveGate', () {
    tearDown(() {
      LiveGate.now = DateTime.now;
      LiveGate.reset();
    });
    test('skips live Reddit for a while after a refusal, then asks again', () {
      var t = DateTime(2026, 12, 9, 18);
      LiveGate.now = () => t;
      expect(LiveGate.skip, isFalse);
      LiveGate.markBlocked();
      expect(LiveGate.skip, isTrue);
      expect(LiveGate.blocked.value, isTrue);
      t = t.add(LiveGate.pause + const Duration(seconds: 1));
      expect(LiveGate.skip, isFalse);
    });
    test('Try live again clears the pause', () {
      LiveGate.markBlocked();
      LiveGate.reset();
      expect(LiveGate.skip, isFalse);
      expect(LiveGate.blocked.value, isFalse);
    });
    test('flaky network is not a refusal', () {
      expect(LiveGate.isRefusal('timed out'), isFalse);
      expect(LiveGate.isRefusal('network error'), isFalse);
      expect(LiveGate.isRefusal('unavailable (HTTP 403)'), isTrue);
      expect(LiveGate.isRefusal('all instances failed'), isTrue);
    });
  });

  group('Redlib mirrors', () {
    test('dead mirrors are retired and not in the defaults', () {
      for (final r in RedlibConfig.retired) {
        expect(RedlibConfig.defaults, isNot(contains(r)));
      }
      expect(RedlibConfig.defaults, isNotEmpty);
    });
    test('more bot check pages are recognised', () {
      expect(Redlib.isChallenge('<title>Just a moment...</title>'), isTrue);
      expect(Redlib.isChallenge('<title>nadeko.net Redlib - Checking you are not a bot</title>'), isTrue);
      expect(Redlib.isChallenge('<title>Oh noes!</title>'), isTrue);
      expect(Redlib.isChallenge('<div id="posts"><div class="post" id="abc">'), isFalse);
    });
  });

  group('Wayback fallback', () {
    test('candidates add the original upload and the bare URL, without duplicates', () {
      final c = MediaCheck.waybackCandidates([
        'https://i.redd.it/abcdefghij12.jpg',
        'https://preview.redd.it/abcdefghij12.jpg?width=640&amp;s=xyz',
      ]);
      expect(c.first, 'https://i.redd.it/abcdefghij12.jpg');
      expect(c, contains('https://preview.redd.it/abcdefghij12.jpg?width=640&s=xyz'));
      expect(c, contains('https://preview.redd.it/abcdefghij12.jpg'));
      expect(c.toSet().length, c.length);
      expect(c.length, lessThanOrEqualTo(5));
    });
    test('CDX reply gives the newest raw capture', () {
      const body = '[["timestamp","original"],["20240101000000","https://i.redd.it/a.jpg"],["20250202000000","https://i.redd.it/a.jpg?x=1"]]';
      expect(waybackFromCdx(body), 'https://web.archive.org/web/20250202000000id_/https://i.redd.it/a.jpg?x=1');
      expect(waybackFromCdx('[["timestamp","original"]]'), isNull);
      expect(waybackFromCdx('not json'), isNull);
    });
  });

  testWidgets('status panel shows one calm note when live Reddit is blocked', (t) async {
    archiveStatus.value = [
      const ProviderStatus(ArchiveProvider.arcticShift, count: 40),
      ...collapseLive(const [ProviderStatus(null, name: 'Reddit JSON', error: 'unavailable (HTTP 403)')]),
    ];
    var retries = 0;
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: DeepStatusPanel(
        all: [_post('a1'), _post('a2')], bulk: false, done: false, bulkPages: 0, oldest: '', onRetry: () => retries++,
        onFetchAll: () {}, onCancel: () {}, onShowText: () {})))));
    expect(find.byKey(const Key('live-blocked-note')), findsOneWidget);
    expect(find.textContaining('public archives'), findsOneWidget);
    expect(find.text('Sources: 1 working, 1 unavailable'), findsOneWidget);
    LiveGate.markBlocked();
    await t.tap(find.text('Try live again'));
    expect(retries, 1);
    expect(LiveGate.skip, isFalse);
    archiveStatus.value = [];
  });

  testWidgets('no note while live Reddit works', (t) async {
    archiveStatus.value = [const ProviderStatus(null, name: 'Reddit RSS', count: 25)];
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: DeepStatusPanel(
        all: [_post('b1')], bulk: false, done: false, bulkPages: 0, oldest: '', onRetry: () {},
        onFetchAll: () {}, onCancel: () {}, onShowText: () {})))));
    expect(find.byKey(const Key('live-blocked-note')), findsNothing);
    archiveStatus.value = [];
  });
}
