# dev_env

Personal Neovim and tmux configuration.

## Install (macOS/Linux)

```bash
git clone https://github.com/lenliu3/dev_env ~/Documents/dev_env
~/Documents/dev_env/install.sh
```

`install.sh`:

1. Checks for required and recommended dependencies (prints install hints for
   anything missing)
2. Symlinks `~/.tmux.conf` → `tmux.conf` and `~/.config/nvim` → `nvim/`
3. Bootstraps TPM and installs tmux plugins

On a machine where tmux is already running, load newly installed plugins with
`tmux source ~/.tmux.conf`. After pulling a change that adds a tmux plugin,
install it with `prefix + I` (or re-run `install.sh`); until the theme plugin
is installed the status bar shows bare, run-together tab labels.

Any existing files are backed up with a `.bak-<timestamp>` suffix. Edits in
either location write through to the repo, so `cd ~/Documents/dev_env && git
diff` shows your actual config drift.

### Dependencies

**Required:** `nvim` (≥ 0.10), `git`, `tmux` (≥ 3.2)

**Recommended:**
- `ripgrep` (`rg`) — telescope live-grep
- `fd` — faster telescope file finder
- `make` + C compiler — `telescope-fzf-native` builds a C extension
- `npm` — `markdown-preview.nvim` post-install
- `unzip`, `curl` — mason fetches LSP servers
- `jq` — the tmux save hook reads Claude Code's session list
- JDK 17+ — `jdtls` Java LSP
- A [Nerd Font](https://www.nerdfonts.com/font-downloads) (3.0 or later), set
  as the terminal's font, for `nvim-web-devicons` glyphs and the icons and
  separators in the tmux status bar

Clipboard works without a helper tool on a headless remote host: tmux sets
`set-clipboard on` and ships the copy to your terminal over OSC 52. When a local
clipboard tool (`pbcopy`, `wl-copy`, `xsel`, `xclip`, `clip.exe`) is present,
tmux.conf also pipes through it, which covers terminals that discard OSC 52.

OSC 52 support is per-terminal: Ghostty, kitty, WezTerm, and Alacritty have it;
macOS Terminal.app does not; iTerm2 needs Preferences > General > Selection >
"Applications in terminal may access clipboard". Test it by copying and pasting
locally -- `#{client_termfeatures}` is inferred from `$TERM`, not probed, so it
claims `clipboard` for any `xterm*` even when the terminal drops the escape.

## Install (Windows)

Symlinks require an admin shell or Developer Mode:

```powershell
git clone https://github.com/lenliu3/dev_env $HOME\Documents\dev_env
New-Item -ItemType SymbolicLink -Path $HOME\.tmux.conf `
  -Target $HOME\Documents\dev_env\tmux.conf
New-Item -ItemType SymbolicLink -Path $env:LOCALAPPDATA\nvim `
  -Target $HOME\Documents\dev_env\nvim
```

## tmux session restore

[tmux-resurrect](https://github.com/tmux-plugins/tmux-resurrect) saves sessions,
windows, panes and their programs; `prefix + Ctrl-s` saves, `prefix + Ctrl-r`
restores. [tmux-continuum](https://github.com/tmux-plugins/tmux-continuum)
autosaves every 15 minutes while a client is attached and restores
automatically when the tmux server starts. Create `~/tmux_no_auto_restore` to
turn auto-restore off; delete it to turn it back on. Continuum neither
autosaves nor auto-restores if another tmux server (e.g. a `tmux -L` one) is
running when it loads.

`tmux/resurrect-save-hook.sh` runs after each save and adjusts what gets
replayed:

- Claude Code panes come back as `claude --resume <id>` for the conversation
  that pane was running, read from `claude agents --json`, the command Claude
  Code supports for reading session state from a script (the hook parses it
  with `jq`). That follows `/clear` and in-app `/resume`, and it keeps several
  Claude panes in one directory apart. Each replays from Claude's own
  directory (its worktree, if it entered one). Launch flags are not kept. A
  pane whose session can't be resolved (no prompt yet, so no transcript under
  `~/.claude/projects/`, or the session list could not be read) is restored
  only if it was launched as plain `claude` or `claude --resume <id>`
  (optionally with `--fork-session`). When the list can't be read, the hook
  says so in a tmux message.
- Codex panes come back as `codex resume <id>`, also without launch flags and
  from Codex's own directory, once Codex shows the session id in the terminal
  title: run `/title` in Codex and tick `thread-id`, or add `"thread-id"` to
  `tui.terminal_title` in `~/.codex/config.toml`. A Codex already running
  picks it up from `/title` or a restart. The pane title follows `/new` and
  in-app `/resume`. Codex shortens the id there, so the hook completes it from
  the name of the session's file under `~/.codex/sessions/`; the shortening
  and that file name are how Codex behaves today, not documented interfaces.
  A pane whose title doesn't name exactly one session, or with no prompt yet,
  is restored only if it was launched as plain `codex` or `codex resume <id>`.
  A pane counts as Codex when its own process, or a direct child of its shell,
  is named `codex`. Resumed from another directory than the one the session
  ran in, Codex asks which to use.
- vi, vim, nvim or view launched with a non-flag argument (typically a path)
  is replayed from the directory of the process the pane started (normally
  the shell), so `nvim docs/foo` launched from a project root is replayed from
  that root. Bare `nvim` keeps its own directory. nvim's own session comes from
  auto-session, which saves on exit (including when tmux is killed) and
  restores when `nvim` starts in that directory.
