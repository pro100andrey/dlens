import 'dart:io';

import 'package:dlens/dlens.dart';
import 'package:test/test.dart';

void main() {
  group('graph & cache', () {
    test(
      'links colliding names via prefix and imports, never blindly, and '
      'populates symmetric uses/usedBy edges',
      () {
        ApiSymbol node(
          String pkg,
          String name, {
          List<String> supertypes = const [],
          List<String> references = const [],
          List<String> importedPackages = const [],
          Map<String, String> prefixedTargets = const {},
        }) => ApiSymbol(
          name: name,
          kind: 'class',
          package: pkg,
          entries: ['package:$pkg/$pkg.dart'],
          path: '/tmp/$pkg.dart',
          line: 1,
          header: 'class $name',
          members: const [],
          supertypes: supertypes,
          references: references,
          importedPackages: importedPackages,
          prefixedTargets: prefixedTargets,
        );

        final nodes = {
          'alpha.Sink': node('alpha', 'Sink'),
          'beta.Sink': node('beta', 'Sink'),
          'gamma.ByPrefix': node(
            'gamma',
            'ByPrefix',
            references: ['Sink'],
            prefixedTargets: {'Sink': 'alpha'},
          ),
          'gamma.ByImport': node(
            'gamma',
            'ByImport',
            supertypes: ['Sink'],
            importedPackages: ['beta'],
          ),
          'gamma.Ambiguous': node(
            'gamma',
            'Ambiguous',
            references: ['Sink'],
          ),
        };

        linkEdges(nodes);
        expect(nodes['alpha.Sink']!.usedBy, ['gamma.ByPrefix']);
        expect(nodes['gamma.ByPrefix']!.uses, ['alpha.Sink']);
        expect(nodes['beta.Sink']!.subtypes, ['gamma.ByImport']);
        expect(nodes['beta.Sink']!.usedBy, isEmpty);

        // Explicit import takes precedence over an unrelated re-export in the
        // same package.
        final pkgAWidget = ApiSymbol(
          name: 'Widget',
          kind: 'class',
          package: 'pkg_a',
          entries: const [
            'package:pkg_a/pkg_a.dart',
            'package:umb/a.dart',
          ],
          path: '/tmp/a.dart',
          line: 1,
          header: 'class Widget',
          members: const [],
          supertypes: const [],
          references: const [],
        );
        final pkgBWidget = node('pkg_b', 'Widget');
        final umbView = node(
          'umb',
          'MyView',
          supertypes: const ['Widget'],
          importedPackages: const ['pkg_b'],
        );
        final precedenceNodes = {
          'pkg_a.Widget': pkgAWidget,
          'pkg_b.Widget': pkgBWidget,
          'umb.MyView': umbView,
        };
        linkEdges(precedenceNodes);
        expect(precedenceNodes['pkg_b.Widget']!.subtypes, ['umb.MyView']);
        expect(precedenceNodes['pkg_a.Widget']!.subtypes, isEmpty);
      },
    );

    test(
      'per-package cache reloads, detects local edits/renames/libPath, and '
      'supports inspectCache/clearCache',
      () async {
        final tmp = Directory.systemTemp.createTempSync('dlens_cache_');
        try {
          final cacheDir = '${tmp.path}/cache';
          final pubPkgDir =
              '${tmp.path}/.pub-cache/hosted/pub.dev/pub_pkg-1.0.0';
          final localPkgDir = '${tmp.path}/local_pkg';
          final umbrellaDir = '${tmp.path}/umbrella';
          final pubPkgUri = Uri.directory(pubPkgDir).toString();
          final localPkgUri = Uri.directory(localPkgDir).toString();
          final umbrellaUri = Uri.directory(umbrellaDir).toString();
          _writeFile(
            '${tmp.path}/app/.dart_tool/package_config.json',
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "pub_pkg", "rootUri": "$pubPkgUri", "packageUri": "lib/"},
    {"name": "local_pkg", "rootUri": "$localPkgUri", "packageUri": "lib/"},
    {"name": "umbrella", "rootUri": "$umbrellaUri", "packageUri": "lib/"}
  ]
}
''',
          );
          _writeFile(
            '${tmp.path}/app/pubspec.yaml',
            '''
name: app
dependencies:
  pub_pkg: any
  local_pkg: any
  umbrella: any
''',
          );
          _writeFile('$pubPkgDir/lib/pub_pkg.dart', 'class Stable {}\n');
          _writeFile('$localPkgDir/lib/local_pkg.dart', 'class LocalOne {}\n');
          _writeFile(
            '$umbrellaDir/lib/umbrella.dart',
            "export 'package:local_pkg/local_pkg.dart';\n",
          );

          final first = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
          expect(first.cacheHits, 0);
          expect(first.cacheMisses, 3);

          // Async build hits the same cache and produces identical symbols.
          final asyncCached = (await buildGraphAsync(
            '${tmp.path}/app',
            cacheDir: cacheDir,
          ))!;
          expect(asyncCached.cacheHits, 3);
          expect(asyncCached.cacheMisses, 0);
          expect(asyncCached.symbols.keys, first.symbols.keys);

          // Adding a file invalidates local_pkg & umbrella; pub_pkg stays hit.
          _writeFile('$localPkgDir/lib/extra.dart', 'class LocalTwo {}\n');
          final third = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
          expect(third.cacheHits, 1);
          expect(third.cacheMisses, 2);

          // Editing file content with an older mtime invalidates via hash.
          File('$localPkgDir/lib/extra.dart')
            ..writeAsStringSync('class LocalTwoRenamed {}\n')
            ..setLastModifiedSync(DateTime(2020));
          final fourth = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
          expect(fourth.cacheHits, 1);
          expect(fourth.cacheMisses, 2);
          expect(
            fourth.symbols.containsKey('local_pkg.LocalTwoRenamed'),
            isTrue,
          );

          // Corrupting pub_pkg's cache falls back cleanly to rebuilding it.
          File(
            cacheFilePath(cacheDir, 'pub_pkg', pubPkgDir),
          ).writeAsStringSync('{corrupt');
          final fifth = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
          expect(fifth.symbols.containsKey('pub_pkg.Stable'), isTrue);
          expect(fifth.cacheHits, 2);
          expect(fifth.cacheMisses, 1);

          // Cold parallel async build produces identical graph to sync build.
          final info = inspectCache(cacheDir);
          expect(info.version, cacheVersion);
          expect(info.fileCount, 3);
          expect(info.totalBytes, greaterThan(0));
          expect(clearCache(cacheDir), 3);
          expect(inspectCache(cacheDir).fileCount, 0);

          final parallelCold = (await buildGraphAsync(
            '${tmp.path}/app',
            cacheDir: cacheDir,
            concurrency: 2,
          ))!;
          expect(parallelCold.cacheMisses, 3);
          expect(
            parallelCold.symbols.keys.toSet(),
            fifth.symbols.keys.toSet(),
          );

          // Concurrent async builds share cache directory safely.
          clearCache(cacheDir);
          final concurrent = await Future.wait([
            buildGraphAsync('${tmp.path}/app', cacheDir: cacheDir),
            buildGraphAsync('${tmp.path}/app', cacheDir: cacheDir),
          ]);
          expect(concurrent[0]!.symbols.keys, concurrent[1]!.symbols.keys);

          // Changing libPath in package_config invalidates cached symbols.
          _writeFile('$localPkgDir/alt_lib/local_pkg.dart', 'class Alt {}\n');
          _writeFile(
            '${tmp.path}/app/.dart_tool/package_config.json',
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "pub_pkg", "rootUri": "$pubPkgUri", "packageUri": "lib/"},
    {"name": "local_pkg", "rootUri": "$localPkgUri", "packageUri": "alt_lib/"},
    {"name": "umbrella", "rootUri": "$umbrellaUri", "packageUri": "lib/"}
  ]
}
''',
          );
          final changedLib = buildGraph(
            '${tmp.path}/app',
            cacheDir: cacheDir,
          )!;
          expect(changedLib.symbols.containsKey('local_pkg.Alt'), isTrue);
          expect(changedLib.cacheHits, 1);
          expect(changedLib.cacheMisses, 2);
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );

    test(
      'treeReport annotates conditional variants instead of duplicating labels',
      () {
        final base = ApiSymbol(
          name: 'BaseClient',
          kind: 'abstract class',
          package: 'net',
          entries: const ['package:net/net.dart'],
          path: '/tmp/net.dart',
          line: 1,
          header: 'abstract class BaseClient',
          members: const [],
          supertypes: const [],
          references: const [],
        );
        final ioClient = ApiSymbol(
          name: 'Client',
          kind: 'class',
          package: 'net',
          entries: const ['package:net/net.dart'],
          path: '/tmp/io.dart',
          line: 1,
          header: 'class Client',
          members: const [],
          supertypes: const ['BaseClient'],
          references: const ['BaseClient'],
          conditions: const ['dart.library.io'],
        );
        final webClient = ApiSymbol(
          name: 'Client',
          kind: 'class',
          package: 'net',
          entries: const ['package:net/net.dart'],
          path: '/tmp/web.dart',
          line: 1,
          header: 'class Client',
          members: const [],
          supertypes: const ['BaseClient'],
          references: const ['BaseClient'],
          conditions: const ['dart.library.js_interop'],
        );
        final nodes = {
          'net.BaseClient': base,
          'net.Client': ioClient,
          'net.Client#2': webClient,
        };
        linkEdges(nodes);

        final report = treeReport(nodes, 'BaseClient');
        expect(report, contains('- Client [dart.library.io]'));
        expect(report, contains('- Client [dart.library.js_interop]'));
      },
    );

    test(
      'buildHierarchy uses BFS shortest depth, supports pkg.Symbol, and '
      'marks diamond branches cleanly',
      () {
        ApiSymbol sym(
          String name, {
          String package = 'ui',
          List<String> supers = const [],
        }) => ApiSymbol(
          name: name,
          kind: 'class',
          package: package,
          entries: ['package:$package/$package.dart'],
          path: '/tmp/$package.dart',
          line: 1,
          header: 'class $name',
          members: const [],
          supertypes: supers,
          references: const [],
        );

        // Diamond: Top -> [Long1 -> Long2 -> Shared, Shared -> Leaf]
        // At maxDepth=2, Shared is reached at depth 1 via Top->Shared, so
        // Leaf (depth 2) must still appear even if Long2 also points to Shared.
        final nodes = {
          'ui.Top': sym('Top'),
          'ui.Long1': sym('Long1', supers: ['Top']),
          'ui.Long2': sym('Long2', supers: ['Long1']),
          'ui.Shared': sym('Shared', supers: ['Top', 'Long2']),
          'ui.Leaf': sym('Leaf', supers: ['Shared']),
          'other.Top': sym('Top', package: 'other'),
        };
        linkEdges(nodes);

        final tree = buildHierarchy(nodes, 'ui.Top', maxDepth: 2);
        expect(tree, isNotNull);
        expect(tree!.roots.length, 1);
        expect(tree.roots.single.package, 'ui');
        expect(tree.descendants.containsKey('ui.Shared'), isTrue);

        final rendered = treeReport(nodes, 'ui.Top', maxDepth: 4);
        expect(rendered, contains('(see above)'));
        expect(rendered, contains('Leaf'));
      },
    );

    test('binary cache handles Unicode, includeDetails=false, truncation, '
        'and GraphLinkMode variants', () {
      final tmp = Directory.systemTemp.createTempSync('dlens_bin_cache_');
      try {
        final cacheDir = '${tmp.path}/cache';
        final pkgDir = '${tmp.path}/pkg';
        final pkgUri = Uri.directory(pkgDir).toString();
        _writeFile(
          '${tmp.path}/app/.dart_tool/package_config.json',
          '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "pkg", "rootUri": "$pkgUri", "packageUri": "lib/"}
  ]
}
''',
        );
        _writeFile(
          '${tmp.path}/app/pubspec.yaml',
          'name: app\ndependencies:\n  pkg: any\n',
        );
        _writeFile('$pkgDir/lib/pkg.dart', '''
import 'dart:async';

/// Unicode doc — привет мир 🚀.
@Deprecated('Use Fresh вместо Old')
class Base {
  final int value = 1;
}

class Child extends Base {
  Future<Base> next(Base input) async => input;
}
''');

        final full = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
        expect(full.symbols['pkg.Base']!.doc, 'Unicode doc — привет мир 🚀.');
        expect(
          full.symbols['pkg.Base']!.deprecated,
          'Use Fresh вместо Old',
        );
        expect(full.symbols['pkg.Base']!.subtypes, ['Child']);
        expect(full.symbols['pkg.Base']!.usedBy, ['Child']);
        expect(full.symbols['pkg.Child']!.uses, ['Base']);

        // Fast `includeDetails: false` + `GraphLinkMode.hierarchy` keeps
        // metadata & subtype tree while skipping members/docs/uses.
        final resolved = readPackageConfig('${tmp.path}/app')!;
        final shallow = buildGraph(
          '${tmp.path}/app',
          cacheDir: cacheDir,
          linkMode: GraphLinkMode.hierarchy,
          includeDetails: false,
        )!;
        expect(shallow.cacheHits, 1);
        expect(shallow.symbols['pkg.Child']!.members, isEmpty);
        expect(shallow.symbols['pkg.Base']!.doc, isNull);
        expect(shallow.symbols['pkg.Base']!.subtypes, ['Child']);
        expect(shallow.symbols['pkg.Base']!.usedBy, isEmpty);
        expect(compactGraph(shallow), compactGraph(full));
        expect(
          treeReport(shallow.symbols, 'Base'),
          treeReport(full.symbols, 'Base'),
        );

        // `GraphLinkMode.none` matches `compactGraph(..., summary: true)`.
        final summaryOnly = buildGraph(
          '${tmp.path}/app',
          cacheDir: cacheDir,
          linkMode: GraphLinkMode.none,
          includeDetails: false,
        )!;
        expect(summaryOnly.symbols['pkg.Base']!.subtypes, isEmpty);
        expect(
          compactGraph(summaryOnly, summary: true),
          compactGraph(full, summary: true),
        );

        // Truncated binary payloads at multiple lengths cleanly miss cache
        // for both includeDetails: true and includeDetails: false.
        final binFile = File(cacheFilePath(cacheDir, 'pkg', pkgDir));
        final validBytes = binFile.readAsBytesSync();
        for (final cut in [
          0,
          3,
          12,
          validBytes.length ~/ 2,
          validBytes.length - 1,
        ]) {
          binFile.writeAsBytesSync(validBytes.sublist(0, cut));
          expect(
            readPackageCache(cacheDir, resolved['pkg']!, resolved),
            isNull,
            reason: 'Expected null for truncated cache of length $cut',
          );
          expect(
            readPackageCache(
              cacheDir,
              resolved['pkg']!,
              resolved,
              includeDetails: false,
            ),
            isNull,
            reason: 'Expected null (shallow) for truncated length $cut',
          );
        }

        // Trailing garbage bytes cleanly miss cache.
        binFile.writeAsBytesSync([...validBytes, 0x00]);
        expect(readPackageCache(cacheDir, resolved['pkg']!, resolved), isNull);
        expect(
          readPackageCache(
            cacheDir,
            resolved['pkg']!,
            resolved,
            includeDetails: false,
          ),
          isNull,
        );
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test(
      'ApiSymbol JSON round-trip, validation, and withEntries conditions',
      () {
        final populated = ApiSymbol(
          name: 'Client',
          kind: 'class',
          package: 'net',
          entries: const ['package:net/net.dart'],
          path: '/tmp/net.dart',
          line: 12,
          header: 'class Client',
          members: const ['void close();'],
          supertypes: const ['Base'],
          references: const ['Request'],
          importedPackages: const ['http'],
          prefixedTargets: const {'Request': 'http'},
          conditions: const ['dart.library.io'],
          doc: 'HTTP client.',
          deprecated: 'Use ClientV2',
        );
        final decoded = ApiSymbol.fromJson(populated.toJson());
        expect(decoded.name, populated.name);
        expect(decoded.entries, populated.entries);
        expect(decoded.members, populated.members);
        expect(decoded.importedPackages, populated.importedPackages);
        expect(decoded.prefixedTargets, populated.prefixedTargets);
        expect(decoded.conditions, populated.conditions);
        expect(decoded.doc, populated.doc);
        expect(decoded.deprecated, populated.deprecated);

        // Minimal round-trip (empty optional fields omitted by toJson).
        final minimal = ApiSymbol(
          name: 'Plain',
          kind: 'class',
          package: 'net',
          entries: const ['package:net/net.dart'],
          path: '/tmp/net.dart',
          line: 1,
          header: 'class Plain',
          members: const [],
          supertypes: const [],
          references: const [],
        );
        expect(ApiSymbol.fromJson(minimal.toJson()).members, isEmpty);

        // Invalid payloads throw FormatException.
        expect(
          () => ApiSymbol.fromJson({...minimal.toJson(), 'line': -1}),
          throwsFormatException,
        );
        expect(
          () => ApiSymbol.fromJson({
            ...minimal.toJson(),
            'entries': const <String>[],
          }),
          throwsFormatException,
        );
        expect(
          () => ApiSymbol.fromJson({
            ...minimal.toJson(),
            'members': [123],
          }),
          throwsFormatException,
        );

        // withEntries merges conditional export tags accurately.
        final unionCond = populated.withEntries(
          const ['package:umb/umb.dart'],
          extraConditions: const ['dart.library.js_interop'],
        );
        expect(unionCond.conditions, [
          'dart.library.io',
          'dart.library.js_interop',
        ]);
        final uncond = populated.withEntries(
          const ['package:umb/umb.dart'],
          extraConditions: const [],
        );
        expect(uncond.conditions, isEmpty);
      },
    );

    test(
      'includeDetails=false cold/warm parity, concurrency=1, umbrella '
      'imports, and large/Unicode binary cache round-trip',
      () async {
        final tmp = Directory.systemTemp.createTempSync('dlens_parity_');
        try {
          final cacheDir = '${tmp.path}/cache';
          _writeFile(
            '${tmp.path}/app/.dart_tool/package_config.json',
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "inner", "rootUri": "../../inner", "packageUri": "lib/"},
    {"name": "umbrella", "rootUri": "../../umbrella", "packageUri": "lib/"},
    {"name": "consumer", "rootUri": "../../consumer", "packageUri": "lib/"}
  ]
}
''',
          );
          _writeFile(
            '${tmp.path}/app/pubspec.yaml',
            '''
name: app
dependencies:
  inner: any
  umbrella: any
  consumer: any
''',
          );
          final bigSuffix = List<String>.filled(4000, 'abcdefghij').join();
          _writeFile('${tmp.path}/inner/lib/inner.dart', '''
class Shared {
  final String big = '$bigSuffix';
  final String midUni = 'prefix_привет_suffix';
}
''');
          _writeFile(
            '${tmp.path}/umbrella/lib/umbrella.dart',
            "export 'package:inner/inner.dart' show Shared;\n",
          );
          _writeFile('${tmp.path}/consumer/lib/consumer.dart', '''
import 'package:umbrella/umbrella.dart' as u;
import 'package:inner/inner.dart';

class UsesUmbrella {
  u.Shared? first;
  Shared? second;
}
''');

          // Cold vs warm parity for includeDetails=false + hierarchy.
          final coldShallow = (await buildGraphAsync(
            '${tmp.path}/app',
            cacheDir: cacheDir,
            concurrency: 1,
            linkMode: GraphLinkMode.hierarchy,
            includeDetails: false,
          ))!;
          expect(coldShallow.cacheHits, 0);
          expect(coldShallow.symbols['inner.Shared']!.members, isEmpty);
          expect(coldShallow.symbols['inner.Shared']!.header, isEmpty);

          final warmShallow = buildGraph(
            '${tmp.path}/app',
            cacheDir: cacheDir,
            linkMode: GraphLinkMode.hierarchy,
            includeDetails: false,
          )!;
          expect(warmShallow.cacheHits, 3);
          expect(warmShallow.symbols['inner.Shared']!.members, isEmpty);
          expect(warmShallow.symbols['inner.Shared']!.header, isEmpty);

          // GraphLinkMode.full upgrades includeDetails so uses/usedBy link even
          // when caller passes includeDetails: false.
          final fullWarm = buildGraph(
            '${tmp.path}/app',
            cacheDir: cacheDir,
            includeDetails: false,
          )!;
          expect(fullWarm.cacheHits, 3);
          expect(fullWarm.symbols['consumer.UsesUmbrella']!.uses, [
            'inner.Shared',
          ]);
          expect(fullWarm.symbols['inner.Shared']!.usedBy, [
            'consumer.UsesUmbrella',
          ]);

          // Removing a re-exported package from allPackages invalidates cache.
          final resolved = readPackageConfig('${tmp.path}/app')!;
          final withoutInner = Map<String, ResolvedPackage>.of(resolved)
            ..remove('inner');
          expect(
            readPackageCache(cacheDir, resolved['umbrella']!, withoutInner),
            isNull,
          );
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );
  });
}

void _writeFile(String path, String content) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
}
