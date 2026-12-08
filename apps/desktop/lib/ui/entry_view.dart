import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_host/rpm_host.dart';
import 'package:rpm_ui/rpm_ui.dart';

import '../controller.dart';
import '../secret_clipboard.dart';
import 'widgets.dart';

/// How long a revealed secret stays on screen.
const revealFor = Duration(seconds: 30);

bool isText(SecretType t) => t != SecretType.file && t != SecretType.bytes;

class EntryView extends StatefulWidget {
  final DesktopController controller;
  final SecretClipboard clipboard;
  final IndexEntry entry;
  const EntryView({
    super.key,
    required this.controller,
    required this.clipboard,
    required this.entry,
  });

  @override
  State<EntryView> createState() => _EntryViewState();
}

class _EntryViewState extends State<EntryView> {
  String? _shown; // revealed plaintext (text types)
  TotpResult? _code;
  DateTime? _until; // when _shown / _code goes away
  Timer? _tick;

  DesktopController get c => widget.controller;
  IndexEntry get e => widget.entry;

  @override
  void didUpdateWidget(EntryView old) {
    super.didUpdateWidget(old);
    if (old.entry.id != e.id) _hide();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  void _hide() {
    _tick?.cancel();
    _tick = null;
    _shown = null;
    _code = null;
    _until = null;
  }

  void _startTimer(Duration d) {
    _until = DateTime.now().add(d);
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!mounted) return;
      if (DateTime.now().isAfter(_until!)) {
        setState(_hide);
      } else {
        setState(() {});
      }
    });
  }

  int get _left => _until == null
      ? 0
      : (_until!.difference(DateTime.now()).inMilliseconds / 1000).ceil();

  void _fail() {
    if (c.error != null) {
      toast(context, c.error!, error: true);
      c.clearError();
    }
  }

  /// Decrypt here; hand the text to [use]. Wipes the bytes.
  Future<void> _withPlaintext(Future<void> Function(Uint8List pt) use) async {
    final r = await c.reveal(e);
    if (!mounted) return;
    if (r == null) return _fail();
    final pt = r.plaintext;
    if (pt == null) {
      toast(context, 'Shown on ${r.phoneName}.');
      return;
    }
    try {
      await use(pt);
    } finally {
      pt.fillRange(0, pt.length, 0);
    }
  }

  Future<void> _copy() async {
    // Already on screen: the phone approved it once, no second prompt.
    final shown = _shown;
    if (shown != null) return _copyText(shown);
    await _withPlaintext(
      (pt) => _copyText(utf8.decode(pt, allowMalformed: true)),
    );
  }

  Future<void> _copyText(String text) async {
    await widget.clipboard.copy(text);
    if (mounted) {
      toast(
        context,
        'Copied. Clears from the clipboard in '
        '${widget.clipboard.clearAfter.inSeconds} s.',
      );
    }
  }

  Future<void> _reveal() => _withPlaintext((pt) async {
    setState(() => _shown = utf8.decode(pt, allowMalformed: true));
    _startTimer(revealFor);
  });

  Future<void> _onPhone() async {
    final r = await c.reveal(e, onPhone: true);
    if (!mounted) return;
    if (r == null) return _fail();
    toast(context, 'Shown on ${r.phoneName}.');
  }

  Future<void> _save() async {
    final loc = await getSaveLocation(suggestedName: e.label);
    if (loc == null) return;
    await _withPlaintext((pt) async {
      // The save dialog already asked before replacing a file. Mode 0600
      // is set before any byte is written.
      try {
        writeSecretFile(loc.path, pt, force: true);
      } on Exception catch (err) {
        final msg = err is FileSystemException
            ? '${err.message}: ${err.path}'
            : '$err';
        if (mounted) toast(context, 'Could not save: $msg', error: true);
        return;
      }
      if (mounted) {
        toast(context, 'Saved to ${loc.path} (readable only by you).');
      }
    });
  }

  Future<void> _totp() async {
    final r = await c.totp(e);
    if (!mounted) return;
    if (r == null) return _fail();
    setState(() => _code = r);
    _startTimer(Duration(seconds: r.validFor));
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text('Delete "${e.label}"?'),
        content: const Text(
          'The phone destroys this secret\'s key after you confirm there. '
          'Older backups still contain it and can bring it back together '
          'with your recovery phrase.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('confirm-delete'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
              minimumSize: const Size(64, 44),
            ),
            onPressed: () => Navigator.pop(d, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (await c.delete(e)) {
      if (mounted) toast(context, 'Deleted "${e.label}".');
    } else if (mounted) {
      _fail();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final phoneOnly = e.release == Release.phoneOnly;
    final phone = c.phone?.name ?? 'the phone';
    return ListView(
      padding: const EdgeInsets.fromLTRB(40, 36, 40, 40),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TypeBadge(e.type, selected: true),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    e.label,
                    key: const Key('entry-title'),
                    style: t.headlineMedium,
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      Pill(typeName(e.type), icon: typeIcon(e.type)),
                      if (phoneOnly)
                        const Pill(
                          'Phone only',
                          icon: Icons.phone_android_rounded,
                          color: Rpm.cobalt,
                        ),
                      if (c.covered(e))
                        const Pill(
                          'In recovery phrase',
                          icon: Icons.verified_user_outlined,
                          color: Rpm.green,
                        )
                      else
                        Pill(
                          'Not in recovery phrase',
                          icon: Icons.warning_amber_rounded,
                          color: Theme.of(context).colorScheme.error,
                        ),
                      for (final tag in e.tags) Pill('#$tag'),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 28),
        Panel(
          padding: const EdgeInsets.all(24),
          child: e.type == SecretType.totp
              ? _totpPanel(t, cs, phone)
              : phoneOnly
              ? _phoneOnlyPanel(t, phone)
              : isText(e.type)
              ? _textPanel(t, cs)
              : _filePanel(t),
        ),
        const SizedBox(height: 24),
        if (e.url != null) _row(t, 'Website', e.url!, copy: true),
        _row(t, 'Added', _date(e.created)),
        _row(t, 'Id', e.id.substring(0, 16)),
        const SizedBox(height: 28),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('delete'),
            style: TextButton.styleFrom(foregroundColor: cs.error),
            onPressed: _delete,
            icon: const Icon(Icons.delete_outline_rounded),
            label: const Text('Delete'),
          ),
        ),
      ],
    );
  }

  Widget _textPanel(TextTheme t, ColorScheme cs) {
    final shown = _shown;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (shown == null)
          Text(
            '•' * 14,
            style: Rpm.w(Rpm.mono, 26, 600, spacing: 2, color: cs.outline),
          )
        else ...[
          SelectableText(
            shown,
            key: const Key('revealed'),
            style: Rpm.w(
              Rpm.mono,
              e.type == SecretType.password ? 24 : 17,
              600,
            ),
          ),
          const SizedBox(height: 10),
          Text('Hides in $_left s', style: t.bodySmall),
        ],
        const SizedBox(height: 20),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              key: const Key('copy'),
              onPressed: _copy,
              icon: const Icon(Icons.copy_rounded, size: 20),
              label: const Text('Copy'),
            ),
            if (shown == null)
              OutlinedButton.icon(
                key: const Key('reveal'),
                onPressed: _reveal,
                icon: const Icon(Icons.visibility_outlined, size: 20),
                label: const Text('Reveal'),
              )
            else
              OutlinedButton.icon(
                key: const Key('hide'),
                onPressed: () => setState(_hide),
                icon: const Icon(Icons.visibility_off_outlined, size: 20),
                label: const Text('Hide'),
              ),
            TextButton.icon(
              key: const Key('show-on-phone'),
              onPressed: _onPhone,
              icon: const Icon(Icons.phone_android_rounded, size: 20),
              label: const Text('Show on phone instead'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _phoneOnlyPanel(TextTheme t, String phone) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('Shown on $phone only', style: t.titleMedium),
      const SizedBox(height: 6),
      Text(
        'This secret never comes to this computer, so malware here cannot '
        'catch it.',
        style: t.bodyMedium,
      ),
      const SizedBox(height: 18),
      FilledButton.icon(
        key: const Key('show-on-phone'),
        onPressed: _onPhone,
        icon: const Icon(Icons.phone_android_rounded, size: 20),
        label: const Text('Show on phone'),
      ),
    ],
  );

  Widget _totpPanel(TextTheme t, ColorScheme cs, String phone) {
    final code = _code;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (code == null)
          Text('--- ---', style: Rpm.code(40, color: cs.outline))
        else
          Row(
            children: [
              Text(
                '${code.code.substring(0, code.code.length ~/ 2)} ${code.code.substring(code.code.length ~/ 2)}',
                key: const Key('totp-code'),
                style: Rpm.code(40),
              ),
              const SizedBox(width: 18),
              SizedBox.square(
                dimension: 28,
                child: CircularProgressIndicator(
                  value: _left / code.validFor,
                  strokeWidth: 3.5,
                  backgroundColor: cs.outlineVariant,
                ),
              ),
              const SizedBox(width: 8),
              Text('$_left s', style: t.bodySmall),
            ],
          ),
        const SizedBox(height: 8),
        Text(
          'The seed stays on $phone; only the code comes here.',
          style: t.bodySmall,
        ),
        const SizedBox(height: 18),
        Wrap(
          spacing: 10,
          children: [
            FilledButton.icon(
              key: const Key('get-code'),
              onPressed: _totp,
              icon: const Icon(Icons.timer_outlined, size: 20),
              label: Text(code == null ? 'Get code' : 'New code'),
            ),
            if (code != null)
              OutlinedButton.icon(
                key: const Key('copy-code'),
                onPressed: () async {
                  await widget.clipboard.copy(
                    code.code,
                    clearAfter: Duration(seconds: _left),
                  );
                  if (mounted) toast(context, 'Copied.');
                },
                icon: const Icon(Icons.copy_rounded, size: 20),
                label: const Text('Copy'),
              ),
          ],
        ),
      ],
    );
  }

  Widget _filePanel(TextTheme t) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('Encrypted ${typeName(e.type).toLowerCase()}', style: t.titleMedium),
      const SizedBox(height: 6),
      Text(
        'Decrypted on this computer and saved where you choose, readable only '
        'by you.',
        style: t.bodyMedium,
      ),
      const SizedBox(height: 18),
      FilledButton.icon(
        key: const Key('save-file'),
        onPressed: _save,
        icon: const Icon(Icons.download_rounded, size: 20),
        label: const Text('Save to file...'),
      ),
    ],
  );

  Widget _row(TextTheme t, String k, String v, {bool copy = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Row(
      children: [
        SizedBox(width: 110, child: Text(k, style: t.bodySmall)),
        Expanded(child: SelectableText(v, style: t.bodyMedium)),
        if (copy)
          IconButton(
            tooltip: 'Copy',
            iconSize: 18,
            onPressed: () => Clipboard.setData(ClipboardData(text: v)),
            icon: const Icon(Icons.copy_rounded),
          ),
      ],
    ),
  );
}

String _date(DateTime d) {
  final l = d.toLocal();
  const m = [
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
  return '${l.day} ${m[l.month - 1]} ${l.year}';
}
