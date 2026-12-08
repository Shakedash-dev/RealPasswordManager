import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:rps_ui/rps_ui.dart';
import 'package:rps_core/rps_core.dart';

import 'nav.dart';

/// Displays a phone-only secret on a night surface. FLAG_SECURE is set by
/// the caller. Plain Text (no selection/copy/PROCESS_TEXT). Hides itself.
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
        popSelf(context);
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
    const fg = Color(0xFFEEF1F6);
    const dim = Color(0xFF8C93A3);
    final frac = _left / widget.visibleFor.inSeconds;
    return Theme(
      data: Rps.theme(Brightness.dark),
      child: Scaffold(
        backgroundColor: Rps.night,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  p.label,
                  style: Rps.w(
                    Rps.display,
                    30,
                    800,
                    height: 1.08,
                    spacing: -0.6,
                    color: fg,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Only on this screen. Screenshots are blocked.',
                  style: Rps.w(Rps.text, 14, 400, color: dim),
                ),
                const SizedBox(height: 20),
                Expanded(
                  child: isSeed
                      ? GridView.count(
                          key: const Key('seed-grid'),
                          crossAxisCount: 2,
                          childAspectRatio: 3.6,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          children: [
                            for (var i = 0; i < words.length; i++)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                ),
                                decoration: BoxDecoration(
                                  color: Rps.nightSurface,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                alignment: Alignment.centerLeft,
                                child: Text.rich(
                                  TextSpan(
                                    children: [
                                      TextSpan(
                                        text: '${i + 1}'.padLeft(2),
                                        style: Rps.w(
                                          Rps.mono,
                                          14,
                                          500,
                                          color: dim,
                                        ),
                                      ),
                                      const TextSpan(text: '  '),
                                      TextSpan(
                                        text: words[i],
                                        style: Rps.w(
                                          Rps.mono,
                                          18,
                                          600,
                                          color: fg,
                                        ),
                                      ),
                                    ],
                                  ),
                                  semanticsLabel: '${i + 1}. ${words[i]}',
                                ),
                              ),
                          ],
                        )
                      : SingleChildScrollView(
                          child: Container(
                            padding: const EdgeInsets.all(18),
                            decoration: BoxDecoration(
                              color: Rps.nightSurface,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Text(
                              widget.secret,
                              key: const Key('secret-text'),
                              style: Rps.w(
                                Rps.mono,
                                22,
                                500,
                                height: 1.4,
                                color: fg,
                              ),
                            ),
                          ),
                        ),
                ),
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: frac.clamp(0, 1),
                    minHeight: 3,
                    backgroundColor: Rps.nightSurface,
                    color: const Color(0xFF7D90FF),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Hides in ${_left}s',
                  style: Rps.w(Rps.text, 13, 400, color: dim),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  key: const Key('done'),
                  onPressed: () => popSelf(context),
                  child: const Text('Hide now'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
