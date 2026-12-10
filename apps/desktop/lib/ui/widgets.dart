import 'package:material_ui/material_ui.dart';
import 'package:qr/qr.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_ui/rpm_ui.dart';

import '../controller.dart';

/// A QR code drawn from the same `qr` package the CLI uses.
class QrView extends StatelessWidget {
  final String data;
  final double size;
  const QrView(this.data, {super.key, this.size = 240});

  @override
  Widget build(BuildContext context) {
    final img = QrImage(
      QrCode(
        payload: QrPayload.fromString(data),
        errorCorrectLevel: QrErrorCorrectLevel.medium,
      ),
    );
    return Container(
      key: const Key('pair-qr'),
      color: Colors.white,
      padding: const EdgeInsets.all(14),
      child: CustomPaint(size: Size.square(size), painter: _Qr(img)),
    );
  }
}

class _Qr extends CustomPainter {
  final QrImage img;
  _Qr(this.img);
  @override
  void paint(Canvas canvas, Size size) {
    final n = img.moduleCount;
    final m = size.width / n;
    final p = Paint()..color = Rpm.ink;
    for (var y = 0; y < n; y++) {
      for (var x = 0; x < n; x++) {
        if (img.isDark(y, x)) {
          canvas.drawRect(Rect.fromLTWH(x * m, y * m, m + 0.5, m + 0.5), p);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_Qr old) => old.img != img;
}

/// Covers the window while the phone is asked. Shows the same 2-digit code
/// the phone shows, so a request someone else slipped in stands out.
class WaitingForPhone extends StatelessWidget {
  final Pending pending;
  final String phoneName;
  const WaitingForPhone({
    super.key,
    required this.pending,
    required this.phoneName,
  });

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final code = pending.code;
    return Material(
      type: MaterialType.transparency,
      child: Container(
        key: const Key('waiting'),
        color: Rpm.ink.withValues(alpha: 0.55),
        alignment: Alignment.center,
        child: Container(
          width: 440,
          padding: const EdgeInsets.fromLTRB(32, 30, 32, 30),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.phone_android_rounded, color: cs.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Check $phoneName',
                      style: t.titleMedium?.copyWith(color: cs.primary),
                    ),
                  ),
                  if (pending.progress != null)
                    Text(pending.progress!, style: t.bodySmall),
                ],
              ),
              const SizedBox(height: 14),
              Text(pending.title, style: t.headlineSmall),
              const SizedBox(height: 24),
              if (code == null)
                Row(
                  children: [
                    const SizedBox.square(
                      dimension: 22,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                    const SizedBox(width: 14),
                    Flexible(
                      child: Text(
                        pending.openApp
                            ? 'Open RPM on $phoneName to answer.'
                            : 'Reaching the phone...',
                        style: t.bodyMedium,
                      ),
                    ),
                  ],
                )
              else
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text(
                        code,
                        key: const Key('waiting-code'),
                        style: Rpm.code(52, color: cs.onPrimaryContainer),
                      ),
                    ),
                    const SizedBox(width: 18),
                    Expanded(
                      child: Text(
                        'Tap this number on the phone, then approve with '
                        'your fingerprint. Only this screen shows which '
                        'one is right.',
                        style: t.bodyMedium,
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Rounded type badge, as on the phone.
class TypeBadge extends StatelessWidget {
  final SecretType type;
  final bool selected;
  const TypeBadge(this.type, {super.key, this.selected = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: selected ? cs.primary : cs.primaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Icon(
        typeIcon(type),
        size: 18,
        color: selected ? cs.onPrimary : cs.onPrimaryContainer,
      ),
    );
  }
}

/// Small pill label.
class Pill extends StatelessWidget {
  final String text;
  final IconData? icon;
  final Color? color;
  const Pill(this.text, {super.key, this.icon, this.color});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final c = color ?? cs.secondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 14, color: c),
            const SizedBox(width: 5),
          ],
          Text(text, style: Rpm.w(Rpm.text, 12.5, 600, color: c)),
        ],
      ),
    );
  }
}

/// A rounded panel on the mist surface.
class Panel extends StatelessWidget {
  final Widget child;
  final EdgeInsets padding;
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
  });

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: padding,
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(18),
    ),
    child: child,
  );
}

void toast(BuildContext context, String text, {bool error = false}) {
  final m = ScaffoldMessenger.maybeOf(context);
  m?.hideCurrentSnackBar();
  m?.showSnackBar(
    SnackBar(
      content: Text(text),
      behavior: SnackBarBehavior.floating,
      width: 520,
      backgroundColor: error ? Theme.of(context).colorScheme.error : null,
    ),
  );
}
