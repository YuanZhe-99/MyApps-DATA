import 'package:material_ui/material_ui.dart';

import '../sync/auto_sync_scheduler.dart';
import '../replica/replica.dart' show ReplicaStatus;

/// A detached view of scheduler progress. No diagnostic strings or endpoints.
typedef WebDavStatusSnapshot = ({
  bool pending,
  bool uncertain,
  bool conflict,
  bool failed,
  int warnings,
  DateTime? lastSuccess,
  DateTime? nextRetry,
});

/// Purpose: Capture the current user-visible sync health without exposing credentials.
/// Inputs: The scheduler owned by the application.
/// Returns: An immutable view for a single build.
/// Side effects: None.
/// Notes: A transient fault must not hide earlier unresolved conflicts.
WebDavStatusSnapshot webDavStatusOf(
  AutoSyncScheduler scheduler, {
  ReplicaStatus? replica,
}) => (
  pending: replica == null
      ? scheduler.hasPendingLocalChanges
      : replica.pending > 0,
  uncertain: replica?.publishing ?? scheduler.hasUncertainWrites,
  conflict: replica != null
      ? replica.conflicts > 0
      : scheduler.hasPendingConflicts ||
            scheduler.hasUnresolvedPersistedConflicts,
  failed: scheduler.lastError != null,
  warnings: scheduler.lastWarnings.length,
  lastSuccess: scheduler.lastSuccessAt,
  nextRetry: scheduler.nextRetryAt,
);

/// Localized sync status, retaining the last successful time during failures.
class MyAppsWebDavStatus extends StatelessWidget {
  /// Purpose: Bind an immutable status with app-owned wording.
  /// Inputs: Status, scheduling preference and labels.
  /// Returns: A status panel.
  /// Side effects: None.
  /// Notes: No timers or network requests originate from this widget.
  const MyAppsWebDavStatus({
    super.key,
    required this.status,
    required this.automatic,
    required this.pending,
    required this.uncertain,
    required this.conflict,
    required this.failed,
    required this.lastSuccess,
    required this.retry,
    required this.warnings,
  });

  final WebDavStatusSnapshot status;
  final bool automatic;
  final String pending, uncertain, conflict, failed, lastSuccess, retry;
  final String Function(int count) warnings;

  /// Purpose: Render the most actionable state first and format local times.
  /// Inputs: Build context.
  /// Returns: Status summary or an empty widget before the first attempt.
  /// Side effects: None.
  /// Notes: Pending work and incomplete transfers take precedence over prior success.
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final material = MaterialLocalizations.of(context);
    String stamp(DateTime time) {
      final local = time.toLocal();
      return '${material.formatMediumDate(local)} · ${TimeOfDay.fromDateTime(local).format(context)}';
    }

    final issues = status.conflict || status.failed || status.uncertain;
    final lines = [
      if (status.conflict) conflict,
      if (status.uncertain) uncertain,
      if (status.failed && !status.conflict && !status.uncertain) failed,
      if (status.pending) pending,
      if (!issues && status.warnings > 0) warnings(status.warnings),
      if (automatic &&
          status.nextRetry != null &&
          status.nextRetry!.isAfter(DateTime.now()))
        '$retry · ${stamp(status.nextRetry!)}',
      if (status.lastSuccess != null)
        '$lastSuccess · ${stamp(status.lastSuccess!)}',
    ];
    if (lines.isEmpty) return const SizedBox.shrink();
    final attention = status.pending || status.warnings > 0;
    final ink = issues ? colors.onErrorContainer : colors.onSurface;
    return Semantics(
      liveRegion: true,
      child: Card.filled(
        margin: const EdgeInsets.only(bottom: 12),
        color: issues ? colors.errorContainer : colors.surfaceContainerHigh,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                issues
                    ? Icons.error_outline
                    : attention
                    ? Icons.cloud_queue_outlined
                    : Icons.cloud_done_outlined,
                color: issues ? ink : colors.primary,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      lines.first,
                      style: theme.textTheme.titleSmall?.copyWith(color: ink),
                    ),
                    for (final detail in lines.skip(1))
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          detail,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: ink,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Purpose: Fit paired controls to the actual pane and accessibility scale.
/// Inputs: Two controls with the same relative priority.
/// Returns: A full-width stack or equal-width row.
/// Side effects: None.
/// Notes: Keeps the button touch targets usable in narrow settings panes.
Widget _pairedActions(Widget first, Widget second) => LayoutBuilder(
  builder: (context, size) {
    if (size.maxWidth < MediaQuery.textScalerOf(context).scale(14) * 25) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [first, const SizedBox(height: 8), second],
      );
    }
    return Row(
      children: [
        Expanded(child: first),
        const SizedBox(width: 12),
        Expanded(child: second),
      ],
    );
  },
);

/// Common sync actions; callers own confirmation, conflict resolution and effects.
class MyAppsWebDavSyncActions extends StatelessWidget {
  final bool syncing;
  final String syncLabel;
  final String syncingLabel;
  final String uploadLabel;
  final String downloadLabel;
  final VoidCallback onSync;
  final VoidCallback onUpload;
  final VoidCallback onDownload;
  final bool allowForce;

  /// Purpose: Bind manual and force sync actions without moving domain policy.
  /// Inputs: Labels, busy state and callbacks. Returns: Actions. Side effects: None.
  /// Notes: Caller confirms force operations and handles conflicts.
  const MyAppsWebDavSyncActions({
    super.key,
    required this.syncing,
    required this.syncLabel,
    required this.syncingLabel,
    required this.uploadLabel,
    required this.downloadLabel,
    required this.onSync,
    required this.onUpload,
    required this.onDownload,
    this.allowForce = true,
  });

  /// Purpose: Render sync and force action controls.
  /// Inputs: context. Returns: Action column. Side effects: Supplied callbacks.
  /// Notes: All actions disable while sync is running.
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      FilledButton.icon(
        onPressed: syncing ? null : onSync,
        icon: syncing
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.sync),
        label: Text(syncing ? syncingLabel : syncLabel),
      ),
      if (allowForce) ...[
        const SizedBox(height: 12),
        _pairedActions(
          OutlinedButton.icon(
            onPressed: syncing ? null : onUpload,
            icon: const Icon(Icons.upload, size: 18),
            label: Text(uploadLabel),
          ),
          OutlinedButton.icon(
            onPressed: syncing ? null : onDownload,
            icon: const Icon(Icons.download, size: 18),
            label: Text(downloadLabel),
          ),
        ),
      ],
    ],
  );
}

/// Shared disconnect affordance with application-owned confirmation.
class MyAppsWebDavDisconnect extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;

  /// Purpose: Bind a disconnect interaction.
  /// Inputs: Label and callback. Returns: Button. Side effects: None.
  /// Notes: The caller owns confirmation and configuration removal.
  const MyAppsWebDavDisconnect({
    super.key,
    required this.label,
    required this.onPressed,
  });

  /// Purpose: Render the common disconnect button.
  /// Inputs: context. Returns: Button. Side effects: Invokes caller callback.
  /// Notes: Uses the theme's error color.
  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: onPressed,
    icon: const Icon(Icons.link_off),
    label: Text(label),
    style: OutlinedButton.styleFrom(
      foregroundColor: Theme.of(context).colorScheme.error,
    ),
  );
}

/// Save and connection-test actions with externally owned progress.
class MyAppsWebDavConnectionActions extends StatelessWidget {
  final String saveLabel;
  final String testLabel;
  final VoidCallback? onSave;
  final VoidCallback? onTest;
  final bool testing;

  /// Purpose: Bind connection actions to application operations.
  /// Inputs: Labels, callbacks and test progress. Returns: Actions.
  /// Side effects: None. Notes: Does not perform network calls.
  const MyAppsWebDavConnectionActions({
    super.key,
    required this.saveLabel,
    required this.testLabel,
    required this.onSave,
    required this.onTest,
    required this.testing,
  });

  /// Purpose: Render save/test actions and busy indication.
  /// Inputs: context. Returns: A responsive pair of controls.
  /// Side effects: Invokes supplied callbacks. Notes: Disables testing while busy.
  @override
  Widget build(BuildContext context) => _pairedActions(
    FilledButton(onPressed: onSave, child: Text(saveLabel)),
    OutlinedButton(
      onPressed: testing ? null : onTest,
      child: testing
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(testLabel),
    ),
  );
}

/// WebDAV connection editor with application-owned controllers and labels.
class MyAppsWebDavSettings extends StatelessWidget {
  final TextEditingController urlController;
  final TextEditingController usernameController;
  final TextEditingController passwordController;
  final TextEditingController pathController;
  final String urlLabel;
  final String usernameLabel;
  final String passwordLabel;
  final String pathLabel;
  final String pathHint;
  final ValueChanged<String>? onUrlChanged;
  final Widget? afterUrl;

  /// Purpose: Bind connection fields without owning credentials or persistence.
  /// Inputs: Controllers, labels, remote path hint and optional endpoint content.
  /// Returns: Editor. Side effects: None.
  /// Notes: Controllers are created and disposed by the application.
  const MyAppsWebDavSettings({
    super.key,
    required this.urlController,
    required this.usernameController,
    required this.passwordController,
    required this.pathController,
    required this.urlLabel,
    required this.usernameLabel,
    required this.passwordLabel,
    required this.pathLabel,
    required this.pathHint,
    this.onUrlChanged,
    this.afterUrl,
  });

  /// Purpose: Render consistent WebDAV fields with optional application content.
  /// Inputs: context. Returns: Fields. Side effects: Edits supplied controllers.
  /// Notes: No network or storage calls; passwords stay obscured.
  @override
  Widget build(BuildContext context) => Column(
    children: [
      TextField(
        controller: urlController,
        decoration: InputDecoration(
          labelText: urlLabel,
          hintText: 'https://example.com/remote.php/dav/files/user',
        ),
        keyboardType: TextInputType.url,
        onChanged: onUrlChanged,
      ),
      if (afterUrl != null) ...[const SizedBox(height: 16), afterUrl!],
      const SizedBox(height: 12),
      TextField(
        controller: usernameController,
        decoration: InputDecoration(labelText: usernameLabel),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: passwordController,
        decoration: InputDecoration(labelText: passwordLabel),
        obscureText: true,
      ),
      const SizedBox(height: 12),
      TextField(
        controller: pathController,
        decoration: InputDecoration(labelText: pathLabel, hintText: pathHint),
      ),
    ],
  );
}

/// Shared automatic-sync preference; application callback owns its effects.
class MyAppsWebDavAutoSync extends StatelessWidget {
  final String title;
  final String description;
  final bool value;
  final ValueChanged<bool>? onChanged;

  /// Purpose: Bind the automatic-sync preference.
  /// Inputs: Text, value and callback. Returns: Control. Side effects: None.
  /// Notes: Does not save configuration or schedule synchronization.
  const MyAppsWebDavAutoSync({
    super.key,
    required this.title,
    required this.description,
    required this.value,
    required this.onChanged,
  });

  /// Purpose: Render the common automatic-sync control.
  /// Inputs: context. Returns: Switch tile. Side effects: Forwards changes.
  /// Notes: Inherits application theme.
  @override
  Widget build(BuildContext context) => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(title),
    subtitle: Text(description),
    value: value,
    onChanged: onChanged,
  );
}
