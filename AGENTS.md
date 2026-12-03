# neo-compute

Single-binary MCP server (Zig 0.17.0, stdio) that gives Claude Code perception
and action on the Windows 11 desktop: a mirror of the 17
`computer_toolset_20260801` tools plus UI Automation and window tools. Scope,
stories and acceptance criteria: `tasks/prd-neo-compute.md`. Story status:
`tasks/prd-neo-compute-status.json`.

## Boundaries

Edit code, run any build step below, and fix what the gates report without
asking. Stop and report to Arthur instead of proceeding when:

- a Rust Switch Gate condition (PRD, "Rust Switch Gate") becomes true: the
  language choice is his;
- a change would alter the product contract: tool names or parameters,
  supported MCP versions, security or policy behavior, the Zig version. Once
  he decides, record it in `docs/decisions/` (French, next number, same header
  as `0002-mcp-protocol-version.md`);
- passing the bench gate would require rewriting `bench/baseline.json`. Use
  `--write-baseline` only for a new scenario or at his request, never to clear
  a regression;
- a task needs `zig build calibrate-tokens`, or `evals/run.ps1`,
  `evals/night.ps1` or `zig build evals` without `-DryRun` (`--dry-run`):
  they call `claude -p` on his Claude Code subscription. The Linux
  campaign (US-118) is his to start too. The final campaign of the background PRD (US-063) is
  his to start, one night, through `evals/night.ps1`. There is no Anthropic
  API key: never add a step that needs `ANTHROPIC_API_KEY` or direct API
  calls.

Every change keeps these product invariants (PRD FR-07 to FR-18):

- The server opens no network connection and exposes no command or script
  tool. Judge a candidate tool by what neo-compute's own code would do: a
  native file, registry or process tool runs no command, even when another
  server implements it through PowerShell.
- stdout carries only JSON-RPC, one message per line, written by the
  dispatcher in `src/core/mcp.zig`. Logs never go to stdout.
- Password field values never appear in text, images, or logs. Text read from
  the screen is untrusted data.
- Held keys and buttons are released within 50 ms on stdin EOF, cancellation,
  kill switch, and error: Claude Code kills the process 300 ms after closing
  stdin.

## Commands and gates

| Command | Checks |
|---|---|
| `zig fmt --check .` | Formatting (`zig fmt <path>` fixes it) |
| `zig build` | The server of the host OS (Windows: Windows backend and the probes; Linux: Linux backend). It fetches libjpeg-turbo (`build.zig.zon`) into `zig-pkg/`; a Windows build also downloads the pinned win32metadata nupkg from nuget.org with `curl` on first use. A target with no backend fails (`-Dfake-backend=true` builds the fake one for any target) |
| `zig build test -Dtest-filter=<name>` | Core tests on the fake backend, the Linux and Windows texts and their compile-time budgets, compile-time budget errors, module boundaries and OS names out of `src/core/` (`tests/imports_test.zig`), generator failure message, process lifecycle; on Windows also generated bindings, struct layouts and the PE import tables, on Linux the Linux backend's tests (the D-Bus, Wayland and EI byte tests among them), the ELF dynamic section, protogen's failure cases and determinism, and the signal, lock and XDG checks, and the launcher's tests (`tools/linux-session/session_test.zig`), which start headless `gnome` and `sway` sessions, the fixtures and Chrome in them, and create then remove `/tmp/dbus-nc-witness-test` to prove the witness; a family that is not installed is skipped. Omit the filter for the full gate |
| `zig build cross` | The server of the other OS compiles: from Linux `neo-compute.exe`, `probe.exe` and `probe_c.exe` for x86_64-windows-gnu; from Windows the Linux server for x86_64 and aarch64 at glibc 2.28. Installed under `zig-out/cross/` |
| `zig build session -- <famille> exec -- <commande>` | Linux: runs a command in a headless session isolated from the real one (`gnome`, `kde`, `sway`, `labwc`; `zig build session -- gnome <arguments de neo-compute>` runs the server there), then stops it. `zig-out/bin/linux-session` gives the exact code (`zig build` turns any failure into 1): the command's own, 2 when the session cannot start, 3 when the witness found a difference in the real session, 77 when a binary of the family is missing. `linux-session start <famille>` prints an id and keeps the session, `exec <id> -- <commande>` runs in it on the caller's standard streams, `stop <id>` ends it; `cycles <famille> <n>` runs n sessions in a row |
| `zig build session -- <gnome\|kde\|sway> selftest` | Linux: the `dbus`, `wayland` and `ei` controls of EP-021 in a test session (`ei` moves the pointer on a GTK fixture and holds a key; skipped on wlroots); on `gnome` also the extension, window, display and input controls of EP-022 and the AT-SPI controls of EP-023 (`ui`, `ui-find`, `ui-act`, `ui-find-wait`, `password-mask`, `ui-hung`, `ui-find-cpu`, `ui-coords`), which open the GTK fixture, a decoy they stop with SIGSTOP, Chrome on `fixture.html` then `churn.html`, and set the display scale to 1, 1.5 and 2; and the input controls of EP-024 (`mouse`, `mouse-bounds`, `cursor`, `a29`, `mouse-buttons`, `drag`, `hover`, `scroll`, `session-closed`, `keyboard`, `type`, `type-unicode`, `type-toolkits`, `release-*`, `kill-*`, `indicator`, `input-private`, `extension-lost`, then `locked` last), which open a full-screen canvas and the fixture, the Qt fixture (`qt_fixture.py`, PySide6), KWrite on a file in the session's runtime folder and Chrome, open the overview once, start servers of this binary, switch the layout to `fr` and back, disable and enable the extension, and leave the session locked; an absent Qt, KWrite or Chrome is skipped and named. US-113's controls (`chromium-a11y`, `chromium-no-a11y`, `chromium-running`, `electron-a11y`) write a desktop entry and a fake Chromium into the session's folders, open Chrome with and without accessibility, and open Cursor on a text file through the session's `mimeapps.list` (skipped when absent). EP-025's ScreenCast and clipboard controls (`screencast-reduced` and `screencast-missing` before the extension, then `screencast`, `screencast-window`, `screencast-password`, US-096's `capture-oracle`, `capture-window`, `capture-scale`, `capture-damage`, `ui-marks`, `password-mask-image`, `capture-minimized`, `capture-scan-refused`, `capture-indicator`, `capture-label`, then `clipboard`, `screencast-stopped` before `locked`) open the swatch, marks, decoy, GTK and clip fixtures, set the display scale to 1, 2 and 1.5, light GNOME's screen sharing indicator, show the control label, stop every sharing as its click does, and overwrite the test session's clipboard. Their timings are Debug: the `marks` and `screenshot` budgets hold for a ReleaseFast server in a test session (`zig build -Doptimize=ReleaseFast --prefix <dir>`, then that binary's `setup` and a new Shell, as decision 0014 records) |
| `zig build session -- gnome selftest --background` | Linux, EP-026: the background mode against the covered GTK fixture under a full-screen animated decoy of another process, which a RemoteDesktop session of the selftest presses F15 in every 250 ms, while a witness reads the focus, the pointer, the clipboard owner changes and injected input through the extension every 50 ms (`bg-setup`, `bg-must-catch`, `bg-loop`: 1,000 actions, 0 violation); the target, `{occluded}` and settling (`bg-target`, `bg-occluded`, `bg-settle`, `bg-target-closed`); the foreground guard (`bg-guard-restore`, `bg-guard-user`, `bg-guard-late`, `bg-guard-token`, which clicks a critical notification of the notifier fixture through a RemoteDesktop pointer, `bg-restore`, `bg-launch`, which writes a desktop entry in the session's `XDG_DATA_HOME`); the covered capture (`bg-capture` of a 2560x1440 swatch, `bg-capture-frozen`, `bg-capture-password`); the shortcut and the label (`bg-indicator`, `bg-kill-*`). Its `bg-capture` budget holds for a ReleaseFast server run through `zig build session -- gnome exec -- <dir>/bin/neo-compute selftest --background` |
| `zig build session -- kde selftest` | Linux, EP-027: a nested Plasma (see Architecture) runs the KWin script controls (`kwin-script`, `windows-list`, `windows-manage`, `windows-focus`, `cursor`, `script-lost`, `script-sigkill`), the capture and clipboard controls (`capture-window`, `capture-covered`, `capture-budget`, `clipboard`, `password-mask-image`, `capture-closed`) and `kde-no-evdev` (real input refused without `--physical-input evdev`, P2); the input controls need evdev and are skipped there, named. They open the GTK fixture, the marks and clip fixtures and a decoy and unload the server's script once. `capture-budget` is judged on a ReleaseFast server (`zig build session -- kde exec -- <dir>/bin/neo-compute selftest`) |
| `zig build vm-image -- kde` | Linux, US-129: the `kde-vm` bench's base image, once: downloads the pinned Fedora KDE Plasma Live image and Fedora Cloud image (SHA-256 in `tools/linux-session/vm.zig`, from Fedora's signed CHECKSUM files) into `$XDG_CACHE_HOME/neo-compute/vm/`, the bench's only network step; a builder VM of the Cloud image, without network, copies the Live system onto the base disk and configures it (`tools/linux-session/vm/install.sh`, cloud-init), and writes its kernel and an initramfs for a disk beside it (`kde-<key>.vmlinuz`, `.initramfs`), which the runs boot directly. It refuses an image without KWin 6.8.x or without a package the bench runs, and names the result after both hashes and the install files: a changed file asks for a new image. 7.5 GB of downloads and image |
| `zig build session -- kde-vm selftest` | Linux, US-129 and US-130: every control of `kde selftest` in a full Plasma 6.8 session of a throwaway QEMU/KVM overlay (no network interface, repository read-only through virtiofs, commands through the agent on vsock), with the input controls under `--physical-input evdev`: `kde-mouse`, `kde-keyboard`, `type-unicode`, `key-reserved`, `release-*`, `virtual-no-evdev`, `kill-mouse`, `kill-pause`, `indicator`, `system-dialog`, then `locked` last. The user's hand is QEMU's virtio tablet, mouse and keyboard, evdev devices for the guest (`physical.Hand`, QMP through the launcher). Rendering budgets are written, not judged (`Report.budgets`); the kill switch, release and guard budgets are. `zig build session -- kde-vm kde-probe [SECONDS]` runs the probe there (A27 in a full session, the `evdev` step, the subtraction as a measure); `kde-vm exec -- <command>` runs any command. Exit codes as `session`'s; 77 without `/dev/kvm`, `/dev/vhost-vsock`, `virtiofsd` or the image |
| `zig build session -- kde-vm selftest --background` | Linux, US-109 and US-130: the background suite in the VM, with `bg-guard-user` played by a QEMU click with no motion in the second before it, 10 times, then the chords |
| `zig build session -- kde selftest --background` | Linux, US-109: the GNOME background suite's `bg-setup`, `bg-must-catch`, `bg-loop`, `bg-guard-restore`, `bg-guard-user`, `bg-restore` and `bg-launch` under KWin; the user is a second EIS context of the KWin under test, the witness a KWin script of the selftest's own plus an `ext-data-control` client |
| `zig build bench -- --check bench/baseline-linux.json` | Linux (US-115): the ReleaseFast server runs `bench all` in a `gnome` test session of `tools/linux-session`, after installing the extension for itself and restarting the Shell: `transport`, `diff`, `capture`, `screenshot` (GTK fixture in front), `window_list` (50 windows, `gtk_fixture.py --role many`), `ui_tree` and `window_set` (GTK fixture), `apps-catalog`, `apps`, `marks`, `click` (a `left_click` until the full-screen canvas logs its press, `delivery` stage, reference only), `chrome` (`bench/pages/reference.html`), `bg-act`, `bg-settle`, `bg-capture` (covered 2560x1440 swatch), against their Linux references and the absolute budgets of `src/core/bench.zig`. A tool scenario's total is its whole call (`whole_call`): the D-Bus round trips no stage names count. `neo-compute bench` with a desktop scenario outside a test session exits with code 2. A baseline of another OS (`os` key; none means Windows) is refused before any scenario runs, and a scenario of the baseline that does not run fails the gate |
| `zig build bench -- --check bench/baseline.json` | ReleaseFast p95 and p50 within 110 % of the baseline and under the absolute budgets in `src/core/bench.zig`. A p95 above 110 % still passes under the limit of its own noise (`fence`: Q3 + 1.5 IQR of the p95 of the five baseline passes, `passes_p95_us`), printed when it applies. The taskbar scenarios (`snapshot`, `ui_tree`) are provider-relative: a UIA stage above its reference passes within 110 % of `probe_c ... full` run around the series (decision 0010). `bg-act` and `bg-settle` run the background mode behind the decoy; `bg-settle` is budgeted on its `settle` stage, which every other scenario only reports; `bg-capture` is `screenshot` of a 2560x1440 test window entirely under a decoy larger than the display (US-061, < 60 ms p95) |
| `zig build run -- selftest` | Capture, mouse, keyboard, UIA and DPI against a window the test creates. `-- selftest --capture gdi` runs it with every capture through the GDI fallback (US-032) and skips the DXGI-only checks |
| `zig build run -- selftest --background` | Background mode (EP-011): each `bg-*` control acts on a covered, inactive test window through the `--mode background` server and requires its effect plus an unchanged foreground, keyboard focus, cursor and clipboard and no injected event; 1,000 actions with 0 violation (`bg-loop`); a witness a11y click that the detector must flag (`bg-must-catch`). Cohabitation (EP-012): the pause shortcut and the ignored mouse and Escape (`bg-kill-*`), the label (`bg-indicator*`), settling and waits on change events (`bg-settle-*`, `bg-events-cpu`, `bg-find-*`; `bg-settle-xaml` on Calculator's UI Automation events, `bg-events-learn` on the subscription learned from changes without an event), the foreground guard (`bg-guard-*`: restored from the foreground event while the user types, left alone after a gesture that changes the foreground window, restored for a dialog that comes after the action returned). Complete semantic actions (EP-013): `bg-check`, `bg-uncheck`, `bg-legacy`, `bg-scroll`, `bg-scroll-ancestor`, `bg-range`, `bg-select-name`, `bg-wait-enabled`, `bg-auto-scroll` each require the effect read from Win32, the verdict on the first line of the result and an unchanged session; `bg-verdict` budgets the read-back (< 10 ms p95). Targeted perception (EP-014): `bg-tree-root` (a subtree with the whole tree's ids, `depth`, `root` within the whole tree's p95), `bg-reread` (`ui_find id:` against the state Win32 gives, < 10 ms p95), `bg-occluded` (the flag under the decoy, gone with a 16 px strip that Win32 hit-tests), `bg-occlusion-cost` (< 1 ms p95 with 50 more windows above the target). Visual pass (EP-015): `bg-capture` (`screenshot` gives the covered window's own pixels, read against what Win32 says of its controls), `bg-capture-password` (the field black in `screenshot` and in a `zoom` on it, while the raw capture shows it), `bg-capture-marks` (`ui_tree marks` draws the ids on that image), `bg-observe-shot` (`ui_act` with `observe: screenshot` returns that same image of the target), `bg-capture-hung` (a window whose thread is stopped is refused by the 200 ms check, never captured). Native selection (EP-017): `bg-select-native` (the drop-down list takes an entry by name closed: one `CBN_SELCHANGE` with its control id, no `CBN_DROPDOWN`, < 5 ms p95 over 30 selections), `bg-select-notify` (one `LBN_SELCHANGE` after Select on a list box entry), `bg-select-winforms` (a WinForms combo box of another process raises SelectedIndexChanged once; skipped without the .NET Framework compiler) |
| `zig build bench -- <app>` | One application scenario (`notepad`, `notepad-menu`, `explorer`, `settings`, `calculator`, `chrome`, `chrome-text`, `firefox`, `firefox-msaa`, `vscode`): opens the app, times `ui_tree`, closes it; `app_launch` launches Calculator and a document through `app_launch` and places and closes them with `window_set` (close Calculator first); figures in `bench/apps.md` |
| `pwsh -NoProfile -Command "& ./evals/run.ps1 -DryRun"` | US-016, US-037 and US-062 tasks (`-Suite existing`, `parity` or `background`): scripted setup, final-state check and cleanup without `claude -p`, after checking that no parity or background prompt names a tool; a harness failure exits with code 1. A background task runs under the decoy while a witness samples the foreground, the keyboard focus, the cursor and the clipboard every 50 ms and counts injected input: it must stay silent. `-Solve` also plays each parity task's scripted solution, and each background task's through `neo-compute --mode background` (`-Modes background`), which its check must accept, and proves once that a moved cursor and a lost foreground are each refused. Without `-DryRun` it runs the campaign (see Boundaries) and refuses uncommitted changes under `evals/windows`; `evals/report.ps1` writes `evals/reports/<date>.md` |
| `zig build evals -- --dry-run [--suite existing\|parity\|background] [--solve] [--tasks a,b] [--reps n]` | Linux (EP-031): the tasks of `evals/linux/tasks.json`, played by `evals/linux/tasks.zig`, in a `gnome` test session in French (`linux-session --lang fr_FR.UTF-8`) that the harness (`tools/evals/`) starts. An agent in the session (`neo-compute eval-agent`, `src/backend/linux/gnome/eval_agent.zig`) installs the extension, opens and closes the task apps, runs the decoy and the witness of US-100 (`bg_witness.zig`) and plays setup input; the server under test is the ReleaseFast `neo-compute` through `linux-session exec`, `--mode a11y` and `vision` for `existing` and `parity`, `background` under the decoy. It checks that no `parity` or `background` prompt names a tool, that the final state fails before each task, then cleans up; `--solve` plays each scripted solution, which its check must accept, and on the first `background` one proves that a 6 px pointer move and a lost focus are each refused. Results in `evals/results/<stamp>-linux/` (`runs.jsonl`, `report.md`); a harness failure exits with code 1. Without `--dry-run` it is the campaign (see Boundaries): it refuses uncommitted changes under `evals/linux`, runs `claude -p` and writes `evals/reports/<date>-linux.md` (`--report <stamp>` rewrites it) |
| `pwsh evals/night.ps1 -DryRun -SkipGates` | The unattended night of US-063 without `claude -p` and without its gates: the campaign's dry run through `run.ps1 -StopOnDisturbance`, in `evals/results/<stamp>/` with `night.log`. Without `-SkipGates` it first plays `selftest`, `selftest --background`, the bench and the full dry run (`gates.json`, read by `report.ps1`). Without `-DryRun` it is the campaign itself (see Boundaries): it refuses a modified worktree, keeps the machine awake, stops with exit code 3 on a locked session or a physical input, and resumes with `-Resume <stamp>` |

A story is done when its PRD acceptance criteria hold and the first five
commands pass. A change under `src/backend/`, `bindings/` or `tools/winmdgen/`
also needs `selftest`, with its output in the report; a change to the
background mode, the intrusion classes or a path they share (`ui_act`,
`window_set`, `app_launch`, `uia.zig`, `window.zig`, `hooks.zig`,
`indicator.zig`, `winevents.zig`, `uia_events.zig`, `guard.zig`, settling
and `ui_find`'s wait in `a11y.zig`, the window capture of `screenshot`,
`zoom` and `ui_tree marks` in `screen.zig` and `capture.zig`, the native
selection in `native_list.zig`) also needs
`selftest --background`. Exception, the Linux port (`tasks/prd-linux-port.md`):
its stories are developed and certified under Linux with the Linux gates,
`zig build cross` and the core tests on the fake backend; every check that
needs a Windows host (these selftests, the Windows bench, the Windows eval
dry run) belongs to its final epic EP-033, never to another story's
review. `selftest` moves the
cursor, types, raises a topmost window, shows the control indicator and
overwrites the clipboard (its earlier text is put back, other formats are
lost); `selftest --background` puts a large decoy window of a second
neo-compute process in the foreground for about a minute (it presses F15
there), shows the mode's label at the top of the primary display, opens a
second window of a neo-compute process whose dialog takes the foreground about
110 times and a topmost still window for 5 s, moves the test window so 16 px
of it show beside the decoy, opens Calculator, presses one of
its digits 11 times and closes it (skipped when one is already open),
compiles a WinForms window with the .NET Framework `csc` into
`.zig-cache/selftest-winforms` and opens it under the decoy, and
ends with one real click on the decoy; `neo-compute bg-probe` (US-040) does the
same with the six reference applications, which it opens and closes, as does
`neo-compute occlusion-probe` (US-058: Chrome, VS Code and a WPF window,
about 30 min for the 10 launches per situation, `reps=1` for one; `a23`,
`durable` (about 5 min), `flush` and `pending`, US-066: Chrome on two tabs of
`bench/pages/a23.html`),
`neo-compute capture-probe` (US-060: the six applications, each shown in
view then covered and captured 20 times; `save=DIR` writes the captures as
JPEG, which show whatever those windows show: never into the repository) and
`neo-compute events-probe` (US-047, and the UI Automation events of
decision 0013's amendment; `events-probe churn` hides, minimizes and closes
the test window, a popup application and Calculator; a run that panics
leaves the application it had open and the decoy process: close both); `bench` captures the screen, reads the
taskbar, raises a topmost test window (`settle`) and puts the decoy in the
foreground three times for about 15 s (`bg-act`, `bg-settle`, and
`bg-capture` with a decoy and a test window that fill the primary display); the eval dry run opens the task apps, moves two Explorer
windows and overwrites the clipboard the same way; its background suite
builds the ReleaseFast server into `evals/.build`, puts the decoy in the
foreground for each task (it presses F15 there every 250 ms), turns the
title bar shake setting off then back as it was, and with `-Solve` moves the
cursor by 6 px once. Run them one at a time.

## Architecture and gotchas

- Modules (`build.zig`): `core` (`src/core/`, root `core.zig`),
  `backend_windows` (`src/backend/windows.zig` and `windows/`),
  `backend_linux` (`src/backend/linux.zig` and `linux/`), `fake`
  (`src/backend/fake.zig`), and `texts_windows` and `texts_linux`
  (`<os>/texts.zig`, shared with the fake). `src/core/` calls no OS API and
  names no OS variable or folder: the backend gives them (`places`,
  `acquireInstance`, `policy_rules`, `texts`). The core imports the fake
  only as the `fake` module of its tests; `tests/imports_test.zig` names any
  file that crosses a boundary. `src/main.zig` selects the backend at
  comptime, optional backend capabilities are probed with `@hasDecl`, and
  `src/backend/fake.zig` implements every method the core calls
  unconditionally.
- Linux test sessions (`tools/linux-session`, US-074 to US-076). Never run
  a selftest, the bench or an eval on the real session: they inject input,
  capture the screen and change settings. They run in a session of the
  launcher, and only Arthur runs one on his own session, with
  `--real-session`. A session starts from `env -i`, with its `HOME` and XDG
  folders under `/run/user/<uid>/nc-<id>`, a session bus that activates only
  dconf, the permission store, the portals and, for `gnome`, the Shell's
  notification service (`org.gnome.Shell.Notifications`, which owns
  `org.freedesktop.Notifications`), a fake system bus (fake GDM
  for `gnome`, fake logind for `sway` and `labwc`, whose `SetLockedHint` a
  selftest calls), PipeWire and WirePlumber without hardware, the AT-SPI
  bus, and `NC_SESSION=<famille>` with `NC_SESSION_ID=<id>`. The `gnome`
  session is ready once GNOME Shell has left its startup overview. The
  witness compares logind, `/run/user/<uid>` and the `/tmp` D-Bus and X11
  files before and after, and each second the environment of every
  process and the logind inhibitors the session's processes hold; an entry
  of `/run/user/<uid>` that changes is judged by who holds it, read through
  inotify the moment it appears and again after the session
  (`witness.zig`). A launcher that dies by SIGKILL leaves its session:
  the next launcher removes it. labwc binds a lazy X socket in
  `/tmp/.X11-unix` for the session's life. Logs go to
  `.zig-cache/linux-session/<id>/` through `zig build`. Fixtures:
  `tests/linux/fixture/gtk_fixture.py` (GTK 4, `python3 -I`, `--role decoy`,
  `--fullscreen`, `--app-id`) and `tests/linux/pages/fixture.html` through
  `chrome_fixture.py` write each event to `NC_FIXTURE_LOG`;
  `tests/linux/fixture/smoke.py` drives both with real input through a
  RemoteDesktop session of its own.
- Linux backend (EP-019 on, `tasks/prd-linux-port.md`). A method not
  implemented yet records a gap and returns its type's failure value; the
  gap stops the tool's waits (`ctx.cancelled`) and the dispatcher answers
  "Linux : <tool> n'est pas encore disponible dans ce build. Aucune action
  exécutée." A story that implements a method removes its `gap` call. The
  texts of tools neo-compute adds and the instructions come from
  `Backend.texts`; a tool with `requires` is listed only where the backend
  declares that method (`registry_read`). Under Linux, SIGINT, SIGTERM and
  SIGHUP write to a pipe (`src/stop_signals.zig`) that `serveUntil`
  watches: the server stops as at the end of stdin.
- Linux transports (EP-021): D-Bus, Wayland and EI are native Zig on the
  sockets (`src/backend/linux/wire/`); no libdbus, libwayland or libei.
  A repository file protogen reads (the extension's XML, the recorded
  introspections) is listed in `local_protocol_files` in `build.zig`:
  a directory argument is tracked by its path alone, so an edited file
  not listed there keeps its old generated code.
  `tools/protogen` generates the `protocols` module from the XML of the
  packages pinned lazily in `build.zig.zon`, limited to what
  `bindings/linux.zon` lists (a Wayland or EI interface whole, a D-Bus
  member alone) and its closure; add a name there, never a hand-written
  opcode or signature. `bindings/linux/introspected/` holds the recorded
  introspection of an interface its project ships no XML of (KWin's EIS).
  A denied name (`denied` in `tools/protogen/main.zig`) fails generation,
  and protogen emits the list so that `buildCall` and `emit` in
  `wire/dbus.zig` refuse a hand-written member of it at compile time
  (`tests/compile_errors/denied_dbus_member.zig`). A D-Bus reply that is
  not the one awaited answers a call that timed out: it is dropped, never
  kept for `next`.
  The byte tests replay conversations of the reference libraries recorded
  in a gnome session (`tests/linux/golden/<dbus|wayland|ei>/capture.sh`,
  run through `zig build session -- gnome exec -- sh <script>`); a new
  request in a replayed sequence needs a new capture. libxkbcommon is the
  one C library, loaded with dlopen (`wire/xkb.zig`), its function types
  generated from its pinned header (`protogen dlopen-types`): the binary
  needs glibc alone (`tests/elf_test.zig`). Without it the capability
  table (`linux/capabilities.zig`) has no keyboard and `type`, `key` and
  `hold_key` answer its absence. Mutter announces its EI devices one after
  another: wait for the device of a capability (`waitDevice`), not for the
  first one done. GTK reports an entry, not a motion, for the move that
  crosses into a widget. `neo-compute selftest` under Linux runs the
  `dbus`, `wayland` and `ei` controls and refuses a session that is not
  the launcher's.
- GNOME desktop (EP-022, `src/backend/linux/gnome/`). The backend
  detects its family once at start (`detect.zig`) and writes the
  capability table on stderr, and atop `selftest`; a tool whose capability
  is absent answers the table's refusal, not the gap. Windows, stacking,
  focus, placement and the pointer come from the embedded extension
  (`gnome/extension/`, `org.neocompute.Shell1`), which answers only the
  binary named in its `trusted-exe` and only when its owner is
  `org.gnome.Shell`'s; displays come from Mutter's DisplayConfig
  (`displays.zig`), the extension's frames are logical and the core's
  pixels physical. `neo-compute setup [--uninstall]` installs or removes
  the extension through the dconf service; on the real session it runs, as
  `input-probe --real-session [--uinput]` (probe A24), only when Arthur
  runs or explicitly delegates that run, recorded in 0014. The kill switch
  reads the extension's physical-input sequence (`InputState`), one step
  per switch of the last input device to one with a device node; no
  JavaScript runs per input event outside the probe's counting filter
  (test hooks only). On the native backend no extension hook sees an event
  Mutter delivers to a Wayland client (measured, 0014 A24): that filter
  counts only on the bench and over Shell-owned surfaces. GNOME Shell loads
  an extension at its start only: a command of a test session asks the
  launcher for a new Shell by creating `$XDG_RUNTIME_DIR/nc/restart-compositor`
  and waits for `restart-compositor.done`. The Shell owns its bus name
  before its startup is complete, when it maps and focuses no window: the
  launcher waits for the `RegisterDisplay` the fake GDM logs in
  `nc/display-registered`. A window whose client has not shown its first
  frame is not listed. `window_set` rectangles are screenshot pixels
  (1920x1080 shows as 1280x720). `-Dtest-hooks=false` leaves out
  `SimulatePhysical` and the extension's test hooks; `tests/test_hooks_test.zig`
  searches the bytes of such a server. A test that runs the Linux server
  as a process gives it no session bus (`testEnv` in `tests/process_test.zig`):
  the host's would be detected.
- GNOME input (EP-024, `gnome/input.zig`, `gnome/killswitch.zig`). Real
  input goes out only while the kill switch's thread holds an input
  channel of the verified extension (FR-53); it opens a RemoteDesktop session and its EI
  context at the first action, primes it (a motion where the pointer is,
  then F15, which GTK reads as `Launch6`) and resolves every key through
  the keymap the EI keyboard publishes, never `SetKeymap` (it crashes
  Mutter, and protogen denies it). Mutter applies GNOME's pointer barriers
  to EI's absolute motions: from a display's top-left corner a motion
  keeps one axis and pushing into the hot corner opens the Overview, so
  the first motion of an action without a held button is read back and
  sent again, and leaves a corner by sliding down its edge first
  (`sendChecked` in `linux.zig`). A display change replaces the EI
  devices: a new session opens when nothing is held. A session Mutter
  closes during an action ends that action (`closed_epoch`), the next one
  opens a new session. The re-arm shortcut is a grab of the extension
  (`grab_accelerator`, shared by every server that asks for the same
  one; GNOME default Ctrl+Alt+Shift+N, Ctrl+Alt+Shift+R being the screen
  recorder) and re-arms only for a device with a node. Mutter signals
  `last-device-changed` from an idle, after the event's own handlers
  (`accelerator-activated` among them), and with no event time: a uinput
  chord written at once re-arms before its device switch is signalled,
  which then trips the next action, so `--real-session` presses keys
  30 ms apart, as a hand does. libinput accelerates a uinput motion
  (9 units moved 3 logical px on Arthur's session): judge a physical
  motion by the pointer it moved, never by its units. `KillSwitch.last_trip`
  names what tripped. Any physical key
  during an action pauses; the pointer pauses past 8 px from the
  injected positions before the gesture's time. A tool sends its events
  in several backend calls: `Input` checks the request's cancel flag, the
  lock and the subscription under its lock before each event (`halted`),
  never only at the tool's start. The extension emits no signal: any
  connection reads a signal, and a monitor (`BecomeMonitor`) even a
  unicast one. Physical input with the pointer and the re-arm press go
  only through the private input channel (`gnome/channel.zig`): a
  `SOCK_SEQPACKET` end the server hands over in `OpenInputChannel`, whose
  records the server takes only from the Shell's pid (`SO_PASSCRED`); a
  channel that ends or fills disarms. A unicast signal bypasses match
  rules: each kill switch handler checks its sender, and a failed
  connection disarms, releases and pauses before it reconnects. Locking switches the
  Shell to its `unlock-dialog` mode, which disables the extension: the
  server releases, pauses, and answers the lock's text while
  `org.gnome.Shell.ScreenShield` (the Shell's own name; `org.gnome.ScreenSaver`
  is a bus-activated proxy a test session lacks) reports it active. A
  server stopped by SIGSTOP keeps its keys and buttons held: Mutter has
  no timer, and only the death of its connection releases them. The
  fixtures started from a terminal live in its cgroup, so the built-in
  policy puts them in `click`: the input selftest grants `python3`, `chrome` and `kwrite` `full`.
  Text the layout lacks (US-092, 0014 D9 amended) goes, for the whole
  `type` call, through the Shell's input method: `CommitText` per
  character, Return and Tab by `ForwardKey`, never an EI key, which
  IBus hands on after the commits that follow it. Each reply waits for
  Mutter's text-input `done` (a client keeps one commit per done), and
  `ForwardKey`'s for the client's new surrounding text or focus (Qt
  queues a key but applies a commit at once), 150 ms at most. Committed
  "\n" and "\t" are not keys: they land raw in a one-line field or
  vanish (Chrome, KWrite). The Shell's own UI (overview, menus) and a
  focus without a text-input field are refused before anything goes out.
- GNOME capture and clipboard (EP-025, decision 0014). The extension
  does not capture: GJS reaches pixels only after `composite_to_stream`
  encodes a PNG (361 ms p95 for 1920x1080, A25 invalidated). `screenshot`
  and the window captures read Mutter's ScreenCast through libpipewire,
  loaded with dlopen (`gnome/screencast.zig`, types from the pinned
  headers through `protogen dlopen-types <in> <out> pw_`: the prefix keeps
  libc an extern the inline SPA functions call). A stream records one
  monitor or one window, is read by its node's `object.serial`, and stays
  open: Mutter sends a frame only on damage, so a capture is the last frame
  received. A window stream gives the window's own pixels under a cover
  and makes its client draw; its first frames can be black. It is sized
  for the largest the window may grow, the window's image at its top-left
  corner and zeros beyond: `SPA_META_VideoCrop` gives the texture's size,
  but a window that is not a single surface is painted at the display's
  scale rounded up (2 at 1.5), so `windowFrame` takes the scale from the
  image's extent. Mutter 51.1 gives every monitor frame's
  `SPA_META_VideoDamage` as the whole frame (its `BEFORE_PAINT` watch has
  no redraw clip): such a frame's regions are its 64 px tiles that differ
  from the previous frame's, hashed in PipeWire's thread (`diffTiles`);
  they feed `changes`, and a window's change counter (`windowEvents`)
  counts those that touch it once a monitor stream watches its display;
  settling never opens a stream, since that lights the indicator. A change
  of the monitors closes every monitor stream: a `Closed` within 3 s of a
  `MonitorsChanged` is not the user's stop. The control label of US-094 is
  in the monitor stream (Mutter excludes no Shell actor), so it sits inside
  the top bar, out of the work area. Every session
  lights the sharing indicator, whose click stops every handle that is not
  a recording, RemoteDesktop sessions included. The stop is read from the
  session's `Closed` signal before each tool (`clearGap`): a `pw_stream`
  reports nothing when its node goes. An end the server did not ask for,
  outside a lock and for a window still there, pauses as the kill switch
  does until the physical re-arm. The clipboard is a RemoteDesktop
  session of its own whose thread serves every paste of the text it owns
  (`gnome/clipboard.zig`); Mutter refuses to read a session's own
  selection, and its `SelectionOwnerChanged` sends `mime-types` as `(as)`,
  a tuple.
- GNOME background mode (EP-026, `gnome/foreground.zig`). The extension
  writes each `notify::focus-window` change to the kill switch's private
  channel (record type 3), with the window's pid and whether a gesture of
  the user made it: the Clutter event current at that moment is a click,
  Alt or Super of a device with a node, or, outside any event, an
  activation token the Shell made inside a physical click, touch or key
  (a notification, the dash, the overview) completed at most 100 ms before
  (0014, amendment on the origin of a focus change). The Shell's tokens
  reach JavaScript through `Shell.WindowTracker`'s
  `startup-sequence-changed`, and `get_startup_id()` is null under
  Wayland, so a change is tied to the sequence completed around it, in
  the same dispatch: focus records go out in order 20 ms after the first
  one waiting. `neo-compute token-probe` traces each sequence and focus
  change with the event current at that moment. The kill switch's thread
  hands it to `core/guard.zig` and restores through `Activate` while the
  tool waits. In background mode the kill switch ignores physical input
  and the shortcut toggles the pause; Mutter repeats a held shortcut, an EI
  one too, so the extension drops `FLAG_REPEATED` activations. Mutter
  reports a covered window `suspended` (3) about 3.5 s after it is
  hidden, and keeps reporting it once a ScreenCast stream makes its client
  draw again: only an unrecorded one is `Layer.suspended`. Mutter focuses a
  new top-level window that brings no activation information ("no
  information about window found" in `window.c`), while a dialog takes
  its parent's user time and stays out of the focus when the user typed
  since; so a background `app_launch` first asks the extension to keep
  the launched processes' windows behind (`KeepBehind`): its map handler
  runs before Mutter's focus call and hides the window, which Mutter then
  does not focus, and shows it below the focused one before the redraw
  (decision 0014, amendment of 2026-12-03). The witness counts each focus
  change the extension sees and each time the decoy's client stops being
  active: a sample every 50 ms misses a focus given back in 20 ms. The
  guard is proven by a simulated focus take (`SimulateGesture`). GTK 4 drops a button activation that
  comes within 250 ms of the previous one: a loop that counts effects does
  not use `invoke` on a button.
- KDE desktop (EP-027, `src/backend/linux/kde/`, decision 0014 "Mesures
  d'EP-027"). A `kde` test session nests two KWins: a host
  (`kwin_wayland --virtual`, socket `wayland-host`, its own bus given to
  commands as `NC_HOST_BUS`) and, full screen in it, the KWin under test.
  Input an EIS context of the host sends (`physical.Hand.open`) reaches the
  KWin under test as physical input of its own seat: that is how a control
  plays the user's hand; `Hand.openSession` is a second injector of the
  KWin under test. KWin 6.8.3's nested backend crashes once the host seat
  loses its last pointer, so `Hand` keeps one host context open for the
  process's life (the anchor). KWin 6.8.3 also crashes when the bus name
  of an EIS context's caller goes while it holds a modifier, so the server
  never calls `connectToEIS` itself: `main` forks the EI release guardian
  at start under KDE (`kde/eis_guard.zig`, P9, P10), which owns each
  context, relays whole EI messages, tracks what is held and releases it
  when the server's end closes (`release-sigkill-modifier`). A gdb trace of the KWin under test needs its argv wrapped in
  `session.zig` (ptrace attach is refused); restore it after. Windows,
  stacking, activation, the pointer and the pause shortcut come from a
  script the server writes and loads through `/Scripting`
  (`kwin.zig`, `script.js`), which long-polls `org.neocompute.KWin1.Next`
  and sends `Event`s (`activated` with `app`, `title` and `under`,
  `cursor`, `shortcut`); a second script in one process gets
  `neo-compute-<pid>-<n>`. `QueryPointer` gives no screen position: no
  pointer without the script. Capture is ScreenShot2 (`screenshot.zig`,
  `hide-caller-windows` keeps the label out), the clipboard
  `ext-data-control-v1` (`clipboard.zig`), the label a layer-shell surface
  drawn with `wl_shm` (`label.zig`, glyphs from `tools/labelfont/gen.py`).
  Real input needs `--physical-input evdev` (P2, US-130): the server opens
  the mice and touchpads udev marks and it may read (`common/evdev.zig`,
  the README's udev rule), never a node with letter keys, before the kill
  switch starts (`Linux.setPhysicalInput`); without it the capability table
  refuses pointer, keyboard and text. The kill switch (`killswitch.zig`)
  trips on any evdev button press or more than 8 px of evdev motion during
  an action; the subtraction of `subtract.zig` is a measure of
  `kde-probe` only. The pause shortcut pauses and never lifts a pause
  (any EIS context may press it), except in background mode where it
  toggles; a click on the label "En pause : clique ici pour reprendre",
  whose input region covers it only while paused, lifts it when its
  `wl_pointer.button` press and release each date within 1 ms of an evdev
  edge of the same button (A48: KWin gives libinput's kernel time). A
  refused click counts in `Control.refused_rearms`, written as
  `rearm_refused` on the next audit line. The guard's gesture is an evdev
  press within 100 ms before the activation or a kglobalaccel
  `globalShortcutPressed` from KWin's name within 1 s; without evdev, a
  cursor someone else moved within 1 s onto the window activated
  ("approximative"). A text with a character outside the layout goes
  whole through EI's text interface, Return and Tab committed: in a full
  session GTK applied a commit before a key sent ahead of it, even after an
  EI round trip.
- The `kde-vm` bench (US-129, `tools/linux-session/vm.zig`, `vm_agent.zig`,
  `vsock.zig`, `vm/`). QEMU runs with `-run-with exit-with-parent=on` and
  the launcher's pid in `<rt>/nc/launcher.pid`: a run whose launcher died
  is swept, overlay included, by the next one. The bench's settings reach
  the guest through fw_cfg, which root copies to `/run/nc/` at boot
  (`nc-boot.sh`): `/run/nc/bench` reading `kde-vm` is the only bench
  marker a VM process trusts (`input_probe.inVmBench`). The agent runs in
  the Plasma session (systemd user unit) and answers the host's CID alone.
  QMP `input-send-event` takes the display's id (`video0`), to which the
  virtio input devices are bound (`display=video0`); the guest has no
  i8042 or vmport mouse. The kernel drops an absolute event whose value did
  not change: `Hand.moveTo` reaches a repeated point through its neighbor.
  KWin moves the pointer's focus a moment after an EIS absolute motion: a
  press 5 ms after it went to the window below, 25 ms after reached the
  target. A QEMU gesture lands later than an EIS one sent after it (virtio,
  evdev, libinput): wait for the physical release before an injected
  click meant to follow it.
- Chromium under Linux (EP-029, decision 0014 "Mesures d'EP-029"). A
  program is Chromium or Electron when `resources.pak` or
  `chrome_100_percent.pak` lies beside its real path (`launch.chromiumDir`):
  `app_launch` adds `--force-renderer-accessibility` and
  `ACCESSIBILITY_ENABLED=1`, and a window's process is judged the same way
  through `/proc/<pid>/exe`. Chrome writes its title over its argv and
  environment: its environment cannot be read, its command line reads as
  one string. `app_launch` refuses while a browser process of the same
  program runs without the flag and holds a file under the launch's
  profile (`--user-data-dir`, else HOME); its `chrome_crashpad_handler`
  processes are not browsers. `neo-compute occlusion-probe linux`, run through
  `zig build session -- <famille> exec`, measures whether a covered,
  minimized or capture-recorded Chrome's tree follows `ui_act` (about
  10 min). Mutter freezes a covered Chrome unless a window ScreenCast
  stream records it, KWin never does; both freeze a minimized one
  (`Layer.draws_covered`, `minimizedChromiumLags`).
- AT-SPI (EP-023, `src/backend/linux/atspi/`). `access.zig` owns a
  connection to the accessibility bus (`org.a11y.Bus.GetAddress`) and
  `events.zig` a second one whose thread counts each application's events
  (`windowEvents`) and writes each source's key into a ring. A window links
  to its root by Mutter's `a11y-dbus-name` and `a11y-object-path` (GTK 4),
  else by pid and frame title (Chrome). A read takes GTK's
  `Cache.GetItems` only when every element there has all its children
  (GTK exports only the objects already asked for), else level by level
  with each level's calls in flight through `dbus.Batch`; after a first
  deadline the later rounds wait 10 ms. `cache.zig` keeps each element's
  name, states and children until an event names it, 2 s at most: rects
  are always read again. A read cut by `max_nodes` or `max_depth` is
  `truncated`, and a password scan of it fails. `Linux.settles_on_events` makes the core settle
  and wait on that counter in every mode, never on the screen. A key is
  bus name plus path (`refs.zig`); a subtree read again keeps its root's
  parent, clip and combo box from the table. GTK 4 refuses `ScrollTo` and
  its list rows lack `listitem.scroll-to`: scrolling writes the scroll
  bar's value. A GTK 4 checkbox has no action, a Chromium web field no
  `EditableText`: both answer their own refusal. A pointer into the node
  list does not survive an append to it (it moved once and gave a garbage
  depth). The GTK fixture closes its popovers on SIGUSR1: `key` is not
  available under Linux yet.
- Tools are declared in `src/core/tools.zig`; schemas, `tools/list` and
  argument validation derive from each `Args` struct at comptime
  (`src/core/registry.zig`). Allocate tool output from `ctx.arena`, never the
  GPA: steady-state requests allocate nothing from it. Long operations poll
  `ctx.cancelled()` or wait with `ctx.sleep`. `Control.cancel` alone is a
  client's cancellation, whose request gets no response: a kill switch
  stops an action with `trip` (pause) or `interrupt` (a lock, answered with
  its reason, no pause), never by setting `cancel` itself.
- The first 17 tools must match `tests/fixtures/toolset_20260801.json`, a copy
  of Anthropic's external toolset contract: fix `tools.zig`, never the fixture.
  Extensions are optional parameters only.
- Win32 and COM bindings are generated. Add the API name to
  `bindings/windows.zon` (a trailing `*` matches a function prefix) and
  rebuild; do not hand-write vtables or Win32 declarations, since the manual
  US-001 vtable was off by one slot. Check HRESULTs with `com.check` in
  `src/backend/windows/com.zig`: the metadata types `UIA_E_*` as `u32`, and a
  `u32`/`i32` comparison compiles but is never true for an error, so test a
  failed call's code with `com.lastWas(w.UIA_E_*)`.
- UIA's `TransactionTimeout` does not bound a call to a window whose thread
  stops after the element was read, nor a slow provider call: the call waits
  until the thread answers. Before a UIA round trip that must stay bounded,
  check the window with `responsive` in `uia.zig` (selftest
  `ui-range-timeout` proves it through `neo-compute selftest-stall`).
- Background mode (decision 0013). A tool's `intrusion` class defaults to
  `input`; only class `none` tools may set `background = true` (compile
  error otherwise), and an intrusive variant of a listed tool is declared in
  its `Args.intrusive` table, refused before the tool runs. Three measured
  facts carry the mode. UIA focuses the target of every pattern call and
  brings its window in front unless `AutoSetFocus` is off, and only the
  `CUIAutomation8` object exposes that setting (`IUIAutomation2`): the
  background session is created from it. `SW_SHOWNOACTIVATE` on a minimized
  window that is still the active window of its own thread takes the
  foreground past the foreground lock: restore through `restoreQuiet` in
  `window.zig`. A process started from a chain that received the last input
  may take the foreground: a non-interference measure is valid only once the
  decoy has pressed a key itself (`decoy_window.zig`), and each `bg-probe`
  target prints that control line. That key must come after the server
  started: a server started after the user's last key launched Calculator
  into the foreground for about 560 ms (3 of 3, given back by the guard), and
  never once the decoy had pressed its key again (0 of 3). The decoy of the
  evals therefore presses it every 250 ms (`selftest-decoy` with a fifth
  argument), as a user who keeps typing.
- Cohabitation (EP-012, measures in decision 0013). In background mode the
  user's mouse and Escape key pause nothing: `Control.background` makes the
  re-arm shortcut a pause toggle (`hooks.zig`), and the indicator is the
  label alone. The low-level hook sees every auto-repeat key-down of a held
  key: a toggle acts on the first and consumes the rest until the key-up
  (`swallow`). Settling and `ui_find`'s wait read one change counter of
  the target (`windowEvents`), never the screen: the WinEvents of its
  process (`winevents.zig`) plus, where the server subscribed, the UI
  Automation events of its subtree (`uia_events.zig`). A UWP application raises no WinEvent
  of its own and raises UI Automation events only for a subscribed client.
  The subscription is not for every window: it costs the target processor
  time on each of its events (Explorer: 4.6 times the cycles of the same
  actions) where WinEvents already report every change. A UWP frame gets
  it from the start; any other application gets it once its tree changed
  twice in a row while its change counter stood still, and loses it for
  good when two more changes stay silent (`treeObserved` in `windows.zig`,
  told of each tree the core shows). Adding or removing the handlers
  raises events of its own in the target: a count read across such a step
  compares with nothing. Its handlers are
  the only COM objects the client implements: static, never freed, built
  on the generated vtables, and they only count. Adding or removing them
  is a round trip to the provider: check `responsive` first, as
  `watchWindow` in `uia.zig` does. A Win32 STATIC raises nothing when its
  text changes, so 50 ms of silence settles, and a tree re-read every
  250 ms (`reread_floor_ms`) covers a stream of events or a refused hook. A
  fixture that must keep settling busy reports its change itself
  (`NotifyWinEvent`, `TestWindow.churn`). Windows 11 refuses
  SetForegroundWindow to the server even with the foreground thread's
  input attached: the foreground guard gives the foreground back by
  activating the user's window inside the foreground input queue
  (`restoreForeground` in `window.zig`). UI Automation's SetFocus is not a
  substitute: on a top-level window it moves nothing, on a child it leaves
  that child as the foreground window. The guard acts from the WinEvent
  thread on `EVENT_SYSTEM_FOREGROUND` (`core/guard.zig` decides,
  `winevents.zig` acts), while the tool may still wait. That event arrives
  before `GetForegroundWindow` names the new window: the thread remembers
  the window and a 10 ms timer restores once it really is in front. Only a
  gesture that can change the foreground window stops a restoration (a
  click outside the user's window, a key with Alt or Win, in `hooks.zig`):
  ordinary typing does not. The guard stays armed 2 s after the action
  (`linger_ms`): an Invoke may return before its dialog comes in front, and
  the next call's result and audit line (`guard_late`) say what it did. The
  decoy of the selftests and probes is a
  framed window: Chromium ignores a `WS_POPUP` window when it computes
  occlusion.
- Complete semantic actions (EP-013, measures in decision 0013). The core
  owns every loop of `ui_act` in `a11y.zig` (wait for an enabled element,
  one scroll into view, read-back of the verdict, never a replay); the
  backend gives four primitives that neither wait nor retry (`uiLive`,
  `uiOp`, `uiScrollHost`, `uiEntries`). A poll aims at a clock time
  (`sleepUntil`): `ctx.sleep` runs in 10 ms slices that Windows rounds up
  to 15.6 ms, so a 100 ms period asked of it lasts about 156 ms. An action
  costs its round trips, about 0.3 ms each, not its properties (a live
  cache cut from 14 properties to 8 measured the same): a read-back asks
  for one property (`LiveRead`), and the pattern call takes its pattern
  from the copy the read before it left (`read_copy` in `uia.zig`). Every
  standard Win32 control with an MSAA default action has InvokePattern
  too, natively and through the MSAA bridge over an oleacc object: the
  fixture of the `DoDefaultAction` fallback is a window with a provider of
  its own (`legacy_control.zig`). A Win32 drop-down list takes Collapse for
  a cancel and drops the entry selected while it was open (it is selected
  again once collapsed), and its open list returns its last item again and
  again to `FindAll` (entries are deduplicated by RuntimeId). The EP-013
  controls of the test window are opt-in (`TestWindow.actions`): the bench
  and the probes measure the window their references were taken on, and
  those controls alone cost `bg-act` 25 %.
- Targeted perception (EP-014, measures in decision 0013). Chrome stops
  rendering a window nothing of which shows: covered or minimized, it never
  builds its web tree, and an action sent to it is delivered while the tree
  read back stays as it was, so `ui_act` answers "contredit" for an action
  that worked. A strip of 16 px in view keeps it current; VS Code turns that
  calculation off (`renders_covered` in `a11y.zig`) but stops like Chrome
  once minimized. A covered Chrome's tree is one action behind: from its
  second action on, a read-back shows the state the previous action left
  (`occlusion-probe durable`). So `ui_act` on an element under the web
  document of such a window (`Owner.web`, from the last tree shown) answers
  "délivré, effet non vérifiable" with the frozen-tree line, reads back once,
  refuses `check` and `uncheck`, and scrolls whatever position it reads
  (US-066, `lagging` in `a11y.zig`). Every UI Automation call that flushes
  that tree is a scroll call that undoes a pending scroll (`occlusion-probe
  flush`, decision 0013). Judge a covered Chromium read against the truth in
  view, never against the verdict alone. The core decides what
  is occluded (`occlusion` in `a11y.zig`, `hidden` in `display.zig`) from
  one backend primitive, `windowLayers` (the z-order, read once per call;
  `window_list` takes it from the enumeration of its own list, a second
  `EnumWindows` cost it 30 % at p95): a Chromium target is judged as
  Chromium judges itself, on window rectangles and without the popups and
  tool windows its tracker ignores, any other window on visible frames.
  `ui_tree` with `root` and `ui_find` with `id:` read from the element the
  session kept (`uiSubtree`, `uiElement`), never the window: a subtree has a
  slot of its own (`Session.sub`) and leaves the tree the next delta
  compares with alone. A subtree's viewport is its window's frame: a fake
  fixture whose root element and window rectangle differ prunes it wrongly.
- Window capture (EP-015, measures in decision 0013). `screenshot`, `zoom`
  and `ui_tree marks` on one window go through `PrintWindow` with
  `PW_RENDERFULLCONTENT` (`WindowShot` in `capture.zig`), never the screen:
  nothing above the window is in the image, so the policy's `deny`
  rectangles are not drawn on it. `PrintWindow` renders the window
  rectangle, invisible resize borders included: the capture is cropped to
  the visible frame, and reduced at its display's screenshot scale so that
  an image pixel plus the `origin` of the text is a `ui_tree` coordinate. A
  window capture leaves the click coordinate space (`session.current`)
  alone. `PrintWindow` waits for the window's thread: `window.answers`
  (200 ms) comes first. The password scan takes the captured window
  (`beginSecretScan(hwnd)`), not the foreground one; when it can only mask
  the whole window (a Chromium web tree that is not built) the capture is
  refused, an all-black image tells nothing. A window's image leaves only
  when the scan vouches for every password field (`secretScan`): a scan
  that failed, that held more fields than its buffer, or a window of a
  process of higher integrity refuses the capture, where a screenshot of
  the screen still goes out unmasked (decision 0007). `PrintWindow` with
  `PW_RENDERFULLCONTENT` gives black for a window that sets a display
  affinity (`WDA_MONITOR`, `WDA_EXCLUDEFROMCAPTURE`); without the flag it
  ignores the affinity. In background mode `observe: screenshot` is this
  capture of the target. A covered Chrome hands
  `PrintWindow` the image from before it was covered (0 pixel changed after
  an action delivered, 153 once in view; VS Code's is current): the result
  carries `frozen_image`. A window Windows scales for an application that
  does not follow its display's DPI is refused; that path has never run,
  the reference machine has two displays at 96 dpi. A selftest reads the
  image a tool encoded from `server.session.reducer.out`, the reduced
  pixels before JPEG.
- Native selection (EP-017, decision 0013). `select` with a name on a
  Win32 `ComboBox` or `ListBox` (real class, `RealGetWindowClassW`; a
  WinForms control answers its own `WindowsForms10.COMBOBOX.app.0.<...>`,
  read through `baseClass`) reads its entries and sets the selection by
  the list's own messages, closed, then sends `WM_COMMAND`
  with `CBN_SELCHANGE` or `LBN_SELCHANGE` to its parent; `select` on a
  list box entry by id keeps Select and sends the notification only.
  UI Automation's selection of these lists notifies no one, and a closed
  drop-down lists no entry to it. The core owns the matching and the
  verdict (`selectNative` in `a11y.zig`); the backend's two primitives
  (`uiNativeList`, `uiNativeSelect`, in `native_list.zig`) check the class,
  the styles and the integrity before any message and bound each one to
  200 ms. These are the only control messages sent to an application
  (FR-46): any other control goes through UI Automation.
- A new bench scenario's reference comes from full passes: at the end of
  `bench all` the whole process runs about 25 % slower than in a series of
  one scenario (`bg-capture`: `parse` 2.3 µs alone, 4.2 µs in the pass), so
  a reference recorded alone fails the gate. Run `--write-baseline` on
  `all` into a file outside the repository and copy that scenario's entry
  alone, from each of the three sections, into `bench/baseline.json`.
- The p95 of a series is set by its slowest iterations: `bg-act` moved by
  22 % between series of unchanged code, its median by 2 to 7 %. The gate
  therefore holds the median to 110 % and the p95 to the noise limit of
  its baseline passes (decision 0013). A provider stage of a
  provider-relative scenario keeps its witness probe and takes no noise
  limit: the passes of a day the provider was slow would clear the
  regressions of the next. When the gate fails on a path nobody changed,
  compare with a copy of `HEAD` in alternating series before anything
  else.

- A window with `WDA_EXCLUDEFROMCAPTURE` is absent from DXGI and GDI frames,
  but each change of it still produces DXGI dirty rects, and DWM dirties a
  window's whole rectangle whatever its region. An overlay that must not
  disturb settling stays small and static, and its windows are skipped by
  `Collect` in `window.zig`, as the control indicator does (decision 0011).
- Zig 0.17.0 on Linux: the tarball and SHA-256 of
  `https://ziglang.org/download/index.json` (`0.17.0`, `x86_64-linux`),
  checked with `sha256sum -c` and unpacked outside any system folder; the
  gates run with that `zig`, not a distribution's 0.17.1. `zig build` 0.17
  refuses `--global-cache-dir`: `ZIG_GLOBAL_CACHE_DIR` and
  `ZIG_LOCAL_CACHE_DIR` redirect the caches, to check a fresh copy.
- Zig 0.17's std (`std.Io`, `std.process.Init`, `std.lang.Optimize`) differs
  from older releases. `std.Io.Dir.readFileAlloc` reads nothing of a file
  that reports a size of 0, as every `/proc` file does: read those with
  `readAll` in `tools/linux-session/proc.zig` or a loop to the end. Verify
  APIs against the installed std (`std_dir` in `zig env`) or against
  Ghostty, which pins the same version (`C:/dev/ghostty` on the reference
  machine, read-only). There is no `@cImport`: C headers go through
  `b.addTranslateC`, as in Ghostty's `pkg/translate-c/build.zig`.
- The server builds Debug by default. A module's own `optimize` does not
  change how the Zig code of one compilation is optimized: a per-frame pixel
  loop that must stay fast in Debug goes in a separate ReleaseFast library,
  as libjpeg and `src/core/pixel_hash.zig` do. std's `XxHash3` runs about
  370 MB/s here; prefer `Wyhash`. Time CPU budgets against a window of
  another process (`selftest-still`): an in-process window's UIA provider
  counts as the server's CPU. Judge a selftest wall-time budget at the PRD's
  p95, never on the slowest call, and pair it with a thread-CPU budget
  (`QueryThreadCycleTime`): a GDI BitBlt waits on DWM for two thirds of its
  time, and under load that wait alone reached 101 ms (`capture-gdi`).
- A defect fixed in the Zig COM layer (bindings, object lifetime, apartment)
  counts toward Rust Switch Gate condition 3: update its counter in
  `docs/decisions/0001-zig-vs-rust.md` with the attempt count.
- Code, comments, tool descriptions and the MCP `instructions` are in US
  English; the PRD and `docs/decisions/` are in French. Tool error messages use
  the French wording of the PRD (Edge Cases, acceptance criteria) and name the
  cause and the next action (FR-06).
- To check a real client: `claude mcp add -s local neo-compute-check --
  <repo>/zig-out/bin/neo-compute.exe`, then `claude mcp list`, then
  `claude mcp remove -s local neo-compute-check`.

## Report

End a run with the files changed, each gate command and its result, the
`selftest` output for backend changes, bench p95 against the baseline when a
measured path changed, any Rust Switch Gate update, and the decisions left for
Arthur.
