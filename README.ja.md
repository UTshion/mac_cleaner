# mac-cleaner

[English](README.md) | **日本語**

**macOS 開発マシン向け**の、インタラクティブでレベル別に一括実行できるディスク
クリーナーです。[wsl_cleaner](https://github.com/UTshion/wsl_cleaner) の姉妹版。

CleanMyMac や `nh clean` が届かない場所を狙います: `uv` / `npm` / `bun` の
キャッシュ、Docker (OrbStack) のイメージ・ビルドキャッシュ、Nix store の GC +
optimise、Hugging Face のモデルキャッシュ、devenv の GC ルート、Xcode の
DerivedData など。

## 特徴

- **ダッシュボード先行** — 全カテゴリをスキャン(読み取りのみ)し、サイズを
  バー付きで表示してから、何を実行するか選択。
- **処理の進み具合を表示** — 計測、検索、削除に時間がかかるときは、端末に 1 行で表示します。
  総数が分かるときはバーと件数、分からないときはスピナーと経過時間です。
  パイプやログ、CI では通常の行だけを出力します。
- **レベル別の一括クリーニング** — レベルを選べばまとめて実行:

  | レベル | 対象 | 動作 |
  |--------|------|------|
  | 1 安全 | 再生成可能なキャッシュ (uv, npm, bun, pnpm, pip, cargo, brew, Xcode, その他)、ヘッドレス Chrome の残骸 | 一括 |
  | 2 中間 | Docker/OrbStack prune、Nix `store gc` + `optimise`、Go キャッシュ、**放置された** Rust `target/` と JS のビルド成果物、孤児のヘッドレス Chrome | 一括 |
  | 3 強め | **Nix の旧世代(チェックボックスで選択)**、Hugging Face モデル、devenv GC ルート、Xcode DeviceSupport、Playwright のブラウザ、アプリのキャッシュ、CLI の旧バージョン、未使用の Docker ボリューム、Claude VM バンドル、最近使った Rust `target/`、マージ済みの Orca worktree、Lean の `.lake` ビルド、Lima の `fstrim`、ゴミ箱 | **1件ずつ確認** |

- **`--dry-run`** — 実行内容をプレビューのみ。削除も確認プロンプトも一切なし。
- **結果ダッシュボード** — カテゴリごとの削減量、合計、スキャン時の削減可能量に
  対する達成率を表示。
- **Nix GC は必ず最後に実行** — 他のカテゴリで参照が外れた分も同じ実行内で回収。
- **冪等・ポータブル** — 存在しないツール/パスはスキップ。sudo は Nix のシステム
  旧世代を削除するときだけ、確認のうえで使います。

## クイックスタート

```bash
git clone https://github.com/UTshion/mac_cleaner.git
cd mac_cleaner

# 1. まず何が起きるか確認(何も削除されません):
./mac-cleaner.sh --dry-run

# 2. インタラクティブに実行(ダッシュボード → レベル/カテゴリ選択):
./mac-cleaner.sh

# 3. 非インタラクティブ実行:
./mac-cleaner.sh --level 1    # 安全なキャッシュのみ
./mac-cleaner.sh --level 2    # + Docker / Nix / Go / 放置されたビルド成果物
./mac-cleaner.sh --level 3    # 全部 (Level 3 は1件ずつ確認)
```

## オプション

| フラグ | 効果 |
|--------|------|
| `--dry-run` | プレビューのみ。削除もプロンプトもなし。 |
| `--level 1\|2\|3` (`-1`/`-2`/`-3` も可) | 非インタラクティブ: レベル N までを実行。 |
| `--keep-generations N` | 最新 N 世代の Nix generation を残す選択にしておく(デフォルト `1`)。 |
| `--keep-days N` | N 日以内の世代も残す選択にしておく(デフォルト `0` = 無効)。 |
| `--lang ja\|en\|auto` | 表示する言語(デフォルト `auto`。[表示する言語](#表示する言語)を参照)。 |
| `--no-color` | 装飾なし出力（環境変数 `NO_COLOR` も使えます）。 |
| `--help` / `--version` | 使い方 / バージョン。 |

インタラクティブメニューでは、カテゴリを番号で個別選択(`c` → `1,3,10`)したり、
dry-run をその場でトグル(`d`)したりもできます。

## 表示する言語

表示は日本語と英語に対応しています。次の順に見て、最初に決まった言語を使います。

1. `--lang ja` または `--lang en`
2. 環境変数 `MAC_CLEANER_LANG`（`ja`、`en`、`auto`）
3. ロケール。`LC_ALL`、`LC_MESSAGES`、`LANG` の順です（`C` ロケール以外では、
   `LANGUAGE` があればそちらを優先します）。
4. ロケールがないときは、システム設定の言語の先頭

日本語と英語以外の環境では英語になります。変わるのは表示だけで、`y` などの答え方、
項目の番号、オプション、終了コードはどちらの言語でも同じです。

## 残す Nix 世代の選び方

`nix store gc` は世代を削除せず、古い世代はそれぞれ依存パスを丸ごと残します。
Level 3 の「Nix の旧世代と direnv」ではチェックボックスの一覧が開き、チェックを
入れた世代が残ります。初期状態では最新だけにチェックが入り、使用中の世代の
チェックは外せません。

| キー | 動作 |
|------|------|
| `↑` `↓` (`k` `j` も可) | 移動 |
| `space` | 残す / 削除の切り替え |
| `t` | 最新からこの行までを残し、それより古い世代を削除 |
| `l` / `a` | 最新だけ残す / すべて残す |
| `enter` / `q` | 確認へ進む / キャンセル |

削除した世代にはロールバックできません。

## 環境変数

| 変数 | デフォルト | 用途 |
|------|-----------|------|
| `MAC_CLEANER_LANG` | `auto` | 表示する言語。`ja`、`en`、`auto` のどれか。 |
| `MAC_CLEANER_NIX_KEEP` / `MAC_CLEANER_NIX_KEEP_DAYS` | `1` / `0` | `--keep-generations` / `--keep-days` のデフォルト値。 |
| `MAC_CLEANER_DEVENV_ROOT` | `MAC_CLEANER_PROJECT_ROOTS` と同じ | プロジェクトの `.devenv`(Nix GC ルート)を探すルート。`:` 区切り。 |
| `MAC_CLEANER_PROJECT_ROOTS` | `$HOME/workspace:$HOME/orca/workspaces:$HOME/dev` | ビルド成果物(Rust / JS / Lean)を探すルート。`:` 区切り。 |
| `MAC_CLEANER_RUST_STALE_DAYS` | `14` | `target/` 自体とクレートのソースがこの日数変更されていなければ「放置」と判定。 |
| `MAC_CLEANER_JS_STALE_DAYS` | `30` | JS プロジェクトのソースと git index がこの日数変更されていなければ「放置」と判定。 |
| `MAC_CLEANER_ORCA_ROOT` | `$HOME/orca/workspaces` | Orca のワークスペースのルート(`<repo>/<worktree>`)。 |

## 各カテゴリの復元方法

Level 1–2 が触るものはすべて再ダウンロード/再生成可能です:

- **uv / npm / bun / pnpm / pip / cargo / brew** — 次のインストール時に再取得。
- **Xcode DerivedData / Go キャッシュ** — 次のビルドで再生成。
- **Docker / OrbStack** — `docker buildx prune -af` + `docker system prune -af`
  (**名前付きボリュームは残ります**。`--volumes` は付けません)。実行後、
  OrbStack がバックグラウンドでディスクイメージをシュリンクします。
- **Nix** — `nix store gc` + `nix store optimise`(重複ファイルのハードリンク化)。
  旧世代の削除は Level 3 の別項目です(上記参照)。
- **pnpm** — `pnpm` が `PATH` にない場合はメタデータキャッシュだけを削除します。
  store は `node_modules` から参照されている可能性があるため残します。
- **Vivaldi のキャッシュ** — Web キャッシュのみ。起動中はスキップします。
- **ヘッドレス Chrome の残骸** — Chrome は起動のたびに自身を
  `$TMPDIR/../X/com.google.Chrome.code_sign_clone` へ APFS クローンし、正常終了時に
  消します。E2E テスト(`headless_chrome` など)で強制終了された Chrome はクローンを
  残し、ディスク解析ツールでは TB 級に見えます(ブロック共有のため実使用量は小さい)。
  Chrome が起動していないときだけ削除します。1 日以上前で、どのプロセスも参照して
  いない `rust-headless-chrome-profile*` も削除します。
- **孤児のヘッドレス Chrome** — 自ユーザーのプロセスで、PPID が 1(テストランナーが
  死んでいる)、Chrome 本体を `--remote-debugging-port` 付きで実行し、かつ
  `rust-headless-chrome-profile` を使っているものだけを停止します。通常のブラウザは
  対象になりません。
- **放置された Rust のビルド** — cargo の `CACHEDIR.TAG` 署名がある `target/` と、
  `CARGO_TARGET_DIR` / `--target-dir` で作られた別名のディレクトリ(`target-review`
  など)。別名のものは最後にビルドした日だけで判定します。次の `cargo build` で再生成されます。
- **放置された JS のビルド成果物** — `package.json` の隣にある `node_modules` /
  `.next` / `.turbo`。次の install / build で復元されます。

Level 3 は判断が必要なため 1 件ずつ確認します:

- **Nix の旧世代 + direnv** — `nix-env --delete-generations` で削除します。direnv の
  GC ルートは別に確認し、次にプロジェクトへ入ったときに再構築されます。表示サイズは
  上限値です。
- **Hugging Face モデル** — `models--*` ディレクトリを、他のモデルが使っていない
  共有 blob も含めたサイズ付きで列挙。削除
  してもHubから再ダウンロードされます。
- **devenv GC ルート** — プロジェクトの `.devenv` は GC 後も Nix store パスを
  ピン留めします。次の `devenv shell` で再生成されます。ローカル DB などが
  入る `state/` は必ず残します。
- **Xcode DeviceSupport** — その OS のデバイスを接続すると再度コピーされます。
- **Playwright のブラウザ** — `npx playwright install` で復元できます。
- **アプリのキャッシュ** — 100 MiB 以上のものが対象。使用中のアプリはスキップします。
- **CLI の旧バージョン** — `cursor-agent` / `claude`。最新版は残します。
- **未使用の Docker ボリューム** — DB が入っている可能性があり、**復元できません**。
- **Claude Desktop VM バンドル** — エージェントモード用 VM イメージ。次回使用時に
  再ダウンロードされます。先に Claude Desktop を終了してください(スクリプトが
  起動中かチェックします)。
- **最近使った Rust `target/`** — 判定方法は上と同じですが、使用中のプロジェクトなので
  削除するとフルビルドになります。
- **Terraform の provider** — `.terraform/providers` だけを削除し、state、backend の
  設定、選択中の workspace は残します。`terraform init` で復元できます。
- **マージ済みの Orca worktree** — 変更も未追跡ファイルもない worktree のうち、
  `origin/<default>` にマージ済みのもの、現在のコミットを head とする GitHub の PR が
  マージ済みのもの(スカッシュマージに対応。`gh` が必要)、upstream ブランチが
  削除済みのもの。ターミナル、エージェント、開発サーバーなどのプロセスが使用中の
  worktree はスキップします。`orca worktree rm` で削除し、Orca が起動していないか
  リポジトリが Orca に未登録なら `git worktree remove` を使います。`--force` は使いません。ブランチは残りますが、`.env` など git の無視対象の
  ファイルは worktree と一緒に消えます。デフォルトブランチと PR はリモートに
  問い合わせますが、fetch はしません。正確に判定したいときは先に
  `git fetch --prune` を実行してください。
- **Lean の `.lake` パッケージビルド** — mathlib の `.lake/build` など。
  `lake exe cache get` で復元できます。
- **Lima の `fstrim`** — Lima の vz ディスクは sparse 形式で、VM 内で解放したブロックは
  TRIM するまで macOS 側に返りません。確認した VM ごとに `sudo fstrim -av` を
  実行します。
- **ゴミ箱** — 完全削除です。

## 補足

- 空き容量は APFS コンテナから読み取ります。パージ可能領域や OrbStack の
  バックグラウンドシュリンクにより、実行の数分後にさらに数値が改善することが
  あります。
- macOS 標準の `/bin/bash`(3.2)で動作します。標準ツール以外の依存はありません。

## クレジット

プログレスバーとスピナーは [cli-kit](https://github.com/benjilx/cli-kit)
(MIT, © 2026 Ben Gordon) を移植したものです。
cli-kit の著作権表示とライセンス文は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) にあります。

## ライセンス

MIT. [LICENSE](LICENSE) を参照。
