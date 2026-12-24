import 'dart:convert';
import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:dowel/src/commands/reload_command.dart';
import 'package:test/test.dart';

/// A recorded session whose FIFO is a regular file and whose `flutter run` is
/// this class: it waits for the key, then appends to the log beside the FIFO.
final class _FakeFlutter {
  _FakeFlutter._(this._pipe, this._log);

  final File _pipe;
  final File _log;

  static Future<_FakeFlutter> start(
    Directory dir, {
    String log = 'Launching lib/main.dart\nready\n',
  }) async {
    final pipe = File('${dir.path}/flutter-dev.fifo')..writeAsStringSync('');
    final logFile = File('${dir.path}/flutter-dev.log')..writeAsStringSync(log);
    await StateFile.write(<String, dynamic>{
      'pid': pid,
      'stdinPipe': pipe.path,
      'device': 'macos',
      'profile': 'debug',
      'reportReady': true,
    });
    return _FakeFlutter._(pipe, logFile);
  }

  Future<void> answer(
    String key,
    List<String> lines, {
    List<String> then = const <String>[],
    bool truncate = false,
  }) async {
    while (!_pipe.readAsStringSync().contains(key)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (truncate) return _log.writeAsStringSync('');
    _append(lines);
    if (then.isEmpty) return;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    _append(then);
  }

  void _append(List<String> lines) {
    _log.writeAsStringSync('${lines.join('\n')}\n', mode: FileMode.append);
  }
}

void main() {
  group('HotRestartCommand', () {
    late Directory tempHome;

    setUp(() {
      tempHome = Directory.systemTemp.createTempSync('dowel_hot_restart_');
      StateFile.debugHomeOverride = tempHome.path;
      FlutterKeystroke.pollInterval = const Duration(milliseconds: 10);
    });

    tearDown(() async {
      StateFile.debugHomeOverride = null;
      FlutterKeystroke.pollInterval = const Duration(milliseconds: 100);
      FlutterKeystroke.timeout = const Duration(seconds: 40);
      FlutterKeystroke.isAlive = processAlive;
      if (tempHome.existsSync()) {
        await tempHome.delete(recursive: true);
      }
    });

    test('metadata: name=hot-restart, boot=none', () {
      final command = HotRestartCommand();

      expect(command.name, 'hot-restart');
      expect(command.boot, CommandBoot.none);
      expect(command.description, isNotEmpty);
    });

    test('returns 2 when no state file', () async {
      final command = HotRestartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 2);
      expect(output.content, contains('No state file'));
    });

    test('returns 2 when state lacks stdinPipe entry', () async {
      await StateFile.write(<String, dynamic>{'pid': 1});
      final command = HotRestartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 2);
      expect(output.content, contains('no stdinPipe'));
    });

    test('returns 2 when FIFO file missing on disk', () async {
      await StateFile.write(<String, dynamic>{
        'stdinPipe': '${tempHome.path}/missing.fifo',
      });
      final command = HotRestartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 2);
      expect(output.content, contains('Pipe missing'));
    });

    test('fails when the failure text follows the Restarted line', () async {
      // On a device Flutter prints "Restarted application" without checking the
      // result, then the failure text, then `ready`.
      final session = await _FakeFlutter.start(tempHome);
      final Future<void> flutter = session.answer(
        'R',
        <String>['Restarted application in 12ms.'],
        then: <String>['Try again after fixing the above error(s).', 'ready'],
      );
      final output = BufferedOutput();

      final code = await HotRestartCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );
      await flutter;

      expect(code, 1);
      expect(
        output.content,
        contains('Try again after fixing the above error(s).'),
      );
    });

    Future<(int, String)> hotRestart() async {
      final output = BufferedOutput();
      final int code = await HotRestartCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );
      return (code, output.content);
    }

    test(
      'succeeds at the ready line that follows the Restarted line',
      () async {
        final session = await _FakeFlutter.start(tempHome);
        final Future<void> flutter = session.answer('R', <String>[
          'Performing hot restart...                                          ',
          'Restarted application in 1,012ms.',
          'ready',
        ]);

        final (int code, String output) = await hotRestart();
        await flutter;

        expect(code, 0, reason: output);
        expect(output, contains('Sent `R`'));
        expect(output, contains('Restarted application in 1,012ms.'));
      },
    );

    test(
      'does not take the ready line of the first launch for its own',
      () async {
        // The key waits in the FIFO while the app boots; Flutter prints `ready`
        // for the launch first and handles the key after it.
        final session = await _FakeFlutter.start(tempHome);
        final Future<void> flutter = session.answer(
          'R',
          <String>['ready'],
          then: <String>[
            'Performing hot restart...',
            'Restarted application in 12ms.',
            'Try again after fixing the above error(s).',
            'ready',
          ],
        );

        final (int code, String output) = await hotRestart();
        await flutter;

        expect(code, 1, reason: output);
      },
    );

    test('fails when a fatal error ends flutter run after the Restarted '
        'line', () async {
      final session = await _FakeFlutter.start(tempHome);
      final Future<void> flutter = session.answer('R', <String>[
        'Restarted application in 12ms.',
        'Application finished.',
        'ready',
      ]);

      final (int code, String output) = await hotRestart();
      await flutter;

      expect(code, 1);
      expect(output, contains('Application finished.'));
    });

    test('fails when flutter run exits before it reports', () async {
      final session = await _FakeFlutter.start(tempHome);
      bool alive = true;
      FlutterKeystroke.isAlive = (_) => alive;
      final Future<void> flutter = session
          .answer('R', <String>['hot restart failed to complete: gone'])
          .then((_) => alive = false);

      final (int code, String output) = await hotRestart();
      await flutter;

      expect(code, 1);
      expect(output, contains('exited while handling `R`'));
      expect(output, contains('hot restart failed to complete: gone'));
    });

    test('fails when another start truncates the log', () async {
      final session = await _FakeFlutter.start(tempHome);
      final Future<void> replaced = session.answer(
        'R',
        const <String>[],
        truncate: true,
      );

      final (int code, String output) = await hotRestart();
      await replaced;

      expect(code, 1);
      expect(output, contains('another `dowel start` replaced'));
    });

    test('exits 75 when a success line has no ready line after it', () async {
      final session = await _FakeFlutter.start(tempHome);
      FlutterKeystroke.timeout = const Duration(seconds: 1);
      final Future<void> flutter = session.answer('R', <String>[
        'Performing hot restart...',
        'Restarted application in 12ms.',
      ]);

      final (int code, String output) = await hotRestart();
      await flutter;

      expect(code, DowelCommand.exitTryAgain);
      expect(output, contains('unknown'));
    });

    test('does not report an earlier restart as this one', () async {
      // Flutter drops a key that arrives while it handles another, so the
      // success that lands next belongs to the earlier key.
      final session = await _FakeFlutter.start(
        tempHome,
        log: 'ready\nPerforming hot restart...',
      );
      final Future<void> flutter = session.answer('R', <String>[
        '',
        'Restarted application in 41,012ms.',
        'ready',
      ]);

      final (int code, String output) = await hotRestart();
      await flutter;

      expect(code, DowelCommand.exitTryAgain);
      expect(output, contains('earlier reload or restart'));
    });

    test('reads the verdict of a verbose run', () async {
      final session = await _FakeFlutter.start(tempHome);
      final Future<void> flutter = session.answer('R', <String>[
        '[   +1 ms] Performing hot restart...',
        '[ +812 ms] Restarted application in 813ms.',
        '[        ] ready',
      ]);

      final (int code, String output) = await hotRestart();
      await flutter;

      expect(code, 0, reason: output);
    });

    // Tagged `integration`: same FIFO-writer reader race as the reload variant.
    // Run on demand with `dart test --tags=integration`.
    test('writes the key through a real FIFO', tags: 'integration', () async {
      if (Platform.isWindows) return;
      final fifoPath = '${tempHome.path}/hot.fifo';
      final mkfifoResult = await Process.run('mkfifo', <String>[fifoPath]);
      if (mkfifoResult.exitCode != 0) return;

      final reader = await Process.start('sh', <String>[
        '-c',
        'cat $fifoPath > /dev/null',
      ]);

      await StateFile.write(<String, dynamic>{'stdinPipe': fifoPath});
      FlutterKeystroke.timeout = const Duration(seconds: 1);

      final command = HotRestartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      // The key went through; the reader is `cat`, so no verdict follows.
      expect(code, DowelCommand.exitTryAgain);
      expect(output.content, contains('Sent `R`'));

      reader.kill();
      await reader.exitCode;
    });

    test('refuses a session that belongs to another project', () async {
      // The legacy pointer describes whichever app started last, so without
      // this a hot restart run from here writes `R` into a sibling project's FIFO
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
      final int code = await HotRestartCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );

      expect(code, 1);
      expect(output.content, contains('another project'));
    });
  });
}
