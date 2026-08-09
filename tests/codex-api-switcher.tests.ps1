$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repoRoot "codex-api-switcher.ps1"
$env:CODEX_API_SWITCHER_TEST_MODE = "1"

if (-not (Test-Path -LiteralPath $scriptPath)) {
    throw "Expected script at $scriptPath"
}

. $scriptPath

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param(
        $Expected,
        $Actual,
        [string]$Message
    )
    if ($Expected -ne $Actual) {
        throw "$Message Expected=[$Expected] Actual=[$Actual]"
    }
}

function New-TestCodexHome {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-api-switcher-test-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $root | Out-Null
    return $root
}

function Write-TestFiles {
    param([string]$CodexHome)

    @'
model = "gpt-5.6-sol"
model_provider = "lanyi"

[plugins."documents@openai-primary-runtime"]
enabled = true

[model_providers.lanyi]
name = "LanYi"
base_url = "https://lanyiapi.com/v1"
wire_api = "responses"
env_key = "LANYI_API_KEY"
'@ | Set-Content -LiteralPath (Join-Path $CodexHome "config.toml") -Encoding UTF8

    '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-test-redacted-value-1234567890"}' |
        Set-Content -LiteralPath (Join-Path $CodexHome "auth.json") -Encoding UTF8
}

function Write-Utf8NoBomText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Value
    )

    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Value, $encoding)
}

function Test-StatusDetection {
    $codexHome = New-TestCodexHome
    try {
        Write-TestFiles -CodexHome $codexHome
        $status = Get-CodexApiSwitcherStatus -CodexHome $codexHome

        Assert-Equal "gpt-5.6-sol" $status.Model "model should be detected."
        Assert-Equal "lanyi" $status.ModelProvider "model_provider should be detected."
        Assert-True $status.HasLanYiProviderSection "LanYi provider section should be detected."
        Assert-Equal "apikey" $status.AuthMode "auth mode should be read from auth.json."
        Assert-True $status.AuthJsonOpenAiKey.Exists "OPENAI_API_KEY should be detected in auth.json."
        Assert-True ($status.AuthJsonOpenAiKey.PSObject.Properties.Name -notcontains "Length") "secret length should not be exposed."
        Assert-True ($status.AuthJsonOpenAiKey.PSObject.Properties.Name -notcontains "Value") "secret value property should not exist."
    }
    finally {
        Remove-Item -LiteralPath $codexHome -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-SecretSummary {
    $summary = Get-SecretSummary -Value "abc123"
    Assert-True $summary.Exists "secret should be marked present."
    Assert-True ($summary.PSObject.Properties.Name -notcontains "Length") "secret length should never be returned."
    Assert-True ($summary.PSObject.Properties.Name -notcontains "Value") "secret value property should never be returned."

    $missing = Get-SecretSummary -Value $null
    Assert-True (-not $missing.Exists) "missing secret should be marked absent."
    Assert-True ($missing.PSObject.Properties.Name -notcontains "Length") "missing secret length should not be returned."
}

function Test-BackupAndRestoreLatest {
    $codexHome = New-TestCodexHome
    try {
        Write-TestFiles -CodexHome $codexHome
        $originalConfig = Get-Content -Raw -LiteralPath (Join-Path $codexHome "config.toml")
        $backupPath = New-CodexApiSwitcherBackup -CodexHome $codexHome
        Assert-True (Test-Path -LiteralPath (Join-Path $backupPath "config.toml")) "backup should contain config.toml."
        Assert-True (Test-Path -LiteralPath (Join-Path $backupPath "backup-manifest.json")) "backup should contain a manifest."
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $backupPath "auth.json"))) "backup should not contain auth.json."

        "changed config" | Set-Content -LiteralPath (Join-Path $codexHome "config.toml") -Encoding UTF8
        "changed auth" | Set-Content -LiteralPath (Join-Path $codexHome "auth.json") -Encoding UTF8

        Restore-LatestCodexApiSwitcherBackup -CodexHome $codexHome | Out-Null
        Assert-Equal $originalConfig (Get-Content -Raw -LiteralPath (Join-Path $codexHome "config.toml")) "config should be restored."
        Assert-Equal "changed auth`r`n" (Get-Content -Raw -LiteralPath (Join-Path $codexHome "auth.json")) "restore should not rewrite auth.json."
    }
    finally {
        Remove-Item -LiteralPath $codexHome -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-SetCodexLoginModeRemovesOnlyLanYiConfig {
    $codexHome = New-TestCodexHome
    try {
        Write-TestFiles -CodexHome $codexHome
        '{"auth_mode":"chatgpt"}' | Set-Content -LiteralPath (Join-Path $codexHome "auth.json") -Encoding UTF8
        Set-CodexLoginMode -CodexHome $codexHome -SkipExternalPreflight | Out-Null

        $config = Get-Content -Raw -LiteralPath (Join-Path $codexHome "config.toml")
        Assert-True ($config -notmatch 'model_provider\s*=\s*"lanyi"') "LanYi model_provider override should be removed."
        Assert-True ($config -match '\[model_providers\.lanyi\]') "Inactive LanYi provider metadata may remain."
        Assert-True ($config -match '\[plugins\."documents@openai-primary-runtime"\]') "plugin section should remain."
        Assert-True ($config -match 'enabled\s*=\s*true') "plugin setting should remain."
        Assert-True (Test-Path -LiteralPath (Join-Path $codexHome "auth.json")) "auth.json should not be deleted."
    }
    finally {
        Remove-Item -LiteralPath $codexHome -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-SetLanYiModeAddsProviderConfig {
    $codexHome = New-TestCodexHome
    try {
        @'
model = "gpt-5.6-sol"

[plugins."documents@openai-primary-runtime"]
enabled = true
'@ | Set-Content -LiteralPath (Join-Path $codexHome "config.toml") -Encoding UTF8

        Set-LanYiMode -CodexHome $codexHome -SkipExternalPreflight | Out-Null

        $config = Get-Content -Raw -LiteralPath (Join-Path $codexHome "config.toml")
        Assert-True ($config -match 'model_provider\s*=\s*"lanyi"') "LanYi model_provider should be added."
        Assert-True ($config -match '\[model_providers\.lanyi\]') "LanYi provider section should be added."
        Assert-True ($config -match 'base_url\s*=\s*"https://lanyiapi.com/v1"') "LanYi base URL should be set."
        Assert-True ($config -match 'env_key\s*=\s*"LANYI_API_KEY"') "LanYi env key should be set."
        Assert-True ($config -match '\[plugins\."documents@openai-primary-runtime"\]') "plugin section should remain."
    }
    finally {
        Remove-Item -LiteralPath $codexHome -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-SwitchingPreservesUtf8WithoutBomChinesePaths {
    $codexHome = New-TestCodexHome
    try {
        $configPath = Join-Path $codexHome "config.toml"
        $userName = ([string][char]0x65E0) + ([string][char]0x754F) + "pro16" + ([string][char]0x7684) + "zenith"
        $projectName = ([string][char]0x4E2D) + ([string][char]0x6587) + ([string][char]0x9879) + ([string][char]0x76EE)
        $original = @"
model = "gpt-5.6-sol"

[projects.'c:\users\$userName\documents\codex\$projectName']
trust_level = "trusted"
"@
        Write-Utf8NoBomText -Path $configPath -Value $original
        Write-Utf8NoBomText -Path (Join-Path $codexHome "auth.json") -Value '{"auth_mode":"chatgpt"}'

        Set-LanYiMode -CodexHome $codexHome -SkipExternalPreflight | Out-Null
        Set-LanYiMode -CodexHome $codexHome -SkipExternalPreflight | Out-Null

        $bytes = [System.IO.File]::ReadAllBytes($configPath)
        $hasUtf8Bom = $bytes.Length -ge 3 -and
            $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        Assert-True (-not $hasUtf8Bom) "Switched config should be UTF-8 without BOM."

        $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $config = $utf8.GetString($bytes)
        Assert-Equal 1 ([regex]::Matches($config, '(?m)^\s*model_provider\s*=')).Count "model_provider should not be duplicated."
        Assert-Equal 1 ([regex]::Matches($config, '(?m)^\s*\[model_providers\.lanyi\]\s*$')).Count "LanYi provider table should not be duplicated."

        Set-CodexLoginMode -CodexHome $codexHome -SkipExternalPreflight | Out-Null
        $bytes = [System.IO.File]::ReadAllBytes($configPath)
        $hasUtf8Bom = $bytes.Length -ge 3 -and
            $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        Assert-True (-not $hasUtf8Bom) "Login-mode config should be UTF-8 without BOM."

        $config = $utf8.GetString($bytes)
        Assert-True ($config.Contains($userName)) "Chinese user path should remain valid UTF-8 after switching."
        Assert-True ($config.Contains($projectName)) "Chinese project name should remain valid UTF-8 after switching."
    }
    finally {
        Remove-Item -LiteralPath $codexHome -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-EnvironmentSecretSourcesDoNotExposeValues {
    $name = "CODEX_API_SWITCHER_TEST_SECRET"
    $oldValue = [Environment]::GetEnvironmentVariable($name, "Process")
    try {
        [Environment]::SetEnvironmentVariable($name, "super-secret-value", "Process")
        $summary = Get-EnvironmentSecretSources -Name $name
        Assert-True $summary.Process.Exists "process env var should be detected."
        Assert-True ($summary.Process.PSObject.Properties.Name -notcontains "Length") "process env var length should not be exposed."
        Assert-True ($summary.Process.PSObject.Properties.Name -notcontains "Value") "process env var value property should not exist."
    }
    finally {
        [Environment]::SetEnvironmentVariable($name, $oldValue, "Process")
    }
}

function Test-SetLanYiApiKeyEnvironmentSupportsProcessScopeForTests {
    $oldValue = [Environment]::GetEnvironmentVariable("LANYI_API_KEY", "Process")
    try {
        Set-LanYiApiKeyEnvironment -ApiKey "test-lanyi-key" -Scope "Process"
        $summary = Get-EnvironmentSecretSources -Name "LANYI_API_KEY"
        Assert-True $summary.Process.Exists "LANYI_API_KEY should be set in process scope."
        Assert-True ($summary.Process.PSObject.Properties.Name -notcontains "Length") "LANYI_API_KEY process length should not be exposed."
        Assert-True ($summary.Process.PSObject.Properties.Name -notcontains "Value") "LANYI_API_KEY value property should not exist."
    }
    finally {
        [Environment]::SetEnvironmentVariable("LANYI_API_KEY", $oldValue, "Process")
    }
}

$tests = @(
    "Test-SecretSummary",
    "Test-StatusDetection",
    "Test-BackupAndRestoreLatest",
    "Test-SetCodexLoginModeRemovesOnlyLanYiConfig",
    "Test-SetLanYiModeAddsProviderConfig",
    "Test-SwitchingPreservesUtf8WithoutBomChinesePaths",
    "Test-EnvironmentSecretSourcesDoNotExposeValues",
    "Test-SetLanYiApiKeyEnvironmentSupportsProcessScopeForTests"
)

$passed = 0
foreach ($test in $tests) {
    & $test
    Write-Host "PASS $test"
    $passed++
}

Write-Host "All $passed tests passed."
