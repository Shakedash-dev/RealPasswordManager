import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Where host-released plaintext goes. Secrets are passed to helper tools on
/// stdin, never on argv (argv is visible to every local process).

class SinkException implements Exception {
  final String message;
  SinkException(this.message);
  @override
  String toString() => message;
}

bool _has(String tool) {
  try {
    return Process.runSync('which', [tool]).exitCode == 0;
  } catch (_) {
    return false;
  }
}

Future<void> _pipeTo(String exe, List<String> args, Uint8List data) async {
  final p = await Process.start(exe, args);
  unawaited(p.stdout.drain<void>());
  unawaited(p.stderr.drain<void>());
  p.stdin.add(data);
  await p.stdin.close();
  final code = await p.exitCode;
  if (code != 0) throw SinkException('$exe exited with $code');
}

Future<Uint8List?> _readFrom(String exe, List<String> args) async {
  try {
    final r = await Process.run(exe, args, stdoutEncoding: null);
    if (r.exitCode != 0) return null;
    return Uint8List.fromList(r.stdout as List<int>);
  } catch (_) {
    return null;
  }
}

class _Clip {
  final String copy;
  final List<String> copyArgs;
  final String paste;
  final List<String> pasteArgs;
  const _Clip(this.copy, this.copyArgs, this.paste, this.pasteArgs);
}

_Clip? _findClipboard() {
  final wayland = Platform.environment['WAYLAND_DISPLAY'] != null;
  if (Platform.isMacOS) return const _Clip('pbcopy', [], 'pbpaste', []);
  if (wayland && _has('wl-copy')) {
    return const _Clip('wl-copy', [], 'wl-paste', ['--no-newline']);
  }
  if (_has('xclip')) {
    return const _Clip(
      'xclip',
      ['-selection', 'clipboard'],
      'xclip',
      ['-selection', 'clipboard', '-o'],
    );
  }
  if (_has('xsel')) {
    return const _Clip(
      'xsel',
      ['--clipboard', '--input'],
      'xsel',
      ['--clipboard', '--output'],
    );
  }
  return null;
}

bool clipboardAvailable() => _findClipboard() != null;

/// Copies, waits [clearAfter], then clears the clipboard if it still holds
/// our value. Ctrl-C also clears.
Future<void> copyToClipboard(
  Uint8List data, {
  Duration clearAfter = const Duration(seconds: 15),
}) async {
  final c = _findClipboard();
  if (c == null) {
    throw SinkException(
      'no clipboard tool found (install wl-clipboard, xclip or xsel)',
    );
  }
  await _pipeTo(c.copy, c.copyArgs, data);
  stderr.writeln(
    'Copied. Clearing in ${clearAfter.inSeconds}s (Ctrl-C clears now).',
  );
  Future<void> clear() async {
    final cur = await _readFrom(c.paste, c.pasteArgs);
    if (cur != null && _eq(cur, data)) {
      await _pipeTo(c.copy, c.copyArgs, Uint8List(0));
    }
  }

  final done = Completer<void>();
  StreamSubscription<ProcessSignal>? sig;
  try {
    sig = ProcessSignal.sigint.watch().listen((_) {
      if (!done.isCompleted) done.complete();
    });
  } catch (_) {}
  await Future.any([Future<void>.delayed(clearAfter), done.future]);
  await sig?.cancel();
  await clear();
}

bool _eq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// Types the secret into the focused window.
Future<void> typeKeys(Uint8List data) async {
  final wayland = Platform.environment['WAYLAND_DISPLAY'] != null;
  if (wayland && _has('wtype')) return _pipeTo('wtype', ['-'], data);
  if (wayland && _has('ydotool')) {
    return _pipeTo('ydotool', ['type', '--file', '-'], data);
  }
  if (_has('xdotool')) {
    return _pipeTo('xdotool', [
      'type',
      '--clearmodifiers',
      '--file',
      '-',
    ], data);
  }
  throw SinkException(
    'no typing tool found (install wtype, ydotool or xdotool)',
  );
}

/// Writes to [path] with mode 0600 set before any content is written.
void writeSecretFile(String path, Uint8List data, {bool force = false}) {
  final f = File(path);
  if (f.existsSync() && !force) {
    throw SinkException('$path exists (use --force to overwrite)');
  }
  final raf = f.openSync(mode: FileMode.write);
  try {
    if (!Platform.isWindows) {
      final r = Process.runSync('chmod', ['600', path]);
      if (r.exitCode != 0) throw SinkException('chmod 600 $path failed');
    }
    raf.writeFromSync(data);
    raf.flushSync();
  } finally {
    raf.closeSync();
  }
}

/// Reads a secret from the terminal with echo off.
String readHidden(String prompt) {
  stderr.write(prompt);
  final prev = stdin.echoMode;
  stdin.echoMode = false;
  try {
    return stdin.readLineSync(encoding: utf8) ?? '';
  } finally {
    stdin.echoMode = prev;
    stderr.writeln();
  }
}

const _scanFallback =
    'Instead: take a photo of the QR (phone screen, any camera) and run\n'
    '  rps pair --image photo.jpg\n'
    'or copy the text under "No camera? Paste the code instead" and run\n'
    '  rps pair -';

/// Reads one QR code from the webcam with zbarcam (zbar-tools).
Future<String> scanQr({Duration timeout = const Duration(minutes: 2)}) async {
  if (!_has('zbarcam')) {
    throw SinkException(
      'zbarcam not found (install zbar-tools).\n$_scanFallback',
    );
  }
  stderr.writeln('Hold the phone\'s QR code up to the camera...');
  final p = await Process.start('zbarcam', [
    '--raw',
    '--oneshot',
    '--nodisplay',
  ]);
  final err = p.stderr.transform(utf8.decoder).join();
  final out = p.stdout.transform(utf8.decoder).join();
  final code = await p.exitCode.timeout(
    timeout,
    onTimeout: () {
      p.kill();
      throw SinkException(
        'no QR code seen within ${timeout.inSeconds}s.\n$_scanFallback',
      );
    },
  );
  if (code != 0) {
    final detail = (await err).trim().split('\n').where((l) => l.isNotEmpty);
    final why = code < 0
        ? 'zbarcam crashed (signal ${-code}). This is a zbarcam/webcam driver problem, not RPS.'
        : 'zbarcam failed (exit $code).';
    throw SinkException(
      [
        why,
        if (detail.isNotEmpty) '  zbarcam: ${detail.last}',
        _scanFallback,
      ].join('\n'),
    );
  }
  return (await out).trim();
}

/// Reads a QR code from an image file with zbarimg (zbar-tools).
Future<String> scanQrImage(String path) async {
  if (!File(path).existsSync()) throw SinkException('no such file: $path');
  if (!_has('zbarimg')) {
    throw SinkException(
      'zbarimg not found (install zbar-tools), or paste the code: rps pair -',
    );
  }
  final r = await Process.run('zbarimg', ['--raw', '-q', path]);
  final text = '${r.stdout}'.trim();
  if (r.exitCode != 0 || text.isEmpty) {
    throw SinkException(
      'no QR code found in $path. Retake the photo closer and in focus, or use: rps pair -',
    );
  }
  return text.split('\n').first.trim();
}
