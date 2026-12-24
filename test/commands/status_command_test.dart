import 'dart:convert';
import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:dowel/src/commands/status_command.dart';
import 'package:test/test.dart';

void main() {
  group('StatusCommand', () {
    late Directory tempHome;

    setUp(() {
      tempHome = Directory.systemTemp.createTempSync('dowel_status_');
      StateFile.debugHomeOverride = tempHome.path;
    });

    tearDown(() async {
      StateFile.debugHomeOverride = null;
      if (tempHome.existsSync()) {
        await tempHome.delete(recursive: true);
      }
    });

    test('metadata: name=status, boot=none', () {
      final command = StatusCommand();

      expect(command.name, 'status');
      expect(command.boot, CommandBoot.none);
      expect(command.description, isNotEmpty);
    });

    test('emits {"running":false} when no state file', () async {
      final command = StatusCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 0);
      final decoded = jsonDecode(output.content.trim()) as Map<String, dynamic>;
      expect(decoded['running'], isFalse);
    });

    test('emits full JSON record when state file present', () async {
      await StateFile.write(<String, dynamic>{
        'pid': 999999,
        'vmServiceUri': 'ws://127.0.0.1:8181/abc/ws',
        'webPort': 3100,
        'startedAt': '2026-05-17T12:00:00Z',
        'device': 'chrome',
      });
      final command = StatusCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 0);
      final decoded = jsonDecode(output.content.trim()) as Map<String, dynamic>;
      expect(decoded['running'], isTrue);
      expect(decoded['pid'], 999999);
      expect(decoded['vmServiceUri'], 'ws://127.0.0.1:8181/abc/ws');
      expect(decoded['webPort'], 3100);
      expect(decoded['device'], 'chrome');
      // alive is bool — pid likely not running, so false (but never null).
      expect(decoded['alive'], isA<bool>());
    });

    test('handles null pid in state without crashing', () async {
      await StateFile.write(<String, dynamic>{
        'vmServiceUri': 'ws://127.0.0.1:8181/abc/ws',
        'webPort': 3100,
        'startedAt': '2026-05-17T12:00:00Z',
        'device': 'chrome',
      });
      final command = StatusCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      final code = await command.handle(ctx);

      expect(code, 0);
      final decoded = jsonDecode(output.content.trim()) as Map<String, dynamic>;
      expect(decoded['running'], isTrue);
      expect(decoded['pid'], isNull);
      expect(decoded['alive'], isFalse);
    });

    test('reports alive=true for the current process pid', () async {
      await StateFile.write(<String, dynamic>{
        'pid': pid,
        'vmServiceUri': 'ws://127.0.0.1:8181/abc/ws',
      });
      final command = StatusCommand();
      final output = BufferedOutput();
      final ctx = DowelContext.bare(MapInput(const {}), output);

      await command.handle(ctx);

      final decoded = jsonDecode(output.content.trim()) as Map<String, dynamic>;
      expect(decoded['alive'], isTrue);
    });

    test('marks a session that belongs to another project', () async {
      // status reads rather than acts, so it reports a foreign session
      // instead of refusing it. It must not report one as THIS project's:
      // an agent reading `running: true` from a checkout with nothing up
      // would conclude its own app is live.
      final Directory sibling = Directory.systemTemp.createTempSync(
        'dowel_status_sibling_',
      );
      addTearDown(() => sibling.deleteSync(recursive: true));

      final Directory dir = Directory('${tempHome.path}/.dowel');
      dir.createSync(recursive: true);
      File('${dir.path}/state.json').writeAsStringSync(
        jsonEncode(<String, dynamic>{'pid': 4242, 'projectRoot': sibling.path}),
      );

      final output = BufferedOutput();
      await StatusCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );

      expect(output.content, contains('"ownedByThisProject":false'));
      expect(output.content, contains('another project'));
    });

    test('marks a session that belongs to this project', () async {
      final Directory dir = Directory('${tempHome.path}/.dowel');
      dir.createSync(recursive: true);
      File('${dir.path}/state.json').writeAsStringSync(
        jsonEncode(<String, dynamic>{
          'pid': 4242,
          'projectRoot': Directory.current.path,
        }),
      );

      final output = BufferedOutput();
      await StatusCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );

      expect(output.content, contains('"ownedByThisProject":true'));
      expect(output.content, isNot(contains('another project')));
    });

    test('an unfinished start is reported as such, not as healthy', () async {
      // The reported symptom chain started here: the operator read `status`
      // and it said `running: false` about an app that was serving. It now
      // says running, and says what is missing.
      final Directory tempHome = Directory.systemTemp.createTempSync(
        'dowel_status_booting_',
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

      final output = BufferedOutput();
      final int code = await StatusCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );

      expect(code, 0);
      expect(output.content, contains('"running":true'));
      expect(output.content, contains('"booting":true'));
      expect(output.content, contains('did not finish recording'));
    });

    test('points at `dowel start` once a booting app is gone', () async {
      await StateFile.write(<String, dynamic>{
        'pid': 99999999,
        'vmServiceUri': null,
        'booting': true,
        'projectRoot': Directory.current.path,
      });

      final output = BufferedOutput();
      await StatusCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );

      expect(output.content, contains('is gone'));
      expect(output.content, contains('dowel start'));
    });

    for (final (String label, int? cdpPort, int starterPid, bool cutShort)
        in <(String, int?, int, bool)>[
          ('a CDP start whose starter is gone', 9222, 99999999, true),
          ('a CDP start that still runs', 9222, pid, false),
          ('a native start whose starter is gone', null, 99999999, false),
        ]) {
      test('tells whether waiting helps after $label', () async {
        await StateFile.write(<String, dynamic>{
          'pid': pid,
          'vmServiceUri': null,
          'booting': true,
          'cdpPort': cdpPort,
          'starterPid': starterPid,
          'startedAt': DateTime.now().toUtc().toIso8601String(),
          'projectRoot': Directory.current.path,
        });

        final output = BufferedOutput();
        await StatusCommand().handle(
          DowelContext.bare(MapInput(const {}), output),
        );

        expect(
          output.content,
          cutShort
              ? allOf(contains('cut short'), contains('dowel start'))
              : allOf(contains('dowel status'), isNot(contains('dowel start'))),
        );
      });
    }

    test('never advises a second start while the app is building', () async {
      await StateFile.write(<String, dynamic>{
        'pid': pid,
        'vmServiceUri': null,
        'booting': true,
        'projectRoot': Directory.current.path,
      });

      final output = BufferedOutput();
      await StatusCommand().handle(
        DowelContext.bare(MapInput(const {}), output),
      );

      expect(output.content, contains('did not finish recording'));
      expect(output.content, contains('dowel status'));
      expect(output.content, isNot(contains('dowel start')));
    });
  });
}
