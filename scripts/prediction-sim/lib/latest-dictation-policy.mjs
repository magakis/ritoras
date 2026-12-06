// Mirrors DictationDiagnosticsAudioStore.finalize and publish.
export function latestDictationDecision(current, candidate) {
  if (candidate.recording !== 'nonempty') return 'discarded';
  if (candidate.writeFailed) return 'writeFailed';
  if (!current) return 'committed';
  if (candidate.id === current.id) return 'enriched';
  if (candidate.startedAt !== current.startedAt) {
    return candidate.startedAt > current.startedAt ? 'committed' : 'superseded';
  }
  return candidate.id > current.id ? 'committed' : 'superseded';
}
