import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rpm_ui/rpm_ui.dart';
import 'package:rpm_core/rpm_core.dart';

import '../keeper_controller.dart';
import 'activity_screen.dart';
import 'approval_screen.dart';
import 'entry_screen.dart';
import 'pair_screen.dart';
import 'phrase_screen.dart';
import 'recovery_screen.dart';

class HomeScreen extends StatelessWidget {
  final KeeperController controller;
  final ValueListenable<Prompt?> activePrompt;
  const HomeScreen({
    super.key,
    required this.controller,
    required this.activePrompt,
  });

  void _go(BuildContext context, Widget w) =>
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => w));

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final t = Theme.of(context).textTheme;
        final cs = Theme.of(context).colorScheme;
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
        if (controller.needsSetup) {
          return SetupScreen(controller: controller);
        }
        final entries = controller.entries;
        final hosts = controller.hosts;
        return Scaffold(
          floatingActionButton: FloatingActionButton.extended(
            key: const Key('pair'),
            icon: const Icon(Icons.qr_code_scanner_rounded),
            label: const Text('Pair computer'),
            onPressed: () => _go(context, PairScreen(controller: controller)),
          ),
          body: Stack(
            children: [
              CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(
                    child: Band(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const RpmLockup(
                                size: 24,
                                color: Colors.white,
                                bit: Color(0xFFB9C4FF),
                              ),
                              const Spacer(),
                              IconButton(
                                key: const Key('open-activity'),
                                tooltip: 'Activity',
                                color: Colors.white,
                                icon: const Icon(Icons.history_rounded),
                                onPressed: () => _go(
                                  context,
                                  ActivityScreen(controller: controller),
                                ),
                              ),
                              if (!controller.wakesOnOpen)
                                IconButton(
                                  key: const Key('hide-status-notification'),
                                  tooltip: 'Turn off the "running in the background" notification',
                                  color: Colors.white,
                                  icon: const Icon(
                                    Icons.notifications_off_outlined,
                                  ),
                                  onPressed: controller.hideStatusNotification,
                                ),
                              IconButton(
                                key: const Key('open-recovery'),
                                tooltip: 'Recovery',
                                color: Colors.white,
                                icon: const Icon(
                                  Icons.health_and_safety_outlined,
                                ),
                                onPressed: () => _go(
                                  context,
                                  RecoveryScreen(controller: controller),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 18),
                          Text(
                            controller.keeper.name,
                            style: t.displaySmall?.copyWith(
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${entries.length} ${entries.length == 1 ? 'key' : 'keys'} locked in this phone  ·  '
                            '${hosts.length} ${hosts.length == 1 ? 'computer' : 'computers'}',
                            style: t.bodyMedium?.copyWith(
                              color: Colors.white.withValues(alpha: 0.8),
                            ),
                          ),
                          const SizedBox(height: 18),
                          _StatusPill(controller: controller),
                        ],
                      ),
                    ),
                  ),
                  if (controller.restoring)
                    SliverToBoxAdapter(
                      child: RestoreBanner(controller: controller),
                    ),
                  if (!controller.wakesOnOpen && !controller.screenOffReady)
                    SliverToBoxAdapter(
                      child: _ScreenOffCard(controller: controller),
                    ),
                  if (controller.wakesOnOpen && controller.hosts.isNotEmpty)
                    const SliverToBoxAdapter(child: _OpenWhenAskedCard()),
                  SliverToBoxAdapter(
                    child: _Section('Secrets', entries.length),
                  ),
                  if (entries.isEmpty)
                    const SliverToBoxAdapter(
                      child: _Empty(
                        Icons.key_rounded,
                        'Nothing stored yet',
                        'Add a secret on a paired computer. Its key is made and kept here.',
                      ),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      sliver: SliverList.list(
                        children: [
                          for (final e in entries)
                            _Row(
                              key: Key('entry-${e.label}'),
                              leading: _TypeBadge(e.type),
                              title: e.label,
                              subtitle: [
                                typeName(e.type),
                                if (e.policy.minIntervalSeconds > 0)
                                  'once per ${e.policy.minIntervalSeconds}s',
                              ].join('  ·  '),
                              trailing: e.policy.release == Release.phoneOnly
                                  ? const _Chip(
                                      Icons.smartphone_rounded,
                                      'Phone only',
                                    )
                                  : null,
                              onTap: () => _go(
                                context,
                                EntryScreen(controller: controller, entry: e),
                              ),
                            ),
                        ],
                      ),
                    ),
                  SliverToBoxAdapter(
                    child: _Section('Computers', hosts.length),
                  ),
                  if (hosts.isEmpty)
                    const SliverToBoxAdapter(
                      child: _Empty(
                        Icons.laptop_rounded,
                        'No computer paired',
                        'Open RPM on your computer, choose Show pairing code, then tap Pair computer.',
                      ),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      sliver: SliverList.list(
                        children: [for (final h in hosts) _hostRow(context, h)],
                      ),
                    ),
                  const SliverToBoxAdapter(child: SizedBox(height: 110)),
                ],
              ),
              ValueListenableBuilder<Prompt?>(
                valueListenable: activePrompt,
                builder: (context, p, _) => p == null
                    ? const SizedBox.shrink()
                    : Positioned.fill(
                        child: Material(
                          color: cs.surface,
                          child: RequestView(prompt: p),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _hostRow(BuildContext context, TrustedHost h) {
    final paused = controller.keeper.lockoutFor(h.pub) != null;
    final d = h.pairedAt.toLocal();
    return _Row(
      key: Key('host-${h.name}'),
      leading: const _TypeBadge(null),
      title: h.name,
      subtitle: h.cloned
          ? 'Blocked: its key was used from a copy of that computer\'s files. '
                'Remove it and pair again.'
          : paused
          ? 'Paused after repeated denials. Tap to resume.'
          : 'Paired ${d.day} ${_months[d.month - 1]} ${d.year}  ·  key ${hexEncode(h.pub).substring(0, 8)}',
      warn: paused || h.cloned,
      onTap: h.cloned
          ? () => _confirmRemove(context, h)
          : paused
          ? controller.clearLockouts
          : null,
      trailing: PopupMenuButton<String>(
        key: Key('host-menu-${h.name}'),
        tooltip: 'More',
        icon: const Icon(Icons.more_vert_rounded),
        onSelected: (_) => _confirmRemove(context, h),
        itemBuilder: (_) => [
          PopupMenuItem(value: 'remove', child: Text('Remove ${h.name}')),
        ],
      ),
    );
  }

  Future<void> _confirmRemove(BuildContext context, TrustedHost h) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Remove ${h.name}?'),
        content: const Text(
          'It will no longer be able to ask this phone for anything. What it stored stays encrypted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(c).colorScheme.error,
              foregroundColor: Theme.of(c).colorScheme.onError,
              minimumSize: const Size(64, 44),
            ),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok == true) await controller.removeHost(h);
  }
}

class _StatusPill extends StatelessWidget {
  final KeeperController controller;
  const _StatusPill({required this.controller});

  @override
  Widget build(BuildContext context) {
    final on = controller.running;
    final online = controller.online;
    final err = on ? controller.relayError : null;
    final t = Theme.of(context).textTheme;
    return Container(
      key: const Key('status'),
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(40),
      ),
      child: Row(
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: !on || err != null
                  ? const Color(0xFFFFB4B6)
                  : online
                  ? const Color(0xFF6CF0A6)
                  : const Color(0xFFFFD27A),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              !on
                  ? 'Off. Computers cannot reach this phone.'
                  : err != null
                  ? 'Relay refused the last reply: $err'
                  : online
                  ? 'Online. Ready for your computers.'
                  : 'Connecting to the relay...',
              style: t.bodyMedium?.copyWith(color: Colors.white),
            ),
          ),
          Switch(
            value: on,
            activeTrackColor: Colors.white.withValues(alpha: 0.35),
            onChanged: (v) => v ? controller.start() : controller.stop(),
          ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  final String title;
  final int count;
  const _Section(this.title, this.count);
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 26, 20, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(title, style: t.titleLarge),
          const SizedBox(width: 8),
          Text('$count', style: t.bodySmall),
        ],
      ),
    );
  }
}

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

class _Empty extends StatelessWidget {
  final IconData icon;
  final String title;
  final String hint;
  const _Empty(this.icon, this.title, this.hint);
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: cs.outlineVariant, width: 1.5),
      ),
      child: Row(
        children: [
          Icon(icon, color: cs.outline),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: t.titleSmall),
                const SizedBox(height: 2),
                Text(hint, style: t.bodySmall),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One row of a list, on its own rounded surface.
class _Row extends StatelessWidget {
  final Widget leading;
  final String title;
  final String subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool warn;
  const _Row({
    super.key,
    required this.leading,
    required this.title,
    required this.subtitle,
    this.trailing,
    this.onTap,
    this.warn = false,
  });

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: cs.brightness == Brightness.dark ? Rpm.nightSurface : Rpm.mist,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
            child: Row(
              children: [
                leading,
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: t.titleMedium,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: t.bodySmall?.copyWith(
                          color: warn ? cs.error : null,
                        ),
                      ),
                    ],
                  ),
                ),
                if (trailing != null) ...[const SizedBox(width: 8), trailing!],
                if (onTap != null && trailing == null || trailing is _Chip)
                  Icon(Icons.chevron_right_rounded, color: cs.outline),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Chip(this.icon, this.text);
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 4, 10, 4),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: cs.onPrimaryContainer),
          const SizedBox(width: 4),
          Text(
            text,
            style: t.labelSmall?.copyWith(color: cs.onPrimaryContainer),
          ),
        ],
      ),
    );
  }
}

class _TypeBadge extends StatelessWidget {
  final SecretType? type;
  const _TypeBadge(this.type);
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(typeIcon(type), size: 20, color: cs.onPrimaryContainer),
    );
  }
}

/// What the phone needs to answer while its screen is off.
class _ScreenOffCard extends StatelessWidget {
  final KeeperController controller;
  const _ScreenOffCard({required this.controller});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    Widget item(String key, String text, VoidCallback fix) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: t.bodyMedium?.copyWith(color: cs.onTertiaryContainer),
            ),
          ),
          TextButton(key: Key(key), onPressed: fix, child: const Text('Allow')),
        ],
      ),
    );
    return Container(
      key: const Key('screen-off-setup'),
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Answer requests with the screen off',
            style: t.titleSmall?.copyWith(color: cs.onTertiaryContainer),
          ),
          if (!controller.batteryExempt)
            item(
              'fix-battery',
              'Let RPM run in the background. Otherwise Android cuts its '
                  'connection when the screen is off.',
              controller.fixBattery,
            ),
          if (!controller.fullScreenAllowed)
            item(
              'fix-full-screen',
              'Let RPM turn the screen on for a request. Otherwise it is only '
                  'a silent notification.',
              controller.fixFullScreen,
            ),
        ],
      ),
    );
  }
}

/// iPhone: apps cannot keep listening in the background, so the computer
/// waits for the user to open RPM.
class _OpenWhenAskedCard extends StatelessWidget {
  const _OpenWhenAskedCard();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Container(
      key: const Key('open-when-asked'),
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Open RPM when your computer asks',
            style: t.titleSmall?.copyWith(color: cs.onTertiaryContainer),
          ),
          const SizedBox(height: 6),
          Text(
            'iPhone apps cannot listen in the background. Your computer '
            'waits about a minute for you to open RPM, then the request '
            'shows up here.',
            style: t.bodyMedium?.copyWith(color: cs.onTertiaryContainer),
          ),
        ],
      ),
    );
  }
}
