/// Shared symbol index and import-aware edge resolution across [ApiSymbol]s.
library;

import 'model.dart';

/// Fast lookup index over a public API symbol graph.
///
/// Preserves multiple symbols sharing `package.name` (such as conditional
/// export variants) and centralizes import-aware target resolution for graph
/// linking, queries, and hierarchy traversal.
final class SymbolIndex {
  SymbolIndex._({
    required this.byKey,
    required this.keyOf,
    required this.byPkgAndName,
    required this.byName,
  });

  /// Builds a [SymbolIndex] from [nodes].
  factory SymbolIndex.fromGraph(Map<String, ApiSymbol> nodes) {
    final byKey = Map<String, ApiSymbol>.of(nodes);
    final keyOf = Map<ApiSymbol, String>.identity();
    final byPkgAndName = <String, List<ApiSymbol>>{};
    final byName = <String, List<ApiSymbol>>{};

    for (final entry in nodes.entries) {
      final node = entry.value;
      keyOf[node] = entry.key;
      byPkgAndName
          .putIfAbsent('${node.package}.${node.name}', () => [])
          .add(
            node,
          );
      byName.putIfAbsent(node.name, () => []).add(node);
    }

    return SymbolIndex._(
      byKey: byKey,
      keyOf: keyOf,
      byPkgAndName: byPkgAndName,
      byName: byName,
    );
  }

  /// Symbols keyed by their unique graph keys.
  final Map<String, ApiSymbol> byKey;

  /// Identity map from symbol instance to its graph key.
  final Map<ApiSymbol, String> keyOf;

  /// Symbols grouped by `package.name` (preserving conditional variants).
  final Map<String, List<ApiSymbol>> byPkgAndName;

  /// Symbols grouped by bare `name` across all packages.
  final Map<String, List<ApiSymbol>> byName;

  /// Returns the unique graph key for [node].
  String keyFor(ApiSymbol node) =>
      keyOf[node] ?? '${node.package}.${node.name}';

  /// Resolves [targetName] referenced from [node] using prefix imports, local
  /// package priority, imported packages, and unique global fallback.
  List<ApiSymbol> resolveTargets({
    required ApiSymbol node,
    required String targetName,
  }) {
    if (node.prefixedTargets[targetName] case final String explicitPkg) {
      return byPkgAndName['$explicitPkg.$targetName'] ?? const [];
    }
    final local = byPkgAndName['${node.package}.$targetName'];
    if (local != null && local.isNotEmpty) {
      return local;
    }
    if (node.importedPackages.isNotEmpty) {
      List<ApiSymbol>? matchedList;
      for (final importedPkg in node.importedPackages) {
        final candidate = byPkgAndName['$importedPkg.$targetName'];
        if (candidate != null && candidate.isNotEmpty) {
          if (matchedList != null) {
            // Ambiguous across multiple imported packages.
            return const [];
          }
          matchedList = candidate;
        }
      }
      if (matchedList != null) {
        return matchedList;
      }
    }
    final global = byName[targetName];
    if (global != null && global.isNotEmpty) {
      final firstPkg = global.first.package;
      if (global.every((candidate) => candidate.package == firstPkg)) {
        return global;
      }
    }
    return const [];
  }

  /// Resolves an edge label [edgeRef] (`Name` or `package.Name`) originating
  /// from [fromPackage].
  List<ApiSymbol> resolveEdgeTargets({
    required String fromPackage,
    required String edgeRef,
  }) {
    if (edgeRef.contains('.')) {
      return byPkgAndName[edgeRef] ?? const [];
    }
    final local = byPkgAndName['$fromPackage.$edgeRef'];
    if (local != null && local.isNotEmpty) {
      return local;
    }
    final global = byName[edgeRef];
    if (global != null && global.isNotEmpty) {
      final firstPkg = global.first.package;
      if (global.every((candidate) => candidate.package == firstPkg)) {
        return global;
      }
    }
    return const [];
  }

  /// Matches symbols by [spec] (`Symbol` or `pkg.Symbol`, case-insensitive),
  /// optionally filtered by [pkgs] (supporting `=exact` and barrel packages).
  List<ApiSymbol> matchSpec(
    String spec, {
    List<String> pkgs = const [],
  }) {
    final lowerSpec = spec.toLowerCase();
    final dot = lowerSpec.indexOf('.');
    final pkgPart = dot > 0 ? lowerSpec.substring(0, dot) : null;
    final namePart = dot > 0 ? lowerSpec.substring(dot + 1) : lowerSpec;
    final pkgFilters = pkgs.map((p) => p.toLowerCase()).toList(growable: false);

    final out = <ApiSymbol>[];
    for (final node in byKey.values) {
      if (node.name.toLowerCase() != namePart) {
        continue;
      }
      if (pkgPart != null && !matchesPackage(node, '=$pkgPart')) {
        continue;
      }
      if (pkgFilters.isNotEmpty &&
          !pkgFilters.any((filter) => matchesPackage(node, filter))) {
        continue;
      }
      out.add(node);
    }
    out.sort((a, b) {
      final byPkg = a.package.compareTo(b.package);
      if (byPkg != 0) {
        return byPkg;
      }
      return keyFor(a).compareTo(keyFor(b));
    });
    return out;
  }

  /// Whether [node] matches [filterLower] (supports `=exact` prefix and
  /// checks both owning package and re-exporting barrel packages).
  static bool matchesPackage(ApiSymbol node, String filterLower) {
    final exact = filterLower.startsWith('=');
    final needle = exact ? filterLower.substring(1) : filterLower;
    if (exact) {
      if (node.package.toLowerCase() == needle) {
        return true;
      }
      return node.entries.any(
        (entry) => barrelPackage(entry)?.toLowerCase() == needle,
      );
    }
    if (node.package.toLowerCase().contains(needle)) {
      return true;
    }
    return node.entries.any(
      (entry) => barrelPackage(entry)?.toLowerCase().contains(needle) ?? false,
    );
  }

  /// Extracts the package name from a `package:<name>/...` URI, or `null`.
  static String? barrelPackage(String entryUri) {
    if (!entryUri.startsWith('package:')) {
      return null;
    }
    final slash = entryUri.indexOf('/');
    if (slash <= 'package:'.length) {
      return null;
    }
    return entryUri.substring('package:'.length, slash);
  }
}
