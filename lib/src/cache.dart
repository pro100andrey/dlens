/// Per-package global disk cache for parsed [ApiSymbol]s.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'model.dart';
import 'packages.dart';
import 'paths.dart';

/// Cache schema version; bump whenever symbol extraction or format changes.
const cacheVersion = 2;

var _tmpCounter = 0;

/// Returns the default per-user global cache directory.
String defaultCacheDir() {
  final sep = Platform.pathSeparator;
  final xdg = Platform.environment['XDG_CACHE_HOME'];
  if (xdg != null && xdg.isNotEmpty) {
    return '$xdg${sep}dlens${sep}v$cacheVersion';
  }
  if (Platform.isWindows) {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.isNotEmpty) {
      return '$localAppData${sep}dlens${sep}v$cacheVersion';
    }
  }
  final home = Platform.environment['HOME'];
  if (home != null && home.isNotEmpty) {
    return '$home$sep.cache${sep}dlens${sep}v$cacheVersion';
  }
  return '${Directory.systemTemp.path}${sep}dlens_cache${sep}v$cacheVersion';
}

/// Deterministic freshness stamp for [pkg].
///
/// Immutable pub-cache and versioned Flutter SDK packages use [ResolvedPackage]
/// identity without touching the filesystem. Local/path packages hash the
/// sorted list of `.dart` relative paths, sizes, and modification times.
String packageStamp(ResolvedPackage pkg) {
  if (pkg.immutableKey != null) {
    return 'immutable:${pkg.immutableKey}';
  }
  if (pkg.isPubCache) {
    return 'immutable:${pkg.rootPath}';
  }
  return 'local:${_dirStamp(Directory(pkg.libPath))}';
}

/// File path for a package's cache JSON inside [cacheDir].
String cacheFilePath(String cacheDir, String packageName, String rootPath) {
  final safeName = packageName.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_');
  final hash = _hash64Hex(rootPath);
  return '$cacheDir${Platform.pathSeparator}${safeName}_$hash.json';
}

/// Cached payload for one package before cross-package merging.
final class CachedPackage {
  /// Creates a cached package payload.
  const CachedPackage({
    required this.symbols,
    required this.reexportedPackages,
  });

  /// Extracted symbols owned or re-exported by this package.
  final List<ApiSymbol> symbols;

  /// External packages whose symbols are re-exported by this package.
  final Set<String> reexportedPackages;
}

/// Summary statistics for the on-disk symbol cache.
final class CacheInfo {
  /// Creates a [CacheInfo] snapshot.
  const CacheInfo({
    required this.directory,
    required this.version,
    required this.fileCount,
    required this.totalBytes,
  });

  /// Directory inspected.
  final String directory;

  /// Active cache schema version.
  final int version;

  /// Number of `.json` package cache files present.
  final int fileCount;

  /// Total byte size across `.json` cache files.
  final int totalBytes;
}

/// Inspects [cacheDir] and returns file count and byte size statistics.
CacheInfo inspectCache(String cacheDir) {
  final dir = Directory(cacheDir);
  if (!dir.existsSync()) {
    return CacheInfo(
      directory: cacheDir,
      version: cacheVersion,
      fileCount: 0,
      totalBytes: 0,
    );
  }
  var count = 0;
  var bytes = 0;
  try {
    for (final entity in dir.listSync()) {
      if (entity is File && entity.path.endsWith('.json')) {
        try {
          bytes += entity.lengthSync();
          count++;
        } on FileSystemException {
          continue;
        }
      }
    }
  } on FileSystemException {
    // Directory unreadable; report what was collected so far.
  }
  return CacheInfo(
    directory: cacheDir,
    version: cacheVersion,
    fileCount: count,
    totalBytes: bytes,
  );
}

/// Deletes all `.json` and leftover `.tmp` cache files in [cacheDir] and
/// returns the number of removed files.
int clearCache(String cacheDir) {
  final dir = Directory(cacheDir);
  if (!dir.existsSync()) {
    return 0;
  }
  var removed = 0;
  try {
    for (final entity in dir.listSync()) {
      if (entity is File &&
          (entity.path.endsWith('.json') || entity.path.endsWith('.tmp'))) {
        try {
          entity.deleteSync();
          removed++;
        } on FileSystemException {
          continue;
        }
      }
    }
  } on FileSystemException {
    return removed;
  }
  return removed;
}

/// Reads cached symbols for [pkg] if present and fresh (including any
/// re-exported packages whose files contribute symbols).
CachedPackage? readPackageCache(
  String cacheDir,
  ResolvedPackage pkg,
  Map<String, ResolvedPackage> allPackages,
) {
  final file = File(cacheFilePath(cacheDir, pkg.name, pkg.rootPath));
  if (!file.existsSync()) {
    return null;
  }
  try {
    final Object? decoded = jsonDecode(file.readAsStringSync());
    if (decoded case final Map<String, Object?> payload) {
      if (payload['cacheVersion'] != cacheVersion ||
          payload['package'] != pkg.name ||
          payload['libPath'] != pkg.libPath ||
          payload['stamp'] != packageStamp(pkg)) {
        return null;
      }
      final reexported = <String>{};
      if (payload['reexportedStamps'] case final Map<String, Object?> stamps) {
        for (final entry in stamps.entries) {
          final targetPkg = allPackages[entry.key];
          if (targetPkg == null || entry.value != packageStamp(targetPkg)) {
            return null;
          }
          reexported.add(entry.key);
        }
      } else {
        return null;
      }
      if (payload['symbols'] case final List<Object?> items) {
        final symbols = <ApiSymbol>[];
        for (final item in items) {
          if (item case final Map<String, Object?> json) {
            symbols.add(ApiSymbol.fromJson(json));
          } else {
            return null;
          }
        }
        return CachedPackage(
          symbols: symbols,
          reexportedPackages: reexported,
        );
      }
    }
    return null;
  } on FormatException {
    return null;
  } on FileSystemException {
    return null;
  }
}

/// Persists extracted [symbols] for [pkg] into [cacheDir] atomically via a
/// temporary file + rename.
void writePackageCache(
  String cacheDir,
  ResolvedPackage pkg,
  Map<String, String> reexportedStamps,
  List<ApiSymbol> symbols,
) {
  final file = File(cacheFilePath(cacheDir, pkg.name, pkg.rootPath));
  final isolateTag = identityHashCode(Isolate.current);
  final tmpFile = File('${file.path}.$pid.$isolateTag.${_tmpCounter++}.tmp');
  try {
    file.parent.createSync(recursive: true);
    tmpFile
      ..writeAsStringSync(
        jsonEncode({
          'cacheVersion': cacheVersion,
          'package': pkg.name,
          'libPath': pkg.libPath,
          'stamp': packageStamp(pkg),
          'reexportedStamps': reexportedStamps,
          'symbols': [for (final symbol in symbols) symbol.toJson()],
        }),
      )
      ..renameSync(file.path);
  } on FileSystemException {
    // Cache writes are best-effort optimizations; clean up temp file if left.
    try {
      if (tmpFile.existsSync()) {
        tmpFile.deleteSync();
      }
    } on FileSystemException {
      // Ignore cleanup failure.
    }
  }
}

String _dirStamp(Directory dir) {
  if (!dir.existsSync()) {
    return 'missing';
  }
  final rootNorm = stripTrailingSep(normalizePath(dir.path));
  final records = <String>[];
  for (final entity in listDartFilesSafe(dir)) {
    try {
      final stat = entity.statSync();
      final rel =
          relativeTo(normalizePath(entity.path), rootNorm) ?? entity.path;
      records.add(
        '$rel:${stat.size}:${stat.modified.microsecondsSinceEpoch}',
      );
    } on FileSystemException {
      continue;
    }
  }
  records.sort();
  return '${records.length}@${_hash64Hex(records.join('\n'))}';
}

/// Computes a 64-bit fingerprint using two independent 32-bit FNV-1a lanes so
/// integer arithmetic stays strictly within 32 bits (safe for all runtimes).
String _hash64Hex(String input) {
  var h1 = 0x811c9dc5;
  var h2 = 0x811c9dc5 ^ 0x9e3779b9;
  for (final unit in input.codeUnits) {
    h1 ^= unit;
    h1 = (h1 * 0x01000193) & 0xffffffff;
    h2 ^= unit + 31;
    h2 = (h2 * 0x01000193) & 0xffffffff;
  }
  return '${h1.toRadixString(16).padLeft(8, '0')}'
      '${h2.toRadixString(16).padLeft(8, '0')}';
}
