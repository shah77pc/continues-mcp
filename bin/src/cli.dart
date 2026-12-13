/// What the CLIs share: their option parsing, its errors, and how they run a
/// server on stdin and stdout and exit.
library;

import 'dart:convert';
import 'dart:io';

import 'package:continues/continues.dart';

/// A command line that does not fit the usage; [message] says what is wrong.
final class UsageError implements Exception {
  UsageError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One option that takes a value: [read] turns the text given for [name]
/// (such as `--cps`) into the value, or throws [UsageError].
final class Option {
  const Option(this.name, this.read);

  final String name;
  final Object Function(String name, String value) read;
}

/// A non-blank name, such as the agent's name on the hub.
Object readName(String name, String value) {
  if (value.trim().isEmpty) throw UsageError('$name needs a non-empty value');
  return value;
}

/// Reads a whole number from [min] up, and up to [max] when given.
Object Function(String, String) readCount(int min, [int? max]) => (name, value) {
  final n = int.tryParse(value.trim());
  if (n == null) throw UsageError('$name takes a whole number, not "$value"');
  if (n < min || (max != null && n > max)) {
    throw UsageError(max == null ? '$name must be at least $min, not $n' : '$name must be from $min to $max, not $n');
  }
  return n;
};

/// What [parseArgs] found: the value of each option given, by name, and the
/// flags given. [help] is set when `--help` or `-h` was given; the rest is
/// then left unread.
final class Parsed {
  Parsed(this.values, this.flags, {this.help = false});

  final Map<String, Object> values;
  final Set<String> flags;
  final bool help;

  /// The value given for [name], or null when it was not given.
  T? get<T extends Object>(String name) => values[name] as T?;
}

/// Parses [args] against [options] and [flags] (such as `--agent`). An
/// option takes its value as the next argument or after `=`; one given twice
/// keeps the later value. Throws [UsageError] for an unknown option, a
/// missing or bad value, a flag given a value, or a stray argument.
Parsed parseArgs(List<String> args, List<Option> options, {Set<String> flags = const {}}) {
  final byName = {for (final o in options) o.name: o};
  final values = <String, Object>{};
  final given = <String>{};
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--help' || arg == '-h') return Parsed(values, given, help: true);
    if (!arg.startsWith('-') || arg == '-' || arg == '--') throw UsageError('unexpected argument "$arg"');
    final eq = arg.indexOf('=');
    final key = eq < 0 ? arg : arg.substring(0, eq);
    if (flags.contains(key)) {
      if (eq >= 0) throw UsageError('$key takes no value');
      given.add(key);
      continue;
    }
    final option = byName[key];
    if (option == null) throw UsageError('unknown option $key');
    final String value;
    if (eq >= 0) {
      value = arg.substring(eq + 1);
    } else {
      // A next argument that is itself an option means the value was left out: `--name --cps 0`.
      if (i + 1 >= args.length || args[i + 1].startsWith('--')) throw UsageError('$key needs a value');
      value = args[++i];
    }
    values[key] = option.read(key, value);
  }
  return Parsed(values, given);
}

/// Parses [args] for the CLI [program], or ends it: `--help` prints [usage]
/// and exits 0, a bad command line prints what is wrong and [usage] to
/// stderr and exits 64.
Future<Parsed> parseOrExit(
  String program,
  String usage,
  List<String> args,
  List<Option> options, {
  Set<String> flags = const {},
  void Function(Parsed parsed)? validate,
}) async {
  try {
    final parsed = parseArgs(args, options, flags: flags);
    if (parsed.help) {
      stdout.writeln(usage);
      await exitFlushed(0);
    }
    validate?.call(parsed);
    return parsed;
  } on UsageError catch (e) {
    await fail(program, e.message, usage: usage);
  }
}

/// Prints `<program>: <message>`, then [usage] when given, to stderr and
/// exits with [code].
Future<Never> fail(String program, String message, {String? usage, int code = 64}) async {
  stderr.writeln('$program: $message');
  if (usage != null) stderr.writeln('\n$usage');
  return exitFlushed(code);
}

/// Exits with [code] once stdout and stderr have been written out: [exit]
/// alone may drop what is still buffered.
Future<Never> exitFlushed(int code) async {
  for (final sink in [stdout, stderr]) {
    try {
      await sink.flush();
    } catch (_) {
      // The other end is gone; there is nobody left to tell.
    }
  }
  exit(code);
}

/// Serves MCP on stdin and stdout until stdin closes, then exits.
Future<Never> serveStdio(ContinuesServer server) async {
  await server.serve(stdin.transform(utf8.decoder).transform(const LineSplitter()), stdout.writeln);
  return exitFlushed(0);
}

/// The command that runs this same program again: the executable, then the
/// script when the program runs as a script or snapshot under the Dart VM
/// rather than compiled to an executable of its own.
List<String> selfCommand() {
  final executable = Platform.resolvedExecutable;
  final script = Platform.script.isScheme('file') ? Platform.script.toFilePath() : '';
  return [executable, if (isScript(script, executable)) script];
}

/// Whether [script] must follow [executable] to run this program again:
/// a Dart source, kernel or snapshot file that is not the executable itself.
bool isScript(String script, String executable) {
  if (script.isEmpty) return false;
  final lower = script.toLowerCase();
  final same = Platform.isWindows ? lower == executable.toLowerCase() : script == executable;
  return !same && const ['.dart', '.dill', '.snapshot', '.jit', '.aot'].any(lower.endsWith);
}
