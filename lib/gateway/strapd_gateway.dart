// StrapdGateway — makes this phone a gateway for a self-hosted strapd server.
//
// Raw band records go to strapd, which runs the same engine and serves every
// front (desktop, web, bar). The phone keeps working exactly as before: this is
// a copy of the bytes, not a change to how the app stores or scores them.
//
// Durability: records enter the outbox BEFORE the normal commit (BandHost calls
// [enqueue] first), and leave it only after strapd answers 200. A record can
// therefore be uploaded twice (crash after the server stored it, before we
// deleted it) but never lost; strapd's ingest is idempotent on the record.
//
// The outbox is its own SQLite file, not a table in LocalDb, so edge's schema
// version stays the upstream one.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../data/models.dart' show RawRecord;
import 'strapd_sync.dart';

class StrapdStatus {
  const StrapdStatus({
    required this.configured,
    required this.pending,
    this.lastUploadAt,
    this.lastError,
  });
  final bool configured;
  final int pending;
  final DateTime? lastUploadAt;
  final String? lastError;
}

class StrapdGateway {
  StrapdGateway._();
  static final StrapdGateway instance = StrapdGateway._();

  static const String kUrlPref = 'strapd_url';
  static const String kTokenPref = 'strapd_token';
  static const String _kLastUploadPref = 'strapd_last_upload_ms';
  static const String _kLastErrorPref = 'strapd_last_error';
  static const int _batchSize = 2000;

  Database? _db;
  bool _running = false;
  int _failures = 0;
  Timer? _retry;
  final _changes = StreamController<void>.broadcast();

  /// Fires after every upload attempt, for the settings screen.
  Stream<void> get changes => _changes.stream;

  Future<Database> _open() async => _db ??= await openDatabase(
        'strapd_outbox.db',
        version: 1,
        onCreate: (db, _) => db.execute('''
          CREATE TABLE outbox (
            hex TEXT PRIMARY KEY,
            counter INTEGER NOT NULL,
            packet_type INTEGER NOT NULL,
            captured_at INTEGER NOT NULL,
            rec_ts INTEGER,
            device_family TEXT NOT NULL,
            device_id TEXT NOT NULL
          )'''),
      );

  Future<(String, String)?> _config() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload(); // the background isolate may have a stale cache
    final url = prefs.getString(kUrlPref)?.trim() ?? '';
    final token = prefs.getString(kTokenPref)?.trim() ?? '';
    if (url.isEmpty || token.isEmpty) return null;
    return (url.endsWith('/') ? url.substring(0, url.length - 1) : url, token);
  }

  /// Queue a batch the band just handed over. Called before the local commit.
  /// Never throws: a gateway problem must not cost the phone its own sync.
  Future<void> enqueue(List<RawRecord> raws,
      {required String deviceFamily, required String deviceId}) async {
    if (raws.isEmpty) return;
    try {
      if (await _config() == null) return; // not a gateway: store nothing
      final db = await _open();
      final batch = db.batch();
      for (final r in raws) {
        batch.insert(
          'outbox',
          {
            'hex': r.hex,
            'counter': r.counter,
            'packet_type': r.packetType,
            'captured_at': r.capturedAt,
            'rec_ts': r.recTs,
            'device_family': deviceFamily,
            'device_id': deviceId,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      await batch.commit(noResult: true);
    } catch (e) {
      debugPrint('[strapd] enqueue failed: $e');
    }
  }

  /// Upload what is queued. Safe to call often; one run at a time.
  Future<void> kick() async {
    if (_running) return;
    _running = true;
    _retry?.cancel();
    try {
      final cfg = await _config();
      if (cfg == null) return;
      final (url, token) = cfg;
      final db = await _open();
      while (true) {
        final rows = await db.query('outbox', orderBy: 'rowid', limit: _batchSize);
        if (rows.isEmpty) break;
        // One request per (family, device): the server commits per device.
        final first = rows.first;
        final same = rows
            .where((r) =>
                r['device_family'] == first['device_family'] &&
                r['device_id'] == first['device_id'])
            .toList();
        final res = await http
            .post(
              Uri.parse('$url/v1/ingest'),
              headers: {
                'authorization': 'Bearer $token',
                'content-type': 'application/json',
              },
              body: jsonEncode({
                'device_family': first['device_family'],
                'device_id': first['device_id'],
                'records': [
                  for (final r in same)
                    {
                      'hex': r['hex'],
                      'counter': r['counter'],
                      'packet_type': r['packet_type'],
                      'captured_at': r['captured_at'],
                      if (r['rec_ts'] != null) 'rec_ts': r['rec_ts'],
                    }
                ],
              }),
            )
            .timeout(const Duration(seconds: 60));
        if (res.statusCode != 200) {
          throw StateError('HTTP ${res.statusCode}: ${res.body.length > 200 ? res.body.substring(0, 200) : res.body}');
        }
        final hexes = [for (final r in same) r['hex'] as String];
        for (var i = 0; i < hexes.length; i += 500) {
          final chunk = hexes.sublist(i, math.min(i + 500, hexes.length));
          await db.delete('outbox',
              where: 'hex IN (${List.filled(chunk.length, '?').join(',')})', whereArgs: chunk);
        }
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(_kLastUploadPref, DateTime.now().millisecondsSinceEpoch);
        await prefs.remove(_kLastErrorPref);
        _failures = 0;
        _changes.add(null);
      }
      // The band bytes are in the hub's hands; ride the same moment with a
      // typed-data round. Never blocks or fails kick: the round self-gates on
      // its own config and swallows its own errors.
      unawaited(StrapdSync.instance.round());
    } catch (e) {
      _failures++;
      debugPrint('[strapd] upload failed ($_failures): $e');
      try {
        await (await SharedPreferences.getInstance()).setString(_kLastErrorPref, '$e');
      } catch (_) {}
      // 30 s, 1 min, 2 min … capped at 30 min; the next sync kicks sooner anyway.
      final wait = Duration(seconds: math.min(1800, 30 * (1 << math.min(_failures - 1, 6))));
      _retry = Timer(wait, () => unawaited(kick()));
      _changes.add(null);
    } finally {
      _running = false;
    }
  }

  Future<StrapdStatus> status() async {
    final prefs = await SharedPreferences.getInstance();
    final cfg = await _config();
    var pending = 0;
    if (cfg != null) {
      pending = Sqflite.firstIntValue(
              await (await _open()).rawQuery('SELECT COUNT(*) FROM outbox')) ??
          0;
    }
    final last = prefs.getInt(_kLastUploadPref);
    return StrapdStatus(
      configured: cfg != null,
      pending: pending,
      lastUploadAt: last == null ? null : DateTime.fromMillisecondsSinceEpoch(last),
      lastError: prefs.getString(_kLastErrorPref),
    );
  }

  Future<void> configure(String url, String token) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kUrlPref, url.trim());
    await prefs.setString(kTokenPref, token.trim());
    _failures = 0;
    _changes.add(null);
    unawaited(kick());
  }

  /// GET /v1/status with the given credentials; returns the server's answer or
  /// throws with a message the settings screen can show as is.
  static Future<Map<String, dynamic>> test(String url, String token) async {
    final base = url.trim().endsWith('/') ? url.trim().substring(0, url.trim().length - 1) : url.trim();
    final res = await http.get(Uri.parse('$base/v1/status'),
        headers: {'authorization': 'Bearer ${token.trim()}'}).timeout(const Duration(seconds: 10));
    if (res.statusCode == 401) throw StateError('Wrong token');
    if (res.statusCode != 200) throw StateError('HTTP ${res.statusCode}');
    return (jsonDecode(res.body) as Map).cast<String, dynamic>();
  }
}
