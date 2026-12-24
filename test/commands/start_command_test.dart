import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:dowel/src/commands/reload_command.dart';
import 'package:dowel/src/console/shell_quote.dart';
import 'package:dowel/src/state/start_lock.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('StartCommand', () {
    test('metadata: name=start, boot=none', () {
      final command = StartCommand();

      expect(command.name, 'start');
      expect(command.boot, CommandBoot.none);
      expect(command.description, isNotEmpty);
    });

    test(
      'configure declares device / port / vm-service-port / dds / static',
      () {
        final command = StartCommand();
        final parser = ArgParser();

        command.configure(parser);

        expect(parser.options.containsKey('device'), isTrue);
        expect(parser.options.containsKey('port'), isTrue);
        expect(parser.options.containsKey('vm-service-port'), isTrue);
        expect(parser.options.containsKey('dds'), isTrue);
        expect(parser.options.containsKey('profile-static'), isTrue);
      },
    );

    test('--device defaults to chrome', () {
      final command = StartCommand();
      final parser = ArgParser();
      command.configure(parser);

      final results = parser.parse(<String>[]);

      expect(results['device'], 'chrome');
      expect(results['port'], '3100');
      expect(results['dds'], isFalse);
    });

    test('--device override is honored', () {
      final command = StartCommand();
      final parser = ArgParser();
      command.configure(parser);

      final results = parser.parse(<String>['--device=macos']);

      expect(results['device'], 'macos');
    });

    test(
      'vmServicePortWarning is null when the URI carries the requested port',
      () {
        expect(
          StartCommand.vmServicePortWarning(
            requestedPort: 8195,
            vmServiceUri: 'http://127.0.0.1:8195/abc=/',
          ),
          isNull,
        );
      },
    );

    test('vmServicePortWarning names both ports when the URI differs', () {
      final message = StartCommand.vmServicePortWarning(
        requestedPort: 8195,
        vmServiceUri: 'ws://127.0.0.1:62642/abc=/ws',
      );

      expect(message, isNotNull);
      expect(message, contains('--vm-service-port=8195'));
      expect(message, contains('not honoured'));
      expect(message, contains('62642'));
      expect(message, contains('vmServiceUri'));
      expect(message, contains('not reserved'));
    });

    test('vmServicePortWarning reads the port from a URI with no path', () {
      final message = StartCommand.vmServicePortWarning(
        requestedPort: 8195,
        vmServiceUri: 'http://127.0.0.1:62642',
      );

      expect(message, contains('62642'));
    });

    test('normalizeVmServiceUri converts http:// to ws:// and appends /ws', () {
      expect(
        StartCommand.normalizeVmServiceUri('http://127.0.0.1:8181/abc'),
        'ws://127.0.0.1:8181/abc/ws',
      );
    });

    test('normalizeVmServiceUri keeps existing /ws suffix', () {
      expect(
        StartCommand.normalizeVmServiceUri('ws://127.0.0.1:8181/abc/ws'),
        'ws://127.0.0.1:8181/abc/ws',
      );
    });

    test('normalizeVmServiceUri normalizes https:// to wss://', () {
      expect(
        StartCommand.normalizeVmServiceUri('https://example.com:443/x/'),
        'wss://example.com:443/x/ws',
      );
    });

    test('normalizeVmServiceUri trims trailing slash before appending ws', () {
      expect(
        StartCommand.normalizeVmServiceUri('ws://host:1/token/ws/'),
        'ws://host:1/token/ws',
      );
    });

    test(
      'normalizeVmServiceUri leaves unrecognised schemes alone (only /ws)',
      () {
        expect(
          StartCommand.normalizeVmServiceUri('foo://bar/baz'),
          'foo://bar/baz/ws',
        );
      },
    );
  });

  group('StartCommand --cdp-port flag', () {
    test('configure declares --cdp-port option (default null)', () {
      final command = StartCommand();
      final parser = ArgParser();

      command.configure(parser);

      expect(parser.options.containsKey('cdp-port'), isTrue);
      final result = parser.parse(<String>[]);
      expect(result['cdp-port'], isNull);
    });

    test('--cdp-port accepts a numeric value', () {
      final command = StartCommand();
      final parser = ArgParser();
      command.configure(parser);

      final result = parser.parse(<String>['--cdp-port=9223']);

      expect(result['cdp-port'], '9223');
    });

    test('--cdp-port help names no plugin', () {
      final parser = ArgParser();
      StartCommand().configure(parser);

      final help = parser.options['cdp-port']!.help!;

      expect(
        help,
        contains('Required for the commands that need the CDP port.'),
      );
      expect(help, isNot(contains('tapir')));
    });
  });

  group('StartCommand.compareSemver', () {
    test('3.30.0 == 3.30.0 returns 0', () {
      expect(StartCommand.compareSemver('3.30.0', '3.30.0'), 0);
    });

    test('3.29.0 < 3.30.0 returns -1', () {
      expect(StartCommand.compareSemver('3.29.0', '3.30.0'), lessThan(0));
    });

    test('3.31.0 > 3.30.0 returns 1', () {
      expect(StartCommand.compareSemver('3.31.0', '3.30.0'), greaterThan(0));
    });

    test('3.30.1 > 3.30.0 returns positive', () {
      expect(StartCommand.compareSemver('3.30.1', '3.30.0'), greaterThan(0));
    });

    test('4.0.0 > 3.99.99 returns positive', () {
      expect(StartCommand.compareSemver('4.0.0', '3.99.99'), greaterThan(0));
    });

    test('extra dev/build suffix tolerated (3.30.0-1.0.pre)', () {
      // Strips suffix, compares numeric segments only.
      expect(StartCommand.compareSemver('3.30.0-1.0.pre', '3.30.0'), 0);
    });
  });

  group('StartCommand.passesWebHotReloadFlag', () {
    test('SDKs that still register the flag get it (3.30.0 to 3.47.9)', () {
      expect(StartCommand.passesWebHotReloadFlag('3.30.0'), isTrue);
      expect(StartCommand.passesWebHotReloadFlag('3.44.0'), isTrue);
      expect(StartCommand.passesWebHotReloadFlag('3.47.9'), isTrue);
    });

    test('3.48.0 and later do not, pre-releases included: flutter run rejects '
        'the option', () {
      expect(StartCommand.passesWebHotReloadFlag('3.48.0-0.1.pre'), isFalse);
      expect(StartCommand.passesWebHotReloadFlag('3.49.0-0.2.pre'), isFalse);
      expect(StartCommand.passesWebHotReloadFlag('3.50.0'), isFalse);
      expect(StartCommand.passesWebHotReloadFlag('3.50.1'), isFalse);
      expect(StartCommand.passesWebHotReloadFlag('3.51.0-0.0.pre'), isFalse);
      expect(StartCommand.passesWebHotReloadFlag('4.0.0'), isFalse);
    });
  });

  group('StartCommand.resolveChromeBinary', () {
    test('returns macOS path when file exists on macOS', () {
      // The file existence check on the actual host machine resolves to
      // /Applications/Google Chrome.app/Contents/MacOS/Google Chrome when
      // it exists. We can not assume CI hosts have Chrome installed, so
      // assert the negative case via direct overrides.
      final resolved = StartCommand.resolveChromeBinary(
        isMacOs: true,
        isLinux: false,
        macAppExists: (_) => true,
        pathLookup: (_) => null,
      );
      expect(
        resolved,
        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
      );
    });

    test('falls back to PATH lookup on Linux', () {
      final resolved = StartCommand.resolveChromeBinary(
        isMacOs: false,
        isLinux: true,
        macAppExists: (_) => false,
        pathLookup: (name) =>
            name == 'google-chrome' ? '/usr/bin/google-chrome' : null,
      );
      expect(resolved, '/usr/bin/google-chrome');
    });

    test('returns the DOWEL_CHROME_BIN override before any candidate', () {
      final resolved = StartCommand.resolveChromeBinary(
        isMacOs: true,
        isLinux: false,
        macAppExists: (_) => true,
        pathLookup: (_) => null,
        envOverride: '/opt/chromium/chrome',
      );
      expect(resolved, '/opt/chromium/chrome');
    });

    test('ignores an empty override', () {
      final resolved = StartCommand.resolveChromeBinary(
        isMacOs: false,
        isLinux: true,
        macAppExists: (_) => false,
        pathLookup: (_) => '/usr/bin/google-chrome',
        envOverride: '',
      );
      expect(resolved, '/usr/bin/google-chrome');
    });

    test('the default resolver passes the override through', () {
      expect(
        StartCommand.defaultChromeBinary('/opt/chromium/chrome'),
        '/opt/chromium/chrome',
      );
    });

    test('returns null on Windows', () {
      final resolved = StartCommand.resolveChromeBinary(
        isMacOs: false,
        isLinux: false,
        macAppExists: (_) => false,
        pathLookup: (_) => '/wherever',
      );
      expect(resolved, isNull);
    });

    test('returns null when no binary found', () {
      final resolved = StartCommand.resolveChromeBinary(
        isMacOs: true,
        isLinux: false,
        macAppExists: (_) => false,
        pathLookup: (_) => null,
      );
      expect(resolved, isNull);
    });
  });

  group('StartCommand handle() with --cdp-port', () {
    late Directory tempHome;
    late Directory tempProfileRoot;

    setUp(() async {
      tempHome = await Directory.systemTemp.createTemp('dowel_start_cdp_');
      StateFile.debugHomeOverride = tempHome.path;
      tempProfileRoot = await Directory.systemTemp.createTemp(
        'dowel_start_cdp_profile_',
      );
    });

    // `debugHomeOverride` stays set in every group that runs `start`: a start
    // that outlives its failed test would record its session in `~/.dowel`.
    tearDown(() async {
      StartCommand.cdpProcessRunner = Process.run;
      StartCommand.cdpProcessStarter = (exec, args, {workingDirectory, mode}) =>
          Process.start(
            exec,
            args,
            workingDirectory: workingDirectory,
            mode: mode ?? ProcessStartMode.normal,
          );
      StartCommand.cdpChromeBinaryResolver = StartCommand.defaultChromeBinary;
      StartCommand.cdpChromeProber = StartCommand.defaultChromeProbe;
      StartCommand.cdpVmServiceScraper = null;
      StartCommand.cdpTmpProfileDirRoot = null;
      StartCommand.cdpFifoMaker = null;
      StartCommand.cdpWebServerReadyWaiter = null;
      StartCommand.cdpPortProbe = StartCommand.defaultPortProbe;
      StartCommand.cdpKillPid = Process.killPid;
      StartCommand.cdpReapGrace = const Duration(seconds: 5);
      StartCommand.startIsAlive = processAlive;
      if (tempHome.existsSync()) {
        await tempHome.delete(recursive: true);
      }
      if (tempProfileRoot.existsSync()) {
        await tempProfileRoot.delete(recursive: true);
      }
    });

    test('rejects non-integer --cdp-port value: exit 1 + actionable error '
        '(no silent fallback to the default flow)', () async {
      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': 'abc',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1);
      expect(
        output.content,
        contains('--cdp-port expects an integer port number, got "abc"'),
      );
      expect(output.content, contains('--cdp-port=9223'));
    });

    test(
      'rejects --device=macos with --cdp-port: exit 1 + reject-device error',
      () async {
        final command = StartCommand();
        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'macos',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
          }),
          output,
        );

        final code = await command.handle(ctx);

        expect(code, 1);
        expect(
          output.content,
          contains(
            '--cdp-port requires --device=chrome or --device=web-server',
          ),
        );
        expect(output.content, contains('macos'));
      },
    );

    test(
      'rejects Flutter SDK < 3.30.0 with upgrade hint before Chrome launch',
      () async {
        // Stub flutter --version --machine returning older SDK.
        StartCommand.cdpProcessRunner = _fakeProcessRunner(
          flutterVersionStdout: '{"frameworkVersion":"3.29.0"}',
        );
        // Chrome binary "found" so we know we exited because of SDK gate,
        // not Chrome resolution.
        StartCommand.cdpChromeBinaryResolver = (_) =>
            '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';

        var chromeLaunched = false;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              chromeLaunched = true;
              return _NoopProcess();
            };

        final command = StartCommand();
        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
          }),
          output,
        );

        final code = await command.handle(ctx);

        expect(code, 1);
        expect(output.content, contains('3.29.0'));
        expect(output.content, contains('3.30.0'));
        expect(output.content, contains('flutter upgrade'));
        expect(
          chromeLaunched,
          isFalse,
          reason: 'Chrome must not be launched when SDK gate fails',
        );
      },
    );

    test('rejects when Chrome binary cannot be resolved (Windows / missing install)', () async {
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => null;

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1);
      expect(output.content, contains('Chrome binary not found'));
    });

    test(
      'busy webPort: returns 1, names port in error, Chrome never spawned',
      () async {
        StartCommand.cdpProcessRunner = _fakeProcessRunner(
          flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
        );
        StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
        // Inject a probe that reports the web port as busy.
        StartCommand.cdpPortProbe = (port) async => false;

        var chromeLaunched = false;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              chromeLaunched = true;
              return _NoopProcess();
            };

        final command = StartCommand();
        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
          }),
          output,
        );

        final code = await command.handle(ctx);

        expect(code, 1, reason: 'busy port must exit 1');
        expect(
          output.content,
          contains('3100'),
          reason: 'error message must name the busy port',
        );
        expect(
          chromeLaunched,
          isFalse,
          reason: 'Chrome must not be launched when the web port is busy',
        );
      },
    );

    test('happy path: spawns Chrome with correct args + flutter web-server '
        '+ writes state.json with chromePid + cdpPort + tmpProfileDir', () async {
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;

      final spawned = <List<String>>[];
      _SpyProcess? chromeProc;
      _FakeFlutterProcess? flutterProc;

      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            spawned.add(<String>[exec, ...args]);
            if (exec == '/fake/chrome') {
              chromeProc = _SpyProcess(pid: 7777);
              return chromeProc!;
            }
            // Flutter wrapper sh -c launch: emit HOLDER + FLUTTER pids on stdout.
            flutterProc = _FakeFlutterProcess(holderPid: 100, flutterPid: 200);
            return flutterProc!;
          };

      StartCommand.cdpChromeProber = (port, timeout) async {
        // Probe succeeds (void return).
      };

      // Skip the real VM Service URI scrape (would require log file flow).
      StartCommand.cdpVmServiceScraper = (_) async =>
          'ws://127.0.0.1:8181/abc/ws';
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpFifoMaker = (path) async {
        // Pretend we created the FIFO.
        File(path).writeAsStringSync('');
      };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 0, reason: output.content);

      // 1. Chrome spawn args check.
      final chromeArgs = spawned.firstWhere((a) => a.first == '/fake/chrome');
      expect(chromeArgs, contains('--remote-debugging-port=9223'));
      expect(chromeArgs, contains('--remote-allow-origins=*'));
      expect(chromeArgs.any((a) => a.startsWith('--user-data-dir=')), isTrue);
      expect(chromeArgs.last, 'http://localhost:3100/');
      expect(chromeArgs, isNot(contains('about:blank')));
      expect(chromeArgs, contains('--no-first-run'));
      // Chrome honours only the last --disable-features, so there must be
      // exactly one and it must carry the code-sign clone switch.
      final disabledFeatures = chromeArgs
          .where((a) => a.startsWith('--disable-features='))
          .toList();
      expect(disabledFeatures, hasLength(1));
      expect(
        disabledFeatures.single.split('=').last.split(','),
        contains('MacAppCodeSignClone'),
      );

      // 2. flutter wrapper carries -d web-server + --web-experimental-hot-reload
      //    + the default --host-vmservice-port=8181 (silent remap from chrome).
      final flutterArgs = spawned.firstWhere((a) => a.first == 'sh');
      final shPayload = flutterArgs[2];
      expect(shPayload, contains('-d web-server'));
      expect(shPayload, contains('--web-experimental-hot-reload'));
      expect(shPayload, contains('--host-vmservice-port=8181'));
      expect(shPayload, contains('--report-ready'));

      // 3. State file written; vmServicePort defaults to 8181.
      final state = await StateFile.read();
      expect(state, isNotNull);
      expect(state!['chromePid'], 7777);
      expect(state['cdpPort'], 9223);
      expect(
        state['tmpProfileDir'],
        '${tempProfileRoot.path}/dowel-chrome-9223',
      );
      expect(state['vmServiceUri'], 'ws://127.0.0.1:8181/abc/ws');
      expect(state['vmServicePort'], 8181);
      expect(state['reportReady'], isTrue);
      expect(state.containsKey('starterPid'), isFalse);
    });

    test(
      '--vm-service-port=8282 plumbs through to flutter --host-vmservice-port '
      '+ records the same value in state.json',
      () async {
        StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
        StartCommand.cdpProcessRunner = _fakeProcessRunner(
          flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
        );
        StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
        StartCommand.cdpPortProbe = (_) async => true;

        final spawned = <List<String>>[];
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              spawned.add(<String>[exec, ...args]);
              if (exec == '/fake/chrome') return _SpyProcess(pid: 1111);
              return _FakeFlutterProcess(holderPid: 200, flutterPid: 300);
            };

        StartCommand.cdpChromeProber = (port, timeout) async {};
        StartCommand.cdpVmServiceScraper = (_) async =>
            'ws://127.0.0.1:8282/abc/ws';
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
        StartCommand.cdpFifoMaker = (path) async {
          File(path).writeAsStringSync('');
        };

        final command = StartCommand();
        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'vm-service-port': '8282',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
          }),
          output,
        );

        final code = await command.handle(ctx);

        expect(code, 0, reason: output.content);
        final shPayload = spawned.firstWhere((a) => a.first == 'sh')[2];
        expect(shPayload, contains('--host-vmservice-port=8282'));
        final state = await StateFile.read();
        expect(state, isNotNull);
        expect(state!['vmServicePort'], 8282);
      },
    );

    group('vm-service-port warning', () {
      Future<BufferedOutput> startWithScrapedUri(
        String scrapedUri, {
        String? vmServicePort,
      }) async {
        StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
        StartCommand.cdpProcessRunner = _fakeProcessRunner(
          flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
        );
        StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
        StartCommand.cdpPortProbe = (_) async => true;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              if (exec == '/fake/chrome') return _SpyProcess(pid: 1111);
              return _FakeFlutterProcess(holderPid: 200, flutterPid: 300);
            };
        StartCommand.cdpChromeProber = (port, timeout) async {};
        StartCommand.cdpVmServiceScraper = (_) async => scrapedUri;
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
        StartCommand.cdpFifoMaker = (path) async {
          File(path).writeAsStringSync('');
        };

        final output = BufferedOutput();
        final code = await StartCommand().handle(
          DowelContext.bare(
            MapInput(<String, dynamic>{
              'device': 'chrome',
              'port': '3100',
              'vm-service-port': ?vmServicePort,
              'dds': false,
              'profile-static': false,
              'cdp-port': '9223',
            }),
            output,
          ),
        );
        expect(code, 0, reason: output.content);
        return output;
      }

      test('warns once, before the success lines, when the scraped port '
          'differs from the explicit request, and keeps recording the '
          'requested port', () async {
        final output = await startWithScrapedUri(
          'ws://127.0.0.1:62642/abc=/ws',
          vmServicePort: '8195',
        );

        final content = output.content;
        expect(
          RegExp('--vm-service-port=8195 was not honoured').allMatches(content),
          hasLength(1),
        );
        expect(content, contains('62642'));
        expect(
          content.indexOf('not honoured'),
          lessThan(content.indexOf('vmServiceUri=')),
        );
        final state = await StateFile.read();
        expect(state!['vmServicePort'], 8195);
        expect(state['vmServiceUri'], 'ws://127.0.0.1:62642/abc=/ws');
      });

      test(
        'prints no warning when the scraped port equals the request',
        () async {
          final output = await startWithScrapedUri(
            'ws://127.0.0.1:8195/abc=/ws',
            vmServicePort: '8195',
          );

          expect(output.content, isNot(contains('not honoured')));
        },
      );

      test('prints no warning when the option was never passed, although the '
          'default port differs from the scraped one', () async {
        final output = await startWithScrapedUri(
          'ws://127.0.0.1:62642/abc=/ws',
        );

        expect(output.content, isNot(contains('not honoured')));
      });
    });

    test('--device=web-server with --cdp-port is accepted (no silent remap needed)', () async {
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;

      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            if (exec == '/fake/chrome') {
              return _SpyProcess(pid: 8888);
            }
            return _FakeFlutterProcess(holderPid: 101, flutterPid: 202);
          };

      StartCommand.cdpChromeProber = (port, timeout) async {};
      StartCommand.cdpVmServiceScraper = (_) async =>
          'ws://127.0.0.1:8181/abc/ws';
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'web-server',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 0, reason: output.content);
    });

    test('Chrome starts AFTER web-server ready + BEFORE vmServiceUri scrape '
        '(ordering invariant)', () async {
      final timeline = <String>[];
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;

      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            if (exec == '/fake/chrome') {
              timeline.add('chrome ${args.last}');
              return _SpyProcess(pid: 9000);
            }
            return _FakeFlutterProcess(holderPid: 102, flutterPid: 203);
          };

      StartCommand.cdpChromeProber = (port, timeout) async {
        timeline.add('probe');
      };

      // A Chrome opened before the server answers would sit on an error page
      // for the whole build; a scrape before Chrome would deadlock, because
      // DWDS announces the URI only after a browser connects.
      final readyCompleter = Completer<void>();
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {
        timeline.add('ready:start');
        await readyCompleter.future;
        timeline.add('ready:done');
      };
      StartCommand.cdpVmServiceScraper = (_) async {
        timeline.add('scrape:start');
        return 'ws://127.0.0.1:8181/abc/ws';
      };
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final handleFuture = command.handle(ctx);
      // Yield event loop to let ready:start log; Chrome must not have started.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(timeline, ['ready:start']);
      // Release the ready gate; Chrome then scrape should follow in order.
      readyCompleter.complete();
      final code = await handleFuture;

      expect(code, 0, reason: output.content);
      expect(timeline, [
        'ready:start',
        'ready:done',
        'chrome http://localhost:3100/',
        'probe',
        'scrape:start',
      ]);
    });

    test('Chrome that never opens its debug port: returns 1, reaps Chrome + '
        'flutter pids + deletes FIFO + tmp profile dir + session', () async {
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;

      Process? flutterHandle;
      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            if (exec == '/fake/chrome') {
              Directory('${tempProfileRoot.path}/dowel-chrome-9223')
                  .createSync();
              return _SpyProcess(pid: 7777);
            }
            flutterHandle = _FakeFlutterProcess(
              holderPid: 100,
              flutterPid: 200,
            );
            return flutterHandle!;
          };

      StartCommand.cdpChromeProber = (port, timeout) async {
        throw StateError('debug port unreachable');
      };
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };

      final killedPids = <int>[];
      StartCommand.cdpKillPid = (pid, [signal = ProcessSignal.sigterm]) {
        killedPids.add(pid);
        return true;
      };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1);
      expect(output.content, contains('Chrome failed to open debug port 9223'));
      expect(await StateFile.read(), isNull);
      expect(
        killedPids,
        containsAll(<int>[100, 200, 7777]),
        reason: 'flutter holder + child and Chrome pids must be SIGTERMed',
      );
      final fifoPath = '${tempHome.path}/.dowel/flutter-dev.fifo';
      expect(
        File(fifoPath).existsSync(),
        isFalse,
        reason: 'FIFO must be deleted on failure',
      );
      expect(
        Directory('${tempProfileRoot.path}/dowel-chrome-9223').existsSync(),
        isFalse,
        reason: 'tmp profile dir must be removed on failure',
      );
    });

    test('a failure after launch on a host without ps still surfaces the '
        'original error and cleans up the FIFO and the profile dir', () async {
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      final versionRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpProcessRunner =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            Map<String, String>? environment,
            bool includeParentEnvironment = true,
            bool runInShell = false,
            Encoding? stdoutEncoding,
            Encoding? stderrEncoding,
          }) {
            if (exec == 'ps') {
              throw ProcessException(exec, args, 'not found', 2);
            }
            return versionRunner(exec, args);
          };
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;
      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            if (exec == '/fake/chrome') return _SpyProcess(pid: 7777);
            return _FakeFlutterProcess(holderPid: 100, flutterPid: 200);
          };
      StartCommand.cdpChromeProber = (port, timeout) async {};
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };
      StartCommand.cdpVmServiceScraper = (_) async {
        throw StateError('scrape failed');
      };
      final killedPids = <int>[];
      StartCommand.cdpKillPid = (pid, [signal = ProcessSignal.sigterm]) {
        killedPids.add(pid);
        return true;
      };
      final output = BufferedOutput();

      final code = await StartCommand().handle(
        DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
          }),
          output,
        ),
      );

      expect(code, 1);
      expect(output.content, contains('scrape failed'));
      expect(killedPids, containsAll(<int>[100, 200, 7777]));
      expect(
        File('${tempHome.path}/.dowel/flutter-dev.fifo').existsSync(),
        isFalse,
      );
      expect(
        Directory('${tempProfileRoot.path}/dowel-chrome-9223').existsSync(),
        isFalse,
      );
    });

    test('vmServiceUri scrape throws after launch: returns 1, reaps Chrome + '
        'flutter pids + deletes FIFO + tmp profile dir', () async {
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;

      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            if (exec == '/fake/chrome') return _SpyProcess(pid: 4242);
            return _FakeFlutterProcess(holderPid: 300, flutterPid: 400);
          };

      StartCommand.cdpChromeProber = (port, timeout) async {};
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };

      // The VM Service URI scrape throws AFTER Chrome came up.
      StartCommand.cdpVmServiceScraper = (_) async {
        throw StateError('VM Service scrape timed out');
      };

      final killedPids = <int>[];
      StartCommand.cdpKillPid = (pid, [signal = ProcessSignal.sigterm]) {
        killedPids.add(pid);
        return true;
      };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1, reason: 'scrape failure must exit 1');
      expect(
        output.content,
        contains('VM Service scrape timed out'),
        reason: 'surfaced error must be the original throw',
      );
      expect(
        killedPids,
        containsAll(<int>[300, 400, 4242]),
        reason: 'flutter holder + child and Chrome pids must be SIGTERMed',
      );
      final fifoPath = '${tempHome.path}/.dowel/flutter-dev.fifo';
      expect(
        File(fifoPath).existsSync(),
        isFalse,
        reason: 'FIFO must be deleted on failure',
      );
      expect(
        Directory('${tempProfileRoot.path}/dowel-chrome-9223').existsSync(),
        isFalse,
        reason: 'tmp profile dir must be removed on failure',
      );
    });

    test('FIFO setup throws: returns 1, spawns nothing and signals '
        'nothing', () async {
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;

      final spawned = <String>[];
      final killedPids = <int>[];
      StartCommand.cdpKillPid = (pid, [signal = ProcessSignal.sigterm]) {
        killedPids.add(pid);
        return true;
      };
      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            spawned.add(exec);
            return _FakeFlutterProcess(holderPid: 500, flutterPid: 600);
          };

      StartCommand.cdpChromeProber = (port, timeout) async {};
      StartCommand.cdpFifoMaker = (path) async {
        throw StateError('mkfifo failed');
      };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1, reason: 'FIFO setup failure must exit 1');
      expect(
        output.content,
        contains('mkfifo failed'),
        reason: 'surfaced error must be the original throw',
      );
      expect(spawned, isEmpty);
      expect(killedPids, isEmpty);
    });

    test('--timeout configure declares option with default 90', () {
      final command = StartCommand();
      final parser = ArgParser();

      command.configure(parser);

      expect(
        parser.options.containsKey('timeout'),
        isTrue,
        reason: '--timeout option must be declared in configure()',
      );
      final result = parser.parse(<String>[]);
      expect(result['timeout'], '90', reason: '--timeout must default to 90');
    });

    test(
      '--timeout rejects non-integer value: exit 1 + actionable error',
      () async {
        final command = StartCommand();
        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
            'timeout': 'abc',
          }),
          output,
        );

        final code = await command.handle(ctx);

        expect(code, 1);
        expect(
          output.content,
          contains('--timeout expects an integer number of seconds'),
        );
      },
    );

    test('--timeout rejects zero: exit 1 + actionable error', () async {
      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
          'timeout': '0',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1);
      expect(output.content, contains('--timeout must be a positive integer'));
    });

    test(
      '--timeout rejects negative value: exit 1 + actionable error',
      () async {
        final command = StartCommand();
        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
            'timeout': '-5',
          }),
          output,
        );

        final code = await command.handle(ctx);

        expect(code, 1);
        expect(
          output.content,
          contains('--timeout must be a positive integer'),
        );
      },
    );

    test('--timeout value drives the VM Service scrape seam (configured value '
        'reported in error, not literal 90)', () async {
      // Arrange: inject a scraper that throws. The seam only receives a File,
      // so the test asserts the error surfaced by handle() contains the
      // configured timeout value rather than observing the deadline directly.
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      // All ports free so the pre-launch probes do not block the test.
      StartCommand.cdpPortProbe = (_) async => true;

      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            if (exec == '/fake/chrome') return _SpyProcess(pid: 111);
            return _FakeFlutterProcess(holderPid: 10, flutterPid: 20);
          };

      StartCommand.cdpChromeProber = (port, timeout) async {};
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };

      // The injected seam throws a timeout-shaped message containing the
      // configured value; the test checks the error surfaced by handle()
      // contains "120s" (the configured timeout) rather than "90s" (the old
      // hardcoded literal).
      StartCommand.cdpVmServiceScraper = (_) async {
        throw TimeoutException(
          'Timed out after 120s waiting for VM Service URI',
          const Duration(seconds: 120),
        );
      };

      final killedPids = <int>[];
      StartCommand.cdpKillPid = (pid, [signal = ProcessSignal.sigterm]) {
        killedPids.add(pid);
        return true;
      };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
          'timeout': '120',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1);
      // The scraper seam surfaces the message that uses the configured value.
      expect(
        output.content,
        contains('120s'),
        reason: 'error must report configured timeout value, not a literal',
      );
      expect(
        output.content,
        isNot(contains('TimeoutException after')),
        reason: 'the message names the deadline; the Duration prefix is noise',
      );
    });

    test(
      'live scrape loop returns the normalized URI when the log yields one',
      () async {
        final dir = Directory.systemTemp.createTempSync('dowel_scrape_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final log = File('${dir.path}/run.log')
          ..writeAsStringSync(
            'Debug service listening on http://127.0.0.1:1234/abc=/\n',
          );

        final uri = await StartCommand().scrapeVmServiceUriForTest(log, 5);

        expect(uri, 'ws://127.0.0.1:1234/abc=/ws');
      },
    );

    test('live scrape loop throws after the configured timeout when no URI '
        'appears (deadline honors the configured value)', () async {
      final dir = Directory.systemTemp.createTempSync('dowel_scrape_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = File('${dir.path}/run.log')
        ..writeAsStringSync('starting up, no service uri yet\n');

      // A TimeoutException rather than a StateError: the plain branch tells a
      // build that is still running from one that failed by this type.
      await expectLater(
        StartCommand().scrapeVmServiceUriForTest(log, 1),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            contains('Timed out after 1s'),
          ),
        ),
      );
    });

    test(
      '--timeout reaches the web-server readiness wait, not a literal 60s',
      () async {
        // Under load the web compile took longer than 60s and the start failed
        // although --timeout allowed 90.
        StartCommand.cdpProcessRunner = _fakeProcessRunner(
          flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
        );
        StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
        StartCommand.cdpPortProbe = (_) async => true;
        StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              if (exec == '/fake/chrome') return _SpyProcess(pid: 111);
              return _FakeFlutterProcess(holderPid: 10, flutterPid: 20);
            };
        StartCommand.cdpChromeProber = (port, timeout) async {};
        StartCommand.cdpVmServiceScraper = (_) async =>
            'ws://127.0.0.1:8181/abc/ws';
        StartCommand.cdpFifoMaker = (path) async {
          File(path).writeAsStringSync('');
        };
        int? waitedSeconds;
        StartCommand.cdpWebServerReadyWaiter = (_, int timeoutSeconds) async {
          waitedSeconds = timeoutSeconds;
        };

        final output = BufferedOutput();
        final code = await StartCommand().handle(
          DowelContext.bare(
            MapInput(<String, dynamic>{
              'device': 'chrome',
              'port': '3100',
              'dds': false,
              'profile-static': false,
              'cdp-port': '9223',
              'timeout': '150',
            }),
            output,
          ),
        );

        expect(code, 0, reason: output.content);
        expect(waitedSeconds, 150);
      },
    );

    test('does not pass --web-experimental-hot-reload to Flutter 3.50.0, whose '
        '`flutter run` rejects it', () async {
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.50.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;

      final spawned = <List<String>>[];
      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            spawned.add(<String>[exec, ...args]);
            if (exec == '/fake/chrome') return _SpyProcess(pid: 1111);
            return _FakeFlutterProcess(holderPid: 200, flutterPid: 300);
          };

      StartCommand.cdpChromeProber = (port, timeout) async {};
      StartCommand.cdpVmServiceScraper = (_) async =>
          'ws://127.0.0.1:8181/abc/ws';
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };

      final output = BufferedOutput();
      final code = await StartCommand().handle(
        DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
          }),
          output,
        ),
      );

      expect(code, 0, reason: output.content);
      final shPayload = spawned.firstWhere((a) => a.first == 'sh')[2];
      expect(shPayload, contains('-d web-server'));
      expect(shPayload, isNot(contains('--web-experimental-hot-reload')));
    });

    test('live web-server wait names the first log line when flutter run '
        'exited before the server came up', () async {
      final dir = Directory.systemTemp.createTempSync('dowel_ready_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = File('${dir.path}/run.log')
        ..writeAsStringSync(
          'Could not find an option named "--web-experimental-hot-reload".\n'
          '\n'
          "Run 'flutter -h' (or 'flutter <command> -h') for available "
          'flutter commands and options.\n',
        );
      StartCommand.startIsAlive = (_) => false;

      await expectLater(
        StartCommand().waitForWebServerReadyForTest(log, 30, flutterPid: 4242),
        throwsA(
          isA<StateError>().having(
            (e) => e.toString(),
            'message',
            allOf(
              contains('flutter run exited before the web server was ready'),
              contains('Could not find an option named'),
              isNot(contains('Timed out')),
            ),
          ),
        ),
      );
    }, timeout: const Timeout(Duration(seconds: 10)));

    test(
      'live web-server wait reads the log again after it sees flutter run '
      'gone, so an error written just before the exit is not missed',
      () async {
        final dir = Directory.systemTemp.createTempSync('dowel_ready_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final log = File('${dir.path}/run.log')..writeAsStringSync('');
        // The process writes its error and exits between the wait's read of the
        // log and its liveness check.
        StartCommand.startIsAlive = (_) {
          log.writeAsStringSync('Could not find an option named "--bogus".\n');
          return false;
        };

        await expectLater(
          StartCommand().waitForWebServerReadyForTest(
            log,
            30,
            flutterPid: 4242,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.toString(),
              'message',
              allOf(
                contains('Could not find an option named "--bogus"'),
                isNot(contains('(the log is empty)')),
              ),
            ),
          ),
        );
      },
      timeout: const Timeout(Duration(seconds: 10)),
    );

    test('the live wait keeps waiting while flutter run is alive', () async {
      final dir = Directory.systemTemp.createTempSync('dowel_ready_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = File('${dir.path}/run.log')
        ..writeAsStringSync('Compiling lib/main.dart for the Web...\n');
      StartCommand.startIsAlive = (_) => true;

      await expectLater(
        StartCommand().waitForWebServerReadyForTest(log, 1, flutterPid: 4242),
        throwsA(
          isA<StateError>().having(
            (e) => e.toString(),
            'message',
            contains('Timed out after 1s'),
          ),
        ),
      );
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('live web-server wait throws at the configured deadline', () async {
      final dir = Directory.systemTemp.createTempSync('dowel_ready_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = File('${dir.path}/run.log')
        ..writeAsStringSync('Compiling lib/main.dart for the Web...\n');

      await expectLater(
        StartCommand().waitForWebServerReadyForTest(log, 1),
        throwsA(
          isA<StateError>().having(
            (e) => e.toString(),
            'message',
            contains('Timed out after 1s'),
          ),
        ),
      );
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('a failed CDP start reaps the flutter and Chrome process groups and '
        'waits for them', () async {
      // A timed-out start SIGTERMed the tool pid and returned: its
      // frontend_server was orphaned to pid 1 and kept compiling, and the
      // next start raced the old Chrome for the CDP port.
      StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;
      StartCommand.cdpReapGrace = const Duration(seconds: 1);
      final Map<int, int> groupOf = <int, int>{
        200: 190, // flutter tool
        100: 190, // FIFO holder
        201: 190, // frontend_server
        7777: 7770, // Chrome
        7778: 7770, // Chrome renderer
      };
      final Map<int, int> exitingIn = <int, int>{};
      final List<(int, ProcessSignal)> signals = <(int, ProcessSignal)>[];
      StartCommand.cdpKillPid =
          (int target, [ProcessSignal signal = ProcessSignal.sigterm]) {
            signals.add((target, signal));
            for (final int pid in groupOf.keys) {
              if (pid == target || groupOf[pid] == -target) {
                exitingIn.putIfAbsent(pid, () => 2);
              }
            }
            return true;
          };
      final CdpProcessRunner versionRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpProcessRunner =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            Map<String, String>? environment,
            bool includeParentEnvironment = true,
            bool runInShell = false,
            Encoding? stdoutEncoding,
            Encoding? stderrEncoding,
          }) async {
            if (exec != 'ps') return versionRunner(exec, args);
            for (final int pid in exitingIn.keys.toList()) {
              exitingIn[pid] = exitingIn[pid]! - 1;
              if (exitingIn[pid]! <= 0) {
                exitingIn.remove(pid);
                groupOf.remove(pid);
              }
            }
            final String argv = args.join(' ');
            if (argv == '-A -o pgid=,stat=') {
              return ProcessResult(
                0,
                0,
                groupOf.values.map((int g) => '$g S').join('\n'),
                '',
              );
            }
            if (argv.startsWith('-o pgid= -p ')) {
              final int? pgid = groupOf[int.parse(args.last)];
              return pgid == null
                  ? ProcessResult(0, 1, '', '')
                  : ProcessResult(0, 0, '$pgid', '');
            }
            return ProcessResult(0, 1, '', '');
          };
      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            if (exec == '/fake/chrome') return _SpyProcess(pid: 7777);
            return _FakeFlutterProcess(holderPid: 100, flutterPid: 200);
          };
      StartCommand.cdpChromeProber = (port, timeout) async {};
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpVmServiceScraper = (_) async {
        throw TimeoutException('Timed out after 90s waiting for the URI');
      };
      StartCommand.cdpFifoMaker = (path) async {
        File(path).writeAsStringSync('');
      };

      final output = BufferedOutput();
      final code = await StartCommand().handle(
        DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'cdp-port': '9223',
          }),
          output,
        ),
      );

      expect(code, 1);
      expect(output.content, contains('Timed out after 90s'));
      expect(
        signals,
        containsAll(<(int, ProcessSignal)>[
          (-190, ProcessSignal.sigterm),
          (-7770, ProcessSignal.sigterm),
        ]),
      );
      expect(groupOf, isEmpty, reason: 'nothing may outlive the failed start');
    });

    group('session record', () {
      late List<(int, ProcessSignal)> signals;

      Future<({int code, String content})> startCdp() async {
        final output = BufferedOutput();
        final code = await StartCommand().handle(
          DowelContext.bare(
            MapInput(<String, dynamic>{'device': 'chrome', 'cdp-port': '9223'}),
            output,
          ),
        );
        return (code: code, content: output.content);
      }

      setUp(() {
        signals = <(int, ProcessSignal)>[];
        StartCommand.cdpTmpProfileDirRoot = tempProfileRoot.path;
        StartCommand.cdpProcessRunner = _fakeProcessRunner(
          flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
        );
        StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
        StartCommand.cdpPortProbe = (_) async => true;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              if (exec == '/fake/chrome') return _SpyProcess(pid: 7777);
              return _FakeFlutterProcess(holderPid: 100, flutterPid: 200);
            };
        StartCommand.cdpChromeProber = (port, timeout) async {};
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
        StartCommand.cdpVmServiceScraper = (_) async =>
            'ws://127.0.0.1:8181/abc/ws';
        StartCommand.cdpFifoMaker = (path) async {
          File(path).writeAsStringSync('');
        };
        StartCommand.cdpKillPid = (pid, [signal = ProcessSignal.sigterm]) {
          signals.add((pid, signal));
          return true;
        };
      });

      test('exists before the web-server wait returns', () async {
        // The web compile is the longest wait of this branch. A caller that
        // gave up during it left flutter running, unrecorded.
        Map<String, dynamic>? duringWait;
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          duringWait = await StateFile.read();
        };
        Map<String, dynamic>? duringProbe;
        StartCommand.cdpChromeProber = (_, _) async {
          duringProbe = await StateFile.read();
        };

        final result = await startCdp();

        expect(result.code, 0, reason: result.content);
        expect(duringWait, isNotNull);
        expect(duringWait!['booting'], isTrue);
        expect(duringWait!['pid'], 200);
        expect(duringWait!['chromePid'], isNull);
        expect(duringWait!['cdpPort'], 9223);
        expect(duringWait!['starterPid'], pid);
        expect(duringProbe!['booting'], isTrue);
        expect(
          duringProbe!['chromePid'],
          7777,
          reason: 'a start killed from here on leaves a Chrome to find',
        );
        final Map<String, dynamic> ready = (await StateFile.read())!;
        expect(ready.containsKey('booting'), isFalse);
        expect(ready.containsKey('starterPid'), isFalse);
        expect(ready['chromePid'], 7777);
      });

      test('dates the session after Chrome started, or `stop` would take '
          'Chrome for a reused pid and leave it running', () async {
        late DateTime chromeStarted;
        final launch = StartCommand.cdpProcessStarter;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) {
              if (exec == '/fake/chrome') {
                chromeStarted = DateTime.now().toUtc();
              }
              return launch(exec, args);
            };
        late DateTime serverReady;
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          serverReady = DateTime.now().toUtc();
        };

        final result = await startCdp();

        expect(result.code, 0, reason: result.content);
        final Map<String, dynamic> state = (await StateFile.read())!;
        expect(
          DateTime.parse(state['startedAt'] as String).isBefore(chromeStarted),
          isFalse,
        );
        expect(
          DateTime.parse(state['buildStartedAt'] as String)
              .isBefore(serverReady),
          isTrue,
        );
      });

      test('a CDP port taken during the build fails the start before Chrome '
          'joins somebody else\'s', () async {
        bool built = false;
        final launched = <String>[];
        final launch = StartCommand.cdpProcessStarter;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) {
              launched.add(exec);
              return launch(exec, args);
            };
        final profile = Directory('${tempProfileRoot.path}/dowel-chrome-9223');
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          built = true;
          profile.createSync();
        };
        StartCommand.cdpPortProbe = (int port) async => !built || port != 9223;

        final result = await startCdp();

        expect(result.code, 1);
        expect(result.content, contains('CDP port 9223 is already in use'));
        expect(launched, <String>['sh']);
        expect(profile.existsSync(), isTrue, reason: 'it is the other one\'s');
        expect(await StateFile.read(), isNull);
      });

      test('is deleted when the start fails', () async {
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          throw StateError('Timed out after 90s');
        };

        final result = await startCdp();

        expect(result.code, 1);
        expect(File(StateFile.path).existsSync(), isFalse);
        expect(await StateFile.read(), isNull);
      });

      test('is kept when the failed flutter run outlives SIGKILL', () async {
        // Deleting it would leave a live app no `stop` can find.
        StartCommand.cdpReapGrace = Duration.zero;
        final CdpProcessRunner versionRunner = _fakeProcessRunner(
          flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
        );
        StartCommand.cdpProcessRunner =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
              bool runInShell = false,
              Encoding? stdoutEncoding,
              Encoding? stderrEncoding,
            }) async {
              if (exec != 'ps') return versionRunner(exec, args);
              if (args.contains('stat=') && args.last == '200') {
                return ProcessResult(0, 0, 'U', '');
              }
              return ProcessResult(0, 1, '', '');
            };
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          throw StateError('Timed out after 90s');
        };

        final result = await startCdp();

        expect(result.code, 1);
        expect(signals, contains((200, ProcessSignal.sigkill)));
        expect((await StateFile.read())?['pid'], 200);
        expect(result.content, contains('dowel stop'));
      });

      test('of a session that replaced this one survives the failure cleanup, '
          'with its FIFO and profile dir', () async {
        final fifo = File(
          '${File(StateFile.path).parent.path}/flutter-dev.fifo',
        );
        final profile = Directory('${tempProfileRoot.path}/dowel-chrome-9223');
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          await StateFile.write(<String, dynamic>{'pid': 5555});
          fifo.writeAsStringSync('theirs');
          profile.createSync();
          throw StateError('flutter run exited');
        };

        final result = await startCdp();

        expect(result.code, 1);
        expect((await StateFile.read())?['pid'], 5555);
        expect(fifo.readAsStringSync(), 'theirs');
        expect(profile.existsSync(), isTrue);
      });

      test('of a session that replaced this one during the build gets no '
          'second Chrome on its profile', () async {
        final launched = <String>[];
        final launch = StartCommand.cdpProcessStarter;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) {
              launched.add(exec);
              return launch(exec, args);
            };
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          await StateFile.write(<String, dynamic>{'pid': 5555});
        };

        final result = await startCdp();

        expect(result.code, 1);
        expect(result.content, contains('replaced'));
        expect(launched, <String>['sh']);
        expect((await StateFile.read())?['pid'], 5555);
      });

      group('when a signal cuts the start short', () {
        late Map<ProcessSignal, StreamController<ProcessSignal>> watched;
        late List<int> exits;

        File fifo() =>
            File('${File(StateFile.path).parent.path}/flutter-dev.fifo');

        void send(ProcessSignal signal) => watched[signal]!.add(signal);

        Set<int> signalled() => <int>{
          for (final (int target, _) in signals) target,
        };

        void expectNothingWatched() {
          expect(
            watched.values.any(
              (StreamController<ProcessSignal> c) => c.hasListener,
            ),
            isFalse,
          );
        }

        setUp(() {
          watched = <ProcessSignal, StreamController<ProcessSignal>>{};
          exits = <int>[];
          StartCommand.cdpSignalWatcher = (ProcessSignal signal) =>
              (watched[signal] = StreamController<ProcessSignal>()).stream;
          StartCommand.cdpExit = exits.add;
        });

        tearDown(() {
          StartCommand.cdpSignalWatcher = StartCommand.defaultSignalWatcher;
          StartCommand.cdpExit = exit;
          StartCommand.cdpSignalRepeatWindow = const Duration(seconds: 1);
        });

        for (final (ProcessSignal signal, int code) in <(ProcessSignal, int)>[
          (ProcessSignal.sigint, 130),
          (ProcessSignal.sigterm, 143),
        ]) {
          test('$signal during the build reaps flutter, deletes the record and '
              'ends the process with $code', () async {
            StartCommand.cdpWebServerReadyWaiter = (_, _) {
              send(signal);
              return Completer<void>().future;
            };

            final result = await startCdp();

            expect(exits, <int>[code]);
            expect(result.code, code);
            expect(signalled(), <int>{100, 200});
            expect(await StateFile.read(), isNull);
            expect(fifo().existsSync(), isFalse);
            expectNothingWatched();
          });
        }

        test('after Chrome opened reaps Chrome and its profile too', () async {
          final profile = Directory(
            '${tempProfileRoot.path}/dowel-chrome-9223',
          );
          StartCommand.cdpVmServiceScraper = (_) {
            profile.createSync();
            send(ProcessSignal.sigterm);
            return Completer<String>().future;
          };

          final result = await startCdp();

          expect(result.code, 143);
          expect(signalled(), <int>{100, 200, 7777});
          expect(profile.existsSync(), isFalse);
          expect(await StateFile.read(), isNull);
        });

        test('while Chrome is being spawned reaps the Chrome that comes out '
            'of it', () async {
          final launch = StartCommand.cdpProcessStarter;
          StartCommand.cdpProcessStarter =
              (
                String exec,
                List<String> args, {
                String? workingDirectory,
                ProcessStartMode? mode,
              }) async {
                if (exec == '/fake/chrome') {
                  send(ProcessSignal.sigterm);
                  await Future<void>.delayed(const Duration(milliseconds: 20));
                }
                return launch(exec, args);
              };
          StartCommand.cdpChromeProber = (_, _) => Completer<void>().future;

          final result = await startCdp();

          expect(result.code, 143);
          expect(signalled(), <int>{100, 200, 7777});
          expect(await StateFile.read(), isNull);
        });

        test('while flutter is being spawned reaps it and never launches '
            'Chrome', () async {
          final launched = <String>[];
          final launch = StartCommand.cdpProcessStarter;
          StartCommand.cdpProcessStarter =
              (
                String exec,
                List<String> args, {
                String? workingDirectory,
                ProcessStartMode? mode,
              }) async {
                launched.add(exec);
                send(ProcessSignal.sigterm);
                await Future<void>.delayed(const Duration(milliseconds: 20));
                return launch(exec, args);
              };

          final result = await startCdp();

          expect(result.code, 143);
          expect(launched, <String>['sh']);
          expect(signalled(), <int>{100, 200});
          expect(await StateFile.read(), isNull);
        });

        test('during the reap of a failed start still ends the process, after '
            'the reap', () async {
          StartCommand.cdpVmServiceScraper = (_) async {
            throw StateError('no URI');
          };
          StartCommand.cdpKillPid = (pid, [signal = ProcessSignal.sigterm]) {
            if (signals.isEmpty) send(ProcessSignal.sigterm);
            signals.add((pid, signal));
            return true;
          };

          final result = await startCdp();

          expect(result.content, contains('no URI'));
          expect(exits, <int>[143]);
          expect(await StateFile.read(), isNull);
        });

        for (final (String label, Duration window, bool endsAtOnce)
            in <(String, Duration, bool)>[
              ('a second one ends the process at once', Duration.zero, true),
              (
                'a repeat of the first one (`timeout` sends two) does not end '
                    'the reap',
                const Duration(minutes: 1),
                false,
              ),
            ]) {
          test(label, () async {
            StartCommand.cdpSignalRepeatWindow = window;
            StartCommand.cdpWebServerReadyWaiter = (_, _) {
              send(ProcessSignal.sigterm);
              return Completer<void>().future;
            };
            final Completer<void> reaping = Completer<void>();
            final Completer<void> release = Completer<void>();
            final run = StartCommand.cdpProcessRunner;
            StartCommand.cdpProcessRunner =
                (
                  String exec,
                  List<String> args, {
                  String? workingDirectory,
                  Map<String, String>? environment,
                  bool includeParentEnvironment = true,
                  bool runInShell = false,
                  Encoding? stdoutEncoding,
                  Encoding? stderrEncoding,
                }) async {
                  if (exec == 'ps') {
                    if (!reaping.isCompleted) reaping.complete();
                    await release.future;
                  }
                  return run(exec, args);
                };

            final Future<({int code, String content})> start = startCdp();
            await reaping.future;
            send(ProcessSignal.sigint);
            await pumpEventQueue();
            final List<int> duringReap = List<int>.of(exits);
            release.complete();
            await start;

            expect(duringReap, endsAtOnce ? <int>[130] : isEmpty);
            expect(exits.last, 143);
          });
        }

        test('watches SIGINT and SIGTERM only, and nothing once the start '
            'returned', () async {
          final result = await startCdp();

          expect(result.code, 0, reason: result.content);
          expect(
            watched.keys,
            unorderedEquals(<ProcessSignal>[
              ProcessSignal.sigint,
              ProcessSignal.sigterm,
            ]),
          );
          expectNothingWatched();
          expect(exits, isEmpty);
        });

        test('a start without --cdp-port watches nothing', () async {
          final code = await StartCommand().handle(
            DowelContext.bare(
              MapInput(<String, dynamic>{'device': 'macos'}),
              BufferedOutput(),
            ),
          );

          expect(code, 0);
          expect(watched, isEmpty);
        });
      });

      test(
        'of a live app refuses the start before Chrome is launched',
        () async {
          var spawns = 0;
          StartCommand.cdpProcessStarter =
              (
                String exec,
                List<String> args, {
                String? workingDirectory,
                ProcessStartMode? mode,
              }) async {
                spawns++;
                return _NoopProcess();
              };
          StartCommand.startIsAlive = (_) => true;
          await StateFile.write(<String, dynamic>{
            'pid': 4242,
            'vmServiceUri': 'ws://127.0.0.1:8181/abc/ws',
          });

          final result = await startCdp();

          expect(result.code, 1);
          expect(result.content, contains('dowel restart'));
          expect(spawns, 0);
        },
      );
    });

    test(
      '--timeout drives the scrape on the non-CDP path too, not a literal 90s',
      () async {
        // No scraper seam: the live loop runs against a log nothing writes to,
        // so it can only end at the deadline the caller asked for.
        StartCommand.cdpProcessStarter = (
          String exec,
          List<String> args, {
          String? workingDirectory,
          ProcessStartMode? mode,
        }) async => _FakeFlutterProcess(holderPid: 50, flutterPid: 51);
        StartCommand.cdpFifoMaker = (path) async {
          File(path).writeAsStringSync('');
        };

        StartCommand.startIsAlive = (int _) => true;

        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'emulator-5554',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            'timeout': '1',
          }),
          output,
        );

        final code = await StartCommand()
            .handle(ctx)
            .timeout(const Duration(seconds: 10));

        expect(code, DowelCommand.exitTryAgain);
        expect(output.content, contains('still building after 1s'));
      },
    );

    test('busy cdpPort before Chrome launch: exit 1 + distinct error, '
        'Chrome never spawned', () async {
      StartCommand.cdpProcessRunner = _fakeProcessRunner(
        flutterVersionStdout: '{"frameworkVersion":"3.30.0"}',
      );
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      // Probe: webPort free, cdpPort busy.
      StartCommand.cdpPortProbe = (port) async => port != 9223;

      var chromeLaunched = false;
      StartCommand.cdpProcessStarter =
          (
            String exec,
            List<String> args, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            chromeLaunched = true;
            return _NoopProcess();
          };

      final command = StartCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(
        MapInput(<String, dynamic>{
          'device': 'chrome',
          'port': '3100',
          'dds': false,
          'profile-static': false,
          'cdp-port': '9223',
        }),
        output,
      );

      final code = await command.handle(ctx);

      expect(code, 1, reason: 'busy CDP port must exit 1');
      expect(
        output.content,
        contains('9223'),
        reason: 'error must name the busy CDP port',
      );
      expect(
        output.content,
        contains('--cdp-port'),
        reason: 'error must suggest --cdp-port flag',
      );
      expect(
        chromeLaunched,
        isFalse,
        reason: 'Chrome must not be launched when CDP port is busy',
      );
    });

    test(
      'without --cdp-port: existing flow unchanged (no Chrome pre-launch)',
      () async {
        // Existing flow runs Process.start sh -c ... directly. We stub the
        // wrapper Process.start by overriding cdpProcessStarter for the
        // flutter side; Chrome must NOT be invoked because --cdp-port is null.
        var chromeInvocations = 0;
        StartCommand.cdpProcessStarter =
            (
              String exec,
              List<String> args, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              if (exec == '/fake/chrome') chromeInvocations++;
              return _FakeFlutterProcess(holderPid: 50, flutterPid: 51);
            };
        StartCommand.cdpVmServiceScraper = (_) async =>
            'ws://127.0.0.1:8181/abc/ws';
        StartCommand.cdpFifoMaker = (path) async {
          File(path).writeAsStringSync('');
        };

        final command = StartCommand();
        final output = BufferedOutput();
        final ctx = DowelContext.bare(
          MapInput(<String, dynamic>{
            'device': 'chrome',
            'port': '3100',
            'dds': false,
            'profile-static': false,
            // 'cdp-port' absent.
          }),
          output,
        );

        final code = await command.handle(ctx);

        expect(code, 0, reason: output.content);
        expect(
          chromeInvocations,
          0,
          reason: 'Chrome must not be pre-launched when --cdp-port is absent',
        );

        final state = await StateFile.read();
        expect(state, isNotNull);
        expect(state!['chromePid'], isNull);
        expect(state['cdpPort'], isNull);
        expect(state['tmpProfileDir'], isNull);
      },
    );
  });

  group(
    'StartCommand handle() on the native branch, vm-service-port warning',
    () {
      late Directory tempHome;

      setUp(() {
        tempHome = Directory.systemTemp.createTempSync('dowel_start_native_');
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
      });

      tearDown(() async {
        StateFile.debugProjectRootOverride = null;
        StartCommand.cdpFifoMaker = null;
        StartCommand.cdpProcessStarter =
            (exec, args, {workingDirectory, mode}) => Process.start(
              exec,
              args,
              workingDirectory: workingDirectory,
              mode: mode ?? ProcessStartMode.normal,
            );
        StartCommand.cdpVmServiceScraper = null;
        if (tempHome.existsSync()) await tempHome.delete(recursive: true);
      });

      Future<BufferedOutput> startMacos(
        String scrapedUri, {
        String? vmServicePort,
      }) async {
        StartCommand.cdpVmServiceScraper = (File _) async => scrapedUri;
        final output = BufferedOutput();
        final code = await StartCommand().handle(
          DowelContext.bare(
            MapInput(<String, dynamic>{
              'device': 'macos',
              'port': '3100',
              'vm-service-port': ?vmServicePort,
              'dds': false,
              'profile-static': false,
              'timeout': '90',
            }),
            output,
          ),
        );
        expect(code, 0, reason: output.content);
        return output;
      }

      test(
        'warns once, before the success lines, when the scraped port differs '
        'from the explicit request, and keeps recording the requested port',
        () async {
          final output = await startMacos(
            'ws://127.0.0.1:62642/abc=/ws',
            vmServicePort: '8195',
          );

          final content = output.content;
          expect(
            RegExp('--vm-service-port=8195 was not honoured')
                .allMatches(content),
            hasLength(1),
          );
          expect(
            content.indexOf('not honoured'),
            lessThan(content.indexOf('vmServiceUri=')),
          );
          final state = await StateFile.read();
          expect(state!['vmServicePort'], 8195);
          expect(state['vmServiceUri'], 'ws://127.0.0.1:62642/abc=/ws');
        },
      );

      test(
        'prints no warning when the scraped port equals the request',
        () async {
          final output = await startMacos(
            'ws://127.0.0.1:8195/abc=/ws',
            vmServicePort: '8195',
          );

          expect(output.content, isNot(contains('not honoured')));
        },
      );

      test('prints no warning when the option was never passed', () async {
        final output = await startMacos('ws://127.0.0.1:62642/abc=/ws');

        expect(output.content, isNot(contains('not honoured')));
      });
    },
  );

  group('StartCommand opt-in switches', () {
    late Directory tempHome;
    late List<List<String>> spawned;

    setUp(() {
      // The space proves the quoting inside `sh -c`.
      tempHome = Directory.systemTemp.createTempSync('dowel start modes ');
      StateFile.debugHomeOverride = tempHome.path;
      StateFile.debugProjectRootOverride = Directory.current.path;
      spawned = <List<String>>[];
      StartCommand.startEnvironment = <String, String>{};
      StartCommand.startIsMacOs = true;
      // A failed start signals the fake pids, which may be real ones here.
      StartCommand.cdpKillPid = (int _, [ProcessSignal _ = .sigterm]) => true;
      StartCommand.cdpReapGrace = Duration.zero;
      StartCommand.cdpTmpProfileDirRoot = tempHome.path;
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
          }) async => switch (executable) {
            'flutter' => ProcessResult(
              0,
              0,
              '{"frameworkVersion":"3.50.0"}',
              '',
            ),
            'chmod' => await Process.run(executable, arguments),
            _ => ProcessResult(0, 1, '', ''),
          };
      StartCommand.cdpChromeBinaryResolver = (_) => '/fake/chrome';
      StartCommand.cdpPortProbe = (_) async => true;
      StartCommand.cdpProcessStarter =
          (
            String executable,
            List<String> arguments, {
            String? workingDirectory,
            ProcessStartMode? mode,
          }) async {
            spawned.add(<String>[executable, ...arguments]);
            return executable == '/fake/chrome'
                ? _SpyProcess(pid: 7777)
                : _FakeFlutterProcess(holderPid: 4241, flutterPid: 4242);
          };
      StartCommand.cdpChromeProber = (_, _) async {};
      StartCommand.cdpWebServerReadyWaiter = (_, _) async {};
      StartCommand.cdpVmServiceScraper = (_) async =>
          'ws://127.0.0.1:8181/abc/ws';
      StartCommand.cdpFifoMaker = (String path) async {
        File(path).writeAsStringSync('');
      };
    });

    tearDown(() {
      StateFile.debugProjectRootOverride = null;
      StateFile.pathOverride = null;
      StartCommand.startEnvironment = Platform.environment;
      StartCommand.startIsMacOs = Platform.isMacOS;
      StartCommand.cdpKillPid = Process.killPid;
      StartCommand.cdpReapGrace = const Duration(seconds: 5);
      StartCommand.cdpTmpProfileDirRoot = null;
      StartCommand.cdpProcessRunner = Process.run;
      StartCommand.cdpChromeBinaryResolver = StartCommand.defaultChromeBinary;
      StartCommand.cdpPortProbe = StartCommand.defaultPortProbe;
      StartCommand.cdpProcessStarter = (exec, args, {workingDirectory, mode}) =>
          Process.start(
            exec,
            args,
            workingDirectory: workingDirectory,
            mode: mode ?? ProcessStartMode.normal,
          );
      StartCommand.cdpChromeProber = StartCommand.defaultChromeProbe;
      StartCommand.cdpWebServerReadyWaiter = null;
      StartCommand.cdpVmServiceScraper = null;
      StartCommand.cdpFifoMaker = null;
      tempHome.deleteSync(recursive: true);
    });

    /// Runs `start` with [args] through the real parser, so an omitted flag is
    /// what the CLI makes of it.
    Future<({int code, String output})> start(
      List<String> args, {
      bool? headless,
      bool? background,
    }) async {
      final parser = ArgParser();
      StartCommand().configure(parser);
      final output = BufferedOutput();
      final int code = await StartCommand().handle(
        DowelContext.bare(ArgvInput.parse(parser, args), output),
        headless: headless,
        background: background,
      );
      return (code: code, output: output.content);
    }

    List<String> chromeArgs() =>
        spawned.firstWhere((List<String> argv) => argv.first == '/fake/chrome');

    String shellPayload() =>
        spawned.firstWhere((List<String> argv) => argv.first == 'sh')[2];

    /// How often [text] mentions [needle].
    int count(String text, String needle) => needle.allMatches(text).length;

    group('headless', () {
      test('adds the Chrome switches before the app URL and records the '
          'mode', () async {
        final result = await start(<String>['--headless', '--cdp-port=9222']);

        expect(result.code, 0, reason: result.output);
        expect(
          chromeArgs(),
          containsAll(<String>['--headless=new', '--window-size=1440,900']),
        );
        expect(chromeArgs().last, 'http://localhost:3100/');
        final state = await StateFile.read();
        expect(state!['headless'], isTrue);
        expect(state['background'], isFalse);
      });

      test('a headed CDP start gets neither, and records false', () async {
        final result = await start(<String>['--cdp-port=9222']);

        expect(result.code, 0, reason: result.output);
        expect(chromeArgs().join(' '), isNot(contains('--headless')));
        expect(chromeArgs().join(' '), isNot(contains('--window-size')));
        final state = await StateFile.read();
        expect(state!['headless'], isFalse);
        expect(state['background'], isFalse);
      });

      test('without --cdp-port exits 1, spawns nothing, touches nothing and '
          'says what to add', () async {
        final result = await start(<String>['--headless']);

        expect(result.code, 1);
        expect(result.output, contains('--cdp-port'));
        expect(spawned, isEmpty);
        expect(tempHome.listSync(), isEmpty);
      });

      test('DOWEL_HEADLESS=1 is the default of a CDP start', () async {
        StartCommand.startEnvironment = <String, String>{'DOWEL_HEADLESS': '1'};

        final result = await start(<String>['--cdp-port=9222']);

        expect(result.code, 0, reason: result.output);
        expect(chromeArgs(), contains('--headless=new'));
        expect(result.output, isNot(contains('DOWEL_HEADLESS')));
      });

      test('--no-headless beats the variable', () async {
        StartCommand.startEnvironment = <String, String>{'DOWEL_HEADLESS': '1'};

        final result = await start(<String>[
          '--no-headless',
          '--cdp-port=9222',
        ]);

        expect(result.code, 0, reason: result.output);
        expect(chromeArgs(), isNot(contains('--headless=new')));
        expect((await StateFile.read())!['headless'], isFalse);
      });

      test('DOWEL_HEADLESS=1 without --cdp-port warns once and starts without '
          'it', () async {
        StartCommand.startEnvironment = <String, String>{'DOWEL_HEADLESS': '1'};

        final result = await start(<String>['--device=macos']);

        expect(result.code, 0, reason: result.output);
        expect(count(result.output, 'DOWEL_HEADLESS'), 1);
        expect((await StateFile.read())!['headless'], isFalse);
      });

      test('a value a restart carried beats the variable', () async {
        StartCommand.startEnvironment = <String, String>{'DOWEL_HEADLESS': '1'};

        final result = await start(<String>[
          '--cdp-port=9222',
        ], headless: false);

        expect(result.code, 0, reason: result.output);
        expect(chromeArgs(), isNot(contains('--headless=new')));
      });
    });

    group('background', () {
      test('puts the open script first on the PATH of flutter run only, from '
          'a session path with a space', () async {
        final result = await start(<String>['--device=macos', '--background']);
        expect(result.code, 0, reason: result.output);
        final state = await StateFile.read();
        expect(state!['background'], isTrue);
        expect(state['headless'], isFalse);

        // Run the real payload with stand-ins for `flutter` and `tail`.
        final stubs = Directory('${tempHome.path}/stubs')..createSync();
        final File tail = File('${stubs.path}/tail')
          ..writeAsStringSync('#!/bin/sh\nexit 0\n');
        final File flutter = File('${stubs.path}/flutter')
          ..writeAsStringSync(
            '#!/bin/sh\ncommand -v open\nprintf "%s\\n" "\$PATH"\n',
          );
        await Process.run('chmod', <String>['755', tail.path, flutter.path]);
        final String path = '${stubs.path}:/usr/bin:/bin';
        final ProcessResult ran = await Process.run(
          '/bin/sh',
          <String>[
            '-c',
            '${shellPayload()} ; wait ; printf "SHELL=%s\\n" "\$PATH"',
          ],
          environment: <String, String>{'PATH': path},
        );

        final String sessionDir = File(StateFile.path).parent.path;
        final List<String> seen = File('$sessionDir/flutter-dev.log')
            .readAsLinesSync();
        final String wrapperDir = File(seen.first).parent.path;
        expect(seen, <String>['$wrapperDir/open', '$wrapperDir:$path']);
        expect(wrapperDir, startsWith('$sessionDir/'));
        expect(
          ran.stdout,
          contains('SHELL=$path'),
          reason: 'the shell itself keeps its PATH',
        );
        expect(ran.stdout, matches(RegExp(r'FLUTTER=\d+')));

        // Nothing else in there can shadow a tool, and it is runnable.
        final List<FileSystemEntity> entries = Directory(wrapperDir).listSync();
        expect(entries.map((FileSystemEntity e) => e.path), <String>[
          '$wrapperDir/open',
        ]);
        expect(entries.single.statSync().modeString(), 'rwx------');
        expect(
          File(entries.single.path).readAsStringSync(),
          StartCommand.openScript(),
        );
      });

      test('replaces whatever stood in the script directory', () async {
        await start(<String>['--device=macos', '--background']);
        final String wrapper = Directory(tempHome.path)
            .listSync(recursive: true)
            .whereType<File>()
            .firstWhere((File file) => file.path.endsWith('/open'))
            .path;
        File('${File(wrapper).parent.path}/git').writeAsStringSync('planted');
        await StateFile.delete();

        await start(<String>['--device=macos', '--background']);

        expect(File(wrapper).existsSync(), isTrue);
        expect(File(wrapper).parent.listSync(), hasLength(1));
      });

      test('a relative --state still gives an absolute PATH entry', () async {
        final String session = p.relative(tempHome.path);
        StateFile.pathOverride = '$session/state.json';

        final result = await start(<String>['--device=macos', '--background']);

        expect(result.code, 0, reason: result.output);
        final String scriptDir = '${Directory(session).absolute.path}/open-g';
        expect(
          shellPayload(),
          contains('PATH=${shellQuoteTokens(<String>[scriptDir])}'),
        );
      });

      test('a start without it leaves the shell command and the session '
          'directory alone', () async {
        final result = await start(<String>['--device=macos']);

        expect(result.code, 0, reason: result.output);
        expect(shellPayload(), isNot(contains('PATH=')));
        expect(shellPayload(), contains(' ; nohup flutter run '));
        expect(
          File(StateFile.path).parent.listSync().whereType<Directory>(),
          isEmpty,
        );
        expect((await StateFile.read())!['background'], isFalse);
      });

      for (final (String label, List<String> args, bool isMacOs, String hint)
          in <(String, List<String>, bool, String)>[
            ('on Chrome', <String>[], true, '--device=macos'),
            ('off macOS', <String>['--device=linux'], false, 'macOS'),
          ]) {
        test('$label the flag exits 1 and spawns nothing', () async {
          StartCommand.startIsMacOs = isMacOs;

          final result = await start(<String>[...args, '--background']);

          expect(result.code, 1);
          expect(result.output, contains(hint));
          expect(spawned, isEmpty);
          expect(tempHome.listSync(), isEmpty);
        });

        test('$label DOWEL_BACKGROUND=1 warns once and starts', () async {
          StartCommand.startIsMacOs = isMacOs;
          StartCommand.startEnvironment = <String, String>{
            'DOWEL_BACKGROUND': '1',
          };

          final result = await start(args);

          expect(result.code, 0, reason: result.output);
          expect(count(result.output, 'DOWEL_BACKGROUND'), 1);
          expect(shellPayload(), isNot(contains('PATH=')));
          expect((await StateFile.read())!['background'], isFalse);
        });
      }

      test('DOWEL_BACKGROUND=1 applies to a macOS start and '
          '--no-background beats it', () async {
        StartCommand.startEnvironment = <String, String>{
          'DOWEL_BACKGROUND': '1',
        };

        await start(<String>['--device=macos']);
        expect(shellPayload(), contains('PATH='));

        spawned.clear();
        await StateFile.delete();
        await start(<String>['--device=macos', '--no-background']);
        expect(shellPayload(), isNot(contains('PATH=')));
      });

      test('a session path with a colon cannot go on PATH, so the flag is '
          'refused', () async {
        StateFile.pathOverride = '${tempHome.path}/a:b/state.json';

        final result = await start(<String>['--device=macos', '--background']);

        expect(result.code, 1);
        expect(result.output, contains('a:b'));
        expect(spawned, isEmpty);
      });
    });

    group('sound', () {
      const String chromeSwitch = '--disable-audio-output';
      const String browserFlag = '--web-browser-flag=$chromeSwitch';

      /// Runs the real shell payload, with [inherited] as its environment and a
      /// stand-in `flutter` that says what `DOWEL_MUTED` it got.
      Future<String> mutedSeenByFlutter([
        Map<String, String> inherited = const <String, String>{},
      ]) async {
        final stubs = Directory('${tempHome.path}/stubs')..createSync();
        final File tail = File('${stubs.path}/tail')
          ..writeAsStringSync('#!/bin/sh\nexit 0\n');
        final File flutter = File('${stubs.path}/flutter')
          ..writeAsStringSync(
            '#!/bin/sh\nprintf "%s\\n" "\${DOWEL_MUTED-unset}"\n',
          );
        await Process.run('chmod', <String>['755', tail.path, flutter.path]);
        await Process.run(
          '/bin/sh',
          <String>['-c', '${shellPayload()} ; wait'],
          environment: <String, String>{
            'PATH': '${stubs.path}:/usr/bin:/bin',
            ...inherited,
          },
        );
        return File('${File(StateFile.path).parent.path}/flutter-dev.log')
            .readAsStringSync()
            .trim();
      }

      test('a CDP start takes the audio output from its Chrome', () async {
        final result = await start(<String>['--cdp-port=9222']);

        expect(result.code, 0, reason: result.output);
        expect(chromeArgs(), contains(chromeSwitch));
        expect(chromeArgs().last, 'http://localhost:3100/');
        expect(shellPayload(), isNot(contains('--web-browser-flag')));
        expect(await mutedSeenByFlutter(), '1');
        expect((await StateFile.read())!['sound'], isFalse);
      });

      test('a plain Chrome start hands the switch to flutter run', () async {
        final result = await start(<String>[
          '--flutter-arg=--web-browser-flag=--lang=tr',
        ]);

        expect(result.code, 0, reason: result.output);
        expect(shellPayload(), contains(browserFlag));
        expect(shellPayload(), contains('--web-browser-flag=--lang=tr'));
        expect((await StateFile.read())!['sound'], isFalse);
      });

      test(
        'a web-server without a CDP port opens no browser to mute',
        () async {
          final result = await start(<String>['--device=web-server']);

          expect(result.code, 0, reason: result.output);
          expect(shellPayload(), isNot(contains(chromeSwitch)));
        },
      );

      test('a macOS app gets DOWEL_MUTED=1 from flutter run', () async {
        final result = await start(<String>['--device=macos']);

        expect(result.code, 0, reason: result.output);
        expect(result.output, isNot(contains('sound')));
        expect(shellPayload(), isNot(contains(chromeSwitch)));
        expect(await mutedSeenByFlutter(), '1');
      });

      for (final (String label, List<String> args, String? variable)
          in <(String, List<String>, String?)>[
            ('--sound', <String>['--sound'], null),
            ('DOWEL_SOUND=1', <String>[], '1'),
          ]) {
        test('$label mutes nothing, not even by an inherited '
            'DOWEL_MUTED', () async {
          StartCommand.startEnvironment = <String, String>{
            'DOWEL_SOUND': ?variable,
          };

          final plain = await start(args);

          expect(plain.code, 0, reason: plain.output);
          expect(shellPayload(), isNot(contains(chromeSwitch)));
          expect(
            await mutedSeenByFlutter(<String, String>{'DOWEL_MUTED': '1'}),
            'unset',
          );
          expect((await StateFile.read())!['sound'], isTrue);

          spawned.clear();
          await StateFile.delete();
          final cdp = await start(<String>[...args, '--cdp-port=9222']);

          expect(cdp.code, 0, reason: cdp.output);
          expect(chromeArgs(), isNot(contains(chromeSwitch)));
        });
      }

      test('--no-sound beats DOWEL_SOUND=1', () async {
        StartCommand.startEnvironment = <String, String>{'DOWEL_SOUND': '1'};

        final result = await start(<String>['--no-sound', '--cdp-port=9222']);

        expect(result.code, 0, reason: result.output);
        expect(chromeArgs(), contains(chromeSwitch));
        expect((await StateFile.read())!['sound'], isFalse);
      });
    });

    group('start slots', () {
      late Duration defaultWait;

      setUp(() {
        defaultWait = StartCommand.queueWait;
        StartCommand.startEnvironment = <String, String>{
          'DOWEL_START_SLOTS': '1',
        };
      });

      tearDown(() {
        StartCommand.queueWait = defaultWait;
        StartCommand.startIsAlive = processAlive;
      });

      /// Holds the first slot from another process until it is killed.
      Future<Process> holdSlotElsewhere() async {
        Directory(StateFile.homeDir).createSync(recursive: true);
        final File script = File('${tempHome.path}/holder.dart')
          ..writeAsStringSync(_slotHolderSource);
        final Process holder = await Process.start(
          Platform.resolvedExecutable,
          <String>[script.path, '${StateFile.homeDir}/start-slot-0.lock'],
        );
        addTearDown(() => holder.kill(ProcessSignal.sigkill));
        final String line = await holder.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        expect(line, 'locked');
        return holder;
      }

      Future<bool> slotIsFree() async {
        final StartLock? slot = await StartLock.tryAcquireSlot(1);
        await slot?.release();
        return slot != null;
      }

      test('waits five minutes by default', () {
        expect(StartCommand.queueWait, const Duration(minutes: 5));
      });

      for (final Map<String, String> environment in <Map<String, String>>[
        <String, String>{},
        <String, String>{'DOWEL_START_SLOTS': ''},
      ]) {
        test('with $environment nothing queues', () async {
          StartCommand.startEnvironment = environment;
          StartCommand.queueWait = Duration.zero;
          final StartLock? held = await StartLock.tryAcquireSlot(1);
          addTearDown(held!.release);

          final result = await start(<String>['--device=macos']);

          expect(result.code, 0, reason: result.output);
          expect(result.output, isNot(contains('DOWEL_START_SLOTS')));
        });
      }

      for (final String value in <String>['0', '-1', 'two', '1.5', '0x2']) {
        test('DOWEL_START_SLOTS=$value exits 1 and touches nothing', () async {
          StartCommand.startEnvironment = <String, String>{
            'DOWEL_START_SLOTS': value,
          };

          final result = await start(<String>['--device=macos']);

          expect(result.code, 1);
          expect(result.output, contains('"$value"'));
          expect(result.output, contains('DOWEL_START_SLOTS=2'));
          expect(spawned, isEmpty);
          expect(tempHome.listSync(), isEmpty);
        });
      }

      test('waits while another process holds the slot, then starts with a '
          'warning, and the wait does not count against --timeout', () async {
        await holdSlotElsewhere();
        StartCommand.queueWait = const Duration(milliseconds: 1500);
        StartCommand.cdpVmServiceScraper = null;
        final launch = StartCommand.cdpProcessStarter;
        final waited = Stopwatch()..start();
        Duration? spawnedAfter;
        StartCommand.cdpProcessStarter =
            (
              String executable,
              List<String> arguments, {
              String? workingDirectory,
              ProcessStartMode? mode,
            }) async {
              spawnedAfter = waited.elapsed;
              File('${File(StateFile.path).parent.path}/flutter-dev.log')
                  .writeAsStringSync(
                    'Debug service listening on ws://127.0.0.1:8181/abc/ws\n',
                  );
              return launch(executable, arguments);
            };

        final result = await start(<String>['--device=macos', '--timeout=1']);

        expect(result.code, 0, reason: result.output);
        expect(
          spawnedAfter,
          greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
        );
        expect(count(result.output, 'Waiting'), 1);
        expect(count(result.output, 'without a slot'), 1);
      });

      test('starts without a warning once the holder is gone', () async {
        final Process holder = await holdSlotElsewhere();
        StartCommand.queueWait = const Duration(minutes: 1);

        final starting = start(<String>['--device=macos']);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(spawned, isEmpty);
        holder.kill(ProcessSignal.sigkill);
        final result = await starting;

        expect(result.code, 0, reason: result.output);
        expect(count(result.output, 'Waiting'), 1);
        expect(result.output, isNot(contains('without a slot')));
      });

      test('with no wait allowed a queued start exits 75 and leaves nothing '
          'behind', () async {
        StartCommand.queueWait = Duration.zero;
        final StartLock? held = await StartLock.tryAcquireSlot(1);

        final queued = await start(<String>['--cdp-port=9222']);

        expect(queued.code, DowelCommand.exitTryAgain);
        expect(queued.output, contains('queued'));
        expect(queued.output, contains('call'));
        expect(queued.output, contains('Nothing was started'));
        expect(spawned, isEmpty);
        expect(File(StateFile.path).existsSync(), isFalse);

        await held!.release();
        final again = await start(<String>['--cdp-port=9222']);
        expect(again.code, 0, reason: again.output);
      });

      test('a start the session guard refuses never queues', () async {
        StartCommand.queueWait = const Duration(minutes: 1);
        final StartLock? held = await StartLock.tryAcquireSlot(1);
        addTearDown(held!.release);
        await StateFile.write(<String, dynamic>{'pid': 4242});
        StartCommand.startIsAlive = (int pid) => pid == 4242;

        final result = await start(<String>['--device=macos']);

        expect(result.code, 1);
        expect(result.output, contains('already has a running app'));
        expect(result.output, isNot(contains('Waiting')));
      });

      test('a second start of the same project is told the first may be '
          'queued', () async {
        StartCommand.queueWait = const Duration(minutes: 1);
        final StartLock? held = await StartLock.tryAcquireSlot(1);
        final first = start(<String>['--device=macos']);
        await Future<void>.delayed(const Duration(milliseconds: 100));

        final second = await start(<String>['--device=macos']);
        await held!.release();

        expect(second.code, DowelCommand.exitTryAgain);
        expect(second.output, contains('waiting for a start slot'));
        expect((await first).code, 0);
      });

      for (final (String label, List<String> args) in <(String, List<String>)>[
        ('plain', <String>['--device=macos']),
        ('CDP', <String>['--cdp-port=9222']),
      ]) {
        test('a $label start holds the slot from its first process until it '
            'returns', () async {
          final List<bool> free = <bool>[];
          final run = StartCommand.cdpProcessRunner;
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
              }) async {
                free.add(await slotIsFree());
                return run(executable, arguments);
              };
          final launch = StartCommand.cdpProcessStarter;
          StartCommand.cdpProcessStarter =
              (
                String executable,
                List<String> arguments, {
                String? workingDirectory,
                ProcessStartMode? mode,
              }) async {
                free.add(await slotIsFree());
                return launch(executable, arguments);
              };
          StartCommand.cdpVmServiceScraper = (_) async {
            free.add(await slotIsFree());
            return 'ws://127.0.0.1:8181/abc/ws';
          };

          final result = await start(args);

          expect(result.code, 0, reason: result.output);
          expect(free, isNotEmpty);
          expect(free, everyElement(isFalse));
          expect(await slotIsFree(), isTrue);
        });
      }

      test('a start that fails, times out or throws gives the slot '
          'back', () async {
        StartCommand.cdpChromeProber = (_, _) async =>
            throw StateError('no Chrome');
        expect((await start(<String>['--cdp-port=9222'])).code, 1);
        expect(await slotIsFree(), isTrue, reason: 'after a failed start');

        StartCommand.startIsAlive = (_) => true;
        StartCommand.cdpVmServiceScraper = (_) async =>
            throw TimeoutException('late');
        expect(
          (await start(<String>['--device=macos'])).code,
          DowelCommand.exitTryAgain,
        );
        expect(await slotIsFree(), isTrue, reason: 'after a timeout');

        await StateFile.delete();
        StartCommand.cdpFifoMaker = (_) async => throw StateError('no FIFO');
        await expectLater(
          start(<String>['--device=macos']),
          throwsA(isA<StateError>()),
        );
        expect(await slotIsFree(), isTrue, reason: 'after a throw');
      });
    });

    group('reuse', () {
      late Directory project;
      late Duration defaultWait;

      const List<String> restarted = <String>[
        'Performing hot restart...',
        'Restarted application in 12ms.',
        'ready',
      ];

      String pathOf(String name) => p.join(project.path, name);

      /// Writes [name] with an age no comparison with a start can reach.
      File writeOld(String name, [String content = '']) => File(pathOf(name))
        ..createSync(recursive: true)
        ..writeAsStringSync(content)
        ..setLastModifiedSync(
          DateTime.now().subtract(const Duration(hours: 1)),
        );

      /// An edit made well after the app came up.
      void touch(String name) => File(pathOf(name))
        ..createSync(recursive: true)
        ..setLastModifiedSync(DateTime.now().add(const Duration(seconds: 2)));

      File sessionFile(String name) =>
          File('${File(StateFile.path).parent.path}/$name');

      Map<String, dynamic> record() =>
          jsonDecode(File(StateFile.path).readAsStringSync())
              as Map<String, dynamic>;

      void rewriteRecord(void Function(Map<String, dynamic> state) change) {
        final Map<String, dynamic> state = record();
        change(state);
        File(StateFile.path).writeAsStringSync(jsonEncode(state));
      }

      String sentKeys() => sessionFile('flutter-dev.fifo').readAsStringSync();

      /// Runs `start` with [args] in the fixture project.
      Future<({int code, String output})> startIn(List<String> args) =>
          IOOverrides.runZoned(
            () => start(args),
            getCurrentDirectory: () => project,
          );

      Future<void> startApp(List<String> args) async {
        final result = await startIn(args);
        expect(result.code, 0, reason: result.output);
        spawned.clear();
      }

      /// Runs `start --reuse` while a fake `flutter run` answers its `R`.
      Future<({int code, String output})> reuse(
        List<String> args, {
        List<String> answer = restarted,
        void Function()? onKey,
      }) async {
        bool done = false;
        final Future<void> flutter = () async {
          while (!done && !sentKeys().contains('R')) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          if (done) return;
          onKey?.call();
          sessionFile(
            'flutter-dev.log',
          ).writeAsStringSync('${answer.join('\n')}\n', mode: FileMode.append);
        }();
        final result = await startIn(<String>['--reuse', ...args])
            .whenComplete(() => done = true);
        await flutter;
        return result;
      }

      /// [result] refused, for each of [reasons], and the app was not touched.
      void expectRefused(
        ({int code, String output}) result,
        List<String> reasons,
      ) {
        expect(result.code, 1, reason: result.output);
        expect(
          result.output,
          allOf(<Matcher>[
            contains('dowel restart'),
            for (final String reason in reasons) contains(reason),
          ]),
        );
        expect(sentKeys(), isEmpty);
        expect(spawned, isEmpty);
        expect(record()['pid'], 4242);
      }

      setUp(() {
        project = Directory('${tempHome.path}/project')..createSync();
        writeOld('pubspec.yaml', 'name: app\n');
        writeOld('pubspec.lock');
        writeOld('config/dev.json', '{}');
        writeOld('macos/Runner/AppDelegate.swift');
        writeOld('macos/Runner.xcodeproj/project.pbxproj');
        writeOld('macos/Podfile.lock');
        writeOld('ios/Runner/AppDelegate.swift');
        writeOld('android/app/build.gradle.kts');
        writeOld('web/index.html');
        StateFile.debugProjectRootOverride = project.path;
        StartCommand.startIsAlive = (_) => true;
        FlutterKeystroke.isAlive = (_) => true;
        FlutterKeystroke.pollInterval = const Duration(milliseconds: 5);
        defaultWait = StartCommand.queueWait;
      });

      tearDown(() {
        StartCommand.startIsAlive = processAlive;
        StartCommand.queueWait = defaultWait;
        FlutterKeystroke.isAlive = processAlive;
        FlutterKeystroke.pollInterval = const Duration(milliseconds: 100);
        FlutterKeystroke.timeout = const Duration(seconds: 40);
      });

      test('without a session it starts normally', () async {
        final result = await startIn(<String>['--reuse', '--device=macos']);

        expect(result.code, 0, reason: result.output);
        expect(result.output, isNot(contains('reused')));
        expect(spawned, hasLength(1));
      });

      test('a dead session is cleared and started normally', () async {
        await startApp(<String>['--device=macos']);
        StartCommand.startIsAlive = (_) => false;
        StopCommand.stopKillFunction = (_, _) => false;
        addTearDown(() => StopCommand.stopKillFunction = Process.killPid);

        final result = await startIn(<String>['--reuse', '--device=macos']);

        expect(result.code, 0, reason: result.output);
        expect(result.output, isNot(contains('reused')));
        expect(spawned, hasLength(1));
      });

      test('hot restarts an unchanged session, prints the lines of a start '
          'and points the shared pointer back at it', () async {
        await startApp(<String>['--device=macos']);
        final Map<String, dynamic> before = record();
        final File pointer = File(StateFile.legacyPointerPath)
          ..writeAsStringSync('{"projectRoot":"/another/project"}');

        final result = await reuse(<String>['--device=macos']);

        expect(result.code, 0, reason: result.output);
        expect(sentKeys(), 'R\n');
        expect(spawned, isEmpty);
        expect(
          result.output,
          allOf(
            contains('flutter run pid=4242'),
            contains('vmServiceUri=ws://127.0.0.1:8181/abc/ws'),
            contains('state=${StateFile.path}'),
            contains('log=${sessionFile('flutter-dev.log').path}'),
            contains('reused'),
          ),
        );
        expect(record(), before);
        expect(jsonDecode(pointer.readAsStringSync()), before);
      });

      test('a Chrome session names its Chrome again, and its static label is '
          'no profile build', () async {
        const List<String> args = <String>[
          '--cdp-port=9222',
          '--profile-static',
        ];
        await startApp(args);

        final result = await reuse(args);

        expect(result.code, 0, reason: result.output);
        expect(result.output, contains('chrome pid=7777 (cdpPort=9222)'));
        expect(result.output, contains('reused'));
      });

      for (final (List<String> first, List<String> second, List<String> names)
          in <(List<String>, List<String>, List<String>)>[
            (
              <String>[],
              <String>['--device=macos'],
              <String>['device', 'chrome', 'macos'],
            ),
            (
              <String>[],
              <String>['--port=3200'],
              <String>['--port', '3100', '3200'],
            ),
            (
              <String>[],
              <String>['--vm-service-port=8200'],
              <String>['vm-service-port', '8181', '8200'],
            ),
            (
              <String>['--cdp-port=9222'],
              <String>[],
              <String>['cdp-port', '9222', 'none'],
            ),
            (
              <String>[],
              <String>['--profile-static'],
              <String>['profile-static', 'debug', 'static'],
            ),
            (
              <String>[],
              <String>['--dds'],
              <String>['dds', 'false', 'true', 'dowel stop'],
            ),
            (<String>['--dds'], <String>[], <String>['dds', 'false', 'true']),
            (
              <String>['--cdp-port=9222', '--dds'],
              <String>['--cdp-port=9222'],
              <String>['dds', 'false', 'true'],
            ),
            (
              <String>['--cdp-port=9222'],
              <String>['--cdp-port=9222', '--headless'],
              <String>['headless', 'false', 'true'],
            ),
            (
              <String>['--device=macos', '--background'],
              <String>['--device=macos'],
              <String>['background', 'false', 'true'],
            ),
            (
              <String>['--sound'],
              <String>[],
              <String>['--sound: requested false, the app runs with true'],
            ),
            (
              <String>[],
              <String>['--sound'],
              <String>['--sound: requested true, the app runs with false'],
            ),
            (
              <String>['--flutter-arg=--flavor=dev'],
              <String>[],
              <String>['flutter-arg', '--flavor=dev', '[]'],
            ),
            // The last define wins, so the order is part of the request.
            (
              <String>[
                '--flutter-arg=--dart-define=A=1',
                '--flutter-arg=--dart-define=A=2',
              ],
              <String>[
                '--flutter-arg=--dart-define=A=2',
                '--flutter-arg=--dart-define=A=1',
              ],
              <String>['flutter-arg'],
            ),
          ]) {
        test('refuses $second over an app started with $first', () async {
          await startApp(first);

          expectRefused(await reuse(second), names);
        });
      }

      test('compares what the environment turns on', () async {
        await startApp(<String>['--device=macos']);
        StartCommand.startEnvironment = <String, String>{
          'DOWEL_BACKGROUND': '1',
        };

        expectRefused(await reuse(<String>['--device=macos']), <String>[
          'background',
        ]);
      });

      for (final String key in <String>[
        'dds',
        'headless',
        'background',
        'readyAt',
        'startedAt',
      ]) {
        test('refuses a session that never recorded $key', () async {
          await startApp(<String>['--device=macos']);
          rewriteRecord((Map<String, dynamic> state) => state.remove(key));

          expectRefused(await reuse(<String>['--device=macos']), <String>[key]);
        });
      }

      // An older dowel recorded no `sound` and muted nothing.
      test('takes a session that never recorded sound as one with '
          'sound', () async {
        await startApp(<String>['--device=macos']);
        rewriteRecord((Map<String, dynamic> state) => state.remove('sound'));

        expectRefused(await reuse(<String>['--device=macos']), <String>[
          '--sound: requested false, the app runs with true',
        ]);
        final result = await reuse(<String>['--device=macos', '--sound']);
        expect(result.code, 0, reason: result.output);
      });

      test('refuses the session of another project', () async {
        await startApp(<String>['--device=macos']);
        rewriteRecord(
          (Map<String, dynamic> state) =>
              state['projectRoot'] = '/another/project',
        );

        expectRefused(await reuse(<String>['--device=macos']), <String>[
          '/another/project',
          project.path,
        ]);
      });

      for (final List<String> profile in <List<String>>[
        <String>['--device=macos', '--profile-static'],
        <String>['--device=macos', '--flutter-arg=--profile'],
      ]) {
        test('refuses the profile build of $profile', () async {
          await startApp(profile);

          expectRefused(await reuse(profile), <String>['profile build']);
        });
      }

      for (final String changed in <String>[
        'pubspec.yaml',
        'pubspec.lock',
        'pubspec_overrides.yaml',
        'macos/Runner/AppDelegate.swift',
        'macos/Runner.xcodeproj/project.pbxproj',
        'macos/Podfile.lock',
      ]) {
        test('refuses once $changed changed', () async {
          await startApp(<String>['--device=macos']);
          touch(changed);

          expectRefused(await reuse(<String>['--device=macos']), <String>[
            changed,
          ]);
        });
      }

      test('refuses when pubspec.lock is gone', () async {
        await startApp(<String>['--device=macos']);
        File(pathOf('pubspec.lock')).deleteSync();

        expectRefused(await reuse(<String>['--device=macos']), <String>[
          'pubspec.lock',
        ]);
      });

      test('refuses when a native source was deleted', () async {
        await startApp(<String>['--device=macos']);
        // Past the millisecond the times are compared in.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        File(pathOf('macos/Runner/AppDelegate.swift')).deleteSync();

        expectRefused(await reuse(<String>['--device=macos']), <String>[
          'macos/Runner',
        ]);
      });

      test('checks a pub workspace at its root, where the lock is', () async {
        writeOld('pubspec.yaml', 'name: app\nresolution: workspace\n');
        File(pathOf('pubspec.lock')).deleteSync();
        writeOld('../pubspec.yaml', 'name: root\n');
        writeOld('../pubspec.lock');
        await startApp(<String>['--device=macos']);

        final result = await reuse(<String>['--device=macos']);
        expect(result.code, 0, reason: result.output);

        sessionFile('flutter-dev.fifo').writeAsStringSync('');
        touch('../pubspec.lock');
        expectRefused(await reuse(<String>['--device=macos']), <String>[
          'pubspec.lock',
        ]);
      });

      for (final (String device, String source) in <(String, String)>[
        ('chrome', 'web/index.html'),
        (
          '50BAD9FA-1111-2222-3333-444455556666',
          'ios/Runner/AppDelegate.swift',
        ),
        (
          '50BAD9FA-1111-2222-3333-444455556666',
          'android/app/build.gradle.kts',
        ),
        ('R58N123ABC', 'android/app/build.gradle.kts'),
        // Flutter also takes the start of a device id or name.
        ('mac', 'macos/Runner/AppDelegate.swift'),
      ]) {
        test('checks $source for the device $device', () async {
          await startApp(<String>['--device=$device']);
          touch(source);

          expectRefused(await reuse(<String>['--device=$device']), <String>[
            source,
          ]);
        });
      }

      test('ignores other platforms, build output and generated '
          'files', () async {
        const List<String> generated = <String>[
          'macos/Flutter/GeneratedPluginRegistrant.swift',
          'macos/Flutter/ephemeral/Flutter-Generated.xcconfig',
          'macos/Pods/Manifest.lock',
          'macos/build/out.o',
          'macos/.gradle/cache.bin',
          'macos/Runner.xcodeproj/xcuserdata/me.plist',
        ];
        generated.forEach(writeOld);
        await startApp(<String>['--device=macos']);
        generated.forEach(touch);
        touch('ios/Runner/AppDelegate.swift');
        touch('lib/main.dart');

        final result = await reuse(<String>['--device=macos']);

        expect(result.code, 0, reason: result.output);
      });

      for (final List<String> define in <List<String>>[
        <String>['--flutter-arg=--dart-define-from-file=config/dev.json'],
        <String>[
          '--flutter-arg=--dart-define-from-file',
          '--flutter-arg=config/dev.json',
        ],
        <String>[
          '--flutter-arg=--dart-define-from-file=web/index.html,config/dev.json',
        ],
      ]) {
        test('refuses once the file of $define changed or is gone', () async {
          await startApp(define);
          final unchanged = await reuse(define);
          expect(unchanged.code, 0, reason: unchanged.output);
          sessionFile('flutter-dev.fifo').writeAsStringSync('');

          touch('config/dev.json');
          expectRefused(await reuse(define), <String>['config/dev.json']);

          File(pathOf('config/dev.json')).deleteSync();
          expectRefused(await reuse(define), <String>['config/dev.json']);
        });
      }

      test('what flutter run writes during the build does not refuse the '
          'reuse that follows', () async {
        // `pub get` touches an unchanged pubspec.lock when pubspec.yaml is
        // newer; CocoaPods and the project migrations write the others.
        StartCommand.cdpVmServiceScraper = (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          for (final String name in <String>[
            'pubspec.lock',
            'macos/Podfile.lock',
            'macos/Runner.xcodeproj/project.pbxproj',
            'macos/Pods/Manifest.lock',
          ]) {
            File(pathOf(name))
              ..createSync(recursive: true)
              ..writeAsStringSync('written by the build');
          }
          return 'ws://127.0.0.1:8181/abc/ws';
        };
        File(pathOf('pubspec.yaml')).setLastModifiedSync(DateTime.now());
        await startApp(<String>['--device=macos']);

        final result = await reuse(<String>['--device=macos']);

        expect(result.code, 0, reason: result.output);
      });

      for (final String edited in <String>[
        'pubspec.yaml',
        'macos/Runner/AppDelegate.swift',
        'config/dev.json',
      ]) {
        test('refuses when $edited was edited during the build', () async {
          const List<String> args = <String>[
            '--device=macos',
            '--flutter-arg=--dart-define-from-file=config/dev.json',
          ];
          StartCommand.cdpVmServiceScraper = (_) async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            File(pathOf(edited)).writeAsStringSync('edited');
            return 'ws://127.0.0.1:8181/abc/ws';
          };
          await startApp(args);

          expectRefused(await reuse(args), <String>[edited]);
        });
      }

      test('refuses a CDP session when web/index.html was edited during the '
          'build', () async {
        // Chrome starts after the build and moves `startedAt` with it.
        const List<String> args = <String>['--cdp-port=9222'];
        StartCommand.cdpWebServerReadyWaiter = (_, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          File(pathOf('web/index.html')).writeAsStringSync('edited');
          await Future<void>.delayed(const Duration(milliseconds: 20));
        };
        await startApp(args);

        expectRefused(await reuse(args), <String>['web/index.html']);
      });

      test('a failed hot restart exits 1 with the lines of Flutter', () async {
        await startApp(<String>['--device=macos']);

        final result = await reuse(
          <String>['--device=macos'],
          answer: <String>[
            'lib/main.dart:3:1: Error: Expected ;',
            'Restarted application in 12ms.',
            'Try again after fixing the above error(s).',
            'ready',
          ],
        );

        expect(result.code, 1);
        expect(result.output, contains('lib/main.dart:3:1: Error'));
        expect(result.output, contains('dowel restart'));
        expect(result.output, isNot(contains('vmServiceUri=')));
        expect(spawned, isEmpty);
      });

      test('a hot restart without a verdict exits 75 and says so', () async {
        await startApp(<String>['--device=macos']);
        FlutterKeystroke.timeout = const Duration(milliseconds: 300);

        final result = await reuse(
          <String>['--device=macos'],
          answer: <String>['Performing hot restart...'],
        );

        expect(result.code, DowelCommand.exitTryAgain);
        expect(result.output, contains('no verdict yet'));
        expect(result.output, isNot(contains('vmServiceUri=')));
      });

      test('a session without its FIFO exits 1', () async {
        await startApp(<String>['--device=macos']);
        sessionFile('flutter-dev.fifo').deleteSync();

        final result = await startIn(<String>['--reuse', '--device=macos']);

        expect(result.code, 1);
        expect(result.output, contains('dowel restart'));
      });

      test('a booting session answers 75', () async {
        await startApp(<String>['--device=macos']);
        rewriteRecord(
          (Map<String, dynamic> state) => state
            ..['booting'] = true
            ..['vmServiceUri'] = null
            ..remove('readyAt'),
        );

        final result = await reuse(<String>['--device=macos']);

        expect(result.code, DowelCommand.exitTryAgain);
        expect(sentKeys(), isEmpty);
      });

      test('takes no start slot', () async {
        await startApp(<String>['--device=macos']);
        StartCommand.startEnvironment = <String, String>{
          'DOWEL_START_SLOTS': '1',
        };
        StartCommand.queueWait = Duration.zero;
        final StartLock? held = await StartLock.tryAcquireSlot(1);
        addTearDown(held!.release);

        final result = await reuse(<String>['--device=macos']);

        expect(result.code, 0, reason: result.output);
      });

      test('does not write back a session that was stopped '
          'meanwhile', () async {
        await startApp(<String>['--device=macos']);

        final result = await reuse(<String>[
          '--device=macos',
        ], onKey: () => File(StateFile.path).deleteSync());

        expect(result.code, 1);
        expect(result.output, contains('dowel status'));
        expect(File(StateFile.path).existsSync(), isFalse);
      });

      test('a plain start still refuses and names --reuse', () async {
        await startApp(<String>['--device=macos']);

        final result = await startIn(<String>['--device=macos']);

        expect(result.code, 1);
        expect(result.output, contains('--reuse'));
        expect(sentKeys(), isEmpty);
      });
    });

    group('open script', () {
      /// Runs the script with [args] against a stand-in for `/usr/bin/open`
      /// and returns the arguments that one received, one per line.
      Future<List<String>> openedWith(List<String> args) async {
        final File recorder = File('${tempHome.path}/real open')
          ..writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$@"\nexit 7\n');
        final File script = File('${tempHome.path}/open')
          ..writeAsStringSync(StartCommand.openScript(openPath: recorder.path));
        await Process.run('chmod', <String>['755', recorder.path, script.path]);

        final ProcessResult result = await Process.run(script.path, args);

        expect(result.exitCode, 7, reason: 'the exit code is passed on');
        return const LineSplitter().convert(result.stdout as String);
      }

      test('adds -g to one .app argument only', () async {
        expect(await openedWith(<String>['X.app']), <String>['-g', 'X.app']);
        expect(await openedWith(<String>['/b/My App.app']), <String>[
          '-g',
          '/b/My App.app',
        ]);
        for (final List<String> untouched in <List<String>>[
          <String>['-a', 'Simulator'],
          <String>['-a', 'My App.app'],
          <String>['https://example.com/a?b=c d'],
          <String>['https://example.app'],
          <String>['X.app', 'Y.app'],
        ]) {
          expect(await openedWith(untouched), untouched);
        }
      });

      test('names the system open by absolute path, never by name', () {
        final List<String> commands = StartCommand.openScript()
            .split('\n')
            .where((String line) => line.contains('exec '))
            .toList();

        expect(commands, hasLength(2));
        expect(commands, everyElement(contains('exec /usr/bin/open ')));
      });
    });
  });
}

// Test helpers below.

/// A separate process that locks the file it is given and holds it until
/// killed.
const String _slotHolderSource = '''
import 'dart:io';

Future<void> main(List<String> args) async {
  final RandomAccessFile file = File(args.single).openSync(
    mode: FileMode.append,
  );
  file.lockSync();
  stdout.writeln('locked');
  await stdin.drain<void>();
  file.closeSync();
}
''';

Future<ProcessResult> Function(
  String,
  List<String>, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment,
  bool runInShell,
  Encoding? stdoutEncoding,
  Encoding? stderrEncoding,
})
_fakeProcessRunner({required String flutterVersionStdout}) {
  return (
    String exec,
    List<String> args, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    Encoding? stdoutEncoding,
    Encoding? stderrEncoding,
  }) async {
    if (exec == 'flutter' &&
        args.contains('--version') &&
        args.contains('--machine')) {
      return ProcessResult(0, 0, flutterVersionStdout, '');
    }
    if (exec == 'mkfifo') {
      // Allow mkfifo to run for real OR delegate; we delegate to real here.
      return Process.run(exec, args);
    }
    // No real process table: every `ps` probe of the failure-path reap
    // answers "no such process".
    if (exec == 'ps') return ProcessResult(0, 1, '', '');
    return ProcessResult(0, 0, '', '');
  };
}

class _NoopProcess implements Process {
  @override
  int get pid => 1;
  @override
  Future<int> get exitCode => Future<int>.value(0);
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();
  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();
  @override
  IOSink get stdin => throw UnimplementedError();
}

class _SpyProcess implements Process {
  _SpyProcess({required this.pid});
  @override
  final int pid;
  @override
  Future<int> get exitCode => Future<int>.value(0);
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();
  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();
  @override
  IOSink get stdin => throw UnimplementedError();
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
  Stream<List<int>> get stdout {
    final lines = 'HOLDER=$holderPid\nFLUTTER=$flutterPid\n';
    return Stream<List<int>>.fromIterable(<List<int>>[lines.codeUnits]);
  }

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  IOSink get stdin => throw UnimplementedError();
}
