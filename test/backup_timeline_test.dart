import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:myapps_data/myapps_data.dart';

void main() {
  final recent = BackupInfo(
    file: File('new'),
    date: DateTime(2026, 12, 29, 13, 15),
    sizeBytes: 320,
    changedRecords: 2,
    beforeRestore: true,
  );
  final older = BackupInfo(
    file: File('old'),
    date: DateTime(2026, 12, 28, 10),
    sizeBytes: 1024,
  );
  final bad = BackupInfo(
    file: File('bad'),
    date: DateTime(2026, 12, 29, 15),
    sizeBytes: 42,
    corrupt: true,
  );

  Widget screen({
    required List<BackupInfo> entries,
    double scale = 1,
    Future<void> Function()? create,
    Future<void> Function(BackupInfo)? restore,
    Future<void> Function(BackupInfo)? delete,
  }) => MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(scale)),
      child: Scaffold(
        body: MyAppsBackupTimeline(
          backups: entries,
          settings: const SizedBox.shrink(),
          padding: const EdgeInsets.all(12),
          note: 'Only this device',
          latestLabel: 'Latest backup',
          historyLabel: 'History',
          fullLabel: 'Full',
          incrementalLabel: 'Incremental',
          protectionLabel: 'Before restore',
          changedLabel: (count) => '$count changes',
          createLabel: 'Create backup',
          emptyLabel: 'No backups',
          corruptLabel: 'Corrupt',
          restoreLabel: 'Restore',
          deleteLabel: 'Delete',
          failureLabel: 'Could not finish',
          onCreate: create ?? () async {},
          onRestore: restore ?? (_) async {},
          onDelete: delete ?? (_) async {},
        ),
      ),
    ),
  );

  testWidgets(
    'mixed history filters, marks protected points and dispatches the selected row',
    (tester) async {
      BackupInfo? restored;
      BackupInfo? removed;
      await tester.pumpWidget(
        screen(
          entries: [bad, recent, older],
          restore: (b) async {
            restored = b;
          },
          delete: (b) async {
            removed = b;
          },
        ),
      );
      expect(find.textContaining('Before restore'), findsOneWidget);
      expect(find.textContaining('2 changes'), findsOneWidget);
      expect(find.textContaining('1:15 PM'), findsNWidgets(2));
      await tester.tap(find.byType(PopupMenuButton<bool>).first);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PopupMenuItem<bool>>(find.byType(PopupMenuItem<bool>).first)
            .enabled,
        isFalse,
      );
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(removed, same(bad));
      await tester.tap(find.text('Incremental'));
      await tester.pumpAndSettle();
      expect(find.text('Corrupt'), findsNothing);
      await tester.tap(find.byType(PopupMenuButton<bool>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore'));
      await tester.pumpAndSettle();
      expect(restored, same(recent));
    },
  );

  testWidgets('empty state guards double taps and reports failed actions', (
    tester,
  ) async {
    final wait = Completer<void>();
    var attempts = 0;
    await tester.pumpWidget(
      screen(
        entries: [],
        create: () async {
          attempts++;
          await wait.future;
        },
      ),
    );
    expect(find.text('No backups'), findsOneWidget);
    await tester.tap(find.text('Create backup'));
    await tester.pump();
    await tester.tap(find.text('Create backup'));
    expect(attempts, 1);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    wait.completeError(StateError('private exception'));
    await tester.pumpAndSettle();
    expect(find.text('Could not finish'), findsOneWidget);
    expect(find.textContaining('private exception'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('large text fits a narrow pane and history remains reachable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(300, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(screen(entries: [recent, older], scale: 2));
    await tester.scrollUntilVisible(find.textContaining('Before restore'), 160);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
