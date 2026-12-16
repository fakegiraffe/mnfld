<h1 align="center">
  <img src="assets/mnfld-logo.png" alt="mnfld — Manifold terminal multiplexer" width="360">
</h1>

**mnfld** (Manifold) is a terminal multiplexer written in Zig for Linux and
Apple Silicon macOS. Split your terminal into panes, group them in tabs, and
detach without stopping the programs running inside. Reattach from another
terminal or over SSH to pick up where you left off.

The interface draws on Zellij and zjstatus, with a familiar `Ctrl-b` prefix
for tmux users.

**[User manual](docs/MANUAL.md)** · [Controls](#controls) ·
[Configuration and themes](docs/CONFIGURATION.md) · [Development](docs/DEVELOPMENT.md)

## Build and run

Use Zig 0.17. The builds below have been tested with Zig 0.17.1.

```sh
zig build -Doptimize=safe
./zig-out/bin/mnfld work
```

Press `Ctrl-b`, release it, then press `%` to open a second shell beside the
first. Run a command in either pane and press `Ctrl-b d` to detach. Back in
the original shell, list your sessions and reconnect.

```sh
./zig-out/bin/mnfld list
./zig-out/bin/mnfld attach work
```

A session accepts one client at a time. To move it to another terminal
while the old client is still connected, use `mnfld attach --force work`.
This disconnects the old client and keeps the shells running.

## Controls

| Keys | Action |
| --- | --- |
| `Ctrl-b %` / `Ctrl-b "` | Split side by side / top and bottom |
| `Alt-h`, `Alt-j`, `Alt-k`, `Alt-l` | Focus left, down, up, or right |
| `Ctrl-b z` | Zoom the focused pane or restore the layout |
| `Alt-p` | Open, hide, or restore floating terminals |
| `Ctrl-b c` | Create a tab |
| `Ctrl-t`, then `←` or `→` | Preview tabs. Enter selects and Esc returns |
| `Ctrl-s`, then `/` | Search scrollback. Press Enter to find and `n` or `N` to navigate |
| `Ctrl-g` | Pass shortcuts through to the application or unlock |
| `Ctrl-b d` | Detach and keep the session running |

See the [full key reference](docs/MANUAL.md#controls) for resizing, moving
panes, selecting text, and navigating search results. The build also installs
a [man page](man/mnfld.1) under `zig-out/share/man`.

## Terminal graphics

Text sessions work in a regular terminal. In a terminal that supports the
[Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/),
mnfld can also display direct PNG previews and compressed RGBA graphs from
applications such as [tiz](https://github.com/fakegiraffe/tiz). Image IDs
are local to each pane, so two applications can use the same ID independently.

A Nerd Font supplies the status icons. On macOS, set Option to send Alt or
Escape if your terminal intercepts the shortcuts.

## Customize

Start with the [default configuration](config/mnfld.conf) and the optional
[Cyber theme](themes/cyber.conf). Both files support partial overrides.
The [configuration guide](docs/CONFIGURATION.md) explains where to put each
file and which settings apply when you reattach.

## No warranty

**This software is provided “as is.” Use it at your own risk.**

To the extent permitted by applicable law, the authors disclaim all warranties,
express or implied, including warranties of merchantability and fitness for a
particular purpose.
