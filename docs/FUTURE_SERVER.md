# Future Hobee Server Plan (On Hold)

This document records the planned architecture for a self-hosted Hobee archive server when we decide to launch one later. No server is deployed yet; Hobee remains 100% client-side with on-device SQLite archiving and live Reddit + public archive fallbacks.

## Starting Dataset: Arctic Shift Monthly Dumps

Instead of scraping from scratch, the future server will be seeded directly from the Arctic Shift monthly Reddit dumps published on Academic Torrents by RaiderBDev.

- Example monthly dump (November 2026):
  - Page: https://academictorrents.com/details/829bcf9103f6453b9990da01ca48319c79b8c5af
  - Infohash: `829bcf9103f6453b9990da01ca48319c79b8c5af`
  - Submissions: `submissions/RS_2026-11.zst` (17.16 GB)
  - Comments: `comments/RC_2026-11.zst` (54.91 GB)
- Schema documentation: https://github.com/ArthurHeitmann/arctic_shift
- Reference dump processing scripts: https://github.com/Watchful1/PushshiftDumps

## Processing Approach

1. **Single-pass streaming decompression**: Decompress `.zst` files with `zstd -d --long=31` (max window 2^31) piped directly into a streaming NDJSON parser so raw uncompressed terabytes never touch disk.
2. **Field filtering**: Keep only the fields Hobee needs for browsing and deleted-post recovery:
   - `id`, `subreddit`, `author`, `title`, `selftext` (truncated), `created_utc`, `permalink`, `url`, `score`, `num_comments`, `over_18`, `removed_by_category`
   - Media fields: `media_metadata` image URLs, `gallery_data`, `preview` source URL, `secure_media.reddit_video` (`fallback_url`, `dash_url`, `hls_url`)
3. **Incremental monthly ingestion**: Load each new `RS_YYYY-MM.zst` and `RC_YYYY-MM.zst` into indexed Postgres / SQLite tables keyed by `id`, `(subreddit, created_utc)`, and `(author, created_utc)`.

## Client Hook (Already Built in Hobee)

Hobee already ships two configurable client hooks in **Settings**:
- **Custom archive host** (`LocalArchive.customArchiveHost`): Points to any PullPush- or Arctic Shift-compatible mirror URL.
- **Arctic Shift host** (`ArcticShiftClient.host`): Configurable base URL (default `https://arctic-shift.photon-reddit.com`) used by the full Arctic Shift API client (`lib/backend/arctic_shift.dart`) with automatic rate-limit handling and background health recovery.

When the Hobee server goes live, it only needs to expose the Arctic Shift API endpoints (`/api/posts/ids`, `/api/posts/search`, `/api/comments/ids`, `/api/comments/search`, `/api/comments/tree`, `/api/users/search`, `/api/subreddits/search`) and Hobee clients can point directly to it with zero app rewrite.
