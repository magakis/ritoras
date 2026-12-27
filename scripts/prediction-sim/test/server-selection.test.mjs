import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
  ServerSelectionState,
  StreamConnectionWalkState,
  buildStreamConnectCandidates,
  effectiveServerProbeRoundDeadline,
  selectServer,
} from '../lib/server-selection.mjs';

function outcome(
  server,
  configuredIndex,
  statusCode,
  modelLoaded,
  roundTripTimeMilliseconds,
  completion = 'response',
) {
  return {
    server,
    configuredIndex,
    statusCode,
    modelLoaded,
    roundTripTimeMilliseconds,
    completion,
  };
}

describe('WhisperClient server selection ranking (JS port)', () => {
  it('selects the same winner regardless of probe completion order', () => {
    const configuredOutcomes = [
      outcome('server-a', 0, 200, true, 24),
      outcome('server-b', 1, 200, true, 8),
      outcome('server-c', 2, 200, true, 17),
    ];

    for (const completionOrder of [
      configuredOutcomes,
      [configuredOutcomes[2], configuredOutcomes[0], configuredOutcomes[1]],
      [configuredOutcomes[1], configuredOutcomes[2], configuredOutcomes[0]],
    ]) {
      assert.strictEqual(selectServer(completionOrder).server, 'server-b');
    }
  });

  it('ranks any authenticated 2xx above 401 and 403 responses', () => {
    const selected = selectServer([
      outcome('unauthorized', 0, 401, true, 1),
      outcome('forbidden', 1, 403, true, 2),
      outcome('accepted', 2, 200, false, 200),
    ]);

    assert.strictEqual(selected.server, 'accepted');
  });

  it('prefers a warm 2xx server over a faster cold 2xx server', () => {
    const selected = selectServer([
      outcome('cold', 0, 200, false, 1),
      outcome('warm', 1, 200, true, 100),
    ]);

    assert.strictEqual(selected.server, 'warm');
  });

  it('prefers lower RTT among equally warm authenticated servers', () => {
    const selected = selectServer([
      outcome('slow', 0, 200, true, 35),
      outcome('fast', 1, 200, true, 9),
    ]);

    assert.strictEqual(selected.server, 'fast');
  });

  it('uses configured list index as the final tie-break', () => {
    const selected = selectServer([
      outcome('later', 3, 200, true, 12),
      outcome('earlier', 1, 200, true, 12),
    ]);

    assert.strictEqual(selected.server, 'earlier');
  });

  it('returns null when no server returns an authenticated 2xx response', () => {
    const selected = selectServer([
      outcome('timed-out-first', 0, null, null, 3000),
      outcome('unauthorized-second', 1, 401, null, 10),
      outcome('forbidden-third', 2, 403, null, 5),
    ]);

    assert.strictEqual(selected, null);
  });

  it('does not select an unreachable first candidate over a later responder', () => {
    const selected = selectServer([
      outcome('timed-out-first', 0, null, null, 3000),
      outcome('responding-second', 1, 200, false, 40),
    ]);

    assert.strictEqual(selected.server, 'responding-second');
  });

  it('returns null when every probe has no HTTP response', () => {
    const selected = selectServer([
      outcome('timeout-a', 0, null, null, 3000),
      outcome('timeout-b', 1, null, null, 3000),
    ]);

    assert.strictEqual(selected, null);
  });

  it('excludes a round-deadline cutoff from ranking without counting a breaker failure', () => {
    const state = new ServerSelectionState();
    const result = state.completeRound({
      servers: ['fast-server', 'slow-server', 'cut-off-server'],
      outcomes: [
        outcome('fast-server', 0, 200, true, 30),
        outcome('slow-server', 1, 200, true, 750),
        outcome('cut-off-server', 2, null, null, 750, 'roundDeadlineCutoff'),
      ],
      deadlineMilliseconds: 500,
      now: 10_000,
    });

    assert.strictEqual(result.selection.server, 'fast-server');
    assert.deepStrictEqual(
      state.persistedRanking.entries.map(entry => entry.server),
      ['fast-server', 'slow-server', 'cut-off-server'],
    );
    assert.strictEqual(state.breakerState('slow-server').consecutiveFailures, 0);
    assert.strictEqual(state.breakerState('slow-server').openUntil, null);
    assert.strictEqual(state.breakerState('cut-off-server').consecutiveFailures, 0);
  });

  it('cuts off a transport failure at the exact deadline but retains a boundary response', () => {
    const state = new ServerSelectionState({
      failureThreshold: 1,
      cooldownMilliseconds: 1_000,
    });
    const result = state.completeRound({
      servers: ['boundary-response', 'boundary-failure'],
      outcomes: [
        outcome('boundary-response', 0, 200, true, 500),
        outcome('boundary-failure', 1, null, null, 500, 'transportFailure'),
      ],
      deadlineMilliseconds: 500,
      now: 10_000,
    });

    assert.strictEqual(result.selection.server, 'boundary-response');
    assert.strictEqual(state.breakerState('boundary-response').consecutiveFailures, 0);
    assert.strictEqual(state.breakerState('boundary-failure').consecutiveFailures, 0);
    assert.strictEqual(state.breakerState('boundary-failure').openUntil, null);
  });

  it('counts genuine transport failures and enforces cooldown and half-open transitions', () => {
    const state = new ServerSelectionState({
      failureThreshold: 3,
      cooldownMilliseconds: 1_000,
    });

    for (const now of [0, 100, 200]) {
      assert.strictEqual(state.beginProbe('optiplex', now).allowed, true);
      state.completeRound({
        servers: ['optiplex'],
        outcomes: [outcome('optiplex', 0, null, null, 50, 'transportFailure')],
        deadlineMilliseconds: 500,
        now,
      });
    }

    assert.strictEqual(state.breakerState('optiplex').consecutiveFailures, 3);
    assert.deepStrictEqual(state.beginProbe('optiplex', 1_199), {
      allowed: false,
      state: 'open',
      openUntil: 1_200,
      pathGeneration: 0,
      targetGeneration: 0,
      claimToken: null,
    });
    assert.strictEqual(state.beginProbe('optiplex', 1_200).state, 'half-open');
    assert.strictEqual(state.beginProbe('optiplex', 1_200).state, 'half-open-in-flight');
    assert.strictEqual(state.recordProbeOutcome('optiplex', 'transportFailure', 1_201), 'reopened');
    assert.strictEqual(state.breakerState('optiplex').openUntil, 2_201);

    assert.strictEqual(state.beginProbe('optiplex', 2_201).state, 'half-open');
    assert.strictEqual(state.recordProbeOutcome('optiplex', 'response', 2_202), 'closed');
    assert.strictEqual(state.breakerState('optiplex').consecutiveFailures, 0);
    assert.strictEqual(state.breakerState('optiplex').openUntil, null);
  });

  it('does not persist a ranking for a cancelled round', () => {
    const state = new ServerSelectionState();
    state.completeRound({
      servers: ['existing-server'],
      outcomes: [outcome('existing-server', 0, 200, true, 20)],
      deadlineMilliseconds: 500,
      now: 1,
    });
    const previousRanking = structuredClone(state.persistedRanking);

    const result = state.completeRound({
      servers: ['cancelled-round-server'],
      outcomes: [outcome('cancelled-round-server', 0, 200, true, 15)],
      deadlineMilliseconds: 500,
      now: 2,
      cancelled: true,
    });

    assert.strictEqual(result.rankingPersisted, false);
    assert.deepStrictEqual(state.persistedRanking, previousRanking);
  });
});

describe('server breaker path generation, claims, and recovery budget', () => {
  it('treats the first path signature as baseline, repeats as noise, and later changes as resets', () => {
    const state = new ServerSelectionState();
    assert.deepStrictEqual(
      state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi', 'wifi'] }),
      { changed: false, baseline: true, reset: false, sessionReset: false },
    );
    assert.deepStrictEqual(
      state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] }),
      { changed: false, baseline: false, reset: false, sessionReset: false },
    );
    assert.deepStrictEqual(
      state.applyPathSignature({ status: 'satisfied', interfaces: ['cellular'] }),
      { changed: true, baseline: false, reset: true, sessionReset: true },
    );
    assert.strictEqual(state.pathGeneration, 1);
    assert.strictEqual(
      state.applyPathSignature({ status: 'satisfied', interfaces: ['cellular'] }).reset,
      false,
    );
    assert.strictEqual(
      state.applyPathSignature({ status: 'unsatisfied', interfaces: ['cellular'] }).reset,
      true,
    );
  });

  it('clears in-memory and persisted breaker state on path reset without clearing ranking', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    const openA = state.beginProbe('server-a', 0);
    state.recordProbeOutcome('server-a', 'transportFailure', 0, openA);
    const closedB = state.beginProbe('server-b', 0);
    state.completeRound({
      servers: ['server-a', 'server-b'],
      outcomes: [{ ...outcome('server-b', 1, 200, true, 10), admission: closedB }],
      deadlineMilliseconds: 500,
      now: 100,
    });
    assert.ok(Object.keys(state.persistedBreakers).length > 0);
    const rankingBefore = structuredClone(state.persistedRanking);
    assert.ok(rankingBefore);

    const reset = state.applyPathSignature({ status: 'satisfied', interfaces: ['cellular'] });
    assert.strictEqual(reset.reset, true);
    assert.strictEqual(reset.sessionReset, true);
    assert.deepStrictEqual(state.persistedBreakers, {});
    assert.deepStrictEqual(state.persistedRanking, rankingBefore);
    assert.deepStrictEqual(state.breakerState('server-a'), {
      consecutiveFailures: 0,
      openUntil: null,
      halfOpenInFlight: false,
    });
    assert.ok(state.connectionPermit('server-a'));
  });

  it('ignores stale completions after a path reset', () => {
    const state = new ServerSelectionState({ failureThreshold: 3, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    for (const now of [0, 10, 20]) {
      const admission = state.beginProbe('optiplex', now);
      state.recordProbeOutcome('optiplex', 'transportFailure', now, admission);
    }
    assert.strictEqual(state.breakerState('optiplex').openUntil, 1_020);
    const staleAdmission = state.beginProbe('optiplex', 1_020);
    assert.strictEqual(staleAdmission.state, 'half-open');

    state.applyPathSignature({ status: 'satisfied', interfaces: ['cellular'] });
    assert.strictEqual(
      state.recordProbeOutcome('optiplex', 'transportFailure', 1_100, staleAdmission),
      null,
    );
    assert.deepStrictEqual(state.breakerState('optiplex'), {
      consecutiveFailures: 0,
      openUntil: null,
      halfOpenInFlight: false,
    });
    assert.deepStrictEqual(state.persistedBreakers, {});
  });

  it('skips concurrent half-open claims and keeps stale owners from releasing another claim', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    const open = state.beginProbe('optiplex', 0);
    state.recordProbeOutcome('optiplex', 'transportFailure', 0, open);

    const claimA = state.beginProbe('optiplex', 1_000);
    assert.strictEqual(claimA.state, 'half-open');
    const concurrent = state.beginProbe('optiplex', 1_000);
    assert.strictEqual(concurrent.allowed, false);
    assert.strictEqual(concurrent.state, 'half-open-in-flight');

    const streamPermit = state.connectionPermit('optiplex', { ignoringCooldown: true });
    assert.strictEqual(state.recordStreamOutcome(streamPermit, true, 1_010), 'closed');
    assert.strictEqual(
      state.recordProbeOutcome('optiplex', 'transportFailure', 1_020, claimA),
      null,
    );
    assert.strictEqual(state.breakerState('optiplex').openUntil, null);

    const opened = state.beginProbe('optiplex', 1_030);
    state.recordProbeOutcome('optiplex', 'transportFailure', 1_030, opened);
    const claimB = state.beginProbe('optiplex', 2_030);
    assert.strictEqual(claimB.state, 'half-open');
    assert.strictEqual(
      state.recordProbeOutcome('optiplex', 'roundDeadlineCutoff', 2_040, claimA),
      null,
    );
    assert.strictEqual(state.beginProbe('optiplex', 2_040).state, 'half-open-in-flight');
    assert.strictEqual(
      state.recordProbeOutcome('optiplex', 'transportFailure', 2_050, claimB),
      'reopened',
    );
    assert.strictEqual(state.breakerState('optiplex').openUntil, 3_050);
  });

  it('stream outcomes close or retain the target breaker without consuming probe claims', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    const open = state.beginProbe('optiplex', 0);
    state.recordProbeOutcome('optiplex', 'transportFailure', 0, open);
    const claim = state.beginProbe('optiplex', 1_000);
    assert.strictEqual(claim.state, 'half-open');

    const ignoringPermit = state.connectionPermit('optiplex', { ignoringCooldown: true });
    assert.strictEqual(state.recordStreamOutcome(ignoringPermit, false, 1_010), null);
    assert.strictEqual(state.breakerState('optiplex').openUntil, 1_000);
    assert.strictEqual(state.breakerState('optiplex').halfOpenInFlight, true);
    assert.strictEqual(state.beginProbe('optiplex', 1_010).state, 'half-open-in-flight');

    const successPermit = state.connectionPermit('optiplex', { ignoringCooldown: true });
    assert.strictEqual(state.recordStreamOutcome(successPermit, true, 1_020), 'closed');
    assert.strictEqual(state.breakerState('optiplex').openUntil, null);
    assert.strictEqual(
      state.recordProbeOutcome('optiplex', 'transportFailure', 1_030, claim),
      null,
    );
    assert.strictEqual(state.breakerState('optiplex').openUntil, null);

    const closedPermit = state.connectionPermit('optiplex');
    assert.ok(closedPermit);
    assert.strictEqual(state.recordStreamOutcome(closedPermit, false, 1_040), 'opened');
    assert.strictEqual(state.breakerState('optiplex').openUntil, 2_040);
  });

  it('keeps a forced connection closed regardless of probe completion order', () => {
    for (const probeFirst of [false, true]) {
      const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
      state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
      const open = state.beginProbe('optiplex', 0);
      state.recordProbeOutcome('optiplex', 'transportFailure', 0, open);
      const claim = state.beginProbe('optiplex', 1_000);
      const permit = state.connectionPermit('optiplex', { ignoringCooldown: true });
      if (probeFirst) {
        assert.strictEqual(
          state.recordProbeOutcome('optiplex', 'transportFailure', 1_010, claim),
          'reopened',
        );
        assert.strictEqual(state.recordStreamOutcome(permit, true, 1_020), 'closed');
      } else {
        assert.strictEqual(state.recordStreamOutcome(permit, true, 1_010), 'closed');
        assert.strictEqual(
          state.recordProbeOutcome('optiplex', 'transportFailure', 1_020, claim),
          null,
        );
      }
      assert.strictEqual(state.breakerState('optiplex').openUntil, null);
      assert.strictEqual(state.breakerState('optiplex').consecutiveFailures, 0);
    }
  });

  it('releases half-open claims without failure on cancellation and reopens on genuine failure', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    const open = state.beginProbe('optiplex', 0);
    state.recordProbeOutcome('optiplex', 'transportFailure', 0, open);

    const cancelledClaim = state.beginProbe('optiplex', 1_000);
    assert.strictEqual(state.recordProbeOutcome('optiplex', 'cancelled', 1_010, cancelledClaim), null);
    assert.strictEqual(state.breakerState('optiplex').consecutiveFailures, 1);
    assert.strictEqual(state.breakerState('optiplex').openUntil, 1_000);
    assert.strictEqual(state.breakerState('optiplex').halfOpenInFlight, false);

    const freshClaim = state.beginProbe('optiplex', 1_010);
    assert.strictEqual(freshClaim.state, 'half-open');
    assert.strictEqual(
      state.recordProbeOutcome('optiplex', 'transportFailure', 1_020, freshClaim),
      'reopened',
    );
    assert.strictEqual(state.breakerState('optiplex').openUntil, 2_020);
  });

  it('allows 800 ms half-open recovery while excluding the same outcome from normal and mixed rounds', () => {
    assert.strictEqual(effectiveServerProbeRoundDeadline({ admittedKinds: [] }), 500);
    assert.strictEqual(effectiveServerProbeRoundDeadline({ admittedKinds: ['closed'] }), 500);
    assert.strictEqual(
      effectiveServerProbeRoundDeadline({ admittedKinds: ['closed', 'half-open'] }),
      500,
    );
    assert.strictEqual(effectiveServerProbeRoundDeadline({ admittedKinds: ['half-open'] }), 1_500);
    assert.strictEqual(
      effectiveServerProbeRoundDeadline({
        admittedKinds: ['half-open'],
        timeoutMilliseconds: 1_000,
      }),
      1_000,
    );

    const halfOpenState = new ServerSelectionState({
      failureThreshold: 1,
      cooldownMilliseconds: 1_000,
    });
    const initial = halfOpenState.beginProbe('half-open-server', 0);
    halfOpenState.recordProbeOutcome('half-open-server', 'transportFailure', 0, initial);
    const halfOpenAdmission = halfOpenState.beginProbe('half-open-server', 1_000);
    const recovered = halfOpenState.completeRound({
      servers: ['half-open-server'],
      outcomes: [{
        ...outcome('half-open-server', 0, 200, true, 800),
        admission: halfOpenAdmission,
      }],
      admittedKinds: ['half-open'],
      deadlineMilliseconds: 500,
      now: 1_000,
    });
    assert.strictEqual(recovered.selection.server, 'half-open-server');
    assert.strictEqual(recovered.deadlineMilliseconds, 1_500);
    assert.strictEqual(recovered.deadlineExpired, false);
    assert.strictEqual(halfOpenState.breakerState('half-open-server').openUntil, null);
    assert.strictEqual(halfOpenState.breakerState('half-open-server').halfOpenInFlight, false);

    const normalState = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    const normalAdmission = normalState.beginProbe('normal-server', 0);
    const normalResult = normalState.completeRound({
      servers: ['normal-server'],
      outcomes: [{
        ...outcome('normal-server', 0, 200, true, 800),
        admission: normalAdmission,
      }],
      admittedKinds: ['closed'],
      deadlineMilliseconds: 500,
      now: 0,
    });
    assert.strictEqual(normalResult.selection, null);
    assert.strictEqual(normalResult.deadlineExpired, true);
    assert.strictEqual(normalResult.deadlineMilliseconds, 500);

    const mixedState = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    const closedAdmission = mixedState.beginProbe('closed-server', 0);
    const mixedOpen = mixedState.beginProbe('half-open-server', 0);
    mixedState.recordProbeOutcome('half-open-server', 'transportFailure', 0, mixedOpen);
    const mixedHalfAdmission = mixedState.beginProbe('half-open-server', 1_000);
    const mixedResult = mixedState.completeRound({
      servers: ['closed-server', 'half-open-server'],
      outcomes: [
        { ...outcome('closed-server', 0, 200, true, 10), admission: closedAdmission },
        {
          ...outcome('half-open-server', 1, 200, true, 800),
          admission: mixedHalfAdmission,
        },
      ],
      admittedKinds: ['closed', 'half-open'],
      deadlineMilliseconds: 500,
      now: 1_000,
    });
    assert.strictEqual(mixedResult.selection.server, 'closed-server');
    assert.strictEqual(mixedResult.deadlineExpired, true);
    assert.strictEqual(mixedResult.deadlineMilliseconds, 500);
    assert.strictEqual(mixedState.breakerState('half-open-server').openUntil, 1_000);
  });

  it('cuts off half-open recovery past the recovery budget without counting a failure', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    const initial = state.beginProbe('half-open-server', 0);
    state.recordProbeOutcome('half-open-server', 'transportFailure', 0, initial);
    const admission = state.beginProbe('half-open-server', 1_000);
    const result = state.completeRound({
      servers: ['half-open-server'],
      outcomes: [{
        ...outcome('half-open-server', 0, 200, true, 1_600),
        admission,
      }],
      admittedKinds: ['half-open'],
      deadlineMilliseconds: 500,
      now: 1_000,
    });

    assert.strictEqual(result.selection, null);
    assert.strictEqual(result.deadlineExpired, true);
    assert.strictEqual(result.deadlineMilliseconds, 1_500);
    assert.strictEqual(state.breakerState('half-open-server').consecutiveFailures, 1);
    assert.strictEqual(state.breakerState('half-open-server').openUntil, 1_000);
    assert.strictEqual(state.breakerState('half-open-server').halfOpenInFlight, false);
  });

  it('excludes cooldown-only skipped candidates from the all-half-open recovery decision', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    const open = state.beginProbe('cooling-server', 0);
    state.recordProbeOutcome('cooling-server', 'transportFailure', 0, open);
    assert.strictEqual(state.beginProbe('cooling-server', 100).state, 'open');
    const skippedRound = state.completeRound({
      servers: ['cooling-server'],
      outcomes: [],
      admittedKinds: [],
      deadlineMilliseconds: 500,
      now: 100,
    });
    assert.strictEqual(skippedRound.deadlineMilliseconds, 500);
    assert.strictEqual(skippedRound.selection, null);
    assert.strictEqual(state.breakerState('cooling-server').consecutiveFailures, 1);
  });
});

describe('live stream connection walk decisions (JS mirror)', () => {
  function openBreaker(state, server, now = 0) {
    const admission = state.beginProbe(server, now);
    state.recordProbeOutcome(server, 'transportFailure', now, admission);
  }

  it('replays four cooldowns plus one half-open cutoff into a single automatic bypass', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    for (const server of ['a', 'b', 'c', 'd']) {
      openBreaker(state, server, 1_000);
    }
    openBreaker(state, 'e', 0);
    const cutoffClaim = state.beginProbe('e', 1_000);
    assert.strictEqual(cutoffClaim.state, 'half-open');
    state.completeRound({
      servers: ['e'],
      outcomes: [{
        ...outcome('e', 0, null, null, 500, 'roundDeadlineCutoff'),
        admission: cutoffClaim,
      }],
      admittedKinds: ['half-open'],
      deadlineMilliseconds: 500,
      now: 1_000,
    });
    assert.strictEqual(state.breakerState('e').halfOpenInFlight, false);

    const walk = new StreamConnectionWalkState({
      sessionID: 'session-1',
      recorderID: 'recorder-1',
      servers: ['a', 'b', 'c', 'd', 'e'],
    });
    walk.startWalk();
    const plan = walk.planAutomaticRound(state, { now: 1_000 });
    assert.strictEqual(plan.kind, 'bypass');
    assert.strictEqual(plan.bypass, true);
    assert.deepStrictEqual(plan.servers, ['a']);
    assert.strictEqual(plan.timeoutMilliseconds, STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS);

    walk.recordAutomaticConnect({ bypass: true });
    const afterBypass = walk.planAutomaticRound(state, { now: 1_000 });
    assert.strictEqual(afterBypass.kind, 'finish');
    assert.strictEqual(walk.bypassUsed, true);
  });

  it('bypasses the first valid server once when all valid candidates are cooling', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    openBreaker(state, 'a', 0);
    openBreaker(state, 'b', 0);
    const walk = new StreamConnectionWalkState({
      sessionID: 'session-1',
      recorderID: 'recorder-1',
      servers: ['a', 'b'],
    });
    walk.startWalk();
    const plan = walk.planAutomaticRound(state, { now: 100 });
    assert.strictEqual(plan.kind, 'bypass');
    assert.deepStrictEqual(plan.servers, ['a']);

    const permit = state.connectionPermit('a', { ignoringCooldown: true });
    assert.strictEqual(state.recordStreamOutcome(permit, false, 100), null);
    assert.strictEqual(state.breakerState('a').openUntil, 1_000);
    assert.strictEqual(state.breakerState('b').openUntil, 1_000);
    walk.recordAutomaticConnect({ bypass: true });
    walk.finishAutomaticWalk({ message: "Couldn't connect. Retry connection, or stop to save audio." });
    assert.strictEqual(walk.canRetry(), true);
    assert.strictEqual(walk.planAutomaticRound(state, { now: 100 }).kind, 'finish');
  });

  it('never spends the bypass on invalid URLs or offers retry without a valid candidate', () => {
    const built = buildStreamConnectCandidates(
      ['invalid', 'b', '/b/', 'c'],
      server => server !== 'invalid',
    );
    assert.deepStrictEqual(built, { candidates: ['b', 'c'], rejected: ['invalid'] });

    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    openBreaker(state, 'b', 0);
    openBreaker(state, 'c', 0);
    const walk = new StreamConnectionWalkState({
      sessionID: 'session-1',
      recorderID: 'recorder-1',
      servers: ['invalid', 'b', 'c'],
      isValidServer: server => server !== 'invalid',
    });
    assert.deepStrictEqual(walk.candidates, ['b', 'c']);
    assert.strictEqual(walk.rejectedURLCount, 1);
    walk.startWalk();
    const plan = walk.planAutomaticRound(state, { now: 100 });
    assert.strictEqual(plan.kind, 'bypass');
    assert.deepStrictEqual(plan.servers, ['b']);
    assert.strictEqual(walk.actualConnectCount, 0);

    const noValid = new StreamConnectionWalkState({
      sessionID: 'session-2',
      recorderID: 'recorder-1',
      servers: ['bad-1', 'bad-2'],
      isValidServer: () => false,
    });
    assert.deepStrictEqual(noValid.candidates, []);
    assert.strictEqual(noValid.rejectedURLCount, 2);
    noValid.startWalk();
    const finishPlan = noValid.planAutomaticRound(state, { now: 100 });
    assert.strictEqual(finishPlan.kind, 'finish');
    assert.strictEqual(finishPlan.reason, 'no-valid-candidate');
    noValid.finishAutomaticWalk({ message: 'No valid streaming server URL. Stop to save audio or cancel.' });
    assert.strictEqual(noValid.canRetry(), false);
    assert.strictEqual(noValid.retrySessionID, null);
  });

  it('does not bypass after prior failed attempts but keeps normal retry eligibility', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    openBreaker(state, 'b', 0);
    const walk = new StreamConnectionWalkState({
      sessionID: 'session-1',
      recorderID: 'recorder-1',
      servers: ['a', 'b'],
    });
    walk.startWalk();
    const firstRound = walk.planAutomaticRound(state, { now: 100 });
    assert.strictEqual(firstRound.kind, 'round');
    assert.deepStrictEqual(firstRound.servers, ['a']);
    walk.recordAutomaticConnect({ bypass: false });

    const permit = state.connectionPermit('a', { now: 100 });
    assert.ok(permit);
    assert.strictEqual(state.recordStreamOutcome(permit, false, 100), 'opened');
    const nextRound = walk.planAutomaticRound(state, { now: 100 });
    assert.strictEqual(nextRound.kind, 'finish');
    assert.strictEqual(nextRound.reason, 'blocked');
    assert.strictEqual(walk.bypassUsed, false);
    assert.strictEqual(walk.actualConnectCount, 1);

    walk.finishAutomaticWalk({ message: "Couldn't connect. Retry connection, or stop to save audio." });
    assert.strictEqual(walk.canRetry(), true);
  });

  it('claims retry synchronously so duplicate taps cannot overlap, then exhausts cleanly', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    openBreaker(state, 'a', 0);
    openBreaker(state, 'b', 0);
    const walk = new StreamConnectionWalkState({
      sessionID: 'session-1',
      recorderID: 'recorder-1',
      servers: ['a', 'b', 'a'],
    });
    walk.startWalk();
    walk.finishAutomaticWalk({ message: "Couldn't connect. Retry connection, or stop to save audio." });
    assert.deepStrictEqual(walk.manualRetrySteps(), [
      {
        server: 'a',
        ignoringCooldown: true,
        timeoutMilliseconds: STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
      },
      {
        server: 'b',
        ignoringCooldown: true,
        timeoutMilliseconds: STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
      },
    ]);

    const token = walk.beginManualRetry({}, 'retry-1');
    assert.strictEqual(token, 'retry-1');
    assert.strictEqual(walk.beginManualRetry({}, 'retry-2'), null);
    assert.strictEqual(walk.retryInProgress, true);
    assert.strictEqual(walk.walkFinishedSessionID, null);
    assert.strictEqual(walk.notice, 'Retrying connection…');
    assert.strictEqual(walk.ownsWalk('retry-1'), true);
    assert.strictEqual(walk.ownsWalk('retry-2'), false);
    assert.strictEqual(walk.ownsWalk('retry-1', { recorderID: 'other-recorder' }), false);
    assert.strictEqual(walk.ownsWalk('retry-1', { activeSessionID: 'other-session' }), false);

    for (const step of walk.manualRetrySteps()) {
      const permit = state.connectionPermit(step.server, {
        ignoringCooldown: step.ignoringCooldown,
      });
      assert.strictEqual(state.recordStreamOutcome(permit, false, 10), null);
      assert.strictEqual(state.breakerState(step.server).openUntil, 1_000);
    }
    assert.strictEqual(walk.finishManualRetryExhausted({ walkID: 'retry-2' }), false);
    assert.strictEqual(walk.finishManualRetryExhausted({ walkID: 'retry-1' }), true);
    assert.strictEqual(walk.retryInProgress, false);
    assert.strictEqual(walk.walkFinishedSessionID, 'session-1');
    assert.strictEqual(walk.retrySessionID, 'session-1');
    assert.strictEqual(walk.notice, "Couldn't connect. Retry connection, or stop to save audio.");
    assert.strictEqual(walk.canRetry(), true);
  });

  it('closes only the target breaker on manual success and clears retry context on success', () => {
    const state = new ServerSelectionState({ failureThreshold: 1, cooldownMilliseconds: 1_000 });
    state.applyPathSignature({ status: 'satisfied', interfaces: ['wifi'] });
    openBreaker(state, 'a', 0);
    openBreaker(state, 'b', 0);
    const walk = new StreamConnectionWalkState({
      sessionID: 'session-1',
      recorderID: 'recorder-1',
      servers: ['a', 'b'],
    });
    walk.startWalk('walk-1');
    walk.finishAutomaticWalk();
    const retryToken = walk.beginManualRetry({}, 'retry-success');
    assert.strictEqual(walk.completeWalkSuccess({ walkID: 'retry-wrong' }), false);

    const permit = state.connectionPermit('a', { ignoringCooldown: true });
    assert.strictEqual(state.recordStreamOutcome(permit, true, 100), 'closed');
    assert.strictEqual(state.breakerState('a').openUntil, null);
    assert.strictEqual(state.breakerState('b').openUntil, 1_000);
    assert.strictEqual(walk.completeWalkSuccess({ walkID: retryToken }), true);
    assert.strictEqual(walk.retrySessionID, null);
    assert.strictEqual(walk.retryInProgress, false);
    assert.strictEqual(walk.walkFinishedSessionID, null);
    assert.strictEqual(walk.notice, null);
    assert.strictEqual(walk.canRetry(), false);
  });

  it('removes retry on stop while preserving grace state, and blocks late walks on cancel or replacement', () => {
    const walk = new StreamConnectionWalkState({
      sessionID: 'session-1',
      recorderID: 'recorder-1',
      servers: ['a'],
    });
    walk.startWalk('walk-1');
    walk.finishAutomaticWalk();
    walk.clearRetryContext({ abandonWalk: false });
    assert.strictEqual(walk.canRetry(), false);
    assert.strictEqual(walk.retrySessionID, null);
    assert.strictEqual(walk.walkFinishedSessionID, 'session-1');

    const inFlight = new StreamConnectionWalkState({
      sessionID: 'session-2',
      recorderID: 'recorder-1',
      servers: ['a'],
    });
    inFlight.startWalk('walk-2');
    inFlight.clearRetryContext({ abandonWalk: false });
    assert.strictEqual(
      inFlight.ownsWalk('walk-2', { phase: 'transcribing', graceSessionID: 'session-2' }),
      true,
    );
    assert.strictEqual(
      inFlight.ownsWalk('walk-2', { phase: 'transcribing', graceSessionID: null }),
      false,
    );

    const cancelled = new StreamConnectionWalkState({
      sessionID: 'session-3',
      recorderID: 'recorder-1',
      servers: ['a'],
    });
    cancelled.startWalk('walk-3');
    cancelled.clearRetryContext({ abandonWalk: true });
    assert.strictEqual(cancelled.ownsWalk('walk-3'), false);

    const replacement = new StreamConnectionWalkState({
      sessionID: 'session-4',
      recorderID: 'recorder-1',
      servers: ['a'],
    });
    replacement.startWalk('walk-4');
    assert.strictEqual(
      replacement.ownsWalk('walk-4', { activeSessionID: 'session-5' }),
      false,
    );
  });
});
