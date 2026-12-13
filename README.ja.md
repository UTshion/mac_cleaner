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
- **レベル別の一括クリーニング** — レベルを選べばまとめて実行:

  | レベル | 対象 | 動作 |
  |--------|------|------|
  | 1 安全 | 再生成可能なキャッシュ (uv, npm, bun, pnpm, pip, cargo, brew, Xcode, その他) | 一括 |
  | 2 中間 | Docker/OrbStack prune、Nix `store gc` + `optimise`、Go キャッシュ | 一括 |
  | 3 強め | Hugging Face モデル、devenv GC ルート、Claude VM バンドル、ゴミ箱 | **1件ずつ確認** |

- **`--dry-run`** — 実行内容をプレビューのみ。削除も確認プロンプトも一切なし。
- **結果ダッシュボード** — カテゴリごとの削減量、合計、スキャン時の削減可能量に
  対する達成率を表示。
- **sudo 不要・冪等・ポータブル** — 存在しないツール/パスはスキップ。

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
./mac-cleaner.sh --level 2    # + Docker / Nix / Go
./mac-cleaner.sh --level 3    # 全部 (Level 3 は1件ずつ確認)
```

## オプション

| フラグ | 効果 |
|--------|------|
| `--dry-run` | プレビューのみ。削除もプロンプトもなし。 |
| `--level 1\|2\|3` (`-1`/`-2`/`-3` も可) | 非インタラクティブ: レベル N までを実行。 |
| `--no-color` | 装飾なし出力。 |
| `--help` / `--version` | 使い方 / バージョン。 |

インタラクティブメニューでは、カテゴリを番号で個別選択(`c` → `1,3,10`)したり、
dry-run をその場でトグル(`d`)したりもできます。

## 環境変数

| 変数 | デフォルト | 用途 |
|------|-----------|------|
| `MAC_CLEANER_DEVENV_ROOT` | `$HOME/workspace` | プロジェクトの `.devenv`(Nix GC ルート)を探すルート。 |

## 各カテゴリの復元方法

Level 1–2 が触るものはすべて再ダウンロード/再生成可能です:

- **uv / npm / bun / pnpm / pip / cargo / brew** — 次のインストール時に再取得。
- **Xcode DerivedData / Go キャッシュ** — 次のビルドで再生成。
- **Docker / OrbStack** — `docker buildx prune -af` + `docker system prune -af`
  (**名前付きボリュームは残ります**。`--volumes` は付けません)。実行後、
  OrbStack がバックグラウンドでディスクイメージをシュリンクします。
- **Nix** — `nix store gc` + `nix store optimise`(重複ファイルのハードリンク化)。
  旧世代の削除は `nh clean` / `nix-collect-garbage -d` の担当です。

Level 3 は判断が必要なため 1 件ずつ確認します:

- **Hugging Face モデル** — `models--*` ディレクトリをサイズ付きで列挙。削除
  してもHubから再ダウンロードされます。
- **devenv GC ルート** — プロジェクトの `.devenv` は GC 後も Nix store パスを
  ピン留めします。次の `devenv shell` で再生成されます。削除後に Nix GC を
  再実行すると、ピン留めされていた分が実際に回収されます。
- **Claude Desktop VM バンドル** — エージェントモード用 VM イメージ。次回使用時に
  再ダウンロードされます。先に Claude Desktop を終了してください(スクリプトが
  起動中かチェックします)。
- **ゴミ箱** — 完全削除です。

## 補足

- 空き容量は APFS コンテナから読み取ります。パージ可能領域や OrbStack の
  バックグラウンドシュリンクにより、実行の数分後にさらに数値が改善することが
  あります。
- macOS 標準の `/bin/bash`(3.2)で動作します。標準ツール以外の依存はありません。

## ライセンス

MIT. [LICENSE](LICENSE) を参照。
