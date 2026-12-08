import 'dart:io';

import 'package:rpm_host/rpm_host.dart';

Future<void> main(List<String> args) async {
  final code = await runRpm(args);
  await stdout.flush();
  await stderr.flush();
  exit(code);
}
