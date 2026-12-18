import 'dart:convert';
import 'dart:io';

import 'package:dlens/dlens.dart';
import 'package:dlens/src/paths.dart';
import 'package:test/test.dart';

void main() {
  group('packages & surface', () {
    test(
      'resolves relative rootUri, pubCache, and flutterRoot immutability',
      () {
        final tmp = Directory.systemTemp.createTempSync('dlens_pkgcfg_');
        try {
          Directory('${tmp.path}/app/.dart_tool').createSync(recursive: true);
          Directory('${tmp.path}/app/custom_src').createSync(recursive: true);
          Directory('${tmp.path}/shared/lib').createSync(recursive: true);
          Directory('${tmp.path}/flutter_sdk/packages/flutter/lib').createSync(
            recursive: true,
          );
          Directory('${tmp.path}/custom_pub/hosted/foo-1.0.0/lib').createSync(
            recursive: true,
          );
          final flutterUri = Uri.directory('${tmp.path}/flutter_sdk')
              .toString();
          final pubUri = Uri.directory('${tmp.path}/custom_pub').toString();

          File('${tmp.path}/app/.dart_tool/package_config.json')
              .writeAsStringSync(
                '''
{
  "configVersion": 2,
  "flutterRoot": "$flutterUri",
  "flutterVersion": "3.50.0",
  "pubCache": "$pubUri",
  "packages": [
    {
      "name": "app",
      "rootUri": "../",
      "packageUri": "custom_src/"
    },
    {
      "name": "shared",
      "rootUri": "../../shared",
      "packageUri": "lib/"
    },
    {
      "name": "flutter",
      "rootUri": "../../flutter_sdk/packages/flutter",
      "packageUri": "lib/"
    },
    {
      "name": "foo",
      "rootUri": "../../custom_pub/hosted/foo-1.0.0",
      "packageUri": "lib/"
    }
  ]
}
''',
              );

          final resolved = readPackageConfig('${tmp.path}/app');
          expect(resolved, isNotNull);
          expect(resolved!['app']!.rootPath, normalizePath('${tmp.path}/app'));
          expect(
            resolved['app']!.libPath,
            normalizePath('${tmp.path}/app/custom_src'),
          );
          expect(resolved['app']!.immutableKey, isNull);

          expect(
            resolved['shared']!.rootPath,
            normalizePath('${tmp.path}/shared'),
          );
          expect(
            resolved['shared']!.libPath,
            normalizePath('${tmp.path}/shared/lib'),
          );

          expect(
            resolved['flutter']!.immutableKey,
            startsWith('flutter:3.50.0:'),
          );
          expect(
            packageStamp(resolved['flutter']!),
            startsWith('immutable:flutter:3.50.0:'),
          );

          expect(resolved['foo']!.isPubCache, isTrue);
          expect(packageStamp(resolved['foo']!), startsWith('immutable:'));
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );

    test(
      'selectPackages reads ancestor pubspec, workspaces, and special paths',
      () {
        final tmp = Directory.systemTemp.createTempSync('dlens_ws #1_');
        try {
          Directory('${tmp.path}/pkgs/member/.dart_tool').createSync(
            recursive: true,
          );
          Directory('${tmp.path}/lib/nested').createSync(recursive: true);
          Directory('${tmp.path}/.dart_tool').createSync(recursive: true);
          File('${tmp.path}/.dart_tool/package_config.json').writeAsStringSync(
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "root_ws", "rootUri": "../", "packageUri": "lib/"},
    {"name": "member", "rootUri": "../pkgs/member", "packageUri": "lib/"},
    {"name": "dep_a", "rootUri": "../deps/dep_a", "packageUri": "lib/"},
    {"name": "dep_b", "rootUri": "../deps/dep_b", "packageUri": "lib/"},
    {"name": "dev_only", "rootUri": "../deps/dev_only", "packageUri": "lib/"},
    {"name": "transitive", "rootUri": "../deps/trans", "packageUri": "lib/"}
  ]
}
''',
          );
          File('${tmp.path}/pubspec.yaml').writeAsStringSync('''
name: root_ws
dependencies:
  dep_a: any
dev_dependencies:
  dev_only: any
workspace:
  - pkgs/member
''');
          File('${tmp.path}/pkgs/member/pubspec.yaml').writeAsStringSync('''
name: member
dependencies:
  dep_b: any
''');

          final resolved = readPackageConfig('${tmp.path}/lib/nested')!;
          // Running from a subdirectory still finds ancestor pubspec.yaml.
          expect(
            selectPackages(
              '${tmp.path}/lib/nested',
              resolved,
              const PackageSelection(),
            ),
            ['dep_a', 'dep_b'],
          );
          expect(
            selectPackages(
              tmp.path,
              resolved,
              const PackageSelection(includeDev: true, includeSelf: true),
            ),
            ['dep_a', 'dep_b', 'dev_only', 'member', 'root_ws'],
          );
          expect(
            selectPackages(
              tmp.path,
              resolved,
              const PackageSelection(includeAll: true),
            ),
            ['dep_a', 'dep_b', 'dev_only', 'member', 'root_ws', 'transitive'],
          );
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );

    test(
      'traces show/hide, conditional exports, part imports, and '
      'umbrella packages',
      () {
        final tmp = Directory.systemTemp.createTempSync('dlens_surface_');
        try {
          _writeFile(
            '${tmp.path}/app/.dart_tool/package_config.json',
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "umbrella", "rootUri": "../../umbrella", "packageUri": "lib/"},
    {"name": "pure_reexport", "rootUri": "../../pure_reexport", "packageUri": "lib/"},
    {"name": "inner", "rootUri": "../../inner", "packageUri": "lib/"}
  ]
}
''',
          );
          _writeFile(
            '${tmp.path}/app/pubspec.yaml',
            '''
name: app
dependencies:
  umbrella: any
  pure_reexport: any
''',
          );
          _writeFile(
            '${tmp.path}/umbrella/lib/z_extra.dart',
            "export 'src/core.dart' show Beta;\n",
          );
          _writeFile(
            '${tmp.path}/umbrella/lib/umbrella.dart',
            '''
export 'src/core.dart' hide HiddenByExport;
export 'src/parted.dart';
export 'src/stub.dart'
  if (dart.library.io) 'src/io_impl.dart'
  if (dart.library.js_interop) 'src/web_impl.dart';
export 'package:inner/inner.dart' show Shared;
''',
          );
          _writeFile(
            '${tmp.path}/umbrella/lib/src/core.dart',
            '''
class Alpha {}
class Beta {}
class HiddenByExport {}
''',
          );
          _writeFile(
            '${tmp.path}/umbrella/lib/src/parted.dart',
            '''
import 'package:inner/inner.dart' as inn;
part 'part_child.dart';
''',
          );
          _writeFile(
            '${tmp.path}/umbrella/lib/src/part_child.dart',
            '''
part of 'parted.dart';
class PartSymbol {
  inn.Shared get shared => throw UnimplementedError();
}
''',
          );
          // A `part of` file directly under lib/ must not be a standalone
          // barrel.
          _writeFile(
            '${tmp.path}/umbrella/lib/orphan_part.dart',
            "part of 'umbrella.dart';\n",
          );
          // Conditional export collision: all three branches define `Client`.
          _writeFile(
            '${tmp.path}/umbrella/lib/src/stub.dart',
            'class Client { String get mode => "stub"; }\n',
          );
          _writeFile(
            '${tmp.path}/umbrella/lib/src/io_impl.dart',
            'class Client { String get mode => "io"; }\n',
          );
          _writeFile(
            '${tmp.path}/umbrella/lib/src/web_impl.dart',
            'class Client { String get mode => "web"; }\n',
          );
          _writeFile(
            '${tmp.path}/inner/lib/inner.dart',
            '''
class Shared {}
class NotReexported {}
''',
          );
          _writeFile(
            '${tmp.path}/pure_reexport/lib/pure_reexport.dart',
            "export 'package:inner/inner.dart' show Shared;\n",
          );

          // When only umbrella & pure_reexport are selected.
          final withoutInner = buildGraph('${tmp.path}/app', useCache: false)!;
          expect(
            withoutInner.symbols.keys,
            containsAll([
              'umbrella.Alpha',
              'umbrella.Beta',
              'umbrella.PartSymbol',
              'umbrella.Client',
              'umbrella.Client#2',
              'umbrella.Client#3',
              'umbrella.Shared',
            ]),
          );
          expect(
            withoutInner.symbols.containsKey('umbrella.HiddenByExport'),
            isFalse,
          );
          expect(
            withoutInner.symbols.containsKey('umbrella.NotReexported'),
            isFalse,
          );
          // Canonical barrel `umbrella.dart` comes before `z_extra.dart`.
          expect(
            withoutInner.symbols['umbrella.Beta']!.entries,
            [
              'package:umbrella/umbrella.dart',
              'package:umbrella/z_extra.dart',
            ],
          );
          // Conditional variants carry their export branch conditions.
          final clientVariants = [
            withoutInner.symbols['umbrella.Client']!,
            withoutInner.symbols['umbrella.Client#2']!,
            withoutInner.symbols['umbrella.Client#3']!,
          ];
          expect(
            clientVariants.expand((c) => c.conditions).toSet(),
            {'default', 'dart.library.io', 'dart.library.js_interop'},
          );

          // When inner is also selected:
          // - Shared stays owned by inner with umbrella/pure_reexport entries.
          // - PartSymbol inherits `parted.dart` imports and links inner.Shared.
          // - pure_reexport renders `- re-exports:` and matches `pkg:`.
          final withInner = buildGraph(
            '${tmp.path}/app',
            selection: const PackageSelection(
              explicit: ['umbrella', 'pure_reexport', 'inner'],
            ),
            useCache: false,
          )!;
          expect(withInner.symbols.containsKey('umbrella.Shared'), isFalse);
          expect(
            withInner.symbols['inner.Shared']!.entries,
            [
              'package:inner/inner.dart',
              'package:umbrella/umbrella.dart',
              'package:pure_reexport/pure_reexport.dart',
            ],
          );
          expect(withInner.symbols['umbrella.PartSymbol']!.uses, [
            'inner.Shared',
          ]);
          expect(
            withInner.symbols['inner.Shared']!.usedBy,
            contains('umbrella.PartSymbol'),
          );

          // compactGraph deduplicates Client and renders pure_reexport cleanly.
          final mapMd = compactGraph(withInner);
          expect(mapMd, contains('- class: Alpha, Beta, Client, PartSymbol'));
          expect(mapMd, contains('## package:pure_reexport'));
          expect(mapMd, contains('- re-exports:'));
          expect(mapMd, contains('package:inner: Shared'));

          final mapJson = jsonDecode(
            compactGraph(withInner, asJson: true),
          ) as Map<String, Object?>;
          final pkgs = mapJson['packages']! as Map<String, Object?>;
          final pure = pkgs['pure_reexport']! as Map<String, Object?>;
          expect(pure['status'], 'reexport');
          expect(pure['reexports'], {
            'inner': ['Shared'],
          });

          // `pkg:pure_reexport` finds re-exported symbols too.
          final byPure = searchGraph(withInner.symbols, 'pkg:pure_reexport');
          expect(byPure.map((s) => s.name), ['Shared']);
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );

    test(
      'handles getter/setter pairs, percent-encoded URIs, broken symlinks, '
      'nested packages, and authority URIs',
      () {
        final tmp = Directory.systemTemp.createTempSync('dlens_edge_surf_');
        try {
          _writeFile(
            '${tmp.path}/app/.dart_tool/package_config.json',
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "outer", "rootUri": "../../outer", "packageUri": "lib/"},
    {"name": "inner", "rootUri": "../../outer/lib/sub_pkg", "packageUri": "lib/"},
    {"name": "remote", "rootUri": "file://remote-host/share/pkg", "packageUri": "lib/"}
  ]
}
''',
          );
          _writeFile(
            '${tmp.path}/app/pubspec.yaml',
            '''
name: app
dependencies:
  outer: any
  inner: any
''',
          );
          _writeFile(
            '${tmp.path}/outer/lib/outer.dart',
            '''
export 'src/my%20file.dart';
export 'package:inner/inner.dart';
''',
          );
          _writeFile(
            '${tmp.path}/outer/lib/src/my file.dart',
            '''
int get level => 1;
set level(int v) {}
''',
          );
          _writeFile(
            '${tmp.path}/outer/lib/sub_pkg/lib/inner.dart',
            'class NestedOwn {}\n',
          );
          // Create a broken symlink inside outer/lib/src; must not abort scan.
          Link('${tmp.path}/outer/lib/src/broken_link.dart').createSync(
            '${tmp.path}/does_not_exist.dart',
          );

          final resolved = readPackageConfig('${tmp.path}/app');
          expect(resolved, isNotNull);
          expect(resolved!.containsKey('remote'), Platform.isWindows);

          final graph = buildGraph('${tmp.path}/app', useCache: false)!;
          final levelGetter = graph.symbols['outer.level'];
          final levelSetter = graph.symbols['outer.level#2'];
          expect(levelGetter, isNotNull);
          expect(levelSetter, isNotNull);
          expect(levelGetter!.kind, 'getter');
          expect(levelSetter!.kind, 'setter');

          // Re-exporting getter+setter under another barrel folds onto BOTH.
          _writeFile(
            '${tmp.path}/app/lib/app.dart',
            "export 'package:outer/outer.dart' show level;\n",
          );
          final withApp = buildGraph(
            '${tmp.path}/app',
            selection: const PackageSelection(
              explicit: ['outer', 'inner', 'app'],
            ),
            useCache: false,
          )!;
          expect(
            withApp.symbols['outer.level']!.entries,
            contains('package:app/app.dart'),
          );
          expect(
            withApp.symbols['outer.level#2']!.entries,
            contains('package:app/app.dart'),
          );

          // Nested package owns NestedOwn via longest-prefix matching.
          expect(withApp.symbols.containsKey('inner.NestedOwn'), isTrue);
          expect(withApp.symbols.containsKey('outer.NestedOwn'), isFalse);
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );

    test(
      'resolves paths with spaces, #, and Unicode without double-encoding, '
      'and handles cyclic conditional exports and enhanced part chains',
      () {
        final tmp = Directory.systemTemp.createTempSync(
          'dlens_space #1_привет_',
        );
        try {
          final cacheDir = '${tmp.path}/cache';
          _writeFile(
            '${tmp.path}/app/.dart_tool/package_config.json',
            '''
{
  "configVersion": 2,
  "packages": [
    {"name": "app", "rootUri": "../", "packageUri": "lib/"},
    {"name": "dep", "rootUri": "../../dep pkg", "packageUri": "lib/"},
    {"name": "cyc", "rootUri": "../../cyc", "packageUri": "lib/"},
    {"name": "outer", "rootUri": "../../outer", "packageUri": "lib/"},
    {"name": "nested", "rootUri": "../../outer/lib/sub_pkg", "packageUri": "lib/"},
    {"name": "gen", "rootUri": "../../gen", "packageUri": "lib/"},
    {"name": "umb", "rootUri": "../../umb", "packageUri": "lib/"}
  ]
}
''',
          );
          _writeFile(
            '${tmp.path}/app/pubspec.yaml',
            '''
name: app
dependencies:
  dep: any
  cyc: any
  outer: any
  nested: any
  umb: any
''',
          );
          _writeFile(
            '${tmp.path}/dep pkg/lib/dep.dart',
            '''
class SpaceSymbol {}
''',
          );
          // Cyclic conditional exports + rejected URI forms.
          _writeFile(
            '${tmp.path}/cyc/lib/cyc.dart',
            '''
export 'src/a.dart' if (dart.library.io) 'src/b.dart';
export 'file:///tmp/bad.dart';
export 'http://example.com/bad.dart';
export '/abs/bad.dart';
export 'package:dep/dep.dart?v=1#frag';
part 'src/mid.dart';
''',
          );
          _writeFile(
            '${tmp.path}/cyc/lib/src/a.dart',
            '''
export 'b.dart' if (dart.library.io) 'a.dart';
class CycA {}
''',
          );
          _writeFile(
            '${tmp.path}/cyc/lib/src/b.dart',
            '''
export 'a.dart' if (dart.library.js_interop) 'b.dart';
class CycB {}
''',
          );
          // Enhanced Dart 3.6+ nested part chain: cyc.dart -> mid.dart -> leaf.
          _writeFile(
            '${tmp.path}/cyc/lib/src/mid.dart',
            '''
part of '../cyc.dart';
import 'package:dep/dep.dart' as d;
part 'leaf.dart';
''',
          );
          _writeFile(
            '${tmp.path}/cyc/lib/src/leaf.dart',
            '''
part of 'mid.dart';
class LeafPart {
  d.SpaceSymbol? item;
}
''',
          );
          // Nested package NOT exported by outer: cold and warm must agree.
          _writeFile(
            '${tmp.path}/outer/lib/outer.dart',
            'class OuterOnly {}\n',
          );
          _writeFile(
            '${tmp.path}/outer/lib/sub_pkg/lib/nested.dart',
            'class NestedOnly {}\n',
          );
          // Umbrella re-exporting a file that does not exist yet.
          _writeFile(
            '${tmp.path}/umb/lib/umb.dart',
            "export 'package:gen/generated.dart';\n",
          );
          Directory('${tmp.path}/gen/lib').createSync(recursive: true);

          final cold = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
          expect(cold.symbols.containsKey('dep.SpaceSymbol'), isTrue);
          expect(cold.symbols.containsKey('cyc.CycA'), isTrue);
          expect(cold.symbols.containsKey('cyc.CycB'), isTrue);
          // Condition clauses must be deduplicated (`default`, not
          // `default && default`).
          expect(
            cold.symbols['cyc.CycA']!.conditions,
            everyElement(isNot(contains('default && default'))),
          );
          expect(cold.symbols['cyc.LeafPart']!.uses, ['dep.SpaceSymbol']);
          expect(cold.symbols.containsKey('nested.NestedOnly'), isTrue);
          expect(cold.symbols.containsKey('outer.NestedOnly'), isFalse);
          expect(cold.symbols.containsKey('umb.GeneratedApi'), isFalse);

          // Warm hit produces identical ownership for nested packages.
          final warm = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
          expect(warm.cacheHits, 5);
          expect(warm.symbols.containsKey('nested.NestedOnly'), isTrue);
          expect(warm.symbols.containsKey('outer.NestedOnly'), isFalse);

          // Creating the missing re-exported file invalidates umb's cache.
          _writeFile(
            '${tmp.path}/gen/lib/generated.dart',
            'class GeneratedApi {}\n',
          );
          final afterGen = buildGraph('${tmp.path}/app', cacheDir: cacheDir)!;
          expect(afterGen.symbols.containsKey('umb.GeneratedApi'), isTrue);
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
    );

    test('path helpers normalize POSIX //, #, ?, %, and .. cleanly', () {
      expect(stripTrailingSep('/tmp/foo///'), '/tmp/foo');
      expect(stripTrailingSep('/'), '/');
      if (!Platform.isWindows) {
        expect(
          normalizePath('//tmp/proj/lib/../lib/a#1?b%2.dart'),
          '/tmp/proj/lib/a#1?b%2.dart',
        );
        expect(
          relativeTo('/tmp/proj/lib/a.dart', '/tmp/proj/lib/'),
          'a.dart',
        );
        expect(relativeTo('/other/a.dart', '/tmp/proj/lib'), isNull);
        expect(resolvePath('/tmp/proj', ''), '/tmp/proj');
        expect(resolvePath('/tmp/proj', '../other'), '/tmp/other');
      }
    });
  });
}

void _writeFile(String path, String content) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
}
