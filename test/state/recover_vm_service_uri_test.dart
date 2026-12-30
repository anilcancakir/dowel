import 'dart:convert';
import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:test/test.dart';

void main() {
  late Directory home;

  File log() => File('${File(StateFile.path).parent.path}/flutter-dev.log');

  Map<String, dynamic> booting({int pid = 4242}) => <String, dynamic>{
    'pid': pid,
    'vmServiceUri': null,
    'booting': true,
    'projectRoot': Directory.current.path,
  };

  void announce(String address) => log().writeAsStringSync(
    'A Dart VM Service on macOS is available at: $address\n',
  );

  setUp(() {
    home = Directory.systemTemp.createTempSync('dowel_session_uri_');
    StateFile.debugHomeOverride = home.path;
    StateFile.debugProjectRootOverride = Directory.current.path;
  });

  tearDown(() {
    StateFile.debugHomeOverride = null;
    StateFile.debugProjectRootOverride = null;
    home.deleteSync(recursive: true);
  });

  test('reads the address from the log and records it', () async {
    await StateFile.write(booting());
    announce('http://127.0.0.1:8183/AbC=/');

    expect(await recoverVmServiceUri(booting()), 'ws://127.0.0.1:8183/AbC=/ws');

    final Map<String, dynamic>? healed = await StateFile.read();
    expect(healed!['vmServiceUri'], 'ws://127.0.0.1:8183/AbC=/ws');
    expect(healed.containsKey('booting'), isFalse);
    // The shared pointer still names this session, so it follows.
    expect(
      jsonDecode(File(StateFile.legacyPointerPath).readAsStringSync()),
      healed,
    );
  });

  test('keeps a recorded address, whatever the log says', () async {
    final Map<String, dynamic> state = <String, dynamic>{
      ...booting(),
      'vmServiceUri': 'ws://127.0.0.1:1/recorded=/ws',
    };
    await StateFile.write(state);
    announce('http://127.0.0.1:2/other=/');

    expect(await recoverVmServiceUri(state), 'ws://127.0.0.1:1/recorded=/ws');
    expect(
      (await StateFile.read())!['vmServiceUri'],
      'ws://127.0.0.1:1/recorded=/ws',
    );
  });

  test('answers null while the log announces nothing', () async {
    await StateFile.write(booting());

    expect(await recoverVmServiceUri(booting()), isNull);
    expect((await StateFile.read())!['booting'], isTrue);
  });

  test('takes the record a start finished after the caller read it', () async {
    // `start` landed between the read and the recovery: its record holds
    // `readyAt`, which writing the older one back would drop.
    final Map<String, dynamic> finished = <String, dynamic>{
      ...booting(),
      'vmServiceUri': 'ws://127.0.0.1:8183/AbC=/ws',
      'readyAt': '2026-12-30T10:00:00.000Z',
    }..remove('booting');
    await StateFile.write(finished);
    announce('http://127.0.0.1:8183/AbC=/');

    expect(await recoverVmServiceUri(booting()), 'ws://127.0.0.1:8183/AbC=/ws');
    expect(await StateFile.read(), finished);
  });

  test('does not bring back a session that was stopped meanwhile', () async {
    await StateFile.write(booting());
    announce('http://127.0.0.1:8183/AbC=/');
    await StateFile.delete();

    expect(await recoverVmServiceUri(booting()), isNull);
    expect(File(StateFile.path).existsSync(), isFalse);
    expect(File(StateFile.legacyPointerPath).existsSync(), isFalse);
  });

  test('does not give the address to a session that replaced it', () async {
    await StateFile.write(booting(pid: 5151));
    announce('http://127.0.0.1:8183/AbC=/');

    expect(await recoverVmServiceUri(booting()), isNull);
    expect((await StateFile.read())!['pid'], 5151);
    expect((await StateFile.read())!['vmServiceUri'], isNull);
  });

  test('leaves the session of another project alone', () async {
    // This project has a log of an earlier run and no session, so the read
    // fell back to the pointer, which describes a sibling's app.
    final Map<String, dynamic> foreign = <String, dynamic>{
      ...booting(),
      'projectRoot': '/somewhere/else',
    };
    log().parent.createSync(recursive: true);
    announce('http://127.0.0.1:8183/AbC=/');
    File(StateFile.legacyPointerPath).writeAsStringSync(jsonEncode(foreign));

    expect(await recoverVmServiceUri(foreign), isNull);
    expect(File(StateFile.path).existsSync(), isFalse);
    expect(
      jsonDecode(File(StateFile.legacyPointerPath).readAsStringSync()),
      foreign,
    );
  });

  test('leaves the shared pointer with a project that started later', () async {
    await StateFile.write(booting());
    announce('http://127.0.0.1:8183/AbC=/');
    final Map<String, dynamic> later = <String, dynamic>{
      'pid': 5151,
      'vmServiceUri': 'ws://127.0.0.1:9000/later=/ws',
      'projectRoot': '/somewhere/else',
    };
    File(StateFile.legacyPointerPath).writeAsStringSync(jsonEncode(later));

    expect(await recoverVmServiceUri(booting()), 'ws://127.0.0.1:8183/AbC=/ws');
    expect(
      jsonDecode(File(StateFile.legacyPointerPath).readAsStringSync()),
      later,
    );
  });

  test('survives a write of the same process beside it', () async {
    await StateFile.write(booting());
    announce('http://127.0.0.1:8183/AbC=/');

    for (int round = 0; round < 20; round++) {
      await Future.wait(<Future<void>>[
        StateFile.write(booting()),
        recoverVmServiceUri(booting()),
        StateFile.write(booting()),
      ]);
    }

    expect((await StateFile.read())!['pid'], 4242);
  });

  test('reads a log that holds malformed bytes', () async {
    await StateFile.write(booting());
    log().writeAsBytesSync(<int>[
      0xC3, 0x28, 0x0A, //
      ...utf8.encode(
        'A Dart VM Service on macOS is available at: '
        'http://127.0.0.1:8183/AbC=/\n',
      ),
    ]);

    expect(await recoverVmServiceUri(booting()), 'ws://127.0.0.1:8183/AbC=/ws');
  });
}
