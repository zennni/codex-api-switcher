# Codex API Switcher

A safety-focused Windows PowerShell switcher for Codex subscription login, LanYi API, and DeepSeek API routes.

一个面向 Windows 的安全型 Codex 路由切换器，可在 Codex 订阅登录、LanYi API 与 DeepSeek API 之间切换。

> Community-maintained and not affiliated with OpenAI, DeepSeek, or LanYi.
> 本项目由社区维护，与 OpenAI、DeepSeek 或 LanYi 无隶属关系。

## Features / 功能

- Seven-option interactive menu plus status-only mode.
- Restores remembered subscription/non-DeepSeek models.
- Dedicated managed DeepSeek catalog; preserves user `models.json`.
- Manifested backups that never copy `auth.json`.
- Durable prepared/committed recovery for provider switches and explicit restores.
- Presence-only credential status; no key values or lengths are displayed.
- Quote-aware TOML editing, UTF-8 without BOM, and Windows path/reparse safeguards.

## Requirements / 环境要求

- Windows 10/11
- Windows PowerShell 5.1 or later
- Python 3.11+ with `tomllib`
- Codex CLI installed and available on `PATH`

## Install / 安装

Download or clone this repository, then run:

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-api-switcher.ps1
```

Read-only status:

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-api-switcher.ps1 -StatusOnly
```

## Menu / 菜单

1. View current status
2. Switch to LanYi API mode
3. Switch to Codex login/default mode
4. Set `LANYI_API_KEY` in the user environment
5. Restore latest backup
6. Switch to DeepSeek API mode
7. Set `DEEPSEEK_API_KEY` in the user environment
0. Exit

API keys are entered through secure input and are not printed. Do not put real keys in issues, logs, examples, or commits.

## Safe workflow / 安全使用流程

1. Run `-StatusOnly` first.
2. Set the required environment key through menu option 4 or 7.
3. Close active Codex work before switching routes.
4. Switch the route and restart Codex.
5. Verify status and model/provider identity locally.
6. Use option 5 if a manual rollback is required.

## Data safety / 数据安全

- New backups exclude `auth.json` and generic user `models.json`.
- State, manifests, and journals contain no credentials.
- Interrupted prepared operations recover to their safety backup.
- Incomplete backups are rejected by restore lookup.
- `-StatusOnly` reports recovery state but does not perform recovery.

## DeepSeek compatibility / DeepSeek 兼容性

The bundled catalog contains `deepseek-v4-flash` and `deepseek-v4-pro`. Provider availability and accepted model IDs can change; verify that your actual endpoint supports these IDs. The catalog check renders models through the installed Codex CLI and does not send a paid model request.

## Tests / 测试

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-api-switcher.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-api-switcher-hardening.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-api-switcher-v2.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-cli-catalog.tests.ps1
```

All mutating tests use isolated temporary `CODEX_HOME` directories. The CLI catalog test requires an installed Codex CLI but sends no model request.

## Limitations / 限制

- Windows-first; other platforms are not currently accepted.
- Python 3.11+ is required for semantic TOML validation.
- A hard kill during backup creation may leave a rejected `complete=false` directory for manual housekeeping.
- Live account/provider/network behavior is outside the automated test boundary.

## Security / 安全

Read [SECURITY.md](SECURITY.md). Never publish API keys or `auth.json` in a GitHub issue.

## Contributing / 贡献

Read [CONTRIBUTING.md](CONTRIBUTING.md). Pull requests must preserve secret redaction, isolated test homes, UTF-8 no-BOM output, and rollback guarantees.

## License

MIT — see [LICENSE](LICENSE).
