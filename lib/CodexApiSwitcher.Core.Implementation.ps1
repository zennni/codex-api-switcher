# CODEX_API_SWITCHER_CANONICAL_V2
& {
    $currentModule = $ExecutionContext.SessionState.Module
    $isCoreModuleContext = $null -ne $currentModule -and $currentModule.Name -ceq 'CodexApiSwitcher.Core'
    $isProcessTestMode = [Environment]::GetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', 'Process') -ceq '1'
    if (-not ($isCoreModuleContext -or $isProcessTestMode)) {
        throw 'CodexApiSwitcher.Core.Implementation.ps1 is a protected implementation file. Import CodexApiSwitcher.Core.psm1; direct dot-sourcing is test-only and requires process CODEX_API_SWITCHER_TEST_MODE=1.'
    }
}
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:RepositoryRoot = Split-Path -Parent $here
. (Join-Path $here 'CodexApiSwitcher.Toml.ps1')
. (Join-Path $here 'CodexApiSwitcher.State.ps1')
. (Join-Path $here 'CodexApiSwitcher.Transaction.ps1')
$script:ManagedFileNames = @('config.toml', 'models.json', 'api-switcher-state.json')
$script:TomllibPython = $null

function Get-DefaultCodexHome {
    if ($env:CODEX_HOME) { return $env:CODEX_HOME }
    return (Join-Path $env:USERPROFILE '.codex')
}

function Get-SecretSummary {
    param([AllowNull()][string]$Value)
    return [PSCustomObject]@{ Exists = -not [string]::IsNullOrEmpty($Value) }
}

function Get-EnvironmentSecretSources {
    param([Parameter(Mandatory = $true)][string]$Name)
    return [PSCustomObject]@{
        Name = $Name
        Process = Get-SecretSummary ([Environment]::GetEnvironmentVariable($Name, 'Process'))
        User = Get-SecretSummary ([Environment]::GetEnvironmentVariable($Name, 'User'))
        Machine = Get-SecretSummary ([Environment]::GetEnvironmentVariable($Name, 'Machine'))
    }
}

function Format-SecretSummary {
    param($Summary)
    if ($Summary.Exists) { return 'present' }
    return 'missing'
}

function Test-IsTomlTableHeader {
    param([AllowNull()][string]$Line)
    if ($null -eq $Line) { return $false }
    return $null -ne (Get-CodexTomlTableHeader -Line $Line)
}

function Get-ConfigValue {
    param([string[]]$Lines, [string]$Name)
    return Get-CodexTomlTopLevelValue -Lines $Lines -Name $Name
}

function Get-AuthMode {
    param([string]$CodexHome)
    $path = Join-Path $CodexHome 'auth.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $auth = Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json
        return [string]$auth.auth_mode
    }
    catch { return 'invalid-json' }
}

function Get-CodexApiSwitcherStatus {
    param([string]$CodexHome = (Get-DefaultCodexHome))
    $recovery = Get-CodexApiSwitcherRecoveryStatus -CodexHome $CodexHome
    $configPath = Join-Path $CodexHome 'config.toml'
    $authPath = Join-Path $CodexHome 'auth.json'
    $configExists = Test-Path -LiteralPath $configPath -PathType Leaf
    $lines = if ($configExists) { @(Get-Content -Encoding UTF8 -LiteralPath $configPath) } else { @() }
    $model = Get-ConfigValue -Lines $lines -Name 'model'
    $provider = Get-ConfigValue -Lines $lines -Name 'model_provider'
    $catalog = Get-ConfigValue -Lines $lines -Name 'model_catalog_json'
    $authMode = Get-AuthMode -CodexHome $CodexHome
    $authJsonOpenAiKey = Get-SecretSummary $null
    if (Test-Path -LiteralPath $authPath -PathType Leaf) {
        try {
            $authObject = Get-Content -Raw -Encoding UTF8 -LiteralPath $authPath | ConvertFrom-Json
            $authJsonOpenAiKey = Get-SecretSummary ([string]$authObject.OPENAI_API_KEY)
        }
        catch { $authJsonOpenAiKey = Get-SecretSummary $null }
    }
    $hasLanYi = $false
    $hasDeepSeek = $false
    foreach ($line in $lines) {
        if ($line -match '^\s*\[model_providers\.lanyi\]\s*(?:#.*)?$') { $hasLanYi = $true }
        if ($line -match '^\s*\[model_providers\.deepseek\]\s*(?:#.*)?$') { $hasDeepSeek = $true }
    }
    $mode = if ($provider -eq 'deepseek') { 'DeepSeek API mode' }
        elseif ($provider -eq 'lanyi') { 'LanYi API mode' }
        elseif ($authMode -eq 'chatgpt') { 'Codex subscription/default mode' }
        else { 'Unknown or incomplete Codex config' }
    return [PSCustomObject]@{
        CodexHome = $CodexHome
        ConfigPath = $configPath
        AuthPath = $authPath
        ConfigExists = [bool]$configExists
        AuthExists = [bool](Test-Path -LiteralPath $authPath -PathType Leaf)
        Model = $model
        ModelProvider = $provider
        ModelCatalogJson = $catalog
        HasLanYiProviderSection = $hasLanYi
        HasDeepSeekProviderSection = $hasDeepSeek
        AuthMode = $authMode
        AuthJsonOpenAiKey = $authJsonOpenAiKey
        LanYiEnvironment = Get-EnvironmentSecretSources 'LANYI_API_KEY'
        DeepSeekEnvironment = Get-EnvironmentSecretSources 'DEEPSEEK_API_KEY'
        OpenAiEnvironment = Get-EnvironmentSecretSources 'OPENAI_API_KEY'
        Mode = $mode
        RecoveryRequired = [bool]$recovery.Required
        RecoveryBlocked = [bool]$recovery.Blocked
        RecoveryStatus = $recovery.Status
        RecoveryOperationId = $recovery.OperationId
        RecoveryReason = $recovery.Reason
    }
}

function Write-ApiSwitcherUtf8NoBomText {
    param([string]$Path, [AllowEmptyString()][string]$Text)
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Read-ApiSwitcherUtf8Text {
    param([Parameter(Mandatory = $true)][string]$Path)
    $text = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false, $true))
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xfeff) { return $text.Substring(1) }
    return $text
}

function Write-Utf8NoBomLines {
    param([string]$Path, [AllowEmptyCollection()][string[]]$Lines)
    $text = if (@($Lines).Count) { [string]::Join([Environment]::NewLine, @($Lines)) + [Environment]::NewLine } else { '' }
    Write-ApiSwitcherUtf8NoBomText -Path $Path -Text $text
}

function Get-TomllibPython {
    if ($script:TomllibPython) { return $script:TomllibPython }
    foreach ($name in @('py.exe', 'py', 'python3.exe', 'python3', 'python.exe', 'python')) {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $command) { continue }
        $prefix = if ($command.Name -match '^py(?:\.exe)?$') { @('-3') } else { @() }
        $arguments = @($prefix) + @('-c', 'import tomllib')
        & $command.Source @arguments 2>$null
        if ($LASTEXITCODE -eq 0) {
            $script:TomllibPython = [PSCustomObject]@{ Executable = $command.Source; Prefix = @($prefix) }
            return $script:TomllibPython
        }
    }
    throw 'Python 3.11+ with tomllib is required to validate config.toml before switching.'
}

function Test-TomlFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    Assert-CodexTomlFile -Path $Path
    return $true
}

function Test-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Missing JSON file: $Path" }
    try { Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json | Out-Null }
    catch { throw "Invalid JSON at $Path. $($_.Exception.Message)" }
    return $true
}

function Remove-TomlSection {
    param([string[]]$Lines, [string]$SectionName)
    return Remove-CodexTomlExactTable -Lines $Lines -ExactPath $SectionName
}

function Set-OrReplaceUniqueTopLevelTomlValue {
    param([string[]]$Lines, [string]$Name, [string]$Value)
    return Set-CodexTomlTopLevelValue -Lines $Lines -Name $Name -Value ('"' + $Value + '"')
}

function Set-OrReplaceTopLevelTomlValue {
    param([string[]]$Lines, [string]$Name, [string]$Value)
    return Set-OrReplaceUniqueTopLevelTomlValue -Lines $Lines -Name $Name -Value $Value
}

function Remove-TopLevelTomlValue {
    param([string[]]$Lines, [string]$Name)
    return Remove-CodexTomlTopLevelValue -Lines $Lines -Name $Name
}

function Get-LanYiProviderTomlLines {
    return @('', '[model_providers.lanyi]', 'name = "LanYi"', 'base_url = "https://lanyiapi.com/v1"', 'wire_api = "responses"', 'env_key = "LANYI_API_KEY"', 'request_max_retries = 4', 'stream_max_retries = 5', 'stream_idle_timeout_ms = 300000')
}

function Get-DeepSeekProviderTomlLines {
    return @('', '[model_providers.deepseek]', 'name = "DeepSeek"', 'base_url = "https://api.deepseek.com/"', 'wire_api = "responses"', 'env_key = "DEEPSEEK_API_KEY"')
}

function Get-DeepSeekModelCatalogSourcePath { return (Join-Path $script:RepositoryRoot 'deepseek-models.json') }

function Test-DeepSeekModelCatalog {
    param([string]$Path)
    Test-JsonFile -Path $Path | Out-Null
    $catalog = Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json
    $slugs = @($catalog.models | ForEach-Object { [string]$_.slug })
    if ($slugs.Count -ne 2 -or $slugs -notcontains 'deepseek-v4-flash' -or $slugs -notcontains 'deepseek-v4-pro') {
        throw 'DeepSeek model catalog must contain exactly deepseek-v4-flash and deepseek-v4-pro.'
    }
    if ((Get-Content -Raw -Encoding UTF8 -LiteralPath $Path) -match 'GPT-5|based on GPT') {
        throw 'DeepSeek model catalog contains a false GPT identity claim.'
    }
    return $true
}

function Get-DeepSeekStagedConfigText {
    param([string]$CodexHome, [string]$CatalogPath)
    $configPath = Join-Path $CodexHome 'config.toml'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw "Missing config.toml at $configPath" }
    Test-TomlFile -Path $configPath | Out-Null
    $catalogValue = '"' + ([IO.Path]::GetFullPath($CatalogPath).Replace('\', '/')) + '"'
    $text = Read-ApiSwitcherUtf8Text -Path $configPath
    $text = Remove-CodexTomlTextExactTable -Text $text -ExactPath 'model_providers.deepseek'
    $text = Set-CodexTomlTextTopLevelValue -Text $text -Name 'model' -Value '"deepseek-v4-flash"'
    $text = Set-CodexTomlTextTopLevelValue -Text $text -Name 'model_provider' -Value '"deepseek"'
    $text = Set-CodexTomlTextTopLevelValue -Text $text -Name 'model_catalog_json' -Value $catalogValue
    return Add-CodexTomlTextLines -Text $text -Lines (Get-DeepSeekProviderTomlLines)
}

function Resolve-CodexNativeCommandPath {
    param([Parameter(Mandatory = $true)][string]$CodexCommand)
    $resolved = @(Get-Command -Name $CodexCommand -All -ErrorAction SilentlyContinue)
    if ($resolved.Count -eq 0) {
        throw "External preflight requires a resolvable native application command: $CodexCommand"
    }
    $command = $resolved[0]
    if ($command.CommandType -ne [Management.Automation.CommandTypes]::Application) {
        throw "External preflight requires a native application command; rejected $($command.CommandType): $CodexCommand"
    }
    return [string]$command.Path
}

function Assert-CodexSubscriptionPreflight {
    param([string]$CodexHome, [string]$CodexCommand)
    if ((Get-AuthMode -CodexHome $CodexHome) -ne 'chatgpt') {
        throw 'Codex subscription preflight failed: auth.json must be readable with auth_mode="chatgpt"; run codex login.'
    }
    $nativeCommandPath = Resolve-CodexNativeCommandPath -CodexCommand $CodexCommand
    $oldCodexHome = [Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')
    try {
        [Environment]::SetEnvironmentVariable('CODEX_HOME', $CodexHome, 'Process')
        $output = & $nativeCommandPath login status 2>&1
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0) { throw 'Codex subscription preflight failed: codex login status was unsuccessful; run codex login.' }
    }
    finally { [Environment]::SetEnvironmentVariable('CODEX_HOME', $oldCodexHome, 'Process') }
}

function Assert-DeepSeekCatalogPreflight {
    param([string]$CodexHome, [string]$CatalogSourcePath, [string]$CodexCommand)
    $nativeCommandPath = Resolve-CodexNativeCommandPath -CodexCommand $CodexCommand
    Test-DeepSeekModelCatalog -Path $CatalogSourcePath | Out-Null
    $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $tempRoot = [IO.Path]::GetFullPath((Join-Path $tempBase ('codex-api-switcher-preflight-' + [guid]::NewGuid().ToString('N'))))
    $tempLeaf = Split-Path -Leaf $tempRoot
    $safeTempRoot = $tempRoot.StartsWith(($tempBase + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase) -and $tempLeaf -match '^codex-api-switcher-preflight-[0-9a-f]{32}$'
    if (-not $safeTempRoot) { throw 'DeepSeek catalog preflight refused an unsafe temporary root.' }
    $oldCodexHome = [Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')
    try {
        $catalogPath = Join-Path $tempRoot 'api-switcher/deepseek-models.json'
        New-Item -ItemType Directory -Path (Split-Path -Parent $catalogPath) -Force | Out-Null
        $config = Get-DeepSeekStagedConfigText -CodexHome $CodexHome -CatalogPath $catalogPath
        [IO.File]::WriteAllText((Join-Path $tempRoot 'config.toml'), $config, [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllBytes($catalogPath, [IO.File]::ReadAllBytes($CatalogSourcePath))
        [Environment]::SetEnvironmentVariable('CODEX_HOME', $tempRoot, 'Process')
        $output = & $nativeCommandPath debug models 2>&1
        $exitCode = $LASTEXITCODE
        $text = $output -join [Environment]::NewLine
        if ($exitCode -ne 0 -or $text -notmatch 'deepseek-v4-flash' -or $text -notmatch 'deepseek-v4-pro') {
            throw 'DeepSeek catalog preflight failed: codex debug models did not accept and list both managed models.'
        }
    }
    finally {
        [Environment]::SetEnvironmentVariable('CODEX_HOME', $oldCodexHome, 'Process')
        if ($safeTempRoot -and (Test-Path -LiteralPath $tempRoot -PathType Container)) {
            Assert-CodexPathChain -CodexHome $tempBase -Path $tempRoot -LeafType Directory | Out-Null
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
    }
}

function Assert-ExternalPreflightSkipAllowed {
    param([switch]$SkipExternalPreflight)
    if ($SkipExternalPreflight -and $env:CODEX_API_SWITCHER_TEST_MODE -ne '1') {
        throw 'SkipExternalPreflight is available only in test mode when CODEX_API_SWITCHER_TEST_MODE=1.'
    }
}

function Get-RouteStateForSwitch {
    param([string]$CodexHome)
    $state = Read-CodexSwitcherState -CodexHome $CodexHome
    $status = Get-CodexApiSwitcherStatus -CodexHome $CodexHome
    if ($status.Model -and $status.ModelProvider -ne 'deepseek' -and $status.Model -notmatch '^deepseek-') {
        $state.last_models.non_deepseek = $status.Model
        if (-not $status.ModelProvider -and $status.AuthMode -eq 'chatgpt') { $state.last_models.subscription = $status.Model }
    }
    return $state
}

function Convert-RouteStateToJson {
    param($State)
    return ConvertTo-CodexSwitcherStateJson $State
}

function Assert-ModeInvariants {
    param([string]$CodexHome, [ValidateSet('LanYi', 'DeepSeek', 'Codex')][string]$Mode, [string]$ExpectedModel)
    $config = Join-Path $CodexHome 'config.toml'
    $expectedTopLevel = @{ model = $ExpectedModel }
    if ($Mode -eq 'LanYi') {
        $expectedTopLevel.model_provider = 'lanyi'
        $expectedTopLevel.model_catalog_json = $null
    }
    elseif ($Mode -eq 'DeepSeek') {
        $expectedTopLevel.model_provider = 'deepseek'
        $expectedTopLevel.model_catalog_json = [IO.Path]::GetFullPath((Get-CodexManagedCatalogPath $CodexHome)).Replace('\', '/')
    }
    else {
        $expectedTopLevel.model_provider = $null
        $expectedTopLevel.model_catalog_json = $null
        if ((Get-AuthMode -CodexHome $CodexHome) -ne 'chatgpt') { throw 'Codex subscription route invariants failed.' }
    }
    Assert-CodexTomlFile -Path $config -ExpectedTopLevel $expectedTopLevel
    if ($Mode -eq 'DeepSeek') { Test-DeepSeekModelCatalog -Path (Get-CodexManagedCatalogPath $CodexHome) | Out-Null }
}

function Get-CodexApiSwitcherModeName {
    param([string]$CodexHome)
    $status = Get-CodexApiSwitcherStatus -CodexHome $CodexHome
    if ($status.ModelProvider -eq 'deepseek') { return 'deepseek' }
    if ($status.ModelProvider -eq 'lanyi') { return 'lanyi' }
    return 'codex'
}

function Set-LanYiMode {
    param(
        [string]$CodexHome = (Get-DefaultCodexHome),
        [switch]$SkipExternalPreflight
    )
    Assert-ExternalPreflightSkipAllowed -SkipExternalPreflight:$SkipExternalPreflight
    Recover-CodexApiSwitcherTransaction -CodexHome $CodexHome | Out-Null
    $configPath = Join-Path $CodexHome 'config.toml'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw "Missing config.toml at $configPath" }
    Test-TomlFile -Path $configPath | Out-Null
    $sourceSnapshot = Get-CodexApiSwitcherSourceSnapshot -CodexHome $CodexHome
    $sourceMode = $sourceSnapshot.source_mode
    $state = Get-RouteStateForSwitch -CodexHome $CodexHome
    $model = Get-CodexDestinationModel -State $state -TargetMode lanyi
    $packagedSha256 = Get-FileSha256 -Path (Get-DeepSeekModelCatalogSourcePath)
    $config = Read-ApiSwitcherUtf8Text -Path $configPath
    $config = Remove-CodexTomlTextExactTable -Text $config -ExactPath 'model_providers.lanyi'
    $config = Set-CodexTomlTextTopLevelValue -Text $config -Name 'model' -Value ('"' + $model + '"')
    $config = Set-CodexTomlTextTopLevelValue -Text $config -Name 'model_provider' -Value '"lanyi"'
    $config = Remove-CodexTomlTextTopLevelValue -Text $config -Name 'model_catalog_json'
    $config = Add-CodexTomlTextLines -Text $config -Lines (Get-LanYiProviderTomlLines)
    $state.last_completed_operation_id = [guid]::NewGuid().ToString()
    $deleteCatalog = $false
    $catalogDeleteSha256 = $null
    if (Test-CodexManagedArtifactOwnership -CodexHome $CodexHome -Artifact $state.managed_artifacts.deepseek_catalog -PackagedSha256 $packagedSha256) {
        $deleteCatalog = $true
        $catalogDeleteSha256 = Get-FileSha256 -Path (Get-CodexManagedCatalogPath $CodexHome)
        $state.managed_artifacts.deepseek_catalog = $null
    }
    $mutations = @(
        (New-CodexFileMutation -Name 'config.toml' -Action Replace -Bytes (Convert-DesiredValueToBytes $config)),
        (New-CodexFileMutation -Name 'api-switcher-state.json' -Action Replace -Bytes (Convert-DesiredValueToBytes (Convert-RouteStateToJson $state)))
    )
    if ($deleteCatalog) { $mutations += New-CodexFileMutation -Name $script:DeepSeekCatalogRelativePath -Action Delete -ExpectedSha256 $catalogDeleteSha256 -Owner $script:ManagedArtifactOwner }
    else { $mutations += New-CodexFileMutation -Name $script:DeepSeekCatalogRelativePath -Action Preserve }
    Invoke-CodexApiSwitcherTransaction -CodexHome $CodexHome -Mutations $mutations -OperationName 'LanYi switch' -OperationId $state.last_completed_operation_id -SourceMode $sourceMode -TargetMode lanyi -SourceSnapshot $sourceSnapshot -Verify { Assert-ModeInvariants -CodexHome $CodexHome -Mode LanYi -ExpectedModel $model } | Out-Null
    return $configPath
}

function Set-DeepSeekMode {
    param(
        [string]$CodexHome = (Get-DefaultCodexHome),
        [string]$CodexCommand = 'codex',
        [switch]$SkipExternalPreflight
    )
    Assert-ExternalPreflightSkipAllowed -SkipExternalPreflight:$SkipExternalPreflight
    Recover-CodexApiSwitcherTransaction -CodexHome $CodexHome | Out-Null
    $catalogSource = Get-DeepSeekModelCatalogSourcePath
    if (-not $SkipExternalPreflight) {
        Assert-DeepSeekCatalogPreflight -CodexHome $CodexHome -CatalogSourcePath $catalogSource -CodexCommand $CodexCommand
    }
    $configPath = Join-Path $CodexHome 'config.toml'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw "Missing config.toml at $configPath" }
    Test-TomlFile -Path $configPath | Out-Null
    Test-DeepSeekModelCatalog -Path $catalogSource | Out-Null
    $sourceSnapshot = Get-CodexApiSwitcherSourceSnapshot -CodexHome $CodexHome
    $sourceMode = $sourceSnapshot.source_mode
    $state = Get-RouteStateForSwitch -CodexHome $CodexHome
    $catalogPath = [IO.Path]::GetFullPath((Get-CodexManagedCatalogPath $CodexHome))
    $config = Get-DeepSeekStagedConfigText -CodexHome $CodexHome -CatalogPath $catalogPath
    $catalogBytes = [IO.File]::ReadAllBytes($catalogSource)
    $state.managed_artifacts.deepseek_catalog = [pscustomobject]@{
        relative_path = $script:DeepSeekCatalogRelativePath
        owner = $script:ManagedArtifactOwner
        source_sha256 = Get-FileSha256 -Path $catalogSource
    }
    $state.last_completed_operation_id = [guid]::NewGuid().ToString()
    $mutations = @(
        (New-CodexFileMutation -Name $script:DeepSeekCatalogRelativePath -Action Replace -Bytes $catalogBytes -Owner $script:ManagedArtifactOwner),
        (New-CodexFileMutation -Name 'api-switcher-state.json' -Action Replace -Bytes (Convert-DesiredValueToBytes (Convert-RouteStateToJson $state))),
        (New-CodexFileMutation -Name 'config.toml' -Action Replace -Bytes (Convert-DesiredValueToBytes $config))
    )
    Invoke-CodexApiSwitcherTransaction -CodexHome $CodexHome -Mutations $mutations -OperationName 'DeepSeek switch' -OperationId $state.last_completed_operation_id -SourceMode $sourceMode -TargetMode deepseek -SourceSnapshot $sourceSnapshot -Verify { Assert-ModeInvariants -CodexHome $CodexHome -Mode DeepSeek -ExpectedModel 'deepseek-v4-flash' } -RequireDeepSeekCatalog | Out-Null
    return $configPath
}

function Set-CodexLoginMode {
    param(
        [string]$CodexHome = (Get-DefaultCodexHome),
        [string]$CodexCommand = 'codex',
        [switch]$SkipExternalPreflight
    )
    Assert-ExternalPreflightSkipAllowed -SkipExternalPreflight:$SkipExternalPreflight
    Recover-CodexApiSwitcherTransaction -CodexHome $CodexHome | Out-Null
    if (-not $SkipExternalPreflight) { Assert-CodexSubscriptionPreflight -CodexHome $CodexHome -CodexCommand $CodexCommand }
    if ((Get-AuthMode -CodexHome $CodexHome) -ne 'chatgpt') { throw 'Codex subscription mode requires existing auth_mode="chatgpt". Run codex login first; no files were changed.' }
    $configPath = Join-Path $CodexHome 'config.toml'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw "Missing config.toml at $configPath" }
    Test-TomlFile -Path $configPath | Out-Null
    $sourceSnapshot = Get-CodexApiSwitcherSourceSnapshot -CodexHome $CodexHome
    $sourceMode = $sourceSnapshot.source_mode
    $state = Get-RouteStateForSwitch -CodexHome $CodexHome
    $model = Get-CodexDestinationModel -State $state -TargetMode codex
    $packagedSha256 = Get-FileSha256 -Path (Get-DeepSeekModelCatalogSourcePath)
    $config = Read-ApiSwitcherUtf8Text -Path $configPath
    $config = Set-CodexTomlTextTopLevelValue -Text $config -Name 'model' -Value ('"' + $model + '"')
    $config = Remove-CodexTomlTextTopLevelValue -Text $config -Name 'model_provider'
    $config = Remove-CodexTomlTextTopLevelValue -Text $config -Name 'model_catalog_json'
    $state.last_completed_operation_id = [guid]::NewGuid().ToString()
    $deleteCatalog = $false
    $catalogDeleteSha256 = $null
    if (Test-CodexManagedArtifactOwnership -CodexHome $CodexHome -Artifact $state.managed_artifacts.deepseek_catalog -PackagedSha256 $packagedSha256) {
        $deleteCatalog = $true
        $catalogDeleteSha256 = Get-FileSha256 -Path (Get-CodexManagedCatalogPath $CodexHome)
        $state.managed_artifacts.deepseek_catalog = $null
    }
    $mutations = @(
        (New-CodexFileMutation -Name 'config.toml' -Action Replace -Bytes (Convert-DesiredValueToBytes $config)),
        (New-CodexFileMutation -Name 'api-switcher-state.json' -Action Replace -Bytes (Convert-DesiredValueToBytes (Convert-RouteStateToJson $state)))
    )
    if ($deleteCatalog) { $mutations += New-CodexFileMutation -Name $script:DeepSeekCatalogRelativePath -Action Delete -ExpectedSha256 $catalogDeleteSha256 -Owner $script:ManagedArtifactOwner }
    else { $mutations += New-CodexFileMutation -Name $script:DeepSeekCatalogRelativePath -Action Preserve }
    Invoke-CodexApiSwitcherTransaction -CodexHome $CodexHome -Mutations $mutations -OperationName 'Codex subscription switch' -OperationId $state.last_completed_operation_id -SourceMode $sourceMode -TargetMode codex -SourceSnapshot $sourceSnapshot -Verify { Assert-ModeInvariants -CodexHome $CodexHome -Mode Codex -ExpectedModel $model } | Out-Null
    return $configPath
}

function Set-LanYiApiKeyEnvironment {
    param([Parameter(Mandatory = $true)][string]$ApiKey, [ValidateSet('User', 'Process')][string]$Scope = 'User')
    if ([string]::IsNullOrWhiteSpace($ApiKey)) { throw 'LANYI_API_KEY cannot be empty.' }
    [Environment]::SetEnvironmentVariable('LANYI_API_KEY', $ApiKey, $Scope)
}

function Set-DeepSeekApiKeyEnvironment {
    param([Parameter(Mandatory = $true)][string]$ApiKey, [ValidateSet('User', 'Process')][string]$Scope = 'User')
    if ([string]::IsNullOrWhiteSpace($ApiKey)) { throw 'DEEPSEEK_API_KEY cannot be empty.' }
    [Environment]::SetEnvironmentVariable('DEEPSEEK_API_KEY', $ApiKey, $Scope)
}

function Show-Status {
    param([string]$CodexHome = (Get-DefaultCodexHome))
    $status = Get-CodexApiSwitcherStatus -CodexHome $CodexHome
    @(
        "Codex home: $($status.CodexHome)",
        "Config exists: $($status.ConfigExists)",
        "Auth exists: $($status.AuthExists)",
        "Model: $($status.Model)",
        "Model provider: $($status.ModelProvider)",
        "LanYi provider section: $($status.HasLanYiProviderSection)",
        "DeepSeek provider section: $($status.HasDeepSeekProviderSection)",
        "Auth mode: $($status.AuthMode)",
        "LANYI_API_KEY process: $(Format-SecretSummary $status.LanYiEnvironment.Process)",
        "LANYI_API_KEY user: $(Format-SecretSummary $status.LanYiEnvironment.User)",
        "LANYI_API_KEY machine: $(Format-SecretSummary $status.LanYiEnvironment.Machine)",
        "DEEPSEEK_API_KEY process: $(Format-SecretSummary $status.DeepSeekEnvironment.Process)",
        "DEEPSEEK_API_KEY user: $(Format-SecretSummary $status.DeepSeekEnvironment.User)",
        "DEEPSEEK_API_KEY machine: $(Format-SecretSummary $status.DeepSeekEnvironment.Machine)",
        "OPENAI_API_KEY process: $(Format-SecretSummary $status.OpenAiEnvironment.Process)",
        "OPENAI_API_KEY user: $(Format-SecretSummary $status.OpenAiEnvironment.User)",
        "OPENAI_API_KEY machine: $(Format-SecretSummary $status.OpenAiEnvironment.Machine)",
        "Recovery required: $($status.RecoveryRequired)",
        "Recovery blocked: $($status.RecoveryBlocked)",
        "Recovery status: $($status.RecoveryStatus)",
        "Recovery reason: $($status.RecoveryReason)",
        "Current interpretation: $($status.Mode)"
    ) | Write-Output
}
