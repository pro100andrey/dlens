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

    test(
      'handles prefixed dart:* imports, conditional imports, top-level macros, '
      '{@nodoc}, @docImport, @Deprecated.*, @internal/@visibleForTesting, '
      'emoji truncation, and private primary constructors',
      () {
        final emojiTail = List<String>.filled(85, '🚀').join();
        final symbols = parseSourceSymbols('''
/// {@template lib_tpl}
/// Shared summary from library directive.
/// {@endtemplate}
library;

import 'dart:ui' as ui;
import 'stub.dart' if (dart.library.io) 'package:io_pkg/io_pkg.dart';

/// {@macro lib_tpl}
class MacroTarget {}

/// {@nodoc}
/// Secret internal note that must stay hidden.
class HiddenDoc {}

/// @docImport 'dart:async';
///
/// Visible summary after docImport.
class WithDocImport {}

/// $emojiTail
class EmojiDoc {}

@Deprecated.implement('Do not implement outside package')
class ActiveImplementable {}

@internal
class InternalApi {
  @visibleForTesting
  void resetForTests() {}
}

class CustomTag {
  const CustomTag.internal();
  const CustomTag.visibleForTesting();
  const CustomTag.deprecated();
}

@CustomTag.internal()
@CustomTag.visibleForTesting()
@CustomTag.deprecated()
class CustomAnnotated {}

class Image {}

class Avatar {
  ui.Image? raw;
}

class Secret {}
class PublicField {}

class Singleton._(Secret secretArg, final PublicField field) {}
''');
        final byName = {for (final s in symbols) s.name: s};
        expect(
          byName['MacroTarget']!.doc,
          'Shared summary from library directive.',
        );
        expect(byName['HiddenDoc']!.doc, isNull);
        expect(
          byName['WithDocImport']!.doc,
          'Visible summary after docImport.',
        );
        expect(byName['ActiveImplementable']!.deprecated, isNull);
        expect(byName['InternalApi']!.header, startsWith('@internal '));
        expect(
          byName['InternalApi']!.members,
          contains('@visibleForTesting void resetForTests();'),
        );
        expect(byName['CustomAnnotated']!.deprecated, isNull);
        expect(byName['CustomAnnotated']!.header, 'class CustomAnnotated');
        // Emoji truncation must never leave a dangling UTF-16 high surrogate.
        final emojiDoc = byName['EmojiDoc']!.doc!;
        expect(emojiDoc, endsWith('...'));
        final prefix = emojiDoc.substring(0, emojiDoc.length - 3);
        expect(
          prefix.codeUnitAt(prefix.length - 1) & 0xFC00,
          isNot(0xD800),
        );

        // Conditional import package recorded; dart:ui prefix suppresses false
        // link to local Image.
        expect(byName['Avatar']!.importedPackages, contains('io_pkg'));
        final graph = {for (final s in symbols) 'fixture.${s.name}': s};
        linkEdges(graph);
        expect(graph['fixture.Avatar']!.uses, isEmpty);

        // Private primary constructor does not leak Secret into references,
        // while keeping public declaring field PublicField.
        expect(byName['Singleton']!.references, isNot(contains('Secret')));
        expect(byName['Singleton']!.references, contains('PublicField'));
      },
    );
  });
}
