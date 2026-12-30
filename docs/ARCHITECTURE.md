# Hobee Backend Architecture (1.7.3+)

Hobee uses a layered, live-first backend with an on-device archive, a multi-step media recovery pipeline, and a local adaptive feedback loop that continuously tunes route order and fetch parameters.

```mermaid
flowchart TD
    UI["UI Layer (Home, Gallery, Feed, Viewer, Settings)"]
    Repo["Feed Repository (Api & Archive)"]
    Selector["RouteSelector (Per-Route Health & Cooldowns)"]
    Loop["AdaptiveLoop (EWMA Telemetry, Route Ranker, AutoTuner, RecoveryLearner)"]
    Sched["BackendScheduler (Bounded Retries, Backoff+Jitter, Deduped Loops)"]
    Http["HobeeHttp (Timeouts, UA, Rate-Limit Backoff, CancelToken)"]

    subgraph LiveRoutes["Live Routes (Always Tried First)"]
        R1["1. Signed-in OAuth (oauth.reddit.com)"]
        R2["2. Signed-in Web JSON (www.reddit.com)"]
        R3["3. Legacy OAuth (Auth)"]
        R4["4. Guest Mobile OAuth (oauth.reddit.com)"]
        R5["5. Redlib Mirrors (Runtime instances.json)"]
        R6["6. Reddit RSS (www.reddit.com)"]
    end

    subgraph ArchiveFallback["Fallback Archives (Only When All Live Routes Fail)"]
        A1["Custom Archive Host (Pluggable, optional)"]
        A2["PullPush (api.pullpush.io)"]
        A3["Arctic Shift (Auto-resumes when healthy)"]
    end

    subgraph Recovery["Local Archive & Recovery Layer"]
        Local["LocalArchive (SQLite Posts/Comments + 1 GB Capped Media Cache)"]
        Rec["MediaRecovery (Local -> Original URLs -> Custom -> PullPush -> Arctic Shift -> Wayback)"]
    end

    UI --> Repo
    Repo --> Selector
    Selector <--> Loop
    Selector --> LiveRoutes
    Selector --> ArchiveFallback
    LiveRoutes --> Http
    ArchiveFallback --> Http
    Selector -->|"Batched live ingest"| Sched --> Local
    Selector -->|"Filter & lazy recover"| Rec
    Rec --> Local
    Rec <--> Loop
    Rec --> Http
```

## Key Layers

1. **Canonical URLs (`lib/backend/reddit_urls.dart`):** Uses normal `www.reddit.com` for all web requests, post links, and sharing, while parsing `reddit.com`, `www.reddit.com`, `old.reddit.com`, `new.reddit.com`, `np.reddit.com`, `m.reddit.com`, `redd.it/`, and `/r/<sub>/s/<share>` links.
2. **Central HTTP (`lib/backend/http_client.dart`):** Manages User-Agents, timeouts, cooperative cancellation (`CancelToken`), Reddit `x-ratelimit-remaining` / `x-ratelimit-reset` tracking, and bounded retries with exponential backoff and jitter.
3. **Adaptive Route Selection (`lib/backend/route_selector.dart` + `lib/backend/adaptive_loop.dart`):** Tracks per-route EWMA latency, success rate, and media yield locally on device. Ranks live routes continuously so the fastest working source runs first, applies per-route cooldowns on 403/429/5xx (never a global lockout), and auto-tunes page size, prefetch distance, and timeouts.
4. **On-Device Local Archive (`lib/backend/local_archive.dart`):** Batches every live post and comment into SQLite (`hobee_local_archive.db`) via `BackendScheduler` and stores cached media in a size-capped disk cache (default 1 GB, adjustable in Settings, with age and LRU pruning). Also exposes a pluggable `customArchiveHost` setting for adding a self-hosted PullPush/Arctic Shift-compatible mirror later.
5. **Media Recovery (`lib/backend/media_recovery.dart`):** For deleted or removed posts/comments, checks the local archive first, then original media hosts, custom archive host, PullPush, Arctic Shift, and the Wayback Machine (`archive.org` + `id_` raw snapshots). Recovered items are marked with a `Recovered` label; unrecoverable shells are dropped cleanly.
6. **Unified Scheduler (`lib/backend/scheduler.dart`):** Coordinates debounced archive writes, recovery jobs, prefetch, and health rechecks without duplicate concurrent loops or unbounded retries.
