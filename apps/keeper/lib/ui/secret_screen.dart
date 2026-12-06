import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';

/// Displays a phone-only secret. Window is FLAG_SECURE while open (set by
/// the caller). Closes itself after [visibleFor].
class SecretScreen extends StatefulWidget {
  final Prompt prompt;
  final String secret;
  final Duration visibleFor;
  const SecretScreen({
    super.key,
    required this.prompt,
    required this.secret,
    this.visibleFor = const Duration(seconds: 60),
  });

  @override
  State<SecretScreen> createState() => _SecretScreenState();
}

class _SecretScreenState extends State<SecretScreen> {
  late final Timer _t;
  late int _left = widget.visibleFor.inSeconds;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return;
      setState(() => _left--);
      if (_left <= 0) {
        t.cancel();
        Navigator.of(context).pop();
      }
    });
  }

  @override
  void dispose() {
    _t.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.prompt;
    final words = widget.secret.trim().split(RegExp(r'\s+'));
    final isSeed = p.type == SecretType.seedPhrase && words.length >= 12;
    return Scaffold(
      appBar: AppBar(title: Text(p.label), automaticallyImplyLeading: false),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Expanded(
                child: isSeed
                    ? GridView.count(
                        key: const Key('seed-grid'),
                        crossAxisCount: 3,
                        childAspectRatio: 2.6,
                        children: [
                          for (var i = 0; i < words.length; i++)
                            Card(
                              child: Center(
                                child: Text(
                                  '${i + 1}. ${words[i]}',
                                  style: const TextStyle(
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              ),
                            ),
                        ],
                      )
                    : SingleChildScrollView(
                        // Plain Text: no selection, no copy, no PROCESS_TEXT.
                        child: Text(
                          widget.secret,
                          key: const Key('secret-text'),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 20,
                          ),
                        ),
                      ),
              ),
              Text(
                'Hides in ${_left}s. Screenshots are blocked.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const Key('done'),
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Done'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
