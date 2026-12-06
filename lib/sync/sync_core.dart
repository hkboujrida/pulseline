// Two-way sync core: change detection by diff, applying changes, and the
// guards that keep typed data from being lost. Design: pulseline/docs/SYNC.md.
//
// The tables that sync are rows a human creates or decides (journal entries,
// lab results, meds, cycle log, ...) which exist nowhere else but on-device.
// Band data has its own one-way path; none of it lives here. The approach is
// diff-based, not hook-based: each side keeps, per synced row, the hash of the
// row as of the last successful sync, so EVERY writer (UI, import, restore,
// salvage) is caught without instrumenting any of them.
//
// Edge's schema is never changed for sync: the diff state lives in a sidecar
// SQLite file (SyncState), the way the gateway outbox does, so upstream schema
// merges stay clean.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../data/day_label.dart' show dayLabelOf;

/// Canonical JSON: compact encoding with map keys sorted recursively, so two
/// equal values produce byte-identical strings no matter what order the writer
/// inserted keys in. This is what makes a row hashable — the same row read
/// back out of sqflite must hash to the same value as the row that was sent.
String canonicalJson(Object? v) => jsonEncode(_canonicalValue(v));

Object? _canonicalValue(Object? v) {
  if (v is Map) {
    // Sort by stringified key; row columns and pk values-as-keys are always
    // strings, and sorting the stringified form keeps every equivalent map on
    // the same byte path.
    final entries = v.keys
        .map((k) => MapEntry('$k', _canonicalValue(v[k])))
        .toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return {for (final e in entries) e.key: e.value};
  }
  if (v is List) return v.map(_canonicalValue).toList();
  return v;
}

/// The hash of one row: sha256 hex of its canonical JSON. Stored per (table,
/// pk) in the sidecar `state` table; a row whose hash moved on is a change.
String rowHash(Map<String, Object?> row) =>
    sha256.convert(utf8.encode(canonicalJson(row))).toString();

/// One table in the sync spec: its name, the columns that identify a row (in
/// order), which column stamps recency if it has one, and an optional SQL row
/// filter (e.g. only user-invented exercises sync; built-ins ship with code).
class SyncTable {
  const SyncTable(this.name, this.key, {this.stamp, this.where});

  final String name;
  final List<String> key; // primary-key columns, in order
  final String? stamp; // 'updated_at' when the table has it, else null
  final String? where; // optional SQL row filter, e.g. 'custom = 1'
}

/// Every table that syncs, and nothing else. A table not in this list is never
/// touched by diff, apply or mark — that is the whole gate. Keys verified
/// against the real schema by the test 'every spec table and key exists'.
const List<SyncTable> kSyncTables = <SyncTable>[
  SyncTable('journal', ['date'], stamp: 'updated_at'),
  SyncTable('journal_metric', ['date', 'field'], stamp: 'updated_at'),
  SyncTable('journal_field_def', ['key']),
  SyncTable('lab_result', ['marker', 'taken_on'], stamp: 'updated_at'),
  SyncTable('lab_marker_def', ['key']),
  SyncTable('strength_set', ['session_id', 'seq']),
  SyncTable('exercise_def', ['key'], where: 'custom = 1'),
  SyncTable('food_entry', ['id'], stamp: 'updated_at'),
  SyncTable('food_def', ['key']),
  SyncTable('med_def', ['key']),
  SyncTable('med_dose', ['med_key', 'date', 'slot_min'], stamp: 'updated_at'),
  SyncTable('cycle_log', ['date']),
  SyncTable('cycle_symptom', ['date'], stamp: 'updated_at'),
  SyncTable('sleep_override', ['day_id']),
  SyncTable('sleep_nap', ['day_id', 'start_ts']),
  SyncTable('sessions', ['id']),
  SyncTable('breathing_session', ['started_at']),
  SyncTable('workout_suggestions', ['id']),
];

/// One change on the wire: an upsert (row present) or a delete (row null) of
/// one pk of one table, with the timestamp of when the origin saw it.
class SyncChange {
  SyncChange({
    required this.table,
    required this.pk,
    required this.row,
    required this.atMs,
  });

  final String table;
  final List<Object?> pk; // key column values, in key order
  final Map<String, Object?>? row; // null = deleted
  final int atMs;

  /// The wire shape. jsonEncode keeps ints as ints and doubles as doubles
  /// (2 encodes as '2', 2.5 as '2.5'), so jsonDecode round-trips the numeric
  /// types the schema stores — a REAL that came back as an int would change
  /// the row hash and re-trigger this change forever.
  Map<String, Object?> toJson() => {
    'table': table,
    'pk': pk,
    'row': row,
    'at_ms': atMs,
  };

  factory SyncChange.fromJson(Map<String, Object?> j) => SyncChange(
    table: j['table']! as String,
    pk: (j['pk']! as List).cast<Object?>(),
    row: (j['row'] as Map?)?.cast<String, Object?>(),
    atMs: j['at_ms']! as int,
  );
}

/// The result of one diff: the changes to send, plus how many deletes were
/// held back by the mass-delete guard (0 in the normal case).
class SyncDiff {
  SyncDiff(this.changes, this.blockedDeletes);

  final List<SyncChange> changes;
  final int blockedDeletes;
}

/// The sidecar database: per-(table, pk) hashes of rows as of the last sync,
/// and the cursor into the hub's change log. Lives in its own SQLite file
/// because Edge's schema is never changed for sync. Opened through the global
/// `databaseFactory` so tests (and any other host) can redirect the factory.
class SyncState {
  SyncState._(this._db);

  final Database _db;

  static Future<SyncState> open(String path) async {
    final db = await databaseFactory.openDatabase(path);
    await db.execute(
      'CREATE TABLE IF NOT EXISTS state ('
      'tbl TEXT NOT NULL, pk TEXT NOT NULL, hash TEXT NOT NULL, '
      'PRIMARY KEY (tbl, pk))',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)',
    );
    return SyncState._(db);
  }

  /// pk (canonicalJson of the pk list) -> row hash, for one table. The pk is
  /// stored as the same canonical JSON that keys changes, so lookups by both
  /// sides of a diff line up without re-parsing.
  Future<Map<String, String>> hashes(String table) async {
    final rows = await _db.query('state', where: 'tbl = ?', whereArgs: [table]);
    return {
      for (final r in rows) r['pk'] as String: r['hash'] as String,
    };
  }

  Future<int?> get cursor async {
    final rows = await _db.query(
      'meta',
      where: 'k = ?',
      whereArgs: ['cursor'],
      limit: 1,
    );
    final v = rows.isEmpty ? null : rows.single['v'] as String?;
    return v == null ? null : int.tryParse(v);
  }

  Future<void> setCursor(int c) => _db.insert(
    'meta',
    {'k': 'cursor', 'v': '$c'},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );

  Future<void> close() => _db.close();
}

/// Reads every spec table that EXISTS in [db] (a table missing on this side is
/// skipped, not fatal — schema versions legitimately differ during rollout),
/// hashes every row, and diffs against [state]: new or changed hash = upsert
/// with the full row, key in state but gone from the db = delete.
///
/// `atMs` is the row's stamp column when the table has one and it holds an
/// int (a nullable stamp that is NULL, like cycle_symptom's, falls back like
/// no stamp at all), else `now()`.
///
/// The mass-delete guard is the only thing between a wiped/reinstalled/restored
/// database and erasing the server's copy: a device that lost its rows but
/// kept its state would otherwise report every row as deleted. Per table, if
/// deletes are more than 5 or more than 20 % of that table's state rows, they
/// are dropped from `changes` and counted in `blockedDeletes` instead — the
/// caller flags `needs_review` and the user confirms before a round with
/// `allowMassDelete: true` sends them. A first round (no state rows for the
/// table) can never produce deletes at all.
Future<SyncDiff> diffTables(
  Database db,
  SyncState state, {
  List<SyncTable> tables = kSyncTables,
  int Function()? now,
  bool allowMassDelete = false,
}) async {
  final nowMs = now ?? (() => DateTime.now().millisecondsSinceEpoch);
  final changes = <SyncChange>[];
  var blockedDeletes = 0;

  for (final t in tables) {
    final present = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      [t.name],
    );
    if (present.isEmpty) continue; // not on this side; nothing to diff here

    final rows = await db.query(t.name, where: t.where);
    final known = await state.hashes(t.name);

    final deletes = <SyncChange>[];
    final seen = <String>{};
    for (final row in rows) {
      final pkList = [for (final col in t.key) row[col]];
      final pkJson = canonicalJson(pkList);
      seen.add(pkJson);
      final hash = rowHash(row);
      final previous = known[pkJson];
      if (previous == null || previous != hash) {
        final stampValue = t.stamp == null ? null : row[t.stamp];
        changes.add(
          SyncChange(
            table: t.name,
            pk: pkList,
            row: row,
            atMs: stampValue is int ? stampValue : nowMs(),
          ),
        );
      }
    }
    for (final entry in known.entries) {
      if (!seen.contains(entry.key)) {
        final pkList = (jsonDecode(entry.key) as List).cast<Object?>();
        deletes.add(
          SyncChange(table: t.name, pk: pkList, row: null, atMs: nowMs()),
        );
      }
    }

    if (deletes.isNotEmpty && !allowMassDelete) {
      // Mass deletes are held back: more than 5, or more than 20 % of the
      // table's known rows (compared as 5 * deletes > stateRows, exactly, to
      // keep floating point out of a guard that protects data). The share
      // clause needs at least two deletes because a single deleted row is an
      // edit the user made, not a wiped device — a two-row table losing one
      // row is 50 % but must still sync as an ordinary delete. A genuine
      // wipe reports every row gone, which trips the share clause at any
      // table size and the count clause past five rows. Drop them all and
      // flag the count instead.
      final stateRows = known.length;
      final byCount = deletes.length > 5;
      final byShare = deletes.length > 1 && deletes.length * 5 > stateRows;
      if (byCount || byShare) {
        blockedDeletes += deletes.length;
        continue;
      }
    }
    changes.addAll(deletes);
  }
  return SyncDiff(changes, blockedDeletes);
}

/// Applies incoming changes to [db] in ONE transaction. Validation runs before
/// anything is written: a change for a table outside [tables] throws
/// ArgumentError and the database is left exactly as it was — a partial apply
/// of a rejected batch would corrupt the round.
///
/// An upsert is INSERT OR REPLACE restricted to the columns the target table
/// really has (PRAGMA table_info), so a row carrying columns from a newer
/// schema on the sending side is trimmed rather than failing the whole round.
/// A delete is keyed on the spec's key columns.
Future<void> applyChanges(
  Database db,
  List<SyncChange> changes, {
  List<SyncTable> tables = kSyncTables,
}) async {
  final spec = {for (final t in tables) t.name: t};
  for (final c in changes) {
    if (!spec.containsKey(c.table)) {
      throw ArgumentError(
        'table ${c.table} is not in the sync spec; refusing to write',
      );
    }
  }

  final columns = <String, Set<String>>{};
  await db.transaction((txn) async {
    for (final c in changes) {
      final t = spec[c.table]!;
      // Column cache per table within this round: PRAGMA is cheap but this
      // runs once per change and the schema cannot move mid-transaction.
      final real = columns[c.table] ??= {
        for (final r in await txn.rawQuery('PRAGMA table_info(${t.name})'))
          r['name'] as String,
      };
      if (c.row == null) {
        await txn.delete(
          t.name,
          where: '${t.key.join(' = ? AND ')} = ?',
          whereArgs: c.pk,
        );
      } else {
        final values = {
          for (final e in c.row!.entries)
            if (real.contains(e.key)) e.key: e.value,
        };
        await txn.insert(t.name, values, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    }
  });
}

/// Records what a round actually sent/applied, so the same rows are not
/// re-sent next time. The state hash is `rowHash` of the row AS SENT,
/// restricted to the columns this db really has — deliberately NOT re-read
/// from the db: a row edited again during the round must still hash different
/// from what was sent, so the next round sees it as changed. A delete removes
/// the state row, so a re-delivered delete stays a no-op.
Future<void> markSynced(
  Database db,
  SyncState state,
  Iterable<SyncChange> changes,
) async {
  final known = {for (final t in kSyncTables) t.name};
  for (final c in changes) {
    // The table name reaches SQL below (PRAGMA cannot take a parameter), and
    // on a device it arrived over the network: only spec tables get that far.
    if (!known.contains(c.table)) {
      throw ArgumentError('table ${c.table} is not in the sync spec');
    }
    if (c.row == null) {
      await state._db.delete(
        'state',
        where: 'tbl = ? AND pk = ?',
        whereArgs: [c.table, canonicalJson(c.pk)],
      );
      continue;
    }
    final columns = {
      for (final r in await db.rawQuery('PRAGMA table_info(${c.table})'))
        r['name'] as String,
    };
    final applied = {
      for (final e in c.row!.entries)
        if (columns.contains(e.key)) e.key: e.value,
    };
    await state._db.insert(
      'state',
      {'tbl': c.table, 'pk': canonicalJson(c.pk), 'hash': rowHash(applied)},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
}

/// Day labels whose derivation depends on one of [changes]: the phone
/// re-derives them after a round, strapd after applying a device's changes.
/// A delete carries no row, but in the day-keyed tables the day is the first
/// key column, and removing a nap or an override changes that
/// day just as much as adding one. A deleted session names no day (its key
/// is an id); the day keeps its derived values until it is next derived.
Set<String> rederiveDaysOf(Iterable<SyncChange> changes) {
  final days = <String>{};
  for (final c in changes) {
    final row = c.row;
    if (row == null) {
      const dayKeyed = {'sleep_override', 'sleep_nap', 'journal_metric'};
      final d = c.pk.isEmpty ? null : c.pk.first;
      if (dayKeyed.contains(c.table) && d is String) days.add(d);
      continue;
    }
    if (c.table == 'sleep_override' || c.table == 'sleep_nap') {
      final d = row['day_id'];
      if (d is String) days.add(d);
    } else if (c.table == 'journal_metric') {
      final d = row['date'];
      if (d is String) days.add(d);
    } else if (c.table == 'sessions') {
      final ts = row['start_ts'];
      if (ts is num) {
        // The session's LOCAL start day — the same day-label rule every
        // other day key in the app follows (data/day_label.dart).
        days.add(
          dayLabelOf(
            DateTime.fromMillisecondsSinceEpoch(ts.toInt() * 1000),
          ),
        );
      }
    }
  }
  return days;
}

