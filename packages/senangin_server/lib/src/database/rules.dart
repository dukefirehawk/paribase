import 'dart:convert';

/// Rules that cannot be parsed, or use what Senangin does not support.
class RulesException implements Exception {
  final String message;

  const RulesException(this.message);

  @override
  String toString() => 'RulesException: $message';
}

/// The rules of `/.settings/rules.json`: who can read and write where (see
/// `docs/api-spec.md`, 8.2).
class RuleSet {
  /// The JSON the rules were parsed of, as `/.settings/rules.json` returns
  /// it.
  final String source;
  final _RuleNode _root;

  RuleSet._(this.source, this._root);

  /// The rules of [source], or throws a [RulesException] naming what is wrong
  /// with them.
  factory RuleSet.parse(String source) {
    Object? json;
    try {
      json = jsonDecode(source);
    } on FormatException catch (e) {
      throw RulesException('The rules are not JSON: ${e.message}');
    }
    if (json is! Map || json.length != 1 || json['rules'] is! Map) {
      throw const RulesException(
        'The rules must be an object with a single "rules" object.',
      );
    }
    return RuleSet._(source, _RuleNode.parse(json['rules'] as Map, '/', {}));
  }

  /// The default rules, when none are set: reads and writes by authenticated
  /// users only.
  static final authenticated = RuleSet.parse(
    '{"rules": {".read": "auth != null", ".write": "auth != null"}}',
  );

  /// Rules that allow every read and write, as `database.default_rules:
  /// public` makes the default, for development.
  static final public = RuleSet.parse(
    '{"rules": {".read": true, ".write": true}}',
  );

  /// Whether [auth] (`null` for no user) can read the value at [keys].
  bool canRead(List<String> keys, Map<String, Object?>? auth) =>
      _allows(keys, auth, (node) => node.read);

  /// Whether [auth] can write the value at [keys].
  bool canWrite(List<String> keys, Map<String, Object?>? auth) =>
      _allows(keys, auth, (node) => node.write);

  /// Whether a rule on the way from the root to [keys] allows the access:
  /// a rule that allows it at a path allows it for everything below, and
  /// rules below [keys] do not allow it.
  bool _allows(
    List<String> keys,
    Map<String, Object?>? auth,
    _Expression? Function(_RuleNode node) rule,
  ) {
    var variables = <String, String>{};
    _RuleNode? node = _root;
    for (var depth = 0; node != null; depth++) {
      if (rule(node)?.evaluate(auth, variables) == true) return true;
      if (depth == keys.length) break;
      var key = keys[depth];
      var child = node.children[key];
      if (child == null && node.variable != null) {
        child = node.variable!.node;
        variables = {...variables, node.variable!.name: key};
      }
      node = child;
    }
    return false;
  }
}

class _RuleNode {
  final _Expression? read;
  final _Expression? write;
  final Map<String, _RuleNode> children;
  final ({String name, _RuleNode node})? variable;

  _RuleNode(this.read, this.write, this.children, this.variable);

  static _RuleNode parse(Map json, String path, Set<String> variables) {
    _Expression? read, write;
    var children = <String, _RuleNode>{};
    ({String name, _RuleNode node})? variable;
    for (var MapEntry(:key, :value) in json.entries) {
      key as String;
      var at = '$path${path.endsWith('/') ? '' : '/'}$key';
      if (key == '.read' || key == '.write') {
        var expression = _Expression.parse(value, at, variables);
        if (key == '.read') {
          read = expression;
        } else {
          write = expression;
        }
      } else if (key.startsWith('.')) {
        throw RulesException('$at: "$key" is not supported.');
      } else if (value is! Map) {
        throw RulesException('$at: must be an object of rules.');
      } else if (key.startsWith(r'$')) {
        if (variable != null) {
          throw RulesException(
            '$path: has two variables, ${variable.name} and $key.',
          );
        }
        if (variables.contains(key)) {
          throw RulesException('$at: $key is already a variable above.');
        }
        variable = (
          name: key,
          node: _RuleNode.parse(value, at, {...variables, key}),
        );
      } else {
        children[key] = _RuleNode.parse(value, at, variables);
      }
    }
    return _RuleNode(read, write, children, variable);
  }
}

/// A rule's expression.
sealed class _Expression {
  const _Expression();

  Object? evaluate(Map<String, Object?>? auth, Map<String, String> variables);

  static _Expression parse(Object? value, String at, Set<String> variables) {
    if (value is bool) return _Literal(value);
    if (value is! String) {
      throw RulesException('$at: must be true, false or an expression.');
    }
    return _Parser(value, at, variables).parse();
  }
}

class _Literal extends _Expression {
  final Object? value;

  const _Literal(this.value);

  @override
  Object? evaluate(_, _) => value;
}

class _Variable extends _Expression {
  final String name;

  const _Variable(this.name);

  @override
  Object? evaluate(_, Map<String, String> variables) => variables[name];
}

/// `auth`, or a path below it, as `auth.token.role`.
class _AuthPath extends _Expression {
  final List<String> path;

  const _AuthPath(this.path);

  @override
  Object? evaluate(Map<String, Object?>? auth, _) {
    Object? value = auth;
    for (var name in path) {
      if (value is! Map) return null;
      value = value[name];
    }
    return value;
  }
}

class _Not extends _Expression {
  final _Expression operand;

  const _Not(this.operand);

  @override
  Object? evaluate(auth, variables) =>
      operand.evaluate(auth, variables) != true;
}

class _Binary extends _Expression {
  final String operator;
  final _Expression left, right;

  const _Binary(this.operator, this.left, this.right);

  @override
  Object? evaluate(auth, variables) {
    switch (operator) {
      case '&&':
        return left.evaluate(auth, variables) == true &&
            right.evaluate(auth, variables) == true;
      case '||':
        return left.evaluate(auth, variables) == true ||
            right.evaluate(auth, variables) == true;
      default:
        var equal = _equal(
          left.evaluate(auth, variables),
          right.evaluate(auth, variables),
        );
        return operator == '==' ? equal : !equal;
    }
  }

  static bool _equal(Object? a, Object? b) {
    if (a is num && b is num) return a == b;
    // Objects, as `auth` or `auth.token`, are only equal to null when absent.
    if (a is Map || b is Map || a is List || b is List) return false;
    return a == b;
  }
}

/// Parses an expression of the subset of Firebase's rules language:
///
///     or      := and ("||" and)*
///     and     := unary ("&&" unary)*
///     unary   := "!" unary | primary
///     primary := "(" or ")" | operand (("==" | "!=") operand)?
///     operand := auth path | $variable | string | number | true | false | null
class _Parser {
  final String text;
  final String at;
  final Set<String> variables;
  final List<_Token> _tokens;
  var _index = 0;

  _Parser(this.text, this.at, this.variables) : _tokens = _tokenize(text, at);

  _Expression parse() {
    var expression = _or();
    if (_index < _tokens.length) _fail('unexpected "${_tokens[_index].text}"');
    return expression;
  }

  _Token? get _peek => _index < _tokens.length ? _tokens[_index] : null;

  bool _accept(String text) {
    if (_peek?.text == text && _peek?.kind == _Kind.symbol) {
      _index++;
      return true;
    }
    return false;
  }

  _Expression _or() {
    var left = _and();
    while (_accept('||')) {
      left = _Binary('||', left, _and());
    }
    return left;
  }

  _Expression _and() {
    var left = _unary();
    while (_accept('&&')) {
      left = _Binary('&&', left, _unary());
    }
    return left;
  }

  _Expression _unary() {
    if (_accept('!')) return _Not(_unary());
    return _primary();
  }

  _Expression _primary() {
    if (_accept('(')) {
      var expression = _or();
      if (!_accept(')')) _fail('missing ")"');
      return expression;
    }
    var left = _operand();
    for (var operator in const ['==', '!=']) {
      if (_accept(operator)) return _Binary(operator, left, _operand());
    }
    return left;
  }

  _Expression _operand() {
    var token = _peek ?? _fail('unexpected end');
    _index++;
    switch (token.kind) {
      case _Kind.string:
        return _Literal(token.value);
      case _Kind.number:
        return _Literal(token.value);
      case _Kind.symbol:
        _fail('unexpected "${token.text}"');
      case _Kind.name:
        var name = token.text;
        if (name == 'true') return const _Literal(true);
        if (name == 'false') return const _Literal(false);
        if (name == 'null') return const _Literal(null);
        if (name.startsWith(r'$')) {
          if (!variables.contains(name)) _fail('$name is not a variable here');
          return _Variable(name);
        }
        if (name != 'auth') {
          _fail(
            '"$name" is not supported: rules can use auth, variables and '
            'literals',
          );
        }
        var path = <String>[];
        while (_accept('.')) {
          var part = _peek;
          if (part == null || part.kind != _Kind.name) {
            _fail('missing a name after "."');
          }
          _index++;
          path.add(part.text);
        }
        if (_peek?.text == '(') {
          _fail('methods are not supported');
        }
        if (path.isNotEmpty &&
            !const {'uid', 'provider', 'token'}.contains(path.first)) {
          _fail(
            'auth.${path.first} is not supported: use auth.uid, '
            'auth.provider or auth.token',
          );
        }
        return _AuthPath(path);
    }
  }

  Never _fail(String message) =>
      throw RulesException('$at: $message in "$text".');
}

enum _Kind { name, string, number, symbol }

class _Token {
  final _Kind kind;
  final String text;
  final Object? value;

  const _Token(this.kind, this.text, [this.value]);
}

final _name = RegExp(r'[A-Za-z_$][A-Za-z0-9_$]*');
final _number = RegExp(r'-?[0-9]+(\.[0-9]+)?');

List<_Token> _tokenize(String text, String at) {
  var tokens = <_Token>[];
  var i = 0;
  Never fail(String message) =>
      throw RulesException('$at: $message in "$text".');
  while (i < text.length) {
    var c = text[i];
    if (c.trim().isEmpty) {
      i++;
      continue;
    }
    var two = i + 1 < text.length ? text.substring(i, i + 2) : '';
    if (const {'==', '!=', '&&', '||'}.contains(two)) {
      // `===` and `!==` are Firebase's too.
      var three = i + 2 < text.length ? text.substring(i, i + 3) : '';
      if (three == '===' || three == '!==') {
        tokens.add(_Token(_Kind.symbol, two));
        i += 3;
      } else {
        tokens.add(_Token(_Kind.symbol, two));
        i += 2;
      }
      continue;
    }
    if (const {'!', '(', ')', '.'}.contains(c)) {
      tokens.add(_Token(_Kind.symbol, c));
      i++;
      continue;
    }
    if (c == '"' || c == "'") {
      var buffer = StringBuffer();
      var j = i + 1;
      while (j < text.length && text[j] != c) {
        if (text[j] == r'\' && j + 1 < text.length) j++;
        buffer.write(text[j]);
        j++;
      }
      if (j >= text.length) fail('unterminated string');
      tokens.add(_Token(_Kind.string, text.substring(i, j + 1), '$buffer'));
      i = j + 1;
      continue;
    }
    var number = _number.matchAsPrefix(text, i);
    if (number != null &&
        (c != '-' || tokens.isEmpty || tokens.last.kind == _Kind.symbol)) {
      tokens.add(_Token(_Kind.number, number[0]!, num.parse(number[0]!)));
      i = number.end;
      continue;
    }
    var name = _name.matchAsPrefix(text, i);
    if (name != null) {
      tokens.add(_Token(_Kind.name, name[0]!));
      i = name.end;
      continue;
    }
    fail('unexpected "$c"');
  }
  return tokens;
}
