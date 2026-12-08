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
/// The user taps [code] among three numbers on the phone.
void waitingFor(String what, String code) {
  stderr.writeln('$what: tap ${bold(code)} on the phone');
  stderr.writeln(dim('  Did not start this? Cancel on the phone.'));
}
