import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rpm_ui/rpm_ui.dart';
import 'package:rpm_core/rpm_core.dart';

import '../keeper_controller.dart';
import 'nav.dart';

/// First run: nothing else in the app is reachable until a recovery phrase
/// exists. The phrase is the phone's half of the 2-of-4 recovery posture:
/// (phone OR phrase) AND (computer OR computer backup).
class SetupScreen extends StatelessWidget {
  final KeeperController controller;
  const SetupScreen({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 40, 24, 24),
          children: [
            Text('Recovery phrase', style: t.displaySmall),
            const SizedBox(height: 16),
            const Text(
              'Before this phone can lock secrets it needs a 24-word recovery '
              'phrase. Write it on paper and keep it offline.',
            ),
            const SizedBox(height: 12),
            const Text(
              'If you lose this phone, the phrase replaces it. If you lose '
              'your computer, a backup of its RPM folder replaces it. A '
              'secret can be read only with one of each: the phone or the '
              'phrase, AND the computer or its backup.',
            ),
            const SizedBox(height: 12),
            const Text(
              'Anyone with the phrase AND your computer (or its backup) can '
              'read everything. RPM never asks for it on a computer.',
            ),
            const SizedBox(height: 32),
            FilledButton(
              key: const Key('setup-create'),
              onPressed: () => createPhraseFlow(context, controller),
              child: const Text('Create a recovery phrase'),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              key: const Key('setup-restore'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  fullscreenDialog: true,
                  builder: (_) => PhraseRestoreScreen(controller: controller),
                ),
              ),
              child: const Text('Replacing a lost phone? Restore'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Makes a phrase, shows it, checks 3 words, then keeps only its public key.
Future<void> createPhraseFlow(
  BuildContext context,
  KeeperController controller,
) async {
  final p = controller.newPhrase();
  final words = await p.words();
  // Screenshots and copying are allowed on purpose (owner's decision): the
  // user decides how to store the phrase.
  try {
    if (!context.mounted) return;
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => PhraseShowScreen(words: words),
      ),
    );
    if (ok == true) await controller.confirmPhrase(p);
  } finally {
    p.wipe();
    words.fillRange(0, words.length, '');
  }
}

/// Shows the 24 words, then asks for 3 of them back.
class PhraseShowScreen extends StatefulWidget {
  final List<String> words;

  /// Fixed positions for tests; random otherwise (1-based).
  final List<int>? checkPositions;
  const PhraseShowScreen({super.key, required this.words, this.checkPositions});

  @override
  State<PhraseShowScreen> createState() => _PhraseShowScreenState();
}

class _PhraseShowScreenState extends State<PhraseShowScreen> {
  var _checking = false;
  late final List<int> _pos;
  late final Map<int, TextEditingController> _c;

  @override
  void initState() {
    super.initState();
    final n = widget.words.length;
    _pos = [
      ...widget.checkPositions ??
          (List.generate(n, (i) => i + 1)..shuffle(Random.secure())).take(3),
    ]..sort();
    _c = {for (final i in _pos) i: TextEditingController()};
  }

  @override
  void dispose() {
    for (final c in _c.values) {
      c.dispose();
    }
    super.dispose();
  }

  bool _right(int i) => _c[i]!.text.trim().toLowerCase() == widget.words[i - 1];

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final allRight = _pos.every(_right);
    return Scaffold(
      appBar: AppBar(
        title: Text(_checking ? 'Check your copy' : 'Save these words'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: _checking
            ? [
                const Text(
                  'Type these words from your saved copy, not from memory.',
                ),
                const SizedBox(height: 16),
                for (final i in _pos)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: TextField(
                      key: Key('confirm-word-$i'),
                      controller: _c[i],
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        border: const OutlineInputBorder(),
                        labelText: 'Word $i',
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                const SizedBox(height: 8),
                FilledButton(
                  key: const Key('phrase-confirm'),
                  onPressed: allRight ? () => popSelf(context, true) : null,
                  child: const Text('Done - I keep this offline'),
                ),
                TextButton(
                  key: const Key('phrase-back'),
                  onPressed: () => setState(() => _checking = false),
                  child: const Text('Show the words again'),
                ),
              ]
            : [
                const Text(
                  'Shown once. Save all 24 words, in order. Paper kept offline '
                  'is safest: a screenshot or copy is readable by anything '
                  'that can see your photos or clipboard.',
                ),
                const SizedBox(height: 20),
                _WordGrid(words: widget.words),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    key: const Key('phrase-copy'),
                    icon: const Icon(Icons.copy_rounded),
                    label: const Text('Copy words'),
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: widget.words.join(' ')),
                      );
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Copied. It stays on the clipboard until you '
                            'copy something else.',
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  key: const Key('phrase-written'),
                  onPressed: () => setState(() => _checking = true),
                  child: const Text('I saved them'),
                ),
                const SizedBox(height: 8),
                Text(
                  'Without the phrase, losing this phone means losing every '
                  'secret.',
                  style: t.bodySmall,
                ),
              ],
      ),
    );
  }
}

class _WordGrid extends StatelessWidget {
  final List<String> words;
  const _WordGrid({required this.words});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final half = (words.length + 1) ~/ 2;
    Widget col(int from, int to) => Expanded(
      child: Column(
        children: [
          for (var i = from; i < to; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                children: [
                  SizedBox(
                    width: 28,
                    child: Text(
                      '${i + 1}',
                      textAlign: TextAlign.right,
                      style: Rpm.w(Rpm.mono, 13, 500, color: cs.outline),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(words[i], style: Rpm.w(Rpm.mono, 17, 600)),
                ],
              ),
            ),
        ],
      ),
    );
    return Container(
      key: const Key('phrase-words'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [col(0, half), col(half, words.length)],
      ),
    );
  }
}

/// New phone: type the phrase. Opens a 30-minute restore session for
/// `realpm restore` on a paired computer. The words never leave this phone.
class PhraseRestoreScreen extends StatefulWidget {
  final KeeperController controller;
  const PhraseRestoreScreen({super.key, required this.controller});

  @override
  State<PhraseRestoreScreen> createState() => _PhraseRestoreScreenState();
}

class _PhraseRestoreScreenState extends State<PhraseRestoreScreen> {
  final _c = TextEditingController();
  String? _error;
  var _busy = false;

  @override
  void dispose() {
    _c.clear();
    _c.dispose();
    super.dispose();
  }

  int get _count =>
      _c.text.trim().isEmpty ? 0 : _c.text.trim().split(RegExp(r'\s+')).length;

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.restoreFromPhrase(_c.text);
      _c.clear();
      if (mounted) popSelf(context);
    } on PhraseException catch (e) {
      setState(() => _error = e.message);
    } on StateError catch (e) {
      setState(
        () => _error =
            '${e.message}. This phone already has its own phrase; reset the '
            'app to restore a different one.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Restore')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            'Type your 24 words, separated by spaces. They stay on this phone.',
          ),
          const SizedBox(height: 16),
          TextField(
            key: const Key('restore-words'),
            controller: _c,
            minLines: 4,
            maxLines: 8,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.visiblePassword,
            style: Rpm.w(Rpm.mono, 16, 500),
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              helperText: '$_count / ${RecoveryPhrase.wordCount} words',
              errorText: _error,
              errorMaxLines: 3,
            ),
            onChanged: (_) => setState(() => _error = null),
          ),
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('restore-submit'),
            onPressed: _busy || _count != RecoveryPhrase.wordCount
                ? null
                : _submit,
            child: const Text('Restore'),
          ),
          const SizedBox(height: 16),
          Text(
            'Next, on a computer that has your RPM folder or a backup of it: '
            'realpm pair, then realpm restore. You approve each secret here.',
            style: t.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// Shown on the home screen while a restore session is open.
class RestoreBanner extends StatelessWidget {
  final KeeperController controller;
  const RestoreBanner({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Container(
      key: const Key('restore-banner'),
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Restoring. On your computer: realpm pair, then realpm restore. '
              'Tap Finish when done (closes by itself after 30 minutes).',
              style: t.bodyMedium?.copyWith(color: cs.onTertiaryContainer),
            ),
          ),
          TextButton(
            key: const Key('restore-finish'),
            onPressed: controller.finishRestore,
            child: const Text('Finish'),
          ),
        ],
      ),
    );
  }
}
