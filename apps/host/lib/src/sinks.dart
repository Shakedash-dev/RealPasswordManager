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
    return Process.runSync(Platform.isWindows ? 'where' : 'which', [
          tool,
        ]).exitCode ==
        0;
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

/// Windows PowerShell with a script that reads the secret from stdin as
/// UTF-8. The script text is fixed; only stdin carries the secret.
List<String> _ps(String script) => [
  '-NoProfile',
  '-NonInteractive',
  '-Command',
  '[Console]::InputEncoding=[Text.Encoding]::UTF8;'
      '[Console]::OutputEncoding=[Text.Encoding]::UTF8;'
      'Add-Type -AssemblyName System.Windows.Forms;$script',
];

/// Text from stdin onto the clipboard, kept out of Windows clipboard history
/// and cloud sync (ExcludeClipboardContentFromMonitorProcessing); empty
/// input clears it.
const _psCopy =
    r'$v=[Console]::In.ReadToEnd();'
    r'if($v.Length -eq 0){[Windows.Forms.Clipboard]::Clear()}else{'
    r'$d=New-Object Windows.Forms.DataObject;$d.SetText($v);'
    r"$d.SetData('ExcludeClipboardContentFromMonitorProcessing',"
    r'(New-Object IO.MemoryStream(,[byte[]](0,0,0,0))));'
    r'[Windows.Forms.Clipboard]::SetDataObject($d,$true)}';
const _psPaste =
    r'$t=[Windows.Forms.Clipboard]::GetText();[Console]::Out.Write($t)';

class _Clip {
  final String copy;
  final List<String> copyArgs;
  final String paste;
  final List<String> pasteArgs;
  const _Clip(this.copy, this.copyArgs, this.paste, this.pasteArgs);
}

_Clip? _findClipboard() {
  if (Platform.isWindows) {
    return _Clip(
      'powershell.exe',
      _ps(_psCopy),
      'powershell.exe',
      _ps(_psPaste),
    );
  }
  if (Platform.isMacOS) return const _Clip('pbcopy', [], 'pbpaste', []);
  final wayland = Platform.environment['WAYLAND_DISPLAY'] != null;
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

/// Puts [data] on the clipboard (tests and [copyToClipboard]).
Future<void> setClipboard(Uint8List data) async {
  final c = _findClipboard();
  if (c == null) {
    throw SinkException(
      'no clipboard tool found (install wl-clipboard, xclip or xsel)',
    );
  }
  await _pipeTo(c.copy, c.copyArgs, data);
}

/// What the clipboard holds now, or null if it cannot be read.
Future<Uint8List?> readClipboard() async {
  final c = _findClipboard();
  return c == null ? null : _readFrom(c.paste, c.pasteArgs);
}

/// Copies, waits [clearAfter], then clears the clipboard if it still holds
/// our value. Ctrl-C also clears.
Future<void> copyToClipboard(
  Uint8List data, {
  Duration clearAfter = const Duration(seconds: 15),
}) async {
  await setClipboard(data);
  stderr.writeln(
    'Copied. Clearing in ${clearAfter.inSeconds}s (Ctrl-C clears now).',
  );
  final done = Completer<void>();
  StreamSubscription<ProcessSignal>? sig;
  try {
    sig = ProcessSignal.sigint.watch().listen((_) {
      if (!done.isCompleted) done.complete();
    });
  } catch (_) {}
  await Future.any([Future<void>.delayed(clearAfter), done.future]);
  await sig?.cancel();
  await clearClipboardIf(data);
}

/// Clears the clipboard if it still holds [data].
Future<void> clearClipboardIf(Uint8List data) async {
  final cur = await readClipboard();
  if (cur != null && _eq(cur, data)) await setClipboard(Uint8List(0));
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
  if (Platform.isWindows) {
    // SendKeys treats + ^ % ~ ( ) { } [ ] as commands: brace each one.
    return _pipeTo(
      'powershell.exe',
      _ps(
        r'$v=[Console]::In.ReadToEnd();'
        r"$e=[regex]::Replace($v,'[+^%~(){}\[\]]','{$0}');"
        r'[Windows.Forms.SendKeys]::SendWait($e)',
      ),
      data,
    );
  }
  if (Platform.isMacOS) {
    // The script (with the secret in it) goes to osascript on stdin, never
    // on argv. Needs Accessibility permission for the terminal.
    return _pipeTo('osascript', ['-'], macTypeScript(utf8.decode(data)));
  }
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

/// AppleScript that types [text] (quotes and backslashes escaped).
Uint8List macTypeScript(String text) {
  final esc = text.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
  return utf8.encode('tell application "System Events" to keystroke "$esc"\n');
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
