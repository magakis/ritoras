// Pure-logic JS port of WhisperClient's server-probe ranking and breaker rules.
// Kept in sync per AGENTS.md -> Test policy.

const DEFAULT_ROUND_DEADLINE_MILLISECONDS = 500;
const DEFAULT_HALF_OPEN_RECOVERY_DEADLINE_MILLISECONDS = 1_500;
const DEFAULT_TIMEOUT_MILLISECONDS = 3_000;

export const STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS = 3_000;

function isAuthenticated(statusCode) {
  return Number.isInteger(statusCode) && statusCode >= 200 && statusCode < 300;
}

function ranksBefore(left, right) {
  const leftIsAuthenticated = isAuthenticated(left.statusCode);
  const rightIsAuthenticated = isAuthenticated(right.statusCode);
  if (leftIsAuthenticated !== rightIsAuthenticated) return leftIsAuthenticated;
  if (!leftIsAuthenticated) return left.configuredIndex < right.configuredIndex;

  const leftIsWarm = left.modelLoaded === true;
  const rightIsWarm = right.modelLoaded === true;
  if (leftIsWarm !== rightIsWarm) return leftIsWarm;
  if (left.roundTripTimeMilliseconds !== right.roundTripTimeMilliseconds) {
    return left.roundTripTimeMilliseconds < right.roundTripTimeMilliseconds;
  }
  return left.configuredIndex < right.configuredIndex;
}

function normalizeUniqueServers(servers) {
  const seen = new Set();
  return servers.flatMap(server => {
    if (typeof server !== 'string') return [];
    const normalized = server.trim().replace(/^\/+|\/+$/g, '');
    if (!normalized || seen.has(normalized)) return [];
    seen.add(normalized);
    return [normalized];
  });
}

/**
 * Selects the highest-ranked authenticated 2xx response. Results outside a
 * round deadline must be removed by the caller before passing them here.
 *
 * @param {{ server: string, configuredIndex: number, statusCode: number|null, modelLoaded?: boolean|null, roundTripTimeMilliseconds: number }[]} outcomes
 * @returns {object|null}
 */
export function selectServer(outcomes) {
  const authenticated = outcomes.filter(({ statusCode }) => isAuthenticated(statusCode));
  if (authenticated.length === 0) return null;

  return authenticated.reduce((winner, candidate) => (
    ranksBefore(candidate, winner) ? candidate : winner
  ));
}

/**
 * Mirrors WhisperClient's effective status-round deadline. Ordinary and mixed
 * rounds stay at the configured deadline; only an all-half-open admitted set
 * gets the recovery budget, capped by the per-request timeout.
 */
export function effectiveServerProbeRoundDeadline({
  deadlineMilliseconds = DEFAULT_ROUND_DEADLINE_MILLISECONDS,
  timeoutMilliseconds = DEFAULT_TIMEOUT_MILLISECONDS,
  admittedKinds = [],
  halfOpenRecoveryDeadlineMilliseconds = DEFAULT_HALF_OPEN_RECOVERY_DEADLINE_MILLISECONDS,
} = {}) {
  if (admittedKinds.length === 0) return deadlineMilliseconds;
  if (!admittedKinds.every(kind => kind === 'half-open')) return deadlineMilliseconds;
  return Math.min(halfOpenRecoveryDeadlineMilliseconds, timeoutMilliseconds);
}

/**
 * Small stateful mirror for round cutoff, breaker, and ranking persistence
 * behavior. Probe I/O and task cancellation remain owned by WhisperClient.
 */
export class ServerSelectionState {
  constructor({
    failureThreshold = 3,
    cooldownMilliseconds = 600_000,
    halfOpenRecoveryDeadlineMilliseconds = DEFAULT_HALF_OPEN_RECOVERY_DEADLINE_MILLISECONDS,
    timeoutMilliseconds = DEFAULT_TIMEOUT_MILLISECONDS,
    persistedBreakers = {},
  } = {}) {
    this.failureThreshold = failureThreshold;
    this.cooldownMilliseconds = cooldownMilliseconds;
    this.halfOpenRecoveryDeadlineMilliseconds = halfOpenRecoveryDeadlineMilliseconds;
    this.timeoutMilliseconds = timeoutMilliseconds;
    this.breakers = new Map();
    this.persistedRanking = null;
    this.persistedBreakers = {};
    this.pathGeneration = 0;
    this.lastPathSignature = null;
    this.claimSequence = 0;
    for (const [server, record] of Object.entries(persistedBreakers)) {
      this.breakers.set(server, {
        consecutiveFailures: record.consecutiveFailures ?? 0,
        openUntil: record.openUntil ?? null,
        halfOpenClaim: null,
        targetGeneration: 0,
      });
    }
    this.#persistBreakers();
  }

  #breaker(server) {
    let breaker = this.breakers.get(server);
    if (!breaker) {
      breaker = {
        consecutiveFailures: 0,
        openUntil: null,
        halfOpenClaim: null,
        targetGeneration: 0,
      };
      this.breakers.set(server, breaker);
    }
    return breaker;
  }

  #claimIsCurrent(breaker) {
    const claim = breaker.halfOpenClaim;
    return claim !== null
      && claim.pathGeneration === this.pathGeneration
      && claim.targetGeneration === breaker.targetGeneration;
  }

  #persistBreakers() {
    this.persistedBreakers = Object.fromEntries(
      [...this.breakers.entries()].map(([server, breaker]) => [server, {
        consecutiveFailures: breaker.consecutiveFailures,
        openUntil: breaker.openUntil,
      }]),
    );
  }

  breakerState(server) {
    const breaker = this.#breaker(server);
    return {
      consecutiveFailures: breaker.consecutiveFailures,
      openUntil: breaker.openUntil,
      halfOpenInFlight: this.#claimIsCurrent(breaker),
    };
  }

  applyPathSignature(signature) {
    const normalized = typeof signature === 'string'
      ? signature
      : `${signature?.status ?? ''}|${[...new Set(signature?.interfaces ?? [])].sort().join(',')}`;
    if (this.lastPathSignature === null) {
      this.lastPathSignature = normalized;
      return { changed: false, baseline: true, reset: false, sessionReset: false };
    }
    if (this.lastPathSignature === normalized) {
      return { changed: false, baseline: false, reset: false, sessionReset: false };
    }
    this.lastPathSignature = normalized;
    this.pathGeneration += 1;
    this.breakers.clear();
    this.persistedBreakers = {};
    return { changed: true, baseline: false, reset: true, sessionReset: true };
  }

  beginProbe(server, now = Date.now()) {
    const breaker = this.#breaker(server);
    const pathGeneration = this.pathGeneration;
    const targetGeneration = breaker.targetGeneration;
    if (breaker.openUntil !== null && breaker.openUntil > now) {
      return {
        allowed: false,
        state: 'open',
        openUntil: breaker.openUntil,
        pathGeneration,
        targetGeneration,
        claimToken: null,
      };
    }
    if (breaker.openUntil !== null) {
      if (this.#claimIsCurrent(breaker)) {
        return {
          allowed: false,
          state: 'half-open-in-flight',
          openUntil: breaker.openUntil,
          pathGeneration,
          targetGeneration,
          claimToken: null,
        };
      }
      this.claimSequence += 1;
      const claimToken = `${server}:${pathGeneration}:${targetGeneration}:${this.claimSequence}`;
      breaker.halfOpenClaim = { token: claimToken, pathGeneration, targetGeneration };
      return {
        allowed: true,
        state: 'half-open',
        openUntil: breaker.openUntil,
        pathGeneration,
        targetGeneration,
        claimToken,
      };
    }
    return {
      allowed: true,
      state: 'closed',
      openUntil: null,
      pathGeneration,
      targetGeneration,
      claimToken: null,
    };
  }

  recordProbeOutcome(server, completion, now = Date.now(), admission = null) {
    const breaker = this.#breaker(server);
    const identity = admission === null
      ? {
          pathGeneration: this.pathGeneration,
          targetGeneration: breaker.targetGeneration,
          claimToken: this.#claimIsCurrent(breaker) ? breaker.halfOpenClaim.token : null,
        }
      : admission;
    if (identity.pathGeneration !== this.pathGeneration) return null;
    if (identity.targetGeneration !== breaker.targetGeneration) return null;

    const claimToken = identity.claimToken ?? null;
    let ownsHalfOpenClaim = false;
    if (claimToken !== null) {
      if (breaker.halfOpenClaim === null || breaker.halfOpenClaim.token !== claimToken) {
        return null;
      }
      ownsHalfOpenClaim = true;
    }
    const releaseOwnedClaim = () => {
      if (ownsHalfOpenClaim) breaker.halfOpenClaim = null;
    };

    if (completion === 'roundDeadlineCutoff' || completion === 'cancelled' || completion === 'invalidURL') {
      releaseOwnedClaim();
      return null;
    }
    if (completion === 'response') {
      releaseOwnedClaim();
      const recovered = breaker.consecutiveFailures > 0 || breaker.openUntil !== null;
      breaker.consecutiveFailures = 0;
      breaker.openUntil = null;
      breaker.targetGeneration += 1;
      this.#persistBreakers();
      return recovered ? 'closed' : null;
    }
    if (completion !== 'transportFailure') {
      throw new Error(`Unknown server-probe completion: ${completion}`);
    }

    if (!ownsHalfOpenClaim && breaker.openUntil !== null) {
      return null;
    }
    breaker.consecutiveFailures += 1;
    if (ownsHalfOpenClaim || breaker.consecutiveFailures >= this.failureThreshold) {
      breaker.consecutiveFailures = Math.max(breaker.consecutiveFailures, this.failureThreshold);
      breaker.openUntil = now + this.cooldownMilliseconds;
      releaseOwnedClaim();
      this.#persistBreakers();
      return ownsHalfOpenClaim ? 'reopened' : 'opened';
    }
    this.#persistBreakers();
    return null;
  }

  connectionPermit(server, { ignoringCooldown = false } = {}) {
    const breaker = this.#breaker(server);
    if (!ignoringCooldown && breaker.openUntil !== null) return null;
    return {
      server,
      pathGeneration: this.pathGeneration,
      targetGeneration: breaker.targetGeneration,
      ignoringCooldown,
    };
  }

  recordStreamOutcome(permit, connected, now = Date.now()) {
    if (permit === null || permit === undefined || typeof permit.server !== 'string') return null;
    return this.recordProbeOutcome(
      permit.server,
      connected ? 'response' : 'transportFailure',
      now,
      {
        pathGeneration: permit.pathGeneration,
        targetGeneration: permit.targetGeneration,
        claimToken: null,
      },
    );
  }

  completeRound({
    servers,
    outcomes,
    deadlineMilliseconds = DEFAULT_ROUND_DEADLINE_MILLISECONDS,
    timeoutMilliseconds = this.timeoutMilliseconds,
    admittedKinds = [],
    halfOpenRecoveryDeadlineMilliseconds = this.halfOpenRecoveryDeadlineMilliseconds,
    now = Date.now(),
    cancelled = false,
  }) {
    const effectiveDeadline = effectiveServerProbeRoundDeadline({
      deadlineMilliseconds,
      timeoutMilliseconds,
      admittedKinds,
      halfOpenRecoveryDeadlineMilliseconds,
    });
    for (const outcome of outcomes) {
      let completion = outcome.completion;
      const reachedDeadlineCutoff = completion === 'transportFailure'
        ? outcome.roundTripTimeMilliseconds >= effectiveDeadline
        : outcome.roundTripTimeMilliseconds > effectiveDeadline;
      if (completion !== 'roundDeadlineCutoff'
        && completion !== 'cancelled'
        && completion !== 'invalidURL'
        && reachedDeadlineCutoff) {
        completion = 'roundDeadlineCutoff';
      }
      this.recordProbeOutcome(outcome.server, completion, now, outcome.admission ?? null);
    }

    const withinDeadline = outcomes.filter(outcome => (
      outcome.completion === 'response'
      && outcome.statusCode !== null
      && outcome.statusCode !== undefined
      && outcome.roundTripTimeMilliseconds <= effectiveDeadline
    ));
    const selection = selectServer(withinDeadline);
    const rankedResponders = withinDeadline
      .filter(outcome => isAuthenticated(outcome.statusCode))
      .sort(ranksBefore);
    const rankedServers = new Set(rankedResponders.map(outcome => outcome.server));
    const rankingEntries = [
      ...rankedResponders.map(({ server, modelLoaded }) => ({ server, modelLoaded })),
      ...servers
        .filter(server => !rankedServers.has(server))
        .map(server => ({
          server,
          modelLoaded: withinDeadline.find(outcome => outcome.server === server)?.modelLoaded ?? null,
        })),
    ];
    const deadlineExpired = outcomes.some(outcome => (
      outcome.completion === 'roundDeadlineCutoff'
      || outcome.roundTripTimeMilliseconds > effectiveDeadline
    ));

    if (cancelled) {
      return {
        selection: null,
        rankingPersisted: false,
        deadlineExpired,
        deadlineMilliseconds: effectiveDeadline,
      };
    }

    this.persistedRanking = { timestamp: now, entries: rankingEntries };
    return {
      selection,
      rankingPersisted: true,
      deadlineExpired,
      deadlineMilliseconds: effectiveDeadline,
    };
  }
}

/**
 * Builds the distinct valid stream candidates in configured order while
 * keeping rejected URLs separate from actual connect attempts.
 */
export function buildStreamConnectCandidates(servers, isValidServer = () => true) {
  const candidates = [];
  const rejected = [];
  for (const server of normalizeUniqueServers(servers)) {
    if (isValidServer(server)) candidates.push(server);
    else rejected.push(server);
  }
  return { candidates, rejected };
}

/**
 * Mirrors the pure decision logic of the live stream connection walk:
 * ordinary failover, the one-shot automatic bypass, and the manual retry pass.
 * Socket I/O and recorder ownership remain owned by DictationViewModel.
 */
export class StreamConnectionWalkState {
  constructor({
    sessionID,
    recorderID = 'recorder',
    servers = [],
    isValidServer = () => true,
  } = {}) {
    const { candidates, rejected } = buildStreamConnectCandidates(servers, isValidServer);
    this.sessionID = sessionID;
    this.recorderID = recorderID;
    this.candidates = candidates;
    this.rejectedServers = rejected;
    this.rejectedURLCount = rejected.length;
    this.actualConnectCount = 0;
    this.bypassUsed = false;
    this.walkFinishedSessionID = null;
    this.retrySessionID = null;
    this.retryInProgress = false;
    this.activeWalkID = null;
    this.notice = null;
  }

  startWalk(token = 'walk-1') {
    this.actualConnectCount = 0;
    this.bypassUsed = false;
    this.walkFinishedSessionID = null;
    this.retrySessionID = null;
    this.retryInProgress = false;
    this.activeWalkID = token;
    return token;
  }

  planAutomaticRound(state, { now = Date.now() } = {}) {
    const allowed = this.candidates.filter(server => (
      state.connectionPermit(server, { now }) !== null
    ));
    if (allowed.length > 0) {
      return {
        kind: 'round',
        servers: allowed,
        bypass: false,
        timeoutMilliseconds: STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
      };
    }
    if (this.candidates.length === 0) {
      return {
        kind: 'finish',
        servers: [],
        bypass: false,
        reason: 'no-valid-candidate',
        timeoutMilliseconds: STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
      };
    }
    if (this.actualConnectCount === 0 && !this.bypassUsed) {
      return {
        kind: 'bypass',
        servers: [this.candidates[0]],
        bypass: true,
        timeoutMilliseconds: STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
      };
    }
    return {
      kind: 'finish',
      servers: [],
      bypass: false,
      reason: 'blocked',
      timeoutMilliseconds: STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
    };
  }

  recordAutomaticConnect({ bypass = false } = {}) {
    this.actualConnectCount += 1;
    if (bypass) this.bypassUsed = true;
  }

  finishAutomaticWalk({ message = null } = {}) {
    this.walkFinishedSessionID = this.sessionID;
    this.retrySessionID = this.candidates.length > 0 ? this.sessionID : null;
    this.retryInProgress = false;
    this.activeWalkID = null;
    this.notice = message;
    return this.retrySessionID;
  }

  canRetry({
    requestSessionID = this.sessionID,
    activeSessionID = this.sessionID,
    recorderID = this.recorderID,
    phase = 'connecting',
    canContinueSession = true,
  } = {}) {
    return requestSessionID === this.sessionID
      && activeSessionID === this.sessionID
      && recorderID === this.recorderID
      && phase === 'connecting'
      && canContinueSession
      && this.walkFinishedSessionID === this.sessionID
      && this.retrySessionID === this.sessionID
      && !this.retryInProgress
      && this.candidates.length > 0;
  }

  manualRetrySteps() {
    return this.candidates.map(server => ({
      server,
      ignoringCooldown: true,
      timeoutMilliseconds: STREAM_CONNECT_ATTEMPT_TIMEOUT_MILLISECONDS,
    }));
  }

  beginManualRetry(options = {}, token = 'retry-1') {
    if (!this.canRetry(options)) return null;
    this.activeWalkID = token;
    this.walkFinishedSessionID = null;
    this.retrySessionID = null;
    this.retryInProgress = true;
    this.notice = 'Retrying connection…';
    return token;
  }

  ownsWalk(walkID, {
    activeSessionID = this.sessionID,
    recorderID = this.recorderID,
    phase = 'connecting',
    graceSessionID = null,
    cancelled = false,
  } = {}) {
    const phaseAllows = phase === 'connecting'
      || phase === 'recording'
      || (phase === 'transcribing' && graceSessionID === this.sessionID);
    return !cancelled
      && this.activeWalkID === walkID
      && activeSessionID === this.sessionID
      && recorderID === this.recorderID
      && phaseAllows;
  }

  finishManualRetryExhausted({
    walkID,
    requestSessionID = this.sessionID,
    activeSessionID = this.sessionID,
    recorderID = this.recorderID,
    phase = 'connecting',
    canContinueSession = true,
  } = {}) {
    if (walkID !== this.activeWalkID) return false;
    if (requestSessionID !== this.sessionID || activeSessionID !== this.sessionID) return false;
    if (recorderID !== this.recorderID || !canContinueSession) return false;
    const retryable = phase === 'connecting';
    this.retryInProgress = false;
    this.walkFinishedSessionID = this.sessionID;
    this.retrySessionID = retryable && this.candidates.length > 0 ? this.sessionID : null;
    this.activeWalkID = null;
    this.notice = retryable
      ? "Couldn't connect. Retry connection, or stop to save audio."
      : "Couldn't connect. Stop to save audio or cancel.";
    return true;
  }

  completeWalkSuccess({ walkID } = {}) {
    if (walkID !== undefined && walkID !== this.activeWalkID) return false;
    this.activeWalkID = null;
    this.walkFinishedSessionID = null;
    this.retrySessionID = null;
    this.retryInProgress = false;
    this.notice = null;
    return true;
  }

  clearRetryContext({ abandonWalk = false } = {}) {
    this.retryInProgress = false;
    this.retrySessionID = null;
    this.notice = null;
    if (abandonWalk) {
      this.activeWalkID = null;
      this.walkFinishedSessionID = null;
    }
  }
}
