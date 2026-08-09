param(
    [ValidateSet('All', 'ParsingState', 'Transactions', 'Task2Review', 'Task2Semantic', 'Task2StageLeak')]
    [string]$Group = 'All'
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repoRoot 'codex-api-switcher.ps1'
$env:CODEX_API_SWITCHER_TEST_MODE = '1'
. $scriptPath

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) { throw "$Message Expected=[$Expected] Actual=[$Actual]" }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern, [string]$Message)
    $caught = $null
    try { & $Action } catch { $caught = $_ }
    if ($null -eq $caught) { throw "$Message Expected an exception." }
    if ($caught.Exception.Message -notmatch $Pattern) {
        throw "$Message Wrong exception: $($caught.Exception.Message)"
    }
}

function Write-Utf8Text {
    param([string]$Path, [string]$Text)
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function New-TestHome {
    param(
        [ValidateSet('Codex', 'LanYi', 'DeepSeek')][string]$Mode = 'Codex',
        [string]$Model = 'o4-mini',
        [string]$AuthMode = 'chatgpt',
        [switch]$CustomCatalog
    )
    $root = Join-Path ([IO.Path]::GetTempPath()) ('codex-switcher-hardening-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null
    $provider = if ($Mode -eq 'LanYi') { "model_provider = `"lanyi`"`r`n" } elseif ($Mode -eq 'DeepSeek') { "model_provider = `"deepseek`"`r`n" } else { '' }
    $catalog = if ($Mode -eq 'DeepSeek') { "model_catalog_json = `"$($root.Replace('\','/'))/models.json`"`r`n" } else { '' }
    $activeModel = if ($Mode -eq 'DeepSeek') { 'deepseek-v4-flash' } else { $Model }
    $config = @"
model = "$activeModel"
$provider$catalog
[plugins."documents@openai-primary-runtime"]
enabled = true

[[mcp_servers.sample.targets]] # keep this array table
name = "中文项目"

[model_providers.lanyi]
name = "LanYi"
base_url = "https://lanyiapi.com/v1"
wire_api = "responses"
env_key = "LANYI_API_KEY"

[model_providers.deepseek]
name = "DeepSeek"
base_url = "https://api.deepseek.com/"
wire_api = "responses"
env_key = "DEEPSEEK_API_KEY"
"@
    Write-Utf8Text -Path (Join-Path $root 'config.toml') -Text $config
    Write-Utf8Text -Path (Join-Path $root 'auth.json') -Text (ConvertTo-Json @{ auth_mode = $AuthMode; token = 'fixture-token-never-print' } -Compress)
    if ($CustomCatalog) {
        Write-Utf8Text -Path (Join-Path $root 'models.json') -Text '{"custom":"keep-byte-for-byte","models":[]}'
    }
    return $root
}

function Remove-TestHome {
    param([string]$Path)
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-FileBytesBase64 {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    return [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))
}

function Assert-NoBom {
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    Assert-True (-not $hasBom) "$Path must be UTF-8 without BOM."
}

function Assert-Route {
    param([string]$CodexHome, [string]$Model, [AllowNull()][string]$Provider, [bool]$HasCatalog)
    $status = Get-CodexApiSwitcherStatus -CodexHome $CodexHome
    Assert-Equal $Model $status.Model 'Unexpected model.'
    if ([string]::IsNullOrEmpty($Provider)) {
        Assert-True ([string]::IsNullOrEmpty([string]$status.ModelProvider)) 'Unexpected provider override.'
    }
    else { Assert-Equal $Provider $status.ModelProvider 'Unexpected provider.' }
    $config = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $CodexHome 'config.toml')
    Assert-Equal $HasCatalog ([regex]::IsMatch($config, '(?m)^\s*model_catalog_json\s*=')) 'Unexpected catalog route.'
    Assert-Equal 1 ([regex]::Matches($config, '(?m)^\s*model\s*=').Count) 'model must be unique.'
    Assert-True ([regex]::Matches($config, '(?m)^\s*model_provider\s*=').Count -le 1) 'model_provider must be unique.'
}

function Test-SecretSummariesArePresenceOnly {
    $summary = Get-SecretSummary -Value 'secret-value'
    Assert-True $summary.Exists 'Secret presence should be detected.'
    Assert-True ($summary.PSObject.Properties.Name -notcontains 'Length') 'Secret length must not be exposed.'
    Assert-True ($summary.PSObject.Properties.Name -notcontains 'Value') 'Secret value property must not exist.'
}

function Test-TomlEditorPreservesArrayTablesAndRemovesDuplicates {
    $testHome = New-TestHome
    try {
        $path = Join-Path $testHome 'config.toml'
        $lines = @(Get-Content -Encoding UTF8 -LiteralPath $path)
        $lines = @('model_provider = "wrong"', 'model_provider = "also-wrong"') + $lines
        $lines = Set-OrReplaceUniqueTopLevelTomlValue -Lines $lines -Name 'model_provider' -Value 'lanyi'
        Write-Utf8NoBomLines -Path $path -Lines $lines
        $result = Get-Content -Raw -Encoding UTF8 -LiteralPath $path
        Assert-Equal 1 ([regex]::Matches($result, '(?m)^\s*model_provider\s*=').Count) 'Duplicate provider keys must be removed.'
        Assert-True ($result -match '(?m)^\[\[mcp_servers\.sample\.targets\]\]\s*# keep this array table\r?$') 'Array table must survive.'
        Assert-True ($result.Contains('中文项目')) 'Chinese content must survive.'
        Assert-NoBom -Path $path
        Test-TomlFile -Path $path | Out-Null
    }
    finally { Remove-TestHome $testHome }
}

function Test-InvalidTomlAbortsBeforeBackup {
    $testHome = New-TestHome
    try {
        $path = Join-Path $testHome 'config.toml'
        Write-Utf8Text -Path $path -Text "model = `"one`"`nmodel = `"two`"`n"
        $before = Get-FileBytesBase64 $path
        Assert-Throws { Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'TOML|tomllib|duplicate' 'Invalid source TOML must be rejected.'
        Assert-Equal $before (Get-FileBytesBase64 $path) 'Rejected source must remain unchanged.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $testHome 'backups\api-switcher'))) 'No backup should be created after failed preflight.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-DestinationInvariantUsesSemanticRoutingValues {
    $testHome = New-TestHome -Mode LanYi -Model 'o\u0034-mini'
    try {
        $lexical = (Get-CodexApiSwitcherStatus -CodexHome $testHome).Model
        $semantic = Get-CodexTomlSemanticTopLevelValue -Path (Join-Path $testHome 'config.toml') -Name 'model'
        Assert-True ($lexical -ne $semantic) 'Fixture must distinguish lexical and semantic model values.'
        Assert-Throws {
            Assert-ModeInvariants -CodexHome $testHome -Mode LanYi -ExpectedModel 'o\u0034-mini'
        } 'TOML top-level.*model.*mismatch' 'Destination invariant must compare the semantic model value.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-DestinationInvariantUsesSemanticModelProvider {
    $testHome = New-TestHome -Mode LanYi
    try {
        $path = Join-Path $testHome 'config.toml'
        $config = Get-Content -Raw -Encoding UTF8 -LiteralPath $path
        Write-Utf8Text -Path $path -Text ($config -replace 'model_provider = "lanyi"', 'model_provider = "\u0064eepseek"')
        Assert-Equal 'deepseek' (Get-CodexTomlSemanticTopLevelValue -Path $path -Name 'model_provider') 'Fixture must set a semantically different provider.'
        Assert-Throws {
            Assert-ModeInvariants -CodexHome $testHome -Mode LanYi -ExpectedModel 'o4-mini'
        } 'TOML top-level.*model_provider.*mismatch' 'Destination invariant must compare model_provider semantically.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-DestinationInvariantUsesSemanticModelCatalog {
    $testHome = New-TestHome -Mode DeepSeek
    try {
        $path = Join-Path $testHome 'config.toml'
        [IO.File]::Copy((Get-DeepSeekModelCatalogSourcePath), (Join-Path $testHome 'models.json'), $true)
        $config = Get-Content -Raw -Encoding UTF8 -LiteralPath $path
        Write-Utf8Text -Path $path -Text ($config -replace '(?m)^model_catalog_json\s*=.*$', 'model_catalog_json = "C:/invalid\u002dmodels.json"')
        Assert-Equal 'C:/invalid-models.json' (Get-CodexTomlSemanticTopLevelValue -Path $path -Name 'model_catalog_json') 'Fixture must set a semantically different catalog path.'
        Assert-Throws {
            Assert-ModeInvariants -CodexHome $testHome -Mode DeepSeek -ExpectedModel 'deepseek-v4-flash'
        } 'TOML top-level.*model_catalog_json.*mismatch' 'Destination invariant must compare model_catalog_json semantically.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-InvalidStagedTomlIsRemoved {
    $testHome = New-TestHome
    try {
        $desired = @{ 'config.toml' = 'model = "unterminated' }
        Assert-Throws {
            Invoke-CodexApiSwitcherTransaction -CodexHome $testHome -DesiredFiles $desired -OperationName 'Invalid staged TOML test' -Verify {} | Out-Null
        } 'Invalid TOML' 'Invalid staged TOML must fail validation.'
        $stages = @(Get-ChildItem -LiteralPath $testHome -Force -File -Filter '.config.toml.stage-*')
        Assert-Equal 0 $stages.Count 'Invalid staged TOML must not leak stage files.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-CodexAuthPreflightIsNonMutating {
    $testHome = New-TestHome -Mode DeepSeek -AuthMode apikey -CustomCatalog
    try {
        $configBefore = Get-FileBytesBase64 (Join-Path $testHome 'config.toml')
        $modelsBefore = Get-FileBytesBase64 (Join-Path $testHome 'models.json')
        Assert-Throws { Set-CodexLoginMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'codex login|chatgpt' 'Subscription switch must require ChatGPT auth.'
        Assert-Equal $configBefore (Get-FileBytesBase64 (Join-Path $testHome 'config.toml')) 'Config changed despite failed auth preflight.'
        Assert-Equal $modelsBefore (Get-FileBytesBase64 (Join-Path $testHome 'models.json')) 'Catalog changed despite failed auth preflight.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $testHome 'backups\api-switcher'))) 'Failed auth preflight must not create a backup.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-DeepSeekLanYiCodexRestoresSavedModels {
    $testHome = New-TestHome -Mode Codex -Model 'o4-mini'
    try {
        Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-Route -CodexHome $testHome -Model 'deepseek-v4-flash' -Provider 'deepseek' -HasCatalog $true
        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-Route -CodexHome $testHome -Model 'o4-mini' -Provider 'lanyi' -HasCatalog $false
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $testHome 'models.json'))) 'Managed DeepSeek catalog must be removed in LanYi mode.'
        Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Set-CodexLoginMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-Route -CodexHome $testHome -Model 'o4-mini' -Provider $null -HasCatalog $false
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $testHome 'models.json'))) 'Managed DeepSeek catalog must be removed in Codex mode.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-LegacyStateFallsBackOnce {
    $testHome = New-TestHome -Mode DeepSeek
    try {
        Remove-Item -LiteralPath (Join-Path $testHome 'api-switcher-state.json') -Force -ErrorAction SilentlyContinue
        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-Route -CodexHome $testHome -Model 'gpt-5.6-sol' -Provider 'lanyi' -HasCatalog $false
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $testHome 'api-switcher-state.json') | ConvertFrom-Json
        Assert-Equal 2 $state.schema_version 'State schema version mismatch.'
        Assert-Equal 'gpt-5.6-sol' $state.last_models.non_deepseek 'V2 fallback must be persisted.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-FullTransitionMatrix {
    $cases = @(
        @{ Source = 'Codex'; Target = 'Codex'; Model = 'o4-mini'; Provider = $null; Catalog = $false },
        @{ Source = 'Codex'; Target = 'LanYi'; Model = 'o4-mini'; Provider = 'lanyi'; Catalog = $false },
        @{ Source = 'Codex'; Target = 'DeepSeek'; Model = 'deepseek-v4-flash'; Provider = 'deepseek'; Catalog = $true },
        @{ Source = 'LanYi'; Target = 'Codex'; Model = 'gpt-5.6-sol'; Provider = $null; Catalog = $false },
        @{ Source = 'LanYi'; Target = 'LanYi'; Model = 'o4-mini'; Provider = 'lanyi'; Catalog = $false },
        @{ Source = 'LanYi'; Target = 'DeepSeek'; Model = 'deepseek-v4-flash'; Provider = 'deepseek'; Catalog = $true },
        @{ Source = 'DeepSeek'; Target = 'Codex'; Model = 'gpt-5.6-sol'; Provider = $null; Catalog = $false },
        @{ Source = 'DeepSeek'; Target = 'LanYi'; Model = 'gpt-5.6-sol'; Provider = 'lanyi'; Catalog = $false },
        @{ Source = 'DeepSeek'; Target = 'DeepSeek'; Model = 'deepseek-v4-flash'; Provider = 'deepseek'; Catalog = $true }
    )
    foreach ($case in $cases) {
        $testHome = New-TestHome -Mode $case.Source -Model 'o4-mini'
        try {
            switch ($case.Target) {
                'Codex' { Set-CodexLoginMode -CodexHome $testHome -SkipExternalPreflight | Out-Null }
                'LanYi' { Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null }
                'DeepSeek' { Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null }
            }
            Assert-Route -CodexHome $testHome -Model $case.Model -Provider $case.Provider -HasCatalog $case.Catalog
        }
        finally { Remove-TestHome $testHome }
    }
}

function Test-BackupManifestV2ExcludesAuthAndGenericCatalog {
    $testHome = New-TestHome -CustomCatalog
    try {
        $modelsPath = Join-Path $testHome 'models.json'
        $originalModels = Get-FileBytesBase64 $modelsPath
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome
        Assert-True (Test-Path -LiteralPath (Join-Path $backup 'backup-manifest.json')) 'Backup manifest is required.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $backup 'auth.json'))) 'New backup must not copy auth.json.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $backup 'models.json'))) 'New V2 backup must not copy generic models.json.'
        Write-Utf8Text -Path $modelsPath -Text '{"changed":true}'
        $changedModels = Get-FileBytesBase64 $modelsPath
        Restore-CodexApiSwitcherBackup -CodexHome $testHome -BackupPath $backup | Out-Null
        Assert-Equal $changedModels (Get-FileBytesBase64 $modelsPath) 'V2 restore changed generic models.json.'
        Assert-True ($originalModels -ne (Get-FileBytesBase64 $modelsPath)) 'V2 restore unexpectedly restored generic models.json.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-RestoreSkipsIncompleteNewestBackup {
    $testHome = New-TestHome -Model 'o4-mini'
    try {
        $valid = New-CodexApiSwitcherBackup -CodexHome $testHome
        Start-Sleep -Milliseconds 20
        $root = Split-Path -Parent $valid
        $invalid = Join-Path $root ('99999999-999999-ffff-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $invalid | Out-Null
        Write-Utf8Text -Path (Join-Path $invalid 'backup-manifest.json') -Text '{"schema_version":1,"complete":false,"files":{}}'
        Write-Utf8Text -Path (Join-Path $testHome 'config.toml') -Text 'model = "changed"'
        $restored = Restore-LatestCodexApiSwitcherBackup -CodexHome $testHome
        Assert-Equal $valid $restored 'Restore must skip incomplete newest backup.'
        Assert-Route -CodexHome $testHome -Model 'o4-mini' -Provider $null -HasCatalog $false
    }
    finally { Remove-TestHome $testHome }
}

function Test-RestoreSkipsCorruptManifestAndSupportsLegacyBackup {
    $testHome = New-TestHome -Model 'o4-mini' -CustomCatalog
    try {
        $backupRoot = Join-Path $testHome 'backups\api-switcher'
        New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
        $legacy = Join-Path $backupRoot '20200101-legacy'
        New-Item -ItemType Directory -Path $legacy | Out-Null
        Copy-Item -LiteralPath (Join-Path $testHome 'config.toml') -Destination (Join-Path $legacy 'config.toml')
        $corrupt = Join-Path $backupRoot '99999999-corrupt'
        New-Item -ItemType Directory -Path $corrupt | Out-Null
        Copy-Item -LiteralPath (Join-Path $testHome 'config.toml') -Destination (Join-Path $corrupt 'config.toml')
        $entries = @(
            @{ name = 'config.toml'; exists = $true; sha256 = ('0' * 64) },
            @{ name = 'models.json'; exists = $false; sha256 = $null },
            @{ name = 'api-switcher-state.json'; exists = $false; sha256 = $null }
        )
        Write-Utf8Text -Path (Join-Path $corrupt 'backup-manifest.json') -Text ((@{ schema_version = 1; complete = $true; files = $entries } | ConvertTo-Json -Depth 8))
        $customBefore = Get-FileBytesBase64 (Join-Path $testHome 'models.json')
        Write-Utf8Text -Path (Join-Path $testHome 'config.toml') -Text 'not valid TOML'
        $restored = Restore-LatestCodexApiSwitcherBackup -CodexHome $testHome
        Assert-Equal $legacy $restored 'Restore must skip corrupt manifested backup and accept valid legacy config.'
        Assert-Route -CodexHome $testHome -Model 'o4-mini' -Provider $null -HasCatalog $false
        Assert-Equal $customBefore (Get-FileBytesBase64 (Join-Path $testHome 'models.json')) 'Legacy backup absence must not delete models.json.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-ManifestV2RestoreRestoresManagedAbsenceExactly {
    $testHome = New-TestHome -Model 'o4-mini'
    try {
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome
        Write-Utf8Text -Path (Join-Path $testHome 'models.json') -Text '{"temporary":true}'
        Write-Utf8Text -Path (Join-Path $testHome 'api-switcher-state.json') -Text '{"schema_version":1,"last_non_deepseek_model":"x","last_subscription_model":"x"}'
        New-Item -ItemType Directory -Path (Join-Path $testHome 'api-switcher') -Force | Out-Null
        Write-Utf8Text -Path (Join-Path $testHome 'api-switcher/deepseek-models.json') -Text '{"temporary":true}'
        Restore-CodexApiSwitcherBackup -CodexHome $testHome -BackupPath $backup | Out-Null
        Assert-True (Test-Path -LiteralPath (Join-Path $testHome 'models.json')) 'V2 manifest restore must preserve unrecorded generic models.json.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher-state.json'))) 'Manifest restore must remove state that was originally absent.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/deepseek-models.json'))) 'Manifest restore must remove dedicated catalog that was originally absent.'
    }
    finally { Remove-TestHome $testHome }
}

function Test-InjectedFailureRollsBackExactPresence {
    $testHome = New-TestHome -CustomCatalog
    try {
        $configBefore = Get-FileBytesBase64 (Join-Path $testHome 'config.toml')
        $modelsBefore = Get-FileBytesBase64 (Join-Path $testHome 'models.json')
        $stateBefore = Get-FileBytesBase64 (Join-Path $testHome 'api-switcher-state.json')
        $env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE = '1'
        Assert-Throws { Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'Injected|rollback' 'Injected failure must escape after rollback.'
        Assert-Equal $configBefore (Get-FileBytesBase64 (Join-Path $testHome 'config.toml')) 'Config rollback was not byte-exact.'
        Assert-Equal $modelsBefore (Get-FileBytesBase64 (Join-Path $testHome 'models.json')) 'Catalog rollback was not byte-exact.'
        Assert-Equal $stateBefore (Get-FileBytesBase64 (Join-Path $testHome 'api-switcher-state.json')) 'State presence was not restored.'
    }
    finally {
        Remove-Item Env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE -ErrorAction SilentlyContinue
        Remove-TestHome $testHome
    }
}

function Test-LockContentionIsNonMutating {
    $testHome = New-TestHome
    $lock = $null
    try {
        $configBefore = Get-FileBytesBase64 (Join-Path $testHome 'config.toml')
        $lock = Enter-CodexApiSwitcherLock -CodexHome $testHome
        Assert-Throws { Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'lock|another|running' 'Concurrent mutation must be rejected.'
        Assert-Equal $configBefore (Get-FileBytesBase64 (Join-Path $testHome 'config.toml')) 'Lock contention changed config.'
    }
    finally {
        if ($lock) { Exit-CodexApiSwitcherLock -Lock $lock }
        Remove-TestHome $testHome
    }
}

function Test-PublicEntrypointAndCatalogArePortableAndTruthful {
    $script = Get-Content -Raw -Encoding UTF8 -LiteralPath $scriptPath
    Assert-True ($script -notmatch '2026-07-20|FromBase64String') 'Public script must not embed the old external absolute path.'
    $catalogPath = Join-Path $repoRoot 'deepseek-models.json'
    Assert-True (Test-Path -LiteralPath $catalogPath -PathType Leaf) 'Local DeepSeek catalog is required.'
    $catalogText = Get-Content -Raw -Encoding UTF8 -LiteralPath $catalogPath
    Assert-True ($catalogText -notmatch 'GPT-5|based on GPT') 'Catalog must not claim a GPT identity.'
    $catalog = $catalogText | ConvertFrom-Json
    Assert-Equal 2 @($catalog.models).Count 'Managed catalog must contain exactly two models.'
    Assert-Equal 'deepseek-v4-flash,deepseek-v4-pro' ((@($catalog.models.slug) | Sort-Object) -join ',') 'Unexpected managed model slugs.'
}

function Test-StatusOutputDoesNotRevealLengthsOrFixtureSecret {
    $testHome = New-TestHome
    try {
        $output = (Show-Status -CodexHome $testHome | Out-String)
        Assert-True ($output -notmatch 'length\s+\d+') 'Status must not expose key lengths.'
        Assert-True ($output -notmatch 'fixture-token-never-print') 'Status exposed a credential literal.'
    }
    finally { Remove-TestHome $testHome }
}

$parsingStateTests = @(
    'Test-SecretSummariesArePresenceOnly',
    'Test-TomlEditorPreservesArrayTablesAndRemovesDuplicates',
    'Test-InvalidTomlAbortsBeforeBackup',
    'Test-DestinationInvariantUsesSemanticRoutingValues',
    'Test-DestinationInvariantUsesSemanticModelProvider',
    'Test-DestinationInvariantUsesSemanticModelCatalog',
    'Test-CodexAuthPreflightIsNonMutating',
    'Test-DeepSeekLanYiCodexRestoresSavedModels',
    'Test-LegacyStateFallsBackOnce',
    'Test-FullTransitionMatrix',
    'Test-PublicEntrypointAndCatalogArePortableAndTruthful',
    'Test-StatusOutputDoesNotRevealLengthsOrFixtureSecret'
)
$transactionTests = @(
    'Test-InvalidStagedTomlIsRemoved',
    'Test-BackupManifestV2ExcludesAuthAndGenericCatalog',
    'Test-RestoreSkipsIncompleteNewestBackup',
    'Test-RestoreSkipsCorruptManifestAndSupportsLegacyBackup',
    'Test-ManifestV2RestoreRestoresManagedAbsenceExactly',
    'Test-InjectedFailureRollsBackExactPresence',
    'Test-LockContentionIsNonMutating'
)
$reviewTests = @(
    'Test-DestinationInvariantUsesSemanticRoutingValues',
    'Test-DestinationInvariantUsesSemanticModelProvider',
    'Test-DestinationInvariantUsesSemanticModelCatalog',
    'Test-InvalidStagedTomlIsRemoved'
)
$semanticTests = @(
    'Test-DestinationInvariantUsesSemanticRoutingValues',
    'Test-DestinationInvariantUsesSemanticModelProvider',
    'Test-DestinationInvariantUsesSemanticModelCatalog'
)
$tests = if ($Group -eq 'ParsingState') { $parsingStateTests } elseif ($Group -eq 'Transactions') { $transactionTests } elseif ($Group -eq 'Task2Review') { $reviewTests } elseif ($Group -eq 'Task2Semantic') { $semanticTests } elseif ($Group -eq 'Task2StageLeak') { @('Test-InvalidStagedTomlIsRemoved') } else { @($parsingStateTests) + @($transactionTests) }

$passed = 0
foreach ($test in $tests) {
    & $test
    Write-Host "PASS $test"
    $passed++
}
Write-Host "All $passed hardening tests passed."
