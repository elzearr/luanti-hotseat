#!/usr/bin/env bash
# Luanti Solution Installer
#
# Builds and verifies the whole gamepad/hotseat solution from local checkouts:
#
#   1. check    prerequisite scan (toolchain, SDL2, X11, optional uinput)
#   2. engine   patched Luanti engine  -> bin/luanti   (branch gamepad-menu-nav)
#   3. hotseat  orchestrator + LD_PRELOAD input shim   (lib/block_input_dev.so)
#   4. harness  padpuppet virtual-gamepad tools        (bin/vpad, probes, xtool)
#   5. verify   engine unit tests + focusnavigator suite + vpad lifecycle smoke
#
# Interactive TUI (whiptail) by default; --yes / --no-tui runs unattended.
# Per-step logs land in ${XDG_CACHE_HOME:-~/.cache}/luanti-solution/.
#
# Usage:
#   ./install.sh                     # TUI: pick steps, then run
#   ./install.sh --yes               # run everything, no prompts
#   ./install.sh --check             # prerequisite scan only
#   ./install.sh --engine --harness  # specific steps
#   ./install.sh --yes --fresh       # wipe engine build/ first (full rebuild)
#
# Env overrides: ENGINE_DIR, HOTSEAT_DIR, PADPUPPET_DIR, JOBS.

set -u

VERSION="1.0.0"

# --------------------------------------------------------------------------
# Defaults & globals
# --------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="${ENGINE_DIR:-$HOME/Projects/luanti-engine}"
HOTSEAT_DIR="${HOTSEAT_DIR:-$SCRIPT_DIR}"
PADPUPPET_DIR="${PADPUPPET_DIR:-$HOME/Projects/padpuppet}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
LOG_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/luanti-solution"

ENGINE_BRANCH="gamepad-menu-nav"

STEPS=(check engine hotseat harness verify)
declare -A STATUS          # step -> ok|fail|skip|warn
declare -A ELAPSED         # step -> seconds
FRESH=0
YES=0
NO_TUI=0
SELECTED=()
FAILURES=0

mkdir -p "$LOG_DIR"

# --------------------------------------------------------------------------
# Output helpers
# --------------------------------------------------------------------------
if [ -t 1 ]; then
	C_G=$'\033[32m'; C_R=$'\033[31m'; C_Y=$'\033[33m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else
	C_G=""; C_R=""; C_Y=""; C_B=""; C_0=""
fi

ok()   { printf '%s  [ OK ]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_Y" "$C_0" "$*"; }
bad()  { printf '%s[FAIL]%s %s\n' "$C_R" "$C_0" "$*"; }
head() { printf '\n%s== %s ==%s\n' "$C_B" "$*" "$C_0"; }

# tail a step log on failure so the user sees why without opening the file
show_log_tail() {
	local log="$1" n="${2:-25}"
	[ -f "$log" ] || return 0
	printf '%s---- last %s lines of %s ----%s\n' "$C_R" "$n" "$log" "$C_0"
	tail -n "$n" "$log" | sed 's/^/    /'
	printf '%s--------------------------------%s\n' "$C_R" "$C_0"
}

# run a command with output captured to a log file
quiet_run() {
	local log="$1"; shift
	"$@" >>"$log" 2>&1
}

# --------------------------------------------------------------------------
# Step 1: prerequisite scan
# --------------------------------------------------------------------------
step_check() {
	local log="$LOG_DIR/check.log"; : >"$log"
	local fails=0

	need() { # tool/lib that must be present
		if eval "$2" >>"$log" 2>&1; then ok "$1"
		else bad "$1 — $3"; fails=$((fails + 1)); fi
	}
	want() { # tool/lib that is nice to have
		if eval "$2" >>"$log" 2>&1; then ok "$1"
		else warn "$1 — $3 (optional)"; fi
	}

	head "Prerequisites"
	need "cmake"        "command -v cmake"            "install cmake"
	need "C compiler"   "command -v cc || command -v gcc" "install a C/C++ toolchain"
	need "make"         "command -v make"             "install make"
	need "git"          "command -v git"              "install git"
	need "pkg-config"   "command -v pkg-config"       "install pkg-config"
	need "SDL2 (dev)"   "pkg-config --exists sdl2"    "install SDL2 development files"
	need "X11 (dev)"    "pkg-config --exists x11"     "install libX11 development files"
	want "zlib"         "pkg-config --exists zlib"    "engine compression support"
	want "bzip2"        "pkg-config --exists bzip2"   "engine texture support"
	want "python3"      "command -v python3"          "padpuppet probes"
	want "whiptail"     "command -v whiptail"         "installer TUI (falls back to plain mode)"
	if [ -w /dev/uinput ]; then
		ok "/dev/uinput writable (vpad virtual pads)"
	else
		warn "/dev/uinput not writable — vpad smoke test will be skipped"
	fi

	# repo presence (warnings here; the build steps fail hard if truly wrong)
	local d
	for d in "$ENGINE_DIR" "$HOTSEAT_DIR" "$PADPUPPET_DIR"; do
		if [ -d "$d" ]; then ok "repo present: $d"
		else warn "repo not found: $d (set ${d##*/}_DIR or clone it)"; fi
	done

	if [ "$fails" -gt 0 ]; then
		bad "$fails required prerequisite(s) missing — see above"
		return 1
	fi
	ok "all required prerequisites present"
	return 0
}

# --------------------------------------------------------------------------
# Step 2: build the patched engine
# --------------------------------------------------------------------------
step_engine() {
	local log="$LOG_DIR/engine.log"
	head "Engine build ($ENGINE_DIR)"

	if [ ! -d "$ENGINE_DIR" ]; then
		bad "engine repo not found: $ENGINE_DIR (set ENGINE_DIR)"
		return 1
	fi
	if [ ! -f "$ENGINE_DIR/src/gui/focusnavigator.cpp" ]; then
		bad "$ENGINE_DIR does not look like the patched engine (no src/gui/focusnavigator.cpp)"
		return 1
	fi

	# branch sanity (informational; a zip download is not a git repo)
	if git -C "$ENGINE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
		local branch
		branch="$(git -C "$ENGINE_DIR" branch --show-current 2>/dev/null || echo '?')"
		if [ "$branch" = "$ENGINE_BRANCH" ]; then
			ok "branch: $branch"
		else
			warn "branch is '$branch', expected '$ENGINE_BRANCH' (continuing)"
		fi
	else
		warn "$ENGINE_DIR is not a git repo (source download?) — continuing"
	fi

	if [ "$FRESH" = 1 ] && [ -d "$ENGINE_DIR/build" ]; then
		head "Removing old build/ (--fresh)"
		rm -rf "$ENGINE_DIR/build" || { bad "could not remove build/"; return 1; }
	fi

	{
		echo "== configure =="
		cmake -S "$ENGINE_DIR" -B "$ENGINE_DIR/build" \
			-DCMAKE_BUILD_TYPE=Release \
			-DBUILD_CLIENT=TRUE \
			-DBUILD_SERVER=FALSE \
			-DBUILD_UNITTESTS=TRUE
		echo "== build (-j$JOBS) =="
		cmake --build "$ENGINE_DIR/build" -j"$JOBS"
	} >"$log" 2>&1
	local rc=$?
	if [ $rc -ne 0 ]; then
		bad "engine build failed (rc=$rc)"
		show_log_tail "$log"
		return 1
	fi

	if [ ! -x "$ENGINE_DIR/bin/luanti" ]; then
		bad "build finished but bin/luanti is missing"
		show_log_tail "$log"
		return 1
	fi
	ok "engine built: $ENGINE_DIR/bin/luanti (log: $log)"
}

# --------------------------------------------------------------------------
# Step 3: build hotseat orchestrator + shim, smoke-test 'list'
# --------------------------------------------------------------------------
step_hotseat() {
	local log="$LOG_DIR/hotseat.log"
	head "Hotseat + input shim ($HOTSEAT_DIR)"

	if [ ! -d "$HOTSEAT_DIR" ]; then
		bad "hotseat repo not found: $HOTSEAT_DIR (set HOTSEAT_DIR)"
		return 1
	fi

	if ! make -C "$HOTSEAT_DIR" >>"$log" 2>&1; then
		bad "hotseat build failed"
		show_log_tail "$log"
		return 1
	fi
	if [ ! -f "$HOTSEAT_DIR/lib/block_input_dev.so" ]; then
		bad "shim missing after build: lib/block_input_dev.so"
		return 1
	fi
	ok "shim built: lib/block_input_dev.so"

	# read-only smoke test: device enumeration must work
	local smoke="$LOG_DIR/hotseat-list.log"
	if (cd "$HOTSEAT_DIR" && ./luanti-hotseat list) >"$smoke" 2>&1; then
		ok "smoke: luanti-hotseat list works (output: $smoke)"
	else
		warn "smoke: luanti-hotseat list exited non-zero (see $smoke)"
	fi
}

# --------------------------------------------------------------------------
# Step 4: build padpuppet harness
# --------------------------------------------------------------------------
step_harness() {
	local log="$LOG_DIR/harness.log"
	head "padpuppet harness ($PADPUPPET_DIR)"

	if [ ! -d "$PADPUPPET_DIR" ]; then
		bad "harness repo not found: $PADPUPPET_DIR (set PADPUPPET_DIR)"
		return 1
	fi
	if ! make -C "$PADPUPPET_DIR" >>"$log" 2>&1; then
		bad "harness build failed"
		show_log_tail "$log"
		return 1
	fi
	local missing=0 t
	for t in vpad padprobe padprobe2 sdl_pad_test xtool; do
		[ -x "$PADPUPPET_DIR/bin/$t" ] || { bad "missing tool: bin/$t"; missing=1; }
	done
	[ $missing -eq 0 ] && ok "harness tools built: vpad padprobe padprobe2 sdl_pad_test xtool"
	return $missing
}

# --------------------------------------------------------------------------
# Step 5: verification
# --------------------------------------------------------------------------
step_verify() {
	head "Verification"
	local rc=0

	# 5a: engine unit tests
	local log="$LOG_DIR/verify-unittests.log"
	printf '  engine unit tests... '
	if timeout 900 "$ENGINE_DIR/bin/luanti" --run-unittests >"$log" 2>&1; then
		ok "unit tests passed (log: $log)"
	else
		bad "unit tests failed (rc=$?)"; show_log_tail "$log" 15; rc=1
	fi

	# 5b: focusnavigator suite
	log="$LOG_DIR/verify-focusnavigator.log"
	printf '  focusnavigator suite... '
	if timeout 300 "$ENGINE_DIR/bin/luanti" --run-tests "[focusnavigator]" >"$log" 2>&1; then
		ok "focusnavigator suite passed (log: $log)"
	else
		bad "focusnavigator suite failed (rc=$?)"; show_log_tail "$log" 15; rc=1
	fi

	# 5c: orchestrator + installer syntax
	printf '  shell syntax... '
	if bash -n "$HOTSEAT_DIR/luanti-hotseat" && bash -n "$SCRIPT_DIR/install.sh"; then
		ok "bash -n clean"
	else
		bad "shell syntax error"; rc=1
	fi

	# 5d: vpad lifecycle smoke (needs /dev/uinput)
	if [ -w /dev/uinput ] && [ -x "$PADPUPPET_DIR/bin/vpad" ]; then
		printf '  vpad lifecycle smoke... '
		local tmpd fifo vpid i
		tmpd="$(mktemp -d /tmp/opencode/vpad-smoke.XXXXXX)" || tmpd="/tmp/vpad-smoke.$$"
		mkdir -p "$tmpd"; fifo="$tmpd/cmd"; mkfifo -m 600 "$fifo"
		"$PADPUPPET_DIR/bin/vpad" "$fifo" >"$tmpd/vpad.log" 2>&1 &
		vpid=$!
		sleep 0.5
		if kill -0 "$vpid" 2>/dev/null; then
			timeout 5 sh -c "echo 'press 304' > '$fifo'" 2>/dev/null || true
			sleep 0.2
			timeout 5 sh -c "echo 'quit' > '$fifo'" 2>/dev/null || true
			for i in 1 2 3 4 5 6; do
				kill -0 "$vpid" 2>/dev/null || break
				sleep 0.5
			done
			if kill -0 "$vpid" 2>/dev/null; then
				kill "$vpid" 2>/dev/null; wait "$vpid" 2>/dev/null
				bad "vpad did not exit on 'quit'"; rc=1
			else
				ok "vpad created device, accepted commands, exited cleanly"
			fi
		else
			bad "vpad failed to start"; show_log_tail "$tmpd/vpad.log" 10; rc=1
		fi
		rm -rf "$tmpd"
	else
		warn "vpad smoke skipped (/dev/uinput not writable or vpad not built)"
	fi

	return $rc
}

# --------------------------------------------------------------------------
# Step runner
# --------------------------------------------------------------------------
run_step() {
	local name="$1" fn="step_$1" t0
	if ! declare -F "$fn" >/dev/null 2>&1; then
		warn "unknown step: $name (skipped)"; STATUS[$name]=skip; return 0
	fi
	t0=$SECONDS
	if "$fn"; then
		STATUS[$name]=ok
	else
		STATUS[$name]=fail
		FAILURES=$((FAILURES + 1))
	fi
	ELAPSED[$name]=$((SECONDS - t0))
}

summary() {
	head "Summary"
	local s
	for s in "${STEPS[@]}"; do
		local st="${STATUS[$s]:-skip}" el="${ELAPSED[$s]:--}" color="$C_0"
		case "$st" in
			ok)   color="$C_G" ;;
			fail) color="$C_R" ;;
			warn) color="$C_Y" ;;
		esac
		printf '  %s%-10s%s %-5s %ss\n' "$color" "$s" "$C_0" "$st" "$el"
	done
	if [ "$FAILURES" -gt 0 ]; then
		printf '\n%s%d step(s) FAILED — logs in %s%s\n' "$C_R" "$FAILURES" "$LOG_DIR" "$C_0"
	else
		printf '\n%sAll selected steps passed.%s Logs: %s\n' "$C_G" "$C_0" "$LOG_DIR"
		printf 'Next: edit %s/hotseat.conf (GAME, P1_BLOCKS, P2_BLOCKS), then\n' "$HOTSEAT_DIR"
		printf '      ./luanti-hotseat start --dry-run   to review, then ./luanti-hotseat start\n'
	fi
}

# --------------------------------------------------------------------------
# Arg parsing
# --------------------------------------------------------------------------
usage() {
	sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

declare -a FLAG_STEPS=()
while [ $# -gt 0 ]; do
	case "$1" in
		--yes|-y)        YES=1 ;;
		--all)           YES=1 ;;
		--no-tui)        NO_TUI=1 ;;
		--check)         FLAG_STEPS+=(check) ;;
		--engine)        FLAG_STEPS+=(engine) ;;
		--hotseat)       FLAG_STEPS+=(hotseat) ;;
		--harness)       FLAG_STEPS+=(harness) ;;
		--verify)        FLAG_STEPS+=(verify) ;;
		--fresh)         FRESH=1 ;;
		--jobs)          shift; JOBS="${1:-$JOBS}" ;;
		--engine-dir)    shift; ENGINE_DIR="${1:-$ENGINE_DIR}" ;;
		--hotseat-dir)   shift; HOTSEAT_DIR="${1:-$HOTSEAT_DIR}" ;;
		--harness-dir)   shift; PADPUPPET_DIR="${1:-$PADPUPPET_DIR}" ;;
		--version)       echo "install.sh $VERSION"; exit 0 ;;
		--help|-h)       usage; exit 0 ;;
		*)               echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
	esac
	shift
done

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------
printf '%sLuanti Solution Installer v%s%s\n' "$C_B" "$VERSION" "$C_0"
printf 'engine=%s  hotseat=%s  harness=%s\n' "$ENGINE_DIR" "$HOTSEAT_DIR" "$PADPUPPET_DIR"

# Step selection semantics:
#   - explicit step flags (--check/--engine/...) imply non-interactive mode
#   - --yes / --no-tui: non-interactive, all steps (or the flagged ones)
#   - otherwise: interactive whiptail TUI (plain fallback when unusable)
PLAIN=0
if [ "$YES" = 1 ] || [ "$NO_TUI" = 1 ] || [ "${#FLAG_STEPS[@]}" -gt 0 ]; then
	PLAIN=1
fi

if [ "$PLAIN" = 1 ]; then
	# unattended / plain mode
	if [ "${#FLAG_STEPS[@]}" -gt 0 ]; then
		SELECTED=("${FLAG_STEPS[@]}")
	else
		SELECTED=("${STEPS[@]}")
	fi
else
	# interactive TUI (whiptail)
	if ! command -v whiptail >/dev/null 2>&1; then
		warn "whiptail not found — falling back to plain mode"
		SELECTED=("${STEPS[@]}")
	elif [ ! -t 1 ] && [ ! -t 0 ]; then
		warn "no terminal — falling back to plain mode (use --yes or --no-tui explicitly)"
		SELECTED=("${STEPS[@]}")
	else
		sel=""; whiptail_rc=0
		if sel="$(whiptail --separate-output \
			--checklist "Luanti Solution Installer — pick steps (space=toggle, enter=run)" \
			20 78 8 \
			"check"   "Prerequisite scan (toolchain, SDL2, X11)" ON \
			"engine"  "Build patched engine -> bin/luanti" ON \
			"hotseat" "Build hotseat orchestrator + input shim" ON \
			"harness" "Build padpuppet virtual-gamepad tools" ON \
			"verify"  "Unit tests + focusnavigator + vpad smoke" ON \
			)"; then
			whiptail_rc=0
		else
			whiptail_rc=$?
		fi
		if [ $whiptail_rc -eq 1 ]; then
			exit 0  # user pressed Esc / cancelled
		elif [ $whiptail_rc -ne 0 ]; then
			warn "whiptail failed (rc=$whiptail_rc) — falling back to plain mode"
			SELECTED=("${STEPS[@]}")
		else
			# validate: keep only known step names (defends against stray output)
			valid=()
			mapfile -t picked <<<"$sel"
			for line in "${picked[@]}"; do
				for s in "${STEPS[@]}"; do
					[ "$line" = "$s" ] && valid+=("$line")
				done
			done
			if [ "${#valid[@]}" -eq 0 ]; then
				echo "nothing selected — exiting"; exit 0
			fi
			SELECTED=("${valid[@]}")
		fi
	fi
fi

for s in "${SELECTED[@]}"; do
	run_step "$s"
done

summary
[ "$FAILURES" -eq 0 ]