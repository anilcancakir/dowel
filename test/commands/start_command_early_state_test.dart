import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:test/test.dart';

/// Verifies that a `start` cut short by its CALLER still leaves a usable
/// session behind.
///
/// The MCP client kills a tool call at 60s. An iOS build routinely takes
/// longer, and `start` wrote the session only AFTER scraping the VM Service
/// URI, which is the last thing it waits for. So the app came up, the process
/// survived (the wrapper detaches it), and nothing ever recorded it: `status`
/// answered `running: false` about an app that was listening, and the operator
/// had to hand-write the state file to get anything back.
///
/// Measured in the field on `device=50BAD9FA-...`, `vm-service-port=8183`:
/// "MCP server tool dowel_start timed out after 60s", then the app was found
/// installed and serving.
void main() {
  group('StartCommand session record', () {
    late Directory tempHome;

    setUp(() {
      tempHome = Directory.systemTemp.createTempSync('dowel_early_state_');
      StateFile.debugHomeOverride = tempHome.path;
    });

    tearDown(() async {
      StateFile.debugHomeOverride = null;
      StateFile.debugProjectRootOverride = null;
      if (tempHome.existsSync()) await tempHome.delete(recursive: true);
    });

    test('bootingState carries everything a caller needs except the URI', () {
      // The keys that make an interrupted start recoverable: the pid to stop,
      // the FIFO to hot-restart through, and the ports to reach it on.
      final Map<String, dynamic> state = StartCommand.bootingState(
        pid: 4242,
        stdinPipe: '/tmp/x.fifo',
        stdinHolderPid: 4241,
        webPort: 3100,
        vmServicePort: 8183,
        profileStatic: false,
        device: 'iphone-udid',
        chromePid: null,
        tmpProfileDir: null,
        cdpPort: null,
      );

      expect(state['pid'], equals(4242));
      expect(state['stdinPipe'], equals('/tmp/x.fifo'));
      expect(state['stdinHolderPid'], equals(4241));
      expect(state['vmServicePort'], equals(8183));
      expect(state['device'], equals('iphone-udid'));
      expect(
        state['vmServiceUri'],
        isNull,
        reason: 'not scraped yet; that is the whole point',
      );
      expect(
        state['booting'],
        isTrue,
        reason: 'so a reader can tell an interrupted start from a finished one',
      );
    });

    test('the finished record drops the booting marker', () {
      final Map<String, dynamic> state = StartCommand.bootingState(
        pid: 4242,
        stdinPipe: '/tmp/x.fifo',
        stdinHolderPid: 4241,
        webPort: 3100,
        vmServicePort: 8183,
        profileStatic: false,
        device: 'chrome',
        chromePid: null,
        tmpProfileDir: null,
        cdpPort: 9222,
        starterPid: 4240,
      );
      expect(state['starterPid'], 4240);

      final Map<String, dynamic> done = StartCommand.readyState(
        state,
        vmServiceUri: 'ws://127.0.0.1:8183/tok/ws',
      );

      expect(done['vmServiceUri'], equals('ws://127.0.0.1:8183/tok/ws'));
      expect(done.containsKey('booting'), isFalse);
      expect(done.containsKey('starterPid'), isFalse);
      expect(done['pid'], equals(4242), reason: 'everything else survives');
      expect(done['stdinPipe'], equals('/tmp/x.fifo'));
    });
  });

  // The field case: `start --device macos` on a fresh worktree, where the
  // first native build (CocoaPods, SwiftPM) outlasts the 90s scrape. `start`
  // used to die on the timeout's StateError and print a stack fragment, while
  // the app kept building and the next connected command found its URI.
  group('StartCommand when the VM Service scrape times out', () {
    late Directory tempHome;

    Future<({int code, String content})> startMacos() async {
      final output = BufferedOutput();
      final code = await StartCommand().handle(
        DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'macos',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'timeout': '90',
          }),
          output,
        ),
      );
      return (code: code, content: output.content);
    }

    setUp(() {
      tempHome = Directory.systemTemp.createTempSync('dowel_cold_build_');
      StateFile.debugHomeOverride = tempHome.path;
      StateFile.debugProjectRootOverride = Directory.current.path;
      StartCommand.cdpFifoMaker = (String path) async {
        File(path).writeAsStringSync('');
      };
      StartCommand.cdpProcessStarter = (
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        ProcessStartMode? mode,
      }) async => _FakeFlutterProcess(holderPid: 4241, flutterPid: 4242);
      StartCommand.cdpVmServiceScraper = (File _) async {
        throw TimeoutException('Timed out after 90s');
      };
    });

    // `debugHomeOverride` stays set in every group that runs `start`: a start
    // that outlives its failed test would record its session in `~/.dowel`.
    tearDown(() async {
      StateFile.debugProjectRootOverride = null;
      StartCommand.cdpFifoMaker = null;
      StartCommand.cdpProcessStarter =
          (
            String executable,
            List<String> arguments, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) => Process.start(
            executable,
            arguments,
            workingDirectory: workingDirectory,
            mode: mode ?? ProcessStartMode.normal,
          );
      StartCommand.cdpVmServiceScraper = null;
      StartCommand.startIsAlive = processAlive;
      StartCommand.cdpKillPid = Process.killPid;
      if (tempHome.existsSync()) await tempHome.delete(recursive: true);
    });

    test('a build still running exits 75 with a still-building line', () async {
      StartCommand.startIsAlive = (int pid) => pid == 4242;

      final result = await startMacos();

      expect(result.code, DowelCommand.exitTryAgain);
      expect(result.content, contains('still building after 90s'));
      expect(result.content, contains('dowel status'));
      expect(result.content, contains('--timeout'));
      final Map<String, dynamic>? state = await StateFile.read();
      expect(
        state!['booting'],
        isTrue,
        reason: 'the session stays recorded so a later command can heal it',
      );
      expect(state['pid'], 4242);
    });

    test(
      'a flutter run that exited during the wait fails with exit 1',
      () async {
        StartCommand.startIsAlive = (int _) => false;
        final List<int> killed = <int>[];
        StartCommand.cdpKillPid = (int pid, [ProcessSignal? _]) {
          killed.add(pid);
          return true;
        };

        final result = await startMacos();

        expect(result.code, 1);
        expect(result.content, contains('exited before'));
        expect(result.content, contains('flutter-dev.log'));
        expect(result.content, isNot(contains('still building')));
        // A session left behind would have `status` report a dead app as
        // still booting, and the FIFO holder would outlive it for good.
        expect(await StateFile.read(), isNull);
        expect(killed, contains(4241), reason: 'the FIFO holder is reaped');
        expect(
          File('${File(StateFile.path).parent.path}/flutter-dev.fifo')
              .existsSync(),
          isFalse,
        );
      },
    );
  });

  // A second `start` used to truncate the live log, replace the FIFO and
  // overwrite the record, leaving the first app running with nothing that
  // could find it.
  group('StartCommand over an existing session', () {
    late Directory tempHome;
    late List<List<String>> spawned;
    late List<int> stopSignals;

    File log() => File('${File(StateFile.path).parent.path}/flutter-dev.log');
    File fifo() => File('${File(StateFile.path).parent.path}/flutter-dev.fifo');

    Future<Map<String, dynamic>> ownRecord() async =>
        jsonDecode(await File(StateFile.path).readAsString())
            as Map<String, dynamic>;

    Future<({int code, String content})> startMacos() async {
      final BufferedOutput output = BufferedOutput();
      final int code = await StartCommand().handle(
        DowelContext.bare(
          MapInput(<String, dynamic>{'device': 'macos', 'timeout': '90'}),
          output,
        ),
      );
      return (code: code, content: output.content);
    }

    /// Records a session on [appPid] with a log and a FIFO worth keeping.
    Future<void> seedSession({
      required int appPid,
      DateTime? startedAt,
      bool booting = false,
      String logContent = 'keep me',
    }) async {
      await StateFile.write(<String, dynamic>{
        'pid': appPid,
        'stdinPipe': fifo().path,
        'vmServiceUri': booting ? null : 'ws://127.0.0.1:8181/tok/ws',
        'startedAt': (startedAt ?? DateTime.now()).toUtc().toIso8601String(),
        'device': 'macos',
        'projectRoot': Directory.current.path,
        if (booting) 'booting': true,
      });
      log().writeAsStringSync(logContent);
      fifo().writeAsStringSync('first fifo');
    }

    setUp(() {
      tempHome = Directory.systemTemp.createTempSync('dowel_second_start_');
      StateFile.debugHomeOverride = tempHome.path;
      StateFile.debugProjectRootOverride = Directory.current.path;
      spawned = <List<String>>[];
      stopSignals = <int>[];
      StartCommand.cdpFifoMaker = (String path) async {
        File(path).writeAsStringSync('new fifo');
      };
      StartCommand.cdpProcessStarter =
          (
            String executable,
            List<String> arguments, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            spawned.add(<String>[executable, ...arguments]);
            return _FakeFlutterProcess(holderPid: 4241, flutterPid: 4242);
          };
      StartCommand.cdpVmServiceScraper = (File _) async =>
          'ws://127.0.0.1:8181/new/ws';
      StartCommand.cdpKillPid = (int _, [ProcessSignal? _]) => false;
      StopCommand.stopKillFunction = (int target, ProcessSignal _) {
        stopSignals.add(target);
        return false;
      };
      StopCommand.stopGracePeriod = Duration.zero;
    });

    tearDown(() {
      StateFile.debugProjectRootOverride = null;
      StartCommand.cdpFifoMaker = null;
      StartCommand.cdpProcessRunner = Process.run;
      StartCommand.cdpProcessStarter =
          (
            String executable,
            List<String> arguments, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) => Process.start(
            executable,
            arguments,
            workingDirectory: workingDirectory,
            mode: mode ?? ProcessStartMode.normal,
          );
      StartCommand.cdpVmServiceScraper = null;
      StartCommand.startIsAlive = processAlive;
      StartCommand.cdpKillPid = Process.killPid;
      StopCommand.stopKillFunction = Process.killPid;
      StopCommand.stopGracePeriod = const Duration(seconds: 5);
      tempHome.deleteSync(recursive: true);
    });

    test('refuses over a ready session and leaves its log, FIFO and record '
        'alone', () async {
      await seedSession(appPid: pid);
      final Map<String, dynamic> before = await ownRecord();

      final result = await startMacos();

      expect(result.code, 1);
      expect(log().readAsStringSync(), 'keep me');
      expect(fifo().readAsStringSync(), 'first fifo');
      expect(await ownRecord(), before);
      expect(spawned, isEmpty);
      expect(stopSignals, isEmpty);
      expect(
        result.content,
        allOf(
          contains('dowel hot-restart'),
          contains('dowel restart'),
          contains('dowel stop'),
        ),
      );
    });

    test('exits 75 over a booting session and leaves it alone', () async {
      await seedSession(appPid: pid, booting: true);
      final Map<String, dynamic> before = await ownRecord();

      final result = await startMacos();

      expect(result.code, DowelCommand.exitTryAgain);
      expect(result.content, contains('still building'));
      expect(result.content, contains('dowel status'));
      expect(log().readAsStringSync(), 'keep me');
      expect(fifo().readAsStringSync(), 'first fifo');
      expect(await ownRecord(), before);
      expect(spawned, isEmpty);
    });

    test('reads a booting record whose log announced the URI as ready, so a '
        'caller retrying on 75 does not retry for good', () async {
      await seedSession(
        appPid: pid,
        booting: true,
        logContent:
            'A Dart VM Service on macOS is available at: '
            'http://127.0.0.1:8181/abc=/\n',
      );

      final result = await startMacos();

      expect(result.code, 1);
      expect(result.content, contains('dowel hot-restart'));
      expect(spawned, isEmpty);
    });

    group('whose starter is gone', () {
      const int appPid = 4243;
      const int starter = 4244;
      late Set<int> alive;

      setUp(() {
        alive = <int>{appPid};
        StartCommand.startIsAlive = (int pid) => alive.contains(pid);
        StopCommand.stopIsAlive = (int _) => false;
        StopCommand.stopProcessRunner = (_, _) async =>
            ProcessResult(0, 1, '', '');
      });

      tearDown(() {
        StopCommand.stopIsAlive = StopCommand.defaultIsAlive;
        StopCommand.stopProcessRunner = Process.run;
      });

      Future<void> seedBooting({
        required int? cdpPort,
        String logContent = 'compiling',
      }) async {
        await seedSession(
          appPid: appPid,
          booting: true,
          logContent: logContent,
        );
        await StateFile.write(<String, dynamic>{
          ...await ownRecord(),
          'cdpPort': cdpPort,
          'starterPid': starter,
        });
      }

      // A browser the operator opened makes the log announce a URI, and the
      // session is still one without a Chrome of its own.
      for (final String logContent in <String>[
        'compiling',
        'Debug service listening on ws://127.0.0.1:8181/abc=/ws\n',
      ]) {
        test('is cleared when it is a booting CDP one, then starts '
            '(log: ${logContent.trim()})', () async {
          await seedBooting(cdpPort: 9222, logContent: logContent);

          final result = await startMacos();

          expect(result.code, 0, reason: result.content);
          expect(result.content, contains('cut short'));
          expect(stopSignals, contains(appPid));
          expect((await ownRecord())['pid'], 4242);
        });
      }

      test('counts a starter pid reused by a newer process as gone', () async {
        alive = <int>{appPid, starter};
        StartCommand.cdpProcessRunner =
            (
              String executable,
              List<String> arguments, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
              bool runInShell = false,
              Encoding? stdoutEncoding,
              Encoding? stderrEncoding,
            }) async => ProcessResult(
              0,
              0,
              arguments.last == '$starter' ? '00:01' : '59:00',
              '',
            );
        await seedBooting(cdpPort: 9222);
        await StateFile.write(<String, dynamic>{
          ...await ownRecord(),
          'startedAt': DateTime.now()
              .subtract(const Duration(minutes: 5))
              .toUtc()
              .toIso8601String(),
        });

        final result = await startMacos();

        expect(result.code, 0, reason: result.content);
        expect((await ownRecord())['pid'], 4242);
      });

      test('is left alone while the starter lives', () async {
        alive = <int>{appPid, starter};
        await seedBooting(cdpPort: 9222);

        final result = await startMacos();

        expect(result.code, DowelCommand.exitTryAgain);
        expect(spawned, isEmpty);
        expect(stopSignals, isEmpty);
      });

      test('is left alone when it is a native one, which gets ready without '
          'it', () async {
        await seedBooting(cdpPort: null);

        final result = await startMacos();

        expect(result.code, DowelCommand.exitTryAgain);
        expect(result.content, contains('still building'));
        expect(spawned, isEmpty);
        expect(stopSignals, isEmpty);
      });
    });

    test('clears a dead session, then starts', () async {
      await seedSession(appPid: 99999999);
      final File stalePipe = File('${tempHome.path}/stale.fifo')
        ..writeAsStringSync('');
      await StateFile.write(<String, dynamic>{
        ...await ownRecord(),
        'stdinPipe': stalePipe.path,
      });

      final result = await startMacos();

      expect(result.code, 0, reason: result.content);
      expect(stalePipe.existsSync(), isFalse, reason: 'stop cleanup ran');
      expect(spawned, hasLength(1));
      expect((await ownRecord())['pid'], 4242);
    });

    test('reads a pid reused by a newer process as dead and never signals '
        'it', () async {
      await seedSession(
        appPid: pid,
        startedAt: DateTime.now().subtract(const Duration(days: 30)),
      );

      final result = await startMacos();

      expect(result.code, 0, reason: result.content);
      expect(stopSignals, isNot(contains(pid)));
      expect((await ownRecord())['pid'], 4242);
    });

    test('refuses when the age of a live pid cannot be read', () async {
      // Guessing "dead" would replace a session that may be live.
      await seedSession(appPid: pid);
      StartCommand.cdpProcessRunner = (
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        Map<String, String>? environment,
        bool includeParentEnvironment = true,
        bool runInShell = false,
        Encoding? stdoutEncoding,
        Encoding? stderrEncoding,
      }) => throw ProcessException(executable, arguments, 'not found', 2);

      final result = await startMacos();

      expect(result.code, 1);
      expect(spawned, isEmpty);
    });

    test('ignores the shared pointer: a sibling app never blocks it', () async {
      final File pointer = File(StateFile.legacyPointerPath)
        ..createSync(recursive: true);
      pointer.writeAsStringSync(
        jsonEncode(<String, dynamic>{
          'pid': pid,
          'vmServiceUri': 'ws://127.0.0.1:8181/tok/ws',
          'startedAt': DateTime.now().toUtc().toIso8601String(),
          'projectRoot': tempHome.path,
        }),
      );

      final result = await startMacos();

      expect(result.code, 0, reason: result.content);
      expect(stopSignals, isEmpty);
      expect((await ownRecord())['pid'], 4242);
    });

    test('two starts at once spawn one app', () async {
      // Neither has written a record yet, so only the lock keeps them apart.
      final Completer<void> spawnGate = Completer<void>();
      StartCommand.cdpProcessStarter =
          (
            String executable,
            List<String> arguments, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            spawned.add(<String>[executable, ...arguments]);
            await spawnGate.future;
            return _FakeFlutterProcess(holderPid: 4241, flutterPid: 4242);
          };

      final List<Future<({int code, String content})>> starts =
          <Future<({int code, String content})>>[startMacos(), startMacos()];
      // Either may win; the loser returns while the winner still launches.
      final refused = await Future.any(starts).timeout(
        const Duration(seconds: 5),
        onTimeout: () => (code: -1, content: 'neither start was refused'),
      );
      spawnGate.complete();
      final results = await Future.wait(starts);

      expect(refused.code, DowelCommand.exitTryAgain, reason: refused.content);
      expect(refused.content, contains('dowel status'));
      expect(
        results.map((result) => result.code),
        unorderedEquals(<int>[0, DowelCommand.exitTryAgain]),
      );
      expect(spawned, hasLength(1));
    });

    test('releases the lock once the booting record is written', () async {
      final Completer<String> uri = Completer<String>();
      final Completer<void> scraping = Completer<void>();
      StartCommand.cdpVmServiceScraper = (File _) {
        scraping.complete();
        return uri.future;
      };
      StartCommand.startIsAlive = (int appPid) => appPid == 4242;

      final Future<({int code, String content})> first = startMacos();
      await scraping.future;
      final second = await startMacos();
      uri.complete('ws://127.0.0.1:8181/new/ws');

      expect(second.code, DowelCommand.exitTryAgain);
      expect(
        second.content,
        contains('4242'),
        reason: 'answered from the record, not from the lock',
      );
      expect((await first).code, 0);
    });

    test('a start whose session was replaced while it waited leaves the new '
        'one alone', () async {
      // `restart` from another shell stops the building app and starts its
      // own; the first start wakes up next to a session that is not its own.
      Future<void> replaceSession() async {
        await StateFile.write(<String, dynamic>{'pid': 5555, 'booting': true});
        fifo().writeAsStringSync('theirs');
      }

      StartCommand.startIsAlive = (int _) => false;
      StartCommand.cdpVmServiceScraper = (File _) async {
        await replaceSession();
        throw TimeoutException('Timed out after 90s');
      };
      final timedOut = await startMacos();

      expect(timedOut.code, 1);
      expect((await ownRecord())['pid'], 5555);
      expect(fifo().readAsStringSync(), 'theirs');

      // The same, with the URI of the new app found in the shared log.
      await StateFile.delete();
      StartCommand.cdpVmServiceScraper = (File _) async {
        await replaceSession();
        return 'ws://127.0.0.1:8181/theirs/ws';
      };
      final scraped = await startMacos();

      expect(scraped.code, 1);
      expect(scraped.content, contains('replaced'));
      expect((await ownRecord())['pid'], 5555);
      expect((await ownRecord())['booting'], isTrue);
    });
  });
}

class _FakeFlutterProcess implements Process {
  _FakeFlutterProcess({required this.holderPid, required this.flutterPid});

  final int holderPid;
  final int flutterPid;

  @override
  int get pid => 9999;

  @override
  Future<int> get exitCode => Future<int>.value(0);

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  Stream<List<int>> get stdout => Stream<List<int>>.value(
    'HOLDER=$holderPid\nFLUTTER=$flutterPid\n'.codeUnits,
  );

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  IOSink get stdin => throw UnimplementedError();
}
