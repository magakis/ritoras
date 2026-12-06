# Ritoras — Cross-Process IPC Architecture

> **App-group UserDefaults: the canonical transport between the container app and
> the keyboard extension for dictation state and results.**

---

## 1. Overview

The container app and the keyboard extension are separate iOS processes. The
canonical cross-process transport is the **app-group shared UserDefaults**
(`UserDefaults(suiteName:)` using the runtime-resolved app group ID resolved by
`AppGroupResolver`). This replaces the earlier localhost-HTTP architecture and
the three-channel fallback chain.

The app-group approach was proven reliable by `AppGroupResolver`, which handles
the Team-ID suffix that SideStore/AltStore appends to app-group identifiers at
resign time (`group.com.ritoras.app` → `group.com.ritoras.app.<TeamID>`). The
resolver attempts original, bundle-ID-suffixed, and `embedded.mobileprovision`
strategies, succeeding on at least one in all tested SideStore configurations.

**What this means:** app-group UserDefaults are no longer "broken under
SideStore" — they are the canonical transport for all dictation results.

### What the localhost server still does

A minimal HTTP server on loopback port `47321` (Apple Network framework,
`NWListener`) remains for health checks, a current-state fallback, log shipping,
and dictation stop/cancel commands:

- **`GET /health`** — health check.
- **`GET /state`** — serves the latest in-memory `DictationPayload` snapshot,
  or reports no active session. This is a fallback probe, not the canonical
  cross-process transport.
- **`POST /logs`** — keyboard log shipping to the container app's `FileLogger`
  and `LogStore` SQLite database, surfaced in the Debug Log Viewer.
- **`POST /stop`** — fire-and-forget command to stop the active dictation
  session; outcomes arrive through the app-group snapshot pipeline.
- **`POST /cancel`** — fire-and-forget command bound to a dictation session ID;
  outcomes arrive through the app-group snapshot pipeline. The keyboard also
  stores a defaults-backed cancel record so the app can honor cancellation when
  the listener is unavailable while suspended.

There is no `/result` or `/logs/ack` endpoint. Dictation snapshots and terminal
results are primarily transported through app-group UserDefaults; `/state` is
an implemented fallback endpoint.

---

## 2. Architecture

```
+-------------------+    app-group UserDefaults     +--------------------+
|  Container App    | ◄━━━━━━━━━━━━━━━━━━━━━━━━━►  |  Keyboard Extension|
|  (Ritoras app)    |    (canonical transport)      |  (RitorasKeyboard) |
|                   |                               |                    |
|  setDictationSnapshot  DictationPayload           |  dictationSnapshot  |
|  (write BEFORE     |    { id, status, text,       |  (read)            |
|   Darwin post)     |      errorMessage,            |                    |
|                    |      timestamp, revision }    |  readSharedSnapshot |
|  stateLock         |    key: "dictation.payload"   |  (checks id + rev) |
+-------------------+                               +--------------------+
        │                                                     │
        │  Darwin Notification                                 │
        │  (com.ritoras.dictationStateChanged)                 │
        │  payload-free, fires AFTER write                     │
        └─────────────────────────────────────────────────────┘
                                                                
        ┌────────────────── emergency fallback ──────────────────┐
        │  GET /jobs/{id} on Whisper server                     │
        │  (only after 6 consecutive app-group misses)          │
        └───────────────────────────────────────────────────────┘
```

### Write-before-signal ordering

The container app writes the `DictationPayload` snapshot to app-group
UserDefaults **before** posting the Darwin notification. This ensures that when
the keyboard is woken by the notification, the fresh data is already in the
shared store — no race condition between the write and the read.

Every write is guarded by a `stateLock` and carries a monotonically increasing
`revision` counter. The keyboard's `readSharedSnapshot(for:)` helper checks both
the `id` match and the `revision` freshness, preventing stale reads.

---

## 3. Data model

### `DictationPayload` (shared/DictationPayload.swift)

```swift
struct DictationPayload: Codable, Equatable {
    let id: UUID
    let status: Status
    let text: String?
    let errorMessage: String?
    var returnToIdleDeadline: Date?
    let timestamp: Date
    let revision: UInt64?
}
```

| Field | Type | Description |
|-------|------|-------------|
| `id` | `UUID` | Dictation session identifier |
| `status` | `Status` | `idle`, `recording`, `transcribing`, `done`, `error` |
| `text` | `String?` | Transcribed text (present when `status == .done`) |
| `errorMessage` | `String?` | Error description (present when `status == .error`) |
| `returnToIdleDeadline` | `Date?` | App-computed deadline for the keyboard's pending-dictation watchdog; set when transcription starts from the duration-scaled route timeout budget and configured auto-retry allowance |
| `timestamp` | `Date` | When the payload was written |
| `revision` | `UInt64?` | Monotonically increasing counter — incremented on every write to guard against stale reads |

The payload is stored in app-group UserDefaults under the single key
`"dictation.payload"` by `SharedConfig.setDictationSnapshot(...)`. It is read by
`SharedConfig.dictationSnapshot()`.

The keyboard stores a pending cancellation as `{id, timestamp}` under
`"dictation.cancel"`. The timestamp is diagnostic; session-ID matching controls
whether the record can cancel a live dictation. The app clears stale records
when a different session starts and honors a matching record on command receipt,
app activation, or before publishing another in-progress snapshot.

---

## 4. State machines

### Container app (`DictationViewModel.DictationPhase`)

```
idle → recording → transcribing → done (or error)
```

Each phase transition writes a new `DictationPayload` snapshot via
`publishSnapshot(status:)` → `SharedConfig.setDictationSnapshot(payload)`, then
posts `com.ritoras.dictationStateChanged`.

Cancellation publishes `.cancelled` to the snapshot file and UserDefaults
before awaiting recorder/client teardown. On app activation, the current
snapshot is republished after a matching durable cancel record is reconciled.

### Keyboard extension (`KeyboardState`)

```
idle → openingApp → waiting → inserting → idle
                  ↑          ↓
               (timeout → error → idle)
```

The keyboard's `waiting` state reads the app-group snapshot every 500 ms via
`startSnapshotPolling()` (a `DispatchSourceTimer`). When a Darwin notification
arrives, `refreshFromSharedState()` is called immediately — no need to wait for
the next poll tick. On terminal states (`done`, `error`), the keyboard fetches
the payload via `readSharedSnapshot(for:)` and routes it through
`handleTerminalResult(id:text:errorMessage:)` for idempotent insertion.

---

## 5. Darwin notifications

A single Darwin notification drives the IPC trigger:

| Name | Direction | When fired |
|------|-----------|------------|
| `com.ritoras.dictationStateChanged` | Container app → Keyboard | On every `DictationPhase` transition, **after** the snapshot is written |

The notification is **payload-free** by iOS design — it is purely a wake-up
signal. The keyboard responds by calling `refreshFromSharedState()`, which reads
the current snapshot from app-group UserDefaults.

**`com.ritoras.dictationCompleted` has been deleted.** It was premature (fired
before data was ready) and redundant — the state-changed notification now covers
all transitions including terminal ones.

Both posting (`DarwinNotifier.post`) and observation
(`DarwinNotifier.observe`) are in `shared/DarwinNotifier.swift`. The keyboard
registers its observer (`darwinStateChangedToken`) in
`startWaitingForDictation(id:)` and re-registers on `viewDidAppear`.

---

## 6. Idempotency — id-based dedup

Results are deduplicated by payload `id`, not by wall-clock timestamp:

```
lastProcessedPayloadId ← UserDefaults key "ritoras_last_pid"
```

On each terminal result, the keyboard's `handleTerminalResult(id:text:errorMessage:)`
checks `guard id != lastProcessedPayloadId else { return }` before inserting.
Once a result is inserted (or skipped), the guard is set. This prevents
double-insertion from:

- A Darwin notification arriving alongside a poll tick
- The emergency `/jobs/{id}` fallback firing after the app-group path already
  delivered the result

**The old wall-clock timestamp guard (`ritoras_last_ts`) has been deleted.**

---

## 7. Emergency fallback — `/jobs/{id}` polling

If the container app is killed mid-transcription before it can write the terminal
snapshot to app-group UserDefaults, and localhost `/state` cannot provide
matching-session liveness evidence, the keyboard falls back to polling the
Whisper server's `GET /jobs/{id}` endpoint.

### Trigger condition (6-miss threshold)

The keyboard tracks app-group reads that have no fresh revision for the active
session. The fallback threshold remains **6 consecutive misses** (~3 seconds at
the 0.5 s poll interval), but misses alone do not prove that the container app
is dead. During steady `.recording`, the app intentionally leaves the snapshot
revision unchanged; a matching localhost `/state` payload at that same revision
proves the app is alive, resets the miss streak, and stops any already-running
`/jobs` poller. Thus normal long recordings do not escalate to `/jobs`. The
fallback is intended for container-app death, when localhost also cannot return
a matching session payload.

### Shared handler

Both the app-group path and the `/jobs/{id}` path route terminal results through
the **same** `handleTerminalResult(id:text:errorMessage:)` handler. The
id-dedup guard (`lastProcessedPayloadId`) prevents double-insertion — whichever
path delivers the result first wins; the other path finds the id already
processed and skips it.

### Server retention

The Whisper server retains jobs for at least 10 minutes after reaching a
terminal state (`ready` or `failed`). This gives the keyboard a generous window
to recover after the container app is relaunched.

---

## 8. Localhost server endpoints

The server listens on `127.0.0.1:47321` using Apple's Network framework
(`NWListener`). These are the implemented endpoints:

| Method | Path | Request body | Response | Notes |
|--------|------|-------------|----------|-------|
| GET | `/health` | — | 200 `{"status":"ok","port":47321}` | Health check; port is the listener's actual bound port. |
| GET | `/state` | — | 200 with the current `DictationPayload`, or 204 with no body when no snapshot is available | In-memory snapshot fallback; not the canonical transport. |
| POST | `/logs` | `{"entries":[LogShipmentEntry, ...]}` | 200 `{"received":N}`; 400 for an invalid JSON body | Keyboard ships buffered log entries. |
| POST | `/stop` | — | 202 `{"status":"stopRequested"}`; 503 if no handler is installed | Accepted command runs asynchronously; result is delivered through the snapshot pipeline. |
| POST | `/cancel` | `{"id":"<session UUID>"}` | 202 `{"status":"cancelRequested"}`; 409 for a conflicting active session (or no target for an empty request); 503 if no handler is installed | A matching durable record is also checked. Empty or malformed bodies fall back to the current active session for older keyboard installs. |

Unknown paths return 404; methods other than GET and POST return 405. All
responses close the connection. The server binds to loopback only.

### Curl examples

```bash
curl -H "Authorization: Bearer <TOKEN>" http://127.0.0.1:47321/health
# → {"status":"ok","port":47321}
# Without Authorization, the server responds 401 and closes the connection.
```

---

## 9. Port selection

The server listens on a fixed port, defined at a single source of truth:

```
SharedConfig.Defaults.localhostServerPort = 47321
```

**Why 47321:** An arbitrary high-numbered port unlikely to conflict with system
services. iOS's per-process sandbox does not restrict localhost port binding.
The port must be hardcoded because there is no out-of-band mechanism for the
keyboard to discover the container app's port.

**To change:** Edit the constant in `shared/Config.swift`. Both the server
(`LocalhostServer.swift`) and the client (`LocalhostClient.swift`) reference
this constant. Any value between 1024 and 65535 works.

---

## 10. Lifecycle details

### Server start

The localhost server is started by `DictationViewModel.startLocalhostServer()`
when the container app receives a `ritoras://dictate?id=<UUID>` URL (opened by
the keyboard extension via `extensionContext.open()`):

```
RitorasApp.onOpenURL(url)
  → parse id from query string
  → dictationViewModel.startLocalhostServer()
  → LocalhostServer.start() creates NWListener on 127.0.0.1:47321
```

Starting is idempotent. On scene activation the app health-checks an already
started server and may restart it; that check does not start a server that has
not already been created. During active recording/transcription, a 10-second
health-check timer also monitors it. Listener failures trigger automatic
restarts with a 2-second debounce, capped at five consecutive retries. The
server's `stop()` is called on deinitialization; the listener also ends when
the container process is killed.

### Server stop

There is no normal app-lifecycle stop call; `LocalhostServer.stop()` runs on
deinitialization. The `NWListener` is a child of the container app process and
also dies when the app is killed.

### App-group snapshot writes

The container app's `DictationViewModel.publishSnapshot(status:text:errorMessage:)`
writes to app-group UserDefaults on every phase transition. This is the canonical
data path. The localhost server additionally exposes `GET /state` as a fallback
snapshot probe and `POST /stop` and `POST /cancel` as commands; it is not the
canonical result-delivery path.

### Backgrounding

The container app's `DictationViewModel` uses
`UIApplication.beginBackgroundTask(withName:expirationHandler:)` during the
transcription upload phase. This keeps the server alive for the ~30 s background
window iOS grants after the user switches away.

If transcription completes within this window, the terminal snapshot is written
to app-group UserDefaults and the Darwin notification is posted — both of which
are available to the keyboard regardless of the container app's foreground state
(app-group UserDefaults are available as long as the process is running).

---

## 11. Known limitations

- **Container app killed mid-transcription:** If the container app is killed
  before it can write the terminal snapshot to app-group UserDefaults, the
  keyboard falls back to polling `GET /jobs/{id}` on the Whisper server.
  This requires that the async transcription (`POST /transcriptions`) was used
  so the server retained the job. If the job has also expired (>10 min), the
  keyboard ultimately times out after 60 s.

- **No SSL/TLS:** Localhost connections (health, state, commands, and log
  shipping) are plain HTTP, and iOS's ATS does not apply to `127.0.0.1`.
  Loopback is reachable by other co-installed apps, so every route requires a
  bearer token in the `Authorization` header. When `AppGroupResolver` confirms
  the shared container is available, the app generates a fresh 128-bit token
  for each server launch and publishes it through app-group UserDefaults for
  the keyboard to read. Under SideStore, where the container is unavailable,
  both targets use the same build-time fallback token so localhost IPC remains
  functional instead of rejecting every request. Anyone with access to the
  source or shipped IPA can recover it; it filters uninvited co-installed apps
  but does not isolate against a holder of the artifact. This token check is
  access control, not transport confidentiality; localhost HTTP is not
  encrypted.
- **Connection bounds:** The server closes a connection after 30 seconds without
  received data and accepts at most 16 active connections at once.

- **`extensionContext.open()` fragility:** The keyboard extension opens the
  container app via `extensionContext.open(ritoras://dictate?id=...)`. This API
  may break on iOS 18+ (tracked separately, out of scope for this document). If
  it fails, the container app never starts the server, but the app-group
  transport is unaffected — the keyboard still reads the snapshot that the
  container app writes (if the container app is running).

- **Request body parsing:** Only `POST /logs` accepts and decodes a JSON request
  body. The stop and cancel commands have no request body; `GET /health` and
  `GET /state` are read-only.

---

## 12. Troubleshooting

### Test the health endpoint from the simulator host

```bash
curl -H "Authorization: Bearer <TOKEN>" http://127.0.0.1:47321/health
# Without Authorization, the server responds 401 and closes the connection.
```

If the server is running, this returns `{"status":"ok","port":47321}`. If the
server is not running (container app not open, or not in a dictation), curl
hangs for ~2 s then fails with `Connection refused`.

### Read container-app logs

The container app logs all server lifecycle events via `FileLogger`. Open the
container app's settings and tap **Debug Log Viewer** (`DebugLogView`) to see
server start/stop, route hits, and log entries shipped from the keyboard.

### Read keyboard logs

Keyboard `FileLogger` entries are shipped to the container app via `POST /logs`
on the localhost transport and stored in the container app's `LogStore` SQLite
database. If the localhost server is unavailable (container not running),
keyboard logs remain in the keyboard's flat-file shipper buffer (`ritoras-debug.log`
in its `Documents/` directory) and can be retrieved via `idevicesyslog` with a
`RitorasKeyboard` filter.

### Port already in use

If port 47321 is occupied, `NWListener` throws during `start()` and the server
is unavailable for that session. This is extremely unlikely on iOS (system
services use well-known ports). If it happens, change the port in
`shared/Config.swift` and rebuild.

---

## 13. File reference

| File | Role |
|------|------|
| `shared/DictationPayload.swift` | Codable model for the cross-process snapshot |
| `shared/Config.swift` | `AppGroupResolver`, `dictationSnapshot()`, `setDictationSnapshot()`, constants |
| `app/Sources/DictationViewModel.swift` | Snapshot writes (`publishSnapshot`), background task, server wiring |
| `app/Sources/LocalhostServer.swift` | HTTP server (NWListener, `/health`, `/state`, `/logs`, `/stop`, and `/cancel` routing) |
| `shared/LocalhostClient.swift` | HTTP client (URLSession, health/state probes, log shipping, stop/cancel commands) |
| `shared/DarwinNotifier.swift` | Darwin notification post/observe helpers |
| `keyboard/Sources/KeyboardViewController.swift` | Client wiring (`refreshFromSharedState`, snapshot polling, Darwin observer, `/jobs/{id}` fallback) |
| `shared/DictationSnapshot.swift` | Legacy snapshot types (kept for compatibility references) |

---

## 14. Debug Log Persistence (SQLite)

### Overview

The debug logging system uses a dual-path facade. Both the container app and the
keyboard extension compile `shared/FileLogger.swift` and `shared/LogStore.swift`,
but each target takes a different persistence path at runtime.

### Container app (LogStore)

The container app persists debug logs to a **SQLite database** at:

```
<app-group-container>/ritoras-debug.sqlite
```

or, when the app-group container is unavailable:

```
<Documents>/ritoras-debug.sqlite
```

Key properties:

- **WAL mode** — concurrent readers do not block writers.
- **Plain-text search** — each whitespace-separated term must appear as a
  literal substring somewhere in the stored JSON line, including the message
  and payload. ASCII matching is case-insensitive.
- **Chunked retention** — at launch after import and every 10,000 committed
  inserts, the store checks its row count. If it exceeds 110,000, it keeps the
  newest 100,000 rows and runs a passive WAL checkpoint.
- **Update hook** — every INSERT/UPDATE/DELETE posts a `.logStoreDidChange`
  notification on the main queue. `DebugLogView` observes this to refresh
  automatically.
- **PII scrubbing at export** — The database stores original unscrubbed logs.
  PII scrubbing is applied only at export time (copy/share) in `DebugLogView`,
  controlled by the `scrubPII` toggle.

### Keyboard extension (flat-file shipper buffer)

The keyboard extension still writes flat files at:

```
<keyboard-Documents>/ritoras-debug.log
```

This is a **transient shipper buffer**, not a long-term store:

- Capped at **1 MB** per active file, with up to **6 rolled files** (`.log.1`
  through `.log.6`).
- The keyboard ships these logs to the container app via `POST /logs` on the
  localhost HTTP transport (see [§8](#8-localhost-server-endpoints)).
- The container app writes received entries through `FileLogger.shared.logBatch`;
  the response reports how many entries were received. There is no separate
  acknowledgement route.

### Process boundary for logs

The keyboard flat files live in the keyboard's per-process `Documents/`
directory; the container app database lives in the app-group container (or the
container's `Documents/` as a fallback). Logs cross the process boundary only
via the HTTP shipper: keyboard → `POST /logs` → container app's
`FileLogger.shared.logBatch` → `LogStore` persistence.

### Migration (`LogStoreMigration`)

On first launch after upgrading to a build with LogStore, flat-file logs are
imported into the database:

1. The migration enumerates flat files oldest-first: `.log.6` → `.log.1` → `.log`.
2. Each file is streamed line-by-line and parsed via `FileLogger.parseLine()`.
3. Parsed entries are batch-inserted into `LogStore` in a single transaction.
4. After all files are imported, they are **archived** (moved to a
   `ritoras-debug.archived-<timestamp>/` subdirectory), not deleted.
5. The migration is gated on a `UserDefaults` flag (`ritoras.logstore.migratedV1`)
   and supports resume: if interrupted mid-import, the last successfully
   imported file is recorded, and the migration resumes from the next file on
   the next launch.
6. Idempotent: running again after completion is a no-op.
