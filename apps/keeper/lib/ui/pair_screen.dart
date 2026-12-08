import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:rps_ui/rps_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:rps_core/rps_core.dart';

import '../keeper_controller.dart';
import 'nav.dart';

/// Builds the camera view; calls [onCode] with each QR text it reads.
/// Injectable so widget tests run without a camera.
typedef ScannerBuilder = Widget Function(
  BuildContext context,
  void Function(String) onCode,
);

Widget _cameraScanner(BuildContext context, void Function(String) onCode) =>
    MobileScanner(
      controller: MobileScannerController(formats: [BarcodeFormat.qrCode]),
      onDetect: (c) {
        for (final b in c.barcodes) {
          final v = b.rawValue;
          if (v != null) onCode(v);
        }
      },
      errorBuilder: (context, error) => _CameraUnavailable(error.toString()),
    );

class _CameraUnavailable extends StatelessWidget {
  final String detail;
  const _CameraUnavailable(this.detail);
  @override
  Widget build(BuildContext context) => Container(
    color: Rps.night,
    padding: const EdgeInsets.all(20),
    alignment: Alignment.center,
    child: Text(
      'Camera unavailable. Type the code below instead.',
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: Colors.white),
    ),
  );
}

/// Pairing: the computer shows a QR (`rps pair`); this screen scans it, or
/// takes the 16-character code typed in. Closes once the computer is paired.
class PairScreen extends StatefulWidget {
  final KeeperController controller;
  final ScannerBuilder scanner;
  const PairScreen({
    super.key,
    required this.controller,
    this.scanner = _cameraScanner,
  });

  @override
  State<PairScreen> createState() => _PairScreenState();
}

enum _Stage { scan, waiting, expired }

class _PairScreenState extends State<PairScreen> {
  late final int _hostsAtStart = widget.controller.hosts.length;
  final _code = TextEditingController();
  _Stage _stage = _Stage.scan;
  String? _error;
  bool _busy = false;
  Timer? _expiry;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChange);
  }

  void _onChange() {
    if (widget.controller.hosts.length > _hostsAtStart && mounted) {
      widget.controller.removeListener(_onChange);
      popSelf(context, true);
    }
  }

  @override
  void dispose() {
    _expiry?.cancel();
    _code.dispose();
    widget.controller.removeListener(_onChange);
    if (_stage == _Stage.waiting) widget.controller.cancelPairing();
    super.dispose();
  }

  Future<void> _submit(String text) async {
    if (_busy || _stage == _Stage.waiting) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.pairWithCode(text);
      if (!mounted) return;
      _expiry = Timer(pairingTtl, () {
        if (mounted && _stage == _Stage.waiting) {
          widget.controller.cancelPairing();
          setState(() => _stage = _Stage.expired);
        }
      });
      setState(() => _stage = _Stage.waiting);
    } on FormatException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) {
        setState(
          () => _error =
              'Could not reach the relay. Check the internet connection. ($e)',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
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
                'rps pair',
                style: Rps.w(Rps.mono, 16, 600, color: cs.onSurface),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'and point this phone at the QR code it shows.',
              style: t.bodySmall,
            ),
            const SizedBox(height: 20),
            if (_stage == _Stage.scan) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(20),
                child: AspectRatio(
                  aspectRatio: 1,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      widget.scanner(context, _submit),
                      IgnorePointer(
                        child: Container(
                          margin: const EdgeInsets.all(36),
                          decoration: BoxDecoration(
                            border: Border.all(color: Colors.white, width: 3),
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Text('No camera? Type the code instead', style: t.titleSmall),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('pair-code-input'),
                      controller: _code,
                      textCapitalization: TextCapitalization.characters,
                      autocorrect: false,
                      enableSuggestions: false,
                      style: Rps.w(Rps.mono, 18, 600, color: cs.onSurface),
                      decoration: const InputDecoration(
                        hintText: 'ABCD-EFGH-2345-WXYZ',
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: _submit,
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    key: const Key('pair-code-submit'),
                    onPressed: _busy ? null : () => _submit(_code.text),
                    child: const Text('Pair'),
                  ),
                ],
              ),
            ],
            if (_stage == _Stage.waiting)
              Column(
                key: const Key('pair-waiting'),
                children: [
                  const SizedBox(height: 24),
                  const CircularProgressIndicator(),
                  const SizedBox(height: 20),
                  Text(
                    'Connecting to your computer...',
                    style: t.titleMedium,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'You will be asked to confirm its name and a 2-digit code. '
                    'The same code is shown on the computer.',
                    style: t.bodyMedium,
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            if (_stage == _Stage.expired)
              Column(
                children: [
                  const SizedBox(height: 24),
                  Text(
                    'The computer did not connect in time.',
                    style: t.bodyLarge,
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: () => setState(() {
                      _stage = _Stage.scan;
                      _code.clear();
                    }),
                    child: const Text('Scan again'),
                  ),
                ],
              ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                key: const Key('pair-error'),
                style: t.bodyMedium?.copyWith(color: cs.error),
              ),
            ],
            const SizedBox(height: 20),
            Text(
              'Phone and computer talk through an encrypted relay, so they do '
              'not need to share a network. You only pair once.',
              style: t.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
