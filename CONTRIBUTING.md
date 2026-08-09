# Contributing

## Development environment

- Windows PowerShell 5.1+
- Python 3.11+ with `tomllib`
- Codex CLI for the local catalog acceptance test

## Safety rules

- Never use real API keys or a real `~/.codex` in tests.
- Every mutating test must set a GUID-isolated temporary `CODEX_HOME`.
- Do not add `auth.json` to backups, fixtures, logs, or commits.
- Preserve UTF-8 without BOM, semantic TOML validation, typed allowlists, and rollback/recovery behavior.

## Before opening a pull request

Run all four test scripts listed in README. Explain the behavior change, RED/GREEN evidence for bug fixes, safety impact, and any unverified external boundary.
