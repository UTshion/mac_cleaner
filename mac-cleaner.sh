#!/usr/bin/env bash
#
# mac-cleaner.sh — Reclaim disk space on macOS (developer-focused, level-based, interactive)
#
# Sibling of wsl_cleaner (https://github.com/UTshion/wsl_cleaner), rebuilt for a
# macOS dev machine: Nix, OrbStack/Docker, uv, Hugging Face models, JS package
# managers, Xcode, and friends.
#
# Design goals:
#   - Level-based batch cleaning:
#       Level 1  safe       — regenerable caches, headless-Chrome leftovers
#       Level 2  moderate   — Docker/OrbStack, Nix GC+optimise, Go caches,
#                             stale project build artifacts (Rust target/, JS)
#       Level 3  aggressive — item-by-item confirmation (old Nix generations,
#                             HF models, recent target/, Orca worktrees, ...)
#   - The Nix GC always runs last, so GC roots released by other categories
#     are reclaimed in the same run.
#   - Dashboard first: scans every category, shows sizes with bars, THEN asks.
#   - --dry-run previews everything; nothing is deleted, nothing prompts.
#   - No sudo, except the opt-in "Nix old generations" item (Level 3), which
#     asks first. Idempotent: missing targets are skipped.
#
# Usage:
#   ./mac-cleaner.sh                  # interactive: dashboard -> pick a level
#   ./mac-cleaner.sh --dry-run        # preview only (all levels)
#   ./mac-cleaner.sh --level 1        # non-interactive: run Level 1
#   ./mac-cleaner.sh --level 2        # non-interactive: run Levels 1+2
#   ./mac-cleaner.sh --level 3        # Levels 1+2 batch; Level 3 asks per item
#   ./mac-cleaner.sh --keep-generations 3   # preselect the newest 3 Nix
#                                     # generations to keep (default: 1)
#   ./mac-cleaner.sh --keep-days 7    # also keep generations younger than 7 days
#   ./mac-cleaner.sh --no-color
#   ./mac-cleaner.sh --help
#
# License: MIT. See LICENSE.
#
set -o pipefail

VERSION="0.4.0"

# ---------- options ----------
DRY_RUN=0
RUN_LEVEL=0        # 0 = interactive menu
USE_COLOR=1
NIX_KEEP="${MAC_CLEANER_NIX_KEEP:-1}"            # newest N generations to keep
NIX_KEEP_DAYS="${MAC_CLEANER_NIX_KEEP_DAYS:-0}"  # also keep younger than N days

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --level)   shift; RUN_LEVEL="${1:-}" ;;
    --level=*) RUN_LEVEL="${1#--level=}" ;;
    -1|-2|-3)  RUN_LEVEL="${1#-}" ;;
    --keep-generations)   shift; NIX_KEEP="${1:-}" ;;
    --keep-generations=*) NIX_KEEP="${1#*=}" ;;
    --keep-days)   shift; NIX_KEEP_DAYS="${1:-}" ;;
    --keep-days=*) NIX_KEEP_DAYS="${1#*=}" ;;
    --no-color) USE_COLOR=0 ;;
    --version) echo "mac-cleaner $VERSION"; exit 0 ;;
    -h|--help)
      # Print the leading comment block (everything up to the first non-# line).
      awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
      exit 0 ;;
    *) echo "Unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

case "$RUN_LEVEL" in 0|1|2|3) : ;; *) echo "--level must be 1, 2 or 3" >&2; exit 2 ;; esac
case "$NIX_KEEP" in ''|0*|*[!0-9]*) echo "--keep-generations must be a positive integer" >&2; exit 2 ;; esac
case "$NIX_KEEP_DAYS" in ''|*[!0-9]*) echo "--keep-days must be a non-negative integer" >&2; exit 2 ;; esac

# ---------- display helpers ----------
if [ -t 1 ] && [ "$USE_COLOR" -eq 1 ] && [ -z "${NO_COLOR:-}" ]; then
  c_reset=$'\e[0m'; c_bold=$'\e[1m'; c_dim=$'\e[2m'
  c_grn=$'\e[32m';  c_ylw=$'\e[33m'; c_red=$'\e[31m'
  c_cyn=$'\e[36m';  c_mag=$'\e[35m'; c_blu=$'\e[34m'
else
  c_reset=; c_bold=; c_dim=; c_grn=; c_ylw=; c_red=; c_cyn=; c_mag=; c_blu=
fi

say()  { printf '%s\n' "$*"; }
ok()   { printf '  %s[ok]%s %s\n'  "$c_grn" "$c_reset" "$*"; }
skip() { printf '  %s[--]%s %s\n'  "$c_dim" "$c_reset" "$*"; }
warn() { printf '  %s[!]%s %s\n'   "$c_ylw" "$c_reset" "$*"; }
rule() { printf '%s%s%s\n' "$c_dim" "──────────────────────────────────────────────────────────────" "$c_reset"; }
hdr()  { printf '\n%s── %s ──%s\n' "$c_bold$c_cyn" "$*" "$c_reset"; }

have() { command -v "$1" >/dev/null 2>&1; }

# Human-readable size from KiB.
hkb() {
  awk -v k="${1:-0}" 'BEGIN{
    if (k>=1073741824)   printf "%.1f TiB", k/1073741824;
    else if (k>=1048576) printf "%.1f GiB", k/1048576;
    else if (k>=1024)    printf "%.0f MiB", k/1024;
    else                 printf "%d KiB", k+0;
  }'
}

# du in KiB, 0 if missing. Accepts multiple paths (summed).
du_kb() {
  local total=0 p sz
  for p in "$@"; do
    [ -e "$p" ] || continue
    sz=$(spin search "Measuring" "$p" du -sk "$p" 2>/dev/null | awk '{s+=$1} END{print s+0}')
    total=$(( total + sz ))
  done
  echo "$total"
}

# Free space (KiB) on the APFS container; used space of the Data volume.
DATA_VOL=/System/Volumes/Data
[ -d "$DATA_VOL" ] || DATA_VOL=/
avail_kb() { df -k "$DATA_VOL" | awk 'NR==2{print $4}'; }
disk_line() { df -h "$DATA_VOL" | awk 'NR==2{printf "used %s / free %s (%s of %s)", $3, $4, $5, $2}'; }

# Bar and spinner frames follow "smooth", "searching" and "compacting" from
# cli-kit (https://github.com/benjilx/cli-kit, MIT, (c) 2026 Ben Gordon).
# Its license notice is in THIRD_PARTY_NOTICES.md.
BAR_PART=("" "▏" "▎" "▍" "▌" "▋" "▊" "▉")
SPIN_SEARCH=("●···" "·●··" "··●·" "···●" "···●" "··●·" "·●··" "●···")
SPIN_COMPACT=("░░░░" "░░░░" "▒░░ " "▒░░ " "▒▒  " "▒▒  " "▓░  " "▓░  " "█   " "█   " "█   ")

# draw_bar <value> <max> [width] — proportional bar with 1/8-character steps.
draw_bar() {
  local val="${1:-0}" max="${2:-1}" width="${3:-22}" n full part i=0 bar="" rest=""
  [ "$max" -le 0 ] && max=1
  n=$(( val * width * 8 / max )); [ "$n" -gt $(( width * 8 )) ] && n=$(( width * 8 ))
  [ "$val" -gt 0 ] && [ "$n" -eq 0 ] && n=1
  full=$(( n / 8 )); part=$(( n % 8 ))
  while [ "$i" -lt "$full" ]; do bar="${bar}█"; i=$(( i + 1 )); done
  if [ "$part" -gt 0 ]; then bar="${bar}${BAR_PART[$part]}"; i=$(( i + 1 )); fi
  while [ "$i" -lt "$width" ]; do rest="${rest}·"; i=$(( i + 1 )); done
  printf '%s%s%s' "$bar" "$c_dim" "$rest"
}

# The progress line is drawn on fd 3, so it stays visible inside $(...) and
# when a command's own output is redirected. Never in pipes, logs or CI.
exec 3>&1
LIVE=0
[ -t 1 ] && [ -z "${CI:-}" ] && [ "${TERM:-dumb}" != dumb ] && LIVE=1
STEP=0; STEPS=0   # item <STEP> of <STEPS>; the line gets a bar when STEPS > 1

# fit <text> <columns> — cut the front so that the end of a path stays readable.
# Full-width characters (3 bytes in UTF-8) count as two columns.
_bytes() { local LC_ALL=C; printf '%s' "${#1}"; }
fit() {
  local t="$1" room="$2"
  [ "$room" -ge 6 ] || return 0
  [ $(( ${#t} + ($(_bytes "$t") - ${#t}) / 2 )) -le "$room" ] && { printf '%s' "$t"; return; }
  [ "${#t}" -gt "$room" ] && t="${t: -$room}"
  while [ $(( ${#t} + ($(_bytes "$t") - ${#t}) / 2 )) -ge "$room" ]; do t="${t:1}"; done
  printf '…%s' "$t"
}

# spin <search|compact> <label> <detail> <command...>
# Runs the command (in a subshell) with a progress line once it takes longer
# than 0.3 s. Returns the command's status.
spin() {
  local kind="$1" label="$2" detail="$3"; shift 3
  if [ "$LIVE" -eq 0 ]; then ( "$@" ); return; fi
  local pid rc i=0 cols count="" t0=$SECONDS frames
  # A background job ignores Ctrl+C by default; the command must still get it.
  { trap - INT; "$@"; } 3>&- &
  pid=$!
  while [ "$i" -lt 15 ] && kill -0 "$pid" 2>/dev/null; do i=$(( i + 1 )); sleep 0.02; done
  if kill -0 "$pid" 2>/dev/null; then
    case "$kind" in
      search) frames=("${SPIN_SEARCH[@]}") ;;
      *)      frames=("${SPIN_COMPACT[@]}") ;;
    esac
    cols=$(stty size <&3 2>/dev/null | cut -d' ' -f2); [ "${cols:-0}" -gt 0 ] || cols=80
    if [ "$STEPS" -gt 1 ]; then
      i=$(( cols - ${#label} - 32 )); [ "$i" -gt 26 ] && i=26; [ "$i" -lt 8 ] && i=8
      count="$c_cyn$(draw_bar $(( STEP - 1 )) "$STEPS" "$i")$c_reset  $STEP/$STEPS"
      detail=$(fit "$detail" $(( cols - ${#label} - i - 2 * ${#STEPS} - 15 )))
    else
      detail=$(fit "$detail" $(( cols - ${#label} - 20 )))
    fi
    i=0
    while kill -0 "$pid" 2>/dev/null; do
      [ "$STEPS" -gt 1 ] || count=$(printf '%d:%02d' $(( (SECONDS - t0) / 60 )) $(( (SECONDS - t0) % 60 )))
      printf '\r\e[2K  %s%s%s  %s  %s  %s%s%s' "$c_cyn" "${frames[$(( i % ${#frames[@]} ))]}" "$c_reset" \
        "$label" "$count" "$c_dim" "$detail" "$c_reset" >&3
      i=$(( i + 1 )); sleep 0.1
    done
    printf '\r\e[2K' >&3
  fi
  wait "$pid"; rc=$?
  return "$rc"
}

# find_list <what> <command...> — run a search to the end and print the name of
# a file with its output. Loops that prompt must read from this file, not from
# < <(spin ...): there the spinner keeps running and wipes the prompt line.
find_list() {
  local what="$1" f="$WORK_DIR/list"; shift
  spin search "Looking for" "$what" "$@" > "$f"
  printf '%s' "$f"
}

# remove <path...> — rm -rf with a spinner while it runs. Returns rm's status.
remove() { spin compact "Removing" "$1" rm -rf -- "$@"; }

# ask "question?" — y/N prompt from the terminal. Never called in dry-run.
ask() {
  local ans
  if [ ! -e /dev/tty ]; then warn "no TTY; skipping prompt: $1"; return 1; fi
  printf '  %s?%s %s [y/N] ' "$c_ylw" "$c_reset" "$1" > /dev/tty
  read -r ans < /dev/tty || return 1
  [[ "$ans" =~ ^[Yy]$ ]]
}

rm_path() {
  local p="$1" sz
  if [ ! -e "$p" ]; then skip "not present: $p"; return; fi
  sz=$(hkb "$(du_kb "$p")")
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would remove ($sz): $p"; return; fi
  remove "$p" && ok "removed ($sz): $p"
}

run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] \$ $*"; return 0; fi
  printf '  %s$ %s%s\n' "$c_dim" "$*" "$c_reset"
  "$@"
}

# run_quiet <command...> — run_cmd for commands that say nothing until they are
# done: a spinner while they run, then their output.
run_quiet() {
  if [ "$DRY_RUN" -eq 1 ] || [ "$LIVE" -eq 0 ]; then run_cmd "$@"; return; fi
  local out rc
  printf '  %s$ %s%s\n' "$c_dim" "$*" "$c_reset"
  out=$(spin compact "Running" "$*" "$@" 2>&1); rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  return "$rc"
}

# ---------- project build artifacts (shared by several categories) ----------
# scan_* functions run in a subshell ($(...)), so anything computed once and
# reused later is cached in files under WORK_DIR rather than in variables.
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/mac-cleaner.XXXXXX") || exit 1
PICKER_ON=0
_cleanup() {
  local j; j=$(jobs -p)
  # shellcheck disable=SC2086
  [ -n "$j" ] && kill $j 2>/dev/null
  [ -t 1 ] && printf '\e[?25h'
  [ "$PICKER_ON" -eq 1 ] && printf '\e[?25h\e[?1049l' > /dev/tty   # restore screen
  rm -rf "$WORK_DIR"
}
trap _cleanup EXIT

_open_files() { lsof -w -n -P -u "$(id -u)" -Fn 2>/dev/null | sed -n 's/^n//p'; }
# Paths of all files this user's processes have open, listed once per run.
# in_use <dir> is true if any of them is <dir> itself (e.g. a shell's working
# directory) or inside it.
in_use() {
  local f="$WORK_DIR/openfiles" tmp
  if [ ! -f "$f" ]; then
    # Scans run in parallel, so publish the list only once it is complete.
    tmp=$(mktemp "$f.XXXXXX") || return 0
    spin search "Checking" "open files" _open_files > "$tmp"
    mv "$tmp" "$f"
  fi
  D="$1" awk '{ d = ENVIRON["D"] } $0 == d || index($0, d "/") == 1 { found = 1; exit } END { exit !found }' "$f"
}

PROJECT_ROOTS_RAW="${MAC_CLEANER_PROJECT_ROOTS:-$HOME/workspace:$HOME/orca/workspaces:$HOME/dev}"
RUST_STALE_DAYS="${MAC_CLEANER_RUST_STALE_DAYS:-14}"
JS_STALE_DAYS="${MAC_CLEANER_JS_STALE_DAYS:-30}"
# Cargo writes this exact signature into target/CACHEDIR.TAG (cachedir spec).
CARGO_TAG_SIG="Signature: 8a477f597d28d172789f06886806bc55"

project_roots() {
  local IFS=: r
  for r in $PROJECT_ROOTS_RAW; do [ -d "$r" ] && printf '%s\n' "$r"; done
}

# True if <dir> contains anything (build artifacts and .git excluded) modified
# within <days> days.
_src_recent() {
  [ -n "$(find "$1" -maxdepth 4 \
      \( -name node_modules -o -name target -o -name .next -o -name .turbo \
         -o -name .git -o -name .lake -o -name .venv \
         -o -name 'target-*' -o -name '*-target' \) -prune \
      -o -mtime -"$2" -print 2>/dev/null | head -1)" ]
}

# True if the git index of the repo containing <dir> changed within <days>
# (checkout / commit / add). Works for linked worktrees too.
_git_recent() {
  local idx
  idx=$(git -C "$1" rev-parse --path-format=absolute --git-path index 2>/dev/null) || return 1
  [ -f "$idx" ] && [ -n "$(find "$idx" -mtime -"$2" -print 2>/dev/null)" ]
}

# True if cargo wrote anything into <target dir> within <days>. Only files
# count: merely opening a folder in Finder updates directory mtimes.
_cargo_recent() {
  [ -n "$(find "$1" -maxdepth 5 -type f ! -name .DS_Store -mtime -"$2" -print 2>/dev/null | head -1)" ]
}

# Classify build-artifact dirs under the project roots, once per run.
# Output lines: <kind>\t<state>\t<path>
#   kind  = rust | js | lean
#   state = stale | recent
# Only dirs that can be positively identified are listed:
#   rust — target/ with cargo's CACHEDIR.TAG signature, or a dir of any other
#          name that cargo created (CARGO_TARGET_DIR / --target-dir)
#   js   — node_modules/.next/.turbo next to a package.json
#   lean — .lake/packages/<pkg>/.lake/build (restorable: lake exe cache get)
artifacts() {
  local out="$WORK_DIR/artifacts" f="$WORK_DIR/artifacts.tmp" p base parent state
  # Scans run in parallel: the first caller computes, the others wait.
  if [ ! -f "$out" ] && ! mkdir "$WORK_DIR/artifacts.lock" 2>/dev/null; then
    while [ ! -f "$out" ]; do sleep 0.2; done
  fi
  if [ ! -f "$out" ]; then
    local roots=() r
    while IFS= read -r r; do roots[${#roots[@]}]="$r"; done < <(project_roots)
    : > "$f"
    if [ "${#roots[@]}" -gt 0 ]; then
      while IFS= read -r p; do
        base=$(basename "$p"); parent=$(dirname "$p")
        case "$base" in
          target)
            grep -qs "$CARGO_TAG_SIG" "$p/CACHEDIR.TAG" || continue
            # recent = built recently, or crate sources edited recently
            if _cargo_recent "$p" "$RUST_STALE_DAYS" \
               || _src_recent "$parent" "$RUST_STALE_DAYS"; then state=recent; else state=stale; fi
            printf 'rust\t%s\t%s\n' "$state" "$p" >> "$f" ;;
          CACHEDIR.TAG)
            # Many tools share the signature line, so require cargo's own marks.
            # Such dirs are side builds: judge them by their last build alone.
            grep -qs "created by cargo" "$p" && [ -f "$parent/.rustc_info.json" ] || continue
            if _cargo_recent "$parent" "$RUST_STALE_DAYS"; then state=recent; else state=stale; fi
            printf 'rust\t%s\t%s\n' "$state" "$parent" >> "$f" ;;
          node_modules|.next|.turbo)
            [ -f "$parent/package.json" ] || continue
            # node_modules is not touched by normal use, so judge by the project
            if _src_recent "$parent" "$JS_STALE_DAYS" || _git_recent "$parent" "$JS_STALE_DAYS"; then
              state=recent; else state=stale; fi
            printf 'js\t%s\t%s\n' "$state" "$p" >> "$f" ;;
          build)
            case "$p" in */.lake/packages/*/.lake/build) printf 'lean\trecent\t%s\n' "$p" >> "$f" ;; esac ;;
        esac
      done < <(find "${roots[@]}" -maxdepth 8 \
                 \( -name .git -o -name Library -o -name .fingerprint -o -name incremental \) -prune \
                 -o -type f -name CACHEDIR.TAG -print \
                 -o -type d \( -name target -o -name node_modules -o -name .next \
                               -o -name .turbo -o -name build \) -prune -print 2>/dev/null)
    fi
    mv "$f" "$out"
  fi
  cat "$out"
}

# artifact_paths <kind> <state>  — one path per line
artifact_paths() { artifacts | awk -F'\t' -v k="$1" -v s="$2" '$1==k && $2==s {print $3}'; }

# Sum du of paths read from stdin.
du_kb_lines() {
  local total=0 p
  while IFS= read -r p; do total=$(( total + $(du_kb "$p") )); done
  echo "$total"
}

# Pretty path: $HOME -> ~
tilde() {
  case "$1" in "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;; *) printf '%s' "$1" ;; esac
}

# ask_rm <path> <label> [hint] — Level-3 style per-item removal.
ask_rm() {
  local p="$1" label="$2" hint="${3:-}" sz
  sz=$(hkb "$(du_kb "$p")")
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] candidate ($sz): $label"
  elif ask "Remove $c_bold$label$c_reset ($sz)?${hint:+ $hint}"; then
    remove "$p" && ok "removed ($sz): $label"
  else
    skip "kept: $label"
  fi
}

# ================================================================
# Category registry (bash-3.2 friendly: parallel arrays)
#   key    -> functions scan_<key> / run_<key>
#   level  -> 1 safe / 2 moderate / 3 aggressive (per-item confirm)
#   count  -> 1 if the scanned size counts toward "potential reclaim"
# ================================================================
CAT_KEYS=(); CAT_LEVELS=(); CAT_NAMES=(); CAT_DESCS=(); CAT_COUNT=(); CAT_SIZES=()

add_cat() { # <key> <level> <count-in-total> <name> <desc>
  CAT_KEYS[${#CAT_KEYS[@]}]="$1"
  CAT_LEVELS[${#CAT_LEVELS[@]}]="$2"
  CAT_COUNT[${#CAT_COUNT[@]}]="$3"
  CAT_NAMES[${#CAT_NAMES[@]}]="$4"
  CAT_DESCS[${#CAT_DESCS[@]}]="$5"
  CAT_SIZES[${#CAT_SIZES[@]}]=0
}

# ---------------- Level 1 — safe (regenerable caches) ----------------

add_cat uv 1 1 "uv cache" "Python package cache; re-fetched by uv on demand"
scan_uv() { du_kb "$HOME/.cache/uv"; }
run_uv() {
  if have uv; then run_quiet uv cache clean
  else rm_path "$HOME/.cache/uv"; fi
}

add_cat npm 1 1 "npm cache" "restored automatically on next npm install"
scan_npm() { du_kb "$HOME/.npm"; }
run_npm() {
  if have npm; then run_quiet npm cache clean --force
  else rm_path "$HOME/.npm/_cacache"; fi
}

add_cat bun 1 1 "bun install cache" "restored automatically on next bun install"
scan_bun() { du_kb "$HOME/.bun/install/cache"; }
run_bun() {
  if have bun; then run_quiet bun pm cache rm
  else rm_path "$HOME/.bun/install/cache"; fi
}

add_cat pnpm 1 1 "pnpm store + metadata" "metadata cache; prunes unreferenced packages from the store"
PNPM_META="$HOME/Library/Caches/pnpm"
scan_pnpm() {
  if have pnpm; then du_kb "$PNPM_META" "$(pnpm store path 2>/dev/null)"
  else du_kb "$PNPM_META"; fi
}
run_pnpm() {
  rm_path "$PNPM_META"
  if have pnpm; then run_quiet pnpm store prune; return; fi
  # Never rm the store itself: with a global virtual store, node_modules
  # symlink into <store>/links, so deleting it would break live projects.
  local store="$HOME/Library/pnpm/store"
  [ -d "$store" ] && skip "pnpm not on PATH — store kept ($(hkb "$(du_kb "$store")")); run 'pnpm store prune' in a project shell"
}

add_cat pip 1 1 "pip cache" "wheel/http cache; re-fetched on next pip install"
_pip_bin() { have pip3 && echo pip3 || { have pip && echo pip; }; }
scan_pip() {
  local pip; pip=$(_pip_bin) || { echo 0; return; }
  du_kb "$($pip cache dir 2>/dev/null)"
}
run_pip() {
  local pip; pip=$(_pip_bin) || { skip "pip not installed"; return; }
  run_quiet "$pip" cache purge
}

add_cat cargo 1 1 "cargo registry cache" "crate sources/downloads; re-fetched by cargo"
scan_cargo() { du_kb "$HOME/.cargo/registry/cache" "$HOME/.cargo/registry/src"; }
run_cargo() {
  rm_path "$HOME/.cargo/registry/cache"
  rm_path "$HOME/.cargo/registry/src"
}

add_cat brew 1 1 "Homebrew cache" "downloads + old versions (brew cleanup -s --prune=all)"
scan_brew() {
  have brew || { echo 0; return; }
  du_kb "$(brew --cache 2>/dev/null)"
}
run_brew() {
  have brew || { skip "brew not installed"; return; }
  run_cmd brew cleanup -s --prune=all
}

add_cat xcode 1 1 "Xcode DerivedData" "build intermediates; regenerated on next build"
scan_xcode() { du_kb "$HOME/Library/Developer/Xcode/DerivedData"; }
run_xcode() { rm_path "$HOME/Library/Developer/Xcode/DerivedData"; }

add_cat misccache 1 1 "misc tool caches (~/.cache)" "torch / prisma / tldr / node — all regenerable"
MISC_CACHE_PATHS=("$HOME/.cache/torch" "$HOME/.cache/prisma" "$HOME/.cache/tldr" "$HOME/.cache/node")
scan_misccache() { du_kb "${MISC_CACHE_PATHS[@]}"; }
run_misccache() { local p; for p in "${MISC_CACHE_PATHS[@]}"; do rm_path "$p"; done; }

add_cat vivaldi 1 1 "Vivaldi cache" "web cache only, not the profile; skipped while Vivaldi is running"
VIVALDI_CACHE="$HOME/Library/Caches/Vivaldi"
scan_vivaldi() { du_kb "$VIVALDI_CACHE"; }
run_vivaldi() {
  if pgrep -xq "Vivaldi"; then skip "Vivaldi is running — quit it first"; return; fi
  rm_path "$VIVALDI_CACHE"
}

add_cat chromejunk 1 1 "headless Chrome leftovers" "code_sign_clone + >1 day old rust-headless-chrome profiles (in-use ones kept)"
USER_TMP=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null); USER_TMP="${USER_TMP%/}"
[ -n "$USER_TMP" ] || USER_TMP="${TMPDIR%/}"
# Chrome APFS-clones its own bundle here on every launch and removes it on a
# clean exit; crashed/killed (e.g. headless test) instances leave them behind.
# Clones share blocks, so `du` vastly overstates them (TB-scale) — the scanned
# size below only counts the profiles.
CHROME_CLONE_DIR="${USER_TMP%/T}/X/com.google.Chrome.code_sign_clone"
_chrome_running() { pgrep -xq "Google Chrome"; }
_stale_headless_profiles() {
  local p cmds
  cmds=$(ps -x -U "$(id -u)" -ww -o command= 2>/dev/null)
  while IFS= read -r p; do
    case "$cmds" in *"$p"*) continue ;; esac   # in use by a running process
    printf '%s\n' "$p"
  done < <(find "$USER_TMP" -maxdepth 1 -type d -name 'rust-headless-chrome-profile*' -mtime +0 2>/dev/null)
}
scan_chromejunk() { _stale_headless_profiles | du_kb_lines; }
_rm_chrome_clones() {
  [ -d "$CHROME_CLONE_DIR" ] || return 0
  if _chrome_running; then
    skip "Chrome is running — keeping code_sign_clone (quit Chrome, or run Level 2 to stop orphans)"
    return 0
  fi
  local n; n=$(find "$CHROME_CLONE_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would remove $n Chrome code_sign_clone dir(s)"; return; fi
  remove "$CHROME_CLONE_DIR" && ok "removed $n Chrome code_sign_clone dir(s)"
}
run_chromejunk() {
  local p found=0
  while IFS= read -r p; do found=1; rm_path "$p"; done < <(_stale_headless_profiles)
  [ "$found" -eq 0 ] && skip "no stale headless Chrome profiles"
  _rm_chrome_clones
}

# ---------------- Level 2 — moderate ----------------

add_cat docker 2 1 "Docker / OrbStack" "unused images + build cache (named volumes are KEPT)"
scan_docker() {
  have docker || { echo 0; return; }
  docker info >/dev/null 2>&1 || { echo 0; return; }
  # Sum the RECLAIMABLE column of `docker system df` (SI units -> KiB).
  # Volumes are excluded because run_docker never prunes them.
  docker system df --format $'{{.Type}}\t{{.Reclaimable}}' 2>/dev/null | awk -F'\t' '
    $1 == "Local Volumes" { next }
    { split($2, a, " "); v=a[1]
      if      (v ~ /TB$/) { sub(/TB$/,"",v); s += v*1e12 }
      else if (v ~ /GB$/) { sub(/GB$/,"",v); s += v*1e9  }
      else if (v ~ /MB$/) { sub(/MB$/,"",v); s += v*1e6  }
      else if (v ~ /kB$/) { sub(/kB$/,"",v); s += v*1e3  }
      else if (v ~ /B$/)  { sub(/B$/,"",v);  s += v      }
    } END { printf "%d", s/1024 }'
}
run_docker() {
  if ! have docker || ! docker info >/dev/null 2>&1; then
    skip "docker daemon not available (start OrbStack/Docker first)"; return
  fi
  docker system df 2>/dev/null | sed 's/^/  /'
  run_quiet docker buildx prune -af
  run_quiet docker system prune -af   # no --volumes: named data volumes survive
  say "  ${c_dim}note: OrbStack shrinks its disk image in the background;${c_reset}"
  say "  ${c_dim}      freed space may take a few minutes to show up in Finder.${c_reset}"
}

add_cat nix 2 1 "Nix store GC + optimise" "unreachable paths now (upper bound); always runs last"
# Sum of NAR sizes (KiB) of store paths on stdin. An upper bound: optimise
# hardlinks and filesystem compression make the on-disk size smaller.
_nix_size_kb() { xargs nix-store -q --size 2>/dev/null | awk '{s+=$1} END{printf "%d", s/1024}'; }
scan_nix() {
  have nix-store || { echo 0; return; }
  nix-store --gc --print-dead 2>/dev/null | _nix_size_kb
}
run_nix() {
  if ! have nix; then skip "nix not installed"; return; fi
  run_cmd nix store gc
  say "  ${c_dim}note: 'nix store optimise' hardlinks duplicate files — can take minutes.${c_reset}"
  run_cmd nix store optimise
  rm_path "$HOME/.cache/nix"
}

add_cat go 2 1 "Go build/module cache" "restored on next go build / go mod download"
scan_go() {
  have go || { echo 0; return; }
  du_kb "$(go env GOCACHE 2>/dev/null)" "$(go env GOMODCACHE 2>/dev/null)"
}
run_go() {
  have go || { skip "go not installed"; return; }
  run_quiet go clean -cache -modcache
}

add_cat ruststale 2 1 "Rust builds (stale)" "target/ and custom-named cargo dirs not built/edited for ${RUST_STALE_DAYS}d+; rebuilt by cargo build"
scan_ruststale() { artifact_paths rust stale | du_kb_lines; }
run_ruststale() {
  local p found=0
  STEP=0; STEPS=$(artifact_paths rust stale | grep -c .)
  while IFS= read -r p; do
    found=1; STEP=$(( STEP + 1 ))
    if in_use "$p"; then skip "in use: $(tilde "$p")"; else rm_path "$p"; fi
  done < <(artifact_paths rust stale)
  STEPS=0
  [ "$found" -eq 0 ] && skip "no stale cargo build dirs under project roots"
}

add_cat jsstale 2 1 "JS build artifacts (stale)" "node_modules/.next/.turbo of projects idle ${JS_STALE_DAYS}d+; restored by install/build"
scan_jsstale() { artifact_paths js stale | du_kb_lines; }
run_jsstale() {
  local p found=0
  STEP=0; STEPS=$(artifact_paths js stale | grep -c .)
  while IFS= read -r p; do found=1; STEP=$(( STEP + 1 )); rm_path "$p"; done < <(artifact_paths js stale)
  STEPS=0
  [ "$found" -eq 0 ] && skip "no idle JS projects with artifacts under project roots"
}

add_cat chromeorphans 2 1 "orphaned headless Chrome" "stops headless Chrome whose parent died (PPID 1), then removes its profile"
# Strict match: our user, PPID 1, Chrome main binary, remote-debugging, and a
# rust-headless-chrome temp profile. A normal browser never matches.
_orphan_chrome() { # prints: <pid>\t<user-data-dir>
  ps -x -U "$(id -u)" -ww -o pid=,ppid=,command= 2>/dev/null | awk '
    $2 == 1 && index($0, "/Google Chrome.app/Contents/MacOS/Google Chrome ") \
      && index($0, "--remote-debugging-port") && index($0, "rust-headless-chrome-profile") {
      dir = ""
      if (match($0, /--user-data-dir=[^ ]+/)) dir = substr($0, RSTART + 16, RLENGTH - 16)
      printf "%s\t%s\n", $1, dir
    }'
}
scan_chromeorphans() { _orphan_chrome | cut -f2 | grep . | du_kb_lines; }
run_chromeorphans() {
  local list pids n i
  list=$(_orphan_chrome)
  if [ -z "$list" ]; then skip "no orphaned headless Chrome"; _rm_chrome_clones; return; fi
  pids=$(printf '%s\n' "$list" | cut -f1 | tr '\n' ' ')
  n=$(printf '%s\n' "$list" | wc -l | tr -d ' ')
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] would stop $n orphaned headless Chrome: $pids"
  else
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null
    i=0; while [ "$i" -lt 10 ] && [ -n "$(_orphan_chrome)" ]; do sleep 0.5; i=$(( i + 1 )); done
    # Escalate only for the same PIDs that are still orphaned Chrome.
    local left; left=$(_orphan_chrome | cut -f1 | tr '\n' ' ')
    # shellcheck disable=SC2086
    [ -n "$left" ] && kill -KILL $left 2>/dev/null
    ok "stopped $n orphaned headless Chrome"
  fi
  local d
  while IFS= read -r d; do
    [ -n "$d" ] && case "$d" in "$USER_TMP"/rust-headless-chrome-profile*) rm_path "$d" ;; esac
  done < <(printf '%s\n' "$list" | cut -f2)
  _rm_chrome_clones
}

# ---------------- Level 3 — aggressive (item-by-item) ----------------

add_cat nixgens 3 0 "Nix old generations + direnv" "pick what to keep (default: newest only; sudo); size = upper bound"
# `nix store gc` alone never drops generations, and every old generation pins
# its whole closure. Plain nix-env is used rather than nh because nh cannot
# keep an arbitrary selection of generations.
NIX_STATE="${MAC_CLEANER_NIX_STATE:-/nix/var/nix}"

_nix_young() { # <symlink> — true if the link itself is within --keep-days
  [ "$NIX_KEEP_DAYS" -gt 0 ] && [ -n "$(find "$1" -maxdepth 0 -mtime -"$NIX_KEEP_DAYS" 2>/dev/null)" ]
}
# prints: <profile>\t<number>\t<date>\t<current 0|1>\t<keep by default 0|1>
_nix_gens() {
  local dir prof cur l n rank iscur keep
  for dir in "$NIX_STATE/profiles" "$NIX_STATE/profiles/per-user"/* "$HOME/.local/state/nix/profiles"; do
    for prof in "$dir"/*; do
      [ -L "$prof" ] || continue
      cur=$(basename "$(readlink "$prof")")
      case "$cur" in "$(basename "$prof")"-[0-9]*-link) ;; *) continue ;; esac
      rank=0
      while IFS= read -r n; do
        rank=$(( rank + 1 )); l="$prof-$n-link"; iscur=0; keep=0
        [ "$(basename "$l")" = "$cur" ] && { iscur=1; keep=1; }
        if [ "$rank" -le "$NIX_KEEP" ] || _nix_young "$l"; then keep=1; fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$prof" "$n" \
          "$(/usr/bin/stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$l")" "$iscur" "$keep"
      done < <(for l in "$prof"-*-link; do n="${l#"$prof"-}"; printf '%s\n' "${n%-link}"; done \
                 | grep -E '^[0-9]+$' | sort -rn)
    done
  done
}
_nix_old_direnv() { # prints the links direnv registered as GC roots
  local l t
  for l in "$NIX_STATE"/gcroots/auto/*; do
    t=$(readlink "$l") || continue
    case "$t" in
      */.direnv/*|*/direnv/layouts/*) [ -L "$t" ] && ! _nix_young "$t" && printf '%s\n' "$t" ;;
    esac
  done
}
_nix_closure() { # <file with store paths>
  local p
  sort -u "$1" | while IFS= read -r p; do [ -e "$p" ] && printf '%s\n' "$p"; done \
    | xargs nix-store -qR 2>/dev/null | LC_ALL=C sort -u
}
scan_nixgens() {
  have nix-store || { echo 0; return; }
  local w="$WORK_DIR/nixgens"
  { _nix_gens | awk -F'\t' '$5 == 0 {print $1 "-" $2 "-link"}'; _nix_old_direnv; } > "$w.drop"
  [ -s "$w.drop" ] || { echo 0; return; }
  # Split GC roots into dropped/kept, then size what only the dropped ones pin.
  # Some Nix versions print the root name in double quotes.
  nix-store --gc --print-roots 2>/dev/null | awk -F' -> ' -v d="$w.drop" -v D="$w.d" -v K="$w.k" '
    BEGIN { while ((getline x < d) > 0) drop[x] = 1; printf "" > D; printf "" > K }
    NF >= 2 { gsub(/^"|"$/, "", $1); split($NF, a, "/"); f = ($1 in drop) ? D : K
              print "/nix/store/" a[4] > f }'
  _nix_closure "$w.k" > "$w.kept"
  [ -s "$w.kept" ] || { echo 0; return; }
  _nix_closure "$w.d" | LC_ALL=C comm -23 - "$w.kept" | _nix_size_kb
}

# Per-user profiles are all named "profile", so label them by owner.
_prof_label() { # <profile path>
  local name; name=$(basename "$1")
  case "$1" in
    "$HOME"/*) printf 'user %s' "$name" ;;
    */profiles/per-user/*) printf '%s %s' "$(basename "$(dirname "$1")")" "$name" ;;
    *) printf '%s' "$name" ;;
  esac
}

# Checkbox picker over the G_* arrays. A check mark means "keep". The current
# generation is locked on. Returns 1 if cancelled.
G_PROF=(); G_NUM=(); G_DATE=(); G_CUR=(); G_KEEP=()
_pick_generations() {
  local n=${#G_NUM[@]} pos=0 top=0 rows view i k rest mark ptr note del
  PICKER_ON=1
  printf '\e[?1049h\e[?25l' > /dev/tty
  while :; do
    rows=$(stty size < /dev/tty 2>/dev/null | cut -d' ' -f1)
    [ "${rows:-0}" -gt 0 ] || rows=24
    view=$(( rows - 8 )); [ "$view" -lt 1 ] && view=1
    [ "$pos" -lt "$top" ] && top=$pos
    [ "$pos" -ge $(( top + view )) ] && top=$(( pos - view + 1 ))
    del=0; i=0
    while [ "$i" -lt "$n" ]; do [ "${G_KEEP[$i]}" -eq 0 ] && del=$(( del + 1 )); i=$(( i + 1 )); done
    {
      printf '\e[H\e[J  %sWhich Nix generations should be kept?%s\n' "$c_bold" "$c_reset"
      printf '  %schecked = keep, unchecked = delete%s\n\n' "$c_dim" "$c_reset"
      i=$top
      while [ "$i" -lt "$n" ] && [ "$i" -lt $(( top + view )) ]; do
        if [ "${G_KEEP[$i]}" -eq 1 ]; then mark="${c_grn}[✔]${c_reset}"; else mark="[ ]"; fi
        ptr=" "; [ "$i" -eq "$pos" ] && ptr="${c_cyn}❯${c_reset}"
        note=; [ "${G_CUR[$i]}" -eq 1 ] && note="  ${c_dim}(current, always kept)${c_reset}"
        printf '  %s %s %-14s #%-5s %s%s\n' "$ptr" "$mark" "$(_prof_label "${G_PROF[$i]}")" \
          "${G_NUM[$i]}" "${G_DATE[$i]}" "$note"
        i=$(( i + 1 ))
      done
      printf '\n  keep %s%s%s / delete %s%s%s   (row %s of %s)\n' "$c_grn" $(( n - del )) "$c_reset" \
        "$c_red" "$del" "$c_reset" $(( pos + 1 )) "$n"
      printf '  %s↑↓ move   space toggle   t keep up to here   l latest only   a keep all%s\n' "$c_dim" "$c_reset"
      printf '  %senter continue   q cancel%s' "$c_dim" "$c_reset"
    } > /dev/tty
    IFS= read -rsn1 k < /dev/tty || k=q
    if [ "$k" = $'\e' ]; then
      rest=; IFS= read -rsn2 -t 1 rest < /dev/tty
      case "$rest" in '[A'|OA) k=k ;; '[B'|OB) k=j ;; '') k=q ;; *) k=x ;; esac
    fi
    case "$k" in
      k) [ "$pos" -gt 0 ] && pos=$(( pos - 1 )) ;;
      j) [ "$pos" -lt $(( n - 1 )) ] && pos=$(( pos + 1 )) ;;
      ' ') [ "${G_CUR[$pos]}" -eq 0 ] && G_KEEP[$pos]=$(( 1 - G_KEEP[pos] )) ;;
      a) i=0; while [ "$i" -lt "$n" ]; do G_KEEP[$i]=1; i=$(( i + 1 )); done ;;
      l) i=0
         while [ "$i" -lt "$n" ]; do
           # rows are newest first within each profile
           if [ "$i" -eq 0 ] || [ "${G_PROF[$i]}" != "${G_PROF[$(( i - 1 ))]}" ]; then G_KEEP[$i]=1
           else G_KEEP[$i]=${G_CUR[$i]}; fi
           i=$(( i + 1 ))
         done ;;
      t) i=0
         while [ "$i" -lt "$n" ]; do
           if [ "${G_PROF[$i]}" = "${G_PROF[$pos]}" ]; then
             if [ "$i" -le "$pos" ]; then G_KEEP[$i]=1; else G_KEEP[$i]=${G_CUR[$i]}; fi
           fi
           i=$(( i + 1 ))
         done ;;
      '') break ;;
      q) break ;;
    esac
  done
  printf '\e[?25h\e[?1049l' > /dev/tty
  PICKER_ON=0
  [ "$k" != q ]
}
_g_selected() { # <profile> <keep 0|1> — generation numbers on one line
  local i=0
  while [ "$i" -lt "${#G_NUM[@]}" ]; do
    [ "${G_PROF[$i]}" = "$1" ] && [ "${G_KEEP[$i]}" -eq "$2" ] && printf '%s ' "${G_NUM[$i]}"
    i=$(( i + 1 ))
  done
}
run_nixgens() {
  have nix-env || { skip "nix not installed"; return; }
  local p n d c k old=0 del=0 i profs nums pre envs
  G_PROF=(); G_NUM=(); G_DATE=(); G_CUR=(); G_KEEP=()
  while IFS=$'\t' read -r p n d c k; do
    i=${#G_NUM[@]}
    G_PROF[$i]=$p; G_NUM[$i]=$n; G_DATE[$i]=$d; G_CUR[$i]=$c; G_KEEP[$i]=$k
    [ "$c" -eq 0 ] && old=1
  done < <(_nix_gens)

  if [ "$old" -eq 0 ]; then
    skip "no old Nix generations"
  elif [ "$DRY_RUN" -eq 0 ] && ! { : < /dev/tty; } 2>/dev/null; then
    skip "no TTY; generations kept"
  elif [ "$DRY_RUN" -eq 0 ] && ! _pick_generations; then
    skip "cancelled; generations kept"
  else
    profs=$(printf '%s\n' "${G_PROF[@]}" | sort -u)
    while IFS= read -r p; do
      nums=$(_g_selected "$p" 0)
      say "  $(tilde "$p"): keep $(_g_selected "$p" 1)/ delete ${nums:-none}"
      [ -n "$nums" ] && del=1
    done <<< "$profs"
    if [ "$del" -eq 1 ]; then
      if [ "$DRY_RUN" -eq 1 ]; then
        warn "[dry-run] would let you adjust this selection, then delete"
      elif ask "Delete these generations? You can no longer roll back to them (asks for sudo)"; then
        while IFS= read -r p; do
          nums=$(_g_selected "$p" 0); [ -n "$nums" ] || continue
          pre=sudo; [ -w "$(dirname "$p")" ] && pre=
          # shellcheck disable=SC2086
          run_cmd $pre "$(command -v nix-env)" --profile "$p" --delete-generations $nums < /dev/tty \
            || warn "failed; generations of $(tilde "$p") may remain"
        done <<< "$profs"
      else
        skip "generations kept"
      fi
    fi
  fi

  envs=$(_nix_old_direnv)
  if [ -z "$envs" ]; then skip "no direnv GC roots"; return; fi
  n=$(printf '%s\n' "$envs" | wc -l | tr -d ' ')
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] would release $n direnv GC roots"
  elif ask "Release $n direnv GC roots? (rebuilt when you next enter those projects)"; then
    while IFS= read -r p; do [ -L "$p" ] && rm -f -- "$p"; done <<< "$envs"
    ok "released $n direnv GC roots"
  else
    skip "direnv GC roots kept"
  fi
}

add_cat hf 3 1 "Hugging Face models" "asks per model; re-downloaded from the Hub on next use"
HF_HUB="$HOME/.cache/huggingface/hub"
scan_hf() { du_kb "$HF_HUB"; }
# Newer huggingface_hub versions keep file contents in <hub>/blobs/<xx>/<hash>,
# shared by all repos, with symlinks from each repo. Lists what <dir...> uses.
_hf_shared_refs() {
  [ $# -gt 0 ] || return 0
  find "$@" -type l -exec readlink {} \; 2>/dev/null \
    | sed -nE 's#^.*blobs/([0-9a-f]{2}/[^/]+)$#\1#p' | LC_ALL=C sort -u
}
_hf_own_blobs() { # <repo dir> — shared blobs that no other cached repo uses
  local d others=()
  for d in "$HF_HUB"/*--*; do
    [ -d "$d" ] && [ "$d" != "$1" ] && others[${#others[@]}]="$d"
  done
  _hf_shared_refs ${others[@]+"${others[@]}"} > "$WORK_DIR/hf.others"
  _hf_shared_refs "$1" | LC_ALL=C comm -23 - "$WORK_DIR/hf.others" | while IFS= read -r d; do
    [ -f "$HF_HUB/blobs/$d" ] && printf '%s\n' "$HF_HUB/blobs/$d"
  done
}
run_hf() {
  [ -d "$HF_HUB" ] || { skip "not present: $HF_HUB"; return; }
  local d b name sz blobs found=0
  for d in "$HF_HUB"/models--*; do
    [ -d "$d" ] || continue
    found=1
    name=$(basename "$d" | sed 's/^models--//; s/--/\//g')
    blobs=$(_hf_own_blobs "$d")
    sz=$(hkb "$(printf '%s\n' "$d" "$blobs" | du_kb_lines)")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] candidate ($sz): $name"
    elif ask "Delete model $c_bold$name$c_reset ($sz)?"; then
      remove "$d" && {
        while IFS= read -r b; do [ -n "$b" ] && rm -f -- "$b"; done <<< "$blobs"
        ok "removed ($sz): $name"
      }
    else
      skip "kept: $name"
    fi
  done
  [ "$found" -eq 0 ] && skip "no cached models"
}

add_cat devenv 3 0 "devenv GC roots (.devenv)" "pins Nix store paths; state/ (e.g. local databases) is always KEPT"
DEVENV_ROOTS_RAW="${MAC_CLEANER_DEVENV_ROOT:-$PROJECT_ROOTS_RAW}"
_devenv_dirs() {
  local IFS=: r
  for r in $DEVENV_ROOTS_RAW; do
    [ -d "$r" ] || continue
    find "$r" -maxdepth 8 \( -name node_modules -o -name .git -o -name target \) -prune \
      -o -type d -name .devenv -prune -print 2>/dev/null
  done
}
# Everything regenerable inside a .devenv: all entries except state/, which
# holds service data such as Postgres clusters, at both the top level and
# inside each profiles/<name>/.
_devenv_disposable() {
  local base e
  for base in "$1" "$1"/profiles/*; do
    [ -d "$base" ] && [ ! -L "$base" ] || continue
    for e in "$base"/* "$base"/.[!.]*; do
      [ -e "$e" ] || [ -L "$e" ] || continue
      case "$(basename "$e")" in state) continue ;; esac
      [ "$e" = "$1/profiles" ] && continue
      printf '%s\n' "$e"
    done
  done
}
scan_devenv() {
  local d
  _devenv_dirs | while IFS= read -r d; do _devenv_disposable "$d"; done | du_kb_lines
}
run_devenv() {
  local d e list sz found=0 dirs
  dirs=$(find_list "devenv environments" _devenv_dirs)
  while IFS= read -r d; do
    list=$(_devenv_disposable "$d")
    [ -n "$list" ] || continue
    found=1
    sz=$(hkb "$(printf '%s\n' "$list" | du_kb_lines)")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] candidate ($sz + pinned store paths): $(tilde "$d")"
    elif ask "Release devenv environment $c_bold$(tilde "$(dirname "$d")")$c_reset? (state/ is kept)"; then
      while IFS= read -r e; do remove "$e"; done <<< "$list"
      ok "released: $(tilde "$d")"
    else
      skip "kept: $(tilde "$d")"
    fi
  done < "$dirs"
  [ "$found" -eq 0 ] && skip "no .devenv dirs under: $DEVENV_ROOTS_RAW"
}

add_cat devicesupport 3 1 "Xcode DeviceSupport" "asks per OS version; copied again when that device is connected"
_device_support() {
  local p
  for p in "$HOME/Library/Developer/Xcode/"*" DeviceSupport"/*; do
    [ -d "$p" ] && printf '%s\n' "$p"
  done
}
scan_devicesupport() { _device_support | du_kb_lines; }
run_devicesupport() {
  local p found=0
  while IFS= read -r p; do
    found=1; ask_rm "$p" "$(basename "$(dirname "$p")")/$(basename "$p")"
  done < <(_device_support)
  [ "$found" -eq 0 ] && skip "no DeviceSupport files"
}

add_cat playwright 3 1 "Playwright browsers" "asks per build; restore with 'npx playwright install'"
_playwright_builds() {
  local p
  for p in "$HOME/Library/Caches/ms-playwright/"*-[0-9]*; do
    [ -d "$p" ] && printf '%s\n' "$p"
  done
}
scan_playwright() { _playwright_builds | du_kb_lines; }
run_playwright() {
  local p found=0
  while IFS= read -r p; do found=1; ask_rm "$p" "$(basename "$p")"; done < <(_playwright_builds)
  [ "$found" -eq 0 ] && skip "no Playwright browsers"
}

add_cat appcache 3 1 "App caches" "asks per app (100 MiB+); rebuilt by the app; running apps are skipped"
APPCACHE_MIN_KB=102400
# prints: <kib>\t<label>\t<path>; one app can have several paths.
_app_caches() {
  local f="$WORK_DIR/appcaches" sup="$HOME/Library/Application Support" p app
  if [ ! -f "$f" ]; then
    {
      for p in "$HOME/Library/Caches"/*; do
        [ -d "$p" ] && [ ! -L "$p" ] || continue
        # Apple's own caches, and ones that have their own category.
        case "$(basename "$p")" in
          com.apple.*|pnpm|Vivaldi|ms-playwright|Homebrew|pip|go-build) continue ;;
        esac
        printf '%s\t%s\t%s\n' "$(du_kb "$p")" "Caches/$(basename "$p")" "$p"
      done
      # Chromium/Electron caches. Exact names only: neighbours such as
      # IndexedDB and Local Storage hold real data.
      find "$sup" -maxdepth 5 -type d \( -name Cache -o -name 'Code Cache' -o -name GPUCache \
          -o -name CachedData -o -name Cache.noindex -o -path '*/Service Worker/CacheStorage' \) \
          -prune -print 2>/dev/null | while IFS= read -r p; do
        # Require a Chromium profile/app dir next to it, to avoid lookalikes.
        case "$p" in
          */CacheStorage) ;;
          *) [ -e "$(dirname "$p")/Preferences" ] || [ -e "$(dirname "$p")/Local Storage" ] || continue ;;
        esac
        app="${p#"$sup"/}"; app="${app%%/*}"
        printf '%s\t%s\t%s\n' "$(du_kb "$p")" "$app" "$p"
      done
    } | awk -F'\t' -v min="$APPCACHE_MIN_KB" '
        { line[NR] = $0; app[NR] = $2; sum[$2] += $1 }
        END { for (i = 1; i <= NR; i++) if (sum[app[i]] >= min) print line[i] }' > "$f"
  fi
  cat "$f"
}
scan_appcache() { _app_caches | awk -F'\t' '{s+=$1} END{print s+0}'; }
run_appcache() {
  local app paths p sz found=0 busy
  rm -f "$WORK_DIR/openfiles"   # apps may have been quit since the last check
  while IFS= read -r app; do
    [ -n "$app" ] || continue
    found=1; busy=0
    paths=$(_app_caches | awk -F'\t' -v a="$app" '$2 == a {print $3}')
    sz=$(hkb "$(_app_caches | awk -F'\t' -v a="$app" '$2 == a {s+=$1} END{print s}')")
    case "$app" in
      Caches/*) in_use "$paths" && busy=1 ;;
      *) in_use "$HOME/Library/Application Support/$app" && busy=1 ;;
    esac
    if [ "$busy" -eq 1 ]; then skip "in use ($sz): $app — quit it first"
    elif [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] candidate ($sz): $app"
    elif ask "Remove cache of $c_bold$app$c_reset ($sz)?"; then
      while IFS= read -r p; do remove "$p"; done <<< "$paths"
      ok "removed ($sz): $app"
    else skip "kept: $app"; fi
  done < <(_app_caches | cut -f2 | sort -u)
  [ "$found" -eq 0 ] && skip "no large app caches"
}

add_cat oldcli 3 1 "Old CLI versions" "asks per version of cursor-agent / claude; the newest and linked ones are kept"
_old_cli_versions() {
  local base v newest links
  links=$(find "$HOME/.local/bin" -maxdepth 1 -type l -exec readlink {} \; 2>/dev/null)
  for base in "$HOME/.local/share/cursor-agent/versions" "$HOME/.local/share/claude/versions"; do
    [ -d "$base" ] || continue
    newest=$(ls -t "$base" | head -1)
    for v in "$base"/*; do
      [ -e "$v" ] && [ "$(basename "$v")" != "$newest" ] || continue
      case "$links" in *"$(basename "$v")"*) continue ;; esac
      printf '%s\n' "$v"
    done
  done
}
scan_oldcli() { _old_cli_versions | du_kb_lines; }
run_oldcli() {
  local p found=0
  while IFS= read -r p; do
    found=1
    if ps -x -ww -o command= 2>/dev/null | grep -qF -- "$p"; then skip "running: $(tilde "$p")"
    else ask_rm "$p" "$(tilde "$p")"; fi
  done < <(_old_cli_versions)
  [ "$found" -eq 0 ] && skip "no old CLI versions"
}

add_cat dockervol 3 0 "Docker unused volumes" "asks per volume; PERMANENT — may hold databases, not regenerable"
_docker_volumes() { # prints: <size>\t<name> of volumes no container uses
  have docker && docker info >/dev/null 2>&1 || return 0
  docker system df -v --format '{{range .Volumes}}{{println .Links .Size .Name}}{{end}}' 2>/dev/null \
    | awk '$1 == "0" {print $2 "\t" $3}'
}
scan_dockervol() {
  _docker_volumes | awk '
    { v = $1 + 0
      if ($1 ~ /TB$/) v *= 1e12; else if ($1 ~ /GB$/) v *= 1e9
      else if ($1 ~ /MB$/) v *= 1e6; else if ($1 ~ /kB$/) v *= 1e3
      s += v } END { printf "%d", s/1024 }'
}
run_dockervol() {
  local sz name found=0
  while IFS=$'\t' read -r sz name; do
    found=1
    if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] candidate ($sz): $name"
    elif ask "PERMANENTLY delete volume $c_bold$name$c_reset and all data in it ($sz)?"; then
      run_cmd docker volume rm "$name" < /dev/null
    else skip "kept: $name"; fi
  done < <(_docker_volumes)
  [ "$found" -eq 0 ] && skip "no unused volumes (or docker not running)"
}

add_cat claudevm 3 1 "Claude Desktop VM bundles" "agent-mode VM images; re-downloaded on next use"
CLAUDE_VM="$HOME/Library/Application Support/Claude/vm_bundles"
scan_claudevm() { du_kb "$CLAUDE_VM"; }
run_claudevm() {
  [ -d "$CLAUDE_VM" ] || { skip "not present: $CLAUDE_VM"; return; }
  local sz; sz=$(hkb "$(du_kb "$CLAUDE_VM")")
  if pgrep -xq "Claude" 2>/dev/null; then
    warn "Claude Desktop is running — quit it first, then re-run this category."
    return
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] candidate ($sz): $CLAUDE_VM"
  elif ask "Delete Claude VM bundles ($sz)? (re-downloaded on next agent-mode use)"; then
    remove "$CLAUDE_VM" && ok "removed ($sz): vm_bundles"
  else
    skip "kept"
  fi
}

add_cat rustrecent 3 1 "Rust builds (recent)" "asks per cargo build dir; active projects pay a full rebuild"
scan_rustrecent() { artifact_paths rust recent | du_kb_lines; }
run_rustrecent() {
  local p found=0
  while IFS= read -r p; do
    found=1
    if in_use "$p"; then skip "in use: $(tilde "$p")"; else ask_rm "$p" "$(tilde "$p")"; fi
  done < <(artifact_paths rust recent)
  [ "$found" -eq 0 ] && skip "no recently used cargo build dirs"
}

add_cat tfproviders 3 1 "Terraform providers" "asks per .terraform/providers; restored by 'terraform init' (state is KEPT)"
_tf_providers() {
  local r
  while IFS= read -r r; do
    # Only the downloaded plugins: .terraform/ itself also holds the backend
    # configuration and the selected workspace.
    find "$r" -maxdepth 10 \( -name node_modules -o -name .git -o -name target \) -prune \
      -o -type d -path '*/.terraform/providers' -prune -print 2>/dev/null
  done < <(project_roots)
}
scan_tfproviders() { _tf_providers | du_kb_lines; }
run_tfproviders() {
  local p found=0 dirs
  dirs=$(find_list "Terraform providers" _tf_providers)
  while IFS= read -r p; do
    found=1
    if in_use "$p"; then skip "in use: $(tilde "$p")"; else ask_rm "$p" "$(tilde "$p")"; fi
  done < "$dirs"
  [ "$found" -eq 0 ] && skip "no Terraform providers under project roots"
}

add_cat orcawt 3 1 "Orca worktrees (merged)" "asks per clean worktree merged into origin's default branch (branch is kept)"
ORCA_ROOT="${MAC_CLEANER_ORCA_ROOT:-$HOME/orca/workspaces}"
# Candidates: linked (non-main) git worktrees, on a branch that is not the
# default branch, with NO uncommitted/untracked changes, and one of
#   - HEAD is an ancestor of origin/<default>  ("merged"), or
#   - GitHub has a merged PR into <default> whose head is exactly HEAD (squash
#     and rebase merges; needs an authenticated gh), or
#   - the upstream branch was deleted on the remote ("upstream gone" — shown so
#     you can judge before saying yes).
# Asks the remote for its default branch and for PRs, but never fetches; run
# `git fetch --prune` first for accuracy.

# _net <cmd...> — run a network command that can neither prompt nor hang.
_net() {
  GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1 SSH_ASKPASS_REQUIRE=force \
    SSH_ASKPASS=/usr/bin/false GIT_ASKPASS=/usr/bin/false \
    perl -e 'alarm shift; exec @ARGV or exit 127' 10 "$@" 2>/dev/null </dev/null
}
# origin/<default> as the remote reports it. refs/remotes/origin/HEAD is only a
# snapshot from clone time, so it is just the offline fallback. Cached per repo.
_origin_default() { # <worktree>
  local key f d
  key=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null | cksum | tr ' ' '-')
  f="$WORK_DIR/default.$key"
  if [ ! -f "$f" ]; then
    d=$(_net git -C "$1" ls-remote --symref origin HEAD | sed -n 's|^ref: refs/heads/\(.*\)[[:space:]]HEAD$|origin/\1|p')
    [ -n "$d" ] || d=$(git -C "$1" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)
    printf '%s\n' "${d:-origin/main}" > "$f"
  fi
  cat "$f"
}
# Number of a merged PR from <branch> into <base> whose head is exactly HEAD.
# The commit must match, so work added after the merge is never overlooked.
_merged_pr() { # <worktree> <branch> <base>
  local head f
  have gh || return 1
  head=$(git -C "$1" rev-parse HEAD 2>/dev/null) || return 1
  f="$WORK_DIR/pr.$head.$(printf '%s %s' "$2" "$3" | cksum | tr ' ' '-')"
  if [ ! -f "$f" ]; then
    (cd "$1" && _net gh pr list --head "$2" --base "$3" --state merged \
      --json number,headRefOid --jq '.[] | "\(.headRefOid) \(.number)"') \
      | awk -v h="$head" '$1 == h { print $2; exit }' > "$f"
  fi
  [ -s "$f" ] && cat "$f"
}
_orca_worktrees() { # prints: <reason>\t<path>
  [ -d "$ORCA_ROOT" ] || return 0
  local w b def reason pr
  for w in "$ORCA_ROOT"/*/*/; do
    w="${w%/}"
    [ -f "$w/.git" ] || continue                       # linked worktree only
    b=$(git -C "$w" branch --show-current 2>/dev/null); [ -n "$b" ] || continue
    [ -z "$(git -C "$w" status --porcelain 2>/dev/null)" ] || continue
    def=$(_origin_default "$w")
    git -C "$w" rev-parse -q --verify "$def" >/dev/null 2>&1 || continue
    [ "$b" = "${def#origin/}" ] && continue
    if git -C "$w" merge-base --is-ancestor HEAD "$def" 2>/dev/null; then
      reason="merged into $def"
    elif pr=$(_merged_pr "$w" "$b" "${def#origin/}"); then
      reason="PR #$pr merged into $def"
    elif [ "$(git -C "$w" for-each-ref --format='%(upstream:track)' "refs/heads/$b" 2>/dev/null)" = "[gone]" ]; then
      reason="upstream gone"
    else
      continue
    fi
    printf '%s\t%s\n' "$reason" "$w"
  done
}
# lsof reports physical paths, so resolve symlinks before comparing.
_wt_in_use() { in_use "$(cd "$1" 2>/dev/null && pwd -P)"; }
scan_orcawt() {
  local reason w
  while IFS=$'\t' read -r reason w; do
    _wt_in_use "$w" || printf '%s\n' "$w"
  done < <(_orca_worktrees) | du_kb_lines
}
# Remove one worktree. Never --force: git refuses if anything changed since the
# scan. Orca only knows worktrees of repos that are registered in it; for the
# others it answers selector_not_found, and git removes them instead.
_rm_worktree() { # <path> <use-orca 0|1>
  local w="$1" t out via="git"
  t=$(tilde "$w")
  if [ "$2" -eq 1 ]; then
    if out=$(spin compact "Removing" "$t" orca worktree rm --worktree "path:$w" 2>&1 </dev/null); then
      ok "removed via orca: $t"; return
    fi
    case "$out" in
      *selector_not_found*) via="git, not registered in Orca" ;;
      *) warn "orca refused: $t"; printf '%s\n' "$out" | sed 's/^/      /'; return 1 ;;
    esac
  fi
  if out=$(spin compact "Removing" "$t" git -C "$w" worktree remove "$w" 2>&1 </dev/null); then
    ok "removed ($via): $t"
  else
    warn "git refused: $t"; printf '%s\n' "$out" | sed 's/^/      /'; return 1
  fi
}
run_orcawt() {
  local reason w sz found=0 removable=0 use_orca=0 list
  have orca && orca status >/dev/null 2>&1 </dev/null && use_orca=1
  list=$(find_list "merged worktrees" _orca_worktrees)
  rm -f "$WORK_DIR/openfiles"   # sessions may have started or ended since the scan
  while IFS=$'\t' read -r reason w; do
    found=1
    if _wt_in_use "$w"; then
      skip "in use ($reason): $(tilde "$w") — close its terminals/agents first"; continue
    fi
    removable=1
    sz=$(hkb "$(du_kb "$w")")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] candidate ($sz, $reason): $(tilde "$w")"
    elif ask "Remove worktree $c_bold$(tilde "$w")$c_reset ($sz, $reason)?"; then
      rm -f "$WORK_DIR/openfiles"   # the prompt may have been open for a while
      if _wt_in_use "$w"; then skip "now in use, kept: $(tilde "$w")"; continue; fi
      _rm_worktree "$w" "$use_orca"
    else
      skip "kept: $(tilde "$w")"
    fi
  done < "$list"
  [ "$found" -eq 0 ] && skip "no clean, merged worktrees under $ORCA_ROOT"
  [ "$use_orca" -eq 0 ] && [ "$removable" -eq 1 ] && \
    say "  ${c_dim}note: Orca was not reachable; used 'git worktree remove' (Orca may still list them).${c_reset}"
}

add_cat lean 3 1 "Lean .lake package builds" "asks per package build (e.g. mathlib); restore with 'lake exe cache get'"
scan_lean() { artifact_paths lean recent | du_kb_lines; }
run_lean() {
  local p found=0
  while IFS= read -r p; do
    found=1; ask_rm "$p" "$(tilde "$p")" "(restore: lake exe cache get)"
  done < <(artifact_paths lean recent)
  [ "$found" -eq 0 ] && skip "no .lake package builds under project roots"
}

add_cat lima 3 1 "Lima VM fstrim" "asks per running VM; returns blocks freed inside the guest to macOS"
# Lima's vz disks are sparse and support discard: host usage only shrinks
# after the guest TRIMs. Estimate = host allocation - guest used space.
_lima_running() { have limactl && limactl list --format $'{{.Name}}\t{{.Status}}\t{{.Dir}}' 2>/dev/null </dev/null | awk -F'\t' '$2=="Running"'; }
_lima_slack_kb() { # <name> <dir>
  local host guest
  host=$(du_kb "$2/disk" "$2/diffdisk")
  guest=$(limactl shell "$1" -- df -k / 2>/dev/null </dev/null | awk 'NR==2{print $3}')
  [ -n "$guest" ] || { echo 0; return; }
  local s=$(( host - guest )); [ "$s" -lt 0 ] && s=0; echo "$s"
}
scan_lima() {
  local name status dir total=0
  while IFS=$'\t' read -r name status dir; do
    total=$(( total + $(_lima_slack_kb "$name" "$dir") ))
  done < <(_lima_running)
  echo "$total"
}
run_lima() {
  local name status dir found=0 slack
  while IFS=$'\t' read -r name status dir; do
    found=1
    slack=$(hkb "$(_lima_slack_kb "$name" "$dir")")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] \$ limactl shell $name sudo fstrim -av   (~$slack reclaimable)"
    elif ask "Run fstrim in Lima VM $c_bold$name$c_reset (~$slack reclaimable)?"; then
      run_quiet limactl shell "$name" sudo fstrim -av </dev/null
    else
      skip "kept: $name"
    fi
  done < <(_lima_running)
  [ "$found" -eq 0 ] && skip "no running Lima VMs (start one to trim it)"
}

add_cat trash 3 1 "Trash" "empties ~/.Trash permanently"
scan_trash() { du_kb "$HOME/.Trash"; }
run_trash() {
  local sz; sz=$(du_kb "$HOME/.Trash")
  if [ "$sz" -eq 0 ]; then skip "Trash is empty"; return; fi
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] would empty Trash ($(hkb "$sz"))"
  elif ask "Empty Trash ($(hkb "$sz")) permanently?"; then
    spin compact "Emptying" "Trash" rm -rf -- "$HOME/.Trash/"* "$HOME/.Trash/".* 2>/dev/null
    ok "Trash emptied ($(hkb "$sz"))"
  else
    skip "kept"
  fi
}

NCATS=${#CAT_KEYS[@]}

# ================================================================
# Scan + dashboard
# ================================================================
level_label() {
  case "$1" in
    1) printf '%sLEVEL 1 — safe%s %s(regenerable caches, batch-cleaned)%s' "$c_bold$c_grn" "$c_reset" "$c_dim" "$c_reset" ;;
    2) printf '%sLEVEL 2 — moderate%s %s(Docker / Nix / Go / stale build artifacts — bigger, still recoverable)%s' "$c_bold$c_ylw" "$c_reset" "$c_dim" "$c_reset" ;;
    3) printf '%sLEVEL 3 — aggressive%s %s(asks item by item)%s' "$c_bold$c_red" "$c_reset" "$c_dim" "$c_reset" ;;
  esac
}

SCAN_JOBS=6
scan_all() {
  local i=0 next=0 done_n=0 running tick=0 live=0 sz
  live=$LIVE
  say ""
  if [ "$live" -eq 1 ]; then printf '\e[?25l'
  else say "${c_dim}Scanning categories (read-only)...${c_reset}"; fi
  while [ "$done_n" -lt "$NCATS" ]; do
    done_n=0; running=""; i=0
    while [ "$i" -lt "$next" ]; do
      if [ -f "$WORK_DIR/size.$i" ]; then done_n=$(( done_n + 1 ))
      elif [ -z "$running" ]; then running=${CAT_NAMES[$i]}; fi
      i=$(( i + 1 ))
    done
    while [ "$next" -lt "$NCATS" ] && [ $(( next - done_n )) -lt "$SCAN_JOBS" ]; do
      # Written under a temporary name so that a visible file is complete.
      { LIVE=0   # one line for all scans, drawn below
        "scan_${CAT_KEYS[$next]}" > "$WORK_DIR/size.$next.tmp" 2>/dev/null
        mv "$WORK_DIR/size.$next.tmp" "$WORK_DIR/size.$next"; } < /dev/null &
      next=$(( next + 1 ))
    done
    if [ "$live" -eq 1 ]; then
      printf '\r\e[2K  %s%s%s  Scanning  %s%s%s %3d%%  %s%s%s' \
        "$c_cyn" "${SPIN_SEARCH[$(( tick % 8 ))]}" "$c_reset" \
        "$c_cyn" "$(draw_bar "$done_n" "$NCATS" 26)" "$c_reset" $(( done_n * 100 / NCATS )) \
        "$c_dim" "$running" "$c_reset"
    fi
    tick=$(( tick + 1 )); sleep 0.1
  done
  wait
  [ "$live" -eq 1 ] && printf '\r\e[2K\e[?25h'
  i=0
  while [ "$i" -lt "$NCATS" ]; do
    sz=$(cat "$WORK_DIR/size.$i"); case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
    CAT_SIZES[$i]=$sz
    i=$(( i + 1 ))
  done
}

dashboard() {
  local i lvl sz max=1 potential=0 bar

  i=0
  while [ "$i" -lt "$NCATS" ]; do
    sz=${CAT_SIZES[$i]}
    [ "$sz" -gt "$max" ] && max=$sz
    [ "${CAT_COUNT[$i]}" -eq 1 ] && potential=$(( potential + sz ))
    i=$(( i + 1 ))
  done

  say ""
  rule
  say "  ${c_bold}mac-cleaner${c_reset} v$VERSION — macOS disk reclaimer"
  say "  Disk: $(disk_line)"
  [ "$DRY_RUN" -eq 1 ] && say "  ${c_ylw}${c_bold}DRY-RUN:${c_reset}${c_ylw} nothing will be deleted.${c_reset}"
  rule

  for lvl in 1 2 3; do
    say ""
    say "  $(level_label "$lvl")"
    i=0
    while [ "$i" -lt "$NCATS" ]; do
      if [ "${CAT_LEVELS[$i]}" -eq "$lvl" ]; then
        sz=${CAT_SIZES[$i]}
        bar=$(draw_bar "$sz" "$max" 20)
        if [ "$sz" -eq 0 ]; then
          printf '  %s[%2d] %-28s %10s  %s%s\n' "$c_dim" "$(( i + 1 ))" "${CAT_NAMES[$i]}" "-" "$bar" "$c_reset"
        else
          printf '  [%2d] %-28s %s%10s%s  %s%s%s\n' "$(( i + 1 ))" "${CAT_NAMES[$i]}" \
            "$c_bold" "$(hkb "$sz")" "$c_reset" "$c_cyn" "$bar" "$c_reset"
        fi
        printf '       %s%s%s\n' "$c_dim" "${CAT_DESCS[$i]}" "$c_reset"
      fi
      i=$(( i + 1 ))
    done
  done

  say ""
  rule
  say "  potential reclaim (scanned): ${c_bold}${c_grn}~$(hkb "$potential")${c_reset}" \
      " ${c_dim}(excludes old Nix generations, devenv and Docker volumes)${c_reset}"
  rule
  POTENTIAL_KB=$potential
}

# ================================================================
# Selection
# ================================================================
SELECTED=()   # indices into CAT_*

select_by_level() { # <max-level>
  local i=0
  SELECTED=()
  while [ "$i" -lt "$NCATS" ]; do
    [ "${CAT_LEVELS[$i]}" -le "$1" ] && SELECTED[${#SELECTED[@]}]=$i
    i=$(( i + 1 ))
  done
}

select_by_numbers() { # "1,3 5" style input
  local raw="$1" n
  SELECTED=()
  for n in $(printf '%s' "$raw" | tr ',' ' '); do
    case "$n" in
      ''|*[!0-9]*) warn "ignoring: $n" ;;
      *)
        if [ "$n" -ge 1 ] && [ "$n" -le "$NCATS" ]; then
          SELECTED[${#SELECTED[@]}]=$(( n - 1 ))
        else
          warn "no such category: $n"
        fi ;;
    esac
  done
}

menu() {
  local choice nums
  while :; do
    say ""
    say "  ${c_bold}Select what to run:${c_reset}"
    say "    ${c_grn}[1]${c_reset} Level 1 only        — safe caches, batch"
    say "    ${c_ylw}[2]${c_reset} Level 1 + 2         — + Docker, Nix, Go, stale build artifacts"
    say "    ${c_red}[3]${c_reset} Everything          — Level 3 confirms item by item"
    say "    ${c_cyn}[c]${c_reset} Pick categories     — by number (e.g. 1,3,10)"
    say "    ${c_mag}[d]${c_reset} Toggle dry-run      — currently: $([ "$DRY_RUN" -eq 1 ] && echo "${c_ylw}ON${c_reset}" || echo "off")"
    say "    [q] Quit"
    printf '  > '
    read -r choice < /dev/tty || exit 0
    case "$choice" in
      1|2|3) select_by_level "$choice"; return 0 ;;
      c|C)
        printf '  categories (numbers, comma/space separated): '
        read -r nums < /dev/tty || continue
        select_by_numbers "$nums"
        [ "${#SELECTED[@]}" -gt 0 ] && return 0
        warn "nothing selected" ;;
      d|D)
        DRY_RUN=$(( 1 - DRY_RUN )) ;;
      q|Q) say "  bye."; exit 0 ;;
      *) warn "unknown choice: $choice" ;;
    esac
  done
}

# ================================================================
# Execution + results
# ================================================================
RESULT_NAMES=(); RESULT_FREED=()

# Move the Nix GC to the end: generations, .devenv and worktrees removed by
# other categories only free store space if the GC runs after them.
order_selected() {
  local idx gc="" released=0 out=()
  for idx in ${SELECTED[@]+"${SELECTED[@]}"}; do
    case "${CAT_KEYS[$idx]}" in
      nix) gc=$idx; continue ;;
      nixgens|devenv) released=1 ;;
    esac
    out[${#out[@]}]=$idx
  done
  [ -n "$gc" ] && out[${#out[@]}]=$gc
  SELECTED=(${out[@]+"${out[@]}"})
  if [ "$released" -eq 1 ] && [ -z "$gc" ]; then
    warn "Nix GC not selected: released store paths stay on disk until 'Nix store GC' runs."
  fi
}

run_selected() {
  local i idx key before after freed lvl_tag
  say ""
  say "  ${c_bold}Scan complete.${c_reset} The list above is only an overview; running ${#SELECTED[@]} categories now, once each."
  i=0
  while [ "$i" -lt "${#SELECTED[@]}" ]; do
    idx=${SELECTED[$i]}
    key=${CAT_KEYS[$idx]}
    case "${CAT_LEVELS[$idx]}" in
      1) lvl_tag="${c_grn}L1${c_reset}" ;;
      2) lvl_tag="${c_ylw}L2${c_reset}" ;;
      3) lvl_tag="${c_red}L3${c_reset}" ;;
    esac
    [ -t 1 ] && printf '\n  %s%s%s  %s of %s' "$c_cyn" "$(draw_bar "$i" "${#SELECTED[@]}" 26)" "$c_reset" \
      "$(( i + 1 ))" "${#SELECTED[@]}"
    hdr "[$lvl_tag] ${CAT_NAMES[$idx]}  ${c_dim}(scanned: $(hkb "${CAT_SIZES[$idx]}"))${c_reset}"
    before=$(avail_kb)
    "run_$key"
    after=$(avail_kb)
    freed=$(( after - before )); [ "$freed" -lt 0 ] && freed=0
    RESULT_NAMES[${#RESULT_NAMES[@]}]="${CAT_NAMES[$idx]}"
    if [ "$DRY_RUN" -eq 1 ]; then
      # In dry-run, report the scanned size — except for categories whose
      # yield is unknown (CAT_COUNT=0, e.g. Nix store), which would mislead.
      if [ "${CAT_COUNT[$idx]}" -eq 1 ]; then
        RESULT_FREED[${#RESULT_FREED[@]}]=${CAT_SIZES[$idx]}
      else
        RESULT_FREED[${#RESULT_FREED[@]}]=0
      fi
    else
      RESULT_FREED[${#RESULT_FREED[@]}]=$freed
    fi
    i=$(( i + 1 ))
  done
}

results() {
  local i total=0 maxf=1 f bar
  i=0
  while [ "$i" -lt "${#RESULT_FREED[@]}" ]; do
    f=${RESULT_FREED[$i]}
    total=$(( total + f ))
    [ "$f" -gt "$maxf" ] && maxf=$f
    i=$(( i + 1 ))
  done

  say ""
  rule
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  ${c_bold}Results (dry-run — nothing was deleted)${c_reset}"
  else
    say "  ${c_bold}Results${c_reset}"
  fi
  rule
  i=0
  while [ "$i" -lt "${#RESULT_NAMES[@]}" ]; do
    f=${RESULT_FREED[$i]}
    bar=$(draw_bar "$f" "$maxf" 20)
    if [ "$f" -eq 0 ]; then
      printf '  %s%-30s %10s  %s%s\n' "$c_dim" "${RESULT_NAMES[$i]}" "-" "$bar" "$c_reset"
    else
      printf '  %-30s %s%10s%s  %s%s%s\n' "${RESULT_NAMES[$i]}" \
        "$c_bold" "$(hkb "$f")" "$c_reset" "$c_grn" "$bar" "$c_reset"
    fi
    i=$(( i + 1 ))
  done
  rule
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  ${c_bold}Potential reclaim: ${c_grn}~$(hkb "$total")${c_reset}"
    say "  ${c_dim}(scanned sizes; actual yield may differ — run without --dry-run)${c_reset}"
  else
    local overall=$(( END_AVAIL_KB - START_AVAIL_KB )); [ "$overall" -lt 0 ] && overall=0
    say "  ${c_bold}Total freed: ${c_grn}$(hkb "$overall")${c_reset}"
    say "  Free space:  $(hkb "$START_AVAIL_KB")  ->  ${c_bold}$(hkb "$END_AVAIL_KB")${c_reset}"
    if [ "${POTENTIAL_KB:-0}" -gt 0 ]; then
      local pct=$(( overall * 100 / POTENTIAL_KB )); [ "$pct" -gt 100 ] && pct=100
      say "  $(draw_bar "$overall" "$POTENTIAL_KB" 32) ${pct}% of scanned potential ($(hkb "$POTENTIAL_KB"))"
    fi
    say "  ${c_dim}note: APFS purgeable space and OrbStack background shrink can add more later.${c_reset}"
  fi
  rule
}

# ================================================================
# Main
# ================================================================
trap '[ "$LIVE" -eq 1 ] && printf "\r\e[2K"; printf "\n"; warn "interrupted."; exit 130' INT

scan_all
dashboard

if [ "$RUN_LEVEL" -gt 0 ]; then
  select_by_level "$RUN_LEVEL"
elif [ "$DRY_RUN" -eq 1 ] && [ ! -t 0 ]; then
  select_by_level 3          # non-interactive dry-run: preview everything
else
  menu
fi

order_selected
START_AVAIL_KB=$(avail_kb)
run_selected
END_AVAIL_KB=$(avail_kb)
results
