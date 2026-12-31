import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../archive.dart';
import '../models.dart';
import 'adaptive_loop.dart';
import 'arctic_shift.dart';
import 'http_client.dart';
import 'independent_archives.dart';
import 'local_archive.dart';
import 'reddit_urls.dart';

/// Settings toggle: "Show recovered deleted posts" (default ON).
final showRecoveredPosts = ValueNotifier<bool>(true);

Future<void> loadRecoveryPrefs() async {
  try {
    final sp = await SharedPreferences.getInstance();
    showRecoveredPosts.value = sp.getBool('show_recovered_posts') ?? true;
  } catch (_) {}
}

Future<void> setShowRecoveredPosts(bool v) async {
  showRecoveredPosts.value = v;
  try {
    final sp = await SharedPreferences.getInstance();
    await sp.setBool('show_recovered_posts', v);
  } catch (_) {}
}

/// True if raw Reddit post JSON represents a deleted or removed post.
bool isDeletedOrRemovedJson(Map<String, dynamic> d) {
  final cat = (d['removed_by_category'] ?? '').toString().trim();
  if (cat.isNotEmpty) return true;
  if (d['removed'] == true) return true;
  final title = (d['title'] ?? '').toString().trim().toLowerCase();
  if (title == '[deleted by user]' || title == '[removed]' || title == '[deleted]') return true;
  final selftext = (d['selftext'] ?? '').toString().trim().toLowerCase();
  final author = (d['author'] ?? '').toString().trim().toLowerCase();
  final url = (d['url_overridden_by_dest'] ?? d['url'] ?? '').toString().trim().toLowerCase();
  if (url.contains('i.imgur.com/removed.png') || url.endsWith('/removed.png')) return true;
  if ((selftext == '[removed]' || selftext == '[deleted]') && d['is_self'] == true) return true;
  if (author == '[deleted]' && (selftext == '[deleted]' || selftext == '[removed]' || url.isEmpty)) return true;
  return false;
}

bool isDeletedOrRemovedPost(Post p) {
  if (p.raw['_hobee_recovered'] == true) return false;
  if (isDeletedOrRemovedJson(p.raw)) return true;
  final author = p.author.trim().toLowerCase();
  if (author == '[deleted]' && p.media.isEmpty) return true;
  return false;
}

bool isDeletedOrRemovedComment(Map<String, dynamic> c) {
  final body = (c['body'] ?? '').toString().trim().toLowerCase();
  final author = (c['author'] ?? '').toString().trim().toLowerCase();
  return body == '[deleted]' || body == '[removed]' || (author == '[deleted]' && body.isEmpty);
}

/// Deduplicates posts by id, preserving order and preferring live/richer copies.
List<Post> dedupePostsById(Iterable<Post> posts) {
  final map = <String, Post>{};
  final order = <String>[];
  for (final p in posts) {
    if (p.id.isEmpty) continue;
    final prev = map[p.id];
    if (prev == null) {
      map[p.id] = p;
      order.add(p.id);
    } else if (prev.media.isEmpty && p.media.isNotEmpty) {
      map[p.id] = p;
    }
  }
  return [for (final id in order) map[id]!];
}

/// Recovery service for deleted/removed posts, comments, and media.
/// - Checks Hobee's on-device LocalArchive first (instant, zero network).
/// - Batches PullPush ID lookups (ids=a,b,c) with retry to avoid sequential timeouts.
/// - Races remaining network sources in parallel (original media URLs, custom archive,
///   PullPush, Arctic Shift when healthy, Wayback Machine) taking the first good result
///   and cancelling the rest.
/// - Verifies recovered media URLs directly (i.redd.it, preview.redd.it, v.redd.it
///   HLS/DASH_1080..DASH_720 + audio) and falls back to Wayback id_ raw media snapshots.
class MediaRecovery {
  static final MediaRecovery i = MediaRecovery._();
  MediaRecovery._();

  final Map<String, Post?> _postCache = {};
  final Map<String, Map<String, dynamic>?> _commentCache = {};

  void clearCache() {
    _postCache.clear();
    _commentCache.clear();
  }

  static String _mediaHostOf(Post p) {
    final u = p.media.isNotEmpty ? p.media.first.url : (p.raw['url_overridden_by_dest'] ?? p.raw['url'] ?? '').toString();
    final host = Uri.tryParse(u)?.host.toLowerCase() ?? '';
    return host.isNotEmpty ? host : 'reddit.com';
  }

  static Post _markRecovered(Post p, String via) {
    final raw = Map<String, dynamic>.from(p.raw);
    raw['_hobee_recovered'] = true;
    raw['_hobee_recovered_via'] = via;
    return Post(p.id, p.title, p.subreddit, p.author, p.permalink, p.created, p.media, raw);
  }

  /// Build direct candidate URLs for a v.redd.it video base (HLS, DASH_1080..DASH_480 + audio).
  static List<String> vRedditCandidates(String baseUrl) {
    final m = RegExp(r'^https?://v\.redd\.it/([A-Za-z0-9]+)').firstMatch(baseUrl);
    if (m == null) return const [];
    final base = 'https://v.redd.it/${m.group(1)}';
    return [
      '$base/HLSPlaylist.m3u8',
      '$base/DASH_1080.mp4',
      '$base/DASH_720.mp4',
      '$base/DASH_480.mp4',
      '$base/CMAF_720.mp4',
      '$base/DASH_AUDIO_128.mp4',
      '$base/DASH_audio.mp4',
    ];
  }

  /// Filter a list of posts: keep live posts, batch-recover deleted posts if enabled,
  /// and drop posts that cannot be recovered at all.
  Future<List<Post>> filterAndRecover(
    List<Post> posts, {
    bool recoverDeleted = true,
    int maxRecoverPerPage = 8,
    CancelToken? cancel,
  }) async {
    final deduped = dedupePostsById(posts);
    final toRecover = <Post>[];
    for (final p in deduped) {
      if (isDeletedOrRemovedPost(p) && recoverDeleted && showRecoveredPosts.value && toRecover.length < maxRecoverPerPage) {
        toRecover.add(p);
      }
    }

    final recoveredMap = <String, Post>{};
    if (toRecover.isNotEmpty) {
      // 1) Check local archive & cache first for all candidates.
      final needNetwork = <Post>[];
      for (final p in toRecover) {
        cancel?.throwIfCancelled();
        if (_postCache.containsKey(p.id)) {
          final cached = _postCache[p.id];
          if (cached != null) recoveredMap[p.id] = cached;
          continue;
        }
        final local = await LocalArchive.i.getPost(p.id);
        if (local != null && !isDeletedOrRemovedPost(local)) {
          final res = _markRecovered(local, 'local_archive');
          _postCache[p.id] = res;
          recoveredMap[p.id] = res;
        } else {
          needNetwork.add(p);
        }
      }

      // 2) Batch PullPush lookup (single request ids=a,b,c) for all remaining posts at once!
      if (needNetwork.isNotEmpty) {
        final ids = [for (final p in needNetwork) p.id];
        final batchRows = await _tryPullPushBatch('api.pullpush.io', ids, cancel: cancel);
        final stillMissing = <Post>[];
        for (final p in needNetwork) {
          final hit = batchRows[p.id];
          if (hit != null) {
            final marked = _markRecovered(hit, 'pullpush');
            _postCache[p.id] = marked;
            recoveredMap[p.id] = marked;
            AdaptiveLoop.i.recordRecovery(_mediaHostOf(hit), 'pullpush', true);
            LocalArchive.i.enqueuePosts([marked]);
          } else {
            stillMissing.add(p);
          }
        }

        // 3) For any posts PullPush missed, race remaining sources in parallel per post.
        if (stillMissing.isNotEmpty) {
          final results = await Future.wait([
            for (final p in stillMissing) _raceNetworkRecovery(p, skipPullPush: true, cancel: cancel),
          ]);
          for (var idx = 0; idx < stillMissing.length; idx++) {
            final p = stillMissing[idx];
            final rec = results[idx];
            _postCache[p.id] = rec;
            if (rec != null) {
              recoveredMap[p.id] = rec;
              LocalArchive.i.enqueuePosts([rec]);
            }
          }
        }
      }
    }

    final out = <Post>[];
    for (final p in deduped) {
      if (!isDeletedOrRemovedPost(p)) {
        out.add(p);
      } else {
        final rec = recoveredMap[p.id];
        if (rec != null) out.add(rec);
      }
    }
    return out;
  }

  /// Attempts to recover a single deleted/removed post. Checks LocalArchive first,
  /// then races all eligible network recovery sources in parallel and cancels losers.
  Future<Post?> recoverPost(Post post, {CancelToken? cancel}) async {
    if (_postCache.containsKey(post.id)) return _postCache[post.id];

    // 1) Local on-device archive is ALWAYS checked first (instant, zero network).
    final local = await LocalArchive.i.getPost(post.id);
    if (local != null && !isDeletedOrRemovedPost(local)) {
      final res = _markRecovered(local, 'local_archive');
      _postCache[post.id] = res;
      return res;
    }

    final found = await _raceNetworkRecovery(post, skipPullPush: false, cancel: cancel);
    _postCache[post.id] = found;
    if (found != null) LocalArchive.i.enqueuePosts([found]);
    return found;
  }

  /// Races network recovery sources in parallel, returns the first valid result,
  /// and cancels the remaining in-flight requests via a shared child CancelToken.
  Future<Post?> _raceNetworkRecovery(Post post, {required bool skipPullPush, CancelToken? cancel}) async {
    final host = _mediaHostOf(post);
    final customHost = LocalArchive.customArchiveHost.value;
    final defaultOrder = <String>[
      'original_media',
      if (customHost.isNotEmpty) 'custom_archive',
      if (!skipPullPush) 'pullpush',
      if (!ArchiveHealth.isDown(ArchiveProvider.arcticShift)) 'arctic_shift',
      'wayback',
      'archive_today',
    ];
    final ordered = AdaptiveLoop.i.rankRecoverySources(host, defaultOrder);
    if (ordered.isEmpty) return null;

    final raceCancel = CancelToken();
    final completer = Completer<Post?>();
    var remaining = ordered.length;

    Future<void> runOne(String src) async {
      Post? hit;
      try {
        if (cancel?.isCancelled == true || raceCancel.isCancelled) return;
        switch (src) {
          case 'original_media':
            hit = await _tryOriginalMedia(post, cancel: raceCancel);
          case 'custom_archive':
            final m = await _tryPullPushBatch(customHost, [post.id], cancel: raceCancel);
            hit = m[post.id];
          case 'pullpush':
            final m = await _tryPullPushBatch('api.pullpush.io', [post.id], cancel: raceCancel);
            hit = m[post.id];
          case 'arctic_shift':
            hit = await _tryArcticShiftPost(post.id, cancel: raceCancel);
          case 'wayback':
            hit = await IndependentArchives.i.recoverPostViaWayback(post);
          case 'archive_today':
            final canon = normalizeRedditUrl(post.permalink.isNotEmpty ? post.permalink : '/comments/${post.id}/');
            final snap = await IndependentArchives.i.archiveTodaySnapshot(canon);
            if (snap != null) {
              final merged = Map<String, dynamic>.from(post.raw)
                ..['url'] = snap
                ..['removed_by_category'] = null
                ..['_hobee_recovered'] = true
                ..['_hobee_recovered_from'] = 'archive_today';
              hit = Post.fromJson(merged);
            }
        }
        AdaptiveLoop.i.recordRecovery(host, src, hit != null);
        if (hit != null && !completer.isCompleted) {
          raceCancel.cancel();
          completer.complete(_markRecovered(hit, src));
        }
      } catch (_) {
        AdaptiveLoop.i.recordRecovery(host, src, false);
      } finally {
        remaining--;
        if (remaining == 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }
    }

    for (final src in ordered) {
      unawaited(runOne(src));
    }
    return completer.future;
  }

  /// Attempts to recover a deleted/removed comment by ID (local archive -> parallel network).
  Future<Map<String, dynamic>?> recoverComment(Map<String, dynamic> comment, {CancelToken? cancel}) async {
    final id = (comment['id'] ?? '').toString().replaceFirst(RegExp(r'^t1_'), '').trim();
    if (id.isEmpty) return null;
    if (_commentCache.containsKey(id)) return _commentCache[id];

    // 1) Local archive first.
    final local = await LocalArchive.i.getComment(id);
    if (local != null && !isDeletedOrRemovedComment(local)) {
      final res = {...local, '_hobee_recovered': true, '_hobee_recovered_via': 'local_archive'};
      _commentCache[id] = res;
      return res;
    }

    // 2) Race Custom Archive, PullPush (with retry), and Arctic Shift in parallel.
    final customHost = LocalArchive.customArchiveHost.value;
    final tasks = <Future<Map<String, dynamic>?>>[
      if (customHost.isNotEmpty) _tryPullPushLikeComment(customHost, id, via: 'custom_archive', cancel: cancel),
      _tryPullPushLikeComment('api.pullpush.io', id, via: 'pullpush', cancel: cancel),
      if (!ArcticShiftClient.i.isDown && !ArchiveHealth.isDown(ArchiveProvider.arcticShift)) _tryArcticShiftComment(id, cancel: cancel),
    ];
    final results = await Future.wait(tasks);
    final winner = results.whereType<Map<String, dynamic>>().firstOrNull;
    _commentCache[id] = winner;
    return winner;
  }

  /// Probe direct media URLs (including v.redd.it HLS/DASH_1080..DASH_480) to confirm live bytes.
  Future<Post?> _tryOriginalMedia(Post post, {CancelToken? cancel}) async {
    final candidates = <String>[
      for (final m in post.media) ...[
        if (m.url.startsWith('http')) m.url,
        if (m.hls != null && m.hls!.startsWith('http')) m.hls!,
        if (m.preview != null && m.preview!.startsWith('http')) m.preview!,
        if (m.redditVideo) ...vRedditCandidates(m.url),
      ],
    ];
    final rawUrl = (post.raw['url_overridden_by_dest'] ?? post.raw['url'] ?? '').toString();
    if (rawUrl.startsWith('http') &&
        RegExp(r'(i\.redd\.it|preview\.redd\.it|v\.redd\.it|imgur\.com|redgifs\.com)', caseSensitive: false).hasMatch(rawUrl)) {
      candidates.add(rawUrl);
      if (rawUrl.contains('v.redd.it')) candidates.addAll(vRedditCandidates(rawUrl));
    }
    for (final u in candidates.toSet()) {
      cancel?.throwIfCancelled();
      if (u.contains('removed.png')) continue;
      try {
        final uri = Uri.parse(u);
        final r = await HobeeHttp.i.get(
          uri,
          headers: {'User-Agent': HobeeHttp.defaultBrowserUa, 'Range': 'bytes=0-1'},
          timeout: const Duration(seconds: 6),
          maxRetries: 0,
          cancel: cancel,
        );
        if (r.statusCode == 200 || r.statusCode == 206) {
          final ct = (r.headers['content-type'] ?? '').toLowerCase();
          if (ct.startsWith('image/') || ct.startsWith('video/') || ct.contains('mpegurl') || ct.contains('octet-stream')) {
            final raw = Map<String, dynamic>.from(post.raw)
              ..remove('removed_by_category')
              ..remove('removed');
            final rebuilt = Post.fromJson(raw);
            if (rebuilt != null && rebuilt.media.isNotEmpty) return rebuilt;
          }
        }
      } catch (_) {}
    }
    return null;
  }

  /// Batched PullPush-compatible submission lookup (ids=a,b,c) with 1 automatic retry.
  Future<Map<String, Post>> _tryPullPushBatch(
    String host,
    List<String> ids, {
    CancelToken? cancel,
  }) async {
    final cleanIds = [for (final id in ids) id.replaceFirst(RegExp(r'^t3_'), '').trim()].where((s) => s.isNotEmpty).toList();
    if (cleanIds.isEmpty) return const {};
    final isPullPush = host == 'api.pullpush.io';
    if (isPullPush && ArchiveHealth.isDown(ArchiveProvider.pullpush)) return const {};
    try {
      final r = await HobeeHttp.i.get(
        Uri.https(host, '/reddit/search/submission/', {'ids': cleanIds.join(',')}),
        headers: {'User-Agent': HobeeHttp.defaultBrowserUa, 'Accept': 'application/json'},
        timeout: const Duration(seconds: 8),
        maxRetries: 0,
        cancel: cancel,
      );
      if (r.statusCode != 200) {
        if (isPullPush && (r.statusCode == 403 || r.statusCode >= 500)) {
          ArchiveHealth.markDown(ArchiveProvider.pullpush, 'HTTP ${r.statusCode}');
        }
        return const {};
      }
      if (isPullPush) ArchiveHealth.markUp(ArchiveProvider.pullpush);
      final j = jsonDecode(r.body);
      final data = j is Map ? j['data'] : null;
      if (data is! List) return const {};
      final out = <String, Post>{};
      for (final item in data) {
        if (item is! Map) continue;
        final row = Map<String, dynamic>.from(item)
          ..remove('removed_by_category')
          ..remove('removed');
        final rebuilt = Post.fromJson(row);
        if (rebuilt == null) continue;
        final t = rebuilt.title.trim().toLowerCase();
        final hasTitle = t.isNotEmpty && t != '[deleted by user]' && t != '[removed]' && t != '[deleted]';
        if (hasTitle || rebuilt.media.isNotEmpty) {
          out[rebuilt.id] = rebuilt;
        }
      }
      return out;
    } catch (e) {
      if (isPullPush) ArchiveHealth.markDown(ArchiveProvider.pullpush, '$e');
      return const {};
    }
  }

  Future<Map<String, dynamic>?> _tryPullPushLikeComment(
    String host,
    String id, {
    required String via,
    CancelToken? cancel,
  }) async {
    try {
      final r = await HobeeHttp.i.get(
        Uri.https(host, '/reddit/search/comment/', {'ids': id}),
        headers: {'User-Agent': HobeeHttp.defaultBrowserUa, 'Accept': 'application/json'},
        timeout: const Duration(seconds: 30),
        maxRetries: 1,
        cancel: cancel,
      );
      if (r.statusCode != 200) return null;
      final j = jsonDecode(r.body);
      final data = j is Map ? j['data'] : null;
      if (data is List && data.isNotEmpty && data.first is Map) {
        final row = Map<String, dynamic>.from(data.first as Map);
        if (isDeletedOrRemovedComment(row)) return null;
        return {...row, '_hobee_recovered': true, '_hobee_recovered_via': via};
      }
    } catch (_) {}
    return null;
  }

  Future<Post?> _tryArcticShiftPost(String id, {CancelToken? cancel}) async {
    try {
      final host = ArchiveConfig.arcticShiftHost.value;
      final r = await HobeeHttp.i.get(
        Uri.https(host, '/api/posts/ids', {'ids': id}),
        headers: {'User-Agent': HobeeHttp.defaultBrowserUa, 'Accept': 'application/json'},
        timeout: const Duration(seconds: 8),
        maxRetries: 0,
        cancel: cancel,
      );
      if (r.statusCode != 200) return null;
      final j = jsonDecode(r.body);
      final data = j is Map ? j['data'] : null;
      if (data is List && data.isNotEmpty && data.first is Map) {
        final row = Map<String, dynamic>.from(data.first as Map)
          ..remove('removed_by_category')
          ..remove('removed');
        final rebuilt = Post.fromJson(row);
        if (rebuilt == null) return null;
        final t = rebuilt.title.trim().toLowerCase();
        final hasTitle = t.isNotEmpty && t != '[deleted by user]' && t != '[removed]' && t != '[deleted]';
        if (!hasTitle && rebuilt.media.isEmpty) return null;
        return rebuilt;
      }
    } catch (_) {}
    return null;
  }

  Future<Map<String, dynamic>?> _tryArcticShiftComment(String id, {CancelToken? cancel}) async {
    try {
      final host = ArchiveConfig.arcticShiftHost.value;
      final r = await HobeeHttp.i.get(
        Uri.https(host, '/api/comments/ids', {'ids': id}),
        headers: {'User-Agent': HobeeHttp.defaultBrowserUa, 'Accept': 'application/json'},
        timeout: const Duration(seconds: 8),
        maxRetries: 0,
        cancel: cancel,
      );
      if (r.statusCode != 200) return null;
      final j = jsonDecode(r.body);
      final data = j is Map ? j['data'] : null;
      if (data is List && data.isNotEmpty && data.first is Map) {
        final row = Map<String, dynamic>.from(data.first as Map);
        if (isDeletedOrRemovedComment(row)) return null;
        return {...row, '_hobee_recovered': true, '_hobee_recovered_via': 'arctic_shift'};
      }
    } catch (_) {}
    return null;
  }

  /// Checks Wayback Machine for raw id_ snapshots of both the media URLs and the post permalink.

  /// Query archive.org availability API and return the raw id_ snapshot URL if available.
  static Future<String?> waybackRawSnapshot(String targetUrl, {CancelToken? cancel}) async {
    try {
      final r = await HobeeHttp.i.get(
        Uri.https('archive.org', '/wayback/available', {'url': targetUrl}),
        headers: {'User-Agent': HobeeHttp.defaultBrowserUa, 'Accept': 'application/json'},
        timeout: const Duration(seconds: 10),
        maxRetries: 0,
        cancel: cancel,
      );
      if (r.statusCode != 200) return null;
      final j = jsonDecode(r.body);
      final snaps = j is Map ? j['archived_snapshots'] : null;
      final closest = snaps is Map ? snaps['closest'] : null;
      if (closest is Map && closest['available'] == true && closest['timestamp'] != null) {
        final ts = closest['timestamp'].toString();
        return 'https://web.archive.org/web/${ts}id_/$targetUrl';
      }
    } catch (_) {}
    return null;
  }
}
