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
#       Level 1  safe       — regenerable caches (re-downloaded on next use)
#       Level 2  moderate   — Docker/OrbStack, Nix GC+optimise, Go caches
#       Level 3  aggressive — item-by-item confirmation (HF models, VM bundles, ...)
#   - Dashboard first: scans every category, shows sizes with bars, THEN asks.
#   - --dry-run previews everything; nothing is deleted, nothing prompts.
#   - No sudo required. Idempotent: missing targets are skipped.
#
# Usage:
#   ./mac-cleaner.sh                  # interactive: dashboard -> pick a level
#   ./mac-cleaner.sh --dry-run        # preview only (all levels)
#   ./mac-cleaner.sh --level 1        # non-interactive: run Level 1
#   ./mac-cleaner.sh --level 2        # non-interactive: run Levels 1+2
#   ./mac-cleaner.sh --level 3        # Levels 1+2 batch; Level 3 asks per item
#   ./mac-cleaner.sh --no-color
#   ./mac-cleaner.sh --help
#
# License: MIT. See LICENSE.
#
set -o pipefail

VERSION="0.1.0"

# ---------- options ----------
DRY_RUN=0
RUN_LEVEL=0        # 0 = interactive menu
USE_COLOR=1

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --level)   shift; RUN_LEVEL="${1:-}" ;;
    --level=*) RUN_LEVEL="${1#--level=}" ;;
    -1|-2|-3)  RUN_LEVEL="${1#-}" ;;
    --no-color) USE_COLOR=0 ;;
    --version) echo "mac-cleaner $VERSION"; exit 0 ;;
    -h|--help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "Unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

case "$RUN_LEVEL" in 0|1|2|3) : ;; *) echo "--level must be 1, 2 or 3" >&2; exit 2 ;; esac

# ---------- display helpers ----------
if [ -t 1 ] && [ "$USE_COLOR" -eq 1 ]; then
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
    sz=$(du -sk "$p" 2>/dev/null | awk '{s+=$1} END{print s+0}')
    total=$(( total + sz ))
  done
  echo "$total"
}

# Free space (KiB) on the APFS container; used space of the Data volume.
DATA_VOL=/System/Volumes/Data
[ -d "$DATA_VOL" ] || DATA_VOL=/
avail_kb() { df -k "$DATA_VOL" | awk 'NR==2{print $4}'; }
disk_line() { df -h "$DATA_VOL" | awk 'NR==2{printf "used %s / free %s (%s of %s)", $3, $4, $5, $2}'; }

# draw_bar <value> <max> [width] — proportional bar, colored by fill ratio.
draw_bar() {
  local val="${1:-0}" max="${2:-1}" width="${3:-22}" filled i bar="" pct
  [ "$max" -le 0 ] && max=1
  pct=$(( val * 100 / max )); [ "$pct" -gt 100 ] && pct=100
  filled=$(( pct * width / 100 ))
  [ "$val" -gt 0 ] && [ "$filled" -eq 0 ] && filled=1
  i=0
  while [ "$i" -lt "$width" ]; do
    if [ "$i" -lt "$filled" ]; then bar="${bar}█"; else bar="${bar}░"; fi
    i=$(( i + 1 ))
  done
  printf '%s' "$bar"
}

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
  rm -rf -- "$p" && ok "removed ($sz): $p"
}

run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] \$ $*"; return 0; fi
  printf '  %s$ %s%s\n' "$c_dim" "$*" "$c_reset"
  "$@"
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
  if have uv; then run_cmd uv cache clean
  else rm_path "$HOME/.cache/uv"; fi
}

add_cat npm 1 1 "npm cache" "restored automatically on next npm install"
scan_npm() { du_kb "$HOME/.npm"; }
run_npm() {
  if have npm; then run_cmd npm cache clean --force
  else rm_path "$HOME/.npm/_cacache"; fi
}

add_cat bun 1 1 "bun install cache" "restored automatically on next bun install"
scan_bun() { du_kb "$HOME/.bun/install/cache"; }
run_bun() {
  if have bun; then run_cmd bun pm cache rm
  else rm_path "$HOME/.bun/install/cache"; fi
}

add_cat pnpm 1 1 "pnpm store" "prunes unreferenced packages from the store"
scan_pnpm() {
  have pnpm || { echo 0; return; }
  du_kb "$(pnpm store path 2>/dev/null)"
}
run_pnpm() {
  have pnpm || { skip "pnpm not installed"; return; }
  run_cmd pnpm store prune
}

add_cat pip 1 1 "pip cache" "wheel/http cache; re-fetched on next pip install"
_pip_bin() { have pip3 && echo pip3 || { have pip && echo pip; }; }
scan_pip() {
  local pip; pip=$(_pip_bin) || { echo 0; return; }
  du_kb "$($pip cache dir 2>/dev/null)"
}
run_pip() {
  local pip; pip=$(_pip_bin) || { skip "pip not installed"; return; }
  run_cmd "$pip" cache purge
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

# ---------------- Level 2 — moderate ----------------

add_cat docker 2 1 "Docker / OrbStack" "unused images + build cache (named volumes are KEPT)"
scan_docker() {
  have docker || { echo 0; return; }
  docker info >/dev/null 2>&1 || { echo 0; return; }
  # Sum the RECLAIMABLE column of `docker system df` (SI units -> KiB).
  docker system df --format '{{.Reclaimable}}' 2>/dev/null | awk '
    { v=$1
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
  run_cmd docker buildx prune -af
  run_cmd docker system prune -af   # no --volumes: named data volumes survive
  say "  ${c_dim}note: OrbStack shrinks its disk image in the background;${c_reset}"
  say "  ${c_dim}      freed space may take a few minutes to show up in Finder.${c_reset}"
}

add_cat nix 2 0 "Nix store GC + optimise" "store gc + hardlink dedup (size shown = whole store)"
scan_nix() {
  [ -d /nix/store ] || { echo 0; return; }
  df -k /nix 2>/dev/null | awk 'NR==2{print $3}'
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
  run_cmd go clean -cache -modcache
}

# ---------------- Level 3 — aggressive (item-by-item) ----------------

add_cat hf 3 1 "Hugging Face models" "asks per model; re-downloaded from the Hub on next use"
HF_HUB="$HOME/.cache/huggingface/hub"
scan_hf() { du_kb "$HF_HUB"; }
run_hf() {
  [ -d "$HF_HUB" ] || { skip "not present: $HF_HUB"; return; }
  local d name sz found=0
  for d in "$HF_HUB"/models--*; do
    [ -d "$d" ] || continue
    found=1
    name=$(basename "$d" | sed 's/^models--//; s/--/\//g')
    sz=$(hkb "$(du_kb "$d")")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] candidate ($sz): $name"
    elif ask "Delete model $c_bold$name$c_reset ($sz)?"; then
      rm -rf -- "$d" && ok "removed ($sz): $name"
    else
      skip "kept: $name"
    fi
  done
  [ "$found" -eq 0 ] && skip "no cached models"
}

add_cat devenv 3 1 "devenv GC roots (.devenv)" "project .devenv profiles pin Nix store paths; regenerated by 'devenv shell'"
DEVENV_ROOT="${MAC_CLEANER_DEVENV_ROOT:-$HOME/workspace}"
scan_devenv() {
  [ -d "$DEVENV_ROOT" ] || { echo 0; return; }
  local total=0 d
  while IFS= read -r d; do
    total=$(( total + $(du_kb "$d") ))
  done < <(find "$DEVENV_ROOT" -maxdepth 5 -type d -name .devenv -prune 2>/dev/null)
  echo "$total"
}
run_devenv() {
  [ -d "$DEVENV_ROOT" ] || { skip "not present: $DEVENV_ROOT"; return; }
  local d proj sz found=0
  while IFS= read -r d; do
    found=1
    proj=$(dirname "$d")
    sz=$(hkb "$(du_kb "$d")")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] candidate ($sz): $d"
    elif ask "Remove .devenv of $c_bold$proj$c_reset ($sz)?"; then
      rm -rf -- "$d" && ok "removed: $d"
    else
      skip "kept: $d"
    fi
  done < <(find "$DEVENV_ROOT" -maxdepth 5 -type d -name .devenv -prune 2>/dev/null)
  if [ "$found" -eq 0 ]; then
    skip "no .devenv dirs under $DEVENV_ROOT"
  else
    say "  ${c_dim}note: freed store paths need a Nix GC to actually reclaim space${c_reset}"
    say "  ${c_dim}      (run Level 2 'Nix store GC' after this, or 'nix store gc').${c_reset}"
  fi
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
    rm -rf -- "$CLAUDE_VM" && ok "removed ($sz): vm_bundles"
  else
    skip "kept"
  fi
}

add_cat trash 3 1 "Trash" "empties ~/.Trash permanently"
scan_trash() { du_kb "$HOME/.Trash"; }
run_trash() {
  local sz; sz=$(du_kb "$HOME/.Trash")
  if [ "$sz" -eq 0 ]; then skip "Trash is empty"; return; fi
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] would empty Trash ($(hkb "$sz"))"
  elif ask "Empty Trash ($(hkb "$sz")) permanently?"; then
    rm -rf -- "$HOME/.Trash/"* "$HOME/.Trash/".* 2>/dev/null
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
    2) printf '%sLEVEL 2 — moderate%s %s(Docker / Nix / Go — bigger, still recoverable)%s' "$c_bold$c_ylw" "$c_reset" "$c_dim" "$c_reset" ;;
    3) printf '%sLEVEL 3 — aggressive%s %s(asks item by item)%s' "$c_bold$c_red" "$c_reset" "$c_dim" "$c_reset" ;;
  esac
}

scan_all() {
  local i key sz
  say ""
  say "${c_dim}Scanning categories (read-only)...${c_reset}"
  i=0
  while [ "$i" -lt "$NCATS" ]; do
    key=${CAT_KEYS[$i]}
    [ -t 1 ] && printf '\r\033[K  %s...' "${CAT_NAMES[$i]}"
    sz=$("scan_$key"); [ -n "$sz" ] || sz=0
    CAT_SIZES[$i]=$sz
    i=$(( i + 1 ))
  done
  [ -t 1 ] && printf '\r\033[K'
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
      " ${c_dim}(Nix store excluded — GC yield varies)${c_reset}"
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
    say "    ${c_ylw}[2]${c_reset} Level 1 + 2         — + Docker, Nix, Go"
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

run_selected() {
  local i idx key before after freed lvl_tag
  i=0
  while [ "$i" -lt "${#SELECTED[@]}" ]; do
    idx=${SELECTED[$i]}
    key=${CAT_KEYS[$idx]}
    case "${CAT_LEVELS[$idx]}" in
      1) lvl_tag="${c_grn}L1${c_reset}" ;;
      2) lvl_tag="${c_ylw}L2${c_reset}" ;;
      3) lvl_tag="${c_red}L3${c_reset}" ;;
    esac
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
trap 'printf "\n"; warn "interrupted."; exit 130' INT

scan_all
dashboard

if [ "$RUN_LEVEL" -gt 0 ]; then
  select_by_level "$RUN_LEVEL"
elif [ "$DRY_RUN" -eq 1 ] && [ ! -t 0 ]; then
  select_by_level 3          # non-interactive dry-run: preview everything
else
  menu
fi

START_AVAIL_KB=$(avail_kb)
run_selected
END_AVAIL_KB=$(avail_kb)
results
