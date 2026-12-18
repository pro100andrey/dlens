/// Idempotent `AGENTS.md` marker-block management for `dlens setup`.
library;

import 'dart:io';

import 'paths.dart';

/// Opening HTML comment marker enclosing the managed `dlens` instructions.
const setupStartMarker = '<!-- dlens -->';

/// Closing HTML comment marker enclosing the managed `dlens` instructions.
const setupEndMarker = '<!-- /dlens -->';

/// Outcome action produced by [applySetupSection] and [runSetupForFile].
enum SetupAction {
  /// Target file did not exist and was created with the `dlens` block.
  created,

  /// Target file existed without markers and received the `dlens` block.
  added,

  /// Existing `<!-- dlens -->` block was rewritten with updated content.
  updated,

  /// Existing `<!-- dlens -->` block already matched [renderSetupBlock].
  unchanged,

  /// Existing `<!-- dlens -->` block was removed from the target file.
  removed,

  /// Removal was requested, but no `<!-- dlens -->` block was present.
  missing,
}

/// Pure result of applying or removing the `dlens` setup block on text.
final class SetupEditResult {
  /// Creates a [SetupEditResult].
  const SetupEditResult({required this.content, required this.action});

  /// Resulting file contents after applying the transformation.
  final String content;

  /// Action taken.
  final SetupAction action;
}

/// File-level outcome returned by [runSetupForFile].
final class SetupFileOutcome {
  /// Creates a [SetupFileOutcome].
  const SetupFileOutcome({
    required this.path,
    required this.resolvedPath,
    required this.action,
    this.deletedEmpty = false,
    this.error,
  });

  /// Original `--file` path argument as supplied by the caller.
  final String path;

  /// Resolved filesystem path.
  final String resolvedPath;

  /// Action performed (or planned in `--dry-run` / `--check` mode).
  final SetupAction action;

  /// Whether the file became empty after removal and was deleted from disk.
  final bool deletedEmpty;

  /// Error message if reading, validating markers, or writing failed.
  final String? error;

  /// Whether this outcome represents a pending change for `--check`.
  bool get hasPendingChange =>
      action != SetupAction.unchanged && action != SetupAction.missing;
}

/// Renders the canonical marker-wrapped `dlens` instruction block (without a
/// trailing newline).
String renderSetupBlock() =>
    '''
$setupStartMarker
## Dart dependency APIs are inspected with dlens

Public APIs of installed Dart/Flutter dependencies (barrels, constructors,
members, type hierarchies, and dependency edges) live in the real sources
resolved by `.dart_tool/package_config.json` — do not guess signatures from
memory or read raw files under `~/.pub-cache` first.

- Ultra-compact L0 package digest: `dlens map --summary --no-deprecated`
  (or `dlens map --packages=<pkg>` for full barrel and symbol lists).
- Exact contract cards (batchable): `dlens show <Symbol...> --docs`
  (supports `pkg.Symbol`, e.g. `dlens show analyzer.CompilationUnit`; add
  `--member-docs` for method/field/enum-value doc comments).
- Filtered search:
  `dlens search <terms> [pkg:<p>] [kind:<k>] [member:<m>] [barrel:<b>]`
  `[extends:<t>] [uses:<t>] [usedby:<t>] [--member-docs] --no-deprecated`
- Inheritance hierarchy: `dlens tree <Symbol> [pkg:<p>]`
- Only read raw source at the exact `source: path:line` from `dlens` when you
  need implementation details.

Written by `dlens setup` and rewritten whole by its next run; the
repository's own rules and checks belong outside these markers.
$setupEndMarker''';

/// Inserts, updates, or removes the `<!-- dlens -->` section in
/// [existingContent] (pass `null` if the target file does not exist).
///
/// Preserves existing CRLF (`\r\n`) line endings and throws [FormatException]
/// if markers are unmatched, reversed, or duplicated.
SetupEditResult applySetupSection(
  String? existingContent, {
  bool remove = false,
}) {
  final block = renderSetupBlock();
  if (existingContent == null) {
    if (remove) {
      return const SetupEditResult(content: '', action: SetupAction.missing);
    }
    return SetupEditResult(content: '$block\n', action: SetupAction.created);
  }

  final usesCrlf = existingContent.contains('\r\n');
  final normalized = existingContent.replaceAll('\r\n', '\n');
  final hasTrailingNewline = normalized.endsWith('\n');
  final body = hasTrailingNewline
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
  final lines = body.isEmpty && !hasTrailingNewline
      ? <String>[]
      : body.split('\n');

  final startIndices = <int>[];
  final endIndices = <int>[];
  var fenceChar = '';
  var fenceLen = 0;
  for (var i = 0; i < lines.length; i++) {
    final rawLine = lines[i];
    final fence = _parseCodeFence(rawLine);
    if (fence != null) {
      if (fenceChar.isEmpty) {
        if (fence.char != '`' || !fence.info.contains('`')) {
          fenceChar = fence.char;
          fenceLen = fence.length;
        }
      } else if (fence.char == fenceChar &&
          fence.length >= fenceLen &&
          fence.info.isEmpty) {
        fenceChar = '';
        fenceLen = 0;
      }
      continue;
    }
    if (fenceChar.isNotEmpty) {
      continue;
    }
    final trimmed = rawLine.trim();
    if (trimmed == setupStartMarker) {
      startIndices.add(i);
    } else if (trimmed == setupEndMarker) {
      endIndices.add(i);
    }
  }

  if (startIndices.length > 1 || endIndices.length > 1) {
    throw const FormatException('multiple dlens setup marker blocks found');
  }
  if (startIndices.length != endIndices.length) {
    throw const FormatException('unmatched dlens setup marker');
  }
  if (startIndices.isNotEmpty && endIndices.single < startIndices.single) {
    throw const FormatException(
      'dlens end marker appears before start marker',
    );
  }

  String restore(String lfText) =>
      usesCrlf ? lfText.replaceAll('\n', '\r\n') : lfText;

  if (remove) {
    if (startIndices.isEmpty) {
      return SetupEditResult(
        content: existingContent,
        action: SetupAction.missing,
      );
    }
    final start = startIndices.single;
    final end = endIndices.single;
    final before = lines.sublist(0, start);
    while (before.isNotEmpty && before.last.trim().isEmpty) {
      before.removeLast();
    }
    final after = lines.sublist(end + 1);
    var afterStart = 0;
    while (afterStart < after.length && after[afterStart].trim().isEmpty) {
      afterStart++;
    }
    final trimmedAfter = after.sublist(afterStart);

    final String nextNormalized;
    if (before.isEmpty && trimmedAfter.isEmpty) {
      nextNormalized = '';
    } else if (before.isEmpty) {
      nextNormalized = '${trimmedAfter.join('\n')}\n';
    } else if (trimmedAfter.isEmpty) {
      nextNormalized = '${before.join('\n')}\n';
    } else {
      nextNormalized = '${[...before, '', ...trimmedAfter].join('\n')}\n';
    }
    return SetupEditResult(
      content: restore(nextNormalized),
      action: SetupAction.removed,
    );
  }

  if (startIndices.isEmpty) {
    if (normalized.trim().isEmpty) {
      return SetupEditResult(
        content: restore('$block\n'),
        action: SetupAction.added,
      );
    }
    var trimmedEnd = normalized;
    while (trimmedEnd.endsWith('\n')) {
      trimmedEnd = trimmedEnd.substring(0, trimmedEnd.length - 1);
    }
    return SetupEditResult(
      content: restore('$trimmedEnd\n\n$block\n'),
      action: SetupAction.added,
    );
  }

  final start = startIndices.single;
  final end = endIndices.single;
  final updatedLines = <String>[
    ...lines.sublist(0, start),
    ...block.split('\n'),
    ...lines.sublist(end + 1),
  ];
  final nextNormalized = '${updatedLines.join('\n')}\n';
  final restored = restore(nextNormalized);
  final action = restored == existingContent
      ? SetupAction.unchanged
      : SetupAction.updated;
  return SetupEditResult(content: restored, action: action);
}

/// Applies [applySetupSection] to [path] resolved against [baseDir].
SetupFileOutcome runSetupForFile(
  String path, {
  required String baseDir,
  bool remove = false,
  bool dryRun = false,
  bool check = false,
}) {
  final targetPath = resolvePath(baseDir, path);
  final file = File(targetPath);

  String? existing;
  try {
    if (file.existsSync()) {
      existing = file.readAsStringSync();
    }
  } on FileSystemException catch (e) {
    return SetupFileOutcome(
      path: path,
      resolvedPath: targetPath,
      action: SetupAction.missing,
      error: 'cannot read "$path": ${e.message}',
    );
  }

  final SetupEditResult edit;
  try {
    edit = applySetupSection(existing, remove: remove);
  } on FormatException catch (e) {
    return SetupFileOutcome(
      path: path,
      resolvedPath: targetPath,
      action: SetupAction.missing,
      error: '"$path": ${e.message}',
    );
  }

  if (!dryRun &&
      !check &&
      edit.action != SetupAction.unchanged &&
      edit.action != SetupAction.missing) {
    try {
      if (remove && edit.content.isEmpty) {
        if (file.existsSync()) {
          file.deleteSync();
        }
        return SetupFileOutcome(
          path: path,
          resolvedPath: targetPath,
          action: edit.action,
          deletedEmpty: true,
        );
      }
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(edit.content);
    } on FileSystemException catch (e) {
      return SetupFileOutcome(
        path: path,
        resolvedPath: targetPath,
        action: edit.action,
        error: 'cannot write "$path": ${e.message}',
      );
    }
  }

  return SetupFileOutcome(
    path: path,
    resolvedPath: targetPath,
    action: edit.action,
    deletedEmpty: remove && edit.content.isEmpty && existing != null,
  );
}

({String char, int length, String info})? _parseCodeFence(String line) {
  var spaces = 0;
  while (spaces < line.length && spaces < 3 && line.codeUnitAt(spaces) == 32) {
    spaces++;
  }
  if (spaces >= line.length) {
    return null;
  }
  final first = line[spaces];
  if (first != '`' && first != '~') {
    return null;
  }
  var end = spaces;
  while (end < line.length && line[end] == first) {
    end++;
  }
  final len = end - spaces;
  if (len < 3) {
    return null;
  }
  return (char: first, length: len, info: line.substring(end).trim());
}
