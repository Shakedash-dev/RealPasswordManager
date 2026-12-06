import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';

IconData typeIcon(SecretType? t) => switch (t) {
  SecretType.password => Icons.key_rounded,
  SecretType.totp => Icons.timer_outlined,
  SecretType.note => Icons.sticky_note_2_outlined,
  SecretType.seedPhrase => Icons.grid_view_rounded,
  SecretType.file => Icons.insert_drive_file_outlined,
  SecretType.bytes => Icons.memory_rounded,
  null => Icons.devices_rounded,
};

String typeName(SecretType t) => switch (t) {
  SecretType.password => 'Password',
  SecretType.totp => 'One-time code',
  SecretType.note => 'Note',
  SecretType.seedPhrase => 'Seed phrase',
  SecretType.file => 'File',
  SecretType.bytes => 'Raw bytes',
};

/// Host-supplied text. Always boxed and labelled as unverified so it can
/// never pass for the phone's own wording.
class UntrustedNote extends StatelessWidget {
  final String note;
  const UntrustedNote(this.note, {super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const Key('untrusted-note'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(color: cs.outline),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'MESSAGE FROM COMPUTER - NOT VERIFIED',
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: cs.outline),
          ),
          const SizedBox(height: 4),
          Text(note, style: const TextStyle(fontStyle: FontStyle.italic)),
        ],
      ),
    );
  }
}
