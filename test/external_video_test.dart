import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/download.dart';
import 'package:hobee/embeds.dart';
import 'package:hobee/models.dart';
import 'package:hobee/player.dart';

Map<String, dynamic> _row(String url, {Map<String, dynamic>? extra}) => {
      'id': 'x1', 'title': 'clip', 'subreddit': 'videos', 'author': 'a', 'permalink': '/r/videos/comments/x1/clip/',
      'created_utc': 1790000000, 'url': url, ...?extra,
    };

void main() {
  group('outside video links are recognised', () {
    test('YouTube in all its shapes, with a derived poster', () {
      for (final u in [
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        'https://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ',
        'https://youtu.be/dQw4w9WgXcQ?si=abc',
        'https://www.youtube.com/shorts/dQw4w9WgXcQ',
        'https://www.youtube.com/embed/dQw4w9WgXcQ',
        'https://www.youtube.com/live/dQw4w9WgXcQ',
      ]) {
        final e = Embeds.external(u);
        expect(e?.site, 'YouTube', reason: u);
        expect(e?.url, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', reason: u);
        expect(e?.poster, 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg');
      }
    });
    test('other sites', () {
      expect(Embeds.external('https://vimeo.com/123456')?.site, 'Vimeo');
      expect(Embeds.external('https://clips.twitch.tv/SomeClip')?.site, 'Twitch');
      expect(Embeds.external('https://www.tiktok.com/@a/video/1')?.site, 'TikTok');
      expect(Embeds.external('https://www.dailymotion.com/video/x8abc')?.site, 'Dailymotion');
    });
    test('things Hobee plays itself are not external', () {
      for (final u in ['https://v.redd.it/abc123', 'https://i.redd.it/a.jpg', 'https://streamable.com/abc', 'https://www.youtube.com/channel/xyz', 'https://example.com']) {
        expect(Embeds.external(u), isNull, reason: u);
      }
    });
  });

  test('a YouTube post becomes one outside video item, preferring Reddit\'s preview', () {
    final p = Post.fromJson(_row('https://youtu.be/dQw4w9WgXcQ'))!;
    expect(p.media, hasLength(1));
    final m = p.media.single;
    expect(m.type, MediaType.video);
    expect(m.external, isTrue);
    expect(m.site, 'YouTube');
    expect(m.thumb, 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg');
    final withPreview = Post.fromJson(_row('https://youtu.be/dQw4w9WgXcQ', extra: {
      'preview': {'images': [{'source': {'url': 'https://external-preview.redd.it/p.jpg'}, 'resolutions': []}]},
    }))!;
    expect(withPreview.media.single.thumb, 'https://external-preview.redd.it/p.jpg');
  });

  test('saving an outside video says why instead of failing a download', () async {
    final m = MediaItem(MediaType.video, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', '', site: 'YouTube');
    await expectLater(Downloader.save(m, 'x'), throwsA(isA<ExternalMediaException>()));
  });

  testWidgets('viewer page opens the video on its own site', (t) async {
    final opened = <Uri>[];
    openExternal = (u) async { opened.add(u); return true; };
    final m = MediaItem(MediaType.video, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', '', site: 'YouTube');
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ExternalVideoPage(item: m))));
    expect(find.text('Watch on YouTube'), findsOneWidget);
    expect(find.textContaining('play in their own app'), findsOneWidget);
    await t.tap(find.byKey(const Key('external-open')));
    await t.tap(find.byKey(const Key('external-play')));
    expect(opened, [Uri.parse(m.url), Uri.parse(m.url)]);
  });

  testWidgets('a failed open shows a short message', (t) async {
    openExternal = (u) async => false;
    final m = MediaItem(MediaType.video, 'https://vimeo.com/1', '', site: 'Vimeo');
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ExternalVideoPage(item: m))));
    await t.tap(find.byKey(const Key('external-open')));
    await t.pump();
    expect(find.text('Could not open Vimeo. Is a browser installed?'), findsOneWidget);
  });
}
