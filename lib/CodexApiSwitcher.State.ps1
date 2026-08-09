$script:DeepSeekCatalogRelativePath = 'api-switcher/deepseek-models.json'
$script:ManagedArtifactOwner = 'codex-api-switcher-v2'

function ConvertTo-CodexSwitcherModelOrDefault {
    param([AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'gpt-5.6-sol' }
    return $Value
}

function New-CodexSwitcherStateV2 {
    param(
        [string]$Subscription = 'gpt-5.6-sol',
        [string]$NonDeepSeek = 'gpt-5.6-sol'
    )
    return [pscustomobject]@{
        schema_version = 2
        last_models = [pscustomobject]@{
            subscription = ConvertTo-CodexSwitcherModelOrDefault $Subscription
            non_deepseek = ConvertTo-CodexSwitcherModelOrDefault $NonDeepSeek
        }
        managed_artifacts = [pscustomobject]@{ deepseek_catalog = $null }
        last_completed_operation_id = $null
    }
}

function ConvertTo-CodexSwitcherStateV2 {
    param($State)
    $result = New-CodexSwitcherStateV2
    if ($State -and $State.last_models) {
        $result.last_models.subscription = ConvertTo-CodexSwitcherModelOrDefault ([string]$State.last_models.subscription)
        $result.last_models.non_deepseek = ConvertTo-CodexSwitcherModelOrDefault ([string]$State.last_models.non_deepseek)
    }
    if ($State -and $State.managed_artifacts -and $State.managed_artifacts.deepseek_catalog) {
        $catalog = $State.managed_artifacts.deepseek_catalog
        $result.managed_artifacts.deepseek_catalog = [pscustomobject]@{
            relative_path = [string]$catalog.relative_path
            owner = [string]$catalog.owner
            source_sha256 = [string]$catalog.source_sha256
        }
    }
    if ($State -and $State.PSObject.Properties.Name -contains 'last_completed_operation_id' -and $null -ne $State.last_completed_operation_id) {
        $result.last_completed_operation_id = [string]$State.last_completed_operation_id
    }
    return $result
}

function Read-CodexSwitcherState {
    param([string]$CodexHome)
    $path = Join-Path $CodexHome 'api-switcher-state.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return New-CodexSwitcherStateV2 }
    try { $raw = Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json }
    catch { return New-CodexSwitcherStateV2 }
    if ($raw.schema_version -eq 2 -and $raw.last_models) { return ConvertTo-CodexSwitcherStateV2 $raw }
    if ($raw.schema_version -eq 1) {
        return New-CodexSwitcherStateV2 -Subscription $raw.last_subscription_model -NonDeepSeek $raw.last_non_deepseek_model
    }
    return New-CodexSwitcherStateV2
}

function ConvertTo-CodexSwitcherStateJson {
    param($State)
    return ((ConvertTo-CodexSwitcherStateV2 $State | ConvertTo-Json -Depth 8) + "`n")
}

function ConvertTo-CodexSwitcherStateBytesForOperation {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [AllowNull()][byte[]]$StateBytes
    )
    if ($null -eq $StateBytes) {
        $state = Read-CodexSwitcherState -CodexHome $CodexHome
    }
    else {
        try {
            $text = [Text.UTF8Encoding]::new($false, $true).GetString($StateBytes)
            $raw = $text | ConvertFrom-Json
        }
        catch { throw 'Staged api-switcher state is not valid UTF-8 JSON.' }
        if ($raw.schema_version -ne 2) { throw 'Staged api-switcher state must use schema_version 2.' }
        $state = ConvertTo-CodexSwitcherStateV2 $raw
    }
    $state.last_completed_operation_id = $OperationId
    return [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-CodexSwitcherStateJson $state))
}

function Get-CodexDestinationModel {
    param($State, [string]$TargetMode)
    switch ($TargetMode) {
        'deepseek' { return 'deepseek-v4-flash' }
        'codex' { if ($State.last_models.subscription) { return [string]$State.last_models.subscription } }
        'lanyi' { if ($State.last_models.non_deepseek) { return [string]$State.last_models.non_deepseek } }
        default { throw "Unsupported target mode: $TargetMode" }
    }
    return 'gpt-5.6-sol'
}

function Get-CodexManagedCatalogPath {
    param([string]$CodexHome)
    return Get-CodexContainedPath -Root $CodexHome -RelativeName $script:DeepSeekCatalogRelativePath -AllowedNames @($script:DeepSeekCatalogRelativePath) -LeafType File
}

function Test-CodexManagedArtifactOwnership {
    param([string]$CodexHome, $Artifact, [string]$PackagedSha256)
    if ([string]::IsNullOrWhiteSpace($PackagedSha256)) { return $false }
    if ($null -eq $Artifact -or $Artifact.owner -ne $script:ManagedArtifactOwner) { return $false }
    if ($Artifact.relative_path -ne $script:DeepSeekCatalogRelativePath) { return $false }
    $path = Get-CodexManagedCatalogPath $CodexHome
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant()
    return $actual -eq ([string]$Artifact.source_sha256).ToLowerInvariant() -or $actual -eq $PackagedSha256.ToLowerInvariant()
}
