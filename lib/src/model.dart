/// Core data model for the public API symbol graph.
library;

/// One public symbol of the graph: its declaration header, member
/// signatures, barrel import paths, documentation summary, and
/// dependency edges.
final class ApiSymbol {
  /// Creates a public API symbol node.
  ApiSymbol({
    required this.name,
    required this.kind,
    required this.package,
    required this.entries,
    required this.path,
    required this.line,
    required this.header,
    required this.members,
    required this.supertypes,
    required this.references,
    this.importedPackages = const [],
    this.prefixedTargets = const {},
    this.conditions = const [],
    this.doc,
    this.deprecated,
  }) : assert(entries.isNotEmpty, 'entries must not be empty');

  /// Decodes an [ApiSymbol] from its compact JSON representation produced by
  /// [toJson]. Throws [FormatException] on any shape or value mismatch.
  factory ApiSymbol.fromJson(Map<String, Object?> json) {
    String text(String key) {
      if (json[key] case final String value) {
        return value;
      }
      throw FormatException('api graph: $key is not a string');
    }

    String? optionalText(String key) {
      final value = json[key];
      if (value == null) {
        return null;
      }
      if (value is String) {
        return value;
      }
      throw FormatException('api graph: $key is not a string?');
    }

    List<String> stringList(String key, {bool required = true}) {
      final raw = json[key];
      if (raw == null && !required) {
        return const [];
      }
      if (raw case final List<Object?> items) {
        return [
          for (final item in items)
            if (item case final String value)
              value
            else
              throw FormatException('api graph: $key holds $item'),
        ];
      }
      throw FormatException('api graph: $key is not a list');
    }

    Map<String, String> stringMap(String key) {
      final raw = json[key];
      if (raw == null) {
        return const {};
      }
      if (raw case final Map<String, Object?> map) {
        final out = <String, String>{};
        for (final item in map.entries) {
          if (item.value case final String value) {
            out[item.key] = value;
          } else {
            throw FormatException(
              'api graph: $key[${item.key}] is not a string',
            );
          }
        }
        return out;
      }
      throw FormatException('api graph: $key is not a map');
    }

    if (json['line'] case final int line) {
      if (line < 0) {
        throw const FormatException('api graph: line must be non-negative');
      }
      final entries = stringList('entries');
      if (entries.isEmpty) {
        throw const FormatException('api graph: entries is empty');
      }
      return ApiSymbol(
        name: text('name'),
        kind: text('kind'),
        package: text('package'),
        entries: entries,
        path: text('path'),
        line: line,
        header: text('header'),
        members: stringList('members', required: false),
        supertypes: stringList('supertypes', required: false),
        references: stringList('references', required: false),
        importedPackages: stringList('importedPackages', required: false),
        prefixedTargets: stringMap('prefixedTargets'),
        conditions: stringList('conditions', required: false),
        doc: optionalText('doc'),
        deprecated: optionalText('deprecated'),
      );
    }
    throw const FormatException('api graph: line is not an int');
  }

  /// Unqualified declaration name.
  final String name;

  /// Declaration kind (e.g. `sealed class`, `mixin`, `function`, `typedef`).
  final String kind;

  /// Owning package name.
  final String package;

  /// All public barrel imports that reach this declaration, with the
  /// canonical barrel listed first when present.
  final List<String> entries;

  /// The primary public barrel import for this declaration.
  String get entry => entries.first;

  /// Absolute path to the declaring `.dart` file.
  final String path;

  /// 1-based line number of the declaration in [path].
  final int line;

  /// Verbatim single-line declaration header.
  final String header;

  /// Verbatim public constructor, method, getter, setter, and field lines.
  final List<String> members;

  /// Bare supertype names (`extends`, `with`, `implements`, `on`).
  final List<String> supertypes;

  /// Bare type names referenced in the public signature.
  final List<String> references;

  /// External packages imported by the declaring library.
  final List<String> importedPackages;

  /// Map of import-prefixed type names to their target package names.
  final Map<String, String> prefixedTargets;

  /// Conditional export configuration labels when only exported conditionally.
  final List<String> conditions;

  /// First paragraph of the declaration's doc comment (up to 160 chars).
  final String? doc;

  /// Deprecation message if annotated `@deprecated` / `@Deprecated(...)`.
  final String? deprecated;

  /// Resolved direct subtypes in the indexed graph (populated by `linkEdges`).
  final List<String> subtypes = [];

  /// Resolved outgoing type dependencies in the graph (populated by
  /// `linkEdges`).
  final List<String> uses = [];

  /// Resolved incoming dependents in the indexed graph (populated by
  /// `linkEdges`).
  final List<String> usedBy = [];

  /// Returns a copy of this symbol with additional [extraEntries]
  /// merged deterministically after the existing barrels.
  ///
  /// When [extraConditions] is supplied, merges conditional export tags: if
  /// either export path is unconditional (empty), the result becomes
  /// unconditional; otherwise returns the deterministic union of conditions.
  ///
  /// Derived edge lists ([subtypes], [uses], [usedBy]) are not copied; call
  /// `linkEdges` afterward if mutating an already-linked graph.
  ApiSymbol withEntries(
    Iterable<String> extraEntries, {
    Iterable<String>? extraConditions,
  }) {
    final merged = <String>[...entries];
    for (final uri in extraEntries) {
      if (!merged.contains(uri)) {
        merged.add(uri);
      }
    }
    final List<String> nextConditions;
    if (extraConditions == null) {
      nextConditions = conditions;
    } else if (conditions.isEmpty || extraConditions.isEmpty) {
      nextConditions = const [];
    } else {
      final combined = <String>[...conditions];
      for (final cond in extraConditions) {
        if (!combined.contains(cond)) {
          combined.add(cond);
        }
      }
      nextConditions = combined;
    }
    return ApiSymbol(
      name: name,
      kind: kind,
      package: package,
      entries: merged,
      path: path,
      line: line,
      header: header,
      members: members,
      supertypes: supertypes,
      references: references,
      importedPackages: importedPackages,
      prefixedTargets: prefixedTargets,
      conditions: nextConditions,
      doc: doc,
      deprecated: deprecated,
    );
  }

  /// One-line summary for compact tails.
  String get brief {
    final parts = <String>[
      '$kind in `$entry`',
      if (deprecated != null) 'deprecated',
      if (conditions.isNotEmpty) 'if ${conditions.join(' | ')}',
      if (supertypes.isNotEmpty) 'supertypes: ${supertypes.join(', ')}',
    ];
    return '$name (${parts.join(', ')})';
  }

  /// Compact JSON representation: derived edges ([subtypes], [uses],
  /// [usedBy]) are omitted and empty lists/maps are omitted for size.
  Map<String, Object?> toJson() => {
    'name': name,
    'kind': kind,
    'package': package,
    'entries': entries,
    'path': path,
    'line': line,
    'header': header,
    if (members.isNotEmpty) 'members': members,
    if (supertypes.isNotEmpty) 'supertypes': supertypes,
    if (references.isNotEmpty) 'references': references,
    if (importedPackages.isNotEmpty) 'importedPackages': importedPackages,
    if (prefixedTargets.isNotEmpty) 'prefixedTargets': prefixedTargets,
    if (conditions.isNotEmpty) 'conditions': conditions,
    if (doc != null) 'doc': doc,
    if (deprecated != null) 'deprecated': deprecated,
  };

  /// Full JSON representation for machine-readable search and show output.
  Map<String, Object?> toReportJson({
    bool includeDoc = false,
    Map<String, String>? memberDocs,
    Map<String, String>? enumValueDocs,
  }) => {
    'name': name,
    'kind': kind,
    'package': package,
    'entry': entry,
    'entries': entries,
    'path': path,
    'line': line,
    'header': header,
    'members': members,
    'supertypes': supertypes,
    'subtypes': subtypes,
    'uses': uses,
    'usedBy': usedBy,
    if (conditions.isNotEmpty) 'conditions': conditions,
    if (deprecated != null) 'deprecated': deprecated,
    if (includeDoc && doc != null) 'doc': doc,
    if (memberDocs != null && memberDocs.isNotEmpty) 'memberDocs': memberDocs,
    if (enumValueDocs != null && enumValueDocs.isNotEmpty)
      'enumValueDocs': enumValueDocs,
  };
}
