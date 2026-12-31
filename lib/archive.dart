import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'api.dart';
import 'backend/adaptive_loop.dart';
import 'backend/arctic_shift.dart';
import 'backend/user_oauth.dart';
import 'backend/webview_fetcher.dart';
import 'auth.dart';
import 'db.dart';
import 'error_text.dart';
import 'filters.dart';
import 'find.dart';
import 'guest_reddit.dart';
import 'models.dart';
import 'public_sources.dart';
import 'web_session.dart';

const appVersion = '1.7.5';
const _ua = 'android:com.alok.hobee:v$appVersion (gallery app)';

/// Archive providers. Order + enabled state are user-configurable in Settings.
enum ArchiveProvider { pullpush, arcticShift }

const archiveLabels = {ArchiveProvider.pullpush: 'PullPush', ArchiveProvider.arcticShift: 'Arctic Shift'};

/// Tracks temporary outages for archive providers (e.g. Arctic Shift returning 301 loops / 5xx)
/// so pages skip a downed provider quickly instead of stalling, then quietly recheck it in the background.
class ArchiveHealth {
  static const cooldown = Duration(minutes: 20);
  static final _downUntil = <ArchiveProvider, DateTime>{};
  static final _recheckTimers = <ArchiveProvider, Timer>{};
  static final _reasons = <ArchiveProvider, String>{};

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  @visibleForTesting
  static Future<bool> Function(ArchiveProvider p)? probeOverride;

  static bool isDown(ArchiveProvider p) {
    final u = _downUntil[p];
    if (u == null) return false;
    if (now().isBefore(u)) return true;
    _downUntil.remove(p);
    _reasons.remove(p);
    return false;
  }

  static DateTime? downUntil(ArchiveProvider p) => _downUntil[p];
  static String? reason(ArchiveProvider p) => _reasons[p];

  static void markDown(ArchiveProvider p, String why, {bool scheduleRecheck = true}) {
    _downUntil[p] = now().add(cooldown);
    _reasons[p] = why;
    if (scheduleRecheck) {
      _recheckTimers[p]?.cancel();
      _recheckTimers[p] = Timer(cooldown, () => _quietRecheck(p));
    }
  }

  static void markUp(ArchiveProvider p) {
    _downUntil.remove(p);
    _reasons.remove(p);
    _recheckTimers.remove(p)?.cancel();
  }

  static void reset([ArchiveProvider? p]) {
    if (p != null) {
      markUp(p);
      return;
    }
    _downUntil.clear();
    _reasons.clear();
    for (final t in _recheckTimers.values) {
      t.cancel();
    }
    _recheckTimers.clear();
  }

  static Future<bool> _quietRecheck(ArchiveProvider p) async {
    try {
      if (probeOverride != null) {
        final ok = await probeOverride!(p);
        if (ok) markUp(p);
        return ok;
      }
      if (p == ArchiveProvider.arcticShift) {
        final u = Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/posts/search', {'subreddit': 'pics', 'limit': '1'});
        final r = await http.get(u, headers: {'User-Agent': _ua, 'Accept': 'application/json'}).timeout(const Duration(seconds: 10));
        if (r.statusCode == 200 && !r.body.trimLeft().startsWith('<')) {
          markUp(p);
          return true;
        }
      }
    } catch (_) {}
    return false;
  }
}

/// Bumped whenever the user signs in, signs out, or taps "Try live again" so
/// Home, subreddit, search and profile screens reload immediately from live Reddit.
final liveRefreshNonce = ValueNotifier<int>(0);

/// Clears every route cooldown, Redlib "failed recently" list, WebView cache, and adaptive failure penalty.
void clearAllRouteCooldowns() {
  LiveGate.reset();
  Redlib.clearCooldown();
  RedditRss.clearCooldown();
  GuestReddit.reset();
  ArchiveHealth.reset();
  Api.selector.resetCooldowns();
  WebViewFetcher.i.clearCache();
  AdaptiveLoop.i.clearPenalties();
  ArcticShiftClient.i.resetHealth();
  UserAppOAuth.i.clearToken();
}

/// Resets every live and archive cooldown ("Try live again" / Settings / sign-in) and triggers live reload.
void resetAllLiveGates() {
  clearAllRouteCooldowns();
  // Hide any stale live-blocked banner immediately before reloading.
  if (archiveStatus.value.any(isLiveBlockedStatus)) {
    archiveStatus.value = archiveStatus.value.where((s) => !isLiveBlockedStatus(s)).toList();
  }
  liveRefreshNonce.value++;
}

class ArchiveConfig {
  static const defaultArcticShiftHost = 'arctic-shift.photon-reddit.com';

  /// Arctic Shift stays in the backend (skipped quickly when down, auto-resumes when back).
  /// PullPush answers free traffic (slower, 35 s timeout) and carries archive reads when Arctic Shift is down.
  static final order = ValueNotifier<List<ArchiveProvider>>([ArchiveProvider.arcticShift, ArchiveProvider.pullpush]);
  static final enabled = ValueNotifier<Set<ArchiveProvider>>({ArchiveProvider.arcticShift, ArchiveProvider.pullpush});
  static final arcticShiftHost = ValueNotifier<String>(defaultArcticShiftHost);

  /// Optional paid PullPush key; sent as a header only when set.
  static final pullpushKey = ValueNotifier<String>('');

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    final o = sp.getStringList('archOrder');
    if (o != null) {
      final l = o.map((n) => ArchiveProvider.values.where((p) => p.name == n)).expand((x) => x).toList();
      for (final p in ArchiveProvider.values) {
        if (!l.contains(p)) l.add(p);
      }
      order.value = l;
    }
    final e = sp.getStringList('archEnabled');
    if (e != null) enabled.value = ArchiveProvider.values.where((p) => e.contains(p.name)).toSet();
    if (sp.getBool('ppOff132') != true) {
      enabled.value = {...enabled.value}..remove(ArchiveProvider.pullpush);
      if (enabled.value.isEmpty) enabled.value = {ArchiveProvider.arcticShift};
      await sp.setBool('ppOff132', true);
      await sp.setStringList('archEnabled', enabled.value.map((p) => p.name).toList());
    }
    if (sp.getBool('archFirst170') != true) {
      enabled.value = {...enabled.value, ArchiveProvider.arcticShift, ArchiveProvider.pullpush};
      order.value = [ArchiveProvider.arcticShift, ...order.value.where((p) => p != ArchiveProvider.arcticShift)];
      await sp.setBool('archFirst170', true);
      await save();
    }
    pullpushKey.value = sp.getString('pullpushKey') ?? '';
    final host = (sp.getString('arcticShiftHost') ?? defaultArcticShiftHost).trim();
    arcticShiftHost.value = host.isEmpty ? defaultArcticShiftHost : host;
  }

  static Future<void> setArcticShiftHost(String h) async {
    var clean = h.trim().replaceFirst(RegExp(r'^https?://'), '').replaceAll(RegExp(r'/.*$'), '');
    if (clean.isEmpty) clean = defaultArcticShiftHost;
    arcticShiftHost.value = clean;
    ArchiveHealth.reset(ArchiveProvider.arcticShift);
    final sp = await SharedPreferences.getInstance();
    await sp.setString('arcticShiftHost', clean);
  }

  static Future<void> setPullpushKey(String k) async {
    pullpushKey.value = k.trim();
    final sp = await SharedPreferences.getInstance();
    await sp.setString('pullpushKey', pullpushKey.value);
  }

  static Future<void> save() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setStringList('archOrder', order.value.map((p) => p.name).toList());
    await sp.setStringList('archEnabled', enabled.value.map((p) => p.name).toList());
  }
}

/// Short user-visible note, e.g. 'PullPush unavailable, using Arctic Shift'.
final archiveNote = ValueNotifier<String?>(null);

/// Per-provider result of the last archive page, for precise status text.
class ProviderStatus {
  final ArchiveProvider? provider; // null = Reddit live listing
  final int? count; // posts returned (null on error)
  final String? error; // short reason, e.g. 'blocked (rate-limited)'
  final String? detail; // raw error for the expandable detail
  final String? name; // label override for live sources (Signed-in, Guest OAuth, JSON, RSS, Redlib)
  const ProviderStatus(this.provider, {this.count, this.error, this.detail, this.name});
  bool get ok => error == null;
  String get label => name ?? (provider == null ? 'Reddit public' : archiveLabels[provider]!);
}

final archiveStatus = ValueNotifier<List<ProviderStatus>>([]);

class ArchiveError implements Exception {
  final String message;
  ArchiveError(this.message);
  @override
  String toString() => message;
}

class _Unavailable implements Exception {
  final String why, detail;
  _Unavailable(this.why, [String? detail]) : detail = detail ?? why;
  @override
  String toString() => why;
}

String _bodySnippet(String b) => bodySnippet(b);

/// Source key: "deep:NAME" or "deep:NAME@SUB".
bool isDeep(String source) => source.startsWith('deep:');
(String, String?) deepParts(String source) {
  final s = source.substring(5);
  final i = s.indexOf('@');
  return i < 0 ? (s, null) : (s.substring(0, i), s.substring(i + 1));
}

bool isLive(Post p) => p.raw['_hobee_live'] == true;
bool isRemoved(Post p) {
  final r = p.raw;
  return r['removed_by_category'] != null || r['author'] == '[deleted]' || r['selftext'] == '[removed]' || r['selftext'] == '[deleted]';
}

/// One row for all live Reddit sources in the status list.
const liveLabel = 'Live Reddit';
/// Error tags for that row: every live source refused just now, or live is paused after an earlier refusal.
const liveBlocked = 'live blocked', livePaused = 'live paused';

bool isLiveBlockedStatus(ProviderStatus s) => s.provider == null && (s.error == liveBlocked || s.error == livePaused);

/// Live sources (Signed-in, Guest OAuth, Reddit JSON, RSS, Redlib) shown as one row: the working one if any answered,
/// otherwise a single calm "blocked" row whose detail keeps every source's raw reason.
List<ProviderStatus> collapseLive(List<ProviderStatus> live) {
  if (live.isEmpty) return live;
  final ok = live.where((s) => s.ok).toList();
  if (ok.isNotEmpty) return ok;
  if (live.length == 1 && live.first.error == livePaused) return live;
  final detail = live.map((s) => '${s.label}: ${s.error}${(s.detail ?? '').isEmpty || s.detail == s.error ? '' : '\n${s.detail}'}').join('\n\n');
  return [ProviderStatus(null, name: liveLabel, error: liveBlocked, detail: detail)];
}

class Archive {
  static final Map<String, DateTime> _last = {};
  static final Map<String, Future<void>> _gate = {};

  static const arcticTimeout = Duration(seconds: 12);
  static const pullpushTimeout = Duration(seconds: 8);

  @visibleForTesting
  static bool pacing = true;

  static Future<void> _pace(String host) {
    if (!pacing) return Future<void>.value();
    final prev = _gate[host] ?? Future<void>.value();
    final mine = prev.then((_) async {
      final l = _last[host];
      if (l != null) {
        final wait = const Duration(milliseconds: 1100) - DateTime.now().difference(l);
        if (!wait.isNegative) await Future.delayed(wait);
      }
      _last[host] = DateTime.now();
    });
    _gate[host] = mine.catchError((_) {});
    return mine;
  }

  /// Arctic Shift's overload reply: HTTP 422 (sometimes 200) with {"error": "Timeout. Maybe slow down a bit"}.
  @visibleForTesting
  static bool isSlowDown(int code, String body) =>
      (code == 422 || code == 503 || code == 200) && body.length < 400 && body.contains('slow down');

  static bool _isRedirectLoopError(Object e) {
    final s = '$e'.toLowerCase();
    return s.contains('redirect loop') || s.contains('max redirects');
  }

  /// [retries] > 0 retries timeouts, network errors and 5xx with exponential backoff.
  /// Redirect loops fail fast so a downed host never stalls the app.
  static Future<List<Map<String, dynamic>>> _getJsonList(
    Uri u, {
    bool retry429 = false,
    Map<String, String> extra = const {},
    int retries = 0,
    bool retrySlow = true,
    Duration timeout = const Duration(seconds: 20),
    bool failFastOn5xx = false,
  }) async {
    final maxAttempts = retries > 0 ? retries + 1 : 2;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final last = attempt == maxAttempts - 1;
      Duration backoff() => Duration(seconds: (2 << attempt).clamp(2, 16));
      await _pace(u.host);
      final http.Response r;
      try {
        r = await http.get(u, headers: {'User-Agent': _ua, 'Accept': 'application/json', ...extra}).timeout(timeout);
      } on TimeoutException {
        if (retries > 0 && !last) {
          await Future.delayed(backoff());
          continue;
        }
        throw _Unavailable('timed out', 'No response in ${timeout.inSeconds} s from ${u.host}');
      } catch (e) {
        if (_isRedirectLoopError(e)) {
          throw _Unavailable('temporarily down (redirect loop)', 'Redirect loop from $u');
        }
        if (retries > 0 && !last) {
          await Future.delayed(backoff());
          continue;
        }
        throw _Unavailable('network error', '$e');
      }
      final ct = r.headers['content-type'] ?? '';
      if (r.statusCode == 429 && (retry429 || retries > 0) && !last) {
        final reset = int.tryParse(r.headers['x-ratelimit-reset'] ?? '') ?? backoff().inSeconds;
        await Future.delayed(Duration(seconds: reset.clamp(1, 12)));
        continue;
      }
      if (r.statusCode >= 500 && !failFastOn5xx && retries > 0 && !last) {
        await Future.delayed(backoff());
        continue;
      }
      if (isSlowDown(r.statusCode, r.body)) {
        if (!last && retrySlow) {
          await Future.delayed(backoff());
          continue;
        }
        throw _Unavailable('busy (asked to slow down)', 'HTTP ${r.statusCode} from $u\n${_bodySnippet(r.body)}');
      }
      final detail = 'HTTP ${r.statusCode} from $u\n${_bodySnippet(r.body)}';
      if (r.statusCode == 429) throw _Unavailable('blocked (rate-limited)', detail);
      if (r.statusCode == 403) throw _Unavailable('blocked (HTTP 403)', detail);
      if (r.statusCode >= 500) throw _Unavailable('temporarily down (HTTP ${r.statusCode})', detail);
      if (r.statusCode == 301 || r.statusCode == 302) throw _Unavailable('temporarily down (HTTP ${r.statusCode})', detail);
      if (r.statusCode != 200) throw _Unavailable('HTTP ${r.statusCode}', detail);
      if (ct.contains('html') || r.body.trimLeft().startsWith('<')) throw _Unavailable('blocked (HTML page instead of JSON)', detail);
      final Object? j;
      try {
        j = jsonDecode(r.body);
      } on FormatException catch (e) {
        throw _Unavailable('bad JSON', '$e\n$detail');
      }
      if (j is! Map) throw _Unavailable('unexpected response', detail);
      final data = j['data'];
      if (data == null && j['error'] == null) return [];
      if (data is! List) throw _Unavailable(j['error'] != null ? '${j['error']}' : 'unexpected response', detail);
      return data.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    }
    throw _Unavailable('blocked (rate-limited)', 'HTTP 429 repeatedly from ${u.host}');
  }

  static const _pageSize = 100;

  static Future<(List<Map<String, dynamic>>, int?)> _queryAll(ArchiveProvider p, String name, String? sub, int? before) async {
    final rows = await _query(p, name, sub, before);
    int? next = _cursorOf(rows);
    if (p == ArchiveProvider.arcticShift && sub == null) {
      try {
        final prof = await _query(p, '', 'u_$name', before);
        final ids = rows.map((r) => r['id']).toSet();
        rows.addAll(prof.where((r) => !ids.contains(r['id'])));
        final pn = _cursorOf(prof);
        if (pn != null && (next == null || pn > next)) next = pn;
      } on _Unavailable {
        // profile query is a bonus; author results still count
      }
    }
    return (rows, next);
  }

  @visibleForTesting
  static int? cursorOfForTest(List<Map<String, dynamic>> rows) => _cursorOf(rows);

  static int? _cursorOf(List<Map<String, dynamic>> rows) {
    if (rows.length < _pageSize) return null;
    final t = rows.map(_ts).where((t) => t > 0).fold<int?>(null, (a, b) => a == null || b < a ? b : a);
    return t == null ? null : t + 1;
  }

  static Future<List<Map<String, dynamic>>> _query(ArchiveProvider p, String name, String? sub, int? before, {bool ignoreCooldown = false}) async {
    if (!ignoreCooldown && ArchiveHealth.isDown(p)) {
      final until = ArchiveHealth.downUntil(p);
      throw _Unavailable(
        'temporarily down',
        'Skipped ${archiveLabels[p]} (rechecking after ${shortTime(until ?? DateTime.now())})',
      );
    }
    switch (p) {
      case ArchiveProvider.pullpush:
        try {
          final rows = await _getJsonList(
            Uri.https('api.pullpush.io', '/reddit/search/submission/', {
              if (name.isNotEmpty) 'author': name,
              'size': '100',
              'sort': 'desc',
              'sort_type': 'created_utc',
              'subreddit': ?sub,
              if (before != null) 'before': '$before',
            }),
            extra: ArchiveConfig.pullpushKey.value.isEmpty
                ? const {}
                : {'Authorization': 'Bearer ${ArchiveConfig.pullpushKey.value}', 'X-API-Key': ArchiveConfig.pullpushKey.value},
            timeout: pullpushTimeout,
            retries: 1,
          );
          ArchiveHealth.markUp(ArchiveProvider.pullpush);
          return rows;
        } on _Unavailable {
          rethrow;
        }
      case ArchiveProvider.arcticShift:
        try {
          final rows = await _getJsonList(
            Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/posts/search', {
              if (name.isNotEmpty) 'author': name,
              'limit': '100',
              'sort': 'desc',
              'subreddit': ?sub,
              if (before != null) 'before': '$before',
            }),
            retry429: true,
            retries: 0,
            timeout: arcticTimeout,
            failFastOn5xx: true,
          );
          ArchiveHealth.markUp(ArchiveProvider.arcticShift);
          return rows;
        } on _Unavailable catch (e) {
          if (e.why.contains('temporarily down') || e.why.contains('network error') || e.why.contains('timed out')) {
            ArchiveHealth.markDown(ArchiveProvider.arcticShift, e.why);
          }
          rethrow;
        }
    }
  }

  /// Settings 'Test archives': one small request per provider; returns a human-readable line each.
  static Future<List<String>> test({String author = 'spez'}) async {
    ArchiveHealth.reset();
    final out = <String>[];
    for (final p in ArchiveProvider.values) {
      final sw = Stopwatch()..start();
      try {
        final rows = await _query(p, author, null, null, ignoreCooldown: true);
        out.add('${archiveLabels[p]}: OK (HTTP 200, ${rows.length} posts for u/$author, ${sw.elapsedMilliseconds} ms)');
      } on _Unavailable catch (e) {
        out.add('${archiveLabels[p]}: ${e.why}\n${e.detail}');
      } catch (e) {
        out.add('${archiveLabels[p]}: $e');
      }
    }
    return out;
  }

  static int _ts(Map d) => ((d['created_utc'] ?? 0) is num) ? (d['created_utc'] as num).toInt() : int.tryParse('${d['created_utc']}') ?? 0;

  /// One page from every enabled/available archive + one live Reddit page. Returns new posts, -1 when done.
  static Future<int> fetchMore(String source, {bool fromStart = false}) async {
    final (name, sub) = deepParts(source);
    final (mainCur, done) = await Db.cursor(source);
    if (done && !fromStart) return -1;
    final archKey = 'arch|$source';
    var (archCur, archDone) = await Db.cursor(archKey);
    if (archCur == null && !archDone) {
      final (legacy, _) = await Db.cursor(source);
      if (int.tryParse(legacy ?? '') != null) archCur = legacy;
    }
    final keepPos = fromStart && (archCur != null || archDone);
    final before = fromStart ? null : int.tryParse(archCur ?? '');
    final providers = archDone && !fromStart ? <ArchiveProvider>[] : ArchiveConfig.order.value.where(ArchiveConfig.enabled.value.contains).toList();
    final byId = <String, Map<String, dynamic>>{};
    final nextPer = <int>[];
    final statuses = <ProviderStatus>[];
    final liveF = _livePage(source, name, sub, fromStart);
    liveF.then((_) {}, onError: (_) {});
    Future<(ArchiveProvider, List<Map<String, dynamic>>, int?, Object?)> one(ArchiveProvider p) async {
      try {
        final (rows, next) = await _queryAll(p, name, sub, before);
        return (p, rows, next, null);
      } catch (e) {
        return (p, <Map<String, dynamic>>[], null, e);
      }
    }
    final results = await Future.wait(providers.map(one));
    for (final (p, rows0, pNext, err) in results) {
      try {
        if (err != null) throw err;
        var rows = rows0;
        rows = rows.where((r) => '${r['author'] ?? ''}'.toLowerCase() == name.toLowerCase() || r['author'] == '[deleted]' ||
            '${r['subreddit'] ?? ''}'.toLowerCase() == 'u_${name.toLowerCase()}').toList();
        for (final r in rows) {
          final id = '${r['id'] ?? ''}';
          if (id.isEmpty) continue;
          byId.putIfAbsent(id, () => r..['_hobee_src'] = p.name);
        }
        if (pNext != null) nextPer.add(pNext);
        statuses.add(ProviderStatus(p, count: rows.length));
      } on _Unavailable catch (e) {
        statuses.add(ProviderStatus(p, error: e.why, detail: e.detail));
      } catch (e) {
        statuses.add(ProviderStatus(p, error: 'error', detail: '$e'));
      }
    }
    final bad0 = statuses.where((s) => !s.ok).length;
    final (liveIds, liveStatuses, liveDone) = await liveF.timeout(
      const Duration(seconds: 35),
      onTimeout: () => (<String>{}, [const ProviderStatus(null, name: liveLabel, error: 'timed out', detail: 'No live listing in 35 s')], false),
    );
    statuses.addAll(collapseLive(liveStatuses));
    archiveStatus.value = statuses;
    final bad = statuses.where((s) => !s.ok).toList();
    archiveNote.value = bad.isEmpty ? null : bad.map((s) => '${s.label}: ${s.error}').join(' · ');
    if (providers.isNotEmpty && bad0 == providers.length && liveIds.isEmpty) {
      throw ArchiveError('No sources answered right now. Give it a moment and tap Retry.');
    }

    final known = await Db.liveIds(source);
    final posts = <Post>[];
    for (final r in byId.values) {
      r['_hobee_live'] = known.contains(r['id']) || liveIds.contains(r['id']);
      final p = Post.fromJson(r);
      if (p != null) posts.add(p);
    }
    final thin = await Db.thinIds(source);
    await Db.savePosts(source, posts.where((p) => !known.contains(p.id) || thin.contains(p.id)).toList());
    final archOk = statuses.where((s) => s.provider != null && s.ok).isNotEmpty;
    if (keepPos) {
      // leave archive cursor as saved
    } else if (providers.isNotEmpty && archOk) {
      final next = nextPer.isEmpty ? null : nextPer.reduce((a, b) => a > b ? a : b);
      if (next != null && before != null && next >= before) {
        await Db.setCursor(archKey, '${before - 1}');
      } else {
        await Db.setCursor(archKey, next == null ? null : '$next');
      }
      archDone = next == null;
    } else if (providers.isEmpty) {
      archDone = true;
    }
    if (!fromStart || mainCur == null) await Db.setCursor(source, archDone && liveDone ? null : 'more');
    return posts.length;
  }

  /// Live page. Priority order:
  /// 1) Signed-in session (WebView cookies/token_v2, or legacy OAuth) -> graceful fallback on error
  /// 2) Guest mobile OAuth (oauth.reddit.com via anonymous Android LOID token)
  /// 3) Direct public JSON (www.reddit.com -> old.reddit.com with browser User-Agent)
  /// 4) Reddit RSS (www.reddit.com -> old.reddit.com)
  /// 5) Redlib mirrors (runtime discovery + hidden-WebView Anubis solver)
  static Future<(Set<String>, List<ProviderStatus>, bool)> _livePage(String source, String name, String? sub, bool fromStart) async {
    final key = 'live|$source';
    final (after, done) = await Db.cursor(key);
    if (done && !fromStart) return (<String>{}, <ProviderStatus>[], true);
    final pageAfter = (!fromStart && after != null) ? after : null;
    final includeOver18 = !hideAdult.value;
    final statuses = <ProviderStatus>[];
    List<Map<String, dynamic>>? rows;
    String? next;
    String srcTag = 'reddit';

    // 0) User's own optional Reddit API app (Settings -> Advanced)
    if (UserAppOAuth.i.isConfigured) {
      try {
        final j = await UserAppOAuth.i.getJson(
          '/user/$name/submitted',
          query: {'limit': '100', 'sort': 'new', 'after': ?pageAfter},
          includeOver18: includeOver18,
        );
        final data = j['data'] as Map?;
        if (data != null && data['children'] is List) {
          rows = [for (final c in (data['children'] as List)) if (c is Map && c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
          next = data['after'] as String?;
          srcTag = 'reddit';
          statuses.add(ProviderStatus(null, name: 'Your Reddit API app', count: rows.length));
        }
      } catch (e) {
        statuses.add(ProviderStatus(null, name: 'Your Reddit API app', error: 'unavailable', detail: '$e'));
      }
    }

    // 1a) Signed-in OAuth (oauth.reddit.com with Bearer token_v2 + auto-refresh on 401/403)
    if (rows == null && RedditWebSession.i.signedIn) {
      try {
        final j = await RedditWebSession.i.getOAuthJson(
          '/user/$name/submitted',
          query: {'limit': '100', 'sort': 'new', 'after': ?pageAfter},
          includeOver18: includeOver18,
        );
        final data = j['data'] as Map?;
        if (data != null && data['children'] is List) {
          rows = [for (final c in (data['children'] as List)) if (c is Map && c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
          next = data['after'] as String?;
          srcTag = 'reddit';
          final u = RedditWebSession.i.username;
          statuses.add(ProviderStatus(null, name: u != null ? 'Reddit OAuth (u/$u)' : 'Reddit OAuth', count: rows.length));
        }
      } catch (e) {
        statuses.add(ProviderStatus(null, name: 'Reddit OAuth', error: 'unavailable', detail: '$e'));
      }
      // 1b) Signed-in normal www.reddit.com JSON fallback (never old.reddit.com)
      if (rows == null) {
        try {
          final j = await RedditWebSession.i.getWwwJson(
            '/user/$name/submitted',
            query: {'limit': '100', 'sort': 'new', 'after': ?pageAfter},
            includeOver18: includeOver18,
          );
          final data = j['data'] as Map?;
          if (data != null && data['children'] is List) {
            rows = [for (final c in (data['children'] as List)) if (c is Map && c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
            next = data['after'] as String?;
            srcTag = 'reddit';
            statuses.add(ProviderStatus(null, name: 'www.reddit.com (signed in)', count: rows.length));
          }
        } catch (e) {
          statuses.add(ProviderStatus(null, name: 'www.reddit.com (signed in)', error: 'unavailable', detail: '$e'));
        }
      }
    } else if (Auth.i.loggedIn) {
      try {
        final j = await Api.get('/user/$name/submitted', {'limit': '100', 'sort': 'new', 'after': ?pageAfter});
        rows = [for (final c in (j['data']['children'] as List)) if (c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
        next = j['data']['after'] as String?;
        statuses.add(ProviderStatus(null, name: 'Reddit OAuth', count: rows.length));
      } catch (_) {}
    }

    if (rows == null && LiveGate.skip) {
      statuses.add(ProviderStatus(
        null,
        name: liveLabel,
        error: livePaused,
        detail: 'Skipped. Reddit refused live requests; Hobee asks again after ${shortTime(LiveGate.until ?? DateTime.now())}.',
      ));
      return (<String>{}, statuses, false);
    }

    if (rows == null) {
      // 1c) Hidden Android WebView fetcher (same-origin www.reddit.com fetch + shreddit-post HTML)
      try {
        final wvRes = await WebViewFetcher.i.fetchListing(
          path: '/user/$name/submitted',
          query: {'limit': '100', 'sort': 'new', if (includeOver18) 'include_over_18': 'on', 'after': ?pageAfter},
          fallbackAuthor: name,
        );
        if (wvRes.posts.isNotEmpty) {
          rows = [for (final p in wvRes.posts) p.raw];
          next = wvRes.after;
          srcTag = 'reddit';
          statuses.add(ProviderStatus(null, name: 'Reddit WebView', count: rows.length));
        }
      } catch (e) {
        statuses.add(ProviderStatus(null, name: 'Reddit WebView', error: 'unavailable', detail: '$e'));
      }
    }

    if (rows == null) {
      // 2) Guest mobile OAuth (oauth.reddit.com via anonymous Android LOID token)
      try {
        final j = await GuestReddit.getJson(
          '/user/$name/submitted.json',
          query: {'limit': '100', 'sort': 'new', 'after': ?pageAfter},
          includeOver18: includeOver18,
        );
        final data = j['data'] as Map?;
        if (data != null && data['children'] is List) {
          rows = [for (final c in (data['children'] as List)) if (c is Map && c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
          next = data['after'] as String?;
          srcTag = 'redditPublic';
          statuses.add(ProviderStatus(null, name: 'Reddit Live', count: rows.length));
        }
      } on GuestRedditException catch (e) {
        statuses.add(ProviderStatus(null, name: 'Reddit Live', error: 'unavailable (HTTP ${e.statusCode})', detail: e.message));
      } catch (e) {
        statuses.add(ProviderStatus(null, name: 'Reddit Live', error: 'network error', detail: '$e'));
      }

      // 3) Direct Reddit public JSON (www.reddit.com then old.reddit.com with browser UA)
      if (rows == null) {
        try {
          final j = await _publicListing(name, pageAfter, includeOver18: includeOver18);
          rows = [for (final c in (j['data']['children'] as List)) if (c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
          next = j['data']['after'] as String?;
          srcTag = 'redditPublic';
          statuses.add(ProviderStatus(null, name: 'Reddit JSON', count: rows.length));
        } on _Unavailable catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit JSON', error: e.why, detail: e.detail));
        } catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit JSON', error: 'error', detail: '$e'));
        }
      }

      // 4) Reddit RSS (www.reddit.com then old.reddit.com)
      if (rows == null && RedlibConfig.rssEnabled.value) {
        try {
          await _pace('www.reddit.com');
          final pg = await RedditRss.page(name, pageAfter, browserUserAgent);
          rows = pg.rows;
          next = pg.after;
          srcTag = 'rss';
          statuses.add(ProviderStatus(null, name: 'Reddit RSS', count: rows.length));
        } on PublicFail catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit RSS', error: e.why, detail: e.detail));
        } catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit RSS', error: 'error', detail: '$e'));
        }
      }

      // 5) Redlib mirrors (live discovery + hidden-WebView bot-check solver)
      if (rows == null && RedlibConfig.enabled.value) {
        try {
          final pg = await Redlib.page(name, pageAfter, browserUserAgent);
          rows = pg.rows;
          next = pg.after;
          srcTag = 'redlib';
          statuses.add(ProviderStatus(null, name: 'Redlib (${pg.via})', count: rows.length));
        } on PublicFail catch (e) {
          statuses.add(ProviderStatus(null, name: 'Redlib', error: e.why, detail: e.detail));
        } catch (e) {
          statuses.add(ProviderStatus(null, name: 'Redlib', error: 'error', detail: '$e'));
        }
      }
    }

    // Only pause live Reddit if EVERY attempted live route failed with a refusal (never on a single route's refusal).
    if (rows != null) {
      LiveGate.markOk();
    } else if (statuses.isNotEmpty && statuses.every((s) => !s.ok && LiveGate.isRefusal(s.error ?? ''))) {
      LiveGate.markBlocked();
    }

    if (rows == null) return (<String>{}, statuses, true);
    final live = <Post>[];
    for (final d in rows) {
      if (sub != null && '${d['subreddit']}'.toLowerCase() != sub.toLowerCase()) continue;
      d['_hobee_live'] = true;
      d['_hobee_src'] = srcTag;
      if (srcTag == 'rss' || srcTag == 'redlib' || srcTag == 'oldReddit') d['_hobee_thin'] = true;
      final p = Post.fromJson(d);
      if (p != null) live.add(p);
    }
    if (srcTag == 'reddit' || srcTag == 'redditPublic') {
      await Db.savePosts(source, live);
    } else {
      final known = await Db.liveIds(source);
      await Db.savePosts(source, live.where((p) => !known.contains(p.id)).toList());
    }
    if (!fromStart || after == null) await Db.setCursor(key, next);
    return (live.map((p) => p.id).toSet(), statuses, fromStart && after != null ? false : next == null);
  }

  /// Recent posts in a subreddit (Arctic Shift, with automatic PullPush + Live Reddit fallback when down).
  static Future<List<Map<String, dynamic>>> subredditPosts(String sub, {DateTime? after, DateTime? before}) async {
    String day(DateTime d) => d.toIso8601String().substring(0, 10);
    if (!ArchiveHealth.isDown(ArchiveProvider.arcticShift)) {
      try {
        final rows = await _getJsonList(
          Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/posts/search', {
            'subreddit': sub,
            'limit': '100',
            'sort': 'desc',
            if (after != null) 'after': day(after),
            if (before != null) 'before': day(before),
          }),
          retry429: true,
          timeout: arcticTimeout,
          failFastOn5xx: true,
        );
        ArchiveHealth.markUp(ArchiveProvider.arcticShift);
        return rows;
      } on _Unavailable catch (e) {
        if (e.why.contains('temporarily down') || e.why.contains('network error') || e.why.contains('timed out')) {
          ArchiveHealth.markDown(ArchiveProvider.arcticShift, e.why);
        }
      }
    }
    // Fallback 1: Live Reddit (signed-in -> guest -> Redlib)
    final live = await _liveSubListing(sub, limit: 100);
    if (live.isNotEmpty) return live;
    // Fallback 2: PullPush
    return _getJsonList(
      Uri.https('api.pullpush.io', '/reddit/search/submission/', {
        'subreddit': sub,
        'size': '100',
        'sort': 'desc',
        'sort_type': 'created_utc',
        if (after != null) 'after': '${after.millisecondsSinceEpoch ~/ 1000}',
        if (before != null) 'before': '${before.millisecondsSinceEpoch ~/ 1000}',
      }),
      timeout: pullpushTimeout,
      retries: 1,
    );
  }

  static Future<List<Map<String, dynamic>>> _liveSubListing(String sub, {String sort = 'new', int limit = 100}) async {
    final includeOver18 = !hideAdult.value;
    if (RedditWebSession.i.signedIn) {
      try {
        final j = await RedditWebSession.i.getJson('/r/$sub/$sort', query: {'limit': '$limit'}, includeOver18: includeOver18);
        final ch = j['data']?['children'];
        if (ch is List) return [for (final c in ch) if (c is Map && c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
      } catch (_) {}
    }
    if (!LiveGate.skip) {
      try {
        final j = await GuestReddit.getJson('/r/$sub/$sort.json', query: {'limit': '$limit'}, includeOver18: includeOver18);
        final ch = j['data']?['children'];
        if (ch is List) return [for (final c in ch) if (c is Map && c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
      } catch (_) {}
      try {
        final pg = await Redlib.subPage(sub, null, browserUserAgent, sort: sort);
        if (pg.rows.isNotEmpty) return pg.rows;
      } catch (_) {}
    }
    return const [];
  }

  static DateTime? _titleOffUntil;
  @visibleForTesting
  static void resetKeywordState() => _titleOffUntil = null;

  static const keywordLimit = 50;

  /// One page of a subreddit's posts, newest first. Uses Arctic Shift when up, falling back cleanly
  /// to PullPush (with server/local keyword matching) and Live Reddit when Arctic Shift is down.
  static Future<List<Map<String, dynamic>>> subPage(String sub, {String? title, String? author, int? after, int? before}) async {
    final keyword = title != null && title.isNotEmpty;

    if (!ArchiveHealth.isDown(ArchiveProvider.arcticShift)) {
      Uri u(String? t) {
        final kw = t != null && t.isNotEmpty;
        return Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/posts/search', {
          'subreddit': sub,
          'limit': kw ? '$keywordLimit' : '100',
          if (!kw) 'sort': 'desc',
          if (kw) 'title': t,
          if (author != null && author.isNotEmpty) 'author': author,
          if (after != null) 'after': '$after',
          if (before != null) 'before': '$before',
        });
      }
      final off = _titleOffUntil;
      final skipServer = keyword && off != null && DateTime.now().isBefore(off);
      try {
        if (skipServer) throw _Unavailable('keyword search unavailable');
        final rows = await _getJsonList(u(title), retry429: true, retrySlow: !keyword, timeout: arcticTimeout, failFastOn5xx: true);
        ArchiveHealth.markUp(ArchiveProvider.arcticShift);
        return withPageMarker(rows, keyword ? keywordLimit : 100);
      } on _Unavailable catch (e) {
        if (e.why.contains('temporarily down') || e.why.contains('network error') || e.why.contains('timed out')) {
          ArchiveHealth.markDown(ArchiveProvider.arcticShift, e.why);
        } else if (keyword) {
          if (!skipServer && e.why.startsWith('busy')) _titleOffUntil = DateTime.now().add(const Duration(minutes: 10));
          try {
            final rows = await _getJsonList(u(null), retry429: true, timeout: arcticTimeout, failFastOn5xx: true);
            return localKeywordPage(rows, title, 100);
          } on _Unavailable {
            // fall through to PullPush/Live
          }
        }
      }
    }

    // Fallback 1: Live Reddit when on first page without timestamp cursor
    if (before == null && (author == null || author.isEmpty)) {
      final live = await _liveSubListing(sub, limit: 100);
      if (live.isNotEmpty) {
        return keyword ? localKeywordPage(live, title, 100) : withPageMarker(live, 100);
      }
    }

    // Fallback 2: PullPush
    final ppRows = await _getJsonList(
      Uri.https('api.pullpush.io', '/reddit/search/submission/', {
        'subreddit': sub,
        'size': '100',
        'sort': 'desc',
        'sort_type': 'created_utc',
        if (keyword) 'title': title,
        if (author != null && author.isNotEmpty) 'author': author,
        if (after != null) 'after': '$after',
        if (before != null) 'before': '$before',
      }),
      timeout: pullpushTimeout,
      retries: 1,
    );
    return withPageMarker(ppRows, 100);
  }

  static List<Map<String, dynamic>> localKeywordPage(List<Map<String, dynamic>> rows, String query, int limit) {
    final terms = queryTerms(query);
    final kept = rows.where((r) {
      if (r['title'] == null) return false;
      final p = Post.fromJson(r);
      return p != null && textMatches(p, terms);
    }).toList();
    return _mark(kept, rows, limit);
  }

  static List<Map<String, dynamic>> withPageMarker(List<Map<String, dynamic>> rows, int limit) => _mark([...rows], rows, limit);

  static List<Map<String, dynamic>> _mark(List<Map<String, dynamic>> kept, List<Map<String, dynamic>> rows, int limit) {
    if (rows.length < limit || rows.isEmpty) return kept;
    final oldest = rows.map(_ts).reduce((a, b) => a < b ? a : b);
    return kept..add({'_hobee_cursor': oldest, '_hobee_full': true});
  }

  /// Public user stats from Arctic Shift (_meta: karma, post/comment counts, first and last seen).
  static Future<Map?> userStats(String name) async {
    if (ArchiveHealth.isDown(ArchiveProvider.arcticShift)) return null;
    try {
      final rows = await _getJsonList(
        Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/users/search', {'author': name, 'limit': '5'}),
        retry429: true,
        timeout: arcticTimeout,
        failFastOn5xx: true,
      );
      for (final r in rows) {
        if ('${r['author']}'.toLowerCase() == name.toLowerCase() && r['_meta'] is Map) return r['_meta'] as Map;
      }
    } catch (_) {}
    return null;
  }

  /// Search users: tries live Reddit (signed-in / guest) when Arctic Shift is down, else Arctic Shift.
  static Future<List<Map<String, dynamic>>> searchUsers(String prefix) async {
    final includeOver18 = !hideAdult.value;
    if (!ArchiveHealth.isDown(ArchiveProvider.arcticShift)) {
      try {
        List<Map<String, dynamic>> rows;
        try {
          rows = await _getJsonList(
            Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/users/search', {'author_prefix': prefix, 'limit': '15'}),
            retry429: true,
            retrySlow: false,
            timeout: arcticTimeout,
            failFastOn5xx: true,
          );
        } on _Unavailable {
          rows = await _getJsonList(
            Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/users/search', {'author': prefix, 'limit': '5'}),
            retry429: true,
            retrySlow: false,
            timeout: arcticTimeout,
            failFastOn5xx: true,
          );
        }
        ArchiveHealth.markUp(ArchiveProvider.arcticShift);
        return archiveUserRows(rows, prefix);
      } on _Unavailable catch (e) {
        if (e.why.contains('temporarily down') || e.why.contains('network error') || e.why.contains('timed out')) {
          ArchiveHealth.markDown(ArchiveProvider.arcticShift, e.why);
        }
      }
    }
    // Live fallback (signed-in -> guest)
    for (final fetcher in [
      if (RedditWebSession.i.signedIn)
        () => RedditWebSession.i.getJson('/users/search', query: {'q': prefix, 'limit': '15'}, includeOver18: includeOver18),
      if (!LiveGate.skip)
        () => GuestReddit.getJson('/users/search.json', query: {'q': prefix, 'limit': '15'}, includeOver18: includeOver18),
    ]) {
      try {
        final j = await fetcher();
        final ch = j['data']?['children'];
        if (ch is List) {
          return [
            for (final c in ch)
              if (c is Map && c['data'] is Map && c['data']['name'] is String) Map<String, dynamic>.from(c['data'])
          ];
        }
      } catch (_) {}
    }
    return const [];
  }

  @visibleForTesting
  static List<Map<String, dynamic>> archiveUserRows(List<Map<String, dynamic>> rows, String query) {
    int? n(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}');
    final out = [
      for (final r in rows)
        if (r['author'] is String && '${r['author']}'.isNotEmpty && r['author'] != '[deleted]')
          <String, dynamic>{
            'name': r['author'],
            'posts': r['_meta'] is Map ? n((r['_meta'] as Map)['num_posts']) : null,
            'lastPost': r['_meta'] is Map ? n((r['_meta'] as Map)['last_post_at']) : null,
            '_archive': true,
          }
    ];
    final q = query.toLowerCase();
    out.sort((a, b) => ('${a['name']}'.toLowerCase() == q ? 0 : 1).compareTo('${b['name']}'.toLowerCase() == q ? 0 : 1));
    return out;
  }

  /// Search subreddits: Arctic Shift when up, falling back to Live Reddit (signed-in / guest).
  static Future<List<Map<String, dynamic>>> searchSubs(String prefix) async {
    final includeOver18 = !hideAdult.value;
    if (!ArchiveHealth.isDown(ArchiveProvider.arcticShift)) {
      try {
        final rows = await _getJsonList(
          Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/subreddits/search', {'subreddit_prefix': prefix, 'limit': '15'}),
          retry429: true,
          retrySlow: false,
          timeout: arcticTimeout,
          failFastOn5xx: true,
        );
        ArchiveHealth.markUp(ArchiveProvider.arcticShift);
        return [for (final r in rows) if (r['display_name'] is String) r..['_archive'] = true];
      } on _Unavailable catch (e) {
        if (e.why.contains('temporarily down') || e.why.contains('network error') || e.why.contains('timed out')) {
          ArchiveHealth.markDown(ArchiveProvider.arcticShift, e.why);
        }
      }
    }
    for (final fetcher in [
      if (RedditWebSession.i.signedIn)
        () => RedditWebSession.i.getJson('/subreddits/search', query: {'q': prefix, 'limit': '15'}, includeOver18: includeOver18),
      if (!LiveGate.skip)
        () => GuestReddit.getJson('/subreddits/search.json', query: {'q': prefix, 'limit': '15'}, includeOver18: includeOver18),
    ]) {
      try {
        final j = await fetcher();
        final ch = j['data']?['children'];
        if (ch is List) {
          return [
            for (final c in ch)
              if (c is Map && c['data'] is Map && c['data']['display_name'] is String) Map<String, dynamic>.from(c['data'])
          ];
        }
      } catch (_) {}
    }
    return const [];
  }

  static Future<List<String>> subNames(String prefix) async {
    if (prefix.length < 2) return [];
    final subs = await searchSubs(prefix);
    return [for (final r in subs) if (r['display_name'] != null) '${r['display_name']}'].take(8).toList();
  }

  /// A user's recent posts (Arctic Shift -> PullPush fallback).
  static Future<List<Map<String, dynamic>>> userPosts(String name, {int limit = 60}) async {
    if (!ArchiveHealth.isDown(ArchiveProvider.arcticShift)) {
      try {
        return await _getJsonList(
          Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/posts/search', {'author': name, 'limit': '$limit', 'sort': 'desc'}),
          retry429: true,
          timeout: arcticTimeout,
          failFastOn5xx: true,
        );
      } on _Unavailable catch (e) {
        if (e.why.contains('temporarily down') || e.why.contains('network error') || e.why.contains('timed out')) {
          ArchiveHealth.markDown(ArchiveProvider.arcticShift, e.why);
        }
      }
    }
    return _getJsonList(
      Uri.https('api.pullpush.io', '/reddit/search/submission/', {'author': name, 'size': '$limit', 'sort': 'desc', 'sort_type': 'created_utc'}),
      timeout: pullpushTimeout,
      retries: 1,
    );
  }

  static Future<(int, int, int)?> karma(String name) async {
    if (ArchiveHealth.isDown(ArchiveProvider.arcticShift)) return null;
    try {
      final rows = await _getJsonList(
        Uri.https(ArchiveConfig.arcticShiftHost.value, '/api/users/search', {'author': name, 'limit': '5'}),
        retry429: true,
        timeout: arcticTimeout,
        failFastOn5xx: true,
      );
      for (final r in rows) {
        if ('${r['author']}'.toLowerCase() != name.toLowerCase()) continue;
        final m = r['_meta'];
        if (m is! Map || m['total_karma'] == null) return null;
        int n(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
        return (n(m['post_karma']), n(m['comment_karma']), n(m['total_karma']));
      }
    } catch (_) {}
    return null;
  }

  /// User about.json: signed-in session -> guest OAuth -> public JSON.
  static Future<({int post, int comment, int total, bool nsfw, bool suspended})?> about(String name) async {
    Map<String, dynamic>? d;
    if (RedditWebSession.i.signedIn) {
      try {
        final j = await RedditWebSession.i.getJson('/user/$name/about', includeOver18: !hideAdult.value);
        if (j['data'] is Map) d = Map<String, dynamic>.from(j['data']);
      } catch (_) {}
    }
    if (d == null && !LiveGate.skip) {
      try {
        final j = await GuestReddit.getJson('/user/$name/about.json', includeOver18: !hideAdult.value);
        if (j['data'] is Map) d = Map<String, dynamic>.from(j['data']);
      } catch (_) {}
    }
    if (d == null && !LiveGate.skip) {
      try {
        final u = Uri.https('www.reddit.com', '/user/$name/about.json', {'raw_json': '1'});
        await _pace(u.host);
        final r = await http.get(u, headers: {'User-Agent': browserUserAgent, 'Accept': 'application/json'}).timeout(const Duration(seconds: 10));
        if (r.statusCode == 404) return (post: 0, comment: 0, total: 0, nsfw: false, suspended: true);
        if (r.statusCode == 200 && !r.body.trimLeft().startsWith('<')) {
          final j = jsonDecode(r.body);
          if (j is Map && j['data'] is Map) d = Map<String, dynamic>.from(j['data']);
        }
      } catch (_) {}
    }
    if (d == null) return null;
    int n(Object? v) => v is num ? v.toInt() : 0;
    final sub = d['subreddit'];
    return (
      post: n(d['link_karma']),
      comment: n(d['comment_karma']),
      total: d['total_karma'] != null ? n(d['total_karma']) : n(d['link_karma']) + n(d['comment_karma']),
      nsfw: sub is Map && sub['over_18'] == true,
      suspended: d['is_suspended'] == true,
    );
  }

  /// Avatar from about.json: signed-in -> guest -> public JSON.
  static Future<String?> avatar(String name) async {
    Map<String, dynamic>? d;
    if (RedditWebSession.i.signedIn) {
      try {
        final j = await RedditWebSession.i.getJson('/user/$name/about', includeOver18: !hideAdult.value);
        if (j['data'] is Map) d = Map<String, dynamic>.from(j['data']);
      } catch (_) {}
    }
    if (d == null && !LiveGate.skip) {
      try {
        final j = await GuestReddit.getJson('/user/$name/about.json', includeOver18: !hideAdult.value);
        if (j['data'] is Map) d = Map<String, dynamic>.from(j['data']);
      } catch (_) {}
    }
    if (d == null && !LiveGate.skip) {
      try {
        final u = Uri.https('www.reddit.com', '/user/$name/about.json', {'raw_json': '1'});
        await _pace(u.host);
        final r = await http.get(u, headers: {'User-Agent': browserUserAgent, 'Accept': 'application/json'}).timeout(const Duration(seconds: 10));
        if (r.statusCode == 200 && !r.body.trimLeft().startsWith('<')) {
          final j = jsonDecode(r.body);
          if (j is Map && j['data'] is Map) d = Map<String, dynamic>.from(j['data']);
        }
      } catch (_) {}
    }
    if (d == null) return null;
    final i = '${d['snoovatar_img'] ?? ''}'.isNotEmpty ? '${d['snoovatar_img']}' : '${d['icon_img'] ?? ''}';
    return i.isEmpty ? null : unesc(i);
  }

  /// Public, logged-out read of reddit.com/user/NAME/submitted.json (tries www.reddit.com then old.reddit.com
  /// with a realistic mobile browser User-Agent and over18 cookie when allowed).
  static Future<Map> _publicListing(String name, String? after, {bool includeOver18 = false}) async {
    _Unavailable? lastErr;
    for (final host in const ['www.reddit.com']) {
      final u = Uri.https(host, '/user/$name/submitted.json', {
        'limit': '100',
        'raw_json': '1',
        'sort': 'new',
        if (includeOver18) 'include_over_18': 'on',
        'after': ?after,
      });
      await _pace(u.host);
      final http.Response r;
      try {
        r = await http.get(u, headers: {
          'User-Agent': browserUserAgent,
          'Accept': 'application/json',
          if (includeOver18) 'Cookie': 'over18=1',
        }).timeout(const Duration(seconds: 10));
      } on TimeoutException {
        lastErr = _Unavailable('timed out', 'No response in 10 s from ${u.host}');
        continue;
      } catch (e) {
        lastErr = _Unavailable('network error', '$e');
        continue;
      }
      final detail = 'HTTP ${r.statusCode} from $u\n${_bodySnippet(r.body)}';
      if (r.statusCode != 200) {
        lastErr = _Unavailable('unavailable (HTTP ${r.statusCode})', detail);
        continue;
      }
      if ((r.headers['content-type'] ?? '').contains('html') || r.body.trimLeft().startsWith('<')) {
        lastErr = _Unavailable('unavailable (HTML page)', detail);
        continue;
      }
      final j = jsonDecode(r.body);
      if (j is! Map || j['data'] is! Map) {
        lastErr = _Unavailable('unexpected response', detail);
        continue;
      }
      return j;
    }
    throw lastErr ?? _Unavailable('unavailable', 'Reddit JSON hosts failed');
  }
}

/// Media availability: original URL → preview.redd.it → Wayback. Cached in SQLite.
/// Media is only reported gone on positive evidence (404/410, a known 'removed' redirect); 403/429/5xx/network errors
/// are "unsure" and the media keeps showing.
class MediaCheck {
  static final Map<String, _Job> _inflight = {};
  /// A single check never holds a slot longer than this (a slow Wayback or a stalled socket used to).
  static Duration checkTimeout = const Duration(seconds: 25);
  // Seams for tests.
  @visibleForTesting
  static http.Client Function() client = http.Client.new;
  @visibleForTesting
  static Future<String?> Function(String key) readCache = Db.mediaStatus;
  @visibleForTesting
  static Future<void> Function(String key, String result) writeCache = Db.setMediaStatus;
  @visibleForTesting
  static Future<String?> Function(String url) wayback = _wayback;
  @visibleForTesting
  static int retries = 1;
  @visibleForTesting
  static void reset() { _inflight.clear(); gone.value = const {}; _active = 0; _waiters.clear(); }

  /// Post ids whose first image turned out to be gone everywhere (used by 'Hide gone images').
  static final gone = ValueNotifier<Set<String>>(const {});
  static void markGone(String id) {
    if (!gone.value.contains(id)) gone.value = {...gone.value, id};
  }

  // Bounded concurrency so a fast scroll doesn't fire hundreds of probes at once. Waiters are served newest first
  // (what you're looking at now) and waiters nobody wants anymore (tile scrolled away and disposed) are dropped.
  static const maxConcurrent = 6;
  static int _active = 0;
  static final List<_Waiter> _waiters = [];
  @visibleForTesting
  static int get activeSlots => _active;
  @visibleForTesting
  static int get queued => _waiters.length;

  static Future<T> _limit<T>(Future<T> Function() f, bool Function() wanted) async {
    if (_active >= maxConcurrent) {
      final w = _Waiter(wanted);
      _waiters.add(w);
      if (!await w.c.future) throw const SkippedCheck();
    } else {
      _active++;
    }
    try {
      return await f();
    } finally {
      _active--;
      _next();
    }
  }

  static void _next() {
    while (_active < maxConcurrent && _waiters.isNotEmpty) {
      final w = _waiters.removeLast();
      if (w.wanted()) {
        _active++; // hand the slot over before anyone else can grab it
        w.c.complete(true);
      } else {
        w.c.complete(false);
      }
    }
  }

  /// Forget a result so a tap on 'retry' really checks again.
  static Future<void> forget(Post post, MediaItem item, {bool thumb = false}) async {
    final k = _keyOf(post, item, thumb);
    _inflight.remove('$thumb|$k');
    await writeCache(_cacheKey(k), '?');
    gone.value = {...gone.value}..remove(post.id);
  }

  static String _keyOf(Post post, MediaItem item, bool thumb) {
    final key = thumb ? item.thumb : item.full;
    // Never share an empty key between posts (that cached one post's result for all of them).
    return key.isNotEmpty ? key : (item.url.isNotEmpty ? item.url : 'post:${post.id}');
  }

  /// Returns a working URL, or null if the media is gone. [wanted] says whether the caller still cares (a tile
  /// that scrolled off returns false so its queued check is skipped). Timeouts and skips are never cached, so the
  /// next time the tile shows up it simply checks again.
  static Future<String?> resolve(Post post, MediaItem item, {bool thumb = false, bool Function()? wanted}) {
    final k = _keyOf(post, item, thumb);
    final id = '$thumb|$k';
    final job = _inflight[id];
    if (job != null) {
      if (wanted != null) job.wanted.add(wanted);
      return job.future;
    }
    final j = _Job();
    if (wanted != null) j.wanted.add(wanted);
    _inflight[id] = j;
    j.future = _limit(() => _resolve(post, item, k).timeout(checkTimeout), j.isWanted).then((u) {
      if (u == null) markGone(post.id);
      return u;
    }, onError: (Object e) {
      if (_inflight[id] == j) _inflight.remove(id);
      // Skipped (nobody's looking), timeout or unexpected error: not proof of anything. Hand back the raw URL
      // uncached; the next tile that shows this post checks again.
      return k.startsWith('http') ? k : (item.thumb.isNotEmpty ? item.thumb : null);
    });
    return j.future;
  }

  // v3: <=1.3.6 probed with a 1-byte Range request, which preview.redd.it answers with 206 even for deleted
  // images (a full GET is 404 + a grey placeholder), so dead previews were cached as working. Ignore those.
  static String _cacheKey(String k) => 'v3|$k';

  static Future<String?> _resolve(Post post, MediaItem item, String key) async {
    final cached = await readCache(_cacheKey(key));
    if (cached != null && cached != '?') return cached.isEmpty ? null : cached;
    final cands = <String>[
      if (key.startsWith('http')) key,
      if (item.type == MediaType.image) ...[item.full, item.url, ?item.preview],
      ..._previews(post.raw),
      if (item.thumb.isNotEmpty) item.thumb,
    ].where((u) => u.startsWith('http')).toSet();
    String? ok;
    String? unsure; // network/403/429: don't call it gone, don't cache
    final c = client();
    try {
      for (final u in cands) {
        var a = await alive(u, c);
        // Network hiccup / 429 / 5xx: back off and ask once more before moving on.
        for (var t = 0; a == null && t < retries; t++) {
          await Future.delayed(Duration(milliseconds: 600 * (1 << t)));
          a = await alive(u, c);
        }
        if (a == true) { ok = u; break; }
        if (a == null) unsure ??= u;
      }
    } finally {
      c.close();
    }
    if (ok == null && unsure != null) return unsure;
    if (ok == null && cands.isEmpty) return key.startsWith('http') ? key : null;
    // Wayback: the original upload first, then the preview it was resized from, each also without its
    // query string and as the i.redd.it original (Wayback often saved a different size or signature).
    for (final w in waybackCandidates([if (item.url.startsWith('http')) item.url, if (key.startsWith('http')) key, ?item.preview])) {
      if (ok != null) break;
      ok = await wayback(w);
    }
    if (ok == null) debugPrint('hobee: media gone for ${post.id} (${cands.length} candidates tried)');
    await writeCache(_cacheKey(key), ok ?? '');
    return ok;
  }

  /// Pure: the URLs worth asking the Wayback Machine about, most likely first, no duplicates, at most 5.
  @visibleForTesting
  static List<String> waybackCandidates(List<String> urls) {
    final out = <String>[];
    void add(String u) {
      if (u.startsWith('http') && !out.contains(u)) out.add(u);
    }
    for (final u0 in urls) {
      final u = unesc(u0);
      add(u);
      add(originalOf(u));
      final bare = u.split('?').first;
      add(bare);
    }
    return out.take(5).toList();
  }

  static List<String> _previews(Map d) {
    final out = <String>[];
    try {
      final img = d['preview']['images'][0];
      out.add(unesc(img['source']['url']));
      for (final r in (img['resolutions'] as List).reversed) {
        out.add(unesc(r['url']));
      }
    } catch (_) {}
    return out.where((u) => u.startsWith('http')).toList();
  }

  /// Pure verdict for one HTTP hop. true = served, false = clearly gone, null = unsure (keep showing).
  @visibleForTesting
  static bool? verdict(Uri url, int code, String? location) {
    if (code == 404 || code == 410) return false;
    if (code >= 300 && code < 400) {
      final loc = location ?? '';
      if (loc.contains('removed.png') || RegExp(r'/removed(\?|$)').hasMatch(loc)) return false;
      // i.imgur.com/<id>.jpg → imgur.com/<id> (HTML page) is imgur's "no such image".
      if (url.host == 'i.imgur.com' && RegExp(r'^https?://(www\.)?imgur\.com/[A-Za-z0-9]+$').hasMatch(loc)) return false;
      return null; // caller follows other redirects
    }
    if (code >= 200 && code < 300) return true; // any served bytes count; no size heuristics
    return null; // 401/403/429/5xx: not proof it's gone
  }

  /// Plain GET whose body is dropped as soon as the status arrives. No Range header: preview.redd.it replies 206 to a
  /// ranged request even when the image is deleted (only the full GET says 404), and HEAD is often 403/405.
  /// Redirects are followed by hand so placeholders like imgur's removed.png are seen.
  @visibleForTesting
  static Future<bool?> alive(String url, [http.Client? c]) async {
    final cl = c ?? client();
    try {
      var u = Uri.parse(url);
      for (var hop = 0; hop < 4; hop++) {
        final rq = http.Request('GET', u)
          ..followRedirects = false
          ..headers.addAll({'User-Agent': _ua, 'Accept': 'image/*,video/*,*/*'});
        final s = await cl.send(rq).timeout(const Duration(seconds: 10));
        unawaited(s.stream.listen(null, cancelOnError: true).cancel().catchError((_) {}));
        final loc = s.headers['location'];
        final v = verdict(u, s.statusCode, loc);
        if (s.statusCode >= 300 && s.statusCode < 400 && v == null && loc != null) {
          u = u.resolve(loc);
          continue;
        }
        return v;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      if (c == null) cl.close();
    }
  }

  static Future<String?> _wayback(String url) async {
    if (url.isEmpty) return null;
    try {
      final r = await http.get(Uri.https('archive.org', '/wayback/available', {'url': url}), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) return null;
      final s = jsonDecode(r.body)['archived_snapshots']?['closest'];
      if (s == null || s['available'] != true) return await _waybackCdx(url);
      // id_ suffix returns the raw archived bytes instead of the Wayback frame.
      final m = RegExp(r'^https?://web\.archive\.org/web/(\d+)/(.*)$').firstMatch('${s['url']}');
      return m == null ? '${s['url']}' : 'https://web.archive.org/web/${m.group(1)}id_/${m.group(2)}';
    } catch (_) {
      return null;
    }
  }
}

/// The availability API only looks for one exact URL; the CDX index also finds captures of the same file
/// with any query string (preview sizes, signatures). Returns the newest good capture, or null.
Future<String?> _waybackCdx(String url) async {
  try {
    final bare = url.split('?').first.replaceFirst(RegExp(r'^https?://'), '');
    final r = await http.get(Uri.https('web.archive.org', '/cdx/search/cdx', {
      'url': bare, 'matchType': 'prefix', 'filter': 'statuscode:200', 'output': 'json', 'limit': '-1', 'fl': 'timestamp,original',
    }), headers: {'User-Agent': _ua}).timeout(const Duration(seconds: 15));
    if (r.statusCode != 200 || r.body.trim().isEmpty) return null;
    return waybackFromCdx(r.body);
  } catch (_) {
    return null;
  }
}

/// Pure: raw-bytes Wayback URL from a CDX JSON reply ([header, [timestamp, original], ...]), newest row wins.
@visibleForTesting
String? waybackFromCdx(String body) {
  try {
    final rows = (jsonDecode(body) as List).skip(1).whereType<List>().where((r) => r.length >= 2).toList();
    if (rows.isEmpty) return null;
    final r = rows.last;
    return 'https://web.archive.org/web/${r[0]}id_/${r[1]}';
  } catch (_) {
    return null;
  }
}

class SkippedCheck implements Exception {
  const SkippedCheck();
}

class _Waiter {
  final bool Function() wanted;
  final c = Completer<bool>();
  _Waiter(this.wanted);
}

class _Job {
  late Future<String?> future;
  final List<bool Function()> wanted = [];
  // Checks started without a [wanted] callback (tests, viewer) are always wanted.
  bool isWanted() => wanted.isEmpty || wanted.any((w) => w());
}
