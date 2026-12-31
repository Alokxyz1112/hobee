import 'dart:convert';
import 'package:http/http.dart' as http;
import '../archive.dart';
import '../auth.dart';
import '../guest_reddit.dart';
import '../models.dart';
import '../public_sources.dart';
import '../web_session.dart';
import 'http_client.dart';
import 'local_archive.dart';
import 'route_selector.dart';
import 'arctic_shift.dart';
import 'independent_archives.dart';
import 'user_oauth.dart';
import 'webview_fetcher.dart';

List<Post> _postsFromListing(Map<String, dynamic> j) {
  final data = j['data'];
  if (data is! Map) return const [];
  final children = data['children'];
  if (children is! List) return const [];
  return children
      .where((c) => c is Map && c['kind'] == 't3' && c['data'] is Map)
      .map((c) => Post.fromJson(Map<String, dynamic>.from(c['data'] as Map)))
      .whereType<Post>()
      .toList();
}

String? _afterFromListing(Map<String, dynamic> j) {
  final data = j['data'];
  if (data is Map && data['after'] is String && (data['after'] as String).isNotEmpty) {
    return data['after'] as String;
  }
  return null;
}

/// 0. User's own optional Reddit "installed app" OAuth route (configured under Settings -> Advanced).
class UserAppOAuthRoute extends RedditRoute {
  @override
  String get id => 'user_app_oauth';
  @override
  String get label => 'Your Reddit API app (OAuth)';

  @override
  bool canHandle(FeedRequest req) => UserAppOAuth.i.isConfigured;

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final path = req.source.startsWith('home') ? '/r/popular/hot' : req.path;
    final j = await UserAppOAuth.i.getJson(
      path,
      query: {'limit': '100', 'after': ?req.after, ...req.query},
      includeOver18: req.includeOver18,
    );
    final data = j['data'] as Map?;
    final children = data?['children'] as List? ?? const [];
    final posts = [
      for (final c in children)
        if (c is Map && c['kind'] == 't3' && c['data'] is Map)
          Post.fromJson(Map<String, dynamic>.from(c['data'] as Map)),
    ].whereType<Post>().toList();
    return RedditPageResult(posts: posts, after: data?['after'] as String?, routeId: id);
  }
}

/// 1. Signed-in OAuth route (oauth.reddit.com with Bearer token_v2 + auto-refresh).
class SignedInOAuthRoute extends RedditRoute {
  @override
  String get id => 'signed_in_oauth';
  @override
  String get label => 'Reddit OAuth (signed in)';

  @override
  bool canHandle(FeedRequest req) => RedditWebSession.i.signedIn;

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final q = <String, String>{
      'limit': '${req.limit}',
      if (req.after != null && req.after!.isNotEmpty) 'after': req.after!,
      ...req.query,
    };
    final j = await RedditWebSession.i.getOAuthJson(
      req.path,
      query: q,
      includeOver18: req.includeOver18,
    );
    return RedditPageResult(
      posts: _postsFromListing(j),
      after: _afterFromListing(j),
      routeId: id,
    );
  }
}

/// 2. Signed-in normal www.reddit.com JSON route with session cookies (never old.reddit.com).
class SignedInWwwRoute extends RedditRoute {
  @override
  String get id => 'signed_in_www';
  @override
  String get label => 'www.reddit.com (signed in)';

  @override
  bool canHandle(FeedRequest req) => RedditWebSession.i.signedIn;

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final q = <String, String>{
      'limit': '${req.limit}',
      if (req.after != null && req.after!.isNotEmpty) 'after': req.after!,
      ...req.query,
    };
    final j = await RedditWebSession.i.getWwwJson(
      req.path,
      query: q,
      includeOver18: req.includeOver18,
    );
    return RedditPageResult(
      posts: _postsFromListing(j),
      after: _afterFromListing(j),
      routeId: id,
    );
  }
}

/// 2b. Pooled hidden Android WebView route (real Chromium engine + shared sign-in cookies).
/// Runs same-origin fetch() for .json inside www.reddit.com, falling back to `<shreddit-post>` HTML.
class WebViewRedditRoute extends RedditRoute {
  @override
  String get id => 'webview_reddit';
  @override
  String get label => 'Reddit WebView';

  @override
  bool canHandle(FeedRequest req) => true;

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final q = <String, String>{
      'limit': '${req.limit}',
      if (req.after != null && req.after!.isNotEmpty) 'after': req.after!,
      if (req.includeOver18) 'include_over_18': 'on',
      ...req.query,
    };
    final author = req.source.startsWith('u/') ? req.source.split('|')[0].substring(2) : null;
    final res = await WebViewFetcher.i.fetchListing(
      path: req.path,
      query: q,
      fallbackAuthor: author,
    );
    return RedditPageResult(
      posts: res.posts,
      after: res.after,
      routeId: id,
    );
  }
}

/// 3. Legacy API-key OAuth route (Auth.i, if configured by user).
class LegacyOAuthRoute extends RedditRoute {
  @override
  String get id => 'legacy_oauth';
  @override
  String get label => 'Reddit API OAuth';

  @override
  bool canHandle(FeedRequest req) => Auth.i.loggedIn;

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final a = Auth.i;
    final q = <String, String>{
      'raw_json': '1',
      'limit': '${req.limit}',
      if (req.includeOver18) 'include_over_18': 'on',
      if (req.after != null && req.after!.isNotEmpty) 'after': req.after!,
      ...req.query,
    };
    for (var attempt = 0; attempt < 2; attempt++) {
      final t = await a.token(force: attempt == 1);
      final r = await http.get(
        Uri.https('oauth.reddit.com', req.path, q),
        headers: {'Authorization': 'bearer $t', 'User-Agent': a.userAgent},
      ).timeout(const Duration(seconds: 20));
      if (r.statusCode == 401 && attempt == 0) continue;
      if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode} for ${req.path}');
      final j = jsonDecode(r.body);
      if (j is! Map) throw Exception('Unexpected response for ${req.path}');
      final map = Map<String, dynamic>.from(j);
      return RedditPageResult(
        posts: _postsFromListing(map),
        after: _afterFromListing(map),
        routeId: id,
      );
    }
    throw Exception('OAuth retry exhausted for ${req.path}');
  }
}

/// 4. Guest mobile OAuth route (oauth.reddit.com via anonymous LOID token).
class GuestOAuthRoute extends RedditRoute {
  @override
  String get id => 'guest_oauth';
  @override
  String get label => 'Reddit Guest OAuth';

  @override
  bool canHandle(FeedRequest req) {
    // Guest cannot read personal saved/upvoted lists, but CAN read /r/popular, /r/all, subreddits, users, search.
    if (req.source == 'saved' || req.source == 'upvoted') return false;
    return true;
  }

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    var path = req.path;
    // Map signed-in home paths (/best, /hot, /new) to /r/popular/hot for guest fallback.
    if (req.source.startsWith('home') && !path.startsWith('/r/')) {
      final sort = path.replaceFirst('/', '');
      path = '/r/popular/${sort == 'best' || sort.isEmpty ? 'hot' : sort}';
    }
    final guestPath = path.endsWith('.json') || path.startsWith('/api/') ? path : '$path.json';
    final q = <String, String>{
      'limit': '${req.limit}',
      if (req.after != null && req.after!.isNotEmpty) 'after': req.after!,
      ...req.query,
    };
    final j = await GuestReddit.getJson(guestPath, query: q, includeOver18: req.includeOver18);
    return RedditPageResult(
      posts: _postsFromListing(j),
      after: _afterFromListing(j),
      routeId: id,
    );
  }
}

/// 5. Live Redlib mirrors (runtime instances.json discovery, unproxied full-res media).
class RedlibRoute extends RedditRoute {
  @override
  String get id => 'redlib';
  @override
  String get label => 'Redlib mirror';

  @override
  bool canHandle(FeedRequest req) =>
      req.source.startsWith('r/') || req.source.startsWith('u/') || req.source.startsWith('home');

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    if (req.source.startsWith('u/')) {
      final user = req.source.split('|')[0].substring(2);
      final pg = await Redlib.page(user, req.after, browserUserAgent);
      return RedditPageResult(
        posts: pg.rows.map((d) => Post.fromJson(d)).whereType<Post>().toList(),
        after: pg.after,
        routeId: id,
      );
    }
    final parts = req.source.split('|');
    final sub = req.source.startsWith('home') ? 'popular' : parts[0].substring(2);
    final sort = (parts.length > 1 ? parts[1] : 'hot').split(':')[0];
    final pg = await Redlib.subPage(sub, req.after, browserUserAgent, sort: sort == 'best' ? 'hot' : sort);
    return RedditPageResult(
      posts: pg.rows.map((d) => Post.fromJson(d)).whereType<Post>().toList(),
      after: pg.after,
      routeId: id,
    );
  }
}

/// 6. Reddit RSS Atom feed on www.reddit.com.
class RssRoute extends RedditRoute {
  @override
  String get id => 'rss';
  @override
  String get label => 'www.reddit.com RSS';

  @override
  bool canHandle(FeedRequest req) =>
      RedlibConfig.rssEnabled.value &&
      (req.source.startsWith('r/') || req.source.startsWith('u/') || req.source.startsWith('home'));

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final PublicPage pg;
    if (req.source.startsWith('u/')) {
      final user = req.source.split('|')[0].substring(2);
      pg = await RedditRss.page(user, req.after, browserUserAgent);
    } else {
      final parts = req.source.split('|');
      final sub = req.source.startsWith('home') ? 'popular' : parts[0].substring(2);
      final sort = (parts.length > 1 ? parts[1] : 'hot').split(':')[0];
      pg = await RedditRss.subPage(sub, req.after, browserUserAgent, sort: sort == 'best' ? 'hot' : sort);
    }
    return RedditPageResult(
      posts: pg.rows.map((d) => Post.fromJson(d)).whereType<Post>().toList(),
      after: pg.after,
      routeId: id,
    );
  }
}

/// 7. Fallback public archives (Custom Archive Host -> PullPush -> Arctic Shift).
/// Only runs when EVERY live route above has failed.
class ArchiveFallbackRoute extends RedditRoute {
  @override
  String get id => 'archive_fallback';
  @override
  String get label => 'Public archive fallback';
  @override
  bool get isArchive => true;

  @override
  bool canHandle(FeedRequest req) => req.source.startsWith('r/') || req.source.startsWith('u/');

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final isUser = req.source.startsWith('u/');
    final name = req.source.split('|')[0].substring(2);
    final hosts = <String>[
      if (LocalArchive.customArchiveHost.value.isNotEmpty) LocalArchive.customArchiveHost.value,
      if (!ArchiveHealth.isDown(ArchiveProvider.pullpush)) 'api.pullpush.io',
      if (!ArchiveHealth.isDown(ArchiveProvider.arcticShift)) ArchiveConfig.arcticShiftHost.value,
    ];

    Object? lastErr;
    for (final host in hosts) {
      try {
        final isArctic = host == ArchiveConfig.arcticShiftHost.value;
        final path = isArctic ? '/api/posts/search' : '/reddit/search/submission/';
        final q = <String, String>{
          if (isUser) 'author': name else 'subreddit': name,
          if (isArctic) 'limit': '100' else 'size': '100',
          if (req.after != null && req.after!.isNotEmpty) 'before': req.after!,
        };
        final r = await HobeeHttp.i.get(
          Uri.https(host, path, q),
          headers: {'User-Agent': HobeeHttp.defaultBrowserUa, 'Accept': 'application/json'},
          timeout: const Duration(seconds: 25),
          maxRetries: 0,
          cancel: req.cancel,
        );
        if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode} from $host');
        final j = jsonDecode(r.body);
        final data = j is Map ? j['data'] : null;
        if (data is! List) throw Exception('Unexpected archive payload from $host');
        final posts = data
            .whereType<Map>()
            .map((m) => Post.fromJson(Map<String, dynamic>.from(m)))
            .whereType<Post>()
            .toList();
        final nextBefore = posts.isNotEmpty ? '${posts.last.created}' : null;
        return RedditPageResult(
          posts: posts,
          after: nextBefore,
          routeId: id,
          isFallbackArchive: true,
        );
      } catch (e) {
        lastErr = e;
      }
    }
    throw lastErr ?? Exception('Archive fallback unavailable');
  }
}

/// Default live-first RouteSelector used across Hobee.
/// 7b. Full Arctic Shift API route (auto-promoted when health probe detects recovery).
class ArcticShiftRoute extends RedditRoute {
  @override
  String get id => 'arctic_shift';
  @override
  String get label => 'Arctic Shift API';
  @override
  bool get isArchive => true;

  @override
  bool canHandle(FeedRequest req) =>
      !ArcticShiftClient.i.isDown &&
      !ArchiveHealth.isDown(ArchiveProvider.arcticShift) &&
      (req.source.startsWith('r/') || req.source.startsWith('u/'));

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final isUser = req.source.startsWith('u/');
    final name = req.source.split('|')[0].substring(2);
    final posts = await ArcticShiftClient.i.fetchPostModels(
      subreddit: isUser ? null : name,
      author: isUser ? name : null,
      limit: 100,
      over18: req.includeOver18 ? null : false,
    );
    if (posts.isEmpty) throw Exception('Arctic Shift returned no posts');
    return RedditPageResult(posts: posts, after: null, routeId: id);
  }
}

/// 8. Wayback Machine CDX fallback (rebuilds post listings when PullPush & Arctic Shift are down).
class WaybackCdxRoute extends RedditRoute {
  @override
  String get id => 'wayback_cdx';
  @override
  String get label => 'Wayback Machine CDX';
  @override
  bool get isArchive => true;

  @override
  bool canHandle(FeedRequest req) =>
      req.source.startsWith('r/') || req.source.startsWith('u/') || req.source.startsWith('home');

  @override
  Future<RedditPageResult> fetchPage(FeedRequest req) async {
    final List<Post> posts;
    if (req.source.startsWith('u/')) {
      final user = req.source.split('|')[0].substring(2);
      posts = await IndependentArchives.i.waybackUserPosts(user, limit: 50);
    } else {
      final sub = req.source.startsWith('home') ? 'popular' : req.source.split('|')[0].substring(2);
      posts = await IndependentArchives.i.waybackSubredditPosts(sub, limit: 50);
    }
    if (posts.isEmpty) throw Exception('Wayback CDX returned no archived posts');
    return RedditPageResult(posts: posts, after: null, routeId: id);
  }
}

RouteSelector buildDefaultRouteSelector() => RouteSelector([
      UserAppOAuthRoute(),
      SignedInOAuthRoute(),
      SignedInWwwRoute(),
      WebViewRedditRoute(),
      LegacyOAuthRoute(),
      GuestOAuthRoute(),
      RedlibRoute(),
      RssRoute(),
      ArcticShiftRoute(),
      ArchiveFallbackRoute(),
      WaybackCdxRoute(),
    ]);
