import 'dart:io';

import 'package:codecrafters_shell/shell.dart';

Future<void> main(List<String> arguments) async {
  // Ctrl-C goes to the whole foreground process group. It should stop the running
  // command and leave the shell alone.
  final interrupts = ProcessSignal.sigint.watch().listen((_) {});

  final status = await Shell().run();
  await interrupts.cancel();
  exit(status);
}
