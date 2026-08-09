$script:CodexApiSwitcherV2ManagedFileNames = @(
    'config.toml',
    'api-switcher-state.json',
    'api-switcher/deepseek-models.json'
)
$script:CodexApiSwitcherJournalRelativePath = 'api-switcher/transaction-journal.json'

function Get-CodexNormalizedFullPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $pathRoot = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $pathRoot.Length) {
        $full = $full.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    }
    return $full
}

function Assert-CodexPathChain {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('Any','File','Directory')][string]$LeafType = 'Any'
    )
    $homeFull = Get-CodexNormalizedFullPath $CodexHome
    $pathFull = Get-CodexNormalizedFullPath $Path
    $prefix = $homeFull + [IO.Path]::DirectorySeparatorChar
    $samePath = [string]::Equals($pathFull, $homeFull, [StringComparison]::OrdinalIgnoreCase)
    if (-not $samePath -and -not $pathFull.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Path escapes CodexHome: $Path"
    }

    $components = @($homeFull)
    if (-not $samePath) {
        $suffix = $pathFull.Substring($homeFull.Length).TrimStart([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
        $current = $homeFull
        foreach ($segment in @($suffix -split '[\\/]')) {
            if ([string]::IsNullOrWhiteSpace($segment)) { continue }
            $current = Join-Path $current $segment
            $components += $current
        }
    }

    for ($index = 0; $index -lt $components.Count; $index++) {
        $component = $components[$index]
        $item = Get-Item -Force -LiteralPath $component -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Reparse-point ancestor is not allowed: $component"
        }
        $isLeaf = $index -eq ($components.Count - 1)
        $requiresDirectory = -not $isLeaf -or $index -eq 0 -or ($isLeaf -and $LeafType -eq 'Directory')
        if ($requiresDirectory -and -not $item.PSIsContainer) {
            throw "Path ancestor must be a directory: $component"
        }
        if ($isLeaf -and $LeafType -eq 'File' -and $item.PSIsContainer) {
            throw "Path target must be a regular file or absent: $component"
        }
    }
    return $pathFull
}

function Get-CodexApiSwitcherBackupRootPath {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    return Get-CodexContainedPath -Root $CodexHome -RelativeName 'backups/api-switcher' -AllowedNames @('backups/api-switcher') -LeafType Directory
}

function Assert-CodexApiSwitcherBackupPath {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][string]$BackupPath
    )
    $backupRoot = Get-CodexApiSwitcherBackupRootPath -CodexHome $CodexHome
    $backupFull = Assert-CodexPathChain -CodexHome $CodexHome -Path $BackupPath -LeafType Directory
    $prefix = $backupRoot + [IO.Path]::DirectorySeparatorChar
    if (-not $backupFull.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Backup path escapes the api-switcher backup root: $BackupPath"
    }
    return $backupFull
}

function Get-CodexSha256ForBytes {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha256.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha256.Dispose() }
}

function Get-CodexTransactionModeName {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    $configPath = Join-Path $CodexHome 'config.toml'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { return 'codex' }
    $provider = Get-CodexTomlSemanticTopLevelValue -Path $configPath -Name 'model_provider'
    if ($provider -eq 'deepseek') { return 'deepseek' }
    if ($provider -eq 'lanyi') { return 'lanyi' }
    return 'codex'
}

function Get-CodexApiSwitcherSourceSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [string]$SourceMode
    )
    if ([string]::IsNullOrWhiteSpace($SourceMode)) {
        $SourceMode = Get-CodexTransactionModeName -CodexHome $CodexHome
    }
    $files = @()
    foreach ($name in $script:CodexApiSwitcherV2ManagedFileNames) {
        $path = Get-CodexContainedPath -Root $CodexHome -RelativeName $name -AllowedNames $script:CodexApiSwitcherV2ManagedFileNames
        $present = Test-Path -LiteralPath $path
        $sha256 = $null
        if ($present) {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Source snapshot path is not a regular file: $name" }
            $sha256 = Get-CodexSha256ForBytes -Bytes ([IO.File]::ReadAllBytes($path))
        }
        $files += [pscustomobject][ordered]@{
            name = $name
            present = [bool]$present
            sha256 = $sha256
        }
    }
    return [pscustomobject][ordered]@{
        source_mode = $SourceMode
        files = @($files)
    }
}

function Assert-CodexApiSwitcherSourceSnapshotCurrent {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)]$ExpectedSnapshot
    )
    $matches = Test-CodexExactPropertySet -Value $ExpectedSnapshot -Expected @('source_mode','files')
    if ($matches -and ($ExpectedSnapshot.source_mode -isnot [string] -or $ExpectedSnapshot.source_mode -notin @('codex','lanyi','deepseek'))) { $matches = $false }
    $expectedFiles = if ($matches) { @($ExpectedSnapshot.files) } else { @() }
    if ($matches -and $expectedFiles.Count -ne $script:CodexApiSwitcherV2ManagedFileNames.Count) { $matches = $false }
    if ($matches) {
        for ($index = 0; $index -lt $expectedFiles.Count; $index++) {
            $entry = $expectedFiles[$index]
            if (-not (Test-CodexExactPropertySet -Value $entry -Expected @('name','present','sha256')) -or
                $entry.name -isnot [string] -or $entry.name -cne $script:CodexApiSwitcherV2ManagedFileNames[$index] -or
                $entry.present -isnot [bool] -or
                ($entry.present -and ($entry.sha256 -isnot [string] -or $entry.sha256 -notmatch '^[0-9a-f]{64}$')) -or
                (-not $entry.present -and $null -ne $entry.sha256)) {
                $matches = $false
                break
            }
        }
    }
    if ($matches) {
        $current = Get-CodexApiSwitcherSourceSnapshot -CodexHome $CodexHome
        if ($ExpectedSnapshot.source_mode -cne $current.source_mode) { $matches = $false }
        for ($index = 0; $matches -and $index -lt $expectedFiles.Count; $index++) {
            if ($expectedFiles[$index].name -cne $current.files[$index].name -or
                $expectedFiles[$index].present -ne $current.files[$index].present -or
                $expectedFiles[$index].sha256 -cne $current.files[$index].sha256) {
                $matches = $false
            }
        }
    }
    if (-not $matches) { throw 'Concurrent source changed since planning; retry the operation.' }
}

function New-CodexFileMutation {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][ValidateSet('Preserve','Replace','Delete')][string]$Action,
        [byte[]]$Bytes,
        [string]$ExpectedSha256,
        [string]$Owner
    )
    $normalized = $Name.Replace('\','/')
    if ([IO.Path]::IsPathRooted($Name) -or @($normalized.Split('/')) -contains '..' -or $normalized -notin $script:CodexApiSwitcherV2ManagedFileNames) {
        throw "Mutation path must be relative and allowlisted: $Name"
    }
    if ($Action -eq 'Replace' -and $null -eq $Bytes) { throw "Replace mutation requires Bytes: $Name" }
    if ($Action -eq 'Preserve' -and $null -ne $Bytes) { throw "Preserve mutation must not include Bytes: $Name" }
    if ($Action -eq 'Delete' -and $normalized -eq 'api-switcher/deepseek-models.json' -and ($Owner -ne 'codex-api-switcher-v2' -or [string]::IsNullOrWhiteSpace($ExpectedSha256))) {
        throw 'Managed catalog deletion requires Owner and ExpectedSha256 guard.'
    }
    if ($Action -eq 'Replace' -and [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        $ExpectedSha256 = Get-CodexSha256ForBytes -Bytes $Bytes
    }
    return [pscustomobject]@{
        Name = $normalized
        Action = $Action
        Bytes = $Bytes
        ExpectedSha256 = $ExpectedSha256
        Owner = $Owner
    }
}

function Write-CodexDurableBytes {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [string]$ContainmentRoot
    )
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    if (-not [string]::IsNullOrWhiteSpace($ContainmentRoot)) {
        Assert-CodexPathChain -CodexHome $ContainmentRoot -Path $parent -LeafType Directory | Out-Null
        Assert-CodexPathChain -CodexHome $ContainmentRoot -Path $Path -LeafType File | Out-Null
    }
    $stream = [IO.FileStream]::new(
        $Path,
        [IO.FileMode]::Create,
        [IO.FileAccess]::Write,
        [IO.FileShare]::None,
        4096,
        [IO.FileOptions]::WriteThrough
    )
    try {
        $stream.Write($Bytes, 0, $Bytes.Length)
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
}

function Write-CodexDurableAdjacentBytes {
    param(
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [string]$ContainmentRoot
    )
    $parent = Split-Path -Parent $TargetPath
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    if (-not [string]::IsNullOrWhiteSpace($ContainmentRoot)) {
        Assert-CodexPathChain -CodexHome $ContainmentRoot -Path $parent -LeafType Directory | Out-Null
        Assert-CodexPathChain -CodexHome $ContainmentRoot -Path $TargetPath -LeafType File | Out-Null
    }
    $temporary = "$TargetPath.durable-$([guid]::NewGuid().ToString('N'))"
    $replaceBackup = "$TargetPath.replace-$([guid]::NewGuid().ToString('N'))"
    try {
        Write-CodexDurableBytes -Path $temporary -Bytes $Bytes -ContainmentRoot $ContainmentRoot
        if (Test-Path -LiteralPath $TargetPath -PathType Leaf) {
            [IO.File]::Replace($temporary, $TargetPath, $replaceBackup, $true)
        }
        else {
            [IO.File]::Move($temporary, $TargetPath)
        }
        if (-not (Test-Path -LiteralPath $TargetPath -PathType Leaf)) { throw "Durable adjacent write did not create $TargetPath" }
        $actual = Get-CodexSha256ForBytes -Bytes ([IO.File]::ReadAllBytes($TargetPath))
        $expected = Get-CodexSha256ForBytes -Bytes $Bytes
        if ($actual -ne $expected) { throw "Durable adjacent write verification failed for $TargetPath" }
    }
    finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $replaceBackup -Force -ErrorAction SilentlyContinue
    }
}

function Get-CodexApiSwitcherJournalPath {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    return Get-CodexContainedPath -Root $CodexHome -RelativeName $script:CodexApiSwitcherJournalRelativePath -AllowedNames @($script:CodexApiSwitcherJournalRelativePath) -LeafType File
}

function Remove-CodexApiSwitcherStaleAdjacentArtifactsInternal {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    $targets = @($script:CodexApiSwitcherV2ManagedFileNames) + @($script:CodexApiSwitcherJournalRelativePath)
    foreach ($relativeName in $targets) {
        $target = Get-CodexContainedPath -Root $CodexHome -RelativeName $relativeName -AllowedNames @($relativeName) -LeafType File
        $parent = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { continue }
        Assert-CodexPathChain -CodexHome $CodexHome -Path $parent -LeafType Directory | Out-Null
        $leaf = [IO.Path]::GetFileName($target)
        $pattern = '^' + [regex]::Escape($leaf) + '\.(?:stage|durable|replace)-[0-9a-f]{32}$'
        foreach ($candidate in @(Get-ChildItem -Force -File -LiteralPath $parent | Where-Object { $_.Name -match $pattern })) {
            $candidatePath = Assert-CodexPathChain -CodexHome $CodexHome -Path $candidate.FullName -LeafType File
            $item = Get-Item -Force -LiteralPath $candidatePath
            if ($item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
                throw "Stale adjacent artifact is not a regular file: $relativeName"
            }
            Remove-Item -LiteralPath $candidatePath -Force -ErrorAction Stop
            if (Test-Path -LiteralPath $candidatePath) { throw "Stale adjacent artifact cleanup failed: $relativeName" }
        }
    }
}

function Get-CodexTransactionMutationOrder {
    param([string]$SourceMode, [string]$TargetMode)
    if ($TargetMode -eq 'deepseek') {
        return @('api-switcher/deepseek-models.json','api-switcher-state.json','config.toml')
    }
    if ($SourceMode -eq 'deepseek') {
        return @('config.toml','api-switcher-state.json','api-switcher/deepseek-models.json')
    }
    return @('api-switcher-state.json','config.toml')
}

function Get-CodexOrderedMutations {
    param([object[]]$Mutations, [string]$SourceMode, [string]$TargetMode)
    $order = @(Get-CodexTransactionMutationOrder -SourceMode $SourceMode -TargetMode $TargetMode)
    $result = @()
    foreach ($name in $order) { $result += @($Mutations | Where-Object { $_.Name -eq $name }) }
    foreach ($mutation in @($Mutations)) {
        if ($mutation.Name -notin $order) { $result += $mutation }
    }
    return @($result)
}

function Write-CodexApiSwitcherTransactionJournal {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $true)][string]$OperationName,
        [Parameter(Mandatory = $true)][ValidateSet('prepared','committed')][string]$Status,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)][string]$SourceMode,
        [Parameter(Mandatory = $true)][string]$TargetMode,
        [object[]]$Mutations
    )
    $BackupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $BackupPath
    $serializedMutations = @($Mutations | ForEach-Object {
        [ordered]@{
            name = [string]$_.Name
            action = [string]$_.Action
            expected_sha256 = if ([string]::IsNullOrWhiteSpace([string]$_.ExpectedSha256)) { $null } else { ([string]$_.ExpectedSha256).ToLowerInvariant() }
        }
    })
    $journal = [ordered]@{
        schema_version = 1
        operation_id = $OperationId
        operation_name = $OperationName
        status = $Status
        created_at = [DateTime]::UtcNow.ToString('o')
        backup_path = $BackupPath
        source_mode = $SourceMode
        target_mode = $TargetMode
        mutations = $serializedMutations
    }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes((($journal | ConvertTo-Json -Depth 8) + [Environment]::NewLine))
    Write-CodexDurableAdjacentBytes -TargetPath (Get-CodexApiSwitcherJournalPath -CodexHome $CodexHome) -Bytes $bytes -ContainmentRoot $CodexHome
}

function Write-CodexApiSwitcherRestoreJournal {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $true)][ValidateSet('prepared','committed')][string]$Status,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)][string]$DestinationBackupPath,
        [Parameter(Mandatory = $true)][string]$SourceMode,
        [Parameter(Mandatory = $true)][string]$TargetMode,
        [Parameter(Mandatory = $true)]$DestinationDescriptor
    )
    $BackupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $BackupPath
    $DestinationBackupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $DestinationBackupPath
    $serializedMutations = @($DestinationDescriptor.Files.Keys | Sort-Object | ForEach-Object {
        $bytes = $DestinationDescriptor.Files[$_]
        [ordered]@{
            name = [string]$_
            action = if ($null -eq $bytes) { 'Delete' } else { 'Replace' }
            expected_sha256 = if ($null -eq $bytes) { $null } else { Get-CodexSha256ForBytes -Bytes $bytes }
        }
    })
    $journal = [ordered]@{
        schema_version = 2
        operation_kind = 'explicit_restore'
        operation_id = $OperationId
        operation_name = 'Restore Codex API Switcher backup'
        status = $Status
        created_at = [DateTime]::UtcNow.ToString('o')
        backup_path = $BackupPath
        destination_backup_path = $DestinationBackupPath
        source_mode = $SourceMode
        target_mode = $TargetMode
        mutations = $serializedMutations
    }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes((($journal | ConvertTo-Json -Depth 8) + [Environment]::NewLine))
    Write-CodexDurableAdjacentBytes -TargetPath (Get-CodexApiSwitcherJournalPath -CodexHome $CodexHome) -Bytes $bytes -ContainmentRoot $CodexHome
}

function New-CodexApiSwitcherRecoveryStatus {
    param(
        [bool]$Required,
        [bool]$Blocked,
        [string]$Status,
        [AllowNull()][string]$OperationId,
        [AllowNull()][string]$Reason
    )
    return [pscustomobject]@{
        Required = $Required
        Blocked = $Blocked
        Status = $Status
        OperationId = $OperationId
        Reason = $Reason
    }
}

function Test-CodexExactPropertySet {
    param($Value, [string[]]$Expected)
    if ($null -eq $Value) { return $false }
    $actual = @($Value.PSObject.Properties.Name | Sort-Object)
    $wanted = @($Expected | Sort-Object)
    return ($actual.Count -eq $wanted.Count -and (($actual -join '|') -ceq ($wanted -join '|')))
}

function Get-CodexValidatedTransactionJournal {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    $blocked = {
        param([string]$Reason, [AllowNull()][string]$OperationId)
        return [pscustomobject]@{ Recovery=(New-CodexApiSwitcherRecoveryStatus -Required $true -Blocked $true -Status 'blocked' -OperationId $OperationId -Reason $Reason); Journal=$null; Descriptor=$null }
    }
    try { $journalPath = Get-CodexApiSwitcherJournalPath -CodexHome $CodexHome }
    catch { return & $blocked 'Transaction journal path contains an invalid ancestor.' $null }
    if (-not (Test-Path -LiteralPath $journalPath)) {
        return [pscustomobject]@{ Recovery=(New-CodexApiSwitcherRecoveryStatus -Required $false -Blocked $false -Status 'none' -OperationId $null -Reason $null); Journal=$null; Descriptor=$null }
    }
    try {
        $journalItem = Get-Item -Force -LiteralPath $journalPath
        if ($journalItem.PSIsContainer -or (($journalItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            return & $blocked 'Transaction journal path is not a regular file.' $null
        }
        $journal = Get-Content -Raw -Encoding UTF8 -LiteralPath $journalPath | ConvertFrom-Json
    }
    catch { return & $blocked 'Transaction journal JSON is malformed.' $null }

    if ($journal.PSObject.Properties.Name -notcontains 'schema_version' -or ($journal.schema_version -isnot [int] -and $journal.schema_version -isnot [long])) {
        return & $blocked 'Transaction journal schema version is unsupported.' $null
    }
    $schemaVersion = [int]$journal.schema_version
    $fields = @('schema_version','operation_id','operation_name','status','created_at','backup_path','source_mode','target_mode','mutations')
    if ($schemaVersion -eq 2) { $fields += @('operation_kind','destination_backup_path') }
    elseif ($schemaVersion -ne 1) { return & $blocked 'Transaction journal schema version is unsupported.' $null }
    if (-not (Test-CodexExactPropertySet -Value $journal -Expected $fields)) { return & $blocked 'Transaction journal schema fields are invalid.' $null }
    if ($journal.operation_id -isnot [string]) { return & $blocked 'Transaction journal operation ID is invalid.' $null }
    $parsedOperation = [guid]::Empty
    if (-not [guid]::TryParse($journal.operation_id, [ref]$parsedOperation) -or $parsedOperation -eq [guid]::Empty) { return & $blocked 'Transaction journal operation ID is invalid.' $null }
    $operationId = $parsedOperation.ToString()
    if ($journal.operation_name -isnot [string] -or [string]::IsNullOrWhiteSpace($journal.operation_name)) { return & $blocked 'Transaction journal operation name is invalid.' $operationId }
    if ($journal.status -isnot [string] -or $journal.status -notin @('prepared','committed')) { return & $blocked 'Transaction journal status is unsupported.' $operationId }
    if ($journal.created_at -isnot [string]) { return & $blocked 'Transaction journal timestamp is invalid.' $operationId }
    $createdAt = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($journal.created_at, [ref]$createdAt)) { return & $blocked 'Transaction journal timestamp is invalid.' $operationId }
    if ($journal.backup_path -isnot [string] -or -not [IO.Path]::IsPathRooted($journal.backup_path)) { return & $blocked 'Transaction journal backup path is invalid.' $operationId }
    if ($journal.source_mode -isnot [string] -or $journal.source_mode -notin @('codex','lanyi','deepseek')) { return & $blocked 'Transaction journal source mode is invalid.' $operationId }
    if ($journal.target_mode -isnot [string] -or $journal.target_mode -notin @('codex','lanyi','deepseek')) { return & $blocked 'Transaction journal target mode is invalid.' $operationId }
    if ($schemaVersion -eq 2) {
        if ($journal.operation_kind -isnot [string] -or $journal.operation_kind -cne 'explicit_restore') { return & $blocked 'Transaction journal operation kind is invalid.' $operationId }
        if ($journal.destination_backup_path -isnot [string] -or -not [IO.Path]::IsPathRooted($journal.destination_backup_path)) { return & $blocked 'Transaction restore destination backup path is invalid.' $operationId }
    }
    if ($journal.mutations -isnot [System.Array]) { return & $blocked 'Transaction journal mutations are invalid.' $operationId }
    $journalMutationNames = if ($schemaVersion -eq 2) {
        @($script:CodexApiSwitcherV2ManagedFileNames) + @($script:ManagedFileNames)
    }
    else { @($script:CodexApiSwitcherV2ManagedFileNames) }
    foreach ($mutation in @($journal.mutations)) {
        if (-not (Test-CodexExactPropertySet -Value $mutation -Expected @('name','action','expected_sha256'))) { return & $blocked 'Transaction journal mutation schema is invalid.' $operationId }
        if ($mutation.name -isnot [string] -or $mutation.name.Replace('\','/') -notin $journalMutationNames) { return & $blocked 'Transaction journal mutation path is invalid.' $operationId }
        if ($mutation.action -isnot [string] -or $mutation.action -notin @('Preserve','Replace','Delete')) { return & $blocked 'Transaction journal mutation action is invalid.' $operationId }
        if ($null -ne $mutation.expected_sha256 -and ($mutation.expected_sha256 -isnot [string] -or $mutation.expected_sha256 -notmatch '^[0-9a-fA-F]{64}$')) { return & $blocked 'Transaction journal mutation hash is invalid.' $operationId }
        if ($mutation.action -eq 'Replace' -and $null -eq $mutation.expected_sha256) { return & $blocked 'Transaction journal replacement hash is missing.' $operationId }
    }

    try {
        $backupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath ([string]$journal.backup_path)
    }
    catch { return & $blocked 'Transaction journal backup path is invalid.' $operationId }

    $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $backupPath -CodexHome $CodexHome -AllowInvalidConfig:($schemaVersion -eq 2)
    $allowedRecoverySchemas = if ($schemaVersion -eq 2) { @(1,2) } else { @(2) }
    if (-not $descriptor.IsValid -or $descriptor.SchemaVersion -notin $allowedRecoverySchemas) { return & $blocked 'Transaction recovery backup is missing, corrupt, or invalid.' $operationId }
    try { $manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $backupPath 'backup-manifest.json') | ConvertFrom-Json }
    catch { return & $blocked 'Transaction recovery backup manifest is invalid.' $operationId }
    if ($manifest.operation_id -ne $operationId -or $manifest.source_mode -ne $journal.source_mode -or $manifest.target_mode -ne $journal.target_mode) {
        return & $blocked 'Transaction recovery backup metadata does not match the journal.' $operationId
    }
    $destinationDescriptor = $null
    if ($schemaVersion -eq 2) {
        try { $destinationBackupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath ([string]$journal.destination_backup_path) }
        catch { return & $blocked 'Transaction restore destination backup path is invalid.' $operationId }
        $destinationDescriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $destinationBackupPath -CodexHome $CodexHome
        if (-not $destinationDescriptor.IsValid) { return & $blocked 'Transaction restore destination backup is missing, corrupt, or invalid.' $operationId }
    }
    if ($journal.status -eq 'committed' -and $schemaVersion -eq 1) {
        $state = Read-CodexSwitcherState -CodexHome $CodexHome
        if ([string]$state.last_completed_operation_id -ne $operationId) { return & $blocked 'Committed transaction operation ID does not match state.' $operationId }
    }
    elseif ($journal.status -eq 'committed') {
        try { Assert-CodexBackupRestoredExactly -CodexHome $CodexHome -Descriptor $destinationDescriptor }
        catch { return & $blocked 'Committed restore destination does not match the selected backup.' $operationId }
    }
    return [pscustomobject]@{
        Recovery = (New-CodexApiSwitcherRecoveryStatus -Required $true -Blocked $false -Status ([string]$journal.status) -OperationId $operationId -Reason $null)
        Journal = $journal
        Descriptor = $descriptor
        DestinationDescriptor = $destinationDescriptor
    }
}

function Get-CodexApiSwitcherRecoveryStatus {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    return (Get-CodexValidatedTransactionJournal -CodexHome $CodexHome).Recovery
}

function Assert-CodexBackupRestoredExactly {
    param([Parameter(Mandatory = $true)][string]$CodexHome, [Parameter(Mandatory = $true)]$Descriptor)
    $allowed = Get-CodexRestoreAllowedNames -Descriptor $Descriptor
    foreach ($name in $Descriptor.Files.Keys) {
        $path = Get-CodexContainedPath -Root $CodexHome -RelativeName $name -AllowedNames $allowed
        $expected = $Descriptor.Files[$name]
        if ($null -eq $expected) {
            if (Test-Path -LiteralPath $path) { throw "Rollback verification found unexpected $name." }
        }
        else {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Rollback verification found missing $name." }
            $actualHash = Get-CodexSha256ForBytes -Bytes ([IO.File]::ReadAllBytes($path))
            $expectedHash = Get-CodexSha256ForBytes -Bytes $expected
            if ($actualHash -ne $expectedHash) { throw "Rollback verification hash mismatch for $name." }
        }
    }
}

function Remove-CodexApiSwitcherTransactionJournal {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    $path = Get-CodexApiSwitcherJournalPath -CodexHome $CodexHome
    Assert-CodexPathChain -CodexHome $CodexHome -Path (Split-Path -Parent $path) -LeafType Directory | Out-Null
    Assert-CodexPathChain -CodexHome $CodexHome -Path $path -LeafType File | Out-Null
    Remove-Item -LiteralPath $path -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $path) { throw 'Transaction journal deletion verification failed.' }
}

function Recover-CodexApiSwitcherTransactionInternal {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    $validated = Get-CodexValidatedTransactionJournal -CodexHome $CodexHome
    if (-not $validated.Recovery.Required) {
        Remove-CodexApiSwitcherStaleAdjacentArtifactsInternal -CodexHome $CodexHome
        return [pscustomobject]@{ Recovered=$false; Status='none'; OperationId=$null }
    }
    if ($validated.Recovery.Blocked) { throw "Transaction recovery blocked: $($validated.Recovery.Reason)" }
    if ($validated.Recovery.Status -eq 'prepared') {
        Restore-BackupFilesInternal -CodexHome $CodexHome -Descriptor $validated.Descriptor
        Assert-CodexBackupRestoredExactly -CodexHome $CodexHome -Descriptor $validated.Descriptor
    }
    Remove-CodexApiSwitcherTransactionJournal -CodexHome $CodexHome
    Remove-CodexApiSwitcherStaleAdjacentArtifactsInternal -CodexHome $CodexHome
    return [pscustomobject]@{ Recovered=$true; Status=$validated.Recovery.Status; OperationId=$validated.Recovery.OperationId }
}

function Recover-CodexApiSwitcherTransaction {
    param([Parameter(Mandatory = $true)][string]$CodexHome)
    $lock = $null
    try {
        $lock = Enter-CodexApiSwitcherLock -CodexHome $CodexHome
        return Recover-CodexApiSwitcherTransactionInternal -CodexHome $CodexHome
    }
    finally { if ($lock) { Exit-CodexApiSwitcherLock -Lock $lock } }
}

function Get-CodexContainedPath {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$RelativeName,
        [Parameter(Mandatory = $true)][string[]]$AllowedNames,
        [ValidateSet('Any','File','Directory')][string]$LeafType = 'Any'
    )
    $normalized = $RelativeName.Replace('\','/')
    if ([IO.Path]::IsPathRooted($RelativeName) -or @($normalized.Split('/')) -contains '..' -or $normalized -notin $AllowedNames) {
        throw "Path must be relative and allowlisted: $RelativeName"
    }
    $rootFull = Get-CodexNormalizedFullPath $Root
    $candidate = [IO.Path]::GetFullPath((Join-Path $rootFull ($normalized -replace '/', [IO.Path]::DirectorySeparatorChar)))
    $prefix = $rootFull + [IO.Path]::DirectorySeparatorChar
    if (-not $candidate.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw "Path escapes root: $RelativeName" }
    return Assert-CodexPathChain -CodexHome $rootFull -Path $candidate -LeafType $LeafType
}

function Get-FileSha256 {
    param([string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Enter-CodexApiSwitcherLock {
    param([string]$CodexHome = (Get-DefaultCodexHome))
    Assert-CodexPathChain -CodexHome $CodexHome -Path $CodexHome -LeafType Directory | Out-Null
    if (-not (Test-Path -LiteralPath $CodexHome)) { New-Item -ItemType Directory -Path $CodexHome -Force | Out-Null }
    Assert-CodexPathChain -CodexHome $CodexHome -Path $CodexHome -LeafType Directory | Out-Null
    $path = Get-CodexContainedPath -Root $CodexHome -RelativeName 'api-switcher.lock' -AllowedNames @('api-switcher.lock') -LeafType File
    try { return [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
    catch { throw 'Another Codex API Switcher mutation is running; could not acquire api-switcher.lock.' }
}

function Exit-CodexApiSwitcherLock {
    param([Parameter(Mandatory = $true)]$Lock)
    $Lock.Dispose()
}

function New-CodexApiSwitcherBackupInternal {
    param(
        [string]$CodexHome = (Get-DefaultCodexHome),
        [string]$OperationId,
        [string]$SourceMode,
        [string]$TargetMode,
        [switch]$SkipSourceValidation,
        [ValidateSet(1,2)][int]$SchemaVersion = 2
    )
    $configPath = Join-Path $CodexHome 'config.toml'
    if (-not $SkipSourceValidation -and (Test-Path -LiteralPath $configPath -PathType Leaf)) { Test-TomlFile -Path $configPath | Out-Null }
    if ([string]::IsNullOrWhiteSpace($OperationId)) {
        $OperationId = [guid]::NewGuid().ToString()
    }
    else {
        $parsedOperationId = [guid]::Empty
        if (-not [guid]::TryParse($OperationId, [ref]$parsedOperationId) -or $parsedOperationId -eq [guid]::Empty) {
            throw 'OperationId must be a non-empty GUID.'
        }
        $OperationId = $parsedOperationId.ToString()
    }
    $manifestSourceMode = if ([string]::IsNullOrWhiteSpace($SourceMode)) { $null } else { $SourceMode }
    $manifestTargetMode = if ([string]::IsNullOrWhiteSpace($TargetMode)) { $null } else { $TargetMode }
    $managedNames = if ($SchemaVersion -eq 1) { @($script:ManagedFileNames) } else { @($script:CodexApiSwitcherV2ManagedFileNames) }
    $presenceName = if ($SchemaVersion -eq 1) { 'exists' } else { 'existed' }
    $entries = @()
    $payloads = @{}
    foreach ($fileName in $managedNames) {
        $source = Get-CodexContainedPath -Root $CodexHome -RelativeName $fileName -AllowedNames $managedNames
        $existed = Test-Path -LiteralPath $source -PathType Leaf
        $entry = [ordered]@{ name = $fileName }
        $entry[$presenceName] = [bool]$existed
        $entry['sha256'] = $null
        if ($existed) {
            $bytes = [IO.File]::ReadAllBytes($source)
            $payloads[$fileName] = $bytes
            $entry.sha256 = Get-CodexSha256ForBytes -Bytes $bytes
        }
        $entries += [PSCustomObject]$entry
    }
    $manifest = [ordered]@{
        schema_version = $SchemaVersion
        operation_id = $OperationId
        source_mode = $manifestSourceMode
        target_mode = $manifestTargetMode
        created_at = [DateTime]::UtcNow.ToString('o')
        complete = $false
        files = $entries
    }
    $utf8 = [Text.UTF8Encoding]::new($false)
    $root = Get-CodexApiSwitcherBackupRootPath -CodexHome $CodexHome
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    Assert-CodexPathChain -CodexHome $CodexHome -Path $root -LeafType Directory | Out-Null
    $name = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fffffff') + '-' + [guid]::NewGuid().ToString('N')
    $backupPath = Join-Path $root $name
    New-Item -ItemType Directory -Path $backupPath | Out-Null
    $backupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $backupPath
    $manifestPath = Join-Path $backupPath 'backup-manifest.json'
    Assert-CodexPathChain -CodexHome $CodexHome -Path (Split-Path -Parent $manifestPath) -LeafType Directory | Out-Null
    Write-CodexDurableBytes -Path $manifestPath -Bytes $utf8.GetBytes((($manifest | ConvertTo-Json -Depth 8) + [Environment]::NewLine)) -ContainmentRoot $CodexHome
    $faultAfterPayload = 0
    if ($env:CODEX_API_SWITCHER_TEST_MODE -eq '1' -and $env:CODEX_API_SWITCHER_FAULT_AFTER_BACKUP_PAYLOAD_COUNT -match '^\d+$') { $faultAfterPayload = [int]$env:CODEX_API_SWITCHER_FAULT_AFTER_BACKUP_PAYLOAD_COUNT }
    $payloadWrites = 0
    foreach ($entry in $entries) {
        if (-not $entry.$presenceName) { continue }
        $destination = Get-CodexContainedPath -Root $backupPath -RelativeName $entry.name -AllowedNames $managedNames
        Assert-CodexPathChain -CodexHome $CodexHome -Path (Split-Path -Parent $destination) -LeafType Directory | Out-Null
        Write-CodexDurableBytes -Path $destination -Bytes $payloads[$entry.name] -ContainmentRoot $CodexHome
        $payloadWrites++
        if ($faultAfterPayload -gt 0 -and $payloadWrites -eq $faultAfterPayload) { throw "Injected backup payload failure after payload $payloadWrites." }
    }
    foreach ($entry in $entries) {
        if ($entry.$presenceName) {
            $path = Get-CodexContainedPath -Root $backupPath -RelativeName $entry.name -AllowedNames $managedNames
            if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-FileSha256 -Path $path) -ne $entry.sha256) { throw "Backup verification failed for $($entry.name)." }
        }
    }
    $manifest.complete = $true
    $completePath = "$manifestPath.complete-$([guid]::NewGuid().ToString('N'))"
    $replaceBackup = "$manifestPath.replace-$([guid]::NewGuid().ToString('N'))"
    try {
        Assert-CodexPathChain -CodexHome $CodexHome -Path (Split-Path -Parent $completePath) -LeafType Directory | Out-Null
        Write-CodexDurableBytes -Path $completePath -Bytes $utf8.GetBytes((($manifest | ConvertTo-Json -Depth 8) + [Environment]::NewLine)) -ContainmentRoot $CodexHome
        [IO.File]::Replace($completePath, $manifestPath, $replaceBackup, $true)
    }
    finally {
        Remove-Item -LiteralPath $completePath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $replaceBackup -Force -ErrorAction SilentlyContinue
    }
    return $backupPath
}

function New-CodexApiSwitcherBackup {
    param(
        [string]$CodexHome = (Get-DefaultCodexHome),
        [string]$OperationId,
        [string]$SourceMode,
        [string]$TargetMode,
        [switch]$SkipSourceValidation
    )
    $lock = $null
    try {
        $lock = Enter-CodexApiSwitcherLock -CodexHome $CodexHome
        Recover-CodexApiSwitcherTransactionInternal -CodexHome $CodexHome | Out-Null
        return New-CodexApiSwitcherBackupInternal -CodexHome $CodexHome -OperationId $OperationId -SourceMode $SourceMode -TargetMode $TargetMode -SkipSourceValidation:$SkipSourceValidation -SchemaVersion 2
    }
    finally { if ($lock) { Exit-CodexApiSwitcherLock -Lock $lock } }
}

function New-InvalidCodexApiSwitcherBackupDescriptor {
    param([string]$BackupPath, [int]$SchemaVersion = 0)
    return [pscustomobject]@{ Path=$BackupPath; IsValid=$false; SchemaVersion=$SchemaVersion; ExactPresence=$false; Files=@{}; Format='invalid' }
}

function Test-CodexManifestStringOrNull {
    param($Manifest, [string]$Name)
    if ($Manifest.PSObject.Properties.Name -notcontains $Name) { return $false }
    $value = $Manifest.$Name
    if ($null -eq $value) { return $true }
    return $value -is [string] -and -not [string]::IsNullOrWhiteSpace($value)
}

function Test-CodexV2ManifestMetadata {
    param($Manifest)
    foreach ($name in @('operation_id','source_mode','target_mode','created_at','complete','files')) {
        if ($Manifest.PSObject.Properties.Name -notcontains $name) { return $false }
    }
    if ($Manifest.operation_id -isnot [string]) { return $false }
    $operationId = [guid]::Empty
    if (-not [guid]::TryParse($Manifest.operation_id, [ref]$operationId)) { return $false }
    if ($operationId -eq [guid]::Empty) { return $false }
    if (-not (Test-CodexManifestStringOrNull -Manifest $Manifest -Name 'source_mode')) { return $false }
    if (-not (Test-CodexManifestStringOrNull -Manifest $Manifest -Name 'target_mode')) { return $false }
    if ($Manifest.created_at -isnot [string]) { return $false }
    $createdAt = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Manifest.created_at, [ref]$createdAt)) { return $false }
    if ($Manifest.complete -isnot [bool] -or $Manifest.files -isnot [System.Array]) { return $false }
    return $true
}

function Get-CodexApiSwitcherBackupDescriptorInternal {
    param([string]$BackupPath, [switch]$AllowInvalidConfig)
    $invalid = New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Container)) { return $invalid }
    try {
        $backupItem = Get-Item -Force -LiteralPath $BackupPath
        if (($backupItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $invalid }
    }
    catch { return $invalid }
    $manifestPath = Join-Path $BackupPath 'backup-manifest.json'
    $files = @{}
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $manifestItem = Get-Item -Force -LiteralPath $manifestPath
            if (($manifestItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $invalid }
        }
        catch { return $invalid }
        try { $manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath $manifestPath | ConvertFrom-Json }
        catch { return $invalid }
        if ($manifest.PSObject.Properties.Name -notcontains 'schema_version' -or ($manifest.schema_version -isnot [int] -and $manifest.schema_version -isnot [long])) { return $invalid }
        $schemaVersion = [int]$manifest.schema_version
        if ($schemaVersion -notin @(1,2)) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
        if ($manifest.PSObject.Properties.Name -notcontains 'complete' -or $manifest.complete -isnot [bool] -or -not $manifest.complete) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
        if ($manifest.PSObject.Properties.Name -notcontains 'files' -or $manifest.files -isnot [System.Array]) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
        if ($schemaVersion -eq 2 -and -not (Test-CodexV2ManifestMetadata -Manifest $manifest)) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
        $allowed = if ($schemaVersion -eq 2) { @($script:CodexApiSwitcherV2ManagedFileNames) } else { @($script:ManagedFileNames) }
        foreach ($fileName in $allowed) {
            $entry = @($manifest.files | Where-Object { $_.name -eq $fileName })
            if ($entry.Count -ne 1) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
            $presenceName = if ($schemaVersion -eq 2) { 'existed' } else { 'exists' }
            if ($entry[0].PSObject.Properties.Name -notcontains 'name' -or $entry[0].name -isnot [string]) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
            if ($entry[0].PSObject.Properties.Name -notcontains $presenceName -or $entry[0].$presenceName -isnot [bool]) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
            if ($entry[0].PSObject.Properties.Name -notcontains 'sha256') { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
            $existed = $entry[0].$presenceName
            if ($existed -and ($entry[0].sha256 -isnot [string] -or $entry[0].sha256 -notmatch '^[0-9a-fA-F]{64}$')) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
            if (-not $existed -and $null -ne $entry[0].sha256) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
            if ($existed) {
                try { $path = Get-CodexContainedPath -Root $BackupPath -RelativeName $fileName -AllowedNames $allowed }
                catch { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
                if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
                if ([string]::IsNullOrWhiteSpace([string]$entry[0].sha256) -or (Get-FileSha256 -Path $path) -ne ([string]$entry[0].sha256).ToLowerInvariant()) {
                    return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion)
                }
                try {
                    if ($fileName -eq 'config.toml') {
                        if (-not $AllowInvalidConfig) { Test-TomlFile -Path $path | Out-Null }
                    }
                    else { Test-JsonFile -Path $path | Out-Null }
                }
                catch { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
                $files[$fileName] = [IO.File]::ReadAllBytes($path)
            }
            else { $files[$fileName] = $null }
        }
        if (@($manifest.files).Count -ne $allowed.Count) { return (New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -SchemaVersion $schemaVersion) }
        return [PSCustomObject]@{ Path=$BackupPath; IsValid=$true; SchemaVersion=$schemaVersion; ExactPresence=$true; Files=$files; Format="v$schemaVersion" }
    }
    try { $legacyConfig = Get-CodexContainedPath -Root $BackupPath -RelativeName 'config.toml' -AllowedNames $script:ManagedFileNames }
    catch { return $invalid }
    if (-not (Test-Path -LiteralPath $legacyConfig -PathType Leaf)) { return $invalid }
    try { Test-TomlFile -Path $legacyConfig | Out-Null } catch { return $invalid }
    $files['config.toml'] = [IO.File]::ReadAllBytes($legacyConfig)
    return [PSCustomObject]@{ Path=$BackupPath; IsValid=$true; SchemaVersion=0; ExactPresence=$false; Files=$files; Format='legacy' }
}

function Get-CodexApiSwitcherBackupDescriptor {
    param([string]$BackupPath, [string]$CodexHome, [switch]$AllowInvalidConfig)
    if (-not [string]::IsNullOrWhiteSpace($CodexHome)) {
        try { $BackupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $BackupPath }
        catch { return New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath }
    }
    try { return Get-CodexApiSwitcherBackupDescriptorInternal -BackupPath $BackupPath -AllowInvalidConfig:$AllowInvalidConfig }
    catch { return New-InvalidCodexApiSwitcherBackupDescriptor -BackupPath $BackupPath }
}

function Get-BackupDescriptor {
    param([string]$BackupPath)
    $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $BackupPath
    if ($descriptor.IsValid) { return $descriptor }
    return $null
}

function Get-ValidCodexApiSwitcherBackups {
    param([string]$CodexHome = (Get-DefaultCodexHome))
    $root = Get-CodexApiSwitcherBackupRootPath -CodexHome $CodexHome
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @() }
    $result = @()
    foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory | Sort-Object Name -Descending)) {
        try {
            $selected = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $directory.FullName
            $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $selected -CodexHome $CodexHome
        }
        catch { continue }
        if ($descriptor.IsValid) { $result += $descriptor }
    }
    return $result
}

function Get-LatestCodexApiSwitcherBackup {
    param([string]$CodexHome = (Get-DefaultCodexHome))
    $root = Get-CodexApiSwitcherBackupRootPath -CodexHome $CodexHome
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $null }
    foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory | Sort-Object Name -Descending)) {
        try {
            $selected = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $directory.FullName
            $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $selected -CodexHome $CodexHome
        }
        catch { continue }
        if ($descriptor.IsValid -and $descriptor.SchemaVersion -ne 1) { return $descriptor }
    }
    return $null
}

function Set-AdjacentFileBytes {
    param([string]$TargetPath, [byte[]]$Bytes, [string]$CodexHome)
    Write-CodexDurableAdjacentBytes -TargetPath $TargetPath -Bytes $Bytes -ContainmentRoot $CodexHome
}

function Get-CodexRestoreAllowedNames {
    param($Descriptor)
    if ($Descriptor.SchemaVersion -eq 2) { return @($script:CodexApiSwitcherV2ManagedFileNames) }
    if ($Descriptor.SchemaVersion -eq 1) { return @($script:ManagedFileNames) }
    return @('config.toml')
}

function Assert-CodexRestoreDestinationPreflight {
    param([string]$CodexHome, $Descriptor)
    $allowed = Get-CodexRestoreAllowedNames -Descriptor $Descriptor
    foreach ($fileName in $Descriptor.Files.Keys) {
        $target = Get-CodexContainedPath -Root $CodexHome -RelativeName $fileName -AllowedNames $allowed
        $normalized = $fileName.Replace('\','/')
        $parent = [IO.Path]::GetFullPath($CodexHome)
        $segments = @($normalized.Split('/'))
        for ($index = 0; $index -lt ($segments.Count - 1); $index++) {
            $parent = Join-Path $parent $segments[$index]
            $parentItem = Get-Item -Force -LiteralPath $parent -ErrorAction SilentlyContinue
            if ($parentItem -and -not $parentItem.PSIsContainer) { throw "Restore parent path is not a directory: $fileName" }
        }
        $item = Get-Item -Force -LiteralPath $target -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        if ($item.PSIsContainer) { throw "Restore target must be a regular file or absent, not a directory: $fileName" }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Restore target reparse path is not allowed: $fileName" }
        if ($null -eq $Descriptor.Files[$fileName]) {
            $probe = $null
            try { $probe = [IO.File]::Open($target, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
            catch { throw "Restore target cannot be safely removed as a file: $fileName" }
            finally { if ($probe) { $probe.Dispose() } }
        }
    }
}

function Remove-CodexFileExactly {
    param([string]$Path, [string]$Name)
    $item = Get-Item -Force -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $item) { return }
    if ($item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) { throw "Delete target is not a regular file: $Name" }
    Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $Path) { throw "Delete verification found unexpected path: $Name" }
}

function Restore-BackupFilesInternal {
    param([string]$CodexHome, $Descriptor, [int]$CrashAfterMutationCount = 0)
    $allowed = Get-CodexRestoreAllowedNames -Descriptor $Descriptor
    Assert-CodexRestoreDestinationPreflight -CodexHome $CodexHome -Descriptor $Descriptor
    $mutationCount = 0
    foreach ($fileName in $Descriptor.Files.Keys) {
        if (-not $Descriptor.Files.ContainsKey($fileName)) { continue }
        $target = Get-CodexContainedPath -Root $CodexHome -RelativeName $fileName -AllowedNames $allowed
        $bytes = $Descriptor.Files[$fileName]
        if ($null -eq $bytes) { Remove-CodexFileExactly -Path $target -Name $fileName }
        else { Set-AdjacentFileBytes -TargetPath $target -Bytes $bytes -CodexHome $CodexHome }
        $mutationCount++
        if ($CrashAfterMutationCount -gt 0 -and $mutationCount -eq $CrashAfterMutationCount) {
            [Diagnostics.Process]::GetCurrentProcess().Kill()
            [Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
        }
    }
    $config = Join-Path $CodexHome 'config.toml'
    if (Test-Path -LiteralPath $config -PathType Leaf) { Test-TomlFile -Path $config | Out-Null }
}

function Convert-DesiredValueToBytes {
    param($Value)
    if ($Value -is [byte[]]) { return $Value }
    return [Text.UTF8Encoding]::new($false).GetBytes([string]$Value)
}

function Invoke-CodexApiSwitcherTransaction {
    param(
        [string]$CodexHome,
        [hashtable]$DesiredFiles,
        [object[]]$Mutations,
        [string]$OperationName,
        [scriptblock]$Verify,
        [switch]$RequireDeepSeekCatalog,
        [switch]$AllowInvalidSource,
        [string]$OperationId,
        [string]$SourceMode,
        [string]$TargetMode,
        $SourceSnapshot
    )
    if ($null -eq $Mutations) {
        $Mutations = @()
        foreach ($fileName in @($DesiredFiles.Keys)) {
            $value = $DesiredFiles[$fileName]
            if ($null -eq $value) {
                $Mutations += New-CodexFileMutation -Name $fileName -Action Delete
            }
            else {
                $Mutations += New-CodexFileMutation -Name $fileName -Action Replace -Bytes (Convert-DesiredValueToBytes $value)
            }
        }
    }
    $validatedMutations = @()
    $mutationNames = @{}
    foreach ($mutation in @($Mutations)) {
        if ($null -eq $mutation) { throw 'Transaction mutation cannot be null.' }
        $validated = New-CodexFileMutation -Name ([string]$mutation.Name) -Action ([string]$mutation.Action) -Bytes $mutation.Bytes -ExpectedSha256 ([string]$mutation.ExpectedSha256) -Owner ([string]$mutation.Owner)
        if ($mutationNames.ContainsKey($validated.Name)) { throw "Duplicate mutation path: $($validated.Name)" }
        $mutationNames[$validated.Name] = $true
        $validatedMutations += $validated
    }
    if ([string]::IsNullOrWhiteSpace($OperationId)) { $OperationId = [guid]::NewGuid().ToString() }
    else {
        $parsedOperation = [guid]::Empty
        if (-not [guid]::TryParse($OperationId, [ref]$parsedOperation) -or $parsedOperation -eq [guid]::Empty) { throw 'OperationId must be a non-empty GUID.' }
        $OperationId = $parsedOperation.ToString()
    }
    if ([string]::IsNullOrWhiteSpace($OperationName)) { $OperationName = 'Codex API Switcher transaction' }
    $lock = $null
    $backupPath = $null
    $staged = @{}
    $preparedDurable = $false
    $committedDurable = $false
    $simulatedCrash = $false
    $faultAfterReplacement = 0
    if ($env:CODEX_API_SWITCHER_TEST_MODE -eq '1' -and $env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT -match '^\d+$') { $faultAfterReplacement = [int]$env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT }
    elseif ($env:CODEX_API_SWITCHER_TEST_MODE -eq '1' -and $env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE -eq '1') { $faultAfterReplacement = 1 }
    $crashAfterMutation = 0
    if ($env:CODEX_API_SWITCHER_TEST_MODE -eq '1' -and $env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_MUTATION_COUNT -match '^\d+$') { $crashAfterMutation = [int]$env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_MUTATION_COUNT }
    $crashAfterStage = 0
    if ($env:CODEX_API_SWITCHER_TEST_MODE -eq '1' -and $env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_STAGE_COUNT -match '^\d+$') { $crashAfterStage = [int]$env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_STAGE_COUNT }
    try {
        $lock = Enter-CodexApiSwitcherLock -CodexHome $CodexHome
        Recover-CodexApiSwitcherTransactionInternal -CodexHome $CodexHome | Out-Null
        if ($null -ne $SourceSnapshot) {
            Assert-CodexApiSwitcherSourceSnapshotCurrent -CodexHome $CodexHome -ExpectedSnapshot $SourceSnapshot
            if ([string]::IsNullOrWhiteSpace($SourceMode)) { $SourceMode = $SourceSnapshot.source_mode }
            elseif ($SourceMode -cne $SourceSnapshot.source_mode) { throw 'Concurrent source changed since planning; retry the operation.' }
        }
        if ([string]::IsNullOrWhiteSpace($SourceMode)) { $SourceMode = Get-CodexTransactionModeName -CodexHome $CodexHome }
        if ([string]::IsNullOrWhiteSpace($TargetMode)) { $TargetMode = $SourceMode }
        if ($SourceMode -notin @('codex','lanyi','deepseek') -or $TargetMode -notin @('codex','lanyi','deepseek')) { throw 'Transaction source and target modes are invalid.' }

        $actionable = @($validatedMutations | Where-Object { $_.Action -ne 'Preserve' })
        if ($actionable.Count -eq 0) {
            if ($Verify) { & $Verify }
            return [pscustomobject]@{ OperationId=$OperationId; BackupPath=$null; Status='unchanged' }
        }

        $stateMutation = @($validatedMutations | Where-Object { $_.Name -eq 'api-switcher-state.json' })
        if ($stateMutation.Count -gt 0 -and $stateMutation[0].Action -eq 'Delete') { throw 'Transaction state cannot be deleted during a managed operation.' }
        $stateInputBytes = if ($stateMutation.Count -gt 0 -and $stateMutation[0].Action -eq 'Replace') { $stateMutation[0].Bytes } else { $null }
        $operationStateBytes = ConvertTo-CodexSwitcherStateBytesForOperation -CodexHome $CodexHome -OperationId $OperationId -StateBytes $stateInputBytes
        $effectiveMutations = @()
        $stateAdded = $false
        $stageWrites = 0
        foreach ($mutation in $validatedMutations) {
            if ($mutation.Name -eq 'api-switcher-state.json') {
                $effectiveMutations += New-CodexFileMutation -Name 'api-switcher-state.json' -Action Replace -Bytes $operationStateBytes
                $stateAdded = $true
            }
            else { $effectiveMutations += $mutation }
        }
        if (-not $stateAdded) { $effectiveMutations += New-CodexFileMutation -Name 'api-switcher-state.json' -Action Replace -Bytes $operationStateBytes }
        $validatedMutations = @(Get-CodexOrderedMutations -Mutations $effectiveMutations -SourceMode $SourceMode -TargetMode $TargetMode)

        $configPath = Join-Path $CodexHome 'config.toml'
        if (-not $AllowInvalidSource -and (Test-Path -LiteralPath $configPath -PathType Leaf)) { Test-TomlFile -Path $configPath | Out-Null }
        foreach ($mutation in $validatedMutations) {
            $fileName = $mutation.Name
            $targetPath = Get-CodexContainedPath -Root $CodexHome -RelativeName $fileName -AllowedNames $script:CodexApiSwitcherV2ManagedFileNames
            if ($mutation.Action -eq 'Delete') {
                if ($fileName -eq $script:DeepSeekCatalogRelativePath -and (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
                    $actualBeforeDelete = Get-FileSha256 -Path $targetPath
                    if ($actualBeforeDelete -ne $mutation.ExpectedSha256.ToLowerInvariant()) { throw "Managed catalog deletion hash guard failed: $fileName" }
                }
                continue
            }
            if ($mutation.Action -ne 'Replace') { continue }
            $path = "$targetPath.stage-$([guid]::NewGuid().ToString('N'))"
            $stageParent = Split-Path -Parent $path
            if ($stageParent -and -not (Test-Path -LiteralPath $stageParent -PathType Container)) { New-Item -ItemType Directory -Path $stageParent -Force | Out-Null }
            $staged[$fileName] = $path
            Assert-CodexPathChain -CodexHome $CodexHome -Path $stageParent -LeafType Directory | Out-Null
            Write-CodexDurableBytes -Path $path -Bytes $mutation.Bytes -ContainmentRoot $CodexHome
            if ($fileName -eq 'config.toml') { Test-TomlFile -Path $path | Out-Null } else { Test-JsonFile -Path $path | Out-Null }
            if ($fileName -eq $script:DeepSeekCatalogRelativePath -and $RequireDeepSeekCatalog) { Test-DeepSeekModelCatalog -Path $path | Out-Null }
            if ((Get-FileSha256 -Path $path) -ne $mutation.ExpectedSha256.ToLowerInvariant()) { throw "Staged replacement hash mismatch for $fileName." }
            $stageWrites++
            if ($crashAfterStage -gt 0 -and $stageWrites -eq $crashAfterStage) {
                [Diagnostics.Process]::GetCurrentProcess().Kill()
                [Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
            }
        }

        $backupPath = New-CodexApiSwitcherBackupInternal -CodexHome $CodexHome -OperationId $OperationId -SourceMode $SourceMode -TargetMode $TargetMode -SkipSourceValidation:$AllowInvalidSource -SchemaVersion 2
        $backupDescriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $backupPath -CodexHome $CodexHome
        if (-not $backupDescriptor.IsValid -or $backupDescriptor.SchemaVersion -ne 2) { throw 'Transaction backup validation failed before mutation.' }
        Write-CodexApiSwitcherTransactionJournal -CodexHome $CodexHome -OperationId $OperationId -OperationName $OperationName -Status prepared -BackupPath $backupPath -SourceMode $SourceMode -TargetMode $TargetMode -Mutations $validatedMutations
        $preparedDurable = $true

        $replacements = 0
        foreach ($mutation in $validatedMutations) {
            if ($mutation.Action -eq 'Preserve') { continue }
            $fileName = $mutation.Name
            $target = Get-CodexContainedPath -Root $CodexHome -RelativeName $fileName -AllowedNames $script:CodexApiSwitcherV2ManagedFileNames
            if ($mutation.Action -eq 'Delete') {
                Remove-CodexFileExactly -Path $target -Name $fileName
            }
            else {
                $bytes = [IO.File]::ReadAllBytes($staged[$fileName])
                Set-AdjacentFileBytes -TargetPath $target -Bytes $bytes -CodexHome $CodexHome
            }
            $replacements++
            if ($mutation.Action -eq 'Delete') {
                if (Test-Path -LiteralPath $target) { throw "Post-write verification found unexpected $fileName." }
            }
            elseif (-not (Test-Path -LiteralPath $target -PathType Leaf) -or (Get-FileSha256 -Path $target) -ne $mutation.ExpectedSha256.ToLowerInvariant()) {
                throw "Post-write verification failed for $fileName."
            }
            if ($crashAfterMutation -gt 0 -and $replacements -eq $crashAfterMutation) {
                $simulatedCrash = $true
                throw "Injected crash after mutation $replacements."
            }
            if ($faultAfterReplacement -gt 0 -and $replacements -eq $faultAfterReplacement) { throw "Injected failure after replacement $replacements." }
        }
        foreach ($mutation in $validatedMutations) {
            if ($mutation.Action -eq 'Preserve') { continue }
            $fileName = $mutation.Name
            $target = Get-CodexContainedPath -Root $CodexHome -RelativeName $fileName -AllowedNames $script:CodexApiSwitcherV2ManagedFileNames
            if ($mutation.Action -eq 'Delete') {
                if (Test-Path -LiteralPath $target) { throw "Post-write verification found unexpected $fileName." }
            }
            else {
                if (-not (Test-Path -LiteralPath $target -PathType Leaf) -or (Get-FileSha256 -Path $target) -ne $mutation.ExpectedSha256.ToLowerInvariant()) { throw "Post-write verification failed for $fileName." }
            }
        }
        if ($Verify) { & $Verify }
        $state = Read-CodexSwitcherState -CodexHome $CodexHome
        if ([string]$state.last_completed_operation_id -ne $OperationId) { throw 'Destination state operation ID does not match the transaction.' }
        Write-CodexApiSwitcherTransactionJournal -CodexHome $CodexHome -OperationId $OperationId -OperationName $OperationName -Status committed -BackupPath $backupPath -SourceMode $SourceMode -TargetMode $TargetMode -Mutations $validatedMutations
        $committedDurable = $true
        $committedValidation = Get-CodexValidatedTransactionJournal -CodexHome $CodexHome
        if ($committedValidation.Recovery.Blocked -or $committedValidation.Recovery.Status -ne 'committed' -or $committedValidation.Recovery.OperationId -ne $OperationId) { throw 'Committed journal and destination state did not reconcile.' }
        Remove-CodexApiSwitcherTransactionJournal -CodexHome $CodexHome
        return [pscustomobject]@{ OperationId=$OperationId; BackupPath=$backupPath; Status='committed' }
    }
    catch {
        if ($simulatedCrash) { throw }
        $original = $_.Exception.Message
        if ($committedDurable) { throw "$OperationName committed, but journal reconciliation cleanup failed: $original" }
        if ($backupPath) {
            $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $backupPath -CodexHome $CodexHome
            if (-not $descriptor.IsValid -or $descriptor.SchemaVersion -ne 2) { throw "$OperationName failed and rollback backup is invalid: $original" }
            try {
                Restore-BackupFilesInternal -CodexHome $CodexHome -Descriptor $descriptor
                Assert-CodexBackupRestoredExactly -CodexHome $CodexHome -Descriptor $descriptor
                if (Test-Path -LiteralPath (Get-CodexApiSwitcherJournalPath -CodexHome $CodexHome) -PathType Leaf) { Remove-CodexApiSwitcherTransactionJournal -CodexHome $CodexHome }
            }
            catch { throw "$OperationName failed; rollback also failed: $original / $($_.Exception.Message)" }
            throw "$OperationName failed and was rolled back: $original"
        }
        throw
    }
    finally {
        foreach ($path in $staged.Values) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        if ($lock) { Exit-CodexApiSwitcherLock -Lock $lock }
    }
}

function Restore-CodexApiSwitcherBackup {
    param([string]$CodexHome = (Get-DefaultCodexHome), [string]$BackupPath)
    $lock = $null
    $safetyBackupPath = $null
    $preparedDurable = $false
    $committedDurable = $false
    $descriptor = $null
    try {
        $lock = Enter-CodexApiSwitcherLock -CodexHome $CodexHome
        Recover-CodexApiSwitcherTransactionInternal -CodexHome $CodexHome | Out-Null
        $BackupPath = Assert-CodexApiSwitcherBackupPath -CodexHome $CodexHome -BackupPath $BackupPath
        $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $BackupPath -CodexHome $CodexHome
        if (-not $descriptor.IsValid) { throw "Backup is incomplete, corrupt, or invalid: $BackupPath" }
        Assert-CodexRestoreDestinationPreflight -CodexHome $CodexHome -Descriptor $descriptor
        $operationId = [guid]::NewGuid().ToString()
        try { $sourceMode = Get-CodexTransactionModeName -CodexHome $CodexHome }
        catch { $sourceMode = 'codex' }
        $safetySchemaVersion = if ($descriptor.SchemaVersion -eq 1) { 1 } else { 2 }
        $safetyBackupPath = New-CodexApiSwitcherBackupInternal -CodexHome $CodexHome -OperationId $operationId -SourceMode $sourceMode -TargetMode $sourceMode -SkipSourceValidation -SchemaVersion $safetySchemaVersion
        $safetyDescriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $safetyBackupPath -CodexHome $CodexHome -AllowInvalidConfig
        if (-not $safetyDescriptor.IsValid -or $safetyDescriptor.SchemaVersion -ne $safetySchemaVersion) { throw 'Restore safety backup validation failed before mutation.' }
        Write-CodexApiSwitcherRestoreJournal -CodexHome $CodexHome -OperationId $operationId -Status prepared -BackupPath $safetyBackupPath -DestinationBackupPath $BackupPath -SourceMode $sourceMode -TargetMode $sourceMode -DestinationDescriptor $descriptor
        $preparedDurable = $true

        $crashAfterMutation = 0
        if ($env:CODEX_API_SWITCHER_TEST_MODE -eq '1' -and $env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_RESTORE_MUTATION_COUNT -match '^\d+$') {
            $crashAfterMutation = [int]$env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_RESTORE_MUTATION_COUNT
        }
        Restore-BackupFilesInternal -CodexHome $CodexHome -Descriptor $descriptor -CrashAfterMutationCount $crashAfterMutation
        Assert-CodexBackupRestoredExactly -CodexHome $CodexHome -Descriptor $descriptor
        Write-CodexApiSwitcherRestoreJournal -CodexHome $CodexHome -OperationId $operationId -Status committed -BackupPath $safetyBackupPath -DestinationBackupPath $BackupPath -SourceMode $sourceMode -TargetMode $sourceMode -DestinationDescriptor $descriptor
        $committedDurable = $true
        $committedValidation = Get-CodexValidatedTransactionJournal -CodexHome $CodexHome
        if ($committedValidation.Recovery.Blocked -or $committedValidation.Recovery.Status -ne 'committed' -or $committedValidation.Recovery.OperationId -ne $operationId) {
            throw 'Committed restore journal and destination backup did not reconcile.'
        }
        Remove-CodexApiSwitcherTransactionJournal -CodexHome $CodexHome
    }
    catch {
        $original = $_.Exception.Message
        if ($committedDurable) { throw "Backup restore committed, but journal reconciliation cleanup failed: $original" }
        if ($preparedDurable -and $safetyBackupPath) {
            try {
                $safetyDescriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $safetyBackupPath -CodexHome $CodexHome -AllowInvalidConfig
                if (-not $safetyDescriptor.IsValid -or $safetyDescriptor.SchemaVersion -notin @(1,2)) { throw 'Restore safety backup is invalid.' }
                Restore-BackupFilesInternal -CodexHome $CodexHome -Descriptor $safetyDescriptor
                Assert-CodexBackupRestoredExactly -CodexHome $CodexHome -Descriptor $safetyDescriptor
                if (Test-Path -LiteralPath (Get-CodexApiSwitcherJournalPath -CodexHome $CodexHome) -PathType Leaf) { Remove-CodexApiSwitcherTransactionJournal -CodexHome $CodexHome }
            }
            catch { throw "Backup restore failed; rollback also failed: $original / $($_.Exception.Message)" }
            throw "Backup restore failed and was rolled back: $original"
        }
        throw
    }
    finally { if ($lock) { Exit-CodexApiSwitcherLock -Lock $lock } }
    return $BackupPath
}

function Restore-LatestCodexApiSwitcherBackup {
    param([string]$CodexHome = (Get-DefaultCodexHome))
    Recover-CodexApiSwitcherTransaction -CodexHome $CodexHome | Out-Null
    $descriptor = Get-LatestCodexApiSwitcherBackup -CodexHome $CodexHome
    if (-not $descriptor) { throw "No valid api-switcher backups found under $CodexHome" }
    Restore-CodexApiSwitcherBackup -CodexHome $CodexHome -BackupPath $descriptor.Path | Out-Null
    return $descriptor.Path
}
