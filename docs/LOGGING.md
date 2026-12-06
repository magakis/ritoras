# Logging Standard

> **Authoritative level definitions and decision rules** for every `FileLogger` call in the Ritoras codebase. Every contributor (human or LLM agent) **MUST** follow this standard when writing or changing log calls.

---

## Four levels

`FileLogger` exposes four levels — `.debug`, `.info`, `.warn`, `.error` (defined in `LogLevel` in `shared/FileLogger.swift`). These map onto Apple's `os.Logger` severity scale:

| FileLogger | os.Logger    | syslog severity | Meaning                              |
|------------|--------------|-----------------|--------------------------------------|
| `.debug`   | `.debug`     | 7 (DEBUG)       | Diagnostic details, developers only  |
| `.info`    | `.info`      | 6 (INFO)        | Normal lifecycle / user-action       |
| `.warn`    | `.notice`    | 5 (NOTICE)      | Unexpected but recovered             |
| `.error`   | `.error`     | 3 (ERR)         | Failure with user impact             |

---

## Persistence and crash survival

Choose a log level by severity. In the container app, enabled ordinary
`.debug`, `.info`, and `.warn` entries share a LogStore transaction. The
buffer flushes after about one second or when it reaches 200 entries.
An entry still buffered when the process is killed may be lost.

An `.error` flushes pending entries first, then commits synchronously before
returning. Use `FileLogger.shared.logDurable` for crash-critical checkpoints
at other levels. Both paths use the existing WAL and `synchronous=NORMAL`
semantics.

The keyboard extension continues to bypass LogStore and write to its flat file
only. Its `.warn` and `.error` calls synchronously append and call
`FileHandle.synchronize()` for crash survival; `.debug` and `.info` remain
asynchronous. Do not route keyboard logging through LogStore.

`POST /logs` acknowledges a decoded batch after queueing its LogStore insert
off the connection queue. Keyboard log shipping remains at-most-once; the
endpoint does not add a retry or change delivery semantics.

## Session attribution

Pass `session: LogSessionMetadata(id: requestID)` to `log`, `logDurable`,
or a level helper when the work belongs to a known dictation. Use the full
request UUID across async callbacks and retries; capture it when scheduling
the work, rather than looking up the current dictation when it completes.
Use a fresh UUID per keyboard appearance for work explicitly scoped to that
appearance. A known dictation takes precedence; leave unrelated logs untagged.

On the accepted start, add `lifecycle: .start(.dictation)` or
`.start(.keyboardAppearance)` to that metadata. On termination, use
`.end(kind, outcome: ...)` with the same UUID and kind. Use a short outcome
without user content. Don't re-register starts on retries, infer a start from
activity, or change the log level just because a row is tagged. Use
`eventTimestamp:` when recording an event captured earlier; otherwise the
logger captures the call time.

The keyboard writes attribution to its flat file and ships it with the event
time over `/logs`. Debug entries still reach the shipper with keyboard
verbosity off, but the receiving app applies its own debug filter. Legacy
batches remain readable; malformed optional attribution is treated as
untagged rather than rejecting the log. A receipt is not a persistence claim.

---

### `.debug` — Developer diagnostics

**Log this when…** you are tracing transient or internal state that is useful only when actively debugging a specific issue. These calls are gated by `SharedConfig.verboseLoggingEnabled()` and never reach the user-facing log view unless verbose logging is enabled in Settings.

**Ritoras examples:**
- VAD state transitions (`"idle → speaking"`, `"speaking → idle"`)
- Individual network health-probe responses (`"PONG received from 100.107.181.45"`)
- Poll scheduling details (`"poll scheduled in 1.0s, attempt 2/900"`)
- Trigram first-suggestion sample (`"first trigram suggestion: 'the' (score 0.34)"`)
- Stale-data checks that pass normally (`"payload age 4.2s < timeout 10.0s — accepting"`)
- Audio chunk queue depth during streaming

**Anti-examples:**
- Module initialization success → use `.info`
- A connection was established → use `.info`
- A user-initiated action succeeded → use `.info`

---

### `.info` — Normal lifecycle and user-action confirmations

**Log this when…** the system is working as expected and you want to confirm an event happened. These appear in the debug log view by default and are the primary way a user or developer verifies the system is healthy.

**Ritoras examples:**
- `"KeyboardView did load"`
- `"PredictionEngine ready"`
- `"Trigram load started / Trigram ready (N tokens)"`
- `"PONG received — connection established"`
- `"dictation inserted: N chars"`
- `"Recording started / Recording stopped"`
- `"Transcription received"`
- `"Settings updated"`
- `"Module initialized successfully"`

**Anti-examples:**
- Raw network poll noise (every health-probe response) → use `.debug`
- VAD transitions → use `.debug`
- Every keystroke event → don't log it at all

---

### `.warn` — Unexpected but recoverable

**Log this when…** something abnormal happened, the system adapted and continued operating, but a human should investigate eventually. Warnings indicate code paths that should not be hit during normal operation.

**Ritoras examples:**
- `"trigram unloaded (memory pressure)"` — adaptive unloading under 48 MB Jetsam cap
- `"containerURL nil — falling back to documents directory"`
- Health probe failed; streaming will try all configured servers, with the
  probe-selected server first when available
- `"ignoring stale payload (age 12.0s > timeout 10.0s)"`
- Bounded retries exhausted on a batch or poll path; streaming chunk sends retry
  unboundedly while recording
- Audio format change during recording

**Anti-examples:**
- Normal lifecycle events (view loaded, connection established) → use `.info`
- A transient network error that will be retried → use `.debug` on first attempt; only promote to `.warn` after all retries are exhausted
- A user cancelled an operation → use `.info` or don't log it

---

### `.error` — Hard failure with user impact

**Log this when…** an operation failed and the user is affected, or a module could not initialize. Every `.error` should be investigated and ideally fixed.

**Ritoras examples:**
- `"prediction engine failed to load dictionary"`
- `"audio input unavailable"`
- `"Streaming failed — recording preserved for retry"`
- `"WhisperClient: invalid response (HTTP 500)"`
- Recording setup failure (`"AudioRecorder: prepareToRecord returned false"`)

**Anti-examples:**
- A transient error that a retry handles → `.debug` on first attempt, `.warn` after exhaustion
- Missing optional config (e.g., a settings key that was never set) → `.info`
- A user cancelled an operation → use `.info`

---

## Decision rules (quick reference)

Use this table when a call doesn't clearly fit one level:

| Situation | Level |
|---|---|
| Background operation completed (e.g., periodic poll, stats collection) | `.debug` |
| User-initiated action succeeded (e.g., dictation inserted) | `.info` |
| Retryable network error, first attempt | `.debug` |
| Retryable network error, all attempts exhausted | `.warn` |
| Memory pressure / adaptive degradation | `.warn` |
| Module failed to initialize | `.error` |
| Fallback path was used (preferred path failed) | `.warn` |
| Diagnostic state dump during development | `.debug` |
| Normal lifecycle / state transition | `.info` |
| User cancelled an operation | `.info` or do not log |
| Configuration value missing with a valid default | `.info` or do not log |

---

## Component usage

Each `LogComponent` (defined in `shared/FileLogger.swift`) maps to a subsystem in the codebase. The table below shows where each component is used and its typical log levels.

| Component | Code areas | Typical `.debug` | Typical `.info` | Typical `.warn` | Typical `.error` |
|---|---|---|---|---|---|
| `.prediction` | TrigramProvider, WordListLoader, SymSpell | trigram first-suggestion debug, stale-data checks | `"PredictionEngine ready"`, `"Trigram load started"`, `"Trigram ready (N tokens)"` | `"trigram unloaded (memory pressure)"` | `"prediction engine failed to load dictionary"` |
| `.keyboard` | KeyboardViewController, KeyboardView | layout/geometry debug, key-press timing | `"KeyboardView did load"`, `"KeyboardView will appear"` | degraded operation, unexpected input mode | hard keyboard failure |
| `.network` | WhisperClient, LocalhostServer, DictationViewModel | individual health-probe responses, poll scheduling, socket-level events, connect-attempt/backoff traces | `"connection established"`, `"PONG received"`, first-chunk-sent and first-partial-received timings, `"localhost server started on port 47321"` | timeout after retries exhausted, stale-payload discard, server health-probe failures | `"Transcription request failed"`, `"Streaming failed — recording preserved for retry"` |
| `.audio` | AudioRecorder, AudioSession | VAD state transitions, chunk queue depth, per-buffer converter accounting for the first 10 buffers | `"Recording started"`, `"Recording stopped"`, converter session-formats log, stop-time converter session summary, `"AudioSession category set to .playAndRecord"` | format change during recording, audio session interruption, converter drain-loop iteration-cap warning | `"audio input unavailable"`, `"prepareToRecord returned false"` |
| `.dictionary` | WordListLoader, word-frequency resources | load progress percentage | `"dictionary load completed (N items)"` | partial load under memory pressure | `"dictionary file not found"` |
| `.transcription` | DictationViewModel, WhisperClient transcription path | poll iteration details, raw response | `"transcription received"`, `"transcription inserted: N chars"` | server returned empty transcription, async job still pending after long wait | `"transcription failed — server error"` |
| `.app` | ContainerApp (RitorasApp, SettingsView) | — | `"App did finish launching"`, `"Settings updated"` | app-group container unavailable | `"AppGroup resolution failed"` |
| `.settings` | AppSettings, SettingsView | — | `"setting changed: dictationMode → stream"` | — | — |
| `.lifecycle` | AppDelegate, scene-phase changes, background/foreground | — | `"ScenePhase: active"`, `"ScenePhase: background"` | unexpected lifecycle transition | — |
| `.performance` | DebugLogView | — | debug-log query durations and app-process phys_footprint deltas | — | — |

---

## "When in doubt" rule

Default to `.info` for success paths, `.warn` for adaptations, `.error` for failures.

If unsure between two levels, **pick the lower one**. It is easier to escalate a noisy `.info` to `.warn` later than to quiet a noisy `.warn` after it has buried real warnings in the log.

---

## Non-FileLogger calls

### `NSLog()` in AppGroupResolver

The `AppGroupResolver` in `shared/Config.swift` intentionally uses `NSLog()` rather than `FileLogger`. This is because `FileLogger` itself depends on the resolved app-group identifier — using it inside the resolver would cause infinite recursion. These calls go to the system console and are viewable via `idevicesyslog` or `Console.app` on a connected device.

**Do not add new `NSLog()` calls elsewhere.** All other logging must use `FileLogger`.

### `os.Logger` probe

`FileLogger` contains an `os.Logger` singleton (`probeLogger` in `shared/FileLogger.swift`) that emits exactly one `notice`-level os_log probe per process lifetime, triggered on the first `.warn` or `.error` call. This is intentional — it verifies that `os.Logger` can surface ritoras diagnostics in the system log store (useful when the file log or LogStore fails). **Do not expand this probe** into a general os.Logger logging path without discussion.

---

## Memory note (keyboard extension)

The keyboard extension runs under a **48 MB Jetsam cap**. Log calls must not construct large string payloads or perform expensive formatting on the hot path. This is especially important for `.debug` calls, which may fire frequently (VAD transitions, per-keystroke events, poll iterations).

Guidelines:
- Keep message strings short and static. Avoid string interpolation over large data structures.
- Use the `payload` dictionary for structured data instead of inlining it into the message string.
- `.debug` calls that fire in a tight loop must be minimal — prefer a counter that logs every N iterations over logging every occurrence.
- Never log large in-memory buffers (audio data, full HTTP responses) — log their size or presence instead.

---

## Enforcement

This standard applies to all code in `app/`, `keyboard/`, and `shared/`. Before writing any new log call, consult the decision rules above. PR reviewers must verify that every log call in the diff complies with this standard before approving.
