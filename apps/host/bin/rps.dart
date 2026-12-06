import 'dart:io';

import 'package:rps_host/rps_host.dart';

Future<void> main(List<String> args) async {
  final code = await runRps(args);
  await stdout.flush();
  await stderr.flush();
  exit(code);
}
