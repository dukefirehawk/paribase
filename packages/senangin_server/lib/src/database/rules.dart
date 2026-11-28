import 'dart:convert';

import 'regex.dart';
import 'values.dart' show getAt;

/// Rules that cannot be parsed, or use what Senangin does not support.
class RulesException implements Exception {
  final String message;

  const RulesException(this.message);

  @override
  String toString() => 'RulesException: $message';
}

/// The largest rules, as Firebase's limit, and the longest expression.
const _maxRulesBytes = 256 * 1024;
const _maxExpressionLength = 4096;

/// The most steps an evaluation takes before it fails (and so is false):
/// operators, method calls and `child()` path segments together.
const _maxSteps = 10000;

/// The longest string a rule can make, with `+` or `replace()`.
const _maxStringLength = 64 * 1024;

String _short(String value) =>
    value.length > _maxStringLength ? throw _fail : value;

/// What a check of a read or a write before its data is read can tell.
enum Decision {
  /// A rule allows it, whatever the data. For a write, `.validate` rules may
  /// still refuse it.
  allow,

  /// No rule can allow it.
  deny,

  /// Only rules that read the data (`data`, `newData` or `root`) can allow
  /// it: they decide once it is read.
  unknown,
}

/// Reads a document of the database, for `root`: its `[table, id]`.
typedef DocumentReader = Future<Object?> Function(List<String> documentKeys);

/// The most documents `root` reads in an evaluation.
const _maxRootDocuments = 20;

/// A write of one document, as the rules check it: the document's value
/// before and after, and the paths written, relative to the document.
class DocumentWrite {
  /// The table and the document: `[table, id]`.
  final List<String> documentKeys;
  final Object? before;
  final Object? after;
  final List<List<String>> paths;

  const DocumentWrite(this.documentKeys, this.before, this.after, this.paths);
}

/// The rules of `/.settings/rules.json`: who can read and write where, and
/// what can be written (see `docs/api-spec.md`, 8.2 and 8.3).
class RuleSet {
  /// The JSON the rules were parsed of, as `/.settings/rules.json` returns
  /// it.
  final String source;
  final _RuleNode _root;

  /// Whether some rule reads the data (a `.validate`, or a `.write` with
  /// `data`, `newData` or `root`), so that writes are checked with their
  /// documents.
  final bool checksWrites;

  /// Whether some `.read` reads the data (`data` or `root`).
  final bool checksReads;

  RuleSet._(this.source, this._root, this.checksWrites, this.checksReads);

  /// The rules of [source], or throws a [RulesException] naming what is wrong
  /// with them.
  factory RuleSet.parse(String source) {
    if (utf8.encode(source).length > _maxRulesBytes) {
      throw const RulesException('The rules are larger than 256 KB.');
    }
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
    var root = _RuleNode.parse(json['rules'] as Map, '/', const {}, 0);
    return RuleSet._(source, root, root.checksWrites, root.checksReads);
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

  /// Whether [auth] (`null` for no user) can read the value at [keys], by
  /// rules that do not read the data.
  bool canRead(List<String> keys, Map<String, Object?>? auth, {int? now}) =>
      checkRead(keys, auth, now: now) == Decision.allow;

  /// Whether a `.read` on the way from the root to [keys] allows the read,
  /// without reading the data, as [checkWrite] for writes.
  Decision checkRead(
    List<String> keys,
    Map<String, Object?>? auth, {
    int? now,
  }) => _decide(keys, auth, now, (node) => node.read);

  /// Whether a `.read` allows the read, with [document], the value of the
  /// document of [keys] (for paths below a top-level key), and the documents
  /// `root` reads with [root].
  Future<bool> allowsRead(
    List<String> keys,
    Map<String, Object?>? auth, {
    Object? document,
    required int now,
    DocumentReader? root,
  }) => _resolve(root, (documents) {
    for (var (node, variables, depth) in _walk(keys)) {
      var rule = node.read;
      if (rule != null &&
          _Context(
            auth,
            variables,
            now,
            before: document,
            path: depth >= 2 ? _relative(keys, depth) : null,
            documents: documents,
          ).holds(rule.expression)) {
        return true;
      }
    }
    return false;
  });

  /// Runs [check] with the documents `root` reads: when it needs one it was
  /// not given, the document is read with [reader], and [check] runs again.
  static Future<bool> _resolve(
    DocumentReader? reader,
    bool Function(Map<String, Object?>? documents) check,
  ) async {
    if (reader == null) return check(null);
    var documents = <String, Object?>{};
    while (true) {
      try {
        return check(documents);
      } on _NeedsRoot catch (e) {
        if (documents.length >= _maxRootDocuments) return false;
        documents[e.keys.join('/')] = await reader(e.keys);
      }
    }
  }

  /// Whether a `.write` on the way from the root to [keys] allows the write,
  /// without reading the data. Rules that read it make the decision
  /// [Decision.unknown] if no other rule allows the write.
  Decision checkWrite(
    List<String> keys,
    Map<String, Object?>? auth, {
    int? now,
  }) => _decide(keys, auth, now, (node) => node.write);

  Decision _decide(
    List<String> keys,
    Map<String, Object?>? auth,
    int? now,
    _Rule? Function(_RuleNode node) ruleOf,
  ) {
    var unknown = false;
    for (var (node, variables, _) in _walk(keys)) {
      var rule = ruleOf(node);
      if (rule == null) continue;
      try {
        if (_Context(auth, variables, now).evaluate(rule.expression) == true) {
          return Decision.allow;
        }
      } on _NeedsData {
        unknown = true;
      } on _EvaluationError {
        // A rule that fails is false.
      }
    }
    return unknown ? Decision.unknown : Decision.deny;
  }

  /// Whether [auth] can write the value at [keys], by rules that do not read
  /// the data.
  bool canWrite(List<String> keys, Map<String, Object?>? auth) =>
      checkWrite(keys, auth) == Decision.allow;

  /// Whether the rules allow [write]: a `.write` for each of its paths, with
  /// `data` and `newData`, and every `.validate` of the paths whose value it
  /// changes.
  Future<bool> allowsDocumentWrite(
    DocumentWrite write,
    Map<String, Object?>? auth, {
    required int now,
    DocumentReader? root,
  }) => _resolve(
    root,
    (documents) => _allowsDocumentWrite(write, auth, now, documents),
  );

  bool _allowsDocumentWrite(
    DocumentWrite write,
    Map<String, Object?>? auth,
    int now,
    Map<String, Object?>? documents,
  ) {
    _Context contextAt(Map<String, String> variables, List<String> path) =>
        _Context(
          auth,
          variables,
          now,
          before: write.before,
          after: write.after,
          path: path,
          documents: documents,
        );

    for (var relative in write.paths) {
      var keys = [...write.documentKeys, ...relative];
      var allowed = false;
      for (var (node, variables, depth) in _walk(keys)) {
        if (node.write != null &&
            contextAt(
              variables,
              _relative(keys, depth),
            ).holds(node.write!.expression)) {
          allowed = true;
          break;
        }
      }
      if (!allowed) return false;
    }

    // `.validate`, of each path whose value the write changes: the paths
    // written, their ancestors down from the document, and what is below
    // them in the new value.
    var checked = <String>{};
    bool valid(
      _RuleNode node,
      Map<String, String> variables,
      List<String> path,
    ) {
      if (!checked.add(path.join('/'))) return true;
      if (getAt(write.after, path) == null) return true;
      var rule = node.validate;
      return rule == null || contextAt(variables, path).holds(rule.expression);
    }

    bool validBelow(
      _RuleNode node,
      Map<String, String> variables,
      List<String> path,
    ) {
      var value = getAt(write.after, path);
      if (value is! Map) return true;
      for (var key in value.keys.cast<String>()) {
        var (child, childVariables) = node.childOf(key, variables);
        if (child == null) continue;
        var childPath = [...path, key];
        if (!valid(child, childVariables, childPath) ||
            !validBelow(child, childVariables, childPath)) {
          return false;
        }
      }
      return true;
    }

    for (var relative in write.paths) {
      var keys = [...write.documentKeys, ...relative];
      var walked = _walk(keys);
      for (var (node, variables, depth) in walked) {
        if (depth >= 2 && !valid(node, variables, _relative(keys, depth))) {
          return false;
        }
      }
      // Below the path written, if the rules reach it.
      if (walked.length == keys.length + 1) {
        var (node, variables, _) = walked.last;
        if (!validBelow(node, variables, relative)) return false;
      }
    }
    return true;
  }

  static List<String> _relative(List<String> keys, int depth) =>
      depth <= 2 ? const [] : keys.sublist(2, depth);

  /// The rule nodes on the way from the root to [keys], with their variables
  /// and depths, as far as the rules reach.
  List<(_RuleNode, Map<String, String>, int)> _walk(List<String> keys) {
    var walked = <(_RuleNode, Map<String, String>, int)>[];
    _RuleNode? node = _root;
    Map<String, String> variables = const {};
    for (var depth = 0; node != null; depth++) {
      walked.add((node, variables, depth));
      if (depth == keys.length) break;
      (node, variables) = node.childOf(keys[depth], variables);
    }
    return walked;
  }
}

/// A rule, and what it reads.
class _Rule {
  final _Expression expression;
  final bool usesData, usesNewData, usesRoot;

  const _Rule(this.expression, this.usesData, this.usesNewData, this.usesRoot);

  /// Whether it reads its own document (`data` or `newData`).
  bool get readsDocument => usesData || usesNewData;

  /// Whether it can only be decided with the data.
  bool get needsData => readsDocument || usesRoot;
}

class _RuleNode {
  final _Rule? read, write, validate;
  final Map<String, _RuleNode> children;
  final ({String name, _RuleNode node})? variable;

  _RuleNode(this.read, this.write, this.validate, this.children, this.variable);

  /// Whether a `.validate` or a `.write` here or below reads the data.
  bool get checksWrites =>
      validate != null ||
      (write?.needsData ?? false) ||
      children.values.any((child) => child.checksWrites) ||
      (variable?.node.checksWrites ?? false);

  /// Whether a `.read` here or below reads the data.
  bool get checksReads =>
      (read?.needsData ?? false) ||
      children.values.any((child) => child.checksReads) ||
      (variable?.node.checksReads ?? false);

  /// The node of the child [key], a named one before the variable, and the
  /// variables there.
  (_RuleNode?, Map<String, String>) childOf(
    String key,
    Map<String, String> variables,
  ) {
    var child = children[key];
    if (child != null) return (child, variables);
    var variable = this.variable;
    if (variable == null) return (null, variables);
    return (variable.node, {...variables, variable.name: key});
  }

  static _RuleNode parse(
    Map json,
    String path,
    Set<String> variables,
    int depth,
  ) {
    _Rule? read, write, validate;
    var children = <String, _RuleNode>{};
    ({String name, _RuleNode node})? variable;
    for (var MapEntry(:key, :value) in json.entries) {
      key as String;
      var at = '$path${path.endsWith('/') ? '' : '/'}$key';
      if (key == '.read' || key == '.write' || key == '.validate') {
        var expression = _Expression.parse(value, at, variables);
        if (key == '.read' && expression.usesNewData) {
          throw RulesException('$at: newData is not supported in .read.');
        }
        if (expression.readsDocument && depth < 2) {
          throw RulesException(
            '$at: data and newData are only supported below a top-level key.',
          );
        }
        switch (key) {
          case '.read':
            read = expression;
          case '.write':
            write = expression;
          default:
            if (depth < 2) {
              throw RulesException(
                '$at: .validate is only supported below a top-level key.',
              );
            }
            validate = expression;
        }
      } else if (key == '.indexOn') {
        throw RulesException('$at: .indexOn is not supported.');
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
          node: _RuleNode.parse(value, at, {...variables, key}, depth + 1),
        );
      } else {
        children[key] = _RuleNode.parse(value, at, variables, depth + 1);
      }
    }
    return _RuleNode(read, write, validate, children, variable);
  }
}

// ---------------------------------------------------------------- Values

/// Thrown by an expression that reads the data where it is not known: when
/// a write is checked before its data is read.
class _NeedsData implements Exception {
  const _NeedsData();
}

/// Thrown by an expression that fails, which makes its rule false.
class _EvaluationError implements Exception {
  const _EvaluationError();
}

const _fail = _EvaluationError();

/// `data`, `newData`, or a snapshot of their `child()` or `parent()`: the
/// value at [path] in a document's value.
class _Snapshot {
  final Object? document;
  final List<String> path;

  /// Whether [parent] went above the document, where nothing is known.
  final bool above;

  /// For `root`: the context whose documents it reads, by [path] from the
  /// root of the database.
  final _Context? root;

  const _Snapshot(this.document, this.path, {this.above = false, this.root});

  Object? get value {
    if (above) throw _fail;
    var root = this.root;
    if (root == null) return getAt(document, path);
    // `root` reads documents, not tables.
    if (path.length < 2) throw _fail;
    return getAt(root.rootDocument(path.sublist(0, 2)), path.sublist(2));
  }

  _Snapshot child(Object? relative) {
    if (above || relative is! String) throw _fail;
    var keys = relative.split('/').where((key) => key.isNotEmpty);
    return _Snapshot(document, [...path, ...keys], root: root);
  }

  _Snapshot parent() => above || path.isEmpty
      ? _Snapshot(document, path, above: true, root: root)
      : _Snapshot(document, path.sublist(0, path.length - 1), root: root);
}

/// Thrown by `root` for a document it was not given, which is read before
/// the expression is evaluated again.
class _NeedsRoot implements Exception {
  final List<String> keys;

  const _NeedsRoot(this.keys);
}

/// What an expression is evaluated with.
class _Context {
  final Map<String, Object?>? auth;
  final Map<String, String> variables;
  final int? now;
  final Object? before, after;

  /// The path of the rule in the document, or `null` if the data is not
  /// known.
  final List<String>? path;

  /// The documents `root` read so far, by `table/id`, or `null` if `root`
  /// cannot read.
  final Map<String, Object?>? documents;
  var _steps = 0;

  _Context(
    this.auth,
    this.variables,
    this.now, {
    this.before,
    this.after,
    this.path,
    this.documents,
  });

  /// The value of a document for `root`: one read already, or [_NeedsRoot].
  Object? rootDocument(List<String> keys) {
    var documents = this.documents ?? (throw const _NeedsData());
    var key = keys.join('/');
    if (documents.containsKey(key)) return documents[key];
    throw _NeedsRoot(keys);
  }

  /// Whether [expression] is `true`. An expression that fails is false.
  bool holds(_Expression expression) {
    try {
      return evaluate(expression) == true;
    } on _EvaluationError {
      return false;
    } on _NeedsData {
      return false;
    }
  }

  Object? evaluate(_Expression expression) {
    step();
    return expression.evaluate(this);
  }

  /// Counts [count] steps, and fails once there are too many.
  void step([int count = 1]) {
    _steps += count;
    if (_steps > _maxSteps) throw _fail;
  }

  _Snapshot snapshot({required bool after}) {
    var path = this.path ?? (throw const _NeedsData());
    return _Snapshot(after ? this.after : before, path);
  }
}

// ----------------------------------------------------------- Expressions

/// A rule's expression.
sealed class _Expression {
  const _Expression();

  Object? evaluate(_Context context);

  static _Rule parse(Object? value, String at, Set<String> variables) {
    if (value is bool) return _Rule(_Literal(value), false, false, false);
    if (value is! String) {
      throw RulesException('$at: must be true, false or an expression.');
    }
    if (value.length > _maxExpressionLength) {
      throw RulesException(
        '$at: the expression is longer than 4096 characters.',
      );
    }
    var parser = _Parser(value, at, variables);
    var expression = parser.parse();
    return _Rule(
      expression,
      parser.names.contains('data'),
      parser.names.contains('newData'),
      parser.names.contains('root'),
    );
  }
}

class _Literal extends _Expression {
  final Object? value;

  const _Literal(this.value);

  @override
  Object? evaluate(_) => value;
}

class _ListLiteral extends _Expression {
  final List<_Expression> items;

  const _ListLiteral(this.items);

  @override
  Object? evaluate(_Context context) => [
    for (var item in items) context.evaluate(item),
  ];
}

class _Variable extends _Expression {
  final String name;

  const _Variable(this.name);

  @override
  Object? evaluate(_Context context) => context.variables[name];
}

/// `auth`, `data`, `newData`, `now` or `root`.
class _Name extends _Expression {
  final String name;

  const _Name(this.name);

  @override
  Object? evaluate(_Context context) => switch (name) {
    'auth' => context.auth,
    'data' => context.snapshot(after: false),
    'newData' => context.snapshot(after: true),
    'root' => _Snapshot(null, const [], root: context),
    _ => context.now ?? DateTime.now().millisecondsSinceEpoch,
  };
}

/// `target.name`: a member of `auth`, or the `length` of a string.
class _Member extends _Expression {
  final _Expression target;
  final String name;

  const _Member(this.target, this.name);

  @override
  Object? evaluate(_Context context) {
    var value = context.evaluate(target);
    if (value == null) return null;
    if (value is Map) return value[name];
    if (value is String && name == 'length') return value.length;
    throw _fail;
  }
}

/// `target.name(arguments)`: a method of a snapshot or of a string.
class _Call extends _Expression {
  final _Expression target;
  final String name;
  final List<_Expression> arguments;

  const _Call(this.target, this.name, this.arguments);

  @override
  Object? evaluate(_Context context) {
    var value = context.evaluate(target);
    var args = [for (var argument in arguments) context.evaluate(argument)];
    Object? arg(int i) => i < args.length ? args[i] : throw _fail;
    String text(int i) => arg(i) is String ? args[i] as String : throw _fail;

    if (value is _Snapshot) {
      // Each segment of a path is a step.
      for (var argument in args) {
        if (argument is String) context.step('/'.allMatches(argument).length);
      }
      switch (name) {
        case 'val':
          return value.value;
        case 'child':
          return value.child(arg(0));
        case 'parent':
          return value.parent();
        case 'exists':
          return value.value != null;
        case 'hasChild':
          return value.child(arg(0)).value != null;
        case 'hasChildren':
          var current = value.value;
          if (args.isEmpty) return current is Map;
          var names = arg(0);
          if (names is! List) throw _fail;
          return current is Map &&
              names.every((name) => value.child(name).value != null);
        case 'isString':
          return value.value is String;
        case 'isNumber':
          return value.value is num;
        case 'isBoolean':
          return value.value is bool;
      }
    } else if (value is String) {
      switch (name) {
        case 'contains':
          return value.contains(text(0));
        case 'beginsWith':
          return value.startsWith(text(0));
        case 'endsWith':
          return value.endsWith(text(0));
        case 'replace':
          return _short(value.replaceAll(text(0), text(1)));
        case 'toLowerCase':
          return value.toLowerCase();
        case 'toUpperCase':
          return value.toUpperCase();
      }
    }
    throw _fail;
  }
}

/// `target.matches(/pattern/flags)`.
class _Matches extends _Expression {
  final _Expression target;
  final SafeRegExp pattern;

  const _Matches(this.target, this.pattern);

  @override
  Object? evaluate(_Context context) {
    var value = context.evaluate(target);
    if (value is! String) throw _fail;
    // Each character matched is a step.
    context.step(value.length);
    return pattern.hasMatch(value);
  }
}

class _Unary extends _Expression {
  final String operator;
  final _Expression operand;

  const _Unary(this.operator, this.operand);

  @override
  Object? evaluate(_Context context) {
    var value = context.evaluate(operand);
    if (operator == '!') return value != true;
    if (value is num) return -value;
    throw _fail;
  }
}

class _Binary extends _Expression {
  final String operator;
  final _Expression left, right;

  const _Binary(this.operator, this.left, this.right);

  @override
  Object? evaluate(_Context context) {
    switch (operator) {
      case '&&':
        return context.evaluate(left) == true &&
            context.evaluate(right) == true;
      case '||':
        return context.evaluate(left) == true ||
            context.evaluate(right) == true;
    }
    var a = context.evaluate(left), b = context.evaluate(right);
    switch (operator) {
      case '==':
        return _equal(a, b);
      case '!=':
        return !_equal(a, b);
      case '<' || '<=' || '>' || '>=':
        int compared;
        if (a is num && b is num) {
          compared = a.compareTo(b);
        } else if (a is String && b is String) {
          compared = a.compareTo(b);
        } else {
          // Values of other types are not comparable.
          return false;
        }
        return switch (operator) {
          '<' => compared < 0,
          '<=' => compared <= 0,
          '>' => compared > 0,
          _ => compared >= 0,
        };
      case '+':
        if (a is num && b is num) return _finite(a + b);
        if (a is String && b is String) return _short(a + b);
        throw _fail;
    }
    if (a is! num || b is! num) throw _fail;
    return switch (operator) {
      '-' => _finite(a - b),
      '*' => _finite(a * b),
      '/' => b == 0 ? throw _fail : _finite(a / b),
      _ => b == 0 ? throw _fail : _finite(a % b),
    };
  }

  static num _finite(num value) => value.isFinite ? value : throw _fail;

  static bool _equal(Object? a, Object? b) {
    if (a is num && b is num) return a == b;
    // Objects and snapshots are only equal to null when absent.
    if (a is Map || b is Map || a is List || b is List) return false;
    if (a is _Snapshot || b is _Snapshot) return false;
    return a == b;
  }
}

class _Conditional extends _Expression {
  final _Expression condition, then, otherwise;

  const _Conditional(this.condition, this.then, this.otherwise);

  @override
  Object? evaluate(_Context context) => context.evaluate(condition) == true
      ? context.evaluate(then)
      : context.evaluate(otherwise);
}

// ---------------------------------------------------------------- Parser

const _snapshotMethods = {
  'val',
  'child',
  'parent',
  'exists',
  'hasChild',
  'hasChildren',
  'isString',
  'isNumber',
  'isBoolean',
};
const _stringMethods = {
  'contains',
  'beginsWith',
  'endsWith',
  'replace',
  'toLowerCase',
  'toUpperCase',
};

/// Parses an expression of the subset of Firebase's rules language of
/// `docs/api-spec.md`, 8.2 and 8.3, by precedence, from the lowest:
///
///     conditional := or ("?" conditional ":" conditional)?
///     or          := and ("||" and)*
///     and         := equality ("&&" equality)*
///     equality    := relation (("==" | "!=") relation)*
///     relation    := additive (("<" | "<=" | ">" | ">=") additive)*
///     additive    := multiplicative (("+" | "-") multiplicative)*
///     multiplicative := unary (("*" | "/" | "%") unary)*
///     unary       := ("!" | "-") unary | postfix
///     postfix     := primary ("." name ("(" arguments ")")?)*
///     primary     := "(" conditional ")" | "[" arguments "]" | literal
///                  | auth | data | newData | now | $variable
class _Parser {
  final String text;
  final String at;
  final Set<String> variables;
  final List<_Token> _tokens;
  var _index = 0;

  /// The names the expression uses: `auth`, `data`, `newData`, `now`,
  /// `root`.
  final names = <String>{};

  _Parser(this.text, this.at, this.variables) : _tokens = _tokenize(text, at);

  _Expression parse() {
    var expression = _conditional();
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

  String? _acceptAny(Set<String> operators) {
    var token = _peek;
    if (token != null &&
        token.kind == _Kind.symbol &&
        operators.contains(token.text)) {
      _index++;
      return token.text;
    }
    return null;
  }

  _Expression _conditional() {
    var condition = _or();
    if (!_accept('?')) return condition;
    var then = _conditional();
    if (!_accept(':')) _fail('missing ":"');
    return _Conditional(condition, then, _conditional());
  }

  _Expression _binary(Set<String> operators, _Expression Function() operand) {
    var left = operand();
    for (String? operator; (operator = _acceptAny(operators)) != null;) {
      left = _Binary(operator!, left, operand());
    }
    return left;
  }

  _Expression _or() => _binary(const {'||'}, _and);
  _Expression _and() => _binary(const {'&&'}, _equality);
  _Expression _equality() => _binary(const {'==', '!='}, _relation);
  _Expression _relation() => _binary(const {'<', '<=', '>', '>='}, _additive);
  _Expression _additive() => _binary(const {'+', '-'}, _multiplicative);
  _Expression _multiplicative() => _binary(const {'*', '/', '%'}, _unary);

  _Expression _unary() {
    if (_accept('!')) return _Unary('!', _unary());
    if (_accept('-')) return _Unary('-', _unary());
    return _postfix();
  }

  _Expression _postfix() {
    var expression = _primary();
    var isAuth = expression is _Name && expression.name == 'auth';
    while (_accept('.')) {
      var name = _peek;
      if (name == null || name.kind != _Kind.name) {
        _fail('missing a name after "."');
      }
      _index++;
      if (_accept('(')) {
        var method = name.text;
        if (method == 'matches') {
          var token = _peek;
          if (token == null || token.kind != _Kind.regex) {
            _fail('.matches() takes a regular expression, as /^[a-z]+\$/');
          }
          _index++;
          if (!_accept(')')) _fail('missing ")"');
          var (pattern, flags) = token.value as (String, String);
          try {
            expression = _Matches(
              expression,
              SafeRegExp(pattern, flags: flags),
            );
          } on PatternException catch (e) {
            _fail('invalid regular expression /$pattern/: ${e.message}');
          }
          isAuth = false;
          continue;
        }
        if (!_snapshotMethods.contains(method) &&
            !_stringMethods.contains(method)) {
          _fail('.$method() is not supported');
        }
        expression = _Call(expression, method, _arguments(')'));
      } else {
        if (isAuth && !const {'uid', 'provider', 'token'}.contains(name.text)) {
          _fail(
            'auth.${name.text} is not supported: use auth.uid, auth.provider '
            'or auth.token',
          );
        }
        expression = _Member(expression, name.text);
      }
      isAuth = false;
    }
    return expression;
  }

  List<_Expression> _arguments(String closing) {
    var arguments = <_Expression>[];
    if (_accept(closing)) return arguments;
    do {
      arguments.add(_conditional());
    } while (_accept(','));
    if (!_accept(closing)) _fail('missing "$closing"');
    return arguments;
  }

  _Expression _primary() {
    if (_accept('(')) {
      var expression = _conditional();
      if (!_accept(')')) _fail('missing ")"');
      return expression;
    }
    if (_accept('[')) return _ListLiteral(_arguments(']'));
    var token = _peek ?? _fail('unexpected end');
    _index++;
    switch (token.kind) {
      case _Kind.string:
      case _Kind.number:
        return _Literal(token.value);
      case _Kind.symbol || _Kind.regex:
        _fail('unexpected "${token.text}"');
      case _Kind.name:
        var name = token.text;
        switch (name) {
          case 'true':
            return const _Literal(true);
          case 'false':
            return const _Literal(false);
          case 'null':
            return const _Literal(null);
          case 'auth' || 'data' || 'newData' || 'now' || 'root':
            names.add(name);
            return _Name(name);
        }
        if (name.startsWith(r'$')) {
          if (!variables.contains(name)) _fail('$name is not a variable here');
          return _Variable(name);
        }
        _fail(
          '"$name" is not supported: rules can use auth, data, newData, now, '
          'root, variables and literals',
        );
    }
  }

  Never _fail(String message) =>
      throw RulesException('$at: $message in "$text".');
}

enum _Kind { name, string, number, symbol, regex }

class _Token {
  final _Kind kind;
  final String text;
  final Object? value;

  const _Token(this.kind, this.text, [this.value]);
}

final _name = RegExp(r'[A-Za-z_$][A-Za-z0-9_$]*');
final _number = RegExp(r'[0-9]+(\.[0-9]+)?');

const _symbols = [
  // `===` and `!==` are Firebase's too, as `==` and `!=`.
  '===', '!==', '==', '!=', '<=', '>=', '&&', '||', //
  '<', '>', '!', '(', ')', '[', ']', '.', ',', '?', ':', //
  '+', '-', '*', '/', '%',
];

List<_Token> _tokenize(String text, String at) {
  var tokens = <_Token>[];
  var i = 0;
  Never fail(String message) =>
      throw RulesException('$at: $message in "$text".');
  outer:
  while (i < text.length) {
    var c = text[i];
    if (c.trim().isEmpty) {
      i++;
      continue;
    }
    // A regular expression, the argument of `.matches(`.
    if (c == '/' &&
        tokens.length >= 3 &&
        tokens[tokens.length - 1].text == '(' &&
        tokens[tokens.length - 2].text == 'matches' &&
        tokens[tokens.length - 3].text == '.') {
      var j = i + 1;
      var inClass = false;
      while (j < text.length) {
        var d = text[j];
        if (d == r'\') {
          j += 2;
          continue;
        }
        if (d == '[') inClass = true;
        if (d == ']') inClass = false;
        if (d == '/' && !inClass) break;
        j++;
      }
      if (j >= text.length) fail('unterminated regular expression');
      var flags = RegExp('[a-z]*').matchAsPrefix(text, j + 1)![0]!;
      tokens.add(
        _Token(_Kind.regex, text.substring(i, j + 1 + flags.length), (
          text.substring(i + 1, j),
          flags,
        )),
      );
      i = j + 1 + flags.length;
      continue;
    }
    for (var symbol in _symbols) {
      if (text.startsWith(symbol, i)) {
        tokens.add(
          _Token(
            _Kind.symbol,
            symbol.length == 3 ? symbol.substring(0, 2) : symbol,
          ),
        );
        i += symbol.length;
        continue outer;
      }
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
    if (number != null) {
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
