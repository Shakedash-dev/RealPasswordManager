import 'package:material_ui/material_ui.dart';

import 'keeper_controller.dart';
import 'platform/android.dart';
import 'ui/home_screen.dart';
import 'ui/ui_bridge.dart';

final navigatorKey = GlobalKey<NavigatorState>();

/// Runs in an engine owned by the Application (see RpsApplication.kt), so the
/// listener keeps running while the activity is gone; the foreground service
/// keeps the process alive.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final platform = AndroidKeeperPlatform();
  final vault = AndroidKeystoreVault(platform);
  final controller = KeeperController(
    platform: platform,
    vault: vault,
    ui: AppKeeperUi(navigatorKey, platform),
  );
  runApp(KeeperApp(controller: controller, vault: vault));
  await platform.requestNotificationPermission().catchError((_) => false);
  await controller.init().catchError((_) {});
}

class KeeperApp extends StatelessWidget {
  final KeeperController controller;
  final AndroidKeystoreVault vault;
  const KeeperApp({super.key, required this.controller, required this.vault});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'RPS Keeper',
      navigatorKey: navigatorKey,
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: HomeScreen(
        controller: controller,
        activePrompt: vault.activePrompt,
      ),
    );
  }
}
