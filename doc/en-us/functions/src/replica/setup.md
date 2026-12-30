# lib/src/replica/setup.dart

`_checkLegacy` distinguishes outstanding conflict decisions and uncertain uploads before staging and again under the activation lock. `ReplicaSetupException` carries a `ReplicaSetupIssue` and optionally a registered module ID. A stale local preview must be rebuilt and explicitly confirmed. A busy coordinator leaves the preview available. `ReplicaSetup.phase` identifies the last step reached, including publication and local installation. After publication starts, rediscover registration before offering any new candidate.

`ReplicaActivation.inspect` checks registration after consent. `prepare` stages the chosen `ReplicaSource` and returns a disposable `ReplicaSetup`. `_open` and `_prepare` isolate local, legacy cloud and registered data. `_compare` produces a `ReplicaReview` with one entry per difference. Joining defaults to the remote snapshot, with only explicit local choices queued for later publication.

`_inlineCount` includes every entry of a repeated-key list in the preview. A successful capability check can be reused for five minutes on the same account and directory when refreshing a local preview. The registration is checked again before publication. Local revalidation compares canonical module fingerprints and the original image digests, so the worker does not need to run host validators.

`activate` checks `_unchanged`, the remote revision, outstanding legacy conflicts and publication preconditions. Registration happens after all objects are verified. A concurrent winner requires joining again. `dispose` releases only this preview. `review` and `resolveReview` use revision checks to prevent stale choices from replacing newer data.
