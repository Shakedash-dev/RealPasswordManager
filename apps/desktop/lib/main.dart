import 'package:material_ui/material_ui.dart';
import 'package:rps_ui/rps_ui.dart';

import 'controller.dart';
import 'secret_clipboard.dart';
import 'ui/shell.dart';
import 'ui/widgets.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(RpsDesktopApp(controller: DesktopController.fromEnvironment()));
}

class RpsDesktopApp extends StatefulWidget {
  final DesktopController controller;
  final ThemeMode themeMode;
  const RpsDesktopApp({
    super.key,
    required this.controller,
    this.themeMode = ThemeMode.system,
  });

  @override
  State<RpsDesktopApp> createState() => _RpsDesktopAppState();
}

class _RpsDesktopAppState extends State<RpsDesktopApp> {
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
      title: 'RPS',
      debugShowCheckedModeBanner: false,
      theme: Rps.theme(Brightness.light),
      darkTheme: Rps.theme(Brightness.dark),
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
