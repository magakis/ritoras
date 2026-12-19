import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  STREAM_PARTIAL_MODES,
  StreamPartialAccumulator,
  consumeStreamFrame,
  liveRoutePathForMode,
} from '../lib/unified-transcript-accumulator.mjs';

const { chunked, continuousDeltas } = STREAM_PARTIAL_MODES;

describe('/stream chunked partial accumulation', () => {
  it('joins partials with a single space and always publishes', () => {
    const accumulator = new StreamPartialAccumulator(chunked);

    assert.equal(accumulator.consume('hello'), true);
    assert.equal(accumulator.text, 'hello');
    assert.equal(accumulator.consume('world'), true);
    assert.equal(accumulator.text, 'hello world');
  });

  it('keeps the Chunked join rule exactly, including empty partials', () => {
    const accumulator = new StreamPartialAccumulator(chunked);

    accumulator.consume('a');
    assert.equal(accumulator.consume(''), true);
    assert.equal(accumulator.text, 'a ');
    accumulator.consume('b');
    assert.equal(accumulator.text, 'a  b');
  });
});

describe('/stream continuous delta accumulation', () => {
  it('accumulates ID-less nonempty deltas', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    assert.equal(accumulator.consume('hello'), true);
    assert.equal(accumulator.consume('world'), true);
    assert.equal(accumulator.text, 'hello world');
  });

  it('skips empty and whitespace-only deltas without publishing', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    accumulator.consume('hello');
    assert.equal(accumulator.consume(''), false);
    assert.equal(accumulator.consume('   \n\t'), false);
    assert.equal(accumulator.text, 'hello');
  });

  it('does not duplicate text across multiple empty ACKs', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    accumulator.consume('hi');
    for (let index = 0; index < 3; index += 1) {
      assert.equal(accumulator.consume(''), false);
    }
    assert.equal(accumulator.text, 'hi');
  });

  it('keeps repeated legitimate text', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    accumulator.consume('no');
    accumulator.consume('no');
    assert.equal(accumulator.text, 'no no');
  });

  it('trims each nonempty delta before joining', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    accumulator.consume(' hello ');
    accumulator.consume(' world');
    assert.equal(accumulator.text, 'hello world');
  });
});

describe('/stream frame handling', () => {
  it('reports an ID-bearing empty ACK as a chunk result without changing the text', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    accumulator.consume('hello');
    assert.deepEqual(
      consumeStreamFrame(accumulator, { type: 'partial', transcription: '', chunk_id: 4 }),
      { chunkResult: { id: 4, kind: 'partial', text: '' }, publish: null, final: null },
    );
    assert.equal(accumulator.text, 'hello');
  });

  it('reports no chunk result for an ID-less partial, but still accumulates it', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    assert.deepEqual(
      consumeStreamFrame(accumulator, { type: 'partial', transcription: 'hello' }),
      { chunkResult: null, publish: 'hello', final: null },
    );
  });

  it('never merges the final transcript into partial text', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    consumeStreamFrame(accumulator, { type: 'partial', transcription: 'a' });
    consumeStreamFrame(accumulator, { type: 'partial', transcription: 'b' });
    assert.deepEqual(
      consumeStreamFrame(accumulator, { type: 'final', transcription: 'a b.' }),
      { chunkResult: null, publish: null, final: 'a b.' },
    );
    assert.equal(accumulator.text, 'a b');
  });

  it('returns the final transcript when no partials arrived', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    assert.deepEqual(
      consumeStreamFrame(accumulator, { type: 'final', transcription: 'only final', chunk_id: 2 }),
      { chunkResult: { id: 2, kind: 'final', text: 'only final' }, publish: null, final: 'only final' },
    );
    assert.equal(accumulator.text, '');
  });
});

describe('/stream accumulator validation', () => {
  it('rejects an unknown mode', () => {
    assert.throws(() => new StreamPartialAccumulator('interim'), TypeError);
  });

  it('rejects a non-string partial', () => {
    const accumulator = new StreamPartialAccumulator(continuousDeltas);

    assert.throws(() => accumulator.consume(null), TypeError);
  });

  it('rejects an unsupported frame type', () => {
    const accumulator = new StreamPartialAccumulator(chunked);

    assert.throws(() => consumeStreamFrame(accumulator, { type: 'interim' }), TypeError);
  });

  it('rejects a negative or fractional chunk ID', () => {
    const accumulator = new StreamPartialAccumulator(chunked);

    assert.throws(
      () => consumeStreamFrame(accumulator, { type: 'partial', transcription: 'x', chunk_id: -1 }),
      TypeError,
    );
    assert.throws(
      () => consumeStreamFrame(accumulator, { type: 'partial', transcription: 'x', chunk_id: 1.5 }),
      TypeError,
    );
  });
});

describe('live route selection', () => {
  it('routes Chunked (stream) to /chunked', () => {
    assert.equal(liveRoutePathForMode('stream'), '/chunked');
  });

  it('routes Stream (unifiedStream) to /stream', () => {
    assert.equal(liveRoutePathForMode('unifiedStream'), '/stream');
  });

  it('opens no socket for batch', () => {
    assert.equal(liveRoutePathForMode('batch'), null);
  });

  it('rejects an unknown mode without falling back to a route', () => {
    assert.throws(() => liveRoutePathForMode('interim'), TypeError);
  });
});
