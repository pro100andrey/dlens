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
          _writeFile(
            '${tmp.path}/app/.dart_tool/package_config.json',
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "pub_pkg", "rootUri": "$pubPkgDir", "packageUri": "lib/"},
    {"name": "local_pkg", "rootUri": "$localPkgDir", "packageUri": "lib/"},
    {"name": "umbrella", "rootUri": "$umbrellaDir", "packageUri": "lib/"}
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
    {"name": "pub_pkg", "rootUri": "$pubPkgDir", "packageUri": "lib/"},
    {"name": "local_pkg", "rootUri": "$localPkgDir", "packageUri": "alt_lib/"},
    {"name": "umbrella", "rootUri": "$umbrellaDir", "packageUri": "lib/"}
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
  });
}

void _writeFile(String path, String content) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
}
