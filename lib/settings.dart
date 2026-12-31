import 'filters.dart';
import 'viewed.dart';
import 'crash_log.dart';
import 'player.dart';
import 'clean.dart';
import 'clean_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'glass.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'archive.dart';
import 'backend/adaptive_loop.dart';
import 'backend/arctic_shift.dart';
import 'backend/user_oauth.dart';
import 'backend/local_archive.dart';
import 'backend/media_recovery.dart';
import 'download.dart';
import 'web_session.dart';
import 'public_sources.dart';
import 'auth.dart';
import 'db.dart';
import 'main.dart';
import 'models.dart';

Future<String?> askClientId(BuildContext context) async {
  final c = TextEditingController(text: Auth.i.clientId ?? '');
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Reddit client ID'),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Create an "installed app" at reddit.com/prefs/apps with redirect URI:\nredditgallery://auth\nthen paste its client ID here.',
            style: TextStyle(fontSize: 13)),
        const SizedBox(height: 12),
        TextField(controller: c, autofocus: true, decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Client ID')),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Save')),
      ],
    ),
  );
}

Future<void> startLogin(BuildContext context) async {
  if (Auth.i.clientId == null) {
    final id = await askClientId(context);
    if (id == null || id.isEmpty) return;
    await Auth.i.setClientId(id);
  }
  await Auth.i.login();
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  @override
  void initState() {
    super.initState();
    Auth.i.addListener(_r);
  }

  void _r() => mounted ? setState(() {}) : null;
  @override
  void dispose() {
    Auth.i.removeListener(_r);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a = Auth.i;
    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: Colors.transparent,
      appBar: AppBar(flexibleSpace: const GlassBar(), title: const Text('Settings')),
      body: ListView(padding: bodyPadding(context, h: 0, v: 0), children: [
        ListTile(
          leading: const Icon(Icons.key),
          title: const Text('Reddit client ID'),
          subtitle: Text(a.clientId ?? 'Not set. Tap to paste'),
          onTap: () async {
            final id = await askClientId(context);
            if (id != null) await a.setClientId(id);
          },
        ),
        ListTile(
          leading: const Icon(Icons.person),
          title: Text(a.loggedIn ? 'Logged in as u/${a.username ?? '…'}' : 'Not logged in'),
          trailing: a.loggedIn
              ? TextButton(onPressed: () => a.logout(), child: const Text('Log out'))
              : FilledButton(onPressed: () => startLogin(context), child: const Text('Log in')),
        ),
        if (a.lastError != null) ListTile(title: Text(a.lastError!, style: const TextStyle(color: accent))),
        const Divider(),
        ValueListenableBuilder(
          valueListenable: themeMode,
          builder: (_, m, _) => ListTile(
            leading: const Icon(Icons.dark_mode),
            title: const Text('Theme'),
            trailing: SegmentedButton<ThemeMode>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: ThemeMode.system, label: Text('Auto')),
                ButtonSegment(value: ThemeMode.light, label: Text('Light')),
                ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
              ],
              selected: {m},
              onSelectionChanged: (s) async {
                themeMode.value = s.first;
                (await SharedPreferences.getInstance()).setInt('theme', s.first.index);
              },
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.network_check),
          title: const Text('Test archives'),
          subtitle: const Text('Ping PullPush and Arctic Shift and show the HTTP result'),
          onTap: () async {
            showDialog(context: context, builder: (ctx) => AlertDialog(
              title: const Text('Archive test'),
              content: FutureBuilder<List<String>>(
                future: Archive.test(),
                builder: (_, f) => f.hasData
                    ? SingleChildScrollView(child: SelectableText(f.data!.join('\n\n'), style: const TextStyle(fontSize: 12, fontFamily: 'monospace')))
                    : const SizedBox(height: 64, child: Center(child: CircularProgressIndicator())),
              ),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
            ));
          },
        ),
                ListenableBuilder(
          listenable: RedditWebSession.i,
          builder: (_, _) {
            final s = RedditWebSession.i;
            final user = s.username;
            return ListTile(
              key: const Key('reddit-web-session-tile'),
              leading: Icon(s.signedIn ? Icons.verified_user_outlined : Icons.login_outlined),
              title: Text(s.signedIn ? (user != null ? 'Signed in as u/$user' : 'Signed in to Reddit') : 'Sign in to Reddit (optional)'),
              subtitle: Text(s.signedIn
                  ? 'Used for live posts without an API key. Falls back to guest & archives if unavailable.'
                  : 'No API key needed. Signs in via Reddit\'s own page for live posts.'),
              trailing: s.signedIn
                  ? TextButton(
                      onPressed: () async {
                        await s.signOut();
                        resetAllLiveGates();
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Signed out of Reddit')));
                        }
                      },
                      child: const Text('Sign out'),
                    )
                  : FilledButton.tonal(
                      onPressed: () async {
                        final ok = await showRedditLogin(context);
                        if (ok) {
                          resetAllLiveGates();
                        }
                      },
                      child: const Text('Sign in'),
                    ),
              onLongPress: s.signedIn
                  ? null
                  : () async {
                      final ok = await showImportSessionDialog(context);
                      if (ok && context.mounted) {
                        resetAllLiveGates();
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Reddit session imported')),
                        );
                      }
                    },
            );
          },
        ),
        ListenableBuilder(
          listenable: RedditWebSession.i,
          builder: (_, _) => RedditWebSession.i.signedIn
              ? const SizedBox.shrink()
              : ListTile(
                  key: const Key('import-reddit-session-tile'),
                  dense: true,
                  leading: const Icon(Icons.key_outlined, size: 20),
                  title: const Text('Import Reddit session'),
                  subtitle: const Text('Backup option: paste a reddit_session or token_v2 cookie.'),
                  onTap: () async {
                    final ok = await showImportSessionDialog(context);
                    if (ok && context.mounted) {
                      resetAllLiveGates();
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Reddit session imported')),
                      );
                    }
                  },
                ),
        ),
        const Divider(),
        ValueListenableBuilder(
          valueListenable: DownloadConfig.treeLabel,
          builder: (_, label, _) => ListTile(
            key: const Key('download-location-tile'),
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Download location'),
            subtitle: Text(label.isEmpty ? 'Not chosen yet (asks on first download)' : label),
            trailing: const Text('Change'),
            onTap: () async {
              final picked = await DownloadConfig.pickFolder();
              if (picked != null && context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Downloads will save to ${picked.label}')));
              }
            },
          ),
        ),
        ValueListenableBuilder(
          valueListenable: DownloadConfig.askEveryTime,
          builder: (_, ask, _) => SwitchListTile(
            title: const Text('Ask download location every time'),
            subtitle: const Text('Pick a folder each time you download files.'),
            value: ask,
            onChanged: (v) => DownloadConfig.setAskEveryTime(v),
          ),
        ),
        const Divider(),
        const Padding(padding: EdgeInsets.fromLTRB(16, 12, 16, 0), child: Text('Deep profile archives (drag to reorder)', style: TextStyle(fontWeight: FontWeight.w600))),
        ValueListenableBuilder(
          valueListenable: ArchiveConfig.order,
          builder: (_, order, _) => ValueListenableBuilder(
            valueListenable: ArchiveConfig.enabled,
            builder: (_, en, _) => ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              buildDefaultDragHandles: false,
              onReorderItem: (a, b) {
                final l = [...order];
                l.insert(b, l.removeAt(a));
                ArchiveConfig.order.value = l;
                ArchiveConfig.save();
              },
              children: [
                for (var i = 0; i < order.length; i++)
                  SwitchListTile(
                    key: ValueKey(order[i]),
                    secondary: ReorderableDragStartListener(index: i, child: const Icon(Icons.drag_handle)),
                    title: Text(archiveLabels[order[i]]!),
                    subtitle: Text(order[i] == ArchiveProvider.pullpush ? 'api.pullpush.io (slower, free tier works)' : ArchiveConfig.arcticShiftHost.value),
                    value: en.contains(order[i]),
                    onChanged: (v) {
                      final s = {...en};
                      v ? s.add(order[i]) : s.remove(order[i]);
                      ArchiveConfig.enabled.value = s;
                      ArchiveConfig.save();
                    },
                  ),
              ],
            ),
          ),
        ),
        ValueListenableBuilder(
          valueListenable: ArchiveConfig.arcticShiftHost,
          builder: (_, host, _) => ListTile(
            leading: const Icon(Icons.dns_outlined),
            title: const Text('Arctic Shift host'),
            subtitle: Text(host),
            onTap: () async {
              final c = TextEditingController(text: host);
              final v = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
                title: const Text('Arctic Shift host'),
                content: TextField(controller: c, decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Hostname (blank for default)')),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                ],
              ));
              if (v != null) await ArchiveConfig.setArcticShiftHost(v);
            },
          ),
        ),
        ValueListenableBuilder(
          valueListenable: ArchiveConfig.pullpushKey,
          builder: (_, k, _) => ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('PullPush API key (optional)'),
            subtitle: Text(k.isEmpty ? 'Optional. PullPush free tier works with a longer wait.' : 'Set (sent only to api.pullpush.io)'),
            onTap: () async {
              final c = TextEditingController(text: k);
              final v = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
                title: const Text('PullPush API key'),
                content: TextField(controller: c, obscureText: true, decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Key (leave empty to remove)')),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                ],
              ));
              if (v != null) await ArchiveConfig.setPullpushKey(v);
            },
          ),
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.healing_outlined),
          title: const Text('Safe mode: reset search state'),
          subtitle: const Text('Clears saved searches, filters and dates if something keeps breaking. Posts, history and settings stay.'),
          onTap: () async {
            await resetSearchState();
            if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Search state reset')));
          },
        ),
        ValueListenableBuilder(
          valueListenable: Viewed.names,
          builder: (_, v, _) => ListTile(
            leading: const Icon(Icons.visibility_off_outlined),
            title: const Text('Clear viewed users'),
            subtitle: Text(v.isEmpty ? 'No viewed users. Profiles opened from subreddit results get hidden there.' : '${v.length} hidden from subreddit results'),
            onTap: v.isEmpty ? null : () {
              Viewed.clear();
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Viewed users cleared')));
            },
          ),
        ),
        ListTile(
          leading: const Icon(Icons.bug_report_outlined),
          title: const Text('Crash log'),
          subtitle: const Text('Errors saved on this phone. View or copy to share.'),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CrashLogScreen())),
        ),
        ValueListenableBuilder(
          valueListenable: VideoPrefs.startMuted,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Start videos muted'),
            subtitle: const Text('Off: videos play with sound. The mute button in the player remembers your pick.'),
            value: on,
            onChanged: (v) => VideoPrefs.startMuted.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: originalQuality,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Original quality'),
            subtitle: const Text('Viewer and downloads use the original upload (i.redd.it / imgur original) instead of Reddit\'s resized preview. Grid thumbnails stay small.'),
            value: on,
            onChanged: (v) => originalQuality.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: cleanJpegs,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Clean up compression'),
            subtitle: const Text('Reddit squashes pictures. This smooths out the blocky patches and bleeding reds in the viewer and in saved pictures, without touching real detail.'),
            value: on,
            onChanged: (v) => cleanJpegs.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: saveOriginalBytes,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Save the original file'),
            subtitle: const Text('Off: pictures save as a cleaned up PNG. On: you get the exact file Reddit sent, smaller but with the blocks.'),
            value: on,
            onChanged: (v) => saveOriginalBytes.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: cleanDownloads,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Clean downloads (remove metadata)'),
            subtitle: const Text('Strips EXIF, GPS, XMP, IPTC and comments from saved pictures. Files get a plain timestamp name. Nothing is added.'),
            value: on,
            onChanged: (v) => cleanDownloads.value = v,
          ),
        ),
        const Divider(),
        const ListTile(dense: true, title: Text('Content filters'), subtitle: Text('All off by default, so nothing is hidden.')),
        ValueListenableBuilder(
          valueListenable: hideAdult,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Hide 18+ posts'),
            subtitle: const Text('Hides posts, subreddits and profiles marked 18+.'),
            value: on,
            onChanged: (v) => hideAdult.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: Viewed.hide,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Hide viewed users'),
            subtitle: const Text('Subreddit results skip people whose profile you already opened.'),
            value: on,
            onChanged: (v) => Viewed.hide.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: hideDupesDeep,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Collapse duplicates in Deep Search'),
            subtitle: const Text('Shows one tile for reposts of the same picture.'),
            value: on,
            onChanged: (v) => hideDupesDeep.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: hideGone,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Hide gone pictures'),
            subtitle: const Text('Deep Search skips tiles whose picture was deleted everywhere.'),
            value: on,
            onChanged: (v) => hideGone.value = v,
          ),
        ),
        const Divider(),
        const ListTile(dense: true, title: Text('No-login sources'),
            subtitle: Text('Public archives (Arctic Shift, PullPush) are the main source. Live Reddit (JSON, RSS, Redlib) is tried '
                'alongside and skipped for 20 minutes when Reddit blocks it. Results are merged by post id.')),
        ValueListenableBuilder(
          valueListenable: LiveGate.blocked,
          builder: (_, off, _) => ListTile(
            key: const Key('live-status'),
            leading: Icon(off ? Icons.cloud_off_outlined : Icons.cloud_done_outlined),
            title: Text(off ? 'Live Reddit is blocked for now' : 'Live Reddit is tried on every load'),
            subtitle: Text(off ? 'Using archives only. Tap to try live again.' : 'Archives fill in whatever it misses.'),
            onTap: off
                ? () {
                    resetAllLiveGates();
                  }
                : null,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: RedlibConfig.rssEnabled,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Reddit RSS feed'),
            subtitle: const Text('reddit.com/user/NAME/submitted/.rss: latest posts with images'),
            value: on,
            onChanged: (v) { RedlibConfig.rssEnabled.value = v; RedlibConfig.save(); },
          ),
        ),
        ValueListenableBuilder(
          valueListenable: RedlibConfig.enabled,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Redlib instances'),
            subtitle: const Text('Public Reddit front-ends; tries the next instance if one fails'),
            value: on,
            onChanged: (v) { RedlibConfig.enabled.value = v; RedlibConfig.save(); },
          ),
        ),
        ValueListenableBuilder(
          valueListenable: RedlibConfig.preferred,
          builder: (_, cur, _) => ListTile(
            leading: const Icon(Icons.dns_outlined),
            title: const Text('Preferred Redlib instance'),
            subtitle: Text(cur),
            onTap: () async {
              final c = TextEditingController(text: cur);
              final v = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
                title: const Text('Redlib instance'),
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  for (final d in RedlibConfig.defaults)
                    ListTile(dense: true, title: Text(d), onTap: () => Navigator.pop(ctx, d)),
                  TextField(controller: c, decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Custom https://… URL')),
                ]),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                ],
              ));
              if (v != null && v.trim().startsWith('https://')) {
                RedlibConfig.preferred.value = v.trim().replaceAll(RegExp(r'/+$'), '');
                await RedlibConfig.save();
              }
            },
          ),
        ),
        const Divider(),
        const ListTile(
          dense: true,
          title: Text('Recovery & local archive'),
          subtitle: Text('Hobee saves live posts locally so deleted media can be recovered fast, with PullPush, Arctic Shift, and Wayback as backups.'),
        ),
        ValueListenableBuilder(
          valueListenable: showRecoveredPosts,
          builder: (_, on, _) => SwitchListTile(
            key: const Key('show-recovered-toggle'),
            title: const Text('Show recovered deleted posts'),
            subtitle: const Text('Try to recover deleted titles, text and media from local archive and public mirrors.'),
            value: on,
            onChanged: (v) => setShowRecoveredPosts(v),
          ),
        ),
        ValueListenableBuilder(
          valueListenable: LocalArchive.maxCacheMb,
          builder: (_, mb, _) => ListTile(
            key: const Key('local-archive-cap-tile'),
            leading: const Icon(Icons.storage_outlined),
            title: const Text('Local archive media cache limit'),
            subtitle: Text(mb >= 1024 ? '${(mb / 1024).toStringAsFixed(mb % 1024 == 0 ? 0 : 1)} GB' : '$mb MB'),
            onTap: () async {
              final picked = await showDialog<int>(
                context: context,
                builder: (ctx) => SimpleDialog(
                  title: const Text('Local archive cache limit'),
                  children: [
                    for (final opt in const [256, 512, 1024, 2048, 5120])
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(ctx, opt),
                        child: Text(opt >= 1024 ? '${opt ~/ 1024} GB${opt == 1024 ? ' (default)' : ''}' : '$opt MB'),
                      ),
                  ],
                ),
              );
              if (picked != null) await LocalArchive.setMaxCacheMb(picked);
            },
          ),
        ),
        ListTile(
          key: const Key('clear-local-archive-tile'),
          leading: const Icon(Icons.cleaning_services_outlined),
          title: const Text('Clear local archive'),
          subtitle: const Text('Delete locally archived posts, comments and cached media.'),
          onTap: () async {
            await LocalArchive.i.clearAll();
            MediaRecovery.i.clearCache();
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Local archive cleared')));
            }
          },
        ),
        ValueListenableBuilder(
          valueListenable: LocalArchive.customArchiveHost,
          builder: (_, host, _) => ListTile(
            key: const Key('custom-archive-host-tile'),
            leading: const Icon(Icons.cloud_queue_outlined),
            title: const Text('Custom archive host (optional)'),
            subtitle: Text(host.isEmpty ? 'Not set (PullPush/Arctic Shift-compatible API)' : host),
            onTap: () async {
              final c = TextEditingController(text: host);
              final v = await showDialog<String>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('Custom archive host'),
                  content: TextField(
                    controller: c,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: 'Hostname (leave blank to disable)',
                      hintText: 'archive.example.com',
                    ),
                  ),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                    FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                  ],
                ),
              );
              c.dispose();
              if (v != null) await LocalArchive.setCustomArchiveHost(v);
            },
          ),
        ),
        ValueListenableBuilder(
          valueListenable: ArcticShiftClient.host,
          builder: (_, asHost, _) => ValueListenableBuilder(
            valueListenable: ArcticShiftClient.status,
            builder: (_, asStatus, _) => ListTile(
              key: const Key('arctic-shift-host-tile'),
              leading: const Icon(Icons.archive_outlined),
              title: const Text('Arctic Shift API host'),
              subtitle: Text('$asHost (${asStatus.name}: ${ArcticShiftClient.lastStatusDetail.value})'),
              trailing: TextButton(
                onPressed: () async {
                  final ok = await ArcticShiftClient.i.checkHealth();
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(ok ? 'Arctic Shift is back online' : 'Arctic Shift still down: ${ArcticShiftClient.lastStatusDetail.value}')),
                    );
                  }
                },
                child: const Text('Check'),
              ),
              onTap: () async {
                final c = TextEditingController(text: asHost);
                final v = await showDialog<String>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Arctic Shift API host'),
                    content: TextField(
                      controller: c,
                      decoration: const InputDecoration(
                        border: OutlineInputBorder(),
                        labelText: 'Base URL (leave blank for default)',
                        hintText: ArcticShiftClient.defaultHost,
                      ),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                      FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                    ],
                  ),
                );
                c.dispose();
                if (v != null) await ArcticShiftClient.i.setHost(v);
              },
            ),
          ),
        ),
        ExpansionTile(
          key: const Key('advanced-api-expansion'),
          leading: const Icon(Icons.tune_outlined),
          title: const Text('Advanced'),
          subtitle: const Text('Optional personal Reddit API app'),
          children: [
            ValueListenableBuilder(
              valueListenable: UserAppOAuth.clientId,
              builder: (_, cid, _) => ListTile(
                key: const Key('user-reddit-app-tile'),
                leading: const Icon(Icons.key_outlined),
                title: const Text('Use my own Reddit API app (optional)'),
                subtitle: Text(
                  cid.isEmpty
                      ? 'Not set. Create a free "installed app" at reddit.com/prefs/apps with redirect URI ${UserAppOAuth.redirectUri}.'
                      : 'Configured (installed app): ${cid.length > 6 ? '${cid.substring(0, 6)}...' : cid}',
                ),
                onTap: () async {
                  final c = TextEditingController(text: cid);
                  final v = await showDialog<String>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('Use my own Reddit API app'),
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Create a free "installed app" at reddit.com/prefs/apps, set the redirect URI below, then paste your Client ID here. Hobee uses it first on oauth.reddit.com.',
                            style: TextStyle(fontSize: 12.5),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              const Expanded(
                                child: SelectableText(
                                  'Redirect URI: ${UserAppOAuth.redirectUri}',
                                  style: TextStyle(fontFamily: 'monospace', fontSize: 12),
                                ),
                              ),
                              TextButton(
                                onPressed: () {
                                  Clipboard.setData(const ClipboardData(text: UserAppOAuth.redirectUri));
                                  ScaffoldMessenger.of(ctx).showSnackBar(
                                    const SnackBar(content: Text('Redirect URI copied')),
                                  );
                                },
                                child: const Text('Copy'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          TextField(
                            controller: c,
                            decoration: const InputDecoration(
                              border: OutlineInputBorder(),
                              labelText: 'Reddit Client ID (leave blank to disable)',
                            ),
                          ),
                        ],
                      ),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                        FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                      ],
                    ),
                  );
                  c.dispose();
                  if (v != null) await UserAppOAuth.i.setClientId(v);
                },
              ),
            ),
          ],
        ),
        ListTile(
          key: const Key('backend-diagnostics-tile'),
          leading: const Icon(Icons.speed_outlined),
          title: const Text('Backend diagnostics & rankings'),
          subtitle: const Text('View learned route speed, success rates and auto-tuned parameters.'),
          onTap: () {
            showDialog<void>(
              context: context,
              builder: (ctx) => ListenableBuilder(
                listenable: AdaptiveLoop.i,
                builder: (_, _) {
                  final list = AdaptiveLoop.i.allTelemetry;
                  final tuned = AdaptiveLoop.i.tuned;
                  return AlertDialog(
                    title: const Text('Backend diagnostics'),
                    content: SizedBox(
                      width: double.maxFinite,
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Auto-tuned: page=${tuned.pageSize}, prefetch=${tuned.prefetchDistancePx.round()}px, timeout=${tuned.requestTimeout.inSeconds}s',
                              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 10),
                            if (list.isEmpty)
                              const Text('No route telemetry recorded yet. Browse a feed to populate rankings.', style: TextStyle(fontSize: 13))
                            else
                              for (final t in list)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Text(
                                    '${t.routeId}: score=${t.score().toStringAsFixed(2)} | ok=${(t.ewmaSuccess * 100).round()}% | ${t.ewmaLatencyMs.round()}ms | media/pg=${t.ewmaMediaPerPage.toStringAsFixed(1)}${t.lastError != null ? ' | err: ${t.lastError}' : ''}',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                          ],
                        ),
                      ),
                    ),
                    actions: [
                      TextButton(
                        key: const Key('copy-diagnostics-btn'),
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: AdaptiveLoop.i.formatDiagnosticsReport()));
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Diagnostics copied')));
                          }
                        },
                        child: const Text('Copy diagnostics'),
                      ),
                      TextButton(
                        onPressed: () async {
                          await AdaptiveLoop.i.reset();
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Learned stats reset')));
                          }
                        },
                        child: const Text('Reset stats'),
                      ),
                      FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
                    ],
                  );
                },
              ),
            );
          },
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.delete_outline),
          title: const Text('Clear cached posts'),
          onTap: () async {
            await Db.clearAll();
            if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cache cleared')));
          },
        ),
        const ListTile(
          leading: Icon(Icons.info_outline),
          title: Text('Hobee $appVersion'),
          subtitle: Text('No ads, no analytics, no tracking. Downloads go to your chosen folder.'),
        ),
      ]),
    );
  }
}
