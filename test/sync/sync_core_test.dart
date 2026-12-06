// Two-way sync core (lib/sync/sync_core.dart): change detection by diff,
// applying changes, and the guards that keep typed data from being lost.
// Design: pulseline/docs/SYNC.md. These tests were written before the code.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/sync_core.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _journal = '''CREATE TABLE journal ( date TEXT PRIMARY KEY, tags_json TEXT NOT NULL DEFAULT '[]',
  note TEXT NOT NULL DEFAULT '', updated_at INTEGER NOT NULL )''';
const _lab = '''CREATE TABLE lab_result ( marker TEXT NOT NULL, taken_on TEXT NOT NULL, value REAL NOT NULL,
  unit TEXT NOT NULL, note TEXT NOT NULL DEFAULT '', updated_at INTEGER NOT NULL, PRIMARY KEY (marker, taken_on) )''';
const _cycle = 'CREATE TABLE cycle_log ( date TEXT PRIMARY KEY, kind TEXT NOT NULL, note TEXT )';
const _decoded = 'CREATE TABLE decoded_onehz ( counter INTEGER PRIMARY KEY, hr INTEGER )';

late Directory tmp;

Future<Database> userDb(String name) async {
  final db = await databaseFactoryFfi.openDatabase(p.join(tmp.path, '$name.db'));
  for (final sql in [_journal, _lab, _cycle, _decoded]) {
    await db.execute(sql);
  }
  return db;
}

Future<SyncState> state(String name) => SyncState.open(p.join(tmp.path, '$name-sync.db'));

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi; // SyncState opens its sidecar through it
  });
  setUp(() => tmp = Directory.systemTemp.createTempSync('sync_core_test'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('canonical JSON does not depend on key order', () {
    expect(canonicalJson({'b': 1, 'a': [2, {'d': null, 'c': 'x'}]}),
        canonicalJson({'a': [2, {'c': 'x', 'd': null}], 'b': 1}));
    expect(rowHash({'a': 1, 'b': 2}), rowHash({'b': 2, 'a': 1}));
    expect(rowHash({'a': 1}), isNot(rowHash({'a': 2})));
  });

  test('a first round sends every row as an upsert and never a delete', () async {
    final db = await userDb('a');
    final st = await state('a');
    await db.insert('journal', {'date': '2026-12-01', 'note': 'ran', 'updated_at': 1000});
    await db.insert('lab_result', {'marker': 'ldl', 'taken_on': '2026-11-02', 'value': 2.4, 'unit': 'mmol/L', 'updated_at': 2000});
    final d = await diffTables(db, st, now: () => 5000);
    expect(d.blockedDeletes, 0);
    expect(d.changes.map((c) => c.table).toSet(), {'journal', 'lab_result'});
    expect(d.changes.every((c) => c.row != null), isTrue);
    final lab = d.changes.singleWhere((c) => c.table == 'lab_result');
    expect(lab.pk, ['ldl', '2026-11-02']);
    expect(lab.atMs, 2000, reason: 'at_ms comes from the row\'s updated_at');
  });

  test('nothing changed after a round means nothing to send', () async {
    final db = await userDb('a');
    final st = await state('a');
    await db.insert('journal', {'date': '2026-12-01', 'note': 'ran', 'updated_at': 1000});
    final first = await diffTables(db, st);
    await markSynced(db, st, first.changes);
    expect((await diffTables(db, st)).changes, isEmpty);
  });

  test('an edit and a delete are both detected', () async {
    final db = await userDb('a');
    final st = await state('a');
    await db.insert('journal', {'date': '2026-12-01', 'note': 'ran', 'updated_at': 1000});
    await db.insert('journal', {'date': '2026-12-02', 'note': 'rest', 'updated_at': 1000});
    await markSynced(db, st, (await diffTables(db, st)).changes);

    await db.update('journal', {'note': 'ran 10k', 'updated_at': 3000}, where: 'date = ?', whereArgs: ['2026-12-01']);
    await db.delete('journal', where: 'date = ?', whereArgs: ['2026-12-02']);
    final d = await diffTables(db, st, now: () => 9000);
    expect(d.changes, hasLength(2));
    final edit = d.changes.singleWhere((c) => c.row != null);
    expect(edit.row!['note'], 'ran 10k');
    expect(edit.atMs, 3000);
    final del = d.changes.singleWhere((c) => c.row == null);
    expect(del.pk, ['2026-12-02']);
    expect(del.atMs, 9000, reason: 'a delete has no row to stamp it, so now');
  });

  test('a table with no stamp column uses now', () async {
    final db = await userDb('a');
    final st = await state('a');
    await db.insert('cycle_log', {'date': '2026-12-03', 'kind': 'period'});
    final d = await diffTables(db, st, now: () => 7777);
    expect(d.changes.single.atMs, 7777);
  });

  test('a wiped database cannot erase the server: mass deletes are held back', () async {
    final db = await userDb('a');
    final st = await state('a');
    for (var i = 1; i <= 8; i++) {
      await db.insert('journal', {'date': '2026-12-0$i', 'note': 'n$i', 'updated_at': 1000});
    }
    await markSynced(db, st, (await diffTables(db, st)).changes);
    await db.delete('journal');
    final d = await diffTables(db, st);
    expect(d.changes.where((c) => c.row == null), isEmpty);
    expect(d.blockedDeletes, 8);
    // Confirmed by the user: the deletes go out.
    final confirmed = await diffTables(db, st, allowMassDelete: true);
    expect(confirmed.changes.where((c) => c.row == null), hasLength(8));
  });

  test('applying changes reproduces the rows exactly on another device', () async {
    final a = await userDb('a'), b = await userDb('b');
    final sa = await state('a');
    await a.insert('journal', {'date': '2026-12-01', 'tags_json': '["gym"]', 'note': 'é ✓', 'updated_at': 1000});
    await a.insert('lab_result', {'marker': 'ldl', 'taken_on': '2026-11-02', 'value': 2.4, 'unit': 'mmol/L', 'updated_at': 2000});
    final d = await diffTables(a, sa);
    // Over the wire and back.
    final wire = [for (final c in d.changes) SyncChange.fromJson(c.toJson())];
    await applyChanges(b, wire);
    expect(await b.query('journal'), await a.query('journal'));
    expect(await b.query('lab_result'), await a.query('lab_result'));

    await applyChanges(b, [SyncChange(table: 'journal', pk: ['2026-12-01'], row: null, atMs: 3000)]);
    expect(await b.query('journal'), isEmpty);
  });

  test('applied rows are marked synced, so they are not sent back', () async {
    final b = await userDb('b');
    final sb = await state('b');
    final incoming = [
      SyncChange(table: 'journal', pk: ['2026-12-01'],
          row: {'date': '2026-12-01', 'tags_json': '[]', 'note': 'x', 'updated_at': 1}, atMs: 1),
    ];
    await applyChanges(b, incoming);
    await markSynced(b, sb, incoming);
    expect((await diffTables(b, sb)).changes, isEmpty);
  });

  test('only spec tables and their real columns are ever written', () async {
    final b = await userDb('b');
    await expectLater(
        applyChanges(b, [SyncChange(table: 'decoded_onehz', pk: [1], row: {'counter': 1, 'hr': 60}, atMs: 1)]),
        throwsArgumentError);
    // A column from a newer schema is dropped rather than failing the round.
    await applyChanges(b, [
      SyncChange(table: 'cycle_log', pk: ['2026-12-03'],
          row: {'date': '2026-12-03', 'kind': 'period', 'note': null, 'flow': 'heavy'}, atMs: 1),
    ]);
    expect((await b.query('cycle_log')).single, {'date': '2026-12-03', 'kind': 'period', 'note': null});
  });

  test('a table missing on this side is skipped, not fatal', () async {
    final db = await userDb('a'); // has no food_entry, med_dose, ...
    final st = await state('a');
    await db.insert('journal', {'date': '2026-12-01', 'note': 'ran', 'updated_at': 1000});
    expect((await diffTables(db, st)).changes, hasLength(1));
  });

  test('every spec table and key exists in the real schema', () async {
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(tmp.path);
    LocalDb.dbName = 'sync_schema_test.db';
    final db = await LocalDb.instance;
    for (final t in kSyncTables) {
      final cols = {for (final r in await db.rawQuery('PRAGMA table_info(${t.name})')) r['name'] as String};
      expect(cols, isNotEmpty, reason: '${t.name} is missing from the schema');
      expect(cols.containsAll(t.key), isTrue, reason: '${t.name} key ${t.key}');
      if (t.stamp != null) expect(cols, contains(t.stamp), reason: '${t.name} stamp');
    }
    await LocalDb.close();
  });
}
