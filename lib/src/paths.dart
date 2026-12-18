/// Cross-platform filesystem path helpers safe for arbitrary path characters.
library;

import 'dart:io';

import 'packages.dart';

/// Trims trailing `/` and [Platform.pathSeparator] while preserving root `/`
/// or Windows drive roots such as `C:\`.
String stripTrailingSep(String path) {
  var result = path;
  while (result.length > 1 &&
      (result.endsWith('/') || result.endsWith(Platform.pathSeparator))) {
    if (Platform.isWindows &&
        result.length == 3 &&
        result[1] == ':' &&
        (result[2] == '/' || result[2] == r'\')) {
      break;
    }
    result = result.substring(0, result.length - 1);
  }
  return result;
}

/// Normalizes [path] to an absolute path with `.` and `..` segments collapsed
/// without going through [Uri.resolve] (which breaks on `#`, `?`, and `%`).
String normalizePath(String path) {
  final sep = Platform.pathSeparator;
  final raw = path.isEmpty
      ? Directory.current.path
      : (File(path).isAbsolute
            ? path
            : '${stripTrailingSep(Directory.current.path)}$sep$path');

  final unified = raw.replaceAll(r'\', '/');
  var prefix = '';
  var rest = unified;

  if (unified.length >= 2 && unified[1] == ':') {
    final drive = unified[0].toUpperCase();
    prefix = '$drive:';
    rest = unified.substring(2);
    if (rest.startsWith('/')) {
      prefix = '$prefix/';
      rest = rest.substring(1);
    }
  } else if (Platform.isWindows && unified.startsWith('//')) {
    prefix = '//';
    rest = unified.substring(2);
  } else if (unified.startsWith('/')) {
    prefix = '/';
    rest = unified.substring(1);
  }

  final segments = <String>[];
  for (final part in rest.split('/')) {
    if (part.isEmpty || part == '.') {
      continue;
    }
    if (part == '..') {
      if (segments.isNotEmpty && segments.last != '..') {
        segments.removeLast();
      } else if (prefix.isEmpty) {
        segments.add('..');
      }
      continue;
    }
    segments.add(part);
  }

  final joined = '$prefix${segments.join('/')}';
  final native = sep == '/' ? joined : joined.replaceAll('/', sep);
  return stripTrailingSep(native.isEmpty ? sep : native);
}

/// Resolves [target] against [baseDir], returning a normalized path.
String resolvePath(String baseDir, String target) {
  if (target.isEmpty) {
    return normalizePath(baseDir);
  }
  if (File(target).isAbsolute) {
    return normalizePath(target);
  }
  return normalizePath(
    '${stripTrailingSep(baseDir)}${Platform.pathSeparator}$target',
  );
}

/// Returns the forward-slash relative path of [path] inside [dir], or `null`
/// if [path] does not reside under [dir].
String? relativeTo(String path, String dir) {
  final normPath = _toSlash(path);
  final prefix = _dirPrefix(dir);
  if (!_cmpPath(normPath).startsWith(_cmpPath(prefix))) {
    return null;
  }
  return normPath.substring(prefix.length);
}

/// Lists all `.dart` files under [root] without following symlinks, skipping
/// broken links or unreadable subdirectories instead of failing the whole walk.
///
/// When [skipSrc] is `true`, skips the immediate `src/` subdirectory under
/// [root] (useful when enumerating public barrel entrypoints).
List<File> listDartFilesSafe(Directory root, {bool skipSrc = false}) {
  if (!root.existsSync()) {
    return const [];
  }
  final out = <File>[];
  final stack = <Directory>[root];
  while (stack.isNotEmpty) {
    final dir = stack.removeLast();
    final checkSrc = skipSrc && identical(dir, root);
    final List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false);
    } on FileSystemException {
      continue;
    }
    for (final entity in entries) {
      if (entity is File) {
        if (entity.path.endsWith('.dart')) {
          out.add(entity);
        }
      } else if (entity is Directory) {
        if (checkSrc && _basename(entity.path) == 'src') {
          continue;
        }
        stack.add(entity);
      }
    }
  }
  out.sort((a, b) => a.path.compareTo(b.path));
  return out;
}

/// Cached longest-prefix package matcher for fast symbol ownership lookup.
final class PathOwnerMatcher {
  /// Builds a [PathOwnerMatcher] from [resolved] packages.
  factory PathOwnerMatcher(Map<String, ResolvedPackage> resolved) {
    final entries = <({String prefix, String cmpPrefix, String name})>[
      for (final pkg in resolved.values)
        () {
          final prefix = _dirPrefix(pkg.libPath);
          return (prefix: prefix, cmpPrefix: _cmpPath(prefix), name: pkg.name);
        }(),
    ]..sort((a, b) => b.prefix.length.compareTo(a.prefix.length));

    final nestedOwners = <String>{};
    for (var i = 0; i < entries.length; i++) {
      final inner = entries[i].cmpPrefix;
      for (var j = i + 1; j < entries.length; j++) {
        final outer = entries[j];
        if (inner.startsWith(outer.cmpPrefix) &&
            inner.length > outer.cmpPrefix.length) {
          nestedOwners.add(outer.name);
        }
      }
    }
    return PathOwnerMatcher._(entries, nestedOwners);
  }

  PathOwnerMatcher._(this._entries, this._packagesWithNested);

  final List<({String prefix, String cmpPrefix, String name})> _entries;
  final Set<String> _packagesWithNested;
  final Map<String, String?> _cache = {};

  /// Whether another package root resides inside [packageName]'s library
  /// directory.
  bool hasNestedPackages(String packageName) =>
      _packagesWithNested.contains(packageName);

  /// Returns the owning package of [path] via longest-prefix match, or
  /// [fallback] if no package root matches.
  String ownerOf(String path, {required String fallback}) {
    if (_cache.containsKey(path)) {
      return _cache[path] ?? fallback;
    }
    final normPath = _cmpPath(_toSlash(path));
    String? matched;
    for (final entry in _entries) {
      if (normPath.startsWith(entry.cmpPrefix)) {
        matched = entry.name;
        break;
      }
    }
    _cache[path] = matched;
    return matched ?? fallback;
  }
}

String _basename(String path) {
  final norm = stripTrailingSep(path);
  final slash = norm.lastIndexOf('/');
  final back = norm.lastIndexOf(r'\');
  final idx = slash > back ? slash : back;
  return idx < 0 ? norm : norm.substring(idx + 1);
}

String _dirPrefix(String dir) {
  var normDir = _toSlash(dir);
  while (normDir.length > 1 && normDir.endsWith('/')) {
    normDir = normDir.substring(0, normDir.length - 1);
  }
  return normDir == '/' ? '/' : '$normDir/';
}

String _toSlash(String path) =>
    path.contains(r'\') ? path.replaceAll(r'\', '/') : path;

String _cmpPath(String slashPath) =>
    Platform.isWindows ? slashPath.toLowerCase() : slashPath;
