import 'package:material_ui/material_ui.dart';

import '../keeper_controller.dart';
import 'nav.dart';

/// Optional recovery key (off by default). The key pair is generated here,
/// the private half is shown once, and only the public half is kept.
class RecoveryScreen extends StatelessWidget {
  final KeeperController controller;
  const RecoveryScreen({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final fp = controller.recoveryFingerprintText;
        final text = Theme.of(context).textTheme;
        return Scaffold(
          appBar: AppBar(title: const Text('Recovery key')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                fp == null ? 'Off' : 'On - fingerprint $fp',
                key: const Key('recovery-state'),
                style: text.titleMedium,
              ),
              const SizedBox(height: 12),
              const Text(
                'Without a recovery key, losing this phone means losing your secrets. '
                'With one, anyone holding BOTH the recovery key and your computer\'s RPS '
                'folder can read everything, with no phone and no fingerprint. Store it '
                'offline (paper, safe). Only secrets saved after you turn it on are covered.',
              ),
              const SizedBox(height: 24),
              if (fp == null)
                FilledButton(
                  key: const Key('recovery-create'),
                  onPressed: () => _create(context),
                  child: const Text('Create recovery key'),
                )
              else
                OutlinedButton(
                  key: const Key('recovery-disable'),
                  onPressed: () => controller.disableRecovery(),
                  child: const Text('Turn off for new secrets'),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _create(BuildContext context) async {
    final (k, text) = await controller.newRecoveryKey();
    await controller.platform.setSecureWindow(true);
    try {
      if (!context.mounted) return;
      final ok = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => RecoveryKeyShow(keyText: text),
        ),
      );
      if (ok == true) await controller.enableRecovery(k.pk);
    } finally {
      k.sk.fillRange(0, k.sk.length, 0);
      await controller.platform.setSecureWindow(false);
    }
  }
}

/// Shows the key once and makes the user type the last group back.
class RecoveryKeyShow extends StatefulWidget {
  final String keyText;
  const RecoveryKeyShow({super.key, required this.keyText});

  @override
  State<RecoveryKeyShow> createState() => _RecoveryKeyShowState();
}

class _RecoveryKeyShowState extends State<RecoveryKeyShow> {
  final _c = TextEditingController();
  String get _last => widget.keyText.split('-').last;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final groups = widget.keyText.split('-');
    final matches = _c.text.trim().toUpperCase() == _last;
    return Scaffold(
      appBar: AppBar(title: const Text('Write this down')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('This is shown once. Screenshots are blocked.'),
          const SizedBox(height: 16),
          Wrap(
            key: const Key('recovery-key-text'),
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < groups.length; i++)
                Chip(
                  label: Text(
                    '${i + 1}. ${groups[i]}',
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 24),
          TextField(
            key: const Key('recovery-confirm'),
            controller: _c,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              labelText: 'Type group ${groups.length} to confirm',
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('recovery-save'),
            onPressed: matches ? () => popSelf(context, true) : null,
            child: const Text('I wrote it down - turn on'),
          ),
          TextButton(
            onPressed: () => popSelf(context, false),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }
}
