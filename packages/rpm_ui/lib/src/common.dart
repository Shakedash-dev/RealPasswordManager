import 'package:material_ui/material_ui.dart';
import 'package:rpm_core/rpm_core.dart';

import 'theme.dart';

IconData typeIcon(SecretType? t) => switch (t) {
  SecretType.password => Icons.key_rounded,
  SecretType.totp => Icons.timer_outlined,
  SecretType.note => Icons.sticky_note_2_outlined,
  SecretType.seedPhrase => Icons.grid_view_rounded,
  SecretType.file => Icons.insert_drive_file_outlined,
  SecretType.bytes => Icons.memory_rounded,
  null => Icons.laptop_rounded,
};

String typeName(SecretType t) => switch (t) {
  SecretType.password => 'Password',
  SecretType.totp => 'One-time code',
  SecretType.note => 'Note',
  SecretType.seedPhrase => 'Seed phrase',
  SecretType.file => 'File',
  SecretType.bytes => 'Raw bytes',
};

/// Host-supplied text. Dashed, neutral and labelled so it can never pass
/// for the phone's own wording.
class UntrustedNote extends StatelessWidget {
  final String note;
  const UntrustedNote(this.note, {super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return CustomPaint(
      key: const Key('untrusted-note'),
      painter: _Dashed(cs.outline),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Note from the computer, not verified', style: t.bodySmall),
            const SizedBox(height: 4),
            Text('"$note"', style: t.bodyMedium),
          ],
        ),
      ),
    );
  }
}

class _Dashed extends CustomPainter {
  final Color color;
  _Dashed(this.color);
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)),
      );
    for (final m in path.computeMetrics()) {
      for (var d = 0.0; d < m.length; d += 9) {
        canvas.drawPath(m.extractPath(d, d + 5), p);
      }
    }
  }

  @override
  bool shouldRepaint(_Dashed old) => old.color != color;
}

/// The entry as a key tag: the phone's own label, big, on a punched tag.
class KeyTag extends StatelessWidget {
  final String label;
  final SecretType? type;
  final Color? color;
  const KeyTag({super.key, required this.label, this.type, this.color});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final bg = color ?? cs.surface;
    return Container(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cs.outlineVariant, width: 1.5),
      ),
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  key: const Key('tag-label'),
                  style: t.displaySmall,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                if (type != null) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Icon(typeIcon(type), size: 18, color: cs.secondary),
                      const SizedBox(width: 6),
                      Text(typeName(type!), style: t.bodySmall),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Two-digit match code, read like a token display.
class CodeReadout extends StatelessWidget {
  final String code;
  final Color? color;
  const CodeReadout(this.code, {super.key, this.color});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = color ?? Theme.of(context).colorScheme.onSurface;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          code,
          key: const Key('match-code'),
          style: Rpm.code(56, color: c),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Text(
            'Your computer shows the same code. If not, deny.',
            style: t.bodyMedium?.copyWith(color: c),
          ),
        ),
      ],
    );
  }
}

/// Full-width cobalt band with a section's own words on it.
class Band extends StatelessWidget {
  final Widget child;
  final Color? color;
  const Band({super.key, required this.child, this.color});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color:
          color ??
          (cs.brightness == Brightness.dark ? Rpm.cobaltNight : Rpm.cobalt),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: child,
        ),
      ),
    );
  }
}
