import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'error_text.dart';
import 'filters.dart';
import 'web_session.dart';

const _cookieCh = MethodChannel('hobee/cookies');

/// No-login public sources for user and subreddit listings: Reddit RSS, old.reddit HTML, and Redlib HTML.
/// Each parses into reddit-JSON-shaped maps so Post.fromJson / parseMedia render full-res native posts.
class PublicPage {
  final List<Map<String, dynamic>> rows;
  final String? after; // t3_ fullname for the next page, null = end
  final String via; // e.g. 'redlib.catsarch.com'
  PublicPage(this.rows, this.after, this.via);
}

class PublicFail implements Exception {
  final String why, detail;
  PublicFail(this.why, this.detail);
  @override
  String toString() => why;
}

class RedlibConfig {
  static const instancesListUrl = 'https://raw.githubusercontent.com/redlib-org/redlib-instances/main/instances.json';

  /// Fallback public Redlib mirrors (checked 2026-12-29 against upstream redlib-instances).
  static const defaults = [
    'https://redlib.catsarch.com',
    'https://safereddit.com',
    'https://redlib.cow.rip',
    'https://redlib.nadeko.net',
    'https://redlib.privadency.com',
    'https://redlib.hbubli.cc',
  ];

  /// Mirrors from older builds that are known dead. A saved preference for one of these is reset.
  static const retired = {
    'https://redlib.ducks.party',
    'https://redlib.privacyredirect.com',
    'https://red.artemislena.eu',
    'https://redlib.reallyaweso.me',
    'https://redlib.r4fo.com',
  };

  static final preferred = ValueNotifier<String>(defaults.first);
  static final enabled = ValueNotifier<bool>(true);
  static final rssEnabled = ValueNotifier<bool>(true);

  static List<String> _discovered = const [];
  static DateTime _lastDiscovery = DateTime.fromMillisecondsSinceEpoch(0);
  static const _discoveryTtl = Duration(hours: 6);

  @visibleForTesting
  static http.Client Function() clientFactory = http.Client.new;

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    final saved = (sp.getString('redlibInstance') ?? defaults.first).replaceAll(RegExp(r'/+$'), '');
    preferred.value = retired.contains(saved) ? defaults.first : saved;
    enabled.value = sp.getBool('redlibOn') ?? true;
    rssEnabled.value = sp.getBool('rssOn') ?? true;
  }

  static Future<void> save() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('redlibInstance', preferred.value);
    await sp.setBool('redlibOn', enabled.value);
    await sp.setBool('rssOn', rssEnabled.value);
  }

  /// Fetch the live HTTPS instance list from redlib-org/redlib-instances (cached for 6 h).
  static Future<List<String>> refreshInstances({bool force = false}) async {
    if (!force && _discovered.isNotEmpty && DateTime.now().difference(_lastDiscovery) < _discoveryTtl) {
      return _discovered;
    }
    final client = clientFactory();
    try {
      final r = await client.get(
        Uri.parse(instancesListUrl),
        headers: const {'User-Agent': browserUserAgent, 'Accept': 'application/json'},
      ).timeout(const Duration(seconds: 6));
      if (r.statusCode == 200) {
        final urls = parseInstancesJson(r.body);
        if (urls.isNotEmpty) {
          _discovered = urls;
          _lastDiscovery = DateTime.now();
        }
      }
    } catch (_) {
      // Keep fallback defaults.
    } finally {
      client.close();
    }
    return _discovered;
  }

  /// Pure: extract HTTPS instance URLs from redlib-instances instances.json.
  static List<String> parseInstancesJson(String body) {
    try {
      final j = jsonDecode(body);
      final list = j is Map ? j['instances'] : null;
      if (list is! List) return const [];
      final out = <String>[];
      for (final item in list) {
        if (item is! Map) continue;
        final u = (item['url'] as String?)?.trim().replaceAll(RegExp(r'/+$'), '');
        if (u != null && u.startsWith('https://') && !retired.contains(u) && !out.contains(u)) {
          out.add(u);
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static void resetDiscovery() {
    _discovered = const [];
    _lastDiscovery = DateTime.fromMillisecondsSinceEpoch(0);
  }

  static List<String> get order {
    final p = preferred.value.replaceAll(RegExp(r'/+$'), '');
    final out = <String>[p];
    for (final u in [..._discovered, ...defaults]) {
      if (!out.contains(u) && !retired.contains(u)) out.add(u);
    }
    return out;
  }
}

/// Remembers that live Reddit refused every live route, so the next pages skip it briefly
/// instead of waiting on requests that will fail again. Checked again after [pause], or when you ask.
class LiveGate {
  static const pause = Duration(minutes: 10);
  static DateTime? _until;

  /// True while live Reddit is being skipped. The status panel listens to this.
  static final blocked = ValueNotifier<bool>(false);
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  static bool get skip {
    final u = _until;
    if (u == null) return false;
    if (now().isBefore(u)) return true;
    _until = null;
    blocked.value = false;
    return false;
  }

  static DateTime? get until => _until;

  static void markBlocked() {
    _until = now().add(pause);
    blocked.value = true;
  }

  static void markOk() {
    _until = null;
    blocked.value = false;
  }

  /// "Try live again": forget the pause so the next load asks Reddit again.
  static void reset() => markOk();

  /// A refusal (403, 429, 404, bot check, HTML page, every mirror failed) rather than a flaky connection.
  static bool isRefusal(String why) {
    final t = why.toLowerCase();
    return !(t.contains('timed out') || t.contains('network error'));
  }
}

/// Mirrors that just failed are skipped for a while, so a dead one costs one request per session, not one per page.
class _MirrorCooldown {
  static final _until = <String, DateTime>{};
  static bool cooling(String base) {
    final u = _until[base];
    return u != null && DateTime.now().isBefore(u);
  }

  static void fail(String base) => _until[base] = DateTime.now().add(const Duration(minutes: 5));
  static void ok(String base) => _until.remove(base);
  static void clear() => _until.clear();
}

String _snip(String b) => bodySnippet(b);

String _unhtml(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&#x27;', "'")
    .replaceAll('&#32;', ' ')
    .replaceAll('&#38;', '&')
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&');

String _stripHtml(String html) => _unhtml(
      html
          .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'</p\s*>', caseSensitive: false), '\n\n')
          .replaceAll(RegExp(r'<[^>]+>'), ''),
    ).trim();

Future<http.Response> _get(
  Uri u,
  String ua,
  String accept, {
  Duration timeout = const Duration(seconds: 20),
  String? cookie,
}) async {
  try {
    return await http.get(u, headers: {
      'User-Agent': ua,
      'Accept': accept,
      if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
    }).timeout(timeout);
  } on TimeoutException {
    throw PublicFail('timed out', 'No response in ${timeout.inSeconds} s from ${u.host}');
  } catch (e) {
    throw PublicFail('network error', '$e');
  }
}

void _check(http.Response r, Uri u) {
  if (r.statusCode == 200) return;
  final d = 'HTTP ${r.statusCode} from $u\n${_snip(r.body)}';
  if (r.statusCode == 429) {
    final ra = int.tryParse((r.headers['retry-after'] ?? '').trim());
    final waitSec = (ra != null && ra > 0) ? ra.clamp(30, 300) : 120;
    RedditRss.backoff(Duration(seconds: waitSec));
    throw PublicFail('rate-limited (HTTP 429)', '$d (Retry-After ${waitSec}s)');
  }
  throw PublicFail('unavailable (HTTP ${r.statusCode})', d);
}

/// Fill url / thumbnail / is_gallery / reddit_video / post_hint from a media link so
/// web-parsed posts render identically to live JSON posts (full-res images, HLS audio video, etc.).
void _media(Map<String, dynamic> d, String? link, String? thumb) {
  if (thumb != null && thumb.isNotEmpty && thumb.startsWith('http')) {
    d['thumbnail'] = thumb;
    d['preview'] = {
      'images': [
        {
          'source': {'url': thumb},
          'resolutions': [],
        }
      ]
    };
  }
  if (link == null || link.isEmpty) return;
  // Normalize imgur .gifv to direct .mp4 for native playback
  var clean = link;
  if (RegExp(r'^https?://i\.imgur\.com/[^?]+\.gifv$', caseSensitive: false).hasMatch(clean)) {
    clean = '${clean.substring(0, clean.length - 5)}.mp4';
  }
  d['url'] = clean;
  if (clean.contains('/gallery/')) d['is_gallery'] = true;
  final vm = RegExp(r'^https?://v\.redd\.it/([A-Za-z0-9]+)').firstMatch(clean);
  if (vm != null) {
    final base = 'https://v.redd.it/${vm.group(1)}';
    d['is_video'] = true;
    d['post_hint'] = 'hosted:video';
    d['secure_media'] = {
      'reddit_video': {
        'hls_url': '$base/HLSPlaylist.m3u8',
        'dash_url': '$base/DASHPlaylist.mpd',
        'fallback_url': '$base/DASH_720.mp4',
      }
    };
    return;
  }
  if (clean.contains('i.redd.it') || RegExp(r'\.(jpe?g|png|webp|gif)(\?|$)', caseSensitive: false).hasMatch(clean)) {
    d['post_hint'] = 'image';
  }
}

class RedditRss {
  /// Atom feed for a user's submitted posts or a subreddit. Tries www.reddit.com then old.reddit.com.
  static final _cache = <String, (DateTime, PublicPage)>{};
  static DateTime? _blockedUntil;
  static const cacheFor = Duration(minutes: 10);

  static void clearCooldown() {
    _blockedUntil = null;
    _cache.clear();
  }

  /// Apply a rate-limit backoff (respecting Retry-After from HTTP 429).
  static void backoff(Duration wait) {
    final until = DateTime.now().add(wait);
    if (_blockedUntil == null || until.isAfter(_blockedUntil!)) {
      _blockedUntil = until;
    }
  }

  static bool get isBackedOff => _blockedUntil != null && DateTime.now().isBefore(_blockedUntil!);

  /// Seconds from a Retry-After header (delta form only), clamped to 1..30, default 5.
  static int retryAfter(String? h) => (int.tryParse((h ?? '').trim()) ?? 5).clamp(1, 30);

  static Future<PublicPage> page(String name, String? after, String ua) =>
      _fetchFeed('/user/$name/submitted/.rss', {'limit': '100', 'sort': 'new', 'after': ?after}, name, ua);

  static Future<PublicPage> subPage(String sub, String? after, String ua, {String sort = 'new'}) =>
      _fetchFeed('/r/$sub/$sort/.rss', {'limit': '100', 'after': ?after}, '', ua);

  static Future<PublicPage> _fetchFeed(String path, Map<String, String> q, String fallbackAuthor, String ua) async {
    final key = '$path|${q['after']}|${q['sort']}';
    final hit = _cache[key];
    if (hit != null && DateTime.now().difference(hit.$1) < cacheFor) return hit.$2;
    final until = _blockedUntil;
    if (until != null && DateTime.now().isBefore(until)) {
      throw PublicFail('rate-limited (HTTP 429)', 'Reddit asked to wait; skipping RSS until ${shortTime(until)}');
    }
    PublicFail? lastErr;
    for (final host in const ['www.reddit.com']) {
      final u = Uri.https(host, path, q);
      try {
        var r = await _get(u, ua, 'application/atom+xml', timeout: const Duration(seconds: 10));
        if (r.statusCode == 429) {
          final wait = retryAfter(r.headers['retry-after']);
          if (wait <= 3) {
            await Future.delayed(Duration(seconds: wait));
            r = await _get(u, ua, 'application/atom+xml', timeout: const Duration(seconds: 10));
          }
          if (r.statusCode == 429) {
            lastErr = PublicFail('rate-limited (HTTP 429)', 'HTTP 429 from $u');
            continue;
          }
        }
        _check(r, u);
        final body = r.body;
        if (!body.contains('<feed')) throw PublicFail('unexpected response (not Atom)', 'from $u\n${_snip(body)}');
        final p = parse(body, fallbackAuthor);
        _cache[key] = (DateTime.now(), p);
        return p;
      } on PublicFail catch (e) {
        lastErr = e;
      }
    }
    if (lastErr != null && lastErr.why.contains('429')) {
      _blockedUntil = DateTime.now().add(const Duration(minutes: 3));
    }
    throw lastErr ?? PublicFail('unavailable', 'RSS hosts failed');
  }

  static PublicPage parse(String body, String name) {
    final rows = <Map<String, dynamic>>[];
    for (final e in body.split('<entry>').skip(1)) {
      final id = RegExp(r'<id>t3_([a-z0-9]+)</id>').firstMatch(e)?.group(1);
      if (id == null) continue;
      final perm = RegExp(r'<link href="https://(?:www|old)\.reddit\.com(/r/[^"]+)"').firstMatch(e)?.group(1) ?? '';
      final sub = RegExp(r'^/r/([^/]+)/').firstMatch(perm)?.group(1) ??
          RegExp(r'<category term="([^"]+)"').firstMatch(e)?.group(1) ??
          '';
      final title = _unhtml(RegExp(r'<title>(.*?)</title>', dotAll: true).firstMatch(e)?.group(1) ?? '');
      final pub = RegExp(r'<published>([^<]+)</published>').firstMatch(e)?.group(1) ??
          RegExp(r'<updated>([^<]+)</updated>').firstMatch(e)?.group(1);
      final author = RegExp(r'<name>/u/([^<]+)</name>').firstMatch(e)?.group(1) ?? name;
      final content = _unhtml(RegExp(r'<content[^>]*>(.*?)</content>', dotAll: true).firstMatch(e)?.group(1) ?? '');
      final link = RegExp(r'<a href="([^"]+)">\[link\]</a>').firstMatch(content)?.group(1);
      final thumb = _unhtml(RegExp(r'<media:thumbnail url="([^"]+)"').firstMatch(e)?.group(1) ?? '');
      // Extract selftext from Atom <div class="md">...</div>
      final md = RegExp(r'<div class="md">(.*?)</div>', dotAll: true).firstMatch(content)?.group(1);
      final selftext = md == null ? '' : _stripHtml(md);
      final d = <String, dynamic>{
        'id': id,
        'name': 't3_$id',
        'title': title,
        'subreddit': sub,
        'author': author,
        'permalink': perm,
        'created_utc': pub == null ? 0 : (DateTime.tryParse(pub)?.millisecondsSinceEpoch ?? 0) ~/ 1000,
        if (selftext.isNotEmpty) 'selftext': selftext,
      };
      // Prefer full i.redd.it/v.redd.it link over thumbnail
      final imgInContent = RegExp(r'https://i\.redd\.it/[A-Za-z0-9._-]+').firstMatch(content)?.group(0);
      final bestLink = (link != null && !link.contains('/comments/')) ? link : imgInContent;
      _media(d, bestLink, thumb);
      rows.add(d);
    }
    return PublicPage(rows, rows.length >= 25 ? rows.last['name'] as String : null, 'reddit.com RSS');
  }
}

/// Parser for old.reddit.com HTML listings (used when .json is blocked or via signed-in cookies).
class OldRedditHtml {
  static PublicPage parse(String html, String fallbackAuthor) {
    final rows = <Map<String, dynamic>>[];
    final thingRe = RegExp(r'<div class="[^"]*\bthing\b[^"]*"([^>]*)>', caseSensitive: false);
    final matches = thingRe.allMatches(html).toList();
    for (var i = 0; i < matches.length; i++) {
      final m = matches[i];
      final attrs = m.group(1) ?? '';
      if (attrs.contains('data-promoted="true"')) continue;
      final fullId = RegExp(r'data-fullname="(t3_[a-z0-9]+)"').firstMatch(attrs)?.group(1);
      if (fullId == null) continue;
      final id = fullId.substring(3);
      final end = i + 1 < matches.length ? matches[i + 1].start : html.length;
      final chunk = html.substring(m.start, end > m.start + 6000 ? m.start + 6000 : end);

      final sub = RegExp(r'data-subreddit="([^"]+)"').firstMatch(attrs)?.group(1) ?? '';
      final author = RegExp(r'data-author="([^"]+)"').firstMatch(attrs)?.group(1) ?? fallbackAuthor;
      final perm = _unhtml(RegExp(r'data-permalink="([^"]+)"').firstMatch(attrs)?.group(1) ?? '');
      final dest = _unhtml(RegExp(r'data-url="([^"]+)"').firstMatch(attrs)?.group(1) ?? '');
      final tsMs = int.tryParse(RegExp(r'data-timestamp="(\d+)"').firstMatch(attrs)?.group(1) ?? '') ?? 0;
      final score = int.tryParse(RegExp(r'data-score="(-?\d+)"').firstMatch(attrs)?.group(1) ?? '') ?? 0;
      final comments = int.tryParse(RegExp(r'data-comments-count="(\d+)"').firstMatch(attrs)?.group(1) ?? '') ?? 0;
      final nsfw = attrs.contains('data-nsfw="true"') || chunk.contains('nsfw-stamp');
      final titleMatch = RegExp(r'<a[^>]*class="[^"]*\btitle\b[^"]*"[^>]*>(.*?)</a>', dotAll: true).firstMatch(chunk);
      final title = titleMatch == null ? '' : _stripHtml(titleMatch.group(1)!);
      final flairMatch = RegExp(r'<span class="linkflairlabel"[^>]*>(.*?)</span>', dotAll: true).firstMatch(chunk);
      final flair = flairMatch == null ? null : _stripHtml(flairMatch.group(1)!);
      var thumb = _unhtml(RegExp(r'<a[^>]*class="thumbnail[^"]*"[^>]*>.*?<img[^>]*src="([^"]+)"', dotAll: true).firstMatch(chunk)?.group(1) ?? '');
      if (thumb.startsWith('//')) thumb = 'https:$thumb';

      final d = <String, dynamic>{
        'id': id,
        'name': fullId,
        'title': title,
        'subreddit': sub,
        'author': author,
        'permalink': perm,
        'created_utc': tsMs ~/ 1000,
        'score': score,
        'num_comments': comments,
        'over_18': nsfw,
        if (flair != null && flair.isNotEmpty) 'link_flair_text': flair,
      };
      final cleanDest = dest.startsWith('/r/') ? 'https://www.reddit.com$dest' : dest;
      _media(d, cleanDest.contains('/comments/') ? null : cleanDest, thumb.startsWith('http') ? thumb : null);
      rows.add(d);
    }
    final next = RegExp(r'rel="nofollow next"[^>]*href="[^"]*after=(t3_[a-z0-9]+)"').firstMatch(html)?.group(1) ??
        RegExp(r'href="[^"]*after=(t3_[a-z0-9]+)"[^>]*rel="nofollow next"').firstMatch(html)?.group(1);
    return PublicPage(rows, next, 'old.reddit.com');
  }
}

class Redlib {
  static final _clearance = <String, String>{};

  @visibleForTesting
  static Future<String> Function(String origin) botCheckSolver = _solveViaPlatform;

  static Future<String> _solveViaPlatform(String origin) async {
    try {
      return await _cookieCh.invokeMethod<String>('solveBotCheck', {'origin': origin, 'timeoutMs': 12000}) ?? '';
    } catch (_) {
      return '';
    }
  }

  static String _prefsCookie(String base) {
    final parts = <String>[
      'use_hls=on',
      if (!hideAdult.value) 'show_nsfw=on',
      if ((_clearance[base] ?? '').isNotEmpty) _clearance[base]!,
    ];
    return parts.join('; ');
  }

  /// Map Redlib's proxied media paths back to the original i.redd.it, preview.redd.it, and v.redd.it URLs.
  static String unproxyUrl(String base, String p) {
    p = _unhtml(p);
    if (p.startsWith('/img/')) return 'https://i.redd.it/${p.substring(5)}';
    if (p.startsWith('/preview/pre/')) return 'https://preview.redd.it/${p.substring(13)}';
    if (p.startsWith('/preview/external-pre/')) return 'https://external-preview.redd.it/${p.substring(22)}';
    final v = RegExp(r'^/vid/([A-Za-z0-9]+)(?:/|$)').firstMatch(p);
    if (v != null) return 'https://v.redd.it/${v.group(1)}';
    final t = RegExp(r'^/thumb/([a-z])/(.+)$').firstMatch(p);
    if (t != null) return 'https://${t.group(1)}.thumbs.redditmedia.com/${t.group(2)}';
    return p.startsWith('http') ? p : '$base$p';
  }

  static int _date(String s) {
    // "Oct 09 2026, 16:14:29 UTC"
    const mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final m = RegExp(r'(\w{3}) (\d+) (\d{4}), (\d+):(\d+):(\d+)').firstMatch(s);
    if (m == null) return 0;
    final mi = mon.indexOf(m.group(1)!) + 1;
    if (mi <= 0) return 0;
    return DateTime.utc(int.parse(m.group(3)!), mi, int.parse(m.group(2)!), int.parse(m.group(4)!), int.parse(m.group(5)!),
                int.parse(m.group(6)!))
            .millisecondsSinceEpoch ~/
        1000;
  }

  static int _parseCount(String? raw) {
    if (raw == null || raw.isEmpty) return 0;
    final t = raw.trim().toLowerCase().replaceAll(',', '');
    final km = RegExp(r'^(-?\d+(?:\.\d+)?)k$').firstMatch(t);
    if (km != null) return (double.parse(km.group(1)!) * 1000).round();
    return int.tryParse(t) ?? 0;
  }

  static PublicPage parse(String base, String html, String name) {
    final rows = <Map<String, dynamic>>[];
    final host = Uri.parse(base).host;
    final postMatches = RegExp(r'<div class="post([^"]*)" id="([a-z0-9]+)"').allMatches(html).toList();
    for (var mi = 0; mi < postMatches.length; mi++) {
      final pm = postMatches[mi];
      final cls = pm.group(1) ?? '';
      final id = pm.group(2)!;
      final end = mi + 1 < postMatches.length ? postMatches[mi + 1].start : html.length;
      final b = html.substring(pm.end, end);
      final tm = RegExp(r'<h2 class="post_title">.*?<a href="(/r/[^"]+)">(.*?)</a>', dotAll: true).firstMatch(b);
      if (tm == null) continue;
      final perm = _unhtml(tm.group(1)!);
      final sub = RegExp(r'^/r/([^/]+)/').firstMatch(perm)?.group(1) ?? '';
      final author = RegExp(r'class="post_author[^"]*" href="/u/([^"]+)"').firstMatch(b)?.group(1) ?? name;
      final created = _date(RegExp(r'class="created" title="([^"]+)"').firstMatch(b)?.group(1) ?? '');
      final flairM = RegExp(r'<span class="post_flair"[^>]*>(.*?)</span>', dotAll: true).firstMatch(b);
      final flair = flairM == null ? null : _stripHtml(flairM.group(1)!);
      final scoreStr = RegExp(r'class="post_score"[^>]*title="(-?\d+)"').firstMatch(b)?.group(1) ??
          RegExp(r'class="post_score"[^>]*>([^<]+)<').firstMatch(b)?.group(1);
      final commStr = RegExp(r'class="post_comments"[^>]*>(\d[\d,.kK]*)').firstMatch(b)?.group(1);
      final bodyM = RegExp(r'<div class="post_body"[^>]*>(.*?)</div>', dotAll: true).firstMatch(b);
      final selftext = bodyM == null ? '' : _stripHtml(bodyM.group(1)!);
      final nsfw = cls.contains('nsfw') || b.contains('post_nsfw') || b.contains('>NSFW<') || b.contains('over_18');

      final d = <String, dynamic>{
        'id': id,
        'name': 't3_$id',
        'title': _stripHtml(tm.group(2)!),
        'subreddit': sub,
        'author': author,
        'permalink': perm,
        'created_utc': created,
        'score': _parseCount(scoreStr),
        'num_comments': _parseCount(commStr),
        'over_18': nsfw,
        if (flair != null && flair.isNotEmpty) 'link_flair_text': flair,
        if (selftext.isNotEmpty) 'selftext': selftext,
      };

      final mediaEnd = b.indexOf('class="post_footer"');
      final mb = mediaEnd > 0 ? b.substring(0, mediaEnd) : b;
      final vid = RegExp(r'(?:src|href)="(/vid/[^"]+)"').firstMatch(mb)?.group(1);
      final poster = RegExp(r'poster="([^"]+)"').firstMatch(mb)?.group(1);
      final galleryImgs = RegExp(r'href="(/img/[^"]+|/preview/pre/[^"]+)"[^>]*class="gallery_item')
          .allMatches(mb)
          .map((m) => unproxyUrl(base, m.group(1)!))
          .toList();
      final img = RegExp(r'href="(/img/[^"]+|/preview/pre/[^"]+)" class="post_media_image').firstMatch(mb)?.group(1) ??
          RegExp(r'src="(/img/[^"]+)"').firstMatch(mb)?.group(1);
      final thumb = RegExp(r'src="(/thumb/[^"]+|/preview/[^"]+)"').firstMatch(mb)?.group(1);
      final extLink = RegExp(r'class="post_link"[^>]*href="(https?://[^"]+)"').firstMatch(mb)?.group(1);
      final gallery = mb.contains('<span>gallery</span>') || galleryImgs.isNotEmpty;

      if (vid != null) {
        _media(d, unproxyUrl(base, vid), poster == null ? null : unproxyUrl(base, poster));
      } else if (galleryImgs.isNotEmpty) {
        d['is_gallery'] = true;
        d['url'] = 'https://www.reddit.com/gallery/$id';
        final items = <Map<String, dynamic>>[];
        final meta = <String, dynamic>{};
        for (var i = 0; i < galleryImgs.length; i++) {
          final mid = 'g$i';
          items.add({'media_id': mid});
          meta[mid] = {
            'status': 'valid',
            'e': 'Image',
            's': {'u': galleryImgs[i]},
          };
        }
        d['gallery_data'] = {'items': items};
        d['media_metadata'] = meta;
        d['thumbnail'] = galleryImgs.first;
      } else if (img != null) {
        final u = unproxyUrl(base, img);
        _media(d, u, u);
      } else if (gallery) {
        _media(d, 'https://www.reddit.com/gallery/$id', thumb == null ? null : unproxyUrl(base, thumb));
      } else if (extLink != null) {
        _media(d, _unhtml(extLink), thumb == null ? null : unproxyUrl(base, thumb));
      } else if (thumb != null) {
        _media(d, null, unproxyUrl(base, thumb));
      }
      rows.add(d);
    }
    final next = RegExp(r'href="\?[^"]*after=(t3_[a-z0-9]+)"').firstMatch(html)?.group(1);
    return PublicPage(rows, next, host);
  }

  /// Anubis, Cloudflare and "verifying your browser" interstitials that some instances serve instead of the listing.
  static bool isChallenge(String body) {
    final t = body.length > 4000 ? body.substring(0, 4000).toLowerCase() : body.toLowerCase();
    const marks = [
      'not a bot',
      'verifying your browser',
      'checking your browser',
      'anubis',
      'just a moment',
      'checking you are not',
      'oh noes',
      'cf-challenge',
    ];
    return marks.any(t.contains);
  }

  static const mirrorTimeout = Duration(seconds: 8);
  static const budget = Duration(seconds: 22);

  static Future<PublicPage> page(String name, String? after, String ua) =>
      _fetchPath('/user/$name/submitted', {'sort': 'new', 'after': ?after}, name, ua);

  static Future<PublicPage> subPage(String sub, String? after, String ua, {String sort = 'new'}) =>
      _fetchPath('/r/$sub/$sort', {'after': ?after}, '', ua);

  static Future<PublicPage> _fetchPath(String path, Map<String, String> q, String fallbackAuthor, String ua) async {
    // Refresh live instance list in background if stale (fast 6s cap).
    await RedlibConfig.refreshInstances();
    final fails = <String>[];
    final sw = Stopwatch()..start();
    var solvedOnce = false;
    for (final base in RedlibConfig.order) {
      if (_MirrorCooldown.cooling(base)) {
        fails.add('${Uri.parse(base).host}: skipped (failed recently)');
        continue;
      }
      if (sw.elapsed > budget) {
        fails.add('${Uri.parse(base).host}: skipped (time limit)');
        continue;
      }
      final u = Uri.parse('$base$path').replace(queryParameters: q.isEmpty ? null : q);
      try {
        var r = await _get(u, ua, 'text/html', timeout: mirrorTimeout, cookie: _prefsCookie(base));
        if (r.statusCode == 200 && isChallenge(r.body) && !solvedOnce && sw.elapsed < const Duration(seconds: 12)) {
          solvedOnce = true;
          final clearance = await botCheckSolver(base);
          if (clearance.isNotEmpty) {
            _clearance[base] = clearance;
            r = await _get(u, ua, 'text/html', timeout: mirrorTimeout, cookie: _prefsCookie(base));
          }
        }
        _check(r, u);
        if (isChallenge(r.body)) {
          throw PublicFail('bot check page', 'from $u\n${_snip(r.body)}');
        }
        if (!r.body.contains('class="post') && !r.body.contains('id="posts"')) {
          throw PublicFail('no listing (challenge/blocked page)', 'from $u\n${_snip(r.body)}');
        }
        final p = parse(base, r.body, fallbackAuthor);
        if (p.rows.isEmpty && q['after'] == null) {
          throw PublicFail('empty page', 'from $u');
        }
        _MirrorCooldown.ok(base);
        return p;
      } on PublicFail catch (e) {
        if (e.why != 'empty page') _MirrorCooldown.fail(base);
        fails.add('${Uri.parse(base).host}: ${e.why}');
      }
    }
    throw PublicFail('all instances failed', fails.join('\n'));
  }

  /// Settings or "Try live again": give every mirror a fresh chance and refresh instance list.
  static void clearCooldown() {
    _MirrorCooldown.clear();
    _clearance.clear();
    RedlibConfig.resetDiscovery();
  }
}
