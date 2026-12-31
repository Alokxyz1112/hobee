import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'list_footer.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'glass.dart';
import 'api.dart';
import 'backend/adaptive_loop.dart';
import 'backend/http_client.dart';
import 'backend/media_recovery.dart';
import 'auth.dart';
import 'web_session.dart';
import 'archive.dart';
import 'archive_ui.dart';
import 'db.dart';
import 'dedupe.dart';
import 'crash_log.dart';
import 'load_all.dart';
import 'filters.dart';
import 'sub_search.dart';
import 'sub_users.dart';
import 'viewed.dart';
import 'find_ui.dart';
import 'models.dart';
import 'source_bar.dart';
import 'accounts.dart';
import 'download.dart';
import 'viewer.dart';

const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const _headerH = 28.0;
const _cols = 3;

class _Section {
  final int year, month;
  String? custom;
  final List<int> idx = []; // indices into entries
  _Section(this.year, this.month);
  String get label => custom ?? '${_months[month - 1]} $year';
}

class GalleryScreen extends StatefulWidget {
  final String? title;
  final bool sources;
  final Widget? leading;
  final List<Widget> actions;
  final Widget? header;
  final VoidCallback? onTitleTap;
  const GalleryScreen({super.key, this.title, this.sources = true, this.leading, this.actions = const [], this.header, this.onTitleTap});
  @override
  State<GalleryScreen> createState() => _GalleryScreenState();
}

class _GalleryScreenState extends State<GalleryScreen> {
  final sc = ScrollController();
  List<Entry> entries = [];
  List<_Section> sections = [];
  List<Post> _all = [];
  Map<String, List<Post>> copies = {};
  bool loading = false, done = false, seeking = false, bulk = false, cancel = false;
  int bulkPages = 0;
  String? error, seekMsg;
  final Set<String> _selected = {};
  bool get _selecting => _selected.isNotEmpty;

  bool _active = true;
  String? _loaded;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final a = TickerMode.valuesOf(context).enabled;
    if (a && !_active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_loaded != effectiveSource()) { _switch(); } else { _rebuild(); }
      });
    }
    _active = a;
  }

  bool _lastSignedIn = RedditWebSession.i.signedIn || Auth.i.loggedIn;

  void _onSessionChanged() {
    final nowSignedIn = RedditWebSession.i.signedIn || Auth.i.loggedIn;
    if (nowSignedIn == _lastSignedIn) return;
    _lastSignedIn = nowSignedIn;
    Api.clearFreshness();
    _loaded = null;
    if (_active && mounted) _refreshTop();
  }

  void _onLiveRefresh() {
    Api.clearFreshness();
    _loaded = null;
    if (_active && mounted) _refreshTop();
  }

  @override
  void initState() {
    super.initState();
    currentSource.addListener(_switch);
    subSort.addListener(_switchSort);
    viewFilters.addListener(_rebuildSoon);
    Dedupe.version.addListener(_rebuildSoon);
    MediaCheck.gone.addListener(_goneChanged);
    dateRange.addListener(_seek);
    Viewed.names.addListener(_viewedChanged);
    Viewed.hide.addListener(_viewedChanged);
    RedditWebSession.i.addListener(_onSessionChanged);
    Auth.i.addListener(_onSessionChanged);
    liveRefreshNonce.addListener(_onLiveRefresh);
    sc.addListener(() {
      if (sc.position.pixels > sc.position.maxScrollExtent - AdaptiveLoop.i.tuned.prefetchDistancePx) _more();
    });
    _switch();
  }

  @override
  void dispose() {
    _fetchCancel?.cancel();
    _retryT?.cancel();
    currentSource.removeListener(_switch);
    subSort.removeListener(_switchSort);
    viewFilters.removeListener(_rebuildSoon);
    Dedupe.version.removeListener(_rebuildSoon);
    _rebuildT?.cancel();
    MediaCheck.gone.removeListener(_goneChanged);
    _goneT?.cancel();
    dateRange.removeListener(_seek);
    sc.dispose();
    Viewed.names.removeListener(_viewedChanged);
    Viewed.hide.removeListener(_viewedChanged);
    RedditWebSession.i.removeListener(_onSessionChanged);
    Auth.i.removeListener(_onSessionChanged);
    liveRefreshNonce.removeListener(_onLiveRefresh);
    super.dispose();
  }

  void _switchSort() {
    if (!_active) return;
    if (currentSource.value.startsWith('r/') || currentSource.value.startsWith('u/')) _switch();
  }

  Future<void> _seek() async {
    if (!_active || restoringFilters) return;
    final r = dateRange.value;
    if (r == null || seeking) return;
    final src = effectiveSource();
    setState(() { seeking = true; seekMsg = 'Looking for older posts…'; });
    final err = await pageUntil(src, r.start, (pages, oldest) {
      if (!mounted) return;
      setState(() => seekMsg = 'Fetched $pages page${pages == 1 ? '' : 's'}'
          '${oldest == null ? '' : ' · back to ${oldest.day}/${oldest.month}/${oldest.year}'}');
    });
    if (!mounted) return;
    final (_, d) = await Db.cursor(src);
    if (!mounted) return;
    if (src == effectiveSource()) done = d;
    await _fromDb();
    if (!mounted) return;
    setState(() { seeking = false; seekMsg = null; if (err != null) error = err; });
  }

  Future<void> _switch() async {
    if (!_active) return;
    final src = effectiveSource();
    // Same source with fresh pages already in memory: keep them; refresh if cache is stale.
    if (src == _loaded && _all.isNotEmpty) {
      _rebuild();
      if (Api.isCacheStale(src)) _refreshTop();
      return;
    }
    _loaded = src;
    _bg = 0;
    _bgStart = DateTime.now();
    await _fromDb();
    final (_, d) = await Db.cursor(src);
    if (!mounted || src != effectiveSource()) return;
    setState(() => done = d);
    if (entries.isEmpty) {
      await _more();
    } else {
      _refreshTop();
    }
  }

  Future<void> _fromDb() async {
    final src = effectiveSource();
    final rawAll = await Db.load(src);
    final all = dedupePostsById(rawAll.where((p) => !isDeletedOrRemovedPost(p)));
    if (!mounted || src != effectiveSource()) return;
    _all = all;
    // Show posts right away; duplicate grouping catches up once saved hashes are read.
    _rebuild();
    if (!dupesOn || textish) return;
    await Dedupe.warm(all);
    if (!mounted || src != effectiveSource()) return;
    _rebuildSoon();
  }

  Timer? _goneT;
  void _goneChanged() {
    if (!hideGone.value) return;
    _goneT ??= Timer(const Duration(milliseconds: 700), () { _goneT = null; _anchor = true; _rebuild(); });
  }

  /// Filter changes and dedupe hash updates come in bursts (typing, chips, hashing); refilter once per burst.
  Timer? _rebuildT;
  void _rebuildSoon() {
    _rebuildT?.cancel();
    _rebuildT = Timer(const Duration(milliseconds: 150), _rebuild);
  }

  int _bg = 0, _shown = 0, _textHits = 0;
  DateTime _bgStart = DateTime.now();
  bool _anchor = false;
  void _viewedChanged() {
    if (!isSubSearch(effectiveSource()) && !isSubSearch(_loaded ?? '')) return;
    _anchor = true;
    _rebuildSoon();
  }

  void _rebuild() {
    _rebuildT?.cancel();
    if (!_active || !mounted) return;
    final old = entries;
    final g = hideGone.value ? MediaCheck.gone.value : const <String>{};
    var shown = filterAndCount(_all);
    if (g.isNotEmpty) shown = shown.where((p) => !g.contains(p.id)).toList();
    _shown = shown.length;
    _textHits = textish ? 0 : shown.where((p) => p.media.isEmpty).length;
    var cp = <String, List<Post>>{};
    if (dupesOn && !textish) (shown, cp) = Dedupe.collapse(shown);
    copies = cp;
    final e = flatten(shown);
    final secs = <_Section>[];
    final rel = Rel.active && relevanceSort.value;
    final ranked = rel || (isSubSearch(effectiveSource()) && srSort.value != SrSort.newest);
    if (ranked && e.isNotEmpty) {
      final d = e.first.post.date.toLocal();
      secs.add(_Section(d.year, d.month)..custom = rel ? 'Most relevant' : srSortLabels[srSort.value]);
    }
    for (var i = 0; i < e.length; i++) {
      if (ranked) { secs.last.idx.add(i); continue; }
      final d = e[i].post.date.toLocal();
      if (secs.isEmpty || secs.last.year != d.year || secs.last.month != d.month) secs.add(_Section(d.year, d.month));
      secs.last.idx.add(i);
    }
    final anchor = _anchor;
    _anchor = false;
    double? to;
    if (anchor && sc.hasClients && sc.offset > 0 && old.isNotEmpty) {
      final pos = sc.position;
      final tile = pos.viewportDimension > 0 ? (context.size?.width ?? 360) / _cols : 120.0;
      to = anchoredOffset(sc.offset, pos.maxScrollExtent + pos.viewportDimension, [for (final x in old) x.post.id], {for (final x in e) x.post.id}, tile, _cols);
    }
    if (mounted) setState(() { entries = e; sections = secs; });
    _checkEndSoon();
    if (to != null) {
      final t = to;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && sc.hasClients) sc.jumpTo(t.clamp(0.0, sc.position.maxScrollExtent));
      });
      return;
    }
    if (mounted && sc.hasClients && sc.offset > 0 && sc.position.maxScrollExtent < sc.offset) sc.jumpTo(0);
  }

  Future<void> _refreshTop() async {
    clearAllRouteCooldowns();
    final src = effectiveSource();
    if (mounted) setState(() { loading = true; error = null; });
    try {
      await Api.fetchMore(src, fromStart: true);
      if (mounted) setState(() => error = null);
    } catch (e) {
      if (mounted) setState(() => error = 'Live refresh failed: ${'$e'.replaceFirst('Exception: ', '')}');
    } finally {
      if (mounted) setState(() => loading = false);
    }
    if (mounted && src == effectiveSource()) await _fromDb();
  }

  /// Load the next page whenever the end of the list is close: on scroll, and also after a page lands or tiles get
  /// hidden (the list may not fill the screen, so no scroll event would ever come and 'Load more' would sit there).
  void _nearEnd() {
    if (!mounted || !sc.hasClients || loading || done || bulk || error != null || _noGrow >= 5) return;
    if (sc.position.pixels > sc.position.maxScrollExtent - AdaptiveLoop.i.tuned.prefetchDistancePx) _more();
  }

  void _checkEndSoon() => WidgetsBinding.instance.addPostFrameCallback((_) => _nearEnd());

  CancelToken? _fetchCancel;
  int _errRetry = 0;
  Timer? _retryT;
  int _noGrow = 0; // auto-loads in a row that added nothing visible; stop after a few until the user scrolls
  int _auto = 0;
  Future<void> _more({bool auto = false}) async {
    if (loading || done) return;
    if (!auto) { _auto = 0; _noGrow = 0; _bg = 0; _bgStart = DateTime.now(); }
    final before = entries.length;
    final src = effectiveSource();
    setState(() { loading = true; error = null; });
    var again = false;
    try {
      // Hard cap: whatever stalls underneath, the spinner turns into an error with Retry.
      _fetchCancel?.cancel();
      final tok = CancelToken();
      _fetchCancel = tok;
      final n = await Api.fetchMore(src, cancel: tok).timeout(const Duration(seconds: 120), onTimeout: () => throw TimeoutException('No response in 2 minutes, tap Retry'));
      if (src != effectiveSource()) {
        // Switched source mid-load; the new source's first page was skipped by the guard above.
        again = entries.isEmpty;
      } else {
        if (n < 0) done = true;
        final (_, d) = await Db.cursor(src);
        done = d;
        await _fromDb();
        // Keep fetching if this page was sparse under Images/Videos/Galleries filters or screen isn't filled yet.
        final isMediaFilter = mediaFilter.value == MediaFilter.images ||
            mediaFilter.value == MediaFilter.videos ||
            mediaFilter.value == MediaFilter.galleries;
        final addedTiles = entries.length - before;
        final needMoreMedia = isMediaFilter && addedTiles < 12 && entries.length < 36;
        again = !done && dateRange.value == null && _auto < 6 &&
            (needMoreMedia || (sc.hasClients && sc.position.maxScrollExtent < 600));
        // Search on a subreddit: keep paging in the background until enough matches, for a while.
        if (!done && !again && isSubSearch(src) && Rel.queryText().trim().isNotEmpty &&
            keepSearching(shown: _shown, pages: _bg, spent: DateTime.now().difference(_bgStart))) {
          _bg++;
          again = true;
        }
      }
      _errRetry = 0;
      _noGrow = entries.length > before ? 0 : _noGrow + 1;
    } catch (e) {
      if (e is CancelledException) return;
      if (src == effectiveSource()) {
        // One quiet retry before showing the button: most failures are a host hiccup.
        if (_errRetry < 1) {
          _errRetry++;
          _retryT?.cancel();
          _retryT = Timer(const Duration(seconds: 3), () { _retryT = null; if (mounted && src == effectiveSource()) _more(auto: true); });
        } else {
          error = 'Couldn\'t load more: ${'$e'.replaceFirst('Exception: ', '')}';
        }
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
    if (again && mounted) { _auto++; await _more(auto: true); } else { _checkEndSoon(); }
  }

  int bulkAdded = 0;
  Future<void> _loadAll() async {
    if (bulk) return;
    final src = effectiveSource();
    setState(() { bulk = true; cancel = false; bulkPages = 0; bulkAdded = 0; error = null; });
    _retryT?.cancel();
    // A page may already be loading (scroll or auto load). Wait for it instead of spinning on it.
    for (var i = 0; i < 300 && loading && mounted && !cancel; i++) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    bool gone() => !mounted || cancel || src != effectiveSource();
    final runner = LoadAllRunner(
      stopped: gone,
      fetch: () async {
        final n = await Api.fetchMore(src);
        final (_, d) = await Db.cursor(src);
        return (added: n, done: n < 0 || d);
      },
      onRefresh: () async { if (!gone()) await _fromDb(); },
      onProgress: (p) { if (!gone()) setState(() { bulkPages = p.pages; bulkAdded = p.added; }); },
    );
    LoadAllEnd end;
    try {
      end = await runner.run();
    } catch (e, st) {
      CrashLog.record(e, st, 'loadAll');
      end = LoadAllEnd.gaveUp;
    }
    if (!mounted) return;
    if (src == effectiveSource()) {
      final (_, d) = await Db.cursor(src);
      if (!mounted) return;
      done = d;
    }
    setState(() {
      bulk = false;
      if (end == LoadAllEnd.gaveUp) error = 'Loading stopped after repeated errors. Tap Retry to carry on.';
    });
  }

  String get _oldest {
    if (_all.isEmpty) return '';
    final d = _all.map((p) => p.created).reduce((a, b) => a < b ? a : b);
    final t = DateTime.fromMillisecondsSinceEpoch(d * 1000).toLocal();
    return ' · back to ${t.day}/${t.month}/${t.year}';
  }

  double _offsetOf(int s, double w) {
    final cell = w / _cols;
    var off = 0.0;
    for (var i = 0; i < s; i++) {
      off += _headerH + (sections[i].idx.length / _cols).ceil() * cell;
    }
    return off;
  }

  void _jump() {
    final years = <int, List<int>>{};
    for (var i = 0; i < sections.length; i++) {
      years.putIfAbsent(sections[i].year, () => []).add(i);
    }
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: glassFill(context),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        builder: (_, c) => ListView(controller: c, children: [
          if (!done)
            ListTile(
              leading: const Icon(Icons.cloud_download_outlined),
              title: const Text('Fetch older posts (all pages)'),
              subtitle: const Text('Adds older months to this list'),
              onTap: () { Navigator.pop(ctx); _loadAll(); },
            ),
          for (final y in years.keys) ...[
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 2), child: Text('$y', style: Theme.of(ctx).textTheme.titleMedium)),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(spacing: 6, runSpacing: 6, children: [
                for (final si in years[y]!)
                  ActionChip(
                    label: Text('${_months[sections[si].month - 1].substring(0, 3)} (${sections[si].idx.length})'),
                    onPressed: () {
                      Navigator.pop(ctx);
                      final w = MediaQuery.of(context).size.width;
                      sc.jumpTo(_offsetOf(si, w).clamp(0, sc.position.maxScrollExtent));
                    },
                  ),
              ]),
            ),
          ],
          const SizedBox(height: 24),
        ]),
      ),
    );
  }


  void _toggleSelect(String postId) {
    setState(() {
      if (!_selected.remove(postId)) _selected.add(postId);
    });
  }

  void _selectAllVisible() {
    setState(() {
      for (final e in entries) {
        _selected.add(e.post.id);
      }
    });
  }

  void _clearSelection() {
    setState(() => _selected.clear());
  }

  Future<void> _downloadSelected() async {
    if (_selected.isEmpty) return;
    final postsById = <String, Post>{};
    for (final e in entries) {
      if (_selected.contains(e.post.id)) postsById.putIfAbsent(e.post.id, () => e.post);
    }
    final queue = <(Post, MediaItem)>[
      for (final p in postsById.values)
        for (final m in p.media)
          if (!m.external) (p, m),
    ];
    if (queue.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No downloadable media in selected posts')));
      return;
    }

    ({String uri, String label}) folder;
    try {
      folder = await DownloadConfig.ensureFolder();
    } on DownloadCancelledException {
      return;
    } catch (err) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not open folder: $err')));
      }
      return;
    }
    if (!mounted) return;

    final progress = ValueNotifier<(int done, int total, String label)>((0, queue.length, folder.label));
    var skipAllErrors = false;
    var saved = 0;
    var failed = 0;
    var aborted = false;

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: ValueListenableBuilder(
          valueListenable: progress,
          builder: (_, p, _) => AlertDialog(
            title: Text('Downloading to ${p.$3}'),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              LinearProgressIndicator(value: p.$2 == 0 ? null : p.$1 / p.$2),
              const SizedBox(height: 10),
              Text('${p.$1} of ${p.$2} files'),
            ]),
            actions: [
              TextButton(onPressed: () { aborted = true; }, child: const Text('Stop')),
            ],
          ),
        ),
      ),
    );

    for (var idx = 0; idx < queue.length && !aborted; idx++) {
      final (post, item) = queue[idx];
      var retry = true;
      while (retry && !aborted) {
        retry = false;
        try {
          await Downloader.save(item, 'hobee_${post.id}', folderUri: folder.uri, folderLabel: folder.label);
          saved++;
          if (saved == 1) Interest.downloaded(post);
        } catch (err) {
          if (skipAllErrors || !mounted) {
            failed++;
          } else {
            final choice = await showDialog<String>(
              context: context,
              barrierDismissible: false,
              builder: (ctx) => AlertDialog(
                title: const Text('Download failed'),
                content: Text('File ${idx + 1} of ${queue.length} failed:\n$err'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx, 'skipAll'), child: const Text('Skip all')),
                  TextButton(onPressed: () => Navigator.pop(ctx, 'skip'), child: const Text('Skip')),
                  FilledButton(onPressed: () => Navigator.pop(ctx, 'retry'), child: const Text('Retry')),
                ],
              ),
            );
            if (choice == 'retry') {
              retry = true;
            } else {
              if (choice == 'skipAll') skipAllErrors = true;
              failed++;
            }
          }
        }
      }
      progress.value = (idx + 1, queue.length, folder.label);
    }

    if (mounted) Navigator.of(context, rootNavigator: true).pop();
    progress.dispose();
    if (!mounted) return;
    _clearSelection();
    final msg = failed == 0
        ? 'Saved $saved file${saved == 1 ? '' : 's'} to ${folder.label}'
        : 'Saved $saved file${saved == 1 ? '' : 's'} to ${folder.label} ($failed skipped)';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      action: saved > 0 ? SnackBarAction(label: 'Open', onPressed: () => DownloadConfig.openFolder(folder.uri)) : null,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final deep = isDeep(effectiveSource());
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _clearSelection();
      },
      child: Scaffold(
      backgroundColor: Colors.transparent,
      extendBody: true,
      body: RefreshIndicator(
        onRefresh: _refreshTop,
        child: CustomScrollView(
          controller: sc,
          // Build (and so start loading) about two screens of tiles ahead of the viewport.
          scrollCacheExtent: const ScrollCacheExtent.pixels(1600),
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            _selecting
                ? SliverAppBar(
                    key: const Key('selection-app-bar'),
                    pinned: true,
                    flexibleSpace: const GlassBar(),
                    leading: IconButton(icon: const Icon(Icons.close), tooltip: 'Cancel selection', onPressed: _clearSelection),
                    title: Text('${_selected.length} selected'),
                    actions: [
                      IconButton(icon: const Icon(Icons.select_all), tooltip: 'Select all', onPressed: _selectAllVisible),
                      IconButton(icon: const Icon(Icons.clear_all), tooltip: 'Clear', onPressed: _clearSelection),
                      IconButton(icon: const Icon(Icons.download), tooltip: 'Download selected', onPressed: _downloadSelected),
                    ],
                  )
                : SliverAppBar(pinned: true, flexibleSpace: const GlassBar(), 
        leading: widget.leading,
        title: TitleButton(widget.title ?? 'Hobee', onTap: widget.onTitleTap),
        actions: [
          ...widget.actions,
          IconButton(icon: const Icon(Icons.calendar_month), tooltip: 'Jump to month', onPressed: sections.isEmpty ? null : _jump),
          IconButton(
            tooltip: 'More', icon: const Icon(Icons.more_vert),
            onPressed: () => showActionsSheet(context,
                onRefresh: _refreshTop,
                onTop: () => sc.hasClients ? sc.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut) : null,
                onRandom: () {
                  if (entries.isEmpty) return;
                  final i = Random().nextInt(entries.length);
                  Navigator.push(context, MaterialPageRoute(builder: (_) => Viewer(entries: entries, start: i)));
                }),
          ),
        ],
        bottom: SourceAndFilterBar(sources: widget.sources),
      ),
            if (widget.header != null) SliverToBoxAdapter(child: widget.header),
            if (deep)
              SliverToBoxAdapter(
                child: DeepStatusPanel(
                  all: _all, bulk: bulk, done: done, bulkPages: bulkPages, oldest: _oldest, error: error,
                  onRetry: () { setState(() => error = null); _refreshTop(); },
                  onFetchAll: _loadAll,
                  onCancel: () => setState(() => cancel = true),
                  bulkAdded: bulkAdded,
                  onShowText: () { mediaFilter.value = MediaFilter.text; applyLayout(PostLayout.card); },
                ),
              ),
            if (seeking)
              SliverToBoxAdapter(
                child: Column(children: [
                  const LinearProgressIndicator(),
                  Padding(padding: const EdgeInsets.all(8), child: Text(seekMsg ?? '', style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12))),
                ]),
              ),
            for (final s in sections)
              SliverMainAxisGroup(slivers: [
                SliverPersistentHeader(pinned: true, delegate: _Header(s.label, '${s.idx.length}', cs)),
                SliverGrid(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: _cols, mainAxisSpacing: 0, crossAxisSpacing: 0),
                  delegate: SliverChildBuilderDelegate((_, j) {
                    final i = s.idx[j];
                    final e = entries[i];
                    final dup = copies[e.post.id];
                    final isSel = _selected.contains(e.post.id);
                    return GestureDetector(
                      onTap: () => _selecting ? _toggleSelect(e.post.id) : Navigator.push(context, MaterialPageRoute(builder: (_) => Viewer(entries: entries, start: i))),
                      onLongPress: () => _toggleSelect(e.post.id),
                      child: Padding(
                        padding: const EdgeInsets.all(1),
                        child: Stack(fit: StackFit.expand, children: [
                          if (deep)
                            ArchiveImage(key: ValueKey(e.item.thumb), post: e.post, item: e.item, cacheWidth: 360, deep: true)
                          else
                          e.item.thumb.isEmpty
                              ? Container(color: cs.surfaceContainerHighest, child: const Icon(Icons.movie))
                              : Image.network(e.item.thumb, fit: BoxFit.cover, cacheWidth: 360, gaplessPlayback: true,
                                  semanticLabel: e.post.title,
                                  frameBuilder: (_, child, frame, sync) => sync ? child : AnimatedOpacity(opacity: frame == null ? 0 : 1, duration: const Duration(milliseconds: 180), child: child),
                                  errorBuilder: (_, _, _) => Container(color: cs.surfaceContainerHighest, child: const Icon(Icons.broken_image))),
                          if (deep) Positioned(left: 4, bottom: 4, child: StatusBadge(e.post)),
                          if (e.post.recovered)
                            Positioned(
                              left: 4,
                              top: 4,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.72), borderRadius: BorderRadius.circular(4)),
                                child: const Text('Recovered', style: TextStyle(color: Colors.white, fontSize: 9.5, fontWeight: FontWeight.w600)),
                              ),
                            ),
                          if (!deep && e.index == 0) Positioned(left: 3, bottom: 3, right: 30, child: Align(alignment: Alignment.bottomLeft, child: TileAuthor(e.post.author))),
                          if (e.item.type != MediaType.image)
                            const Positioned(right: 4, top: 4, child: _Badge(Icons.play_arrow_rounded)),
                          if (e.post.media.length > 1)
                            const Positioned(left: 4, top: 4, child: _Badge(Icons.collections_rounded)),
                          if (dup != null && e.index == 0) Positioned(right: 4, bottom: 4, child: DupBadge(dup.length)),
                          if (_selecting)
                            Positioned.fill(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: isSel ? cs.primary.withValues(alpha: 0.25) : Colors.black26,
                                  border: isSel ? Border.all(color: cs.primary, width: 3) : null,
                                ),
                                child: Align(
                                  alignment: Alignment.topRight,
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      isSel ? Icons.check_circle : Icons.radio_button_unchecked,
                                      color: isSel ? cs.primary : Colors.white70,
                                      size: 22,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ]),
                      ),
                    );
                  }, childCount: s.idx.length),
                ),
              ]),
            if (_textHits > 0 && Rel.queryText().trim().isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Center(
                    child: FilledButton.tonalIcon(
                      key: const Key('show-text-hits'),
                      onPressed: () => applyLayout(PostLayout.card),
                      icon: const Icon(Icons.article_outlined),
                      label: Text('$_textHits matching text post${_textHits == 1 ? '' : 's'}. Show them', textAlign: TextAlign.center),
                    ),
                  ),
                ),
              ),
            SliverToBoxAdapter(
              child: ListFooter(
                loading: loading,
                error: error,
                done: done,
                empty: entries.isEmpty && _textHits == 0,
                searching: isSubSearch(effectiveSource()) && Rel.queryText().trim().isNotEmpty,
                checkedTo: isSubSearch(effectiveSource()) ? oldestLabel(_all) : null,
                widerLabel: widerQuery(effectiveSource(), searchQuery.value) == null ? null : 'Search all of r/${subParts(effectiveSource()).sub} for "${searchQuery.value.trim()}"',
                onWider: () => searchWider(effectiveSource()),
                onMore: _more,
                doneChild: entries.isEmpty && textish && _all.any((p) => p.media.isEmpty)
                    ? TextButton.icon(onPressed: () => applyLayout(PostLayout.card), icon: const Icon(Icons.view_agenda_outlined), label: const Text('Text posts show in Card / Compact layout'))
                    : Text(entries.isEmpty ? (_all.isEmpty ? (deep ? 'No archived posts' : 'No media here') : (_all.every((p) => p.media.isEmpty) ? 'All posts are text, no media' : 'Nothing matches these filters')) : 'No more posts', textAlign: TextAlign.center),
              ),
            ),
            SliverToBoxAdapter(child: SizedBox(height: MediaQuery.paddingOf(context).bottom + 4)),
          ],
        ),
      ),
    ),
    );
  }
}

class _Header extends SliverPersistentHeaderDelegate {
  final String label, count;
  final ColorScheme cs;
  _Header(this.label, this.count, this.cs);
  @override
  double get maxExtent => _headerH;
  @override
  double get minExtent => _headerH;
  @override
  bool shouldRebuild(_Header o) => o.label != label || o.count != count || o.cs != cs;
  @override
  Widget build(BuildContext context, double shrink, bool overlaps) => Container(
        color: cs.surface.withValues(alpha: 0.55),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.centerLeft,
        child: Row(children: [
          Container(width: 4, height: 16, color: cs.primary),
          const SizedBox(width: 8),
          Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
          const Spacer(),
          Text(count, style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
        ]),
      );
}

class _Badge extends StatelessWidget {
  final IconData icon;
  const _Badge(this.icon);
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(6)),
        child: Icon(icon, color: Colors.white, size: 16),
      );
}

/// Keep the view near the same item when entries above it disappear: estimate the top item
/// from the scroll fraction, then move up by the rows removed above it.
double anchoredOffset(double offset, double total, List<String> oldIds, Set<String> kept, double tile, int cols) {
  if (oldIds.isEmpty || total <= 0) return offset;
  final top = (offset / total * oldIds.length).floor().clamp(0, oldIds.length - 1);
  var gone = 0;
  for (var i = 0; i < top; i++) {
    if (!kept.contains(oldIds[i])) gone++;
  }
  final o = offset - (gone / cols).floor() * tile;
  return o < 0 ? 0 : o;
}
