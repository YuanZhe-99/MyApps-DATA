import 'package:material_ui/material_ui.dart';

import '../backup/backup_engine.dart';

/// A local backup history with caller-owned storage, dialogs and translations.
class MyAppsBackupTimeline extends StatefulWidget {
  /// Purpose: Bind a newest-first history to localized actions and preferences.
  /// Inputs: Backup metadata, labels, settings and asynchronous callbacks.
  /// Returns: A scrollable timeline.
  /// Side effects: None.
  /// Notes: The parent supplies the app-specific width cap and navigation insets.
  const MyAppsBackupTimeline({
    super.key,
    required this.backups,
    required this.settings,
    required this.note,
    required this.latestLabel,
    required this.historyLabel,
    required this.fullLabel,
    required this.incrementalLabel,
    required this.protectionLabel,
    required this.changedLabel,
    required this.createLabel,
    required this.emptyLabel,
    required this.corruptLabel,
    required this.restoreLabel,
    required this.deleteLabel,
    required this.failureLabel,
    required this.onCreate,
    required this.onRestore,
    required this.onDelete,
    required this.padding,
  });

  final List<BackupInfo> backups;
  final Widget settings;
  final String note, latestLabel, historyLabel, fullLabel, incrementalLabel;
  final String protectionLabel, createLabel, emptyLabel, corruptLabel;
  final String restoreLabel, deleteLabel, failureLabel;
  final String Function(int count) changedLabel;
  final Future<void> Function() onCreate;
  final Future<void> Function(BackupInfo backup) onRestore, onDelete;
  final EdgeInsets padding;

  /// Purpose: Hold the current selection and in-flight action.
  /// Inputs: None.
  /// Returns: The page state.
  /// Side effects: None.
  /// Notes: Each settings pane owns its own filter.
  @override
  State<MyAppsBackupTimeline> createState() => _BackupTimelineState();
}

class _BackupTimelineState extends State<MyAppsBackupTimeline> {
  bool? _incremental;
  bool _busy = false;

  /// Purpose: Keep creation, deletion and recovery mutually exclusive in the UI.
  /// Inputs: Operation controlled by the parent page.
  /// Returns: Completion, including dismissed dialogs.
  /// Side effects: Disables controls and reports failures without exposing paths.
  /// Notes: The engine independently protects data operations.
  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(widget.failureLabel)));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Purpose: Render daily groups with a latest-point summary and format filter.
  /// Inputs: Current locale, text scale and color scheme.
  /// Returns: A lazy list of backup actions and entries.
  /// Side effects: Only explicit interactions start work.
  /// Notes: Excludes corrupt entries from the latest-point summary.
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final local = MaterialLocalizations.of(context);
    final latest = widget.backups.where((item) => !item.corrupt).firstOrNull;
    final mixed =
        widget.backups.any((b) => b.changedRecords == null) &&
        widget.backups.any((b) => b.changedRecords != null);
    final filter = mixed ? _incremental : null;
    final visible = filter == null
        ? widget.backups
        : widget.backups
              .where((b) => (b.changedRecords != null) == filter)
              .toList(growable: false);
    return ListView.builder(
      padding: widget.padding,
      itemCount: 1 + visible.length,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Card.filled(
                margin: EdgeInsets.zero,
                color: colors.primaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.history, color: colors.onPrimaryContainer),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              widget.latestLabel,
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: colors.onPrimaryContainer,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        latest == null
                            ? widget.emptyLabel
                            : '${local.formatMediumDate(latest.date.toLocal())} · ${TimeOfDay.fromDateTime(latest.date.toLocal()).format(context)}',
                        style: theme.textTheme.titleLarge?.copyWith(
                          color: colors.onPrimaryContainer,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        widget.note,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: _busy
                            ? null
                            : () => _perform(widget.onCreate),
                        icon: const Icon(Icons.add),
                        label: Text(widget.createLabel),
                      ),
                    ],
                  ),
                ),
              ),
              if (_busy) const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Card.filled(
                margin: EdgeInsets.zero,
                child: AbsorbPointer(absorbing: _busy, child: widget.settings),
              ),
              const SizedBox(height: 22),
              Semantics(
                header: true,
                child: Text(
                  widget.historyLabel,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              if (mixed)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final incremental in [false, true])
                        FilterChip(
                          label: Text(
                            incremental
                                ? widget.incrementalLabel
                                : widget.fullLabel,
                          ),
                          selected: filter == incremental,
                          onSelected: _busy
                              ? null
                              : (active) => setState(
                                  () => _incremental = active
                                      ? incremental
                                      : null,
                                ),
                        ),
                    ],
                  ),
                ),
            ],
          );
        }
        final item = visible[index - 1];
        final date = item.date.toLocal();
        final first =
            index == 1 ||
            !DateUtils.isSameDay(date, visible[index - 2].date.toLocal());
        final last =
            index == visible.length ||
            !DateUtils.isSameDay(date, visible[index].date.toLocal());
        final label = item.beforeRestore
            ? widget.protectionLabel
            : item.changedRecords == null
            ? widget.fullLabel
            : widget.incrementalLabel;
        final icon = item.corrupt
            ? Icons.error_outline
            : item.beforeRestore
            ? Icons.shield_outlined
            : item.changedRecords == null
            ? Icons.inventory_2_outlined
            : Icons.history;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (first)
              Padding(
                padding: const EdgeInsets.only(top: 16, bottom: 6),
                child: Semantics(
                  header: true,
                  child: Text(
                    local.formatFullDate(date),
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: colors.primary,
                    ),
                  ),
                ),
              ),
            Material(
              color: colors.surfaceContainerLow,
              borderRadius: BorderRadius.vertical(
                top: Radius.circular(first ? 18 : 4),
                bottom: Radius.circular(last ? 18 : 4),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 6, 10),
                child: Row(
                  children: [
                    Icon(
                      icon,
                      color: item.corrupt ? colors.error : colors.primary,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${TimeOfDay.fromDateTime(date).format(context)} · $label',
                            style: theme.textTheme.titleSmall,
                          ),
                          const SizedBox(height: 3),
                          Text(
                            item.corrupt
                                ? widget.corruptLabel
                                : [
                                    if (item.changedRecords != null)
                                      widget.changedLabel(item.changedRecords!),
                                    item.displaySize,
                                  ].join(' · '),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: item.corrupt
                                  ? colors.error
                                  : colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuButton<bool>(
                      enabled: !_busy,
                      tooltip: local.moreButtonTooltip,
                      onSelected: (restore) => _perform(
                        () => restore
                            ? widget.onRestore(item)
                            : widget.onDelete(item),
                      ),
                      itemBuilder: (context) => [
                        PopupMenuItem(
                          value: true,
                          enabled: !item.corrupt,
                          child: Text(widget.restoreLabel),
                        ),
                        PopupMenuItem(
                          value: false,
                          child: Text(
                            widget.deleteLabel,
                            style: TextStyle(color: colors.error),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 2),
          ],
        );
      },
    );
  }
}
