import 'dart:io';

import 'package:dowel/dowel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Tests for the `bin_dowel.sh.stub` shell stub.
///
/// The fast-CLI wrapper acquires a directory-based atomic lock under
/// `.dowel/.dowel.lock/` so two parallel invocations do not both fire
/// `dart build cli` against the same output path. The original implementation
/// released the lock on `EXIT INT TERM` via `trap`, but SIGKILL (signal 9)
/// bypasses traps and leaves the lock dir dangling. Every subsequent
/// invocation then deadlocks inside `while ! mkdir "$LOCK_DIR"` waiting for
/// the dead owner.
///
/// The PID-aware staleness check fixes this: each successful acquisition
/// writes the owner's PID to `<LOCK_DIR>/pid`, and an `mkdir` failure
/// inspects that PID via `kill -0` to detect a dead owner and reclaim the
/// lock.
void main() {
  group('bin_dowel.sh.stub staleness check condition 4', () {
    test('condition 4 compares pubspec.yaml against STAMP_FILE, not pubspec.lock', () {
      // Regression guard: a prior shape compared pubspec.yaml -nt pubspec.lock
      // to detect "user edited pubspec.yaml without running pub get". In
      // practice, `dart pub add` updates pubspec.yaml AFTER pub get writes
      // pubspec.lock, leaving pubspec.yaml mtime newer than pubspec.lock for
      // every freshly installed consumer. That tripped the check on every
      // invocation, forcing a ~5s AOT rebuild every time (the wrapper's
      // ~50ms cached-bundle target was never met after initial install).
      //
      // Correct semantic: rebuild when pubspec.yaml was modified SINCE the
      // last successful build (stamp write), not relative to pubspec.lock.
      final stub = StubLoader.load('bin_dowel.sh');

      expect(
        stub,
        contains(r'"$PROJECT_ROOT/pubspec.yaml" -nt "$STAMP_FILE"'),
        reason:
            'staleness check must compare pubspec.yaml mtime against '
            'STAMP_FILE so normal pub-add workflows do not force a rebuild',
      );
      expect(
        stub,
        isNot(
          contains(
            r'"$PROJECT_ROOT/pubspec.yaml" -nt "$PROJECT_ROOT/pubspec.lock"',
          ),
        ),
        reason:
            'pre-fix shape compared against pubspec.lock and tripped on '
            'every freshly-installed consumer',
      );
    });
  });

  group('bin_dowel.sh.stub staleness check condition 5', () {
    test('condition 5 compares lib/app/_plugins.g.dart against STAMP_FILE so '
        'plugin install invalidates the AOT bundle', () {
      // Regression guard for issue #9 GAP A: when plugin:install or
      // plugins:refresh regenerates lib/app/_plugins.g.dart, the bin/dowel
      // staleness check must detect the mtime drift and invalidate the
      // cached AOT bundle so the next invocation rebuilds with the new
      // plugin providers. Without this condition, newly installed plugins
      // silently fail to surface in the tool list (the stale AOT still
      // references the old provider set).
      final stub = StubLoader.load('bin_dowel.sh');

      expect(
        stub,
        contains(r'"$PROJECT_ROOT/lib/app/_plugins.g.dart" -nt "$STAMP_FILE"'),
        reason:
            'condition 5 must invalidate the AOT bundle when '
            'plugin:install regenerates lib/app/_plugins.g.dart',
      );
      expect(
        stub,
        isNot(
          contains(
            r'"$PROJECT_ROOT/lib/app/_plugins.g.dart" -nt "$PROJECT_ROOT/pubspec.lock"',
          ),
        ),
        reason:
            'the comparison target must be STAMP_FILE, mirroring the '
            'condition-4 fix shape',
      );
    });
  });

  group('bin_dowel.sh.stub staleness check condition 6', () {
    test('condition 6 compares lib/app/commands/_index.g.dart against '
        'STAMP_FILE so commands:refresh invalidates the AOT bundle', () {
      // Regression guard for issue #95: the dispatcher imports the commands
      // index, so it is compiled into the bundle. Without this condition a
      // regenerated index never reached `./bin/dowel list` until the stamp
      // was deleted by hand.
      final stub = StubLoader.load('bin_dowel.sh');

      expect(
        stub,
        contains(
          r'"$PROJECT_ROOT/lib/app/commands/_index.g.dart" -nt "$STAMP_FILE"',
        ),
        reason:
            'condition 6 must invalidate the AOT bundle when '
            'commands:refresh or make:command regenerates the commands index',
      );
    });
  });

  group('bin_dowel.sh.stub PID-aware lock recovery', () {
    test('stub source contains kill -0 staleness probe', () {
      // The defining marker of the PID-aware recovery is the `kill -0`
      // liveness check applied to a PID stored inside the lock dir.
      final stub = StubLoader.load('bin_dowel.sh');
      expect(
        stub,
        contains('kill -0'),
        reason: 'lock acquisition must probe the stored PID for liveness',
      );
      expect(
        stub,
        contains('LOCK_DIR/pid'),
        reason:
            'lock acquisition must persist the owner PID inside the '
            'lock dir for future invocations to inspect',
      );
    });

    test('stub passes `sh -n` syntax validation', () async {
      // Render the stub to a temp file and run `sh -n` against it. POSIX-sh
      // compatibility is part of the fast-CLI contract.
      final tempDir = Directory.systemTemp.createTempSync('dowel_stub_syn_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final stubPath = p.join(tempDir.path, 'dowel');
      File(stubPath).writeAsStringSync(StubLoader.load('bin_dowel.sh'));

      final result = await Process.run('sh', ['-n', stubPath]);
      expect(
        result.exitCode,
        0,
        reason: 'sh -n must accept the stub. stderr: ${result.stderr}',
      );
    });

    test('stale lock with dead PID is reclaimed without deadlock', () async {
      // 1. Build a minimal driver script that inlines just the lock
      //    acquisition loop from the stub (extracted via the
      //    `acquire_lock` function the production stub defines). Driving
      //    the full stub would also fire `dart build cli`; we only need
      //    to validate the lock semantics.
      final tempDir = Directory.systemTemp.createTempSync('dowel_lock_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final lockDir = p.join(tempDir.path, '.dowel.lock');
      Directory(lockDir).createSync(recursive: true);
      // A dead PID: 32-bit max minus one, far above any real Unix PID.
      File(p.join(lockDir, 'pid')).writeAsStringSync('99999999\n');

      // 2. Extract the lock-acquisition function from the stub. Top-level
      //    stub code reads `$0`, computes pubspec.lock hash, and execs the
      //    AOT binary, none of which apply here; we only need the function
      //    body to exercise the PID-aware staleness logic.
      final stubSource = StubLoader.load('bin_dowel.sh');
      final fnMatch = RegExp(
        r'(acquire_lock\(\)\s*\{[\s\S]*?\n\})',
        multiLine: true,
      ).firstMatch(stubSource);
      expect(
        fnMatch,
        isNotNull,
        reason: 'stub must define acquire_lock() as an extractable function',
      );
      final fnSource = fnMatch!.group(1)!;

      final driver =
          '''
LOCK_DIR="$lockDir"
$fnSource
acquire_lock
echo "ACQUIRED"
rm -rf "\$LOCK_DIR"
''';

      final driverPath = p.join(tempDir.path, 'driver.sh');
      File(driverPath).writeAsStringSync(driver);

      // 3. Run with a hard timeout. A deadlocked loop would block forever;
      //    the PID-aware probe must reclaim within milliseconds.
      final proc = await Process.start('sh', [driverPath]);
      final stdoutBuf = <String>[];
      proc.stdout.transform(SystemEncoding().decoder).listen(stdoutBuf.add);

      final exitFuture = proc.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proc.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      final code = await exitFuture;
      expect(
        code,
        0,
        reason:
            'acquire_lock with stale PID must succeed without deadlock; '
            'stdout: ${stdoutBuf.join()}',
      );
      expect(stdoutBuf.join(), contains('ACQUIRED'));
    });
  });

  group('bin_dowel.sh.stub lock lifetime', () {
    test('the lock is released before exec, so a long-lived binary never holds it', () async {
      // `exec` replaces the shell, so an EXIT trap set before it never runs. A
      // build followed by `exec` into a long-running process (`mcp:serve`) used
      // to keep `.dowel.lock` for that process's whole life, and every other
      // invocation looped on "waiting for another dowel invocation" forever.
      final root = Directory.systemTemp.createTempSync('dowel_exec_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      // 1. A minimal consumer project around the rendered stub.
      Directory(p.join(root.path, 'bin')).createSync();
      Directory(p.join(root.path, 'lib', 'app')).createSync(recursive: true);
      File(p.join(root.path, 'pubspec.yaml'))
          .writeAsStringSync('name: probe\n');
      File(p.join(root.path, 'pubspec.lock'))
          .writeAsStringSync('packages: {}\n');
      File(p.join(root.path, 'lib', 'app', '_plugins.g.dart'))
          .writeAsStringSync('');
      final dowel = File(p.join(root.path, 'bin', 'dowel'))
        ..writeAsStringSync(StubLoader.load('bin_dowel.sh'));
      await Process.run('chmod', ['+x', dowel.path]);

      // 2. A fake `dart` whose `build cli` emits a dispatcher that stays alive
      //    for three seconds under `mcp:serve` and exits at once otherwise.
      final fakeBin = Directory(p.join(root.path, 'fake-bin'))..createSync();
      final fakeDart = File(p.join(fakeBin.path, 'dart'))
        ..writeAsStringSync(r"""#!/bin/sh
if [ "$1" = "--version" ]; then echo "Dart SDK version: 9.9.9 (stable)"; exit 0; fi
while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
mkdir -p "$out/bundle/bin"
printf '#!/bin/sh\n[ "$1" = mcp:serve ] && sleep 3\nexit 0\n' > "$out/bundle/bin/dispatcher"
chmod +x "$out/bundle/bin/dispatcher"
""");
      await Process.run('chmod', ['+x', fakeDart.path]);
      final env = {'PATH': '${fakeBin.path}:${Platform.environment['PATH']}'};

      // A scratch directory a killed build left behind.
      final orphan = Directory(
        p.join(root.path, '.dowel', 'cli-bundle.build.99999999'),
      )..createSync(recursive: true);

      // 3. The first call builds, then execs into the long-lived binary.
      final first = await Process.start(dowel.path, [
        'mcp:serve',
      ], environment: env);
      final lockDir = Directory(p.join(root.path, '.dowel', '.dowel.lock'));
      final binary = File(
        p.join(
          root.path,
          '.dowel',
          'cli-bundle',
          'bundle',
          'bin',
          'dispatcher',
        ),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!binary.existsSync() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));

      // 4. While it runs, the lock is gone and a second call finishes at once.
      expect(
        lockDir.existsSync(),
        isFalse,
        reason: 'the lock must not outlive the build',
      );
      expect(
        orphan.existsSync(),
        isFalse,
        reason: "a killed build's scratch directory is removed",
      );
      final touch = File(p.join(root.path, 'pubspec.yaml'));
      touch.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 2)));
      final second = await Process.start(dowel.path, [
        'list',
      ], environment: env);
      final secondCode = await second.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          second.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      expect(
        secondCode,
        isNot(-1),
        reason: 'a second dowel call must not wait on the running binary',
      );

      first.kill(ProcessSignal.sigkill);
      await first.exitCode;
    });
  });

  group('bin_dowel.sh.stub commands index rebuild', () {
    test('a regenerated commands index triggers a rebuild on the next call, '
        'an untouched one does not', () async {
      final root = Directory.systemTemp.createTempSync('dowel_index_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      // 1. A consumer project whose sources all predate the first build, so
      //    only the index touched below can be newer than the stamp.
      Directory(p.join(root.path, 'bin')).createSync();
      final commandsDir = Directory(p.join(root.path, 'lib', 'app', 'commands'))
        ..createSync(recursive: true);
      final sources = [
        File(p.join(root.path, 'pubspec.yaml'))
          ..writeAsStringSync('name: probe\n'),
        File(p.join(root.path, 'pubspec.lock'))
          ..writeAsStringSync('packages: {}\n'),
        File(p.join(root.path, 'lib', 'app', '_plugins.g.dart'))
          ..writeAsStringSync(''),
      ];
      final index = File(p.join(commandsDir.path, '_index.g.dart'))
        ..writeAsStringSync('');
      for (final file in [...sources, index]) {
        file.setLastModifiedSync(
          DateTime.now().subtract(const Duration(seconds: 10)),
        );
      }
      final dowel = File(p.join(root.path, 'bin', 'dowel'))
        ..writeAsStringSync(StubLoader.load('bin_dowel.sh'));
      await Process.run('chmod', ['+x', dowel.path]);

      // 2. A fake `dart` that logs each `build cli` and emits a binary that
      //    exits at once.
      final fakeBin = Directory(p.join(root.path, 'fake-bin'))..createSync();
      final buildLog = File(p.join(root.path, 'builds.log'));
      final fakeDart = File(p.join(fakeBin.path, 'dart'))
        ..writeAsStringSync(r"""#!/bin/sh
if [ "$1" = "--version" ]; then echo "Dart SDK version: 9.9.9 (stable)"; exit 0; fi
echo build >> "$DOWEL_FAKE_BUILD_LOG"
while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
mkdir -p "$out/bundle/bin"
printf '#!/bin/sh\nexit 0\n' > "$out/bundle/bin/dispatcher"
chmod +x "$out/bundle/bin/dispatcher"
""");
      await Process.run('chmod', ['+x', fakeDart.path]);
      final env = {
        'PATH': '${fakeBin.path}:${Platform.environment['PATH']}',
        'DOWEL_FAKE_BUILD_LOG': buildLog.path,
      };
      Future<int> run() async {
        final result = await Process.run(dowel.path, [
          'list',
        ], environment: env);
        expect(result.exitCode, 0, reason: 'stderr: ${result.stderr}');
        return buildLog.existsSync() ? buildLog.readAsLinesSync().length : 0;
      }

      // 3. The first call builds; the second finds the stamp current.
      expect(await run(), 1, reason: 'the first call compiles the bundle');
      expect(await run(), 1, reason: 'an unchanged project reuses the bundle');

      // 4. The index is regenerated after the stamp, so the next call rebuilds.
      index.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 2)));
      expect(
        await run(),
        2,
        reason: 'a commands index newer than the stamp must rebuild the bundle',
      );
    });
  });

  group('bin_dowel.sh.stub Dart SDK version source', () {
    late _SdkFixture fixture;

    setUp(() async => fixture = await _SdkFixture.create());
    tearDown(() => fixture.root.deleteSync(recursive: true));

    test(
      'a Flutter SDK is read from bin/cache, not from its root version file',
      () async {
        final bin = await fixture.fakeDart('flutter/bin');
        fixture.write('flutter/bin/internal/shared.sh', '');
        fixture.write('flutter/bin/cache/dart-sdk/version', '3.14.0\n');
        fixture.write('flutter/version', '3.50.0\n');

        await fixture.run(bin);
        await fixture.run(bin);

        expect(fixture.stampVersion, '3.14.0');
        expect(fixture.dartCalls, [
          'build',
        ], reason: 'no --version, and the second call finds the stamp current');
      },
    );

    test('a standalone SDK is read from the version file beside bin', () async {
      final bin = await fixture.fakeDart('dart-sdk/bin');
      fixture.write('dart-sdk/version', '3.13.1\n');

      await fixture.run(bin);
      await fixture.run(bin);

      expect(fixture.stampVersion, '3.13.1');
      expect(fixture.dartCalls, ['build']);
    });

    test('a symlinked dart is resolved through relative links, past a looping one', () async {
      // 1. links/dart -> ../shims/dart -> ../dart-sdk/bin/dart, both relative.
      await fixture.fakeDart('dart-sdk/bin');
      fixture.write('dart-sdk/version', '3.13.1\n');
      fixture.link('shims/dart', '../dart-sdk/bin/dart');
      final links = fixture.link('links/dart', '../shims/dart');

      // 2. A looping `dart` earlier on PATH must neither hang nor be followed.
      final loop = fixture.link('loop/dart', 'other');
      fixture.link('loop/other', 'dart');

      await fixture.run('$loop:$links');

      expect(fixture.stampVersion, '3.13.1');
      expect(fixture.dartCalls, ['build']);
    });

    test('dart --version still answers when no version file exists', () async {
      final bin = await fixture.fakeDart('tools/bin');

      await fixture.run(bin);

      expect(fixture.stampVersion, '9.9.9');
      expect(fixture.dartCalls, ['--version', 'build']);
    });

    test('a Flutter SDK with an unfilled cache asks dart, not the root version file', () async {
      final bin = await fixture.fakeDart('flutter/bin');
      fixture.write('flutter/bin/internal/shared.sh', '');
      fixture.write('flutter/version', '3.50.0\n');

      await fixture.run(bin);

      expect(fixture.stampVersion, '9.9.9');
      expect(fixture.dartCalls, ['--version', 'build']);
    });
  });
}

/// A consumer project around the rendered stub, plus fake Dart SDK layouts.
final class _SdkFixture {
  _SdkFixture._(this.root);

  final Directory root;

  static Future<_SdkFixture> create() async {
    final fixture = _SdkFixture._(
      Directory.systemTemp.createTempSync('dowel_sdk_'),
    );

    // Sources predate the first build, so only the SDK version can make it stale.
    for (final source in [
      'pubspec.yaml',
      'pubspec.lock',
      'lib/app/_plugins.g.dart',
    ]) {
      fixture
          .write('project/$source', '')
          .setLastModifiedSync(
            DateTime.now().subtract(const Duration(seconds: 10)),
          );
    }
    final wrapper = fixture.write(
      'project/bin/dowel',
      StubLoader.load('bin_dowel.sh'),
    );
    await Process.run('chmod', ['+x', wrapper.path]);
    return fixture;
  }

  File write(String path, String content) => File(p.join(root.path, path))
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  /// Creates a symlink at [path] and returns the directory holding it.
  String link(String path, String target) {
    final link = Link(p.join(root.path, path))
      ..createSync(target, recursive: true);
    return link.parent.path;
  }

  /// A `dart` under [binDir] that logs its first argument, answers `--version`
  /// with 9.9.9 and emits a binary for `build cli`. Returns [binDir] in full.
  Future<String> fakeDart(String binDir) async {
    final dart = write('$binDir/dart', r'''#!/bin/sh
echo "$1" >> "$DOWEL_FAKE_DART_LOG"
if [ "$1" = "--version" ]; then echo "Dart SDK version: 9.9.9 (stable)"; exit 0; fi
while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
mkdir -p "$out/bundle/bin"
printf '#!/bin/sh\nexit 0\n' > "$out/bundle/bin/dispatcher"
chmod +x "$out/bundle/bin/dispatcher"
''');
    await Process.run('chmod', ['+x', dart.path]);
    return dart.parent.path;
  }

  Future<void> run(String dartPath) async {
    final result = await Process.run(
      p.join(root.path, 'project', 'bin', 'dowel'),
      ['list'],
      environment: {
        'PATH': '$dartPath:${Platform.environment['PATH']}',
        'DOWEL_FAKE_DART_LOG': p.join(root.path, 'dart.log'),
      },
    );
    expect(result.exitCode, 0, reason: 'stderr: ${result.stderr}');
  }

  List<String> get dartCalls =>
      File(p.join(root.path, 'dart.log')).readAsLinesSync();

  /// The SDK half of the `<lock hash>:<sdk version>` stamp.
  String get stampVersion =>
      File(p.join(root.path, 'project', '.dowel', 'build.stamp'))
          .readAsStringSync()
          .trim()
          .split(':')
          .last;
}
