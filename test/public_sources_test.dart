import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/public_sources.dart';
import 'package:hobee/models.dart';

/// Saved pages (see test/fixtures/README.md), so these run offline on every machine.
String fixture(String name) => File('test/fixtures/$name').readAsStringSync();

void main() {
  test('redlib parse', () {
    final p = Redlib.parse('https://redlib.example', fixture('redlib_user_submitted.html'), 'GallowBoob');
    final posts = p.rows.map(Post.fromJson).whereType<Post>().toList();
    expect(p.via, 'redlib.example');
    expect(posts, hasLength(13), reason: 'stickied and normal posts are both read');
    expect(p.after, 't3_1o0012a');

    final first = posts.first;
    expect(first.id, '1o0000a');
    expect(first.subreddit, 'pics');
    expect(first.author, 'GallowBoob');
    expect(first.permalink, startsWith('/r/pics/comments/1o0000a/'));
    expect(first.date.toUtc(), DateTime.utc(2026, 10, 9, 23, 54, 29));
    expect(first.media.single.url, 'https://i.redd.it/1o0000aimg01.jpeg');
    expect(posts[1].title, 'A fox & her cubs');
    expect(posts[3].title, 'Rainy street "at dusk"');

    final video = posts[7];
    expect(video.media.single.type, MediaType.video);
    expect(video.media.single.url, startsWith('https://v.redd.it/1o0007avid'));
    expect(video.media.single.thumb, startsWith('https://preview.redd.it/1o0007aposter.png'));

    final gallery = posts[9];
    expect(gallery.raw['is_gallery'], isTrue);
    expect(gallery.media.single.thumb, 'https://b.thumbs.redditmedia.com/1o0009athumb.jpg');

    final withMedia = posts.where((x) => x.media.isNotEmpty).length;
    expect(withMedia, 11, reason: '7 images, 2 videos, 2 galleries; link and text posts have none');
    expect(posts.last.media, isEmpty);
  });

  test('redlib page without a next link ends paging', () {
    final html = fixture('redlib_user_submitted.html').replaceAll(RegExp(r'<div id="pagination">.*?</div>', dotAll: true), '');
    expect(Redlib.parse('https://redlib.example', html, 'GallowBoob').after, isNull);
  });

  test('rss parse', () {
    final p = RedditRss.parse(fixture('reddit_user_submitted.rss'), 'GallowBoob');
    final posts = p.rows.map(Post.fromJson).whereType<Post>().toList();
    expect(posts, hasLength(30));
    expect(p.via, 'reddit.com RSS');
    expect(p.after, 't3_1r0029b', reason: 'a full page carries on from its last post');

    final p0 = posts.first;
    expect(p0.id, '1r0000b');
    expect(p0.subreddit, 'pics');
    expect(p0.author, 'GallowBoob');
    expect(p0.date.toUtc(), DateTime.utc(2026, 10, 9, 23, 54, 29));
    expect(p0.media.single.url, 'https://i.redd.it/1r0000bimg00.jpg');
    expect(posts[2].title, 'Post 2 & a "quoted" word');
    expect(posts[3].media.single.type, MediaType.video);
    expect(posts[9].raw['is_gallery'], isTrue);
    expect(posts[29].media, isEmpty, reason: 'a text post links to its own comments');

    final withMedia = posts.where((x) => x.media.isNotEmpty).length;
    expect(withMedia, 29);
  });

  test('short rss page is the last page', () {
    final body = fixture('reddit_user_submitted.rss');
    final cut = body.split('<entry>').take(11).join('<entry>');
    final p = RedditRss.parse('$cut</feed>', 'GallowBoob');
    expect(p.rows, hasLength(10));
    expect(p.after, isNull);
  });
}
