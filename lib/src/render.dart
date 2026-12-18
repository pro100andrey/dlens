/// Rendering for `dlens map`, `dlens show`, `dlens search`, `dlens tree`,
/// and `dlens cache`.
library;

import 'dart:convert';

import 'cache.dart';
import 'graph.dart';
import 'index.dart';
import 'member_docs.dart';
import 'model.dart';
import 'query.dart';

const _tailLines = 40;
const _reexportPreviewLimit = 20;
const _summaryBarrelPreviewLimit = 3;
const _summaryKindPreviewLimit = 5;
const _summaryReexportOwnerPreviewLimit = 4;

const _kindOrder = <String, int>{
  'sealed class': 0,
  'abstract interface class': 1,
  'abstract base class': 2,
  'abstract final class': 3,
  'abstract mixin class': 4,
  'abstract class': 5,
  'base mixin class': 6,
  'mixin class': 7,
  'base class': 8,
  'interface class': 9,
  'final class': 10,
  'class': 11,
  'base mixin': 12,
  'mixin': 13,
  'enum': 14,
  'extension type': 15,
  'extension': 16,
  'typedef': 17,
  'function': 18,
  'getter': 19,
  'setter': 20,
  'constant': 21,
  'variable': 22,
};

/// Renders the L0 compact API map across all selected packages.
///
/// When [summary] is `true`, emits an ultra-compact per-package digest
/// (symbol counts, barrel preview, kind counts, and re-export counts).
String compactGraph(
  GraphResult result, {
  bool asJson = false,
  bool excludeDeprecated = false,
  bool summary = false,
}) {
  if (summary) {
    return asJson
        ? _compactSummaryJson(result, excludeDeprecated: excludeDeprecated)
        : _compactSummaryMarkdown(result, excludeDeprecated: excludeDeprecated);
  }
  if (asJson) {
    return _compactJson(result, excludeDeprecated: excludeDeprecated);
  }
  final buffer = StringBuffer()
    ..writeln('# Compact API graph — generated, do not edit')
    ..writeln()
    ..writeln(
      'Only the graph: public barrels, type hierarchy, symbol names.',
    )
    ..writeln(
      'Do NOT guess constructors or methods. Inspect exact contracts with:',
    )
    ..writeln('  dlens show "<Symbol>"')
    ..writeln('  dlens search "<Keyword>"')
    ..writeln('  dlens tree "<Symbol>"')
    ..writeln();

  final indexed = _indexPackagesForMap(
    result,
    excludeDeprecated: excludeDeprecated,
  );
  final symbolIndex = excludeDeprecated
      ? SymbolIndex.fromGraph(result.symbols)
      : null;
  final missingSet = result.missingPackages.toSet();

  for (final package in result.packages) {
    if (missingSet.contains(package)) {
      buffer
        ..writeln('## package:$package')
        ..writeln('- missing from package_config.json')
        ..writeln();
      continue;
    }
    final pkgData = _buildPackageMapData(
      package,
      indexed,
      excludeDeprecated: excludeDeprecated,
      symbolIndex: symbolIndex,
    );
    if (pkgData.nodes.isEmpty && pkgData.reexportedByOwner.isEmpty) {
      buffer
        ..writeln('## package:$package')
        ..writeln('- no public Dart API surface — not import-called')
        ..writeln();
      continue;
    }
    buffer
      ..writeln('## package:$package')
      ..writeln(
        '- barrels: ${pkgData.barrels.map((uri) => '`$uri`').join(', ')}',
      );
    if (pkgData.hierarchy.isNotEmpty) {
      buffer.writeln('- hierarchy:');
      for (final entry in pkgData.hierarchy.entries) {
        buffer.writeln('  - ${entry.key} -> [${entry.value.join(', ')}]');
      }
    }
    for (final kind in pkgData.kinds.entries) {
      buffer.writeln('- ${kind.key}: ${kind.value.join(', ')}');
    }
    if (pkgData.reexportedByOwner.isNotEmpty) {
      buffer.writeln('- re-exports:');
      for (final owner in pkgData.reexportedByOwner.entries) {
        final names = owner.value;
        final preview = names.take(_reexportPreviewLimit).join(', ');
        final extra = names.length > _reexportPreviewLimit
            ? ', +${names.length - _reexportPreviewLimit} more'
            : '';
        buffer.writeln('  - package:${owner.key}: $preview$extra');
      }
    }
    buffer.writeln();
  }
  return buffer.toString();
}

String _compactJson(GraphResult result, {required bool excludeDeprecated}) {
  final indexed = _indexPackagesForMap(
    result,
    excludeDeprecated: excludeDeprecated,
  );
  final symbolIndex = excludeDeprecated
      ? SymbolIndex.fromGraph(result.symbols)
      : null;
  final missingSet = result.missingPackages.toSet();
  final packagesJson = <String, Object?>{};

  for (final package in result.packages) {
    if (missingSet.contains(package)) {
      packagesJson[package] = {'status': 'missing'};
      continue;
    }
    final pkgData = _buildPackageMapData(
      package,
      indexed,
      excludeDeprecated: excludeDeprecated,
      symbolIndex: symbolIndex,
    );
    if (pkgData.nodes.isEmpty && pkgData.reexportedByOwner.isEmpty) {
      packagesJson[package] = {'status': 'empty'};
      continue;
    }
    packagesJson[package] = {
      'status': pkgData.nodes.isEmpty ? 'reexport' : 'ok',
      'barrels': pkgData.barrels,
      'hierarchy': pkgData.hierarchy,
      'kinds': pkgData.kinds,
      if (pkgData.reexportedByOwner.isNotEmpty)
        'reexports': pkgData.reexportedByOwner,
    };
  }
  return '${const JsonEncoder.withIndent('  ').convert({
    'packages': packagesJson,
    'symbolCount': indexed.symbolCount,
  })}\n';
}

String _compactSummaryMarkdown(
  GraphResult result, {
  required bool excludeDeprecated,
}) {
  final indexed = _indexPackagesForMap(
    result,
    excludeDeprecated: excludeDeprecated,
  );
  final missingSet = result.missingPackages.toSet();
  final buffer = StringBuffer()
    ..writeln('# Compact API summary — generated, do not edit')
    ..writeln()
    ..writeln(
      'Total: ${indexed.symbolCount} symbol(s) across '
      '${result.packages.length} package(s).',
    )
    ..writeln(
      'Drill down with `dlens map --packages=<pkg>`, `dlens show "<Symbol>"`, '
      'or `dlens search "<Keyword>" [pkg:<pkg>]`.',
    )
    ..writeln();

  for (final package in result.packages) {
    if (missingSet.contains(package)) {
      buffer.writeln(
        '- **package:$package** — missing from package_config.json',
      );
      continue;
    }
    final pkgData = _buildPackageMapData(package, indexed);
    if (pkgData.nodes.isEmpty && pkgData.reexportedByOwner.isEmpty) {
      buffer.writeln(
        '- **package:$package** — 0 symbols (no public Dart API surface)',
      );
      continue;
    }
    final barrels = pkgData.barrels;
    final barrelPreview = _formatPreview(
      barrels.map((uri) => '`$uri`').toList(growable: false),
      _summaryBarrelPreviewLimit,
    );
    final reexportCounts = _sortedReexportCounts(pkgData.reexportedByOwner);
    final totalReexports = reexportCounts.fold<int>(
      0,
      (sum, entry) => sum + entry.value,
    );
    final ownerPreview = _formatPreview(
      [
        for (final entry in reexportCounts) '${entry.key}: ${entry.value}',
      ],
      _summaryReexportOwnerPreviewLimit,
    );

    if (pkgData.nodes.isEmpty) {
      buffer.writeln(
        '- **package:$package** — 0 own symbols, '
        're-exports $totalReexports ($ownerPreview), '
        '${barrels.length} barrel(s) ($barrelPreview)',
      );
      continue;
    }

    final kindCounts = _sortedKindCounts(pkgData.kinds);
    final shownKinds = kindCounts
        .take(_summaryKindPreviewLimit)
        .map((entry) => '${entry.key} (${entry.value})')
        .toList();
    if (kindCounts.length > _summaryKindPreviewLimit) {
      shownKinds.add('+${kindCounts.length - _summaryKindPreviewLimit} other');
    }
    final reexportSuffix = reexportCounts.isEmpty
        ? ''
        : '; re-exports $totalReexports ($ownerPreview)';
    buffer.writeln(
      '- **package:$package** — ${pkgData.nodes.length} symbol(s), '
      '${barrels.length} barrel(s) ($barrelPreview) | '
      '${shownKinds.join(', ')}$reexportSuffix',
    );
  }
  return buffer.toString();
}

String _compactSummaryJson(
  GraphResult result, {
  required bool excludeDeprecated,
}) {
  final indexed = _indexPackagesForMap(
    result,
    excludeDeprecated: excludeDeprecated,
  );
  final missingSet = result.missingPackages.toSet();
  final packagesJson = <String, Object?>{};

  for (final package in result.packages) {
    if (missingSet.contains(package)) {
      packagesJson[package] = {'status': 'missing'};
      continue;
    }
    final pkgData = _buildPackageMapData(package, indexed);
    if (pkgData.nodes.isEmpty && pkgData.reexportedByOwner.isEmpty) {
      packagesJson[package] = {'status': 'empty', 'symbolCount': 0};
      continue;
    }
    final kindCounts = _sortedKindCounts(pkgData.kinds);
    final reexportCounts = _sortedReexportCounts(pkgData.reexportedByOwner);
    packagesJson[package] = {
      'status': pkgData.nodes.isEmpty ? 'reexport' : 'ok',
      'symbolCount': pkgData.nodes.length,
      'barrelCount': pkgData.barrels.length,
      'barrels': pkgData.barrels
          .take(_summaryBarrelPreviewLimit)
          .toList(growable: false),
      if (pkgData.barrels.length > _summaryBarrelPreviewLimit)
        'barrelsTruncated': true,
      'kindCounts': {
        for (final entry in kindCounts) entry.key: entry.value,
      },
      if (reexportCounts.isNotEmpty)
        'reexportCounts': {
          for (final entry in reexportCounts) entry.key: entry.value,
        },
    };
  }

  return '${const JsonEncoder.withIndent('  ').convert({
    'summary': true,
    'symbolCount': indexed.symbolCount,
    'packageCount': result.packages.length,
    'packages': packagesJson,
  })}\n';
}

List<MapEntry<String, int>> _sortedKindCounts(Map<String, List<String>> kinds) {
  final entries =
      [
        for (final entry in kinds.entries)
          MapEntry(entry.key, entry.value.length),
      ]..sort((a, b) {
        final byCount = b.value.compareTo(a.value);
        if (byCount != 0) {
          return byCount;
        }
        final oa = _kindOrder[a.key] ?? 99;
        final ob = _kindOrder[b.key] ?? 99;
        return oa != ob ? oa.compareTo(ob) : a.key.compareTo(b.key);
      });
  return entries;
}

List<MapEntry<String, int>> _sortedReexportCounts(
  Map<String, List<String>> reexportedByOwner,
) {
  final entries =
      [
        for (final entry in reexportedByOwner.entries)
          MapEntry(entry.key, entry.value.length),
      ]..sort((a, b) {
        final byCount = b.value.compareTo(a.value);
        return byCount != 0 ? byCount : a.key.compareTo(b.key);
      });
  return entries;
}

String _formatPreview(List<String> items, int limit) {
  final preview = items.take(limit).join(', ');
  if (items.length <= limit) {
    return preview;
  }
  return '$preview, +${items.length - limit} more';
}

({
  int symbolCount,
  Map<String, List<ApiSymbol>> ownByPkg,
  Map<String, List<ApiSymbol>> reexportedByPkg,
  Map<String, Set<String>> barrelsByPkg,
})
_indexPackagesForMap(
  GraphResult result, {
  required bool excludeDeprecated,
}) {
  final ownByPkg = <String, List<ApiSymbol>>{};
  final reexportedByPkg = <String, List<ApiSymbol>>{};
  final barrelsByPkg = <String, Set<String>>{};
  var count = 0;

  for (final node in result.symbols.values) {
    if (excludeDeprecated && node.deprecated != null) {
      continue;
    }
    count++;
    ownByPkg.putIfAbsent(node.package, () => []).add(node);
    final seenReexportPkgs = <String>{};
    for (final uri in node.entries) {
      final barrelPkg = SymbolIndex.barrelPackage(uri);
      if (barrelPkg == null) {
        continue;
      }
      barrelsByPkg.putIfAbsent(barrelPkg, () => <String>{}).add(uri);
      if (barrelPkg != node.package && seenReexportPkgs.add(barrelPkg)) {
        reexportedByPkg.putIfAbsent(barrelPkg, () => []).add(node);
      }
    }
  }

  return (
    symbolCount: count,
    ownByPkg: ownByPkg,
    reexportedByPkg: reexportedByPkg,
    barrelsByPkg: barrelsByPkg,
  );
}

({
  List<ApiSymbol> nodes,
  List<String> barrels,
  Map<String, List<String>> hierarchy,
  Map<String, List<String>> kinds,
  Map<String, List<String>> reexportedByOwner,
})
_buildPackageMapData(
  String package,
  ({
    int symbolCount,
    Map<String, List<ApiSymbol>> ownByPkg,
    Map<String, List<ApiSymbol>> reexportedByPkg,
    Map<String, Set<String>> barrelsByPkg,
  })
  indexed, {
  bool excludeDeprecated = false,
  SymbolIndex? symbolIndex,
}) {
  final nodes = List<ApiSymbol>.from(indexed.ownByPkg[package] ?? const [])
    ..sort((a, b) => a.name.compareTo(b.name));
  final reexported = indexed.reexportedByPkg[package] ?? const [];
  final barrelSet = indexed.barrelsByPkg[package] ?? const <String>{};

  final barrels = _sortBarrels(package, barrelSet);

  final hierarchy = <String, List<String>>{};
  for (final node in nodes) {
    if (node.subtypes.isNotEmpty) {
      final filtered = <String>[];
      for (final sub in node.subtypes) {
        if (excludeDeprecated && symbolIndex != null) {
          final targets = symbolIndex.resolveEdgeTargets(
            fromPackage: package,
            edgeRef: sub,
          );
          if (targets.isNotEmpty &&
              targets.every((target) => target.deprecated != null)) {
            continue;
          }
        }
        if (!filtered.contains(sub)) {
          filtered.add(sub);
        }
      }
      if (filtered.isNotEmpty) {
        final list = hierarchy.putIfAbsent(node.name, () => []);
        for (final sub in filtered) {
          if (!list.contains(sub)) {
            list.add(sub);
          }
        }
      }
    }
  }

  final kindsRaw = <String, Set<String>>{};
  for (final node in nodes) {
    kindsRaw.putIfAbsent(node.kind, () => <String>{}).add(node.name);
  }
  final sortedKindKeys = kindsRaw.keys.toList(growable: false)
    ..sort((a, b) {
      final oa = _kindOrder[a] ?? 99;
      final ob = _kindOrder[b] ?? 99;
      return oa != ob ? oa.compareTo(ob) : a.compareTo(b);
    });
  final kinds = <String, List<String>>{
    for (final key in sortedKindKeys)
      key: kindsRaw[key]!.toList(growable: false)..sort(),
  };

  final reexportSets = <String, Set<String>>{};
  for (final node in reexported) {
    reexportSets.putIfAbsent(node.package, () => <String>{}).add(node.name);
  }
  final sortedOwners = reexportSets.keys.toList(growable: false)..sort();
  final reexportedByOwner = <String, List<String>>{
    for (final owner in sortedOwners)
      owner: reexportSets[owner]!.toList(growable: false)..sort(),
  };

  return (
    nodes: nodes,
    barrels: barrels,
    hierarchy: hierarchy,
    kinds: kinds,
    reexportedByOwner: reexportedByOwner,
  );
}

List<String> _sortBarrels(String package, Set<String> barrels) {
  final canonical = 'package:$package/$package.dart';
  final list = barrels.toList(growable: false)
    ..sort((a, b) {
      if (a == canonical && b != canonical) {
        return -1;
      }
      if (b == canonical && a != canonical) {
        return 1;
      }
      final aRel = a.startsWith('package:$package/')
          ? a.substring('package:$package/'.length)
          : a;
      final bRel = b.startsWith('package:$package/')
          ? b.substring('package:$package/'.length)
          : b;
      final aNested = aRel.contains('/');
      final bNested = bRel.contains('/');
      if (aNested != bNested) {
        return aNested ? 1 : -1;
      }
      return a.compareTo(b);
    });
  return list;
}

/// Renders the L1 search report (Markdown cards or JSON).
String searchReport(
  Map<String, ApiSymbol> graph,
  ParsedQuery parsed, {
  Map<String, String> sourceOverrides = const {},
}) {
  final opts = parsed.options;
  if (parsed.flagError != null) {
    return 'error: ${parsed.flagError}\n'
        'usage: dlens search [global options] <terms...> [pkg:<p>] '
        '[kind:<k>] [member:<m>] [barrel:<b>] [extends:<t>] [uses:<t>] '
        '[usedby:<t>] [--limit N] [--edges N] [--docs] [--member-docs] '
        '[--no-deprecated] [--deprecated-only] [--json]\n';
  }
  final matched = matchQuery(graph, parsed);
  final full = matched.length <= opts.cardLimit
      ? matched.length
      : opts.cardLimit;
  final shownNodes = matched.take(full).toList(growable: false);
  final includeDoc = opts.showDocs || opts.showMemberDocs;
  final memberDocsBySymbol = opts.showMemberDocs
      ? extractMemberDocs(shownNodes, sourceOverrides: sourceOverrides)
      : const <ApiSymbol, SymbolMemberDocs>{};

  if (opts.asJson) {
    final matchesJson = [
      for (final node in shownNodes)
        node.toReportJson(
          includeDoc: includeDoc,
          memberDocs: memberDocsBySymbol[node]?.bySignature,
          enumValueDocs: memberDocsBySymbol[node]?.enumValueDocs,
        ),
    ];
    return '${const JsonEncoder.withIndent('  ').convert({
      'query': parsed.raw,
      'total': matched.length,
      'shown': matchesJson.length,
      'truncated': matched.length > matchesJson.length,
      'matches': matchesJson,
    })}\n';
  }
  if (matched.isEmpty) {
    final candidates = graph.values.where((node) {
      if (opts.excludeDeprecated && node.deprecated != null) {
        return false;
      }
      if (opts.deprecatedOnly && node.deprecated == null) {
        return false;
      }
      if (parsed.pkgs.isNotEmpty &&
          !parsed.pkgs.any((p) => SymbolIndex.matchesPackage(node, p))) {
        return false;
      }
      return true;
    });
    final hints = suggestions(candidates, parsed.terms);
    final hint = hints.isEmpty ? '' : ' Did you mean: ${hints.join(', ')}?';
    return 'No symbols matched "${parsed.raw}".$hint\n';
  }
  final buffer = StringBuffer()
    ..writeln(
      '# API graph search: "${parsed.raw}" (${matched.length} matches)',
    )
    ..writeln();
  for (final node in shownNodes) {
    _card(buffer, node, opts, memberDocs: memberDocsBySymbol[node]);
  }
  if (matched.length > full) {
    buffer.writeln('### Other matches (narrow the query for cards):');
    var shown = 0;
    for (final node in matched.skip(full)) {
      if (shown == _tailLines) {
        break;
      }
      shown++;
      buffer.writeln('- ${node.brief}');
    }
    final hidden = matched.length - full - shown;
    if (hidden > 0) {
      buffer.writeln(
        '- ... and $hidden more — narrow with pkg:/kind: or --limit',
      );
    }
  }
  return buffer.toString();
}

/// Renders exact contract cards for one or more symbols (`dlens show`).
String showReport(
  Map<String, ApiSymbol> graph,
  List<String> targets, {
  List<String> pkgs = const [],
  SearchOptions options = const SearchOptions(),
  Map<String, String> sourceOverrides = const {},
}) {
  final result = resolveShowTargets(
    graph,
    targets,
    pkgs: pkgs,
    excludeDeprecated: options.excludeDeprecated,
  );
  final includeDoc = options.showDocs || options.showMemberDocs;
  final memberDocsBySymbol = options.showMemberDocs
      ? extractMemberDocs(result.matches, sourceOverrides: sourceOverrides)
      : const <ApiSymbol, SymbolMemberDocs>{};

  if (options.asJson) {
    final matchesJson = [
      for (final node in result.matches)
        node.toReportJson(
          includeDoc: includeDoc,
          memberDocs: memberDocsBySymbol[node]?.bySignature,
          enumValueDocs: memberDocsBySymbol[node]?.enumValueDocs,
        ),
    ];
    return '${const JsonEncoder.withIndent('  ').convert({
      'targets': result.targets,
      'matches': matchesJson,
      'missing': [
        for (final miss in result.missing) {
            'target': miss.target,
            'suggestions': miss.suggestions,
          },
      ],
    })}\n';
  }

  final buffer = StringBuffer();
  for (final node in result.matches) {
    _card(buffer, node, options, memberDocs: memberDocsBySymbol[node]);
  }
  for (final miss in result.missing) {
    final hint = miss.suggestions.isEmpty
        ? ''
        : ' Did you mean: ${miss.suggestions.join(', ')}?';
    buffer.writeln('No symbol matched "${miss.target}".$hint');
  }
  return buffer.toString();
}

/// Renders ancestor and descendant type trees for [target].
String treeReport(
  Map<String, ApiSymbol> graph,
  String target, {
  List<String> pkgs = const [],
  int maxDepth = 6,
  bool asJson = false,
}) {
  final index = SymbolIndex.fromGraph(graph);
  final hierarchy = buildHierarchy(
    graph,
    target,
    pkgs: pkgs,
    maxDepth: maxDepth,
    index: index,
  );
  if (hierarchy == null) {
    final bare = target.contains('.') ? target.split('.').last : target;
    final pkgFilters = pkgs.map((p) => p.toLowerCase()).toList(growable: false);
    final candidates = pkgFilters.isEmpty
        ? graph.values
        : graph.values.where(
            (node) =>
                pkgFilters.any((f) => SymbolIndex.matchesPackage(node, f)),
          );
    final hints = suggestions(candidates, [bare.toLowerCase()]);
    final hint = hints.isEmpty ? '' : ' Did you mean: ${hints.join(', ')}?';
    if (asJson) {
      return '${const JsonEncoder.withIndent('  ').convert({
        'target': target,
        'roots': const <Object?>[],
        'suggestions': hints,
      })}\n';
    }
    return 'No symbols matched "$target".$hint\n';
  }
  if (asJson) {
    return '${const JsonEncoder.withIndent('  ').convert({
      'target': target,
      'roots': [
        for (final root in hierarchy.roots) {
            'name': root.name,
            'package': root.package,
            'kind': root.kind,
            'entry': root.entry,
          },
      ],
      'ancestors': hierarchy.ancestors,
      'descendants': hierarchy.descendants,
    })}\n';
  }

  final buffer = StringBuffer();
  for (final root in hierarchy.roots) {
    final key = index.keyFor(root);
    final headerSuffix = root.conditions.isEmpty
        ? ''
        : ' [${root.conditions.join(', ')}]';
    buffer
      ..writeln(
        '## ${root.name}$headerSuffix — ${root.kind} in '
        'package:${root.package}',
      )
      ..writeln('- import: `${root.entry}`');

    final up = hierarchy.ancestors[key];
    if (up != null && up.isNotEmpty) {
      buffer.writeln('- supertypes:');
      _writeTree(
        buffer,
        package: root.package,
        edges: up,
        childrenByKey: hierarchy.ancestors,
        index: index,
        indent: '  ',
        seen: <String>{key},
        activePath: <String>{key},
      );
    }

    final down = hierarchy.descendants[key];
    if (down != null && down.isNotEmpty) {
      buffer.writeln('- subtypes:');
      _writeTree(
        buffer,
        package: root.package,
        edges: down,
        childrenByKey: hierarchy.descendants,
        index: index,
        indent: '  ',
        seen: <String>{key},
        activePath: <String>{key},
      );
    } else if (up == null || up.isEmpty) {
      buffer.writeln('- no supertypes or subtypes in graph');
    }
    buffer.writeln();
  }
  return buffer.toString();
}

/// Renders cache inspection statistics for `dlens cache info`.
String cacheInfoReport(CacheInfo info, {bool asJson = false}) {
  if (asJson) {
    return '${const JsonEncoder.withIndent('  ').convert({
      'directory': info.directory,
      'version': info.version,
      'files': info.fileCount,
      'bytes': info.totalBytes,
    })}\n';
  }
  final kb = (info.totalBytes / 1024).toStringAsFixed(1);
  return 'cache directory: ${info.directory}\n'
      'cache version: v${info.version}\n'
      'cached packages: ${info.fileCount} ($kb KiB)\n';
}

void _writeTree(
  StringBuffer buffer, {
  required String package,
  required List<String> edges,
  required Map<String, List<String>> childrenByKey,
  required SymbolIndex index,
  required String indent,
  required Set<String> seen,
  required Set<String> activePath,
}) {
  final emittedLeafLabels = <String>{};
  for (final edge in edges) {
    final targets = index.resolveEdgeTargets(
      fromPackage: package,
      edgeRef: edge,
    );
    if (targets.isEmpty) {
      if (emittedLeafLabels.add(edge)) {
        buffer.writeln('$indent- $edge');
      }
      continue;
    }
    for (final resolved in targets) {
      final nextKey = index.keyFor(resolved);
      final condSuffix = targets.length > 1 && resolved.conditions.isNotEmpty
          ? ' [${resolved.conditions.join(', ')}]'
          : '';
      final label = '$edge$condSuffix';
      final nextEdges = childrenByKey[nextKey];
      final hasMore = nextEdges != null && nextEdges.isNotEmpty;
      if (activePath.contains(nextKey)) {
        buffer.writeln('$indent- $label (cycle)');
        continue;
      }
      if (!seen.add(nextKey)) {
        if (hasMore) {
          buffer.writeln('$indent- $label (see above)');
        } else if (emittedLeafLabels.add(label)) {
          buffer.writeln('$indent- $label');
        }
        continue;
      }
      if (!hasMore && !emittedLeafLabels.add(label)) {
        continue;
      }
      buffer.writeln('$indent- $label');
      if (hasMore) {
        activePath.add(nextKey);
        _writeTree(
          buffer,
          package: resolved.package,
          edges: nextEdges,
          childrenByKey: childrenByKey,
          index: index,
          indent: '$indent  ',
          seen: seen,
          activePath: activePath,
        );
        activePath.remove(nextKey);
      }
    }
  }
}

void _card(
  StringBuffer buffer,
  ApiSymbol node,
  SearchOptions opts, {
  SymbolMemberDocs? memberDocs,
}) {
  final depTag = node.deprecated != null ? ' [DEPRECATED]' : '';
  buffer.writeln(
    '## ${node.name} — ${node.kind} in package:${node.package}$depTag',
  );
  if (node.deprecated != null && node.deprecated!.isNotEmpty) {
    buffer.writeln('- deprecated: ${node.deprecated}');
  }
  if (node.conditions.isNotEmpty) {
    buffer.writeln('- condition: ${node.conditions.join(', ')}');
  }
  if ((opts.showDocs || opts.showMemberDocs) && node.doc != null) {
    buffer.writeln('- doc: ${node.doc}');
  }
  buffer
    ..writeln('- import: ${node.entries.map((e) => '`$e`').join(', ')}')
    ..writeln('- source: ${node.path}:${node.line}');
  if (node.supertypes.isNotEmpty) {
    _edgeLine(buffer, 'extends/implements/on', node.supertypes, opts.edgeLimit);
  }
  if (node.subtypes.isNotEmpty) {
    _edgeLine(buffer, 'subtypes', node.subtypes, opts.edgeLimit);
  }
  if (node.uses.isNotEmpty) {
    _edgeLine(buffer, 'uses', node.uses, opts.edgeLimit);
  }
  if (node.usedBy.isNotEmpty) {
    _edgeLine(buffer, 'used by', node.usedBy, opts.edgeLimit);
  }
  buffer.writeln('```dart');
  if (node.members.isEmpty) {
    buffer.writeln(
      node.header.endsWith(';') ? node.header : '${node.header} {}',
    );
  } else {
    buffer.writeln('${node.header} {');
    for (var i = 0; i < node.members.length; i++) {
      final member = node.members[i];
      if (i == 0 &&
          node.kind == 'enum' &&
          member.startsWith('values: ') &&
          memberDocs != null &&
          memberDocs.enumValueDocs.isNotEmpty) {
        for (final entry in memberDocs.enumValueDocs.entries) {
          buffer.writeln('  /// ${entry.key}: ${entry.value}');
        }
      } else {
        final doc = memberDocs?.bySignature[member];
        if (doc != null) {
          buffer.writeln('  /// $doc');
        }
      }
      buffer.writeln('  $member');
    }
    buffer.writeln('}');
  }
  buffer
    ..writeln('```')
    ..writeln();
}

void _edgeLine(
  StringBuffer buffer,
  String label,
  List<String> edges,
  int shownEdges,
) {
  if (edges.length <= shownEdges) {
    buffer.writeln('- $label: ${edges.join(', ')}');
    return;
  }
  buffer.writeln(
    '- $label: ${edges.length} total, showing $shownEdges: '
    '${edges.take(shownEdges).join(', ')}',
  );
}
