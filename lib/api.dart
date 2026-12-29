import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'archive.dart';
import 'auth.dart';
import 'db.dart';
import 'filters.dart';
import 'guest_reddit.dart';
import 'models.dart';
import 'public_sources.dart';
import 'sub_search.dart';
import 'web_session.dart';

class Api {
  /// Tracks when each source was last refreshed from live Reddit during this run.
  static final Map<String, DateTime> lastFetched = {};

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// True if [source] has not been refreshed in this session or is older than [maxAge].
  static bool isCacheStale(String source, {Duration maxAge = const Duration(minutes: 5)}) {
    final t = lastFetched[source];
    if (t == null) return true;
    return now().difference(t) >= maxAge;
  }

  static void markFetched(String source) {
    lastFetched[source] = now();
  }

  static void clearFreshness([String? source]) {
    if (source == null) {
      lastFetched.clear();
    } else {
      lastFetched.remove(source);
    }
  }

  static bool _isPersonalPath(String path) {
    const personal = {'/best', '/hot', '/new', '/top', '/rising'};
    if (personal.contains(path)) return true;
    return path.contains('/saved') || path.contains('/upvoted');
  }

  /// Fetches Reddit JSON preferring:
  /// 1) Signed-in web session (RedditWebSession, no API key)
  /// 2) Legacy OAuth (Auth, if configured)
  /// 3) Guest mobile OAuth (GuestReddit, no sign-in required)
  static Future<Map<String, dynamic>> get(String path, [Map<String, String>? q]) async {
    final includeOver18 = !hideAdult.value;
    Object? lastErr;

    if (RedditWebSession.i.signedIn) {
      try {
        return await RedditWebSession.i.getJson(path, query: q, includeOver18: includeOver18);
      } catch (e) {
        lastErr = e;
        // For signed-in personal feeds (/best, /hot, /saved, etc.), surface the real
        // error (e.g. HTTP 403 / blocked) instead of letting guest OAuth mask it.
        if (_isPersonalPath(path) && !Auth.i.loggedIn) rethrow;
      }
    }

    final a = Auth.i;
    if (a.loggedIn) {
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final t = await a.token(force: attempt == 1);
          final r = await http.get(
            Uri.https('oauth.reddit.com', path, {'raw_json': '1', if (includeOver18) 'include_over_18': 'on', ...?q}),
            headers: {'Authorization': 'bearer $t', 'User-Agent': a.userAgent},
          ).timeout(const Duration(seconds: 25));
          if (r.statusCode == 401 && attempt == 0) continue;
          if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode} for $path');
          final j = jsonDecode(r.body);
          if (j is! Map<String, dynamic>) throw Exception('Unexpected response for $path');
          return j;
        } catch (e) {
          lastErr = e;
        }
      }
    }

    // Guest mobile OAuth (works without login or API key)
    try {
      final guestPath = path.endsWith('.json') || path.startsWith('/api/') ? path : '$path.json';
      return await GuestReddit.getJson(guestPath, query: q, includeOver18: includeOver18);
    } catch (e) {
      lastErr ??= e;
      if (!RedditWebSession.i.signedIn) lastErr = e;
    }

    throw lastErr;
  }

  /// source examples: "home", "home|hot", "submitted", "saved", "upvoted", "r/pics"
  static String pathFor(String source) {
    final parts = source.split('|');
    final defaultSort = source.startsWith('home') ? 'best' : 'new';
    final sort = (parts.length > 1 ? parts[1] : defaultSort).split(':')[0];
    if (source.startsWith('home')) {
      if (RedditWebSession.i.signedIn || Auth.i.loggedIn) return '/$sort';
      return '/r/popular/${sort == 'best' ? 'hot' : sort}';
    }
    if (source.startsWith('r/')) return '/${parts[0]}/${sort == 'best' ? 'hot' : sort}';
    if (source.startsWith('u/')) return '/user/${parts[0].substring(2)}/submitted';
    final me = RedditWebSession.i.username ?? Auth.i.username ?? '';
    return '/user/$me/$source';
  }

  static String? _timeFor(String source) {
    final parts = source.split('|');
    if (parts.length < 2) return null;
    final st = parts[1].split(':');
    return st.length > 1 ? st[1] : null;
  }

  /// Fetch next page for source, cache it, return number of new posts. Returns -1 if done.
  static Future<int> fetchMore(String source, {bool fromStart = false}) async {
    if (isSubSearch(source)) return SubSearch.fetchMore(source, fromStart: fromStart);
    if (isDeep(source)) return Archive.fetchMore(source, fromStart: fromStart);
    final (after, done) = await Db.cursor(source);
    if (done && !fromStart) return -1;

    try {
      final j = await get(pathFor(source), {
        'limit': '100',
        if (!fromStart && after != null) 'after': after,
        if (source == 'saved') 'type': 'links',
        if (source.startsWith('u/') && source.contains('|')) 'sort': source.split('|')[1].split(':')[0],
        if (_timeFor(source) != null) 't': _timeFor(source)!,
      });
      final children = (j['data']['children'] as List);
      final posts = children
          .where((c) => c['kind'] == 't3')
          .map((c) => Post.fromJson(Map<String, dynamic>.from(c['data'])))
          .whereType<Post>()
          .toList();
      if (fromStart && posts.isNotEmpty) {
        // Replace stale cached/archive rows so old posts don't linger when live works.
        await Db.clearSource(source);
      }
      await Db.savePosts(source, posts);
      if (fromStart || !done) await Db.setCursor(source, j['data']['after']);
      markFetched(source);
      return posts.length;
    } catch (_) {
      // Fallback for r/SUB feeds to Redlib / RSS when direct JSON is refused (logged-out only).
      if (!RedditWebSession.i.signedIn && source.startsWith('r/')) {
        final parts = source.split('|');
        final sub = parts[0].substring(2);
        final sort = (parts.length > 1 ? parts[1] : 'hot').split(':')[0];
        final pg = await Redlib.subPage(sub, fromStart ? null : after, browserUserAgent, sort: sort == 'best' ? 'hot' : sort);
        final posts = pg.rows.map((d) => Post.fromJson(d)).whereType<Post>().toList();
        if (fromStart && posts.isNotEmpty) await Db.clearSource(source);
        await Db.savePosts(source, posts);
        if (fromStart || !done) await Db.setCursor(source, pg.after);
        markFetched(source);
        return posts.length;
      }
      rethrow;
    }
  }
}
