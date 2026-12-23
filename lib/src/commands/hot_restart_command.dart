import '../console/dowel_command.dart';
import '../console/dowel_context.dart';
import '../console/command_boot.dart';
import 'reload_command.dart';

/// `dowel hot-restart`: full state reset of the running flutter app.
///
/// Writes `R\n` to the FIFO that flutter run's stdin reads from. flutter
/// run's own keystroke handler picks it up and reinitializes the Dart
/// isolate (drops all in-memory state, re-runs `main()`). Equivalent to
/// pressing `R` in an interactive `flutter run` session. Faster than
/// `restart` (no process re-spawn).
///
/// Use `restart` instead when you want a full process restart (e.g. to
/// pick up native plugin changes that hot restart doesn't see).
///
/// Succeeds only once the log says Flutter restarted; see [FlutterKeystroke].
///
/// Requires `dowel start` first.
final class HotRestartCommand extends DowelCommand {
  @override
  String get name => 'hot-restart';

  @override
  String get description =>
      'Hot restart the running app (sends `R` to flutter run\'s stdin). Drops Dart state, keeps process.';

  @override
  CommandBoot get boot => CommandBoot.none;

  @override
  Future<int> handle(DowelContext ctx) =>
      FlutterKeystroke.run(ctx, FlutterKey.hotRestart);
}
