import 'package:continues/src/docs.dart';
import 'package:test/test.dart';

void main() {
  List<Map<String, Object?>> exact(String text, List<Map<String, Object?>> edits) => exactEdits(Doc('a.txt', text, 1), edits);

  String mismatch(String text, List<Map<String, Object?>> edits) {
    try {
      exact(text, edits);
    } on EditMismatch catch (e) {
      return e.message;
    }
    fail('edits matched');
  }

  test('numbered drops the \\r of CRLF line breaks', () {
    expect(numbered('a\r\nb\r\n'), '1\ta\n2\tb');
    expect(Doc('a.txt', 'a\r\nb\r\n', 1).text, contains('\r'));
  });

  test('usesCrlf goes by most line breaks', () {
    expect(usesCrlf('a\r\nb\r\nc\n'), isTrue);
    expect(usesCrlf('a\r\nb\nc\n'), isFalse);
    expect(usesCrlf('no breaks'), isFalse);
  });

  test('in a CRLF file \\n in old and new becomes \\r\\n, and \\r\\n is not doubled', () {
    expect(exact('one\r\ntwo\r\nthree\r\n', [
      {'old': 'one\ntwo\n', 'new': 'ONE\nTWO\n'},
      {'old': 'three\r\n', 'new': 'x\r\ny\n'},
    ]), [
      {'old': 'one\r\ntwo\r\n', 'new': 'ONE\r\nTWO\r\n'},
      {'old': 'three\r\n', 'new': 'x\r\ny\r\n'},
    ]);
  });

  test('an LF file keeps old and new as they are', () {
    expect(exact('a\nb\n', [
      {'old': 'a\nb', 'new': 'c\nd', 'all': true},
    ]), [
      {'old': 'a\nb', 'new': 'c\nd', 'all': true},
    ]);
  });

  test('each edit matches the text the previous one left', () {
    expect(exact('a\nb\n', [
      {'old': 'a', 'new': 'b'},
      {'old': 'b\nb', 'new': 'c'},
    ]), [
      {'old': 'a', 'new': 'b'},
      {'old': 'b\nb', 'new': 'c'},
    ]);
  });

  test('an old off only in trailing whitespace matches the file text there', () {
    expect(exact('if (a) {   \r\n  go();\r\n}\r\n', [
      {'old': 'if (a) {\n  go(); \n}', 'new': 'if (b) {\n  stop();\n}'},
    ]), [
      {'old': 'if (a) {   \r\n  go();\r\n}', 'new': 'if (b) {\r\n  stop();\r\n}'},
    ]);
    expect(exact('x = 1\ny = 2\n', [
      {'old': 'y = 2  ', 'new': 'y = 3'},
    ]), [
      {'old': 'y = 2', 'new': 'y = 3'},
    ]);
  });

  test('a loose match whose text occurs elsewhere takes whole lines with it', () {
    // "foo  \nbar" also starts "foo  \nbarbaz", which old does not match.
    expect(exact('foo  \nbar\nfoo  \nbarbaz\n', [
      {'old': 'foo\nbar  ', 'new': 'X'},
    ]), [
      {'old': 'foo  \nbar\n', 'new': 'X\n'},
    ]);
  });

  test('indentation is never ignored', () {
    final m = mismatch('def f():\n    return 1\n', [
      {'old': 'def f():\n  return 1\n', 'new': 'x'},
    ]);
    expect(m, startsWith('no_match: edit 1 of 1: old is not in a.txt. Closest is lines 1-2; line 2 differs only in indentation:\n'));
    expect(m, endsWith('\n1\tdef f():\n2\t    return 1'));
  });

  test('no match shows the closest lines, numbered and clipped', () {
    final text = [for (var i = 1; i <= 30; i++) 'line $i;'].join('\n');
    final m = mismatch(text, [
      {'old': 'line 1;\n', 'new': 'line one;\n'},
      {'old': [for (var i = 10; i <= 20; i++) i == 15 ? 'line fifteen;' : 'line $i;'].join('\n'), 'new': 'x'},
    ]);
    // Eight of the eleven lines, from just before the one that differs.
    expect(m, startsWith('no_match: edit 2 of 2: old is not in a.txt. Closest is lines 10-20; line 15 differs:\n13\tline 13;\n'));
    expect(m, endsWith('\n20\tline 20;'));
    expect(m, isNot(contains('12\t')));
    expect(mismatch('a\n', [
      {'old': 'zzz', 'new': 'y'},
    ]), 'no_match: edit 1 of 1: old is not in a.txt, and no line there is like it; read the file');
  });

  test('ambiguous names the line of each occurrence', () {
    expect(mismatch('x = 1\ny = 2\nx = 1\n', [
      {'old': 'x = 1', 'new': 'x = 2'},
    ]), 'ambiguous: edit 1 of 1: old occurs 2 times in a.txt, at lines 1, 3; add lines around it to make it unique, or set all: true');
    expect(mismatch('a  \nb\na \nb\n', [
      {'old': 'a\nb', 'new': 'c'},
    ]), startsWith('ambiguous: edit 1 of 1: old is not in a.txt as given, and matches 2 places once trailing whitespace is ignored, at lines 1, 3'));
    expect(exact('x\nx\n', [
      {'old': 'x', 'new': 'y', 'all': true},
    ]), [
      {'old': 'x', 'new': 'y', 'all': true},
    ]);
  });

  test('numbered keeps its format for ranges, empty text and a missing final break', () {
    expect(numbered(''), '1\t');
    expect(numbered('\n'), '1\t');
    expect(numbered('a\nb'), '1\ta\n2\tb');
    expect(numbered('a\n\nb\n'), '1\ta\n2\t\n3\tb');
    expect(numbered('a\nb\nc\nd\n', 2, 3), '2\tb\n3\tc');
    expect(numbered('a\nb\n', 2, 9), '2\tb');
    expect(numbered('a\nb\n', 3), '');
    expect(numbered('\u{1F600}\r\né'), '1\t\u{1F600}\n2\té');
  });

  test('numbered is fast on a big file', () {
    final text = [for (var i = 0; i < 200000; i++) 'line $i'].join('\n');
    final clock = Stopwatch()..start();
    for (var i = 0; i < 20; i++) {
      numbered(text, 199990, 199995);
    }
    expect(numbered(text, 199999, 200000), '199999\tline 199998\n200000\tline 199999');
    expect(clock.elapsedMilliseconds, lessThan(5000));
  });

  group('Doc', () {
    test('reports the lines others changed, once', () {
      final doc = Doc('a.txt', 'a\nb\nc\n', 1);
      expect(doc.applyEdit(2, 3, 'B\nBB', pv: 1, v: 2, other: 'bob'), isTrue);
      expect(doc.takeReport(), 'a.txt v2: bob changed lines 2-3:\n2\tB\n3\tBB');
      expect(doc.takeReport(), isNull);
      expect(doc.applyEdit(0, 1, 'A', pv: 2, v: 3), isTrue);
      expect(doc.takeReport(), isNull);
    });

    test('an own edit before the change moves it', () {
      final doc = Doc('a.txt', 'a\nb\nc\n', 1);
      doc.applyEdit(4, 5, 'C', pv: 1, v: 2, other: 'bob');
      doc.applyEdit(0, 0, 'x\ny\n', pv: 2, v: 3);
      expect(doc.takeReport(), 'a.txt v3: bob changed line 5:\n5\tC');
    });

    test('a removal at the very end names the last line', () {
      final doc = Doc('a.txt', 'a\nb\n', 1);
      doc.applyEdit(2, 4, '', pv: 1, v: 2, other: 'bob');
      expect(doc.takeReport(), 'a.txt v2: bob removed text at line 1');
      final mid = Doc('a.txt', 'a\nb\nc\n', 1)..applyEdit(2, 4, '', pv: 1, v: 2, other: 'bob');
      expect(mid.takeReport(), 'a.txt v2: bob removed text at line 2');
    });

    test('long changes are clipped', () {
      final doc = Doc('a.txt', '', 1);
      doc.applyEdit(0, 0, [for (var i = 1; i <= 50; i++) 'l$i\n'].join(), pv: 1, v: 2, other: 'bob');
      final r = doc.takeReport(maxLines: 3)!;
      expect(r, 'a.txt v2: bob changed lines 1-50:\n1\tl1\n2\tl2\n3\tl3\n[47 more lines; read the file for all of them]');
    });

    test('falling behind asks for one read, and events already held are skipped', () {
      final doc = Doc('a.txt', 'abc', 3);
      expect(doc.applyEdit(0, 1, 'x', pv: 2, v: 3, other: 'bob'), isTrue);
      expect(doc.text, 'abc');
      expect(doc.stale, isFalse);
      expect(doc.applyEdit(0, 1, 'x', pv: 5, v: 6, other: 'bob'), isFalse);
      expect(doc.stale, isTrue);
      expect(doc.applyEdit(0, 1, 'y', pv: 6, v: 7, other: 'ann'), isTrue);
      expect(doc.text, 'abc');
      doc.replace('yyy', 7, other: 'bob');
      expect(doc.stale, isFalse);
      expect(doc.takeReport(), 'a.txt v7: ann, bob changed line 1:\n1\tyyy');
    });
  });

  test('all: true applies at each place that matches loosely', () {
    expect(exact('a = 1  \nb\na = 1 \nc\n', [
      {'old': 'a = 1\n', 'new': 'a = 2\n', 'all': true},
    ]), [
      {'old': 'a = 1 \n', 'new': 'a = 2\n'},
      {'old': 'a = 1  \n', 'new': 'a = 2\n'},
    ]);
  });

  test('surrogate pairs and other unicode match and are shown whole', () {
    expect(exact('x = "\u{1F600}"  \ny\n', [
      {'old': 'x = "\u{1F600}"\ny', 'new': 'x = "\u{1F601}"\ny'},
    ]), [
      {'old': 'x = "\u{1F600}"  \ny', 'new': 'x = "\u{1F601}"\ny'},
    ]);
    final m = mismatch('café = \u{1F600};\n', [
      {'old': 'cafe = \u{1F600};', 'new': 'x'},
    ]);
    expect(m, endsWith('\n1\tcafé = \u{1F600};'));
  });

  test('ambiguous counts at most a thousand, and names lines in one pass', () {
    final m = mismatch('a\n' * 1500, [
      {'old': 'a', 'new': 'b'},
    ]);
    expect(m, startsWith('ambiguous: edit 1 of 1: old occurs 1000 or more times in a.txt, at lines 1, 2, 3,'));
    expect(m, contains(', 20, ...;'));
  });

  test('no match on a big file is fast and finds the closest run', () {
    final text = [for (var i = 0; i < 40000; i++) '  value$i = compute($i, other);'].join('\n');
    final old = [for (var i = 30000; i < 30040; i++) '  value$i = compute($i, others);'].join('\n');
    final clock = Stopwatch()..start();
    final m = mismatch(text, [
      {'old': old, 'new': 'x'},
    ]);
    expect(m, startsWith('no_match: edit 1 of 1: old is not in a.txt. Closest is lines 30001-30040; line 30001 differs:\n'));
    expect(clock.elapsedMilliseconds, lessThan(5000));
  });

  test('bad edits say so', () {
    expect(() => exact('a', [
      {'old': '', 'new': 'b'},
    ]), throwsA(isA<EditMismatch>().having((e) => e.code, 'code', 'bad_input')));
  });
}
