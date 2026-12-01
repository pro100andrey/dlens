# Changelog

## 0.1.0

Initial release of `dlens`:

- Syntax-only public API surface tracer (`export` `show`/`hide`, conditional
  `if (...)`, cross-package re-exports, and `part` / `part of` directives).
- Token-stream AST signature extraction preserving Dart 3 class/mixin modifiers,
  extension types, enums, typedefs, top-level functions/getters/setters/vars,
  sentence-aware doc summaries, and deprecation metadata.
- Lazy on-demand `--member-docs` extraction (constructors, methods,
  getters/setters, fields, and enum constants with same-file
  `{@template}`/`{@macro}` expansion) keeping the disk cache compact.
- Scope-aware type reference collection and import-aware edge linking (`uses`,
  `usedBy`, `subtypes`).
- Parallel isolate cold parsing (`buildGraphAsync`) and atomic v2 per-package
  disk cache with pub-cache/Flutter SDK immutability keys.
- CLI commands: `map` (with ultra-compact `--summary`), `show`, `search`,
  `tree`, `cache` (`path`, `info`, `clear`), and `setup` (`AGENTS.md` marker
  management) with Markdown and JSON outputs, packaged for `dart install`.
