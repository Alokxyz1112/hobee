import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'clean.dart';
import 'clean_image.dart';
import 'embeds.dart';
import 'models.dart';

const _ch = MethodChannel('hobee/media');

/// Thrown when the user cancels Android's folder picker.
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();
  @override
  String toString() => 'Download cancelled';
}

/// User-chosen download folder (Android Storage Access Framework, ACTION_OPEN_DOCUMENT_TREE).
/// Files are written only to this folder and never added to the gallery or MediaStore Images/Videos.
class DownloadConfig {
  static final treeUri = ValueNotifier<String>('');
  static final treeLabel = ValueNotifier<String>('');
  static final askEveryTime = ValueNotifier<bool>(false);

  @visibleForTesting
  static Future<Map<String, String>?> Function() pickFolderOverride = _platformPickFolder;
  @visibleForTesting
  static Future<bool> Function(String uri) checkFolderOverride = _platformCheckFolder;
  @visibleForTesting
  static Future<bool> Function(String uri) openFolderOverride = _platformOpenFolder;

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    treeUri.value = sp.getString('dlTreeUri') ?? '';
    treeLabel.value = sp.getString('dlTreeLabel') ?? '';
    askEveryTime.value = sp.getBool('dlAskEveryTime') ?? false;
  }

  static Future<void> setAskEveryTime(bool v) async {
    askEveryTime.value = v;
    final sp = await SharedPreferences.getInstance();
    await sp.setBool('dlAskEveryTime', v);
  }

  static Future<void> setFolder(String uri, String label) async {
    treeUri.value = uri;
    treeLabel.value = label;
    final sp = await SharedPreferences.getInstance();
    await sp.setString('dlTreeUri', uri);
    await sp.setString('dlTreeLabel', label);
  }

  static Future<void> clearFolder() async {
    treeUri.value = '';
    treeLabel.value = '';
    final sp = await SharedPreferences.getInstance();
    await sp.remove('dlTreeUri');
    await sp.remove('dlTreeLabel');
  }

  static Future<Map<String, String>?> _platformPickFolder() async {
    final res = await _ch.invokeMapMethod<String, String>('pickFolder');
    return res;
  }

  static Future<bool> _platformCheckFolder(String uri) async {
    if (uri.isEmpty) return false;
    try {
      return await _ch.invokeMethod<bool>('checkFolder', {'uri': uri}) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _platformOpenFolder(String uri) async {
    if (uri.isEmpty) return false;
    try {
      return await _ch.invokeMethod<bool>('openFolder', {'uri': uri}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Opens Android's folder picker and saves the chosen folder if the user picks one.
  static Future<({String uri, String label})?> pickFolder() async {
    final picked = await pickFolderOverride();
    if (picked == null || (picked['uri'] ?? '').isEmpty) return null;
    final uri = picked['uri']!;
    final label = (picked['label'] ?? '').isNotEmpty ? picked['label']! : 'Selected folder';
    await setFolder(uri, label);
    return (uri: uri, label: label);
  }

  /// Returns a valid writable folder URI + label, prompting the picker on first download,
  /// when "Ask every time" is enabled, or if permission was lost / folder was deleted.
  static Future<({String uri, String label})> ensureFolder({bool forceAsk = false}) async {
    if (!forceAsk && !askEveryTime.value && treeUri.value.isNotEmpty) {
      final ok = await checkFolderOverride(treeUri.value);
      if (ok) {
        return (
          uri: treeUri.value,
          label: treeLabel.value.isNotEmpty ? treeLabel.value : 'Selected folder',
        );
      }
    }
    final picked = await pickFolder();
    if (picked == null) throw const DownloadCancelledException();
    return picked;
  }

  static Future<bool> openFolder([String? uri]) => openFolderOverride(uri ?? treeUri.value);
}

class Downloader {
  static Future<File> _fetch(String url, String name) async {
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/$name');
    final r = await http
        .get(Uri.parse(url), headers: {'User-Agent': 'Mozilla/5.0 (Linux; Android 14) Hobee'})
        .timeout(const Duration(seconds: 60));
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    await f.writeAsBytes(r.bodyBytes);
    return f;
  }

  static String _ext(String url, String def) {
    final m = RegExp(r'\.(jpe?g|png|gif|webp|mp4)(\?|$)', caseSensitive: false).firstMatch(url);
    return m != null ? m.group(1)!.toLowerCase() : def;
  }

  static String _mime(String ext) => switch (ext) {
        'png' => 'image/png',
        'gif' => 'image/gif',
        'webp' => 'image/webp',
        'mp4' => 'video/mp4',
        _ => 'image/jpeg',
      };

  /// Writes a metadata-free copy next to [f] when Clean downloads is on.
  static Future<File> _clean(File f) async {
    if (!cleanDownloads.value) return f;
    final b = await f.readAsBytes();
    final c = stripMetadata(b);
    if (identical(c, b)) return f;
    final o = File('${f.path}.clean');
    await o.writeAsBytes(c);
    return o;
  }

  /// Downloads one media item at full quality (videos with audio muxed) and saves it
  /// ONLY to the user's chosen SAF folder (never into the gallery / MediaStore Images & Videos).
  /// Returns the folder label where the file was saved.
  static Future<String> save(MediaItem m, String baseName, {String? folderUri, String? folderLabel}) async {
    if (m.external) throw ExternalMediaException(m.site!);
    final folder = (folderUri != null && folderUri.isNotEmpty)
        ? (uri: folderUri, label: folderLabel ?? (DownloadConfig.treeLabel.value.isNotEmpty ? DownloadConfig.treeLabel.value : 'Selected folder'))
        : await DownloadConfig.ensureFolder();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final temps = <File>[];

    try {
      if (m.type == MediaType.video) {
        final best = m.redditVideo ? await _bestDash(m.url) : null;
        File video;
        var src = Embeds.normalizeGifv(m.url);
        if (Embeds.needsResolve(src)) {
          try {
            src = await Embeds.playable(src);
          } catch (_) {
            if (m.preview == null) rethrow;
            src = m.preview!;
          }
        }
        try {
          video = await _fetch(best ?? src, 'v_$ts.mp4');
        } catch (_) {
          if (best == null) rethrow;
          video = await _fetch(src, 'v_$ts.mp4');
        }
        temps.add(video);
        File out = video;
        if (m.redditVideo) {
          final audio = await _redditAudio(m.url, ts);
          if (audio != null) {
            temps.add(audio);
            final merged = File('${video.parent.path}/m_$ts.mp4');
            try {
              await _ch.invokeMethod('mux', {'video': video.path, 'audio': audio.path, 'out': merged.path});
              temps.add(merged);
              out = merged;
            } catch (_) {
              out = video;
            }
          }
        }
        final name = timestampName(DateTime.now(), 'mp4');
        await _ch.invokeMethod<String>('saveToTree', {
          'treeUri': folder.uri,
          'path': out.path,
          'name': name,
          'mime': 'video/mp4',
        });
        return folder.label;
      } else {
        // Original upload first (full resolution), then preview copy if original fails.
        var src = m.url.startsWith('http') ? m.url : m.full;
        File f;
        try {
          f = await _fetch(src, 'i_$ts.${_ext(src, 'jpg')}');
        } catch (_) {
          final alt = m.full != src && m.full.startsWith('http')
              ? m.full
              : (m.preview != null && m.preview != src ? m.preview! : null);
          if (alt == null) rethrow;
          src = alt;
          f = await _fetch(src, 'i_$ts.${_ext(src, 'jpg')}');
        }
        temps.add(f);
        var ext = _ext(src, 'jpg');
        if (cleanJpegs.value && !saveOriginalBytes.value) {
          final b = await f.readAsBytes();
          if (isJpeg(b)) {
            final png = await compute(cleanPng, b);
            if (png != null) {
              f = File('${f.path}.png');
              await f.writeAsBytes(png);
              temps.add(f);
              ext = 'png';
            }
          }
        }
        final name = timestampName(DateTime.now(), ext == 'jpeg' ? 'jpg' : ext);
        final cleaned = await _clean(f);
        if (!identical(cleaned, f)) temps.add(cleaned);
        await _ch.invokeMethod<String>('saveToTree', {
          'treeUri': folder.uri,
          'path': cleaned.path,
          'name': name,
          'mime': _mime(ext),
        });
        return folder.label;
      }
    } finally {
      for (final f in temps) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  /// Saves an existing local file (e.g. upscaled PNG) into the user's chosen SAF folder.
  static Future<String> saveFile(String path, String ext, String mime) async {
    final folder = await DownloadConfig.ensureFolder();
    final name = timestampName(DateTime.now(), ext);
    final cleaned = await _clean(File(path));
    try {
      await _ch.invokeMethod<String>('saveToTree', {
        'treeUri': folder.uri,
        'path': cleaned.path,
        'name': name,
        'mime': mime,
      });
      return folder.label;
    } finally {
      if (cleaned.path != path) {
        try {
          if (await cleaned.exists()) await cleaned.delete();
        } catch (_) {}
      }
    }
  }

  /// Fetches image bytes for the upscaler: the original first, then the preview copy.
  static Future<Uint8List> imageBytes(MediaItem m) async {
    Object? err;
    for (final u in {m.url, ?m.preview}) {
      if (!u.startsWith('http')) continue;
      try {
        final r = await http
            .get(Uri.parse(u), headers: {'User-Agent': 'Mozilla/5.0 (Linux; Android 14) Hobee'})
            .timeout(const Duration(seconds: 60));
        if (r.statusCode == 200 && r.bodyBytes.length > 2048) return r.bodyBytes;
        err = Exception('HTTP ${r.statusCode}');
      } catch (e) {
        err = e;
      }
    }
    throw err ?? Exception('No image to upscale');
  }

  static Future<String?> _bestDash(String fallbackUrl) async {
    final base = fallbackUrl.split('?').first.replaceAll(RegExp(r'/[^/]*$'), '');
    try {
      final r = await http.get(Uri.parse('$base/DASHPlaylist.mpd')).timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) return null;
      return bestDashVideo(r.body, base);
    } catch (_) {
      return null;
    }
  }

  /// Reddit serves audio separately. Try DASHPlaylist.mpd first (DASH & CMAF), then known audio file names.
  static Future<File?> _redditAudio(String fallbackUrl, int ts) async {
    final base = fallbackUrl.split('?').first.replaceAll(RegExp(r'/[^/]*$'), '');
    final cands = <String>[];
    try {
      final r = await http.get(Uri.parse('$base/DASHPlaylist.mpd')).timeout(const Duration(seconds: 20));
      if (r.statusCode == 200) {
        cands.addAll(dashAudioCandidates(r.body, base));
      }
    } catch (_) {}
    cands.addAll([
      '$base/CMAF_AUDIO_128.mp4',
      '$base/CMAF_AUDIO_64.mp4',
      '$base/DASH_AUDIO_128.mp4',
      '$base/DASH_AUDIO_64.mp4',
      '$base/DASH_audio.mp4',
      '$base/audio',
    ]);
    final seen = <String>{};
    for (final c in cands) {
      if (!seen.add(c)) continue;
      try {
        return await _fetch(c, 'a_$ts.mp4');
      } catch (_) {}
    }
    return null;
  }
}

/// Pure: extracts audio BaseURLs (highest bitrate first) from a v.redd.it DASHPlaylist.mpd (DASH & CMAF).
List<String> dashAudioCandidates(String mpd, String base) {
  final adapt = RegExp(r'<AdaptationSet[^>]*contentType="audio"[\s\S]*?</AdaptationSet>').firstMatch(mpd)?.group(0) ??
      RegExp(r'<AdaptationSet[^>]*mimeType="audio[\s\S]*?</AdaptationSet>').firstMatch(mpd)?.group(0);
  if (adapt == null) return const [];
  final urls = RegExp(r'<BaseURL>([^<]+)</BaseURL>').allMatches(adapt).map((e) => e.group(1)!).toList();
  return urls.reversed.map((u) => u.startsWith('http') ? u : '$base/$u').toList();
}

/// Picks the highest-bandwidth video BaseURL from a DASH manifest.
String? bestDashVideo(String mpd, String base) {
  String? best;
  var bw = -1;
  for (final set in RegExp(r'<AdaptationSet[\s\S]*?</AdaptationSet>').allMatches(mpd)) {
    final a = set.group(0)!;
    if (a.contains('audio')) continue;
    for (final rep in RegExp(r'<Representation[^>]*bandwidth="(\d+)"[\s\S]*?<BaseURL>([^<]+)</BaseURL>').allMatches(a)) {
      final b = int.parse(rep.group(1)!);
      if (b > bw) {
        bw = b;
        final u = rep.group(2)!;
        best = u.startsWith('http') ? u : '$base/$u';
      }
    }
  }
  return best;
}

/// Thrown for videos that live on another site (YouTube...): there is no file to save.
class ExternalMediaException implements Exception {
  final String site;
  const ExternalMediaException(this.site);
  @override
  String toString() => 'plays on $site, nothing to save';
}
