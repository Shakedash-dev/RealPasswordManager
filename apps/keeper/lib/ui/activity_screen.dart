import 'package:material_ui/material_ui.dart';
import 'package:rpm_core/rpm_core.dart';

import '../keeper_controller.dart';

IconData outcomeIcon(String o) => switch (o) {
  'approved' || 'enabled' => Icons.check_circle_outline,
  'denied' || 'disabled' => Icons.block,
  'rate_limited' => Icons.hourglass_bottom,
  'rejected_unknown_host' ||
  'bad_psk' ||
  'mismatch' ||
  'suspected' ||
  'wrong' => Icons.gpp_maybe_outlined,
  _ => Icons.error_outline,
};

String describe(AuditEvent e) {
  final what = switch (e.action) {
    'reveal' => 'Sent "${e.label}"',
    'show' => 'Showed "${e.label}" on phone',
    'totp' => 'Code for "${e.label}"',
    'create' => 'Saved "${e.label}"',
    'delete' => 'Deleted "${e.label}"',
    'pair' =>
      e.outcome == 'bad_psk'
          ? 'Pairing attempt with a wrong code'
          : 'Paired ${e.host ?? e.label ?? ''}',
    'connect' => 'Unknown computer tried to connect',
    'recovery' => 'Recovery key ${e.outcome}',
    'clone' => 'Blocked ${e.host}: its key was used from a copy',
    'code' => 'Wrong code typed 3 times for "${e.label}"',
    _ => '${e.action} ${e.label ?? ''}',
  };
  return what;
}

class ActivityScreen extends StatelessWidget {
  final KeeperController controller;
  const ActivityScreen({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final rs = controller.audit.records.reversed.toList();
        final cs = Theme.of(context).colorScheme;
        return Scaffold(
          appBar: AppBar(title: const Text('Activity')),
          body: ListView(
            children: [
              if (!controller.auditIntact)
                ListTile(
                  key: const Key('audit-broken'),
                  leading: Icon(Icons.warning_amber, color: cs.error),
                  title: const Text('Log was modified outside the app'),
                  subtitle: const Text(
                    'The hash chain does not verify. Treat older entries as untrustworthy.',
                  ),
                ),
              if (rs.isEmpty) const ListTile(title: Text('No activity yet')),
              for (final r in rs)
                ListTile(
                  dense: true,
                  leading: Icon(
                    outcomeIcon(r.event.outcome),
                    color: r.event.outcome == 'approved' ? null : cs.error,
                  ),
                  title: Text(describe(r.event)),
                  subtitle: Text(
                    [
                      r.event.time.toLocal().toString().substring(0, 19),
                      if (r.event.host != null) r.event.host!,
                      if (r.event.hostKey != null && r.event.host == null)
                        'key ${r.event.hostKey}',
                      if (r.event.outcome != 'approved')
                        r.event.outcome.replaceAll('_', ' '),
                    ].join(' - '),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
