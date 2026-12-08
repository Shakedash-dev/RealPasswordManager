import 'dart:io';

/// Minimal terminal styling. Off when stderr is not a terminal or NO_COLOR
/// is set (https://no-color.org).
final bool _color =
    stderr.hasTerminal &&
    stderr.supportsAnsiEscapes &&
    !Platform.environment.containsKey('NO_COLOR');

String bold(String s) => _color ? '\x1b[1m$s\x1b[22m' : s;
String dim(String s) => _color ? '\x1b[2m$s\x1b[22m' : s;
String red(String s) => _color ? '\x1b[31m$s\x1b[39m' : s;

/// One line while the phone waits on the user, with the match code the
/// phone must show. Goes to stderr so stdout stays clean for secrets.
/// The phone made [code] for this request; the user types it there.
/// [typed]: the user types the code on the phone (add, delete); otherwise
/// the phone shows it too and the user compares (viewing).
void waitingFor(String what, String code, {bool typed = false}) {
  stderr.writeln(
    typed
        ? '$what: type ${bold(code)} on the phone'
        : '$what: the phone shows ${bold(code)} - check it matches',
  );
  stderr.writeln(dim('  Did not start this? Cancel on the phone.'));
}
