/// Query parsing, filtering, ranking, exact symbol resolution, and typo
/// suggestions.
library;

import 'dart:math' as math;

import 'index.dart';
import 'model.dart';

final _whitespaceSplitPattern = RegExp(r'\s+');

/// Display and filtering options for `dlens search` and `dlens show`.
final class SearchOptions {
  /// Creates a [SearchOptions] bundle.
  const SearchOptions({
    this.cardLimit = 10,
    this.edgeLimit = 15,
    this.limitGiven = false,
    this.showDocs = false,
    this.showMemberDocs = false,
    this.asJson = false,
    this.help = false,
    this.excludeDeprecated = false,
    this.deprecatedOnly = false,
  });

  /// Maximum number of full contract cards emitted by `search`.
  final int cardLimit;

  /// Maximum number of edges printed per edge line (`supertypes`, `subtypes`,
  /// `uses`, `used by`).
  final int edgeLimit;

  /// Whether `--limit` was explicitly provided on the CLI.
  final bool limitGiven;

  /// Whether to include documentation summaries in output (and search docs).
  final bool showDocs;

  /// Whether to extract and render member-level doc comments on demand.
  final bool showMemberDocs;

  /// Whether to emit machine-readable JSON instead of Markdown.
  final bool asJson;

  /// Whether `--help` / `-h` was requested.
  final bool help;

  /// Whether to exclude `@deprecated` / `@Deprecated` symbols.
  final bool excludeDeprecated;

  /// Whether to show only deprecated symbols.
  final bool deprecatedOnly;

  /// Returns a copy of these options with the specified fields updated.
  SearchOptions copyWith({
    int? cardLimit,
    int? edgeLimit,
    bool? limitGiven,
    bool? showDocs,
    bool? showMemberDocs,
    bool? asJson,
    bool? help,
    bool? excludeDeprecated,
    bool? deprecatedOnly,
  }) => SearchOptions(
    cardLimit: cardLimit ?? this.cardLimit,
    edgeLimit: edgeLimit ?? this.edgeLimit,
    limitGiven: limitGiven ?? this.limitGiven,
    showDocs: showDocs ?? this.showDocs,
    showMemberDocs: showMemberDocs ?? this.showMemberDocs,
    asJson: asJson ?? this.asJson,
    help: help ?? this.help,
    excludeDeprecated: excludeDeprecated ?? this.excludeDeprecated,
    deprecatedOnly: deprecatedOnly ?? this.deprecatedOnly,
  );
}

/// Parsed search terms, structured filters, and display options.
final class ParsedQuery {
  /// Creates a [ParsedQuery].
  ParsedQuery({
    required this.query,
    required this.pkgs,
    required this.kinds,
    required this.members,
    required this.extendsTypes,
    required this.usesTypes,
    required this.usedByTypes,
    required this.options,
    this.barrels = const [],
    this.raw = '',
    this.flagError,
  });

  /// Space-joined free-text query terms (lowercased).
  final String query;

  /// `pkg:` filters (supports `=exact` prefix).
  final List<String> pkgs;

  /// `kind:` filters.
  final List<String> kinds;

  /// `member:` filters.
  final List<String> members;

  /// `barrel:` filters matching public barrel URIs.
  final List<String> barrels;

  /// `extends:` filters (supports `pkg.Symbol` and bare `Symbol`).
  final List<String> extendsTypes;

  /// `uses:` filters (supports `pkg.Symbol` and bare `Symbol`).
  final List<String> usesTypes;

  /// `usedby:` filters (supports `pkg.Symbol` and bare `Symbol`).
  final List<String> usedByTypes;

  /// Display and deprecation options.
  final SearchOptions options;

  /// Original joined CLI arguments for headings and JSON output.
  final String raw;

  /// Validation error message when CLI parsing failed.
  final String? flagError;

  /// Non-empty lowercased query terms.
  List<String> get terms =>
      query.split(_whitespaceSplitPattern).where((t) => t.isNotEmpty).toList();

  /// Whether no terms, structured filters, or `--deprecated-only` were given.
  bool get isEmpty =>
      query.isEmpty &&
      pkgs.isEmpty &&
      kinds.isEmpty &&
      members.isEmpty &&
      barrels.isEmpty &&
      extendsTypes.isEmpty &&
      usesTypes.isEmpty &&
      usedByTypes.isEmpty &&
      !options.deprecatedOnly;
}

/// A single unmatched target in `dlens show`, paired with typo suggestions.
final class ShowMissing {
  /// Creates a [ShowMissing] record.
  const ShowMissing(this.target, this.suggestions);

  /// Requested target name (`Symbol` or `pkg.Symbol`).
  final String target;

  /// Up to 3 close symbol names in the graph.
  final List<String> suggestions;
}

/// Resolved targets and missing entries for `dlens show`.
final class ShowResult {
  /// Creates a [ShowResult].
  const ShowResult({
    required this.targets,
    required this.matches,
    required this.missing,
  });

  /// Requested target arguments in CLI order.
  final List<String> targets;

  /// Deduplicated matched symbols in requested order.
  final List<ApiSymbol> matches;

  /// Targets that did not match any symbol.
  final List<ShowMissing> missing;
}

/// Parses search arguments (`terms`, `pkg:`, `kind:`, `member:`, `barrel:`,
/// `extends:`, `uses:`, `usedby:`, `--limit`, `--edges`, `--docs`,
/// `--member-docs`, `--no-deprecated`, `--deprecated-only`, `--json`,
/// `--help`).
ParsedQuery parseSearchArgs(List<String> rawArgs) {
  final terms = <String>[];
  final pkgs = <String>[];
  final kinds = <String>[];
  final members = <String>[];
  final barrels = <String>[];
  final extendsTypes = <String>[];
  final usesTypes = <String>[];
  final usedByTypes = <String>[];
  var options = const SearchOptions();
  String? flagError;
  var endOfFlags = false;

  for (var i = 0; i < rawArgs.length; i++) {
    final arg = rawArgs[i];
    if (arg.isEmpty) {
      continue;
    }
    final lower = arg.toLowerCase();
    if (!endOfFlags) {
      if (arg == '--') {
        endOfFlags = true;
        continue;
      }
      if (lower == '--help' || lower == '-h') {
        options = options.copyWith(help: true);
        continue;
      }
      if (lower == '--docs') {
        options = options.copyWith(showDocs: true);
        continue;
      }
      if (lower == '--member-docs') {
        options = options.copyWith(showMemberDocs: true);
        continue;
      }
      if (lower == '--json') {
        options = options.copyWith(asJson: true);
        continue;
      }
      if (lower == '--no-deprecated') {
        options = options.copyWith(excludeDeprecated: true);
        continue;
      }
      if (lower == '--deprecated-only') {
        options = options.copyWith(deprecatedOnly: true);
        continue;
      }
      if (lower == '--limit' ||
          lower == '--edges' ||
          lower.startsWith('--limit=') ||
          lower.startsWith('--edges=')) {
        final eq = arg.indexOf('=');
        final flag = eq > 0 ? lower.substring(0, eq) : lower;
        final rawVal = eq > 0
            ? arg.substring(eq + 1)
            : (i + 1 < rawArgs.length ? rawArgs[i + 1] : null);
        final value = rawVal != null ? int.tryParse(rawVal) : null;
        if (value == null || value <= 0) {
          flagError ??= '$flag expects a positive number';
          if (eq < 0 && rawVal != null && !rawVal.startsWith('-')) {
            i++;
          }
          continue;
        }
        options = flag == '--limit'
            ? options.copyWith(cardLimit: value, limitGiven: true)
            : options.copyWith(edgeLimit: value);
        if (eq < 0) {
          i++;
        }
        continue;
      }
      if (lower.startsWith('-')) {
        flagError ??= 'unknown flag "$arg"';
        continue;
      }
      if (_consumeFilter(arg, lower, 'pkg:', pkgs, (e) => flagError ??= e) ||
          _consumeFilter(arg, lower, 'kind:', kinds, (e) => flagError ??= e) ||
          _consumeFilter(
            arg,
            lower,
            'member:',
            members,
            (e) => flagError ??= e,
          ) ||
          _consumeFilter(
            arg,
            lower,
            'barrel:',
            barrels,
            (e) => flagError ??= e,
          ) ||
          _consumeFilter(
            arg,
            lower,
            'extends:',
            extendsTypes,
            (e) => flagError ??= e,
          ) ||
          _consumeFilter(
            arg,
            lower,
            'uses:',
            usesTypes,
            (e) => flagError ??= e,
          ) ||
          _consumeFilter(
            arg,
            lower,
            'usedby:',
            usedByTypes,
            (e) => flagError ??= e,
          )) {
        continue;
      }
    }
    terms.add(lower);
  }

  if (options.excludeDeprecated && options.deprecatedOnly) {
    flagError ??= 'cannot combine --no-deprecated and --deprecated-only';
  }

  return ParsedQuery(
    query: terms.join(' '),
    pkgs: pkgs,
    kinds: kinds,
    members: members,
    barrels: barrels,
    extendsTypes: extendsTypes,
    usesTypes: usesTypes,
    usedByTypes: usedByTypes,
    options: options,
    raw: rawArgs.join(' '),
    flagError: flagError,
  );
}

bool _consumeFilter(
  String rawArg,
  String lower,
  String prefix,
  List<String> target,
  void Function(String error) onError,
) {
  if (!lower.startsWith(prefix)) {
    return false;
  }
  final value = lower.substring(prefix.length);
  if (value.isEmpty || value == '=') {
    onError('$rawArg expects a value after $prefix');
    return true;
  }
  target.add(value);
  return true;
}

/// Convenience wrapper for single-string search queries.
List<ApiSymbol> searchGraph(Map<String, ApiSymbol> graph, String rawQuery) {
  final args = rawQuery
      .trim()
      .split(_whitespaceSplitPattern)
      .where((s) => s.isNotEmpty)
      .toList(growable: false);
  return matchQuery(graph, parseSearchArgs(args));
}

/// Filters and ranks [graph] against [parsed].
List<ApiSymbol> matchQuery(Map<String, ApiSymbol> graph, ParsedQuery parsed) {
  if (parsed.flagError != null) {
    return const [];
  }
  final index = SymbolIndex.fromGraph(graph);
  final terms = parsed.terms;
  final descendantSets = <String, Set<ApiSymbol>>{
    for (final base in parsed.extendsTypes) base: _descendantsOf(index, base),
  };
  final usesResolved = <String, List<ApiSymbol>>{
    for (final target in parsed.usesTypes) target: index.matchSpec(target),
  };
  final usedByResolved = <String, List<ApiSymbol>>{
    for (final user in parsed.usedByTypes) user: index.matchSpec(user),
  };

  bool keptByFilters(ApiSymbol node) {
    if (parsed.options.excludeDeprecated && node.deprecated != null) {
      return false;
    }
    if (parsed.options.deprecatedOnly && node.deprecated == null) {
      return false;
    }
    if (parsed.pkgs.isNotEmpty &&
        !parsed.pkgs.any((p) => SymbolIndex.matchesPackage(node, p))) {
      return false;
    }
    if (parsed.kinds.isNotEmpty &&
        !parsed.kinds.any((k) => _containsIgnoreCase(node.kind, k))) {
      return false;
    }
    if (parsed.barrels.isNotEmpty) {
      for (final b in parsed.barrels) {
        if (!node.entries.any((entry) => _containsIgnoreCase(entry, b))) {
          return false;
        }
      }
    }
    if (parsed.members.isNotEmpty) {
      for (final m in parsed.members) {
        if (!node.members.any((line) => _containsIgnoreCase(line, m))) {
          return false;
        }
      }
    }
    for (final base in parsed.extendsTypes) {
      if (!descendantSets[base]!.contains(node)) {
        return false;
      }
    }
    for (final target in parsed.usesTypes) {
      final matchedTargets = usesResolved[target]!;
      if (matchedTargets.isNotEmpty) {
        final hit = matchedTargets.any((t) {
          final expected = t.package == node.package
              ? t.name
              : '${t.package}.${t.name}';
          return node.uses.contains(expected);
        });
        if (!hit) {
          return false;
        }
      } else if (target.contains('.')) {
        final matched = node.uses.any((u) {
          final qual = u.contains('.') ? u : '${node.package}.$u';
          return _equalsIgnoreCase(qual, target);
        });
        if (!matched) {
          return false;
        }
      } else {
        final inUses = node.uses.any((u) => _equalsIgnoreCase(u, target));
        final inRefs = node.references.any((r) => _equalsIgnoreCase(r, target));
        final inSupers = node.supertypes.any(
          (s) => _equalsIgnoreCase(s, target),
        );
        if (!inUses && !inRefs && !inSupers) {
          return false;
        }
      }
    }
    for (final user in parsed.usedByTypes) {
      final matchedUsers = usedByResolved[user]!;
      if (matchedUsers.isNotEmpty) {
        final hit = matchedUsers.any((u) {
          final expected = u.package == node.package
              ? u.name
              : '${u.package}.${u.name}';
          return node.usedBy.contains(expected);
        });
        if (!hit) {
          return false;
        }
      } else {
        final suffix = '.$user';
        final hit = node.usedBy.any(
          (u) => _equalsIgnoreCase(u, user) || _endsWithIgnoreCase(u, suffix),
        );
        if (!hit) {
          return false;
        }
      }
    }
    return true;
  }

  if (terms.isEmpty) {
    final unscored =
        <ApiSymbol>[
          for (final node in graph.values)
            if (keptByFilters(node)) node,
        ]..sort((a, b) {
          final byName = a.name.compareTo(b.name);
          if (byName != 0) {
            return byName;
          }
          final byPkg = a.package.compareTo(b.package);
          return byPkg != 0 ? byPkg : a.entry.compareTo(b.entry);
        });
    return unscored;
  }

  final exact = <ApiSymbol>[];
  final scored = <(int, ApiSymbol)>[];
  for (final node in graph.values) {
    if (!keptByFilters(node)) {
      continue;
    }
    if (terms.length == 1 && _equalsIgnoreCase(node.name, terms.first)) {
      exact.add(node);
      continue;
    }
    final rawDoc = (parsed.options.showDocs || parsed.options.showMemberDocs)
        ? node.doc
        : null;
    var score = 0;
    var allTerms = true;
    for (final term in terms) {
      final inName = _containsIgnoreCase(node.name, term);
      final inEntry = node.entries.any((e) => _containsIgnoreCase(e, term));
      final inBody = _bodyContains(node, term);
      final inDoc = rawDoc != null && _containsIgnoreCase(rawDoc, term);
      if (!inName && !inEntry && !inBody && !inDoc) {
        allTerms = false;
        break;
      }
      if (_equalsIgnoreCase(node.name, term)) {
        score += 16;
      } else if (_startsWithIgnoreCase(node.name, term)) {
        score += 10;
      } else if (inName && _matchesIdentifierBoundary(node.name, term)) {
        score += 7;
      } else if (inName) {
        score += 4;
      }
      if (inEntry) {
        score += 2;
      }
      if (inBody) {
        score += 1;
      }
      if (inDoc) {
        score += 1;
      }
    }
    if (allTerms) {
      if (node.deprecated != null) {
        score -= 3;
      }
      scored.add((score, node));
    }
  }

  exact.sort((a, b) {
    final depA = a.deprecated != null ? 1 : 0;
    final depB = b.deprecated != null ? 1 : 0;
    if (depA != depB) {
      return depA.compareTo(depB);
    }
    final byPkg = a.package.compareTo(b.package);
    return byPkg != 0 ? byPkg : a.entry.compareTo(b.entry);
  });

  scored.sort((a, b) {
    final byScore = b.$1.compareTo(a.$1);
    if (byScore != 0) {
      return byScore;
    }
    final byLen = a.$2.name.length.compareTo(b.$2.name.length);
    if (byLen != 0) {
      return byLen;
    }
    final byName = a.$2.name.compareTo(b.$2.name);
    return byName != 0 ? byName : a.$2.package.compareTo(b.$2.package);
  });

  return [...exact, ...scored.map((entry) => entry.$2)];
}

/// Resolves one or more exact symbol targets (`Symbol` or `pkg.Symbol`) for
/// `dlens show`, preserving target order and reporting misses with typo hints.
ShowResult resolveShowTargets(
  Map<String, ApiSymbol> graph,
  List<String> targets, {
  List<String> pkgs = const [],
  bool excludeDeprecated = false,
}) {
  final index = SymbolIndex.fromGraph(graph);
  final seen = Set<ApiSymbol>.identity();
  final matches = <ApiSymbol>[];
  final missing = <ShowMissing>[];

  for (final target in targets) {
    var hits = index.matchSpec(target, pkgs: pkgs);
    if (excludeDeprecated) {
      hits = hits.where((h) => h.deprecated == null).toList(growable: false);
    }
    if (hits.isEmpty) {
      final bare = target.contains('.') ? target.split('.').last : target;
      final pkgFilters = pkgs
          .map((p) => p.toLowerCase())
          .toList(growable: false);
      final candidates = graph.values.where((node) {
        if (excludeDeprecated && node.deprecated != null) {
          return false;
        }
        if (pkgFilters.isNotEmpty &&
            !pkgFilters.any((f) => SymbolIndex.matchesPackage(node, f))) {
          return false;
        }
        return true;
      });
      missing.add(
        ShowMissing(target, suggestions(candidates, [bare.toLowerCase()])),
      );
      continue;
    }
    for (final hit in hits) {
      if (seen.add(hit)) {
        matches.add(hit);
      }
    }
  }

  return ShowResult(targets: targets, matches: matches, missing: missing);
}

/// Returns up to [limit] symbol names close to any term in [terms].
List<String> suggestions(
  Iterable<ApiSymbol> nodes,
  List<String> terms, {
  int limit = 3,
}) {
  final found = <String, int>{};
  for (final term in terms) {
    if (term.length < 3) {
      continue;
    }
    final maxDist = term.length == 3 ? 1 : 2;
    for (final node in nodes) {
      final name = node.name;
      final lower = name.toLowerCase();
      if (lower.startsWith(term)) {
        found[name] = 0;
        continue;
      }
      final distance = _editDistance(lower, term, maxDist);
      if (distance <= maxDist) {
        final prev = found[name];
        if (prev == null || distance < prev) {
          found[name] = distance;
        }
      }
    }
  }
  final ranked = found.entries.toList()
    ..sort((a, b) {
      final byDistance = a.value.compareTo(b.value);
      return byDistance != 0 ? byDistance : a.key.compareTo(b.key);
    });
  return ranked.take(limit).map((entry) => entry.key).toList(growable: false);
}

bool _bodyContains(ApiSymbol node, String lowerTerm) {
  if (_containsIgnoreCase(node.header, lowerTerm)) {
    return true;
  }
  for (final member in node.members) {
    if (_containsIgnoreCase(member, lowerTerm)) {
      return true;
    }
  }
  for (final sup in node.supertypes) {
    if (_containsIgnoreCase(sup, lowerTerm)) {
      return true;
    }
  }
  for (final sub in node.subtypes) {
    if (_containsIgnoreCase(sub, lowerTerm)) {
      return true;
    }
  }
  return false;
}

bool _matchesIdentifierBoundary(String originalName, String lowerTerm) {
  final nLen = lowerTerm.length;
  if (nLen == 0) {
    return true;
  }
  if (_isNonAscii(lowerTerm) || _isNonAscii(originalName)) {
    for (var start = 0; start < originalName.length; start++) {
      if (!_isBoundaryAtUnicode(originalName, start)) {
        continue;
      }
      if (originalName.substring(start).toLowerCase().startsWith(lowerTerm)) {
        return true;
      }
    }
    return false;
  }
  final maxStart = originalName.length - nLen;
  for (var start = 0; start <= maxStart; start++) {
    if (!_asciiRegionEquals(originalName, start, lowerTerm)) {
      continue;
    }
    if (_isBoundaryAt(originalName, start)) {
      return true;
    }
  }
  return false;
}

bool _isBoundaryAt(String originalName, int idx) {
  if (idx == 0) {
    return true;
  }
  final prev = originalName.codeUnitAt(idx - 1);
  final curr = originalName.codeUnitAt(idx);
  // Underscore boundary or camelCase transition (lowercase/digit -> upper).
  final isUnderscore = prev == 95;
  final isCamel =
      curr >= 65 && curr <= 90 && !(prev >= 65 && prev <= 90) && prev != 95;
  return isUnderscore || isCamel;
}

bool _isBoundaryAtUnicode(String originalName, int idx) {
  if (idx == 0) {
    return true;
  }
  final prevChar = originalName[idx - 1];
  if (prevChar == '_') {
    return true;
  }
  final currChar = originalName[idx];
  final currUpper = currChar.toLowerCase() != currChar;
  final prevUpper = prevChar.toLowerCase() != prevChar;
  return currUpper && !prevUpper;
}

bool _isNonAscii(String text) {
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) >= 128) {
      return true;
    }
  }
  return false;
}

bool _asciiRegionEquals(String haystack, int offset, String lowerNeedle) {
  for (var j = 0; j < lowerNeedle.length; j++) {
    final hc = haystack.codeUnitAt(offset + j);
    final lc = (hc >= 65 && hc <= 90) ? hc + 32 : hc;
    if (lc != lowerNeedle.codeUnitAt(j)) {
      return false;
    }
  }
  return true;
}

bool _containsIgnoreCase(String haystack, String lowerNeedle) {
  if (lowerNeedle.isEmpty) {
    return true;
  }
  if (_isNonAscii(lowerNeedle) || _isNonAscii(haystack)) {
    return haystack.toLowerCase().contains(lowerNeedle);
  }
  final nLen = lowerNeedle.length;
  if (haystack.length < nLen) {
    return false;
  }
  final maxStart = haystack.length - nLen;
  for (var start = 0; start <= maxStart; start++) {
    if (_asciiRegionEquals(haystack, start, lowerNeedle)) {
      return true;
    }
  }
  return false;
}

bool _equalsIgnoreCase(String a, String lowerB) {
  if (_isNonAscii(lowerB) || _isNonAscii(a)) {
    return a.toLowerCase() == lowerB;
  }
  if (a.length != lowerB.length) {
    return false;
  }
  return _asciiRegionEquals(a, 0, lowerB);
}

bool _startsWithIgnoreCase(String haystack, String lowerPrefix) {
  if (_isNonAscii(lowerPrefix) || _isNonAscii(haystack)) {
    return haystack.toLowerCase().startsWith(lowerPrefix);
  }
  if (haystack.length < lowerPrefix.length) {
    return false;
  }
  return _asciiRegionEquals(haystack, 0, lowerPrefix);
}

bool _endsWithIgnoreCase(String haystack, String lowerSuffix) {
  if (_isNonAscii(lowerSuffix) || _isNonAscii(haystack)) {
    return haystack.toLowerCase().endsWith(lowerSuffix);
  }
  if (haystack.length < lowerSuffix.length) {
    return false;
  }
  return _asciiRegionEquals(
    haystack,
    haystack.length - lowerSuffix.length,
    lowerSuffix,
  );
}

Set<ApiSymbol> _descendantsOf(SymbolIndex index, String baseLower) {
  final roots = index.matchSpec(baseLower);
  final visited = Set<ApiSymbol>.identity();
  final queue = <ApiSymbol>[];

  if (roots.isNotEmpty) {
    queue.addAll(roots);
  } else if (!baseLower.contains('.')) {
    // External base type (such as `Exception` or `Object`): seed from all
    // direct subtypes in the graph so transitive descendants also match.
    for (final node in index.byKey.values) {
      if (node.supertypes.any((sup) => sup.toLowerCase() == baseLower)) {
        if (visited.add(node)) {
          queue.add(node);
        }
      }
    }
  }

  while (queue.isNotEmpty) {
    final current = queue.removeLast();
    for (final subRef in current.subtypes) {
      final targets = index.resolveEdgeTargets(
        fromPackage: current.package,
        edgeRef: subRef,
      );
      for (final target in targets) {
        if (visited.add(target)) {
          queue.add(target);
        }
      }
    }
  }
  return visited;
}

int _editDistance(String a, String b, int maxDist) {
  final la = a.length;
  final lb = b.length;
  if ((la - lb).abs() > maxDist) {
    return maxDist + 1;
  }
  var prevPrev = List<int>.filled(lb + 1, 0);
  var prev = List<int>.generate(lb + 1, (i) => i);
  var curr = List<int>.filled(lb + 1, 0);
  for (var ia = 1; ia <= la; ia++) {
    curr[0] = ia;
    var rowMin = ia;
    final ca = a.codeUnitAt(ia - 1);
    for (var ib = 1; ib <= lb; ib++) {
      final cb = b.codeUnitAt(ib - 1);
      final cost = ca == cb ? 0 : 1;
      var val = math.min(
        math.min(prev[ib] + 1, curr[ib - 1] + 1),
        prev[ib - 1] + cost,
      );
      if (ia > 1 &&
          ib > 1 &&
          ca == b.codeUnitAt(ib - 2) &&
          a.codeUnitAt(ia - 2) == cb) {
        val = math.min(val, prevPrev[ib - 2] + 1);
      }
      curr[ib] = val;
      if (val < rowMin) {
        rowMin = val;
      }
    }
    if (rowMin > maxDist) {
      return maxDist + 1;
    }
    final tmp = prevPrev;
    prevPrev = prev;
    prev = curr;
    curr = tmp;
  }
  return prev[lb];
}
