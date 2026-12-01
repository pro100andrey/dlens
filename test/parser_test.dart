import 'package:dlens/dlens.dart';
import 'package:test/test.dart';

void main() {
  group('parser', () {
    test('excludes unnamed extensions and private declarations', () {
      final symbols = parseSourceSymbols('''
extension on String {
  int get hidden => length;
}
extension on _PrivateType {
  void nope() {}
}
extension _HiddenExt on int {
  int get twice => this * 2;
}
extension PublicExt on String {
  int get chars => length;
}
class _Secret {}
''');
      expect(symbols.map((s) => s.name), ['PublicExt']);
      expect(symbols.single.kind, 'extension');
      expect(symbols.single.supertypes, ['String']);
      expect(symbols.single.members, ['int get chars;']);
    });

    test('preserves Dart 3 class and mixin modifiers', () {
      final symbols = parseSourceSymbols('''
sealed class Shape {}
final class Circle extends Shape {}
base class BaseNode {}
interface class Printable {}
mixin class Loggable {}
abstract interface class Service {}
base mixin Validated on BaseNode {}
''');
      final byName = {for (final s in symbols) s.name: s};
      expect(byName['Shape']!.kind, 'sealed class');
      expect(byName['Circle']!.kind, 'final class');
      expect(byName['BaseNode']!.kind, 'base class');
      expect(byName['Printable']!.kind, 'interface class');
      expect(byName['Loggable']!.kind, 'mixin class');
      expect(byName['Service']!.kind, 'abstract interface class');
      expect(byName['Validated']!.kind, 'base mixin');
      expect(byName['Validated']!.supertypes, ['BaseNode']);
    });

    test('parses ClassTypeAlias with supertypes and modifiers', () {
      final symbols = parseSourceSymbols('''
abstract base class MixBase = BaseClass with MixA, MixB implements Iface;
typedef Callback = void Function(int code);
''');
      final byName = {for (final s in symbols) s.name: s};
      expect(byName['MixBase']!.kind, 'abstract base class');
      expect(
        byName['MixBase']!.supertypes,
        ['BaseClass', 'MixA', 'MixB', 'Iface'],
      );
      expect(
        byName['MixBase']!.references,
        containsAll(['BaseClass', 'Iface', 'MixA', 'MixB']),
      );
      expect(byName['Callback']!.kind, 'typedef');
    });

    test('parses EnumDeclaration with withClause, implements, and members', () {
      final longArg = List<int>.generate(20, (i) => i).join(', ');
      final symbols = parseSourceSymbols('''
enum Status with Comparable<Status> implements Printable {
  @Deprecated('old value')
  ready(1),
  failed(2),
  huge([$longArg]);

  const Status(this.code);
  final int code;
  int compareTo(Status other) => code.compareTo(other.code);
}
''');
      final status = symbols.single;
      expect(status.kind, 'enum');
      expect(status.supertypes, ['Comparable', 'Printable']);
      expect(
        status.members.first,
        'values: @deprecated ready(1), failed(2), huge(/* ... */);',
      );
      expect(status.members, contains('const Status(this.code);'));
      expect(status.members, contains('final int code;'));
      expect(status.members, contains('int compareTo(Status other);'));
    });

    test('extension type with named constructor stops header at body {', () {
      final symbols = parseSourceSymbols('''
extension type UserId({required int raw}) implements int {
  bool get isValid => raw > 0;
}
''');
      final userId = symbols.single;
      expect(userId.kind, 'extension type');
      expect(
        userId.header,
        'extension type UserId({required int raw}) implements int',
      );
      expect(userId.supertypes, ['int']);
      expect(userId.members, ['bool get isValid;']);
    });

    test('emits one symbol per public variable in multi-var decls', () {
      final symbols = parseSourceSymbols('''
const alpha = 1, _hidden = 2, beta = 3;
''');
      expect(symbols.map((s) => s.name), ['alpha', 'beta']);
      expect(symbols[0].kind, 'constant');
      expect(symbols[0].header, 'const alpha = 1;');
      expect(symbols[1].header, 'const beta = 3;');
    });

    test('truncates overly long initializers while keeping short ones', () {
      final longList = List<int>.generate(40, (i) => i).join(', ');
      final symbols = parseSourceSymbols('''
const shortVal = 0x1;
const List<int> bigTable = [$longList];
class Holder {
  static const List<int> innerBig = [$longList];
}
''');
      final byName = {for (final s in symbols) s.name: s};
      expect(byName['shortVal']!.header, 'const shortVal = 0x1;');
      expect(
        byName['bigTable']!.header,
        'const List<int> bigTable = /* ... */;',
      );
      expect(
        byName['Holder']!.members,
        ['static const List<int> innerBig = /* ... */;'],
      );
    });

    test(
      'extracts doc summaries and deprecation without leaking into code',
      () {
        final symbols = parseSourceSymbols('''
/// {@template old_const_tpl}
/// {@tool snippet}
/// final ignored = 1;
/// {@end-tool}
/// First line of docs.
/// Continues the summary paragraph.
/// {@endtemplate}
///
/// Second paragraph ignored.
@core.Deprecated('use ' 'NewThing instead')
const int oldConst = 42;

/// @nodoc
/// Hidden docs.
@core.deprecated
class Legacy {
  @Deprecated(r\'\'\'old
  ctor\'\'\')
  Legacy();
}
''');
        final byName = {for (final s in symbols) s.name: s};
        final oldConst = byName['oldConst']!;
        expect(oldConst.header, 'const int oldConst = 42;');
        expect(
          oldConst.doc,
          'First line of docs. Continues the summary paragraph.',
        );
        expect(oldConst.deprecated, 'use NewThing instead');

        final legacy = byName['Legacy']!;
        expect(legacy.doc, isNull);
        expect(legacy.deprecated, '');
        expect(legacy.members, ['@deprecated Legacy();']);
      },
    );

    test(
      'strips inline comments cleanly even inside string interpolations',
      () {
        final symbols = parseSourceSymbols(r'''
class Config {
  const Config({
    this.url = 'https://example.com//keep', // trailing comment
    this.expr = '${tag('a')} // keep', /* block /* nested */ comment */
    this.retries = 3,
  });

  factory Config.fromDefault() = _DefaultConfig;
}
''');
        final cfg = symbols.single;
        expect(
          cfg.members.first,
          "const Config({ this.url = 'https://example.com//keep', "
          r"this.expr = '${tag('a')} // keep', this.retries = 3, });",
        );
        expect(cfg.members[1], 'factory Config.fromDefault();');
        expect(cfg.members[1], isNot(contains('_DefaultConfig')));
      },
    );

    test('suppresses type parameters, private members, initializers, '
        'defaults, and ambiguous prefixes', () {
      final symbols = parseSourceSymbols('''
import 'package:alpha/alpha.dart' as a;
import 'package:beta/beta.dart' as b;

class State {}
class Key {}
class SecretArg {}
class DefaultVal {}
class Bound {}

/// Mentions [NotReferenced] in docs.
@a.Meta(NotReferenced)
class Bloc<Event, State extends Bound> {
  Bloc(PublicParam p, {Key? key = const Key()})
      : _secret = SecretArg();

  final SecretArg _privateField = SecretArg();
  a.Token field = a.Token();
  a.Shared both = a.Shared();
  b.Shared bothTwo = b.Shared();

  R map<R>(Event event, Box<a.Token> box) {
    final InsideBody = 1;
    throw UnimplementedError();
  }

  void afterMethod(R shouldBeCollectedIfPublic) {}

  SecretArg _privateHelper(DefaultVal v) => SecretArg();
}

typedef Transform<In, Out> = Out Function<Extra>(In input, Extra e);
''');
      final byName = {for (final s in symbols) s.name: s};
      final bloc = byName['Bloc']!;
      expect(bloc.importedPackages, ['alpha', 'beta']);
      expect(
        bloc.references,
        containsAll(['Bound', 'Box', 'PublicParam', 'R', 'Shared', 'Token']),
      );
      // Event and State are declared type parameters on Bloc -> suppressed.
      expect(bloc.references, isNot(contains('Event')));
      expect(bloc.references, isNot(contains('State')));
      // Private members, initializers, default values, and bodies excluded.
      expect(bloc.references, isNot(contains('SecretArg')));
      expect(bloc.references, isNot(contains('DefaultVal')));
      expect(bloc.references, isNot(contains('NotReferenced')));
      expect(bloc.references, isNot(contains('InsideBody')));
      // `R` was method-scoped on `map<R>`, so `afterMethod(R ...)` keeps `R`.
      expect(bloc.references, contains('R'));
      // `Token` maps cleanly to `alpha`; `Shared` collided between `a` & `b`.
      expect(bloc.prefixedTargets, {'Token': 'alpha'});

      final transform = byName['Transform']!;
      expect(transform.references, isEmpty);
    });

    test(
      'scopes function-typed formal parameter type params to that parameter',
      () {
        final symbols = parseSourceSymbols('''
class RealClass {}

class Runner {
  void run(void Function<RealClass>(RealClass item) cb, RealClass real) {}
}
''');
        final byName = {for (final s in symbols) s.name: s};
        final runner = byName['Runner']!;
        expect(runner.references, contains('RealClass'));
      },
    );

    test('compacts long docs on sentence then word boundaries and strips '
        'inject-html/image', () {
      final longTail = List<String>.filled(22, 'extra').join(' ');
      final symbols = parseSourceSymbols('''
/// {@image https://example.com/diagram.png}
/// {@inject-html}
/// <div class="warning">Ignored markup</div>
/// {@end-inject-html}
/// Handles [Foo.bar] and `a.b` (e.g. cached entries) safely across isolates.
/// Second sentence pushes this paragraph far past the budget $longTail.
class DocSample {}

/// Processes $longTail ${List<String>.filled(15, 'items').join(' ')} cleanly.
class SingleLongSentence {}
''');
      final byName = {for (final s in symbols) s.name: s};
      expect(
        byName['DocSample']!.doc,
        'Handles [Foo.bar] and `a.b` (e.g. cached entries) safely across '
        'isolates.',
      );
      final singleDoc = byName['SingleLongSentence']!.doc!;
      expect(singleDoc.length, lessThanOrEqualTo(160));
      expect(singleDoc, endsWith('...'));
      expect(singleDoc, isNot(endsWith(' ...')));
    });
  });
}
