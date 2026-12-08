import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';

import 'common.dart';
import 'nav.dart';
import 'theme.dart';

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

/// The request, laid out like a token's confirm display: what (the phone's
/// own label on a tag), where to (host from the pairing record), the match
/// code, and the host's unverified note last. Auto-denies after [timeout].
class RequestView extends StatelessWidget {
  final Prompt prompt;
  final Widget? footer;
  const RequestView({super.key, required this.prompt, this.footer});

  @override
  Widget build(BuildContext context) {
    final p = prompt;
    final t = Theme.of(context).textTheme;
    final destructive = p.action == PromptAction.delete;
    const onBand = Colors.white;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Band(
          color: destructive ? Rps.red : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                label: p.title,
                excludeSemantics: true,
                child: Text(
                  verbFor(p.action),
                  key: const Key('approval-verb'),
                  style: t.headlineSmall?.copyWith(color: onBand),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  const Icon(Icons.laptop_rounded, size: 18, color: onBand),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Requested by ${p.hostName}',
                      style: t.bodyLarge?.copyWith(
                        color: onBand.withValues(alpha: 0.9),
                      ),
                    ),
                  ),
                ],
              ),
              if (p.matchCode != null) ...[
                const SizedBox(height: 22),
                CodeReadout(p.matchCode!, color: onBand),
              ],
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
            children: [
              KeyTag(
                label: p.action == PromptAction.pair ? p.hostName : p.label,
                type: p.type,
              ),
              if (p.hostNote != null && p.hostNote!.isNotEmpty) ...[
                const SizedBox(height: 16),
                UntrustedNote(p.hostNote!),
              ],
              const SizedBox(height: 20),
              Text(
                _consequence(p),
                key: const Key('consequence'),
                style: t.bodyMedium,
              ),
            ],
          ),
        ),
        ?footer,
      ],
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
  PromptAction.delete => 'The key is destroyed. The copy on the computer becomes unreadable for good.',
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
    final t = Theme.of(context).textTheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) popSelf(context, false);
      },
      child: Scaffold(
        body: RequestView(
          prompt: p,
          footer: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              child: Column(
                children: [
                  Text('Denies itself in ${_left}s', style: t.bodySmall),
                  const SizedBox(height: 10),
                  Row(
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
                        child: FilledButton(
                          key: const Key('approve'),
                          style: destructive
                              ? FilledButton.styleFrom(backgroundColor: Rps.red)
                              : null,
                          onPressed: () => _close(true),
                          child: Text(destructive ? 'Delete' : 'Approve'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
