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

- 提供七项交互菜单以及只读状态模式。
- 可恢复已记住的订阅/非 DeepSeek 模型。
- 使用专用的受管 DeepSeek 目录，同时保留用户自己的 `models.json`。
- 备份带有清单，且绝不会复制 `auth.json`。
- 对供应商切换和显式恢复提供可持久化的“已准备/已提交”恢复机制。
- 凭据状态仅显示是否存在，不显示密钥值或长度。
- 采用可识别引号的 TOML 编辑、无 BOM 的 UTF-8 输出，以及 Windows 路径/重解析点保护。

## Requirements / 环境要求

- Windows 10/11
- Windows PowerShell 5.1 or later
- Python 3.11+ with `tomllib`
- Codex CLI installed and available on `PATH`

- Windows 10/11。
- Windows PowerShell 5.1 或更高版本。
- Python 3.11+，并且可使用 `tomllib`。
- 已安装 Codex CLI，且其命令可在 `PATH` 中找到。

## Install / 安装

Download or clone this repository, then run:

下载或克隆本仓库后，运行以下命令：

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-api-switcher.ps1
```

Read-only status:

只查看当前状态：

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

1. 查看当前状态
2. 切换到 LanYi API 模式
3. 切换到 Codex 登录/默认模式
4. 在用户环境中设置 `LANYI_API_KEY`
5. 恢复最新备份
6. 切换到 DeepSeek API 模式
7. 在用户环境中设置 `DEEPSEEK_API_KEY`
0. 退出

By default, the script accepts the full key from the clipboard or masked manual entry; it never prints the key and, after a successful save, clears the captured clipboard value only if the clipboard still contains that same value. If saving fails or the clipboard was changed, it is not blindly cleared. Do not put real keys in issues, logs, examples, or commits.

脚本默认可从剪贴板读取完整密钥，也可使用掩码手动输入；它绝不会打印密钥，并且仅在保存成功且剪贴板仍包含该相同值时清除已捕获的剪贴板值。若保存失败或剪贴板已被更改，则不会盲目清空。请勿将真实密钥放入议题、日志、示例或提交中。

## Safe workflow / 安全使用流程

1. Run `-StatusOnly` first.
2. Set the required environment key through menu option 4 or 7.
3. Close active Codex work before switching routes.
4. Switch the route and restart Codex.
5. Verify status and model/provider identity locally.
6. Use option 5 if a manual rollback is required.

1. 先运行 `-StatusOnly`。
2. 通过菜单选项 4 或 7 设置所需的环境变量密钥。
3. 切换路由前关闭正在运行的 Codex 工作。
4. 切换路由并重启 Codex。
5. 在本地核验状态以及模型/供应商身份。
6. 如需手动回滚，请使用选项 5。

## Data safety / 数据安全

- New backups exclude `auth.json` and generic user `models.json`.
- State, manifests, and journals contain no credentials.
- Interrupted prepared operations recover to their safety backup.
- Incomplete backups are rejected by restore lookup.
- `-StatusOnly` reports recovery state but does not perform recovery.

- 新建备份会排除 `auth.json` 和通用用户 `models.json`。
- 状态、清单和日志均不包含凭据。
- 被中断且处于已准备状态的操作会恢复到其安全备份。
- 不完整备份会被恢复查找拒绝。
- `-StatusOnly` 会报告恢复状态，但不会执行恢复。

## DeepSeek compatibility / DeepSeek 兼容性

The bundled catalog contains `deepseek-v4-flash` and `deepseek-v4-pro`. Provider availability and accepted model IDs can change; verify that your actual endpoint supports these IDs. The catalog check renders models through the installed Codex CLI and does not send a paid model request.

随附目录包含 `deepseek-v4-flash` 和 `deepseek-v4-pro`。供应商可用性和可接受的模型 ID 可能变化；请确认你的实际端点支持这些 ID。目录检查通过已安装的 Codex CLI 渲染模型，不会发送付费模型请求。

## Tests / 测试

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-api-switcher.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-api-switcher-hardening.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-api-switcher-v2.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-cli-catalog.tests.ps1
```

All mutating tests use isolated temporary `CODEX_HOME` directories. The CLI catalog test requires an installed Codex CLI but sends no model request.

所有会修改状态的测试都使用相互隔离的临时 `CODEX_HOME` 目录。CLI 目录测试需要安装 Codex CLI，但不会发送模型请求。

## Limitations / 限制

- Windows-first; other platforms are not currently accepted.
- Python 3.11+ is required for semantic TOML validation.
- A hard kill during backup creation may leave a rejected `complete=false` directory for manual housekeeping.
- Live account/provider/network behavior is outside the automated test boundary.

- 目前以 Windows 为主，尚不接受其他平台。
- 语义化 TOML 校验需要 Python 3.11+。
- 在创建备份时被强制终止，可能留下一个会被拒绝的 `complete=false` 目录，需要手动清理。
- 真实账户、供应商和网络行为不在自动化测试边界内。

## Security / 安全

Read [SECURITY.md](SECURITY.md). Never publish API keys or `auth.json` in a GitHub issue.

请阅读 [SECURITY.md](SECURITY.md)。绝不要在 GitHub 议题中公开 API 密钥或 `auth.json`。

## Contributing / 贡献

Read [CONTRIBUTING.md](CONTRIBUTING.md). Pull requests must preserve secret redaction, isolated test homes, UTF-8 no-BOM output, and rollback guarantees.

请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。拉取请求必须保留密钥脱敏、隔离测试目录、无 BOM 的 UTF-8 输出和回滚保障。

## License

MIT — see [LICENSE](LICENSE).

采用 MIT 许可证，详见 [LICENSE](LICENSE)。
