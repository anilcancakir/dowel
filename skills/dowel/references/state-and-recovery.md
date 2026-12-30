# State, lifecycle and recovery

dowel keeps mutable state outside the source tree: the session directory `~/.dowel/sessions/<hash>/` (state, log and FIFO of one project's running app), the pointer `~/.dowel/state.json`, and the AOT bundle `.dowel/cli-bundle/` with its stamp `.dowel/build.stamp` and build lock `.dowel/.dowel.lock/`: those three, with the scratch paths of a build, are the only gitignored part of `.dowel/` (`.dowel/cli-bundle*`, `.dowel/build.stamp*`, `.dowel/.dowel.lock/`). `.dowel/plugins.json`, `.dowel/installed/` and `.dowel/mcp.json` are source of truth and stay in version control. This file covers each, the two MCP entry points, and the recovery cases that need more than a row of the Recovery table in `SKILL.md`.

## Contents

- [Session and ownership](#session-and-ownership)
- [state.json keys](#statejson-keys)
- [FIFO model](#fifo-model)
- [AOT bundle staleness](#aot-bundle-staleness)
- [MCP entry points](#mcp-entry-points)
- [Recovery cases](#recovery-cases)
- [Two projects at once](#two-projects-at-once)

## Session and ownership

- The session path is `~/.dowel/sessions/<hash>/state.json`; `<hash>` is a truncated SHA-256 of the project root, the nearest ancestor of the working directory that holds a `pubspec.yaml`. `flutter-dev.log`, `flutter-dev.fifo` and `start.lock` (held by a `start` until it has recorded its session; never delete it while one runs) sit beside it. The home directory resolves from `$HOME`, then `$USERPROFILE`, then `/tmp`.
- `~/.dowel/state.json` points at whichever session started last. A read falls back to it when this project has no session of its own (never when `--state=<path>` or `DOWEL_STATE_FILE` names one), and hand-writing it is the documented recovery when `dowel start` cannot boot an app.
- `stop`, `reload`, `hot-restart` and every connected CLI command refuse a session whose `projectRoot` is not the working directory or an ancestor of it, exit 1, naming both paths; `status` reports `ownedByThisProject: false` and exits 0 instead. State without a `projectRoot`, `--state=<path>` and `DOWEL_STATE_FILE` skip the check; the flag wins when both are set. Confirm that a named file holds the intended `projectRoot`; one that is missing or unreadable reads as no session. The MCP server runs no check for plugin tools and `dowel_tinker`, and the server resolves the session from its own working directory, falling back to the pointer when that project has none.
- A git worktree has its own `pubspec.yaml`, so its project root is the worktree. Without a session of its own, the pointer answers. The check passes when the worktree sits inside the project root the pointer recorded (an app at the repo root, the worktree under it): `stop` stops the main app, `restart` stops it and boots the worktree's own app on the main app's ports, and connected commands act on it, all reporting success. A sibling checkout, or an app in a subdirectory the worktree is not inside, is refused. Run `dowel start` in the worktree first, or pass `--state=<path>`.
- Writes go through `<file>.<pid>.tmp` and a rename; an unreadable session file of the project reads as absent and falls through to the pointer, a named one does not.

- `DOWEL_START_SLOTS=N` (a positive integer; anything else but empty exits 1) limits how many `start` and `restart` runs of one user are in progress at once, across projects. Unset, nothing queues. The slots are locks on `~/.dowel/start-slot-<n>.lock`, held from before the first spawn until the command returns, not while the app runs, and freed by the OS when the holder dies; never delete the files while a `start` runs. A caller with N tries slots 0 to N-1. The CLI waits up to 5 minutes, then warns and starts without a slot; `--timeout` counts from the start itself.

## state.json keys

| Key | Notes |
|:---|:---|
| `pid`, `stdinHolderPid` | The `flutter run` process and the `tail -f /dev/null > fifo` holder that keeps the FIFO open |
| `stdinPipe` | FIFO path; `reload` and `hot-restart` write into it, so hand-written state without it cannot hot restart |
| `vmServiceUri` | `ws://host:port/<token>/ws`; null while `booting` |
| `booting` | Present and true between the spawn and the URI landing: the record is incomplete, not wrong |
| `starterPid` | The process that runs `start`; present only while a `--cdp-port` session is `booting`. Once it is gone, the next `start` clears the session |
| `webPort`, `vmServicePort` | Recorded for every device; `webPort` is passed to flutter for `chrome` only; `vmServicePort` is the port requested with `--vm-service-port` (default 8181), not necessarily the one in `vmServiceUri`: connect to the `vmServiceUri` port, because a device that forwards no device-side port (desktop and web-server sessions, for example) ignores the request, and `start` warns only when `--vm-service-port` was passed explicitly (no warning does not mean the port is reserved) |
| `device`, `profile`, `startedAt`, `projectRoot` | Target device, `debug` or `static`, ISO 8601 time, absolute project path. On a `--cdp-port` session `startedAt` moves to the launch of Chrome and `buildStartedAt` keeps the time the build began |
| `chromePid`, `tmpProfileDir`, `cdpPort` | Set by `start --cdp-port`, null otherwise; `chromePid` is null until the build is done and Chrome is launched on the app |
| `headless`, `background` | Whether the session runs Chrome without a window or keeps its macOS app from coming to the front; `false` is recorded too. Absent on a session from an older dowel |
| `sound` | Whether the app was started with sound; `false` is recorded too. Absent on a session from an older dowel, which muted nothing |
| `flutterArgs` | The `--flutter-arg` values; absent when there were none |
| `readyAt`, `dds` | When the VM Service URI landed (ISO 8601), and whether `--dds` was on. `start --reuse` reads them. `readyAt` is missing when the start was cut short; a session from an older dowel has neither |
| `reportReady` | True when `flutter run` got `--report-ready` and so logs `ready` after each key it handled; `reload` and `hot-restart` read the verdict there. Absent on a session from an older dowel |

`restart` stops, then starts again with the prior session's device, `webPort`, `vmServicePort`, `cdpPort`, `flutterArgs`, `profile: static`, `headless`, `background` and `sound`; an explicit flag wins, and the recorded `headless`, `background` and `sound` win over `DOWEL_HEADLESS`, `DOWEL_BACKGROUND` and `DOWEL_SOUND`. A carried mode the new device cannot take is dropped with a warning. It refuses to go on when `stop` refuses, and a failed relaunch leaves no app, so do not restart blind in a worktree. Over MCP `dowel_restart` takes the same options and an omitted one keeps the prior value: to change the device, `dowel_restart { device }`. Read the file through `dowel_status`, which adds an `alive` probe.

## FIFO model

- `start` creates the FIFO with `mkfifo`, starts a holder (`tail -f /dev/null > fifo`) so the write end stays open, and runs `nohup flutter run < fifo`.
- `reload` writes `r`, `hot-restart` writes `R`, through shell redirection (`printf`): Dart's `File.open` rejects a FIFO. Both then follow `flutter-dev.log` beside the FIFO for at most 40 s. Exit 0: Flutter printed its `Reloaded` or `Restarted` line and no failure. Exit 1: the app does not run the new code (compile error, `No client connected`, `flutter run` gone, log truncated by another `start`), with the new log lines in the output. Exit 75: no verdict in time, or Flutter was still busy with an earlier key and may have dropped this one; read the log and run it again.
- Do not judge a hot restart from the log by its `Restarted application in Nms.` line alone: on a device Flutter prints it before `Try again after fixing the above error(s).`
- Both refuse a profile build (`profile: static` on a non-browser device, or `--profile` in `flutterArgs`), `--release` and `--no-hot` (a browser session with `--no-hot` still takes `reload`): Flutter ignores the keys there, so use `restart`.
- `stop` writes `q` (not to a browser session or one still building) and waits up to 5 s, because Flutter deletes its compiled app from the temp directory only when it quits by itself. Then it stops the flutter process group (the holder shares it), deletes the FIFO and terminates the holder. The warning `did not quit on` means the app is stopped but those files may stay.
- `dowel_stop` with no session is a no-op that exits 0. A hard-killed `flutter run` can leave `state.json` without its FIFO: `reload` then exits 2 with `Pipe missing: <path>`. Recover with `dowel_restart`, or `dowel_stop` then `dowel_start`.
- Windows has no `mkfifo`, so the lifecycle commands fail there; there is no agent-side recovery.

## AOT bundle staleness

`./bin/dowel` is a shell wrapper generated from `assets/stubs/bin_dowel.sh.stub`. It rebuilds the dispatcher AOT when any of these holds:

| Condition | Meaning |
|:---|:---|
| Binary missing | `.dowel/cli-bundle/bundle/bin/dispatcher` absent or not executable |
| Stamp missing or empty | `.dowel/build.stamp` |
| Stamp mismatch | The key `<sha256(pubspec.lock)>:<Dart SDK version>` changed |
| `pubspec.yaml` newer than the stamp | Edited after the last build |
| `lib/app/_plugins.g.dart` newer than the stamp | Regenerated after the last build |
| `lib/app/commands/_index.g.dart` newer than the stamp | The index was edited or regenerated after the last build |

The version comes from the `version` file of the SDK behind `dart` (Flutter's under `bin/cache/dart-sdk/`), and from `dart --version` only when that file is missing. A project installed with an earlier dowel runs `dart --version` on every call until `dart run dowel make:fast-cli --force` rewrites its wrapper.

A build takes `.dowel/.dowel.lock` (an atomic `mkdir`), runs `dart build cli -t bin/dispatcher.dart` into `.dowel/cli-bundle.build.<pid>`, swaps it in by rename, writes the stamp and `exec`s the binary. The lock is released before the `exec`, so a long-lived `mcp:serve` never holds it. A dead owner's lock is reclaimed through a PID probe; a live owner is waited on for `DOWEL_LOCK_TIMEOUT` seconds (default 600), then the call fails naming its pid. The wait prints `dowel: waiting for another dowel invocation to finish...` on stderr. If it never clears, regenerate a wrapper that predates the release lock with `dart run dowel make:fast-cli --force`, or `rm -rf .dowel/.dowel.lock`.

`plugins:refresh` (so `plugin:install` too) and `plugin:uninstall` purge the bundle and the stamp; `commands:refresh` and `make:command` delete only the stamp, and the old bundle stays until the rebuild replaces it. Either way the next `./bin/dowel` call rebuilds; `make:fast-cli --force` rebuilds it at once. If `./bin/dowel` still does not see a command you just generated, run `rm -rf .dowel/cli-bundle .dowel/build.stamp && ./bin/dowel list`, or use `dart run :dispatcher <cmd>`.

## MCP entry points

| Aspect | `dart run dowel:mcp` | `./bin/dowel mcp:serve` |
|:---|:---|:---|
| Entry | `bin/mcp.dart` of the dowel package | `bin/dispatcher.dart` of the host app |
| Loads `lib/app/_plugins.g.dart` | No | Yes |
| Tools | Substrate only | Substrate plus every plugin's `mcpTools()` |
| Use | Debugging dowel itself | The dev loop in a consumer app |

`mcp:install` writes the dispatcher shape: `{"command": "./bin/dowel", "args": ["mcp:serve"], "cwd": "."}` under `mcpServers.dowel`. Where `./bin/dowel` is absent, or on Windows, it writes `dart run :dispatcher mcp:serve`.

Plugin tools missing from `tools/list` (`dowel_list` shows command namespaces and is no proof either way):

1. Read `.mcp.json`: `dart run dowel:mcp` is the substrate entry and never lists plugin tools.
2. Read `.dowel/plugins.json` and `lib/app/_plugins.g.dart` (`autoDiscoveredProviders()` must be non-empty). Run `./bin/dowel plugins:refresh`; if `plugins.json` is empty too, run `./bin/dowel plugin:install <name>`.
3. Reconnect the MCP client (Claude Code: `/mcp reconnect dowel`); the server does not signal tool-list changes.
4. Read the stderr boot line `[dowel_mcp] registered N tools (M filtered; P plugin + S substrate)`: `P` is the plugin tool count before filtering, and `M` above zero means a filter is denying tools.

## Recovery cases

- **A second `dowel_start` for the same project.** `start` reads this project's own session first (not the pointer, so another project's app never blocks it) and launches nothing over a live one. Exit 1, `This project already has a running app`: use `dowel_hot_restart` for new code, `dowel_restart` to relaunch, or `dowel_stop`. Exit 75, `is still building` or `Another dowel start ... is launching the app` (with `DOWEL_START_SLOTS`, `or waiting for a start slot`): follow `dowel_status` instead of calling `dowel_start` again. A session whose app is gone, or whose pid now belongs to a newer process, is cleaned up as `stop` would and the start goes on, so no `dowel_stop` is needed before it. A session file that `dowel_stop` cannot clear: remove that project's directory under `~/.dowel/sessions/` and retry. Removing only `~/.dowel/state.json` clears the pointer, not the session; `rm -rf ~/.dowel/sessions` clears every project.
- **`dowel_start { reuse: true }` or `start --reuse`.** Over a live app of this project it does a confirmed hot restart instead of refusing, takes no start slot, and prints the lines of a start plus `reused`. Pass the same options as the first start. Exit 1 with `was not reused` says why and neither stops nor relaunches the app: a setting differs or was never recorded, a profile build, `pubspec.yaml`, `pubspec_overrides.yaml`, `pubspec.lock`, a native source or a define file changed after the build, or the hot restart failed. For a changed file run `dowel_restart`; for a changed setting `dowel_restart` with that option, or `dowel_stop` and the same call again (the only way for `dds`). Exit 75: still building, or the hot restart has no verdict yet. It does not check the native code of path dependencies or the Flutter SDK, and in a browser the URL and storage stay.
- **`booting: true` and no `vmServiceUri`.** The caller gave up before the URI was scraped, typically at a client's tool-call limit on a cold iOS or Android build; the app is up. A `--cdp-port` session is the exception: only its own `start` opens the Chrome the URI waits for, so when `status` says that the start is gone, run `start` again and it clears the session. Otherwise do not re-run `start` or hand-write the file. The next plugin tool, `dowel_tinker` call or CLI connected command (`./bin/dowel tinker --eval=1`) reads the URI back from the log and completes the record; the CLI exits 75 while the build is still running and 1 when the recorded process is gone. If it does not clear, `flutter run` is failing: read the log.
- **CLI `start` exits 75** (`flutter run (pid N) is still building after Ns`): the plain branch while the app is alive; treat it as the interrupted start above and do not re-run `start`. Exit 1 with `exited before announcing a VM Service URI` is the real failure, and `was stopped or replaced while it was starting` means a `stop` or `restart` from elsewhere took the session. The `--cdp-port` branch records its session before it waits for the web server; when it fails it reaps what it spawned, deletes that session and exits 1. SIGINT and SIGTERM do the same and exit 130 or 143; a start on the plain branch leaves its build running.
- **`This start is queued`** (exit 75 from `dowel_start` or `dowel_restart`): `DOWEL_START_SLOTS` starts are running already. Nothing was started or stopped and no session was recorded, so `dowel_status` has nothing to follow: make the same call again in a few seconds.
- **`<ext> is not registered in the running app yet`** (exit 75): the app is still booting, or it is a release build or lacks the plugin. Wait and retry.
- **Connected calls fail after a restart, stop and start, or device change.** The MCP server drops its VM client when the old app's socket closes and dials the URI the session records now on the next call; a plugin tool call that finds the old connection disposed is not run again and reports that its outcome is unknown. So check whether it took effect, then retry it after `dowel_status` shows the new app `alive`. Reconnect the MCP client (Claude Code: `/mcp reconnect dowel`) only if it keeps failing.
- **`start --cdp-port` failures.** `CDP port <N> is already in use` and `Port <web-port> is already in use` fail before anything is spawned, or before Chrome when the CDP port was taken during the build (free the port with `lsof -ti tcp:<port>` or pick another). `Chrome binary not found` names the expected path. A Flutter SDK older than 3.30.0 is refused on this branch. `Chrome failed to open debug port <N>` comes after the build; `start` has then stopped `flutter run` and Chrome and exits 1.
- **`doctor` reports the default web port busy.** Another process holds TCP 3100; pass `--port=<N>` to `start`.
- **Reset everything for a project.** `./bin/dowel stop`, remove its session directory once the recorded pids are gone (`stop` keeps the session of an app that is still alive), then `./bin/dowel start`.

## Two projects at once

Each project has its own session directory, so state, log and FIFO do not collide; ports do. Only `--cdp-port` starts probe ports, so give every web session its own `--port` and `--cdp-port`:

```bash
./bin/dowel start --device=chrome --port=3100 --cdp-port=9333   # project A
./bin/dowel start --device=chrome --port=3180 --cdp-port=9380   # project B
```

`--vm-service-port` separates two projects only on a device that honours it; desktop and web-server sessions, for example, ignore it, and `start` warns when you passed it and the VM Service listens elsewhere.

Run commands from inside the project they belong to. A CLI command that would act on another project's app refuses and names both paths, but plugin tools and `dowel_tinker` over MCP, and a worktree inside the recorded root, are not refused: check `dowel_status` (`projectRoot`, `ownedByThisProject`) before acting. Pass `--state=<path>` to name a session outside the directory.
