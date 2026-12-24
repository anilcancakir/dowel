# MCP Tool Reference

Catalogue of every MCP tool surfaced by `dowel` directly. The MCP server exposes
the **substrate tools** (always available) plus plugin-contributed tools when the matching
provider is registered in the consumer's `bin/dispatcher.dart`. Plugin tool catalogues live on
each plugin's own documentation site (see [Plugin Tools](#plugin-tools) below).

- [Tool Naming Convention](#tool-naming-convention)
- [Substrate Tools](#substrate-tools)
  - [dowel_start](#dowel_start)
  - [dowel_stop](#dowel_stop)
  - [dowel_status](#dowel_status)
  - [dowel_logs](#dowel_logs)
  - [dowel_restart](#dowel_restart)
  - [dowel_reload](#dowel_reload)
  - [dowel_hot_restart](#dowel_hot_restart)
  - [dowel_doctor](#dowel_doctor)
  - [dowel_list](#dowel_list)
  - [dowel_tinker](#dowel_tinker)
- [Plugin Tools](#plugin-tools)
- [Filter Configuration](#filter-configuration)
- [Related Documentation](#related-documentation)

---

<a name="tool-naming-convention"></a>
## Tool Naming Convention

### Substrate tools

Substrate tools are built-in dowel commands exposed by `McpServer` directly. Their names
follow the pattern `dowel_<command>` where the dowel command name is transformed:

- `:` (namespace separator) becomes `_`
- `-` (word separator) becomes `_`

Examples: `start` maps to `dowel_start`; `hot-restart` maps to `dowel_hot_restart`.

### Plugin tools

Plugin tools are contributed via `DowelServiceProvider.mcpTools()`. Each plugin package
owns a prefix that matches the package name or domain:

| Plugin package | Tool prefix | Reference |
|:---|:---|:---|
| `tapir` | `tapir_` | [anilcancakir.com/tapir/docs/mcp/tool-reference](https://anilcancakir.com/tapir/docs/mcp/tool-reference) |
| `crumbs` | `crumbs_` | [anilcancakir.com/crumbs/docs/mcp/tool-reference](https://anilcancakir.com/crumbs/docs/mcp/tool-reference) |

The same `:` and `-` transformation applies inside the suffix part.

### Exclusions from the allowlist

Interactive (`help`), codegen (`make:*`, `*:refresh`), installer (`plugin:*`,
`install`), and MCP meta (`mcp:*`) commands are intentionally excluded. They
either require a TTY, mutate source on disk (better served by the client's own file tools),
or recurse into the MCP server itself. `tinker` was previously excluded as interactive but
is now absorbed into the substrate as `dowel_tinker` (the `--eval` one-shot path drives
the MCP surface).

---

<a name="substrate-tools"></a>
## Substrate Tools

The substrate tools are always present when the MCP server starts. They are served
in-process: the server builds a `MapInput` from the MCP arguments, runs the dowel command
via `BufferedOutput`, and returns the exit code and the captured output as MCP text content,
starting with a `` # `dowel <command>` exit N `` line; `isError` is set when `N` is not `0`.
Every option a command declares has an input property of the same name: an option is a string, a
flag a boolean and a repeatable option an array of strings.

### dowel_start

Maps to dowel command: `start`

Starts the Flutter app in debug mode and records the process PID and VM Service URI in
this project's session file. Once it exists the plugin tools (tapir, crumbs,
tinker) can connect to the running VM.

The call launches nothing when this project already has a live app. It exits `1` when the app is up:
use `dowel_hot_restart`, `dowel_restart` or `dowel_stop`. It exits `75` while the app is still building:
follow `dowel_status`. A session whose app is gone is cleared first, and another project's app never
blocks the call.

With `reuse: true` a live app that still is what the call would build gets a hot restart, and the
success lines end with `reused`. When a setting, a pubspec file, a native source or a define file
differs, or the app is a profile build, the call exits `1`, says why and leaves the app alone: run
`dowel_restart`. See [Reusing a running app](../commands/start.md#reuse).

With `DOWEL_START_SLOTS=N` in the server's environment, at most N starts run at once. When no slot is
free, the call exits `75` at once, says that the start is queued and starts nothing: make the same call
again. The CLI waits instead, see [Queueing starts](../commands/start.md#start-slots).

| Parameter | Type | Default | Description |
|:---|:---|:---|:---|
| `device` | string | `chrome` | Flutter device id. Common values: `chrome` (web), `macos` (desktop), `<adb-serial>` (Android), or any id from `flutter devices`. |
| `port` | string | `3100` | Web port for the chrome device (numeric string). Ignored for non-web devices. |
| `vm-service-port` | string | `8181` | VM Service port requested from `flutter run` and recorded as `vmServicePort`. Connect to the port in `vmServiceUri`: a device that forwards no device-side port (desktop and web-server sessions, for example) ignores the request. |
| `dds` | boolean | `false` | Enable the Dart Development Service (DDS) proxy. Set `true` when a tool requires DDS-only features. |
| `profile-static` | boolean | `false` | Run a device (Android, iOS, desktop) with `flutter run --profile`: release-like performance, no hot reload. On `chrome` it only tags the session, because a web profile build has no VM Service. |
| `cdp-port` | string | (none) | Chrome DevTools Protocol port (numeric string). Runs Flutter on `-d web-server` and launches Chrome on the served app with `--remote-debugging-port=N`; needed by the plugin tools that resize or emulate a device. Omit for a plain start. |
| `headless` | boolean | `false` | Run the Chrome of the CDP port without a window. Needs `cdp-port`; refused without it. The page is 1440 by 757 px. Omitted, it is `true` when the server's environment has `DOWEL_HEADLESS=1`. Carried across a restart. |
| `background` | boolean | `false` | Keep a macOS app from coming to the front when Flutter attaches to it. Needs `device: "macos"` on a macOS host; refused otherwise. Omitted, it is `true` when the server's environment has `DOWEL_BACKGROUND=1`. Carried across a restart. |
| `sound` | boolean | `false` | Let the app be heard. Without it an app starts muted where dowel can mute it, see [Sound](../commands/start.md#sound). Omitted, it is `true` when the server's environment has `DOWEL_SOUND=1`. Carried across a restart. |
| `reuse` | boolean | `false` | Hot restart this project's running app instead of refusing, when it still is what this call would build. Without a running app it is a plain start. |
| `timeout` | string | `90` | Seconds to wait for the VM Service URI (numeric string). Raise it for a cold native build. |
| `flutter-arg` | array of strings | (none) | Extra arguments forwarded verbatim to `flutter run`, one per item (for example `["--dart-define=KEY=VALUE", "--flavor=dev"]`). Forwarded last, so a repeated flag overrides the default this tool chose. Carried across a restart. |

### dowel_stop

Maps to dowel command: `stop`

Outside a browser session it first writes `q` to the Flutter tool and waits up to 5 seconds
for it to exit, because only then does Flutter delete the compiled app from the temp
directory. Then it sends `SIGTERM` to the process group of the tool, so `frontend_server` and
the other children stop with it, and waits up to 5 seconds for the group. A member still
there is sent `SIGKILL` and waited on for up to 5 seconds more; then, on a web session, the
web port gets up to 5 seconds to come free. A CDP session's Chrome is stopped the same way,
with its CDP port. A pid that now belongs to a process started after the session was recorded
is left alone. The call returns once the app is gone (about 16 seconds at worst, 30 with
Chrome), so a `dowel_start` straight after it does not race the old app for its port. Then it deletes this project's session; an app that outlives `SIGKILL`
keeps its session and fails the call, so it can be retried. On an Android device it also runs
`adb -s <serial> shell am force-stop <applicationId>` (the id comes from
`android/app/build.gradle*`), because signalling the flutter tool leaves the app running.
After this call, plugin tools will fail until `dowel_start` is called again.

No parameters.

### dowel_status

Maps to dowel command: `status`

Reads this project's session and returns the current process state as JSON: PID, device,
VM Service URI, start timestamp, and whether the process is still alive.

No parameters.

### dowel_logs

Maps to dowel command: `logs`

Returns the log captured from the Flutter process since this project's session started, in
the text of the tool result (after the `` # `dowel logs` exit 0 `` header). Use this to see
compilation errors, framework warnings, and `print()` output from the app. The command writes
through its captured output, never straight to the server's stdout, which is the JSON-RPC channel.
It answers with `isError` and a warning when no log exists yet.

No parameters. The tool returns the log once. Following it is a CLI feature
(`./bin/dowel logs --follow`), because a tool call answers only when the command ends and a
tail never ends; a call that passes `follow: true` anyway is refused with `isError`.

### dowel_restart

Maps to dowel command: `restart`

Stops the running Flutter app and starts it again (stop plus start, not a hot restart). The
relaunch carries the prior session's device, web port, VM Service port, CDP port, `--flutter-arg`
values, profile build mode, headless and background modes and sound setting across. The Dart process
is new, so all in-memory state is lost.
For the `R` keypress, use [dowel_hot_restart](#dowel_hot_restart).

Every parameter is optional; an omitted one keeps the value of the prior `dowel_start`, so a
restart can change one setting and keep the rest. The MCP server reconnects to the new app on the
next call that needs the VM Service.

A restart needs a start slot as well when `DOWEL_START_SLOTS` is set. It takes the slot before it
stops the app, so a call that exits `75` as queued leaves the old app running.

| Parameter | Type | Description |
|:---|:---|:---|
| `device` | string | Flutter device id. Omit to keep the prior session's device. |
| `port` | string | Web port (numeric string). Omit to keep the prior port. |
| `vm-service-port` | string | Requested host VM Service port (numeric string); the port in `vmServiceUri` is the one to connect to. Omit to keep the prior request. |
| `cdp-port` | string | Chrome DevTools Protocol port (numeric string). Omit to keep the prior port. |
| `profile-static` | boolean | Profile build on a device. Omit to keep the prior build mode; `false` forces a debug build. |
| `headless` | boolean | Chrome without a window. Needs a CDP port, given or kept; `true` without one is refused and the app keeps running. Omit to keep the prior mode; `false` brings the window back. |
| `background` | boolean | Keep a macOS app from coming to the front when Flutter attaches to it. `true` on another device is refused and the app keeps running. Omit to keep the prior mode; `false` turns it off. |
| `sound` | boolean | Let the app be heard. Omit to keep the prior setting; `false` mutes it. |
| `flutter-arg` | array of strings | Extra arguments forwarded verbatim to `flutter run`. Omit to keep the prior session's arguments; passing any replaces the whole carried set, and `[]` clears it. |

### dowel_reload

Maps to dowel command: `reload`

Sends `r` to the stdin of the running `flutter run` process (through the FIFO the session
records), so it works on every device target. Equivalent to pressing `r` in the flutter run
terminal. Updates code in place; widget state is preserved.
Faster than `dowel_restart` but does not pick up changes to `initState` or constructor
bodies.

The call waits up to 40 seconds for Flutter's answer. Exit 0 means Flutter reloaded, and the result
carries its `Reloaded` line. Exit 1 means the app does not run the new code; the result carries what
Flutter logged after the key, such as the compiler error. Exit 75 means the outcome is unknown: read
[dowel_logs](#dowel_logs), then call again. A profile build is refused, because Flutter ignores the
key there; use [dowel_restart](#dowel_restart). The exit codes are listed under
[Lifecycle](../commands/index.md#lifecycle).

No parameters.

### dowel_hot_restart

Maps to dowel command: `hot-restart`

Sends `R` to the stdin of the running `flutter run` process (the same FIFO as `dowel_reload`):
tears down the widget tree and rebuilds from `main()` while keeping the Dart VM alive. Faster than a full process restart; slower than hot reload. Use
when hot reload cannot pick up the change (e.g. changes to `StatefulWidget.createState`,
`didChangeDependencies`, or provider boot logic).

It waits for Flutter's answer and exits like [dowel_reload](#dowel_reload).

No parameters.

### dowel_doctor

Maps to dowel command: `doctor`

Runs four preflight checks, each reported as pass or fail: `flutter --version`,
`dart --version`, port 3100 free, and a Flutter SDK of 3.30.0 or newer (needed for
`--cdp-port`). It also prints advisory warnings for a stale `.mcp.json` entry, files left by
the package dowel replaced, and an SDK too old for CDP commands; those never change the exit
code. Run this first when `dowel_start` fails unexpectedly.

No parameters.

### dowel_list

Maps to dowel command: `list`

Lists every registered dowel command with its signature and description. Output mirrors
`dart run dowel list`. Useful for discovering commands contributed by plugin providers
registered in the consumer's `bin/dispatcher.dart`.

No parameters.

### dowel_tinker

Maps to dowel command: `tinker`

Evaluate a Dart expression inside the running Flutter app via the VM Service evaluate RPC.
Takes required `eval` argument (Dart expression). Returns the formatted evaluation result
as text. Dispatch follows the same lazy-reconnect path as plugin VM-extension tools; the
expression runs in the foreground isolate's root library scope and is passed through the
`Tinker.casters` chain before return.

| Parameter | Type | Default | Description |
|:---|:---|:---|:---|
| `eval` | string | (required) | Dart expression to evaluate in the running app's root library (e.g. `User.current.name`, `MonitorController.instance.refresh()`, `1+1`). Runs synchronously in the foreground isolate; the formatted result returns as text. |

A blank `eval` is a usage error (exit `1`, `--eval needs a Dart expression`): it never starts the
REPL, which would read the JSON-RPC channel on stdin.

---

<a name="plugin-tools"></a>
## Plugin Tools

Plugin tools are contributed by sibling packages via `DowelServiceProvider.mcpTools()`.
They surface in the MCP server only when the corresponding provider is registered in the
consumer's `bin/dispatcher.dart` and the MCP server is restarted (run `./bin/dowel mcp:serve` or
`dart run :dispatcher mcp:serve` on Windows or when `bin/dowel` is absent). Both entries serve the
substrate tools plus the plugin tools; `dart run dowel:mcp` serves the substrate tools only.

Each plugin tool dispatches over a `ext.<domain>.*` VM Service extension registered by the
plugin inside the running Flutter app.

---

### tapir

E2E interaction driver. Tools operate over `ext.tapir.*` VM Service extensions installed by
`tapir` inside the running app. Tool names use the `tapir_` prefix.

The plugin's MCP tool catalogue evolves alongside the package; the canonical reference lives
at [anilcancakir.com/tapir/docs/mcp/tool-reference](https://anilcancakir.com/tapir/docs/mcp/tool-reference)
(per-tool input schema, required parameters, return shape, example invocations).

---

### crumbs

Runtime inspector. Tools read ring buffers populated by `ext.crumbs.*` VM Service
extensions installed by `crumbs` inside the running app. Tool names use the
`crumbs_` prefix.

The plugin's MCP tool catalogue evolves alongside the package; the canonical reference lives
at [anilcancakir.com/crumbs/docs/mcp/tool-reference](https://anilcancakir.com/crumbs/docs/mcp/tool-reference)
(per-tool input schema, required parameters, return shape, example invocations).

---

### Tinker (absorbed into the substrate)

The connected REPL is no longer a plugin tool: it ships as the substrate's
`dowel_tinker` (see above). `magic_tinker` is still consumed by the host app for the
interactive REPL CLI (`dart run dowel tinker`), but its MCP surface has been removed
to avoid duplicating the substrate path. Use `dowel_tinker` from any MCP client for
live state inspection, controller calls, or facade events.

---

<a name="filter-configuration"></a>
## Filter Configuration

The MCP server applies a three-layer filter (file, then env vars, then CLI flags) to
control which plugin tools surface. Each layer uses Cargo-style replacement for allow lists
and union for deny lists.

### Precedence rules

- **Allow lists**: CLI replaces env, which replaces file. A non-null allow list at a higher
  layer REPLACES the lower layer entirely. Null means "no opinion at this layer."
- **Deny lists**: union of all three layers. A tool denied in any layer stays denied.
- **Deny wins over allow**: when a name appears in both the effective allow set and the
  effective deny set, the deny wins.

### Layer 1: `.dowel/mcp.json`

Place this file in the project root (next to `bin/dispatcher.dart`); the server reads it relative to its working directory. Commit it: only the AOT cache under `.dowel/` is gitignored.

```json
{
  "packages": {
    "allow": null,
    "deny": []
  },
  "tools": {
    "allow": null,
    "deny": []
  }
}
```

Field reference:

| Key | Type | Meaning |
|:---|:---|:---|
| `packages.allow` | `null` or `string[]` | `null` = allow all packages; array = allow only named packages |
| `packages.deny` | `string[]` | Package names always excluded (wins over allow) |
| `tools.allow` | `null` or `string[]` | `null` = allow all tool names; array = allow only named tools |
| `tools.deny` | `string[]` | Tool names always excluded (wins over allow) |

Package names match `DowelServiceProvider.providerName`: `dowel` (substrate),
`tapir`, `crumbs`. Tool names match `McpToolDescriptor.name` exactly
(e.g. `dowel_tinker`, or any name listed on each plugin's tool-reference site).

### Layer 2: environment variables

| Variable | Effect |
|:---|:---|
| `DOWEL_MCP_PACKAGES_ALLOW` | CSV of package names to allow |
| `DOWEL_MCP_PACKAGES_DENY` | CSV of package names to deny |
| `DOWEL_MCP_TOOLS_ALLOW` | CSV of tool names to allow |
| `DOWEL_MCP_TOOLS_DENY` | CSV of tool names to deny |

### Layer 3: CLI flags

Pass flags directly to the MCP server invocation:

```bash
./bin/dowel mcp:serve \
  --include-package=tapir \
  --exclude-tool=dowel_stop
```

CLI flags replace the env + file allow lists and are unioned into the deny sets.

**Example: expose tapir tools only**
`{ "packages": { "allow": ["tapir"], "deny": [] }, "tools": { "allow": null, "deny": [] } }`

**Example: hide destructive substrate tools**
`{ "packages": { "allow": null, "deny": [] }, "tools": { "allow": null, "deny": ["dowel_stop"] } }`

---

<a name="related-documentation"></a>
## Related Documentation

- [MCP Overview](overview.md): architecture, transport, and server entry points
- [MCP Setup](setup.md): consumer registration, `.mcp.json`, and first-run checklist
