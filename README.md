<p align="center">
  <img src="assets/icon/logo.png" width="96" alt="Hobee logo">
</p>

<h1 align="center">Hobee</h1>

<p align="center">
  A Reddit media gallery for Android that I built for myself. No ads, no analytics, no tracking.
</p>

<p align="center">
  <a href="https://github.com/Alokxyz1112/hobee/releases/latest"><img alt="version" src="https://img.shields.io/github/v/release/Alokxyz1112/hobee?sort=semver&label=version&color=red"></a>
  <img alt="platform" src="https://img.shields.io/badge/platform-Android-3DDC84">
  <img alt="flutter" src="https://img.shields.io/badge/Flutter-3.47.8-02569B">
  <img alt="license" src="https://img.shields.io/badge/license-MIT-blue">
</p>

Hobee shows a Reddit user's or subreddit's posts as a clean photo/video grid. Its main trick is **Deep Search**: it pulls a profile's history from the live Reddit sources *and* public archives, merges everything by post id, removes duplicates and tells you which posts are still live and which ones are gone.

I'm a student and this is a hobby project. It works well for me, but read [Known issues](#known-issues) before you expect too much.

<p align="center">
  <a href="https://github.com/Alokxyz1112/hobee/releases/latest"><strong>Download latest APK</strong></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/Alokxyz1112/hobee/releases/latest">Releases</a>
</p>

<p align="center">
  <img src="docs/demo.gif" width="280" alt="Hobee demo: Deep Search, viewer, and layouts">
</p>

## Table of contents

- [Features](#features)
- [Screenshots](#screenshots)
- [Install](#install)
- [Build from source](#build-from-source)
- [Get your own Reddit API key](#get-your-own-reddit-api-key)
- [Usage](#usage)
  - [Home](#home)
  - [Deep Search](#deep-search)
  - [Search](#search)
  - [Settings](#settings)
- [Supported sources](#supported-sources)
- [How it works](#how-it-works)
- [Known issues](#known-issues)
- [FAQ](#faq)
- [Roadmap](#roadmap)
- [The journey](#the-journey)
- [Changelog](#changelog)
- [Contributing](#contributing)
- [Credits](#credits)
- [License](#license)
- [Disclaimer](#disclaimer)

## Features

- **Deep Search** for a username: public archives first (Arctic Shift, PullPush), plus live Reddit (JSON, RSS, Redlib) when Reddit allows it, merged by post id
- Every tile is labelled **Live**, **Archive** or **Removed**, so you know what still exists on Reddit
- **Hide duplicates**: exact URL matching plus perceptual hashing (dHash), so reposts of the same picture show up once
- **Original quality** mode: the viewer and downloads use the original upload (i.redd.it / imgur original) instead of Reddit's resized preview
- Filters for All / Images / Videos / Galleries / Text, plus a "show posts between" date filter
- Month headers and a year/month **jump** sheet for long histories
- Four layouts: Card, Slides, Compact, Gallery
- Full-screen viewer with swipe, galleries, videos and downloads (to `Pictures` and `Movies`)
- **Clean downloads** (Settings, on by default): saved pictures have their EXIF, GPS, XMP, IPTC and comments removed and nothing is added, so a file does not say where it came from. Names are a plain timestamp like `20261025_233900.jpg`. Videos are saved as they are
- Local SQLite cache, so posts you've already loaded open instantly and you can search them offline
- **Full history**: Deep Search pages back through the whole archive and keeps going after errors, with automatic loading of the next page
- **Tappable usernames** everywhere, a profile header, and a **Users** view for subreddit results
- **Keyword relevance search** in Subreddit Search
- Dead images are hidden everywhere, with a quiet retry
- Fast duplicate removal and parallel fetching
- Crash-proof startup with a safe mode
- Simple account suggestions and search, with no filter panels
- Light / Dark / Auto theme
- **Search** users and subreddits without logging in (from the archives)
- YouTube, Vimeo, Twitch, TikTok and Dailymotion posts show as video tiles that open in their own app
- Works without logging in. Logging in with Reddit (bring your own client ID) only adds your Home feed

## Screenshots

| Deep Search | Viewer | Layouts |
|---|---|---|
| <img src="docs/screenshots/03-deep.png" width="250"> | <img src="docs/screenshots/06-viewer.png" width="250"> | <img src="docs/screenshots/10-layout.png" width="250"> |

| Menu | Jump to month | Search |
|---|---|---|
| <img src="docs/screenshots/04-menu.png" width="250"> | <img src="docs/screenshots/05-date.png" width="250"> | <img src="docs/screenshots/07-search.png" width="250"> |

| Home (logged out) | Deep Search (start) | Settings |
|---|---|---|
| <img src="docs/screenshots/01-home.png" width="250"> | <img src="docs/screenshots/02-deep-empty.png" width="250"> | <img src="docs/screenshots/08-settings.png" width="250"> |

The photos are nature posts from a public profile. You can see real source errors in the status lines (Reddit JSON 403, RSS 429 and so on). That's normal, and it's why Hobee falls back across several sources.

## Install

1. Download `Hobee-1.7.0.apk` from the [Releases](../../releases) page. It works on every phone.
2. Open it on your phone and allow "install unknown apps" for your browser or file manager.
3. That's it. Deep Search works straight away without logging in.

## Build from source

You need:

- Flutter **3.47.8**
- JDK **17**
- Android SDK (whatever Flutter's `flutter doctor` asks for)

```bash
git clone https://github.com/Alokxyz1112/hobee.git
cd hobee
flutter pub get
flutter analyze
flutter test
flutter build apk --release
```

The APK ends up in `build/app/outputs/flutter-apk/app-release.apk`.

**Signing:** `android/app/build.gradle.kts` signs the release with `android/key.properties` if that file exists, and falls back to the debug key otherwise. So a plain clone builds fine. To sign with your own key, create `android/key.properties`:

```properties
storePassword=...
keyPassword=...
keyAlias=...
storeFile=/absolute/path/to/your.jks
```

`key.properties`, `*.jks` and `local.properties` are git-ignored. Please don't commit them.

## Get your own Reddit API key

You only need this if you want to **log in** (for the Home feed and the Search tab). Deep Search works without it.

Reddit doesn't let one app's key be shared by everyone, so each person makes their own. It's free:

1. Read the [Data API Wiki](https://support.reddithelp.com/hc/en-us/articles/16160319875092-Reddit-Data-API-Wiki) and the [Data API Terms](https://redditinc.com/policies/data-api-terms).
2. Go to [reddit.com/prefs/apps](https://www.reddit.com/prefs/apps) (you have to be logged in) and click **create another app**.
3. Choose **installed app**. Not "web app" and not "script", because Hobee has no client secret.
4. Set the redirect URI to exactly:
   ```
   redditgallery://auth
   ```
5. Save it and copy the **client ID**, the short string under the app name.
6. In Hobee, open **Settings → Reddit client ID**, paste it, then tap **Log in**.

Reddit may ask you to submit an access request before new apps work. Mine is still pending as I write this, which is the whole reason the no-login path exists.

You don't need a key for:
- **Arctic Shift**: free and open, no key
- **Redlib**: public front-ends, no key
- **PullPush**: the key is optional. They moved free API traffic behind a paid key, so it's off by default.

## Usage

The app has four tabs in the bottom pill. They're icons only; long-press one to see its name.

### Home

When you're logged in, this is your Reddit feed. The ⋮ menu has:

- **Refresh**
- **Change Post Layout**: Card, Slides, Compact or Gallery
- **Change Sort Type**
- **Filter Posts**, **Filter by date**
- **Hide Read Posts / Show Read Posts**
- **Go To Top**, **Go to Subreddit**, **Go to User**, **Random**

When you're logged out, it shows a "Log in with Reddit" button.

### Deep Search

1. Type a username (with or without `u/`).
2. Hobee asks the live sources and the archives at the same time and keeps adding results as they arrive.
3. The status lines at the top show what each source did (ok, 403, rate-limited and so on). **Retry** asks them again.
4. Use the chips (All / Images / Videos / Galleries / Text) to filter. **Hide duplicates** removes reposts.
5. Tap the calendar icon to jump to a year/month. **Load more** adds older months.
6. Your recent deep searches are saved, so you can open them again quickly.

The tiles say **Live** (still on Reddit), **Archive** (only found in an archive) or **Removed** (the media is gone; Hobee tries the Wayback Machine for it).

### Search

Search for **Users** or **Subreddits**. This uses Reddit's API, so for now it needs you to be logged in. There's also **Search cached posts**, which looks through what you've already loaded (title or subreddit), offline.

### Settings

| Setting | What it does |
|---|---|
| **Reddit client ID** | Your own installed-app client ID (see above). Needed for login. |
| **Log in / Log out** | Reddit OAuth login with your client ID. |
| **Theme** | Auto (follow the system), Light or Dark. |
| **Test archives** | Pings PullPush and Arctic Shift and shows the HTTP result. Useful when Deep Search finds nothing. |
| **Deep profile archives** | Turn PullPush and Arctic Shift on or off, and drag them to reorder. PullPush is off by default. |
| **PullPush API key (optional)** | Paste a paid PullPush key if you have one. |
| **Original quality** | The viewer and downloads use the original file instead of Reddit's resized preview. Grid thumbnails stay small either way. |
| **Reddit RSS feed** | Uses `reddit.com/user/NAME/submitted/.rss` for the latest posts when logged out. |
| **Redlib instances** | Uses public Redlib front-ends, and tries the next one if one fails. |
| **Preferred Redlib instance** | Which instance to try first (default `redlib.ducks.party`). |
| **Clear cached posts** | Wipes the local SQLite cache. |

The order used when logged out is: Reddit JSON → Reddit RSS → Redlib → archives, merged by post id.

## Supported sources

| Source | Needs key? | Used for | Notes |
|---|---|---|---|
| Reddit OAuth API | Your client ID | Home, Search, live posts | Only when logged in |
| Reddit JSON (`.json`) | No | Live posts | Often returns 403 now |
| Reddit RSS | No | Latest posts | Only recent posts; thin records |
| Redlib | No | Live posts | Public instances come and go |
| Arctic Shift | No | Full history | Main archive |
| PullPush | Optional (paid) | Full history | Off by default |
| Wayback Machine | No | Removed media | Last-resort fallback |

Media hosts: i.redd.it, preview.redd.it, Reddit galleries, v.redd.it videos and imgur. For embeds like redgifs, gfycat and imgur albums, Hobee shows the oEmbed thumbnail.

## How it works

### lib/ file by file

| File | What's in it |
|---|---|
| `main.dart` | App start, theme, the four tabs (`IndexedStack`) and the logged-out prompt |
| `nav_bar.dart` | The floating icon-only nav pill (tooltips and semantics labels) |
| `nav.dart` | Shared tab/navigation state |
| `glass.dart` | The frosted background and blur helpers |
| `api.dart` | Reddit API client, request pacing, 429 handling |
| `auth.dart` | Installed-app OAuth login and token storage |
| `public_sources.dart` | Reddit JSON, RSS and Redlib (instance list) for the no-login path |
| `archive.dart` | Arctic Shift and PullPush clients, Deep Search merge, cursors, media checks |
| `archive_ui.dart` | Live/Archive/Removed labels and source status UI |
| `models.dart` | Post model, media extraction, original-quality URL mapping |
| `dedupe.dart` | Exact-key and dHash duplicate detection |
| `db.dart` | SQLite cache (posts, hashes, recent searches) |
| `feed.dart` | Paging for the Home feed and listings |
| `posts_view.dart` | The post list/grid with its menus, layouts and month headers |
| `gallery.dart` | Grid tiles |
| `filters.dart` | Type and date filters |
| `deep_search.dart` | The Deep Search screen |
| `source_bar.dart` | The per-source status lines |
| `search.dart` | Users/Subreddits search and cached search |
| `viewer.dart` | Full-screen viewer, image fallback chain, video page |
| `download.dart` | Saving to Pictures and Movies |
| `clean.dart` | Clean downloads: metadata stripping and timestamp file names |
| `settings.dart` | The Settings screen |

### Data flow

```mermaid
flowchart LR
  U[Username] --> L{Logged in?}
  L -- yes --> O[Reddit OAuth]
  L -- no --> J[Reddit JSON] --> R[RSS] --> D[Redlib]
  U --> A[Arctic Shift]
  U --> P[PullPush, optional]
  O & J & R & D --> M[Merge by post id]
  A & P --> M
  M --> X[Dedupe: exact + dHash]
  X --> C[(SQLite cache)]
  X --> G[Grid with Live / Archive / Removed]
  G --> V[Viewer: original → full → preview → thumb]
  V -. 404/410 .-> W[Wayback Machine]
```

### Deep Search merge

Every source returns posts, and they're merged by **Reddit post id**. RSS and Redlib give "thin" records (title, link, maybe one image), while the archives give the full JSON (gallery items, media metadata, timestamps). When the same id shows up in both, the thin row gets replaced by the full archive record.

A profile query also searches the subreddit `u_NAME`. That's where profile posts live, and author search alone misses some of them.

### Duplicate detection

1. **Exact keys**: same normalised media URL means duplicate.
2. **dHash**: each image is shrunk to 9×8 grayscale and adjacent pixels are compared, which gives a 64-bit hash. Two images whose hashes differ in **≤ 6 bits** (Hamming distance) count as the same picture. For galleries, up to 4 images are hashed.
3. The hashes are cached in SQLite, so nothing gets hashed twice.

### Original quality

Most of this I learned from reading gallery-dl and bdfr:

- `preview.redd.it/ID.jpg?...` → `i.redd.it/ID.jpg` (the original, without the resize params)
- imgur: strip the size suffix (`s b t m l h r g`) from 6/8-character ids, e.g. `abc1234h.jpg` → `abc1234.jpg`
- galleries: build the i.redd.it URL from each item's id and its mime type (`image/png` → `.png` and so on)
- `&amp;` in URLs gets unescaped (otherwise Reddit returns 403)

### When is media "gone"?

Hobee checks the media URL:

- **404 / 410**, or a redirect to Reddit's "removed" image → **gone**, so it tries the Wayback Machine (`id_` raw URLs)
- **2xx** → alive. This is a normal GET (the body is dropped as soon as the status comes back), not a 1-byte Range request. preview.redd.it happily answers a Range request with 206 even when the picture was deleted, and only a normal GET tells you the truth (404 plus a grey placeholder).
- **403 / 429 / 5xx** → *unsure*, so it isn't marked gone (rate limits aren't deletions). It waits a bit and asks once more first.

At most 6 of these checks run at the same time, so scrolling fast through a big profile doesn't hammer Reddit or the Wayback Machine. If nothing works, the tile says **Image gone** instead of spinning forever. Tap it to check again, or turn on **Hide gone images** in the filter sheet (Deep Search only) to drop those tiles. Preview links are signed (the `s=` part), so Hobee never edits their size params; it only unescapes `&amp;`.

### The viewer fallback chain

The full-screen viewer tries, in order: original, full, url, preview, then thumbnail. It moves to the next one only when the *current* URL fails. Images are decoded at screen size (capped between 1024 and 4096 px) so huge originals don't blow up memory. If everything fails, you get a retry button; retry clears the image cache and requests again. Long-press shows every URL it tried and its HTTP status.

### Pagination cursors

Arctic Shift is asked for 100 posts at a time with a `before` cursor. With several archives, the next cursor is the *newest* of each provider's oldest post, counting only providers that returned a full page. Taking the overall oldest would skip posts that another provider hadn't reached yet. Yes, I learned that the hard way (see the journey).

### Rate limits

Requests are paced at about **1 request per second per host**. On a 429, Hobee waits for Reddit's `x-ratelimit-reset` and retries. A source that fails doesn't get switched off for the whole session anymore; it gets tried again on the next search.

### Login flow

Installed-app OAuth: Hobee opens Reddit's authorize page with your client ID, Reddit redirects back to `redditgallery://auth`, and Hobee exchanges the code for a token. Scopes: `identity read history save mysubreddits`. There's no client secret because installed apps don't have one.

### Privacy

No ads, no analytics, no tracking, no server of mine. Everything goes straight from your phone to Reddit/the sources above. The cache and settings stay on your phone.

## Known issues

- **Reddit blocks live reads from apps.** Reddit JSON returns 403, RSS 404 or 429, and most Redlib mirrors show bot checks. Hobee says so once, shows archive results, and asks live Reddit again after 20 minutes (or when you tap Try live again). The newest posts can be a few hours behind.
- **Login needs your own client ID**, and Reddit may still want an access request before it works.
- **Arctic Shift author search misses posts whose author was later set to `[deleted]`.** The `u_NAME` search catches some of them, but not all.
- **Redlib instances go down.** Hobee tries a few, gives each 8 seconds and skips the dead ones for a while. You can pick another in Settings.
- **Some archived pictures are just gone.** Hobee now also searches the Wayback Machine's index for other copies of the same file. If the poster deleted the image, Reddit deletes the original, every preview size and the thumbnail. Arctic Shift and PullPush only keep the post text and links, not the files, so unless the Wayback Machine happened to save it there's nothing left to show. In my test run that was about 1 in 5 archive images. Those now show "Image gone" instead of a reload icon.
- **Tiles stopped loading after a long scroll (1.3.7).** Fixed in 1.3.8. If a tile still stays blank, scroll away and back; it checks again on its own now. Tapping a grey tile also rechecks it.
- **Viewer black screen (1.3.5)**: some phones showed a black screen with only a retry icon. 1.3.6 reworks the fallback chain, decodes at screen size, sends a proper User-Agent and makes retry actually re-download. If it still happens to you, long-press the screen and open an issue with the URL/status it shows.

## FAQ

**Do I need a Reddit account?** No. Deep Search and Search work logged out. You need an account plus your own client ID only for your Home feed.

**Why doesn't Hobee ship its own Reddit key?** Reddit's API terms, and my access request is still pending. Bring-your-own keeps everyone inside their own rate limit.

**Why is a post marked Archive and not Live?** No live source returned it this time. Either it was deleted, or Reddit JSON/RSS/Redlib were blocked when you searched.

**Why did a post disappear after I turned on Hide duplicates?** It looked the same as another post (dHash distance ≤ 6). Turn it off to see everything.

**Where are my downloads?** `Pictures` and `Movies`, named by the time you saved them.

**iOS?** No. I only have an Android phone.

## Roadmap

- Proper Reddit OAuth by default once my API access is approved
- More testing on different phones

## The journey

Some of what went wrong while building this. All of these actually happened.

- **API access pending.** I requested Reddit Data API access and it's still pending, so I had to make the whole app work without logging in first.
- **Reddit JSON started returning 403.** The old `.json` trick stopped working for me, so I moved to RSS, then Redlib, then Arctic Shift as a proper archive.
- **PullPush got rate-limited, then went paid.** It used to be my main archive. Now it's optional, with a key field.
- **"No archive reachable".** Deep Search kept saying this. Turned out one failure disabled a source for the whole session. Now every search tries again.
- **Profile posts missing.** Arctic Shift's author search misses posts that later got set to `[deleted]`. Adding a search of the `u_NAME` subreddit brought a lot of them back.
- **Images flashing, then "media gone".** I had a size check that treated a 1-byte response as the real file, so live images got marked as removed. Fixed with proper status rules (404/410 = gone, 403/429/5xx = unsure).
- **Load more skipped 62 posts.** The cursor took the oldest post across all archives, which jumped past posts another archive hadn't returned yet. Now it uses the newest of each provider's oldest.
- **APK over 25 MB.** Older builds were split per ABI. Since the image enhancer was removed, one universal APK is small enough again.
- **The bottom nav pill.** I fought with this layout for way too long: labels overflowing, a pill that wasn't centred, the highlight being the wrong size. In 1.3.6 it's icons only, with tooltips.
- **Grey tiles with a reload icon (1.3.6).** Deep Search was full of them. I spent an evening curling every URL the app built and found the dumb part: my "is it alive" check asked for 1 byte with a Range header, and preview.redd.it says 206 to that even for deleted images. A normal GET says 404. So dead previews got cached as working, every image load failed, and the tile sat there with a reload icon that just tried the same dead links again. 1.3.7 checks properly, retries with a short backoff, shows "Image gone" when it really is gone, and the reload button now clears the cache and checks again. On 199 archive tiles from 4 real profiles: before, 34 were stuck on the reload icon; after, 1 was (159 load, 39 are truly gone).
- **Same picture three times.** Deep Search merges Live, Arctic Shift and PullPush, and people repost. Dupes now also match on post id and on imgur ids with the size letter stripped, and the copy that stays is the best one (Live, then Archive, then Removed, then the biggest). The month counts only count what's shown.
- **Everything loads, then nothing does (1.3.7).** Scroll Deep Search for a while and the tiles further down just stayed blank, images and videos both. Tapping each one got some to load and some not. My fault from 1.3.7: every tile ran a full "is this alive" check before even trying its image, and only 6 checks ran at a time, first come first served. One check can try five URLs plus the Wayback Machine, so a long scroll queued hundreds of checks for tiles that were already off screen, and the ones you were actually looking at waited at the back of the line. A stalled connection could also hold a slot for ages. In 1.3.8 a tile just loads its image straight away and only asks for a check if that fails, the queue serves what's on screen first and drops tiles you scrolled past, a check gives up after 25 seconds without calling the image gone, scrolling back to a tile tries again, and the image cache is bigger so thumbnails near the screen don't get thrown out. I wrote a test that scrolls through 400 tiles with a fake slow network to make sure the bottom ones still load.
- **Picking an upscaler.** I wanted proper upscaling in the viewer, so I tested a bunch of projects on real Reddit pictures: Real-ESRGAN (three of its models), SwinIR, plus reading up on HAT, DAT, SPAN, Real-CUGAN, waifu2x, APISR, BSRGAN, GFPGAN, CodeFormer and the diffusion ones like SUPIR and StableSR. SwinIR looked about as good as Real-ESRGAN Ultra but took twice as long, HAT and DAT are even heavier, the diffusion ones need a real GPU, CodeFormer and APISR have licenses I can't ship in an MIT app, and a lot of the popular community models are non commercial. Real-ESRGAN won: BSD licensed code and weights, great results, and a tiny model that actually runs on a phone. I also tried running a second pass on top of the first for extra detail, and it mostly made up fake texture, so I didn't ship that.
- **Can you "uncompress" a JPEG?** Not really. The Huffman part is lossless and every decoder already undoes it fully. What's gone is the rounding of each 8x8 block's numbers. But the file still says how big each rounding step was, so you can pick a smoother picture that still rounds to the exact same numbers. That's the idea behind Google's Knusperli and jpeg2png (no code taken from either). I also looked at learned JPEG cleanup models like FBCNN and SCUNet: nice results, but way too heavy and slow for a phone. WebP previews use a different codec with its own built in deblocking, so for those the best move is just fetching the original.
- **Original quality.** I read through gallery-dl and bdfr to figure out the preview → i.redd.it and imgur suffix tricks.

## Changelog

- **1.7.0**: Archives first. Reddit now blocks live reads from apps, so Hobee leans on the public archives (Arctic Shift, then PullPush) and shows one calm note with how fresh they are, instead of a list of errors. Live Reddit is skipped for 20 minutes after it refuses, so pages load fast. Dead Redlib mirrors replaced. Search works without logging in. YouTube and other outside videos open in their own app. Single videos can be saved again. Home without an account leads to the parts that work. Copy link in the viewer. Better Wayback lookups for deleted pictures. Search results no longer hide under the search bar.
- **1.6.2**: Profiles load again: archive requests are queued so Arctic Shift no longer refuses them, with retries and time limits everywhere. Expired preview images fall back to the original and never crash. Fixes for the disposed image stream crash and false safe mode starts.
- **1.6.7**: Load all is steadier on big profiles and subreddits. It loads one page at a time, shows how many posts it has and how far back, has a Stop button, and carries on past a busy source instead of freezing. Lower memory use while loading. Technical details are shorter and easier to read.
- **1.6.6**: Subreddit search finds more. It looks through titles, text, flair, authors and links, keeps searching older posts on its own until it finds matches, and shows how far back it has checked. Text post matches can be shown with one tap, and words typed in the filter box can search the whole subreddit. Steadier paging when the archive is slow.
- **1.6.5**: One APK for every phone again. Feed images hold their space while loading and show a clear placeholder if they fail, grid thumbnails fade in smoothly, and buttons that only had an icon now have spoken labels for screen readers.
- **1.6.4**: Subreddit keyword search works again: when the archive times out on a keyword search, Hobee now switches straight to checking recent posts itself instead of waiting on retries, and keeps paging until it finds matches. Empty lists show a clear searching, no matches or error state with Retry instead of a lone Load more button. The top bar hides rows scrolled under it, and the filter bar no longer gets cut off with large system fonts. Fewer stuck spinners.
- **1.6.3**: Cleaner profile and archive screen: a short summary line with a collapsible source list, friendly wording for sources that are blocked or busy, and a source that returns nothing no longer shows as a green success. Redlib skips bot check pages and empty results and tries the next instance. Reddit RSS waits as asked when busy, caches results for 10 minutes and does not retry in a loop. The profile stats line hides when the stats are unknown.
- **1.6.1**: Deep search pages through full history. Tappable usernames and a Users view. Keyword relevance search. Crash fixes and a safe mode. Dead images are hidden. The next page loads automatically. Faster duplicate removal and parallel fetching. The image enhancer is removed. Suggestions and search are simpler, with no filter panels.
- **1.3.12**: Cleaner pictures before upscaling. Reddit recompresses uploads (even the "original" i.redd.it files come out around JPEG quality 80 with half size color), and the upscaler used to blow up the blocks and the blocky, bleeding reds. Now Hobee reads the JPEG's own stored data (the quant tables and the DCT numbers per 8x8 block), smooths only within the range the file allows, so real grain and skin texture stay, and rebuilds the color layer using the brightness edges so reds stop smearing. Upscaling also always grabs the original upload, even with Original quality off, and phone photos with a rotation flag no longer come out sideways.
- **1.3.11**: Upscaler overhaul. New Fast and Ultra models that are faster and keep colors and skin tones true, runs on the phone's NPU or GPU when it can, a time estimate in the picker, Natural or Sharp look, Restore color and Film grain options, and automatic cleanup for heavily compressed JPEGs.
- **1.3.10**: Clean downloads. Single, gallery and upscaled saves drop EXIF (including GPS and software tags), XMP, IPTC and comments from JPEG, PNG, WebP and GIF. Only the ICC color profile is kept. No camera or device info is ever written. Files are named by save time (for example `20261025_233900.jpg`) and go to plain `Pictures` and `Movies` folders. Toggle in Settings, on by default. Videos are not changed. Also fixes the upscaler crash from 1.3.9 ("object is unsendable" red screen when tapping Upscale): the background work now only gets plain image data, and errors show a short message with a Retry button.
- **1.3.9**: On-device image upscaling with Real-ESRGAN.

## Contributing

Issues and PRs are welcome. Please:

1. Run `flutter analyze` (should be clean) and `flutter test` before opening a PR.
2. Keep it simple; this is a small personal app.
3. Never commit keys, `key.properties`, `*.jks` or `local.properties`.

## Credits

- [Arctic Shift](https://github.com/ArthurHeitmann/arctic_shift) for the archive API
- [PullPush](https://pullpush.io)
- [Redlib](https://github.com/redlib-org/redlib) and the people running public instances
- [gallery-dl](https://github.com/mikf/gallery-dl) and [bdfr](https://github.com/aliparlakci/bulk-downloader-for-reddit), whose code taught me the original-quality tricks
- The Internet Archive's Wayback Machine
- Flutter and the package authors in `pubspec.yaml`

## License

MIT © Alok. See [LICENSE](LICENSE).

## Disclaimer

Hobee is an unofficial personal project and isn't affiliated with or endorsed by Reddit. Respect Reddit's terms, the archives' terms, and the people whose posts you're viewing. Don't use it to harass anyone or to re-upload other people's content.
