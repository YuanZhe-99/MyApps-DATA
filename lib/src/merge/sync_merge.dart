/// Purpose: Generic three-way record merge engine extracted from MyAnime,
/// MyDay, and MyDevice.
/// Inputs: Local/remote/base record lists plus id/timestamp/display callbacks.
/// Returns: A merged list and any unresolved conflicts.
/// Side effects: None (pure transform).
/// Notes: P2.3 unifies the three near-identical `mergeRecords<T>` variants.
/// MyAnime and MyDay are byte-identical; MyDevice is a strict superset that adds
/// an optional `mergeUnknownFields` callback for model-level `extraJson`
/// preservation. This implementation adopts the superset signature so all three
/// apps' call sites work unchanged (the callback is optional/nullable).
/// Deletion semantics, identical-content suppression, and `autoResolve` defaults
/// are pinned by P0.1 (matrix §E); app-specific merge wrappers and
/// `mergeAssignments` stay app-side.
library;

import 'dart:convert';

import '../json/json_preservation.dart';

/// Classification of how a record-level merge conflict arose.
enum RecordConflictKind {
  /// Both sides modified an existing base record with differing content.
  bothModified,

  /// Both sides added/possessed the same ID with differing content and no base.
  noBaseDivergence,

  /// Local deleted a base record while remote modified it.
  localDeletedRemoteModified,

  /// Remote deleted a base record while local modified it.
  remoteDeletedLocalModified,
}

/// Exception thrown when an input list to [mergeRecords] contains duplicate or
/// empty record IDs that would otherwise silently overwrite each other.
class DuplicateRecordIdException implements Exception {
  /// Purpose: Create a duplicate-ID exception identifying the offending source
  /// and ID.
  /// Inputs: [source] (`local`, `remote`, or `base`) and [recordId].
  /// Returns: A new [DuplicateRecordIdException].
  /// Side effects: None.
  /// Notes: None.
  const DuplicateRecordIdException(this.source, this.recordId);

  /// Input side where the duplicate or empty ID was encountered.
  final String source;

  /// Offending record ID (empty string when blank).
  final String recordId;

  /// Purpose: Return a readable error message for sync error reporting.
  /// Inputs: None.
  /// Returns: Formatted message.
  /// Side effects: None.
  /// Notes: None.
  @override
  String toString() => recordId.isEmpty
      ? 'Empty record ID encountered in $source data'
      : 'Duplicate record ID "$recordId" encountered in $source data';
}

/// A delete-versus-modify conflict when strict deletion conflict detection is
/// enabled.
class RecordDeletionConflict<T> {
  /// Purpose: Create a delete-versus-modify conflict descriptor.
  /// Inputs: [id], [survivingRecord], [deletedLocally], [displayName], [kind].
  /// Returns: A new [RecordDeletionConflict].
  /// Side effects: None.
  /// Notes: Separate from [RecordConflict] so existing UI callers expecting
  /// non-null local and remote records stay source-compatible (invariant I7).
  const RecordDeletionConflict({
    required this.id,
    required this.survivingRecord,
    required this.deletedLocally,
    required this.displayName,
    required this.kind,
  });

  /// ID of the affected record.
  final String id;

  /// Modified record from the side that kept and edited it.
  final T survivingRecord;

  /// True when local deleted the record and remote modified it; false when
  /// remote deleted it and local modified it.
  final bool deletedLocally;

  /// Human-readable name for UI conflict dialogs.
  final String displayName;

  /// Specific deletion-conflict kind.
  final RecordConflictKind kind;
}

/// A single record-level conflict: same ID, both sides changed since base.
class RecordConflict<T> {
  /// ID of the conflicted record (value of the `getId` callback).
  final String id;

  /// Local version of the record.
  final T localRecord;

  /// Remote version of the record.
  final T remoteRecord;

  /// Human-readable name for UI conflict dialogs.
  final String displayName;

  /// How this conflict arose (defaults to [RecordConflictKind.bothModified]).
  final RecordConflictKind kind;

  /// Purpose: Create a record conflict instance.
  /// Inputs: [id], [localRecord], [remoteRecord], [displayName], optional
  /// [kind].
  /// Returns: A new [RecordConflict] instance.
  /// Side effects: None.
  /// Notes: None.
  const RecordConflict({
    required this.id,
    required this.localRecord,
    required this.remoteRecord,
    required this.displayName,
    this.kind = RecordConflictKind.bothModified,
  });
}

/// Result of merging a list of records.
class RecordMergeResult<T> {
  /// Merged records (winning side for each ID, excluding deletions).
  final List<T> merged;

  /// Two-sided conflicts that require manual resolution.
  final List<RecordConflict<T>> conflicts;

  /// Delete-versus-modify conflicts populated when `conflictOnDeleteModify` is
  /// enabled and `autoResolve` is false.
  final List<RecordDeletionConflict<T>> deletionConflicts;

  /// Purpose: Create a record merge result instance.
  /// Inputs: [merged], [conflicts], optional [deletionConflicts].
  /// Returns: A new [RecordMergeResult] instance.
  /// Side effects: None.
  /// Notes: None.
  const RecordMergeResult({
    required this.merged,
    this.conflicts = const [],
    this.deletionConflicts = const [],
  });

  /// Purpose: Report whether any two-sided or deletion conflicts exist.
  /// Inputs: None.
  /// Returns: True when either conflict list is non-empty.
  /// Side effects: None.
  /// Notes: None.
  bool get hasAnyConflicts =>
      conflicts.isNotEmpty || deletionConflicts.isNotEmpty;
}

/// Purpose: Index a list of records by ID while validating uniqueness when
/// [rejectDuplicateIds] is enabled.
/// Inputs: [records], [source] label, [getId], [rejectDuplicateIds].
/// Returns: ID-to-record map preserving insertion order.
/// Side effects: Throws [DuplicateRecordIdException] on duplicate/empty IDs
/// when [rejectDuplicateIds] is true.
/// Notes: Internal helper.
Map<String, T> _indexRecords<T>(
  List<T> records,
  String source,
  String Function(T) getId, {
  required bool rejectDuplicateIds,
}) {
  final map = <String, T>{};
  for (final record in records) {
    final id = getId(record);
    if (rejectDuplicateIds) {
      if (id.isEmpty || map.containsKey(id)) {
        throw DuplicateRecordIdException(source, id);
      }
    }
    map[id] = record;
  }
  return map;
}

/// Purpose: Compare two records for semantic content equality using
/// [contentEquals] or canonicalized [serialize] output.
/// Inputs: [a], [b], optional [contentEquals], optional [serialize].
/// Returns: True when both records represent identical content.
/// Side effects: None.
/// Notes: Internal helper; normalizes JSON map key order when [serialize]
/// returns JSON strings.
bool _recordsHaveSameContent<T>(
  T a,
  T b, {
  bool Function(T a, T b)? contentEquals,
  String Function(T)? serialize,
}) {
  if (contentEquals != null) return contentEquals(a, b);
  if (serialize == null) return false;
  final sa = serialize(a);
  final sb = serialize(b);
  if (sa == sb) return true;
  try {
    return canonicalJsonEncode(jsonDecode(sa)) ==
        canonicalJsonEncode(jsonDecode(sb));
  } catch (_) {
    return false;
  }
}

/// Purpose: Three-way merge a list of records by ID using `modifiedAt` and
/// optional semantic content comparison.
/// Inputs: [local], [remote], [base], [getId], [getModifiedAt],
/// [getDisplayName], [autoResolve], optional [serialize], optional
/// [contentEquals], optional [mergeUnknownFields], optional
/// [conflictOnNoBaseDivergence], optional [conflictOnDeleteModify], and
/// optional [rejectDuplicateIds].
/// Returns: A [RecordMergeResult] with the merged list and any conflicts.
/// Side effects: Throws [DuplicateRecordIdException] when [rejectDuplicateIds]
/// is true and an input list contains duplicate or empty record IDs.
/// Notes: Default behavior preserves P0.1 matrix §E exactly:
/// - Only local changed -> use local.
/// - Only remote changed -> use remote.
/// - Both changed, identical content -> no conflict (use local).
/// - Both changed, different content -> conflict (or LWW when [autoResolve]).
/// - Neither changed -> use local.
/// - New record on one side only -> include it.
/// - Record deleted on one side, unchanged on other -> exclude.
/// - Record deleted on one side, modified on other -> keep modification (or
///   emit [RecordDeletionConflict] when [conflictOnDeleteModify] is true and
///   [autoResolve] is false).
/// - Deleted both sides -> exclude.
/// - No base (first sync / both added same ID) -> LWW by `modifiedAt` (ties go
///   to remote), or emit [RecordConflictKind.noBaseDivergence] when
///   [conflictOnNoBaseDivergence] is true and contents differ.
/// When [contentEquals] is supplied, modifications whose timestamps rolled back
/// or stayed equal to base are still detected via content inequality.
RecordMergeResult<T> mergeRecords<T>({
  required List<T> local,
  required List<T> remote,
  required List<T>? base,
  required String Function(T) getId,
  required DateTime Function(T) getModifiedAt,
  required String Function(T) getDisplayName,
  T Function(T primary, T secondary, T? base)? mergeUnknownFields,
  bool autoResolve = false,
  String Function(T)? serialize,
  bool Function(T a, T b)? contentEquals,
  bool conflictOnNoBaseDivergence = false,
  bool conflictOnDeleteModify = false,
  bool rejectDuplicateIds = true,
}) {
  final localMap = _indexRecords(
    local,
    'local',
    getId,
    rejectDuplicateIds: rejectDuplicateIds,
  );
  final remoteMap = _indexRecords(
    remote,
    'remote',
    getId,
    rejectDuplicateIds: rejectDuplicateIds,
  );
  final baseMap = base != null
      ? _indexRecords(
          base,
          'base',
          getId,
          rejectDuplicateIds: rejectDuplicateIds,
        )
      : <String, T>{};

  final allIds = {...localMap.keys, ...remoteMap.keys, ...baseMap.keys};
  final merged = <T>[];
  final conflicts = <RecordConflict<T>>[];
  final deletionConflicts = <RecordDeletionConflict<T>>[];
  T preserveUnknown(T primary, T secondary, T? base) =>
      mergeUnknownFields?.call(primary, secondary, base) ?? primary;

  bool changedFromBase(T current, T baseRecord) {
    if (getModifiedAt(current).isAfter(getModifiedAt(baseRecord))) {
      return true;
    }
    if (contentEquals != null && !contentEquals(current, baseRecord)) {
      return true;
    }
    return false;
  }

  for (final id in allIds) {
    final l = localMap[id];
    final r = remoteMap[id];
    final b = baseMap[id];

    if (l != null && r != null) {
      // Both sides have the record.
      if (b != null) {
        // Three-way: check who changed from base.
        final localChanged = changedFromBase(l, b);
        final remoteChanged = changedFromBase(r, b);

        if (localChanged && remoteChanged) {
          if (_recordsHaveSameContent(
            l,
            r,
            contentEquals: contentEquals,
            serialize: serialize,
          )) {
            // Identical content on both sides is not a real conflict.
            merged.add(preserveUnknown(l, r, b));
          } else if (autoResolve) {
            final primary = getModifiedAt(l).isAfter(getModifiedAt(r)) ? l : r;
            final secondary = identical(primary, l) ? r : l;
            merged.add(preserveUnknown(primary, secondary, b));
          } else {
            conflicts.add(
              RecordConflict(
                id: id,
                localRecord: preserveUnknown(l, r, b),
                remoteRecord: preserveUnknown(r, l, b),
                displayName: getDisplayName(l),
                kind: RecordConflictKind.bothModified,
              ),
            );
          }
        } else if (localChanged) {
          merged.add(preserveUnknown(l, r, b));
        } else if (remoteChanged) {
          merged.add(preserveUnknown(r, l, b));
        } else {
          merged.add(preserveUnknown(l, r, b)); // neither changed
        }
      } else {
        // No base - first sync or both added same ID.
        final same = _recordsHaveSameContent(
          l,
          r,
          contentEquals: contentEquals,
          serialize: serialize,
        );
        if (same) {
          final primary = getModifiedAt(l).isAfter(getModifiedAt(r)) ? l : r;
          final secondary = identical(primary, l) ? r : l;
          merged.add(preserveUnknown(primary, secondary, null));
        } else if (conflictOnNoBaseDivergence && !autoResolve) {
          conflicts.add(
            RecordConflict(
              id: id,
              localRecord: preserveUnknown(l, r, null),
              remoteRecord: preserveUnknown(r, l, null),
              displayName: getDisplayName(l),
              kind: RecordConflictKind.noBaseDivergence,
            ),
          );
        } else {
          final primary = getModifiedAt(l).isAfter(getModifiedAt(r)) ? l : r;
          final secondary = identical(primary, l) ? r : l;
          merged.add(preserveUnknown(primary, secondary, null));
        }
      }
    } else if (l != null && r == null) {
      if (b != null) {
        // Was in base, missing from remote -> deleted remotely.
        final localChanged = changedFromBase(l, b);
        if (localChanged) {
          if (conflictOnDeleteModify && !autoResolve) {
            deletionConflicts.add(
              RecordDeletionConflict(
                id: id,
                survivingRecord: l,
                deletedLocally: false,
                displayName: getDisplayName(l),
                kind: RecordConflictKind.remoteDeletedLocalModified,
              ),
            );
          } else {
            merged.add(l); // modified locally after remote deleted -> keep
          }
        }
        // else: not modified locally, remote deleted -> exclude
      } else {
        merged.add(l); // new locally -> include
      }
    } else if (l == null && r != null) {
      if (b != null) {
        // Was in base, missing from local -> deleted locally.
        final remoteChanged = changedFromBase(r, b);
        if (remoteChanged) {
          if (conflictOnDeleteModify && !autoResolve) {
            deletionConflicts.add(
              RecordDeletionConflict(
                id: id,
                survivingRecord: r,
                deletedLocally: true,
                displayName: getDisplayName(r),
                kind: RecordConflictKind.localDeletedRemoteModified,
              ),
            );
          } else {
            merged.add(r); // modified remotely after local deleted -> keep
          }
        }
        // else: not modified remotely, local deleted -> exclude
      } else {
        merged.add(r); // new remotely -> include
      }
    }
    // else: both null, was in base -> deleted both sides -> exclude
  }

  return RecordMergeResult(
    merged: merged,
    conflicts: conflicts,
    deletionConflicts: deletionConflicts,
  );
}
