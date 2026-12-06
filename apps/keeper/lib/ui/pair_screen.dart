import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:rps_core/rps_core.dart';

import '../keeper_controller.dart';

/// Shows the one-time pairing code. Closes when a new host appears or the
/// offer expires.
class PairScreen extends StatefulWidget {
  final KeeperController controller;
  const PairScreen({super.key, required this.controller});

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  PairingOffer? _offer;
  late final int _hostsAtStart = widget.controller.hosts.length;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChange);
    widget.controller.startPairing().then((o) {
      if (mounted) setState(() => _offer = o);
    });
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_offer != null &&
          widget.controller.keeper.activeOffer == null &&
          widget.controller.hosts.length == _hostsAtStart) {
        setState(() {}); // expired or burnt; show state
      } else {
        setState(() {});
      }
    });
  }

  void _onChange() {
    if (widget.controller.hosts.length > _hostsAtStart && mounted) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    widget.controller.removeListener(_onChange);
    if (widget.controller.keeper.activeOffer == _offer) {
      widget.controller.cancelPairing();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final o = _offer;
    final text = Theme.of(context).textTheme;
    final active = o != null && widget.controller.keeper.activeOffer == o;
    final left = o == null
        ? 0
        : o.expiresAt.difference(DateTime.now()).inSeconds.clamp(0, 999);
    return Scaffold(
      appBar: AppBar(title: const Text('Pair a computer')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Text('On the computer run:', style: text.bodyLarge),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: const SelectableText(
                'rps pair --scan',
                style: TextStyle(fontFamily: 'monospace'),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'and point its camera at this code, or paste the text below into `rps pair -`.',
              style: text.bodySmall,
            ),
            const SizedBox(height: 24),
            if (o == null)
              const Center(child: CircularProgressIndicator())
            else if (!active)
              Center(
                child: Column(
                  children: [
                    const Text('This code has expired or was used.'),
                    TextButton(
                      onPressed: () async {
                        final n = await widget.controller.startPairing();
                        setState(() => _offer = n);
                      },
                      child: const Text('New code'),
                    ),
                  ],
                ),
              )
            else ...[
              Center(
                child: Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(12),
                  child: QrImageView(
                    key: const Key('pair-qr'),
                    data: o.toQr(),
                    size: 260,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Center(
                child: Text(
                  'Expires in ${left}s - single use',
                  style: text.bodySmall,
                ),
              ),
              const SizedBox(height: 16),
              ExpansionTile(
                title: const Text('Show code as text'),
                children: [
                  SelectableText(
                    o.toQr(),
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Text('Address: ${o.address}', style: text.bodySmall),
              Text(
                'Phone key: ${hexEncode(o.keeperPub).substring(0, 16)}...',
                style: text.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
