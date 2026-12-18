/// Reachability tracing across Dart library barrels, `export`
/// (`show`/`hide`, conditional `if (...)`, cross-package), and `part`.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

import 'packages.dart';
import 'paths.dart';

final _latestFeatureSet = FeatureSet.latestLanguageVersion();

/// Cached pair of a parsed [CompilationUnit] and its raw [source] text so
/// surface tracing and symbol extraction never read or parse a file twice.
final class ParsedFile {
  /// Creates a parsed source record.
  const ParsedFile({required this.unit, required this.source});

  /// Parsed AST compilation unit.
  final CompilationUnit unit;

  /// Raw UTF-8 source text of the file.
  final String source;
}

/// Tracks which symbol names pass an `export` directive chain.
final class ExportFilter {
  const ExportFilter._(this.shown, this.hidden);

  /// Unfiltered export (all public symbols).
  const ExportFilter.all() : shown = null, hidden = const {};

  /// Builds a filter from `show` and `hide` combinators in source order.
  factory ExportFilter.fromCombinators(List<Combinator> combinators) {
    if (combinators.isEmpty) {
      return const ExportFilter.all();
    }
    Set<String>? shown;
    final hidden = <String>{};
    for (final combinator in combinators) {
      if (combinator is ShowCombinator) {
        final names = {
          for (final id in combinator.shownNames) id.name,
        };
        final filtered = names.difference(hidden);
        shown = shown == null ? filtered : shown.intersection(filtered);
      } else if (combinator is HideCombinator) {
        final names = {
          for (final id in combinator.hiddenNames) id.name,
        };
        hidden.addAll(names);
        if (shown != null) {
          shown = shown.difference(names);
        }
      }
    }
    return ExportFilter._(
      shown == null ? null : Set<String>.unmodifiable(shown),
      Set<String>.unmodifiable(hidden),
    );
  }

  /// Explicitly shown symbol names, or `null` if unrestricted.
  final Set<String>? shown;

  /// Explicitly hidden symbol names.
  final Set<String> hidden;

  /// Combines this outer filter with an [inner] export filter.
  ExportFilter combine(ExportFilter inner) {
    final combinedHidden = {...hidden, ...inner.hidden};
    final Set<String>? combinedShown;
    if (shown != null && inner.shown != null) {
      combinedShown = shown!
          .intersection(inner.shown!)
          .difference(combinedHidden);
    } else if (shown != null) {
      combinedShown = shown!.difference(combinedHidden);
    } else if (inner.shown != null) {
      combinedShown = inner.shown!.difference(combinedHidden);
    } else {
      combinedShown = null;
    }
    return ExportFilter._(
      combinedShown == null ? null : Set<String>.unmodifiable(combinedShown),
      Set<String>.unmodifiable(combinedHidden),
    );
  }

  /// Whether [symbolName] passes this filter.
  bool allows(String symbolName) {
    if (hidden.contains(symbolName)) {
      return false;
    }
    if (shown != null) {
      return shown!.contains(symbolName);
    }
    return true;
  }

  /// Canonical key for cycle detection in export traversal.
  String get key {
    final showPart = shown == null
        ? '*'
        : (shown!.toList(growable: false)..sort()).join(',');
    final hidePart = (hidden.toList(growable: false)..sort()).join(',');
    return '$showPart!$hidePart';
  }
}

/// A single barrel path reaching a source file under [filter] and optional
/// conditional export [condition].
final class BarrelReach {
  /// Creates a barrel reachability record.
  const BarrelReach(this.barrelUri, this.filter, {this.condition});

  /// Public `package:...` barrel URI.
  final String barrelUri;

  /// Export `show`/`hide` filter along this path.
  final ExportFilter filter;

  /// Conditional export label (such as `default` or `dart.library.io`), or
  /// `null` when unconditionally exported.
  final String? condition;
}

/// All barrels reaching a single `.dart` file, its owning package, and any
/// parent library files when this file is a `part`.
final class FileSurface {
  /// Creates a [FileSurface] entry.
  FileSurface({required this.filePath, required this.ownerPackage});

  /// Normalized filesystem path to the `.dart` file.
  final String filePath;

  /// Owning package name for symbols declared in [filePath].
  final String ownerPackage;

  /// All barrel paths reaching this file.
  final List<BarrelReach> reaches = [];

  /// Parent library file paths that include this file via `part`.
  final Set<String> partParents = {};

  /// Returns deduplicated barrel URIs that allow [symbolName],
  /// preserving deterministic entry order.
  List<String> matchingBarrels(String symbolName) {
    final out = <String>[];
    final seen = <String>{};
    for (final reach in reaches) {
      if (reach.filter.allows(symbolName) && seen.add(reach.barrelUri)) {
        out.add(reach.barrelUri);
      }
    }
    return out;
  }

  /// Returns sorted conditional export labels for [symbolName], or an empty
  /// list when any matching barrel reaches [symbolName] unconditionally.
  List<String> matchingConditions(String symbolName) {
    final out = <String>{};
    for (final reach in reaches) {
      if (!reach.filter.allows(symbolName)) {
        continue;
      }
      final cond = reach.condition;
      if (cond == null) {
        return const [];
      }
      out.add(cond);
    }
    return out.toList(growable: false)..sort();
  }
}

/// Complete traced public surface of one package.
final class PackageSurface {
  /// Creates a traced [PackageSurface].
  PackageSurface({
    required this.package,
    required this.files,
    required this.reexportedPackages,
  });

  /// Package name whose barrels were traced.
  final String package;

  /// Reachable files keyed by normalized path.
  final Map<String, FileSurface> files;

  /// External packages whose symbols are re-exported by [package].
  final Set<String> reexportedPackages;
}

/// Traces all public barrels of [pkg] through `export` and `part`
/// directives, reusing parsed units and sources in [unitCache].
PackageSurface tracePackageSurface(
  ResolvedPackage pkg,
  Map<String, ResolvedPackage> allPackages,
  Map<String, ParsedFile> unitCache,
) {
  final libDir = Directory(pkg.libPath);
  if (!libDir.existsSync()) {
    return PackageSurface(
      package: pkg.name,
      files: const {},
      reexportedPackages: const {},
    );
  }
  final normalizedLib = normalizePath(libDir.path);
  final dartFiles = listDartFilesSafe(libDir, skipSrc: true);
  final ownerMatcher = PathOwnerMatcher(allPackages);
  final hasNested = ownerMatcher.hasNestedPackages(pkg.name);

  final entries = <({File file, String relative})>[];
  for (final file in dartFiles) {
    final normPath = normalizePath(file.path);
    if (hasNested &&
        ownerMatcher.ownerOf(normPath, fallback: pkg.name) != pkg.name) {
      continue;
    }
    final relative = relativeTo(normPath, normalizedLib);
    if (relative == null ||
        relative.startsWith('src/') ||
        relative == 'main.dart') {
      continue;
    }
    final parsed = _parseCached(normPath, file, unitCache);
    if (parsed == null) {
      continue;
    }
    if (parsed.unit.directives.any((d) => d is PartOfDirective)) {
      continue;
    }
    entries.add((file: file, relative: relative));
  }

  // Canonical `package:<pkg>/<pkg>.dart` first, then top-level files,
  // then subdirectory entries alphabetically.
  final canonical = '${pkg.name}.dart';
  entries.sort((a, b) {
    if (a.relative == canonical && b.relative != canonical) {
      return -1;
    }
    if (b.relative == canonical && a.relative != canonical) {
      return 1;
    }
    final aNested = a.relative.contains('/');
    final bNested = b.relative.contains('/');
    if (aNested != bNested) {
      return aNested ? 1 : -1;
    }
    return a.relative.compareTo(b.relative);
  });

  final surfaceFiles = <String, FileSurface>{};
  final reexported = <String>{};
  final seenStates = <String>{};
  final unfilteredSeen = <String>{};
  final activeStack = <String>{};

  for (final entry in entries) {
    final barrelUri = 'package:${pkg.name}/${entry.relative}';
    _traceFile(
      filePath: normalizePath(entry.file.path),
      ownerPackage: pkg.name,
      rootPackage: pkg.name,
      barrelUri: barrelUri,
      filter: const ExportFilter.all(),
      condition: null,
      parentLibraryPath: null,
      allPackages: allPackages,
      ownerMatcher: ownerMatcher,
      unitCache: unitCache,
      surfaceFiles: surfaceFiles,
      reexported: reexported,
      seenStates: seenStates,
      unfilteredSeen: unfilteredSeen,
      activeStack: activeStack,
    );
  }

  return PackageSurface(
    package: pkg.name,
    files: surfaceFiles,
    reexportedPackages: reexported,
  );
}

void _traceFile({
  required String filePath,
  required String ownerPackage,
  required String rootPackage,
  required String barrelUri,
  required ExportFilter filter,
  required String? condition,
  required String? parentLibraryPath,
  required Map<String, ResolvedPackage> allPackages,
  required PathOwnerMatcher ownerMatcher,
  required Map<String, ParsedFile> unitCache,
  required Map<String, FileSurface> surfaceFiles,
  required Set<String> reexported,
  required Set<String> seenStates,
  required Set<String> unfilteredSeen,
  required Set<String> activeStack,
}) {
  final unfilteredKey = '$filePath|$barrelUri';
  if (unfilteredSeen.contains(unfilteredKey)) {
    if (parentLibraryPath != null) {
      surfaceFiles[filePath]?.partParents.add(parentLibraryPath);
    }
    return;
  }
  final stackKey = '$filePath|$barrelUri|${filter.key}';
  if (activeStack.contains(stackKey)) {
    if (parentLibraryPath != null) {
      surfaceFiles[filePath]?.partParents.add(parentLibraryPath);
    }
    return;
  }
  final stateKey = '$filePath|$barrelUri|${condition ?? ''}|${filter.key}';
  if (!seenStates.add(stateKey)) {
    if (parentLibraryPath != null) {
      surfaceFiles[filePath]?.partParents.add(parentLibraryPath);
    }
    return;
  }
  if (ownerPackage != rootPackage) {
    reexported.add(ownerPackage);
  }
  activeStack.add(stackKey);

  try {
    final file = File(filePath);
    if (!file.existsSync()) {
      return;
    }
    final parsed = _parseCached(filePath, file, unitCache);
    if (parsed == null) {
      return;
    }
    if (condition == null && filter.shown == null && filter.hidden.isEmpty) {
      unfilteredSeen.add(unfilteredKey);
    }
    final surface = surfaceFiles.putIfAbsent(
      filePath,
      () => FileSurface(filePath: filePath, ownerPackage: ownerPackage),
    );
    surface.reaches.add(BarrelReach(barrelUri, filter, condition: condition));
    if (parentLibraryPath != null) {
      surface.partParents.add(parentLibraryPath);
    }

    for (final directive in parsed.unit.directives) {
      if (directive is PartDirective) {
        final uri = directive.uri.stringValue;
        if (uri == null) {
          continue;
        }
        final target = _resolveDirectiveTarget(
          fromFile: file,
          currentPackage: ownerPackage,
          rawUri: uri,
          allPackages: allPackages,
          ownerMatcher: ownerMatcher,
        );
        if (target != null) {
          _traceFile(
            filePath: target.path,
            ownerPackage: target.package,
            rootPackage: rootPackage,
            barrelUri: barrelUri,
            filter: filter,
            condition: condition,
            parentLibraryPath: filePath,
            allPackages: allPackages,
            ownerMatcher: ownerMatcher,
            unitCache: unitCache,
            surfaceFiles: surfaceFiles,
            reexported: reexported,
            seenStates: seenStates,
            unfilteredSeen: unfilteredSeen,
            activeStack: activeStack,
          );
        }
      } else if (directive is ExportDirective) {
        final nextFilter = filter.combine(
          ExportFilter.fromCombinators(directive.combinators),
        );
        final branches = <({String uri, String? condition})>[];
        if (directive.configurations.isEmpty) {
          if (directive.uri.stringValue case final String mainUri) {
            branches.add((uri: mainUri, condition: condition));
          }
        } else {
          if (directive.uri.stringValue case final String mainUri) {
            branches.add((
              uri: mainUri,
              condition: _combineCondition(condition, 'default'),
            ));
          }
          for (final config in directive.configurations) {
            if (config.uri.stringValue case final String condUri) {
              branches.add((
                uri: condUri,
                condition: _combineCondition(
                  condition,
                  _formatConfigCondition(config),
                ),
              ));
            }
          }
        }
        for (final branch in branches) {
          final target = _resolveDirectiveTarget(
            fromFile: file,
            currentPackage: ownerPackage,
            rawUri: branch.uri,
            allPackages: allPackages,
            ownerMatcher: ownerMatcher,
          );
          if (target != null) {
            _traceFile(
              filePath: target.path,
              ownerPackage: target.package,
              rootPackage: rootPackage,
              barrelUri: barrelUri,
              filter: nextFilter,
              condition: branch.condition,
              parentLibraryPath: null,
              allPackages: allPackages,
              ownerMatcher: ownerMatcher,
              unitCache: unitCache,
              surfaceFiles: surfaceFiles,
              reexported: reexported,
              seenStates: seenStates,
              unfilteredSeen: unfilteredSeen,
              activeStack: activeStack,
            );
          }
        }
      }
    }
  } finally {
    activeStack.remove(stackKey);
  }
}

String _combineCondition(String? outer, String inner) {
  if (outer == null || outer.isEmpty) {
    return inner;
  }
  final clauses = <String>{...outer.split(' && '), inner};
  final sorted = clauses.toList(growable: false)..sort();
  return sorted.join(' && ');
}

String _formatConfigCondition(Configuration config) {
  final name = config.name.toSource();
  final value = config.value?.stringValue;
  return value == null ? name : '$name == $value';
}

({String path, String package})? _resolveDirectiveTarget({
  required File fromFile,
  required String currentPackage,
  required String rawUri,
  required Map<String, ResolvedPackage> allPackages,
  required PathOwnerMatcher ownerMatcher,
}) {
  if (rawUri.startsWith('dart:') ||
      rawUri.contains('#') ||
      rawUri.contains('?')) {
    return null;
  }
  if (rawUri.startsWith('package:')) {
    final slash = rawUri.indexOf('/');
    if (slash <= 'package:'.length) {
      return null;
    }
    final targetPkgName = rawUri.substring('package:'.length, slash);
    final rel = _decodeRelativeUri(rawUri.substring(slash + 1));
    if (rel == null) {
      return null;
    }
    final targetPkg = allPackages[targetPkgName];
    if (targetPkg == null) {
      return null;
    }
    final libNorm = normalizePath(targetPkg.libPath);
    final targetPath = resolvePath(libNorm, rel);
    if (relativeTo(targetPath, libNorm) == null) {
      return null;
    }
    return (path: targetPath, package: targetPkgName);
  }
  final relPath = _decodeRelativeUri(rawUri);
  if (relPath == null) {
    return null;
  }
  final resolved = resolvePath(fromFile.parent.path, relPath);
  final owner = allPackages[currentPackage];
  if (owner == null) {
    return null;
  }
  final ownerLib = normalizePath(owner.libPath);
  if (relativeTo(resolved, ownerLib) == null) {
    return null;
  }
  final actualOwner = ownerMatcher.ownerOf(resolved, fallback: currentPackage);
  return (path: resolved, package: actualOwner);
}

String? _decodeRelativeUri(String raw) {
  if (raw.isEmpty || raw.startsWith('/')) {
    return null;
  }
  final parsed = Uri.tryParse(raw);
  if (parsed == null ||
      parsed.hasScheme ||
      parsed.hasAuthority ||
      parsed.path.startsWith('/')) {
    return null;
  }
  final segments = parsed.pathSegments;
  return segments.isEmpty ? parsed.path : segments.join('/');
}

ParsedFile? _parseCached(
  String normalizedPath,
  File file,
  Map<String, ParsedFile> unitCache,
) {
  final existing = unitCache[normalizedPath];
  if (existing != null) {
    return existing;
  }
  try {
    final source = file.readAsStringSync();
    final unit = parseString(
      content: source,
      path: normalizedPath,
      featureSet: _latestFeatureSet,
      throwIfDiagnostics: false,
    ).unit;
    final parsed = ParsedFile(unit: unit, source: source);
    unitCache[normalizedPath] = parsed;
    return parsed;
  } on FileSystemException {
    return null;
  }
}
