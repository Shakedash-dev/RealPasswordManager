import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_host/rps_host.dart';

import '../controller.dart';
import 'widgets.dart';

/// Recovery, backup and the paired phone.
class SettingsView extends StatelessWidget {
  final DesktopController controller;
  final VoidCallback onRepair;
  const SettingsView({
    super.key,
    required this.controller,
    required this.onRepair,
  });

  DesktopController get c => controller;

  void _done(BuildContext context, String ok) {
    if (c.error != null) {
      toast(context, c.error!, error: true);
      c.clearError();
    } else {
      toast(context, ok);
    }
  }

  Future<void> _backup(BuildContext context) async {
    final d = DateTime.now();
    final loc = await getSaveLocation(
      suggestedName:
          'rps-${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}.rpsbackup',
    );
    if (loc == null || !context.mounted) return;
    final n = c.backup(loc.path);
    if (context.mounted) _done(context, 'Backed up $n secrets to ${loc.path}.');
  }

  Future<void> _addRecovery(BuildContext context) async {
    final n = await c.addRecovery();
    if (context.mounted) {
      _done(context, 'Added $n secrets to the recovery phrase.');
    }
  }

  Future<void> _restore(BuildContext context) async {
    final r = await c.restore();
    if (!context.mounted) return;
    if (r == null) return _done(context, '');
    final moved = r.values.where((o) => o == RestoreOutcome.restored).length;
    final skipped = r.entries
        .where(
          (x) =>
              x.value == RestoreOutcome.notCovered ||
              x.value == RestoreOutcome.otherPhrase,
        )
        .map((x) => x.key.label)
        .toList();
    toast(
      context,
      'Moved $moved of ${r.length} secrets.'
      '${skipped.isEmpty ? ' Tap Finish on the phone.' : ' Not recoverable: ${skipped.join(', ')}.'}',
      error: skipped.isNotEmpty,
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final k = c.phone;
    final st = c.status;
    return ListView(
      padding: const EdgeInsets.fromLTRB(40, 36, 40, 40),
      children: [
        Text('Recovery & backup', style: t.headlineMedium),
        const SizedBox(height: 8),
        Text(
          'A secret opens with one of each: your phone or its recovery '
          'phrase, AND this computer or a backup of it.',
          style: t.bodyMedium,
        ),
        const SizedBox(height: 28),
        _Section(
          icon: Icons.save_alt_rounded,
          title: 'Backup of this computer',
          body: c.entries.isEmpty
              ? 'Nothing to back up yet.'
              : c.backupStale
              ? 'Your newest changes are not in a backup. If this computer is '
                    'lost, they are lost.'
              : 'Your backup is up to date.',
          warn: c.backupStale,
          note:
              'The file is encrypted and useless without your phone or the '
              'recovery phrase. Labels and websites are readable. Keep it '
              'apart from the phrase.',
          action: FilledButton.icon(
            key: const Key('backup'),
            onPressed: c.entries.isEmpty ? null : () => _backup(context),
            icon: const Icon(Icons.save_alt_rounded, size: 20),
            label: const Text('Back up...'),
          ),
        ),
        _Section(
          icon: Icons.key_rounded,
          title: 'Recovery phrase',
          body: c.uncovered == 0
              ? 'Every secret can be recovered with the phrase.'
              : '${c.uncovered} secrets were saved before the phrase existed '
                    'and are lost if the phone is lost.',
          warn: c.uncovered > 0,
          note: st?.recovery == null
              ? null
              : 'Phrase fingerprint on ${k?.name}: ${st!.recovery}',
          action: c.uncovered == 0
              ? null
              : FilledButton.icon(
                  key: const Key('add-recovery'),
                  onPressed: () => _addRecovery(context),
                  icon: const Icon(Icons.verified_user_outlined, size: 20),
                  label: const Text('Add them (one approval each)'),
                ),
        ),
        _Section(
          icon: Icons.phonelink_setup_rounded,
          title: 'Replaced your phone?',
          body:
              'On the new phone choose Restore and type the 24 words. Then pair '
              'it here and move your secrets onto it.',
          action: Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              OutlinedButton(
                key: const Key('repair'),
                onPressed: onRepair,
                child: const Text('Pair a phone'),
              ),
              FilledButton(
                key: const Key('restore'),
                onPressed: c.entries.isEmpty ? null : () => _restore(context),
                child: const Text('Move secrets to the new phone'),
              ),
            ],
          ),
        ),
        _Section(
          icon: Icons.phone_android_rounded,
          title: 'Paired phone',
          body: k == null
              ? 'None'
              : '${k.name}  ·  key ${hexEncode(k.pub).substring(0, 16)}',
          note: k?.relay == null ? null : 'Relay: ${k!.relay}',
          action: OutlinedButton(
            key: const Key('ping'),
            onPressed: () async {
              await c.ping();
              if (context.mounted) _done(context, '${k?.name} is reachable.');
            },
            child: const Text('Check connection'),
          ),
        ),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  final IconData icon;
  final String title, body;
  final String? note;
  final Widget? action;
  final bool warn;
  const _Section({
    required this.icon,
    required this.title,
    required this.body,
    this.note,
    this.action,
    this.warn = false,
  });

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Panel(
        padding: const EdgeInsets.all(22),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              icon,
              color: warn ? Theme.of(context).colorScheme.error : cs.primary,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: t.titleMedium),
                  const SizedBox(height: 4),
                  Text(
                    body,
                    style: t.bodyMedium?.copyWith(
                      color: warn ? Theme.of(context).colorScheme.error : null,
                    ),
                  ),
                  if (note != null) ...[
                    const SizedBox(height: 6),
                    Text(note!, style: t.bodySmall),
                  ],
                  if (action != null) ...[const SizedBox(height: 14), action!],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
