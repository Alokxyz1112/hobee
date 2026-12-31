import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../models.dart';
import 'http_client.dart';
import 'reddit_urls.dart';

/// Independent archive & recovery sources that do NOT depend on PullPush or Arctic Shift:
/// 1. Wayback Machine Availability API (archive.org/wayback/available)
/// 2. Wayback Machine CDX Search API (web.archive.org/cdx/search/cdx) for rebuilding
///    subreddit, user profile, and home listings from archived Reddit post URLs
/// 3. archive.today / archive.ph Memento Timemap lookup
class IndependentArchives {
  static final IndependentArchives i = IndependentArchives._();
  IndependentArchives._();

  static const String _ua = 'Hobee/1.7.5 (Android; Reddit gallery client)';

  @visibleForTesting
  http.Client Function()? clientFactory;

  Future<http.Response> _get(Uri uri, {required Duration timeout}) async {
    if (clientFactory != null) {
      final c = clientFactory!();
      try {
        return await c.get(uri, headers: {'User-Agent': _ua, 'Accept': 'application/json'}).timeout(timeout);
      } finally {
        c.close();
      }
    }
    return HobeeHttp.i.get(
      uri,
      headers: {'User-Agent': _ua, 'Accept': 'application/json'},
      timeout: timeout,
      maxRetries: 0,
    );
  }

  // ---------------------------------------------------------------------------
  // 1. Wayback Machine Availability API (fast snapshot check for posts & media)
  // ---------------------------------------------------------------------------

  /// Returns the closest archived Wayback snapshot URL for [targetUrl], or null.
  Future<({String snapshotUrl, String timestamp})?> waybackAvailable(
    String targetUrl, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    try {
      final uri = Uri.https('archive.org', '/wayback/available', {'url': targetUrl});
      final resp = await _get(uri, timeout: timeout);
      if (resp.statusCode != 200) return null;
      final j = jsonDecode(resp.body);
      if (j is! Map) return null;
      final snaps = j['archived_snapshots'];
      if (snaps is! Map) return null;
      final closest = snaps['closest'];
      if (closest is! Map || closest['available'] != true) return null;
      final url = (closest['url'] ?? '').toString().trim().replaceFirst('http://', 'https://');
      var ts = (closest['timestamp'] ?? '').toString().trim();
      if (ts.isEmpty) {
        ts = RegExp(r'/web/(\d+)/').firstMatch(url)?.group(1) ?? '';
      }
      if (url.isEmpty) return null;
      return (snapshotUrl: url, timestamp: ts);
    } catch (_) {
      return null;
    }
  }

  /// Recover a deleted post or its i.redd.it/media URL via Wayback Availability API.
  Future<Post?> recoverPostViaWayback(
    Post post, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    // First try direct media URL (i.redd.it, imgur, etc.) if present
    final rawUrl = (post.raw['url_overridden_by_dest'] ?? post.raw['url'] ?? '').toString().trim();
    if (rawUrl.startsWith('http') && !rawUrl.contains('reddit.com/r/')) {
      final mediaSnap = await waybackAvailable(rawUrl, timeout: timeout);
      if (mediaSnap != null) {
        final rawIdUrl = mediaSnap.timestamp.isNotEmpty
            ? 'https://web.archive.org/web/${mediaSnap.timestamp}id_/$rawUrl'
            : mediaSnap.snapshotUrl.replaceFirstMapped(RegExp(r'/web/(\d+)/'), (m) => '/web/${m.group(1)}id_/');
        final merged = Map<String, dynamic>.from(post.raw)
          ..['url'] = rawIdUrl
          ..['url_overridden_by_dest'] = rawIdUrl
          ..['removed_by_category'] = null
          ..['_hobee_recovered'] = true
          ..['_hobee_recovered_from'] = 'wayback';
        return Post.fromJson(merged);
      }
    }

    // Otherwise check the canonical post permalink on Wayback
    final canonical = normalizeRedditUrl(post.permalink.isNotEmpty ? post.permalink : '/comments/${post.id}/');
    final snap = await waybackAvailable(canonical, timeout: timeout);
    if (snap == null) return null;
    final rawSnap = snap.snapshotUrl.replaceFirstMapped(RegExp(r'/web/(\d+)/'), (m) => '/web/${m.group(1)}id_/');
    final merged = Map<String, dynamic>.from(post.raw)
      ..['url'] = rawSnap
      ..['url_overridden_by_dest'] = rawSnap
      ..['removed_by_category'] = null
      ..['_hobee_recovered'] = true
      ..['_hobee_recovered_from'] = 'wayback'
      ..['_hobee_wayback_url'] = snap.snapshotUrl;
    return Post.fromJson(merged);
  }

  // ---------------------------------------------------------------------------
  // 2. Wayback Machine CDX Listing Fallback (for profiles, subreddits, home)
  // ---------------------------------------------------------------------------

  /// Query Wayback CDX for archived Reddit post URLs matching [cdxUrlPattern]
  /// and rebuild native Hobee [Post] models from the post URL slugs & timestamps.
  Future<List<Post>> waybackCdxListing({
    required String cdxUrlPattern,
    String? fallbackSubreddit,
    String? fallbackAuthor,
    int limit = 50,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    try {
      final uri = Uri.https('web.archive.org', '/cdx/search/cdx', {
        'url': cdxUrlPattern,
        'output': 'json',
        'fl': 'timestamp,original,statuscode',
        'filter': 'statuscode:200',
        'collapse': 'urlkey',
        'limit': '-${limit.clamp(1, 100)}',
      });
      final resp = await _get(uri, timeout: timeout);
      if (resp.statusCode != 200) return const [];
      return parseWaybackCdxJson(
        resp.body,
        fallbackSubreddit: fallbackSubreddit,
        fallbackAuthor: fallbackAuthor,
      );
    } catch (_) {
      return const [];
    }
  }

  /// Rebuild a subreddit listing from Wayback CDX when live + PullPush + Arctic Shift are down.
  Future<List<Post>> waybackSubredditPosts(String subreddit, {int limit = 50}) {
    final sub = subreddit.replaceFirst(RegExp(r'^r/', caseSensitive: false), '').trim();
    return waybackCdxListing(
      cdxUrlPattern: 'www.reddit.com/r/$sub/comments/*',
      fallbackSubreddit: sub,
      limit: limit,
    );
  }

  /// Rebuild a user profile listing from Wayback CDX when live + PullPush + Arctic Shift are down.
  Future<List<Post>> waybackUserPosts(String username, {int limit = 50}) {
    final user = username.replaceFirst(RegExp(r'^u/', caseSensitive: false), '').trim();
    return waybackCdxListing(
      cdxUrlPattern: 'www.reddit.com/user/$user/*',
      fallbackAuthor: user,
      limit: limit,
    );
  }

  /// Pure parser: converts Wayback CDX JSON rows into Hobee [Post] models.
  static List<Post> parseWaybackCdxJson(
    String body, {
    String? fallbackSubreddit,
    String? fallbackAuthor,
  }) {
    final trimmed = body.trimLeft();
    if (!trimmed.startsWith('[')) return const [];
    final decoded = jsonDecode(trimmed);
    if (decoded is! List || decoded.length < 2) return const [];

    final seenIds = <String>{};
    final out = <Post>[];
    final postRe = RegExp(
      r'reddit.com/r/([^/]+)/comments/([a-z0-9]+)(?:/([^/?#]+))?',
      caseSensitive: false,
    );

    // Row 0 is the header: ["timestamp", "original", "statuscode"]
    for (var i = decoded.length - 1; i >= 1; i--) {
      final row = decoded[i];
      if (row is! List || row.length < 2) continue;
      final ts = row[0].toString().trim();
      final orig = row[1].toString().trim();
      final m = postRe.firstMatch(orig);
      if (m == null) continue;

      final sub = m.group(1) ?? fallbackSubreddit ?? '';
      final id = m.group(2)!;
      if (!seenIds.add(id)) continue;

      final rawSlug = m.group(3) ?? '';
      final title = rawSlug.isNotEmpty
          ? rawSlug.replaceAll('_', ' ').replaceAll('-', ' ').trim()
          : 'Archived post $id';
      final createdUtc = _waybackTimestampToEpoch(ts);
      final waybackUrl = 'https://web.archive.org/web/$ts/$orig';

      final raw = <String, dynamic>{
        'id': id,
        'name': 't3_$id',
        'title': title,
        'subreddit': sub,
        'author': fallbackAuthor ?? '[archived]',
        'permalink': '/r/$sub/comments/$id/${rawSlug.isNotEmpty ? '$rawSlug/' : ''}',
        'url': waybackUrl,
        'created_utc': createdUtc,
        'score': 0,
        'num_comments': 0,
        '_hobee_source': 'wayback_cdx',
        '_hobee_wayback_url': waybackUrl,
      };
      final p = Post.fromJson(raw);
      if (p != null) out.add(p);
    }
    return out;
  }

  static int _waybackTimestampToEpoch(String ts) {
    if (ts.length < 8) return 0;
    try {
      final y = int.parse(ts.substring(0, 4));
      final mo = int.parse(ts.substring(4, 6));
      final d = int.parse(ts.substring(6, 8));
      final h = ts.length >= 10 ? int.parse(ts.substring(8, 10)) : 0;
      final mi = ts.length >= 12 ? int.parse(ts.substring(10, 12)) : 0;
      final s = ts.length >= 14 ? int.parse(ts.substring(12, 14)) : 0;
      return DateTime.utc(y, mo, d, h, mi, s).millisecondsSinceEpoch ~/ 1000;
    } catch (_) {
      return 0;
    }
  }

  // ---------------------------------------------------------------------------
  // 3. archive.today / archive.ph Memento Timemap lookup
  // ---------------------------------------------------------------------------

  /// Queries archive.ph Memento Timemap JSON for the latest snapshot of [targetUrl].
  /// Returns null cleanly on timeout, 404, or bot-check HTML.
  Future<String?> archiveTodaySnapshot(
    String targetUrl, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    try {
      final uri = Uri.parse('https://archive.ph/timemap/json/$targetUrl');
      final resp = await _get(uri, timeout: timeout);
      if (resp.statusCode != 200) return null;
      final trimmed = resp.body.trimLeft();
      if (!trimmed.startsWith('{')) return null;
      final j = jsonDecode(trimmed);
      if (j is! Map) return null;
      final mementos = j['mementos'];
      if (mementos is! Map) return null;
      final last = mementos['last'];
      if (last is Map && last['uri'] is String) {
        return (last['uri'] as String).trim();
      }
      final list = mementos['list'];
      if (list is List && list.isNotEmpty && list.last is Map && list.last['uri'] is String) {
        return (list.last['uri'] as String).trim();
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}
