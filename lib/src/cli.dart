/// CLI dispatcher for `dlens` (synchronous and async parallel entrypoints).
library;

import 'dart:convert';
import 'dart:io';

import 'cache.dart';
import 'graph.dart';
import 'packages.dart';
import 'paths.dart';
import 'query.dart';
import 'render.dart';
import 'setup.dart';

/// Current CLI version (aligned with `pubspec.yaml`).
const dlensVersion = '0.1.0';

const _generalUsage =
    'usage: dlens <command> [options]\n'
    '\n'
    'commands:\n'
    '  map                  print (or write with --out) the compact L0 map\n'
    '  show <Symbol...>     print exact L1 contract cards for named symbols\n'
    '  search <query...>    print L1 contract cards matching all terms\n'
    '  tree <Symbol>        print ancestor/descendant type hierarchy\n'
    '  cache <action>       inspect or clear the disk cache (path|info|clear)\n'
    '  setup                install or update the dlens section in AGENTS.md\n'
    '\n'
    'global options:\n'
    '  --root <dir>         project root directory (default: .)\n'
    '  --packages <a,b,c>   comma-separated packages to index\n'
    '  --dev                include direct dev_dependencies\n'
    '  --self               include the root/workspace package itself\n'
    '  --all                include every package in package_config.json\n'
    '  --no-cache           disable reading/writing the per-package cache\n'
    '  --cache-dir <dir>    override global cache directory\n'
    '  --verbose, -v        print indexing and cache timing to stderr\n'
    '  --version, -V        print version\n'
    '  --help, -h           print help\n';

const _mapUsage =
    'usage: dlens map [global options] [--summary] [--out <file>] '
    '[--no-deprecated]\n'
    '         [--json]\n'
    '  Print the compact L0 API map (or --summary digest), or write it to '
    '--out\n'
    '  (relative to the current directory).\n';

const _showUsage =
    'usage: dlens show [global options] <Symbol...> [pkg:<p>] [--edges N]\n'
    '         [--docs] [--member-docs] [--no-deprecated] [--json]\n'
    '  Print exact contract cards for one or more symbols (supports '
    'pkg.Symbol).\n';

const _searchUsage =
    'usage: dlens search [global options] <terms...> [pkg:<p>] [kind:<k>]\n'
    '         [member:<m>] [barrel:<b>] [extends:<t>] [uses:<t>] '
    '[usedby:<t>]\n'
    '         [--limit N] [--edges N] [--docs] [--member-docs]\n'
    '         [--no-deprecated] [--deprecated-only] [--json]\n';

const _treeUsage =
    'usage: dlens tree [global options] <Symbol> [pkg:<p>] [--depth N] '
    '[--json]\n'
    '  Print supertypes and subtype tree for <Symbol> (supports pkg.Symbol).\n';

const _cacheUsage =
    'usage: dlens cache <path|info|clear> [--cache-dir <dir>] [--json]\n'
    '  Inspect or clear the per-package symbol cache.\n';

const _setupUsage =
    'usage: dlens setup [--root <dir>] [--file <path>] [--remove]\n'
    '         [--check] [--dry-run]\n'
    '  Create or update the <!-- dlens --> section in AGENTS.md '
    '(or --file).\n'
    '  Relative --file paths resolve against --root (default: .).\n';

/// Executes the `dlens` CLI synchronously and returns the exit code.
int runCli(
  List<String> args, {
  String? workingDirectory,
  StringSink? out,
  StringSink? err,
}) {
  final outSink = out ?? stdout;
  final errSink = err ?? stderr;

  final prepared = _prepareCli(
    args,
    workingDirectory: workingDirectory,
    outSink: outSink,
    errSink: errSink,
  );
  if (prepared.exitCode != null) {
    return prepared.exitCode!;
  }
  final task = prepared.task!;
  final graph = buildGraph(
    task.root,
    selection: task.selection,
    useCache: task.globals.useCache,
    cacheDir: task.cacheDir,
    linkMode: task.linkMode,
    includeDetails: task.includeDetails,
  );
  return _finishGraphCommand(
    task: task,
    graph: graph,
    outSink: outSink,
    errSink: errSink,
  );
}

/// Executes the `dlens` CLI asynchronously with parallel isolate parsing on
/// cold cache misses, and returns the exit code.
Future<int> runCliAsync(
  List<String> args, {
  String? workingDirectory,
  StringSink? out,
  StringSink? err,
}) async {
  final outSink = out ?? stdout;
  final errSink = err ?? stderr;

  final prepared = _prepareCli(
    args,
    workingDirectory: workingDirectory,
    outSink: outSink,
    errSink: errSink,
  );
  if (prepared.exitCode != null) {
    return prepared.exitCode!;
  }
  final task = prepared.task!;
  final graph = await buildGraphAsync(
    task.root,
    selection: task.selection,
    useCache: task.globals.useCache,
    cacheDir: task.cacheDir,
    linkMode: task.linkMode,
    includeDetails: task.includeDetails,
  );
  return _finishGraphCommand(
    task: task,
    graph: graph,
    outSink: outSink,
    errSink: errSink,
  );
}

final class _GraphCommandTask {
  const _GraphCommandTask({
    required this.root,
    required this.workingDir,
    required this.globals,
    required this.cacheDir,
    required this.selection,
    required this.render,
    this.outFile,
    this.excludeDeprecated = false,
    this.linkMode = GraphLinkMode.full,
    this.includeDetails = true,
  });

  final String root;
  final String workingDir;
  final _GlobalArgs globals;
  final String? cacheDir;
  final PackageSelection selection;
  final String Function(GraphResult graph) render;
  final String? outFile;
  final bool excludeDeprecated;
  final GraphLinkMode linkMode;
  final bool includeDetails;
}

({int? exitCode, _GraphCommandTask? task}) _prepareCli(
  List<String> args, {
  required String? workingDirectory,
  required StringSink outSink,
  required StringSink errSink,
}) {
  final parsedGlobals = _extractGlobals(args);
  if (parsedGlobals.error != null) {
    errSink.writeln('error: ${parsedGlobals.error}');
    return (exitCode: 1, task: null);
  }
  if (parsedGlobals.version) {
    outSink.writeln('dlens $dlensVersion');
    return (exitCode: 0, task: null);
  }

  final rest = parsedGlobals.rest;
  if (rest.isEmpty) {
    outSink.write(_generalUsage);
    return (exitCode: 0, task: null);
  }

  final first = rest.first;
  if (first == '--help' || first == '-h') {
    outSink.write(_generalUsage);
    return (exitCode: 0, task: null);
  }

  final command = first;
  final subArgs = rest.skip(1).toList(growable: false);
  final workingDir = normalizePath(workingDirectory ?? Directory.current.path);
  final resolvedCacheDir = parsedGlobals.cacheDir == null
      ? null
      : resolvePath(workingDir, parsedGlobals.cacheDir!);

  if (command == 'cache') {
    return (
      exitCode: _runCache(
        subArgs: subArgs,
        cacheDir: resolvedCacheDir,
        outSink: outSink,
        errSink: errSink,
      ),
      task: null,
    );
  }
  if (command == 'setup') {
    return (
      exitCode: _runSetup(
        subArgs: subArgs,
        globals: parsedGlobals,
        workingDirectory: workingDirectory,
        outSink: outSink,
        errSink: errSink,
      ),
      task: null,
    );
  }

  final root = _resolveRoot(parsedGlobals.root, workingDir);
  final selection = PackageSelection(
    explicit: parsedGlobals.packages,
    includeDev: parsedGlobals.includeDev,
    includeSelf: parsedGlobals.includeSelf,
    includeAll: parsedGlobals.includeAll,
  );

  switch (command) {
    case 'map':
      return _prepareMap(
        subArgs: subArgs,
        root: root,
        workingDir: workingDir,
        globals: parsedGlobals,
        cacheDir: resolvedCacheDir,
        selection: selection,
        outSink: outSink,
        errSink: errSink,
      );
    case 'show':
      return _prepareShow(
        subArgs: subArgs,
        root: root,
        workingDir: workingDir,
        globals: parsedGlobals,
        cacheDir: resolvedCacheDir,
        selection: selection,
        outSink: outSink,
        errSink: errSink,
      );
    case 'search':
      return _prepareSearch(
        subArgs: subArgs,
        root: root,
        workingDir: workingDir,
        globals: parsedGlobals,
        cacheDir: resolvedCacheDir,
        selection: selection,
        outSink: outSink,
        errSink: errSink,
      );
    case 'tree':
      return _prepareTree(
        subArgs: subArgs,
        root: root,
        workingDir: workingDir,
        globals: parsedGlobals,
        cacheDir: resolvedCacheDir,
        selection: selection,
        outSink: outSink,
        errSink: errSink,
      );
    default:
      errSink
        ..writeln('error: unknown command "$command"')
        ..write(_generalUsage);
      return (exitCode: 1, task: null);
  }
}

int _finishGraphCommand({
  required _GraphCommandTask task,
  required GraphResult? graph,
  required StringSink outSink,
  required StringSink errSink,
}) {
  if (graph == null) {
    errSink.writeln(
      'error: .dart_tool/package_config.json not found from "${task.root}" '
      '(run `dart pub get` first)',
    );
    return 1;
  }
  if (task.globals.verbose) {
    errSink.writeln(
      'dlens: ${graph.symbols.length} symbols from '
      '${graph.packages.length} packages '
      '(cache: ${graph.cacheHits} hits, ${graph.cacheMisses} misses) '
      'in ${graph.elapsedMs}ms',
    );
  }
  final output = task.render(graph);
  final outPath = task.outFile;
  if (outPath != null) {
    final target = File(resolvePath(task.workingDir, outPath));
    try {
      target.parent.createSync(recursive: true);
      target.writeAsStringSync(output);
    } on FileSystemException catch (e) {
      errSink.writeln('error: cannot write "$outPath": ${e.message}');
      return 1;
    }
    final shownSymbols = task.excludeDeprecated
        ? graph.symbols.values.where((s) => s.deprecated == null).length
        : graph.symbols.length;
    outSink.writeln(
      '$outPath: $shownSymbols public symbols '
      '(${graph.packages.length} packages)',
    );
    return 0;
  }
  outSink.write(output);
  return 0;
}

({int? exitCode, _GraphCommandTask? task}) _prepareMap({
  required List<String> subArgs,
  required String root,
  required String workingDir,
  required _GlobalArgs globals,
  required String? cacheDir,
  required PackageSelection selection,
  required StringSink outSink,
  required StringSink errSink,
}) {
  var asJson = false;
  var excludeDeprecated = false;
  var summary = false;
  String? outFile;

  for (var i = 0; i < subArgs.length; i++) {
    final arg = subArgs[i];
    if (arg == '--') {
      if (i + 1 < subArgs.length) {
        errSink.writeln('error: unknown argument "${subArgs[i + 1]}" for map');
        return (exitCode: 1, task: null);
      }
      break;
    }
    if (arg == '--help' || arg == '-h') {
      outSink.write(_mapUsage);
      return (exitCode: 0, task: null);
    }
    if (arg == '--json') {
      asJson = true;
      continue;
    }
    if (arg == '--summary') {
      summary = true;
      continue;
    }
    if (arg == '--no-deprecated') {
      excludeDeprecated = true;
      continue;
    }
    if (arg == '--out' || arg.startsWith('--out=')) {
      final parsed = _consumeOptionValue(subArgs, i, '--out');
      if (parsed.value == null) {
        errSink.writeln('error: --out expects a file path');
        return (exitCode: 1, task: null);
      }
      outFile = parsed.value;
      i = parsed.nextIndex;
      continue;
    }
    errSink.writeln('error: unknown flag "$arg" for map');
    return (exitCode: 1, task: null);
  }

  return (
    exitCode: null,
    task: _GraphCommandTask(
      root: root,
      workingDir: workingDir,
      globals: globals,
      cacheDir: cacheDir,
      selection: selection,
      outFile: outFile,
      excludeDeprecated: excludeDeprecated,
      linkMode: summary ? GraphLinkMode.none : GraphLinkMode.hierarchy,
      includeDetails: false,
      render: (graph) => compactGraph(
        graph,
        asJson: asJson,
        excludeDeprecated: excludeDeprecated,
        summary: summary,
      ),
    ),
  );
}

({int? exitCode, _GraphCommandTask? task}) _prepareShow({
  required List<String> subArgs,
  required String root,
  required String workingDir,
  required _GlobalArgs globals,
  required String? cacheDir,
  required PackageSelection selection,
  required StringSink outSink,
  required StringSink errSink,
}) {
  final targets = <String>[];
  final pkgs = <String>[];
  var options = const SearchOptions();
  var endOfFlags = false;

  for (var i = 0; i < subArgs.length; i++) {
    final arg = subArgs[i];
    if (!endOfFlags) {
      if (arg == '--') {
        endOfFlags = true;
        continue;
      }
      if (arg == '--help' || arg == '-h') {
        outSink.write(_showUsage);
        return (exitCode: 0, task: null);
      }
      if (arg == '--json') {
        options = options.copyWith(asJson: true);
        continue;
      }
      if (arg == '--docs') {
        options = options.copyWith(showDocs: true);
        continue;
      }
      if (arg == '--member-docs') {
        options = options.copyWith(showMemberDocs: true);
        continue;
      }
      if (arg == '--no-deprecated') {
        options = options.copyWith(excludeDeprecated: true);
        continue;
      }
      if (arg == '--edges' || arg.startsWith('--edges=')) {
        final parsed = _consumeOptionValue(subArgs, i, '--edges');
        final value = parsed.value != null ? int.tryParse(parsed.value!) : null;
        if (value == null || value <= 0) {
          errSink.writeln('error: --edges expects a positive number');
          return (exitCode: 1, task: null);
        }
        options = options.copyWith(edgeLimit: value);
        i = parsed.nextIndex;
        continue;
      }
      if (arg.startsWith('-')) {
        errSink.writeln('error: unknown flag "$arg" for show');
        return (exitCode: 1, task: null);
      }
      final lower = arg.toLowerCase();
      if (lower.startsWith('pkg:')) {
        final pkg = lower.substring('pkg:'.length);
        if (pkg.isEmpty || pkg == '=') {
          errSink.writeln('error: $arg expects a value after pkg:');
          return (exitCode: 1, task: null);
        }
        pkgs.add(pkg);
        continue;
      }
    }
    targets.add(arg);
  }

  if (targets.isEmpty) {
    outSink.write(_showUsage);
    return (exitCode: 0, task: null);
  }

  return (
    exitCode: null,
    task: _GraphCommandTask(
      root: root,
      workingDir: workingDir,
      globals: globals,
      cacheDir: cacheDir,
      selection: selection,
      render: (graph) => showReport(
        graph.symbols,
        targets,
        pkgs: pkgs,
        options: options,
      ),
    ),
  );
}

({int? exitCode, _GraphCommandTask? task}) _prepareSearch({
  required List<String> subArgs,
  required String root,
  required String workingDir,
  required _GlobalArgs globals,
  required String? cacheDir,
  required PackageSelection selection,
  required StringSink outSink,
  required StringSink errSink,
}) {
  final parsed = parseSearchArgs(subArgs);
  if (parsed.options.help) {
    outSink.write(_searchUsage);
    return (exitCode: 0, task: null);
  }
  if (parsed.flagError != null) {
    errSink.write(searchReport(const {}, parsed));
    return (exitCode: 1, task: null);
  }
  if (parsed.isEmpty) {
    outSink.write(_searchUsage);
    return (exitCode: 0, task: null);
  }

  return (
    exitCode: null,
    task: _GraphCommandTask(
      root: root,
      workingDir: workingDir,
      globals: globals,
      cacheDir: cacheDir,
      selection: selection,
      render: (graph) => searchReport(graph.symbols, parsed),
    ),
  );
}

({int? exitCode, _GraphCommandTask? task}) _prepareTree({
  required List<String> subArgs,
  required String root,
  required String workingDir,
  required _GlobalArgs globals,
  required String? cacheDir,
  required PackageSelection selection,
  required StringSink outSink,
  required StringSink errSink,
}) {
  String? target;
  final pkgs = <String>[];
  var maxDepth = 6;
  var asJson = false;
  var endOfFlags = false;

  for (var i = 0; i < subArgs.length; i++) {
    final arg = subArgs[i];
    if (!endOfFlags) {
      if (arg == '--') {
        endOfFlags = true;
        continue;
      }
      if (arg == '--help' || arg == '-h') {
        outSink.write(_treeUsage);
        return (exitCode: 0, task: null);
      }
      if (arg == '--json') {
        asJson = true;
        continue;
      }
      if (arg == '--depth' || arg.startsWith('--depth=')) {
        final parsed = _consumeOptionValue(subArgs, i, '--depth');
        final value = parsed.value != null ? int.tryParse(parsed.value!) : null;
        if (value == null || value <= 0) {
          errSink.writeln('error: --depth expects a positive number');
          return (exitCode: 1, task: null);
        }
        maxDepth = value;
        i = parsed.nextIndex;
        continue;
      }
      if (arg.startsWith('-')) {
        errSink.writeln('error: unknown flag "$arg" for tree');
        return (exitCode: 1, task: null);
      }
      if (arg.toLowerCase().startsWith('pkg:')) {
        final pkg = arg.substring('pkg:'.length);
        if (pkg.isEmpty || pkg == '=') {
          errSink.writeln('error: $arg expects a value after pkg:');
          return (exitCode: 1, task: null);
        }
        pkgs.add(pkg);
        continue;
      }
    }
    if (target != null) {
      errSink.writeln('error: tree accepts a single symbol name');
      return (exitCode: 1, task: null);
    }
    target = arg;
  }

  if (target == null || target.isEmpty) {
    outSink.write(_treeUsage);
    return (exitCode: 0, task: null);
  }

  final resolvedTarget = target;
  return (
    exitCode: null,
    task: _GraphCommandTask(
      root: root,
      workingDir: workingDir,
      globals: globals,
      cacheDir: cacheDir,
      selection: selection,
      linkMode: GraphLinkMode.hierarchy,
      includeDetails: false,
      render: (graph) => treeReport(
        graph.symbols,
        resolvedTarget,
        pkgs: pkgs,
        maxDepth: maxDepth,
        asJson: asJson,
      ),
    ),
  );
}

int _runCache({
  required List<String> subArgs,
  required String? cacheDir,
  required StringSink outSink,
  required StringSink errSink,
}) {
  String? action;
  var asJson = false;
  var endOfFlags = false;

  for (final arg in subArgs) {
    if (!endOfFlags) {
      if (arg == '--') {
        endOfFlags = true;
        continue;
      }
      if (arg == '--help' || arg == '-h') {
        outSink.write(_cacheUsage);
        return 0;
      }
      if (arg == '--json') {
        asJson = true;
        continue;
      }
      if (arg.startsWith('-')) {
        errSink.writeln('error: unknown flag "$arg" for cache');
        return 1;
      }
    }
    if (action != null) {
      errSink.writeln('error: cache accepts a single action (path|info|clear)');
      return 1;
    }
    action = arg;
  }

  if (action == null) {
    outSink.write(_cacheUsage);
    return 0;
  }

  final dir = cacheDir ?? defaultCacheDir();
  switch (action) {
    case 'path':
      if (asJson) {
        outSink.writeln(
          const JsonEncoder.withIndent('  ').convert({'directory': dir}),
        );
      } else {
        outSink.writeln(dir);
      }
      return 0;
    case 'info':
      outSink.write(cacheInfoReport(inspectCache(dir), asJson: asJson));
      return 0;
    case 'clear':
      final removed = clearCache(dir);
      if (asJson) {
        outSink.writeln(
          const JsonEncoder.withIndent('  ').convert({
            'directory': dir,
            'removed': removed,
          }),
        );
      } else {
        outSink.writeln('Cleared $removed cache file(s) from $dir');
      }
      return 0;
    default:
      errSink
        ..writeln('error: unknown cache action "$action"')
        ..write(_cacheUsage);
      return 1;
  }
}

int _runSetup({
  required List<String> subArgs,
  required _GlobalArgs globals,
  required String? workingDirectory,
  required StringSink outSink,
  required StringSink errSink,
}) {
  final files = <String>[];
  var remove = false;
  var check = false;
  var dryRun = false;

  for (var i = 0; i < subArgs.length; i++) {
    final arg = subArgs[i];
    if (arg == '--') {
      if (i + 1 < subArgs.length) {
        errSink.writeln(
          'error: unexpected argument "${subArgs[i + 1]}" for setup',
        );
        return 1;
      }
      break;
    }
    if (arg == '--help' || arg == '-h') {
      outSink.write(_setupUsage);
      return 0;
    }
    if (arg == '--file' || arg.startsWith('--file=')) {
      final parsed = _consumeOptionValue(subArgs, i, '--file');
      if (parsed.value == null) {
        errSink.writeln('error: --file expects a file path');
        return 1;
      }
      files.add(parsed.value!);
      i = parsed.nextIndex;
      continue;
    }
    if (arg == '--remove') {
      remove = true;
      continue;
    }
    if (arg == '--check') {
      check = true;
      continue;
    }
    if (arg == '--dry-run') {
      dryRun = true;
      continue;
    }
    if (arg.startsWith('-')) {
      errSink.writeln('error: unknown flag "$arg" for setup');
      return 1;
    }
    errSink.writeln('error: unexpected argument "$arg" for setup');
    return 1;
  }

  final targets = files.isEmpty ? const ['AGENTS.md'] : files;
  final root = _resolveRoot(globals.root, workingDirectory);
  final prefix = dryRun ? '[dry-run] ' : '';
  var hasError = false;
  var hasPending = false;

  for (final path in targets) {
    final outcome = runSetupForFile(
      path,
      baseDir: root,
      remove: remove,
      dryRun: dryRun,
      check: check,
    );
    if (outcome.error != null) {
      errSink.writeln('error: ${outcome.error}');
      hasError = true;
      continue;
    }
    if (outcome.hasPendingChange) {
      hasPending = true;
    }
    switch (outcome.action) {
      case SetupAction.created:
        outSink.writeln(
          '${prefix}created ${outcome.path} (added dlens section)',
        );
      case SetupAction.added:
        outSink.writeln(
          '${prefix}updated ${outcome.path} (added dlens section)',
        );
      case SetupAction.updated:
        outSink.writeln(
          '${prefix}updated ${outcome.path} (rewrote dlens section)',
        );
      case SetupAction.unchanged:
        outSink.writeln('$prefix${outcome.path} is already up to date');
      case SetupAction.removed:
        if (outcome.deletedEmpty) {
          outSink.writeln(
            '${prefix}removed ${outcome.path} '
            '(empty after removing dlens section)',
          );
        } else {
          outSink.writeln(
            '${prefix}updated ${outcome.path} (removed dlens section)',
          );
        }
      case SetupAction.missing:
        outSink.writeln('$prefix${outcome.path} has no dlens section');
    }
  }

  if (hasError || (check && hasPending)) {
    return 1;
  }
  return 0;
}

String _resolveRoot(String? explicitRoot, String? workingDirectory) {
  final base = workingDirectory ?? Directory.current.path;
  if (explicitRoot == null || explicitRoot.isEmpty) {
    return normalizePath(base);
  }
  return resolvePath(base, explicitRoot);
}

({String? value, int nextIndex}) _consumeOptionValue(
  List<String> args,
  int index,
  String flag,
) {
  final arg = args[index];
  if (arg.startsWith('$flag=')) {
    final val = arg.substring(flag.length + 1);
    return (value: val.isEmpty ? null : val, nextIndex: index);
  }
  if (index + 1 >= args.length) {
    return (value: null, nextIndex: index);
  }
  final next = args[index + 1];
  if (next.isEmpty ||
      next.startsWith('--') ||
      next == '-h' ||
      next == '-v' ||
      next == '-V') {
    return (value: null, nextIndex: index);
  }
  return (value: next, nextIndex: index + 1);
}

final class _GlobalArgs {
  const _GlobalArgs({
    this.root,
    this.packages = const [],
    this.includeDev = false,
    this.includeSelf = false,
    this.includeAll = false,
    this.useCache = true,
    this.cacheDir,
    this.verbose = false,
    this.version = false,
    this.error,
    this.rest = const [],
  });

  final String? root;
  final List<String> packages;
  final bool includeDev;
  final bool includeSelf;
  final bool includeAll;
  final bool useCache;
  final String? cacheDir;
  final bool verbose;
  final bool version;
  final String? error;
  final List<String> rest;
}

_GlobalArgs _extractGlobals(List<String> args) {
  String? root;
  final packages = <String>[];
  var includeDev = false;
  var includeSelf = false;
  var includeAll = false;
  var useCache = true;
  String? cacheDir;
  var verbose = false;
  var version = false;
  final rest = <String>[];

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--') {
      rest.addAll(args.sublist(i));
      break;
    }
    if (arg == '--root' || arg.startsWith('--root=')) {
      final parsed = _consumeOptionValue(args, i, '--root');
      if (parsed.value == null) {
        return const _GlobalArgs(error: '--root expects a directory path');
      }
      root = parsed.value;
      i = parsed.nextIndex;
      continue;
    }
    if (arg == '--packages' || arg.startsWith('--packages=')) {
      final parsed = _consumeOptionValue(args, i, '--packages');
      final raw = parsed.value;
      final parts = raw == null
          ? const <String>[]
          : raw
                .split(',')
                .map((part) => part.trim())
                .where((part) => part.isNotEmpty)
                .toList(growable: false);
      if (parts.isEmpty) {
        return const _GlobalArgs(
          error: '--packages expects comma-separated package names',
        );
      }
      packages.addAll(parts);
      i = parsed.nextIndex;
      continue;
    }
    if (arg == '--dev') {
      includeDev = true;
      continue;
    }
    if (arg == '--self') {
      includeSelf = true;
      continue;
    }
    if (arg == '--all') {
      includeAll = true;
      continue;
    }
    if (arg == '--no-cache') {
      useCache = false;
      continue;
    }
    if (arg == '--cache-dir' || arg.startsWith('--cache-dir=')) {
      final parsed = _consumeOptionValue(args, i, '--cache-dir');
      if (parsed.value == null) {
        return const _GlobalArgs(
          error: '--cache-dir expects a directory path',
        );
      }
      cacheDir = parsed.value;
      i = parsed.nextIndex;
      continue;
    }
    if (arg == '--verbose' || arg == '-v') {
      verbose = true;
      continue;
    }
    if (arg == '--version' || arg == '-V') {
      version = true;
      continue;
    }
    rest.add(arg);
  }

  return _GlobalArgs(
    root: root,
    packages: packages,
    includeDev: includeDev,
    includeSelf: includeSelf,
    includeAll: includeAll,
    useCache: useCache,
    cacheDir: cacheDir,
    verbose: verbose,
    version: version,
    rest: rest,
  );
}
