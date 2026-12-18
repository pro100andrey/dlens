/// Package discovery from `.dart_tool/package_config.json` and
/// `pubspec.yaml` (including Dart Pub Workspaces).
library;

import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import 'paths.dart';

/// A resolved Dart package entry from `package_config.json`.
final class ResolvedPackage {
  /// Creates a resolved package descriptor.
  const ResolvedPackage({
    required this.name,
    required this.rootPath,
    required this.libPath,
    required this.isPubCache,
    this.immutableKey,
  });

  /// Package name as declared in `package_config.json`.
  final String name;

  /// Normalized package root directory path.
  final String rootPath;

  /// Normalized package library root (typically `<rootPath>/lib`).
  final String libPath;

  /// Whether this package resides inside a pub cache directory.
  final bool isPubCache;

  /// Optional immutability key (such as pub-cache path or Flutter SDK
  /// versioned path) allowing cache validation without walking source files.
  final String? immutableKey;
}

/// Controls which packages are selected for indexing.
final class PackageSelection {
  /// Creates package selection filters.
  const PackageSelection({
    this.explicit = const [],
    this.includeDev = false,
    this.includeSelf = false,
    this.includeAll = false,
  });

  /// Explicit package names to index (overrides pubspec discovery).
  final List<String> explicit;

  /// Whether to include direct `dev_dependencies`.
  final bool includeDev;

  /// Whether to include the root and workspace packages themselves.
  final bool includeSelf;

  /// Whether to include every package present in `package_config.json`.
  final bool includeAll;
}

/// Locates `.dart_tool/package_config.json` starting at [root] and
/// walking ancestor directories (for Pub Workspaces or nested subdirectories).
File? findPackageConfig(String root) => _findUp(
  root,
  (dirPath, sep) => '$dirPath$sep.dart_tool${sep}package_config.json',
);

/// Locates the nearest `pubspec.yaml` starting at [root] and walking ancestor
/// directories.
File? findPubspec(String root) =>
    _findUp(root, (dirPath, sep) => '$dirPath${sep}pubspec.yaml');

File? _findUp(
  String root,
  String Function(String dirPath, String sep) buildPath,
) {
  var current = Directory(normalizePath(root));
  final sep = Platform.pathSeparator;
  while (true) {
    final base = stripTrailingSep(current.path);
    final candidate = File(buildPath(base, sep));
    if (candidate.existsSync()) {
      return candidate;
    }
    final parent = current.parent;
    if (parent.path == current.path) {
      return null;
    }
    current = parent;
  }
}

/// Reads `.dart_tool/package_config.json` for [root], resolving relative
/// `rootUri` values against the config file's own directory and extracting
/// pub-cache / Flutter SDK immutability metadata when available.
Map<String, ResolvedPackage>? readPackageConfig(String root) {
  final configFile = findPackageConfig(root);
  if (configFile == null) {
    return null;
  }
  try {
    final Object? decoded = jsonDecode(configFile.readAsStringSync());
    if (decoded is! Map<String, Object?>) {
      return null;
    }
    final entries = decoded['packages'];
    if (entries is! List<Object?>) {
      return null;
    }

    final pubCacheEnv = Platform.environment['PUB_CACHE'];
    final localAppData = Platform.environment['LOCALAPPDATA'];
    final configPubCache = _tryFilePathFromUri(decoded['pubCache']);
    final flutterRoot = _tryFilePathFromUri(decoded['flutterRoot']);
    final flutterVersion = decoded['flutterVersion'] is String
        ? decoded['flutterVersion']! as String
        : null;

    final configUri = configFile.absolute.uri;
    final result = <String, ResolvedPackage>{};

    for (final entry in entries) {
      if (entry is! Map<String, Object?>) {
        continue;
      }
      final name = entry['name'];
      final rawRootUri = entry['rootUri'];
      if (name is! String || rawRootUri is! String) {
        continue;
      }
      final packageUri = entry['packageUri'] is String
          ? entry['packageUri']! as String
          : 'lib/';
      final rootPath = _resolveUriToPath(configUri, rawRootUri);
      if (rootPath == null) {
        continue;
      }
      final libPath = _resolveUriToPath(Uri.directory(rootPath), packageUri);
      if (libPath == null) {
        continue;
      }

      final isPubCache = _isPubCachePath(
        rootPath,
        pubCacheEnv: pubCacheEnv,
        configPubCache: configPubCache,
        localAppData: localAppData,
      );

      String? immutableKey;
      if (isPubCache) {
        immutableKey = rootPath;
      } else if (flutterRoot != null &&
          flutterVersion != null &&
          flutterVersion.isNotEmpty &&
          relativeTo(rootPath, flutterRoot) != null) {
        immutableKey = 'flutter:$flutterVersion:$rootPath';
      }

      result[name] = ResolvedPackage(
        name: name,
        rootPath: rootPath,
        libPath: libPath,
        isPubCache: isPubCache,
        immutableKey: immutableKey,
      );
    }
    return result;
  } on FormatException {
    return null;
  } on FileSystemException {
    return null;
  }
}

/// Selects package names to inspect according to [selection] and the nearest
/// `pubspec.yaml` from [root] (plus any Pub Workspace members).
List<String> selectPackages(
  String root,
  Map<String, ResolvedPackage> resolved,
  PackageSelection selection,
) {
  if (selection.explicit.isNotEmpty) {
    final seen = <String>{};
    return [
      for (final name in selection.explicit)
        if (name.isNotEmpty && seen.add(name)) name,
    ];
  }
  if (selection.includeAll) {
    return resolved.keys.toList(growable: false)..sort();
  }
  final pubspec = findPubspec(root);
  if (pubspec == null) {
    return resolved.keys.toList(growable: false)..sort();
  }
  final selected = <String>{};
  _collectFromPubspec(pubspec, selection, selected, <String>{});
  if (selected.isEmpty) {
    return const [];
  }
  return selected.toList(growable: false)..sort();
}

void _collectFromPubspec(
  File pubspec,
  PackageSelection selection,
  Set<String> selected,
  Set<String> visitedDirs,
) {
  final dirPath = normalizePath(pubspec.parent.path);
  if (!visitedDirs.add(dirPath)) {
    return;
  }
  final doc = _readYamlMap(pubspec);
  if (doc == null) {
    return;
  }
  if (selection.includeSelf) {
    final name = _yamlString(doc.nodes['name']);
    if (name != null && name.isNotEmpty) {
      selected.add(name);
    }
  }
  _addMapKeys(doc.nodes['dependencies'], selected);
  if (selection.includeDev) {
    _addMapKeys(doc.nodes['dev_dependencies'], selected);
  }
  if (doc.nodes['workspace'] case final YamlList members) {
    for (final item in members.nodes) {
      final rel = _yamlString(item);
      if (rel == null || rel.isEmpty) {
        continue;
      }
      final memberDir = resolvePath(dirPath, rel);
      final memberPubspec = File(
        '${stripTrailingSep(memberDir)}${Platform.pathSeparator}pubspec.yaml',
      );
      if (memberPubspec.existsSync()) {
        _collectFromPubspec(memberPubspec, selection, selected, visitedDirs);
      }
    }
  }
}

YamlMap? _readYamlMap(File file) {
  try {
    final node = loadYamlNode(file.readAsStringSync());
    return node is YamlMap ? node : null;
  } on YamlException {
    return null;
  } on FileSystemException {
    return null;
  }
}

String? _yamlString(YamlNode? node) {
  if (node is YamlScalar) {
    final Object? value = node.value;
    if (value is String) {
      return value;
    }
  }
  return null;
}

void _addMapKeys(YamlNode? node, Set<String> target) {
  if (node is YamlMap) {
    for (final key in node.nodes.keys) {
      if (key is YamlNode) {
        final name = _yamlString(key);
        if (name != null && name.isNotEmpty) {
          target.add(name);
        }
      }
    }
  }
}

String? _resolveUriToPath(Uri base, String reference) {
  try {
    return _uriToPath(base.resolve(reference));
  } on FormatException {
    return null;
  }
}

String? _tryFilePathFromUri(Object? raw) {
  if (raw is! String || raw.isEmpty) {
    return null;
  }
  try {
    return _uriToPath(Uri.parse(raw));
  } on FormatException {
    return null;
  }
}

String? _uriToPath(Uri uri) {
  if (uri.scheme.isNotEmpty && uri.scheme != 'file') {
    return null;
  }
  if (uri.hasAuthority && uri.host.isNotEmpty && !Platform.isWindows) {
    return null;
  }
  return stripTrailingSep(uri.toFilePath());
}

bool _isPubCachePath(
  String path, {
  String? pubCacheEnv,
  String? configPubCache,
  String? localAppData,
}) {
  final normalized = _normCompare(path);
  if (normalized.contains('/.pub-cache/') ||
      normalized.endsWith('/.pub-cache')) {
    return true;
  }
  if (pubCacheEnv != null &&
      pubCacheEnv.isNotEmpty &&
      _isInsideRoot(normalized, pubCacheEnv)) {
    return true;
  }
  if (configPubCache != null &&
      configPubCache.isNotEmpty &&
      _isInsideRoot(normalized, configPubCache)) {
    return true;
  }
  if (localAppData != null && localAppData.isNotEmpty) {
    final winDefault =
        '${stripTrailingSep(localAppData).replaceAll(r'\', '/')}/Pub/Cache';
    if (_isInsideRoot(normalized, winDefault)) {
      return true;
    }
  }
  return false;
}

bool _isInsideRoot(String normalizedPath, String root) {
  final rootNorm = _normCompare(root);
  return normalizedPath == rootNorm || normalizedPath.startsWith('$rootNorm/');
}

String _normCompare(String path) {
  final slashed = stripTrailingSep(path).replaceAll(r'\', '/');
  return Platform.isWindows ? slashed.toLowerCase() : slashed;
}
