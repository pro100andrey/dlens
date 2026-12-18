import 'dart:convert';
import 'dart:io';

import 'package:dlens/dlens.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  group('cli', () {
    test('dlensVersion matches pubspec.yaml version and metadata is pub.dev '
        'ready', () {
      final pubspec =
          loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;
      expect(dlensVersion, pubspec['version']);
      expect(pubspec['repository'], isNotNull);
      expect((pubspec['executables']! as YamlMap).containsKey('dlens'), isTrue);
    });

    test('handles help, version, unknown commands, invalid flags, '
        'and missing config', () {
      final out = StringBuffer();
      final err = StringBuffer();

      expect(runCli(const ['--version'], out: out, err: err), 0);
      expect(out.toString(), contains('dlens $dlensVersion'));

      out.clear();
      expect(runCli(const ['--help'], out: out, err: err), 0);
      expect(out.toString(), contains('usage: dlens'));

      err.clear();
      expect(runCli(const ['bogus'], out: out, err: err), 1);
      expect(err.toString(), contains('unknown command "bogus"'));

      // --out is only valid on `map`, not `search`/`show`/`tree`.
      err.clear();
      expect(
        runCli(const ['search', 'Foo', '--out', 'x.md'], out: out, err: err),
        1,
      );
      expect(err.toString(), contains('unknown flag "--out"'));

      // Missing value before another flag is caught.
      err.clear();
      expect(runCli(const ['map', '--root', '--self'], out: out, err: err), 1);
      expect(err.toString(), contains('--root expects a directory path'));

      // Empty --packages list after trimming commas is rejected.
      err.clear();
      expect(runCli(const ['map', '--packages', ' , '], out: out, err: err), 1);
      expect(err.toString(), contains('--packages expects'));

      // `show` without targets prints usage; `cache` handles usage and errors.
      out.clear();
      expect(runCli(const ['show'], out: out, err: err), 0);
      expect(out.toString(), contains('usage: dlens show'));

      out.clear();
      expect(runCli(const ['cache'], out: out, err: err), 0);
      expect(out.toString(), contains('usage: dlens cache'));

      err.clear();
      expect(runCli(const ['cache', 'bogus'], out: out, err: err), 1);
      expect(err.toString(), contains('unknown cache action'));

      err.clear();
      expect(runCli(const ['cache', '--bad'], out: out, err: err), 1);
      expect(err.toString(), contains('unknown flag "--bad"'));

      final emptyDir = Directory.systemTemp.createTempSync('dlens_empty_');
      try {
        err.clear();
        expect(
          runCli(
            ['map', '--root', emptyDir.path],
            out: out,
            err: err,
          ),
          1,
        );
        expect(err.toString(), contains('package_config.json not found'));
      } finally {
        emptyDir.deleteSync(recursive: true);
      }
    });

    test('runs map --out, show, search, tree, cache, and --verbose', () async {
      final tmp = Directory.systemTemp.createTempSync('dlens_cli_');
      try {
        final cacheDir = '${tmp.path}${Platform.pathSeparator}cache';
        final outFile = '${tmp.path}/out/API.md';

        final mapOut = StringBuffer();
        final mapErr = StringBuffer();
        final mapCode = await runCliAsync(
          [
            'map',
            '--self',
            '--verbose',
            '--cache-dir=$cacheDir',
            '--out=$outFile',
          ],
          workingDirectory: Directory.current.path,
          out: mapOut,
          err: mapErr,
        );
        expect(mapCode, 0, reason: mapErr.toString());
        expect(mapErr.toString(), contains('dlens:'));
        expect(mapErr.toString(), contains('cache:'));
        expect(File(outFile).existsSync(), isTrue);
        expect(File(outFile).readAsStringSync(), contains('## package:dlens'));

        final showOut = StringBuffer();
        final showCode = await runCliAsync(
          [
            'show',
            'ApiSymbol',
            'GraphResult',
            '--self',
            '--docs',
            '--cache-dir',
            cacheDir,
          ],
          workingDirectory: Directory.current.path,
          out: showOut,
          err: mapErr,
        );
        expect(showCode, 0);
        expect(showOut.toString(), contains('## ApiSymbol'));
        expect(showOut.toString(), contains('## GraphResult'));

        // `show` supports pkg: and --no-deprecated, and `map --no-deprecated`.
        final showFiltered = StringBuffer();
        expect(
          runCli(
            [
              'show',
              'ApiSymbol',
              'pkg:=dlens',
              '--self',
              '--no-deprecated',
              '--cache-dir',
              cacheDir,
            ],
            workingDirectory: Directory.current.path,
            out: showFiltered,
            err: mapErr,
          ),
          0,
        );
        expect(showFiltered.toString(), contains('## ApiSymbol'));

        final mapNoDep = StringBuffer();
        expect(
          runCli(
            [
              'map',
              '--self',
              '--no-deprecated',
              '--root',
              Directory.current.path,
              '--out',
              'rel_api.md',
              '--cache-dir',
              cacheDir,
            ],
            workingDirectory: tmp.path,
            out: mapNoDep,
            err: mapErr,
          ),
          0,
        );
        // Relative --out resolves against workingDirectory, not --root.
        expect(File('${tmp.path}/rel_api.md').existsSync(), isTrue);

        // `map --summary` in Markdown and JSON.
        final sumMd = StringBuffer();
        expect(
          runCli(
            ['map', '--summary', '--self', '--cache-dir', cacheDir],
            workingDirectory: Directory.current.path,
            out: sumMd,
            err: mapErr,
          ),
          0,
        );
        expect(sumMd.toString(), contains('# Compact API summary'));
        expect(sumMd.toString(), contains('**package:dlens**'));

        final sumJson = StringBuffer();
        expect(
          runCli(
            ['map', '--summary', '--json', '--self', '--cache-dir', cacheDir],
            workingDirectory: Directory.current.path,
            out: sumJson,
            err: mapErr,
          ),
          0,
        );
        final sumDecoded =
            jsonDecode(sumJson.toString())! as Map<String, Object?>;
        expect(sumDecoded['summary'], isTrue);

        // `show --member-docs` and `search --member-docs` on live sources.
        final showMembersOut = StringBuffer();
        expect(
          runCli(
            [
              'show',
              'ApiSymbol',
              '--self',
              '--member-docs',
              '--cache-dir',
              cacheDir,
            ],
            workingDirectory: Directory.current.path,
            out: showMembersOut,
            err: mapErr,
          ),
          0,
        );
        expect(
          showMembersOut.toString(),
          contains('/// Creates a public API symbol node.'),
        );

        final showMembersJson = StringBuffer();
        expect(
          runCli(
            [
              'show',
              'ApiSymbol',
              '--self',
              '--member-docs',
              '--json',
              '--cache-dir',
              cacheDir,
            ],
            workingDirectory: Directory.current.path,
            out: showMembersJson,
            err: mapErr,
          ),
          0,
        );
        final memberMatch =
            ((jsonDecode(showMembersJson.toString())!
                            as Map<String, Object?>)['matches']!
                        as List<Object?>)
                    .single!
                as Map<String, Object?>;
        expect(memberMatch['memberDocs'], isA<Map<String, Object?>>());

        final searchMembersOut = StringBuffer();
        expect(
          runCli(
            [
              'search',
              'SetupAction',
              '--self',
              '--member-docs',
              '--limit=1',
              '--cache-dir',
              cacheDir,
            ],
            workingDirectory: Directory.current.path,
            out: searchMembersOut,
            err: mapErr,
          ),
          0,
        );
        expect(searchMembersOut.toString(), contains('/// created:'));

        final searchOut = StringBuffer();
        final searchCode = runCli(
          ['search', 'ApiSymbol', '--self', '--cache-dir', cacheDir],
          workingDirectory: Directory.current.path,
          out: searchOut,
          err: mapErr,
        );
        expect(searchCode, 0);
        expect(searchOut.toString(), contains('## ApiSymbol'));

        final treeOut = StringBuffer();
        final treeCode = runCli(
          ['tree', 'ApiSymbol', '--self', '--depth=2', '--cache-dir', cacheDir],
          workingDirectory: Directory.current.path,
          out: treeOut,
          err: mapErr,
        );
        expect(treeCode, 0);
        expect(treeOut.toString(), contains('## ApiSymbol'));

        // Cache subcommand: path, info --json, clear.
        final cacheOut = StringBuffer();
        expect(
          runCli(['cache', 'path', '--cache-dir', cacheDir], out: cacheOut),
          0,
        );
        expect(cacheOut.toString().trim(), cacheDir);

        cacheOut.clear();
        expect(
          runCli(
            ['cache', 'info', '--json', '--cache-dir', cacheDir],
            out: cacheOut,
          ),
          0,
        );
        final info = jsonDecode(cacheOut.toString())! as Map<String, Object?>;
        final cachedCount = info['files']! as int;
        expect(cachedCount, greaterThanOrEqualTo(1));

        cacheOut.clear();
        expect(
          runCli(['cache', 'clear', '--cache-dir', cacheDir], out: cacheOut),
          0,
        );
        expect(
          cacheOut.toString(),
          contains('Cleared $cachedCount cache file(s)'),
        );

        // Cache JSON output for path & clear, plus plain-text info and relative
        // --cache-dir resolution against workingDirectory.
        cacheOut.clear();
        expect(
          runCli(
            ['cache', 'path', '--json', '--cache-dir', 'rel_cache'],
            workingDirectory: tmp.path,
            out: cacheOut,
          ),
          0,
        );
        final pathJson =
            jsonDecode(cacheOut.toString())! as Map<String, Object?>;
        expect(
          pathJson['directory'],
          '${tmp.path}${Platform.pathSeparator}rel_cache',
        );

        cacheOut.clear();
        expect(
          runCli(
            ['cache', 'info', '--cache-dir', 'rel_cache'],
            workingDirectory: tmp.path,
            out: cacheOut,
          ),
          0,
        );
        expect(cacheOut.toString(), contains('cache directory:'));

        cacheOut.clear();
        expect(
          runCli(
            ['cache', 'clear', '--json', '--cache-dir', 'rel_cache'],
            workingDirectory: tmp.path,
            out: cacheOut,
          ),
          0,
        );
        final clearJson =
            jsonDecode(cacheOut.toString())! as Map<String, Object?>;
        expect(
          clearJson['directory'],
          '${tmp.path}${Platform.pathSeparator}rel_cache',
        );
        expect(clearJson['removed'], 0);

        // End-of-options `--` separator works on show and search.
        final sepOut = StringBuffer();
        expect(
          runCli(
            ['show', '--self', '--no-cache', '--', 'ApiSymbol'],
            workingDirectory: Directory.current.path,
            out: sepOut,
            err: mapErr,
          ),
          0,
        );
        expect(sepOut.toString(), contains('## ApiSymbol'));

        sepOut.clear();
        expect(
          runCli(
            ['search', '--self', '--no-cache', '--', 'ApiSymbol'],
            workingDirectory: Directory.current.path,
            out: sepOut,
            err: mapErr,
          ),
          0,
        );
        expect(sepOut.toString(), contains('## ApiSymbol'));

        // Subcommand --help and validation errors.
        for (final cmd in ['map', 'show', 'search', 'tree', 'cache']) {
          final helpOut = StringBuffer();
          expect(runCli([cmd, '--help'], out: helpOut), 0);
          expect(helpOut.toString(), contains('usage: dlens $cmd'));
        }
        expect(
          runCli(['show', '--edges', '0', 'ApiSymbol'], err: StringBuffer()),
          1,
        );
        expect(
          runCli(['tree', '--depth', '0', 'ApiSymbol'], err: StringBuffer()),
          1,
        );
        expect(runCli(['tree', 'A', 'B'], err: StringBuffer()), 1);
        expect(runCli(['cache', 'path', 'extra'], err: StringBuffer()), 1);

        // Unwritable --out path returns exit code 1 cleanly without throwing.
        final blockedPath = '${tmp.path}/existing_file';
        File(blockedPath).writeAsStringSync('lock');
        final writeErr = StringBuffer();
        expect(
          runCli(
            ['map', '--self', '--no-cache', '--out', '$blockedPath/API.md'],
            workingDirectory: Directory.current.path,
            out: StringBuffer(),
            err: writeErr,
          ),
          1,
        );
        expect(writeErr.toString(), contains('error: cannot write'));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('end-to-end bin/dlens.dart invocation works', () {
      final result = Process.runSync(
        'dart',
        [
          'run',
          'bin/dlens.dart',
          'show',
          'runCliAsync',
          '--self',
          '--no-cache',
        ],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        '${result.stdout}',
        contains('## runCliAsync — function in package:dlens'),
      );
    });
  });
}
