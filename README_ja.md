# Foundry Local WinML Daemon

Windows 11 上で公式 PyPI パッケージ `foundry-local-sdk-winml` を使用し、ローカル LLM（NPU / GPU / CPU）をインプロセスでロードして OpenAI 互換 REST API（`/v1/chat/completions`, `/v1/models` 等）をローカルネットワーク（LAN）へ公開するバックグラウンドデーモンです。

> English documentation: [README.md](README.md)

## アーキテクチャ

- **OS 制御層（PowerShell）**: `scripts/` 配下のスクリプトが、Windows タスクスケジューラ登録、同期起動ラッパー、`netsh interface portproxy` および Windows Defender ファイアウォール設定を担当します。
- **LLM ランタイム制御層（Python）**: `src/foundry_daemon/` が `config/config.json` のバリデーション、Execution Provider (EP) の登録と検出（`discover_eps()`）、デバイス自動判定（`auto` / `npu` / `gpu` / `cpu`）、デバイス別モデル選択（`device_aliases`）、コンテキスト長・推論パラメータ制御、OpenAI 互換 Web サービスのライフサイクル管理を担当します。
- **Single Source of Truth (SSOT)**: PowerShell と Python の双方が同一の `config/config.json` を参照します。

## 前提条件

- Windows 11
- Python 3.11 以上
- [`uv`](https://docs.astral.sh/uv/)（依存関係・仮想環境管理）
- PowerShell 7 (`pwsh.exe`) または Windows PowerShell (`powershell.exe`)

## セットアップ

### クイックインストール（ワンライナー）

```powershell
irm https://raw.githubusercontent.com/Matan/foundry-local-winml-daemon/master/scripts/install.ps1 | iex
```

> **補足**: 未導入の場合は `uv` を自動インストールし、`%LOCALAPPDATA%\foundry-local-winml-daemon`（`$env:FOUNDRY_DAEMON_HOME` で変更可）へクローンして `uv sync --frozen` と `config/config.json` の初期作成を行います。

### 1. 手動での依存関係インストール

```powershell
uv sync
```

> **注意**: `foundry-local-sdk-winml` と通常の `foundry-local-sdk` は依存関係が競合するため、同一環境に両方インストールしないでください。

### 2. 設定ファイルの作成

テンプレートをコピーして環境に合わせて編集します。

```powershell
Copy-Item config\config.example.json config\config.json
```

主な設定項目（`config/config.json`）：

| セクション | キー | 説明 | デフォルト例 |
| :--- | :--- | :--- | :--- |
| `server` | `internal_host` / `internal_port` | SDK 内蔵 Web サービスのバインド先 | `127.0.0.1` / `8001` |
| `server` | `public_port` | LAN 公開用ポート（`portproxy` で転送） | `8000` |
| `runtime` | `device` | 使用デバイス (`auto` / `npu` / `gpu` / `cpu`)。`auto` の場合は `discover_eps()` の結果から `npu` → `gpu` → `cpu` の順で自動判定します。 | `auto` |
| `runtime` | `strict_device` | 指定デバイスのバリアントが無い場合にエラー終了するか | `false` |
| `runtime` | `log_level` | ログレベル (`DEBUG` / `INFO` / `WARNING` / `ERROR` / `CRITICAL`)。daemon（`foundry_daemon.log`）と SDK（`foundry.core<日付>.log`）の両方に適用され、どちらも `logging.dir` に出力されます。調査時は `DEBUG` にして daemon を再起動します。 | `INFO` |
| `model` | `alias` | デフォルトのカタログモデルエイリアス | `phi-4-mini` |
| `model` | `device_aliases` | デバイス別のモデルエイリアスマップ（`npu` / `gpu` / `cpu`） | `{"npu": "phi-4-mini", "gpu": "qwen2.5-7b-instruct"}` |
| `model` | `variant_id` | 明示的なバリアント ID（指定時は `alias` / `device_aliases` より優先） | `null` |
| `model` | `auto_download` | 未キャッシュ時に `model.download()` で自動ダウンロードするか | `true` |
| `parameters` | `context_length` | `genai_config.json` の `search.max_length` 上書き値（入力 + 出力のトークン数）。`null` はモデル本来の上限を使用し、それより大きい値は上限に丸められます。 | `null` |
| `parameters` | `max_tokens` | 適用されません（`genai_config.json` に対応する設定がないため）。API リクエストごとに `max_tokens` を指定してください。 | `null` |

## 運用方法

### ネットワーク設定（管理者権限が必要）

LAN 内の他ホストから `public_port` へアクセスできるよう、`portproxy` とファイアウォールルールを制御します。

```powershell
# 外部公開を有効化（デフォルト）
.\scripts\setup_network.ps1 -Action Enable

# 外部公開を無効化（portproxy 削除 + ファイアウォールルール無効化）
.\scripts\setup_network.ps1 -Action Disable

# ネットワーク設定を削除（portproxy 削除 + ファイアウォールルール削除）
.\scripts\setup_network.ps1 -Action Uninstall
```

特定のサブネットのみ許可する場合は `-RemoteAddress` を指定します：

```powershell
.\scripts\setup_network.ps1 -RemoteAddress "192.168.1.0/24"
```

### 手動起動（フォアグラウンドテスト）

```powershell
.\scripts\run_daemon.ps1
```

### タスクスケジューラ登録（システム起動時の自動起動）

> **重要（NPU ドライバアクセス）**: Intel NPU (Intel AI Boost) ドライバは Session 0 (`SYSTEM` アカウント) では初期化に失敗する場合があります。`register_task.ps1` は NPU ドライバアクセス権のあるローカルユーザーアカウントでタスクを登録します。

```powershell
# 登録
.\scripts\register_task.ps1

# 登録解除
.\scripts\register_task.ps1 -Unregister
```

### Windows サービス登録（対話ログオン不可の専用ユーザー）

[NSSM](https://nssm.cc/) を使用し、対話ログオン・RDP ログオンを禁止した専用の最小権限ユーザー（`foundry-daemon`）で Windows サービスとして登録することも可能です：

```powershell
# 登録（管理者権限の PowerShell で実行）
.\scripts\register_service.ps1

# 登録解除（-RemoveUser を付けると専用ユーザーも削除）
.\scripts\register_service.ps1 -Unregister -RemoveUser
```

> **重要（NPU 非対応）**: `register_service.ps1` で登録したサービスでは NPU は**動作しません**。専用の非対話ユーザーでは Intel NPU (Intel AI Boost) ドライバを初期化できないため、この方式では `runtime.device` が `npu`（または `auto` で NPU が選択される場合）であっても動作しません。NPU を使用する場合は、代わりにローカルユーザーアカウントで `register_task.ps1` を使用してください。

## API 利用例

起動後、LAN 内の他ホスト（またはローカル）から OpenAI 互換クライアントで接続できます。

```bash
# モデル一覧の取得
curl http://<Windows_IP>:8000/v1/models

# チャット補完リクエスト
curl http://<Windows_IP>:8000/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "phi-4-mini",
    "messages": [{"role": "user", "content": "こんにちは！"}],
    "stream": false
  }'
```
