/// Loads the real fonts for golden renders (tests do not load them).
library;

import 'dart:io';

import 'package:flutter/services.dart';

import 'src/theme.dart';

Future<void> _font(String family, String path) async {
  final l = FontLoader(family)
    ..addFont(Future.value(ByteData.sublistView(File(path).readAsBytesSync())));
  await l.load();
}

/// [fontsDir]: this package's fonts folder, relative to the test's package.
Future<void> loadRpsFonts({
  String fontsDir = '../../packages/rps_ui/fonts',
}) async {
  await _font(Rps.display, '$fontsDir/RedHatDisplay.ttf');
  await _font(Rps.text, '$fontsDir/RedHatText.ttf');
  await _font(Rps.mono, '$fontsDir/RedHatMono.ttf');
  // flutter_tester lives in <flutter>/bin/cache/artifacts/engine/<os>/.
  var d = File(Platform.resolvedExecutable).parent;
  while (d.path != d.parent.path &&
      !File('${d.path}/artifacts/material_fonts/MaterialIcons-Regular.otf')
          .existsSync()) {
    d = d.parent;
  }
  await _font(
    'MaterialIcons',
    '${d.path}/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
}
