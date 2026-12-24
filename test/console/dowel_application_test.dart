import 'dart:convert';
import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:dowel/src/console/dowel_version.dart';
import 'package:test/test.dart';

/// Run [body] capturing everything written to `stderr` and `stdout`, so the
/// dispatch path's user-facing output can be asserted in-process.
Future<({int code, String err, String out})> _captureDispatch(
  Future<int> Function() body,
) async {
  final err = _CapturingStdout();
  final out = _CapturingStdout();
  final code = await IOOverrides.runZoned(
    body,
    stderr: () => err,
    stdout: () => out,
  );
  return (code: code, err: err.buffer.toString(), out: out.buffer.toString());
}

void main() {
  group('DowelApplication.dispatch', () {
    test('empty args prints root help and exits 0', () async {
      final app = DowelApplication(registry: DowelRegistry());

      final code = await app.dispatch(<String>[]);

      expect(code, 0);
    });

    test('--help prints root help and exits 0', () async {
      final app = DowelApplication(registry: DowelRegistry());

      expect(await app.dispatch(<String>['--help']), 0);
      expect(await app.dispatch(<String>['-h']), 0);
    });

    test('--version prints version and exits 0', () async {
      final app = DowelApplication(registry: DowelRegistry());

      expect(await app.dispatch(<String>['--version']), 0);
      expect(await app.dispatch(<String>['-V']), 0);
    });

    test('unknown command exits 1', () async {
      final app = DowelApplication(registry: DowelRegistry());

      final code = await app.dispatch(<String>['no-such-command']);

      expect(code, 1);
    });

    test(
      'dispatches to a registered bare command and propagates exit code',
      () async {
        final registry = DowelRegistry();
        registry.register(_FixedExitCommand('exit-7', 7));
        final app = DowelApplication(registry: registry);

        final code = await app.dispatch(<String>['exit-7']);

        expect(code, 7);
      },
    );

    test(
      'unknown long flag errors clearly on stderr and exits non-zero',
      () async {
        final registry = DowelRegistry();
        registry.register(_OptionCommand());
        final app = DowelApplication(registry: registry);

        final result = await _captureDispatch(
          () => app.dispatch(<String>['has-option', '--unknown']),
        );

        expect(result.code, isNonZero);
        expect(result.err, contains('Unknown option: --unknown'));
      },
    );

    test(
      'unknown short flag errors clearly on stderr and exits non-zero',
      () async {
        final registry = DowelRegistry();
        registry.register(_OptionCommand());
        final app = DowelApplication(registry: registry);

        final result = await _captureDispatch(
          () => app.dispatch(<String>['has-option', '-x']),
        );

        expect(result.code, isNonZero);
        expect(result.err, contains('Unknown option: -x'));
      },
    );

    test('valid flag set parses unchanged and reaches handle', () async {
      final command = _OptionCommand();
      final registry = DowelRegistry();
      registry.register(command);
      final app = DowelApplication(registry: registry);

      final result = await _captureDispatch(
        () => app.dispatch(<String>['has-option', '--output', 'build/app']),
      );

      expect(result.code, 0);
      expect(command.capturedOutput, 'build/app');
      expect(result.err, isEmpty);
    });

    test('command --help still prints help and exits 0 unchanged', () async {
      final command = _OptionCommand();
      final registry = DowelRegistry();
      registry.register(command);
      final app = DowelApplication(registry: registry);

      final result = await _captureDispatch(
        () => app.dispatch(<String>['has-option', '--help']),
      );

      expect(result.code, 0);
      expect(command.handleCalls, 0);
      expect(result.err, isEmpty);
    });

    test(
      'genuine missing-required-value error keeps its original message',
      () async {
        final registry = DowelRegistry();
        registry.register(_OptionCommand());
        final app = DowelApplication(registry: registry);

        final result = await _captureDispatch(
          () => app.dispatch(<String>['has-option', '--output']),
        );

        expect(result.code, isNonZero);
        expect(result.err, contains('Missing argument for "--output"'));
        expect(result.err, isNot(contains('Unknown option')));
      },
    );

    test(
      'command --help (per-command) returns 0 without running handle',
      () async {
        final command = _RecordingCommand();
        final registry = DowelRegistry();
        registry.register(command);
        final app = DowelApplication(registry: registry);

        final code = await app.dispatch(<String>['recording', '--help']);

        expect(code, 0);
        expect(command.calls, 0);
      },
    );

    test('exception from handle returns exit 3', () async {
      final registry = DowelRegistry();
      registry.register(_ThrowingCommand());
      final app = DowelApplication(registry: registry);

      final code = await app.dispatch(<String>['throws']);

      expect(code, 3);
    });

    test('connected-mode command without state.json returns 1', () async {
      StateFile.debugHomeOverride =
          '/tmp/dowel_app_test_${DateTime.now().microsecondsSinceEpoch}';
      addTearDown(() => StateFile.debugHomeOverride = null);

      final registry = DowelRegistry();
      registry.register(_ConnectedCommand());
      final app = DowelApplication(registry: registry);

      final code = await app.dispatch(<String>['connected']);

      expect(code, 1);
    });

    test('default version is the package version', () {
      final app = DowelApplication(registry: DowelRegistry());

      expect(app.version, dowelVersion);
    });

    test('custom version is honored', () {
      final app = DowelApplication(registry: DowelRegistry(), version: '9.9.9');

      expect(app.version, '9.9.9');
    });

    test('dispatch threads its registry into the context', () async {
      final registry = DowelRegistry();
      final capturingCommand = _RegistryCapturingCommand();
      registry.register(capturingCommand);
      final app = DowelApplication(registry: registry);

      await app.dispatch(<String>['capture-registry']);

      expect(capturingCommand.capturedRegistry, same(registry));
    });

    test(
      'a connected command refuses a foreign session before dialling',
      () async {
        // The guard has to fire BEFORE the VM Service connect: reaching the
        // socket first means the command succeeds against the wrong app, which
        // is the failure that once produced a screenshot of another product.
        final Directory tempHome = Directory.systemTemp.createTempSync(
          'dowel_app_own_',
        );
        final Directory sibling = Directory.systemTemp.createTempSync(
          'dowel_app_sibling_',
        );
        addTearDown(() {
          StateFile.debugHomeOverride = null;
          tempHome.deleteSync(recursive: true);
          sibling.deleteSync(recursive: true);
        });
        StateFile.debugHomeOverride = tempHome.path;

        final Directory stateDir = Directory('${tempHome.path}/.dowel');
        stateDir.createSync(recursive: true);
        File('${stateDir.path}/state.json').writeAsStringSync(
          jsonEncode(<String, dynamic>{
            'pid': 4242,
            'projectRoot': sibling.path,
            // A URI that would hang or throw if the guard let it through.
            'vmServiceUri': 'ws://127.0.0.1:1/ws',
          }),
        );

        final registry = DowelRegistry();
        registry.register(_ConnectedCommand());
        final app = DowelApplication(registry: registry);

        final code = await app.dispatch(<String>['connected']);

        expect(code, 1);
      },
    );

    test('a booting session recovers its URI from the session log', () async {
      // The field case: the MCP client killed `dowel_start` at 60s while an
      // iOS build was still compiling, so the app came up and the URI landed
      // in the log after the process that would have recorded it was gone.
      // The next command reads it back instead of the operator hand-writing
      // the file.
      final Directory tempHome = Directory.systemTemp.createTempSync(
        'dowel_recover_',
      );
      addTearDown(() {
        StateFile.debugHomeOverride = null;
        StateFile.debugProjectRootOverride = null;
        tempHome.deleteSync(recursive: true);
      });
      StateFile.debugHomeOverride = tempHome.path;
      StateFile.debugProjectRootOverride = Directory.current.path;

      await StateFile.write(<String, dynamic>{
        'pid': 4242,
        'stdinPipe': '/tmp/x.fifo',
        'vmServiceUri': null,
        'booting': true,
        'projectRoot': Directory.current.path,
      });
      File('${File(StateFile.path).parent.path}/flutter-dev.log')
          .writeAsStringSync(
            'Launching lib/main.dart on iPhone in debug mode...\n'
            'A Dart VM Service on iPhone is available at: '
            'http://127.0.0.1:8183/AbC=/\n',
          );

      final registry = DowelRegistry();
      registry.register(_ConnectedCommand());
      final app = DowelApplication(registry: registry);
      await app.dispatch(<String>['connected']);

      final Map<String, dynamic>? healed = await StateFile.read();
      expect(healed!['vmServiceUri'], equals('ws://127.0.0.1:8183/AbC=/ws'));
      expect(
        healed.containsKey('booting'),
        isFalse,
        reason: 'the record is complete now',
      );
    });

    group('a connected command against a booting session with no URI', () {
      late Directory tempHome;

      setUp(() {
        tempHome = Directory.systemTemp.createTempSync('dowel_booting_');
        StateFile.debugHomeOverride = tempHome.path;
        StateFile.debugProjectRootOverride = Directory.current.path;
      });

      tearDown(() {
        StateFile.debugHomeOverride = null;
        StateFile.debugProjectRootOverride = null;
        tempHome.deleteSync(recursive: true);
      });

      Future<({int code, String err, String out})> dispatchWithPid(
        int appPid,
      ) async {
        await StateFile.write(<String, dynamic>{
          'pid': appPid,
          'vmServiceUri': null,
          'booting': true,
          'projectRoot': Directory.current.path,
        });
        final registry = DowelRegistry()..register(_ConnectedCommand());
        final app = DowelApplication(registry: registry);
        return _captureDispatch(() => app.dispatch(<String>['connected']));
      }

      test('exits 75 while the app is still building', () async {
        // `start` exits 75 on a cold build and tells the caller to retry a
        // connected command; the retry has to answer in the same terms.
        final result = await dispatchWithPid(pid);

        expect(result.code, 75);
        expect(result.err, contains('has no vmServiceUri yet'));
        expect(result.err, contains('dowel status'));
        expect(
          result.err,
          isNot(contains('dowel start')),
          reason: 'a second start is refused while the first one builds',
        );
      });

      test('exits 1 when the recorded app is gone', () async {
        final result = await dispatchWithPid(999999);

        expect(result.code, 1);
        expect(result.err, contains('is gone'));
        expect(result.err, contains('dowel start'));
      });
    });

    group('a connected command calling an extension', () {
      late Directory tempHome;
      late HttpServer server;

      // Answers `getVM` with one isolate and every other call with
      // [errorCode], which is what a running app does when the extension the
      // command calls has not been registered.
      Future<void> serveVm(int errorCode) async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.transform(WebSocketTransformer()).listen((WebSocket socket) {
          socket.listen((dynamic raw) {
            final Map<String, dynamic> request =
                jsonDecode(raw as String) as Map<String, dynamic>;
            socket.add(
              jsonEncode(<String, dynamic>{
                'jsonrpc': '2.0',
                'id': request['id'],
                if (request['method'] == 'getVM')
                  'result': <String, dynamic>{
                    'type': 'VM',
                    'isolates': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'type': '@Isolate',
                        'id': 'isolates/1',
                        'name': 'main',
                        'number': '1',
                      },
                    ],
                  }
                else
                  'error': <String, dynamic>{
                    'code': errorCode,
                    'message': 'Method not found',
                    'data': <String, dynamic>{},
                  },
              }),
            );
          });
        });
        await StateFile.write(<String, dynamic>{
          'pid': 4242,
          'vmServiceUri': 'ws://127.0.0.1:${server.port}/ws',
          'projectRoot': Directory.current.path,
        });
      }

      setUp(() {
        tempHome = Directory.systemTemp.createTempSync('dowel_ext_');
        StateFile.debugHomeOverride = tempHome.path;
        StateFile.debugProjectRootOverride = Directory.current.path;
      });

      tearDown(() async {
        StateFile.debugHomeOverride = null;
        StateFile.debugProjectRootOverride = null;
        await server.close(force: true);
        tempHome.deleteSync(recursive: true);
      });

      test(
        'reports an unregistered extension in one line and exits 75',
        () async {
          // The field case: a connected command run while the app is still
          // booting, before it registered its extension, printed the raw
          // `(-32601) Method not found` RPC error and a vm_service stack.
          await serveVm(-32601);
          final registry = DowelRegistry()..register(_ExtensionCommand());
          final app = DowelApplication(registry: registry);

          final result = await _captureDispatch(
            () => app.dispatch(<String>['player:state']),
          );

          expect(result.code, 75);
          expect(
            result.err,
            contains(
              'ext.watchools.player is not registered in the running app yet',
            ),
          );
          expect(result.err, isNot(contains('#0')), reason: 'no stack trace');
          expect(result.err.trim().split('\n'), hasLength(1));
        },
      );

      test(
        'keeps any other RPC error on the unexpected-failure path',
        () async {
          await serveVm(-32000);
          final registry = DowelRegistry()..register(_ExtensionCommand());
          final app = DowelApplication(registry: registry);

          final result = await _captureDispatch(
            () => app.dispatch(<String>['player:state']),
          );

          expect(result.code, 3);
          expect(result.err, contains('Connected command player:state failed'));
        },
      );
    });
  });
}

class _ExtensionCommand extends DowelCommand {
  @override
  String get name => 'player:state';

  @override
  String get description => 'calls an app-registered extension';

  @override
  CommandBoot get boot => CommandBoot.connected;

  @override
  Future<int> handle(DowelContext ctx) async {
    await ctx.callExtension<Object?>('ext.watchools.player');
    return 0;
  }
}

class _FixedExitCommand extends DowelCommand {
  _FixedExitCommand(this._name, this._exit);
  final String _name;
  final int _exit;

  @override
  String get name => _name;

  @override
  String get description => 'fixed exit';

  @override
  CommandBoot get boot => CommandBoot.none;

  @override
  Future<int> handle(DowelContext ctx) async => _exit;
}

class _OptionCommand extends DowelCommand {
  int handleCalls = 0;
  String? capturedOutput;

  @override
  String get name => 'has-option';

  @override
  String get description => 'declares a single --output option';

  @override
  CommandBoot get boot => CommandBoot.none;

  @override
  void configure(ArgParser parser) {
    parser.addOption('output', abbr: 'o', help: 'Output path');
  }

  @override
  Future<int> handle(DowelContext ctx) async {
    handleCalls++;
    capturedOutput = ctx.input.option('output') as String?;
    return 0;
  }
}

class _RecordingCommand extends DowelCommand {
  int calls = 0;

  @override
  String get name => 'recording';

  @override
  String get description => 'records handle calls';

  @override
  CommandBoot get boot => CommandBoot.none;

  @override
  Future<int> handle(DowelContext ctx) async {
    calls++;
    return 0;
  }
}

class _ThrowingCommand extends DowelCommand {
  @override
  String get name => 'throws';

  @override
  String get description => 'always throws';

  @override
  CommandBoot get boot => CommandBoot.none;

  @override
  Future<int> handle(DowelContext ctx) async => throw StateError('boom');
}

class _ConnectedCommand extends DowelCommand {
  @override
  String get name => 'connected';

  @override
  String get description => 'requires a connected context';

  @override
  CommandBoot get boot => CommandBoot.connected;

  @override
  Future<int> handle(DowelContext ctx) async => 0;
}

class _RegistryCapturingCommand extends DowelCommand {
  DowelRegistry? capturedRegistry;

  @override
  String get name => 'capture-registry';

  @override
  String get description => 'captures ctx.registry for assertion';

  @override
  CommandBoot get boot => CommandBoot.none;

  @override
  Future<int> handle(DowelContext ctx) async {
    capturedRegistry = ctx.registry;
    return 0;
  }
}

/// File-private [Stdout] fake that buffers writes for assertion. Used via
/// [IOOverrides.runZoned] to capture the dispatch path's stderr/stdout output
/// for both the [stdout:] and [stderr:] override slots (both slots accept a
/// [Stdout] factory in Dart's IO model).
class _CapturingStdout implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  Encoding encoding = systemEncoding;

  @override
  String lineTerminator = '\n';

  // --- StringSink writes (buffered for assertion) ---

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  void writeAll(Iterable<dynamic> objects, [String sep = '']) =>
      buffer.writeAll(objects, sep);

  @override
  void writeCharCode(int charCode) => buffer.writeCharCode(charCode);

  // --- StreamSink<List<int>> (bytes, decoded and buffered) ---

  @override
  void add(List<int> data) => buffer.write(encoding.decode(data));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> flush() => Future<void>.value();

  @override
  Future<void> get done => Future<void>.value();

  @override
  Future<void> close() => Future<void>.value();

  // --- Stdout terminal-query members (no-op in tests) ---

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  int get terminalColumns => 80;

  @override
  int get terminalLines => 24;

  @override
  IOSink get nonBlocking => this;
}
