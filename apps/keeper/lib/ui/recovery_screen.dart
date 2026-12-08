import 'package:material_ui/material_ui.dart';

import '../keeper_controller.dart';

/// Recovery phrase status. The phrase is mandatory and cannot be changed or
/// turned off (a swapped phrase would split secrets across two phrases).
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
          appBar: AppBar(title: const Text('Recovery')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                fp == null
                    ? 'No recovery phrase'
                    : 'Phrase set - fingerprint $fp',
                key: const Key('recovery-state'),
                style: text.titleMedium,
              ),
              const SizedBox(height: 12),
              const Text(
                'A secret can be read with one of each: this phone or the '
                'recovery phrase, AND your computer or a backup of it.',
              ),
              const SizedBox(height: 12),
              const Text(
                'Lost this phone: on a new phone choose Restore, type the '
                'phrase, then on your computer run realpm pair and realpm restore.',
              ),
              const SizedBox(height: 12),
              const Text(
                'Lost your computer: on a new computer run realpm restore-backup '
                'FILE, then realpm pair. Make backups with realpm backup FILE '
                'after adding secrets.',
              ),
              const SizedBox(height: 12),
              const Text(
                'Secrets saved before the phrase existed: run realpm add-recovery '
                'on the computer (realpm ls marks them).',
              ),
            ],
          ),
        );
      },
    );
  }
}
