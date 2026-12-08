import 'package:material_ui/material_ui.dart';
import 'package:rpm_ui/rpm_ui.dart';

import 'controller.dart';
import 'secret_clipboard.dart';
import 'ui/shell.dart';
import 'ui/widgets.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(RpmDesktopApp(controller: DesktopController.fromEnvironment()));
}

class RpmDesktopApp extends StatefulWidget {
  final DesktopController controller;
  final ThemeMode themeMode;
  const RpmDesktopApp({
    super.key,
    required this.controller,
    this.themeMode = ThemeMode.system,
  });

  @override
  State<RpmDesktopApp> createState() => _RpmDesktopAppState();
}

class _RpmDesktopAppState extends State<RpmDesktopApp> {
  final _clipboard = SecretClipboard();

  @override
  void dispose() {
    // Do not leave a copied secret behind when the window closes.
    _clipboard.clear();
    _clipboard.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return MaterialApp(
      title: 'RPM',
      debugShowCheckedModeBanner: false,
      theme: Rpm.theme(Brightness.light),
      darkTheme: Rpm.theme(Brightness.dark),
      themeMode: widget.themeMode,
      // The phone overlay sits above every route, dialogs included.
      builder: (context, child) => ListenableBuilder(
        listenable: c,
        builder: (context, _) => Stack(
          children: [
            child!,
            if (c.pending != null)
              Positioned.fill(
                child: WaitingForPhone(
                  pending: c.pending!,
                  phoneName: c.phone?.name ?? 'your phone',
                ),
              ),
          ],
        ),
      ),
      home: Shell(controller: c, clipboard: _clipboard),
    );
  }
}
