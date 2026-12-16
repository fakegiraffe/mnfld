# mnfld user manual

[Overview](../README.md) · [Commands](#commands) · [Controls](#controls) ·
[Configuration](CONFIGURATION.md) · [Kitty graphics](#kitty-graphics) ·
[Troubleshooting](#troubleshooting)

## Start a session

Build with Zig 0.17 from the repository root. A normal build installs the
binary in `zig-out/bin` and its manual in `zig-out/share/man`.

```sh
zig build -Doptimize=safe
./zig-out/bin/mnfld work
```

Each **session** has its own server on the local machine. It owns a set of
**tabs**. Each tab contains tiled **panes** and an optional stack of floating
terminals. Each pane has its own shell, terminal state, and scrollback.

Try a side-by-side layout.

1. Press `Ctrl-b`, release both keys, then type `%`. The new pane opens to the right.
2. Press `Ctrl-b h` to return to the left pane, then `Ctrl-b z` to zoom.
   Press `Ctrl-b z` again to restore both panes.
3. Press `Ctrl-b d` to detach. Your original shell prompt returns.
4. Run `./zig-out/bin/mnfld attach work` to reconnect. Your programs continue
   running while you are away.

To install under your home directory, run
`zig build -Doptimize=safe --prefix "$HOME/.local"`. If `$HOME/.local/bin`
is on your `PATH`, you can now run `mnfld` as shown below. To read the local
manual before installing, run `man -l zig-out/share/man/man1/mnfld.1` on Linux.

## Commands

| Command | Behavior |
| --- | --- |
| `mnfld` | Open the session called `main`, creating it if necessary |
| `mnfld work` | Open or create `work` |
| `mnfld new work` | Create `work`. Fail if it already exists |
| `mnfld list` | List local session names |
| `mnfld attach work` | Connect to an existing session |
| `mnfld attach --force work` | Disconnect the current client and take over the session |
| `mnfld forceattach work` | Short form of `mnfld attach --force work` |
| `mnfld -c PATH work` | Use a specific configuration file. `--config` is also accepted |
| `mnfld config check PATH` | Validate runtime settings without starting a session |
| `mnfld theme check PATH` | Validate a color theme |
| `mnfld --help` / `mnfld --version` | Print usage or the installed version |

Session names accept 1–32 ASCII letters, digits, dots, underscores, or
hyphens. Omitting the name with `new`, `attach`, or `forceattach` selects
`main`. Shells start from `$SHELL` with `/bin/sh` as the fallback.
You can check for `MNFLD=1` in your shell setup to detect a pane.

**Closing and detaching have different effects.** Detach to leave your
programs running. Closing a pane ends its terminal, and closing the last
pane of the last tab ends the session. Session state lives in the server
process and does not survive a reboot.

## Controls

Each table uses the default [prefix keys](CONFIGURATION.md). Press a prefix
once, then send the command key. For example, `Ctrl-b "` means press
`Ctrl-b`, release it, and type a double quote.

### Session shortcuts

| Keys | Action |
| --- | --- |
| `Ctrl-b %` / `Ctrl-b "` | Split left/right or top/bottom |
| `Ctrl-b h/j/k/l` | Focus left/down/up/right |
| `Ctrl-b o` | Focus the next pane |
| `Ctrl-b x` | Close the focused pane |
| `Ctrl-b z` | Zoom or restore the focused pane, including a popup |
| `Ctrl-b c` | Create a new tab |
| `Ctrl-b n` / `Ctrl-b p` | Next or previous tab |
| `Ctrl-b 1` through `Ctrl-b 8` | Select a tab by number |
| `Ctrl-b w` | Close the active tab |
| `Ctrl-b d` | Detach |
| `Ctrl-g` | Toggle locked mode |

Locked mode passes every key except `Ctrl-g` to the application and disables
mouse routing. The pink lock badge stays visible until you unlock.

### Tabs

Press `Ctrl-t` to enter tab mode. A highlighted tab is a preview until
you confirm it. You can keep holding Ctrl as you move with `h` and `l`.

| Key in tab mode | Action |
| --- | --- |
| `h` / `l` or Left / Right | Preview the previous or next tab, wrapping at the ends |
| `1` through `8` | Select a tab directly |
| Enter / Esc | Keep the preview or return to the original tab |
| `n` | Create a tab |
| `r` | Edit the name. Enter accepts and Esc cancels |
| `x` | Close the active tab |

Clicking a tab in the status row selects it immediately. A lightning symbol
marks activity in a background tab until you visit it. A layers symbol marks
hidden popups. A Nerd Font supplies the icons.

### Panes and popups

| Keys | Action |
| --- | --- |
| `Alt-n` | Split on the more balanced axis, or add a popup when the popup layer has focus |
| `Alt-p` | Create, hide, or restore the popup layer on this tab |
| `Alt-h` / `Alt-l` | Move left or right, crossing tabs at the outer edge |
| `Alt-j` / `Alt-k` | Move down or up, or cycle through floating terminals |
| `Ctrl-p h` / `Ctrl-p d` | Split top/bottom |
| `Ctrl-p v` / `Ctrl-p r` | Split left/right |
| `Ctrl-p j/k/l` | Move down/up/right |
| `Ctrl-p o` | Focus the next pane |
| `Ctrl-p [` / `Ctrl-p ]` | Swap the focused tiled pane left or right |
| `Ctrl-p x` | Close the focused pane |

Hiding popups leaves their programs running. Zoom gives one pane the full
workspace and preserves the saved layout. Moving focus restores that layout.
The pane frame shows the program title and the current scroll position.
The first number is zero when the live prompt is visible.

### Resize and move

Press `Ctrl-n` to enter resize mode. You can make several changes before
exiting with Enter, Space, Esc, or the resize prefix.

| Key in resize mode | Action |
| --- | --- |
| `h/j/k/l` or arrows | Grow toward the indicated boundary |
| `H/J/K/L` | Shrink away from that boundary |
| `+` or `=` / `-` | Grow or shrink at the nearest boundary |

Use `Alt-+`, `Alt-=`, or `Alt--` for a single step. Drag a shared frame to
resize tiled panes. Drag the side of a popup to resize it or a corner to
move it. The frame previews the change during the drag. The application
receives its new terminal size on release.

### Scrollback and search

Press `Ctrl-s` to enter scrollback, then `/` to edit a search. Enter up to
128 printable ASCII characters and press Enter. The search starts at the
newest retained content. Matches are highlighted, with a separate color for
the active match.

| Key in search mode | Action |
| --- | --- |
| Up / Down | Move by one line or jump between matches when a query is active |
| `j` / `k` | Scroll down or up one line even with a query |
| Page Up / Page Down or `u` / `d` | Scroll back or forward one viewport |
| `n` / `N` | Go to the next or previous match with wraparound |
| `/` | Edit the query. Ctrl-u clears the prompt |
| Esc | Cancel editing, or leave search if the prompt is closed |
| `Ctrl-s` | Return to live output |

Each pane keeps up to 10,000 rows or 8 MiB of cell data by default,
whichever limit it reaches first. Output arriving while you scroll leaves
the viewport anchored. Alternate screens have separate contents and do
not add to the primary history.

### Select and copy

Left-drag over text to select it. Use the wheel during the drag or hold
the pointer at the top or bottom of a pane to extend the selection. Release
to copy up to 16 KiB of UTF-8 through OSC 52. Your outer terminal must allow
clipboard writes. Mouse-aware applications receive their own drags. Use
Shift-drag for the outer terminal's selection when supported.

## Reattach over SSH

Connect to the host running the session with the same Unix account. Run
`mnfld list`, then `mnfld attach work`. Only one client can use a session at
a time. If the previous client is still connected, detach there or use
`mnfld attach --force work` to disconnect it. The panes keep running.

Session sockets live under `$XDG_RUNTIME_DIR/mnfld`, with `/tmp/mnfld-UID`
as the fallback. If sessions appear in one shell and disappear in another,
check that both shells resolve the same runtime directory.

## Kitty graphics

A client probes the outer terminal on every attachment. Plain text remains
available without graphics support. The supported subset includes direct
PNG uploads, chunked transfers, placement moves and deletions, and compressed
RGBA frames such as the graphs in [tiz](https://github.com/fakegiraffe/tiz).
Each pane has its own image IDs and [storage limit](CONFIGURATION.md).

A tab switch or reattachment replays visible images. An image that intersects
a higher popup is hidden as a whole until the overlap clears. File and
shared-memory transfers, animation, and general clipping are unsupported.
Over SSH or inside another multiplexer, terminal capability queries and
replies must pass through every layer.

## Notifications

The attached client forwards OSC 9 notifications and terminal bells from
all panes, including background tabs. Detached sessions discard notifications.
To test delivery, run this inside a pane and check the outer terminal.

```sh
printf '\033]9;mnfld notification test\007'
```

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| A new setting seems to have no effect | Reattach for client settings or create a fresh session for [server settings](CONFIGURATION.md). Running servers keep their original executable. |
| Alt shortcuts type other characters on macOS | Configure Option to send Alt or Escape in your terminal. |
| An application needs a shortcut used by mnfld | Press `Ctrl-g` to lock, use the shortcut, then press `Ctrl-g` again. |
| Frame icons appear as boxes | Select a Nerd Font in the outer terminal. |
| Graphics are missing | Check the terminal's Kitty graphics support and `graphics.max_bytes`. Try a new session directly in the terminal to isolate nested transports. |
| A bare Esc takes a moment | The input decoder waits up to 100 ms to distinguish Esc from a longer key sequence. |
