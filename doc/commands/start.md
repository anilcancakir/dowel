# start

The `start` command spawns `flutter run` as a detached background process, scrapes the VM Service URI from its output, and records the session so that every downstream tool (MCP server, `stop`, `restart`, `tapir:snap`, `tinker`, etc.) knows where the running app lives.

- [Basic Usage](#basic-usage)
- [Synopsis](#synopsis)
- [Options](#options)
- [Behaviour](#behavior)
- [Reusing a running app](#reuse)
- [Runs that stay off your screen](#window-modes)
- [Sound](#sound)
- [Queueing starts](#start-slots)
- [State File](#state-file)
- [Examples](#examples)
- [Troubleshooting](#troubleshooting)
- [Related Documentation](#related-documentation)

The session lives in a directory of its own, **per project**: `~/.dowel/sessions/<hash>/state.json`, with the log and the FIFO beside it. It used to be one global `~/.dowel/state.json`, so a second project's `start` silently took the slot and every command from the first project then drove the second app, succeeding each time. That file is still written, as a pointer to whichever session started last, because hand-writing it is the documented recovery recipe when `start` cannot boot an app.

Two projects at once still need distinct `--port` and `--cdp-port` values for a web session; `start` fails fast when one is taken. `--vm-service-port` separates projects only on a device that honours it: desktop and web-server sessions, for example, ignore it (`start` warns when the VM Service listens on another port). Override the session path with `--state=<path>` or `DOWEL_STATE_FILE` when you need to name it explicitly.

<a name="basic-usage"></a>
## Basic Usage

```bash
dart run dowel start
```

Launches a Chrome web dev session on port `3100` and asks `flutter run` for VM Service port `8181`; the URI in `state.json` carries the port actually used. The command exits as soon as the URI is confirmed; the Flutter process continues running in the background.

<a name="synopsis"></a>
## Synopsis

```
dart run dowel start [--device=<target>] [--port=<n>] [--vm-service-port=<n>]
                       [--[no-]dds] [--[no-]profile-static] [--cdp-port=<n>]
                       [--[no-]headless] [--[no-]background] [--[no-]sound]
                       [--reuse] [--timeout=<n>] [--flutter-arg=<arg>]...
```

`start` accepts no positional arguments. All configuration is done via named options and flags declared in `configure(ArgParser)` in `lib/src/commands/start_command.dart`.

<a name="options"></a>
## Options

| Option | Type | Default | Description |
|:---|:---|:---|:---|
| `--device` | string | `chrome` | Flutter device target. Accepts `chrome`, `macos`, `linux`, `windows`, an iOS UDID, or an Android serial number. |
| `--port` | int | `3100` | Web server port passed as `--web-port` to `flutter run`. Ignored for non-Chrome targets. |
| `--vm-service-port` | int | `8181` | The VM Service port requested from `flutter run` (`--host-vmservice-port`). Recorded in `state.json` as `vmServicePort`. A device that forwards no device-side port (desktop and web-server sessions, for example) ignores the request, and `start` warns when you passed the option and the `vmServiceUri` port differs; `restart` carries the value over, so it warns only when you pass `--vm-service-port` to `restart` itself. Connect to the port in `vmServiceUri`; the requested port is not reserved. |
| `--dds` | flag | `false` | Enable Dart Development Service. When absent (default), `--no-dds` is forwarded to `flutter run` so tapir and tinker connect directly to the VM Service. |
| `--profile-static` | flag | `false` | Start a static-profile run. Sets `profile: "static"` in `state.json`; otherwise `"debug"`. On a device (Android, iOS, desktop) it also forwards `--profile` to `flutter run`, once even when `--flutter-arg=--profile` is passed too; there is no hot reload in that mode. On Chrome it stays a label, because a web profile build has no VM Service. `restart` replays it from `state.json`; `restart --no-profile-static` drops it. |
| `--cdp-port` | int | (none) | Chrome DevTools Protocol port. When set, `start` runs Flutter on `-d web-server` and, once the app is served, launches Chrome on it with `--remote-debugging-port=<n>`, recording `chromePid` / `tmpProfileDir` / `cdpPort` in `state.json`. Required for `tapir:resize_viewport` / `tapir:device_profile`. Only valid with `--device=chrome` or `--device=web-server`, and requires Flutter SDK 3.30.0 or newer. A subsequent `restart` preserves this port. The port is probed before the build and again before Chrome launches; if it is already in use you receive a clear error with the `--cdp-port` hint instead of a misleading "Is Chrome installed?" message. |
| `--headless` | flag | `false` | Run the Chrome of `--cdp-port` without a window. Needs `--cdp-port`. The page is 1440 by 757 px. Default `true` with `DOWEL_HEADLESS=1`. See [Runs that stay off your screen](#window-modes). |
| `--background` | flag | `false` | Keep a macOS app from coming to the front when Flutter attaches to it. Needs `--device=macos` on a macOS host. Default `true` with `DOWEL_BACKGROUND=1`. See [Runs that stay off your screen](#window-modes). |
| `--sound` | flag | `false` | Let the app be heard. Without it an app starts muted where dowel can mute it. Default `true` with `DOWEL_SOUND=1`. See [Sound](#sound). |
| `--reuse` | flag | `false` | Hot restart this project's running app instead of refusing, when it still is what this start would build. No environment variable turns it on, and `restart` does not take it. See [Reusing a running app](#reuse). |
| `--timeout` | int | `90` | Seconds to wait for the VM Service URI to appear in the `flutter run` log. Increase on cold starts where build and DartDev initialisation takes longer than the default (common on first run after a clean Flutter SDK install or on low-powered CI). On the plain branch a timeout while `flutter run` is still alive exits `75` and leaves the session recording (see [Troubleshooting](#troubleshooting)). Applies to the `--cdp-port` branch and to the plain one alike; on the `--cdp-port` branch it also bounds the wait for the web server's `is being served at` line, which used to be a fixed 60 seconds and failed a web compile that ran long under load. |
| `--flutter-arg` | string | (none) | Extra argument forwarded verbatim to `flutter run`, repeatable. Use it for anything `start` has no flag of its own for: `--flutter-arg=--dart-define=KEY=VALUE`, `--flutter-arg=--flavor=dev`, `--flutter-arg=--dart-define-from-file=config.json`. Forwarded AFTER the arguments `start` builds, so a repeated flag overrides the default it chose. A value containing commas is kept whole (`splitCommas` is off), so `--flutter-arg=--dart-define=TAGS=a,b` reaches Flutter as one argument. Recorded in `state.json` as `flutterArgs` and replayed by `restart`; `restart --flutter-arg=<arg>` replaces the whole carried set, which is also how to clear one. |

<a name="behavior"></a>
## Behaviour

**One app per project.** Before it touches the log, the FIFO or Chrome, `start` reads this project's own session (or the one named with `--state=<path>` or `DOWEL_STATE_FILE`). The shared pointer is not consulted, so another project's app never blocks a start.

| Session found | What `start` does | Exit code |
|:---|:---|:---|
| None | Starts the app. | `0` once it is up |
| `flutter run` alive, app up | Starts nothing and names `hot-restart`, `--reuse`, `restart` and `stop`. With `--reuse`, see [Reusing a running app](#reuse). | `1` |
| `flutter run` alive, still building | Starts nothing and points at `status`. | `75` |
| `flutter run` gone, or its pid reused by a newer process | Runs the cleanup of `stop` on that session, then starts the app. | `0` once it is up |
| `flutter run` alive, a `--cdp-port` session still `booting`, but the `start` that built it is gone | The same: that `start` was the one to open Chrome, so the session would never get ready. | `0` once it is up |

A lock on `~/.dowel/sessions/<hash>/start.lock` covers the time between that check and the first write of the new session, so two starts at the same moment launch one app and the other exits `75`. A start that waits for a [start slot](#start-slots) keeps the lock during the wait. The operating system drops the lock when its holder dies. The empty file stays on disk; do not delete it while a `start` runs.

**FIFO stdin channel.** Before launching Flutter, `start` calls `mkfifo` to create a named pipe at `~/.dowel/sessions/<hash>/flutter-dev.fifo`. A background `tail -f /dev/null` process holds the write end of the FIFO open permanently, preventing `flutter run`'s stdin from receiving EOF when no keystroke sender is active. `flutter run` is then launched with the FIFO as its stdin, so the `reload` and `hot-restart` commands can send `r` or `R` into the pipe and trigger flutter_tools' own handler. This approach works on every device target (web, desktop, mobile) because it routes through `flutter_tools` rather than raw VM Service RPCs, which the Chrome `dwds` bridge rejects.

**Detached spawn and URI scrape.** The shell one-liner run by `start` launches both background processes (`tail` holder and `flutter run`) and echoes their PIDs in `HOLDER=<n>` / `FLUTTER=<n>` format. `start` captures those PIDs from the wrapper's stdout, then polls the log file at `~/.dowel/sessions/<hash>/flutter-dev.log` every 250 ms until it finds a line matching either the web format (`Debug service listening on ws://...`) or the desktop/mobile format (`Dart VM Service on <Platform> is available at: http://...`). `http://` and `https://` URIs are normalised to their `ws://` and `wss://` equivalents and a `/ws` suffix is appended when missing.

**State file write.** As soon as the child PIDs are known, on the `--cdp-port` branch too, `start` writes this project's session with `booting: true`, so an app whose start was cut short can still be found and stopped. A `--cdp-port` start writes it once more when Chrome is launched, to add `chromePid`. After the URI is confirmed, it writes the complete session atomically (`.tmp` + rename) with the full process inventory: PIDs, FIFO path, VM Service URI, web port, device target, profile mode, project root, and a UTC `startedAt` timestamp. The MCP server (`mcp:serve`) reads this file at startup and before a call that finds it unconnected, and takes the address from the log when a start that was cut short recorded none; `stop` reads it to find the app to stop; `status` reads it to report the live process.

**The order of a `--cdp-port` start.** `start` checks the Flutter SDK version, the Chrome binary, the web port and the CDP port, then runs `flutter run -d web-server` and waits for its `is being served at` line. Only then does it launch Chrome, with the app URL as its argument, so there is one tab and it is the app. The web server announces its VM Service only once a browser has connected, which is why this branch needs its `start` to stay alive until the end.

**A `--cdp-port` start that is interrupted.** From the first process it launches until it returns, `start` answers `SIGINT` (Ctrl-C) and `SIGTERM` by stopping `flutter run` and Chrome and deleting the profile directory, the FIFO and the session, as after a failure. Then the process exits with `130` or `143`; an MCP server that is running a `dowel_start` ends the same way. A second signal more than a second later ends it at once. `SIGKILL` leaves no time for any of this: the session then stays `booting`, `status` says that its start is gone, and the next `start` clears it. A start without `--cdp-port` handles no signals: its build goes on, and the next connected command completes the session.

**One process group per app.** The wrapper shell is spawned in Dart's detached mode, which calls `setsid()`, so the `tail` holder, the flutter tool and every child the tool starts (`frontend_server`, the web server, `adb` or `iproxy` helpers) share a process group of their own, separate from the caller's. Chrome, launched detached by `--cdp-port`, gets its own group the same way. `stop`, `restart` and a failed `--cdp-port` start stop an app through that group:

1. Check that the recorded pid is still the process `start` spawned: `stop` compares its age (`ps -o etime=`) against the session's `startedAt`, and a pid whose process started later is a reused number, left alone.
2. Read the group id from the live pid (`ps -o pgid= -p <pid>`), or from the FIFO holder when the tool is gone and a child of it may not be. It is not stored, because once every member exits the number is free for reuse. A pid that shares the caller's own group is signalled alone, never its group.
3. Send `SIGTERM` to the group and wait up to 5 seconds for every member to exit. A zombie does not count as a member; a process listing that fails counts as a live one.
4. Send `SIGKILL` to the group if any member is left, and wait up to 5 seconds again.
5. Wait up to 5 seconds more for the ports the app held to come free: the web port of a browser session, the CDP port for Chrome. A port that stays bound is reported, never answered with `SIGKILL`: once the group is gone, whatever holds it is not the app.

Before step 3, `stop` and `restart` write `q` to the FIFO of a session that is not a browser one and wait up to 5 seconds for the tool to exit. Flutter keeps the compiled app (`main.dart.dill` and `build/`, tens of megabytes) in a temp directory that the app creates: under `$TMPDIR` for `flutter-tester` and macOS, in the app's container when it is sandboxed. When it quits on `q` it deletes those files, and gives that 250 ms; when it is signalled it leaves them. An app that is still building gets no `q`, nor does any on a host where `ps` cannot run, and a tool that ignores the key, as Flutter does during a reload, is stopped by the signals, with a warning that the files may stay.

The command returns as soon as all of it is gone (about 20 seconds at worst, 30 with Chrome), or reports what is left when the budget runs out. On a host where `ps` cannot run (a slim container image) or prints an elapsed time in an unknown shape, the group cannot be found: the pid alone gets `SIGTERM`, as before process groups, nothing is waited on, and a warning says its children may outlive it. A `SIGTERM` to the tool pid alone, which is what these paths used to send, ended the tool and left `frontend_server` running under pid 1, still compiling; returning straight after the signal let the next `start` race a port the old app still held.

<a name="reuse"></a>
## Reusing a running app

`--reuse` skips the build when a new one would differ from the running app only in Dart code and assets, which a hot restart loads:

```bash
dart run dowel start --device=macos --reuse
```

Without a live session this is a plain start. With one, `start` checks the running app, sends the same confirmed hot restart as `hot-restart`, points `~/.dowel/state.json` at this session again and prints the lines of a start plus `reused`. It builds nothing, so it takes no [start slot](#start-slots).

It refuses with exit `1`, says why and does not stop or relaunch the app, in these cases:

| Reason | What is checked |
|:---|:---|
| A setting differs | Device, `--port`, `--vm-service-port`, `--cdp-port`, `--dds`, `--profile-static`, `--headless`, `--background`, `--sound` and the `--flutter-arg` values in their order. The request counts after defaults and environment variables. |
| The session lacks a value | An older dowel recorded fewer keys, and a start that was cut short has no `readyAt`. A missing `sound` is not a lack: it counts as started with sound, which is what that dowel did. |
| Another project | The session named with `--state=<path>` runs an app from another project root. |
| A profile build | Flutter ignores the hot restart key there. |
| A changed file | `pubspec.yaml`, `pubspec_overrides.yaml` and `pubspec.lock` (also at the root of a pub workspace), a file named by `--dart-define-from-file` or `--web-define-from-file`, and the native sources. A missing `pubspec.lock` or define file counts as changed. |
| The hot restart failed | Flutter's own lines follow, for example a compile error. |

For a changed file, run `dowel restart`. For a changed setting, run `dowel restart` with the new option, or `dowel stop` and then the same command again. `restart` has no `--dds`, so a session that needs it goes through `stop`.

A session that is still building exits `75`, and so does a hot restart without a verdict: the app may or may not run the new code.

**Native sources** are the files in the platform directory of the device: `macos/`, `linux/` or `windows/`, and `web/` for a browser. Any other device id stands for all platform directories. Build output, `Pods`, `ephemeral`, `xcuserdata`, hidden files and the files Flutter generates, such as `GeneratedPluginRegistrant.*` and `local.properties`, are skipped.

**File times.** A file counts as changed when its modification time is later than the start of the build (`buildStartedAt`, or `startedAt` on a session without it), so an edit during the build counts. `flutter run` and its tools write some files themselves while they build: `pubspec.lock`, `Podfile.lock`, `Package.resolved`, `project.pbxproj`, workspace and scheme files, `gradle.properties` and the Gradle wrapper. Those are compared with `readyAt` instead, so an edit to one of them during the build is not seen. A file added to or removed from a native directory after `readyAt` counts too. When Flutter migrates another native file during a build, the first `--reuse` after it refuses; `dowel restart` clears that.

What `--reuse` does not check:

- The native code of a path dependency. Its Dart code is loaded by the hot restart.
- The Flutter SDK and `DOWEL_CHROME_BIN`: the app stays on the ones it was started with.
- The browser. A reuse resets the Dart state of the app, not the URL of the page or its storage.

<a name="window-modes"></a>
## Runs that stay off your screen

Both modes are off unless you ask for them.

**`--headless` (Chrome).** `start` adds `--headless=new --window-size=1440,900` to the Chrome that `--cdp-port` launches. The page itself is then 1440 by 757 px. `start` has no option for another size; `tapir:resize_viewport` changes the page size over CDP.

**`--background` (macOS).** When `flutter run` attaches to a macOS app, it calls `open <path>.app` to bring the app to the front. With `--background`, `start` writes a script named `open` to `~/.dowel/sessions/<hash>/open-g/` and puts that directory first on the `PATH` of this one `flutter run`. The script turns a call with a single argument ending in `.app` into `/usr/bin/open -g`, which leaves the app in the background, and passes every other call to `/usr/bin/open` unchanged. The app still has its window. The directory is written again at each such start and stays after `stop`.

What decides whether a mode is on, first match wins:

1. The flag: `--headless` or `--no-headless`, `--background` or `--no-background`.
2. On `restart`, the value the session recorded, `false` included. A session from an older dowel recorded none, so step 3 applies.
3. `DOWEL_HEADLESS=1` or `DOWEL_BACKGROUND=1` in the environment of dowel, or of the MCP server for `dowel_start`. Any other value counts as off.

`--headless` cannot apply without `--cdp-port`, because Flutter then launches its own Chrome. `--background` cannot apply to a device other than `macos`, on a host other than macOS, or when the session path holds a colon, which separates `PATH` entries. There a flag is refused: exit `1`, a message that says what to change, and nothing started. A `restart` refuses it before it stops the running app. A mode that comes from a variable or from the prior session prints one warning instead, and the start goes on without it and records `false`.

**Another Chrome.** `DOWEL_CHROME_BIN=<path>` names the executable that `--cdp-port` launches, ahead of the installed Google Chrome on macOS and of `google-chrome` on `PATH` on Linux. The path is used as it is, with no check that it exists. It can point at `chrome-headless-shell`; pass `--headless` with it as well, or the page does not get the window size. The variable has no effect without `--cdp-port`.

<a name="sound"></a>
## Sound

An app starts without sound unless `--sound` or `DOWEL_SOUND=1` asks for it. The Mac's volume and output device are left as they are.

| Target | Without `--sound` |
|:---|:---|
| Chrome of `--cdp-port` | `start` adds `--disable-audio-output` to it. |
| `--device=chrome` without `--cdp-port` | `start` passes `--web-browser-flag=--disable-audio-output` to `flutter run`, beside any `--web-browser-flag` of your own. |
| Every `flutter run` | Its environment holds `DOWEL_MUTED=1`, which a macOS app inherits. |

With `--disable-audio-output` Chrome opens no audio device, and the `AudioContext` clock of the page keeps running. `--mute-audio` would still open one.

`DOWEL_MUTED` alone silences nothing: the app has to read it. tapir does so on macOS in `TapirPlugin.install()`. With `--sound`, `flutter run` gets no `DOWEL_MUTED`, not even one inherited from your shell.

These stay audible, and `start` prints no warning for them:

- An iOS simulator, an Android emulator or a phone.
- A macOS app without tapir, or built with `TAPIR_DISABLE`, and a Linux or Windows app.
- A browser you point at a `--device=web-server` session without `--cdp-port`: dowel did not open it.
- `speechSynthesis` on the web may be too, because Chrome hands it to the voices of the system.

What decides it, first match wins: `--sound` or `--no-sound`; on `restart`, the value the session recorded, `false` included (a session from an older dowel recorded none); `DOWEL_SOUND=1` in the environment of dowel, or of the MCP server for `dowel_start`. Otherwise the app starts muted.

<a name="start-slots"></a>
## Queueing starts

Several agents that start their apps at once compete for the CPU, and every build gets slower. `DOWEL_START_SLOTS=N` lets N starts of one user run at the same time, across all projects. Unset or empty, nothing waits. Any other value that is not a positive integer exits `1` before anything is touched.

```bash
export DOWEL_START_SLOTS=1
```

A start takes a slot after the [session check](#behavior) and before it spawns its first process. It gives the slot back when the command returns: the app is up, the start failed, or `--timeout` ran out. A running app holds no slot, and neither does a build that goes on after a timeout.

| Command | When no slot is free |
|:---|:---|
| `start`, `restart` on the CLI | Says once that it waits, for up to 5 minutes. Then it prints a warning and starts without a slot. The wait does not count against `--timeout`. |
| `dowel_start`, `dowel_restart` | Exits `75` at once and says that the start is queued. Make the same call again; the call keeps no place in the queue. |

`restart` takes its slot before it stops the app, so the app runs on during the wait, and a queued `dowel_restart` stops nothing. After the wait it reads the session again and carries the settings recorded then.

The limit comes from the caller's own environment (the server's, for the MCP tools): a caller with N tries the slots 0 to N-1, so callers with different values share the lower slots. Waiting starts have no order.

The slots are locks on `~/.dowel/start-slot-<n>.lock`. The operating system frees a slot when its holder dies. The empty files stay on disk; do not delete them while a `start` runs.

<a name="state-file"></a>
## State File

`start` writes the session atomically, once as soon as the child PIDs are known and again when the VM Service URI lands. The schema (from `lib/src/state/state_file.dart`):

```json
{
  "reportReady": true,
  "pid": 12345,
  "stdinPipe": "/Users/you/.dowel/sessions/3f9a1c5e7b20/flutter-dev.fifo",
  "stdinHolderPid": 12344,
  "vmServiceUri": "ws://127.0.0.1:8181/AbCdEfGhIjK=/ws",
  "webPort": 3100,
  "vmServicePort": 8181,
  "startedAt": "2026-05-19T10:00:00.000Z",
  "readyAt": "2026-05-19T10:00:42.000Z",
  "profile": "debug",
  "projectRoot": "/Users/you/Code/my-app",
  "device": "chrome",
  "chromePid": null,
  "tmpProfileDir": null,
  "cdpPort": null,
  "dds": false,
  "headless": false,
  "background": false,
  "sound": false
}
```

Field reference:

| Field | Type | Notes |
|:---|:---|:---|
| `pid` | int | PID of the `flutter run` process. `stop` reads its process group from it and stops the whole group. |
| `reportReady` | bool | `true` when `flutter run` got `--report-ready` and so logs `ready` after each key it handled. `reload` and `hot-restart` read their verdict there. |
| `stdinPipe` | string | Absolute path to the FIFO. `reload` and `hot-restart` write `r\n` / `R\n` here. |
| `stdinHolderPid` | int | PID of the `tail -f /dev/null` holder that keeps the FIFO write-end open. It shares the tool's process group, so it stops with it; `stop` also signals it directly, unless the number now belongs to a newer process. |
| `vmServiceUri` | string | Canonical `ws://host:port/<token>/ws` URI. All connected-mode tools open this WebSocket. |
| `webPort` | int | `--web-port` value forwarded to Flutter. Chrome only; ignored for other targets. |
| `flutterArgs` | list | The `--flutter-arg` values this session was started with. Absent when there were none. `restart` reads it so the relaunched app keeps the build configuration the running one had; a dropped define compiles clean and behaves differently, where a dropped port at least refuses to bind. |
| `vmServicePort` | int | The port requested with `--vm-service-port` (default `8181`), not necessarily the one in `vmServiceUri`. Connect to the `vmServiceUri` port. |
| `startedAt` | string | ISO 8601 UTC timestamp, taken when `flutter run` was spawned, or on a `--cdp-port` session when Chrome was. `stop` leaves a recorded pid alone when its process is younger than this. |
| `buildStartedAt` | string | ISO 8601 UTC timestamp, taken when `flutter run` was spawned. Present on a `--cdp-port` session once Chrome was launched. `--reuse` reads it. |
| `readyAt` | string | ISO 8601 UTC timestamp, taken when the VM Service URI landed. Absent while `booting`, and on a session whose `start` was cut short. `--reuse` reads it. |
| `booting` | bool | `true` until the VM Service URI has landed; absent afterwards. |
| `starterPid` | int | PID of the process that runs `start`. Present only while a `--cdp-port` session is `booting`. When that process is gone, the next `start` clears the session. |
| `dds` | bool | `true` when the app was started with `--dds`. `--reuse` reads it; `restart` does not carry it. |
| `profile` | string | `"debug"` or `"static"` (set by `--profile-static`). `restart` reads it so a profile session comes back as a profile build. |
| `projectRoot` | string | Absolute path to the working directory at invocation time. |
| `device` | string | The `--device` value passed to this run. |
| `chromePid` | int or null | PID of the Chrome process launched by `--cdp-port`; `null` until the build is done, and on non-CDP runs. `stop` reaps it. |
| `tmpProfileDir` | string or null | Chrome temporary profile directory created by `--cdp-port`; `null` otherwise. `stop` deletes it, unless the CDP port is still bound afterwards: the directory is named after the port, so another session's Chrome may be running on it. |
| `cdpPort` | int or null | The `--cdp-port` value when CDP is enabled; `null` otherwise. Preserved across `restart` (forwarded into the next `start` before `stop` deletes this file). |
| `headless` | bool | `true` when Chrome was launched without a window. Recorded by every start, `false` included, and preserved across `restart`. |
| `background` | bool | `true` when the macOS app was started with the `open` script of `--background`. Recorded and preserved the same way. |
| `sound` | bool | `true` when the app was started with sound. Recorded by every start, `false` included, and preserved across `restart`. Absent on a session from an older dowel, which muted nothing. |

<a name="examples"></a>
## Examples

**Chrome web session (default):**

```bash
dart run dowel start
```

Equivalent to `dart run dowel start --device=chrome --port=3100`.

**macOS desktop session:**

```bash
dart run dowel start --device=macos
```

`--port` is ignored for non-Chrome targets. Flutter receives `--no-dds` (the default) so the Tapir and Tinker tools connect directly to the VM Service socket.

**Custom web port with DDS enabled:**

```bash
dart run dowel start --device=chrome --port=4000 --dds
```

Starts the Chrome session on port `4000` and omits `--no-dds`, letting the Dart Development Service run. Use this when your tooling requires DDS (for example, a secondary IDE debugger).

**CDP session for `tapir:resize_viewport` / `tapir:device_profile`:**

```bash
dart run dowel start --device=chrome --cdp-port=9222
```

Runs Flutter on `-d web-server` and then opens the app in a Chrome with `--remote-debugging-port=9222`, recording `chromePid` / `tmpProfileDir` / `cdpPort` in `state.json` so `tapir:resize_viewport` and `tapir:device_profile` can drive the Chrome DevTools Protocol. Requires Flutter SDK 3.30.0 or newer. A subsequent `restart` preserves the CDP port.

**Agent runs that raise no window:**

```bash
dart run dowel start --cdp-port=9222 --headless
dart run dowel start --device=macos --background
```

Or once for a whole shell, where each start takes the mode that fits its device:

```bash
export DOWEL_HEADLESS=1 DOWEL_BACKGROUND=1
```

**A run that has to be heard:**

```bash
dart run dowel start --cdp-port=9222 --sound
```

**CDP session with extended VM Service timeout (cold CI or slow machine):**

```bash
dart run dowel start --device=chrome --cdp-port=9222 --timeout=180
```

Allows up to 180 seconds for the VM Service URI to appear in the log. Use this when the default 90 seconds is not enough for a cold Flutter SDK install or a slow CI host.

<a name="troubleshooting"></a>
## Troubleshooting

**`This start is queued` (exit 75, MCP tools).** As many starts are running as `DOWEL_START_SLOTS` allows. Make the same call again in a few seconds. See [Queueing starts](#start-slots).

**`was not reused` (exit 1).** `start --reuse` found a difference between the running app and what it would build, or the hot restart failed. See [Reusing a running app](#reuse).

**`This project already has a running app` (exit 1).** `start` found a live session of this project and left it alone. Run `hot-restart` to load new code, `start --reuse` to do so only when the app still matches your options, `restart` to relaunch the app, or `stop` first when you want to start it with other options that `restart` does not take.

**Port already in use (`--port` collision).** If another process holds the web port, `flutter run` exits immediately and the log file shows `Error: Address already in use`. Pick a free port with `--port=<n>` or stop the occupying process with `lsof -ti:<port> | xargs kill`.

**`mkfifo` permission denied.** `start` creates the FIFO at `~/.dowel/sessions/<hash>/flutter-dev.fifo`. If `~/.dowel/` was created by a previous run with different ownership or mode bits, `mkfifo` fails. Fix the owner or mode of that session directory (`chmod -R u+rwx ~/.dowel/sessions/<hash>`), or remove only that project's directory (`rm -rf ~/.dowel/sessions/<hash>`) and run `dart run dowel start` again; the sessions of your other projects stay untouched. Note: `start` is POSIX-only (macOS/Linux). It will not work on Windows.

**VM Service URI never appears (timeout).** When `--timeout` runs out before the URI shows up in the log, `start` checks whether `flutter run` is still alive.

- **Still running (exit 75).** A first native build (CocoaPods, SwiftPM, Gradle) routinely takes longer than 90 seconds, and the app keeps building after `start` returns. `start` prints `flutter run (pid <n>) is still building after <n>s ...` and exits `75` (`EX_TEMPFAIL`, `DowelCommand.exitTryAgain`), so a script can tell "not ready yet" from a failure. The session stays recorded with `booting: true`; `status` shows it, and the next connected command reads the URI from the log once the build finishes. A connected command run before that point also exits `75` while the recorded `flutter run` is alive, so a script can retry on the one code until it succeeds. Pass `--timeout=600` to make `start` itself wait for a cold build.
- **Exited (exit 1).** `flutter run` died before announcing a URI, almost always a build or launch error. `start` prints `flutter run (pid <n>) exited before announcing a VM Service URI` with the log path, stops the FIFO holder and removes the session (the log stays), so `status` does not report a dead app as booting. Common causes in `~/.dowel/sessions/<hash>/flutter-dev.log`: a wrong `--device` value, a missing `CHROME_EXECUTABLE` env var on a machine with no display (a CI runner, a container), or a compile error in the app's entry point.

On the `--cdp-port` branch a timeout still fails the start with exit 1 and reaps Chrome and the flutter tool, since a web build has no long native phase to wait out.

**Connected command reports an unregistered extension (exit 75).** A connected command that calls `ctx.callExtension('ext.<name>')` before the app has registered that extension (the app is still booting, it is a release build, or the plugin is not installed in it) prints one line, `ext.<name> is not registered in the running app yet (...). Retry in a few seconds.`, and exits `75`. The JSON-RPC `-32601` error reaches the command as `ExtensionNotRegisteredException`, so a command that wants to wait for the extension can catch it without importing `package:vm_service`.

**Web server not ready in time (`--cdp-port`).** On the `--cdp-port` branch `start` waits for the `is being served at` line before it launches Chrome, and fails with `Timed out after <n>s waiting for "is being served at"`. The deadline is `--timeout`; raise it when the web compile is slow. When `flutter run` itself exits first, the wait ends at once with `flutter run exited before the web server was ready` and the first lines of the log, which is where a rejected option or a build error shows. `start` passes `--web-experimental-hot-reload` only on a Flutter SDK older than 3.48.0, because 3.48.0 (its pre-releases included) removed the option and `flutter run` rejects it. The failed start stops the flutter tool's process group, and Chrome's when it was launched, waits for their ports and deletes the session, so a retry straight after it does not collide with the leftovers. A flutter tool that outlives `SIGKILL` keeps its session, so `stop` can be run on it.

**CDP port already in use (`--cdp-port` collision).** When the configured CDP port is held by another process, `start` exits before the build and emits: `CDP port <n> is already in use; pass --cdp-port <free-port> or free it before running start.` Choose a free port (for example `--cdp-port=9224`) or kill the occupying process with `lsof -ti:<port> | xargs kill`.

<a name="related-documentation"></a>
## Related Documentation

- [stop](index.md): stop the running Flutter process group and wait until it and its ports are gone (see [One process group per app](#behavior)), force-stop the app on an Android device (`adb -s <serial> shell am force-stop <applicationId>`, the id read from `android/app/build.gradle*`), and delete `state.json`. An app that outlives `SIGKILL` keeps its session and `stop` exits 1.
- [restart](index.md): full stop + start cycle; preserves the prior session's `--cdp-port` (read from `state.json` before `stop` deletes it, then forwarded into `start`). An explicit `--cdp-port` on the `restart` invocation wins. `headless`, `background` and `sound` are kept too (see [Runs that stay off your screen](#window-modes) and [Sound](#sound)). The start begins only after `stop` has seen the old app and its ports go, and a `stop` that fails aborts the restart.
- [reload](index.md): send `r\n` to the FIFO for a hot reload without a full restart.
- [hot-restart](index.md): send `R\n` to the FIFO for a hot restart that resets app state.
- [mcp:serve](mcp-serve.md): start the stdio JSON-RPC MCP server; reads this project's session to discover the running app.
