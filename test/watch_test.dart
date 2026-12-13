import 'package:test/test.dart';

import '../tool/watch.dart';

void main() {
  group('parseArgs', () {
    test('reads every flag', () {
      final o = parseArgs(['--who', 'a, b,', '--kind', 'op,msg', '--summary', '5', '--no-color', '--hub', 'ws://x/ws']);
      expect(o.who, {'a', 'b'});
      expect(o.kinds, {'op', 'msg'});
      expect(o.summary, const Duration(seconds: 5));
      expect(o.color, isFalse);
      expect(o.hub, 'ws://x/ws');
    });

    test('--summary defaults to 10 seconds when no number follows', () {
      expect(parseArgs(['--summary']).summary, const Duration(seconds: 10));
      final o = parseArgs(['--summary', '--who', 'a']);
      expect(o.summary, const Duration(seconds: 10));
      expect(o.who, {'a'});
    });

    test('rejects bad input with a reason', () {
      expect(() => parseArgs(['--who']), throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('--who'))));
      expect(() => parseArgs(['--hub', '--who', 'a']), throwsFormatException);
      expect(() => parseArgs(['--kind', 'nope']), throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('nope'))));
      expect(() => parseArgs(['--summary', '0']), throwsFormatException);
      expect(() => parseArgs(['--summary', 'x']), throwsFormatException);
      expect(() => parseArgs(['--bogus']), throwsFormatException);
    });
  });

  group('describe', () {
    test('known events', () {
      expect(describe({'ev': 'op', 'op': 'read', 'path': 'a.dart'}, color: false), 'read a.dart');
      expect(describe({'ev': 'stream', 'state': 'begin', 'path': 'a'}, color: false), 'typing into a');
      expect(describe({'ev': 'stream', 'state': 'end', 'path': 'a'}, color: false), 'done typing a');
      expect(describe({'ev': 'stream', 'state': 'abort', 'path': 'a', 'reason': 'stopped'}, color: false), 'stopped typing a (stopped)');
      expect(describe({'ev': 'msg', 'to': '*', 'text': 'hi\n there'}, color: false), 'says to everyone: hi there');
      expect(describe({'ev': 'gone', 'path': 'a'}, color: false), 'a deleted');
      expect(describe({'ev': 'gone', 'path': 'a', 'to': 'b'}, color: false), 'a moved to b');
      expect(describe({'ev': 'think', 'kind': 'tool', 'text': 'x'}, color: false), 'tool: x');
      expect(describe({'ev': 'fs', 'paths': ['a', 'b']}, color: false), 'files changed: a, b');
    });

    test('odd fields never throw', () {
      expect(describe({'ev': 'presence', 'clients': 'junk'}, color: false), 'online: nobody');
      expect(describe({'ev': 'presence', 'clients': [1, {'name': 'a'}, {}]}, color: false), 'online: a');
      expect(describe({'ev': 'msg'}, color: false), 'says to ?: ');
      expect(describe({'ev': 'stream', 'state': 7, 'path': 'a'}, color: false), 'stream 7 a');
      expect(describe({'ev': 'fs', 'paths': null}, color: false), isNull);
    });

    test('unknown events are shown by name; editor noise and non-strings are not', () {
      expect(describe({'ev': 'brand_new', 'path': 'p'}, color: false), 'brand_new p');
      expect(describe({'ev': 'brand_new'}, color: false), 'brand_new');
      expect(describe({'ev': 'edit', 'path': 'p'}, color: false), isNull);
      expect(describe({'ev': 3}, color: false), isNull);
    });
  });

  group('filters', () {
    test('--who matches actor, sender and recipient; presence always passes', () {
      const who = {'a'};
      expect(passes({'ev': 'op', 'by': 'a'}, who: who), isTrue);
      expect(passes({'ev': 'op', 'by': 'b'}, who: who), isFalse);
      expect(passes({'ev': 'msg', 'from': 'b', 'to': 'a'}, who: who), isTrue);
      expect(passes({'ev': 'presence'}, who: who), isTrue);
    });

    test('--kind keeps only those kinds, unknown events count as other', () {
      expect(passes({'ev': 'op'}, only: {'msg'}), isFalse);
      expect(passes({'ev': 'msg'}, only: {'msg'}), isTrue);
      expect(passes({'ev': 'presence'}, who: {'a'}, only: {'op'}), isFalse);
      expect(passes({'ev': 'whatever'}, only: {'other'}), isTrue);
      expect(kindOf('whatever'), 'other');
      expect(kindOf('other'), 'other');
    });
  });

  group('formatting', () {
    test('lines align whatever the name', () {
      final now = DateTime(2026, 1, 1, 9, 5, 7);
      final a = formatEvent({'ev': 'op', 'op': 'read', 'path': 'x', 'by': 'a'}, color: false, now: now)!;
      final b = formatEvent({'ev': 'op', 'op': 'read', 'path': 'x', 'by': 'a-very-long-agent-name'}, color: false, now: now)!;
      final c = formatEvent({'ev': 'fs', 'paths': ['x']}, color: false, now: now)!;
      expect(a, startsWith('09:05:07 a '));
      expect(a.indexOf('read'), b.indexOf('read'));
      expect(a.indexOf('read'), c.indexOf('files'));
      expect(b, contains('a-very-long-a…'));
      expect(formatEvent({'ev': 'op', 'by': 'b'}, who: {'a'}), isNull);
    });

    test('colors are stable and differ across names', () {
      expect(colorFor('c-core'), colorFor('c-core'));
      final seen = {for (final n in ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h']) colorFor(n)};
      expect(seen.length, greaterThan(2));
      final line = formatEvent({'ev': 'op', 'op': 'read', 'by': 'a'}, now: DateTime(2026))!;
      expect(line, contains('\x1B[${colorFor('a')}m'));
    });

    test('clip keeps one line, the limit and surrogate pairs', () {
      expect(clip('a\n\tb  c'), 'a b c');
      final s = clip('😀' * 200, 10);
      expect(s.runes.length, 10);
      expect(s, '${'😀' * 9}…');
      expect(nameCell('😀😀', 4), '😀😀  ');
    });

    test('backoff doubles to a cap', () {
      expect(backoff(1), const Duration(seconds: 1));
      expect(backoff(2), const Duration(seconds: 2));
      expect(backoff(4), const Duration(seconds: 8));
      expect(backoff(100), const Duration(seconds: 30));
      expect(backoff(0), const Duration(seconds: 1));
    });
  });

  group('Summary', () {
    test('counts per agent and kind, per period and in total', () {
      final s = Summary()
        ..add({'ev': 'op', 'by': 'b'})
        ..add({'ev': 'op', 'by': 'b'})
        ..add({'ev': 'msg', 'from': 'a'})
        ..add({'ev': 'presence'})
        ..add({'ev': 'edit', 'by': 'a'})
        ..add({'ev': 'op', 'by': 'c'}, who: {'a', 'b'});
      final t = s.take();
      expect(t, hasLength(3));
      expect(t[0].split(RegExp(r'\s+')), ['agent', 'op', 'msg', 'sum', 'total']);
      expect(t[1].split(RegExp(r'\s+')), ['a', '0', '1', '1', '1']);
      expect(t[2].split(RegExp(r'\s+')), ['b', '2', '0', '2', '2']);
      // Columns line up.
      expect(t[1].length, t[0].length);
      expect(t[2].length, t[0].length);
      expect(s.isQuiet, isTrue);
      s.add({'ev': 'op', 'by': 'b'});
      expect(s.take()[1].split(RegExp(r'\s+')), ['b', '1', '1', '3']);
    });
  });
}
