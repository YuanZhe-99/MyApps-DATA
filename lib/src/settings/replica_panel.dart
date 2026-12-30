import 'dart:async';
import 'dart:convert';
import 'dart:io' show HandshakeException, SocketException;

import 'package:http/http.dart' show ClientException;
import 'package:material_ui/material_ui.dart';

import '../replica/replica.dart';
import '../webdav/webdav_config.dart';

/// The host application owns all four translations and module display names.
typedef ReplicaLabels = ({
  String title,
  String intro,
  String configure,
  String start,
  String check,
  String disclosure,
  String localSource,
  String legacySource,
  String choose,
  String join,
  String initialize,
  String review,
  String reviewHint,
  String activate,
  String ready,
  String pending,
  String revision,
  String conflicts,
  String local,
  String cloud,
  String absent,
  String apply,
  String paused,
  String approve,
  String failure,
  String unsupported,
  String changed,
  String denied,
  String invalid,
  String cancel,
  String reconnect,
  String working,
  String Function(String) module,
});

/// Optional host translations for recoverable WebDAV setup errors.
typedef ReplicaErrorLabels = ({
  String address,
  String locked,
  String limited,
  String quota,
  String server,
  String network,
});

/// Recovery actions and phase descriptions supplied by the host application.
typedef ReplicaSetupLabels = ({
  String source,
  String verify,
  String publish,
  String install,
  String refresh,
  String recheck,
  String busy,
  String legacyConflict,
  String legacyUncertain,
  String localChanged,
  String remoteChanged,
  String legacyBusy,
  String legacyEmpty,
  String reconcile,
  String localReview,
});

/// The first action is always local. Server checks follow explicit consent.
class MyAppsReplicaPanel extends StatelessWidget {
  /// Purpose: Bind setup, review and restore approval to the current workspace.
  /// Inputs: Current form, consent gate, callbacks and localized text.
  /// Returns: Settings panel. Side effects: None. Notes: Never saves credentials in UI state.
  const MyAppsReplicaPanel({
    super.key,
    required this.workspace,
    required this.labels,
    this.errorLabels,
    this.setupLabels,
    this.pauseForPreview,
    required this.configured,
    required this.config,
    required this.ensure,
    required this.authorized,
    required this.onChanged,
    required this.busy,
  });
  final ReplicaWorkspace workspace;
  final ReplicaLabels labels;
  final ReplicaErrorLabels? errorLabels;
  final ReplicaSetupLabels? setupLabels;
  final Future<VoidCallback> Function()? pauseForPreview;
  final bool configured, busy;
  final WebDAVConfig Function() config;
  final Future<bool> Function(BuildContext, WebDAVConfig) ensure;
  final Future<bool> Function() authorized;
  final Future<void> Function() onChanged;

  /// Purpose: Open one modal flow above the app shell.
  /// Inputs: Current page context. Returns: Completion. Side effects: Pushes a route.
  /// Notes: Explicit consent is checked before any requests.
  Future<void> _open(BuildContext context) async {
    final endpoint = config();
    final changed = await Navigator.of(context, rootNavigator: true).push<bool>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _ReplicaFlow(panel: this, endpoint: endpoint),
      ),
    );
    if (changed == true) await onChanged();
  }

  /// Purpose: Show the actual active store, pending changes and any required review.
  /// Inputs: Presentation context. Returns: Responsive status card.
  /// Side effects: Listens to local commits. Notes: No timers or network requests during build.
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ReplicaStatus?>(
    valueListenable: workspace.state,
    builder: (context, status, _) {
      final theme = Theme.of(context);
      final active = status != null;
      final alert = active && (status.paused || status.conflicts > 0);
      final action = !active
          ? labels.start
          : status.paused
          ? labels.approve
          : status.conflicts > 0
          ? labels.review
          : null;
      return Card.filled(
        margin: const EdgeInsets.only(bottom: 16),
        color: alert
            ? theme.colorScheme.tertiaryContainer
            : theme.colorScheme.surfaceContainerHigh,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    active
                        ? Icons.cloud_done_outlined
                        : Icons.cloud_sync_outlined,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      labels.title,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                !configured
                    ? (active ? labels.reconnect : labels.configure)
                    : !active
                    ? labels.intro
                    : status.paused
                    ? labels.paused
                    : labels.ready,
              ),
              if (active) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 16,
                  runSpacing: 6,
                  children: [
                    Text('${labels.revision} ${status.remoteRevision}'),
                    Text('${labels.pending} ${status.pending}'),
                    if (status.conflicts != 0)
                      Text('${labels.conflicts} ${status.conflicts}'),
                  ],
                ),
              ],
              if (action != null && (configured || active)) ...[
                const SizedBox(height: 12),
                FilledButton.tonalIcon(
                  key: const ValueKey('replica-open'),
                  onPressed: busy ? null : () => _open(context),
                  icon: Icon(active ? Icons.rule : Icons.arrow_forward),
                  label: Text(action),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}

class _ReplicaFlow extends StatefulWidget {
  const _ReplicaFlow({required this.panel, required this.endpoint});
  final MyAppsReplicaPanel panel;
  final WebDAVConfig endpoint;
  @override
  State<_ReplicaFlow> createState() => _ReplicaFlowState();
}

class _ReplicaFlowState extends State<_ReplicaFlow> {
  ReplicaLabels get labels => widget.panel.labels;
  ReplicaWorkspace get workspace => widget.panel.workspace;
  late final ReplicaStatus? initial = workspace.state.value;
  bool checking = false, choose = false;
  bool rediscover = false;
  ReplicaSource? refreshSource;
  final scroll = ScrollController();
  String? error;
  late String step;
  ReplicaSetup? draft;
  VoidCallback? resumeUpdates;
  ReplicaReview? review;
  final selections = <ReplicaKey, bool>{};
  List<MapEntry<ReplicaKey, ReplicaConflict>> entries = const [];

  @override
  void dispose() {
    scroll.dispose();
    resumeUpdates?.call();
    resumeUpdates = null;
    draft?.dispose();
    super.dispose();
  }

  /// Purpose: Explain a failed step without exposing the account, URL or server reply.
  /// Inputs: Caught error. Returns: Localized advice and safe diagnostic fields.
  /// Side effects: None. Notes: Never interpolate exception text or request paths.
  String _failure(Object cause) {
    final hints = widget.panel.errorLabels;
    final setup = widget.panel.setupLabels;
    final details = [step];
    if (cause is ReplicaSetupException) {
      final module = cause.module;
      if (module != null &&
          (module == '@images' || workspace.codec.layout.containsKey(module))) {
        details.add(labels.module(module));
      }
    } else if (cause is ReplicaHttpException) {
      final method = cause.method;
      if (method != null &&
          const {'GET', 'MKCOL', 'PUT', 'DELETE'}.contains(method)) {
        details.add(method);
      }
      details.add('HTTP ${cause.status}');
    } else if (cause is HandshakeException) {
      details.add('TLS');
    }
    final advice = switch (cause) {
      ReplicaSetupException(:final issue) => switch (issue) {
        ReplicaSetupIssue.busy => setup?.busy ?? labels.changed,
        ReplicaSetupIssue.legacyConflict =>
          setup?.legacyConflict ?? labels.changed,
        ReplicaSetupIssue.legacyUncertain =>
          setup?.legacyUncertain ?? labels.changed,
        ReplicaSetupIssue.localChanged => setup?.localChanged ?? labels.changed,
        ReplicaSetupIssue.remoteChanged =>
          setup?.remoteChanged ?? labels.changed,
        ReplicaSetupIssue.legacyBusy => setup?.legacyBusy ?? labels.changed,
        ReplicaSetupIssue.legacyEmpty => setup?.legacyEmpty ?? labels.invalid,
        ReplicaSetupIssue.connectionChanged => labels.reconnect,
      },
      UnsupportedError() => labels.unsupported,
      ReplicaHttpException(:final status) => switch (status) {
        401 || 403 => labels.denied,
        423 => hints?.locked ?? labels.changed,
        429 => hints?.limited ?? labels.changed,
        507 => hints?.quota ?? labels.failure,
        412 => labels.changed,
        408 || 504 => hints?.network ?? labels.failure,
        >= 300 && < 400 ||
        400 ||
        404 ||
        405 ||
        409 => hints?.address ?? labels.configure,
        _ => hints?.server ?? labels.failure,
      },
      ArgumentError() => hints?.address ?? labels.configure,
      HandshakeException() ||
      SocketException() ||
      TimeoutException() ||
      ClientException() => hints?.network ?? labels.failure,
      FormatException() || TypeError() => labels.invalid,
      StateError() => labels.changed,
      _ => labels.failure,
    };
    return [
      details.join(' · '),
      advice,
      if (rediscover && setup != null) setup.reconcile,
    ].join('\n');
  }

  /// Purpose: Guard repeated taps and report safe actionable errors.
  /// Inputs: Localized step and requested operation. Returns: Completion. Side effects: Updates progress.
  /// Notes: Retain safe choices. After publication, always rediscover the winning library.
  Future<void> _run(String label, Future<void> Function() action) async {
    if (checking) return;
    if (scroll.hasClients) scroll.jumpTo(0);
    setState(() {
      step = label;
      checking = true;
      error = null;
      rediscover = false;
    });
    try {
      await action();
    } catch (e) {
      if (!mounted) return;
      final failed = draft;
      final issue = e is ReplicaSetupException ? e.issue : null;
      final published =
          failed != null && failed.phase != ReplicaSetupPhase.verifying;
      rediscover = published || issue == ReplicaSetupIssue.remoteChanged;
      error = _failure(e);
      if (issue == ReplicaSetupIssue.busy && failed != null) return;
      resumeUpdates?.call();
      resumeUpdates = null;
      if (failed != null &&
          !rediscover &&
          failed.source != ReplicaSource.registered) {
        refreshSource = failed.source;
      }
      if (rediscover || failed?.source == ReplicaSource.registered) {
        refreshSource = null;
        choose = false;
      }
      await failed?.dispose();
      draft = null;
      review = null;
      entries = const [];
      selections.clear();
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  /// Purpose: Require a device-specific acknowledgement before discovery.
  /// Inputs: Selected form values. Returns: Completion. Side effects: Reads registration.
  /// Notes: A registered application always joins its existing dataset.
  Future<void> _check() async {
    refreshSource = null;
    final config = widget.endpoint;
    if (!config.isConfigured) {
      error = labels.configure;
      return;
    }
    if (!await widget.panel.ensure(context, config) || !mounted) return;
    final id = await workspace.inspect(
      config,
      authorized: widget.panel.authorized,
    );
    if (!mounted) return;
    if (id == null) {
      choose = true;
    } else {
      step = labels.join;
      await _prepare(ReplicaSource.registered, id);
    }
  }

  /// Purpose: Rebuild a discarded preview without replaying an activation.
  /// Inputs: None. Returns: Completion. Side effects: Reads the selected source.
  /// Notes: The newly reviewed data always needs a separate confirmation.
  Future<void> _refresh() => _prepare(refreshSource!);

  /// Purpose: Stage only the explicitly selected source.
  /// Inputs: Source and optional registered dataset ID. Returns: Completion.
  /// Side effects: Drains optional background updates and validates data.
  /// Notes: Keep the picker on failure. Always release the host if the route closes.
  Future<void> _prepare(ReplicaSource source, [String? id]) async {
    if (source != ReplicaSource.registered) {
      choose = true;
      if (source != refreshSource) refreshSource = null;
    }
    final pause = widget.panel.pauseForPreview;
    if (pause != null && resumeUpdates == null) {
      final release = await pause();
      if (!mounted) {
        release();
        return;
      }
      resumeUpdates = release;
    }
    final result = await workspace.prepare(
      widget.endpoint,
      source,
      dataset: id,
      authorized: widget.panel.authorized,
    );
    if (!mounted) {
      await result.dispose();
      return;
    }
    refreshSource = null;
    draft = result;
    _show(result.review);
  }

  void _show(ReplicaReview value) {
    review = value;
    entries = value.entries.entries.toList(growable: false);
  }

  /// Purpose: Activate only the displayed version or apply reviewed conflict choices.
  /// Inputs: Current selection. Returns: Completion. Side effects: May publish or commit changes.
  /// Notes: A stale revision requires a fresh preview.
  Future<void> _apply() async {
    final selected = selections.keys.where((k) => selections[k]!).toSet();
    if (initial?.paused == true) {
      await workspace.approveRestore(initial!.revision);
    } else if (initial != null) {
      await workspace.resolveReview(review!, selected);
    } else {
      await draft!.activate(
        keepLocal: selected,
        onPhase: (phase) {
          final setup = widget.panel.setupLabels;
          if (setup == null || !mounted) return;
          setState(
            () => step = switch (phase) {
              ReplicaSetupPhase.verifying => setup.verify,
              ReplicaSetupPhase.publishing => setup.publish,
              ReplicaSetupPhase.installing => setup.install,
            },
          );
        },
      );
      await draft!.dispose();
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  /// Purpose: Render differences lazily with explicit per-key conflict resolution.
  /// Inputs: Reviewed pair. Returns: Details tile. Side effects: Updates local selections.
  /// Notes: A cloud-only entry cannot be deleted by joining a new device.
  Widget _row(MapEntry<ReplicaKey, ReplicaConflict> entry) {
    final key = entry.key;
    final pair = entry.value;
    final record = pair.local ?? pair.remote;
    final title =
        record?['name'] ?? record?['title'] ?? record?['displayName'] ?? key.id;
    final local = selections[key] ?? (initial == null ? false : null);
    String describe(ReplicaValue? value) => value == null
        ? labels.absent
        : const JsonEncoder.withIndent('  ').convert(value);
    return Card.outlined(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ExpansionTile(
            key: PageStorageKey(key),
            title: Text('$title', maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text(widget.panel.labels.module(key.module)),
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            children: [
              for (final choice in [true, false]) ...[
                Text(
                  choice ? labels.local : labels.cloud,
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                SelectableText(describe(choice ? pair.local : pair.remote)),
                const SizedBox(height: 8),
              ],
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final side in [true, false])
                  if (initial != null || !side || pair.local != null)
                    ChoiceChip(
                      label: Text(
                        '${side ? labels.local : labels.cloud}${(side ? pair.local : pair.remote) == null ? ' · ${labels.absent}' : ''}',
                      ),
                      selected: local == side,
                      onSelected: checking
                          ? null
                          : (_) => setState(() => selections[key] = side),
                    ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Purpose: Keep navigation and review actions reachable in a narrow pane.
  /// Inputs: Theme and locale. Returns: A scrollable setup page.
  /// Side effects: None. Notes: Setup never starts automatically from build.
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final config = widget.endpoint;
    final uri = Uri.tryParse(config.serverUrl);
    final target =
        uri == null ||
            !uri.hasAuthority ||
            uri.userInfo.isNotEmpty ||
            uri.hasQuery ||
            uri.hasFragment
        ? null
        : uri.replace(
            pathSegments: [
              ...uri.pathSegments.where((s) => s.isNotEmpty),
              ...config.remotePath.split('/').where((s) => s.isNotEmpty),
              'v2',
              '',
            ],
          );
    final reviewing = review != null;
    final setup = widget.panel.setupLabels;
    final refreshing = refreshSource != null;
    final stage = reviewing || refreshing
        ? 3
        : choose
        ? 2
        : 1;
    final paused = initial?.paused == true;
    final heading = paused
        ? labels.paused
        : initial != null
        ? labels.conflicts
        : reviewing
        ? draft!.source == ReplicaSource.registered
              ? labels.join
              : labels.initialize
        : refreshing
        ? refreshSource == ReplicaSource.local
              ? labels.localSource
              : labels.legacySource
        : choose
        ? labels.choose
        : labels.disclosure;
    final ready =
        initial == null || paused || selections.length == entries.length;
    final nextLabel = paused
        ? labels.approve
        : reviewing
        ? initial == null
              ? labels.activate
              : labels.apply
        : refreshing
        ? setup?.refresh ?? labels.review
        : rediscover
        ? setup?.recheck ?? labels.check
        : initial == null
        ? labels.check
        : labels.review;
    return PopScope(
      canPop: !checking,
      child: Scaffold(
        appBar: AppBar(
          title: Text(labels.title),
          automaticallyImplyLeading: false,
          leading: IconButton(
            tooltip: labels.cancel,
            onPressed: checking ? null : () => Navigator.pop(context),
            icon: const Icon(Icons.close),
          ),
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                children: [
                  if (checking) const LinearProgressIndicator(),
                  if (initial == null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                      child: Row(
                        children: [
                          Text('$stage / 3', style: theme.textTheme.labelLarge),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              checking
                                  ? step
                                  : (stage == 1
                                        ? labels.check
                                        : stage == 2
                                        ? setup?.source ?? labels.start
                                        : labels.review),
                              style: theme.textTheme.titleSmall,
                            ),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: ListView.builder(
                      controller: scroll,
                      padding: const EdgeInsets.all(16),
                      itemCount: 1 + (reviewing ? entries.length : 0),
                      itemBuilder: (context, index) {
                        if (index > 0) return _row(entries[index - 1]);
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (error != null)
                              Semantics(
                                container: true,
                                liveRegion: true,
                                child: Card.filled(
                                  margin: const EdgeInsets.only(bottom: 16),
                                  color: theme.colorScheme.errorContainer,
                                  child: Padding(
                                    padding: const EdgeInsets.all(14),
                                    child: Text(
                                      error!,
                                      style: TextStyle(
                                        color:
                                            theme.colorScheme.onErrorContainer,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            Icon(
                              paused
                                  ? Icons.pause_circle_outline
                                  : Icons.cloud_sync_outlined,
                              size: 40,
                              color: theme.colorScheme.primary,
                            ),
                            const SizedBox(height: 16),
                            Text(heading, style: theme.textTheme.titleMedium),
                            if (target != null)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 14,
                                ),
                                child: SelectableText(
                                  '$target',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: theme.colorScheme.primary,
                                  ),
                                ),
                              ),
                            if (checking)
                              Semantics(
                                liveRegion: true,
                                child: Text(labels.working),
                              ),
                            if (reviewing) ...[
                              if (draft != null)
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  children: [
                                    for (final item in draft!.counts.entries)
                                      Chip(
                                        label: Text(
                                          '${labels.module(item.key)} · ${item.value}',
                                        ),
                                      ),
                                  ],
                                ),
                              const SizedBox(height: 12),
                              if (entries.isNotEmpty)
                                Text(
                                  '${labels.review} · ${entries.length}',
                                  style: theme.textTheme.titleSmall,
                                ),
                              if (initial == null)
                                Text(
                                  draft?.source == ReplicaSource.local &&
                                          setup != null
                                      ? setup.localReview
                                      : labels.reviewHint,
                                ),
                              const SizedBox(height: 12),
                            ] else if (refreshing) ...[
                              const SizedBox(height: 12),
                              TextButton(
                                key: const ValueKey('replica-change-source'),
                                onPressed: checking
                                    ? null
                                    : () => setState(() {
                                        refreshSource = null;
                                        error = null;
                                      }),
                                child: Text(setup?.source ?? labels.start),
                              ),
                            ] else if (choose) ...[
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                key: const ValueKey('replica-local'),
                                onPressed: checking
                                    ? null
                                    : () => _run(
                                        labels.localSource,
                                        () => _prepare(ReplicaSource.local),
                                      ),
                                icon: const Icon(Icons.phone_android),
                                label: Text(labels.localSource),
                              ),
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                key: const ValueKey('replica-legacy'),
                                onPressed: checking
                                    ? null
                                    : () => _run(
                                        labels.legacySource,
                                        () =>
                                            _prepare(ReplicaSource.legacyCloud),
                                      ),
                                icon: const Icon(Icons.cloud_download_outlined),
                                label: Text(labels.legacySource),
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ),
                  if (!choose || reviewing || refreshing)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          key: const ValueKey('replica-next'),
                          onPressed: checking || (reviewing && !ready)
                              ? null
                              : () => _run(
                                  nextLabel,
                                  paused || reviewing
                                      ? _apply
                                      : refreshing
                                      ? _refresh
                                      : initial == null
                                      ? _check
                                      : () async =>
                                            _show(await workspace.review()),
                                ),
                          child: Text(nextLabel),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
