/// Shared symbol index and import-aware edge resolution across [ApiSymbol]s.
library;

import 'model.dart';

/// Fast lookup index over a public API symbol graph.
///
/// Preserves multiple symbols sharing `package.name` (such as conditional
/// export variants) and centralizes import-aware target resolution for graph
/// linking, queries, and hierarchy traversal.
final class SymbolIndex {
  SymbolIndex._(
    this._byOwnPkg,
    this._byVisiblePkg,
    this._byLowerName, {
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
    final byOwnPkg = <String, Map<String, List<ApiSymbol>>>{};
    final byVisiblePkg = <String, Map<String, List<ApiSymbol>>>{};
    final visibleSeen = <String, Map<String, Set<ApiSymbol>>>{};
    final byLowerName = <String, List<ApiSymbol>>{};

    void addVisible(String pkgName, ApiSymbol node) {
      final seenBucket = visibleSeen
          .putIfAbsent(pkgName, () => <String, Set<ApiSymbol>>{})
          .putIfAbsent(node.name, Set<ApiSymbol>.identity);
      if (seenBucket.add(node)) {
        byVisiblePkg
            .putIfAbsent(pkgName, () => <String, List<ApiSymbol>>{})
            .putIfAbsent(node.name, () => [])
            .add(node);
      }
    }

    for (final entry in nodes.entries) {
      final node = entry.value;
      keyOf[node] = entry.key;
      final pkgBucket = byOwnPkg.putIfAbsent(
        node.package,
        () => <String, List<ApiSymbol>>{},
      );
      final perPkgList = pkgBucket.putIfAbsent(node.name, () => [])..add(node);
      byPkgAndName.putIfAbsent(
        '${node.package}.${node.name}',
        () => perPkgList,
      );
      addVisible(node.package, node);
      for (final barrel in node.entries) {
        final bPkg = barrelPackage(barrel);
        if (bPkg != null && bPkg != node.package) {
          addVisible(bPkg, node);
        }
      }
      byName.putIfAbsent(node.name, () => []).add(node);
      byLowerName.putIfAbsent(node.name.toLowerCase(), () => []).add(node);
    }

    return SymbolIndex._(
      byOwnPkg,
      byVisiblePkg,
      byLowerName,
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

  final Map<String, Map<String, List<ApiSymbol>>> _byOwnPkg;
  final Map<String, Map<String, List<ApiSymbol>>> _byVisiblePkg;
  final Map<String, List<ApiSymbol>> _byLowerName;

  /// Returns the unique graph key for [node].
  String keyFor(ApiSymbol node) =>
      keyOf[node] ?? '${node.package}.${node.name}';

  /// Resolves [targetName] referenced from [node] using prefix imports, local
  /// package priority, imported packages, and unique global fallback.
  List<ApiSymbol> resolveTargets({
    required ApiSymbol node,
    required String targetName,
  }) {
    final global = byName[targetName];
    if (global == null || global.isEmpty) {
      return const [];
    }
    List<ApiSymbol> singleOwner(List<ApiSymbol>? candidates) {
      if (candidates == null || candidates.isEmpty) {
        return const [];
      }
      final owner = candidates.first.package;
      return candidates.every((s) => s.package == owner)
          ? candidates
          : const [];
    }

    if (node.prefixedTargets[targetName] case final String explicitPkg) {
      return singleOwner(_byVisiblePkg[explicitPkg]?[targetName]);
    }
    final ownLocal = _byOwnPkg[node.package]?[targetName];
    if (ownLocal != null && ownLocal.isNotEmpty) {
      return ownLocal;
    }
    if (node.importedPackages.isNotEmpty) {
      final matched = <ApiSymbol>[];
      final seen = Set<ApiSymbol>.identity();
      for (final importedPkg in node.importedPackages) {
        final candidate = _byVisiblePkg[importedPkg]?[targetName];
        if (candidate != null && candidate.isNotEmpty) {
          for (final sym in candidate) {
            if (seen.add(sym)) {
              matched.add(sym);
            }
          }
        }
      }
      if (matched.isNotEmpty) {
        return singleOwner(matched);
      }
    }
    final reexportedLocal = singleOwner(
      _byVisiblePkg[node.package]?[targetName],
    );
    if (reexportedLocal.isNotEmpty) {
      return reexportedLocal;
    }
    return singleOwner(global);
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
    final local = _byOwnPkg[fromPackage]?[edgeRef];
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
    final candidates = _byLowerName[namePart];
    if (candidates == null || candidates.isEmpty) {
      return const [];
    }
    final pkgFilters = pkgs.map((p) => p.toLowerCase()).toList(growable: false);

    final out = <ApiSymbol>[];
    for (final node in candidates) {
      if (pkgPart != null && !matchesPackage(node, '=$pkgPart')) {
        continue;
      }
      if (pkgFilters.isNotEmpty &&
          !pkgFilters.any((filter) => matchesPackage(node, filter))) {
        continue;
      }
      out.add(node);
    }
    if (out.length > 1) {
      out.sort((a, b) {
        final byPkg = a.package.compareTo(b.package);
        if (byPkg != 0) {
          return byPkg;
        }
        return keyFor(a).compareTo(keyFor(b));
      });
    }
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
