import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/nav.dart';
import 'package:hobee/search.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  // Own database folder: other test files use hobee.db at the same time and clear it.
  setUpAll(() => databaseFactory.setDatabasesPath(Directory.systemTemp.createTempSync('hobee_test').path));
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    deepSource.value = null;
    mainTab.value = 2;
  });

  test('archive user rows: exact match first, deleted dropped, stats kept', () {
    final rows = Archive.archiveUserRows([
      {'author': 'spez_fan', '_meta': {'num_posts': 12, 'last_post_at': 1700000000}},
      {'author': '[deleted]'},
      {'author': 'Spez', '_meta': {'num_posts': 549, 'last_post_at': 1751475161}},
      {'nope': 1},
    ], 'spez');
    expect(rows.map((r) => r['name']), ['Spez', 'spez_fan']);
    expect(rows.first['posts'], 549);
    expect(archiveUserLine(rows.first), '549 posts · last post Jul 2025');
    expect(archiveUserLine({'name': 'x'}), 'From the archives');
  });

  test('compact counts', () {
    expect(compactCount(950), '950');
    expect(compactCount(1234), '1.2K');
    expect(compactCount(23667952), '23.7M');
    expect(compactCount(null), '0');
  });

  testWidgets('logged out: suggestions come from the archives and open Deep Search', (t) async {
    archiveUserSearch = (p) async => Archive.archiveUserRows([
          {'author': 'GallowBoob', '_meta': {'num_posts': 13526, 'last_post_at': 1755463126}},
        ], p);
    await t.pumpWidget(const MaterialApp(home: SearchScreen()));
    await t.enterText(find.byType(TextField), 'gallow');
    await t.pump(const Duration(milliseconds: 500));
    await t.pump();
    expect(find.text('u/GallowBoob'), findsOneWidget);
    expect(find.textContaining('13.5K posts'), findsOneWidget);
    expect(find.text('Open from the archives, no login needed'), findsOneWidget);
    await t.runAsync(() async {
      await t.tap(find.text('u/GallowBoob'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await t.pump();
    expect(mainTab.value, 1);
    expect(deepSource.value, 'deep:GallowBoob');
  });

  testWidgets('logged out: subreddits open subreddit search', (t) async {
    archiveSubSearch = (p) async => [
          {'display_name': 'EarthPorn', 'subscribers': 23667952, 'public_description': 'Landscapes', '_archive': true},
        ];
    await t.pumpWidget(const MaterialApp(home: SearchScreen()));
    await t.tap(find.text('Subreddits'));
    await t.enterText(find.byType(TextField), 'earth');
    await t.pump(const Duration(milliseconds: 500));
    await t.pump();
    expect(find.text('r/EarthPorn'), findsOneWidget);
    expect(find.textContaining('23.7M members'), findsOneWidget);
    await t.tap(find.text('r/EarthPorn'));
    await t.pump();
    expect(mainTab.value, 1);
    expect(deepSource.value, startsWith('sr:'));
  });

  testWidgets('logged out: slow archive shows a calm note, not an error', (t) async {
    archiveUserSearch = (p) async => throw Exception('timeout');
    await t.pumpWidget(const MaterialApp(home: SearchScreen()));
    await t.enterText(find.byType(TextField), 'ab');
    await t.pump(const Duration(milliseconds: 500));
    await t.pump();
    expect(find.byKey(const Key('search-note')), findsOneWidget);
    expect(find.textContaining('open u/ab directly'), findsOneWidget);
  });

  testWidgets('results start below the search bar, not under it', (t) async {
    archiveUserSearch = (p) async => Archive.archiveUserRows([{'author': 'GallowBoob'}], p);
    await t.pumpWidget(const MaterialApp(home: SearchScreen()));
    await t.enterText(find.byType(TextField), 'gallow');
    await t.pump(const Duration(milliseconds: 500));
    await t.pump();
    final bar = t.getRect(find.byType(AppBar));
    final first = t.getRect(find.byType(ListTile).first);
    expect(first.top, greaterThanOrEqualTo(bar.bottom));
  });
}
