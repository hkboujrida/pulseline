// StrapdSync — the phone's client for the two-way sync of typed data.
// Design: pulseline/docs/SYNC.md; the diff/apply/state machinery is
// lib/sync/sync_core.dart, which this file only orchestrates.
//
// One round: diff the spec tables against the sidecar state, POST the
// changes to strapd's /v1/sync, apply what comes back, then mark exactly
// what was sent AND applied so neither side re-sends it. A failed request
// changes NOTHING locally — no markSynced, no cursor — so the same changes
// go out next round and strapd recognises the replay by hash.
//
// The sidecar lives in its own SQLite file (like the gateway outbox), so
// edge's schema version stays the upstream one.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

import '../data/db.dart' show LocalDb;
import '../sync/sync_core.dart';
import 'strapd_gateway.dart';

/// What one round did. `ran` is false when the phone is not configured or
/// the request failed — in the latter case nothing local moved, so the
/// error is informational and the next round retries by itself.
class SyncRoundResult {
  SyncRoundResult({
    required this.ran,
    this.error,
    this.sent = 0,
    this.received = 0,
    this.conflicts = 0,
    this.blockedDeletes = 0,
    this.rederiveDays = const <String>{},
    this.profileChanged = false,
  });

  final bool ran;
  final String? error;
  final int sent;
  final int received;
  final int conflicts;
  final int blockedDeletes;

  /// Day labels whose derivation depends on a row this round sent or
  /// received, for the caller to re-derive.
  final Set<String> rederiveDays;

  /// The server's profile was newer and is now this phone's: AppState
  /// re-reads it.
  final bool profileChanged;
}

class StrapdSync {
  StrapdSync._(this._http, this._statePath);

  /// Test seam: an injected client and sidecar path instead of the real
  /// HTTP client and the databases directory.
  StrapdSync.forTest({required http.Client client, required String statePath})
    : _http = client,
      _statePath = statePath;

  static final StrapdSync instance = StrapdSync._(http.Client(), null);

  final http.Client _http;
  final String? _statePath;

  /// This phone's identity in the hub's change log. Created once as a random
  /// 128-bit hex string and kept: a new id would read as a new device to the
  /// server's conflict rules.
  static const kDeviceIdPref = 'strapd_device_id';

  /// How many deletes the last successful round held back behind the
  /// mass-delete guard, for the settings screen's confirm affordance.
  static const kBlockedPref = 'strapd_sync_blocked';
  static const kLastSyncPref = 'strapd_sync_last_ms';

  /// The profile (AppState's `local_profile_json`) and the epoch ms of its
  /// last change. It is one whole map, not a table: each round sends it with
  /// its stamp, and strapd answers with its own when that one is newer — an
  /// edit on the desktop reaches the phone, and the phone's reaches strapd.
  static const kProfilePref = 'local_profile_json';
  static const kProfileStampPref = 'local_profile_at_ms';

  /// The stamp to send. A profile this phone has never stamped (written
  /// before the profile synced) still counts as newer than a server that has
  /// never had one changed: 1, against the server's 0.
  static int profileStampOf(SharedPreferences prefs) =>
      prefs.getInt(kProfileStampPref) ??
      (prefs.getString(kProfilePref) == null ? 0 : 1);

  final _changes = StreamController<SyncRoundResult>.broadcast();

  /// Fires after every successful round, for the settings screen.
  Stream<void> get changes => _changes.stream;

  /// The same events with the round's result. AppState listens here to
  /// re-derive the days a synced row feeds, whoever started the round (the
  /// foreground resume or the gateway's kick): a round's incoming rows are
  /// marked synced at once, so days dropped here would never be redone.
  Stream<SyncRoundResult> get results => _changes.stream;

  /// The last round that RAN (a failed round reports nothing), for the
  /// settings screen's conflicts line. Null until the first one.
  SyncRoundResult? lastRound;

  Future<SyncRoundResult>? _inFlight;

  /// One round against the hub. Single-flight: a call arriving while a
  /// round is in flight awaits the SAME result rather than racing a second
  /// round over the same cursor and state.
  ///
  /// The one exception is the user's confirmation of held-back deletes: it
  /// must not be swallowed by an ordinary round already on the wire, so it
  /// waits for that one and then runs its own.
  Future<SyncRoundResult> round({bool allowMassDelete = false}) async {
    if (allowMassDelete) {
      while (_inFlight != null) {
        await _inFlight;
      }
    }
    return _inFlight ??= _run(allowMassDelete: allowMassDelete).whenComplete(
      () => _inFlight = null,
    );
  }

  Future<SyncRoundResult> _run({required bool allowMassDelete}) async {
    SyncState? state;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // a background isolate may have changed the config
      final url = prefs.getString(StrapdGateway.kUrlPref)?.trim() ?? '';
      final token = prefs.getString(StrapdGateway.kTokenPref)?.trim() ?? '';
      if (url.isEmpty || token.isEmpty) return SyncRoundResult(ran: false);
      final base = url.endsWith('/')
          ? url.substring(0, url.length - 1)
          : url;

      var deviceId = prefs.getString(kDeviceIdPref)?.trim() ?? '';
      if (deviceId.isEmpty) {
        deviceId = _newDeviceId();
        await prefs.setString(kDeviceIdPref, deviceId);
      }

      state = await SyncState.open(
        _statePath ??
            p.join(await getDatabasesPath(), 'strapd_sync_state.db'),
      );
      final db = await LocalDb.instance;
      final diff = await diffTables(
        db,
        state,
        allowMassDelete: allowMassDelete,
      );

      final rawProfile = prefs.getString(kProfilePref);
      final sentStamp = profileStampOf(prefs);
      final res = await _http
          .post(
            Uri.parse('$base/v1/sync'),
            headers: {
              'authorization': 'Bearer $token',
              'content-type': 'application/json',
            },
            body: jsonEncode({
              'device_id': deviceId,
              'cursor': await state.cursor ?? 0,
              'changes': [for (final c in diff.changes) c.toJson()],
              if (rawProfile != null)
                'profile': {'map': jsonDecode(rawProfile), 'at_ms': sentStamp},
            }),
          )
          .timeout(const Duration(seconds: 60));
      // Not 200: change NOTHING locally. The next round re-diffs and sends
      // the same changes; strapd skips a replay whose hash it already has.
      if (res.statusCode != 200) {
        return SyncRoundResult(ran: false, error: 'HTTP ${res.statusCode}');
      }

      final reply = (jsonDecode(res.body) as Map).cast<String, Object?>();
      final incoming = [
        for (final e in (reply['changes'] as List? ?? const <Object?>[]))
          SyncChange.fromJson((e as Map).cast<String, Object?>()),
      ];
      await applyChanges(db, incoming);
      // Sent rows first, incoming second: where the two overlap the server's
      // winner must own the state hash, or the losing local edit would
      // re-send forever (and a re-delivered delete stays a no-op).
      await markSynced(db, state, diff.changes);
      await markSynced(db, state, incoming);
      final cursor = reply['cursor'];
      if (cursor is num) await state.setCursor(cursor.toInt());

      final days = rederiveDaysOf(<SyncChange>[...diff.changes, ...incoming]);

      // The server's profile, only when it is newer than what went out AND
      // than what is here now: an edit made on this phone during the round
      // stamped later than the server's copy and must not be overwritten.
      var profileChanged = false;
      final prof = reply['profile'];
      if (prof is Map && prof['map'] is Map && prof['at_ms'] is num) {
        final at = (prof['at_ms'] as num).toInt();
        await prefs.reload();
        if (at > sentStamp && at > profileStampOf(prefs)) {
          await prefs.setString(kProfilePref, jsonEncode(prof['map']));
          await prefs.setInt(kProfileStampPref, at);
          profileChanged = true;
        }
      }

      await prefs.setInt(kBlockedPref, diff.blockedDeletes);
      await prefs.setInt(
        kLastSyncPref,
        DateTime.now().millisecondsSinceEpoch,
      );
      final SyncRoundResult result = SyncRoundResult(
        ran: true,
        sent: diff.changes.length,
        received: incoming.length,
        conflicts: (reply['conflicts'] as num?)?.toInt() ?? 0,
        blockedDeletes: diff.blockedDeletes,
        rederiveDays: days,
        profileChanged: profileChanged,
      );
      lastRound = result;
      _changes.add(result);
      return result;
    } catch (e) {
      // A thrown error anywhere (network, timeout, a bad batch) leaves the
      // local side as it was — sqflite rolls the apply transaction back —
      // and the next round tries the same diff again.
      return SyncRoundResult(ran: false, error: '$e');
    } finally {
      // Opened per round, so close it per round: an instance that lives for
      // the app's lifetime must not leak one sqlite handle per sync.
      await state?.close();
    }
  }

  static String _newDeviceId() {
    final rnd = math.Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}