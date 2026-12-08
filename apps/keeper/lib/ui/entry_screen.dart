import 'package:material_ui/material_ui.dart';
import 'package:rps_ui/rps_ui.dart';
import 'package:rps_core/rps_core.dart';

import '../keeper_controller.dart';

/// Entry policy editor. Policy lives on the phone only; the computer cannot
/// change it.
class EntryScreen extends StatefulWidget {
  final KeeperController controller;
  final EntryRecord entry;
  const EntryScreen({super.key, required this.controller, required this.entry});

  @override
  State<EntryScreen> createState() => _EntryScreenState();
}

class _EntryScreenState extends State<EntryScreen> {
  static const _intervals = [0, 10, 30, 60, 300];

  @override
  Widget build(BuildContext context) {
    final e = widget.entry;
    final p = e.policy;
    final host =
        widget.controller.keeper.state.hosts[e.createdBy]?.name ??
        'removed computer';
    final totp = e.type == SecretType.totp;
    return Scaffold(
      appBar: AppBar(title: Text(e.label)),
      body: ListView(
        children: [
          ListTile(
            leading: Icon(typeIcon(e.type)),
            title: Text(typeName(e.type)),
            subtitle: Text(
              'Added by $host on ${e.created.toLocal().toString().substring(0, 16)}',
            ),
          ),
          const Divider(),
          SwitchListTile(
            key: const Key('phone-only'),
            title: const Text('Phone only'),
            subtitle: Text(
              totp
                  ? 'One-time code seeds never leave the phone. Codes can still be sent.'
                  : 'Show on this screen instead of sending to the computer.',
            ),
            value: p.release == Release.phoneOnly,
            onChanged: totp
                ? null
                : (v) async {
                    await widget.controller.setPolicy(
                      e,
                      p.copyWith(release: v ? Release.phoneOnly : Release.host),
                    );
                    setState(() {});
                  },
          ),
          ListTile(
            title: const Text('Minimum time between requests'),
            subtitle: const Text(
              'Limits how often a computer can ask for this entry.',
            ),
            trailing: DropdownButton<int>(
              value: _intervals.contains(p.minIntervalSeconds)
                  ? p.minIntervalSeconds
                  : 0,
              items: [
                for (final s in _intervals)
                  DropdownMenuItem(
                    value: s,
                    child: Text(
                      s == 0
                          ? 'None'
                          : s < 60
                          ? '${s}s'
                          : '${s ~/ 60} min',
                    ),
                  ),
              ],
              onChanged: (s) async {
                await widget.controller.setPolicy(
                  e,
                  p.copyWith(minIntervalSeconds: s),
                );
                setState(() {});
              },
            ),
          ),
          const Divider(),
          ListTile(
            key: const Key('delete-entry'),
            leading: Icon(
              Icons.delete_outline,
              color: Theme.of(context).colorScheme.error,
            ),
            title: Text(
              'Delete',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            subtitle: const Text(
              'Destroys the key. The copy on the computer becomes unreadable.',
            ),
            onTap: () async {
              final nav = Navigator.of(context);
              if (await widget.controller.deleteEntry(e)) nav.pop();
            },
          ),
        ],
      ),
    );
  }
}
