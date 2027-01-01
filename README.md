# mac-cleaner

**English** | [日本語](README.ja.md)

An interactive, level-based disk cleaner for a **macOS developer machine** —
sibling of [wsl_cleaner](https://github.com/UTshion/wsl_cleaner).

It targets the things CleanMyMac and `nh clean` don't reach: `uv` / `npm` /
`bun` caches, Docker (OrbStack) images and build cache, Nix store GC +
optimise, Hugging Face model caches, devenv GC roots, Xcode DerivedData, and
more.

## Highlights

- **Dashboard first** — scans every category (read-only), shows sizes with
  bars, *then* asks what to run.
- **Shows what it is doing** — measuring, searching and deleting show a progress
  line on a terminal: a bar with a count when the total is known, else a spinner
  with the elapsed time. Pipes, logs and CI get plain lines.
- **Level-based batch cleaning** — pick a level, everything in it runs at once:

  | Level | What | Behavior |
  |-------|------|----------|
  | 1 safe | regenerable caches (uv, npm, bun, pnpm, pip, cargo, brew, Xcode, misc), headless-Chrome leftovers | batch |
  | 2 moderate | Docker/OrbStack prune, Nix `store gc` + `optimise`, Go caches, **stale** Rust `target/` and JS build artifacts, orphaned headless Chrome | batch |
  | 3 aggressive | **old Nix generations (checkbox picker)**, Hugging Face models, devenv GC roots, Xcode DeviceSupport, Playwright browsers, app caches, old CLI versions, unused Docker volumes, Claude VM bundles, recent Rust `target/`, merged Orca worktrees, Lean `.lake` builds, Lima `fstrim`, Trash | **asks per item** |

- **`--dry-run`** — previews exactly what would run; deletes nothing, prompts
  for nothing.
- **Results dashboard** — per-category freed space, total, and how much of the
  scanned potential you reclaimed.
- **Nix GC runs last** — store paths released by other categories are reclaimed
  in the same run.
- **Idempotent, portable** — missing tools/paths are skipped. No sudo, except
  for deleting old Nix system generations, which asks first.

## Quick start

```bash
git clone https://github.com/UTshion/mac_cleaner.git
cd mac_cleaner

# 1. See what it would do (nothing is deleted):
./mac-cleaner.sh --dry-run

# 2. Run interactively (dashboard -> pick a level or categories):
./mac-cleaner.sh

# 3. Or non-interactively:
./mac-cleaner.sh --level 1    # safe caches only
./mac-cleaner.sh --level 2    # + Docker / Nix / Go / stale build artifacts
./mac-cleaner.sh --level 3    # everything (Level 3 still confirms per item)
```

## Options

| Flag | Effect |
|------|--------|
| `--dry-run` | Preview only. No deletion, no prompts. |
| `--level 1\|2\|3` (or `-1`/`-2`/`-3`) | Non-interactive: run levels up to N. |
| `--keep-generations N` | Preselect the newest N Nix generations to keep (default `1`). |
| `--keep-days N` | Also preselect generations younger than N days (default `0` = off). |
| `--lang ja\|en\|auto` | Language of the messages (default `auto`, see [Language](#language)). |
| `--no-color` | Plain output (`NO_COLOR` works too). |
| `--help` / `--version` | Usage / version. |

In the interactive menu you can also pick individual categories by number
(`c` → `1,3,10`) and toggle dry-run on the fly (`d`).

## Language

Messages appear in Japanese or English. The first of these that names a language
decides:

1. `--lang ja` or `--lang en`
2. the environment variable `MAC_CLEANER_LANG` (`ja`, `en` or `auto`)
3. the locale: `LC_ALL`, `LC_MESSAGES`, then `LANG` (`LANGUAGE` takes precedence
   over them, except in the `C` locale)
4. the first language in System Settings, when no locale is set

Any other language gets English. Only the text changes: answers such as `y`,
category numbers, options and exit codes are the same in both languages.

## Choosing which Nix generations to keep

`nix store gc` never removes generations, and each old one pins its whole
closure. The "Nix old generations" category (Level 3) opens a checkbox list;
checked generations are kept. Only the newest is checked by default, and the
current one cannot be unchecked.

| Key | Action |
|-----|--------|
| `↑` `↓` (or `k` `j`) | Move |
| `space` | Toggle keep / delete |
| `t` | Keep everything from the newest down to this row, delete older ones |
| `l` / `a` | Keep only the latest / keep all |
| `enter` / `q` | Continue to the confirmation / cancel |

You cannot roll back to a deleted generation.

## Environment overrides

| Variable | Default | Purpose |
|----------|---------|---------|
| `MAC_CLEANER_LANG` | `auto` | Language of the messages: `ja`, `en` or `auto`. |
| `MAC_CLEANER_NIX_KEEP` / `MAC_CLEANER_NIX_KEEP_DAYS` | `1` / `0` | Defaults for `--keep-generations` / `--keep-days`. |
| `MAC_CLEANER_DEVENV_ROOT` | same as `MAC_CLEANER_PROJECT_ROOTS` | `:`-separated roots scanned for project `.devenv` dirs (Nix GC roots). |
| `MAC_CLEANER_PROJECT_ROOTS` | `$HOME/workspace:$HOME/orca/workspaces:$HOME/dev` | `:`-separated roots scanned for build artifacts (Rust / JS / Lean). |
| `MAC_CLEANER_RUST_STALE_DAYS` | `14` | A `target/` is "stale" when neither it nor its crate sources changed for this many days. |
| `MAC_CLEANER_JS_STALE_DAYS` | `30` | A JS project is "stale" when its sources and git index have not changed for this many days. |
| `MAC_CLEANER_ORCA_ROOT` | `$HOME/orca/workspaces` | Orca workspace root (`<repo>/<worktree>`). |

## What each category restores as

Everything Level 1–2 touches is re-downloadable or regenerable:

- **uv / npm / bun / pnpm / pip / cargo / brew** — package managers re-fetch
  on the next install.
- **Xcode DerivedData / Go caches** — regenerated by the next build.
- **Docker / OrbStack** — `docker buildx prune -af` + `docker system prune -af`
  (**named volumes are kept**; no `--volumes`). OrbStack shrinks its disk image
  in the background afterwards.
- **Nix** — `nix store gc` + `nix store optimise` (hardlink dedup).
  Old generations are a separate Level 3 item (see above).
- **pnpm** — without `pnpm` on `PATH` only the metadata cache is removed; the
  store is kept because `node_modules` may link into it.
- **Vivaldi cache** — web cache only; skipped while Vivaldi is running.
- **Headless Chrome leftovers** — Chrome APFS-clones its bundle into
  `$TMPDIR/../X/com.google.Chrome.code_sign_clone` on every launch and removes
  it on a clean exit. Killed/crashed headless instances (e.g. E2E tests using
  `headless_chrome`) leave clones behind, which disk tools report as TB-scale
  (clones share blocks, so real usage is small). Removed only while Chrome is
  not running; `rust-headless-chrome-profile*` dirs older than a day and not
  referenced by any running process are removed too.
- **Orphaned headless Chrome** — only processes that are ours, have PPID 1
  (their test runner died), run the Chrome main binary with
  `--remote-debugging-port`, *and* use a `rust-headless-chrome-profile`. A
  normal browser never matches.
- **Stale Rust builds** — `target/` dirs carrying cargo's `CACHEDIR.TAG`
  signature, plus custom-named ones (`CARGO_TARGET_DIR` / `--target-dir`, e.g.
  `target-review`). Custom-named dirs are judged by their last build only.
  Rebuilt by the next `cargo build`.
- **Stale JS artifacts** — `node_modules` / `.next` / `.turbo` next to a
  `package.json`; restored by the next install / build.

Level 3 asks item by item because these need judgment:

- **Old Nix generations + direnv** — deleted with `nix-env
  --delete-generations`; direnv GC roots are confirmed separately and rebuilt
  when you next enter the project. The size shown is an upper bound.
- **Hugging Face models** — each `models--*` dir is listed with its size,
  including shared blobs no other model uses; deleted models re-download from the Hub on next use.
- **devenv GC roots** — project `.devenv` dirs pin Nix store paths even after
  GC; they regenerate on the next `devenv shell`. `state/` is always kept,
  because it can hold local databases.
- **Xcode DeviceSupport** — copied again when a device with that OS connects.
- **Playwright browsers** — restore with `npx playwright install`.
- **App caches** — apps with 100 MiB+ of cache; apps in use are skipped.
- **Old CLI versions** — `cursor-agent` / `claude`; the newest is kept.
- **Unused Docker volumes** — **permanent**: they may hold databases.
- **Claude Desktop VM bundles** — agent-mode VM images; re-downloaded on next
  use. Quit Claude Desktop first (the script checks).
- **Recent Rust `target/`** — same detection as above, but the project is in
  use, so deleting means a full rebuild.
- **Terraform providers** — `.terraform/providers` only; state, backend config
  and workspace selection are kept. Restore with `terraform init`.
- **Merged Orca worktrees** — linked worktrees that are clean (no changes, no
  untracked files) and merged into `origin/<default>`, merged through a GitHub
  PR whose head is the current commit (covers squash merges; needs `gh`), or
  whose upstream branch is gone. Worktrees that a running process (terminal,
  agent, dev server) is using are skipped. Removed via `orca worktree rm`, or
  `git worktree remove` if Orca is not running or the repo is not registered in
  it; never `--force`. The branch is kept, but git-ignored files such as `.env`
  go with the worktree. The default branch and
  PRs are looked up on the remote, but nothing is fetched — run
  `git fetch --prune` first for an accurate picture.
- **Lean `.lake` package builds** — e.g. mathlib's `.lake/build`; restore with
  `lake exe cache get`.
- **Lima `fstrim`** — Lima's vz disks are sparse; blocks freed inside the guest
  return to macOS only after a TRIM. Runs `sudo fstrim -av` inside each running
  VM you confirm.
- **Trash** — permanent.

## Notes

- Free-space numbers are read from the APFS container; purgeable space and
  OrbStack's background image shrink can make the final number improve a few
  minutes after the run.
- Works with the system `/bin/bash` (3.2) — no dependencies beyond standard
  macOS tools.

## Credits

Progress bar and spinner frames are ported from
[cli-kit](https://github.com/benjilx/cli-kit) (MIT, © 2026 Ben Gordon).
Its copyright and license notice is included in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

MIT. See [LICENSE](LICENSE).
