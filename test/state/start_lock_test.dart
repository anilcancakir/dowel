import 'dart:convert';
import 'dart:io';

import 'package:dowel/src/state/start_lock.dart';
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
}
