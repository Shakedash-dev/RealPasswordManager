import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:rpm_ui/rpm_ui.dart';

import 'keeper_controller.dart';
import 'platform/android.dart';
import 'ui/home_screen.dart';
import 'ui/ui_bridge.dart';

final navigatorKey = GlobalKey<NavigatorState>();

/// Android: runs in an engine owned by the Application (see
/// RpmApplication.kt), so the listener keeps running while the activity is
/// gone; the foreground service keeps the process alive.
/// iPhone: the same channels are served by AppDelegate.swift (Secure
/// Enclave keys, Face ID / Touch ID); the app listens only while open.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final platform = AndroidKeeperPlatform();
  final vault = AndroidKeystoreVault(platform);
  final controller = KeeperController(
    platform: platform,
    vault: vault,
    ui: AppKeeperUi(navigatorKey, platform),
    wakesOnOpen: Platform.isIOS,
  );
  runApp(KeeperApp(controller: controller, vault: vault));
  await platform.requestNotificationPermission().catchError((_) => false);
  controller.watchLifecycle();
  await controller.init().catchError((_) {});
}

class KeeperApp extends StatelessWidget {
  final KeeperController controller;
  final AndroidKeystoreVault vault;
  const KeeperApp({super.key, required this.controller, required this.vault});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'RPM Keeper',
      navigatorKey: navigatorKey,
      theme: Rpm.theme(Brightness.light),
      darkTheme: Rpm.theme(Brightness.dark),
      home: HomeScreen(
        controller: controller,
        activePrompt: vault.activePrompt,
      ),
    );
  }
}
