// Settings › Data › Pulseline server: point this phone at a strapd instance.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ui2/screens/metric_detail.dart' show detailScaffold;
import '../ui2/ui2.dart';
import 'strapd_gateway.dart';
import 'strapd_sync.dart';

class StrapdSettingsScreen extends StatefulWidget {
  const StrapdSettingsScreen({super.key});

  @override
  State<StrapdSettingsScreen> createState() => _StrapdSettingsScreenState();
}

class _StrapdSettingsScreenState extends State<StrapdSettingsScreen> {
  final _url = TextEditingController();
  final _token = TextEditingController();
  StrapdStatus? _status;
  String? _test;
  bool _busy = false;
  StreamSubscription<void>? _sub;
  // Typed-data sync, read out of prefs + the last round's result.
  int? _lastSyncMs;
  int _blockedDeletes = 0;
  SyncRoundResult? _syncRound;
  StreamSubscription<void>? _syncSub;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      _url.text = p.getString(StrapdGateway.kUrlPref) ?? '';
      _token.text = p.getString(StrapdGateway.kTokenPref) ?? '';
      if (mounted) setState(() {});
    });
    _sub = StrapdGateway.instance.changes.listen((_) => _refresh());
    _syncSub = StrapdSync.instance.changes.listen((_) => _refresh());
    _refresh();
  }

  Future<void> _refresh() async {
    final s = await StrapdGateway.instance.status();
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() {
        _status = s;
        _lastSyncMs = prefs.getInt(StrapdSync.kLastSyncPref);
        _blockedDeletes = prefs.getInt(StrapdSync.kBlockedPref) ?? 0;
        _syncRound = StrapdSync.instance.lastRound;
      });
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _syncSub?.cancel();
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _testAndSave() => _run(() async {
        try {
          final s = await StrapdGateway.test(_url.text, _token.text);
          await StrapdGateway.instance.configure(_url.text, _token.text);
          _test = 'Connected · schema ${s['schema']}, algo ${s['algo']}, '
              '${s['derived_days']} days on the server';
        } catch (e) {
          _test = 'Not saved: ${e is StateError ? e.message : e}';
        }
        await _refresh();
      });

  Future<void> _disconnect() => _run(() async {
        await StrapdGateway.instance.configure('', '');
        _url.clear();
        _token.clear();
        _test = 'Disconnected. Nothing more is queued or sent.';
        await _refresh();
      });

  /// The mass-delete guard held deletions back; the user confirmed them.
  Future<void> _deleteOnServerToo() => _run(() async {
        await StrapdSync.instance.round(allowMassDelete: true);
        await _refresh();
      });

  String _clock(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final s = _status;
    String line(StrapdStatus s) {
      if (!s.configured) return 'Not connected. The phone keeps your data to itself.';
      final last = s.lastUploadAt;
      final parts = [
        s.pending == 0 ? 'Up to date' : '${s.pending} records waiting',
        if (last != null)
          'last upload ${last.hour.toString().padLeft(2, '0')}:${last.minute.toString().padLeft(2, '0')}',
      ];
      return parts.join(' · ');
    }

    return detailScaffold(c, 'Pulseline server', [
      Text(
        'Send a copy of what the band hands over to your own strapd server, so '
        'your desktop and browser show the same numbers. The phone keeps '
        'working exactly as before; records wait here until the server has them.',
        style: F.cap.copyWith(color: p.ink2, height: 1.5),
      ),
      const SizedBox(height: S.x5),
      _field(c, _url, 'SERVER URL', 'http://omarchy.local:8790', TextInputType.url),
      const SizedBox(height: S.x4),
      _field(c, _token, 'TOKEN', 'STRAPD_TOKEN from the server', TextInputType.visiblePassword,
          obscure: true),
      const SizedBox(height: S.x5),
      Row(children: [
        Expanded(
          child: FilledButton(
            onPressed: _busy ? null : _testAndSave,
            child: Text(_busy ? 'Checking…' : 'Test and save'),
          ),
        ),
        if (s?.configured ?? false) ...[
          const SizedBox(width: S.x3),
          OutlinedButton(onPressed: _busy ? null : _disconnect, child: const Text('Disconnect')),
        ],
      ]),
      if (_test != null) ...[
        const SizedBox(height: S.x3),
        Text(_test!, style: F.cap.copyWith(color: p.ink2)),
      ],
      const SizedBox(height: S.x5),
      if (s != null) ...[
        Text('STATUS', style: F.over.copyWith(color: p.ink3)),
        const SizedBox(height: S.x2),
        Text(line(s), style: F.body.copyWith(color: p.ink)),
        if (s.configured && s.lastError != null) ...[
          const SizedBox(height: S.x2),
          Text('Last error: ${s.lastError}', style: F.cap.copyWith(color: p.ink3)),
        ],
        if (s.configured) ...[
          const SizedBox(height: S.x2),
          Text(
            'Typed data: last synced '
            '${_lastSyncMs == null ? 'never' : _clock(_lastSyncMs!)}',
            style: F.body.copyWith(color: p.ink),
          ),
          if ((_syncRound?.conflicts ?? 0) > 0) ...[
            const SizedBox(height: S.x2),
            Text('${_syncRound!.conflicts} conflicts kept',
                style: F.cap.copyWith(color: p.ink2)),
          ],
          if (_blockedDeletes > 0) ...[
            const SizedBox(height: S.x2),
            Text(
              '$_blockedDeletes deletions held back: this phone deleted many '
              'entries at once',
              style: F.cap.copyWith(color: p.on(C.red)),
            ),
            TextButton(
              onPressed: _busy ? null : _deleteOnServerToo,
              child: const Text('Delete them on the server too'),
            ),
          ],
        ],
        if (s.configured && s.pending > 0) ...[
          const SizedBox(height: S.x3),
          TextButton(
            onPressed: _busy ? null : () => _run(StrapdGateway.instance.kick),
            child: const Text('Upload now'),
          ),
        ],
      ],
    ]);
  }

  Widget _field(BuildContext c, TextEditingController ctl, String label, String hint,
      TextInputType kind, {bool obscure = false}) {
    final p = P.of(c);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: F.over.copyWith(color: p.ink3)),
      TextField(
        controller: ctl,
        keyboardType: kind,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
        style: F.head.copyWith(color: p.ink),
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: F.cap.copyWith(color: p.ink3),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: S.x3),
          enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: p.line)),
          focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: p.on(C.green))),
        ),
      ),
    ]);
  }
}
