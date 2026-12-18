import 'dart:io';

import 'package:dlens/dlens.dart';

/// Demonstrates programmatic indexing and querying of the current package.
Future<void> main() async {
  final result = await buildGraphAsync(
    '.',
    selection: const PackageSelection(includeSelf: true),
  );
  if (result == null) {
    stderr.writeln('No .dart_tool/package_config.json found.');
    exitCode = 1;
    return;
  }

  stdout
    ..writeln(compactGraph(result, excludeDeprecated: true))
    ..writeln(
      showReport(
        result.symbols,
        const ['ApiSymbol', 'GraphResult'],
        options: const SearchOptions(showDocs: true),
      ),
    )
    ..writeln(
      searchReport(
        result.symbols,
        parseSearchArgs(const ['Graph', 'kind:class']),
      ),
    );
}
