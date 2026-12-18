# dlens

Fast, syntax-only public-API graph and contract navigator for Dart and Flutter
packages — built for developers and AI coding agents.

`dlens` indexes real Dart sources resolved via `.dart_tool/package_config.json`
and `pubspec.yaml` (including Dart Pub Workspaces) into a two-level progressive
API index:

- **L0 (`dlens map` / `dlens map --summary`)** — compact package map: public
  barrel imports, type hierarchies, re-export summaries, and symbol names
  grouped by kind (or a one-line-per-package `--summary` digest for mega
  dependency trees).
- **L1 (`dlens show` / `dlens search`)** — verbatim single-line signature cards
  with canonical barrel imports, `file:line`, conditional export tags,
  deprecation notices, optional symbol/member doc comments (`--docs`,
  `--member-docs`), and resolved `uses` / `usedBy` / `subtypes` edges.
- **Hierarchy (`dlens tree`)** — BFS ancestor and descendant type trees up to
  a configurable depth, supporting both `Symbol` and `pkg.Symbol`.
- **Cache (`dlens cache`)** — inspect or clear the global per-package disk
  cache.
- **Setup (`dlens setup`)** — idempotently install or update the managed
  `<!-- dlens -->` instruction block in `AGENTS.md`.

## Installation

### Global AOT CLI via `dart install` (recommended)

`dart install` automatically builds and installs `dlens` as a standalone
ahead-of-time (AOT) native binary with no Dart VM startup overhead (~20–60 ms
per invocation):

```sh
# From pub.dev:
dart install dlens

# Or from a local checkout:
dart install "dlens@{path: .}"
```

Ensure Dart's install bin directory is on your `PATH`:

- **Linux:** `~/.local/state/Dart/install/bin` (or `$XDG_STATE_HOME/Dart/install/bin`)
- **macOS:** `~/Library/Application Support/Dart/install/bin`
- **Windows:** `%LOCALAPPDATA%\Dart\install\bin`
- **Custom override:** `$DART_DATA_HOME/install/bin`

### Alternative: `dart pub global activate`

```sh
dart pub global activate dlens
```

Ensure `~/.pub-cache/bin` (or `%LOCALAPPDATA%\Pub\Cache\bin` on Windows) is on
your `PATH`.

### Building manually or running from source

```sh
dart pub get
dart compile exe bin/dlens.dart -o ~/.local/bin/dlens
# or run directly from the repository:
dart run bin/dlens.dart --help
```

## Quick Start

```sh
# Print an ultra-compact L0 package digest (ideal for mega dependency graphs)
dlens map --summary --no-deprecated

# Or write the full L0 map to doc/API_REFERENCE.md
dlens map --out doc/API_REFERENCE.md

# Fetch exact contracts for one or more known symbols (with member docs)
dlens show ApiSymbol GraphResult --self --member-docs

# Search with structured filters
dlens search Client pkg:http kind:class --no-deprecated --limit=5

# Inspect inheritance hierarchy
dlens tree Widget pkg:flutter --depth 4
```

## Commands

### `dlens map`

Prints (or writes via `--out`) the L0 compact API overview across all selected
packages. Relative `--out` paths resolve against the current working directory.

```sh
dlens map [global options] [--summary] [--out <file>] [--no-deprecated] [--json]
```

- `--summary` emits a one-line-per-package L0 digest (symbol count, barrel count
  and preview, top kind counts, and re-export counts) in Markdown or `--json`
  for fast reconnaissance on huge packages such as `analyzer`.
- Tracks `export` directives (`show`/`hide`, conditional `if (...)`, and
  cross-package re-exports) and `part` directives.
- Reports re-export-only umbrella packages (e.g., `flutter_bloc`) under
  `- re-exports:` rather than hiding them as empty.

### `dlens show`

Prints exact L1 contract cards for one or more named symbols in a single call.
Supports bare (`Symbol`) and package-qualified (`pkg.Symbol`) targets, as well
as `pkg:<substr>` / `pkg:=<exact>` scoping.

```sh
dlens show [global options] <Symbol...> [pkg:<p>] [--edges N] [--docs] \
  [--member-docs] [--no-deprecated] [--json]
```

- `--edges N` limits each edge line (`extends/implements/on`, `subtypes`,
  `uses`, `used by`) to `N` entries (default: `15`).
- `--docs` includes the declaration's first-paragraph doc summary.
- `--member-docs` includes `--docs` plus on-demand single-line `///` doc
  summaries above constructors, methods, getters/setters, fields, and enum
  values (expanding same-file `{@template}`/`{@macro}` directives without
  bloating the disk cache).
- Preserves `@internal` and `@visibleForTesting` tags on headers and members,
  and surfaces `@deprecated` on members alongside `[DEPRECATED]` card banners
  and deprecation notices.

Sample output:

````markdown
## ApiSymbol — final class in package:dlens
- import: `package:dlens/dlens.dart`
- source: /path/to/dlens/lib/src/model.dart:7
- used by: CachedPackage, GraphResult, HierarchyResult, ...
```dart
final class ApiSymbol {
  ApiSymbol({required this.name, required this.kind, ...});
  factory ApiSymbol.fromJson(Map<String, Object?> json);
  final String name;
  ...
}
```
````

### `dlens search`

Searches headers, members, barrel URIs, supertypes, and (when `--docs` or
`--member-docs` is set) documentation summaries. All terms must match; ranking
prioritizes exact name, prefix, camelCase/underscore boundary, substring,
barrel, and body matches, penalizing deprecated symbols.

```sh
dlens search [global options] <terms...> [pkg:<p>] [kind:<k>] [member:<m>] \
  [barrel:<b>] [extends:<t>] [uses:<t>] [usedby:<t>] \
  [--limit N] [--edges N] [--docs] [--member-docs] [--no-deprecated] \
  [--deprecated-only] [--json]
```

- `--limit N` controls how many full L1 contract cards are printed (default:
  `10`, followed by up to `40` compact one-line tail matches).
- `--edges N` caps each edge list per card (default: `15`).
- `--no-deprecated` and `--deprecated-only` are mutually exclusive.

### `dlens tree`

Prints ancestor and descendant inheritance trees for a symbol using shortest-path
BFS traversal (supports `Symbol`, `pkg.Symbol`, and `pkg:<p>` / `pkg:=<exact>`).

```sh
dlens tree [global options] <Symbol> [pkg:<p>] [--depth N] [--json]
```

- `--depth N` sets the maximum traversal depth (default: `6`).

### `dlens cache`

Inspects or clears the per-package binary disk cache. `--json` emits structured
JSON for all three subcommands (`path`, `info`, `clear`).

```sh
dlens cache <path|info|clear> [--cache-dir <dir>] [--json]
```

### `dlens setup`

Creates or updates an idempotent `<!-- dlens --> ... <!-- /dlens -->` section
in `AGENTS.md` (or any custom `--file` such as `CLAUDE.md` / `GEMINI.md`),
rewriting only the managed block while preserving the rest of the file (and
ignoring markers inside Markdown fenced code blocks).

```sh
dlens setup [--root <dir>] [--file <path>] [--remove] [--check] [--dry-run]
```

- `--root <dir>`: Target directory for resolving relative `--file` paths
  (defaults to `.`; unlike graph commands, `setup` does not walk upward).
- `--file <path>`: Target Markdown file relative to `--root` (repeatable;
  defaults to `AGENTS.md`).
- `--remove`: Remove the managed `<!-- dlens -->` section cleanly (deletes the
  file if nothing else remains).
- `--check`: Exit non-zero if any target file would be modified (useful in CI).
- `--dry-run`: Print planned changes without writing to disk.

## Filters & Options Reference

### Structured Search Filters

| Filter | Meaning | Example |
| :--- | :--- | :--- |
| `pkg:<substr>` | Match owning or re-exporting package substring | `pkg:analyzer` |
| `pkg:=<exact>` | Match exact owning or re-exporting package name | `pkg:=http` |
| `kind:<substr>` | Match declaration kind (`sealed class`, `mixin`, `enum`, `typedef`, `function`, etc.) | `kind:sealed` |
| `member:<substr>` | Match member signature substring | `member:dispose` |
| `barrel:<substr>` | Match public barrel URI substring | `barrel:ast.dart` |
| `extends:<type>` | Transitive subtypes (supports `pkg.Base` and external bases like `Exception`) | `extends:Widget` |
| `uses:<type>` | Symbols referencing `<type>` (supports `pkg.Type`) | `uses:BuildContext` |
| `usedby:<type>` | Symbols referenced by `<type>` (supports `pkg.Type`) | `usedby:GraphResult` |

### Global Options

By default (when none of `--packages`, `--dev`, `--self`, or `--all` are set),
`dlens` indexes direct `dependencies` from the nearest `pubspec.yaml` (including
all Dart Pub Workspace members), falling back to every package in
`.dart_tool/package_config.json` if no `pubspec.yaml` is present.

- `--root <dir>` / `--root=<dir>`: Project root or subdirectory. Graph commands
  walk upward to find `.dart_tool/package_config.json` and `pubspec.yaml`;
  `dlens setup` resolves `--file` directly relative to `--root`.
- `--packages <a,b,c>`: Explicit comma-separated package names (repeatable).
- `--dev`: Include direct `dev_dependencies`.
- `--self`: Include the root (and Pub Workspace) packages themselves.
- `--all`: Include every package in `package_config.json`.
- `--no-cache`: Disable reading/writing the per-package disk cache.
- `--cache-dir <dir>`: Override the global cache directory (relative paths
  resolve against the current working directory).
- `--verbose`, `-v`: Print symbol count, cache hits/misses, and timing to `stderr`.
- `--version`, `-V`: Print version and exit.
- `--help`, `-h`: Print help and exit.
- `--`: End of option flags; subsequent arguments are treated as positional
  targets or search terms.

## AI Agent Workflow

`dlens` is designed to keep LLM context compact and eliminate hallucinated Dart
APIs. Run `dlens setup` inside any Dart/Flutter repository to add the managed
instructions to `AGENTS.md` automatically:

```sh
dlens setup
```

Typical agent workflow:

1. **Discover (L0):** Run `dlens map --summary --no-deprecated` (and drill into a
   single package with `dlens map --packages=<pkg>` or read
   `doc/API_REFERENCE.md`) to see available barrels, kinds, and symbol names.
2. **Inspect exact contracts (L1):** Batch exact lookups with
   `dlens show ClassA ClassB pkg.Fn --docs` (add `--member-docs` when method or
   enum-value docs help) or query with
   `dlens search <terms> pkg:<p> --no-deprecated --limit=5`.
3. **Trace relationships:** Use `dlens tree <Symbol>` for class hierarchies and
   `uses:` / `usedby:` to navigate collaborator types without reading full
   dependency source trees.

Managed block written by `dlens setup` (safe to re-run at any time):

```markdown
<!-- dlens -->
## Dart dependency APIs are inspected with dlens

Public APIs of installed Dart/Flutter dependencies (barrels, constructors,
members, type hierarchies, and dependency edges) live in the real sources
resolved by `.dart_tool/package_config.json` — do not guess signatures from
memory or read raw files under `~/.pub-cache` first.

- Ultra-compact L0 package digest: `dlens map --summary --no-deprecated`
  (or `dlens map --packages=<pkg>` for full barrel and symbol lists).
- Exact contract cards (batchable): `dlens show <Symbol...> --docs`
  (supports `pkg.Symbol`, e.g. `dlens show analyzer.CompilationUnit`; add
  `--member-docs` for method/field/enum-value doc comments).
- Filtered search:
  `dlens search <terms> [pkg:<p>] [kind:<k>] [member:<m>] [barrel:<b>]`
  `[extends:<t>] [uses:<t>] [usedby:<t>] [--member-docs] --no-deprecated`
- Inheritance hierarchy: `dlens tree <Symbol> [pkg:<p>]`
- Only read raw source at the exact `source: path:line` from `dlens` when you
  need implementation details.

Written by `dlens setup` and rewritten whole by its next run; the
repository's own rules and checks belong outside these markers.
<!-- /dlens -->
```

## Performance & Caching

- **Compact binary cache with section split:** Cache files store an
  interned string pool and separate core symbol metadata (Section B) from
  heavy signatures/members/references (Section C). `dlens map` and `dlens tree`
  skip decoding Section C altogether and use selective edge linking.
- **Snippet-sliced `--member-docs`:** On large files (`> 64 KiB`), member doc
  extraction slices and parses only the target declaration instead of the
  entire AST, expanding referenced `{@macro}` templates on demand.
- **Single-read AST & LPT cold indexing:** Surface tracing skips unexported
  `lib/src/` walks when discovering barrels, shares parsed `CompilationUnit`s
  across extraction, and balances cold isolate batches by estimated package
  size.
- **Immutable SDK & pub-cache stamps:** Hosted pub-cache packages and versioned
  Flutter SDK packages skip directory walks on cache validation.
- **Atomic cache writes:** Cache files are written to temp files and renamed
  atomically, and local package stamps hash sorted `(path, size, mtime_us)`
  tuples to catch branch switches and edits reliably.

## Programmatic Usage

```dart
import 'package:dlens/dlens.dart';

Future<void> main() async {
  final graph = await buildGraphAsync(
    '.',
    selection: const PackageSelection(includeSelf: true),
  );
  if (graph == null) {
    return;
  }
  print(compactGraph(graph, excludeDeprecated: true));
  print(showReport(graph.symbols, const ['ApiSymbol']));
}
```
