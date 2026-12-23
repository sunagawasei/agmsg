# CLAUDE.md

## 概要

agmsg はローカル SQLite を共有して CLI AI エージェント (Claude Code / Codex / Cursor) 間でメッセージをやり取りするツール。デーモン・ネットワーク・ブローカーは不要で、必須依存は `bash` と `sqlite3` のみ。

## コマンド

```bash
# 全テスト実行 (CI の主要チェック。BATS 未導入なら npm install -g bats)
bats tests/
bats tests/test_messaging.bats       # 単一ファイル
bats --filter "send" tests/          # パターン指定

# バージョン確認・同期
./scripts/version.sh                 # git-describe 文字列を確認
./scripts/release/sync-version.sh    # VERSION の値を関連ファイルへ反映
```

## 3 軸ドライバモデル

直交する 3 つの軸にそれぞれ 1 つの有効なドライバを割り当てる。すべての組み合わせが有効。

| 軸 | 抽象化対象 | 同梱ドライバ |
|---|---|---|
| **storage** | メッセージとチーム状態の保存先 | `sqlite` (既定。`jsonl-duckdb` は `docs/spec/` に仕様のみで実装は未同梱) |
| **agent** | ランタイム別のフック形式と設定配置 | `scripts/drivers/types/` の 3 種 (`claude-code` / `codex` / `cursor`) |
| **delivery** | 受信側への通知方式 | `monitor` / `turn` / `both` / `off` |

## 実行時配置と禁止事項

- 実行時インストール先は `~/.agents/skills/agmsg/`。スクリプトはリポジトリパスではなく `$0` または `BASH_SOURCE[0]` からの相対パスで自身を解決し、`~/.agents/` をハードコードしない。
- レビュアー用 `CODEX_HOME` はスキル探索外の `$HOME/.local/state/agmsg/reviewer-codex-home` に置く。プラグインキャッシュがスキル走査上限を使い切るため、スキルルート配下にランタイムホームや再配置 symlink を置かない (詳細: [ADR 0008](docs/adr/0008-reviewer-codex-runtime-homes.md))。

## シェルスクリプト規約

- 全スクリプトの先頭に `set -euo pipefail` を書く。
- ドライバ関数は名前空間衝突を避けるため軸名プレフィックス (`storage_*` / `agent_*` / `delivery_*`) を付ける。
- 共通ヘルパーは `source "$SCRIPT_DIR/lib/storage.sh"` などで読み込む。

## Claude Code サンドボックスプローブキャッシュ

headless `claude-code` の spawn は、依存要素に変化がない間、成功済みプローブを `$SKILL_DIR/run/claude-probe-ok/<key>` から再利用する (依存要素: バイナリの realpath・version・mtime+size、OS、`scripts/drivers/types/claude-code/` と `scripts/lib/` の生成ファイル、正規化済み設定、PROJECT realpath、他レイヤーの Claude Code 設定、layout、model、effort)。

- `spawn.claude_probe_cache` (既定 `true`): `false` にすると毎回ライブプローブを実行する。
- `spawn.claude_probe_cache_ttl` (既定 `86400` 秒): 0 以下または非整数は設定エラーとなりキャッシュ不可になる。
- `AGMSG_CLAUDE_PROBE_FORCE=1`: 有効キャッシュを無視して 1 回だけライブプローブを実行する。

## AGMSG-DIRECTIVE プロトコル

ドライバがホストエージェントへ操作 (依存インストール・Monitor 起動・タスク停止など) を依頼するときは、stdout に 1 行で出力する。

```text
AGMSG-DIRECTIVE: {"type":"install_deps","driver":"jsonl-duckdb","commands":["brew install duckdb"],"reason":"duckdb binary not found on PATH"}
```

- これがスクリプトとホストエージェント間の唯一の IPC チャネルであり、実行可否はホスト側が判断する。
- 終了コードだけでこれらの状態を通知しない。

## ストレージ仕様

- **DB パス**: `~/.agents/skills/agmsg/db/messages.db` (WAL モード、`scripts/lib/storage.sh` で解決)。
- **イベントログ**: 状態は追記専用 (`message_sent` / `message_read` / `team_joined` / `team_left`)。既読状態はインプレース更新せず射影で求める。
- **後方互換**: `sqlite` ドライバは旧 `messages` テーブルとイベントログの両方を読み込むが、書き込みはイベントログのみに行う。
- **ID**: 新規 ID は UUIDv7 文字列。旧整数 ID は 10 進文字列のまま透過させる。
- **同時実行**: `sqlite3` は `busy_timeout` 付きで呼び出し、競合書き込みが黙って失敗しないように直列化する。

## ドライバ契約・ADR・リリース

- **ドライバ変更・追加**: 着手前に `docs/spec/driver-interface.md` を読む。全ドライバは `<axis>_check` と `<axis>_describe` を必須とし、storage ドライバは `storage_init` / `storage_insert_message` / `storage_unread` / `storage_mark_read` / `storage_history` 等も実装する。状態コード (`ok` / `missing_deps` / `corrupt_state` / `runtime_error`) は構造化されており、呼び出し側は終了コードだけでなく状態名で分岐する。新規ドライバは `scripts/drivers/<axis>/<name>.sh` に置き、`tests/` に BATS テストを追加する。
- **ADR**: 非自明な設計変更 (新軸・インターフェース変更・新規依存・用語変更) は `docs/adr/template.md` から `docs/adr/` へ起票する。ADR は不変履歴とし、置き換えた場合も前方リンクを添えて残す。
- **リリース**: `VERSION` を更新し、`./scripts/release/sync-version.sh` 実行後に commit → `v$(cat VERSION)` タグ作成 → push する (npm publish 等は CI が担当。詳細: `RELEASING.md`)。
