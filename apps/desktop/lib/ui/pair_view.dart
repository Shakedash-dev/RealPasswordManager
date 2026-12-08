import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_host/rps_host.dart';
import 'package:rps_ui/rps_ui.dart';

import '../controller.dart';
import 'widgets.dart';

/// Shown until a phone is paired: name this computer, show the QR, wait.
class PairView extends StatefulWidget {
  final DesktopController controller;
  final VoidCallback? onCancel; // re-pairing from settings
  const PairView({super.key, required this.controller, this.onCancel});

  @override
  State<PairView> createState() => _PairViewState();
}

class _PairViewState extends State<PairView> {
  final _name = TextEditingController();
  Pairing? _pairing;
  Timer? _tick;
  DateTime? _until;

  DesktopController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.computerName().then((n) {
      if (mounted && _name.text.isEmpty) _name.text = n;
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _pairing?.cancel();
    _name.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    final p = await c.startPairing(_name.text);
    if (p == null || !mounted) return;
    setState(() {
      _pairing = p;
      _until = DateTime.now().add(pairingTtl);
    });
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    final phone = await c.finishPairing(p);
    _tick?.cancel();
    if (!mounted) return;
    setState(() => _pairing = null);
    if (phone != null) {
      toast(context, 'Paired with $phone.');
      widget.onCancel?.call();
    }
  }

  Future<void> _restoreBackup() async {
    final f = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'RPS backup', extensions: ['rpsbackup', 'json']),
        XTypeGroup(label: 'Any file'),
      ],
    );
    if (f == null || !mounted) return;
    final n = c.restoreBackup(f.path);
    if (n != null && mounted) {
      toast(context, 'Restored $n secrets. Now pair your phone.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final p = _pairing;
    final left = _until == null
        ? 0
        : _until!.difference(DateTime.now()).inSeconds.clamp(0, 999);
    final restored = c.entries.isNotEmpty && !c.paired;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const RpsLockup(size: 30),
                    const SizedBox(height: 28),
                    Text('Pair your phone', style: t.displaySmall),
                    const SizedBox(height: 14),
                    Text(
                      restored
                          ? 'Backup loaded: ${c.entries.length} secrets. Pair '
                                'the phone that holds their keys to use them.'
                          : 'Your secrets are encrypted on this computer. Each '
                                'one needs your phone, and your fingerprint, to '
                                'open. Pairing is done once.',
                      style: t.bodyLarge,
                    ),
                    const SizedBox(height: 22),
                    for (final (i, s) in [
                      'Install RPS Keeper on your Android phone and finish its recovery phrase setup.',
                      'Tap "Pair computer" in the app.',
                      'Scan the code, then confirm this computer\'s name on the phone.',
                    ].indexed)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 26,
                              height: 26,
                              alignment: Alignment.center,
                              decoration: const BoxDecoration(
                                color: Rps.cobalt,
                                shape: BoxShape.circle,
                              ),
                              child: Text(
                                '${i + 1}',
                                style: Rps.w(
                                  Rps.text,
                                  13,
                                  700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(child: Text(s, style: t.bodyMedium)),
                          ],
                        ),
                      ),
                    const SizedBox(height: 14),
                    TextField(
                      key: const Key('computer-name'),
                      controller: _name,
                      enabled: p == null,
                      decoration: const InputDecoration(
                        labelText:
                            'This computer\'s name, as the phone will show it',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        if (p == null)
                          FilledButton.icon(
                            key: const Key('pair-start'),
                            onPressed: _start,
                            icon: const Icon(Icons.qr_code_2_rounded),
                            label: const Text('Show pairing code'),
                          ),
                        if (widget.onCancel != null) ...[
                          const SizedBox(width: 12),
                          TextButton(
                            onPressed: widget.onCancel,
                            child: const Text('Cancel'),
                          ),
                        ],
                      ],
                    ),
                    if (c.entries.isEmpty && p == null) ...[
                      const SizedBox(height: 18),
                      TextButton.icon(
                        key: const Key('restore-backup'),
                        onPressed: _restoreBackup,
                        icon: const Icon(Icons.restore_rounded),
                        label: const Text('New computer? Load a backup first'),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 40),
              SizedBox(
                width: 300,
                child: p == null
                    ? Panel(
                        padding: const EdgeInsets.all(28),
                        child: Column(
                          children: [
                            Icon(
                              Icons.qr_code_2_rounded,
                              size: 120,
                              color: Theme.of(context).colorScheme.outline,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              'The code appears here. It works once, for 2 minutes.',
                              style: t.bodySmall,
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      )
                    : Column(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(18),
                            child: QrView(p.qr, size: 272),
                          ),
                          const SizedBox(height: 14),
                          Text('No camera? Type this code', style: t.bodySmall),
                          const SizedBox(height: 4),
                          SelectableText(
                            p.code,
                            key: const Key('pair-code'),
                            style: Rps.code(22),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            'Waiting for the phone... ${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}',
                            style: t.bodySmall,
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
