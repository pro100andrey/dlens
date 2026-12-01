/// On-demand AST member documentation extraction for `dlens show --member-docs`
/// and `dlens search --member-docs`.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

import 'model.dart';
import 'tokens.dart';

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
/// once.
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
    final unit = parseString(
      content: source,
      path: path,
      throwIfDiagnostics: false,
    ).unit;
    final templates = collectDocTemplates(unit);
    final candidates = _collectCandidates(unit);
    if (candidates.isEmpty) {
      continue;
    }

    for (final symbol in entry.value) {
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
