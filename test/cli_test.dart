import 'dart:io';

import 'package:test/test.dart';

import '../bin/continues.dart' as continues_cli;
import '../bin/parallel.dart' as parallel_cli;
import '../bin/src/cli.dart';
import '../bin/super.dart' as super_cli;

/// Runs one of the CLIs under the Dart VM, as `dart bin/<program>.dart`.
Future<ProcessResult> _run(String program, List<String> args, {Map<String, String>? environment}) =>
    Process.run(Platform.resolvedExecutable, ['bin/$program.dart', ...args], environment: environment)
        .timeout(const Duration(minutes: 2));

Parsed _super(List<String> args) {
  final parsed = parseArgs(args, super_cli.superOptions, flags: super_cli.superFlags);
  super_cli.validateSuper(parsed);
  return parsed;
}

Matcher _usage(String message) => throwsA(isA<UsageError>().having((e) => e.message, 'message', message));

void main() {
  group('parseArgs', () {
    test('reads values given after a space or after =', () {
      final p = parseArgs(['--name', 'ui', '--cps=0'], continues_cli.continuesOptions);
      expect(p.get<String>('--name'), 'ui');
      expect(p.get<int>('--cps'), 0);
      expect(p.help, isFalse);
    });

    test('leaves out what was not given, and keeps the later of two', () {
      final p = parseArgs(['--jobs', '2', '--jobs', '5'], parallel_cli.parallelOptions);
      expect(p.get<int>('--jobs'), 5);
      expect(p.get<String>('--name'), isNull);
      expect(parseArgs([], parallel_cli.parallelOptions).values, isEmpty);
    });

    test('a value may hold = and start with a single dash', () {
      expect(parseArgs(['--name=a=b'], continues_cli.continuesOptions).get<String>('--name'), 'a=b');
      expect(parseArgs(['--name', '-x'], continues_cli.continuesOptions).get<String>('--name'), '-x');
    });

    test('help wins over anything after it', () {
      expect(parseArgs(['--help', '--bogus'], continues_cli.continuesOptions).help, isTrue);
      expect(parseArgs(['--cps', '1', '-h'], continues_cli.continuesOptions).help, isTrue);
    });

    test('says what is wrong', () {
      final o = continues_cli.continuesOptions;
      expect(() => parseArgs(['--bogus'], o), _usage('unknown option --bogus'));
      expect(() => parseArgs(['--bogus=1'], o), _usage('unknown option --bogus'));
      expect(() => parseArgs(['stray'], o), _usage('unexpected argument "stray"'));
      expect(() => parseArgs(['--name'], o), _usage('--name needs a value'));
      expect(() => parseArgs(['--name', '--cps', '1'], o), _usage('--name needs a value'));
      expect(() => parseArgs(['--name='], o), _usage('--name needs a non-empty value'));
      expect(() => parseArgs(['--name', '  '], o), _usage('--name needs a non-empty value'));
      expect(() => parseArgs(['--cps', 'fast'], o), _usage('--cps takes a whole number, not "fast"'));
      expect(() => parseArgs(['--cps', '-1'], o), _usage('--cps must be at least 0, not -1'));
      expect(() => parseArgs(['--jobs', '0'], parallel_cli.parallelOptions), _usage('--jobs must be at least 1, not 0'));
    });
  });

  group('super', () {
    test('the lead takes every limit', () {
      final p = _super(['--jobs', '4', '--depth', '3', '--sub-jobs', '1']);
      expect([p.get<int>('--jobs'), p.get<int>('--depth'), p.get<int>('--sub-jobs')], [4, 3, 1]);
      expect(p.flags, isEmpty);
    });

    test('--depth runs from 0 to 3', () {
      expect(_super(['--depth', '0']).get<int>('--depth'), 0);
      expect(() => _super(['--depth', '4']), _usage('--depth must be from 0 to 3, not 4'));
    });

    test('takes the command line the lead starts an agent server with', () {
      final p = _super(['--agent', '--name', 'ui-nav', '--depth', '0', '--jobs', '2']);
      expect(p.flags, {'--agent'});
      expect(p.get<String>('--name'), 'ui-nav');
    });

    test('--agent needs --name and takes no --sub-jobs', () {
      expect(() => _super(['--agent']), _usage('--agent needs --name, the agent\'s name on the hub'));
      expect(
        () => _super(['--agent', '--name', 'a', '--sub-jobs', '2']),
        _usage('--sub-jobs is for the lead; with --agent, --jobs is how many sub-agents run at once'),
      );
      expect(() => _super(['--agent=1']), _usage('--agent takes no value'));
    });
  });

  test('isScript tells a script or snapshot from a compiled executable', () {
    expect(isScript('/p/bin/super.dart', '/sdk/dart'), isTrue);
    expect(isScript('/p/.dart_tool/pub/bin/continues/super.dart-3.9.0.snapshot', '/sdk/dart'), isTrue);
    expect(isScript('/p/build/super.dill', '/sdk/dart'), isTrue);
    expect(isScript('/p/build/super.exe', '/p/build/super.exe'), isFalse);
    expect(isScript('/p/build/super', '/p/build/super'), isFalse);
    expect(isScript('', '/sdk/dart'), isFalse);
  });

  group('the programs', () {
    test('print their usage for --help and exit 0', () async {
      final results = await Future.wait([
        for (final p in ['continues', 'parallel', 'super']) _run(p, ['--help']),
      ]);
      for (final (i, p) in ['continues', 'parallel', 'super'].indexed) {
        expect(results[i].exitCode, 0, reason: '${results[i].stderr}');
        expect(results[i].stdout, startsWith('usage: $p '));
        expect(results[i].stderr, isEmpty);
      }
    });

    test('name what is wrong, then the usage, and exit 64', () async {
      final results = await Future.wait([
        _run('continues', ['--cps', 'x']),
        _run('parallel', ['--jobs']),
        _run('super', ['--agent']),
        _run('super', ['--agent', '--name', 'a'], environment: {'CONTINUES_AGENT': 'not json'}),
      ]);
      expect(results.map((r) => r.exitCode), everyElement(64));
      expect(results[0].stderr, startsWith('continues: --cps takes a whole number, not "x"'));
      expect(results[0].stderr, contains('usage: continues '));
      expect(results[1].stderr, startsWith('parallel: --jobs needs a value'));
      expect(results[2].stderr, startsWith('super: --agent needs --name'));
      // A bad config is no usage mistake: it names the variable, without the usage.
      expect(results[3].stderr, startsWith('super: CONTINUES_AGENT'));
      expect(results[3].stderr, isNot(contains('usage:')));
      for (final r in results) {
        expect(r.stdout, isEmpty, reason: 'stdout is the MCP channel');
      }
    });
  }, timeout: const Timeout(Duration(minutes: 3)));
}
