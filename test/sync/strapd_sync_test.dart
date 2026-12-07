// The phone's sync client (lib/gateway/strapd_sync.dart): one round against
// strapd's POST /v1/sync. Design: pulseline/docs/SYNC.md. Written before the
// code; strapd is faked with package:http's MockClient.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/gateway/strapd_gateway.dart';
import 'package:openstrap_edge/gateway/strapd_sync.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
late Database db;

/// A scripted strapd: records every request body, answers with [reply].
class FakeServer {
  final requests = <Map<String, dynamic>>[];
  Map<String, Object?> Function(Map<String, dynamic> req) reply =
      (req) => {'cursor': req['cursor'], 'changes': [], 'conflicts': 0};
  int status = 200;

  late final http.Client client = MockClient((r) async {
    expect(r.url.path, '/v1/sync');
    expect(r.headers['authorization'], 'Bearer tok');
    final body = jsonDecode(r.body) as Map<String, dynamic>;
    requests.add(body);
    return http.Response(jsonEncode(status == 200 ? reply(body) : {'error': 'down'}), status,
        headers: {'content-type': 'application/json'});
  });
}

Map<String, Object?> journalRow(String date, String note, int at) =>
    {'date': date, 'tags_json': '[]', 'note': note, 'updated_at': at};

Future<String?> noteOn(String date) async {
  final rows = await db.query('journal', where: 'date = ?', whereArgs: [date]);
  return rows.isEmpty ? null : rows.single['note'] as String;
}

StrapdSync client(FakeServer s) =>
    StrapdSync.forTest(client: s.client, statePath: p.join(tmp.path, 'strapd_sync_state.db'));

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('strapd_sync_test');
    await databaseFactory.setDatabasesPath(tmp.path);
    LocalDb.dbName = 'openstrap.db';
    db = await LocalDb.instance;
    SharedPreferences.setMockInitialValues({
      StrapdGateway.kUrlPref: 'http://strapd.test:8790',
      StrapdGateway.kTokenPref: 'tok',
    });
  });
  tearDown(() async {
    await LocalDb.close();
    tmp.deleteSync(recursive: true);
  });

  test('not configured: no request, nothing recorded', () async {
    SharedPreferences.setMockInitialValues({});
    final s = FakeServer();
    final r = await client(s).round();
    expect(s.requests, isEmpty);
    expect(r.ran, isFalse);
  });

  test('a round sends local rows, applies the server\'s, and keeps the cursor', () async {
    await db.insert('journal', journalRow('2026-12-01', 'phone note', 1000));
    final s = FakeServer()
      ..reply = (req) => {
            'cursor': 7,
            'changes': [
              {'table': 'journal', 'pk': ['2026-12-02'], 'row': journalRow('2026-12-02', 'desktop note', 2000), 'at_ms': 2000},
            ],
            'conflicts': 0,
          };
    final c = client(s);
    final r = await c.round();
    expect(r.ran, isTrue);
    expect(s.requests.single['cursor'], 0);
    expect(s.requests.single['device_id'], isA<String>());
    final sent = s.requests.single['changes'] as List;
    expect(sent.single['pk'], ['2026-12-01']);
    expect(await noteOn('2026-12-02'), 'desktop note');

    // Next round: nothing new to send either way, and the cursor moved on.
    s.reply = (req) => {'cursor': 7, 'changes': [], 'conflicts': 0};
    await c.round();
    expect(s.requests.last['cursor'], 7);
    expect(s.requests.last['changes'], isEmpty, reason: 'pulled rows are not sent back');
    expect(s.requests.last['device_id'], s.requests.first['device_id'], reason: 'one stable device id');
  });

  test('losing a conflict: the winner replaces the local edit and is not resent', () async {
    await db.insert('journal', journalRow('2026-12-01', 'phone edit', 1000));
    final s = FakeServer()
      ..reply = (req) => {
            'cursor': 3,
            'changes': [
              {'table': 'journal', 'pk': ['2026-12-01'], 'row': journalRow('2026-12-01', 'desktop edit', 5000), 'at_ms': 5000},
            ],
            'conflicts': 1,
          };
    final c = client(s);
    final r = await c.round();
    expect(r.conflicts, 1);
    expect(await noteOn('2026-12-01'), 'desktop edit');
    s.reply = (req) => {'cursor': 3, 'changes': [], 'conflicts': 0};
    await c.round();
    expect(s.requests.last['changes'], isEmpty);
  });

  test('a failed round marks nothing: the same changes go out next time', () async {
    await db.insert('journal', journalRow('2026-12-01', 'ran', 1000));
    final s = FakeServer()..status = 503;
    final c = client(s);
    final r = await c.round();
    expect(r.ran, isFalse);
    expect(r.error, isNotNull);
    s.status = 200;
    await c.round();
    expect(s.requests.last['cursor'], 0);
    expect((s.requests.last['changes'] as List).single['pk'], ['2026-12-01']);
  });

  test('an edit made while a round is in flight is not lost', () async {
    await db.insert('journal', journalRow('2026-12-01', 'v1', 1000));
    final s = FakeServer();
    s.reply = (req) {
      // The user edits again while the request is on the wire.
      db.update('journal', {'note': 'v2', 'updated_at': 2000}, where: 'date = ?', whereArgs: ['2026-12-01']);
      return {'cursor': 1, 'changes': [], 'conflicts': 0};
    };
    final c = client(s);
    await c.round();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    s.reply = (req) => {'cursor': 1, 'changes': [], 'conflicts': 0};
    await c.round();
    final sent = s.requests.last['changes'] as List;
    expect(sent.single['row']['note'], 'v2');
  });

  test('a wiped database holds its deletes back until the user confirms', () async {
    for (var i = 1; i <= 8; i++) {
      await db.insert('journal', journalRow('2026-12-0$i', 'n$i', 1000));
    }
    final s = FakeServer()..reply = (req) => {'cursor': 1, 'changes': [], 'conflicts': 0};
    final c = client(s);
    await c.round();
    await db.delete('journal');
    final held = await c.round();
    expect(held.blockedDeletes, 8);
    expect(s.requests.last['changes'], isEmpty);
    await c.round(allowMassDelete: true);
    expect((s.requests.last['changes'] as List).where((e) => e['row'] == null), hasLength(8));
  });

  test('days whose derivation depends on a synced row are reported', () async {
    final s = FakeServer()
      ..reply = (req) => {
            'cursor': 2,
            'changes': [
              {'table': 'sleep_override', 'pk': ['2026-12-03'],
               'row': {'day_id': '2026-12-03', 'onset_ts': 1, 'offset_ts': 2, 'source': 'user', 'created_at': 1}, 'at_ms': 1},
              {'table': 'journal', 'pk': ['2026-12-04'], 'row': journalRow('2026-12-04', 'x', 1), 'at_ms': 1},
            ],
            'conflicts': 0,
          };
    final r = await client(s).round();
    expect(r.rederiveDays, {'2026-12-03'});
  });

  test('a deleted nap or override still names its day', () async {
    final s = FakeServer()
      ..reply = (req) => {
            'cursor': 2,
            'changes': [
              {'table': 'sleep_nap', 'pk': ['2026-12-05', 100], 'row': null, 'at_ms': 1},
              {'table': 'sessions', 'pk': [42], 'row': null, 'at_ms': 1},
            ],
            'conflicts': 0,
          };
    final r = await client(s).round();
    expect(r.rederiveDays, {'2026-12-05'});
  });

  group('profile', () {
    Future<SharedPreferences> withProfile(Map<String, Object?> m, [int? at]) async {
      SharedPreferences.setMockInitialValues({
        StrapdGateway.kUrlPref: 'http://strapd.test:8790',
        StrapdGateway.kTokenPref: 'tok',
        StrapdSync.kProfilePref: jsonEncode(m),
        StrapdSync.kProfileStampPref: ?at,
      });
      return SharedPreferences.getInstance();
    }

    test('the profile goes out with its stamp; an unstamped one counts as 1', () async {
      await withProfile({'age': 33});
      final s = FakeServer();
      await client(s).round();
      expect(s.requests.single['profile'], {'map': {'age': 33}, 'at_ms': 1});
    });

    test('no profile here: none is sent', () async {
      final s = FakeServer();
      await client(s).round();
      expect(s.requests.single.containsKey('profile'), isFalse);
    });

    test('a newer server profile replaces this one and is reported', () async {
      final prefs = await withProfile({'age': 33}, 1000);
      final s = FakeServer()
        ..reply = (req) => {
              'cursor': 0, 'changes': [], 'conflicts': 0,
              'profile': {'map': {'age': 34, 'step_goal': 8000}, 'at_ms': 2000},
            };
      final r = await client(s).round();
      expect(r.profileChanged, isTrue);
      expect(jsonDecode(prefs.getString(StrapdSync.kProfilePref)!), {'age': 34, 'step_goal': 8000});
      expect(prefs.getInt(StrapdSync.kProfileStampPref), 2000);
    });

    test('an older server profile is ignored', () async {
      final prefs = await withProfile({'age': 33}, 5000);
      final s = FakeServer()
        ..reply = (req) => {
              'cursor': 0, 'changes': [], 'conflicts': 0,
              'profile': {'map': {'age': 20}, 'at_ms': 4000},
            };
      final r = await client(s).round();
      expect(r.profileChanged, isFalse);
      expect(jsonDecode(prefs.getString(StrapdSync.kProfilePref)!), {'age': 33});
    });

    test('an edit made here during the round is not overwritten', () async {
      final prefs = await withProfile({'age': 33}, 1000);
      final s = FakeServer()
        ..reply = (req) {
          // The user saves while the request is in flight.
          prefs.setString(StrapdSync.kProfilePref, jsonEncode({'age': 35}));
          prefs.setInt(StrapdSync.kProfileStampPref, 3000);
          return {
            'cursor': 0, 'changes': [], 'conflicts': 0,
            'profile': {'map': {'age': 34}, 'at_ms': 2000},
          };
        };
      final r = await client(s).round();
      expect(r.profileChanged, isFalse);
      expect(jsonDecode(prefs.getString(StrapdSync.kProfilePref)!), {'age': 35});
    });
  });
}
