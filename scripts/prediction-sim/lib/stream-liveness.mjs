// Pure-logic JS mirror of WhisperStreamClient.StreamLivenessEvaluator.

import {
  STREAM_HEALTH_CHECK_INTERVAL_SECONDS,
  STREAM_MAX_MISSED_PONGS,
  STREAM_POST_END_SILENCE_WINDOW_SECONDS,
} from './transcription-timeouts.mjs';

export const STREAM_UPLOAD_WINDOW_MINIMUM_BYTES = 1_000_000;
export const STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS = 30;

export class StreamLivenessEvaluator {
  // Pre-END evidence: connect, partial, CONFIG_ACK, or PONG.
  #lastActivityAt = Number.NEGATIVE_INFINITY;
  #lastActivityKind = 'connected';
  // Post-END progress: any partial (including chunk ACKs) or CONFIG_ACK. Recorded before
  // and after END; only consulted for evidence after END.
  #lastProgressAt = null;
  #lastProgressKind = 'partial';
  #lastPongAt = Number.NEGATIVE_INFINITY;
  #lastFinalAt = null;
  #endSentAt = null;
  #receivedFinal = false;
  #uploadWindowOpenedAt = null;
  // A lapse cannot be renewed by sends alone; tier-appropriate evidence clears this.
  #uploadWindowReopenBlocked = false;
  // Cumulative pause credit and the portion already preceding current evidence.
  #completedUploadPauseSeconds = 0;
  #uploadPauseCreditAtEvidence = 0;

  markConnected({ at }) {
    this.#lastActivityAt = at;
    this.#lastActivityKind = 'connected';
    this.#uploadPauseCreditAtEvidence = this.#completedUploadPauseSeconds;
  }

  frameEnqueued({
    bytes,
    at,
    minimumBytes = STREAM_UPLOAD_WINDOW_MINIMUM_BYTES,
    maxAge = STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS,
  }) {
    const events = this.#expireUploadWindowIfNeeded({ at, maxAge });
    if (bytes >= minimumBytes
        && this.#uploadWindowOpenedAt === null
        && !this.#uploadWindowReopenBlocked
        && !this.#receivedFinal) {
      this.#uploadWindowOpenedAt = at;
      events.opened = true;
    }
    return events;
  }

  markEndSent({ at, maxAge = STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS }) {
    const events = this.#expireUploadWindowIfNeeded({ at, maxAge });
    if (this.#endSentAt === null) {
      this.#endSentAt = at;
      this.#uploadPauseCreditAtEvidence = this.#completedUploadPauseSeconds;
    }
    return events;
  }

  // A received partial, including a per-chunk ACK. Counts as liveness before and after END.
  partialReceived({ at, maxAge = STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS }) {
    return this.#recordProgress({ at, kind: 'partial', maxAge });
  }

  // A received CONFIG_ACK. Counts as liveness before and after END, like a PONG.
  configAckReceived({ at, maxAge = STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS }) {
    return this.#recordProgress({ at, kind: 'configAck', maxAge });
  }

  // Shared path for partials and CONFIG_ACK. Closes the upload window against the evidence
  // that preceded this event, then records this event as the new evidence. The close must
  // run before the evidence update.
  #recordProgress({ at, kind, maxAge }) {
    const events = this.#expireUploadWindowIfNeeded({ at, maxAge });
    events.closed = this.#closeUploadWindow({ at, maxAge });
    this.#lastProgressAt = at;
    this.#lastProgressKind = kind;
    if (this.#endSentAt === null) {
      this.#lastActivityAt = at;
      this.#lastActivityKind = kind;
    }
    this.#uploadPauseCreditAtEvidence = this.#completedUploadPauseSeconds;
    this.#uploadWindowReopenBlocked = false;
    return events;
  }

  pongReceived({ at, maxAge = STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS }) {
    const events = this.#expireUploadWindowIfNeeded({ at, maxAge });
    events.closed = this.#closeUploadWindow({ at, maxAge });
    this.#lastPongAt = at;
    this.#lastActivityAt = at;
    this.#lastActivityKind = 'pong';
    this.#uploadPauseCreditAtEvidence = this.#completedUploadPauseSeconds;
    this.#uploadWindowReopenBlocked = false;
    return events;
  }

  finalReceived({ at, maxAge = STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS }) {
    const events = this.#expireUploadWindowIfNeeded({ at, maxAge });
    this.#receivedFinal = true;
    if (this.#endSentAt !== null) {
      events.closed = this.#closeUploadWindow({ at, maxAge });
      this.#uploadWindowReopenBlocked = false;
    }
    this.#lastFinalAt = at;
    this.#uploadPauseCreditAtEvidence = this.#completedUploadPauseSeconds;
    return events;
  }

  // Silence threshold: `interval * maxMissedPongs` while recording (pre-END), and
  // `postEndSilenceWindow` after END. Any qualifying evidence resets the clock.
  evaluate({
    at,
    interval = STREAM_HEALTH_CHECK_INTERVAL_SECONDS,
    maxMissedPongs = STREAM_MAX_MISSED_PONGS,
    postEndSilenceWindow = STREAM_POST_END_SILENCE_WINDOW_SECONDS,
    maxUploadWindowAge = STREAM_UPLOAD_WINDOW_MAX_AGE_SECONDS,
  }) {
    const windowEvents = this.#expireUploadWindowIfNeeded({ at, maxAge: maxUploadWindowAge });
    const evidence = this.#currentEvidence();
    const currentUploadPauseSeconds = this.#currentUploadPauseSeconds({
      at,
      evidenceAt: evidence.at,
      maxAge: maxUploadWindowAge,
    });
    const secondsSinceEvidence = Math.max(
      0,
      at - evidence.at
        - (this.#completedUploadPauseSeconds - this.#uploadPauseCreditAtEvidence)
        - currentUploadPauseSeconds,
    );
    const silenceThreshold = this.#endSentAt !== null
      ? postEndSilenceWindow
      : interval * maxMissedPongs;

    return {
      endSent: this.#endSentAt !== null,
      receivedFinal: this.#receivedFinal,
      secondsSinceEvidence,
      shouldTimeout: !this.#receivedFinal && secondsSinceEvidence >= silenceThreshold,
      windowOpen: this.#uploadWindowOpenedAt !== null,
      windowEvents,
      lastEvidenceKind: evidence.kind,
    };
  }

  // The evidence that resets the silence clock. Before END: last connect, partial,
  // CONFIG_ACK, or PONG. After END: the newest of END, PONG, final, or progress.
  // Ties keep the earlier candidate in that order.
  #currentEvidence() {
    if (this.#endSentAt === null) {
      return { at: this.#lastActivityAt, kind: this.#lastActivityKind };
    }
    let best = { at: this.#endSentAt, kind: 'end' };
    if (this.#lastPongAt > best.at) {
      best = { at: this.#lastPongAt, kind: 'pong' };
    }
    if (this.#lastFinalAt !== null && this.#lastFinalAt > best.at) {
      best = { at: this.#lastFinalAt, kind: 'finalResult' };
    }
    if (this.#lastProgressAt !== null && this.#lastProgressAt > best.at) {
      best = { at: this.#lastProgressAt, kind: this.#lastProgressKind };
    }
    return best;
  }

  #closeUploadWindow({ at, maxAge }) {
    if (this.#uploadWindowOpenedAt === null) return false;

    const pausedUntil = Math.min(at, this.#uploadWindowOpenedAt + maxAge);
    const pausedFrom = Math.max(this.#uploadWindowOpenedAt, this.#currentEvidence().at);
    if (pausedUntil > pausedFrom) {
      this.#completedUploadPauseSeconds += pausedUntil - pausedFrom;
    }
    this.#uploadWindowOpenedAt = null;
    return true;
  }

  #expireUploadWindowIfNeeded({ at, maxAge }) {
    const events = { opened: false, closed: false, lapsed: false };
    if (this.#uploadWindowOpenedAt === null) return events;

    const deadline = this.#uploadWindowOpenedAt + maxAge;
    if (at < deadline) return events;

    const pausedFrom = Math.max(this.#uploadWindowOpenedAt, this.#currentEvidence().at);
    if (deadline > pausedFrom) {
      this.#completedUploadPauseSeconds += deadline - pausedFrom;
    }
    this.#uploadWindowOpenedAt = null;
    this.#uploadWindowReopenBlocked = true;
    events.lapsed = true;
    return events;
  }

  #currentUploadPauseSeconds({ at, evidenceAt, maxAge }) {
    if (this.#uploadWindowOpenedAt === null) return 0;

    const pausedFrom = Math.max(this.#uploadWindowOpenedAt, evidenceAt);
    const pausedUntil = Math.min(at, this.#uploadWindowOpenedAt + maxAge);
    return Math.max(0, pausedUntil - pausedFrom);
  }
}
