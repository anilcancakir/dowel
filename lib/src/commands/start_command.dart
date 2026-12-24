import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../console/dowel_command.dart';
import '../console/dowel_context.dart';
import '../console/dowel_input.dart';
import '../console/command_boot.dart';
import '../console/pid_parser.dart';
import '../console/process_alive.dart';
import '../console/shell_quote.dart';
import '../state/start_lock.dart';
import '../state/state_file.dart';
import '../state/vm_service_log.dart';
import 'helpers/process_group_reaper.dart';
import 'reload_command.dart';
import 'stop_command.dart';

/// Signature for [Process.start] test seam. Mirrors the upstream subset
/// [StartCommand] needs. The [mode] parameter is nullable so test fakes can
/// omit it comfortably; [_defaultProcessStart] bridges to [Process.start]'s
/// non-nullable parameter with a default.
typedef CdpProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  ProcessStartMode? mode,
});

/// Signature for [Process.run] test seam.
typedef CdpProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment,
  bool runInShell,
  Encoding? stdoutEncoding,
  Encoding? stderrEncoding,
});

/// Resolves the on-disk Chrome binary path or returns null when unsupported.
typedef CdpChromeBinaryResolver = String? Function(String? envOverride);

/// Probes a local Chrome instance on [port] within [timeout]. Returns when
/// Chrome answers /json/version; throws otherwise.
typedef CdpChromeProber = Future<void> Function(int port, Duration timeout);

/// Scrapes the VM Service URI from a log file. Used to inject a fake in tests.
typedef CdpVmServiceScraper = Future<String> Function(File logFile);

/// Creates a POSIX FIFO at [path]. Real implementation calls `mkfifo`;
/// tests stub to a regular file.
typedef CdpFifoMaker = Future<void> Function(String path);

/// Waits until the web-server log emits the "is being served at" line, for at
/// most [timeoutSeconds] (the resolved `--timeout`). Used to inject a fake
/// (instant-return) in tests so the CDP branch can be exercised without a
/// real flutter process writing to the log.
typedef CdpWebServerReadyWaiter = Future<void> Function(
  File logFile,
  int timeoutSeconds,
);

/// Probes whether [port] is available for binding on loopback.
/// Returns `true` when the port is free, `false` when already in use.
typedef CdpPortProbe = Future<bool> Function(int port);

/// Sends [signal] to the process identified by [pid]. Mirrors
/// [Process.killPid]; swapped in tests to record best-effort reap calls on
/// the failure-cleanup path without touching real processes.
typedef CdpKillPid = bool Function(int pid, [ProcessSignal signal]);

/// The settings of one start, after defaults, carried values and environment
/// variables: what `--reuse` compares with the session record.
typedef _StartRequest = ({
  String device,
  int webPort,
  int vmServicePort,
  int? cdpPort,
  bool dds,
  bool profileStatic,
  bool headless,
  bool background,
  bool sound,
  List<String> flutterArgs,
});

/// Bridges [CdpProcessStarter]'s nullable [ProcessStartMode?] to
/// [Process.start]'s non-nullable parameter with a default.
Future<Process> _defaultProcessStart(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  ProcessStartMode? mode,
}) {
  return Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    mode: mode ?? ProcessStartMode.normal,
  );
}

/// Spawns `flutter run -d <device>` detached, scrapes the VM Service URI
/// from stdout, writes `~/.dowel/state.json` for downstream consumers.
///
/// Refuses while this project's own session is live (exit 1) or building
/// ([DowelCommand.exitTryAgain]), and clears a session whose app is gone
/// first. With `--reuse` a live session that still is what this start would
/// build is hot restarted instead of refused; it takes no start slot.
/// A [StartLock] covers the time until the new session is recorded.
/// With `DOWEL_START_SLOTS=N` it also queues for one of N start slots, held
/// from before the first process is spawned until the command returns.
///
/// An app starts without sound unless `--sound` or `DOWEL_SOUND=1` asks for
/// it: the Chrome of `--cdp-port` and of `-d chrome` gets no audio output, and
/// every `flutter run` gets `DOWEL_MUTED=1`, which a macOS app inherits for
/// tapir to read. Nothing mutes an iOS simulator or an Android emulator.
///
/// Supports `--device` flag (default `chrome`). For non-chrome targets the
/// `--web-port` flag is omitted (flutter rejects it on desktop/mobile).
/// URI scrape regex matches both web and desktop/mobile stdout formats:
/// - Web: `Debug service listening on ws://127.0.0.1:8181/<token>/ws`
/// - Desktop/mobile: `A Dart VM Service on <Platform> is available at: http://127.0.0.1:<port>/<token>/`
/// Desktop/mobile `http://...` URIs are normalized to `ws://.../ws`.
///
/// The optional `--cdp-port=N` flag enables a CDP-aware Chrome launch:
/// 1. Validates the Flutter SDK is at or above 3.30.0 (the version that
///    activates web hot reload for `-d web-server` per
///    flutter/flutter#170612).
/// 2. Resolves a Chrome binary path (macOS bundle or Linux PATH).
/// 3. Probes the web port ([defaultPortProbe]) to confirm it is free.
///    If the port is busy the command exits 1 immediately and spawns nothing.
///    The CDP port gets the same check, once more right before Chrome.
/// 4. Runs `flutter run -d web-server --web-port=<port>`, plus
///    `--web-experimental-hot-reload` on an SDK older than 3.48.0 (see
///    [passesWebHotReloadFlag]); the chrome target is remapped silently
///    because it would auto-launch its own conflicting Chrome.
/// 5. Writes the booting record, with the pid of this process as
///    `starterPid`: nothing but this process opens Chrome, so without it the
///    session never gets ready.
/// 6. Waits for the web-server log line "is being served at" so the URL
///    is bound before any client attempts to connect. A `flutter run` that
///    exits first fails the start at once with the first lines of its log.
/// 7. Launches Chrome detached on the served URL with
///    `--remote-debugging-port=N`, `--remote-allow-origins=*` and a dedicated
///    `--user-data-dir`, records its `chromePid` for [StopCommand] and probes
///    the debug port. DWDS only emits "Debug service listening on ..." AFTER
///    a browser connects, so this comes BEFORE the VM Service scrape;
///    scraping first would deadlock the handshake.
/// 8. Scrapes the VM Service URI from the flutter run log and completes the
///    record.
///
/// From the first spawn on, a SIGINT or SIGTERM takes the failure path: both
/// process groups are reaped, the record is deleted, and the process exits
/// with 130 or 143, whoever called [handle].
///
/// D6 Chrome reaper (POSIX, chrome target only) defers to V1.x; V1 ships
/// the basic spawn + URI scrape + state.json write.
final class StartCommand extends DowelCommand {
  @override
  String get name => 'start';

  @override
  String get description =>
      'Boot `flutter run -d <device>` detached and record the VM Service URI to this project\'s session.';

  @override
  CommandBoot get boot => CommandBoot.none;

  /// Minimum Flutter SDK version required for the --cdp-port branch.
  /// Tied to flutter/flutter#170612 which wires web hot reload for
  /// `-d web-server` and removes the --start-paused requirement.
  static const String _minCdpSdkVersion = '3.30.0';

  /// First Flutter SDK whose `flutter run` no longer registers
  /// `--web-experimental-hot-reload`. flutter/flutter#185994 made web hot
  /// reload unconditional (the option already defaulted on and warned), so
  /// passing the removed option is a usage error and `flutter run` exits
  /// before it prints a URI.
  static const String _webHotReloadFlagRemovedIn = '3.48.0';

  /// Whether `flutter run` on [sdkVersion] still registers
  /// `--web-experimental-hot-reload`. A pre-release of 3.48.0 counts as 3.48.0,
  /// as [compareSemver] ignores the suffix, which is right here: the removal
  /// is in every 3.48.0 pre-release tag, from `3.48.0-0.1.pre` on.
  @visibleForTesting
  static bool passesWebHotReloadFlag(String sdkVersion) =>
      compareSemver(sdkVersion, _webHotReloadFlagRemovedIn) < 0;

  /// Test seam: Process.start replacement (Chrome + flutter wrapper).
  @visibleForTesting
  static CdpProcessStarter cdpProcessStarter = _defaultProcessStart;

  /// Test seam: Process.run replacement (flutter --version probe, mkfifo).
  @visibleForTesting
  static CdpProcessRunner cdpProcessRunner = Process.run;

  /// Test seam: Chrome binary resolver.
  @visibleForTesting
  static CdpChromeBinaryResolver cdpChromeBinaryResolver = defaultChromeBinary;

  /// Test seam: Chrome /json/version probe (default duplicates the
  /// tapir ChromeFinder algorithm inline to avoid an inverted
  /// cross-package dependency).
  @visibleForTesting
  static CdpChromeProber cdpChromeProber = defaultChromeProbe;

  /// Test seam: the environment `DOWEL_HEADLESS`, `DOWEL_BACKGROUND`,
  /// `DOWEL_SOUND` and `DOWEL_START_SLOTS` are read from.
  @visibleForTesting
  static Map<String, String> startEnvironment = Platform.environment;

  /// Chrome then opens no audio device at all, and its `AudioContext` clock
  /// keeps running. `--mute-audio` still opens a Core Audio stream.
  static const String _noAudioSwitch = '--disable-audio-output';

  /// How long a start waits for a free start slot before it runs without one.
  /// Zero means it does not wait: it exits [DowelCommand.exitTryAgain] and
  /// the caller asks again. The MCP server sets that, because a client gives
  /// up on a tool call long before the default.
  static Duration queueWait = const Duration(minutes: 5);

  /// Test seam: whether this host is macOS, which `--background` needs.
  @visibleForTesting
  static bool startIsMacOs = Platform.isMacOS;

  /// Test seam: VM Service URI scraper. When null, the production
  /// [_scrapeVmServiceUriFromFile] is used.
  @visibleForTesting
  static CdpVmServiceScraper? cdpVmServiceScraper;

  /// Test seam: tmp profile dir root (default `/tmp`).
  @visibleForTesting
  static String? cdpTmpProfileDirRoot;

  /// Test seam: replaces mkfifo (no-op in tests; production stays POSIX-pure).
  @visibleForTesting
  static CdpFifoMaker? cdpFifoMaker;

  /// Test seam: web-server readiness waiter. When null, the production
  /// [_waitForWebServerReady] polls the log file for the "is being served at"
  /// marker; tests inject an instant-return fake.
  @visibleForTesting
  static CdpWebServerReadyWaiter? cdpWebServerReadyWaiter;

  /// Test seam: web port availability probe. Returns `true` when the port
  /// is free to bind; `false` when already in use. Defaults to
  /// [defaultPortProbe], which attempts [ServerSocket.bind] and immediately
  /// closes the socket. Swap in tests to simulate a busy port.
  @visibleForTesting
  static CdpPortProbe cdpPortProbe = defaultPortProbe;

  /// Test seam: process-kill-by-pid (default [Process.killPid]). Used by the
  /// failure-cleanup path to SIGTERM the flutter holder + child when launch
  /// throws after the PIDs were captured.
  @visibleForTesting
  static CdpKillPid cdpKillPid = Process.killPid;

  /// Test seam: how long each wait of the failure-path reap may last (after
  /// SIGTERM, after SIGKILL, for the ports). Defaults to 5 s.
  @visibleForTesting
  static Duration cdpReapGrace = const Duration(seconds: 5);

  /// Test seam: the signals the CDP branch listens to (default
  /// [ProcessSignal.watch]).
  @visibleForTesting
  static Stream<ProcessSignal> Function(ProcessSignal signal) cdpSignalWatcher =
      defaultSignalWatcher;

  /// Production [cdpSignalWatcher].
  @visibleForTesting
  static Stream<ProcessSignal> defaultSignalWatcher(ProcessSignal signal) =>
      signal.watch();

  /// Test seam: ends the process after a signal (default [exit]).
  @visibleForTesting
  static void Function(int code) cdpExit = exit;

  /// Test seam: how long after the first signal another one counts as the same
  /// request. `timeout` signals its child and then its process group, so one
  /// expiry can arrive twice.
  @visibleForTesting
  static Duration cdpSignalRepeatWindow = const Duration(seconds: 1);

  /// Test seam: liveness check for a pid a session records (its `flutter run`,
  /// its starter) or this start spawned (default [processAlive]).
  @visibleForTesting
  static bool Function(int pid) startIsAlive = processAlive;

  /// Default [CdpPortProbe] implementation. Binds [ServerSocket] on
  /// [InternetAddress.loopbackIPv4] and immediately closes it.
  /// Returns `true` when the port is free; `false` on [SocketException]
  /// (port already in use). `stop` waits on the same probe, so it waits for
  /// exactly what the next `start` checks.
  static Future<bool> defaultPortProbe(int port) async {
    try {
      final socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await socket.close();
      return true;
    } on SocketException {
      return false;
    }
  }

  @override
  void configure(ArgParser parser) {
    parser
      ..addOption(
        'device',
        defaultsTo: 'chrome',
        help: 'Flutter device target (chrome / macos / linux / windows / iOS UDID / Android serial).',
      )
      ..addOption('port', defaultsTo: '3100', help: 'Web port (chrome only).')
      ..addOption(
        'vm-service-port',
        defaultsTo: '8181',
        help:
            'Requested host VM Service port. Forwarded to flutter run as '
            '--host-vmservice-port=N and recorded in state.json as '
            'vmServicePort. The port in vmServiceUri is the one to connect to: '
            'a device that forwards no device-side port (desktop and '
            'web-server sessions, for example) ignores the request, and '
            'start then warns.',
      )
      ..addFlag('dds', defaultsTo: false, negatable: true)
      ..addFlag('profile-static', defaultsTo: false, negatable: true)
      ..addOption(
        'cdp-port',
        defaultsTo: null,
        help:
            'Chrome DevTools Protocol port. When set, runs flutter with '
            '-d web-server and, once the app is served, launches Chrome on it '
            'with --remote-debugging-port=N. '
            'Required for the commands that need the CDP port.',
      )
      ..addFlag(
        'headless',
        // Null when absent, so the value a restart carried and then
        // DOWEL_HEADLESS can fill in while --no-headless beats both.
        defaultsTo: null,
        negatable: true,
        help:
            'Run the Chrome of --cdp-port without a window (--headless=new, '
            'window size 1440x900). Needs --cdp-port. DOWEL_HEADLESS=1 turns '
            'it on for every start that can use it.',
      )
      ..addFlag(
        'background',
        defaultsTo: null,
        negatable: true,
        help:
            'Keep a macOS app from coming to the front when flutter run '
            'attaches to it. Needs --device=macos on a macOS host. '
            'DOWEL_BACKGROUND=1 turns it on for every start that can use it.',
      )
      ..addFlag(
        'sound',
        defaultsTo: null,
        negatable: true,
        help:
            'Let the app be heard. Without it Chrome (--cdp-port or '
            '--device=chrome) has no audio output and flutter run gets '
            'DOWEL_MUTED=1, which tapir reads to mute a macOS app. '
            'DOWEL_SOUND=1 turns sound on for every start.',
      )
      ..addFlag(
        'reuse',
        negatable: false,
        help:
            'When this project\'s app already runs with these settings, hot '
            'restart it instead of refusing. Refused when a setting differs, '
            'for a profile build, and when pubspec files, native sources or '
            'define files changed since it was built. Without a running app '
            'it is a plain start.',
      )
      ..addOption(
        'timeout',
        defaultsTo: '90',
        help:
            'Seconds to wait for the VM Service URI to appear in the flutter '
            'run log, and on the --cdp-port branch for the web server to '
            'report that it is being served. Increase on cold starts where '
            'build + DartDev init takes longer than the default.',
      )
      ..addMultiOption(
        'flutter-arg',
        // `args` splits a multi-option value on commas by default
        // (`arg_parser.dart:275`), which is the wrong shape for a passthrough
        // and breaks the exact case this flag exists for:
        // `--flutter-arg=--dart-define=TAGS=a,b` arrived as two tokens, so
        // `flutter run` read the bare `b` as a positional target and the define
        // the caller wrote was gone. Silently, against a help text that says
        // verbatim. Repetition is how a caller passes more than one.
        splitCommas: false,
        help:
            'Extra argument forwarded verbatim to flutter run, repeatable. '
            'Use it for anything this command has no flag of its own for: '
            '--flutter-arg=--dart-define=KEY=VALUE, --flutter-arg=--flavor=dev, '
            '--flutter-arg=--dart-define-from-file=config.json. Forwarded after the arguments '
            'this command builds, so a repeated flag overrides the default it '
            'chose. Carried across a restart.',
      );
  }

  /// The `flutter run` device ids that build for a browser. [StopCommand]
  /// reads the same set to tell a browser from an Android serial.
  static const Set<String> browserDevices = <String>{
    'chrome',
    'edge',
    'web-server',
  };

  /// The `flutter run` argv, as a pure function of the settings.
  ///
  /// Extracted so the argv can be asserted without spawning a real
  /// `flutter run`, which is the same reason [bootingState] is exposed. It also
  /// removes the second copy: the plain branch and the CDP branch each built
  /// this list from their own literal, so a flag added to one silently did not
  /// reach the other.
  ///
  /// [extra] lands LAST, and that ordering is the contract. `flutter run` takes
  /// the last occurrence of a repeated flag, so a caller passing
  /// `--dart-define=AI_TEST=0` can override the one this command sets rather
  /// than being quietly outranked by it.
  ///
  /// [muted] takes the audio output from the Chrome that `flutter run` opens,
  /// which it does for `-d chrome` only. A caller's own `--web-browser-flag`
  /// in [extra] stays beside it.
  ///
  /// [profileStatic] becomes `--profile` on a device only. A web profile build
  /// serves no VM Service, so on any of the [browserDevices] (a CDP target or
  /// not) the flag stays the label it has always been. A caller who already
  /// passed `--profile` through [extra] keeps their one flag rather than
  /// getting a second.
  static List<String> flutterArgsFor({
    required String device,
    required int webPort,
    required int vmServicePort,
    required bool ddsOn,
    required bool isChromeTarget,
    bool profileStatic = false,
    bool webExperimentalHotReload = false,
    bool muted = false,
    List<String> extra = const <String>[],
  }) {
    return <String>[
      'run',
      '-d',
      device,
      if (isChromeTarget) '--web-port=$webPort',
      if (webExperimentalHotReload) '--web-experimental-hot-reload',
      '--host-vmservice-port=$vmServicePort',
      if (!ddsOn) '--no-dds',
      // Flutter prints `ready` after each key it handled, which is how
      // `reload` and `hot-restart` know when to read the verdict.
      '--report-ready',
      if (profileStatic &&
          !browserDevices.contains(device) &&
          !extra.contains('--profile'))
        '--profile',
      if (muted && device == 'chrome') '--web-browser-flag=$_noAudioSwitch',
      '--dart-define=AI_TEST=1',
      ...extra,
    ];
  }

  /// The session record written the moment the child PIDs are known, before
  /// the VM Service URI is scraped.
  ///
  /// The scrape is the last and longest thing `start` waits for, and it used
  /// to gate the write. So a caller that gave up first, which an MCP client
  /// does at 60s while an iOS build is still compiling, left the app running
  /// and unrecorded: `status` answered `running: false` about an app that was
  /// listening, `stop` had no pid to reap, and the operator had to hand-write
  /// the file to get any of it back.
  ///
  /// Everything an interrupted start still needs is here: the pid to stop,
  /// the FIFO to hot-restart through, and the ports to reach it on. Only
  /// [vmServiceUri] is missing, and `booting` says so out loud so a reader
  /// can tell an interrupted start from a finished one.
  ///
  /// [starterPid] is for a session that only its `start` can finish, which is
  /// a CDP one: see [isAbandonedCdpStart].
  static Map<String, dynamic> bootingState({
    required int pid,
    required String stdinPipe,
    required int stdinHolderPid,
    required int webPort,
    required int vmServicePort,
    required bool profileStatic,
    required String device,
    required int? chromePid,
    required String? tmpProfileDir,
    required int? cdpPort,
    bool dds = false,
    bool headless = false,
    bool background = false,
    bool sound = false,
    List<String> flutterArgs = const <String>[],
    int? starterPid,
  }) {
    return <String, dynamic>{
      // Absent rather than empty when there were none. A reader of this file
      // (and `RestartCommand.sessionOverridesFrom` is one) treats a null as
      // "nothing to carry"; an empty list would be a value it has to decide
      // what to do with.
      if (flutterArgs.isNotEmpty) 'flutterArgs': flutterArgs,
      // The caller's arguments follow `--report-ready` in the argv and the
      // last occurrence of a flag wins, so one of them can switch it off.
      'reportReady':
          flutterArgs.lastWhere(
            (String arg) =>
                arg == '--report-ready' || arg == '--no-report-ready',
            orElse: () => '--report-ready',
          ) ==
          '--report-ready',
      'pid': pid,
      'stdinPipe': stdinPipe,
      'stdinHolderPid': stdinHolderPid,
      'vmServiceUri': null,
      'webPort': webPort,
      'vmServicePort': vmServicePort,
      'startedAt': DateTime.now().toUtc().toIso8601String(),
      'profile': profileStatic ? 'static' : 'debug',
      // The package root, matching what the session key hashes. A raw cwd
      // here would make a start from a subdirectory record a root the
      // ownership check then measures every later command against.
      'projectRoot': StateFile.projectRootFor(Directory.current.path),
      'device': device,
      'chromePid': chromePid,
      'tmpProfileDir': tmpProfileDir,
      'cdpPort': cdpPort,
      'dds': dds,
      'headless': headless,
      'background': background,
      'sound': sound,
      'starterPid': ?starterPid,
      'booting': true,
    };
  }

  /// [booting] with the Chrome that was launched for it.
  ///
  /// `startedAt` moves to now, because it promises that every recorded process
  /// started before it: `stop` takes a younger pid for a reused number and
  /// leaves it alone, which would leak this Chrome. `buildStartedAt` keeps the
  /// time the build began.
  static Map<String, dynamic> _withChrome(
    Map<String, dynamic> booting,
    int chromePid,
  ) => <String, dynamic>{
    ...booting,
    'chromePid': chromePid,
    'buildStartedAt': booting['startedAt'],
    'startedAt': DateTime.now().toUtc().toIso8601String(),
  };

  /// [booting] with the scraped [vmServiceUri] filled in, the markers gone and
  /// the time of the call as `readyAt`.
  static Map<String, dynamic> readyState(
    Map<String, dynamic> booting, {
    required String vmServiceUri,
  }) {
    return Map<String, dynamic>.from(booting)
      ..['vmServiceUri'] = vmServiceUri
      ..['readyAt'] = DateTime.now().toUtc().toIso8601String()
      ..remove('starterPid')
      ..remove('booting');
  }

  /// Why a start with these settings cannot be headless, or null when it can.
  static String? _headlessObstacle({required bool hasCdpPort}) => hasCdpPort
      ? null
      : 'it needs the Chrome that dowel launches itself, and without '
            '--cdp-port Flutter launches its own. Add --cdp-port=<port>, for '
            'example --cdp-port=9222.';

  /// Why a start with these settings cannot stay in the background, or null
  /// when it can.
  static String? _backgroundObstacle({required String device}) {
    if (!startIsMacOs) return 'it works on a macOS host only.';
    if (device != 'macos') {
      return 'it applies to a macOS app and the device is $device. Add '
          '--device=macos.';
    }
    final String directory = _openScriptDir();
    if (directory.contains(':')) {
      return 'it puts $directory on PATH, where a colon separates entries. '
          'Name a session path without one (--state=<path>).';
    }
    return null;
  }

  /// The refusal for an explicit `--headless` or `--background` in [input]
  /// that a start on [device] cannot honour, or null when there is none.
  ///
  /// [RestartCommand] asks before its stop half, so a flag the start half
  /// would refuse does not cost the running app.
  static String? modeRefusal(
    DowelInput input, {
    required String device,
    required bool hasCdpPort,
  }) {
    final String? headless = input.option('headless') == true
        ? _headlessObstacle(hasCdpPort: hasCdpPort)
        : null;
    if (headless != null) return '--headless cannot apply: $headless';

    final String? background = input.option('background') == true
        ? _backgroundObstacle(device: device)
        : null;
    if (background != null) return '--background cannot apply: $background';
    return null;
  }

  /// Why a CDP port cannot be used on [device], or null when it can.
  @internal
  static String? cdpDeviceRefusal(String device) =>
      device == 'chrome' || device == 'web-server'
      ? null
      : '--cdp-port requires --device=chrome or --device=web-server. '
            'Got --device=$device.';

  /// Whether the mode [name] is on: the flag, then the value a restart
  /// [carried], then `[variable]=1`.
  ///
  /// The last two are wishes rather than requests for this one start, so an
  /// [obstacle] turns them into one warning. [modeRefusal] has already
  /// refused a flag that has one.
  static bool _resolveMode(
    DowelContext ctx,
    String name, {
    required String variable,
    required bool? carried,
    required String? obstacle,
  }) {
    final bool? flag = ctx.input.option(name) as bool?;
    if (flag != null) return flag;

    final bool wanted = carried ?? startEnvironment[variable] == '1';
    if (!wanted || obstacle == null) return wanted;
    final String source = carried == null
        ? '$variable=1'
        : 'The $name mode of the prior session';
    ctx.output.warning('$source is ignored: $obstacle');
    return false;
  }

  static const String _slotsVariable = 'DOWEL_START_SLOTS';

  static const Duration _queuePollInterval = Duration(milliseconds: 500);

  /// `DOWEL_START_SLOTS`, or null when it is unset or empty.
  static String? _slotsSetting() {
    final String? value = startEnvironment[_slotsVariable];
    return value == null || value.isEmpty ? null : value;
  }

  /// The refusal for a `DOWEL_START_SLOTS` that is not a positive integer, or
  /// null when it is one or unset.
  ///
  /// [RestartCommand] asks before its stop half, as with [modeRefusal].
  static String? slotsRefusal() {
    final String? value = _slotsSetting();
    if (value == null) return null;
    final int? slots = int.tryParse(value, radix: 10);
    if (slots != null && slots > 0) return null;
    return '$_slotsVariable expects a positive integer, got "$value". Set '
        'e.g. $_slotsVariable=2, or unset it to queue nothing.';
  }

  /// Waits for a start slot, for at most [queueWait], then goes on without
  /// one. Returns null when the caller has to stop with
  /// [DowelCommand.exitTryAgain], after saying why; [untouched] closes that
  /// message.
  ///
  /// Whoever calls this releases the slot of the turn. [slotsRefusal] has
  /// already refused a value that is no number.
  @internal
  static Future<StartTurn?> takeTurn(
    DowelContext ctx, {
    required String untouched,
  }) async {
    final String? setting = _slotsSetting();
    if (setting == null) return (slot: null);

    final int slots = int.parse(setting);
    final String busy = slots == 1
        ? '1 start is running and $_slotsVariable=1 allows no more'
        : '$slots starts are running and $_slotsVariable=$slots allows no more';
    final Stopwatch waited = Stopwatch()..start();
    bool announced = false;
    while (true) {
      final StartLock? slot = await StartLock.tryAcquireSlot(slots);
      if (slot != null) return (slot: slot);

      if (queueWait == Duration.zero) {
        ctx.output.warning(
          'This start is queued: $busy. $untouched Make the same call again '
          'in a few seconds.',
        );
        return null;
      }
      final Duration left = queueWait - waited.elapsed;
      if (left <= Duration.zero) {
        ctx.output.warning(
          'No start slot came free in ${queueWait.inSeconds}s; starting '
          'without a slot.',
        );
        return (slot: null);
      }
      if (!announced) {
        ctx.output.info(
          'Waiting up to ${queueWait.inSeconds}s for a start slot: $busy.',
        );
        announced = true;
      }
      await Future<void>.delayed(
        left < _queuePollInterval ? left : _queuePollInterval,
      );
    }
  }

  /// [turn] is the one a caller already took and will release; without it the
  /// start takes its own.
  @override
  Future<int> handle(
    DowelContext ctx, {
    int? cdpPort,
    int? webPort,
    int? vmServicePort,
    String? device,
    bool? profileStatic,
    bool? headless,
    bool? background,
    bool? sound,
    List<String>? flutterArgs,
    @internal StartTurn? turn,
  }) async {
    // Flag wins, then the value carried from a prior session (RestartCommand
    // passes those), then the default. A restart that fell back to the
    // default web port relaunched onto whichever port a sibling worktree was
    // already holding, and the stop half had already succeeded.
    final resolvedDevice =
        (ctx.input.option('device') as String?) ?? device ?? 'chrome';
    final resolvedWebPort = int.parse(
      (ctx.input.option('port') as String?) ?? '${webPort ?? 3100}',
    );
    final resolvedVmServicePort = int.parse(
      (ctx.input.option('vm-service-port') as String?) ??
          '${vmServicePort ?? 8181}',
    );
    final ddsOn = (ctx.input.option('dds') as bool?) ?? false;
    final resolvedProfileStatic =
        (ctx.input.option('profile-static') as bool?) ?? profileStatic ?? false;
    // Flag wins over the value a restart carried, same as every setting above.
    // The multi-option always parses to a list, so whether it was given is
    // `hasOption`: on the CLI that is `wasParsed`, false when the flag never
    // appears, and an MCP call that sends `"flutter-arg": []` has the key,
    // which is how it clears the carried arguments.
    final List<String> flagFlutterArgs =
        (ctx.input.option('flutter-arg') as List<String>?) ?? const <String>[];
    final List<String> resolvedFlutterArgs = ctx.input.hasOption('flutter-arg')
        ? flagFlutterArgs
        : (flutterArgs ?? const <String>[]);

    // 1. Resolve the CDP port: an explicit --cdp-port flag wins; otherwise the
    //    forwarded `cdpPort` parameter (passed by RestartCommand from prior
    //    state before stop deleted state.json) is the fallback. A bare start
    //    with no flag and no forwarded param leaves it null (non-CDP branch).
    int? resolvedCdpPort = cdpPort;
    final cdpPortRaw = ctx.input.option('cdp-port') as String?;
    if (cdpPortRaw != null) {
      final parsed = int.tryParse(cdpPortRaw);
      if (parsed == null) {
        ctx.output.error(
          '--cdp-port expects an integer port number, got "$cdpPortRaw". '
          'Pass e.g. --cdp-port=9223.',
        );
        return 1;
      }
      resolvedCdpPort = parsed;
    }

    // 2. Resolve --timeout (the VM Service scrape deadline on both branches).
    final timeoutRaw = (ctx.input.option('timeout') as String?) ?? '90';
    final resolvedTimeout = int.tryParse(timeoutRaw);
    if (resolvedTimeout == null) {
      ctx.output.error(
        '--timeout expects an integer number of seconds, got "$timeoutRaw". '
        'Pass e.g. --timeout=120.',
      );
      return 1;
    }
    if (resolvedTimeout <= 0) {
      ctx.output.error(
        '--timeout must be a positive integer (got $resolvedTimeout). '
        'Pass e.g. --timeout=90.',
      );
      return 1;
    }

    // 3. Resolve the window modes and sound, and check the slot limit while
    //    nothing is touched yet.
    final bool hasCdpPort = resolvedCdpPort != null;
    final String? refused =
        modeRefusal(
          ctx.input,
          device: resolvedDevice,
          hasCdpPort: hasCdpPort,
        ) ??
        slotsRefusal();
    if (refused != null) {
      ctx.output.error('$refused Nothing was started.');
      return 1;
    }
    final bool resolvedHeadless = _resolveMode(
      ctx,
      'headless',
      variable: 'DOWEL_HEADLESS',
      carried: headless,
      obstacle: _headlessObstacle(hasCdpPort: hasCdpPort),
    );
    final bool resolvedBackground = _resolveMode(
      ctx,
      'background',
      variable: 'DOWEL_BACKGROUND',
      carried: background,
      obstacle: _backgroundObstacle(device: resolvedDevice),
    );
    // No obstacle: every device may be asked for sound, and a target that
    // cannot be muted is left to the docs rather than warned about each start.
    final bool resolvedSound = _resolveMode(
      ctx,
      'sound',
      variable: 'DOWEL_SOUND',
      carried: sound,
      obstacle: null,
    );

    // 4. From here to the booting record another `start` could not see this
    //    one, so the lock stands in for the record. Each branch releases it
    //    once the record is written; the `finally` covers every earlier exit.
    final StartLock? lock = await StartLock.tryAcquire(_logDir());
    if (lock == null) {
      final String queued = _slotsSetting() == null
          ? ''
          : ' or waiting for a start slot';
      ctx.output.warning(
        'Another `dowel start` for this project is launching the app$queued; '
        'nothing was started. Run `dowel status` in a few seconds to follow '
        'it.',
      );
      return DowelCommand.exitTryAgain;
    }
    try {
      final int? answered = await _refuseOrClearSession(
        ctx,
        reuse: ctx.input.option('reuse') == true
            ? (
                device: resolvedDevice,
                webPort: resolvedWebPort,
                vmServicePort: resolvedVmServicePort,
                cdpPort: resolvedCdpPort,
                dds: ddsOn,
                profileStatic: resolvedProfileStatic,
                headless: resolvedHeadless,
                background: resolvedBackground,
                sound: resolvedSound,
                flutterArgs: resolvedFlutterArgs,
              )
            : null,
      );
      if (answered != null) return answered;

      // 5. The turn covers everything that is spawned, until the app is up
      //    or the start gave up on it.
      StartTurn? ownTurn;
      if (turn == null) {
        ownTurn = await takeTurn(ctx, untouched: 'Nothing was started.');
        if (ownTurn == null) return DowelCommand.exitTryAgain;
      }
      try {
        if (resolvedCdpPort != null) {
          return await _handleCdpBranch(
            ctx: ctx,
            lock: lock,
            device: resolvedDevice,
            webPort: resolvedWebPort,
            vmServicePort: resolvedVmServicePort,
            ddsOn: ddsOn,
            profileStatic: resolvedProfileStatic,
            cdpPort: resolvedCdpPort,
            headless: resolvedHeadless,
            sound: resolvedSound,
            scrapeTimeout: resolvedTimeout,
            extraFlutterArgs: resolvedFlutterArgs,
          );
        }
        return await _handlePlainBranch(
          ctx: ctx,
          lock: lock,
          device: resolvedDevice,
          webPort: resolvedWebPort,
          vmServicePort: resolvedVmServicePort,
          ddsOn: ddsOn,
          profileStatic: resolvedProfileStatic,
          background: resolvedBackground,
          sound: resolvedSound,
          scrapeTimeout: resolvedTimeout,
          extraFlutterArgs: resolvedFlutterArgs,
        );
      } finally {
        await ownTurn?.slot?.release();
      }
    } finally {
      await lock.release();
    }
  }

  /// Returns the exit code to stop with when this project's session is live,
  /// or null when the way is clear, after clearing a session whose app is
  /// gone. A live session is refused, or reused for the [reuse] request.
  ///
  /// A second start used to truncate the live log and replace the FIFO and
  /// the record, leaving the first app running with nothing able to find it.
  Future<int?> _refuseOrClearSession(
    DowelContext ctx, {
    required _StartRequest? reuse,
  }) async {
    final Map<String, dynamic>? state = await _ownSession();
    if (state == null) return null;

    final Object? pid = state['pid'];
    if (pid is! int || !await _isSessionAlive(pid, state)) {
      ctx.output.info(
        'The recorded flutter run (pid $pid) is gone; clearing its session '
        'first.',
      );
      final int cleared = await StopCommand().tearDown(ctx, state);
      return cleared == 0 ? null : cleared;
    }
    if (await isAbandonedCdpStart(state)) {
      ctx.output.info(
        'The start of flutter run (pid $pid) was cut short before it finished; '
        'clearing its session first.',
      );
      final int cleared = await StopCommand().tearDown(ctx, state);
      return cleared == 0 ? null : cleared;
    }

    // Without the log a caller that retries on 75 would retry for good.
    if (isBuilding(state, File('${_logDir()}/flutter-dev.log'))) {
      ctx.output.warning(
        'flutter run (pid $pid) is still building; nothing was started. Run '
        '`dowel status` to follow it, or `dowel stop` to give up on it.',
      );
      return DowelCommand.exitTryAgain;
    }
    if (reuse != null) return _reuseSession(ctx, state, pid, reuse);
    ctx.output.error(
      'This project already has a running app (flutter run pid $pid, device '
      '${state['device']}); nothing was started. Run `dowel hot-restart` to '
      'load new code, `dowel start --reuse` to do so only if it still matches '
      'your options, `dowel restart` to relaunch it, or `dowel stop` to end '
      'it.',
    );
    return 1;
  }

  /// Hot restarts the live app of [state] in place of a start with [request],
  /// or refuses without touching it.
  ///
  /// A hot restart loads Dart code and assets only. Whatever else went into
  /// the build has to be what [request] would build now, and anything that
  /// cannot be told counts as a difference: a refusal costs one restart, a
  /// wrong reuse tests an app nobody asked for.
  Future<int> _reuseSession(
    DowelContext ctx,
    Map<String, dynamic> state,
    int pid,
    _StartRequest request,
  ) async {
    // 1. The app of this project, which `--state` may not have named.
    final String root = StateFile.projectRootFor(Directory.current.path);
    final Object? recordedRoot = state['projectRoot'];
    if (recordedRoot is! String || !_isSameDirectory(root, recordedRoot)) {
      ctx.output.error(
        'The session in ${StateFile.path} was not reused: it runs '
        '${recordedRoot ?? 'an unrecorded project'}, not $root. Name another '
        'session path, or run `dowel restart` to replace that app with this '
        'one.',
      );
      return 1;
    }

    // 2. The same settings, and nothing changed that needs a build.
    final List<String> differences = _settingDifferences(request, state);
    final List<String> reasons = <String>[
      ...differences,
      ..._buildInputChanges(root, state, request),
    ];
    if (reasons.isNotEmpty) {
      final String next = request.dds
          ? '`dowel restart` starts without --dds, so run `dowel stop` and '
                'then this command again.'
          : differences.isEmpty
          ? 'Run `dowel restart` to rebuild it.'
          : 'Run `dowel restart` with the options you want, or `dowel stop` '
                'and then this command again.';
      ctx.output.error(
        'The running app (flutter run pid $pid) was not reused and was left '
        'as it is:\n${reasons.map((String r) => '  - $r\n').join()}$next',
      );
      return 1;
    }

    // 3. Load the current code. This refuses a profile build before it writes
    //    the key.
    final KeystrokeResult restart = await FlutterKeystroke.send(
      FlutterKey.hotRestart,
      state,
    );
    switch (restart.outcome) {
      case KeystrokeOutcome.confirmed:
        break;
      case KeystrokeOutcome.unknown:
        ctx.output.warning(
          'The hot restart has no verdict yet, so the app does not count as '
          'reused. ${restart.message}',
        );
        restart.logLines.forEach(ctx.output.writeln);
        return DowelCommand.exitTryAgain;
      case KeystrokeOutcome.failed || KeystrokeOutcome.noPipe:
        ctx.output.error('The app was not reused. ${restart.message}');
        restart.logLines.forEach(ctx.output.writeln);
        ctx.output.info('Run `dowel restart` to relaunch the app.');
        return 1;
    }

    // 4. Make it the session started last, unless a `stop` took it meanwhile.
    if (!await _stillRecords(pid)) {
      ctx.output.error(
        'The session of flutter run (pid $pid) was stopped or replaced while '
        'it was hot restarted. Run `dowel status` to see what runs now.',
      );
      return 1;
    }
    await StateFile.write(state);

    final String vmServiceUri = state['vmServiceUri'] as String;
    _warnIfVmServicePortIgnored(
      ctx,
      requestedPort: request.vmServicePort,
      vmServiceUri: vmServiceUri,
    );
    if (state['chromePid'] != null) {
      ctx.output.success(
        'chrome pid=${state['chromePid']} (cdpPort=${state['cdpPort']})',
      );
    }
    ctx.output.success('flutter run pid=$pid');
    ctx.output.success('vmServiceUri=$vmServiceUri');
    ctx.output.success('state=${StateFile.path}');
    ctx.output.success('log=${_logDir()}/flutter-dev.log');
    ctx.output.success('reused');
    return 0;
  }

  static bool _isSameDirectory(String a, String b) =>
      Directory(a).existsSync() &&
      Directory(b).existsSync() &&
      FileSystemEntity.identicalSync(a, b);

  /// One line per setting of [request] that [state] records otherwise, or not
  /// at all.
  static List<String> _settingDifferences(
    _StartRequest request,
    Map<String, dynamic> state,
  ) {
    final List<(String option, String key, Object? requested)> settings =
        <(String, String, Object?)>[
          ('device', 'device', request.device),
          ('port', 'webPort', request.webPort),
          ('vm-service-port', 'vmServicePort', request.vmServicePort),
          ('cdp-port', 'cdpPort', request.cdpPort),
          (
            'profile-static',
            'profile',
            request.profileStatic ? 'static' : 'debug',
          ),
          ('dds', 'dds', request.dds),
          ('headless', 'headless', request.headless),
          ('background', 'background', request.background),
          ('sound', 'sound', request.sound),
        ];
    // An older dowel muted nothing and recorded nothing about it, so its
    // silence about `sound` means on, unlike the other keys below.
    final Map<String, dynamic> recorded = <String, dynamic>{
      'sound': true,
      ...state,
    };
    // `start` leaves the key out when no argument was given. The order counts:
    // Flutter takes the last of two equal defines.
    final String recordedArgs = jsonEncode(state['flutterArgs'] ?? <String>[]);
    final String requestedArgs = jsonEncode(request.flutterArgs);
    return <String>[
      for (final (String option, String key, Object? requested) in settings)
        if (!recorded.containsKey(key))
          '--$option: the session does not record it (an older dowel started '
              'the app)'
        else if (recorded[key] != requested)
          '--$option: requested ${requested ?? 'none'}, the app runs with '
              '${recorded[key] ?? 'none'}',
      if (recordedArgs != requestedArgs)
        '--flutter-arg: requested $requestedArgs, the app runs with '
            '$recordedArgs',
    ];
  }

  /// One line per input of the build that may differ from what the app of
  /// [state] was built from, and that a hot restart does not load.
  ///
  /// A file only a person edits is measured against the start of the build, so
  /// an edit made while it ran counts. The few that `flutter run` writes itself
  /// are measured against `readyAt`, or every start would refuse the reuse
  /// after it: `pub get` touches even an unchanged `pubspec.lock` once
  /// `pubspec.yaml` is newer.
  static List<String> _buildInputChanges(
    String root,
    Map<String, dynamic> state,
    _StartRequest request,
  ) {
    DateTime? time(String key) {
      final Object? raw = state[key];
      return raw is String ? DateTime.tryParse(raw) : null;
    }

    final DateTime? startedAt =
        time('buildStartedAt') ?? StopCommand.recordedAt(state);
    final DateTime? readyAt = time('readyAt');
    if (startedAt == null || readyAt == null) {
      return <String>[
        'the session does not record when the app was built (startedAt and '
            'readyAt): an older dowel started it, or its start was cut short',
      ];
    }

    String? changed(String path, DateTime since) {
      final FileStat stat = FileStat.statSync(path);
      final String name = p.relative(path, from: root);
      if (stat.type == FileSystemEntityType.notFound) return '$name is missing';
      return stat.modified.isAfter(since)
          ? '$name changed after the app was built'
          : null;
    }

    final String lockRoot = _lockRoot(root);
    return <String>[
      for (final String package in <String>{root, lockRoot}) ...<String>[
        ?changed(p.join(package, 'pubspec.yaml'), startedAt),
        if (File(p.join(package, 'pubspec_overrides.yaml')).existsSync())
          ?changed(p.join(package, 'pubspec_overrides.yaml'), startedAt),
      ],
      ?changed(p.join(lockRoot, 'pubspec.lock'), readyAt),
      for (final String path in _defineFiles(request.flutterArgs))
        ?changed(p.normalize(p.join(root, path)), startedAt),
      for (final String platform in _platformDirectories(request.device))
        ?_nativeChange(root, platform, startedAt: startedAt, readyAt: readyAt),
    ];
  }

  /// The directory whose `pubspec.lock` resolves the package at [root]: its
  /// own, or the root of the pub workspace it is a member of.
  static String _lockRoot(String root) {
    final File pubspec = File(p.join(root, 'pubspec.yaml'));
    final bool isMember =
        pubspec.existsSync() &&
        RegExp(
          r'^resolution:\s*workspace\b',
          multiLine: true,
        ).hasMatch(pubspec.readAsStringSync());
    if (!isMember) return root;

    String directory = p.dirname(root);
    while (!File(p.join(directory, 'pubspec.lock')).existsSync()) {
      final String parent = p.dirname(directory);
      if (parent == directory) return root;
      directory = parent;
    }
    return directory;
  }

  /// The files [flutterArgs] names with `--dart-define-from-file` or its web
  /// variant. Flutter splits a value on commas.
  static List<String> _defineFiles(List<String> flutterArgs) {
    final RegExp option = RegExp(
      r'^--(?:dart|web)-define-from-file(?:=(.*))?$',
    );
    final List<String> files = <String>[];
    for (int i = 0; i < flutterArgs.length; i++) {
      final RegExpMatch? match = option.firstMatch(flutterArgs[i]);
      if (match == null) continue;
      final String? value =
          match.group(1) ?? flutterArgs.elementAtOrNull(i + 1);
      files.addAll(<String>[...?value?.split(',')]);
    }
    return files;
  }

  /// The platform directories a build for [device] can read. A phone or tablet
  /// is recorded by its id, and Flutter also takes a name or the start of
  /// either (`mac`), so anything but an exact desktop or browser id stands for
  /// all of them.
  static Set<String> _platformDirectories(String device) {
    const Set<String> desktops = <String>{'macos', 'linux', 'windows'};
    if (browserDevices.contains(device)) return const <String>{'web'};
    if (desktops.contains(device)) return <String>{device};
    return const <String>{'ios', 'android', 'web', ...desktops};
  }

  /// Build output, installed dependencies and files that `flutter run` or an
  /// IDE writes at will. `flutter run` derives its own from `pubspec.*`.
  static final RegExp _generatedNative = RegExp(
    r'^(?:\..*|build|Pods|DerivedData|ephemeral|xcuserdata|'
    r'GeneratedPluginRegistrant\..*|generated_plugin.*|'
    r'(?:Flutter-)?Generated\.xcconfig|flutter_export_environment\.sh|'
    r'local\.properties)$',
  );

  /// Project files that `pod install`, Xcode, the Gradle wrapper setup or a
  /// project migration of `flutter run` may write during a build.
  static final RegExp _toolWrittenNative = RegExp(
    r'^(?:Podfile\.lock|Package\.resolved|project\.pbxproj|'
    r'contents\.xcworkspacedata|gradle\.properties|gradlew(?:\.bat)?|'
    r'gradle-wrapper\..*|.*\.xcscheme)$',
  );

  /// The first change found under the [platform] directory of [root], or null.
  static String? _nativeChange(
    String root,
    String platform, {
    required DateTime startedAt,
    required DateTime readyAt,
  }) {
    final Directory top = Directory(p.join(root, platform));
    if (!top.existsSync()) return null;

    final List<Directory> pending = <Directory>[top];
    while (pending.isNotEmpty) {
      final Directory directory = pending.removeLast();
      for (final FileSystemEntity entity in directory.listSync(
        followLinks: false,
      )) {
        final String name = p.basename(entity.path);
        if (_generatedNative.hasMatch(name)) continue;
        if (entity is Directory) {
          pending.add(entity);
          continue;
        }
        final DateTime since = _toolWrittenNative.hasMatch(name)
            ? readyAt
            : startedAt;
        if (entity.statSync().modified.isAfter(since)) {
          return '${p.relative(entity.path, from: root)} changed after the app '
              'was built';
        }
      }
      // A deleted or moved file leaves its trace only here. The build adds
      // entries of its own, hence `readyAt`.
      if (directory.statSync().modified.isAfter(readyAt)) {
        return 'a file was added to or removed from '
            '${p.relative(directory.path, from: root)} after the app was built';
      }
    }
    return null;
  }

  /// This project's own session (or the one the caller named), or null when
  /// there is none. Unlike [StateFile.read] it never falls back to the shared
  /// pointer, which describes whichever project started last. A record that is
  /// not JSON reads as absent, as it does there.
  Future<Map<String, dynamic>?> _ownSession() async {
    try {
      final Object? record = jsonDecode(
        await File(StateFile.path).readAsString(),
      );
      return record is Map<String, dynamic> ? record : null;
    } on PathNotFoundException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Whether [pid] is alive and still the process [state] recorded.
  ///
  /// True when its age cannot be read: a wrong refusal costs one `stop`, a
  /// wrong "gone" replaces a live session.
  static Future<bool> _isSessionAlive(
    int pid,
    Map<String, dynamic> state,
  ) async {
    if (pid <= 1 || !startIsAlive(pid)) return false;
    final DateTime? recorded = StopCommand.recordedAt(state);
    if (recorded == null) return true;
    try {
      return !await _reaper().startedAfter(pid, recorded);
    } on ProcessException {
      return true;
    } on FormatException {
      return true;
    }
  }

  /// Whether [state] is a `--cdp-port` start whose own process is gone before
  /// it finished. Waiting does not help then: the web server announces a VM
  /// Service only to a browser, and that process was the one to open it. A
  /// native build gets ready without its starter, and a session that never
  /// recorded one (an older dowel) cannot be told, so neither counts.
  static Future<bool> isAbandonedCdpStart(Map<String, dynamic> state) async {
    final Object? starterPid = state['starterPid'];
    return state['booting'] == true &&
        state['cdpPort'] != null &&
        starterPid is int &&
        !await _isSessionAlive(starterPid, state);
  }

  /// Whether the app of [state] is still building, going by its [log] too: a
  /// start cut short by its caller leaves `booting` set after the app is up.
  static bool isBuilding(Map<String, dynamic> state, File log) =>
      state['booting'] == true && vmServiceUriFromLog(log) == null;

  /// Whether this project's session still records [pid]. A `stop` or a
  /// `restart` from elsewhere can take it while a start waits, and what is on
  /// disk then belongs to another app.
  Future<bool> _stillRecords(int pid) async =>
      (await _ownSession())?['pid'] == pid;

  static ProcessGroupReaper _reaper() {
    return ProcessGroupReaper(
      kill: (int pid, ProcessSignal signal) => cdpKillPid(pid, signal),
      run: (String executable, List<String> arguments) =>
          cdpProcessRunner(executable, arguments),
      isPortFree: cdpPortProbe,
      grace: cdpReapGrace,
    );
  }

  static String _replacedMessage(int childPid) =>
      'The session of flutter run (pid $childPid) was stopped or replaced '
      'while it was starting. Run `dowel status` to see what runs now.';

  /// Handles a start without `--cdp-port`: spawn, record, scrape, complete
  /// the record. Releases [lock] once the booting record is written.
  Future<int> _handlePlainBranch({
    required DowelContext ctx,
    required StartLock lock,
    required String device,
    required int webPort,
    required int vmServicePort,
    required bool ddsOn,
    required bool profileStatic,
    required bool background,
    required bool sound,
    required int scrapeTimeout,
    required List<String> extraFlutterArgs,
  }) async {
    final isChromeTarget = device == 'chrome';
    final logFile = File('${_logDir()}/flutter-dev.log');
    await logFile.parent.create(recursive: true);
    await logFile.writeAsString('');

    final fifoPath = '${_logDir()}/flutter-dev.fifo';
    await _ensureFifo(fifoPath);

    final argv = flutterArgsFor(
      device: device,
      webPort: webPort,
      vmServicePort: vmServicePort,
      ddsOn: ddsOn,
      isChromeTarget: isChromeTarget,
      profileStatic: profileStatic,
      muted: !sound,
      extra: extraFlutterArgs,
    );

    final process = await _spawnFlutterWrapper(
      flutterArgs: argv,
      fifoPath: fifoPath,
      logFile: logFile,
      sound: sound,
      pathPrefix: background ? await _writeOpenScript() : null,
    );

    final pids = await _scrapeTwoPids(process);
    final holderPid = pids['HOLDER'];
    final childPid = pids['FLUTTER'];
    if (holderPid == null || childPid == null) {
      throw StateError(
        'Failed to capture child PIDs from start wrapper: $pids',
      );
    }

    // Record the session BEFORE the scrape. The scrape is the longest thing
    // this command waits for, and a caller that gives up first used to leave
    // the app running with nothing written down.
    final Map<String, dynamic> booting = bootingState(
      pid: childPid,
      stdinPipe: fifoPath,
      stdinHolderPid: holderPid,
      webPort: webPort,
      vmServicePort: vmServicePort,
      profileStatic: profileStatic,
      device: device,
      chromePid: null,
      tmpProfileDir: null,
      cdpPort: null,
      dds: ddsOn,
      background: background,
      sound: sound,
      flutterArgs: extraFlutterArgs,
    );
    await StateFile.write(booting);
    await lock.release();

    final String vmServiceUri;
    try {
      vmServiceUri = await _runVmServiceScrape(logFile, scrapeTimeout);
    } on TimeoutException {
      return _reportScrapeTimeout(
        ctx,
        childPid: childPid,
        holderPid: holderPid,
        fifoPath: fifoPath,
        timeoutSeconds: scrapeTimeout,
        logFile: logFile,
      );
    }

    // A replacement session logs to the same file, so the URI can be its own.
    if (!await _stillRecords(childPid)) {
      ctx.output.error(_replacedMessage(childPid));
      return 1;
    }
    await StateFile.write(readyState(booting, vmServiceUri: vmServiceUri));

    _warnIfVmServicePortIgnored(
      ctx,
      requestedPort: vmServicePort,
      vmServiceUri: vmServiceUri,
    );
    ctx.output.success('flutter run pid=$childPid');
    ctx.output.success('vmServiceUri=$vmServiceUri');
    ctx.output.success('state=${StateFile.path}');
    ctx.output.success('log=${logFile.path}');
    return 0;
  }

  /// Reports a scrape that ran out of time on the plain branch.
  ///
  /// A first native build (CocoaPods, SwiftPM, Gradle) routinely outlasts the
  /// default 90s, and the app keeps building after this command returns: the
  /// booting session stays on disk, and the next connected command reads the
  /// URI back from the log. So a live `flutter run` is "not ready yet"
  /// ([DowelCommand.exitTryAgain]), not a failure. A `flutter run` that is
  /// gone exited before announcing a URI, almost always a build error, and the
  /// log is where it says why. Its session is taken down with it (the FIFO
  /// holder, the FIFO, the record) so `status` does not report a dead app as
  /// booting; the log stays.
  Future<int> _reportScrapeTimeout(
    DowelContext ctx, {
    required int childPid,
    required int holderPid,
    required String fifoPath,
    required int timeoutSeconds,
    required File logFile,
  }) async {
    if (!startIsAlive(childPid)) {
      if (!await _stillRecords(childPid)) {
        ctx.output.error(_replacedMessage(childPid));
        return 1;
      }
      cdpKillPid(holderPid);
      final File fifo = File(fifoPath);
      if (fifo.existsSync()) await fifo.delete();
      await StateFile.delete();
      ctx.output.error(
        'flutter run (pid $childPid) exited before announcing a VM Service '
        'URI. See ${logFile.path} for the reason.',
      );
      return 1;
    }
    ctx.output.warning(
      'flutter run (pid $childPid) is still building after ${timeoutSeconds}s '
      'and has not announced a VM Service URI yet. The session is recorded: '
      'run `dowel status`, or retry a connected command once the build '
      'finishes. Pass --timeout=<seconds> to wait longer. Log: '
      '${logFile.path}',
    );
    return DowelCommand.exitTryAgain;
  }

  static String _cdpPortBusyMessage(int cdpPort) =>
      'CDP port $cdpPort is already in use; pass --cdp-port <free-port> '
      'or free it before running start.';

  /// The argv of the Chrome that opens [url].
  static List<String> _chromeArgs({
    required int cdpPort,
    required String profileDir,
    required bool headless,
    required bool sound,
    required String url,
  }) => <String>[
    // CDP wiring (load-bearing for tapir + this start command).
    '--remote-debugging-port=$cdpPort',
    '--remote-allow-origins=*',
    '--user-data-dir=$profileDir',
    // Tells Chrome it is automated. Shows the "Chrome is being controlled
    // by automated test software" banner and implies several behaviors
    // that quiet first-run noise without us listing each one.
    '--enable-automation',
    // First-run flow + default-browser prompt (fresh tmp profile would
    // trigger a Welcome tab in front of the app).
    '--no-first-run',
    '--no-default-browser-check',
    // Save-password + autofill prompts (Flutter web forms trigger these
    // and the popups can intercept tapir:tap on the underlying widget).
    '--disable-save-password-bubble',
    '--password-store=basic',
    '--use-mock-keychain',
    // MacAppCodeSignClone: on macOS Chrome copies its own bundle into the
    // user temp folder at every launch and a killed Chrome never removes
    // it, so each `start` would leave one behind.
    '--disable-features=AutofillServerCommunication,PasswordLeakDetection,'
        'PasswordManagerOnboarding,Translate,MediaRouter,OptimizationHints,'
        'InterestFeedContentSuggestions,CalculateNativeWinOcclusion,'
        'GlobalMediaControls,DestroyProfileOnBrowserClose,'
        'AcceptCHFrame,AvoidUnnecessaryBeforeUnloadCheckSync,'
        'MacAppCodeSignClone',
    // Misc noise suppression. None of these change user-observable app
    // behavior; they only quiet Chrome internals so automation is clean.
    '--disable-translate',
    '--disable-sync',
    '--disable-background-networking',
    '--disable-default-apps',
    '--disable-extensions',
    '--disable-component-extensions-with-background-pages',
    '--disable-client-side-phishing-detection',
    '--disable-hang-monitor',
    '--disable-popup-blocking',
    '--disable-prompt-on-repost',
    '--disable-domain-reliability',
    '--metrics-recording-only',
    '--no-pings',
    '--no-service-autorun',
    // Performance: keep timers + renderer active when window not focused
    // so tapir actions land on a live frame.
    '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding',
    '--disable-backgrounding-occluded-windows',
    '--disable-ipc-flooding-protection',
    if (headless) ...<String>['--headless=new', '--window-size=1440,900'],
    if (!sound) _noAudioSwitch,
    url,
  ];

  /// Handles the `--cdp-port=N` branch: validate, run flutter on web-server,
  /// record the session, launch Chrome on the served app, scrape the VM
  /// Service URI, complete the record. Releases [lock] once the booting record
  /// is written.
  Future<int> _handleCdpBranch({
    required DowelContext ctx,
    required StartLock lock,
    required String device,
    required int webPort,
    required int vmServicePort,
    required bool ddsOn,
    required bool profileStatic,
    required int cdpPort,
    required bool headless,
    required bool sound,
    int scrapeTimeout = 90,
    List<String> extraFlutterArgs = const <String>[],
  }) async {
    // 1. Validate device value: only chrome (default) and web-server accepted.
    final String? wrongDevice = cdpDeviceRefusal(device);
    if (wrongDevice != null) {
      ctx.output.error(wrongDevice);
      return 1;
    }

    // 2. Probe Flutter SDK version via flutter --version --machine, gate at
    //    3.30.0 (flutter/flutter#170612 activation floor).
    final sdkProbe = await _probeFlutterSdkVersion();
    if (sdkProbe == null || compareSemver(sdkProbe, _minCdpSdkVersion) < 0) {
      final detected = sdkProbe ?? 'unknown';
      ctx.output.error(
        'Flutter SDK $detected is older than $_minCdpSdkVersion. CDP commands '
        'require the WebSocket hot reload fix from flutter/flutter#170612. '
        'Run `flutter upgrade`.',
      );
      return 1;
    }

    // 3. Resolve the Chrome binary.
    final chromeBinary = cdpChromeBinaryResolver(
      Platform.environment['DOWEL_CHROME_BIN'],
    );
    if (chromeBinary == null) {
      ctx.output.error(
        'Chrome binary not found. macOS expects /Applications/Google Chrome.app; '
        'Linux expects google-chrome on PATH; Windows out of scope (V1 POSIX-only).',
      );
      return 1;
    }

    // 4. Probe web port availability before spawning anything, so a busy port
    //    fails here rather than somewhere in the log of `flutter run`.
    final webPortFree = await cdpPortProbe(webPort);
    if (!webPortFree) {
      ctx.output.error(
        'Port $webPort is already in use. Run `dowel stop` to free it or '
        'pass a different --port value.',
      );
      return 1;
    }

    // 4b. The same for the CDP port, while a busy one costs no build yet.
    if (!await cdpPortProbe(cdpPort)) {
      ctx.output.error(_cdpPortBusyMessage(cdpPort));
      return 1;
    }

    // 5. Build flutter argv: always -d web-server here (chrome target would
    //    auto-launch its own conflicting Chrome).
    final logFile = File('${_logDir()}/flutter-dev.log');
    final fifoPath = '${_logDir()}/flutter-dev.fifo';
    final tmpProfileDir =
        '${cdpTmpProfileDirRoot ?? '/tmp'}/dowel-chrome-$cdpPort';

    final flutterArgs = flutterArgsFor(
      device: 'web-server',
      webPort: webPort,
      vmServicePort: vmServicePort,
      ddsOn: ddsOn,
      isChromeTarget: true,
      webExperimentalHotReload: passesWebHotReloadFlag(sdkProbe),
      extra: extraFlutterArgs,
    );

    // The handles + captured PIDs are held nullable so the failure-cleanup
    // catch can reap whatever was already spawned, regardless of which step
    // (log/FIFO setup, PID capture, Chrome, scrape) threw. A signal throws
    // from the long waits and from the checks between the steps only: a spawn
    // it hits is finished first, or its process would have no pid to reap.
    Process? flutterProcess;
    Process? chromeProcess;
    int? holderPid;
    int? childPid;
    bool recorded = false;
    final _StartInterrupt interrupt = _StartInterrupt();
    try {
      // 6. Prepare the log file + FIFO.
      await logFile.parent.create(recursive: true);
      await logFile.writeAsString('');
      await _ensureFifo(fifoPath);
      interrupt.check();

      // 7. Spawn flutter with the existing FIFO wrapper pattern.
      flutterProcess = await _spawnFlutterWrapper(
        flutterArgs: flutterArgs,
        fifoPath: fifoPath,
        logFile: logFile,
        sound: sound,
      );

      final pids = await _scrapeTwoPids(flutterProcess);
      holderPid = pids['HOLDER'];
      childPid = pids['FLUTTER'];
      if (holderPid == null || childPid == null) {
        throw StateError(
          'Failed to capture child PIDs from start wrapper: $pids',
        );
      }

      // 8. Record the session BEFORE the waits. The web compile is the longest
      //    of them, so `stop` and a second start can see this one during it.
      Map<String, dynamic> booting = bootingState(
        pid: childPid,
        stdinPipe: fifoPath,
        stdinHolderPid: holderPid,
        webPort: webPort,
        vmServicePort: vmServicePort,
        profileStatic: profileStatic,
        device: device,
        chromePid: null,
        tmpProfileDir: tmpProfileDir,
        cdpPort: cdpPort,
        dds: ddsOn,
        headless: headless,
        sound: sound,
        flutterArgs: extraFlutterArgs,
        starterPid: pid,
      );
      await StateFile.write(booting);
      recorded = true;
      await lock.release();

      // 9. Wait for the web server to be ready (look for "is being served at"
      //    line in the log).
      await interrupt.during(
        _runWebServerReadyWait(logFile, scrapeTimeout, flutterPid: childPid),
      );

      // 10. Launch Chrome on the app. A replacement session or a stranger may
      //     hold the CDP port since the build began: Chrome would open its tab
      //     in the browser that already uses the profile, and the probe would
      //     take that other browser for ours.
      if (!await _stillRecords(childPid)) {
        throw StateError(_replacedMessage(childPid));
      }
      if (!await cdpPortProbe(cdpPort)) {
        throw StateError(_cdpPortBusyMessage(cdpPort));
      }
      interrupt.check();
      chromeProcess = await cdpProcessStarter(
        chromeBinary,
        _chromeArgs(
          cdpPort: cdpPort,
          profileDir: tmpProfileDir,
          headless: headless,
          sound: sound,
          url: 'http://localhost:$webPort/',
        ),
        mode: ProcessStartMode.detached,
      );

      // 11. Record Chrome before the probe, so `stop` finds it from here on.
      if (!await _stillRecords(childPid)) {
        throw StateError(_replacedMessage(childPid));
      }
      booting = _withChrome(booting, chromeProcess.pid);
      await StateFile.write(booting);
      await interrupt.during(_probeLaunchedChrome(cdpPort));

      // 12. Scrape the VM Service URI emitted by DWDS once Chrome connected,
      //     and complete the record, unless a replacement session (which logs
      //     to the same file) took it meanwhile.
      final vmServiceUri = await interrupt.during(
        _runVmServiceScrape(logFile, scrapeTimeout),
      );
      if (!await _stillRecords(childPid)) {
        throw StateError(_replacedMessage(childPid));
      }
      await StateFile.write(readyState(booting, vmServiceUri: vmServiceUri));
      interrupt.check();

      _warnIfVmServicePortIgnored(
        ctx,
        requestedPort: vmServicePort,
        vmServiceUri: vmServiceUri,
      );
      ctx.output.success('chrome pid=${chromeProcess.pid} (cdpPort=$cdpPort)');
      ctx.output.success('flutter run pid=$childPid');
      ctx.output.success('vmServiceUri=$vmServiceUri');
      ctx.output.success('state=${StateFile.path}');
      ctx.output.success('log=${logFile.path}');
      return 0;
    } catch (error) {
      // 13. Reap everything launched above so a failure leaks no Chrome, no
      //     flutter web-server, no orphaned frontend_server, no FIFO, no tmp
      //     profile dir, no session record, and holds none of the ports the
      //     retry that usually follows will bind. The error surfaced to the
      //     operator is the ORIGINAL throw, never a cleanup error.
      final bool interrupted = error is _StartInterrupted;
      if (!interrupted) {
        // A TimeoutException prints its Duration first; the message already
        // names the deadline.
        final Object reason = error is TimeoutException
            ? (error.message ?? error)
            : error;
        ctx.output.error('CDP start failed after launch: $reason');
      }
      try {
        await _reapAfterCdpFailure(
          ctx: ctx,
          flutterProcess: flutterProcess,
          holderPid: holderPid,
          childPid: childPid,
          chromeProcess: chromeProcess,
          webPort: webPort,
          cdpPort: cdpPort,
          fifoPath: fifoPath,
          tmpProfileDir: tmpProfileDir,
          recorded: recorded,
        );
        // After the reap: whoever sent the signal may have closed the pipe
        // this writes to, and that error would end the process.
        if (interrupted) {
          ctx.output.warning('The start was interrupted: $error.');
        }
      } finally {
        // Ends the process here rather than by returning the code: the MCP
        // server runs this too, and the handler took the signal from it.
        interrupt.endProcessIfSignalled();
      }
      return interrupt.exitCode ?? 1;
    } finally {
      await interrupt.cancel();
    }
  }

  /// Waits until the Chrome this start launched answers on [cdpPort].
  Future<void> _probeLaunchedChrome(int cdpPort) async {
    try {
      await cdpChromeProber(cdpPort, const Duration(seconds: 10));
    } catch (_) {
      throw StateError(
        'Chrome failed to open debug port $cdpPort. Is Chrome installed?',
      );
    }
  }

  /// Reaps every child the CDP branch spawned, invoked only from the
  /// failure-cleanup catch in [_handleCdpBranch], with the same
  /// [ProcessGroupReaper] `stop` uses: the flutter tool's group (its holder
  /// and `frontend_server` included) and Chrome's group, each SIGTERMed,
  /// waited on, SIGKILLed when still there, with the web and CDP ports waited
  /// on as well. A SIGTERM to the tool pid alone used to return at once and
  /// orphan `frontend_server` to pid 1, where it kept compiling.
  ///
  /// Anything left behind is a warning; the file cleanup that follows is
  /// individually guarded so a missing FIFO or a locked profile dir never
  /// replaces the original error surfaced upstream.
  ///
  /// With [recorded] the session goes last, under two exceptions: a session
  /// that another start has replaced since keeps its record, FIFO and profile
  /// dir, and a flutter tool that outlived SIGKILL keeps its record, as it
  /// does under `stop`, so it can still be found.
  Future<void> _reapAfterCdpFailure({
    required DowelContext ctx,
    required Process? flutterProcess,
    required int? holderPid,
    required int? childPid,
    required Process? chromeProcess,
    required int webPort,
    required int cdpPort,
    required String fifoPath,
    required String tmpProfileDir,
    required bool recorded,
  }) async {
    final ProcessGroupReaper reaper = _reaper();
    bool flutterSurvived = false;

    // 1. The flutter tool's group. Without the captured PIDs the wrapper
    //    shell is the only handle, and it shares the same group while alive.
    final int? flutterPid = childPid ?? flutterProcess?.pid;
    if (flutterPid != null) {
      final ReapResult flutter = await reaper.reap(
        flutterPid,
        ports: <int>[webPort],
      );
      _warnUnreaped(ctx, 'flutter run pid=$flutterPid', flutter);
      flutterSurvived = flutter.outcome == ReapOutcome.survived;
      // The holder dies with the group; only a pid-only reap misses it.
      if (flutter.pgid == null && holderPid != null) {
        cdpKillPid(holderPid, ProcessSignal.sigterm);
      }
    }

    // 2. Chrome's group: its renderer and GPU helpers, and the CDP port.
    if (chromeProcess != null) {
      final ReapResult chrome = await reaper.reap(
        chromeProcess.pid,
        ports: <int>[cdpPort],
      );
      _warnUnreaped(ctx, 'Chrome pid=${chromeProcess.pid}', chrome);
    }

    // 3. Delete the FIFO file, unless it is a replacement session's by now.
    if (recorded && childPid != null && !await _stillRecords(childPid)) return;
    try {
      final fifo = File(fifoPath);
      if (fifo.existsSync()) fifo.deleteSync();
    } catch (_) {
      // Non-fatal: a stale FIFO is harmless.
    }

    // 4. Delete the tmp profile dir (mirrors _reapChrome's rm). It is named
    //    after the CDP port, so without a Chrome of our own it can be the one
    //    of whoever took that port.
    if (chromeProcess != null) {
      try {
        final dir = Directory(tmpProfileDir);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } catch (_) {
        // Non-fatal: a stale profile directory is not worth surfacing.
      }
    }

    // 5. Delete the record, last: until then a new start reads it as a dead
    //    session and clears the same leftovers.
    if (!recorded) return;
    if (flutterSurvived) {
      ctx.output.warning(
        'The session is kept so `dowel stop` can be run on it.',
      );
      return;
    }
    await StateFile.delete();
  }

  /// Warns about whatever a failure-path reap of [label] left behind.
  void _warnUnreaped(DowelContext ctx, String label, ReapResult result) {
    if (result.outcome == ReapOutcome.survived) {
      ctx.output.warning('$label is still alive after SIGKILL.');
    }
    if (result.outcome == ReapOutcome.unverified) {
      ctx.output.warning(
        'Could not list processes (${result.listingError}); sent SIGTERM to '
        '$label only, so its children may outlive it.',
      );
    }
    for (final int port in result.boundPorts) {
      ctx.output.warning(
        'Port $port is still bound after reaping $label; a retry on it fails '
        'until it is freed.',
      );
    }
  }

  /// Spawns the FIFO-wrapped flutter run process. Common to both the default
  /// and the --cdp-port branches. [pathPrefix] is a directory put first on the
  /// PATH of `flutter run`, and of nothing else. Without [sound] `flutter run`
  /// gets `DOWEL_MUTED=1`; with it the variable is removed, or an inherited one
  /// would mute the app anyway.
  Future<Process> _spawnFlutterWrapper({
    required List<String> flutterArgs,
    required String fifoPath,
    required File logFile,
    required bool sound,
    String? pathPrefix,
  }) async {
    // Two background processes:
    // 1. `tail -f /dev/null > fifo` holds the FIFO write end open so flutter
    //    run's stdin does not EOF when the keystroke writer closes.
    // 2. `nohup flutter run ... < fifo` reads from the FIFO on stdin.
    final wrapperArgs = <String>['nohup', 'flutter', ...flutterArgs];
    // `${PATH:+...}` because an empty PATH entry means the working directory.
    final String pathAssignment = pathPrefix == null
        ? ''
        : 'PATH=${shellQuoteTokens([pathPrefix])}"\${PATH:+:\$PATH}" ';
    // After the holder, so only what `flutter run` starts sees it.
    final String muteStatement = sound
        ? 'unset DOWEL_MUTED'
        : 'export DOWEL_MUTED=1';
    return await cdpProcessStarter('sh', <String>[
      '-c',
      'tail -f /dev/null > ${shellQuoteTokens([fifoPath])} & echo HOLDER=\$! ; '
          '$muteStatement ; '
          '$pathAssignment${shellQuoteTokens(wrapperArgs)} < ${shellQuoteTokens([fifoPath])} >> ${shellQuoteTokens([logFile.path])} 2>&1 & echo FLUTTER=\$!',
    ], mode: ProcessStartMode.detachedWithStdio);
  }

  /// The `open` that `--background` puts first on the PATH of `flutter run`.
  ///
  /// Flutter foregrounds a macOS app with `open <path>.app` once it has
  /// attached (`MacOSDevice.onAttached` in flutter_tools); `-g` opens it
  /// without that. Every other call (`open -a Simulator`, `open <url>`)
  /// passes through unchanged. [openPath] is absolute, or the script would
  /// find itself; only a test passes another one.
  @visibleForTesting
  static String openScript({String openPath = '/usr/bin/open'}) {
    final String open = shellQuoteTokens(<String>[openPath]);
    return '#!/bin/sh\n'
        '# Written by `dowel start --background`.\n'
        'case "\$#:\$1" in\n'
        '  1:*://*) ;;\n'
        '  1:*.app) exec $open -g "\$1" ;;\n'
        'esac\n'
        'exec $open "\$@"\n';
  }

  /// The directory the [openScript] is written to. Absolute, because the
  /// session path may be relative and `flutter run` starts tools in other
  /// working directories.
  static String _openScriptDir() =>
      '${Directory(_logDir()).absolute.path}/open-g';

  /// Writes the [openScript] and returns its directory.
  ///
  /// The directory goes first on a PATH, so it is made anew: whatever stood
  /// there could shadow a tool that `flutter run` calls. The script is
  /// executable before the rename gives it its name.
  static Future<String> _writeOpenScript() async {
    final Directory directory = Directory(_openScriptDir());
    if (await directory.exists()) await directory.delete(recursive: true);
    await directory.create(recursive: true);

    final File staged = File('${directory.path}/open.tmp');
    await staged.writeAsString(openScript());
    final ProcessResult chmod = await cdpProcessRunner('chmod', <String>[
      '700',
      directory.path,
      staged.path,
    ]);
    if (chmod.exitCode != 0) {
      throw StateError('chmod failed on ${staged.path}: ${chmod.stderr}');
    }
    await staged.rename('${directory.path}/open');
    return directory.path;
  }

  /// Creates the FIFO at [path]. Delegates to a test seam when [cdpFifoMaker]
  /// is set; otherwise calls `mkfifo` via [cdpProcessRunner].
  Future<void> _ensureFifo(String path) async {
    final fifoFile = File(path);
    if (fifoFile.existsSync()) await fifoFile.delete();
    final maker = cdpFifoMaker;
    if (maker != null) {
      await maker(path);
      return;
    }
    final mkfifoResult = await cdpProcessRunner('mkfifo', <String>[path]);
    if (mkfifoResult.exitCode != 0) {
      throw StateError(
        'mkfifo failed (Windows not yet supported; V1 is POSIX-only): '
        '${mkfifoResult.stderr}',
      );
    }
  }

  /// Runs the web-server readiness wait, honoring the test seam when set.
  Future<void> _runWebServerReadyWait(
    File logFile,
    int timeoutSeconds, {
    int? flutterPid,
  }) {
    final waiter = cdpWebServerReadyWaiter;
    if (waiter != null) return waiter(logFile, timeoutSeconds);
    return _waitForWebServerReady(
      logFile,
      timeoutSeconds,
      flutterPid: flutterPid,
    );
  }

  /// Test-only entry to the live web-server readiness loop, the production
  /// path the [cdpWebServerReadyWaiter] seam otherwise bypasses.
  @visibleForTesting
  Future<void> waitForWebServerReadyForTest(
    File logFile,
    int timeoutSeconds, {
    int? flutterPid,
  }) => _waitForWebServerReady(logFile, timeoutSeconds, flutterPid: flutterPid);

  /// Wait until the web-server log emits "is being served at" so the URL
  /// is bound before Chrome opens it.
  ///
  /// Bounded by the resolved `--timeout`, like the scrape that follows. A
  /// literal 60 s used to fail a start whose web compile ran long under load
  /// although `--timeout` allowed more.
  ///
  /// With [flutterPid], a `flutter run` that has exited without serving ends
  /// the wait at once and the error carries the first lines of its log. Without
  /// that, a usage error such as a rejected option showed only the timeout,
  /// minutes later, and the cause stayed in the log.
  Future<void> _waitForWebServerReady(
    File logFile,
    int timeoutSeconds, {
    int? flutterPid,
  }) async {
    final deadline = DateTime.now().add(Duration(seconds: timeoutSeconds));
    while (DateTime.now().isBefore(deadline)) {
      final content = logFile.existsSync() ? logFile.readAsStringSync() : '';
      if (content.contains('is being served at')) return;
      if (flutterPid != null && !startIsAlive(flutterPid)) {
        // The process can write its last lines between the read above and the
        // liveness check, so read once more before judging the log.
        final String finalContent = logFile.existsSync()
            ? logFile.readAsStringSync()
            : '';
        if (finalContent.contains('is being served at')) return;
        throw StateError(
          'flutter run exited before the web server was ready (pid '
          '$flutterPid). First lines of ${logFile.path}:\n'
          '${_firstLogLines(finalContent)}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw StateError(
      'Timed out after ${timeoutSeconds}s waiting for "is being served at" in '
      '${logFile.path}.',
    );
  }

  /// The first non-empty lines of [log], for an error that has to name its cause.
  static String _firstLogLines(String log, {int count = 5}) {
    final List<String> lines = log
        .split('\n')
        .map((String line) => line.trim())
        .where((String line) => line.isNotEmpty)
        .take(count)
        .toList(growable: false);
    return lines.isEmpty ? '(the log is empty)' : lines.join('\n');
  }

  /// Runs the VM Service URI scrape, honoring the test seam when set.
  /// [timeoutSeconds] caps the scrape loop; the production implementation
  /// uses it as the deadline, while the test seam ignores it.
  Future<String> _runVmServiceScrape(File logFile, int timeoutSeconds) {
    final scraper = cdpVmServiceScraper;
    if (scraper != null) return scraper(logFile);
    return _scrapeVmServiceUriFromFile(logFile, timeoutSeconds);
  }

  /// Probes `flutter --version --machine` and extracts `frameworkVersion`.
  /// Returns null on parse failure or when the flutter binary is missing.
  Future<String?> _probeFlutterSdkVersion() async {
    try {
      final result = await cdpProcessRunner('flutter', <String>[
        '--version',
        '--machine',
      ]);
      if (result.exitCode != 0) return null;
      final raw = result.stdout;
      final text = raw is String ? raw : utf8.decode(raw as List<int>);
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) return null;
      final version = decoded['frameworkVersion'];
      return version is String ? version : null;
    } catch (_) {
      return null;
    }
  }

  /// Compares two semver-ish strings by numeric segments only. Strips dev /
  /// build suffixes (everything after the first `-`). Returns negative if
  /// [a] < [b], 0 if equal, positive if [a] > [b]. Pads missing segments
  /// with 0 so `3.30` compares equal to `3.30.0`.
  @visibleForTesting
  static int compareSemver(String a, String b) {
    final aSegments = _semverSegments(a);
    final bSegments = _semverSegments(b);
    final length = aSegments.length > bSegments.length
        ? aSegments.length
        : bSegments.length;
    for (var i = 0; i < length; i++) {
      final aV = i < aSegments.length ? aSegments[i] : 0;
      final bV = i < bSegments.length ? bSegments[i] : 0;
      if (aV != bV) return aV - bV;
    }
    return 0;
  }

  static List<int> _semverSegments(String version) {
    final core = version.split('-').first;
    return core
        .split('.')
        .map((s) => int.tryParse(s) ?? 0)
        .toList(growable: false);
  }

  /// Resolves the Chrome binary path: the `DOWEL_CHROME_BIN` override, then
  /// the macOS canonical bundle, then Linux PATH lookup. Returns null on
  /// Windows or when no candidate exists. [envOverride] carries
  /// `DOWEL_CHROME_BIN`.
  @visibleForTesting
  static String? Function(String? envOverride) get defaultChromeBinary =>
      (envOverride) => resolveChromeBinary(
        isMacOs: Platform.isMacOS,
        isLinux: Platform.isLinux,
        macAppExists: (p) => File(p).existsSync(),
        pathLookup: _whichPosix,
        envOverride: envOverride,
      );

  /// Pure resolver for testability: a non-empty [envOverride] first, then the
  /// macOS bundle path, then Linux PATH `google-chrome`, otherwise null.
  /// Injects platform booleans and lookup functions so the real Platform /
  /// File / which dependencies stay out of unit tests.
  @visibleForTesting
  static String? resolveChromeBinary({
    required bool isMacOs,
    required bool isLinux,
    required bool Function(String) macAppExists,
    required String? Function(String) pathLookup,
    String? envOverride,
  }) {
    if (envOverride != null && envOverride.isNotEmpty) return envOverride;
    const macPath =
        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
    if (isMacOs && macAppExists(macPath)) return macPath;
    if (isLinux) {
      final found = pathLookup('google-chrome');
      if (found != null) return found;
    }
    return null;
  }

  /// POSIX `which`-style lookup. Returns absolute path when binary is on PATH,
  /// null otherwise. Windows always returns null (V1 POSIX-only).
  static String? _whichPosix(String binary) {
    if (Platform.isWindows) return null;
    try {
      final result = Process.runSync('which', <String>[binary]);
      if (result.exitCode != 0) return null;
      final out = (result.stdout as String).trim();
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  /// Production Chrome probe: polls /json/version with retry on
  /// SocketException, throws on HTTP 404 or timeout. Inline duplicate of
  /// tapir's ChromeFinder.probe algorithm (avoids inverted
  /// cross-package dependency).
  @visibleForTesting
  static Future<void> Function(int, Duration) get defaultChromeProbe =>
      (port, timeout) async {
        final sw = Stopwatch()..start();
        const interval = Duration(milliseconds: 250);
        while (sw.elapsed < timeout) {
          try {
            final client = HttpClient();
            try {
              final req = await client.getUrl(
                Uri.parse('http://localhost:$port/json/version'),
              );
              final resp = await req.close();
              if (resp.statusCode == 200) {
                await resp.drain<void>();
                return;
              }
              if (resp.statusCode == 404) {
                throw StateError(
                  'Port $port is open but does not serve Chrome DevTools '
                  'Protocol. Is it the right Chrome instance?',
                );
              }
              await resp.drain<void>();
            } finally {
              client.close(force: true);
            }
          } on SocketException {
            // Connection refused: Chrome not up yet, retry.
          }
          await Future<void>.delayed(interval);
        }
        throw StateError(
          'Timed out after ${timeout.inSeconds}s waiting for Chrome on '
          'port $port.',
        );
      };

  /// The notice for a `--vm-service-port` the device did not honour, or null
  /// when [vmServiceUri] already carries [requestedPort].
  ///
  /// `--host-vmservice-port` only applies when a device-side VM Service port
  /// is forwarded to the host; a desktop or web-server session forwards
  /// nothing, so Flutter announces an ephemeral port and the requested one is
  /// never bound.
  static String? vmServicePortWarning({
    required int requestedPort,
    required String vmServiceUri,
  }) {
    final int actualPort = Uri.parse(vmServiceUri).port;
    if (actualPort == requestedPort) return null;

    return '--vm-service-port=$requestedPort was not honoured by this device: '
        'the VM Service listens on port $actualPort (see vmServiceUri), and '
        'port $requestedPort is not reserved.';
  }

  /// Warns when the caller passed `--vm-service-port` and [vmServiceUri] says
  /// another port. The default is always forwarded, so a start that never
  /// passed the option stays quiet.
  void _warnIfVmServicePortIgnored(
    DowelContext ctx, {
    required int requestedPort,
    required String vmServiceUri,
  }) {
    if (!ctx.input.hasOption('vm-service-port')) return;

    final String? warning = vmServicePortWarning(
      requestedPort: requestedPort,
      vmServiceUri: vmServiceUri,
    );
    if (warning != null) ctx.output.warning(warning);
  }

  /// Delegates to [normalizeVmServiceUriString]; kept as a static so the
  /// existing public entry point does not move.
  static String normalizeVmServiceUri(String raw) =>
      normalizeVmServiceUriString(raw);

  /// Parses `HOLDER=<int>` and `FLUTTER=<int>` lines emitted by the start
  /// wrapper. Delegates the line-to-map parse to [parsePidLines]; this method
  /// owns the stream-completion plumbing.
  Future<Map<String, int>> _scrapeTwoPids(Process process) async {
    final captured = <String, int>{};
    final completer = Completer<Map<String, int>>();
    late final StreamSubscription<String> sub;
    sub = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          final parsed = parsePidLines(<String>[line]);
          captured.addAll(parsed);
          if (captured.length == 2 && !completer.isCompleted) {
            completer.complete(captured);
            sub.cancel();
          }
        });
    return await completer.future.timeout(const Duration(seconds: 10));
  }

  /// Test-only entry to the live VM Service URI scrape loop, the production
  /// path the [cdpVmServiceScraper] seam otherwise bypasses. Lets tests cover
  /// the configurable deadline and the timeout error directly.
  @visibleForTesting
  Future<String> scrapeVmServiceUriForTest(File logFile, int timeoutSeconds) =>
      _scrapeVmServiceUriFromFile(logFile, timeoutSeconds);

  Future<String> _scrapeVmServiceUriFromFile(
    File logFile,
    int timeoutSeconds,
  ) async {
    final sw = Stopwatch()..start();
    int lastSize = 0;
    while (sw.elapsed < Duration(seconds: timeoutSeconds)) {
      if (logFile.existsSync()) {
        final size = logFile.lengthSync();
        if (size > lastSize) {
          final chunk = logFile.readAsStringSync();
          for (final line in const LineSplitter().convert(chunk)) {
            final match = vmServiceUriPattern.firstMatch(line);
            if (match != null) return normalizeVmServiceUri(match.group(1)!);
          }
          lastSize = size;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw TimeoutException(
      'Timed out after ${timeoutSeconds}s waiting for VM Service URI in '
      '${logFile.path}.',
      Duration(seconds: timeoutSeconds),
    );
  }

  /// Derives the dowel log directory from [StateFile.path] so the log,
  /// FIFO, and state.json all live under the same `~/.dowel/` (or test
  /// override) directory in a single hop.
  static String _logDir() {
    final statePath = StateFile.path;
    // Strip the trailing `/state.json` segment.
    final lastSlash = statePath.lastIndexOf('/');
    return lastSlash == -1 ? statePath : statePath.substring(0, lastSlash);
  }
}

/// Thrown into a start that [_StartInterrupt] saw a signal for.
final class _StartInterrupted implements Exception {
  const _StartInterrupted(this.signal);

  final ProcessSignal signal;

  @override
  String toString() => '$signal';
}

/// Holds SIGINT and SIGTERM back while a start has processes to lose, so that
/// it can reap them first. [cancel] gives both their default effect back.
///
/// SIGHUP is left out: `nohup` sets it to ignored and a handler would undo
/// that.
final class _StartInterrupt {
  _StartInterrupt() {
    for (final ProcessSignal signal in const <ProcessSignal>[
      ProcessSignal.sigint,
      ProcessSignal.sigterm,
    ]) {
      _subscriptions.add(
        StartCommand.cdpSignalWatcher(signal).listen(_onSignal),
      );
    }
  }

  final List<StreamSubscription<ProcessSignal>> _subscriptions =
      <StreamSubscription<ProcessSignal>>[];
  final Completer<ProcessSignal> _arrived = Completer<ProcessSignal>();
  final Stopwatch _sinceFirst = Stopwatch();
  ProcessSignal? _signal;

  /// 128 plus the signal number, or null while there was none.
  int? get exitCode {
    final ProcessSignal? signal = _signal;
    return signal == null ? null : _codeOf(signal);
  }

  static int _codeOf(ProcessSignal signal) => 128 + signal.signalNumber;

  void _onSignal(ProcessSignal signal) {
    if (_signal == null) {
      _signal = signal;
      _sinceFirst.start();
      _arrived.complete(signal);
      return;
    }
    // Asked again: end without the rest of the reap. The record is still there
    // and names a starter that is gone, so the next start cleans up.
    if (_sinceFirst.elapsed >= StartCommand.cdpSignalRepeatWindow) {
      StartCommand.cdpExit(_codeOf(signal));
    }
  }

  /// Throws when a signal has arrived.
  void check() {
    final ProcessSignal? signal = _signal;
    if (signal != null) throw _StartInterrupted(signal);
  }

  /// [wait], cut short by a signal. Only for a wait that can be abandoned.
  Future<T> during<T>(Future<T> wait) => Future.any(<Future<T>>[
    wait,
    _arrived.future.then<T>(
      (ProcessSignal signal) => throw _StartInterrupted(signal),
    ),
  ]);

  void endProcessIfSignalled() {
    final int? code = exitCode;
    if (code != null) StartCommand.cdpExit(code);
  }

  Future<void> cancel() async {
    for (final StreamSubscription<ProcessSignal> subscription
        in _subscriptions) {
      await subscription.cancel();
    }
  }
}
