import 'package:test/test.dart';

import '../tool/bench.dart';

void main() {
  Duration ms(num n) => Duration(microseconds: (n * 1000).round());

  test('stats take nearest-rank percentiles', () {
    final s = Stats([for (var i = 10; i >= 1; i--) ms(i)]);
    expect([s.n, s.min, s.max, s.mean], [10, ms(1), ms(10), ms(5.5)]);
    expect([s.percentile(0.5), s.percentile(0.95), s.percentile(0.01), s.percentile(1)], [ms(5), ms(10), ms(1), ms(10)]);
    expect(Stats([ms(3)]).percentile(0.5), ms(3));
  });

  test('durations and rates read at a glance', () {
    expect([for (final n in [0.004, 1.234, 12.34, 123.4, 1234, 12345]) formatDuration(ms(n))],
        ['0.00ms', '1.23ms', '12.3ms', '123ms', '1.23s', '12.3s']);
    expect(formatRate(2000000, ms(1000)), '2.0M chars/s');
    expect(formatRate(5000, ms(1000)), '5.0k chars/s');
    expect(formatRate(5, ms(1000)), '5 chars/s');
    expect(formatRate(5, Duration.zero), 'instant');
  });

  test('the table lines up its columns', () {
    final table = formatTable([
      Row('edit, 200 lines', [ms(1), ms(2)], 'call to done'),
      Row('x', [ms(1234)]),
      Row('none yet', []),
    ]);
    final lines = table.split('\n');
    expect(lines, hasLength(5));
    expect(lines[0], startsWith('bench            n    mean     p50'));
    expect(lines[1], matches(RegExp(r'^-+  -+  -+')));
    // Every number column ends at the same place.
    final p50 = lines[0].indexOf('p50') + 3;
    for (final line in lines.skip(2)) {
      expect(line.substring(0, p50), matches(RegExp(r'\S$')), reason: line);
    }
    expect(lines[3], contains('1.23s'));
    expect(lines[4], matches(RegExp(r'^none yet\s+0\s+-\s+-\s+-\s+-$')));
  });

  test('flags parse, and bad ones say what is wrong', () {
    final d = BenchOptions.parse([]);
    expect([d.n, d.jobs, d.snapshot, d.only.length], [50, 4, true, BenchOptions.benches.length]);
    final o = BenchOptions.parse(['--n', '3', '--size=10', '--only', 'edit, read', '--no-snapshot']);
    expect([o.n, o.size, o.only, o.snapshot], [3, 10, {'edit', 'read'}, false]);
    expect(BenchOptions.parse(['-h']).help, isTrue);
    for (final (args, error) in [
      (['--n', '0'], '--n must be a whole number >= 1'),
      (['--jobs', 'many'], '--jobs must be a whole number >= 1, not "many"'),
      (['--n'], '--n needs a value'),
      (['--only', 'nope'], 'unknown bench: nope'),
      (['--only', ','], '--only needs at least one bench'),
      (['--fast'], 'unknown flag: --fast'),
    ]) {
      expect(() => BenchOptions.parse(args), throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(error))),
          reason: '$args');
    }
  });

  test('the bench text has one mark, in the middle', () {
    final lines = benchText(5).split('\n');
    expect(lines[2], 'mark 0');
    expect(benchText(200).split('mark ').length, 2);
    expect(benchText(100).length, greaterThan(100 * 40));
  });

  test('the in-process benches run against a real hub', () async {
    final rows = await runBenches(
      const BenchOptions(n: 3, size: 5000, streams: 2, writers: 3, jobs: 2, only: {'call', 'read', 'edit', 'stream', 'writers'}),
    );
    expect([for (final r in rows) r.name], [
      'call (wait 0)',
      'read, 200 lines',
      'read, 20000 lines',
      '  hub read, 20000 lines',
      '  numbered(), 20000 lines',
      'edit, 200 lines',
      '  hub edit, 200 lines',
      '  exactEdits(), 200 lines',
      'edit, 20000 lines',
      '  hub edit, 20000 lines',
      '  exactEdits(), 20000 lines',
      'rewrite at cps 0',
      'type into a new file',
      'writers in-process (3 files, 2 jobs)',
    ]);
    expect([for (final r in rows) r.samples.length], [...List.filled(11, 3), 2, 2, 9]);
    expect(formatTable(rows), contains('5000 chars, '));
  });

  test('the process benches run the fake', () async {
    final rows = await runBenches(
      const BenchOptions(writers: 2, jobs: 2, agents: 2, runs: 1, only: {'spawn', 'writers-process', 'agents'}),
    );
    expect([for (final r in rows) r.name], [
      'fake writer, bare',
      'fake agent, bare',
      'writers, fake processes (2 files, 2 jobs)',
      'agent start-up, one at a time',
      'agents, 2 at once (2 jobs)',
    ]);
    expect(rows[2].note, contains('rounds of a bare writer'));
    expect(rows[3].note, contains('over a bare agent'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
