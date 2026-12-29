import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'embeds.dart';
import 'models.dart';

/// Player settings, saved.
class VideoPrefs {
  static final startMuted = ValueNotifier<bool>(false);
  static final muted = ValueNotifier<bool>(false);
  static final loop = ValueNotifier<bool>(true);
  static final speed = ValueNotifier<double>(1);
  static final _pos = <String, int>{};
  static SharedPreferences? _sp;

  static Future<void> load() async {
    final sp = _sp = await SharedPreferences.getInstance();
    startMuted.value = sp.getBool('startMuted') ?? false;
    muted.value = sp.getBool('videoMuted') ?? startMuted.value;
    loop.value = sp.getBool('videoLoop') ?? true;
    speed.value = sp.getDouble('videoSpeed') ?? 1;
    startMuted.addListener(() {
      sp.setBool('startMuted', startMuted.value);
      muted.value = startMuted.value;
    });
    muted.addListener(() => sp.setBool('videoMuted', muted.value));
    loop.addListener(() => sp.setBool('videoLoop', loop.value));
    speed.addListener(() => sp.setDouble('videoSpeed', speed.value));
    for (final k in sp.getKeys().where((k) => k.startsWith('vpos:'))) {
      _pos[k.substring(5)] = sp.getInt(k) ?? 0;
    }
  }

  static int resumeAt(String url) => _pos[url] ?? 0;

  /// Remember where you left off (skip near the start/end and short clips).
  static void savePos(String url, Duration at, Duration total) {
    final keep = total.inSeconds >= 20 && at.inSeconds > 3 && at < total - const Duration(seconds: 3);
    if (keep) {
      _pos[url] = at.inMilliseconds;
      _sp?.setInt('vpos:$url', at.inMilliseconds);
    } else if (_pos.remove(url) != null) {
      _sp?.remove('vpos:$url');
    }
  }
}

String fmtDur(Duration d) {
  final s = d.inSeconds;
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, ss = s % 60;
  String two(int x) => x.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(ss)}' : '$m:${two(ss)}';
}

/// Sources to try in order for sound + reliability:
/// 1) HLSPlaylist.m3u8 (audio + adaptive bitrate)
/// 2) DASHPlaylist.mpd (audio fallback for older/archive v.redd.it videos)
/// 3) Resolved direct mp4 (RedGIFs, Streamable, Imgur .gifv -> .mp4, fallback mp4)
/// 4) Reddit preview clip fallback
Future<List<(String, VideoFormat?)>> videoSources(MediaItem it) async {
  final out = <(String, VideoFormat?)>[];
  final seen = <String>{};
  void add(String? u, VideoFormat? fmt) {
    if (u == null || u.isEmpty || !seen.add(u)) return;
    out.add((u, fmt));
  }

  final hls = it.hls ?? Embeds.redditHls(it.url);
  add(hls, VideoFormat.hls);

  final dash = Embeds.redditDash(it.url) ?? (it.hls != null ? Embeds.redditDash(it.hls!) : null);
  add(dash, VideoFormat.dash);

  try {
    add(await Embeds.playable(it.url), null);
  } catch (_) {
    add(Embeds.normalizeGifv(it.url), null);
  }
  if (it.preview != null && it.preview!.isNotEmpty) add(it.preview!, null);
  return out;
}

/// Safe aspect ratio so malformed/zero video metadata never causes a black screen or layout error.
double safeAspectRatio(double raw) => (raw.isFinite && raw > 0.1 && raw < 10) ? raw : 16 / 9;

/// Ensures at most one VideoPlayerController plays audio at a time across the app.
VideoPlayerController? _activeController;

class VideoPage extends StatefulWidget {
  final MediaItem item;
  final bool active;
  const VideoPage({super.key, required this.item, required this.active});
  @override
  State<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<VideoPage> with WidgetsBindingObserver {
  VideoPlayerController? c;
  String? err;
  bool ui = true, full = false, dragging = false;
  bool _pausedByLifecycle = false;
  double dragTo = 0;
  Timer? hide;
  String? flash; // "-10s" / "+10s"
  Timer? flashT;
  int _openSeq = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    VideoPrefs.muted.addListener(_syncMute);
    if (widget.active) _init();
  }

  bool _initing = false, _wasPlaying = false;
  DateTime _lastSave = DateTime(2000);

  void _syncMute() {
    final v = c;
    if (v != null && v.value.isInitialized) {
      v.setVolume(VideoPrefs.muted.value ? 0 : 1);
      if (mounted) setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final v = c;
    if (v == null || !v.value.isInitialized) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive || state == AppLifecycleState.hidden) {
      if (v.value.isPlaying) {
        _pausedByLifecycle = true;
        v.pause();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_pausedByLifecycle && widget.active && mounted) {
        _pausedByLifecycle = false;
        _play();
      }
    }
  }

  Future<void> _init() async {
    if (_initing || c != null) return;
    _initing = true;
    err = null;
    try {
      await _open();
    } finally {
      _initing = false;
    }
  }

  void _release() {
    _openSeq++;
    final v = c;
    if (v == null) return;
    if (identical(_activeController, v)) _activeController = null;
    if (v.value.isInitialized) VideoPrefs.savePos(widget.item.url, v.value.position, v.value.duration);
    v.removeListener(_tick);
    v.pause();
    v.dispose();
    c = null;
    if (_wasPlaying) WakelockPlus.disable();
    _wasPlaying = false;
    _pausedByLifecycle = false;
  }

  Future<void> _open() async {
    final seq = ++_openSeq;
    final srcs = await videoSources(widget.item);
    Object? last;
    for (final (u, fmt) in srcs) {
      if (!mounted || !widget.active || seq != _openSeq) return;
      final ctrl = VideoPlayerController.networkUrl(
        Uri.parse(u),
        formatHint: fmt,
        httpHeaders: const {'User-Agent': Embeds.ua},
        videoPlayerOptions: VideoPlayerOptions(mixWithOthers: false),
      );
      try {
        await ctrl.initialize().timeout(const Duration(seconds: 18));
        await ctrl.setLooping(VideoPrefs.loop.value);
        await ctrl.setVolume(VideoPrefs.muted.value ? 0 : 1);
        await ctrl.setPlaybackSpeed(VideoPrefs.speed.value);
        final at = VideoPrefs.resumeAt(widget.item.url);
        if (at > 0 && at < ctrl.value.duration.inMilliseconds) {
          await ctrl.seekTo(Duration(milliseconds: at));
        }
        if (!mounted || !widget.active || seq != _openSeq) {
          await ctrl.dispose();
          return;
        }
        ctrl.addListener(_tick);
        setState(() {
          c = ctrl;
          err = null;
        });
        if (widget.active) _play();
        return;
      } catch (e) {
        last = e;
        await ctrl.dispose();
      }
    }
    if (mounted && seq == _openSeq) {
      setState(() => err = last == null ? 'No playable source' : '$last');
    }
  }

  void _tick() {
    final v = c?.value;
    if (v == null) return;
    if (v.isPlaying != _wasPlaying) {
      _wasPlaying = v.isPlaying;
      v.isPlaying ? WakelockPlus.enable() : WakelockPlus.disable();
    }
    final now = DateTime.now();
    if (v.isInitialized && now.difference(_lastSave).inSeconds >= 5) {
      _lastSave = now;
      VideoPrefs.savePos(widget.item.url, v.position, v.duration);
    }
    if (mounted && !dragging) setState(() {});
  }

  void _play() {
    final v = c;
    if (v == null) return;
    if (_activeController != null && !identical(_activeController, v)) {
      try {
        _activeController!.pause();
      } catch (_) {}
    }
    _activeController = v;
    v.setVolume(VideoPrefs.muted.value ? 0 : 1);
    v.play();
    _autoHide();
  }

  void _autoHide() {
    hide?.cancel();
    hide = Timer(const Duration(seconds: 3), () {
      if (mounted && (c?.value.isPlaying ?? false) && !dragging) setState(() => ui = false);
    });
  }

  void _toggleUi() {
    setState(() => ui = !ui);
    if (ui) _autoHide();
  }

  void _skip(int s) {
    final v = c;
    if (v == null) return;
    var to = v.value.position + Duration(seconds: s);
    if (to < Duration.zero) to = Duration.zero;
    if (to > v.value.duration) to = v.value.duration;
    v.seekTo(to);
    flashT?.cancel();
    setState(() => flash = s > 0 ? '+${s}s' : '${s}s');
    flashT = Timer(const Duration(milliseconds: 600), () => mounted ? setState(() => flash = null) : null);
  }

  Future<void> _fullscreen() async {
    full = !full;
    if (full) {
      final ar = safeAspectRatio(c?.value.aspectRatio ?? 1.7);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await SystemChrome.setPreferredOrientations(
        ar >= 1 ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : [DeviceOrientation.portraitUp],
      );
    } else {
      await _exitFull();
    }
    if (mounted) setState(() {});
  }

  Future<void> _exitFull() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await SystemChrome.setPreferredOrientations([]);
  }

  @override
  void didUpdateWidget(VideoPage old) {
    super.didUpdateWidget(old);
    if (widget.item.url != old.item.url) {
      _release();
      if (widget.active) _init();
      return;
    }
    if (widget.active == old.active) return;
    if (widget.active) {
      if (c == null) {
        _init();
      } else {
        _play();
      }
    } else {
      if (full) {
        full = false;
        _exitFull();
      }
      _release();
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    VideoPrefs.muted.removeListener(_syncMute);
    hide?.cancel();
    flashT?.cancel();
    _release();
    WakelockPlus.disable();
    if (full) _exitFull();
    super.dispose();
  }

  Widget _btn(IconData i, VoidCallback f, {String? tip, bool on = true}) => IconButton(
        tooltip: tip,
        icon: Icon(i, color: on ? Colors.white : Colors.white38, size: 22),
        onPressed: () {
          f();
          _autoHide();
        },
      );

  @override
  Widget build(BuildContext context) {
    if (err != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.error_outline, color: Colors.white54, size: 40),
            const SizedBox(height: 10),
            Text("Can't play this video\n$err", style: const TextStyle(color: Colors.white70), textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton.tonal(onPressed: () { setState(() => err = null); _init(); }, child: const Text('Retry')),
          ]),
        ),
      );
    }
    final v = c;
    if (v == null || !v.value.isInitialized) return const Center(child: CircularProgressIndicator());
    final val = v.value;
    final total = val.duration;
    final pos = dragging ? Duration(milliseconds: dragTo.round()) : val.position;
    final w = MediaQuery.sizeOf(context).width;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleUi,
      onDoubleTapDown: (d) => _skip(d.localPosition.dx < w / 2 ? -10 : 10),
      onDoubleTap: () {},
      child: Container(
        color: Colors.black,
        child: Stack(alignment: Alignment.center, children: [
          Center(child: AspectRatio(aspectRatio: safeAspectRatio(val.aspectRatio), child: VideoPlayer(v))),
          if (val.isBuffering) const CircularProgressIndicator(color: Colors.white70),
          if (flash != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
              child: Text(flash!, style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600)),
            ),
          IgnorePointer(
            ignoring: !ui,
            child: AnimatedOpacity(
              opacity: ui ? 1 : 0,
              duration: const Duration(milliseconds: 200),
              child: Stack(alignment: Alignment.center, children: [
                Material(
                  color: Colors.black45,
                  shape: const CircleBorder(),
                  child: IconButton(
                    iconSize: 56,
                    tooltip: val.isPlaying ? 'Pause' : 'Play',
                    icon: Icon(val.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded, color: Colors.white),
                    onPressed: () {
                      if (val.isPlaying) {
                        v.pause();
                        hide?.cancel();
                      } else {
                        if (val.position >= total && total > Duration.zero) v.seekTo(Duration.zero);
                        _play();
                      }
                    },
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: full ? 8 : 56,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(begin: Alignment.bottomCenter, end: Alignment.topCenter, colors: [Colors.black87, Colors.transparent]),
                    ),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Row(children: [
                        Text(fmtDur(pos), style: const TextStyle(color: Colors.white, fontSize: 12)),
                        Expanded(
                          child: SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3,
                              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                              activeTrackColor: const Color(0xFFE53935),
                              thumbColor: const Color(0xFFE53935),
                              inactiveTrackColor: Colors.white24,
                            ),
                            child: Slider(
                              value: pos.inMilliseconds.clamp(0, total.inMilliseconds).toDouble(),
                              max: total.inMilliseconds <= 0 ? 1 : total.inMilliseconds.toDouble(),
                              onChangeStart: (x) => setState(() {
                                dragging = true;
                                dragTo = x;
                                hide?.cancel();
                              }),
                              onChanged: (x) => setState(() => dragTo = x),
                              onChangeEnd: (x) async {
                                await v.seekTo(Duration(milliseconds: x.round()));
                                if (!mounted) return;
                                setState(() => dragging = false);
                                _autoHide();
                              },
                            ),
                          ),
                        ),
                        Text(fmtDur(total), style: const TextStyle(color: Colors.white, fontSize: 12)),
                      ]),
                      Row(children: [
                        _btn(VideoPrefs.muted.value ? Icons.volume_off : Icons.volume_up, () {
                          VideoPrefs.muted.value = !VideoPrefs.muted.value;
                          v.setVolume(VideoPrefs.muted.value ? 0 : 1);
                          setState(() {});
                        }, tip: 'Sound'),
                        _btn(Icons.repeat, () {
                          VideoPrefs.loop.value = !VideoPrefs.loop.value;
                          v.setLooping(VideoPrefs.loop.value);
                          setState(() {});
                        }, tip: 'Loop', on: VideoPrefs.loop.value),
                        PopupMenuButton<double>(
                          tooltip: 'Speed',
                          initialValue: VideoPrefs.speed.value,
                          onSelected: (s) {
                            VideoPrefs.speed.value = s;
                            v.setPlaybackSpeed(s);
                            _autoHide();
                          },
                          itemBuilder: (_) => [
                            for (final s in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]) PopupMenuItem(value: s, child: Text('${s}x')),
                          ],
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            child: Text('${VideoPrefs.speed.value}x', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                          ),
                        ),
                        const Spacer(),
                        _btn(Icons.replay_10, () => _skip(-10), tip: 'Back 10s'),
                        _btn(Icons.forward_10, () => _skip(10), tip: 'Ahead 10s'),
                        _btn(full ? Icons.fullscreen_exit : Icons.fullscreen, _fullscreen, tip: 'Full screen'),
                      ]),
                    ]),
                  ),
                ),
              ]),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Opens an outside video page in its own app (YouTube app) or the browser. Seam for tests.
Future<bool> Function(Uri url) openExternal = (u) => launchUrl(u, mode: LaunchMode.externalApplication);

/// Viewer page for a video that only plays on its own site: its poster, a play button and one clear action.
class ExternalVideoPage extends StatelessWidget {
  final MediaItem item;
  const ExternalVideoPage({super.key, required this.item});

  Future<void> _open(BuildContext context) async {
    final m = ScaffoldMessenger.maybeOf(context);
    var ok = false;
    try {
      ok = await openExternal(Uri.parse(item.url));
    } catch (_) {}
    if (!ok) m?.showSnackBar(SnackBar(content: Text('Could not open ${item.site}. Is a browser installed?')));
  }

  @override
  Widget build(BuildContext context) {
    final poster = item.thumb.startsWith('http') ? item.thumb : null;
    return Stack(fit: StackFit.expand, children: [
      if (poster != null)
        Center(
          child: Image.network(poster, fit: BoxFit.contain, headers: const {'User-Agent': Embeds.ua},
              errorBuilder: (_, _, _) => const SizedBox.shrink()),
        ),
      const DecoratedBox(decoration: BoxDecoration(color: Color(0x80000000))),
      Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Semantics(
            button: true,
            label: 'Play on ${item.site}',
            child: InkResponse(
              key: const Key('external-play'),
              onTap: () => _open(context),
              radius: 48,
              child: const Icon(Icons.play_circle_fill, color: Colors.white, size: 76),
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.tonalIcon(
            key: const Key('external-open'),
            onPressed: () => _open(context),
            icon: const Icon(Icons.open_in_new, size: 18),
            label: Text('Watch on ${item.site}'),
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text('${item.site} videos play in their own app or your browser.',
                textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 12.5)),
          ),
        ]),
      ),
    ]);
  }
}
