# Configuration and themes

[User manual](MANUAL.md) · [Runtime defaults](../config/mnfld.conf) ·
[Cyber theme](../themes/cyber.conf)

mnfld starts with embedded defaults. It reads optional overrides on startup
and leaves your configuration directory untouched. You can change one
setting without copying the rest of the file.

## Runtime settings

The first applicable entry selects the configuration file.

1. The path after `-c` or `--config` before the command or session name.
2. The path in `MNFLD_CONFIG`.
3. `$XDG_CONFIG_HOME/mnfld/mnfld.conf` if `XDG_CONFIG_HOME` is set,
   otherwise `$HOME/.config/mnfld/mnfld.conf`.

An absent default file is fine. An explicit path must exist. Run
`mnfld config check PATH` to validate a file before opening a session.
Both the runtime and theme parsers reject files over 32 KiB, duplicate
keys, unknown keys, and invalid values.

For a quieter layout with a bottom status bar, save the following as
`mnfld.conf` in your configuration directory.

```ini
status.position = "bottom"
pane.frames = "dividers"
scrollback.lines = 5000
```

**Client settings** apply on each attachment. The four prefix bindings must
be distinct. The [key reference](MANUAL.md#controls) uses their defaults.

| Setting | Default | Meaning |
| --- | --- | --- |
| `status.position` | `"top"` | Put the status bar at `"top"` or `"bottom"` |
| `input.prefix` | `"Ctrl-b"` | Session commands |
| `input.tab_prefix` | `"Ctrl-t"` | Tab preview and commands |
| `input.pane_prefix` | `"Ctrl-p"` | Pane commands |
| `input.resize_prefix` | `"Ctrl-n"` | Interactive resize mode |

**Server settings** take effect when a session is created. Start a new
named session to try a change without interrupting a running session.

| Setting | Default | Meaning |
| --- | --- | --- |
| `terminal.term` | `"screen-256color"` | Child `TERM` |
| `terminal.colorterm` | `"truecolor"` | Child `COLORTERM` |
| `scrollback.lines` | `10000` | 0–10,000 rows per pane |
| `scrollback.bytes` | `8388608` | 0–8 MiB of cell data per pane, in bytes |
| `scrollback.wheel_lines` | `3` | 1–100 rows per wheel event |
| `pane.frames` | `"full"` | `"full"` for frames with titles or `"dividers"` for separators |
| `session.max_tabs` | `16` | 1–32 tabs per session |
| `popup.max` | `4` | 0–15 floating terminals within a tab's limit of 16 panes |
| `graphics.max_bytes` | `2097152` | 0–16 MiB of encoded Kitty graphics per pane, in bytes |

Terminal names can contain 1–64 ASCII letters, digits, hyphens, underscores,
dots, or plus signs. Setting either scrollback limit to zero disables
history. Zero also disables the corresponding feature for `popup.max` and
`graphics.max_bytes`.

## Colors

Choose a theme with `MNFLD_THEME` or use `theme.conf` next to your default
`mnfld.conf`. The theme path is independent of `-c`. Each attachment reads
the theme again. Run `mnfld theme check PATH` to validate a file.

Colors use quoted six-digit RGB values. To change just the focused border
and text selection, put these two lines in `theme.conf`.

```ini
pane.active_border = "#ff9800"
selection.background = "#4a4a4a"
```

The [Cyber theme](../themes/cyber.conf) lists all the available keys.
By default, the outer terminal supplies its foreground, background,
and ANSI colors 0–15. Copying the complete theme sets those colors too.
To keep your terminal palette, omit the `terminal.*` and `ansi.*` entries.
Extended indexed colors and application truecolor values remain available.

| Element | Keys to start with |
| --- | --- |
| Tabs | `status.active_background`, `status.inactive_background`, `status.active_name_foreground`, `status.active_number_foreground` |
| Clock | `status.clock_foreground`, `status.clock_icon_foreground` |
| Mode badges | `status.normal_mode_background`, `status.tab_mode_background`, `status.locked_mode_background` |
| Frames | `pane.active_border`, `pane.inactive_border`, `pane.zoom_border` |
| Titles and counters | `pane.active_title`, `pane.active_icon`, `pane.active_scrollback` and their inactive counterparts |
| Search results | `search.match_background`, `search.match_foreground`, `search.current_match_background`, `search.current_match_foreground` |
| Text selection | `selection.background`, `selection.foreground` |
