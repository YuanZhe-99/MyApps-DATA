# lib/src/settings/replica_panel.dart

An optional `pauseForPreview` hook drains host background writers before reading the source. Its release callback runs when the preview closes or is discarded. The final source check still protects against concurrent edits.

`ReplicaSetupLabels` supplies localized progress, recovery actions and specific advice. `_run` keeps the source picker after a preview failure. `_refresh` only rebuilds a candidate and always requires another confirmation. A busy coordinator preserves the review. A registration race or an interrupted publication returns to discovery. Failure text is a separate accessibility node above the relevant action.

When a reviewed local source changes, the wizard stays at step three while refreshing. The user can instead return to the source picker without running another server probe.

The preview shows the configured folder. The transport owns the internal subfolder. `MyAppsReplicaPanel.build` uses host-provided `ReplicaLabels` and the live workspace status. `_open` presents `_ReplicaFlow`. Its `createState` constructs `_ReplicaFlowState` with `labels` and `workspace` getters. The host receives a reload callback after a successful switch, review or restore approval.

`_run` guards asynchronous actions. `_check` obtains consent, `_prepare` creates a private preview and `_show` stores the review. `build` renders a scrollable screen with `_row` for each difference. `_apply` uses explicit choices and the reviewed revision. `dispose` releases a cancelled candidate.

`_failure` shows the current step and, when available, the WebDAV method and HTTP status. Hosts can supply `ReplicaErrorLabels` for network problems, folder or URL errors, temporary locks, rate limits, server errors and quota exhaustion. Diagnostics exclude response bodies, URLs, credentials and raw exceptions.
