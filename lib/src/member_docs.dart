/// On-demand AST member documentation extraction for `dlens show --member-docs`
/// and `dlens search --member-docs`.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

import 'model.dart';
import 'tokens.dart';

final _latestFeatureSet = FeatureSet.latestLanguageVersion();

/// Threshold above which single-declaration slicing avoids full-file parsing.
const int _snippetThresholdBytes = 64 * 1024;
const _maxSymbolsForSnippet = 4;
const int _maxScanChars = 512 * 1024;
final _whitespaceSplit = RegExp(r'\s+');
const _declarationModifiers = <String>{
  'abstract',
  'sealed',
  'base',
  'interface',
  'final',
  'mixin',
  'augment',
  'inline',
};

/// On-demand member documentation summaries extracted for an [ApiSymbol].
final class SymbolMemberDocs {
  /// Creates a [SymbolMemberDocs] bundle.
  const SymbolMemberDocs({
    this.bySignature = const {},
    this.enumValueDocs = const {},
  });

  /// Empty member documentation record.
  static const empty = SymbolMemberDocs();

  /// Map from verbatim member signature to its compact single-line doc summary.
  final Map<String, String> bySignature;

  /// Map from enum constant name to its compact single-line doc summary.
  final Map<String, String> enumValueDocs;

  /// Whether no member or enum constant documentation was found.
  bool get isEmpty => bySignature.isEmpty && enumValueDocs.isEmpty;
}

/// Lazily extracts member-level documentation summaries from [ApiSymbol.path]
/// only for [symbols] that expose members, parsing each unique file at most
/// once and slicing single declarations on large files.
///
/// Optional [sourceOverrides] (keyed by [ApiSymbol.path]) allows unit tests
/// and programmatic callers to supply in-memory sources without touching disk.
Map<ApiSymbol, SymbolMemberDocs> extractMemberDocs(
  Iterable<ApiSymbol> symbols, {
  Map<String, String> sourceOverrides = const {},
  int maxDocLength = 120,
}) {
  final byPath = <String, List<ApiSymbol>>{};
  for (final symbol in symbols) {
    if (symbol.members.isEmpty) {
      continue;
    }
    byPath.putIfAbsent(symbol.path, () => []).add(symbol);
  }
  if (byPath.isEmpty) {
    return Map<ApiSymbol, SymbolMemberDocs>.identity();
  }

  final out = Map<ApiSymbol, SymbolMemberDocs>.identity();
  for (final entry in byPath.entries) {
    final path = entry.key;
    final source = _readSource(path, sourceOverrides);
    if (source == null) {
      continue;
    }
    final fileSymbols = entry.value;
    final List<ApiSymbol> fallbackSymbols;

    if (source.length > _snippetThresholdBytes &&
        fileSymbols.length <= _maxSymbolsForSnippet) {
      fallbackSymbols = <ApiSymbol>[];
      for (final symbol in fileSymbols) {
        final docs = _tryExtractFromSnippet(
          source: source,
          path: path,
          symbol: symbol,
          maxDocLength: maxDocLength,
        );
        if (docs == null) {
          fallbackSymbols.add(symbol);
        } else if (!docs.isEmpty) {
          out[symbol] = docs;
        }
      }
    } else {
      fallbackSymbols = fileSymbols;
    }

    if (fallbackSymbols.isEmpty) {
      continue;
    }

    final unit = parseString(
      content: source,
      path: path,
      featureSet: _latestFeatureSet,
      throwIfDiagnostics: false,
    ).unit;
    final templates = hasMacroDirective(source)
        ? collectDocTemplates(unit)
        : const <String, String>{};
    final candidates = _collectCandidates(unit);
    if (candidates.isEmpty) {
      continue;
    }

    for (final symbol in fallbackSymbols) {
      final decl = _matchCandidate(symbol, candidates);
      if (decl == null) {
        continue;
      }
      final extracted = _extractForDeclaration(
        source: source,
        symbol: symbol,
        declaration: decl,
        templates: templates,
        maxDocLength: maxDocLength,
      );
      if (!extracted.isEmpty) {
        out[symbol] = extracted;
      }
    }
  }
  return out;
}

SymbolMemberDocs? _tryExtractFromSnippet({
  required String source,
  required String path,
  required ApiSymbol symbol,
  required int maxDocLength,
}) {
  final snippet = _extractDeclarationSlice(source, symbol.line);
  if (snippet == null) {
    return null;
  }
  final parseResult = parseString(
    content: snippet,
    path: path,
    featureSet: _latestFeatureSet,
    throwIfDiagnostics: false,
  );
  if (parseResult.errors.isNotEmpty) {
    return null;
  }
  final unit = parseResult.unit;
  final candidates = _collectCandidates(unit);
  if (candidates.isEmpty) {
    return null;
  }
  CompilationUnitMember? matchedDecl;
  for (final candidate in candidates) {
    if (candidate.name == symbol.name && candidate.kind == symbol.kind) {
      matchedDecl = candidate.node;
      break;
    }
  }
  if (matchedDecl == null) {
    return null;
  }
  final templates = hasMacroDirective(snippet)
      ? findDocTemplatesInSource(source, snippet)
      : const <String, String>{};
  return _extractForDeclaration(
    source: snippet,
    symbol: symbol,
    declaration: matchedDecl,
    templates: templates,
    maxDocLength: maxDocLength,
  );
}

String? _extractDeclarationSlice(String source, int targetLine) {
  final declLineStart = _lineStartOffset(source, targetLine);
  if (declLineStart == null) {
    return null;
  }
  final sliceStart = _walkBackToModifiers(source, declLineStart);
  final sliceEnd = _scanDeclarationEnd(source, declLineStart);
  if (sliceEnd == null || sliceEnd <= declLineStart) {
    return null;
  }
  return source.substring(sliceStart, sliceEnd);
}

int? _lineStartOffset(String source, int targetLine) {
  if (targetLine < 1) {
    return null;
  }
  if (targetLine == 1) {
    return 0;
  }
  var line = 1;
  var pos = 0;
  while (pos < source.length) {
    final nextNl = source.indexOf('\n', pos);
    if (nextNl < 0) {
      return null;
    }
    line++;
    pos = nextNl + 1;
    if (line == targetLine) {
      return pos;
    }
  }
  return null;
}

int _walkBackToModifiers(String source, int declLineStart) {
  var sliceStart = declLineStart;
  var pos = declLineStart;

  while (pos > 0) {
    final prevNl = pos >= 2 ? source.lastIndexOf('\n', pos - 2) : -1;
    final prevLineStart = prevNl < 0 ? 0 : prevNl + 1;
    var prevLineEnd = pos - 1;
    if (prevLineEnd > prevLineStart &&
        source.codeUnitAt(prevLineEnd - 1) == 13) {
      prevLineEnd--;
    }
    final trimmed = source.substring(prevLineStart, prevLineEnd).trim();
    if (trimmed.isEmpty) {
      break;
    }
    final tokens = trimmed.split(_whitespaceSplit);
    if (tokens.every(_declarationModifiers.contains)) {
      sliceStart = prevLineStart;
      pos = prevLineStart;
      continue;
    }
    break;
  }
  return sliceStart;
}

final class _StringFrame {
  _StringFrame(this.quote, {required this.isTriple, required this.isRaw});

  final int quote;
  final bool isTriple;
  final bool isRaw;
  var interpBraceDepth = 0;
}

int? _scanDeclarationEnd(String source, int startPos) {
  final limit = (startPos + _maxScanChars) < source.length
      ? startPos + _maxScanChars
      : source.length;
  var i = startPos;
  var inLineComment = false;
  var blockCommentDepth = 0;
  var braceDepth = 0;
  var parenDepth = 0;
  var bracketDepth = 0;
  var sawBodyBrace = false;
  final stringStack = <_StringFrame>[];

  while (i < limit) {
    final ch = source.codeUnitAt(i);

    if (inLineComment) {
      if (ch == 10) {
        inLineComment = false;
      }
      i++;
      continue;
    }
    if (blockCommentDepth > 0) {
      if (ch == 47 && i + 1 < limit && source.codeUnitAt(i + 1) == 42) {
        blockCommentDepth++;
        i += 2;
      } else if (ch == 42 && i + 1 < limit && source.codeUnitAt(i + 1) == 47) {
        blockCommentDepth--;
        i += 2;
      } else {
        i++;
      }
      continue;
    }
    if (stringStack.isNotEmpty && stringStack.last.interpBraceDepth == 0) {
      final frame = stringStack.last;
      if (!frame.isRaw && ch == 92) {
        i += 2;
        continue;
      }
      if (ch == frame.quote) {
        if (frame.isTriple) {
          if (i + 2 < limit &&
              source.codeUnitAt(i + 1) == frame.quote &&
              source.codeUnitAt(i + 2) == frame.quote) {
            stringStack.removeLast();
            i += 3;
            continue;
          }
        } else {
          stringStack.removeLast();
          i++;
          continue;
        }
      }
      if (!frame.isRaw &&
          ch == 36 &&
          i + 1 < limit &&
          source.codeUnitAt(i + 1) == 123) {
        frame.interpBraceDepth = 1;
        i += 2;
        continue;
      }
      i++;
      continue;
    }

    // Outside comments and string literals (or inside `${...}` interpolation).
    if (ch == 47 && i + 1 < limit) {
      final next = source.codeUnitAt(i + 1);
      if (next == 47) {
        inLineComment = true;
        i += 2;
        continue;
      }
      if (next == 42) {
        blockCommentDepth = 1;
        i += 2;
        continue;
      }
    }
    if (ch == 114 && i + 1 < limit && !_isIdentBefore(source, startPos, i)) {
      final next = source.codeUnitAt(i + 1);
      if (next == 39 || next == 34) {
        final isTriple =
            i + 3 < limit &&
            source.codeUnitAt(i + 2) == next &&
            source.codeUnitAt(i + 3) == next;
        stringStack.add(_StringFrame(next, isTriple: isTriple, isRaw: true));
        i += isTriple ? 4 : 2;
        continue;
      }
    }
    if (ch == 39 || ch == 34) {
      final isTriple =
          i + 2 < limit &&
          source.codeUnitAt(i + 1) == ch &&
          source.codeUnitAt(i + 2) == ch;
      stringStack.add(_StringFrame(ch, isTriple: isTriple, isRaw: false));
      i += isTriple ? 3 : 1;
      continue;
    }

    if (stringStack.isNotEmpty) {
      if (ch == 123) {
        stringStack.last.interpBraceDepth++;
      } else if (ch == 125) {
        stringStack.last.interpBraceDepth--;
      }
      i++;
      continue;
    }

    if (ch == 123) {
      if (braceDepth == 0 && parenDepth == 0 && bracketDepth == 0) {
        sawBodyBrace = true;
      }
      braceDepth++;
    } else if (ch == 125) {
      if (braceDepth > 0) {
        braceDepth--;
        if (sawBodyBrace &&
            braceDepth == 0 &&
            parenDepth == 0 &&
            bracketDepth == 0) {
          return i + 1;
        }
      }
    } else if (ch == 40) {
      parenDepth++;
    } else if (ch == 41) {
      if (parenDepth > 0) {
        parenDepth--;
      }
    } else if (ch == 91) {
      bracketDepth++;
    } else if (ch == 93) {
      if (bracketDepth > 0) {
        bracketDepth--;
      }
    } else if (!sawBodyBrace &&
        braceDepth == 0 &&
        parenDepth == 0 &&
        bracketDepth == 0 &&
        ch == 59) {
      return i + 1;
    }
    i++;
  }
  return null;
}

bool _isIdentBefore(String source, int startPos, int pos) {
  if (pos <= startPos) {
    return false;
  }
  final cu = source.codeUnitAt(pos - 1);
  return (cu >= 97 && cu <= 122) ||
      (cu >= 65 && cu <= 90) ||
      (cu >= 48 && cu <= 57) ||
      cu == 95 ||
      cu == 36;
}

String? _readSource(String path, Map<String, String> sourceOverrides) {
  final override = sourceOverrides[path];
  if (override != null) {
    return override;
  }
  try {
    final file = File(path);
    if (!file.existsSync()) {
      return null;
    }
    return file.readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

final class _DeclCandidate {
  const _DeclCandidate({
    required this.name,
    required this.kind,
    required this.line,
    required this.node,
  });

  final String name;
  final String kind;
  final int line;
  final CompilationUnitMember node;
}

List<_DeclCandidate> _collectCandidates(CompilationUnit unit) {
  final out = <_DeclCandidate>[];
  for (final declaration in unit.declarations) {
    if (declaration is ClassDeclaration) {
      out.add(
        _DeclCandidate(
          name: declaration.namePart.typeName.lexeme,
          kind: classKind(declaration),
          line: unit.lineInfo
              .getLocation(declaration.classKeyword.offset)
              .lineNumber,
          node: declaration,
        ),
      );
    } else if (declaration is MixinDeclaration) {
      out.add(
        _DeclCandidate(
          name: declaration.name.lexeme,
          kind: mixinKind(declaration),
          line: unit.lineInfo
              .getLocation(declaration.mixinKeyword.offset)
              .lineNumber,
          node: declaration,
        ),
      );
    } else if (declaration is ExtensionDeclaration) {
      final name = declaration.name?.lexeme;
      if (name == null) {
        continue;
      }
      out.add(
        _DeclCandidate(
          name: name,
          kind: 'extension',
          line: unit.lineInfo
              .getLocation(declaration.extensionKeyword.offset)
              .lineNumber,
          node: declaration,
        ),
      );
    } else if (declaration is ExtensionTypeDeclaration) {
      out.add(
        _DeclCandidate(
          name: declaration.namePart.typeName.lexeme,
          kind: 'extension type',
          line: unit.lineInfo
              .getLocation(declaration.extensionKeyword.offset)
              .lineNumber,
          node: declaration,
        ),
      );
    } else if (declaration is EnumDeclaration) {
      out.add(
        _DeclCandidate(
          name: declaration.namePart.typeName.lexeme,
          kind: 'enum',
          line: unit.lineInfo
              .getLocation(declaration.enumKeyword.offset)
              .lineNumber,
          node: declaration,
        ),
      );
    }
  }
  return out;
}

CompilationUnitMember? _matchCandidate(
  ApiSymbol symbol,
  List<_DeclCandidate> candidates,
) {
  _DeclCandidate? byKind;
  _DeclCandidate? byName;
  for (final candidate in candidates) {
    if (candidate.name != symbol.name) {
      continue;
    }
    byName ??= candidate;
    if (candidate.kind == symbol.kind) {
      byKind ??= candidate;
      if (candidate.line == symbol.line) {
        return candidate.node;
      }
    }
  }
  return (byKind ?? byName)?.node;
}

SymbolMemberDocs _extractForDeclaration({
  required String source,
  required ApiSymbol symbol,
  required CompilationUnitMember declaration,
  required Map<String, String> templates,
  required int maxDocLength,
}) {
  final allowedMembers = symbol.members.toSet();
  final enumValueDocs = <String, String>{};
  final List<MemberEntry> entries;

  if (declaration is EnumDeclaration) {
    for (final constant in declaration.body.constants) {
      final doc = extractDocSummary(
        constant,
        maxLength: maxDocLength,
        templates: templates,
      );
      if (doc != null) {
        enumValueDocs[constant.name.lexeme] = doc;
      }
    }
    entries = memberEntries(
      source,
      declaration.body.members,
      includeDocs: true,
      templates: templates,
      maxDocLength: maxDocLength,
    );
  } else {
    final body = _classBodyOf(declaration);
    if (body == null) {
      return SymbolMemberDocs.empty;
    }
    entries = memberEntries(
      source,
      body.members,
      includeDocs: true,
      templates: templates,
      maxDocLength: maxDocLength,
    );
  }

  final bySignature = <String, String>{
    for (final entry in entries)
      if (entry.doc != null && allowedMembers.contains(entry.signature))
        entry.signature: entry.doc!,
  };
  return SymbolMemberDocs(
    bySignature: bySignature,
    enumValueDocs: enumValueDocs,
  );
}

ClassBody? _classBodyOf(CompilationUnitMember declaration) {
  if (declaration is ClassDeclaration) {
    return declaration.body;
  }
  if (declaration is MixinDeclaration) {
    return declaration.body;
  }
  if (declaration is ExtensionDeclaration) {
    return declaration.body;
  }
  if (declaration is ExtensionTypeDeclaration) {
    return declaration.body;
  }
  return null;
}
