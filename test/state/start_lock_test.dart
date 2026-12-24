import 'dart:convert';
import 'dart:io';

import 'package:dowel/src/state/start_lock.dart';
import 'package:dowel/src/state/state_file.dart';
import 'package:test/test.dart';

/// A separate process that takes the same OS lock and holds it until killed.
const String _holderSource = '''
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

/// A separate process that takes a start slot under the home directory it is
/// given, leaves a detached child behind, and holds the slot until killed.
const String _slotHolderSource = '''
import 'dart:io';

import 'package:dowel/src/state/start_lock.dart';
import 'package:dowel/src/state/state_file.dart';

Future<void> main(List<String> args) async {
  StateFile.debugHomeOverride = args.single;
  final StartLock? slot = await StartLock.tryAcquireSlot(1);
  final Process child = await Process.start(
    'sleep',
    <String>['120'],
    mode: ProcessStartMode.detached,
  );
  stdout.writeln('\${slot == null ? 'refused' : 'held'} \${child.pid}');
  await stdin.drain<void>();
  await slot?.release();
}
''';

void main() {
  group('StartLock', () {
    late Directory temp;
    late String sessionDir;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('dowel_start_lock_');
      sessionDir = '${temp.path}/session';
    });

    tearDown(() => temp.deleteSync(recursive: true));

    test('refuses a second holder in the same process until release', () async {
      // An fcntl lock never excludes its own process, and the MCP server runs
      // every `dowel_start` in one.
      final StartLock? first = await StartLock.tryAcquire(sessionDir);

      expect(first, isNotNull);
      expect(await StartLock.tryAcquire(sessionDir), isNull);

      await first!.release();
      final StartLock? next = await StartLock.tryAcquire(sessionDir);
      expect(next, isNotNull);
      await next!.release();
    });

    test('lets one of two simultaneous callers through', () async {
      final List<StartLock?> locks = await Future.wait(<Future<StartLock?>>[
        StartLock.tryAcquire(sessionDir),
        StartLock.tryAcquire(sessionDir),
      ]);

      expect(locks.nonNulls, hasLength(1));
      await locks.nonNulls.single.release();
    });

    test('sees one session behind a symbolic link', () async {
      Directory(sessionDir).createSync();
      final Link link = Link('${temp.path}/link')..createSync(sessionDir);
      final StartLock? first = await StartLock.tryAcquire(sessionDir);

      expect(await StartLock.tryAcquire(link.path), isNull);
      await first!.release();
    });

    test('a second release does not free a later holder', () async {
      final StartLock? first = await StartLock.tryAcquire(sessionDir);
      await first!.release();
      final StartLock? second = await StartLock.tryAcquire(sessionDir);

      await first.release();

      expect(await StartLock.tryAcquire(sessionDir), isNull);
      await second!.release();
    });

    test('sessions do not exclude each other', () async {
      final StartLock? one = await StartLock.tryAcquire('${temp.path}/one');
      final StartLock? two = await StartLock.tryAcquire('${temp.path}/two');

      expect(one, isNotNull);
      expect(two, isNotNull);
      await one!.release();
      await two!.release();
    });

    test('excludes another process, and a killed holder frees it', () async {
      Directory(sessionDir).createSync();
      final File script = File('${temp.path}/holder.dart')
        ..writeAsStringSync(_holderSource);
      final Process holder = await Process.start(
        Platform.resolvedExecutable,
        <String>[script.path, '$sessionDir/start.lock'],
      );
      addTearDown(() => holder.kill(ProcessSignal.sigkill));
      final String line = await holder.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      expect(line, 'locked');

      expect(await StartLock.tryAcquire(sessionDir), isNull);

      holder.kill(ProcessSignal.sigkill);
      await holder.exitCode;
      final StartLock? lock = await StartLock.tryAcquire(sessionDir);
      expect(lock, isNotNull, reason: 'the OS drops the lock of a dead holder');
      await lock!.release();
    });

    test('reports a lock file it cannot open instead of a held lock', () async {
      Directory('$sessionDir/start.lock').createSync(recursive: true);

      await expectLater(
        StartLock.tryAcquire(sessionDir),
        throwsA(isA<FileSystemException>()),
      );
      Directory('$sessionDir/start.lock').deleteSync();
      final StartLock? lock = await StartLock.tryAcquire(sessionDir);
      expect(lock, isNotNull, reason: 'the failure left no guard behind');
      await lock!.release();
    });
  });

  group('StartLock slots', () {
    late Directory home;

    setUp(() {
      home = Directory.systemTemp.createTempSync('dowel_start_slots_');
      StateFile.debugHomeOverride = home.path;
    });

    tearDown(() {
      StateFile.debugHomeOverride = null;
      home.deleteSync(recursive: true);
    });

    test('hands out as many slots as the caller allows', () async {
      final StartLock? one = await StartLock.tryAcquireSlot(2);
      final StartLock? two = await StartLock.tryAcquireSlot(2);

      expect(one, isNotNull);
      expect(two, isNotNull);
      expect(await StartLock.tryAcquireSlot(2), isNull);

      await one!.release();
      final StartLock? next = await StartLock.tryAcquireSlot(2);
      expect(next, isNotNull);
      await next!.release();
      await two!.release();
    });

    test('a caller with a lower limit tries the first slots only', () async {
      final StartLock? held = await StartLock.tryAcquireSlot(1);

      expect(await StartLock.tryAcquireSlot(1), isNull);
      final StartLock? second = await StartLock.tryAcquireSlot(2);
      expect(second, isNotNull);

      await second!.release();
      await held!.release();
    });

    test('a release leaves the file of the slot on disk', () async {
      final StartLock? slot = await StartLock.tryAcquireSlot(1);
      await slot!.release();

      expect(File('${StateFile.homeDir}/start-slot-0.lock').existsSync(), true);
    });

    test('a SIGKILLed holder frees its slot, although a process it spawned '
        'lives on', () async {
      final File script = File('${home.path}/holder.dart')
        ..writeAsStringSync(_slotHolderSource);
      final Process holder = await Process.start(
        Platform.resolvedExecutable,
        <String>[
          '--packages=${File('.dart_tool/package_config.json').absolute.path}',
          script.path,
          home.path,
        ],
      );
      addTearDown(() => holder.kill(ProcessSignal.sigkill));
      final List<String> report =
          (await holder.stdout
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())
                  .first)
              .split(' ');
      final int childPid = int.parse(report.last);
      addTearDown(() => Process.killPid(childPid, ProcessSignal.sigkill));
      expect(report.first, 'held');
      expect(await StartLock.tryAcquireSlot(1), isNull);

      holder.kill(ProcessSignal.sigkill);
      await holder.exitCode;

      final StartLock? slot = await StartLock.tryAcquireSlot(1);
      expect(slot, isNotNull);
      expect(
        Process.killPid(childPid, ProcessSignal.sigcont),
        isTrue,
        reason: 'the child has to outlive the holder for this to prove it',
      );
      await slot!.release();
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
