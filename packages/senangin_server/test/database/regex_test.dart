import 'package:senangin_server/src/database/regex.dart';
import 'package:test/test.dart';

void main() {
  // Each pattern matched against each input, as Dart's RegExp, which is
  // JavaScript's, matches them.
  const patterns = [
    'abc',
    '^abc',
    r'abc$',
    r'^abc$',
    'a.c',
    'a*',
    r'^a*$',
    'a+b',
    'ab?c',
    r'^a{2}$',
    r'^a{2,}$',
    r'^a{1,3}$',
    r'^(ab)+$',
    r'^(?:ab|cd)*$',
    r'^[a-z0-9_]{3,8}$',
    r'^[^0-9]+$',
    r'\d+',
    r'^\w+@\w+\.com$',
    r'\s',
    r'^\S+$',
    r'\bcat\b',
    r'\Bcat',
    r'^a|b$',
    r'^(a|b|c)$',
    r'^[\d\-]+$',
    r'^[a\]]+$',
    r'^\.$',
    r'^\u0041$',
    r'^a+?$',
    '',
    r'^$',
    r'^[-a]$',
    r'^.{0,3}$',
    r'^(a*)*$',
    r'^(x+x+)+y$',
  ];
  const inputs = [
    '',
    'a',
    'aa',
    'aaa',
    'aaaa',
    'abc',
    'xabcx',
    'ac',
    'abbc',
    'ab',
    'abab',
    'cdab',
    'abx',
    'user_1',
    'ab',
    'abcdefghi',
    'abc123',
    '123',
    'a1b2',
    'me@site.com',
    'me@site.org',
    'a b',
    'tab\there',
    'cat',
    'concat',
    'a cat here',
    'bobcat',
    '12-3',
    'a]a',
    '.',
    'A',
    'b',
    'x',
    'xxy',
    'xxxxz',
    'a\nb',
  ];

  test('matches as JavaScript does', () {
    for (var pattern in patterns) {
      var ours = SafeRegExp(pattern);
      var reference = RegExp(pattern);
      for (var input in inputs) {
        expect(
          ours.hasMatch(input),
          reference.hasMatch(input),
          reason: '/$pattern/ on "$input"',
        );
      }
    }
  });

  test('the i flag ignores case', () {
    expect(SafeRegExp(r'^[a-z]+$', flags: 'i').hasMatch('HeLLo'), isTrue);
    expect(SafeRegExp(r'^[a-z]+$').hasMatch('HeLLo'), isFalse);
    expect(SafeRegExp('^abc', flags: 'i').hasMatch('ABCD'), isTrue);
  });

  test('takes linear time where backtracking takes exponential time', () {
    // (x+x+)+y on many x and no y backtracks catastrophically in JavaScript.
    var pattern = SafeRegExp(r'^(x+x+)+y$');
    var stopwatch = Stopwatch()..start();
    expect(pattern.hasMatch('x' * 5000), isFalse);
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('refuses what is not supported, or too large', () {
    for (var pattern in [
      r'(a)\1',
      '(?=a)',
      '(?!a)',
      '(?<=a)b',
      '(?<name>a)',
      'a{101}',
      'a{3,2}',
      '(',
      ')',
      '[a',
      '*a',
      'a**',
      r'^*',
      'a' * 513,
      '(a{100}){100}',
    ]) {
      expect(
        () => SafeRegExp(pattern),
        throwsA(isA<PatternException>()),
        reason: pattern,
      );
    }
    expect(() => SafeRegExp('a', flags: 'g'), throwsA(isA<PatternException>()));
  });
}
