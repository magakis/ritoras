import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { latestDictationDecision } from '../lib/latest-dictation-policy.mjs';

const a = { id: '00000000-0000-0000-0000-000000000001', startedAt: 1, recording: 'nonempty' };
const b = { id: '00000000-0000-0000-0000-000000000002', startedAt: 2, recording: 'nonempty' };

describe('latest finalized dictation', () => {
  it('accepts a first nonempty terminal recording even when transcription fails', () => {
    assert.equal(latestDictationDecision(null, { ...a, outcome: 'transcriptionError' }), 'committed');
  });

  it('orders by original start, not terminal callback or UUID', () => {
    assert.equal(latestDictationDecision(a, { ...b, endedAt: 3 }), 'committed');
    assert.equal(latestDictationDecision(b, { ...a, endedAt: 4 }), 'superseded');
    assert.equal(latestDictationDecision(b, { ...a, startedAt: 3 }), 'committed');
  });

  it('breaks start-time ties by full UUID in either callback order', () => {
    const tied = { ...b, startedAt: a.startedAt };
    assert.equal(latestDictationDecision(a, tied), 'committed');
    assert.equal(latestDictationDecision(tied, a), 'superseded');
  });

  it('only enriches the still-current ID', () => {
    assert.equal(latestDictationDecision(a, { ...a, startedAt: 0 }), 'enriched');
    assert.equal(latestDictationDecision(b, a), 'superseded');
  });

  it('does not replace the pointer for cancelled, empty, or failed writes', () => {
    assert.equal(latestDictationDecision(a, { ...b, recording: 'cancelled' }), 'discarded');
    assert.equal(latestDictationDecision(a, { ...b, recording: 'empty' }), 'discarded');
    assert.equal(latestDictationDecision(a, { ...b, writeFailed: true }), 'writeFailed');
    assert.equal(latestDictationDecision(a, { ...a, writeFailed: true }), 'writeFailed');
  });
});
