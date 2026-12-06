# Latest dictation storage: iOS verification checklist

Run on an iOS test device with disposable test recordings after wiring the producers
and ZIP action. Use known audio and text fixtures; compare byte lengths and hashes.

- [ ] Commit A. Start B and leave it recording, then pause or slow B's staging copy.
  Metadata and a new export lease still resolve A until B publishes. After B
  publishes, new exact-ID/generation requests for A fail; B's files are complete.
- [ ] Acquire A's lease before publishing B. Finish reading through A's lease
  after B publishes; verify the files, metadata and bytes are still A's. Release
  all A leases and verify that A's retired directory is removed.
- [ ] Pin a finalized source, rename or delete the original path before staging,
  and verify the retained bytes match the original. Verify the store does not
  change files in the recovery or upload directories.
- [ ] Let an older recording finish after a newer one. Verify the older
  completion and retry do not change latest. Retry the current errored recording
  with final text only: audio and previous parts survive, and an export holding
  the old generation remains readable. An empty or cancelled recording leaves
  latest unchanged.
- [ ] Terminate the app during staging, then again after the generation move
  but before pointer replacement. Relaunch: the old pointer target survives;
  abandoned staging and non-current generations are removed. Terminate after
  pointer replacement but before pruning; verify the new target survives.
- [ ] Force a write failure (e.g. low available disk) during the artifact copy
  and separately during pointer publication. Verify no partial B is published,
  A remains available, and dictation delivery is independent of the failure.
  Also verify a producer-reported write failure prevents same-ID publication.
- [ ] Verify file protection and backup exclusion on device. Invoke the legacy
  purge twice and confirm only `DictationDiagnosticsAudio` and its obsolete
  defaults key disappear; latest and recoverable recordings remain untouched.
