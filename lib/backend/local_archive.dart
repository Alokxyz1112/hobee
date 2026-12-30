import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import '../models.dart';
import 'scheduler.dart';

/// Hobee's own on-device archive:
/// - SQLite store for every live post & comment loaded (id, subreddit, author, title,
///   selftext, created, permalink, media_urls, raw_json).
/// - Size-capped disk cache for media files (default 1 GB, adjustable in Settings,
///   with age & LRU size pruning and Clear archive).
/// - Pluggable custom archive host URL (PullPush/Arctic Shift-compatible API shape,
///   empty by default until user configures a self-hosted mirror later).
class LocalArchive {
  static final LocalArchive i = LocalArchive._();
  LocalArchive._();

  static const _kMaxCacheMb = 'local_archive_max_mb';
  static const _kCustomHost = 'custom_archive_host';
  static const int defaultMaxCacheMb = 1024; // 1 GB
  static const Duration maxPostAge = Duration(days: 90);

  static final maxCacheMb = ValueNotifier<int>(defaultMaxCacheMb);
  static final customArchiveHost = ValueNotifier<String>('');

  Database? _db;
  final List<Post> _pendingPosts = [];
  final List<Map<String, dynamic>> _pendingComments = [];

  @visibleForTesting
  Future<Directory> Function()? cacheDirProvider;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  static Future<void> loadPrefs() async {
    try {
      final sp = await SharedPreferences.getInstance();
      maxCacheMb.value = (sp.getInt(_kMaxCacheMb) ?? defaultMaxCacheMb).clamp(128, 10240);
      customArchiveHost.value = (sp.getString(_kCustomHost) ?? '').trim();
    } catch (_) {}
  }

  static Future<void> setMaxCacheMb(int mb) async {
    final clamped = mb.clamp(128, 10240);
    maxCacheMb.value = clamped;
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setInt(_kMaxCacheMb, clamped);
    } catch (_) {}
    await i.pruneMediaCache();
  }

  static Future<void> setCustomArchiveHost(String host) async {
    var clean = host.trim();
    if (clean.isNotEmpty) {
      clean = clean.replaceFirst(RegExp(r'^https?://'), '').replaceAll(RegExp(r'/+$'), '');
    }
    customArchiveHost.value = clean;
    try {
      final sp = await SharedPreferences.getInstance();
      if (clean.isEmpty) {
        await sp.remove(_kCustomHost);
      } else {
        await sp.setString(_kCustomHost, clean);
      }
    } catch (_) {}
  }

  Future<Database> get db async {
    if (_db != null) return _db!;
    _db = await openDatabase(
      p.join(await getDatabasesPath(), 'hobee_local_archive.db'),
      version: 1,
      onCreate: (d, v) async {
        await d.execute(
          'CREATE TABLE archive_posts('
          'id TEXT PRIMARY KEY, subreddit TEXT, author TEXT, title TEXT, selftext TEXT, '
          'created INTEGER, permalink TEXT, media_urls TEXT, raw_json TEXT, saved_at INTEGER)',
        );
        await d.execute('CREATE INDEX idx_ap_saved ON archive_posts(saved_at)');
        await d.execute('CREATE INDEX idx_ap_sub ON archive_posts(subreddit, created)');
        await d.execute(
          'CREATE TABLE archive_comments('
          'id TEXT PRIMARY KEY, post_id TEXT, author TEXT, body TEXT, created INTEGER, saved_at INTEGER)',
        );
        await d.execute('CREATE INDEX idx_ac_post ON archive_comments(post_id)');
      },
    );
    return _db!;
  }

  /// Close & reset handle (used in tests).
  @visibleForTesting
  Future<void> resetForTest() async {
    await _db?.close();
    _db = null;
    _pendingPosts.clear();
    _pendingComments.clear();
  }

  /// Collects all media URLs (originals, galleries, HLS/DASH, previews) for a post.
  static List<String> extractMediaUrls(Post post) {
    final urls = <String>{};
    for (final m in post.media) {
      if (m.url.isNotEmpty) urls.add(m.url);
      if (m.hls != null && m.hls!.isNotEmpty) urls.add(m.hls!);
      if (m.preview != null && m.preview!.isNotEmpty) urls.add(m.preview!);
      if (m.thumb.isNotEmpty) urls.add(m.thumb);
    }
    return urls.toList();
  }

  /// Queue live posts for batched background ingest so feed scrolling never stalls.
  void enqueuePosts(Iterable<Post> posts) {
    var added = 0;
    for (final post in posts) {
      if (post.id.isEmpty) continue;
      // Only archive real live posts, never overwrite with [deleted]/[removed] shells.
      final author = post.author.trim().toLowerCase();
      final title = post.title.trim().toLowerCase();
      if (author == '[deleted]' && post.media.isEmpty) continue;
      if (title == '[deleted by user]' || title == '[removed]') continue;
      _pendingPosts.add(post);
      added++;
    }
    if (added == 0) return;
    BackendScheduler.i.scheduleDebounced(
      'local_archive_ingest',
      const Duration(milliseconds: 500),
      (_) => flushIngest(),
      maxRetries: 1,
    );
  }

  /// Queue live comments for batched background ingest.
  void enqueueComments(Iterable<Map<String, dynamic>> comments) {
    var added = 0;
    for (final c in comments) {
      final id = (c['id'] ?? '').toString().trim();
      final body = (c['body'] ?? '').toString().trim();
      if (id.isEmpty || body.isEmpty || body == '[deleted]' || body == '[removed]') continue;
      _pendingComments.add(c);
      added++;
    }
    if (added == 0) return;
    BackendScheduler.i.scheduleDebounced(
      'local_archive_ingest',
      const Duration(milliseconds: 500),
      (_) => flushIngest(),
      maxRetries: 1,
    );
  }

  /// Flush queued posts and comments to SQLite in a single transaction batch.
  Future<int> flushIngest() async {
    if (_pendingPosts.isEmpty && _pendingComments.isEmpty) return 0;
    final postsBatch = List<Post>.from(_pendingPosts);
    final commentsBatch = List<Map<String, dynamic>>.from(_pendingComments);
    _pendingPosts.clear();
    _pendingComments.clear();

    final d = await db;
    final ts = now().millisecondsSinceEpoch;
    final b = d.batch();
    for (final post in postsBatch) {
      // INSERT OR IGNORE keeps the earliest live snapshot if a post is later deleted!
      b.insert(
        'archive_posts',
        {
          'id': post.id,
          'subreddit': post.subreddit,
          'author': post.author,
          'title': post.title,
          'selftext': (post.raw['selftext'] ?? '').toString(),
          'created': post.created,
          'permalink': post.permalink,
          'media_urls': jsonEncode(extractMediaUrls(post)),
          'raw_json': post.encode(),
          'saved_at': ts,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
    for (final c in commentsBatch) {
      b.insert(
        'archive_comments',
        {
          'id': (c['id'] ?? '').toString(),
          'post_id': (c['link_id'] ?? c['post_id'] ?? '').toString(),
          'author': (c['author'] ?? '').toString(),
          'body': (c['body'] ?? '').toString(),
          'created': ((c['created_utc'] ?? 0) as num).toInt(),
          'saved_at': ts,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
    await b.commit(noResult: true);
    return postsBatch.length + commentsBatch.length;
  }

  /// Look up a previously archived post by Reddit post ID (e.g. 'abc123').
  Future<Post?> getPost(String id) async {
    final cleanId = id.replaceFirst(RegExp(r'^t3_'), '').trim();
    if (cleanId.isEmpty) return null;
    final d = await db;
    final rows = await d.query('archive_posts', where: 'id=?', whereArgs: [cleanId], limit: 1);
    if (rows.isEmpty) return null;
    try {
      final raw = jsonDecode(rows.first['raw_json'] as String);
      if (raw is Map) {
        return Post.fromJson(Map<String, dynamic>.from(raw));
      }
    } catch (_) {}
    return null;
  }

  /// Look up a previously archived comment by Reddit comment ID.
  Future<Map<String, dynamic>?> getComment(String id) async {
    final cleanId = id.replaceFirst(RegExp(r'^t1_'), '').trim();
    if (cleanId.isEmpty) return null;
    final d = await db;
    final rows = await d.query('archive_comments', where: 'id=?', whereArgs: [cleanId], limit: 1);
    if (rows.isEmpty) return null;
    final r = rows.first;
    return {
      'id': r['id'],
      'link_id': r['post_id'],
      'author': r['author'],
      'body': r['body'],
      'created_utc': r['created'],
    };
  }

  Future<Directory> _mediaCacheDir() async {
    final base = cacheDirProvider != null ? await cacheDirProvider!() : await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'hobee_archive_media'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static String _cacheKeyForUrl(String url) {
    // Stable filesystem-safe filename derived from URL hash + extension.
    final extMatch = RegExp(r'\.(jpe?g|png|webp|gif|mp4|m3u8)(?:\?|$)', caseSensitive: false).firstMatch(url);
    final ext = extMatch != null ? '.${extMatch.group(1)!.toLowerCase()}' : '.bin';
    var h = 0x811c9dc5;
    for (final cu in url.codeUnits) {
      h ^= cu;
      h = (h * 0x01000193) & 0xffffffff;
    }
    return '${h.toRadixString(16).padLeft(8, '0')}_${url.length}$ext';
  }

  /// Save media bytes into the size-capped local disk cache.
  Future<File?> cacheMediaBytes(String url, List<int> bytes) async {
    if (url.isEmpty || bytes.isEmpty) return null;
    final dir = await _mediaCacheDir();
    final file = File(p.join(dir.path, _cacheKeyForUrl(url)));
    await file.writeAsBytes(bytes, flush: true);
    BackendScheduler.i.scheduleDebounced(
      'local_archive_prune',
      const Duration(seconds: 2),
      (_) => pruneMediaCache(),
      maxRetries: 0,
    );
    return file;
  }

  /// Return cached local media file if present on disk.
  Future<File?> getCachedMedia(String url) async {
    if (url.isEmpty) return null;
    final dir = await _mediaCacheDir();
    final file = File(p.join(dir.path, _cacheKeyForUrl(url)));
    return await file.exists() ? file : null;
  }

  /// Total bytes currently used by the local media disk cache.
  Future<int> mediaCacheBytes() async {
    final dir = await _mediaCacheDir();
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final ent in dir.list(followLinks: false)) {
      if (ent is File) {
        total += (await ent.stat()).size;
      }
    }
    return total;
  }

  /// Total posts archived in SQLite.
  Future<int> postCount() async {
    final d = await db;
    return Sqflite.firstIntValue(await d.rawQuery('SELECT COUNT(*) FROM archive_posts')) ?? 0;
  }

  /// Prune old SQLite rows (> maxPostAge) and evict oldest media files until under maxCacheMb.
  Future<void> pruneMediaCache({Duration? maxAge}) async {
    final cutoff = now().subtract(maxAge ?? maxPostAge).millisecondsSinceEpoch;
    try {
      final d = await db;
      await d.delete('archive_posts', where: 'saved_at < ?', whereArgs: [cutoff]);
      await d.delete('archive_comments', where: 'saved_at < ?', whereArgs: [cutoff]);
    } catch (_) {}

    final dir = await _mediaCacheDir();
    if (!await dir.exists()) return;
    final capBytes = maxCacheMb.value * 1024 * 1024;
    final files = <(File, FileStat)>[];
    var total = 0;
    await for (final ent in dir.list(followLinks: false)) {
      if (ent is File) {
        final st = await ent.stat();
        files.add((ent, st));
        total += st.size;
      }
    }
    if (total <= capBytes) return;
    // Evict oldest modified files first (LRU).
    files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (f, st) in files) {
      if (total <= capBytes) break;
      try {
        await f.delete();
        total -= st.size;
      } catch (_) {}
    }
  }

  /// Clear all local archived posts, comments, and cached media files.
  Future<void> clearAll() async {
    _pendingPosts.clear();
    _pendingComments.clear();
    try {
      final d = await db;
      await d.delete('archive_posts');
      await d.delete('archive_comments');
    } catch (_) {}
    try {
      final dir = await _mediaCacheDir();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }
}
