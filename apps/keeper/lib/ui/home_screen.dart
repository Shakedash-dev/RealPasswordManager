import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';

import '../keeper_controller.dart';
import 'activity_screen.dart';
import 'common.dart';
import 'entry_screen.dart';
import 'pair_screen.dart';
import 'recovery_screen.dart';

class HomeScreen extends StatelessWidget {
  final KeeperController controller;
  final ValueListenable<Prompt?> activePrompt;
  const HomeScreen({
    super.key,
    required this.controller,
    required this.activePrompt,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final text = Theme.of(context).textTheme;
        if (!controller.ready) {
          return Scaffold(
            body: Center(
              child: controller.error != null
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text('Could not start: ${controller.error}'),
                    )
                  : const CircularProgressIndicator(),
            ),
          );
        }
        final entries = controller.entries;
        final hosts = controller.hosts;
        return Scaffold(
          appBar: AppBar(
            title: const Text('RPS Keeper'),
            actions: [
              IconButton(
                key: const Key('open-activity'),
                tooltip: 'Activity',
                icon: const Icon(Icons.history),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => ActivityScreen(controller: controller),
                  ),
                ),
              ),
              IconButton(
                key: const Key('open-recovery'),
                tooltip: 'Recovery key',
                icon: const Icon(Icons.health_and_safety_outlined),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => RecoveryScreen(controller: controller),
                  ),
                ),
              ),
            ],
          ),
          floatingActionButton: FloatingActionButton.extended(
            key: const Key('pair'),
            icon: const Icon(Icons.qr_code_rounded),
            label: const Text('Pair computer'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => PairScreen(controller: controller),
              ),
            ),
          ),
          body: Stack(
            children: [
              ListView(
                padding: const EdgeInsets.only(bottom: 96),
                children: [
                  ListTile(
                    key: const Key('status'),
                    leading: Icon(
                      controller.running
                          ? Icons.wifi_tethering
                          : Icons.portable_wifi_off,
                      color: controller.running ? Colors.green : null,
                    ),
                    title: Text(
                      controller.running ? 'Ready for requests' : 'Stopped',
                    ),
                    subtitle: Text(
                      controller.running
                          ? '${controller.lanAddress ?? 'no network'}:${controller.boundPort}'
                          : 'Computers cannot reach this phone',
                    ),
                    trailing: Switch(
                      value: controller.running,
                      onChanged: (v) =>
                          v ? controller.start() : controller.stop(),
                    ),
                  ),
                  _Header('Secrets (${entries.length})'),
                  if (entries.isEmpty)
                    const ListTile(
                      title: Text('Nothing stored yet'),
                      subtitle: Text(
                        'Add secrets from a paired computer with `rps add`.',
                      ),
                    ),
                  for (final e in entries)
                    ListTile(
                      leading: Icon(typeIcon(e.type)),
                      title: Text(e.label),
                      subtitle: Text(
                        [
                          typeName(e.type),
                          if (e.policy.release == Release.phoneOnly)
                            'phone only',
                        ].join(' - '),
                      ),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              EntryScreen(controller: controller, entry: e),
                        ),
                      ),
                    ),
                  _Header('Computers (${hosts.length})'),
                  if (hosts.isEmpty)
                    const ListTile(title: Text('No computer paired')),
                  for (final h in hosts)
                    ListTile(
                      leading: const Icon(Icons.laptop),
                      title: Text(h.name),
                      subtitle: Text(
                        controller.keeper.lockoutFor(h.pub) != null
                            ? 'Paused after repeated denials - tap to resume'
                            : 'Key ${hexEncode(h.pub).substring(0, 12)}...',
                      ),
                      onTap: controller.keeper.lockoutFor(h.pub) != null
                          ? controller.clearLockouts
                          : null,
                      trailing: IconButton(
                        tooltip: 'Remove',
                        icon: const Icon(Icons.link_off),
                        onPressed: () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (c) => AlertDialog(
                              title: Text('Remove ${h.name}?'),
                              content: const Text(
                                'It will no longer be able to ask for secrets.',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(c, false),
                                  child: const Text('Cancel'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(c, true),
                                  child: const Text('Remove'),
                                ),
                              ],
                            ),
                          );
                          if (ok == true) await controller.removeHost(h);
                        },
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      'Each secret has its own hardware key. Every request needs your fingerprint or face.',
                      style: text.bodySmall,
                    ),
                  ),
                ],
              ),
              ValueListenableBuilder<Prompt?>(
                valueListenable: activePrompt,
                builder: (context, p, _) => p == null
                    ? const SizedBox.shrink()
                    : Positioned.fill(child: _PendingOverlay(p)),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _Header extends StatelessWidget {
  final String text;
  const _Header(this.text);
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );
}

/// Shown behind the native biometric sheet so the user sees, in the app's
/// own words, what the fingerprint will authorise.
class _PendingOverlay extends StatelessWidget {
  final Prompt p;
  const _PendingOverlay(this.p);
  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surface,
    child: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 48),
            Icon(typeIcon(p.type), size: 48),
            const SizedBox(height: 16),
            Text(p.title, style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 8),
            Text('Requested by ${p.hostName}'),
            if (p.hostNote != null && p.hostNote!.isNotEmpty) ...[
              const SizedBox(height: 16),
              UntrustedNote(p.hostNote!),
            ],
          ],
        ),
      ),
    ),
  );
}
