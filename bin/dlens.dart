import 'dart:io';

import 'package:dlens/dlens.dart';

Future<void> main(List<String> args) async {
  exitCode = await runCliAsync(args);
}
