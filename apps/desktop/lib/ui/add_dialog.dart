import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_host/rps_host.dart';
import 'package:rps_ui/rps_ui.dart';

import '../controller.dart';
import '../generator.dart';
import 'widgets.dart';

/// Types offered when adding, in order.
const addTypes = [
  SecretType.password,
  SecretType.totp,
  SecretType.note,
  SecretType.seedPhrase,
  SecretType.file,
];

/// New secret. Typed here, encrypted here; the phone wraps its key.
/// Returns the new entry, or null.
Future<IndexEntry?> showAddDialog(BuildContext context, DesktopController c) =>
    showDialog<IndexEntry>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AddDialog(controller: c),
    );

class AddDialog extends StatefulWidget {
  final DesktopController controller;
  const AddDialog({super.key, required this.controller});

  @override
  State<AddDialog> createState() => _AddDialogState();
}

class _AddDialogState extends State<AddDialog> {
  var _type = SecretType.password;
  final _label = TextEditingController();
  final _url = TextEditingController();
  final _tags = TextEditingController();
  final _secret = TextEditingController();
  var _obscure = true;
  var _phoneOnly = false;
  XFile? _file;
  int? _fileSize;
  String? _error;

  // Generator.
  var _genOpen = false;
  var _len = 20.0;
  var _upper = true, _digits = true, _symbols = true;

  DesktopController get c => widget.controller;

  @override
  void dispose() {
    for (final x in [_label, _url, _tags, _secret]) {
      x.clear();
      x.dispose();
    }
    super.dispose();
  }

  void _generate() {
    _secret.text = generatePassword(
      length: _len.round(),
      upper: _upper,
      digits: _digits,
      symbols: _symbols,
    );
    setState(() => _obscure = false);
  }

  Future<void> _pick() async {
    final f = await openFile();
    if (f == null) return;
    final size = await f.length();
    setState(() {
      _file = f;
      _fileSize = size;
      if (_label.text.trim().isEmpty) _label.text = f.name;
    });
  }

  String? _validate() {
    final label = _label.text.trim();
    if (label.isEmpty) return 'Give it a name.';
    if (c.entries.any((e) => e.label.toLowerCase() == label.toLowerCase())) {
      return 'You already have a secret named "$label".';
    }
    if (_type == SecretType.file) {
      return _file == null ? 'Choose a file.' : null;
    }
    if (_secret.text.isEmpty) return 'The secret is empty.';
    if (_type == SecretType.totp) {
      try {
        TotpParams.parse(_secret.text.trim());
      } on FormatException {
        return 'Not a valid TOTP secret. Paste the otpauth:// link or the '
            'base32 key the site shows.';
      }
    }
    return null;
  }

  Future<void> _save() async {
    final err = _validate();
    if (err != null) return setState(() => _error = err);
    setState(() => _error = null);
    final Uint8List secret;
    if (_type == SecretType.file) {
      secret = File(_file!.path).readAsBytesSync();
    } else {
      final s = _type == SecretType.totp ? _secret.text.trim() : _secret.text;
      secret = Uint8List.fromList(utf8.encode(s));
    }
    final e = await c.add(
      label: _label.text.trim(),
      type: _type,
      secret: secret,
      url: _type == SecretType.password && _url.text.trim().isNotEmpty
          ? _url.text.trim()
          : null,
      tags: [
        for (final t in _tags.text.split(RegExp(r'[,\s]+')))
          if (t.trim().isNotEmpty) t.trim().replaceFirst('#', ''),
      ],
      phoneOnly: _phoneOnly,
    );
    if (!mounted) return;
    if (e == null) {
      setState(() => _error = c.error);
      c.clearError();
      return;
    }
    Navigator.of(context).pop(e);
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.all(32),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(32, 28, 32, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('New secret', style: t.headlineSmall),
                    const SizedBox(height: 6),
                    Text(
                      'Encrypted on this computer. Its key is locked on '
                      '${c.phone?.name ?? 'your phone'}, which asks you to approve.',
                      style: t.bodySmall,
                    ),
                    const SizedBox(height: 22),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<SecretType>(
                        key: const Key('type'),
                        showSelectedIcon: false,
                        segments: [
                          for (final ty in addTypes)
                            ButtonSegment(
                              value: ty,
                              label: Text(
                                ty == SecretType.totp
                                    ? '2FA code'
                                    : typeName(ty),
                              ),
                            ),
                        ],
                        selected: {_type},
                        onSelectionChanged: (s) => setState(() {
                          _type = s.single;
                          _phoneOnly = _type == SecretType.seedPhrase;
                          _error = null;
                        }),
                      ),
                    ),
                    const SizedBox(height: 20),
                    TextField(
                      key: const Key('add-label'),
                      controller: _label,
                      autofocus: true,
                      decoration: const InputDecoration(
                        labelText: 'Name',
                        hintText: 'GitHub',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 14),
                    ..._secretField(t, cs),
                    if (_type == SecretType.password) ...[
                      const SizedBox(height: 14),
                      TextField(
                        key: const Key('add-url'),
                        controller: _url,
                        decoration: const InputDecoration(
                          labelText: 'Website (optional)',
                          hintText: 'github.com',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    TextField(
                      key: const Key('add-tags'),
                      controller: _tags,
                      decoration: const InputDecoration(
                        labelText: 'Tags (optional)',
                        hintText: 'work, banking',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (_type != SecretType.totp &&
                        _type != SecretType.file) ...[
                      const SizedBox(height: 8),
                      SwitchListTile(
                        key: const Key('add-phone-only'),
                        contentPadding: EdgeInsets.zero,
                        value: _phoneOnly,
                        onChanged: (v) => setState(() => _phoneOnly = v),
                        title: const Text('Phone only'),
                        subtitle: const Text(
                          'Never shown on a computer, only on the phone. For the '
                          'most valuable secrets.',
                        ),
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        _error!,
                        key: const Key('add-error'),
                        style: t.bodyMedium?.copyWith(color: cs.error),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            // Always visible, however tall the form gets.
            Padding(
              padding: const EdgeInsets.fromLTRB(32, 14, 32, 24),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    key: const Key('add-save'),
                    onPressed: c.busy ? null : _save,
                    child: const Text('Save with phone'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _secretField(TextTheme t, ColorScheme cs) {
    switch (_type) {
      case SecretType.file:
        return [
          Panel(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Icon(Icons.insert_drive_file_outlined, color: cs.secondary),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _file == null
                        ? 'No file chosen'
                        : '${_file!.name}  (${_fmtSize(_fileSize!)})',
                    style: t.bodyMedium,
                  ),
                ),
                OutlinedButton(
                  key: const Key('add-pick'),
                  onPressed: _pick,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(64, 42),
                  ),
                  child: const Text('Choose...'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Small files work best over the free relay (keys, certificates, '
            'documents up to a few MB).',
            style: t.bodySmall,
          ),
        ];
      case SecretType.note:
      case SecretType.seedPhrase:
        return [
          TextField(
            key: const Key('add-secret'),
            controller: _secret,
            minLines: 4,
            maxLines: 10,
            autocorrect: false,
            enableSuggestions: false,
            style: _type == SecretType.seedPhrase
                ? Rps.w(Rps.mono, 15, 500)
                : null,
            decoration: InputDecoration(
              labelText: _type == SecretType.note
                  ? 'Note'
                  : 'Seed phrase words',
              alignLabelWithHint: true,
              border: const OutlineInputBorder(),
            ),
          ),
        ];
      case SecretType.totp:
        return [
          TextField(
            key: const Key('add-secret'),
            controller: _secret,
            autocorrect: false,
            enableSuggestions: false,
            obscureText: _obscure,
            decoration: InputDecoration(
              labelText: '2FA secret',
              hintText: 'otpauth://totp/... or JBSWY3DPEHPK3PXP',
              helperText:
                  'From the site\'s "can\'t scan the QR?" option. The phone '
                  'will make the codes; the secret never comes back here.',
              helperMaxLines: 2,
              border: const OutlineInputBorder(),
              suffixIcon: _eye(),
            ),
          ),
        ];
      default:
        final bits = passwordBits(
          length: _len.round(),
          upper: _upper,
          digits: _digits,
          symbols: _symbols,
        );
        return [
          TextField(
            key: const Key('add-secret'),
            controller: _secret,
            obscureText: _obscure,
            autocorrect: false,
            enableSuggestions: false,
            style: Rps.w(Rps.mono, 16, 500),
            decoration: InputDecoration(
              labelText: 'Password',
              border: const OutlineInputBorder(),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _eye(),
                  IconButton(
                    key: const Key('add-generate'),
                    tooltip: 'Generate',
                    icon: const Icon(Icons.casino_outlined),
                    onPressed: () {
                      setState(() => _genOpen = true);
                      _generate();
                    },
                  ),
                ],
              ),
            ),
          ),
          if (_genOpen) ...[
            const SizedBox(height: 10),
            Panel(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Column(
                children: [
                  Row(
                    children: [
                      Text('Length ${_len.round()}', style: t.labelMedium),
                      Expanded(
                        child: Slider(
                          key: const Key('gen-length'),
                          value: _len,
                          min: 8,
                          max: 64,
                          divisions: 56,
                          onChanged: (v) {
                            setState(() => _len = v);
                            _generate();
                          },
                        ),
                      ),
                      Text('${bits.round()} bits', style: t.bodySmall),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final (label, value, set) in [
                        ('A-Z', _upper, (bool v) => _upper = v),
                        ('0-9', _digits, (bool v) => _digits = v),
                        ('!@#', _symbols, (bool v) => _symbols = v),
                      ])
                        FilterChip(
                          label: Text(label),
                          selected: value,
                          onSelected: (v) {
                            setState(() => set(v));
                            _generate();
                          },
                        ),
                      TextButton.icon(
                        onPressed: _generate,
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        label: const Text('Another'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ];
    }
  }

  Widget _eye() => IconButton(
    tooltip: _obscure ? 'Show' : 'Hide',
    icon: Icon(
      _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
    ),
    onPressed: () => setState(() => _obscure = !_obscure),
  );
}

String _fmtSize(int b) => b < 1024
    ? '$b B'
    : b < 1024 * 1024
    ? '${(b / 1024).toStringAsFixed(1)} KB'
    : '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
