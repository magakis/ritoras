# Ritoras ↔ Whisper-compatible transcription server contract

> Current client/server request and response contracts, with the streaming wire
> protocol explicitly versioned. Protocol v1 records existing behavior;
> Protocol v2 specifies additive format negotiation.

---

## 1. Purpose and scope

Ritoras communicates with a **Whisper-compatible transcription server** for
batch and streaming dictation. The client contract covers the request shapes,
WebSocket frames, response types, and client-side lifecycle described below.

The client does not assume a specific ASR engine, model, quantization, or
language limitation. Where behavior depends on the server deployment rather
than on the Ritoras client, this document says so explicitly. Deployment-
specific behavior is summarized in §9.

---

## 2. Server URL and endpoints

The base URL is configured in Ritoras settings. The client uses these paths
relative to that base URL:

| Operation | Endpoint |
|-----------|----------|
| Batch transcription | `POST {BASE_URL}/transcribe` |
| Chunked live transcription | WebSocket `{BASE_URL}/chunked` |
| Stream live transcription | WebSocket `{BASE_URL}/stream` |

The WebSocket endpoint uses the URL scheme corresponding to the configured base
URL (`ws` for `http`, or `wss` for `https`).

Each live mode uses its own route on the selected server: Chunked uses
`/chunked` and Stream uses `/stream`. The client never switches a session to the
other mode's route, and a retry stays on the route it started on. Batch
transcription opens no WebSocket.

---

## 3. Batch transcription

### Request

Ritoras sends a `multipart/form-data` request to `POST /transcribe` with the
audio part and, when available, the optional `language` form field:

```text
--{boundary}\r\n
Content-Disposition: form-data; name="audio"; filename="audio.m4a"\r\n
Content-Type: audio/mp4\r\n
\r\n
{binary audio bytes}
\r\n
--{boundary}--\r\n
```

| Property | Value |
|----------|-------|
| Multipart field name | `audio` |
| Filename | `audio.m4a` |
| Content-Type | `audio/mp4` |
| Optional form field | `language` |

The field name is **`audio`**, not `file`. The optional `language` field is a
client-provided value; how the deployment interprets it is deployment-specific.
Ritoras does not send cleanup preferences. The server decides whether and how to
clean up the transcription; Ritoras uses the final text it returns.

### Authentication

When a non-empty API key is configured, Ritoras sends it as
`Authorization: Bearer <key>`. The scheme is case-insensitive, and the header
contains the scheme and key as two whitespace-separated parts. The same key is
used for every configured server. Set the key in Settings → API Key.

The server applies this authentication to all HTTP endpoints, including
`/transcribe`, `/transcriptions`, `/jobs/{job_id}`, `/dictation_result`,
`/dictation_result/latest`, `/warmup`, `/health`, and any other route. A missing
or invalid key receives HTTP 401 with
`{"detail": "Invalid or missing API key"}` and `WWW-Authenticate: Bearer`.
Ritoras treats HTTP 401 as terminal, surfaces it as an API-key error, and does
not retry it.

When no key is configured, Ritoras omits the `Authorization` header. This works
with servers configured not to enforce authentication; enforcement and key
validity are deployment-specific.

### Response

On a successful JSON response, the client expects a `transcription` field:

```json
{
    "success": true,
    "transcription": "The transcribed text."
}
```

For a JSON response, the client accepts the transcription only when the
response indicates success. If JSON decoding fails, the client also accepts a
non-empty plain-text response. A non-200 HTTP response is surfaced as an error.
The server's choice of error body and any text processing applied to the
returned transcription are deployment-specific.

### Async job API

The Ritoras client can submit an asynchronous batch transcription to
`POST /transcriptions`. This endpoint is implemented by the referenced
server-v2 source; availability and behavior on any particular deployment are
not guaranteed by this client contract.

The request is `multipart/form-data` with the required `audio` file part, an
optional `language` part, and an optional `Idempotency-Key` HTTP header. New
clients omit the legacy `cleanup_styling`, `cleanup_structure`, and
`cleanup_context` fields.

The server hashes the raw uploaded audio bytes with SHA-256, and normalized
cleanup preferences are part of the request content identity. While the key
remains indexed, repeating the same key with the same audio and cleanup
preferences returns HTTP 202 and the existing `job_id` and `status_endpoint`;
reusing the key with different audio or cleanup preferences returns HTTP 422.
Existing background upload bodies are left intact and submitted jobs are
reconciled by status. If a rebuilt legacy request is rejected because its
content identity differs, Ritoras treats that as a failure, preserving saved
audio rather than automatically changing the key or submitting elsewhere.
A newly accepted job uses the idempotency key as its `job_id`, or a generated
UUID when no key is supplied. The optional `language` field is currently ignored
by this server implementation; this is a source-confirmed property of that
implementation, not a promise about other compatible servers.

The 202 response has this shape:

```json
{
    "job_id": "<job-id>",
    "status_endpoint": "/jobs/<job-id>"
}
```

Poll `GET /jobs/{job_id}` for an object containing `status`, `text`,
`revision`, and `error`. Status values are `pending`, `transcribing`, `ready`,
and `failed`; `text` and `error` may be null until applicable. A 404 means that
the job is not present in the server's current job store. It does not establish
that the job was specifically evicted: the id may be unknown, belong to a
different server, have expired, or have been lost on server restart.

For the referenced implementation, terminal job records are retained for 600
seconds from `terminal_at`; idempotency entries are retained for 600 seconds
from `created_at`. A background cleanup loop checks for expired entries every
60 seconds, so these are retention limits rather than exact deletion times.
Both stores are process-local and in-memory, safe only for a single worker.
They are not restored after restart; an accepted job is not guaranteed to
survive a process restart, and the job store is not shared across workers.
These details describe the source implementation and must not be read as
confirmation of a deployed server's configuration or runtime behavior.

The client's existing async timeout path retries with the same idempotency key
up to two times, then falls back to synchronous `POST /transcribe`. That
synchronous fallback is not deduplicated against an already accepted async
job, so both paths may perform transcription. The async job contract does not
promise indefinite background execution or immediate wake/resumption of a
suspended client; retention windows likewise do not guarantee that a job can
be recovered after process loss or expiry.

### Audio upload and timeout

The client uploads AAC/MPEG-4 audio. Accepted formats and server-side decoding
are deployment-specific; the client does not require or assert a particular
server conversion pipeline.

The configured base timeout is `SharedConfig.timeoutSeconds`, whose default is
**20 seconds**. For an async batch transcription, the `POST /transcriptions`
submit timeout is the greater of this setting and **0.1 seconds per recorded
second** (for example, 120 seconds for a 20-minute recording). The async
poll-loop deadline is the greater of
**600 seconds** and **2 seconds per recorded second** (2,400 seconds for a
20-minute recording). A sync `POST /transcribe` fallback receives at least that
same poll-deadline budget. Short recordings therefore retain the existing
20-second submit and 600-second poll defaults. Streaming partial and final
response waits use their separate streaming timeouts.

---

## 4. Streaming lifecycle

Streaming recording begins **immediately**. The microphone starts before server
selection and WebSocket connection complete. Server selection and connection
attempts run in the background while the user dictates.

The background connection loop:

1. Tries all configured servers, putting the probe-selected server first when a
   probe result is available.
2. Waits with an increasing backoff between failed rounds, starting at 1 second
   and doubling up to an 8-second cap.
3. Continues trying for the duration of the dictation session.

The WebSocket upgrade request for either live route sends the same Bearer authorization
header. A rejected handshake is closed with code `1008` and reason
`Invalid or missing API key`.

Audio chunks produced while disconnected are held in a FIFO queue. Nothing is
dropped because the WebSocket is not connected. A late successful connection is
wired into the active session exactly once. A bounded reconnect can create a
replacement WebSocket for the same dictation after a transport failure.

---

## 5. Streaming wire protocols

### Protocol v1 (frozen)

Protocol v1 is the existing live wire contract, shared by `/chunked` and `/stream`. A client that sends no
`CONFIG` uses this protocol; v2 servers continue to accept it without changing
its binary layout.

#### Client → server

| Frame | Shape | Purpose |
|-------|-------|---------|
| Binary | `[4-byte BE uint32 chunk_id][float32 LE PCM @ 16 kHz mono]` | One audio chunk |
| Text JSON | `{"type":"END"}` | Signals that no more audio chunks will follow |
| Text JSON | `{"type":"PING"}` | Keepalive and connection probe |
| Text JSON | `{"type":"CONTEXT","text":"..."}` | Context; supported by the referenced server, not sent by the current Ritoras client |
| Text JSON | `{"type":"CANCEL"}` | Cancels recording; supported by the referenced server, not sent by the current Ritoras client |
| Text JSON | `{"type":"TELEMETRY", ...}` | Client diagnostics; the current Ritoras client sends this before `END` when telemetry is available |

The binary frame layout is:

| Offset | Size | Field |
|--------|------|-------|
| 0 | 4 bytes | `chunk_id`, unsigned 32-bit integer, big-endian |
| 4 | N × 4 bytes | Float32 PCM samples, little-endian, 16 kHz mono |

Ritoras starts a connection with a `PING`/`PONG` handshake. A `PONG` confirms
that the WebSocket connection is usable. The referenced server echoes
`ping_seq` in its `PONG` when that optional field is present in a client's
`PING`.

The referenced server-v2 implementation accepts `CANCEL` during the receive
loop, discards queued audio, waits for any in-flight chunk, sends no `final`,
and closes the WebSocket. The current Ritoras client does not send `CANCEL`.

`TELEMETRY` is a JSON object with a `type` field; the current client uses this
text-frame pattern for chunk-splitter diagnostics. The referenced server-v2
implementation accepts frames up to 1 MiB of UTF-8 JSON, keeps the last
accepted frame before `END`, and writes it as `client_telemetry.json` with the
captured recording. It checks the JSON object and `type`, but does not validate
a telemetry payload schema. Send it before `END`: after `END`, the server only
handles `PING` while waiting to send the final response, so later telemetry is
ignored. The client bounds its telemetry send wait and continues to `END` if
that send fails or times out.

#### `?format=` query

The referenced server-v2 implementation selects a connection-wide v1 audio
format from `?format=`. An absent or empty query value defaults to `pcm`; the
server lowercases and trims non-empty values before lookup. Accepted values
are `pcm`, `wav`, `wave`, `m4a`, `mp4`,
`aac`, `mp3`, `ogg`, `opus`, and `flac`. `wave` aliases `wav`; `mp4` aliases
`m4a`. `pcm` means the Float32 layout above. For every other accepted value,
bytes after the four-byte chunk ID are container/compressed-audio bytes decoded
by the server to 16 kHz mono Float32; the decoder content-sniffs the payload,
and the mapped suffix is not currently used as a format hint. An unsupported
query value produces `{"type":"error","message":"unsupported format: <value>"}`
and closes the WebSocket with code `1003`.
The current Ritoras client does not append this query; its Protocol v1 mode is
the referenced server's default `pcm`.

#### Server → client

| Type | Shape | Meaning |
|------|-------|---------|
| `partial` | `{"type":"partial","transcription":"...","chunk_id":N}` | Result text. On Chunked it is the result for chunk `N`. On Stream it is an incremental delta that may omit `chunk_id` (§6) |
| `final` | `{"type":"final","transcription":"...","chunk_id":N}` | Terminal result after `END` and drain |
| `PONG` | `{"type":"PONG"}` | Response to `PING`; echoes `ping_seq` when supplied |
| `error` | `{"type":"error","message":"..."}` | Server-reported failure; the current client treats it as terminal outside v2 negotiation |

Two independent client timers send PINGs after connection setup: the liveness
monitor sends every **5 seconds**, and the application keepalive sends every
**25 seconds**. Both cadences are active; they are not alternatives. The
liveness monitor times out after **three consecutive 5-second intervals**
without qualifying activity (nominally about **15 seconds**, with bounded
upload-window pause credit). This corrects the earlier 60-second summary: the
configured pre-END threshold is three intervals, not 60 seconds. While recording,
a `PONG`, `partial` (with or without `chunk_id`), or `CONFIG_ACK` is qualifying
activity.

After `END`, the silence window is **60 seconds**
(`SharedConfig.Defaults.streamPostEndSilenceWindowSeconds`). Any `partial`
(including a per-chunk ACK), `CONFIG_ACK`, `PONG`, or `final` resets it. A slow
server that keeps sending results is therefore not declared dead while it is
making progress. The wait for `final` is also capped by
`streamFinalTimeout` (**300 seconds**, §6).

### Protocol v2 (additive)

Protocol v2 adds per-connection audio-format negotiation on the Chunked `/chunked`
route. It adds JSON
text control frames and preserves the four-byte chunk ID prefix. `CONFIG`
follows the existing JSON text-frame precedent used by `TELEMETRY` in v1; it
does not add another endpoint or transport. The existing `END`, `PING`,
`partial`, `final`, and ordinary error behavior remains unchanged after
negotiation.

#### Negotiation and CONFIG

For an unpinned Chunked session with AAC enabled (on by default), the client completes
the existing `PING`/`PONG` probe, sends one `CONFIG` before any binary frame, and
waits for `CONFIG_ACK`. When AAC is disabled or the session is legacy-pinned,
the client sends no `CONFIG` and uses Protocol v1 Float32 behavior. Stream never negotiates. The ACK wait
is bounded inside the existing **32-second** `streamWsConnectTimeout`
connection-setup budget; it does not add another 32-second timeout. When
required, the client sends only one `CONFIG` text frame per WebSocket
connection.

The client sends this JSON text frame (with `sampleRate` set to the active
source rate):

```json
{"type":"CONFIG","format":"aac-m4a","sampleRate":16000,"channels":1,"bitrate":64000,"protocol":2}
```

`sampleRate` is `16000` or `48000`. Field meanings and server use:

| Field | Value | Meaning |
|-------|-------|---------|
| `type` | `"CONFIG"` | Identifies the text frame. |
| `format` | `"aac-m4a"` | The only field that selects the audio decode path; it is load-bearing. |
| `sampleRate` | `16000` or `48000` | Advisory declaration of the client's configured AAC source rate. |
| `channels` | `1` | Advisory channel count. |
| `bitrate` | `64000` | Advisory bitrate in bits per second. |
| `protocol` | `2` | Protocol version marker; it does not select the audio decode path. |

Older clients could include cleanup preferences in `CONFIG` even for `f32le`.
Current clients omit them and use the final text returned by the server.

`type` and `protocol` identify the message and version. Of the audio-format
fields, `format` alone selects the decode path. `sampleRate`, `channels`, and
`bitrate` are advisory; the server content-sniffs the selected container and
decodes to 16 kHz mono Float32 regardless of the declared source rate. Both
16 kHz and 48 kHz are valid (`16000` is the client setting's default). The
decoded PCM is transcribed and appended to `audio.wav`; the capture does not
store the incoming m4a payload. The client encodes AAC-LC, mono, at 64 kbps in
a self-contained m4a container for each chunk, using the batch recorder's high
encoder-quality setting. The server does not guess between PCM and container
formats; `format` selects the decode branch. In 16 kHz mode the client encodes
the chunk PCM directly. In 48 kHz mode it must explicitly convert the 16 kHz
chunk PCM to 48 kHz before encoding; writing a buffer does not implicitly
resample it.

The format enum is extensible:

| Format | Status and meaning |
|--------|--------------------|
| `f32le` | Supported alias for legacy `pcm` Float32; default with no `CONFIG`. An explicit request is ACKed as `f32le`. |
| `aac-m4a` | Supported by v2; one complete m4a container per binary message. |
| `pcm16` | Reserved; not implemented. |

On an accepted request, the server replies with a JSON text frame. In this
schema, `<accepted>` is replaced by the negotiated enum value:

```json
{"type":"CONFIG_ACK","format":"<accepted>","protocol":2}
```

For the Ritoras AAC request, the ACK is:

```json
{"type":"CONFIG_ACK","format":"aac-m4a","protocol":2}
```

The ACK's `format` is the format accepted for that connection. The client treats
only a parseable `CONFIG_ACK` with protocol `2` and format `aac-m4a` as success.
Other text frames do not authorize the requested format;
an unrecognized or non-matching ACK leaves the bounded wait running until it
succeeds or times out. Extra legacy cleanup fields in an ACK are ignored.

#### Server negotiation policy

- The first `CONFIG` received before any binary frame wins, including an
  unsupported-format request. Only this first `CONFIG` is accepted; later
  `CONFIG` frames do not renegotiate that connection. The client sends its
  `CONFIG` after the initial `PING`/`PONG` probe and before the first binary
  audio frame.
- Only a JSON object with `type: "CONFIG"` and `protocol: 2` is a v2 request.
  A server that does not recognize the type or protocol version ignores it as
  an unknown text frame; the client then reaches its bounded ACK timeout.
- A `CONFIG` received after any binary frame is ignored with a server warning
  and no ACK; the connection keeps the format already selected for it.
- An accepted `CONFIG` overrides the `?format=` query for that connection only.
  It does not change the query or any other connection's format.
- An unknown or unimplemented format, including reserved `pcm16`, produces a
  requester-safe `{"type":"error","message":"unsupported format: <value>"}`
  frame without closing the WebSocket. The connection remains in `pcm` mode,
  so the client can fall back to Float32 in place. This differs from an
  unsupported `?format=` query, which closes with code `1003` as specified
  above.
- A connection with no `CONFIG` retains Protocol v1 behavior, including its
  `?format=` selection.

#### Client outcome matrix

| Outcome | Connection | Client and wire behavior |
|---------|------------|--------------------------|
| Matching `CONFIG_ACK` | Open | Pin to `aac-m4a`; use one complete m4a payload per audio message. |
| ACK timeout | Client closes | Pin session to `f32le`; bounded reconnect without `CONFIG`, then send v1 Float32. Later reconnects also omit `CONFIG`. |
| Unsupported-format `error` frame | Still open | Use `f32le` in place and pin session legacy. Server stays `pcm`; later reconnects omit `CONFIG`. |
| WebSocket close | Closed | Connection failure, not in-place fallback; an unpinned session re-runs negotiation on the replacement socket. |
| AAC setting off | Open | Never send `CONFIG`; use the unchanged Protocol v1 Float32 format. |

If a v1 server ignores a v2 `CONFIG`, the client's bounded ACK timeout closes
and pins that session to legacy Float32. Subsequent legacy-pinned connections
send no `CONFIG`.

A server-side close during negotiation is handled by client lifecycle, not by
an on-wire fallback. The existing bounded reconnect repeats `PING`/`PONG` and
re-runs `CONFIG`/`CONFIG_ACK` unless the session was already legacy-pinned by a
prior timeout or error frame. The client also closes after an ACK timeout:
because the server may have committed `aac-m4a` before a delayed ACK, continuing
with Float32 on that socket is unsafe. That close pins legacy before reconnect,
so the replacement socket and any later reconnect omit `CONFIG`. If reconnect
fails, streaming enters the existing terminal-failure path and preserves
`.stream.wav` for saved-audio retry (see §8).

The AAC toggle and source rate are captured once at
session start; changes take effect on the next session. A connection uses one
audio format only: PCM and AAC frames never mix, and there is no mid-connection
renegotiation. On reconnect, AAC negotiation runs again unless a timeout or
error frame has pinned the session to legacy Float32; a legacy-pinned session
omits `CONFIG` on every replacement connection. The send queue keeps PCM samples
as its source of truth and prepares each retry for the format selected on that
connection.

#### Protocol v2 binary frame

The chunk ID prefix is unchanged; only the payload changes after a successful
AAC ACK:

| Offset | Size | Field |
|--------|------|-------|
| 0 | 4 bytes | `chunk_id`, unsigned 32-bit integer, big-endian |
| 4 | Remaining message | One complete, self-contained m4a container for this chunk |

Each WebSocket binary message contains exactly one complete m4a payload after
the prefix. Do not send ADTS, add another length prefix, or split one container
across messages. The declared source rate may be 16 kHz or 48 kHz; server
decoding normalizes either to 16 kHz mono Float32.

### Live framing: Chunked and Stream

Both live modes use the selected server from the configured server list. Each
mode has its own WebSocket route on that server: Chunked uses `/chunked` and
Stream uses `/stream`. Neither uses a URL key or a second server, and neither
falls back to the other's route. Bearer
authentication, the `PING`/`PONG` probe, liveness, and the 32-second connection
budget are the same as above. The modes differ in audio source and encoding:

| | Chunked | Stream |
|---|---|---|
| Audio source | VAD-bounded chunks (§7) | Every converted sample from the continuous recorder buffer |
| Encoding | Float32 PCM, or `aac-m4a` after negotiation (Protocol v2) | Float32 PCM only; no `CONFIG`, no AAC, no `?format=` query |
| Binary frame | `[4-byte BE chunk_id][payload]` | `[4-byte BE chunk_id][float32 LE PCM @ 16 kHz mono]` |
| VAD, splitter, and AAC settings | Apply | Do not apply |

#### Stream frames

- Frames are sent in recording order as the recorder produces audio. Each full
  frame holds **8,960 samples** (560 ms at 16 kHz). The last frame may be shorter.
- Chunk IDs start at **1**, increase by one for each emitted frame, and never
  wrap. They are unique within a socket. Recorder callback buffer numbers are
  unrelated and are not used.
- Silence is sent as converted. There is no VAD gating, trimming, or splitter,
  and no synthetic silence is appended.
- The sender holds at most **64 frames** (about 36 s of audio) in its FIFO.
  Overflow ends the stream as a failure and keeps the WAV; no frame is dropped
  silently.
- At stop, the recorder is stopped without disk recovery. Its sub-frame
  remainder, if any, is emitted once before the send queue is closed.
- After the queue drains, the client sends **one** `END`. The server flushes its
  engine, may send more ACKs, then sends one `final`. That `final` has no
  recording token; the client accepts its absence.
- Stream never resumes on a replacement socket after an audio frame was
  attempted (§8).

Stream response semantics are in §6. Chunked frames keep the chunk IDs of §7
and the Protocol v1 and v2 rules above.

---

## 6. Result semantics and stop behavior

### Chunked: per-chunk results

- `partial` responses are **per-chunk outputs** for the chunk named by
  `chunk_id`. They are display-only in the app and are not accepted as the
  terminal transcription.
- The `final` response is the accepted streaming result.
- A **non-empty** `final` is accepted even when the session produced zero
  partial responses.

### Stream: continuous deltas and session final

Stream runs on the same `partial`, `final`, and `PONG` shapes, but a continuous
session does not produce one result per frame. The behavior below was verified
on the nemotron-unified deployment (§9):

- **Partials are incremental deltas.** A partial may be non-empty and carry no
  `chunk_id`. Empty or whitespace-only deltas do not change the display.
  Non-empty deltas are trimmed and appended once with the existing separator.
  Later partials never replace earlier text.
- **ACKs are not text boundaries.** The server can acknowledge several committed
  chunk IDs, with text on the first and empty strings on the rest. A `chunk_id`
  is kept for ordering and diagnostics even when its text is empty. One delta
  does not map to one frame, and a frame's text is not confined to its ID.
- **The session `final` is authoritative.** After END it carries the full
  session transcript and a last `chunk_id` that may be null. The client returns
  that transcript as the result. It is never appended to the deltas, never
  merged with them, and never run through the chunk-final merger. An empty
  `final` is not success; the existing terminal-failure path applies.
- **Cancel or disconnect produces no `final`.** The WAV stays on disk for
  saved-audio recovery (§8).
- **Busy.** The server may accept the upgrade, then send an `error` frame and
  close with **1013**. Ritoras treats this as a failure, not an empty success.

### Stop sequence (both live modes)

When the user stops recording, the client:

1. Allows up to **2 seconds** for a connection to arrive late.
2. Waits for the chunk-consumer task to complete. The stream is considered
   drained only when the FIFO queue is empty and no chunk is in flight.
3. Sends `{"type":"END"}` after the drain completes.
4. Awaits the `final` response, bounded by
   `SharedConfig.Defaults.streamFinalTimeout` (**300 seconds**). Post-END
   silence of **60 seconds** with no progress (§5) also ends the wait early.

For Stream, the recorder stops without disk recovery and the sub-frame remainder
is flushed once before the send queue is marked inactive (§5). No synthetic
silence is sent before END. END flushes the server's engine, so no
silence-based tail is needed.

---

## 7. Client-side Chunk Splitter (Chunked only)

This section applies to Chunked only. Stream sends the continuous buffer as the
§5 frames and does not use VAD, the splitter, or these settings.

Chunked uses an energy-based RMS voice-activity detector with DC-corrected RMS
and an adaptive noise floor. The endpoint machine owns chunk boundaries. A
chunk is emitted only when one of these events occurs:

- a real speech-to-silence transition accumulates the endpoint silence
  threshold, whose default is **700 ms** (`SharedConfig.streamVadEndpointSilenceMs`,
  or **11,200 samples** at 16 kHz); or
- recording ends and the stop flush finalizes the in-flight utterance.

The minimum speech and total chunk durations below determine whether the
accumulated utterance is eligible for emission; they do not create another
boundary. On the adaptive path, silence accrues only for level-quiet,
non-speech-shaped energy: gradually modulated soft speech remains speech
evidence even below the current silence threshold, while abrupt gusts and flat
ambient noise remain eligible to bank silence. The static mode retains its
fixed RMS classification. On the adaptive path, the noise floor is frozen while
an utterance is in flight and rises only while the endpoint machine is idle.
Floor convergence therefore cannot create a mid-utterance chunk boundary. A legacy
consecutive-silence fallback remains behind the disabled-by-default
`streamEndpointMachineEnabled` kill switch and uses the `streamVadSpeechRms`,
`streamVadSilenceMs`, and `streamVadMaxNoiseSec` settings.

Cold-start refinement-window convergence is deliberately not idle-gated; this is the
one intentional exception to the rule that the floor rises only while idle.

The endpoint-machine defaults are:

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `onsetSamples` | `1,120 samples` (**70 ms**) | Strong speech evidence required to start an utterance |
| `endEvidenceSamples` | `1,600 samples` (**100 ms**) | Silence evidence required to enter endpoint-pending state |
| `endpointSilenceSamples` | `11,200 samples` (**700 ms**) | Silence accumulation required to emit after a speech-to-silence transition |
| `resumeSamples` | `1,920 samples` (**120 ms**) | Speech evidence required to resume a pending utterance |
| `ambiguousRescueSamples` | `5,120 samples` (**320 ms**) | Ambiguous evidence required to rescue a pending endpoint |
| `streamVadMinSpeechMs` | `300 ms` | Minimum detected speech in an emitted chunk or stop flush |
| `streamVadMinChunkMs` | `300 ms` | Minimum total audio in an emitted chunk |

On the Adaptive **Evidence source** path selected before session start (continuous-buffer streams excluded), the client delivers every converted sample exactly once in source order: silence is retained and sent regardless of trim or filtering settings, and no shedding, protected-span reconstruction, or stop trim removes audio. A detected pause cut is deferred rather than emitted immediately: it is flushed through the pause when the next speech onset is confirmed or at stop. False starts keep the armed cut, below-minimum utterances are merged, and minima never veto stop or the cap. Uninterrupted speech or silence is bounded at `maximumDiskRecoveryChunkSamples` (60 s, 960,000 samples); a due natural cut within the cap is preferred, otherwise the cut is forced at the cap and overflow is retained exactly. If the model cannot load or fails, only boundary detection falls back to DSP with the DSP detection settings; delivery is unchanged. The DSP **Detection** mode, standalone Silero, and DSP modes keep their existing chunking behavior. No server or protocol change is required.

The chunking semantics described here do not change the wire format or protocol.

The app's Streaming settings also include **VAD silence filtering** (default off)
and **Pre-roll before speech** (default **500 ms**, adjustable from **0–1000 ms**
in **50 ms** steps). The keyboard settings panel exposes the filtering toggle;
the pre-roll slider is app-only. When enabled, the recorder filters the
retained gap between chunks to the configured pre-roll before detected speech
plus any speech-evident spans; pauses within an open chunk remain untouched.
Speech-less terminal remainders are suppressed at stop, and filtered spans are
excluded from stop-time disk recovery. Both values are stored in the App Group
and snapshotted when a dictation session starts, so changes take effect next
dictation session.

There is **no maximum chunk length** and no forced-finalization timer based on
chunk duration. Unbounded continuous speech therefore produces one unbounded
chunk; clients must treat chunk size as unbounded.

Telemetry retains the existing `maxChunkMs`, `splitSearchWindowMs`, and
`minSilenceAtSplitMs` configuration keys for capture compatibility, with the
numeric value `0` indicating that no duration cap or split search is active.
These metadata values do not limit the live audio payload.

---

## 8. Failure and retry

Connection attempts continue throughout the streaming session. While recording,
on Chunked, queued chunk sends retry without a fixed attempt limit, using the
client's backoff between attempts. A dead active transport gets one bounded
reconnect per session; if it fails, the existing terminal-failure path
preserves the `.stream.wav` for saved-audio retry.

On Stream, no replacement socket resumes the recording after an audio frame was
attempted. An ambiguous send, a lost connection after audio, a backlog overflow,
a busy `1013` close, or a failed drain ends the stream as a failure. The
recording is then recovered as a whole from the retained WAV. Stream never
produces a suffix-only final.

A refused or failed Stream route ends that Stream session. Stream does not switch
to `/chunked`, and Chunked does not switch to `/stream`; each mode's retry stays
on its own route.

If streaming cannot complete, the continuous WAV recording is preserved for a
later retry. The user-facing failure messages are:

- `Server unreachable — recording preserved for retry` when no streaming
  connection becomes available;
- `stream send failed — recording preserved for retry` when a connection exists
  but queued audio cannot be completed.

The **25-second** application keepalive PING runs in addition to the
**5-second** liveness PING described in §5. The WebSocket connection-setup budget is
`streamWsConnectTimeout`, **32.0 seconds**; Protocol v2 ACK negotiation shares
that budget.

HTTP 401 responses are non-retryable. The app surfaces them as
`WhisperError.unauthorized` with an API-key error; the keyboard's job-poll path
shows a prompt terminal API-key error rather than treating the response as a
timeout.

---

## 9. Deployment-specific behavior

The following are properties of a particular server deployment, not assumptions
made by the Ritoras client contract:

- ASR engine and model choice;
- server-side VAD, segmentation, silence trimming, and other preprocessing;
- cross-chunk context behavior;
- supported languages and the interpretation of the optional `language` field;
- whether authentication enforcement is enabled and which key value is valid
  (the header format is specified in §3);
- accepted batch audio formats and server-side audio decoding;
- normalization, punctuation, substitutions, casing, and other result
  post-processing;
- performance, latency, concurrency, and resource behavior.
