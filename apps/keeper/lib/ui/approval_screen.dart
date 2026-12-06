import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';

import 'common.dart';

/// Yes/no approval. Everything except the boxed note comes from the phone's
/// own registry / pairing records. Auto-denies after [timeout].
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

  @override
  void initState() {
    super.initState();
    _t = Timer(widget.timeout, () {
      if (mounted) Navigator.of(context).pop(false);
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.prompt;
    final text = Theme.of(context).textTheme;
    final destructive = p.action == PromptAction.delete;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.of(context).pop(false);
      },
      child: Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Spacer(),
                Icon(typeIcon(p.type), size: 48),
                const SizedBox(height: 16),
                Text(
                  p.title,
                  key: const Key('approval-title'),
                  style: text.headlineSmall,
                ),
                const SizedBox(height: 8),
                Text('Requested by ${p.hostName}', style: text.bodyLarge),
                if (p.hostNote != null && p.hostNote!.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  UntrustedNote(p.hostNote!),
                ],
                const Spacer(),
                Text(
                  'If you did not just ask for this on ${p.hostName}, deny it.',
                  style: text.bodySmall,
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        key: const Key('deny'),
                        onPressed: () => Navigator.of(context).pop(false),
                        child: const Text('Deny'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(
                        key: const Key('approve'),
                        style: destructive
                            ? FilledButton.styleFrom(
                                backgroundColor: Theme.of(context)
                                    .colorScheme
                                    .error,
                              )
                            : null,
                        onPressed: () => Navigator.of(context).pop(true),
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
    );
  }
}
