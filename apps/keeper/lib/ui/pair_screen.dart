import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:rps_core/rps_core.dart';

import '../keeper_controller.dart';
import 'theme.dart';
import 'nav.dart';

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
      widget.controller.removeListener(_onChange);
      popSelf(context, true);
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
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final active = o != null && widget.controller.keeper.activeOffer == o;
    final left = o == null
        ? 0
        : o.expiresAt
              .difference(DateTime.now())
              .inSeconds
              .clamp(0, pairingTtl.inSeconds);
    return Scaffold(
      appBar: AppBar(title: const Text('Pair a computer')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
          children: [
            Text('On the computer, run', style: t.bodyLarge),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                'rps pair --scan',
                style: Rps.w(Rps.mono, 16, 600, color: cs.onSurface),
              ),
            ),
            const SizedBox(height: 6),
            Text('and hold this screen up to its camera.', style: t.bodySmall),
            const SizedBox(height: 24),
            if (o == null)
              const Center(child: CircularProgressIndicator())
            else if (!active)
              Column(
                children: [
                  Text('This code expired or was used.', style: t.bodyLarge),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: () async {
                      final n = await widget.controller.startPairing();
                      setState(() => _offer = n);
                    },
                    child: const Text('New code'),
                  ),
                ],
              )
            else ...[
              AspectRatio(
                aspectRatio: 1,
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: cs.outlineVariant, width: 1.5),
                  ),
                  padding: const EdgeInsets.all(18),
                  child: QrImageView(
                    key: const Key('pair-qr'),
                    data: o.toQr(),
                    eyeStyle: const QrEyeStyle(
                      eyeShape: QrEyeShape.square,
                      color: Rps.ink,
                    ),
                    dataModuleStyle: const QrDataModuleStyle(
                      dataModuleShape: QrDataModuleShape.square,
                      color: Rps.ink,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: left / pairingTtl.inSeconds,
                  minHeight: 4,
                  backgroundColor: cs.surfaceContainerHighest,
                ),
              ),
              const SizedBox(height: 8),
              Text('Works once. Expires in ${left}s.', style: t.bodySmall),
              const SizedBox(height: 20),
              Text(
                'You will be asked to confirm the computer\'s name and a 2-digit code on this phone.',
                style: t.bodyMedium,
              ),
              const SizedBox(height: 8),
              ExpansionTile(
                key: const Key('pair-manual'),
                tilePadding: EdgeInsets.zero,
                title: Text('No camera? Type it in', style: t.titleSmall),
                expandedAlignment: Alignment.centerLeft,
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('On the computer, run', style: t.bodySmall),
                  const SizedBox(height: 6),
                  Text(
                    'rps pair',
                    style: Rps.w(Rps.mono, 16, 600, color: cs.onSurface),
                  ),
                  const SizedBox(height: 14),
                  Text('Phone address', style: t.bodySmall),
                  Text(
                    o.address,
                    key: const Key('pair-address'),
                    style: Rps.w(Rps.mono, 22, 600, color: cs.onSurface),
                  ),
                  const SizedBox(height: 10),
                  Text('Code', style: t.bodySmall),
                  Text(
                    formatPairCode(o.code),
                    key: const Key('pair-code'),
                    style: Rps.w(Rps.mono, 22, 600, color: cs.onSurface),
                  ),
                  const SizedBox(height: 16),
                ],
              ),
              Text(
                'Phone key ${hexEncode(o.keeperPub).substring(0, 8)}',
                style: t.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
