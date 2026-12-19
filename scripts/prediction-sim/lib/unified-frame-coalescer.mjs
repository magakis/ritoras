// Pure-logic JS mirror of shared/UnifiedFrameCoalescer.swift, including
// UnifiedFrameSession (numbered output, finish-once, abort, sticky rejection).

export const UNIFIED_FRAME_SAMPLE_COUNT = 8_960;
export const UNIFIED_FRAME_MAX_QUEUED_FRAMES = 64;
const UNIFIED_FRAME_ID_LIMIT = 2 ** 32;

export class UnifiedFrameCoalescer {
  #pendingSamples = [];

  append(samples) {
    const frames = [];
    let sampleIndex = 0;

    while (sampleIndex < samples.length) {
      const availableFrameSamples = UNIFIED_FRAME_SAMPLE_COUNT
        - this.#pendingSamples.length;
      const samplesToAppend = Math.min(availableFrameSamples, samples.length - sampleIndex);
      const endIndex = sampleIndex + samplesToAppend;
      for (; sampleIndex < endIndex; sampleIndex += 1) {
        this.#pendingSamples.push(samples[sampleIndex]);
      }

      if (this.#pendingSamples.length === UNIFIED_FRAME_SAMPLE_COUNT) {
        frames.push(this.#pendingSamples);
        this.#pendingSamples = [];
      }
    }
    return frames;
  }

  flush() {
    if (this.#pendingSamples.length === 0) return null;
    const remainder = this.#pendingSamples;
    this.#pendingSamples = [];
    return remainder;
  }
}

// Mirrors Swift UnifiedFrameSession. Outcomes are either
// { type: 'frames', frames: [{ id, samples }] } or { type: 'rejected', reason }.
// Reasons: 'queueOverflow' | 'frameIDsExhausted' | 'finished' | 'aborted'.
export class UnifiedFrameSession {
  #coalescer = new UnifiedFrameCoalescer();
  #phase = 'open';
  #failure = null;
  #nextFrameID;

  constructor({ firstFrameID = 1 } = {}) {
    this.#nextFrameID = firstFrameID;
  }

  append(samples, queuedFrameCount) {
    const rejection = this.#openRejection();
    if (rejection) return rejected(rejection);
    return this.#numberFrames(this.#coalescer.append(samples), queuedFrameCount);
  }

  finish(queuedFrameCount) {
    if (this.#phase === 'finished') return frames([]);
    const rejection = this.#openRejection();
    if (rejection) return rejected(rejection);
    const remainder = this.#coalescer.flush();
    this.#phase = 'finished';
    return this.#numberFrames(remainder ? [remainder] : [], queuedFrameCount);
  }

  abort() {
    this.#coalescer.flush();
    if (this.#phase === 'open') this.#phase = 'aborted';
  }

  #openRejection() {
    switch (this.#phase) {
      case 'open':
        return null;
      case 'finished':
        return 'finished';
      case 'aborted':
        return 'aborted';
      case 'failed':
        return this.#failure;
      default:
        throw new Error(`Unknown phase: ${this.#phase}`);
    }
  }

  #numberFrames(sampleFrames, queuedFrameCount) {
    if (sampleFrames.length === 0) return frames([]);
    const idsRemaining = UNIFIED_FRAME_ID_LIMIT - this.#nextFrameID;
    if (sampleFrames.length > idsRemaining) return this.#fail('frameIDsExhausted');
    if (queuedFrameCount + sampleFrames.length > UNIFIED_FRAME_MAX_QUEUED_FRAMES) {
      return this.#fail('queueOverflow');
    }
    const numbered = sampleFrames.map((samples) => {
      const frame = { id: this.#nextFrameID, samples };
      this.#nextFrameID += 1;
      return frame;
    });
    return frames(numbered);
  }

  #fail(reason) {
    this.#phase = 'failed';
    this.#failure = reason;
    return rejected(reason);
  }
}

function frames(numbered) {
  return { type: 'frames', frames: numbered };
}

function rejected(reason) {
  return { type: 'rejected', reason };
}
