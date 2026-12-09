import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive_ui.dart';
import 'package:hobee/main.dart';
import 'package:hobee/models.dart';
import 'package:hobee/nav.dart';
import 'package:hobee/public_sources.dart';
import 'package:hobee/source_bar.dart';
import 'package:hobee/viewer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Post _post(String id, int created, {String permalink = ''}) => Post.fromJson({
      'id': id, 'title': 't', 'subreddit': 'pics', 'author': 'a', 'created_utc': created,
      'permalink': permalink.isEmpty ? '/r/pics/comments/$id/t/' : permalink,
    })!;

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  // Own database folder: other test files use hobee.db at the same time and clear it.
  setUpAll(() => databaseFactory.setDatabasesPath(Directory.systemTemp.createTempSync('hobee_test').path));
  SharedPreferences.setMockInitialValues({});
  test('age labels read naturally', () {
    final now = DateTime(2026, 12, 9, 18);
    expect(ageLabel(now.subtract(const Duration(seconds: 30)), now), 'just now');
    expect(ageLabel(now.subtract(const Duration(minutes: 12)), now), '12 min ago');
    expect(ageLabel(now.subtract(const Duration(hours: 3)), now), '3 h ago');
    expect(ageLabel(now.subtract(const Duration(hours: 30)), now), '1 day ago');
    expect(ageLabel(now.subtract(const Duration(days: 9)), now), '9 days ago');
    expect(ageLabel(now.subtract(const Duration(days: 130)), now), '4 months ago');
    expect(ageLabel(now.subtract(const Duration(days: 800)), now), '2 years ago');
  });

  test('newest post time', () {
    expect(newestOf([]), isNull);
    expect(newestOf([_post('a', 100), _post('b', 300), _post('c', 200)]), DateTime.fromMillisecondsSinceEpoch(300000));
  });

  testWidgets('live-blocked note says how fresh the archive is', (t) async {
    final recent = DateTime.now().subtract(const Duration(hours: 5));
    await t.pumpWidget(MaterialApp(home: Scaffold(body: LiveBlockedNote(newest: recent, onTryAgain: () {}))));
    expect(find.text('Newest post here: 5 h ago'), findsOneWidget);
    LiveGate.reset();
  });

  testWidgets('logged-out Home offers browsing instead of a login wall', (t) async {
    mainTab.value = 0;
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: LoginPrompt())));
    expect(find.text('Look up a user or subreddit'), findsOneWidget);
    expect(find.text('Log in with Reddit'), findsOneWidget);
    expect(find.textContaining('No account needed'), findsOneWidget);
    await t.tap(find.byKey(const Key('browse-search')));
    expect(mainTab.value, 2);
    await t.tap(find.byKey(const Key('browse-user')));
    expect(mainTab.value, 1);
    expect(deepSource.value, isNull);
  });

  test('post links are full Reddit URLs', () {
    expect(postLink(_post('x1', 1)), 'https://www.reddit.com/r/pics/comments/x1/t/');
    expect(postLink(_post('x2', 1, permalink: 'https://www.reddit.com/r/a/comments/x2/')), 'https://www.reddit.com/r/a/comments/x2/');
  });

  testWidgets('viewer copies the post link', (t) async {
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
      if (c.method == 'Clipboard.setData') copied = (c.arguments as Map)['text'] as String?;
      return null;
    });
    final p = Post.fromJson({
      'id': 'v1', 'title': 'clip', 'subreddit': 'videos', 'author': 'a', 'created_utc': 1790000000,
      'permalink': '/r/videos/comments/v1/clip/', 'url': 'https://youtu.be/dQw4w9WgXcQ',
    })!;
    currentSource.value = 'r/videos';
    await t.runAsync(() async {
      await t.pumpWidget(MaterialApp(home: Viewer(entries: flatten([p]), start: 0)));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await t.tap(find.byKey(const Key('copy-link')));
    await t.pump();
    expect(copied, 'https://www.reddit.com/r/videos/comments/v1/clip/');
    expect(find.text('Link copied'), findsOneWidget);
    expect(find.text('Watch on YouTube'), findsOneWidget, reason: 'outside videos open on their own site from the viewer');
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });
}
