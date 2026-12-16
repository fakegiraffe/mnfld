# Developing mnfld

[User manual](MANUAL.md) · [Configuration](CONFIGURATION.md) ·
[Build graph](../build.zig)

## Build and test

Use Zig 0.17.1 for the daily builds. The native build links libc and has
no third-party Zig dependencies. Run these commands at the repository root.

```sh
zig build test
zig build -Doptimize=safe
./zig-out/bin/mnfld config check config/mnfld.conf
./zig-out/bin/mnfld theme check themes/cyber.conf
python3 tools/smoke_test.py ./zig-out/bin/mnfld
```

The tests exercise real local sockets and pseudoterminals. The [smoke
test](../tools/smoke_test.py) creates a temporary session with a small
test shell. It verifies terminal restoration, notifications, resize, splits,
background activity, detach and reattach, forced handoff, and clean exit.

The default build installs an executable and a [man page](../man/mnfld.1).
Use `zig build run -- new work` to launch a development session. An
existing server continues to run the code it started with, even after you
rebuild and reattach.

## Platform builds

[The packaging script](../tools/build_daily.py) requires Python 3.9 or
later and Zig 0.17.1. It builds both targets with runtime safety checks
and debug symbols. Each archive in `zig-out/daily` contains the executable
and a `BUILD.json` record. The directory also contains `SHA256SUMS`.

```sh
python3 tools/build_daily.py --platform all --verify
```

| Target | CPU | Output |
| --- | --- | --- |
| Linux, glibc 2.36 or later | x86-64 baseline | `zig-out/daily/linux-x86_64/bin/mnfld` |
| macOS 11 or later | Apple M1 | `zig-out/daily/macos-arm64/bin/mnfld` |

Only the native platform runs the test suite and terminal smoke test.
To compile the macOS executable and tests from Linux, run
`zig build check -Dtarget=aarch64-macos.11.0 -Dcpu=apple_m1`.
For runtime verification on Apple Silicon, run
`python3 tools/build_daily.py --platform macos --verify` on the Mac.

## How a session works

A client connects to a named server over a local Unix socket. The server
owns the child processes, pseudoterminals, layout, terminal grids, and
scrollback. One event loop handles changes to that state. The server can
keep draining pane output while the client is slow or detached.

| Code | Responsibility |
| --- | --- |
| [main.zig](../src/main.zig) | Command-line options, environment, and launch mode |
| [session_runtime.zig](../src/session_runtime.zig) | Client and server event loops, attach, input routing, and terminal restoration |
| [model.zig](../src/model.zig) | Tab and pane lifetimes, split trees, popup geometry, zoom, and search |
| [terminal/](../src/terminal) | Incremental VT parsing, primary and alternate screens, styles, graphics, and notifications |
| [compositor.zig](../src/compositor.zig) | Compose visible pane rows, frames, and overlays into the session grid |
| [render.zig](../src/render.zig) | Encode terminal updates for the attached client |
| [protocol.zig](../src/protocol.zig) | Packet layouts, capability bits, and command validation |
| [platform.zig](../src/platform.zig) and [darwin.zig](../src/platform/darwin.zig) | Linux and macOS operating system interfaces |

Linux uses `epoll` and Unix `SOCK_SEQPACKET`. macOS uses `kqueue` and
[framed stream sockets](../src/stream_transport.zig). Each stream connection
can retain one incomplete receive frame and one pending send frame. A
successful buffered send transfers ownership of the bytes to the transport.

## Rendering and compatibility

- A pane parses PTY output into a cell grid. Row generations identify
  changes. The compositor copies changed segments during ordinary output
  and recomputes layout after structural changes or resizes.
- Each pane has a bounded primary scrollback ring and a separate alternate
  screen. Both survive detach and resize. Full-screen applications can
  switch buffers without adding alternate-screen output to history.
- The focused pane determines cursor, keypad, paste, mouse, and keyboard
  modes. Replies to outer-terminal color queries return to the requesting
  pane even if focus moves.
- Graphics stay encoded in the owning pane. Presentation translates
  pane-local anchors into client coordinates. A partial replacement leaves
  the last complete image available. Synchronized updates group text,
  graphics, and cursor changes across partial socket writes.
- Protocol version 1 negotiates optional features. Preserve existing packet
  numbers and payload meanings. Send extensions only after the peer has
  advertised support. In particular, test a new client against a running
  older server as well as a new server against an older client.
- When changing input handling, exercise fragmented escape sequences,
  modified keys, standalone Escape, and pass-through in locked mode.
  When changing geometry, test a resize during attachment and with a
  manually positioned popup.

Known limits include one attached client per session, incomplete grapheme
clustering, and a [subset of the Kitty graphics protocol](MANUAL.md#kitty-graphics).
The [runtime settings](CONFIGURATION.md) document storage ceilings and the
difference between client and server settings.
