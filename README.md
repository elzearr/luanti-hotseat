# luanti-hotseat

Two players, one machine: **start one server, launch Luanti twice with the
right options.** Each client gets its own player identity (separate `HOME`)
and its own isolated input devices — player 1's gamepad drives client 1,
player 2's gamepad drives client 2. **One screen is enough** — side-by-side
windows on a wide monitor is the validated setup (tested 2026-12-29, CEO);
a second monitor is optional, not required.

Part of the Luanti gamepad solution, alongside:

- **luanti-engine** (branch `gamepad-menu-nav`) — the patched engine with
  gamepad menu navigation (FocusNavigator) and `gamepad_unfocused_input`;
  see its `doc/gamepad-menu-nav.md`.
- **padpuppet** — the virtual-gamepad test harness used to verify the navigation

## How it works

```
                    ┌─────────────────────────────┐
                    │  luanti --server  (port)    │  HOME=…/server
                    │  world auto-created         │
                    └──────────┬──────────────────┘
                 loopback UDP  │
            ┌──────────────────┴──────────────────┐
            ▼                                     ▼
 ┌──────────────────────┐             ┌──────────────────────┐
 │ luanti client (P1)   │             │ luanti client (P2)   │
 │ HOME=…/p1            │             │ HOME=…/p2            │
 │ --name Player1       │             │ --name Player2       │
 │ LD_PRELOAD shim:     │             │ LD_PRELOAD shim:     │
 │  blocks P2's devices │             │  blocks P1's devices │
 └──────────────────────┘             └──────────────────────┘
```

Three mechanisms, all proven on this machine:

1. **Server + two clients.** One dedicated server process on loopback; both
   clients join it with `--address 127.0.0.1 --port <PORT> --name <name>`.
   The server creates the world on first start (games are exposed to every
   HOME via a symlink to `~/.minetest/games`).
2. **Hard input isolation.** `lib/block_input_dev.so` (vendored copy of the
   `block_input_dev.c` shim from `~/.local/bin`) is `LD_PRELOAD`ed into each
   client with `BLOCK_INPUT_NAMES=<substrings>`; the shim refuses `open()`
   on matching `/dev/input/*` and `/dev/hidraw*` nodes, so SDL never sees the
   other player's devices. Verified with padpuppet's `sdl_test.py`:
   blocked name → `joysticks visible: 0`; unrelated name → pad survives.
   `SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS=1` lets each client read its pad
   even when its window is not focused (verified with a two-window SDL probe:
   gamepad events arrive with `INPUT_FOCUS=NO`). The engine additionally
   clears *all* input state when a window loses focus, so the script passes
   each client `--config` with `gamepad_unfocused_input = true` — a setting
   in the patched luanti-engine build that keeps gamepad state alive while
   unfocused (keyboard/mouse are unaffected; they cannot arrive unfocused).
3. **Keyboard/mouse follow window focus.** X11/Wayland deliver kbd/mouse only
   to the focused window, so the two players share keyboard/mouse through
   focus alone; pads are the hard-isolated part. To make a pad-only client,
   also block the keyboard/mouse names (see `list` output) in that player's
   `BLOCKS`.

## Quick start

```sh
cd ~/Projects/luanti-hotseat
make                          # build lib/block_input_dev.so (once)

./luanti-hotseat list         # monitors + input device names
# → fill P1_BLOCKS / P2_BLOCKS / GAME / names in hotseat.conf

./luanti-hotseat start --dry-run   # review the exact commands
./luanti-hotseat start             # server + both clients
./luanti-hotseat status
./luanti-hotseat stop              # pidfile-only shutdown (never pkill)
```

State (per-player HOMEs, logs, pidfiles) lives under
`~/.config/luanti-hotseat/` by default. Nothing outside it is touched.

### One-shot installer (builds all three repos)

`install.sh` is the **single installer for the whole solution** — it builds and
verifies all three repos (engine, harness, hotseat) in one pass, with a
whiptail TUI (or `--yes` for unattended):

```sh
./install.sh              # TUI: pick the steps (prereqs / engine / shim / harness / verify)
./install.sh --yes        # run everything, no prompts
./install.sh --check      # prerequisite scan only
./install.sh --yes --fresh  # wipe the engine build/ first (full rebuild)
```

It scans prerequisites, builds `luanti-engine/bin/luanti`, the shim, and the
padpuppet tools, then runs the engine unit tests, the focusnavigator suite, and
a vpad lifecycle smoke. Per-step logs land in
`${XDG_CACHE_HOME:-~/.cache}/luanti-solution/`.

## Configuration (`hotseat.conf`)

| Key | Meaning |
|---|---|
| `LUANTI_BIN` | **must** be a patched luanti-engine dev build (default: `~/Projects/luanti-engine/bin/luanti`) — it adds `gamepad_unfocused_input` (pads work while the window is unfocused) and gamepad menu nav; the system 5.18.1 package has neither |
| `GAME` | **required** — game id (`luanti --gameid list`); the dedicated server refuses to start without it |
| `WORLD` | world name under the server's HOME; auto-created on first start; empty = no world arg |
| `PORT` | loopback UDP port (default 30000) |
| `MODE` | `server` (default: one server, two clients) or `host` (P1 hosts singleplayer, P2 joins) |
| `P1_NAME` / `P2_NAME` | player names used when joining |
| `P1_BLOCKS` / `P2_BLOCKS` | colon-separated case-insensitive substrings of device names hidden from that client — put the OTHER player's pad names here (list every name variant; one pad can appear as both `GameSir …` and `Microsoft X-Box 360 pad`) |
| `STATE_DIR` | where per-player HOMEs/logs/pidfiles go |
| `POST_LAUNCH` | optional command run after both clients are up (e.g. a window-placement helper) |

## Placement (monitors)

KWin (Wayland) ignores position requests from clients, so arrange windows
once per session:

- **One wide screen (validated setup: 3440×1440):** side-by-side windowed
  clients work as-is — no arrangement needed. **A second monitor is not
  required**; this is how it was tested and confirmed working.
- **Two monitors (optional):** move each window to its screen (window menu /
  Meta+drag), or set a KWin window rule per client (System Settings → Window
  Management). A rule keyed on the window title/class persists across
  restarts.
- `POST_LAUNCH` runs after both clients are up — plug in a window-mover there
  if you install `wmctrl`/`xdotool` later.
- `./luanti-hotseat list` shows the xrandr view; note it is the Xwayland view
  under KWin Wayland.

## Safety rules (from the padpuppet harness)

- One instance per player HOME — `start` refuses while a pidfile is alive.
- `stop` kills ONLY pids recorded in our pidfiles; never `pkill luanti`.
- Bounded lifetimes for test launches; logs under `STATE_DIR`.

## Verification done (2026-12-29)

- Shim isolation: `sdl_test.py` with `BLOCK_INPUT_NAMES="X-Box 360"` →
  `joysticks visible: 0`; with an unrelated name → pad visible and openable.
- Server: dedicated server with throwaway HOME creates the Mineclonia world,
  opens the UDP port (<1 s), zero errors, clean SIGTERM shutdown.
- `wait_port` detects the UDP listener via `ss` (Luanti is UDP-only — TCP
  probes never match; log-line fallback included).
- `list`, `start --dry-run` (both modes), `status`, `stop` exercised.
- **Two simultaneous GUI clients on real pads: DONE 2026-12-29** — server +
  Player1 + Player2 joined (Mineclonia, loopback UDP); SDL-level isolation per
  player env (P1 sees only `Xbox 360 Controller`, P2 only `Flydigi Vader 4
  Pro`); CEO confirmed both pads drive their own client, including with the
  other window focused ("OBA PADY DZIALAJA"). This required the engine fix
  `gamepad_unfocused_input` (luanti-engine `c5c942c48`) — see "How it works"
  item 2.

## Troubleshooting

- **`Game "…" not found`** — the HOME has no games; `start` symlinks
  `~/.minetest/games` into each HOME automatically. If you moved games, fix
  the source dir or the symlink.
- **P2 never joins** — check `~/.config/luanti-hotseat/p1.log` (host mode) or
  `server.log`; the server must log `listening on` before clients join.
- **A pad is visible to both clients** — the BLOCKS value misses a name
  variant of that pad; run `list` and block every variant.
- **A pad is invisible to its own client** — you blocked too much; BLOCKS
  must contain only the OTHER player's devices.
- **Pads only work in the focused window** — the engine build predates
  `gamepad_unfocused_input`, or `client.conf` is missing. Rebuild the engine
  (branch `gamepad-menu-nav`) and re-run `start`; the script writes
  `gamepad_unfocused_input = true` into `$STATE_DIR/client.conf` and passes
  `--config` to both clients.

## License

MIT — see [LICENSE](LICENSE).
