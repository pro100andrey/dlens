import 'dart:io';

import 'package:dlens/dlens.dart';

/// CLI entrypoint for `dlens`.
Future<void> main(List<String> args) async {
  exitCode = await runCliAsync(args);
}
