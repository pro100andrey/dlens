import 'dart:convert';
import 'dart:io';

import 'package:dlens/dlens.dart';
import 'package:test/test.dart';

void main() {
  group('query & render', () {
    ApiSymbol sym(
      String name, {
      String package = 'alpha',
      String kind = 'class',
      List<String>? entries,
      List<String> members = const [],
      List<String> supertypes = const [],
      List<String> references = const [],
      String? doc,
      String? deprecated,
    }) => ApiSymbol(
      name: name,
      kind: kind,
      package: package,
      entries: entries ?? ['package:$package/$package.dart'],
      path: '/tmp/$package.dart',
      line: 10,
      header: '$kind $name',
      members: members,
      supertypes: supertypes,
      references: references,
      doc: doc,
      deprecated: deprecated,
    );

    Map<String, ApiSymbol> sampleGraph() {
      final nodes = {
        'alpha.Widget': sym(
          'Widget',
          kind: 'abstract class',
          doc: 'Base widget node.',
        ),
        'alpha.LeafWidget': sym(
          'LeafWidget',
          supertypes: ['Widget'],
          members: ['void dispose();'],
          references: ['Widget', 'BuildContext'],
        ),
        'alpha.DeepWidget': sym(
          'DeepWidget',
          supertypes: ['LeafWidget'],
          references: ['LeafWidget', 'BuildContext'],
          deprecated: 'Use FreshWidget instead',
        ),
        'alpha.BuildContext': sym('BuildContext'),
        'alpha.MyCustomError': sym(
          'MyCustomError',
          supertypes: ['Exception'],
        ),
        'alpha.SpecificError': sym(
          'SpecificError',
          supertypes: ['MyCustomError'],
        ),
      };
      linkEdges(nodes);
      return nodes;
    }

    test('supports member:, barrel:, extends:, uses:, and usedby: filters', () {
      final graph = sampleGraph();

      final byMember = searchGraph(graph, 'member:dispose');
      expect(byMember.map((s) => s.name), ['LeafWidget']);

      final byExtends = searchGraph(graph, 'extends:Widget');
      expect(
        byExtends.map((s) => s.name),
        ['DeepWidget', 'LeafWidget'],
      );

      // External supertype (Exception) still expands transitive descendants.
      final byExternal = searchGraph(graph, 'extends:Exception');
      expect(
        byExternal.map((s) => s.name),
        ['MyCustomError', 'SpecificError'],
      );

      final byUses = searchGraph(graph, 'uses:alpha.BuildContext');
      expect(
        byUses.map((s) => s.name),
        ['DeepWidget', 'LeafWidget'],
      );

      final byUsedBy = searchGraph(graph, 'usedby:alpha.DeepWidget');
      expect(
        byUsedBy.map((s) => s.name),
        ['BuildContext', 'LeafWidget'],
      );

      final byBarrel = searchGraph(graph, 'barrel:alpha.dart pkg:=alpha');
      expect(byBarrel.length, 6);
    });

    test('keeps "search" as a term and supports --flag=value and '
        'deprecation flags', () {
      final parsedSearchTerm = parseSearchArgs([
        'search',
        '--limit=5',
        '--edges=3',
      ]);
      expect(parsedSearchTerm.query, 'search');
      expect(parsedSearchTerm.options.cardLimit, 5);
      expect(parsedSearchTerm.options.edgeLimit, 3);

      // Invalid --limit value does not leak into free-text query terms.
      final badLimit = parseSearchArgs(['--limit', 'abc', 'Widget']);
      expect(badLimit.flagError, contains('--limit'));
      expect(badLimit.query, 'widget');

      final graph = sampleGraph();
      // Leading/trailing whitespace is ignored in searchGraph.
      expect(
        searchGraph(graph, '  LeafWidget  ').map((s) => s.name),
        searchGraph(graph, 'LeafWidget').map((s) => s.name),
      );
      final noDep = searchGraph(graph, 'Widget --no-deprecated');
      expect(noDep.map((s) => s.name), isNot(contains('DeepWidget')));

      final depOnly = searchGraph(graph, '--deprecated-only');
      expect(depOnly.map((s) => s.name), ['DeepWidget']);
    });

    test('usedby: respects package disambiguation on colliding names', () {
      final nodes = {
        'a.Target': sym('Target', package: 'a'),
        'b.Target': sym('Target', package: 'b'),
        'c.User': ApiSymbol(
          name: 'User',
          kind: 'class',
          package: 'c',
          entries: const ['package:c/c.dart'],
          path: '/tmp/c.dart',
          line: 1,
          header: 'class User',
          members: const [],
          supertypes: const [],
          references: const ['Target'],
          prefixedTargets: const {'Target': 'a'},
        ),
      };
      linkEdges(nodes);
      final used = searchGraph(nodes, 'usedby:c.User');
      expect(used.map((s) => '${s.package}.${s.name}'), ['a.Target']);
    });

    test('ranks exact > prefix > camelCase boundary > substring & penalizes '
        'deprecated', () {
      final nodes = {
        'p.Widget': sym('Widget', package: 'p'),
        'p.WidgetState': sym('WidgetState', package: 'p'),
        'p.OldWidgetState': sym(
          'OldWidgetState',
          package: 'p',
          deprecated: 'old',
        ),
        'p.StatefulWidget': sym('StatefulWidget', package: 'p'),
        'p.Mywidgetizer': sym('Mywidgetizer', package: 'p'),
      };
      linkEdges(nodes);
      final ranked = searchGraph(nodes, 'widget').map((s) => s.name).toList();
      expect(ranked.first, 'Widget');
      expect(ranked[1], 'WidgetState');
      expect(
        ranked.indexOf('StatefulWidget'),
        lessThan(ranked.indexOf('Mywidgetizer')),
      );
      expect(ranked.last, 'OldWidgetState');
    });

    test('reports invalid flags and empty filter values as errors', () {
      final dangling = parseSearchArgs(['Key', '--limit']);
      expect(dangling.flagError, contains('--limit'));

      final badEq = parseSearchArgs(['--edges=0']);
      expect(badEq.flagError, contains('--edges'));

      final emptyFilter = parseSearchArgs(['pkg:']);
      expect(emptyFilter.flagError, contains('pkg:'));

      final emptyExact = parseSearchArgs(['pkg:=']);
      expect(emptyExact.flagError, contains('pkg:'));

      final bogus = parseSearchArgs(['--bogus', 'Key']);
      expect(bogus.flagError, contains('unknown flag'));
      expect(searchReport(const {}, bogus), startsWith('error: unknown flag'));
    });

    test(
      'suggests 3-char & near-miss names and renders --docs, [DEPRECATED], '
      'uses, --json',
      () {
        final graph = sampleGraph();

        final miss = searchReport(graph, parseSearchArgs(['LeafWidgt']));
        expect(miss, contains('No symbols matched'));
        expect(miss, contains('Did you mean: LeafWidget'));

        final shortNodes = [sym('Key'), sym('Set')];
        expect(suggestions(shortNodes, ['kye']), ['Key']);

        final report = searchReport(
          graph,
          parseSearchArgs(['DeepWidget', '--docs']),
        );
        expect(
          report,
          contains('## DeepWidget — class in package:alpha [DEPRECATED]'),
        );
        expect(report, contains('- deprecated: Use FreshWidget instead'));
        expect(report, contains('- uses: BuildContext, LeafWidget'));

        final widgetReport = searchReport(
          graph,
          parseSearchArgs(['Widget', '--docs', '--limit', '1']),
        );
        expect(widgetReport, contains('- doc: Base widget node.'));

        final jsonOut = searchReport(
          graph,
          parseSearchArgs(['LeafWidget', '--json']),
        );
        final decoded = jsonDecode(jsonOut)! as Map<String, Object?>;
        expect(decoded['total'], 3);
        expect(decoded['shown'], 3);
        expect(decoded['truncated'], isFalse);
        final matches = decoded['matches']! as List<Object?>;
        final first = matches.first! as Map<String, Object?>;
        expect(first['name'], 'LeafWidget');
        expect(first['uses'], ['BuildContext', 'Widget']);
      },
    );

    test('showReport resolves multi-target, pkg.Symbol, and missing hints', () {
      final graph = sampleGraph();
      final md = showReport(
        graph,
        ['alpha.Widget', 'LeafWidgt', 'BuildContext'],
        options: const SearchOptions(showDocs: true),
      );
      expect(md, contains('## Widget — abstract class in package:alpha'));
      expect(md, contains('- doc: Base widget node.'));
      expect(md, contains('## BuildContext — class in package:alpha'));
      expect(md, contains('class BuildContext {}'));
      expect(
        md,
        contains('No symbol matched "LeafWidgt". Did you mean: LeafWidget?'),
      );

      final jsonStr = showReport(
        graph,
        ['Widget', 'MissingSym'],
        options: const SearchOptions(asJson: true),
      );
      final decoded = jsonDecode(jsonStr)! as Map<String, Object?>;
      expect((decoded['matches']! as List<Object?>).length, 1);
      expect((decoded['missing']! as List<Object?>).length, 1);
    });

    test('caps long tails and hub edge lines cleanly', () {
      final many = <String, ApiSymbol>{
        for (var i = 0; i < 80; i++)
          'tiny.Item$i': sym('Item$i', package: 'tiny'),
      };
      final report = searchReport(many, parseSearchArgs(['pkg:tiny']));
      expect(report, contains('### Other matches'));
      expect(report, contains('- ... and 30 more'));

      final hub = sym('Hub');
      hub.usedBy.addAll([for (var i = 0; i < 20; i++) 'User$i']);
      final hubReport = searchReport(
        {'alpha.Hub': hub},
        parseSearchArgs(['Hub', '--edges', '3']),
      );
      expect(hubReport, contains('- used by: 20 total, showing 3:'));
    });

    test('renders compactGraph canonical kind ordering and treeReport', () {
      final nodes = {
        'alpha.zFn': sym('zFn', kind: 'function'),
        'alpha.Widget': sym('Widget', kind: 'abstract class'),
        'alpha.LeafWidget': sym(
          'LeafWidget',
          supertypes: ['Widget'],
        ),
        'alpha.DeepWidget': sym(
          'DeepWidget',
          supertypes: ['LeafWidget'],
        ),
      };
      linkEdges(nodes);
      final result = GraphResult(
        symbols: nodes,
        packages: const ['alpha', 'empty_pkg', 'missing_pkg'],
        missingPackages: const ['missing_pkg'],
      );
      final mapMd = compactGraph(result);
      expect(mapMd, contains('## package:alpha'));
      expect(
        mapMd.indexOf('- abstract class:'),
        lessThan(mapMd.indexOf('- function:')),
      );
      expect(mapMd, contains('## package:empty_pkg'));
      expect(mapMd, contains('no public Dart API surface'));
      expect(mapMd, contains('## package:missing_pkg'));
      expect(mapMd, contains('missing from package_config.json'));

      final tree = treeReport(nodes, 'LeafWidget');
      expect(tree, contains('## LeafWidget'));
      expect(tree, contains('- supertypes:'));
      expect(tree, contains('  - Widget'));
      expect(tree, contains('- subtypes:'));
      expect(tree, contains('  - DeepWidget'));

      // excludeDeprecated filters deprecated nodes in both Markdown and JSON.
      final withDep = {
        ...nodes,
        'alpha.OldApi': sym('OldApi', deprecated: 'use Widget'),
      };
      final depResult = GraphResult(
        symbols: withDep,
        packages: const ['alpha'],
        missingPackages: const [],
      );
      final filteredMd = compactGraph(depResult, excludeDeprecated: true);
      expect(filteredMd, isNot(contains('OldApi')));
      final filteredJson =
          jsonDecode(
                compactGraph(depResult, asJson: true, excludeDeprecated: true),
              )!
              as Map<String, Object?>;
      expect(filteredJson['symbolCount'], 4);
    });

    test('renders compactGraph summary in Markdown and JSON', () {
      final nodes = {
        'alpha.SealedA': sym(
          'SealedA',
          kind: 'sealed class',
          entries: [
            'package:alpha/alpha.dart',
            'package:alpha/b1.dart',
            'package:alpha/b2.dart',
            'package:alpha/b3.dart',
            'package:umbrella/umbrella.dart',
          ],
        ),
        'alpha.MixA': sym('MixA', kind: 'mixin'),
        'alpha.EnumA': sym('EnumA', kind: 'enum'),
        'alpha.FnA': sym('FnA', kind: 'function'),
        'alpha.GetA': sym('GetA', kind: 'getter'),
        'alpha.ConstA': sym('ConstA', kind: 'constant'),
        'alpha.OldApi': sym('OldApi', deprecated: 'old'),
      };
      linkEdges(nodes);
      final result = GraphResult(
        symbols: nodes,
        packages: const ['alpha', 'umbrella', 'empty_pkg', 'missing_pkg'],
        missingPackages: const ['missing_pkg'],
      );

      final md = compactGraph(result, summary: true, excludeDeprecated: true);
      expect(md, contains('# Compact API summary'));
      expect(md, contains('Total: 6 symbol(s) across 4 package(s).'));
      expect(md, contains('**package:alpha** — 6 symbol(s), 4 barrel(s)'));
      expect(md, contains('+1 more'));
      expect(md, contains('+1 other'));
      expect(
        md,
        contains(
          '**package:umbrella** — 0 own symbols, re-exports 1 (alpha: 1)',
        ),
      );
      expect(md, contains('**package:empty_pkg** — 0 symbols'));
      expect(
        md,
        contains('**package:missing_pkg** — missing from package_config.json'),
      );

      final decoded =
          jsonDecode(
                compactGraph(
                  result,
                  asJson: true,
                  summary: true,
                  excludeDeprecated: true,
                ),
              )!
              as Map<String, Object?>;
      expect(decoded['summary'], isTrue);
      expect(decoded['symbolCount'], 6);
      expect(decoded['packageCount'], 4);
      final pkgs = decoded['packages']! as Map<String, Object?>;

      final alpha = pkgs['alpha']! as Map<String, Object?>;
      expect(alpha['status'], 'ok');
      expect(alpha['symbolCount'], 6);
      expect(alpha['barrelCount'], 4);
      expect(alpha['barrelsTruncated'], isTrue);
      expect((alpha['barrels']! as List<Object?>).length, 3);
      expect((alpha['kindCounts']! as Map<String, Object?>).length, 6);

      final umbrella = pkgs['umbrella']! as Map<String, Object?>;
      expect(umbrella['status'], 'reexport');
      expect(umbrella['symbolCount'], 0);
      expect(umbrella['reexportCounts'], {'alpha': 1});

      final empty = pkgs['empty_pkg']! as Map<String, Object?>;
      expect(empty['status'], 'empty');
      expect(empty['symbolCount'], 0);

      final missing = pkgs['missing_pkg']! as Map<String, Object?>;
      expect(missing['status'], 'missing');
      expect(missing.containsKey('symbolCount'), isFalse);
    });

    test(
      'extracts lazy --member-docs for classes, macros, @nodoc, and enums',
      () {
        final tmp = Directory.systemTemp.createTempSync('dlens_member_docs_');
        try {
          final filePath = '${tmp.path}/widgets.dart';
          const source = '''
/// {@template shared_reset}
/// Resets internal state back to defaults.
/// {@endtemplate}
const int sharedTemplateHolder = 0;

/// Paints custom visuals onto a canvas.
class Painter {
  /// Creates a painter with [color].
  const Painter(this.color);

  /// Active foreground color.
  final int color;

  /// Returns `true` when [color] is non-zero.
  bool get hasColor => color != 0;

  /// Updates the active foreground color.
  set targetColor(int value) {}

  /// Paints onto a canvas. Extra detail ignored if too long.
  void paint() {}

  /// {@macro shared_reset}
  void reset() {}

  /// @nodoc
  void internalHook() {}

  void undocumented() {}
}

/// Lifecycle phase of a job.
enum Phase {
  /// Waiting in queue.
  idle,

  /// @nodoc
  hidden,

  /// Actively running.
  running;

  /// Whether work has started.
  bool get isActive => this == Phase.running;
}
''';
          File(filePath).writeAsStringSync(source);
          final parsed = parseSourceSymbols(
            source,
            package: 'sample',
            entry: 'package:sample/sample.dart',
            path: filePath,
          );
          final graph = {
            for (final s in parsed) '${s.package}.${s.name}': s,
          };
          linkEdges(graph);

          // `show --member-docs` reads disk sources and includes top doc.
          final showMd = showReport(
            graph,
            const ['Painter', 'Phase', 'sharedTemplateHolder'],
            options: const SearchOptions(showMemberDocs: true),
          );
          expect(
            showMd,
            contains('- doc: Paints custom visuals onto a canvas.'),
          );
          expect(showMd, contains('  /// Creates a painter with [color].'));
          expect(showMd, contains('  /// Active foreground color.'));
          expect(
            showMd,
            contains('  /// Returns `true` when [color] is non-zero.'),
          );
          expect(
            showMd,
            contains('  /// Updates the active foreground color.'),
          );
          expect(
            showMd,
            contains('  /// Resets internal state back to defaults.'),
          );
          expect(showMd, isNot(contains('/// Hidden')));
          expect(showMd, contains('  /// idle: Waiting in queue.'));
          expect(showMd, contains('  /// running: Actively running.'));
          expect(showMd, isNot(contains('/// hidden:')));
          expect(showMd, contains('  /// Whether work has started.'));

          // JSON output with --member-docs includes sparse memberDocs and
          // enumValueDocs.
          final showJson = showReport(
            graph,
            const ['Painter', 'Phase', 'sharedTemplateHolder'],
            options: const SearchOptions(showMemberDocs: true, asJson: true),
          );
          final decodedShow = jsonDecode(showJson)! as Map<String, Object?>;
          final matches = decodedShow['matches']! as List<Object?>;
          final painterJson = matches[0]! as Map<String, Object?>;
          expect(painterJson['doc'], 'Paints custom visuals onto a canvas.');
          final memberDocs = painterJson['memberDocs']! as Map<String, Object?>;
          expect(
            memberDocs['void reset();'],
            'Resets internal state back to defaults.',
          );
          expect(memberDocs.containsKey('void undocumented();'), isFalse);
          expect(memberDocs.containsKey('void internalHook();'), isFalse);

          final phaseJson = matches[1]! as Map<String, Object?>;
          expect(phaseJson['enumValueDocs'], {
            'idle': 'Waiting in queue.',
            'running': 'Actively running.',
          });
          expect(phaseJson['memberDocs'], {
            'bool get isActive;': 'Whether work has started.',
          });

          // Symbol without members has no `memberDocs` key.
          final constJson = matches[2]! as Map<String, Object?>;
          expect(constJson.containsKey('memberDocs'), isFalse);

          // Without --member-docs, JSON omits memberDocs/enumValueDocs.
          final plainJson =
              jsonDecode(
                    showReport(
                      graph,
                      const ['Painter'],
                      options: const SearchOptions(asJson: true),
                    ),
                  )!
                  as Map<String, Object?>;
          final plainPainter =
              (plainJson['matches']! as List<Object?>).single!
                  as Map<String, Object?>;
          expect(plainPainter.containsKey('memberDocs'), isFalse);

          // `searchReport` supports `--member-docs` and `sourceOverrides`.
          final searchMd = searchReport(
            graph,
            parseSearchArgs(['Painter', '--member-docs']),
            sourceOverrides: {
              filePath: source.replaceFirst(
                'Active foreground color.',
                'Overridden color doc.',
              ),
            },
          );
          expect(searchMd, contains('  /// Overridden color doc.'));
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );

    test(
      'slices large >64KiB files for --member-docs and falls back when shifted',
      () {
        final padding = StringBuffer();
        for (var i = 0; i < 650; i++) {
          padding.writeln('''
/// Padding class $i for size threshold testing.
class _Pad$i {
  int get item => $i;
  String text() => 'a{b}c';
}
''');
        }
        final largeSource =
            '''
/// {@template remote_macro}
/// Expanded from an external template in the same >64KiB file.
/// {@endtemplate}
const int templateHolder = 1;

$padding
/// Target widget extracted via single-declaration slice.
class SlicedTarget {
  /// Constructs with [text].
  const SlicedTarget(this.text);

  /// Handles raw strings, escapes, nested comments, and `\${braces}`.
  final String text;

  /// {@macro remote_macro}
  String render({String raw = r'raw } { "ok"'}) {
    /* outer /* inner } comment */ still comment */
    final nested = 'escaped \\' } \${1 + 2} end';
    return '\$raw\$nested';
  }
}
''';
        expect(largeSource.length, greaterThan(64 * 1024));
        const fakePath = '/tmp/large_synthetic.dart';
        final parsed = parseSourceSymbols(
          largeSource,
          package: 'big',
          entry: 'package:big/big.dart',
          path: fakePath,
        );
        final graph = {
          for (final s in parsed) '${s.package}.${s.name}': s,
        };
        linkEdges(graph);

        final docs = extractMemberDocs(
          [graph['big.SlicedTarget']!],
          sourceOverrides: {fakePath: largeSource},
        );
        final targetDocs = docs[graph['big.SlicedTarget']!]!;
        expect(
          targetDocs.bySignature['const SlicedTarget(this.text);'],
          'Constructs with [text].',
        );
        expect(
          targetDocs.bySignature['final String text;'],
          r'Handles raw strings, escapes, nested comments, and `${braces}`.',
        );
        expect(
          targetDocs
              .bySignature['String render({String raw = r\'raw } { "ok"\'});'],
          'Expanded from an external template in the same >64KiB file.',
        );

        // Shifted source (line mismatch) safely falls back to full-file parse.
        final shiftedSource = '\n\n\n$largeSource';
        final shiftedDocs = extractMemberDocs(
          [graph['big.SlicedTarget']!],
          sourceOverrides: {fakePath: shiftedSource},
        );
        expect(
          shiftedDocs[graph['big.SlicedTarget']!]!
              .bySignature['const SlicedTarget(this.text);'],
          'Constructs with [text].',
        );

        // ASCII & Unicode case-insensitive search work without allocations.
        final uniGraph = {
          'u.ПриветКласс': sym(
            'ПриветКласс',
            package: 'u',
            members: const ['void executeTask();'],
          ),
        };
        expect(
          searchGraph(uniGraph, 'executetask').map((s) => s.name),
          ['ПриветКласс'],
        );
        expect(
          searchGraph(uniGraph, 'приветкласс').map((s) => s.name),
          ['ПриветКласс'],
        );
      },
    );

    test(
      'member_docs handles >64KiB primary constructors, extension types, '
      'mixins, extensions, and multiline annotations without truncation',
      () {
        final padding = StringBuffer();
        for (var i = 0; i < 1600; i++) {
          padding.writeln('''
class _PadM$i {
  String s = """
(
""";
}
''');
        }
        final large =
            '''
$padding
@Deprecated(
  'See replacement :-)',
)
class Config({required String host}) {
  /// Connects to the configured host.
  void connect() {}
}

extension type UserId({required int raw}) implements int {
  /// Whether the ID is positive.
  bool get isValid => raw > 0;
}

mixin Loggable {
  /// Writes a structured log line.
  void log(String message) {}
}

extension PointExt on ({double x, double y}) {
  /// Euclidean norm.
  double get norm => 0;
}
''';
        expect(large.length, greaterThan(64 * 1024));
        const fakePath = '/tmp/large_kinds.dart';
        final parsed = parseSourceSymbols(
          large,
          package: 'k',
          entry: 'package:k/k.dart',
          path: fakePath,
        );
        final byName = {for (final s in parsed) s.name: s};
        final docs = extractMemberDocs(
          [
            byName['Config']!,
            byName['UserId']!,
            byName['Loggable']!,
            byName['PointExt']!,
          ],
          sourceOverrides: {fakePath: large},
        );
        expect(
          docs[byName['Config']!]!.bySignature['void connect();'],
          'Connects to the configured host.',
        );
        expect(
          docs[byName['UserId']!]!.bySignature['bool get isValid;'],
          'Whether the ID is positive.',
        );
        expect(
          docs[byName['Loggable']!]!.bySignature['void log(String message);'],
          'Writes a structured log line.',
        );
        expect(
          docs[byName['PointExt']!]!.bySignature['double get norm;'],
          'Euclidean norm.',
        );
      },
    );

    test(
      'query/render covers --member-docs search, uses: umbrella & bare, '
      'flag errors, Unicode boundary safety, filtered suggestions, '
      'no-deprecated hierarchy, summary backticks, tree JSON, and cache text',
      () {
        final innerShared = sym(
          'Shared',
          package: 'inner',
          entries: const [
            'package:inner/inner.dart',
            'package:umbrella/umbrella.dart',
          ],
        );
        final consumer = ApiSymbol(
          name: 'Consumer',
          kind: 'class',
          package: 'app',
          entries: const ['package:app/app.dart'],
          path: '/tmp/app.dart',
          line: 1,
          header: 'class Consumer',
          members: const [],
          supertypes: const [],
          references: const ['Shared', 'Future'],
          importedPackages: const ['umbrella'],
          doc: 'Orchestrates canvas rendering pipelines.',
        );
        final base = sym('ActiveBase', package: 'app');
        final deprecatedChild = sym(
          'OldChild',
          package: 'app',
          supertypes: const ['ActiveBase'],
          deprecated: 'Removed soon',
        );
        final unicodeNode = sym('İü', package: 'u');
        final cyrBoundary = sym('ПриветКласс', package: 'u');
        final cyrSub = sym('абвклассг', package: 'u');
        final underscoreNode = sym('my_widget', package: 'u');
        final flatNode = sym('mywidgetizer', package: 'u');
        final graph = {
          'inner.Shared': innerShared,
          'app.Consumer': consumer,
          'app.ActiveBase': base,
          'app.OldChild': deprecatedChild,
          'u.İü': unicodeNode,
          'u.ПриветКласс': cyrBoundary,
          'u.абвклассг': cyrSub,
          'u.my_widget': underscoreNode,
          'u.mywidgetizer': flatNode,
        };
        linkEdges(graph);

        // --member-docs implies doc search just like --docs.
        expect(
          searchGraph(graph, 'canvas --member-docs').map((s) => s.name),
          ['Consumer'],
        );
        // Qualified uses: matches re-exporting umbrella package; bare uses:
        // matches unindexed SDK type Future.
        expect(
          searchGraph(graph, 'uses:umbrella.Shared').map((s) => s.name),
          ['Consumer'],
        );
        expect(
          searchGraph(graph, 'uses:Future').map((s) => s.name),
          ['Consumer'],
        );
        // Invalid filter returns empty rather than full graph.
        expect(searchGraph(graph, 'pkg:'), isEmpty);
        expect(
          parseSearchArgs(
            const ['--no-deprecated', '--deprecated-only'],
          ).flagError,
          contains('cannot combine'),
        );
        // Unicode İ (.toLowerCase() case folding) does not throw RangeError,
        // matches in multi-term contains search, and Cyrillic camelCase +
        // underscore boundary rank above substring.
        expect(searchGraph(graph, 'ü').map((s) => s.name), ['İü']);
        expect(searchGraph(graph, 'İ ü').map((s) => s.name), ['İü']);
        expect(
          searchGraph(graph, 'класс').map((s) => s.name).first,
          'ПриветКласс',
        );
        expect(
          searchGraph(graph, 'widget').map((s) => s.name).first,
          'my_widget',
        );

        // Filtered suggestions do not suggest an excluded deprecated symbol.
        final showExcluded = showReport(
          graph,
          const ['OldChild'],
          options: const SearchOptions(excludeDeprecated: true),
        );
        expect(showExcluded, isNot(contains('Did you mean: OldChild')));

        // compactGraph(..., excludeDeprecated: true) omits deprecated subtypes
        // from hierarchy; summary output closes all inline backticks cleanly.
        final result = GraphResult(
          symbols: graph,
          packages: const ['app', 'inner'],
          missingPackages: const [],
        );
        final mapNoDep = compactGraph(result, excludeDeprecated: true);
        expect(mapNoDep, isNot(contains('OldChild')));
        final summaryMd = compactGraph(result, summary: true);
        expect(
          summaryMd,
          contains('`dlens search "<Keyword>" [pkg:<pkg>]`.'),
        );

        // treeReport JSON (found + missing) and cycle guard.
        final treeFound =
            jsonDecode(treeReport(graph, 'ActiveBase', asJson: true))!
                as Map<String, Object?>;
        expect(treeFound['target'], 'ActiveBase');
        expect((treeFound['roots']! as List<Object?>).length, 1);

        final treeMiss =
            jsonDecode(treeReport(graph, 'ActiveBas', asJson: true))!
                as Map<String, Object?>;
        expect(treeMiss['roots'], isEmpty);
        expect(treeMiss['suggestions'], contains('ActiveBase'));
        final treeScopedMiss =
            jsonDecode(
                  treeReport(
                    graph,
                    'ActiveBas',
                    pkgs: const ['=inner'],
                    asJson: true,
                  ),
                )!
                as Map<String, Object?>;
        expect(treeScopedMiss['suggestions'], isEmpty);

        final cycA = sym('CycA', package: 'c', supertypes: const ['CycB']);
        final cycB = sym('CycB', package: 'c', supertypes: const ['CycA']);
        final cycGraph = {'c.CycA': cycA, 'c.CycB': cycB};
        linkEdges(cycGraph);
        expect(treeReport(cycGraph, 'CycA'), contains('(cycle)'));

        // Plain-text cacheInfoReport.
        final infoText = cacheInfoReport(
          const CacheInfo(
            directory: '/tmp/c',
            version: 1,
            fileCount: 2,
            totalBytes: 2048,
          ),
        );
        expect(infoText, contains('cache directory: /tmp/c'));
        expect(infoText, contains('cached packages: 2'));
      },
    );
  });
}
