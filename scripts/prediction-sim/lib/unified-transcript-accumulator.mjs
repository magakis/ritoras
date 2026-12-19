// Pure-logic JS mirror of the live-socket rules in
// shared/WhisperStreamClient.swift (route selection, StreamPartialAccumulator,
// and the receive loop's partial/final handling).
//
// Partials build the live display text. The final transcript is returned
// separately and is never merged into the partial text.

export const STREAM_PARTIAL_MODES = Object.freeze({
  chunked: 'chunked',
  continuousDeltas: 'continuousDeltas',
});

// Mirrors WhisperStreamClient.routePath(for:). Chunked (`stream`) uses
// `/chunked`; Stream (`unifiedStream`) uses `/stream`; batch opens no socket.
export function liveRoutePathForMode(mode) {
  switch (mode) {
    case 'stream':
      return '/chunked';
    case 'unifiedStream':
      return '/stream';
    case 'batch':
      return null;
    default:
      throw new TypeError(`Unknown dictation mode: ${mode}`);
  }
}

export class StreamPartialAccumulator {
  #mode;
  #text = '';

  constructor(mode) {
    if (mode !== STREAM_PARTIAL_MODES.chunked && mode !== STREAM_PARTIAL_MODES.continuousDeltas) {
      throw new TypeError(`Unknown partial mode: ${mode}`);
    }
    this.#mode = mode;
  }

  get text() {
    return this.#text;
  }

  // Returns true when the display text should be published.
  consume(partial) {
    if (typeof partial !== 'string') {
      throw new TypeError('partial must be a string.');
    }

    if (this.#mode === STREAM_PARTIAL_MODES.chunked) {
      this.#text = this.#text === '' ? partial : `${this.#text} ${partial}`;
      return true;
    }

    const delta = partial.trim();
    if (delta === '') return false;
    this.#text = this.#text === '' ? delta : `${this.#text} ${delta}`;
    return true;
  }
}

// Mirrors one /stream frame as the receive loop handles it.
// Partial: folds into the display text and reports the chunk result when the
// frame carries an ID (even for empty ACKs). Final: reports the chunk result
// when it carries an ID and returns the transcript without merging it.
export function consumeStreamFrame(accumulator, frame) {
  switch (frame?.type) {
    case 'partial': {
      const chunkResult = chunkResultOf(frame, 'partial');
      const publish = accumulator.consume(frame.transcription) ? accumulator.text : null;
      return { chunkResult, publish, final: null };
    }
    case 'final':
      return {
        chunkResult: chunkResultOf(frame, 'final'),
        publish: null,
        final: frame.transcription,
      };
    default:
      throw new TypeError(`Unsupported /stream frame type: ${frame?.type}`);
  }
}

function chunkResultOf(frame, kind) {
  if (typeof frame.transcription !== 'string') {
    throw new TypeError('transcription must be a string.');
  }
  if (frame.chunk_id === undefined || frame.chunk_id === null) return null;
  if (!Number.isInteger(frame.chunk_id) || frame.chunk_id < 0) {
    throw new TypeError('chunk_id must be a non-negative integer.');
  }
  return { id: frame.chunk_id, kind, text: frame.transcription };
}
