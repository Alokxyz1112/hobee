import 'keyword_ui.dart';
import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'list_footer.dart';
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
import 'filters.dart';
import 'find_ui.dart';
import 'models.dart';
import 'source_bar.dart';
import 'viewer.dart';
import 'sub_search.dart';

class FeedScreen extends StatefulWidget {
  final String? title;
  final bool sources;
  final Widget? leading;
  final List<Widget> actions;
  final Widget? header;
  final VoidCallback? onTitleTap;
  const FeedScreen({super.key, this.title, this.sources = true, this.leading, this.actions = const [], this.header, this.onTitleTap});
  @override
  State<FeedScreen> createState() => _FeedScreenState();
}

class _FeedScreenState extends State<FeedScreen> {
  final sc = ScrollController();
  final pc = PageController();

  void _open(int i) => Navigator.push(context, MaterialPageRoute(builder: (_) => Viewer(entries: flatten(posts), start: flatten(posts.sublist(0, i)).length))).then((_) => _apply());
  List<Post> _all = [];
  List<Post> posts = [];
  Map<String, List<Post>> copies = {};

  List<Post> _filter(List<Post> all) {
    var shown = filterAndCount(all);
    var cp = <String, List<Post>>{};
    if (dupesOn && !textish) (shown, cp) = Dedupe.collapse(shown);
    copies = cp;
    return shown;
  }
  Timer? _applyT;
  void _applySoon() {
    _applyT?.cancel();
    _applyT = Timer(const Duration(milliseconds: 150), _apply);
  }

  bool loading = false, done = false;
  String? error;
  CancelToken? _fetchCancel;
  int _auto = 0;

  bool _active = true;
  String? _loaded;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final a = TickerMode.valuesOf(context).enabled;
    if (a && !_active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_loaded != effectiveSource()) { _load(); } else { _apply(); }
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
    if (_active && mounted) _refresh();
  }

  void _onLiveRefresh() {
    Api.clearFreshness();
    _loaded = null;
    if (_active && mounted) _refresh();
  }

  @override
  void initState() {
    super.initState();
    currentSource.addListener(_load);
    subSort.addListener(_load);
    viewFilters.addListener(_applySoon);
    Dedupe.version.addListener(_applySoon);
    postLayout.addListener(_apply);
    RedditWebSession.i.addListener(_onSessionChanged);
    Auth.i.addListener(_onSessionChanged);
    liveRefreshNonce.addListener(_onLiveRefresh);
    sc.addListener(() {
      if (sc.position.pixels > sc.position.maxScrollExtent - AdaptiveLoop.i.tuned.prefetchDistancePx) _more();
    });
    _load();
  }

  @override
  void dispose() {
    _fetchCancel?.cancel();
    currentSource.removeListener(_load);
    subSort.removeListener(_load);
    viewFilters.removeListener(_applySoon);
    _applyT?.cancel();
    Dedupe.version.removeListener(_applySoon);
    postLayout.removeListener(_apply);
    RedditWebSession.i.removeListener(_onSessionChanged);
    Auth.i.removeListener(_onSessionChanged);
    liveRefreshNonce.removeListener(_onLiveRefresh);
    super.dispose();
  }

  Future<void> _load() async {
    if (!_active) return;
    final src = effectiveSource();
    _loaded = src;
    final p = dedupePostsById((await Db.load(src)).where((x) => !isDeletedOrRemovedPost(x)));
    await Dedupe.warm(p);
    final (_, d) = await Db.cursor(src);
    if (src != effectiveSource()) return;
    if (mounted) setState(() { _all = p; posts = _filter(p); done = d; error = null; });
    if (p.isEmpty) {
      _more();
    } else if (Api.isCacheStale(src)) {
      _refresh();
    }
  }

  int _bg = 0;
  DateTime _bgStart = DateTime.now();
  Future<void> _more({bool auto = false}) async {
    if (loading || done) return;
    if (!auto) { _auto = 0; _bg = 0; _bgStart = DateTime.now(); }
    final beforeCount = posts.length;
    setState(() { loading = true; error = null; });
    final src = effectiveSource();
    var switched = false;
    try {
      _fetchCancel?.cancel();
      final tok = CancelToken();
      _fetchCancel = tok;
      await Api.fetchMore(src, cancel: tok).timeout(const Duration(seconds: 120), onTimeout: () => throw TimeoutException('No response in 2 minutes, tap Retry'));
      final (_, d) = await Db.cursor(src);
      final p = dedupePostsById((await Db.load(src)).where((x) => !isDeletedOrRemovedPost(x)));
      if (src == effectiveSource()) { _all = p; posts = _filter(p); done = d; }
      else { switched = true; }
    } catch (e) {
      if (e is CancelledException) return;
      if (src == effectiveSource()) error = 'Couldn\'t load more: ${'$e'.replaceFirst('Exception: ', '')}';
    } finally {
      if (mounted) setState(() => loading = false);
    }
    // Source changed while this page was loading: the new source's first page was skipped by the guard.
    if (switched && mounted && _all.isEmpty) { _more(); return; }
    // Auto-paginate sparse pages when Images/Videos/Galleries filter is active.
    final isMediaFilter = mediaFilter.value == MediaFilter.images ||
        mediaFilter.value == MediaFilter.videos ||
        mediaFilter.value == MediaFilter.galleries;
    if (mounted && !done && error == null && src == effectiveSource() && isMediaFilter && (posts.length - beforeCount) < 10 && _auto < 6) {
      _auto++;
      await _more(auto: true);
      return;
    }
    // Search on a subreddit: keep paging older posts for a while instead of making the user tap.
    if (mounted && !done && error == null && src == effectiveSource() && isSubSearch(src) && Rel.queryText().trim().isNotEmpty &&
        keepSearching(shown: posts.length, pages: _bg, spent: DateTime.now().difference(_bgStart))) {
      _bg++;
      await _more(auto: true);
    }
  }

  Future<void> _refresh() async {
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
    if (!mounted || src != effectiveSource()) return;
    final p = await Db.load(src);
    await Dedupe.warm(p);
    final (_, d) = await Db.cursor(src);
    if (mounted && src == effectiveSource()) {
      setState(() { _all = p; posts = _filter(p); done = d; });
    }
  }

  void _apply() {
    if (!_active) return;
    if (mounted) setState(() => posts = _filter(_all));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final deep = isDeep(effectiveSource());
    final pad = bodyPadding(context, h: 0, v: 4);
    return Scaffold(
      extendBodyBehindAppBar: true,
      extendBody: true,
      backgroundColor: Colors.transparent,
      appBar: AppBar(flexibleSpace: const GlassBar(), 
        leading: widget.leading,
        title: TitleButton(widget.title ?? 'Hobee', onTap: widget.onTitleTap),
        actions: [
          ...widget.actions,
          IconButton(
            tooltip: 'More', icon: const Icon(Icons.more_vert),
            onPressed: () => showActionsSheet(context,
                onRefresh: _refresh,
                onTop: () {
                  if (sc.hasClients) sc.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
                  if (pc.hasClients) pc.jumpToPage(0);
                },
                onRandom: () {
                  if (posts.isEmpty) return;
                  _open(Random().nextInt(posts.length));
                }),
          ),
        ],
        bottom: SourceAndFilterBar(sources: widget.sources),
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: postLayout.value == PostLayout.slides ? _slides(cs) : ListView.builder(
          controller: sc,
          padding: pad,
          itemCount: posts.length + 1 + (deep || widget.header != null ? 1 : 0),
          itemBuilder: (_, i0) {
            final top = deep || widget.header != null;
            if (top && i0 == 0) {
              return Column(children: [
                ?widget.header,
                if (deep) DeepStatusPanel(
                all: _all, bulk: false, done: done, bulkPages: 0, oldest: '', error: error,
                onRetry: () async { await Api.fetchMore(effectiveSource(), fromStart: true).catchError((e) { error = '$e'; return 0; }); await _load(); },
                onFetchAll: _more, onCancel: () {},
                onShowText: () => mediaFilter.value = MediaFilter.text,
              ),
              ]);
            }
            final i = top ? i0 - 1 : i0;
            if (i == posts.length) {
              return ListFooter(
                loading: loading,
                error: error,
                done: done,
                empty: posts.isEmpty,
                searching: isSubSearch(effectiveSource()) && Rel.queryText().trim().isNotEmpty,
                checkedTo: isSubSearch(effectiveSource()) ? oldestLabel(_all) : null,
                widerLabel: widerQuery(effectiveSource(), searchQuery.value) == null ? null : 'Search all of r/${subParts(effectiveSource()).sub} for "${searchQuery.value.trim()}"',
                onWider: () => searchWider(effectiveSource()),
                onMore: _more,
                doneChild: Text(posts.isEmpty
                    ? (_all.isEmpty ? 'Nothing here' : (_all.every((p) => p.media.isEmpty) && !textish ? 'All posts are text. Pick the Text filter' : 'Nothing matches these filters'))
                    : 'No more posts', textAlign: TextAlign.center),
              );
            }
            final p = posts[i];
            final m = p.media.isNotEmpty ? p.media.first : null;
            if (postLayout.value == PostLayout.compact) return _compact(p, i, cs);
            final dup = copies[p.id];
            final self = '${p.raw['selftext'] ?? ''}'.trim();
            return Card(
              margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              clipBehavior: Clip.antiAlias,
              color: cs.surface.withValues(alpha: 0.7),
              child: InkWell(
                onTap: m == null
                    ? null
                    : () => _open(i),
                onLongPress: () => showTileMenu(context, p, p.media.isEmpty ? null : p.media.first, dup),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 3),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Row(children: [
                        Text('r/${p.subreddit} • ${p.date.toLocal().toString().substring(0, 10)}',
                            style: TextStyle(color: cs.primary, fontSize: 12, fontWeight: FontWeight.w600)),
                        if (isSubSearch(effectiveSource())) ...[
                          Text(' • ', style: TextStyle(color: cs.primary, fontSize: 12)),
                          Flexible(child: AuthorLink(p.author, style: TextStyle(color: cs.primary, fontSize: 12))),
                        ],
                        if (isDeep(effectiveSource())) ...[const SizedBox(width: 6), StatusBadge(p)],
                        if (dup != null) ...[const SizedBox(width: 6), DupBadge(dup.length)],
                      ]),
                      const SizedBox(height: 4),
                      HighlightText(p.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
                      WhyMatched(p.id),
                      if (m == null && self.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        HighlightText(self, maxLines: 8, style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                      ],
                    ]),
                  ),
                  if (m != null && m.thumb.isNotEmpty)
                    Stack(children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 420),
                        child: isDeep(effectiveSource())
                            ? SizedBox(width: double.infinity, height: 300, child: ArchiveImage(key: ValueKey(m.thumb), post: p, item: m, deep: true))
                            : Image.network(m.thumb, width: double.infinity, fit: BoxFit.cover, cacheWidth: 1080, semanticLabel: p.title,
                                // Hold some space while loading so the list doesn't jump as images arrive.
                                loadingBuilder: (_, child, prog) => prog == null ? child : Container(height: 220, color: cs.surfaceContainerHighest, alignment: Alignment.center,
                                    child: const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))),
                                errorBuilder: (_, _, _) => Container(height: 120, color: cs.surfaceContainerHighest, alignment: Alignment.center,
                                    child: Icon(Icons.broken_image_outlined, color: cs.onSurfaceVariant, semanticLabel: 'Image failed to load'))),
                      ),
                      if (m.type != MediaType.image)
                        const Positioned.fill(child: Center(child: Icon(Icons.play_circle_fill, size: 56, color: Colors.white))),
                      if (p.media.length > 1)
                        Positioned(
                          right: 8, top: 8,
                          child: Chip(label: Text('1/${p.media.length}'), visualDensity: VisualDensity.compact),
                        ),
                    ]),
                ]),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _compact(Post p, int i, ColorScheme cs) {
    final read = readIds.contains(p.id);
    if (p.media.isEmpty) {
      return ListTile(
        leading: const Icon(Icons.notes),
        title: HighlightText(p.title, maxLines: 2, style: TextStyle(fontSize: 14, color: read ? cs.onSurfaceVariant : null)),
        onLongPress: () => showTileMenu(context, p, null, null),
        subtitle: Text('r/${p.subreddit} • ${p.date.toLocal().toString().substring(0, 10)}', style: TextStyle(color: cs.primary, fontSize: 12)),
        trailing: isDeep(effectiveSource()) ? StatusBadge(p) : null,
      );
    }
    final m = p.media.first;
    final dup = copies[p.id];
    return InkWell(
      onTap: () => _open(i),
      onLongPress: () => showTileMenu(context, p, p.media.isEmpty ? null : p.media.first, dup),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        child: Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              width: 64, height: 64,
              child: Stack(fit: StackFit.expand, children: [
                if (isDeep(effectiveSource()))
                  ArchiveImage(key: ValueKey(m.thumb), post: p, item: m, cacheWidth: 160, deep: true)
                else
                m.thumb.isEmpty
                    ? Container(color: cs.surfaceContainerHighest)
                    : Image.network(m.thumb, fit: BoxFit.cover, cacheWidth: 160, errorBuilder: (_, _, _) => Container(color: cs.surfaceContainerHighest)),
                if (m.type != MediaType.image) const Center(child: Icon(Icons.play_circle_fill, color: Colors.white, size: 24)),
                if (p.media.length > 1) const Positioned(right: 2, top: 2, child: Icon(Icons.collections, color: Colors.white, size: 14)),
                if (dup != null) Positioned(left: 2, bottom: 2, child: DupBadge(dup.length)),
              ]),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              HighlightText(p.title, maxLines: 2,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: read ? cs.onSurfaceVariant : null)),
              const SizedBox(height: 4),
              Text('r/${p.subreddit} • ${p.date.toLocal().toString().substring(0, 10)}', style: TextStyle(color: cs.primary, fontSize: 12)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _slides(ColorScheme cs) {
    final posts = this.posts.where((p) => p.media.isNotEmpty).toList();
    if (posts.isEmpty) {
      return ListView(children: [Padding(padding: const EdgeInsets.all(48), child: Center(child: loading ? const CircularProgressIndicator() : const Text('Nothing here')))]);
    }
    return PageView.builder(
      controller: pc,
      scrollDirection: Axis.vertical,
      itemCount: posts.length,
      onPageChanged: (i) {
        markRead(posts[i].id);
        if (i >= posts.length - 3) _more();
      },
      itemBuilder: (_, i) {
        final p = posts[i];
        final m = p.media.first;
        final img = m.type == MediaType.image ? m.url : m.thumb;
        return GestureDetector(
          onTap: () => _open(i),
          onLongPress: () => showTileMenu(context, p, m, copies[p.id]),
          child: Container(
            color: Colors.black,
            child: Stack(fit: StackFit.expand, children: [
              if (img.isNotEmpty) Image.network(img, fit: BoxFit.contain, errorBuilder: (_, _, _) => const SizedBox()),
              if (m.type != MediaType.image) const Center(child: Icon(Icons.play_circle_fill, color: Colors.white70, size: 72)),
              Positioned(
                left: 0, right: 0, bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 32, 16, 16),
                  decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Colors.black87])),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text('r/${p.subreddit}${p.media.length > 1 ? ' • ${p.media.length} items' : ''}', style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600, fontSize: 12)),
                    const SizedBox(height: 4),
                    HighlightText(p.title, style: const TextStyle(color: Colors.white, fontSize: 15)),
                  ]),
                ),
              ),
            ]),
          ),
        );
      },
    );
  }
}
