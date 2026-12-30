# lib/src/replica/setup.dart

`ReplicaActivation.inspect` checks registration after consent. `prepare` stages the chosen `ReplicaSource` and returns a disposable `ReplicaSetup`. `_open` and `_prepare` isolate local, legacy cloud and registered data. `_compare` produces a `ReplicaReview` with one entry per difference. Joining defaults to the remote snapshot, with only explicit local choices queued for later publication.

`activate` checks `_unchanged`, the remote revision, outstanding legacy conflicts and publication preconditions. Registration happens after all objects are verified. A concurrent winner requires joining again. `dispose` releases only this preview. `review` and `resolveReview` use revision checks to prevent stale choices from replacing newer data.
