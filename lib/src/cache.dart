/// Per-package global disk cache for parsed [ApiSymbol]s.
library;

import 'dart:io';
import 'dart:isolate';

import 'cache_codec.dart';
import 'model.dart';
import 'packages.dart';
import 'paths.dart';

/// Active binary cache schema version.
const cacheVersion = 1;

final _safeNamePattern = RegExp('[^a-zA-Z0-9_-]');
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

/// File path for a package's cache binary inside [cacheDir].
String cacheFilePath(String cacheDir, String packageName, String rootPath) {
  final safeName = packageName.replaceAll(_safeNamePattern, '_');
  final normRoot = Platform.isWindows
      ? normalizePath(rootPath).toLowerCase()
      : normalizePath(rootPath);
  final hash = _hash64Hex(normRoot);
  return '${stripTrailingSep(normalizePath(cacheDir))}'
      '${Platform.pathSeparator}${safeName}_$hash.bin';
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

  /// Number of `.bin` package cache files present.
  final int fileCount;

  /// Total byte size across `.bin` cache files.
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
      if (entity is File && entity.path.endsWith('.bin')) {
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

/// Deletes all `.bin` and leftover `.tmp` cache files in [cacheDir] and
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
          (entity.path.endsWith('.bin') || entity.path.endsWith('.tmp'))) {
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
///
/// Pass [includeDetails] as `false` for commands such as `dlens map` and
/// `dlens tree` to skip decoding signatures, members, doc comments, and type
/// references.
CachedPackage? readPackageCache(
  String cacheDir,
  ResolvedPackage pkg,
  Map<String, ResolvedPackage> allPackages, {
  bool includeDetails = true,
}) {
  final file = File(cacheFilePath(cacheDir, pkg.name, pkg.rootPath));
  if (!file.existsSync()) {
    return null;
  }
  try {
    return decodePackageCache(
      file.readAsBytesSync(),
      expectedPackage: pkg.name,
      expectedLibPath: pkg.libPath,
      expectedStamp: packageStamp(pkg),
      allPackages: allPackages,
      stampOf: packageStamp,
      includeDetails: includeDetails,
    );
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
  List<ApiSymbol> symbols, {
  String? stamp,
}) {
  final file = File(cacheFilePath(cacheDir, pkg.name, pkg.rootPath));
  final isolateTag = identityHashCode(Isolate.current);
  final micros = DateTime.now().microsecondsSinceEpoch;
  final tmpFile = File(
    '${file.path}.$pid.$isolateTag.$micros.${_tmpCounter++}.tmp',
  );
  try {
    file.parent.createSync(recursive: true);
    final encoded = encodePackageCache(
      package: pkg.name,
      libPath: pkg.libPath,
      stamp: stamp ?? packageStamp(pkg),
      reexportedStamps: reexportedStamps,
      symbols: symbols,
    );
    tmpFile
      ..writeAsBytesSync(encoded)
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
