import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/models.dart';
import 'package:hobee/source_bar.dart';
import 'package:hobee/viewer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  // Own database folder: other test files use hobee.db at the same time and clear it.
  setUpAll(() => databaseFactory.setDatabasesPath(Directory.systemTemp.createTempSync('hobee_test').path));
  SharedPreferences.setMockInitialValues({});

  test('save errors are short and plain', () {
    expect(friendlySaveError(Exception('Permission denied')), 'storage permission is off');
    expect(friendlySaveError(Exception('HTTP 404 from https://i.redd.it/x.jpg')), 'the file is gone');
    expect(friendlySaveError(const SocketException('x')), 'no connection');
    expect(friendlySaveError(Exception('weird')), 'something went wrong, try again');
  });

  Future<void> open(WidgetTester t, String url) async {
    final p = Post.fromJson({
      'id': 'v1', 'title': 'clip', 'subreddit': 'videos', 'author': 'a', 'created_utc': 1790000000,
      'permalink': '/r/videos/comments/v1/clip/', 'url': url,
    })!;
    currentSource.value = 'r/videos';
    await t.runAsync(() async {
      await t.pumpWidget(MaterialApp(home: Viewer(entries: flatten([p]), start: 0)));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
  }

  testWidgets('single videos can be saved from the viewer', (t) async {
    await open(t, 'https://i.imgur.com/abcdefg.gifv');
    expect(find.byTooltip('Download'), findsOneWidget);
  });

  testWidgets('outside videos have nothing to save', (t) async {
    await open(t, 'https://youtu.be/dQw4w9WgXcQ');
    expect(find.byTooltip('Download'), findsNothing);
    expect(find.byTooltip('Copy link'), findsOneWidget);
  });
}
