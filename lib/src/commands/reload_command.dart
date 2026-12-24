import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../console/dowel_command.dart';
import '../console/dowel_context.dart';
import '../console/command_boot.dart';
import '../console/process_alive.dart';
import '../console/shell_quote.dart';
import '../state/state_file.dart';
import 'start_command.dart';

/// `dowel reload`: hot reload the running flutter app.
///
/// Writes `r\n` to the FIFO that flutter run's stdin reads from. flutter
/// run's own keystroke handler picks it up and runs incremental Dart
/// source reload + framework reassembly. Equivalent to pressing `r` in
/// an interactive `flutter run` session.
///
/// Works on every device target (web/desktop/mobile) because we drive
/// flutter_tools' own protocol rather than calling VM Service RPCs
/// directly (web's dwds rejects some of those).
///
/// Succeeds only once the log says Flutter reloaded; see [FlutterKeystroke].
///
/// Requires `dowel start` first.
class ReloadCommand extends DowelCommand {
  @override
  String get name => 'reload';

  @override
  String get description =>
      'Hot reload the running app (sends `r` to flutter run\'s stdin). State preserved.';

  @override
  CommandBoot get boot => CommandBoot.none;

  @override
  Future<int> handle(DowelContext ctx) =>
      FlutterKeystroke.run(ctx, FlutterKey.reload);
}

/// A `flutter run` key whose effect dowel confirms.
enum FlutterKey {
  /// On web a reload can be carried out as a restart, and Flutter then prints
  /// the Restarted line for `r`.
  reload('r', 'reload', r'(?:Reloaded .+|Restarted application) in [\d.,]+ms'),
  hotRestart('R', 'hot-restart', r'Restarted application in [\d.,]+ms');

  const FlutterKey(this.key, this.label, this._successPattern);

  final String key;

  /// The dowel command that sends this key.
  final String label;

  final String _successPattern;

  /// Matches the line Flutter prints when it carried the key out. On a device
  /// `R` prints it even when the restart failed, so it never decides alone.
  RegExp get successLine => RegExp(_successPattern);
}

/// What became of a key sent to `flutter run`.
enum KeystrokeOutcome {
  /// Flutter carried the key out.
  confirmed(0),

  /// The key was refused, or the app does not run the new code.
  failed(1),

  /// The session has no FIFO to write to.
  noPipe(2),

  /// Flutter gave no verdict: the app may or may not run the new code.
  unknown(DowelCommand.exitTryAgain);

  const KeystrokeOutcome(this.exitCode);

  final int exitCode;
}

/// The outcome of [FlutterKeystroke.send].
final class KeystrokeResult {
  const KeystrokeResult(
    this.outcome,
    this.message, {
    this.logLines = const <String>[],
  });

  final KeystrokeOutcome outcome;

  /// Flutter's own success line when [outcome] is
  /// [KeystrokeOutcome.confirmed], otherwise the reason and what to run next.
  final String message;

  /// What `flutter run` logged after the key was sent.
  final List<String> logLines;
}

/// Sends a key to the recorded `flutter run` and reads the verdict in its log.
///
/// The verdict is read at the `ready` line Flutter prints after each handled
/// key under `--report-ready`, because on a device "Restarted application" is
/// printed before the failure that contradicts it. A session without
/// `reportReady` never gets that line, so there the success line has to stand
/// for [successGrace] without a failure following it.
abstract final class FlutterKeystroke {
  /// Test seam: how long one [send] may take in total, the write included. An
  /// MCP client drops a call at 60 s, so this stays at or below 45 s.
  @visibleForTesting
  static Duration timeout = const Duration(seconds: 40);

  /// Test seam: how long a success line waits for a failure to follow it in a
  /// session without `reportReady`. Stays at or below 1 s.
  @visibleForTesting
  static Duration successGrace = const Duration(milliseconds: 800);

  /// Test seam: the pause between two reads of the log.
  @visibleForTesting
  static Duration pollInterval = const Duration(milliseconds: 100);

  /// Test seam: liveness check for the `flutter run` pid.
  @visibleForTesting
  static bool Function(int pid) isAlive = processAlive;

  /// `ready` on a line of its own, behind the `[ +12 ms]` stamp of a verbose
  /// run when there is one.
  static final RegExp _readyLine = RegExp(r'^\s*(?:\[[^\]]*\]\s*)?ready\s*$');

  static final RegExp _progressLine = RegExp(
    r'Performing hot re(?:load|start)',
  );

  /// A fatal error ends the run, and Flutter then prints "Application
  /// finished." before `ready` instead of the "Try again" text.
  static final RegExp _failureLine = RegExp(
    r'^\s*(?:\[[^\]]*\]\s*)?'
    r'(?:Try again after fixing the above error\(s\)|Application finished)'
    r'\.\s*$',
  );

  /// Like [_failureLine] a whole line, because the log holds the app's own
  /// output too.
  static final RegExp _noClientLine = RegExp(
    r'^\s*(?:\[[^\]]*\]\s*)?Recompile complete\. No client connected\.\s*$',
  );

  /// Sends [key] to this project's session and prints the verdict. The body of
  /// both `reload` and `hot-restart`; returns the exit code.
  static Future<int> run(DowelContext ctx, FlutterKey key) async {
    final Map<String, dynamic>? state = await StateFile.read();
    if (state == null) {
      ctx.output.error(
        'No state file; nothing to ${key.label}. Run `dowel start` first.',
      );
      return 2;
    }

    // The legacy pointer describes whichever app started last, so a
    // command that writes to the recorded FIFO would otherwise reach
    // into a sibling project's running app.
    final String? ownership = sessionOwnershipError(
      state: state,
      workingDirectory: Directory.current.path,
      explicitStatePath: StateFile.explicitPath(),
    );
    if (ownership != null) {
      ctx.output.error(ownership);
      return 1;
    }

    final KeystrokeResult result = await send(key, state);
    if (result.outcome == KeystrokeOutcome.confirmed) {
      ctx.output.success(
        'Sent `${key.key}` (${key.label}) to flutter run stdin.',
      );
      ctx.output.success(result.message);
      return result.outcome.exitCode;
    }
    ctx.output.error(result.message);
    result.logLines.forEach(ctx.output.writeln);
    return result.outcome.exitCode;
  }

  /// Sends [key] to the `flutter run` recorded in [state] and waits, for at
  /// most [timeout], until its log says what happened.
  ///
  /// Does not check who owns the session: the caller does.
  static Future<KeystrokeResult> send(
    FlutterKey key,
    Map<String, dynamic> state,
  ) async {
    // 1. Refuse what cannot work, so no key is written for it.
    final String? pipePath = state['stdinPipe'] as String?;
    if (pipePath == null) {
      return const KeystrokeResult(
        KeystrokeOutcome.noPipe,
        'The session has no stdinPipe entry, so there is no FIFO to send the '
        'keystroke through. Either the app was started by a dowel that '
        'pre-dates the FIFO refactor, or the state file was hand-written '
        'without it: it holds the path `dowel start` creates for '
        '`flutter run`\'s stdin. Run `dowel restart` to have one made.',
      );
    }
    final File pipe = File(pipePath);
    if (!pipe.existsSync()) {
      return KeystrokeResult(
        KeystrokeOutcome.noPipe,
        'Pipe missing: $pipePath. Run `dowel restart`.',
      );
    }
    if (_ignoresKey(key, state)) {
      return KeystrokeResult(
        KeystrokeOutcome.failed,
        'Flutter ignores `${key.key}` in this session, because it is a '
        'profile build, a release build or runs with --no-hot. Run '
        '`dowel restart` to rebuild it with your change, or start a debug '
        'build (without --profile-static and --flutter-arg=--profile, '
        '--release or --no-hot) to use `dowel ${key.label}`.',
      );
    }
    final int? flutterPid = state['pid'] as int?;
    if (flutterPid != null && !isAlive(flutterPid)) {
      return KeystrokeResult(
        KeystrokeOutcome.failed,
        'flutter run (pid $flutterPid) is not running, so `${key.key}` was '
        'not sent. Run `dowel restart`.',
      );
    }

    // 2. Note where the log ends before the key can add to it.
    final Stopwatch elapsed = Stopwatch()..start();
    final bool reportReady = state['reportReady'] == true;
    final File log = File('${pipe.parent.path}/flutter-dev.log');
    final List<int> before = log.existsSync()
        ? log.readAsBytesSync()
        : const <int>[];
    final bool wasBusy = reportReady && _isHandlingKey(_linesOf(before));

    // 3. Write the key.
    final KeystrokeResult? undelivered = await _write(key, pipePath);
    if (undelivered != null) return undelivered;

    // 4. Follow the log until it holds a verdict.
    int seen = before.length;
    List<String> lines = const <String>[];
    Duration? successAt;
    while (true) {
      // Asked before the read, so a process that has gone has written its last
      // lines by the time they are judged.
      final bool alive = flutterPid == null || isAlive(flutterPid);

      final int length = log.existsSync() ? log.lengthSync() : 0;
      if (length < seen) {
        return KeystrokeResult(
          KeystrokeOutcome.failed,
          '${log.path} was truncated while waiting for `${key.key}`: another '
          '`dowel start` replaced this session. Run `dowel status` to see '
          'which app is recorded now.',
          logLines: lines,
        );
      }
      if (length > seen) {
        lines = _linesOf(_readFrom(log, before.length));
        seen = length;
      }

      if (reportReady) {
        final KeystrokeResult? verdict = _judgeAtReady(
          key,
          lines,
          wasBusy: wasBusy,
        );
        if (verdict != null) return verdict;
      } else {
        final KeystrokeResult? verdict = _judge(key, lines);
        if (verdict?.outcome == KeystrokeOutcome.failed) return verdict!;
        if (verdict != null) {
          successAt ??= elapsed.elapsed;
          if (alive && elapsed.elapsed - successAt >= successGrace) {
            return verdict;
          }
        }
      }

      if (!alive) {
        return KeystrokeResult(
          KeystrokeOutcome.failed,
          'flutter run (pid $flutterPid) exited while handling '
          '`${key.key}`. Run `dowel restart`.',
          logLines: lines,
        );
      }
      if (elapsed.elapsed >= timeout) {
        return KeystrokeResult(
          KeystrokeOutcome.unknown,
          'Sent `${key.key}`, but Flutter did not report an outcome within '
          '${timeout.inSeconds}s, so whether the app runs the new code is '
          'unknown. Read ${log.path}, then run `dowel ${key.label}` again.',
          logLines: lines,
        );
      }
      await Future<void>.delayed(pollInterval);
    }
  }

  /// Whether Flutter drops [key] in the session [state] records.
  /// `profile: static` is only a label on a browser session: `start` forwards
  /// `--profile` for it on the other devices alone. With `--no-hot` a browser
  /// session still carries out `r`, as a restart.
  static bool _ignoresKey(FlutterKey key, Map<String, dynamic> state) {
    final Object? device = state['device'];
    final bool browser = StartCommand.browserDevices.contains(device);
    final List<dynamic> flutterArgs =
        state['flutterArgs'] as List<dynamic>? ?? const <dynamic>[];
    return (state['profile'] == 'static' && device != null && !browser) ||
        flutterArgs.contains('--profile') ||
        flutterArgs.contains('--release') ||
        (flutterArgs.contains('--no-hot') &&
            !(browser && key == FlutterKey.reload));
  }

  /// Whether [lines] end inside a reload that has not reached its `ready`.
  /// Flutter drops a key that arrives in that window.
  static bool _isHandlingKey(List<String> lines) =>
      lines.lastIndexWhere(_progressLine.hasMatch) >
      lines.lastIndexWhere(_readyLine.hasMatch);

  /// Writes [key] to the FIFO; null once it is in, otherwise why it is not.
  static Future<KeystrokeResult?> _write(FlutterKey key, String pipe) async {
    final ({int? exitCode, String stderr}) write = await writeKey(
      key.key,
      pipe,
      timeout: timeout,
    );
    if (write.exitCode == null) {
      return KeystrokeResult(
        KeystrokeOutcome.unknown,
        'Nothing read `${key.key}` from $pipe within ${timeout.inSeconds}s, '
        'so the app was not changed. Run `dowel status`, then '
        '`dowel restart` if it stays that way.',
      );
    }
    if (write.exitCode != 0) {
      return KeystrokeResult(
        KeystrokeOutcome.failed,
        'Failed to write to pipe (exit ${write.exitCode}): ${write.stderr}',
      );
    }
    return null;
  }

  /// Writes [key] and a newline to the FIFO [pipe]. The exit code is that of
  /// the shell that writes, or null when nothing read the key within
  /// [timeout]: opening a FIFO nobody reads blocks for ever.
  static Future<({int? exitCode, String stderr})> writeKey(
    String key,
    String pipe, {
    required Duration timeout,
  }) async {
    // Push the keystroke via shell. Dart's File.open() calls lseek which
    // FIFOs reject ("Illegal seek"); `printf %s > fifo` opens-writes-closes
    // without seeking, which is what flutter run's stdin reader needs.
    final Process writer = await Process.start('sh', <String>[
      '-c',
      'printf %s ${shellQuoteTokens(<String>['$key\n'])} '
          '> ${shellQuoteTokens(<String>[pipe])}',
    ]);
    unawaited(writer.stdout.drain<void>());
    final Future<String> stderrText = writer.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();

    final int? exitCode = await writer.exitCode
        .then<int?>((int code) => code)
        .timeout(timeout, onTimeout: () => null);
    if (exitCode == null) writer.kill(ProcessSignal.sigkill);
    return (exitCode: exitCode, stderr: await stderrText);
  }

  /// The verdict of the first `ready` that has one before it, or null.
  ///
  /// A `ready` without one belongs to something else: Flutter prints one after
  /// the first launch too, and a key sent while the app boots is handled later.
  static KeystrokeResult? _judgeAtReady(
    FlutterKey key,
    List<String> lines, {
    required bool wasBusy,
  }) {
    int from = 0;
    for (int i = 0; i < lines.length; i++) {
      if (!_readyLine.hasMatch(lines[i])) continue;

      final List<String> handled = lines.sublist(from, i);
      if (wasBusy && !handled.any(_progressLine.hasMatch)) {
        return KeystrokeResult(
          KeystrokeOutcome.unknown,
          'Flutter was still handling an earlier reload or restart and ignores '
          'keys until it is done, so `${key.key}` may not have run. It is '
          'done now: run `dowel ${key.label}` again.',
          logLines: lines,
        );
      }
      final KeystrokeResult? verdict = _judge(key, handled);
      if (verdict != null) return verdict;
      from = i + 1;
    }
    return null;
  }

  /// What [lines] say on their own: a failure wins over a success line, and
  /// null means neither is there.
  static KeystrokeResult? _judge(FlutterKey key, List<String> lines) {
    if (lines.any(_noClientLine.hasMatch)) {
      return KeystrokeResult(
        KeystrokeOutcome.failed,
        'Flutter recompiled, but no browser is connected to the app, so '
        '`${key.key}` changed nothing. Open the app\'s page, or run '
        '`dowel restart`.',
        logLines: lines,
      );
    }
    if (lines.any(_failureLine.hasMatch)) {
      return KeystrokeResult(
        KeystrokeOutcome.failed,
        'Flutter could not carry out `${key.key}` (${key.label}), so the app '
        'does not run the new code. Fix the error below and run '
        '`dowel ${key.label}` again, or `dowel restart` if the app has '
        'stopped.',
        logLines: lines,
      );
    }
    for (final String line in lines) {
      if (key.successLine.hasMatch(line)) {
        return KeystrokeResult(
          KeystrokeOutcome.confirmed,
          line.trim(),
          logLines: lines,
        );
      }
    }
    return null;
  }

  static List<int> _readFrom(File log, int offset) {
    final RandomAccessFile file = log.openSync();
    try {
      file.setPositionSync(offset);
      // Truncated since its length was taken: the next read reports that.
      return file.readSync(math.max(0, file.lengthSync() - offset));
    } finally {
      file.closeSync();
    }
  }

  static List<String> _linesOf(List<int> bytes) =>
      const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true));
}
