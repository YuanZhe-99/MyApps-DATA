# lib/src/settings/replica_panel.dart

`MyAppsReplicaPanel.build` uses host-provided `ReplicaLabels` and the live workspace status. `_open` presents `_ReplicaFlow`. Its `createState` constructs `_ReplicaFlowState` with `labels` and `workspace` getters. The host receives a reload callback after a successful switch, review or restore approval.

`_run` guards asynchronous actions. `_check` obtains consent, `_prepare` creates a private preview and `_show` stores the review. `build` renders a scrollable screen with `_row` for each difference. `_apply` uses explicit choices and the reviewed revision. `dispose` releases a cancelled candidate. Diagnostics never include response bodies, passwords or raw transport errors.
