import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  configMessage,
  decisionForServerMessage,
  initialMode,
  shouldSendConfig,
  STREAM_AUDIO_FORMAT,
  STREAM_AUDIO_MODE,
  STREAM_NEGOTIATION_DECISION,
  timeoutDecision,
} from '../lib/stream-format-negotiation.mjs';

describe('stream format negotiation', () => {
  it('sends an AAC CONFIG with only audio negotiation fields', () => {
    assert.strictEqual(
      configMessage(16_000),
      '{"type":"CONFIG","format":"aac-m4a","sampleRate":16000,"channels":1,"bitrate":64000,"protocol":2}',
    );
  });

  it('declares the configured 48 kHz source rate and rejects unsupported rates', () => {
    assert.deepStrictEqual(JSON.parse(configMessage(48_000)), {
      type: 'CONFIG',
      format: STREAM_AUDIO_FORMAT.AAC_M4A,
      sampleRate: 48_000,
      channels: 1,
      bitrate: 64_000,
      protocol: 2,
    });
    assert.strictEqual(configMessage(44_100), null);
  });

  it('starts in Float32 without CONFIG when AAC is off or the session is legacy-pinned', () => {
    for (const [aacEnabled, legacyPinned] of [[false, false], [true, true], [false, true]]) {
      const configSent = shouldSendConfig(aacEnabled, legacyPinned);
      assert.strictEqual(configSent, false);
      assert.strictEqual(initialMode(configSent), STREAM_AUDIO_MODE.FLOAT32_PCM);
    }
    const configSent = shouldSendConfig(true, false);
    assert.strictEqual(configSent, true);
    assert.strictEqual(initialMode(configSent), null);
  });

  it('accepts only a matching v2 AAC CONFIG_ACK', () => {
    assert.deepStrictEqual(
      decisionForServerMessage('{"type":"CONFIG_ACK","format":"aac-m4a","protocol":2}'),
      { kind: STREAM_NEGOTIATION_DECISION.SELECT, mode: STREAM_AUDIO_MODE.AAC_M4A },
    );
    assert.deepStrictEqual(
      decisionForServerMessage('{"type":"CONFIG_ACK","format":"f32le","protocol":2}'),
      { kind: STREAM_NEGOTIATION_DECISION.WAIT },
    );
    assert.deepStrictEqual(
      decisionForServerMessage('{"type":"CONFIG_ACK","format":"aac-m4a","protocol":1}'),
      { kind: STREAM_NEGOTIATION_DECISION.WAIT },
    );
  });

  it('ignores extra legacy cleanup fields on an otherwise matching AAC ACK', () => {
    assert.deepStrictEqual(
      decisionForServerMessage('{"type":"CONFIG_ACK","format":"aac-m4a","protocol":2,"cleanup_context":"email"}'),
      { kind: STREAM_NEGOTIATION_DECISION.SELECT, mode: STREAM_AUDIO_MODE.AAC_M4A },
    );
  });

  it('waits for mismatched or incomplete CONFIG_ACK fields', () => {
    for (const text of [
      '{"type":"CONFIG_ACK","format":"pcm16","protocol":2}',
      '{"type":"CONFIG_ACK","format":"f32le","protocol":1}',
      '{"type":"CONFIG_ACK","protocol":2}',
      '{"type":"CONFIG_ACK","format":"aac-m4a"}',
    ]) {
      assert.deepStrictEqual(
        decisionForServerMessage(text),
        { kind: STREAM_NEGOTIATION_DECISION.WAIT },
      );
    }
  });

  it('falls back in place and pins the session on server error frames', () => {
    const errorDecision = decisionForServerMessage(
      '{"type":"error","message":"unsupported format"}',
      true,
    );
    assert.deepStrictEqual(
      errorDecision,
      {
        kind: STREAM_NEGOTIATION_DECISION.FALLBACK_IN_PLACE_AND_PIN_LEGACY,
        mode: STREAM_AUDIO_MODE.FLOAT32_PCM,
        pinsSessionLegacy: true,
      },
    );
    assert.strictEqual(
      shouldSendConfig(true, errorDecision.pinsSessionLegacy),
      false,
    );
  });

  it('closes and pins legacy when the ACK is late after the server has accepted AAC', () => {
    const serverCommittedMode = STREAM_AUDIO_FORMAT.AAC_M4A;
    const lateAckDecision = decisionForServerMessage(
      '{"type":"CONFIG_ACK","format":"aac-m4a","protocol":2}',
      true,
    );

    assert.strictEqual(serverCommittedMode, STREAM_AUDIO_FORMAT.AAC_M4A);
    assert.deepStrictEqual(lateAckDecision, timeoutDecision());
    assert.strictEqual(
      lateAckDecision.kind,
      STREAM_NEGOTIATION_DECISION.CLOSE_CONNECTION_AND_PIN_LEGACY,
    );
    assert.strictEqual(lateAckDecision.pinsSessionLegacy, true);
    assert.strictEqual(Object.hasOwn(lateAckDecision, 'mode'), false);
    assert.strictEqual(
      shouldSendConfig(true, lateAckDecision.pinsSessionLegacy),
      false,
    );
    assert.notStrictEqual(
      lateAckDecision.kind,
      STREAM_NEGOTIATION_DECISION.FALLBACK_IN_PLACE_AND_PIN_LEGACY,
    );
  });

  it('keeps waiting for other messages before the negotiation deadline', () => {
    assert.deepStrictEqual(
      decisionForServerMessage('{"type":"PONG"}'),
      { kind: STREAM_NEGOTIATION_DECISION.WAIT },
    );
    assert.deepStrictEqual(
      decisionForServerMessage('not-json'),
      { kind: STREAM_NEGOTIATION_DECISION.WAIT },
    );
  });
});
