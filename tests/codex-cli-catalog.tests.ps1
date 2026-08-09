$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$env:CODEX_API_SWITCHER_TEST_MODE = '1'
. (Join-Path $repoRoot 'codex-api-switcher.ps1')

$testCodexRoot = Join-Path ([IO.Path]::GetTempPath()) ('codex-cli-catalog-' + [guid]::NewGuid().ToString('N'))
$oldCodexHomeValue = [Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')
New-Item -ItemType Directory -Path $testCodexRoot | Out-Null

try {
    $codexCommand = Get-Command codex -CommandType Application -ErrorAction Stop | Select-Object -First 1
    if (-not $codexCommand) { throw 'Installed Codex CLI native application was not found.' }
    [IO.File]::WriteAllText((Join-Path $testCodexRoot 'config.toml'), 'model = "o4-mini"', [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $testCodexRoot 'auth.json'), '{"auth_mode":"chatgpt"}', [Text.UTF8Encoding]::new($false))
    $genericModels = Join-Path $testCodexRoot 'models.json'
    [IO.File]::WriteAllText($genericModels, '{"owner":"user","models":[{"slug":"private"}]}', [Text.UTF8Encoding]::new($false))
    $genericBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($genericModels))
    Set-DeepSeekMode -CodexHome $testCodexRoot -SkipExternalPreflight | Out-Null

    foreach ($relativeName in @('config.toml','api-switcher-state.json','api-switcher/deepseek-models.json')) {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $testCodexRoot $relativeName))
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            throw "Managed catalog acceptance artifact has a UTF-8 BOM: $relativeName"
        }
    }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($genericModels)) -ne $genericBefore) {
        throw 'DeepSeek catalog acceptance changed generic models.json.'
    }

    [Environment]::SetEnvironmentVariable('CODEX_HOME', $testCodexRoot, 'Process')
    $oldPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $codexCommand.Path debug models 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $oldPreference }
    if ($exitCode -ne 0) { throw "Codex rejected the managed model catalog: $($output -join ' ')" }

    $catalog = ($output -join [Environment]::NewLine) | ConvertFrom-Json
    $slugs = @($catalog.models | ForEach-Object { [string]$_.slug })
    if ($slugs -notcontains 'deepseek-v4-flash' -or $slugs -notcontains 'deepseek-v4-pro') {
        throw "Codex catalog output did not contain both managed DeepSeek models: $($slugs -join ', ')"
    }
    Write-Host 'PASS Codex CLI accepted and rendered both managed DeepSeek models.'
}
finally {
    [Environment]::SetEnvironmentVariable('CODEX_HOME', $oldCodexHomeValue, 'Process')
    Remove-Item -LiteralPath $testCodexRoot -Recurse -Force -ErrorAction SilentlyContinue
}
