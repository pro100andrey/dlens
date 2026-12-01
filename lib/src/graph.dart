/// Symbol graph builder, import-aware edge linking, parallel cold parsing,
/// and BFS inheritance hierarchy traversal.
library;

import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';

import 'cache.dart';
import 'index.dart';
import 'model.dart';
import 'packages.dart';
import 'paths.dart';
import 'surface.dart';
import 'tokens.dart';

/// Built public API graph plus package accounting, cache stats, and timing.
final class GraphResult {
  /// Creates a [GraphResult].
  const GraphResult({
    required this.symbols,
    required this.packages,
    required this.missingPackages,
    this.cacheHits = 0,
    this.cacheMisses = 0,
    this.elapsedMs = 0,
  });

  /// All indexed public symbols keyed by unique graph keys.
  final Map<String, ApiSymbol> symbols;

  /// Selected package names in deterministic order.
  final List<String> packages;

  /// Selected package names missing from `package_config.json`.
  final List<String> missingPackages;

  /// Number of packages served from the disk cache.
  final int cacheHits;

  /// Number of packages parsed from source on this run.
  final int cacheMisses;

  /// Total wall-clock time spent building and linking the graph.
  final int elapsedMs;
}

/// Ancestor and descendant hierarchy around a matched symbol.
final class HierarchyResult {
  /// Creates a [HierarchyResult].
  const HierarchyResult({
    required this.roots,
    required this.ancestors,
    required this.descendants,
  });

  /// Matched root symbols.
  final List<ApiSymbol> roots;

  /// Map from `index.keyFor(node)` to direct supertype labels.
  final Map<String, List<String>> ancestors;

  /// Map from `index.keyFor(node)` to direct subtype labels.
  final Map<String, List<String>> descendants;
}

/// Builds the public API graph synchronously for [root] using
/// `.dart_tool/package_config.json` and `pubspec.yaml` (or [selection]).
/// Returns `null` if no `package_config.json` is reachable.
GraphResult? buildGraph(
  String root, {
  PackageSelection selection = const PackageSelection(),
  bool useCache = true,
  String? cacheDir,
}) {
  final sw = Stopwatch()..start();
  final resolved = readPackageConfig(root);
  if (resolved == null) {
    return null;
  }
  final requested = selectPackages(root, resolved, selection);
  final effectiveCacheDir = cacheDir ?? defaultCacheDir();
  final unitCache = <String, ParsedFile>{};

  final missing = <String>[];
  final perPackageRaw = <String, List<_RawExtracted>>{};
  var hits = 0;
  var misses = 0;

  for (final pkgName in requested) {
    final pkg = resolved[pkgName];
    if (pkg == null) {
      missing.add(pkgName);
      continue;
    }
    if (useCache) {
      final cached = readPackageCache(effectiveCacheDir, pkg, resolved);
      if (cached != null) {
        hits++;
        perPackageRaw[pkgName] = _wrapCached(pkgName, cached, resolved);
        continue;
      }
    }
    misses++;
    perPackageRaw[pkgName] = _parseAndCachePackage(
      pkg: pkg,
      resolved: resolved,
      unitCache: unitCache,
      useCache: useCache,
      cacheDir: effectiveCacheDir,
    );
  }

  return _finalizeGraph(
    requested: requested,
    missing: missing,
    perPackageRaw: perPackageRaw,
    hits: hits,
    misses: misses,
    stopwatch: sw,
  );
}

/// Builds the public API graph asynchronously for [root], parsing cache-miss
/// packages in parallel isolates when multiple packages require parsing.
/// Returns `null` if no `package_config.json` is reachable.
Future<GraphResult?> buildGraphAsync(
  String root, {
  PackageSelection selection = const PackageSelection(),
  bool useCache = true,
  String? cacheDir,
  int? concurrency,
}) async {
  final sw = Stopwatch()..start();
  final resolved = readPackageConfig(root);
  if (resolved == null) {
    return null;
  }
  final requested = selectPackages(root, resolved, selection);
  final effectiveCacheDir = cacheDir ?? defaultCacheDir();

  final missing = <String>[];
  final perPackageRaw = <String, List<_RawExtracted>>{};
  final missPackages = <ResolvedPackage>[];
  var hits = 0;

  for (final pkgName in requested) {
    final pkg = resolved[pkgName];
    if (pkg == null) {
      missing.add(pkgName);
      continue;
    }
    if (useCache) {
      final cached = readPackageCache(effectiveCacheDir, pkg, resolved);
      if (cached != null) {
        hits++;
        perPackageRaw[pkgName] = _wrapCached(pkgName, cached, resolved);
        continue;
      }
    }
    missPackages.add(pkg);
  }

  final misses = missPackages.length;
  if (misses == 1) {
    final pkg = missPackages.single;
    perPackageRaw[pkg.name] = _parseAndCachePackage(
      pkg: pkg,
      resolved: resolved,
      unitCache: <String, ParsedFile>{},
      useCache: useCache,
      cacheDir: effectiveCacheDir,
    );
  } else if (misses > 1) {
    final workers = (concurrency ?? Platform.numberOfProcessors).clamp(
      1,
      misses,
    );
    final batches = List<List<ResolvedPackage>>.generate(
      workers,
      (_) => <ResolvedPackage>[],
    );
    for (var i = 0; i < misses; i++) {
      batches[i % workers].add(missPackages[i]);
    }
    final batchResults = await Future.wait([
      for (final batch in batches)
        Isolate.run(
          () => _parseAndCacheBatch(
            batch: batch,
            resolved: resolved,
            useCache: useCache,
            cacheDir: effectiveCacheDir,
          ),
        ),
    ]);
    for (final batchMap in batchResults) {
      perPackageRaw.addAll(batchMap);
    }
  }

  return _finalizeGraph(
    requested: requested,
    missing: missing,
    perPackageRaw: perPackageRaw,
    hits: hits,
    misses: misses,
    stopwatch: sw,
  );
}

List<_RawExtracted> _wrapCached(
  String pkgName,
  CachedPackage cached,
  Map<String, ResolvedPackage> resolved,
) => [
  for (final sym in cached.symbols)
    _RawExtracted(
      symbol: sym,
      ownerPackage: ownerPackageOfPath(
        sym.path,
        resolved,
        fallback: pkgName,
      ),
    ),
];

Map<String, List<_RawExtracted>> _parseAndCacheBatch({
  required List<ResolvedPackage> batch,
  required Map<String, ResolvedPackage> resolved,
  required bool useCache,
  required String cacheDir,
}) {
  final unitCache = <String, ParsedFile>{};
  return {
    for (final pkg in batch)
      pkg.name: _parseAndCachePackage(
        pkg: pkg,
        resolved: resolved,
        unitCache: unitCache,
        useCache: useCache,
        cacheDir: cacheDir,
      ),
  };
}

List<_RawExtracted> _parseAndCachePackage({
  required ResolvedPackage pkg,
  required Map<String, ResolvedPackage> resolved,
  required Map<String, ParsedFile> unitCache,
  required bool useCache,
  required String cacheDir,
}) {
  final surface = tracePackageSurface(pkg, resolved, unitCache);
  final extracted = _extractPackageSymbols(pkg, surface, unitCache);
  if (useCache) {
    final reexportedStamps = <String, String>{
      for (final other in surface.reexportedPackages)
        if (resolved[other] case final ResolvedPackage target)
          other: packageStamp(target),
    };
    writePackageCache(
      cacheDir,
      pkg,
      reexportedStamps,
      [for (final item in extracted) item.symbol],
    );
  }
  return extracted;
}

GraphResult _finalizeGraph({
  required List<String> requested,
  required List<String> missing,
  required Map<String, List<_RawExtracted>> perPackageRaw,
  required int hits,
  required int misses,
  required Stopwatch stopwatch,
}) {
  final selectedSet = requested.toSet();
  final nodes = <String, ApiSymbol>{};
  final byPathAndName = <String, String>{};

  // First pass: insert each package's own symbols deterministically.
  for (final pkgName in requested) {
    final items = perPackageRaw[pkgName];
    if (items == null) {
      continue;
    }
    for (final item in items) {
      if (item.ownerPackage != pkgName &&
          selectedSet.contains(item.ownerPackage)) {
        continue;
      }
      final key = _insert(nodes, pkgName, item.symbol);
      byPathAndName.putIfAbsent(
        '${item.symbol.path}#${item.symbol.kind}#${item.symbol.name}',
        () => key,
      );
    }
  }

  // Second pass: fold re-exported barrel URIs onto already-present owning
  // symbols rather than emitting duplicates.
  for (final pkgName in requested) {
    final items = perPackageRaw[pkgName];
    if (items == null) {
      continue;
    }
    for (final item in items) {
      if (item.ownerPackage == pkgName ||
          !selectedSet.contains(item.ownerPackage)) {
        continue;
      }
      final lookupKey =
          '${item.symbol.path}#${item.symbol.kind}#${item.symbol.name}';
      final existingKey = byPathAndName[lookupKey];
      if (existingKey != null && nodes[existingKey] != null) {
        nodes[existingKey] = nodes[existingKey]!.withEntries(
          item.symbol.entries,
        );
      } else {
        final key = _insert(nodes, pkgName, item.symbol);
        byPathAndName[lookupKey] = key;
      }
    }
  }

  linkEdges(nodes);
  stopwatch.stop();
  return GraphResult(
    symbols: nodes,
    packages: requested,
    missingPackages: missing,
    cacheHits: hits,
    cacheMisses: misses,
    elapsedMs: stopwatch.elapsedMilliseconds,
  );
}

/// Parses public symbols from a single Dart [source] string (used by
/// unit tests and direct inspection).
List<ApiSymbol> parseSourceSymbols(
  String source, {
  String package = 'fixture',
  String entry = 'package:fixture/fixture.dart',
  String path = 'fixture.dart',
}) {
  final unit = parseString(
    content: source,
    path: path,
    throwIfDiagnostics: false,
  ).unit;
  final out = <ApiSymbol>[];
  _extractFromUnit(
    package: package,
    path: path,
    source: source,
    unit: unit,
    imports: _collectImports(unit, currentPackage: package),
    resolveEntries: (_) => [entry],
    resolveConditions: (_) => const [],
    onSymbol: out.add,
  );
  return out;
}

/// Links [ApiSymbol.subtypes], [ApiSymbol.uses], and [ApiSymbol.usedBy] edges
/// across [nodes] in O(N + E) using [SymbolIndex].
void linkEdges(Map<String, ApiSymbol> nodes) {
  final subtypesMap = Map<ApiSymbol, Set<String>>.identity();
  final usesMap = Map<ApiSymbol, Set<String>>.identity();
  final usedByMap = Map<ApiSymbol, Set<String>>.identity();

  for (final node in nodes.values) {
    node.subtypes.clear();
    node.uses.clear();
    node.usedBy.clear();
  }

  final index = SymbolIndex.fromGraph(nodes);

  for (final node in nodes.values) {
    for (final supertype in node.supertypes) {
      final targets = index.resolveTargets(node: node, targetName: supertype);
      for (final target in targets) {
        if (target == node) {
          continue;
        }
        final end = target.package == node.package
            ? node.name
            : '${node.package}.${node.name}';
        subtypesMap.putIfAbsent(target, () => <String>{}).add(end);
      }
    }
    for (final reference in node.references) {
      if (reference == node.name) {
        continue;
      }
      final targets = index.resolveTargets(node: node, targetName: reference);
      for (final target in targets) {
        if (target == node) {
          continue;
        }
        final targetLabel = target.package == node.package
            ? target.name
            : '${target.package}.${target.name}';
        final sourceLabel = target.package == node.package
            ? node.name
            : '${node.package}.${node.name}';
        usesMap.putIfAbsent(node, () => <String>{}).add(targetLabel);
        usedByMap.putIfAbsent(target, () => <String>{}).add(sourceLabel);
      }
    }
  }

  for (final entry in subtypesMap.entries) {
    entry.key.subtypes.addAll(entry.value.toList(growable: false)..sort());
  }
  for (final entry in usesMap.entries) {
    entry.key.uses.addAll(entry.value.toList(growable: false)..sort());
  }
  for (final entry in usedByMap.entries) {
    entry.key.usedBy.addAll(entry.value.toList(growable: false)..sort());
  }
}

/// Builds an ancestor and descendant hierarchy around [symbolName] using BFS
/// so shortest-depth paths are always expanded up to [maxDepth].
///
/// Supports bare (`Widget`) and qualified (`pkg.Widget`) targets.
HierarchyResult? buildHierarchy(
  Map<String, ApiSymbol> graph,
  String symbolName, {
  List<String> pkgs = const [],
  int maxDepth = 6,
}) {
  final index = SymbolIndex.fromGraph(graph);
  final matches = index.matchSpec(symbolName, pkgs: pkgs);
  if (matches.isEmpty) {
    return null;
  }

  final ancestors = <String, List<String>>{};
  final descendants = <String, List<String>>{};

  void bfsUp(ApiSymbol root) {
    final rootKey = index.keyFor(root);
    final seenDepth = <String, int>{rootKey: 0};
    final queue = Queue<(ApiSymbol, int)>()..add((root, 0));

    while (queue.isNotEmpty) {
      final (current, depth) = queue.removeFirst();
      if (depth >= maxDepth) {
        continue;
      }
      final key = index.keyFor(current);
      final list = <String>[];
      for (final sup in current.supertypes) {
        final targets = index.resolveTargets(node: current, targetName: sup);
        if (targets.isEmpty) {
          if (!list.contains(sup)) {
            list.add(sup);
          }
          continue;
        }
        for (final resolved in targets) {
          final label = resolved.package == current.package
              ? resolved.name
              : '${resolved.package}.${resolved.name}';
          if (!list.contains(label)) {
            list.add(label);
          }
          final nextKey = index.keyFor(resolved);
          final prevDepth = seenDepth[nextKey];
          if (prevDepth == null || depth + 1 < prevDepth) {
            seenDepth[nextKey] = depth + 1;
            queue.add((resolved, depth + 1));
          }
        }
      }
      if (list.isNotEmpty) {
        ancestors[key] = list;
      }
    }
  }

  void bfsDown(ApiSymbol root) {
    final rootKey = index.keyFor(root);
    final seenDepth = <String, int>{rootKey: 0};
    final queue = Queue<(ApiSymbol, int)>()..add((root, 0));

    while (queue.isNotEmpty) {
      final (current, depth) = queue.removeFirst();
      if (depth >= maxDepth || current.subtypes.isEmpty) {
        continue;
      }
      final key = index.keyFor(current);
      descendants[key] = List<String>.from(current.subtypes);
      for (final subRef in current.subtypes) {
        final targets = index.resolveEdgeTargets(
          fromPackage: current.package,
          edgeRef: subRef,
        );
        for (final resolved in targets) {
          final nextKey = index.keyFor(resolved);
          final prevDepth = seenDepth[nextKey];
          if (prevDepth == null || depth + 1 < prevDepth) {
            seenDepth[nextKey] = depth + 1;
            queue.add((resolved, depth + 1));
          }
        }
      }
    }
  }

  for (final root in matches) {
    bfsUp(root);
    bfsDown(root);
  }

  return HierarchyResult(
    roots: matches,
    ancestors: ancestors,
    descendants: descendants,
  );
}

final class _RawExtracted {
  const _RawExtracted({required this.symbol, required this.ownerPackage});

  final ApiSymbol symbol;
  final String ownerPackage;
}

List<_RawExtracted> _extractPackageSymbols(
  ResolvedPackage pkg,
  PackageSurface surface,
  Map<String, ParsedFile> unitCache,
) {
  final files = surface.files.values.toList(growable: false)
    ..sort((a, b) => a.filePath.compareTo(b.filePath));
  final importsByPath = <String, _FileImports>{};
  final out = <_RawExtracted>[];

  ParsedFile? loadFile(String filePath) {
    final existing = unitCache[filePath];
    if (existing != null) {
      return existing;
    }
    final file = File(filePath);
    if (!file.existsSync()) {
      return null;
    }
    try {
      final source = file.readAsStringSync();
      final unit = parseString(
        content: source,
        path: filePath,
        throwIfDiagnostics: false,
      ).unit;
      final parsed = ParsedFile(unit: unit, source: source);
      unitCache[filePath] = parsed;
      return parsed;
    } on FileSystemException {
      return null;
    }
  }

  _FileImports? importsFor(String filePath, String ownerPackage) {
    final cached = importsByPath[filePath];
    if (cached != null) {
      return cached;
    }
    final parsed = loadFile(filePath);
    if (parsed == null) {
      return null;
    }
    final collected = _collectImports(
      parsed.unit,
      currentPackage: ownerPackage,
    );
    importsByPath[filePath] = collected;
    return collected;
  }

  for (final fileSurface in files) {
    final parsed = loadFile(fileSurface.filePath);
    if (parsed == null) {
      continue;
    }
    final ownImports =
        importsFor(fileSurface.filePath, fileSurface.ownerPackage) ??
        const _FileImports([], {});
    final effectiveImports = fileSurface.partParents.isEmpty
        ? ownImports
        : _mergeImports([
            ownImports,
            for (final parentPath in fileSurface.partParents)
              ?importsFor(
                parentPath,
                surface.files[parentPath]?.ownerPackage ??
                    fileSurface.ownerPackage,
              ),
          ]);

    _extractFromUnit(
      package: pkg.name,
      path: fileSurface.filePath,
      source: parsed.source,
      unit: parsed.unit,
      imports: effectiveImports,
      resolveEntries: fileSurface.matchingBarrels,
      resolveConditions: fileSurface.matchingConditions,
      onSymbol: (symbol) {
        out.add(
          _RawExtracted(
            symbol: symbol,
            ownerPackage: fileSurface.ownerPackage,
          ),
        );
      },
    );
  }
  return out;
}

void _extractFromUnit({
  required String package,
  required String path,
  required String source,
  required CompilationUnit unit,
  required _FileImports imports,
  required List<String> Function(String symbolName) resolveEntries,
  required List<String> Function(String symbolName) resolveConditions,
  required void Function(ApiSymbol symbol) onSymbol,
}) {
  for (final declaration in unit.declarations) {
    _extractDeclaration(
      package: package,
      path: path,
      source: source,
      unit: unit,
      declaration: declaration,
      imports: imports,
      resolveEntries: resolveEntries,
      resolveConditions: resolveConditions,
      onSymbol: onSymbol,
    );
  }
}

void _extractDeclaration({
  required String package,
  required String path,
  required String source,
  required CompilationUnit unit,
  required CompilationUnitMember declaration,
  required _FileImports imports,
  required List<String> Function(String symbolName) resolveEntries,
  required List<String> Function(String symbolName) resolveConditions,
  required void Function(ApiSymbol symbol) onSymbol,
}) {
  if (declaration is ClassDeclaration) {
    final name = declaration.namePart.typeName.lexeme;
    _emitTypeSymbol(
      package: package,
      path: path,
      source: source,
      unit: unit,
      declaration: declaration,
      name: name,
      keyword: declaration.classKeyword,
      body: declaration.body,
      kind: classKind(declaration),
      supertypes: supertypeNames(
        extendsClause: declaration.extendsClause,
        withClause: declaration.withClause,
        implementsClause: declaration.implementsClause,
      ),
      imports: imports,
      resolveEntries: resolveEntries,
      resolveConditions: resolveConditions,
      onSymbol: onSymbol,
    );
    return;
  }
  if (declaration is ClassTypeAlias) {
    // Must precede TypeAlias check because ClassTypeAlias implements
    // TypeAlias.
    final name = declaration.name.lexeme;
    if (name.startsWith('_')) {
      return;
    }
    final entries = resolveEntries(name);
    if (entries.isEmpty) {
      return;
    }
    onSymbol(
      _buildNode(
        package: package,
        entries: entries,
        conditions: resolveConditions(name),
        path: path,
        unit: unit,
        name: name,
        kind: classAliasKind(declaration),
        lineAt: declaration.typedefKeyword.offset,
        header: sliceTokens(
          source,
          firstCodeToken(declaration),
          declaration.semicolon.offset + 1,
        ),
        members: const [],
        supertypes: supertypeNames(
          superclass: declaration.superclass,
          withClause: declaration.withClause,
          implementsClause: declaration.implementsClause,
        ),
        signature: declaration,
        annotated: declaration,
        imports: imports,
      ),
    );
    return;
  }
  if (declaration is MixinDeclaration) {
    final name = declaration.name.lexeme;
    _emitTypeSymbol(
      package: package,
      path: path,
      source: source,
      unit: unit,
      declaration: declaration,
      name: name,
      keyword: declaration.mixinKeyword,
      body: declaration.body,
      kind: mixinKind(declaration),
      supertypes: [
        if (declaration.onClause case final MixinOnClause onClause)
          for (final type in onClause.superclassConstraints) type.name.lexeme,
        ...supertypeNames(implementsClause: declaration.implementsClause),
      ],
      imports: imports,
      resolveEntries: resolveEntries,
      resolveConditions: resolveConditions,
      onSymbol: onSymbol,
    );
    return;
  }
  if (declaration is ExtensionDeclaration) {
    // Unnamed extensions in Dart are library-private and cannot be imported.
    final plain = declaration.name?.lexeme;
    if (plain == null || plain.startsWith('_')) {
      return;
    }
    _emitTypeSymbol(
      package: package,
      path: path,
      source: source,
      unit: unit,
      declaration: declaration,
      name: plain,
      keyword: declaration.extensionKeyword,
      body: declaration.body,
      kind: 'extension',
      supertypes: [
        if (declaration.onClause case final ExtensionOnClause onClause)
          if (onClause.extendedType case final NamedType named)
            named.name.lexeme,
      ],
      imports: imports,
      resolveEntries: resolveEntries,
      resolveConditions: resolveConditions,
      onSymbol: onSymbol,
    );
    return;
  }
  if (declaration is ExtensionTypeDeclaration) {
    final name = declaration.namePart.typeName.lexeme;
    _emitTypeSymbol(
      package: package,
      path: path,
      source: source,
      unit: unit,
      declaration: declaration,
      name: name,
      keyword: declaration.extensionKeyword,
      body: declaration.body,
      kind: 'extension type',
      supertypes: supertypeNames(
        implementsClause: declaration.implementsClause,
      ),
      imports: imports,
      resolveEntries: resolveEntries,
      resolveConditions: resolveConditions,
      onSymbol: onSymbol,
    );
    return;
  }
  if (declaration is EnumDeclaration) {
    final name = declaration.namePart.typeName.lexeme;
    if (name.startsWith('_')) {
      return;
    }
    final entries = resolveEntries(name);
    if (entries.isEmpty) {
      return;
    }
    final body = declaration.body;
    final constants = body.constants
        .map((c) => formatEnumConstant(source, c))
        .join(', ');
    onSymbol(
      _buildNode(
        package: package,
        entries: entries,
        conditions: resolveConditions(name),
        path: path,
        unit: unit,
        name: name,
        kind: 'enum',
        lineAt: declaration.enumKeyword.offset,
        header: sliceTokens(
          source,
          firstCodeToken(declaration),
          enumBodyHeaderEnd(body),
        ),
        members: [
          if (constants.isNotEmpty) 'values: $constants;',
          ...memberLines(source, body.members),
        ],
        supertypes: supertypeNames(
          withClause: declaration.withClause,
          implementsClause: declaration.implementsClause,
        ),
        signature: declaration,
        annotated: declaration,
        imports: imports,
      ),
    );
    return;
  }
  if (declaration is TypeAlias) {
    final name = declaration.name.lexeme;
    if (name.startsWith('_')) {
      return;
    }
    final entries = resolveEntries(name);
    if (entries.isEmpty) {
      return;
    }
    onSymbol(
      _buildNode(
        package: package,
        entries: entries,
        conditions: resolveConditions(name),
        path: path,
        unit: unit,
        name: name,
        kind: 'typedef',
        lineAt: declaration.name.offset,
        header: sliceTokens(
          source,
          firstCodeToken(declaration),
          declaration.semicolon.offset + 1,
        ),
        members: const [],
        supertypes: const [],
        signature: declaration,
        annotated: declaration,
        imports: imports,
      ),
    );
    return;
  }
  if (declaration is FunctionDeclaration) {
    final name = declaration.name.lexeme;
    if (name.startsWith('_')) {
      return;
    }
    final entries = resolveEntries(name);
    if (entries.isEmpty) {
      return;
    }
    onSymbol(
      _buildNode(
        package: package,
        entries: entries,
        conditions: resolveConditions(name),
        path: path,
        unit: unit,
        name: name,
        kind: declaration.isGetter
            ? 'getter'
            : declaration.isSetter
            ? 'setter'
            : 'function',
        lineAt: declaration.name.offset,
        header:
            '${sliceTokens(
              source,
              firstCodeToken(declaration),
              declaration.functionExpression.body.offset,
            )};',
        members: const [],
        supertypes: const [],
        signature: declaration,
        annotated: declaration,
        imports: imports,
      ),
    );
    return;
  }
  if (declaration is TopLevelVariableDeclaration) {
    final list = declaration.variables;
    if (list.variables.isEmpty) {
      return;
    }
    final prefixText = sliceTokens(
      source,
      firstCodeToken(declaration),
      list.variables.first.offset,
    );
    final kind = list.isConst ? 'constant' : 'variable';
    for (final variable in list.variables) {
      final name = variable.name.lexeme;
      if (name.startsWith('_')) {
        continue;
      }
      final entries = resolveEntries(name);
      if (entries.isEmpty) {
        continue;
      }
      final formatted = formatVariable(source, variable);
      onSymbol(
        _buildNode(
          package: package,
          entries: entries,
          conditions: resolveConditions(name),
          path: path,
          unit: unit,
          name: name,
          kind: kind,
          lineAt: variable.offset,
          header: '$prefixText $formatted;',
          members: const [],
          supertypes: const [],
          signature: declaration,
          annotated: declaration,
          imports: imports,
        ),
      );
    }
  }
}

void _emitTypeSymbol({
  required String package,
  required String path,
  required String source,
  required CompilationUnit unit,
  required AnnotatedNode declaration,
  required String name,
  required Token keyword,
  required ClassBody body,
  required String kind,
  required List<String> supertypes,
  required _FileImports imports,
  required List<String> Function(String symbolName) resolveEntries,
  required List<String> Function(String symbolName) resolveConditions,
  required void Function(ApiSymbol symbol) onSymbol,
}) {
  if (name.startsWith('_')) {
    return;
  }
  final entries = resolveEntries(name);
  if (entries.isEmpty) {
    return;
  }
  onSymbol(
    _buildNode(
      package: package,
      entries: entries,
      conditions: resolveConditions(name),
      path: path,
      unit: unit,
      name: name,
      kind: kind,
      lineAt: keyword.offset,
      header: sliceTokens(
        source,
        firstCodeToken(declaration),
        classBodyHeaderEnd(body),
      ),
      members: memberLines(source, body.members),
      supertypes: supertypes,
      signature: declaration,
      annotated: declaration,
      imports: imports,
    ),
  );
}

ApiSymbol _buildNode({
  required String package,
  required List<String> entries,
  required List<String> conditions,
  required String path,
  required CompilationUnit unit,
  required String name,
  required String kind,
  required int lineAt,
  required String header,
  required List<String> members,
  required List<String> supertypes,
  required AstNode signature,
  required AnnotatedNode annotated,
  required _FileImports imports,
}) {
  final collected = SignatureTypes.collect(
    signature,
    prefixToPackage: imports.prefixToPackage,
  );
  return ApiSymbol(
    name: name,
    kind: kind,
    package: package,
    entries: entries,
    path: path,
    line: unit.lineInfo.getLocation(lineAt).lineNumber,
    header: header,
    members: members,
    supertypes: supertypes,
    references: collected.references,
    importedPackages: imports.importedPackages,
    prefixedTargets: collected.prefixedTargets,
    conditions: conditions,
    doc: extractDocSummary(annotated),
    deprecated: extractDeprecated(annotated),
  );
}

final class _FileImports {
  const _FileImports(this.importedPackages, this.prefixToPackage);

  final List<String> importedPackages;
  final Map<String, String> prefixToPackage;
}

_FileImports _collectImports(
  CompilationUnit unit, {
  required String currentPackage,
}) {
  final imported = <String>{};
  final prefixes = <String, String>{};
  final conflictingPrefixes = <String>{};
  for (final directive in unit.directives) {
    if (directive is ImportDirective) {
      final uri = directive.uri.stringValue;
      if (uri == null || uri.startsWith('dart:')) {
        continue;
      }
      final String targetPkg;
      if (uri.startsWith('package:')) {
        final slash = uri.indexOf('/');
        if (slash < 0) {
          continue;
        }
        targetPkg = uri.substring('package:'.length, slash);
        if (targetPkg != currentPackage) {
          imported.add(targetPkg);
        }
      } else {
        targetPkg = currentPackage;
      }
      final prefix = directive.prefix?.name;
      if (prefix != null) {
        _recordPrefix(prefixes, conflictingPrefixes, prefix, targetPkg);
      }
    }
  }
  final sorted = imported.toList(growable: false)..sort();
  return _FileImports(sorted, prefixes);
}

_FileImports _mergeImports(List<_FileImports> sources) {
  final imported = <String>{};
  final prefixes = <String, String>{};
  final conflicts = <String>{};
  for (final src in sources) {
    imported.addAll(src.importedPackages);
    for (final entry in src.prefixToPackage.entries) {
      _recordPrefix(prefixes, conflicts, entry.key, entry.value);
    }
  }
  final sorted = imported.toList(growable: false)..sort();
  return _FileImports(sorted, prefixes);
}

void _recordPrefix(
  Map<String, String> prefixes,
  Set<String> conflicts,
  String prefix,
  String targetPkg,
) {
  if (conflicts.contains(prefix)) {
    return;
  }
  final existing = prefixes[prefix];
  if (existing != null && existing != targetPkg) {
    conflicts.add(prefix);
    prefixes.remove(prefix);
  } else {
    prefixes[prefix] = targetPkg;
  }
}

String _insert(Map<String, ApiSymbol> nodes, String package, ApiSymbol symbol) {
  var key = '$package.${symbol.name}';
  var suffix = 1;
  while (nodes.containsKey(key)) {
    key = '$package.${symbol.name}#${++suffix}';
  }
  nodes[key] = symbol;
  return key;
}
