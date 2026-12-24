import 'package:args/args.dart';

import '../console/dowel_command.dart';
import '../console/dowel_context.dart';
import '../console/command_boot.dart';
import '../state/start_lock.dart';
import '../state/state_file.dart';
import 'start_command.dart';
import 'stop_command.dart';

/// Composes stop + start atomically, preserving the prior session's
/// settings.
///
/// `StopCommand` deletes the session state, so everything the app was
/// started with would be lost before `StartCommand` runs. `RestartCommand`
/// reads the prior state first and carries the CDP port, the web port, the
/// VM Service port, the device, the extra flutter arguments, the profile
/// build mode, the headless and background modes and the sound setting
/// across. An explicit flag on the restart invocation always wins over the
/// carried value, and a carried value wins over `DOWEL_HEADLESS`,
/// `DOWEL_BACKGROUND` and `DOWEL_SOUND`. A session from an older dowel
/// records no sound setting, so nothing is carried and the default applies.
///
/// Only the CDP port used to survive, and the other three mattered as much:
/// a restart relaunched on web port 3100, which a sibling worktree usually
/// holds, so the stop half succeeded and the relaunch failed with
/// `Address already in use` while naming a port the caller never typed. A
/// restart onto the default web-server device is quieter and worse: nothing
/// renders, and every screenshot after it comes back byte-identical.
///
/// With `DOWEL_START_SLOTS` it queues for its start slot while the app still
/// runs, so a restart that has to be asked again costs nothing.
final class RestartCommand extends DowelCommand {
  @override
  String get name => 'restart';

  @override
  String get description => 'Stop + start the running flutter app.';

  @override
  CommandBoot get boot => CommandBoot.none;

  /// The `state.json` keys a restart carries into the relaunch. They are
  /// also the [StartCommand] parameter names, which is why no translation
  /// table sits between the two.
  static const List<String> _carriedKeys = <String>[
    'cdpPort',
    'webPort',
    'vmServicePort',
    'device',
    'headless',
    'background',
    'sound',
    // Whatever the session was started with beyond this command's own flags.
    // A restart that dropped them relaunched the app in a different build
    // configuration from the one that was running, which is the failure this
    // list exists to prevent and is worse for a define than for a port: a
    // wrong port refuses to bind and says so, a missing define compiles.
    'flutterArgs',
  ];

  /// The session settings a restart carries over, read from [priorState].
  ///
  /// Empty when there is nothing to carry. Exposed for testing because the
  /// forwarding is the whole behaviour of this command and the alternative
  /// is asserting it through a real `flutter run`.
  static Map<String, Object?> sessionOverridesFrom(
    Map<String, dynamic>? priorState,
  ) {
    if (priorState == null) return const <String, Object?>{};
    return <String, Object?>{
      for (final String key in _carriedKeys)
        if (priorState[key] != null) key: priorState[key],
      // The one setting whose state key is not its parameter name: the file
      // records the build mode as a label, `profile: static` or `debug`.
      if (priorState['profile'] == 'static') 'profileStatic': true,
    };
  }

  @override
  void configure(ArgParser parser) {
    // Every option below is declared so `restart --<opt>=N` parses AND so an
    // explicit flag can win over the value carried from the prior session.
    //
    // Only --cdp-port used to be carried, so a restart relaunched on the
    // default web port and VM Service port. Several worktrees run their own
    // dev server here, so 3100 is usually held by a sibling: the stop half
    // succeeded, the relaunch failed with `Address already in use`, and the
    // app being driven was gone. The error names a port that appears in no
    // command the caller ran, which reads as a machine problem rather than a
    // missing flag.
    parser.addOption(
      'cdp-port',
      defaultsTo: null,
      help:
          'Chrome DevTools Protocol port. Overrides the CDP port preserved '
          'from the prior session. Omit to keep the previous session\'s port.',
    );
    parser.addOption(
      'port',
      defaultsTo: null,
      help: 'Web port. Omit to keep the previous session\'s port.',
    );
    parser.addOption(
      'vm-service-port',
      defaultsTo: null,
      help:
          'Requested host VM Service port. Omit to keep the previous '
          'session\'s request.',
    );
    parser.addOption(
      'device',
      defaultsTo: null,
      help:
          'Flutter device target. Omit to keep the previous session\'s '
          'device; a restart onto the default web-server device renders in no '
          'browser and every later screenshot comes back stale.',
    );
    parser.addFlag(
      'profile-static',
      // Null rather than false when absent, so an omitted flag can fall back
      // to the carried build mode while an explicit --no-profile-static wins.
      defaultsTo: null,
      negatable: true,
      help:
          'Profile build on a device. Omit to keep the previous session\'s '
          'build mode; a restart between two measurements that came back as a '
          'debug build would measure a different app from the first run.',
    );
    parser.addFlag(
      'headless',
      defaultsTo: null,
      negatable: true,
      help:
          'Run the Chrome of the CDP port without a window. Needs a CDP port, '
          'given here or kept. Omit to keep the previous session\'s mode.',
    );
    parser.addFlag(
      'background',
      defaultsTo: null,
      negatable: true,
      help:
          'Keep a macOS app from coming to the front when flutter run '
          'attaches to it. Omit to keep the previous session\'s mode.',
    );
    parser.addFlag(
      'sound',
      defaultsTo: null,
      negatable: true,
      help:
          'Let the app be heard. Omit to keep the previous session\'s setting.',
    );
    parser.addMultiOption(
      'flutter-arg',
      // See `StartCommand.configure` for why the comma split is off.
      splitCommas: false,
      help:
          'Extra argument forwarded verbatim to flutter run, repeatable. '
          'Omit to keep the previous session\'s arguments; passing any '
          'replaces the whole carried set, so this is also how to clear one.',
    );
  }

  @override
  Future<int> handle(DowelContext ctx) async {
    // 1. Refuse what the start half would refuse while the app still runs.
    final Map<String, dynamic>? priorState = await StateFile.read();
    final String? refused =
        _modeRefusal(ctx, sessionOverridesFrom(priorState)) ??
        StartCommand.slotsRefusal();
    if (refused != null) {
      ctx.output.error('$refused Nothing was stopped.');
      return 1;
    }

    // 2. Queue while the app still runs, for both halves at once.
    final StartTurn? turn = await StartCommand.takeTurn(
      ctx,
      untouched: 'Nothing was stopped.',
    );
    if (turn == null) return DowelCommand.exitTryAgain;
    try {
      return await _stopAndStart(ctx, priorState, turn);
    } finally {
      await turn.slot?.release();
    }
  }

  static String? _modeRefusal(DowelContext ctx, Map<String, Object?> carried) {
    final String device =
        (ctx.input.option('device') as String?) ??
        carried['device'] as String? ??
        'chrome';
    final bool hasCdpPort =
        ctx.input.option('cdp-port') != null || carried['cdpPort'] != null;
    return (hasCdpPort ? StartCommand.cdpDeviceRefusal(device) : null) ??
        StartCommand.modeRefusal(
          ctx.input,
          device: device,
          hasCdpPort: hasCdpPort,
        );
  }

  Future<int> _stopAndStart(
    DowelContext ctx,
    Map<String, dynamic>? queuedState,
    StartTurn turn,
  ) async {
    // 1. Read the state BEFORE stop deletes it, so every setting the session
    //    was started with can be carried over rather than silently reverting
    //    to a default. Read again after the queue, because another command
    //    may have replaced the session meanwhile; one that was stopped keeps
    //    the settings it had.
    final Map<String, Object?> carried = sessionOverridesFrom(
      await StateFile.read() ?? queuedState,
    );
    final String? refusedMode = _modeRefusal(ctx, carried);
    if (refusedMode != null) {
      ctx.output.error('$refusedMode Nothing was stopped.');
      return 1;
    }

    // 2. Stop the running app (deletes the session state). A non-zero exit
    //    is a REFUSAL, not noise: `stop` returns 1 when the recorded session
    //    belongs to another project. Proceeding past it would relaunch this
    //    project on the OTHER project's ports and device, carried over by
    //    `sessionOverridesFrom` above, which is the `Address already in use`
    //    this command exists to stop producing.
    final int stopped = await StopCommand().handle(ctx);
    if (stopped != 0) return stopped;

    // 3. Start again with the carried settings. An explicit flag on ctx
    //    overrides the carried value inside StartCommand.handle (flag-wins).
    return StartCommand().handle(
      ctx,
      cdpPort: carried['cdpPort'] as int?,
      webPort: carried['webPort'] as int?,
      vmServicePort: carried['vmServicePort'] as int?,
      device: carried['device'] as String?,
      profileStatic: carried['profileStatic'] as bool?,
      headless: carried['headless'] as bool?,
      background: carried['background'] as bool?,
      sound: carried['sound'] as bool?,
      // Through `List<String>.from` rather than a cast: the value came back
      // out of JSON, so it is a `List<dynamic>` whatever was written into it.
      flutterArgs: carried['flutterArgs'] == null
          ? null
          : List<String>.from(carried['flutterArgs']! as List<Object?>),
      turn: turn,
    );
  }
}
