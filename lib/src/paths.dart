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
    prefix = unified.substring(0, 2);
    rest = unified.substring(2);
    if (rest.startsWith('/')) {
      prefix = '$prefix/';
      rest = rest.substring(1);
    }
  } else if (unified.startsWith('//')) {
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
  if (!normPath.startsWith(prefix)) {
    return null;
  }
  return normPath.substring(prefix.length);
}

/// Resolves the owning package for [path] using longest-prefix matching across
/// [resolved] packages, falling back to [fallback] if none match.
String ownerPackageOfPath(
  String path,
  Map<String, ResolvedPackage> resolved, {
  required String fallback,
}) {
  final normPath = _toSlash(path);
  String? bestPkg;
  var bestLen = -1;
  for (final pkg in resolved.values) {
    final prefix = _dirPrefix(pkg.libPath);
    if (normPath.startsWith(prefix) && prefix.length > bestLen) {
      bestLen = prefix.length;
      bestPkg = pkg.name;
    }
  }
  return bestPkg ?? fallback;
}

/// Lists all `.dart` files under [root] without following symlinks, skipping
/// broken links or unreadable subdirectories instead of failing the whole walk.
List<File> listDartFilesSafe(Directory root) {
  if (!root.existsSync()) {
    return const [];
  }
  final out = <File>[];
  final stack = <Directory>[root];
  while (stack.isNotEmpty) {
    final dir = stack.removeLast();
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
        stack.add(entity);
      }
    }
  }
  out.sort((a, b) => a.path.compareTo(b.path));
  return out;
}

String _dirPrefix(String dir) {
  var normDir = _toSlash(dir);
  while (normDir.length > 1 && normDir.endsWith('/')) {
    normDir = normDir.substring(0, normDir.length - 1);
  }
  return normDir == '/' ? '/' : '$normDir/';
}

String _toSlash(String path) => path.replaceAll(r'\', '/');
