import 'dart:io';

import 'package:dlens/dlens.dart';
import 'package:test/test.dart';

void main() {
  group('setup', () {
    test('applySetupSection creates, appends, updates, and is idempotent', () {
      final created = applySetupSection(null);
      expect(created.action, SetupAction.created);
      expect(created.content, '${renderSetupBlock()}\n');

      // Appending to an existing AGENTS.md keeps existing content + tm block.
      const existing = '''
<!-- tm -->
## Work is tracked in tm
<!-- /tm -->

# Repo rules
Run tests before committing.
''';
      final added = applySetupSection(existing);
      expect(added.action, SetupAction.added);
      expect(added.content, startsWith('<!-- tm -->'));
      expect(added.content, contains('# Repo rules'));
      expect(added.content, contains(setupStartMarker));
      expect(added.content, endsWith('$setupEndMarker\n'));

      // Second run is a no-op.
      final again = applySetupSection(added.content);
      expect(again.action, SetupAction.unchanged);
      expect(again.content, added.content);

      // Outdated content inside markers is replaced while preserving surrounds.
      const outdated = '''
# Top section

<!-- dlens -->
old instructions
<!-- /dlens -->

# Bottom section
''';
      final updated = applySetupSection(outdated);
      expect(updated.action, SetupAction.updated);
      expect(updated.content, startsWith('# Top section\n\n$setupStartMarker'));
      expect(
        updated.content,
        endsWith('$setupEndMarker\n\n# Bottom section\n'),
      );
      expect(updated.content, isNot(contains('old instructions')));
    });

    test(
      'applySetupSection preserves CRLF and ignores inline marker prose',
      () {
        const crlf = '# Rules\r\n\r\nUse `<!-- dlens -->` carefully.\r\n';
        final added = applySetupSection(crlf);
        expect(added.action, SetupAction.added);
        expect(added.content, contains('\r\n'));
        expect(
          added.content.replaceAll('\r\n', ''),
          isNot(contains('\n')),
        );

        final updated = applySetupSection(added.content);
        expect(updated.action, SetupAction.unchanged);

        final removed = applySetupSection(added.content, remove: true);
        expect(removed.action, SetupAction.removed);
        expect(
          removed.content,
          '# Rules\r\n\r\nUse `<!-- dlens -->` carefully.\r\n',
        );
      },
    );

    test('applySetupSection throws FormatException on malformed markers', () {
      expect(
        () => applySetupSection('$setupStartMarker\nmissing close\n'),
        throwsFormatException,
      );
      expect(
        () => applySetupSection('stray\n$setupEndMarker\n'),
        throwsFormatException,
      );
      expect(
        () => applySetupSection('$setupEndMarker\n$setupStartMarker\n'),
        throwsFormatException,
      );
      expect(
        () => applySetupSection(
          '$setupStartMarker\n$setupEndMarker\n'
          '$setupStartMarker\n$setupEndMarker\n',
        ),
        throwsFormatException,
      );
    });

    test('applySetupSection removes section cleanly and handles missing', () {
      expect(applySetupSection(null, remove: true).action, SetupAction.missing);
      expect(
        applySetupSection('# Plain rules\n', remove: true).action,
        SetupAction.missing,
      );

      const original = '# Top\n\nSome text.\n';
      final added = applySetupSection(original);
      final roundTrip = applySetupSection(added.content, remove: true);
      expect(roundTrip.action, SetupAction.removed);
      expect(roundTrip.content, original);

      final onlyBlock = applySetupSection(null).content;
      final cleared = applySetupSection(onlyBlock, remove: true);
      expect(cleared.action, SetupAction.removed);
      expect(cleared.content, isEmpty);

      const sandwiched =
          '# Before\n\n<!-- dlens -->\nx\n<!-- /dlens -->\n\n# After\n';
      final unsandwiched = applySetupSection(sandwiched, remove: true);
      expect(unsandwiched.action, SetupAction.removed);
      expect(unsandwiched.content, '# Before\n\n# After\n');
    });

    test('cli setup supports create, idempotency, --file, --dry-run, '
        '--check, --remove, and validation errors', () async {
      final tmp = Directory.systemTemp.createTempSync('dlens_setup_');
      try {
        final out = StringBuffer();
        final err = StringBuffer();

        // --help exits 0.
        expect(runCli(const ['setup', '--help'], out: out, err: err), 0);
        expect(out.toString(), contains('usage: dlens setup'));

        // --check on missing AGENTS.md exits 1 without creating it.
        out.clear();
        expect(
          runCli(['setup', '--root', tmp.path, '--check'], out: out, err: err),
          1,
        );
        expect(File('${tmp.path}/AGENTS.md').existsSync(), isFalse);

        // --dry-run reports creation without writing to disk.
        out.clear();
        expect(
          runCli(
            ['setup', '--root', tmp.path, '--dry-run'],
            out: out,
            err: err,
          ),
          0,
        );
        expect(out.toString(), contains('[dry-run] created AGENTS.md'));
        expect(File('${tmp.path}/AGENTS.md').existsSync(), isFalse);

        // First real run creates AGENTS.md.
        out.clear();
        expect(
          runCli(['setup', '--root', tmp.path], out: out, err: err),
          0,
        );
        expect(out.toString(), contains('created AGENTS.md'));
        final agentsFile = File('${tmp.path}/AGENTS.md');
        expect(agentsFile.existsSync(), isTrue);
        expect(agentsFile.readAsStringSync(), contains(setupStartMarker));

        // --check now exits 0.
        out.clear();
        expect(
          runCli(['setup', '--root', tmp.path, '--check'], out: out, err: err),
          0,
        );
        expect(out.toString(), contains('already up to date'));

        // Second run does not rewrite the file (mtime unchanged).
        final oldTime = DateTime(2024);
        agentsFile.setLastModifiedSync(oldTime);
        out.clear();
        expect(
          runCli(['setup', '--root', tmp.path], out: out, err: err),
          0,
        );
        expect(agentsFile.lastModifiedSync(), oldTime);

        // --check --remove exits 1 because block is present.
        expect(
          runCli(
            ['setup', '--root', tmp.path, '--check', '--remove'],
            out: out,
            err: err,
          ),
          1,
        );

        // --remove deletes AGENTS.md when no other content remains.
        out.clear();
        expect(
          runCli(['setup', '--root', tmp.path, '--remove'], out: out, err: err),
          0,
        );
        expect(out.toString(), contains('removed AGENTS.md'));
        expect(agentsFile.existsSync(), isFalse);

        // --check --remove exits 0 when already absent.
        expect(
          runCli(
            ['setup', '--root', tmp.path, '--check', '--remove'],
            out: out,
            err: err,
          ),
          0,
        );

        // Multiple --file targets and preserving sibling <!-- tm --> block.
        File('${tmp.path}/CLAUDE.md').writeAsStringSync(
          '<!-- tm -->\n## tm\n<!-- /tm -->\n',
        );
        out.clear();
        expect(
          await runCliAsync(
            [
              'setup',
              '--root',
              tmp.path,
              '--file',
              'CLAUDE.md',
              '--file=docs/GEMINI.md',
            ],
            out: out,
            err: err,
          ),
          0,
        );
        expect(
          File('${tmp.path}/CLAUDE.md').readAsStringSync(),
          contains('<!-- tm -->'),
        );
        expect(
          File('${tmp.path}/CLAUDE.md').readAsStringSync(),
          contains(setupStartMarker),
        );
        expect(File('${tmp.path}/docs/GEMINI.md').existsSync(), isTrue);

        // --remove on CLAUDE.md keeps the <!-- tm --> block intact.
        expect(
          runCli(
            ['setup', '--root', tmp.path, '--file=CLAUDE.md', '--remove'],
            out: out,
            err: err,
          ),
          0,
        );
        expect(
          File('${tmp.path}/CLAUDE.md').readAsStringSync(),
          '<!-- tm -->\n## tm\n<!-- /tm -->\n',
        );

        // Malformed markers exit 1 without overwriting the file.
        const broken = '<!-- dlens -->\nunclosed\n';
        File('${tmp.path}/BROKEN.md').writeAsStringSync(broken);
        err.clear();
        expect(
          runCli(
            ['setup', '--root', tmp.path, '--file=BROKEN.md'],
            out: out,
            err: err,
          ),
          1,
        );
        expect(err.toString(), contains('unmatched dlens setup marker'));
        expect(File('${tmp.path}/BROKEN.md').readAsStringSync(), broken);

        // Flag validation errors.
        err.clear();
        expect(runCli(const ['setup', '--bogus'], out: out, err: err), 1);
        expect(err.toString(), contains('unknown flag "--bogus"'));

        err.clear();
        expect(runCli(const ['setup', 'extra'], out: out, err: err), 1);
        expect(err.toString(), contains('unexpected argument "extra"'));

        err.clear();
        expect(runCli(const ['setup', '--file'], out: out, err: err), 1);
        expect(err.toString(), contains('--file expects a file path'));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('README.md managed block stays in sync, fenced markers are ignored, '
        'and --remove --dry-run reports empty deletion', () {
      expect(
        File('README.md').readAsStringSync().replaceAll('\r\n', '\n'),
        contains(renderSetupBlock()),
      );

      // Markers inside a Markdown fenced code block must not collide with
      // real top-level markers.
      final docWithExample =
          '''
# Guide

```markdown
${renderSetupBlock()}
```
''';
      final appended = applySetupSection(docWithExample);
      expect(appended.action, SetupAction.added);
      expect(applySetupSection(appended.content).action, SetupAction.unchanged);
      final removed = applySetupSection(appended.content, remove: true);
      expect(removed.action, SetupAction.removed);
      expect(removed.content, docWithExample);

      // --remove --dry-run accurately marks deletedEmpty when only the dlens
      // block is present.
      final tmp = Directory.systemTemp.createTempSync('dlens_setup_dry_');
      try {
        final out = StringBuffer();
        final err = StringBuffer();
        expect(runCli(['setup', '--root', tmp.path], out: out, err: err), 0);
        out.clear();
        expect(
          runCli(
            ['setup', '--root', tmp.path, '--remove', '--dry-run'],
            out: out,
            err: err,
          ),
          0,
        );
        expect(
          out.toString(),
          contains('[dry-run] removed AGENTS.md (empty after removing dlens'),
        );
        expect(File('${tmp.path}/AGENTS.md').existsSync(), isTrue);
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
