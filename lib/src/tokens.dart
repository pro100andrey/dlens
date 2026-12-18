/// AST token-stream slicing, comment/doc extraction, deprecation detection,
/// and scope-aware signature type collection using `package:analyzer`.
library;

import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';

final _newlineIndentPattern = RegExp(r'[\r\n]+\s*');
final _whitespacePattern = RegExp(r'\s+');

/// First token of [node]'s declaration code, skipping doc comments and
/// metadata annotations.
Token firstCodeToken(AstNode node) {
  if (node is AnnotatedNode) {
    return node.firstTokenAfterCommentAndMetadata;
  }
  return node.beginToken;
}

/// Extracts single-line source code from [startToken] up to [endOffset]
/// using the scanner token stream so comments are naturally excluded without
/// breaking string interpolations, raw strings, or nested comments.
String sliceTokens(String source, Token startToken, int endOffset) {
  final out = StringBuffer();
  var token = startToken;
  var prevEnd = -1;
  while (!token.isEof && token.offset < endOffset) {
    if (!token.isSynthetic) {
      final end = token.end < endOffset ? token.end : endOffset;
      if (token.offset < end) {
        if (prevEnd != -1 && prevEnd < token.offset) {
          out.write(' ');
        }
        var text = token.end <= endOffset
            ? token.lexeme
            : source.substring(token.offset, end);
        if (text.contains('\n') || text.contains('\r')) {
          text = text.replaceAll(_newlineIndentPattern, ' ');
        }
        out.write(text);
        prevEnd = end;
      }
    }
    final next = token.next;
    if (next == null) {
      break;
    }
    token = next;
  }
  return out.toString().trim();
}

/// The end offset of a class-like header (before `{` or `;`).
int classBodyHeaderEnd(ClassBody body) => switch (body) {
  BlockClassBody(:final leftBracket) => leftBracket.offset,
  EmptyClassBody(:final semicolon) => semicolon.offset,
};

/// The end offset of an enum header (before `{` or `;`).
int enumBodyHeaderEnd(EnumBody body) => switch (body) {
  BlockEnumBody(:final leftBracket) => leftBracket.offset,
  EmptyEnumBody(:final semicolon) => semicolon.offset,
};

final _templateOpenPattern = RegExp(r'^\{@template\s+([^\s}]+)\}(.*)$');
final _templateInlinePattern = RegExp(
  r'\{@(?:template|endtemplate)[^}]*\}',
);
final _macroPattern = RegExp(r'^\{@macro\s+([^\s}]+)\}$');
final _macroAnyPattern = RegExp(r'\{@macro\s+([^\s}]+)\}');

/// Whether [text] contains any `{@macro <id>}` documentation directive.
bool hasMacroDirective(String text) => _macroAnyPattern.hasMatch(text);

/// Collects same-file `{@template <id>} ... {@endtemplate}` blocks referenced
/// by `{@macro <id>}` directives in [snippet] directly from [source] without
/// parsing the entire file AST.
Map<String, String> findDocTemplatesInSource(String source, String snippet) {
  final ids = <String>{
    for (final match in _macroAnyPattern.allMatches(snippet)) match.group(1)!,
  };
  if (ids.isEmpty) {
    return const {};
  }
  final templates = <String, String>{};
  const endTag = '{@endtemplate}';
  for (final id in ids) {
    final openPattern = RegExp(r'\{@template\s+' + RegExp.escape(id) + r'\}');
    for (final match in openPattern.allMatches(source)) {
      final idx = match.start;
      final lineStart = source.lastIndexOf('\n', idx) + 1;
      final openLineEnd = source.indexOf('\n', idx);
      final openLine = source
          .substring(lineStart, openLineEnd < 0 ? source.length : openLineEnd)
          .trim();
      final isLineDoc = openLine.startsWith('///');
      final isBlockDoc = openLine.startsWith('*') || openLine.startsWith('/**');
      if (!isLineDoc && !isBlockDoc) {
        continue;
      }
      final endMarker = source.indexOf(endTag, match.end);
      if (endMarker < 0) {
        break;
      }
      final blockEnd = source.indexOf('\n', endMarker);
      final rawBlock = source.substring(
        lineStart,
        blockEnd < 0 ? source.length : blockEnd,
      );
      final cleaned = <String>[];
      for (final rawLine in rawBlock.split('\n')) {
        var line = rawLine.trim();
        if (line.startsWith('///')) {
          line = line.substring(3).trim();
        } else if (line.startsWith('/**')) {
          line = line.substring(3).trim();
          if (line.endsWith('*/')) {
            line = line.substring(0, line.length - 2).trim();
          }
        } else if (isBlockDoc) {
          if (line.endsWith('*/')) {
            line = line.substring(0, line.length - 2).trim();
          }
          if (line.startsWith('*')) {
            line = line.substring(1).trim();
          }
        }
        cleaned.add(line);
      }
      _extractTemplatesFromLines(cleaned, templates);
      if (templates.containsKey(id)) {
        break;
      }
    }
  }
  return templates;
}

/// Collects same-file `{@template <id>} ... {@endtemplate}` blocks from
/// library directives, top-level declarations, and their members so
/// `{@macro <id>}` references can be expanded during doc extraction.
Map<String, String> collectDocTemplates(CompilationUnit unit) {
  final templates = <String, String>{};

  void collectFromNode(AnnotatedNode node) {
    final comment = node.documentationComment;
    if (comment == null || comment.hasNodoc) {
      return;
    }
    _extractTemplatesFromLines(_commentLines(comment), templates);
  }

  unit.directives.forEach(collectFromNode);
  for (final declaration in unit.declarations) {
    collectFromNode(declaration);
    if (declaration is ClassDeclaration) {
      declaration.body.members.forEach(collectFromNode);
    } else if (declaration is MixinDeclaration) {
      declaration.body.members.forEach(collectFromNode);
    } else if (declaration is ExtensionDeclaration) {
      declaration.body.members.forEach(collectFromNode);
    } else if (declaration is ExtensionTypeDeclaration) {
      declaration.body.members.forEach(collectFromNode);
    } else if (declaration is EnumDeclaration) {
      declaration.body.constants.forEach(collectFromNode);
      declaration.body.members.forEach(collectFromNode);
    }
  }
  return templates;
}

/// Extracts the first summary paragraph of [node]'s doc comment, stripping
/// Dartdoc directives (`{@template ...}`, `{@macro ...}`, `{@tool ...}`,
/// `{@image ...}`, `{@inject-html}`) and returning `null` if absent or
/// marked `@nodoc`.
///
/// When [templates] is supplied, a leading standalone `{@macro <id>}` is
/// expanded one level deep using matching templates from the same file.
/// Paragraphs longer than [maxLength] prefer the first complete sentence when
/// it fits, falling back to word-boundary truncation.
String? extractDocSummary(
  AnnotatedNode node, {
  int maxLength = 160,
  Map<String, String> templates = const {},
}) {
  final comment = node.documentationComment;
  if (comment == null || comment.hasNodoc) {
    return null;
  }
  return _extractSummaryFromLines(
    _commentLines(comment),
    maxLength: maxLength,
    templates: templates,
    allowMacroExpansion: true,
  );
}

List<String> _commentLines(Comment comment) {
  final lines = <String>[];
  for (final token in comment.tokens) {
    final lexeme = token.lexeme;
    if (lexeme.startsWith('///')) {
      lines.add(lexeme.substring(3).trim());
    } else if (lexeme.startsWith('/**')) {
      var body = lexeme.substring(3);
      if (body.endsWith('*/')) {
        body = body.substring(0, body.length - 2);
      }
      for (final rawLine in body.split('\n')) {
        var line = rawLine.trim();
        if (line.startsWith('*')) {
          line = line.substring(1).trim();
        }
        lines.add(line);
      }
    }
  }
  return lines;
}

void _extractTemplatesFromLines(
  List<String> lines,
  Map<String, String> target,
) {
  String? activeId;
  final current = <String>[];

  void finish() {
    if (activeId == null) {
      return;
    }
    target.putIfAbsent(activeId!, () => current.join('\n').trim());
    activeId = null;
    current.clear();
  }

  for (final rawLine in lines) {
    final trimmed = rawLine.trim();
    if (activeId == null) {
      final open = _templateOpenPattern.firstMatch(trimmed);
      if (open == null) {
        continue;
      }
      activeId = open.group(1);
      final trailing = (open.group(2) ?? '').trim();
      final endIdx = trailing.indexOf('{@endtemplate}');
      if (endIdx >= 0) {
        final beforeEnd = trailing.substring(0, endIdx).trim();
        if (beforeEnd.isNotEmpty) {
          current.add(beforeEnd);
        }
        finish();
      } else if (trailing.isNotEmpty) {
        current.add(trailing);
      }
      continue;
    }

    final endIdx = trimmed.indexOf('{@endtemplate}');
    if (endIdx >= 0) {
      final beforeEnd = trimmed.substring(0, endIdx).trim();
      if (beforeEnd.isNotEmpty) {
        current.add(beforeEnd);
      }
      finish();
      continue;
    }
    current.add(trimmed);
  }
  finish();
}

String? _extractSummaryFromLines(
  List<String> lines, {
  required int maxLength,
  required Map<String, String> templates,
  required bool allowMacroExpansion,
}) {
  final paragraph = <String>[];
  var inToolBlock = false;
  var inInjectHtmlBlock = false;

  for (final rawLine in lines) {
    var line = rawLine.trim();
    if (inToolBlock) {
      if (line.contains('{@end-tool}')) {
        inToolBlock = false;
      }
      continue;
    }
    if (inInjectHtmlBlock) {
      if (line.contains('{@end-inject-html}')) {
        inInjectHtmlBlock = false;
      }
      continue;
    }
    if (line.startsWith('{@tool ')) {
      if (!line.contains('{@end-tool}')) {
        inToolBlock = true;
      }
      continue;
    }
    if (line.startsWith('{@inject-html}')) {
      if (!line.contains('{@end-inject-html}')) {
        inInjectHtmlBlock = true;
      }
      continue;
    }
    if (line == '@nodoc' ||
        line.startsWith('@nodoc ') ||
        line == '{@nodoc}' ||
        line.startsWith('{@nodoc} ')) {
      return null;
    }
    if (allowMacroExpansion && paragraph.isEmpty) {
      final macroMatch = _macroPattern.firstMatch(line);
      if (macroMatch != null) {
        final tpl = templates[macroMatch.group(1)!];
        if (tpl != null) {
          final expanded = _extractSummaryFromLines(
            tpl.split('\n'),
            maxLength: maxLength,
            templates: const {},
            allowMacroExpansion: false,
          );
          if (expanded != null) {
            return expanded;
          }
        }
        continue;
      }
    }
    if (_isStandaloneDirective(line)) {
      continue;
    }
    line = line.replaceAll(_templateInlinePattern, '').trim();
    if (line.isEmpty || line.startsWith('```')) {
      if (paragraph.isNotEmpty) {
        break;
      }
      if (line.startsWith('```')) {
        break;
      }
      continue;
    }
    paragraph.add(line);
  }
  if (paragraph.isEmpty) {
    return null;
  }
  final summary = paragraph
      .join(' ')
      .replaceAll(_whitespacePattern, ' ')
      .trim();
  return _compactDocParagraph(summary, maxLength);
}

bool _isStandaloneDirective(String line) {
  const prefixes = [
    '{@template ',
    '{@endtemplate}',
    '{@macro ',
    '{@youtube ',
    '{@animation ',
    '{@image ',
    '{@category ',
    '{@subCategory ',
    '{@canonicalFor ',
    '{@example ',
    '@docImport ',
    '{@inject-html}',
    '{@end-inject-html}',
  ];
  return prefixes.any(line.startsWith);
}

String _safePrefix(String text, int maxCodeUnits) {
  var cut = maxCodeUnits.clamp(0, text.length);
  if (cut > 0 &&
      cut < text.length &&
      (text.codeUnitAt(cut - 1) & 0xFC00) == 0xD800) {
    cut--;
  }
  return text.substring(0, cut);
}

String _compactDocParagraph(String summary, int maxLength) {
  if (summary.length <= maxLength) {
    return summary;
  }
  final firstSentence = _firstSentence(summary);
  if (firstSentence != null && firstSentence.length <= maxLength) {
    return firstSentence;
  }
  if (maxLength <= 3) {
    return _safePrefix(summary, maxLength);
  }
  final limit = maxLength - 3;
  final spaceIdx = summary.lastIndexOf(' ', limit);
  final cut = spaceIdx >= maxLength ~/ 2 ? spaceIdx : limit;
  return '${_safePrefix(summary, cut).trimRight()}...';
}

String? _firstSentence(String text) {
  const abbrevs = ['e.g.', 'i.e.', 'etc.', 'vs.', 'cf.'];
  var inCode = false;
  var bracketDepth = 0;

  for (var i = 0; i < text.length; i++) {
    final codeUnit = text.codeUnitAt(i);
    if (codeUnit == 96) {
      // Backticks keep dotted code spans like `a.b` intact.
      inCode = !inCode;
      continue;
    }
    if (inCode) {
      continue;
    }
    if (codeUnit == 91) {
      // '[' opens a Dartdoc comment reference like [Foo.bar].
      bracketDepth++;
      continue;
    }
    if (codeUnit == 93) {
      if (bracketDepth > 0) {
        bracketDepth--;
      }
      continue;
    }
    if (bracketDepth > 0) {
      continue;
    }
    final isTerminator =
        codeUnit == 46 || codeUnit == 33 || codeUnit == 63; // '.', '!', '?'
    if (!isTerminator) {
      continue;
    }
    final atEnd = i + 1 == text.length;
    final nextIsSpace = !atEnd && text[i + 1].trim().isEmpty;
    if (!atEnd && !nextIsSpace) {
      continue;
    }
    if (codeUnit == 46 && _endsWithAbbrev(text, i, abbrevs)) {
      continue;
    }
    return text.substring(0, i + 1).trim();
  }
  return null;
}

bool _endsWithAbbrev(String text, int dotIndex, List<String> abbrevs) {
  final prefix = text.substring(0, dotIndex + 1).toLowerCase();
  for (final abbrev in abbrevs) {
    if (!prefix.endsWith(abbrev)) {
      continue;
    }
    final start = prefix.length - abbrev.length;
    if (start == 0) {
      return true;
    }
    final prev = prefix.codeUnitAt(start - 1);
    final isBoundary = prev == 32 || prev == 40 || prev == 91; // ' ', '(', '['
    if (isBoundary) {
      return true;
    }
  }
  return false;
}

/// Extracts `@deprecated` or `@Deprecated('...')` metadata from [node]
/// (including prefixed `@core.deprecated` / `@core.Deprecated(...)`),
/// ignoring capability-only constructors such as `@Deprecated.implement(...)`,
/// returning `null` if the node is not fully deprecated.
String? extractDeprecated(AnnotatedNode node) {
  for (final annotation in node.metadata) {
    final id = annotation.name;
    final name = id is PrefixedIdentifier ? id.identifier.name : id.name;
    if (name == 'deprecated' &&
        annotation.constructorName == null &&
        annotation.arguments == null) {
      return '';
    }
    if (name == 'Deprecated') {
      final ctor = annotation.constructorName?.name;
      if (ctor != null && ctor != 'new') {
        continue;
      }
      final args = annotation.arguments?.arguments;
      if (args == null || args.isEmpty) {
        return '';
      }
      final firstArg = args.first;
      final text = firstArg is StringLiteral && firstArg.stringValue != null
          ? firstArg.stringValue!
          : _unquoteFallback(firstArg.toSource().trim());
      final collapsed = text.replaceAll(_whitespacePattern, ' ').trim();
      if (collapsed.length <= 120) {
        return collapsed;
      }
      return '${_safePrefix(collapsed, 117)}...';
    }
  }
  return null;
}

/// Extracts `@internal` and `@visibleForTesting` metadata prefixes from [node]
/// (including prefixed `@meta.internal` / `@meta.visibleForTesting`), returning
/// a trailing-space prefix or `''` when neither annotation is present.
String extractRestrictionTags(AnnotatedNode node) {
  var hasInternal = false;
  var hasVisibleForTesting = false;
  for (final annotation in node.metadata) {
    if (annotation.constructorName != null || annotation.arguments != null) {
      continue;
    }
    final id = annotation.name;
    final name = id is PrefixedIdentifier ? id.identifier.name : id.name;
    if (name == 'internal') {
      hasInternal = true;
    } else if (name == 'visibleForTesting') {
      hasVisibleForTesting = true;
    }
  }
  if (!hasInternal && !hasVisibleForTesting) {
    return '';
  }
  return '${hasInternal ? '@internal ' : ''}'
      '${hasVisibleForTesting ? '@visibleForTesting ' : ''}';
}

String _memberTagPrefix(AnnotatedNode node) {
  final depTag = extractDeprecated(node) != null ? '@deprecated ' : '';
  final restrictTag = extractRestrictionTags(node);
  return '$depTag$restrictTag';
}

/// Formats a variable declaration, replacing overly long initializers
/// with `/* ... */` to keep contract cards compact.
String formatVariable(
  String source,
  VariableDeclaration variable, {
  int maxInitLength = 80,
}) {
  final name = variable.name.lexeme;
  final initializer = variable.initializer;
  if (initializer == null) {
    return name;
  }
  final initText = sliceTokens(source, initializer.beginToken, initializer.end);
  if (initText.length <= maxInitLength) {
    return '$name = $initText';
  }
  return '$name = /* ... */';
}

/// Formats an [EnumConstantDeclaration] cleanly without metadata annotations,
/// compacting oversized argument lists.
String formatEnumConstant(
  String source,
  EnumConstantDeclaration constant, {
  int maxArgLength = 40,
}) {
  final tag = _memberTagPrefix(constant);
  final name = constant.name.lexeme;
  final args = constant.arguments;
  if (args == null) {
    return '$tag$name';
  }
  final typeArgs = args.typeArguments;
  final typeSuffix = typeArgs == null
      ? ''
      : sliceTokens(source, typeArgs.beginToken, typeArgs.end);
  final selector = args.constructorSelector;
  final selectorSuffix = selector == null
      ? ''
      : sliceTokens(source, selector.beginToken, selector.end);
  final argList = args.argumentList;
  final argText = sliceTokens(source, argList.beginToken, argList.end);
  final compactArgs = argText.length <= maxArgLength ? argText : '(/* ... */)';
  return '$tag$name$typeSuffix$selectorSuffix$compactArgs';
}

/// A formatted public member signature paired with its optional doc summary.
final class MemberEntry {
  /// Creates a [MemberEntry].
  const MemberEntry(this.signature, {this.doc});

  /// Verbatim single-line member signature.
  final String signature;

  /// Optional doc summary for this member, or `null` when absent/excluded.
  final String? doc;
}

/// Extracts public constructor, method, and field [MemberEntry] items from
/// [members], optionally paired with single-line doc summaries.
List<MemberEntry> memberEntries(
  String source,
  List<ClassMember> members, {
  bool includeDocs = false,
  Map<String, String> templates = const {},
  int maxDocLength = 120,
}) {
  final out = <MemberEntry>[];
  String? docFor(AnnotatedNode node) => includeDocs
      ? extractDocSummary(node, maxLength: maxDocLength, templates: templates)
      : null;

  for (final member in members) {
    if (member is ConstructorDeclaration) {
      final name = member.name?.lexeme;
      if (name != null && name.startsWith('_')) {
        continue;
      }
      final signature = sliceTokens(
        source,
        firstCodeToken(member),
        member.parameters.end,
      );
      final tag = _memberTagPrefix(member);
      out.add(MemberEntry('$tag$signature;', doc: docFor(member)));
    } else if (member is MethodDeclaration) {
      if (member.name.lexeme.startsWith('_')) {
        continue;
      }
      final signature = sliceTokens(
        source,
        firstCodeToken(member),
        member.body.offset,
      );
      final tag = _memberTagPrefix(member);
      out.add(MemberEntry('$tag$signature;', doc: docFor(member)));
    } else if (member is FieldDeclaration) {
      final variables = member.fields.variables
          .where((variable) => !variable.name.lexeme.startsWith('_'))
          .toList(growable: false);
      if (variables.isEmpty) {
        continue;
      }
      final prefix = sliceTokens(
        source,
        firstCodeToken(member),
        member.fields.variables.first.offset,
      );
      final formatted = variables
          .map((variable) => formatVariable(source, variable))
          .join(', ');
      final tag = _memberTagPrefix(member);
      out.add(MemberEntry('$tag$prefix $formatted;', doc: docFor(member)));
    }
  }
  return out;
}

/// Extracts public constructor, method, and field signatures from [members].
List<String> memberLines(String source, List<ClassMember> members) => [
  for (final entry in memberEntries(source, members)) entry.signature,
];

/// Kind string for a [ClassDeclaration], preserving Dart 3 modifiers.
String classKind(ClassDeclaration declaration) => _classModifiersKind(
  sealed: declaration.sealedKeyword != null,
  abstract: declaration.abstractKeyword != null,
  base: declaration.baseKeyword != null,
  iface: declaration.interfaceKeyword != null,
  isFinal: declaration.finalKeyword != null,
  isMixin: declaration.mixinKeyword != null,
);

/// Kind string for a [ClassTypeAlias], preserving Dart 3 modifiers.
String classAliasKind(ClassTypeAlias alias) => _classModifiersKind(
  sealed: alias.sealedKeyword != null,
  abstract: alias.abstractKeyword != null,
  base: alias.baseKeyword != null,
  iface: alias.interfaceKeyword != null,
  isFinal: alias.finalKeyword != null,
  isMixin: alias.mixinKeyword != null,
);

/// Kind string for a [MixinDeclaration].
String mixinKind(MixinDeclaration declaration) =>
    declaration.baseKeyword != null ? 'base mixin' : 'mixin';

String _classModifiersKind({
  required bool sealed,
  required bool abstract,
  required bool base,
  required bool iface,
  required bool isFinal,
  required bool isMixin,
}) {
  if (sealed) {
    return 'sealed class';
  }
  final parts = <String>[
    if (abstract) 'abstract',
    if (base) 'base',
    if (iface) 'interface',
    if (isFinal) 'final',
    if (isMixin) 'mixin',
    'class',
  ];
  return parts.join(' ');
}

/// Collects bare supertype names directly from AST [NamedType] nodes.
List<String> supertypeNames({
  NamedType? superclass,
  ExtendsClause? extendsClause,
  WithClause? withClause,
  ImplementsClause? implementsClause,
}) => [
  if (superclass != null) superclass.name.lexeme,
  if (extendsClause != null) extendsClause.superclass.name.lexeme,
  if (withClause != null)
    for (final type in withClause.mixinTypes) type.name.lexeme,
  if (implementsClause != null)
    for (final type in implementsClause.interfaces) type.name.lexeme,
];

/// Result of collecting type references and import-prefixed targets
/// from a declaration's public signature.
final class SignatureRefs {
  /// Creates a [SignatureRefs] result.
  const SignatureRefs(this.references, this.prefixedTargets);

  /// Sorted bare type names referenced in the public signature.
  final List<String> references;

  /// Map of unambiguously prefixed type names to their imported packages.
  final Map<String, String> prefixedTargets;
}

/// Walks a declaration's public signature without descending into private
/// members, function bodies, initializers, default values, annotations,
/// comments, or declared generic type parameters.
final class SignatureTypes extends RecursiveAstVisitor<void> {
  /// Creates a visitor using [_prefixToPackage] to resolve import prefixes.
  SignatureTypes(this._prefixToPackage);

  final Map<String, String> _prefixToPackage;
  final Set<String> _found = {};
  final Map<String, String> _prefixedTargets = {};
  final Set<String> _unprefixedNames = {};
  final Set<String> _ambiguousPrefixed = {};
  final _typeParamScopes = [<String>{}];

  bool _isTypeParam(String name) =>
      _typeParamScopes.any((scope) => scope.contains(name));

  void _withScope(TypeParameterList? params, void Function() body) {
    final added = <String>{
      if (params != null)
        for (final tp in params.typeParameters) tp.name.lexeme,
    };
    _typeParamScopes.add(added);
    try {
      body();
    } finally {
      _typeParamScopes.removeLast();
    }
  }

  @override
  void visitTypeParameterList(TypeParameterList node) {
    for (final tp in node.typeParameters) {
      _typeParamScopes.last.add(tp.name.lexeme);
    }
    super.visitTypeParameterList(node);
  }

  @override
  void visitPrimaryConstructorDeclaration(PrimaryConstructorDeclaration node) {
    node.typeParameters?.accept(this);
    final isPrivateCtor =
        node.constructorName?.name.lexeme.startsWith('_') ?? false;
    final parent = node.parent;
    if (parent is ExtensionTypeDeclaration) {
      if (!isPrivateCtor) {
        node.formalParameters.accept(this);
      } else {
        for (final param in node.formalParameters.parameters) {
          final paramName = param.name?.lexeme;
          if (paramName != null && !paramName.startsWith('_')) {
            param.accept(this);
          }
        }
      }
      return;
    }
    if (parent is EnumDeclaration || isPrivateCtor) {
      for (final param in node.formalParameters.parameters) {
        final paramName = param.name?.lexeme;
        if (param.constFinalOrVarKeyword != null &&
            paramName != null &&
            !paramName.startsWith('_')) {
          param.accept(this);
        }
      }
      return;
    }
    node.formalParameters.accept(this);
  }

  @override
  void visitConstructorDeclaration(ConstructorDeclaration node) {
    final name = node.name?.lexeme;
    if (name != null && name.startsWith('_')) {
      return;
    }
    node.parameters.accept(this);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (node.name.lexeme.startsWith('_')) {
      return;
    }
    _withScope(node.typeParameters, () {
      node.returnType?.accept(this);
      node.typeParameters?.accept(this);
      node.parameters?.accept(this);
    });
  }

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    if (node.fields.variables.every((v) => v.name.lexeme.startsWith('_'))) {
      return;
    }
    node.fields.type?.accept(this);
  }

  @override
  void visitTopLevelVariableDeclaration(TopLevelVariableDeclaration node) {
    if (node.variables.variables.every((v) => v.name.lexeme.startsWith('_'))) {
      return;
    }
    node.variables.type?.accept(this);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    _withScope(node.functionExpression.typeParameters, () {
      node.returnType?.accept(this);
      node.functionExpression.typeParameters?.accept(this);
      node.functionExpression.parameters?.accept(this);
    });
  }

  @override
  void visitGenericFunctionType(GenericFunctionType node) {
    _withScope(node.typeParameters, () => super.visitGenericFunctionType(node));
  }

  @override
  void visitFunctionTypeAlias(FunctionTypeAlias node) {
    _withScope(node.typeParameters, () => super.visitFunctionTypeAlias(node));
  }

  @override
  void visitGenericTypeAlias(GenericTypeAlias node) {
    _withScope(node.typeParameters, () => super.visitGenericTypeAlias(node));
  }

  @override
  void visitClassTypeAlias(ClassTypeAlias node) {
    _withScope(node.typeParameters, () => super.visitClassTypeAlias(node));
  }

  @override
  void visitFunctionTypedFormalParameterSuffix(
    FunctionTypedFormalParameterSuffix node,
  ) {
    _withScope(
      node.typeParameters,
      () => super.visitFunctionTypedFormalParameterSuffix(node),
    );
  }

  @override
  void visitNamedType(NamedType node) {
    final name = node.name.lexeme;
    if (name != 'void' && !name.startsWith('_') && !_isTypeParam(name)) {
      _found.add(name);
      final prefix = node.importPrefix?.name.lexeme;
      if (prefix != null) {
        final targetPkg = _prefixToPackage[prefix];
        if (targetPkg != null && !_ambiguousPrefixed.contains(name)) {
          final existing = _prefixedTargets[name];
          if (_unprefixedNames.contains(name) ||
              (existing != null && existing != targetPkg)) {
            _ambiguousPrefixed.add(name);
            _prefixedTargets.remove(name);
          } else {
            _prefixedTargets[name] = targetPkg;
          }
        }
      } else {
        _unprefixedNames.add(name);
        if (_prefixedTargets.containsKey(name)) {
          _ambiguousPrefixed.add(name);
          _prefixedTargets.remove(name);
        }
      }
    }
    super.visitNamedType(node);
  }

  @override
  void visitBlockFunctionBody(BlockFunctionBody node) {
    // Bodies carry no public edges.
  }

  @override
  void visitExpressionFunctionBody(ExpressionFunctionBody node) {
    // Arrow bodies are implementation, not contract.
  }

  @override
  void visitPrimaryConstructorBody(PrimaryConstructorBody node) {
    // Primary constructor bodies/initializers are implementation.
  }

  @override
  void visitEnumConstantDeclaration(EnumConstantDeclaration node) {
    // Constant constructor arguments do not create type-contract edges.
  }

  @override
  void visitFormalParameterDefaultClause(FormalParameterDefaultClause node) {
    // Default parameter values are implementation details.
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    // Type annotations live on the parent VariableDeclarationList;
    // the initializer is implementation.
  }

  @override
  void visitAnnotation(Annotation node) {
    // Metadata arguments do not create type-contract edges.
  }

  @override
  void visitComment(Comment node) {
    // Doc references do not create type-contract edges.
  }

  /// Collects sorted type references and resolved prefixed targets.
  static SignatureRefs collect(
    AstNode declaration, {
    Map<String, String> prefixToPackage = const {},
  }) {
    final visitor = SignatureTypes(prefixToPackage);
    declaration.accept(visitor);
    final refs = visitor._found.toList(growable: false)..sort();
    return SignatureRefs(refs, visitor._prefixedTargets);
  }
}

String _unquoteFallback(String raw) {
  if (raw.length >= 2 &&
      ((raw.startsWith("'") && raw.endsWith("'")) ||
          (raw.startsWith('"') && raw.endsWith('"')))) {
    return raw.substring(1, raw.length - 1);
  }
  return raw;
}
