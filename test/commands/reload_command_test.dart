import 'dart:convert';
import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:dowel/src/commands/reload_command.dart';
import 'package:test/test.dart';

/// Records a session whose FIFO is a regular file, with a log beside it.
Future<(File pipe, File log)> _recordSession(
  Directory dir, {
  Map<String, dynamic> state = const <String, dynamic>{},
}) async {
  final pipe = File('${dir.path}/flutter-dev.fifo')..writeAsStringSync('');
  final log = File('${dir.path}/flutter-dev.log')
    ..writeAsStringSync('Launching lib/main.dart\nready\n');
  await StateFile.write(<String, dynamic>{
    'pid': pid,
    'stdinPipe': pipe.path,
    'device': 'macos',
    'profile': 'debug',
    'reportReady': true,
    ...state,
  });
  return (pipe, log);
}

/// Plays `flutter run`: appends each of [steps] to the log once the key is in
/// the FIFO, the later ones 100 ms apart.
Future<void> _answer((File, File) session, List<List<String>> steps) async {
  final (File pipe, File log) = session;
  while (!pipe.readAsStringSync().contains('r')) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  for (final List<String> lines in steps) {
    log.writeAsStringSync('${lines.join('\n')}\n', mode: FileMode.append);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

Future<(int, String)> _reload() async {
  final output = BufferedOutput();
  final int code = await ReloadCommand().handle(
    DowelContext.bare(MapInput(const {}), output),
  );
  return (code, output.content);
}

void main() {
  group('ReloadCommand', () {
    late Directory tempHome;

    setUp(() {
      tempHome = Directory.systemTemp.createTempSync('dowel_reload_');
      StateFile.debugHomeOverride = tempHome.path;
      FlutterKeystroke.pollInterval = const Duration(milliseconds: 10);
    });

    tearDown(() async {
      StateFile.debugHomeOverride = null;
      FlutterKeystroke.pollInterval = const Duration(milliseconds: 100);
      FlutterKeystroke.timeout = const Duration(seconds: 40);
      FlutterKeystroke.successGrace = const Duration(milliseconds: 800);
      FlutterKeystroke.isAlive = processAlive;
      if (tempHome.existsSync()) {
        await tempHome.delete(recursive: true);
      }
    });

    test('metadata: name=reload, boot=none', () {
      final command = ReloadCommand();

      expect(command.name, 'reload');
      expect(command.boot, CommandBoot.none);
      expect(command.description, isNotEmpty);
    });

    test('returns 2 with friendly message when no state file', () async {
      final command = ReloadCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 2);
      expect(output.content, contains('No state file'));
    });

    test('returns 2 when state has no stdinPipe entry', () async {
      await StateFile.write(<String, dynamic>{'pid': 1});
      final command = ReloadCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 2);
      expect(output.content, contains('no stdinPipe'));
    });

    test('returns 2 when pipe path missing on disk', () async {
      await StateFile.write(<String, dynamic>{
        'stdinPipe': '${tempHome.path}/does_not_exist.fifo',
      });
      final command = ReloadCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 2);
      expect(output.content, contains('Pipe missing'));
    });

    for (final String line in <String>[
      'Reloaded 1 of 812 libraries in 345ms (compile: 21 ms, reload: 90 ms, '
          'reassemble: 81 ms).',
      'Reloaded 0 libraries in 45ms.',
      'Reloaded application in 1,204ms.',
      // Web without the hot reload module format restarts on `r`.
      'Restarted application in 98ms.',
    ]) {
      test('succeeds on "$line"', () async {
        final session = await _recordSession(tempHome);
        final Future<void> flutter = _answer(session, <List<String>>[
          <String>['', 'Performing hot reload...', line, 'ready'],
        ]);

        final (int code, String output) = await _reload();
        await flutter;

        expect(code, 0, reason: output);
        expect(output, contains('Sent `r`'));
        expect(output, contains(line));
      });
    }

    test('fails with the compiler output when Flutter rejects the '
        'reload', () async {
      final session = await _recordSession(tempHome);
      final Future<void> flutter = _answer(session, <List<String>>[
        <String>[
          'Performing hot reload...',
          "lib/main.dart:9:3: Error: Expected ';' after this.",
          'Try again after fixing the above error(s).',
          'ready',
        ],
      ]);

      final (int code, String output) = await _reload();
      await flutter;

      expect(code, 1);
      expect(output, contains("lib/main.dart:9:3: Error: Expected ';'"));
      expect(output, contains('`dowel reload` again'));
    });

    test('fails on web when no browser is connected', () async {
      final session = await _recordSession(
        tempHome,
        state: <String, dynamic>{'device': 'chrome'},
      );
      final Future<void> flutter = _answer(session, <List<String>>[
        <String>['Recompile complete. No client connected.', 'ready'],
      ]);

      final (int code, String output) = await _reload();
      await flutter;

      expect(code, 1);
      expect(output, contains('no browser is connected'));
      expect(output, contains('Recompile complete. No client connected.'));
    });

    test('fails without writing when flutter run is gone', () async {
      final (File pipe, _) = await _recordSession(tempHome);
      FlutterKeystroke.isAlive = (_) => false;

      final (int code, String output) = await _reload();

      expect(code, 1);
      expect(output, contains('is not running'));
      expect(output, contains('dowel restart'));
      expect(pipe.readAsStringSync(), isEmpty);
    });

    test('exits 75 when Flutter reports nothing in time', () async {
      await _recordSession(tempHome);
      FlutterKeystroke.timeout = const Duration(seconds: 1);

      final (int code, String output) = await _reload();

      expect(code, DowelCommand.exitTryAgain);
      expect(output, contains('unknown'));
    });

    test('gives up on a FIFO nobody reads instead of hanging', () async {
      final fifoPath = '${tempHome.path}/unread.fifo';
      final mkfifo = await Process.run('mkfifo', <String>[fifoPath]);
      expect(mkfifo.exitCode, 0);
      await _recordSession(
        tempHome,
        state: <String, dynamic>{'stdinPipe': fifoPath},
      );
      FlutterKeystroke.timeout = const Duration(milliseconds: 400);

      final (int code, String output) = await _reload();

      expect(code, DowelCommand.exitTryAgain);
      expect(output, contains('Nothing read `r`'));
    }, testOn: '!windows');

    for (final Map<String, dynamic> build in <Map<String, dynamic>>[
      <String, dynamic>{'device': 'macos', 'profile': 'static'},
      <String, dynamic>{
        'device': 'macos',
        'flutterArgs': <String>['--profile'],
      },
      <String, dynamic>{
        'device': 'macos',
        'flutterArgs': <String>['--release'],
      },
      <String, dynamic>{
        'device': 'macos',
        'flutterArgs': <String>['--no-hot'],
      },
    ]) {
      test('refuses a session where Flutter ignores the key: $build', () async {
        final (File pipe, _) = await _recordSession(tempHome, state: build);

        final (int code, String output) = await _reload();

        expect(code, 1);
        expect(output, contains('ignores `r`'));
        expect(output, contains('dowel restart'));
        expect(pipe.readAsStringSync(), isEmpty);
      });
    }

    test('sends r to a browser session with --no-hot, where it restarts, and '
        'refuses R', () async {
      final session = await _recordSession(
        tempHome,
        state: <String, dynamic>{
          'device': 'chrome',
          'flutterArgs': <String>['--no-hot'],
        },
      );
      final KeystrokeResult hotRestart = await FlutterKeystroke.send(
        FlutterKey.hotRestart,
        (await StateFile.read())!,
      );
      expect(hotRestart.outcome, KeystrokeOutcome.failed);
      expect(hotRestart.message, contains('ignores `R`'));

      final Future<void> flutter = _answer(session, <List<String>>[
        <String>['Restarted application in 98ms.', 'ready'],
      ]);
      final (int code, String output) = await _reload();
      await flutter;

      expect(code, 0, reason: output);
    });

    test('does not read the app\'s own output as a failed reload', () async {
      final session = await _recordSession(tempHome);
      final Future<void> flutter = _answer(session, <List<String>>[
        <String>[
          'flutter: No client connected yet',
          'flutter: Application finished. Bye',
          'flutter: Try again after fixing the form',
          'Reloaded 1 of 900 libraries in 98ms.',
          'ready',
        ],
      ]);

      final (int code, String output) = await _reload();
      await flutter;

      expect(code, 0, reason: output);
    });

    test('reloads a browser session labelled profile: static', () async {
      final session = await _recordSession(
        tempHome,
        state: <String, dynamic>{'device': 'chrome', 'profile': 'static'},
      );
      final Future<void> flutter = _answer(session, <List<String>>[
        <String>['Reloaded application in 98ms.', 'ready'],
      ]);

      final (int code, String output) = await _reload();
      await flutter;

      expect(code, 0, reason: output);
    });

    test('a session without reportReady succeeds once the success line '
        'stands', () async {
      final session = await _recordSession(
        tempHome,
        state: <String, dynamic>{'reportReady': null},
      );
      FlutterKeystroke.successGrace = const Duration(milliseconds: 200);
      final Future<void> flutter = _answer(session, <List<String>>[
        <String>['Reloaded 1 of 812 libraries in 345ms.'],
      ]);

      final (int code, String output) = await _reload();
      await flutter;

      expect(code, 0, reason: output);
    });

    test('a session without reportReady still sees a failure that follows '
        'the success line', () async {
      final session = await _recordSession(
        tempHome,
        state: <String, dynamic>{'reportReady': null},
      );
      final Future<void> flutter = _answer(session, <List<String>>[
        <String>['Restarted application in 12ms.'],
        <String>['Try again after fixing the above error(s).'],
      ]);

      final (int code, _) = await _reload();
      await flutter;

      expect(code, 1);
    });

    test('its waits fit inside the 60 s of an MCP call', () {
      expect(
        FlutterKeystroke.timeout,
        lessThanOrEqualTo(const Duration(seconds: 45)),
      );
      expect(
        FlutterKeystroke.successGrace,
        lessThanOrEqualTo(const Duration(seconds: 1)),
      );
    });

    // Tagged `integration`: spawns `sh -c 'cat <fifo>'` then ReloadCommand
    // opens the FIFO for write. POSIX FIFOs block O_WRONLY until a reader is
    // present; on hosted Linux runners the reader-process spawn loses the race
    // and the writer hangs. Local macOS scheduler timing happens to win the
    // race, so the test is reliable locally but not in CI. Run on demand:
    // `dart test --tags=integration test/commands/reload_command_test.dart`.
    test('writes the key through a real FIFO', tags: 'integration', () async {
      // Skip on Windows where mkfifo is not available.
      if (Platform.isWindows) return;

      final fifoPath = '${tempHome.path}/test.fifo';
      final mkfifoResult = await Process.run('mkfifo', <String>[fifoPath]);
      if (mkfifoResult.exitCode != 0) {
        // mkfifo unavailable in the test environment.
        return;
      }

      // Drain the FIFO in the background so the writer doesn't block on
      // POSIX open() (which waits for a reader on a FIFO).
      final reader = await Process.start('sh', <String>[
        '-c',
        'cat $fifoPath > /dev/null',
      ]);

      await StateFile.write(<String, dynamic>{'stdinPipe': fifoPath});
      FlutterKeystroke.timeout = const Duration(seconds: 1);

      final command = ReloadCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      // The key went through; the reader is `cat`, so no verdict follows.
      expect(code, DowelCommand.exitTryAgain);
      expect(output.content, contains('Sent `r`'));

      reader.kill();
      await reader.exitCode;
    });

    test('refuses a session that belongs to another project', () async {
      // The legacy pointer describes whichever app started last, so without
      // this a reload run from here writes `r` into a sibling project's FIFO
      // and reports success while nothing in this project moved.
      final Directory sibling = Directory.systemTemp.createTempSync(
        'dowel_sibling_',
      );
      addTearDown(() => sibling.deleteSync(recursive: true));

      final Directory stateDir = Directory('${tempHome.path}/.dowel');
      stateDir.createSync(recursive: true);
      File('${stateDir.path}/state.json').writeAsStringSync(
        jsonEncode(<String, dynamic>{
          'pid': 4242,
          'projectRoot': sibling.path,
          'stdinPipe': '${sibling.path}/stdin.fifo',
        }),
      );

      final output = BufferedOutput();
      final int code = await ReloadCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );

      expect(code, 1);
      expect(output.content, contains('another project'));
    });
  });
}
