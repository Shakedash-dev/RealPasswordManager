import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:rps_ui/rps_ui.dart';
import 'package:rps_core/rps_core.dart';

import 'nav.dart';

String verbFor(PromptAction a) => switch (a) {
  PromptAction.create => 'Lock a new secret',
  PromptAction.reveal => 'Unlock on computer',
  PromptAction.showOnPhone => 'Show on this phone',
  PromptAction.totp => 'Send a one-time code',
  PromptAction.delete => 'Delete for good',
  PromptAction.pair => 'Pair a new computer',
  PromptAction.addRecovery => 'Add to recovery phrase',
  PromptAction.restore => 'Restore to this phone',
};

/// The request, laid out like a token's confirm display: who asks (host
/// name from the pairing record), what it wants (the phone's own label on a
/// tag), the match code, and the host's unverified note last.
class RequestView extends StatelessWidget {
  final Prompt prompt;
  final Widget? footer;

  /// Seconds left and the total, for the countdown ring.
  final (int, int)? countdown;
  const RequestView({
    super.key,
    required this.prompt,
    this.footer,
    this.countdown,
  });

  @override
  Widget build(BuildContext context) {
    final p = prompt;
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final destructive = p.action == PromptAction.delete;
    final accent = destructive ? cs.error : cs.primary;
    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
              children: [
                // Who asks: the name this phone gave it at pairing.
                Row(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.laptop_rounded,
                        size: 22,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            p.hostName,
                            key: const Key('approval-host'),
                            style: t.titleMedium,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            p.action == PromptAction.pair
                                ? 'wants to pair with this phone'
                                : 'asks this phone',
                            style: t.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    if (countdown != null) _Ring(countdown!.$1, countdown!.$2),
                  ],
                ),
                const SizedBox(height: 26),
                Semantics(
                  label: p.title,
                  excludeSemantics: true,
                  child: Text(
                    verbFor(p.action),
                    key: const Key('approval-verb'),
                    style: t.headlineMedium?.copyWith(color: accent),
                  ),
                ),
                const SizedBox(height: 14),
                KeyTag(
                  label: p.action == PromptAction.pair ? p.hostName : p.label,
                  type: p.type,
                ),
                if (p.matchCode != null) ...[
                  const SizedBox(height: 14),
                  _CodeCard(code: p.matchCode!, host: p.hostName),
                ],
                if (p.hostNote != null && p.hostNote!.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  UntrustedNote(p.hostNote!),
                ],
                const SizedBox(height: 18),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        destructive
                            ? Icons.warning_amber_rounded
                            : Icons.info_outline_rounded,
                        size: 18,
                        color: destructive ? cs.error : cs.secondary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _consequence(p),
                        key: const Key('consequence'),
                        style: t.bodyMedium,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          ?footer,
        ],
      ),
    );
  }
}

/// The match code the computer shows too.
class _CodeCard extends StatelessWidget {
  final String code;
  final String host;
  const _CodeCard({required this.code, required this.host});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 14, 18, 14),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        children: [
          Text(
            code,
            key: const Key('match-code'),
            style: Rps.code(48, color: cs.onPrimaryContainer),
          ),
          const SizedBox(width: 18),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Same code on $host?',
                  style: t.titleSmall?.copyWith(color: cs.onPrimaryContainer),
                ),
                const SizedBox(height: 2),
                Text(
                  'If it shows another one, deny.',
                  style: t.bodySmall?.copyWith(color: cs.onPrimaryContainer),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Ring extends StatelessWidget {
  final int left, total;
  const _Ring(this.left, this.total);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Semantics(
      label: 'Denies itself in $left seconds',
      excludeSemantics: true,
      child: SizedBox(
        width: 44,
        height: 44,
        child: Stack(
          alignment: Alignment.center,
          children: [
            CircularProgressIndicator(
              value: total == 0 ? 0 : left / total,
              strokeWidth: 3,
              color: left <= 10 ? cs.error : cs.primary,
              backgroundColor: cs.outlineVariant,
            ),
            Text('$left', key: const Key('countdown'), style: t.labelMedium),
          ],
        ),
      ),
    );
  }
}

String _consequence(Prompt p) => switch (p.action) {
  PromptAction.reveal =>
    'Your fingerprint unlocks the key to this one secret. ${p.hostName} decrypts it; this phone never sees it.',
  PromptAction.showOnPhone =>
    'It appears on this screen only and is never sent.',
  PromptAction.totp =>
    'Only the 6-8 digit code is sent. The seed is never sent to the computer.',
  PromptAction.create =>
    'A new hardware key locks this secret alone. It was typed on ${p.hostName} and is encrypted there; this phone never sees it.',
  PromptAction.delete =>
    'The key on this phone is destroyed and ${p.hostName} drops its copy. An older backup can still bring it back with your recovery phrase.',
  PromptAction.pair =>
    '${p.hostName} will be able to ask for secrets. Every request still needs you.',
  PromptAction.addRecovery =>
    'The key to this secret is also locked to your recovery phrase, so the phrase plus a backup of ${p.hostName} can restore it. Nothing readable is sent.',
  PromptAction.restore =>
    'Your recovery phrase opens this secret\'s key and a new hardware key on this phone takes over. The name and type come from ${p.hostName}: check they look right.',
};

class ApprovalScreen extends StatefulWidget {
  final Prompt prompt;
  final Duration timeout;
  const ApprovalScreen({
    super.key,
    required this.prompt,
    required this.timeout,
  });

  @override
  State<ApprovalScreen> createState() => _ApprovalScreenState();
}

class _ApprovalScreenState extends State<ApprovalScreen> {
  Timer? _t;
  late int _left = widget.timeout.inSeconds;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return;
      setState(() => _left--);
      if (_left <= 0) {
        t.cancel();
        popSelf(context, false);
      }
    });
  }

  void _close(bool result) {
    _t?.cancel();
    popSelf(context, result);
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.prompt;
    final destructive = p.action == PromptAction.delete;
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) popSelf(context, false);
      },
      child: Scaffold(
        body: RequestView(
          prompt: p,
          countdown: (_left, widget.timeout.inSeconds),
          footer: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('deny'),
                    onPressed: () => _close(false),
                    child: const Text('Deny'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 3,
                  child: FilledButton.icon(
                    key: const Key('approve'),
                    style: destructive
                        ? FilledButton.styleFrom(
                            backgroundColor: cs.error,
                            foregroundColor: cs.onError,
                          )
                        : null,
                    onPressed: () => _close(true),
                    icon: Icon(
                      destructive
                          ? Icons.delete_forever_rounded
                          : Icons.fingerprint_rounded,
                    ),
                    label: Text(destructive ? 'Delete' : 'Approve'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
