/// Regular expressions of the rules' `.matches()` (see `docs/api-spec.md`,
/// 8.4), matched by an automaton that does not backtrack: a match takes time
/// in proportion to the string's length and the pattern's size, whatever the
/// pattern.
library;

/// The longest pattern, the most states of its automaton, and the largest
/// number of a `{n,m}` quantifier.
const maxPatternLength = 512;
const maxStates = 2000;
const maxRepeat = 100;

/// A pattern that cannot be used: of a feature that is not supported, or too
/// large.
class PatternException implements Exception {
  final String message;

  const PatternException(this.message);

  @override
  String toString() => 'PatternException: $message';
}

/// A compiled pattern.
class SafeRegExp {
  final String pattern;
  final bool ignoreCase;
  final List<_State> _states;
  final int _start;

  SafeRegExp._(this.pattern, this.ignoreCase, this._states, this._start);

  /// The pattern of [pattern] and [flags], or throws a [PatternException].
  factory SafeRegExp(String pattern, {String flags = ''}) {
    if (pattern.length > maxPatternLength) {
      throw const PatternException(
        'the pattern is longer than $maxPatternLength characters',
      );
    }
    for (var flag in flags.split('')) {
      if (flag != 'i') {
        throw PatternException('the flag "$flag" is not supported');
      }
    }
    var tree = _PatternParser(pattern).parse();
    var compiler = _Compiler();
    var fragment = compiler.compile(tree);
    var match = compiler.add(_State(_Kind.match));
    compiler.patch(fragment.outs, match);
    return SafeRegExp._(
      pattern,
      flags.contains('i'),
      compiler.states,
      fragment.start,
    );
  }

  /// Whether [input] has a match, anywhere unless the pattern is anchored.
  bool hasMatch(String input) {
    var current = <int>{};
    for (var position = 0; ; position++) {
      // A match can start at any position.
      _close(current, _start, input, position);
      for (var state in current) {
        if (_states[state].kind == _Kind.match) return true;
      }
      if (position == input.length) return false;
      var unit = input.codeUnitAt(position);
      var next = <int>{};
      for (var state in current) {
        var s = _states[state];
        if (s.kind == _Kind.char && _matches(s.predicate!, unit)) {
          _close(next, s.out, input, position + 1);
        }
      }
      current = next;
    }
  }

  bool _matches(bool Function(int) predicate, int unit) {
    if (predicate(unit)) return true;
    if (!ignoreCase) return false;
    var text = String.fromCharCode(unit);
    var lower = text.toLowerCase(), upper = text.toUpperCase();
    return (lower.length == 1 && predicate(lower.codeUnitAt(0))) ||
        (upper.length == 1 && predicate(upper.codeUnitAt(0)));
  }

  /// Adds to [set] the states reached from [state] without consuming a
  /// character, at [position].
  void _close(Set<int> set, int state, String input, int position) {
    var stack = [state];
    var visited = <int>{};
    while (stack.isNotEmpty) {
      var index = stack.removeLast();
      if (index < 0 || !visited.add(index)) continue;
      var s = _states[index];
      switch (s.kind) {
        case _Kind.char || _Kind.match:
          set.add(index);
        case _Kind.split:
          stack
            ..add(s.out2)
            ..add(s.out);
        case _Kind.empty:
          stack.add(s.out);
        case _Kind.start:
          if (position == 0) stack.add(s.out);
        case _Kind.end:
          if (position == input.length) stack.add(s.out);
        case _Kind.boundary || _Kind.notBoundary:
          var before = position > 0 && _isWord(input.codeUnitAt(position - 1));
          var after =
              position < input.length && _isWord(input.codeUnitAt(position));
          if ((before != after) == (s.kind == _Kind.boundary)) {
            stack.add(s.out);
          }
      }
    }
  }
}

bool _isWord(int unit) =>
    (unit >= 0x30 && unit <= 0x39) ||
    (unit >= 0x41 && unit <= 0x5a) ||
    (unit >= 0x61 && unit <= 0x7a) ||
    unit == 0x5f;

bool _isSpace(int unit) =>
    unit == 0x20 ||
    (unit >= 0x09 && unit <= 0x0d) ||
    unit == 0xa0 ||
    unit == 0x1680 ||
    (unit >= 0x2000 && unit <= 0x200a) ||
    unit == 0x2028 ||
    unit == 0x2029 ||
    unit == 0x202f ||
    unit == 0x205f ||
    unit == 0x3000 ||
    unit == 0xfeff;

bool _isDigit(int unit) => unit >= 0x30 && unit <= 0x39;

// ------------------------------------------------------------------ Tree

sealed class _Node {
  const _Node();
}

class _CharNode extends _Node {
  final bool Function(int) predicate;

  const _CharNode(this.predicate);
}

class _Sequence extends _Node {
  final List<_Node> items;

  const _Sequence(this.items);
}

class _Alternation extends _Node {
  final List<_Node> options;

  const _Alternation(this.options);
}

class _Repeat extends _Node {
  final _Node item;
  final int min;

  /// `-1` for no maximum.
  final int max;

  const _Repeat(this.item, this.min, this.max);
}

class _Assertion extends _Node {
  final _Kind kind;

  const _Assertion(this.kind);
}

class _PatternParser {
  final String pattern;
  var _index = 0;

  _PatternParser(this.pattern);

  _Node parse() {
    var node = _alternation();
    if (_index < pattern.length) _fail('unexpected "${pattern[_index]}"');
    return node;
  }

  bool get _done => _index >= pattern.length;
  String get _peek => pattern[_index];

  Never _fail(String message) => throw PatternException(message);

  _Node _alternation() {
    var options = [_sequence()];
    while (!_done && _peek == '|') {
      _index++;
      options.add(_sequence());
    }
    return options.length == 1 ? options.single : _Alternation(options);
  }

  _Node _sequence() {
    var items = <_Node>[];
    while (!_done && _peek != '|' && _peek != ')') {
      items.add(_quantified(_atom()));
    }
    return _Sequence(items);
  }

  _Node _quantified(_Node atom) {
    if (_done) return atom;
    int min, max;
    switch (_peek) {
      case '*':
        (min, max) = (0, -1);
        _index++;
      case '+':
        (min, max) = (1, -1);
        _index++;
      case '?':
        (min, max) = (0, 1);
        _index++;
      case '{':
        var match = RegExp(r'\{(\d+)(,(\d*))?\}')
            .matchAsPrefix(pattern, _index);
        if (match == null) return atom;
        min = int.parse(match[1]!);
        max = match[2] == null
            ? min
            : (match[3]!.isEmpty ? -1 : int.parse(match[3]!));
        if (min > maxRepeat || max > maxRepeat || (max != -1 && max < min)) {
          _fail('a repetition of more than $maxRepeat, or of an empty range');
        }
        _index = match.end;
      default:
        return atom;
    }
    if (atom is _Assertion) _fail('an anchor cannot be repeated');
    // A lazy quantifier matches the same strings.
    if (!_done && _peek == '?') _index++;
    if (!_done &&
        const {'*', '+', '?', '{'}.contains(_peek) &&
        (_peek != '{' ||
            RegExp(r'\{\d').matchAsPrefix(pattern, _index) != null)) {
      _fail('a quantifier cannot follow a quantifier');
    }
    return _Repeat(atom, min, max);
  }

  _Node _atom() {
    var c = _peek;
    _index++;
    switch (c) {
      case '(':
        if (pattern.startsWith('?:', _index)) {
          _index += 2;
        } else if (pattern.startsWith('?', _index)) {
          _fail('lookarounds and named groups are not supported');
        }
        var inner = _alternation();
        if (_done || _peek != ')') _fail('missing ")"');
        _index++;
        return inner;
      case ')':
        _fail('unexpected ")"');
      case '[':
        return _class();
      case '.':
        return _CharNode(
          (u) => u != 0x0a && u != 0x0d && u != 0x2028 && u != 0x2029,
        );
      case '^':
        return const _Assertion(_Kind.start);
      case r'$':
        return const _Assertion(_Kind.end);
      case '\\':
        return _escape(inClass: false) as _Node;
      case '*' || '+' || '?':
        _fail('nothing to repeat');
      default:
        var unit = c.codeUnitAt(0);
        return _CharNode((u) => u == unit);
    }
  }

  /// An escape, after its `\`: a node, or, in a class, a predicate.
  Object _escape({required bool inClass}) {
    if (_done) _fail('a pattern cannot end with "\\"');
    var c = _peek;
    _index++;
    bool Function(int)? predicate = switch (c) {
      'd' => _isDigit,
      'D' => (u) => !_isDigit(u),
      'w' => _isWord,
      'W' => (u) => !_isWord(u),
      's' => _isSpace,
      'S' => (u) => !_isSpace(u),
      _ => null,
    };
    if (predicate != null) return inClass ? predicate : _CharNode(predicate);
    if (!inClass && (c == 'b' || c == 'B')) {
      return _Assertion(c == 'b' ? _Kind.boundary : _Kind.notBoundary);
    }
    if (RegExp(r'[1-9]').hasMatch(c)) _fail('backreferences are not supported');
    int unit;
    switch (c) {
      case 't':
        unit = 0x09;
      case 'n':
        unit = 0x0a;
      case 'r':
        unit = 0x0d;
      case 'f':
        unit = 0x0c;
      case 'v':
        unit = 0x0b;
      case '0':
        unit = 0;
      case 'u':
        var hex = RegExp(r'[0-9a-fA-F]{4}').matchAsPrefix(pattern, _index);
        if (hex == null) _fail('\\u needs four hexadecimal digits');
        unit = int.parse(hex[0]!, radix: 16);
        _index = hex.end;
      default:
        unit = c.codeUnitAt(0);
    }
    return inClass ? unit : _CharNode((u) => u == unit);
  }

  _Node _class() {
    var negated = !_done && _peek == '^';
    if (negated) _index++;
    var predicates = <bool Function(int)>[];
    var first = true;
    while (!_done && (_peek != ']' || first)) {
      first = false;
      var low = _classAtom();
      if (low is int &&
          !_done &&
          _peek == '-' &&
          _index + 1 < pattern.length &&
          pattern[_index + 1] != ']') {
        _index++;
        var high = _classAtom();
        if (high is! int || high < low) _fail('an invalid range in [...]');
        predicates.add((u) => u >= low && u <= high);
      } else if (low is int) {
        predicates.add((u) => u == low);
      } else {
        predicates.add(low as bool Function(int));
      }
    }
    if (_done) _fail('missing "]"');
    _index++;
    return _CharNode(
      negated
          ? (u) => !predicates.any((p) => p(u))
          : (u) => predicates.any((p) => p(u)),
    );
  }

  /// A character of a class, as its code unit, or an escape's predicate.
  Object _classAtom() {
    var c = _peek;
    _index++;
    if (c == '\\') return _escape(inClass: true);
    return c.codeUnitAt(0);
  }
}

// -------------------------------------------------------------- Automaton

enum _Kind { char, split, empty, start, end, boundary, notBoundary, match }

class _State {
  final _Kind kind;
  final bool Function(int)? predicate;
  int out = -1, out2 = -1;

  _State(this.kind, [this.predicate]);
}

/// A part of the automaton: its first state, and the exits that lead to what
/// follows, as (state, which out).
typedef _Fragment = ({int start, List<(int, int)> outs});

class _Compiler {
  final states = <_State>[];

  int add(_State state) {
    if (states.length >= maxStates) {
      throw const PatternException(
        'the pattern is too large: its automaton has more than $maxStates '
        'states',
      );
    }
    states.add(state);
    return states.length - 1;
  }

  void patch(List<(int, int)> outs, int target) {
    for (var (state, which) in outs) {
      if (which == 0) {
        states[state].out = target;
      } else {
        states[state].out2 = target;
      }
    }
  }

  _Fragment _empty() {
    var state = add(_State(_Kind.empty));
    return (start: state, outs: [(state, 0)]);
  }

  _Fragment compile(_Node node) {
    switch (node) {
      case _CharNode(:var predicate):
        var state = add(_State(_Kind.char, predicate));
        return (start: state, outs: [(state, 0)]);
      case _Assertion(:var kind):
        var state = add(_State(kind));
        return (start: state, outs: [(state, 0)]);
      case _Sequence(:var items):
        if (items.isEmpty) return _empty();
        var first = compile(items.first);
        var outs = first.outs;
        for (var item in items.skip(1)) {
          var next = compile(item);
          patch(outs, next.start);
          outs = next.outs;
        }
        return (start: first.start, outs: outs);
      case _Alternation(:var options):
        var fragments = [for (var option in options) compile(option)];
        var start = fragments.last.start;
        var outs = [...fragments.last.outs];
        for (var fragment in fragments.reversed.skip(1)) {
          var split = add(_State(_Kind.split));
          states[split]
            ..out = fragment.start
            ..out2 = start;
          start = split;
          outs.addAll(fragment.outs);
        }
        return (start: start, outs: outs);
      case _Repeat(:var item, :var min, :var max):
        // The required copies, then a loop, or the optional copies.
        var parts = <_Fragment>[for (var i = 0; i < min; i++) compile(item)];
        if (max == -1) {
          var split = add(_State(_Kind.split));
          var body = compile(item);
          states[split].out = body.start;
          patch(body.outs, split);
          parts.add((start: split, outs: [(split, 1)]));
        } else {
          for (var i = min; i < max; i++) {
            var split = add(_State(_Kind.split));
            var body = compile(item);
            states[split].out = body.start;
            parts.add((start: split, outs: [...body.outs, (split, 1)]));
          }
        }
        if (parts.isEmpty) return _empty();
        var outs = parts.first.outs;
        for (var part in parts.skip(1)) {
          patch(outs, part.start);
          outs = part.outs;
        }
        return (start: parts.first.start, outs: outs);
    }
  }
}
