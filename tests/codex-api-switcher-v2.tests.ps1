$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$env:CODEX_API_SWITCHER_TEST_MODE = '1'
. (Join-Path $repoRoot 'codex-api-switcher.ps1')

function Write-TestUtf8NoBom([string]$Path, [string]$Text) {
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Invoke-V2FreshPowerShellProbe([string]$Code, [int]$TimeoutMilliseconds = 10000, [hashtable]$Environment = @{}, [switch]$UseScriptFile) {
    $scriptPath = $null
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = Join-Path $PSHOME 'powershell.exe'
    if ($UseScriptFile) {
        $scriptPath = Join-Path ([IO.Path]::GetTempPath()) ('codex-switcher-v2-probe-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [IO.File]::WriteAllText($scriptPath, $Code, [Text.UTF8Encoding]::new($false))
        $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '"'
    }
    else {
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code))
        $startInfo.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    }
    $startInfo.WorkingDirectory = $repoRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($name in $Environment.Keys) { $startInfo.EnvironmentVariables[[string]$name] = [string]$Environment[$name] }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) { throw 'Fresh PowerShell probe did not start.' }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            $process.Kill()
            $process.WaitForExit()
            $stdout = $stdoutTask.Result
            $stderr = $stderrTask.Result
            $stdoutFingerprint = Get-V2AssertionFingerprint $stdout
            $stderrFingerprint = Get-V2AssertionFingerprint $stderr
            throw "Fresh PowerShell probe timed out. stdout_length=$($stdout.Length) stdout_sha256=$stdoutFingerprint stderr_length=$($stderr.Length) stderr_sha256=$stderrFingerprint"
        }
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = $stdoutTask.Result
            StdErr = $stderrTask.Result
        }
    }
    finally {
        $process.Dispose()
        if ($scriptPath) { Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue }
    }
}
function New-V2TestHome([string]$Config) {
    $testHome = Join-Path ([IO.Path]::GetTempPath()) ('codex-switcher-v2-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $testHome -Force | Out-Null
    Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') $Config
    Write-TestUtf8NoBom (Join-Path $testHome 'auth.json') '{"auth_mode":"chatgpt"}'
    return $testHome
}

function New-CodexTestShim([string]$Root, [int]$ExitCode, [string]$Output, [string]$CodexHomeCapturePath = '') {
    $path = Join-Path $Root ('codex-shim-' + [guid]::NewGuid() + '.cmd')
    $lines = @('@echo off')
    if ($CodexHomeCapturePath) { $lines += 'echo %CODEX_HOME%>"%~dp0captured-codex-home.txt"' }
    $lines += @("echo $Output", "exit /b $ExitCode")
    [IO.File]::WriteAllLines($path, $lines, [Text.ASCIIEncoding]::new())
    return $path
}
function Get-TestBytes([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '<absent>' }
    return [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))
}

function Get-V2HomeFileSnapshot([string]$CodexHome) {
    $snapshot = [ordered]@{}
    foreach ($file in @(Get-ChildItem -LiteralPath $CodexHome -Recurse -Force -File | Sort-Object FullName)) {
        $relative = $file.FullName.Substring(([IO.Path]::GetFullPath($CodexHome).TrimEnd('\') + '\').Length).Replace('\','/')
        $snapshot[$relative] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file.FullName))
    }
    return ($snapshot | ConvertTo-Json -Compress -Depth 4)
}

function Get-V2ManagedFileSnapshot([string]$CodexHome) {
    return (@(
        Get-TestBytes (Join-Path $CodexHome 'config.toml')
        Get-TestBytes (Join-Path $CodexHome 'api-switcher-state.json')
        Get-TestBytes (Join-Path $CodexHome 'api-switcher/deepseek-models.json')
    ) -join '|')
}

function Get-V2BackupCount([string]$CodexHome) {
    $root = Join-Path $CodexHome 'backups/api-switcher'
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return 0 }
    return @(Get-ChildItem -LiteralPath $root -Directory).Count
}

function Copy-V2SourceSnapshot($Snapshot) {
    return ($Snapshot | ConvertTo-Json -Depth 8 | ConvertFrom-Json)
}

function Write-V2TransactionJournal {
    param(
        [string]$CodexHome,
        [string]$OperationId,
        [string]$BackupPath,
        [ValidateSet('prepared','committed')][string]$Status = 'prepared',
        [string]$SourceMode = 'codex',
        [string]$TargetMode = 'deepseek',
        [string]$OperationName = 'test'
    )
    $journal = [ordered]@{
        schema_version = 1
        operation_id = $OperationId
        operation_name = $OperationName
        status = $Status
        created_at = [DateTime]::UtcNow.ToString('o')
        backup_path = $BackupPath
        source_mode = $SourceMode
        target_mode = $TargetMode
        mutations = @()
    }
    Write-TestUtf8NoBom (Join-Path $CodexHome 'api-switcher/transaction-journal.json') (($journal | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
}
function Assert-V2([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERT: $Message" }
}
function Get-V2AssertionFingerprint($Value) {
    if ($null -eq $Value) { $serialized = '<null>' }
    elseif ($Value -is [byte[]]) { $serialized = [Convert]::ToBase64String($Value) }
    else {
        try { $serialized = $Value | ConvertTo-Json -Compress -Depth 20 -ErrorAction Stop }
        catch { $serialized = [string]$Value }
    }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes([string]$serialized)
        return ([BitConverter]::ToString($sha256.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha256.Dispose() }
}
function Assert-V2Equal($Expected, $Actual, [string]$Message) {
    if ($Expected -ne $Actual) {
        $expectedHash = Get-V2AssertionFingerprint $Expected
        $actualHash = Get-V2AssertionFingerprint $Actual
        throw "ASSERT: $Message expected_sha256=$expectedHash actual_sha256=$actualHash"
    }
}
function Assert-V2Throws([scriptblock]$Action, [string]$Pattern) {
    try { & $Action; throw 'ASSERT: expected exception' }
    catch { if ($_.Exception.Message -notmatch $Pattern) { throw } }
}

function Assert-V2SafeTempRoot([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    Assert-V2 ($full.StartsWith(($temp + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase)) "unsafe temp fixture root: $full"
    return $full
}

function Remove-V2JunctionFixture([string]$Junction, [string]$TestRoot, [string]$OutsideRoot) {
    $safeTestRoot = Assert-V2SafeTempRoot $TestRoot
    $safeOutsideRoot = Assert-V2SafeTempRoot $OutsideRoot
    if (Test-Path -LiteralPath $Junction) {
        $junctionItem = Get-Item -Force -LiteralPath $Junction
        Assert-V2 (($junctionItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) "fixture cleanup target is not a junction: $Junction"
        [IO.Directory]::Delete($Junction)
    }
    Assert-V2 (-not (Test-Path -LiteralPath $Junction)) "fixture junction cleanup failed: $Junction"
    if (Test-Path -LiteralPath $safeTestRoot) { Remove-Item -LiteralPath $safeTestRoot -Recurse -Force }
    if (Test-Path -LiteralPath $safeOutsideRoot) { Remove-Item -LiteralPath $safeOutsideRoot -Recurse -Force }
    Assert-V2 (-not (Test-Path -LiteralPath $safeTestRoot)) "fixture test root cleanup failed: $safeTestRoot"
    Assert-V2 (-not (Test-Path -LiteralPath $safeOutsideRoot)) "fixture outside root cleanup failed: $safeOutsideRoot"
}

function New-V2JunctionFixture([switch]$CodexHomeIsJunction) {
    $testRoot = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('codex-switcher-v2-reparse-' + [guid]::NewGuid())))
    $outsideRoot = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('codex-switcher-v2-outside-' + [guid]::NewGuid())))
    $codexHome = Join-Path $testRoot 'codex-home'
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $outsideRoot -Force | Out-Null
    $contentRoot = if ($CodexHomeIsJunction) { $outsideRoot } else { $codexHome }
    if (-not $CodexHomeIsJunction) { New-Item -ItemType Directory -Path $codexHome -Force | Out-Null }
    Write-TestUtf8NoBom (Join-Path $contentRoot 'config.toml') "model = `"o4-mini`"`r`n"
    Write-TestUtf8NoBom (Join-Path $contentRoot 'auth.json') '{"auth_mode":"chatgpt"}'
    [IO.File]::WriteAllBytes((Join-Path $outsideRoot 'sentinel.bin'), [byte[]](0,1,2,3,4,255))
    if ($CodexHomeIsJunction) {
        New-Item -ItemType Junction -Path $codexHome -Target $outsideRoot | Out-Null
    }
    return [pscustomobject]@{
        TestRoot = $testRoot
        OutsideRoot = $outsideRoot
        CodexHome = $codexHome
        HomeJunction = if ($CodexHomeIsJunction) { $codexHome } else { $null }
        Sentinel = Join-Path $outsideRoot 'sentinel.bin'
    }
}

function Get-V2Sha256([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Test-EqualityAssertionFailureRedactsOperands {
    $fixtureSecret = 'fixture-secret-' + [guid]::NewGuid().ToString('N')
    $message = $null
    try { Assert-V2Equal $fixtureSecret ($fixtureSecret + '-different') 'sensitive equality mismatch' }
    catch { $message = $_.Exception.Message }
    Assert-V2 (-not [string]::IsNullOrWhiteSpace($message)) 'equality assertion did not fail'
    Assert-V2 ($message -notmatch [regex]::Escape($fixtureSecret)) 'equality assertion disclosed secret-bearing operands'
    Assert-V2 ($message -match 'sensitive equality mismatch') 'equality assertion omitted its safe label'
}

function Test-FreshPowerShellProbeTimeoutRedactsCapturedStreams {
    $fixtureSecret = 'fixture-timeout-secret-' + [guid]::NewGuid().ToString('N')
    $escapedSecret = $fixtureSecret.Replace("'", "''")
    $message = $null
    try {
        Invoke-V2FreshPowerShellProbe -TimeoutMilliseconds 3000 -Code @"
[Console]::Out.WriteLine('$escapedSecret')
[Console]::Error.WriteLine('$escapedSecret')
Start-Sleep -Seconds 10
"@ | Out-Null
    }
    catch { $message = $_.Exception.Message }

    Assert-V2 (-not [string]::IsNullOrWhiteSpace($message)) 'timeout probe did not fail'
    Assert-V2 ($message -notmatch [regex]::Escape($fixtureSecret)) 'timeout probe disclosed captured stream content'
    Assert-V2 ($message -match 'stdout_length=\d+\s+stdout_sha256=[0-9a-f]{64}') 'timeout probe omitted safe stdout diagnostics'
    Assert-V2 ($message -match 'stderr_length=\d+\s+stderr_sha256=[0-9a-f]{64}') 'timeout probe omitted safe stderr diagnostics'
}

function Test-PathChainAcceptsAlternateCaseCodexHomeEquality {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $alternateCase = $testHome.ToUpperInvariant()
        $actual = Assert-CodexPathChain -CodexHome $testHome -Path $alternateCase -LeafType Directory
        Assert-V2 ([string]::Equals($actual, $alternateCase, [StringComparison]::OrdinalIgnoreCase)) 'alternate-case CodexHome equality returned a different path'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-PathChainRejectsLexicalPrefixConfusion {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    $confused = $testHome + '-sibling'
    New-Item -ItemType Directory -Path $confused -Force | Out-Null
    try {
        Assert-V2Throws { Assert-CodexPathChain -CodexHome $testHome -Path $confused -LeafType Directory | Out-Null } 'escapes|CodexHome'
    }
    finally {
        Remove-Item -LiteralPath $testHome -Recurse -Force
        Remove-Item -LiteralPath $confused -Recurse -Force
    }
}

function Assert-V2Utf8NoBom([string]$Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    Assert-V2 (-not $hasBom) "managed write has UTF-8 BOM: $Path"
    [Text.UTF8Encoding]::new($false, $true).GetString($bytes) | Out-Null
}

function New-V2V1BackupFixture([string]$CodexHome, [string]$Name, [string]$ConfigText, [string]$ModelsText) {
    $backup = Join-Path (Join-Path $CodexHome 'backups/api-switcher') $Name
    New-Item -ItemType Directory -Path $backup -Force | Out-Null
    Write-TestUtf8NoBom (Join-Path $backup 'config.toml') $ConfigText
    Write-TestUtf8NoBom (Join-Path $backup 'models.json') $ModelsText
    $entries = @(
        @{ name='config.toml'; exists=$true; sha256=(Get-V2Sha256 (Join-Path $backup 'config.toml')) },
        @{ name='models.json'; exists=$true; sha256=(Get-V2Sha256 (Join-Path $backup 'models.json')) },
        @{ name='api-switcher-state.json'; exists=$false; sha256=$null }
    )
    Write-TestUtf8NoBom (Join-Path $backup 'backup-manifest.json') ((@{ schema_version=1; created_at=[DateTime]::UtcNow.ToString('o'); complete=$true; files=$entries } | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
    return $backup
}

function Assert-V2BackupCreatorRejectsOperationId([string]$InvalidId) {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $threw = $false
        try { New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $InvalidId | Out-Null }
        catch {
            $threw = $true
            Assert-V2 ($_.Exception.Message -match 'OperationId|GUID') "invalid OperationId threw an unrelated error: $($_.Exception.Message)"
        }
        $artifactRootExists = Test-Path -LiteralPath (Join-Path $testHome 'backups/api-switcher')
        Assert-V2 ($threw -and -not $artifactRootExists) "invalid OperationId was not rejected before backup artifacts: $InvalidId"
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-BackupCreatorRejectsEmptyOperationIdBeforeArtifacts {
    Assert-V2BackupCreatorRejectsOperationId -InvalidId ([guid]::Empty.ToString())
}

function Test-BackupCreatorRejectsNonGuidOperationIdBeforeArtifacts {
    Assert-V2BackupCreatorRejectsOperationId -InvalidId 'not-a-guid'
}

function Test-BackupCreatorGeneratesOperationIdWhenBlankOrOmitted {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $backups = @(
            (New-CodexApiSwitcherBackup -CodexHome $testHome),
            (New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId '   ')
        )
        foreach ($backup in $backups) {
            $manifest = Get-Content -Raw -LiteralPath (Join-Path $backup 'backup-manifest.json') | ConvertFrom-Json
            $parsed = [guid]::Empty
            Assert-V2 ($manifest.operation_id -is [string] -and [guid]::TryParse($manifest.operation_id, [ref]$parsed) -and $parsed -ne [guid]::Empty) 'blank or omitted OperationId did not generate a non-empty GUID'
        }
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Invoke-V2WithFaultHookOutsideTestMode([string]$FaultName, [string]$FaultValue, [scriptblock]$Action) {
    $names = @(
        'CODEX_API_SWITCHER_TEST_MODE',
        'CODEX_API_SWITCHER_FAULT_AFTER_BACKUP_PAYLOAD_COUNT',
        'CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT',
        'CODEX_API_SWITCHER_FAULT_AFTER_REPLACE'
    )
    $original = @{}
    foreach ($name in $names) {
        $item = Get-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
        $original[$name] = if ($null -eq $item) { $null } else { $item.Value }
    }
    try {
        foreach ($name in $names) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        Set-Item -LiteralPath "Env:$FaultName" -Value $FaultValue
        & $Action
    }
    finally {
        foreach ($name in $names) {
            if ($null -eq $original[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
            else { Set-Item -LiteralPath "Env:$name" -Value $original[$name] }
        }
    }
}

function Test-BackupFaultHookIgnoredOutsideTestMode {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $backup = Invoke-V2WithFaultHookOutsideTestMode -FaultName 'CODEX_API_SWITCHER_FAULT_AFTER_BACKUP_PAYLOAD_COUNT' -FaultValue '1' -Action {
            New-CodexApiSwitcherBackup -CodexHome $testHome
        }
        Assert-V2 (Test-Path -LiteralPath (Join-Path $backup 'backup-manifest.json')) 'backup hook affected a non-test backup operation'
        Assert-V2 (Get-CodexApiSwitcherBackupDescriptor -BackupPath $backup).IsValid 'non-test backup hook produced an invalid backup'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ReplacementCountFaultHookIgnoredOutsideTestMode {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        Invoke-V2WithFaultHookOutsideTestMode -FaultName 'CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT' -FaultValue '1' -Action {
            Invoke-CodexApiSwitcherTransaction -CodexHome $testHome -DesiredFiles @{ 'config.toml' = "model = `"o3`"`r`n" } -OperationName 'non-test replacement-count hook' -Verify {} | Out-Null
        }
        Assert-V2Equal "model = `"o3`"`r`n" (Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')) 'replacement-count hook affected a non-test transaction'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ReplacementFaultHookIgnoredOutsideTestMode {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        Invoke-V2WithFaultHookOutsideTestMode -FaultName 'CODEX_API_SWITCHER_FAULT_AFTER_REPLACE' -FaultValue '1' -Action {
            Invoke-CodexApiSwitcherTransaction -CodexHome $testHome -DesiredFiles @{ 'config.toml' = "model = `"o1`"`r`n" } -OperationName 'non-test replacement hook' -Verify {} | Out-Null
        }
        Assert-V2Equal "model = `"o1`"`r`n" (Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')) 'replacement hook affected a non-test transaction'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-BackupInterruptionLeavesDurableIncompleteManifest {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $valid = New-CodexApiSwitcherBackup -CodexHome $testHome
        $env:CODEX_API_SWITCHER_FAULT_AFTER_BACKUP_PAYLOAD_COUNT = '1'
        try { Assert-V2Throws { New-CodexApiSwitcherBackup -CodexHome $testHome | Out-Null } 'Injected backup payload' }
        finally { Remove-Item Env:CODEX_API_SWITCHER_FAULT_AFTER_BACKUP_PAYLOAD_COUNT -ErrorAction SilentlyContinue }

        $root = Join-Path $testHome 'backups/api-switcher'
        $interrupted = @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { $_.FullName -ne $valid } | Sort-Object Name -Descending)[0].FullName
        $manifestPath = Join-Path $interrupted 'backup-manifest.json'
        Assert-V2 (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'interrupted backup is manifest-less'
        $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
        Assert-V2Equal 2 $manifest.schema_version 'interrupted manifest schema mismatch'
        Assert-V2 ($manifest.complete -is [bool] -and -not $manifest.complete) 'interrupted manifest is not explicitly incomplete'
        Assert-V2 (-not (Get-CodexApiSwitcherBackupDescriptor -BackupPath $interrupted).IsValid) 'interrupted directory was accepted as legacy'
        Assert-V2Equal $valid (Get-LatestCodexApiSwitcherBackup -CodexHome $testHome).Path 'latest lookup did not skip interrupted backup'
    }
    finally {
        Remove-Item Env:CODEX_API_SWITCHER_FAULT_AFTER_BACKUP_PAYLOAD_COUNT -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-DescriptorRejectsNonNumericSchemaAndLatestSkipsIt {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $valid = New-CodexApiSwitcherBackup -CodexHome $testHome
        $invalid = Join-Path (Split-Path -Parent $valid) ('99999999-invalid-schema-' + [guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $valid -Destination $invalid -Recurse
        $manifestPath = Join-Path $invalid 'backup-manifest.json'
        $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
        $manifest.schema_version = 'not-an-int'
        Write-TestUtf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $invalid
        Assert-V2 (-not $descriptor.IsValid) 'non-numeric schema_version was accepted'
        Assert-V2Equal $valid (Get-LatestCodexApiSwitcherBackup -CodexHome $testHome).Path 'latest lookup threw or did not skip non-numeric schema'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-DescriptorRejectsStringCompleteAndInvalidV2Metadata {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $valid = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId ([guid]::NewGuid().ToString()) -SourceMode codex -TargetMode lanyi
        $invalid = Join-Path (Split-Path -Parent $valid) ('99999999-invalid-complete-' + [guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $valid -Destination $invalid -Recurse
        $manifestPath = Join-Path $invalid 'backup-manifest.json'
        $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
        $manifest.complete = 'false'
        Write-TestUtf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        Assert-V2 (-not (Get-CodexApiSwitcherBackupDescriptor -BackupPath $invalid).IsValid) 'string complete=false was accepted as Boolean true'

        $manifest.complete = $true
        $manifest.operation_id = 123
        Write-TestUtf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        Assert-V2 (-not (Get-CodexApiSwitcherBackupDescriptor -BackupPath $invalid).IsValid) 'type-invalid V2 operation_id was accepted'

        $manifest.operation_id = [guid]::Empty.ToString()
        Write-TestUtf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        Assert-V2 (-not (Get-CodexApiSwitcherBackupDescriptor -BackupPath $invalid).IsValid) 'empty V2 operation_id was accepted'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-V2RestoreDirectoryConflictAbortsBeforeManagedMutation {
    $testHome = New-V2TestHome "model = `"backup`"`r`n"
    try {
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"current`"`r`n"
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2,"current":true}'
        $conflict = Join-Path $testHome 'api-switcher/deepseek-models.json'
        New-Item -ItemType Directory -Path $conflict -Force | Out-Null
        Write-TestUtf8NoBom (Join-Path $conflict 'keep.json') '{"keep":true}'
        $configBefore = Get-TestBytes (Join-Path $testHome 'config.toml')
        $stateBefore = Get-TestBytes (Join-Path $testHome 'api-switcher-state.json')
        $childBefore = Get-TestBytes (Join-Path $conflict 'keep.json')
        $backupCountBefore = @(Get-ChildItem -LiteralPath (Join-Path $testHome 'backups/api-switcher') -Directory).Count

        Assert-V2Throws { Restore-CodexApiSwitcherBackup -CodexHome $testHome -BackupPath $backup | Out-Null } 'directory|file|path|restore'
        Assert-V2Equal $backupCountBefore @(Get-ChildItem -LiteralPath (Join-Path $testHome 'backups/api-switcher') -Directory).Count 'conflict was not rejected by restore preflight'
        Assert-V2Equal $configBefore (Get-TestBytes (Join-Path $testHome 'config.toml')) 'conflicting restore partially changed config'
        Assert-V2Equal $stateBefore (Get-TestBytes (Join-Path $testHome 'api-switcher-state.json')) 'conflicting restore partially changed state'
        Assert-V2 (Test-Path -LiteralPath $conflict -PathType Container) 'conflicting directory was removed'
        Assert-V2Equal $childBefore (Get-TestBytes (Join-Path $conflict 'keep.json')) 'conflicting directory contents changed'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ExplicitRestoreHardKillRecoversPreRestoreSafetyBackup {
    $testHome = New-V2TestHome "model = `"selected-backup`"`r`n"
    try {
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2,"last_models":{"subscription":"selected","non_deepseek":"selected"},"managed_artifacts":{"deepseek_catalog":null},"last_completed_operation_id":null}'
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher/deepseek-models.json') '{"selected":true}'
        $selectedBackup = New-CodexApiSwitcherBackup -CodexHome $testHome -SourceMode codex -TargetMode deepseek

        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"pre-restore-safety`"`r`n"
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2,"last_models":{"subscription":"safety","non_deepseek":"safety"},"managed_artifacts":{"deepseek_catalog":null},"last_completed_operation_id":null}'
        Remove-Item -LiteralPath (Join-Path $testHome 'api-switcher/deepseek-models.json') -Force
        $safetySnapshot = Get-V2ManagedFileSnapshot $testHome

        $probeCode = @'
$ErrorActionPreference = 'Stop'
$env:CODEX_API_SWITCHER_TEST_MODE = '1'
. (Join-Path $env:CODEX_API_SWITCHER_REPO_ROOT 'codex-api-switcher.ps1')
Restore-CodexApiSwitcherBackup -CodexHome $env:CODEX_HOME -BackupPath $env:CODEX_API_SWITCHER_SELECTED_BACKUP | Out-Null
'@
        $probe = Invoke-V2FreshPowerShellProbe -Code $probeCode -Environment @{
            CODEX_API_SWITCHER_REPO_ROOT = $repoRoot
            CODEX_HOME = $testHome
            CODEX_API_SWITCHER_SELECTED_BACKUP = $selectedBackup
            CODEX_API_SWITCHER_TEST_MODE = '1'
            CODEX_API_SWITCHER_FAULT_CRASH_AFTER_RESTORE_MUTATION_COUNT = '1'
        }

        $recovery = Recover-CodexApiSwitcherTransaction -CodexHome $testHome
        Assert-V2Equal $safetySnapshot (Get-V2ManagedFileSnapshot $testHome) 'hard-killed explicit restore did not recover the pre-restore safety backup'
        Assert-V2 ($probe.ExitCode -ne 0) 'explicit restore hard-kill fixture returned success instead of terminating'
        Assert-V2 ($recovery.Recovered -and $recovery.Status -eq 'prepared') 'explicit restore did not leave a recoverable prepared journal'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ExplicitV1RestoreHardKillRecoversGenericModelSafety {
    foreach ($prefix in 1..3) {
        $testHome = New-V2TestHome "model = `"selected-v1`"`r`n"
        try {
            $selectedBackup = New-V2V1BackupFixture -CodexHome $testHome -Name ("20000101-selected-v1-$prefix") -ConfigText "model = `"selected-v1`"`r`n" -ModelsText '{"selected":"v1"}'
            Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"v1-safety-$prefix`"`r`n"
            Write-TestUtf8NoBom (Join-Path $testHome 'models.json') "{`"safety`":$prefix}"
            Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') "{`"schema_version`":2,`"safety_prefix`":$prefix}"
            $safetySnapshot = @(
                Get-TestBytes (Join-Path $testHome 'config.toml')
                Get-TestBytes (Join-Path $testHome 'models.json')
                Get-TestBytes (Join-Path $testHome 'api-switcher-state.json')
            ) -join '|'

            $probeCode = @'
$ErrorActionPreference = 'Stop'
$env:CODEX_API_SWITCHER_TEST_MODE = '1'
. (Join-Path $env:CODEX_API_SWITCHER_REPO_ROOT 'codex-api-switcher.ps1')
Restore-CodexApiSwitcherBackup -CodexHome $env:CODEX_HOME -BackupPath $env:CODEX_API_SWITCHER_SELECTED_BACKUP | Out-Null
'@
            $probe = Invoke-V2FreshPowerShellProbe -Code $probeCode -Environment @{
                CODEX_API_SWITCHER_REPO_ROOT = $repoRoot
                CODEX_HOME = $testHome
                CODEX_API_SWITCHER_SELECTED_BACKUP = $selectedBackup
                CODEX_API_SWITCHER_TEST_MODE = '1'
                CODEX_API_SWITCHER_FAULT_CRASH_AFTER_RESTORE_MUTATION_COUNT = [string]$prefix
            }
            $recovery = Recover-CodexApiSwitcherTransaction -CodexHome $testHome
            $actualSnapshot = @(
                Get-TestBytes (Join-Path $testHome 'config.toml')
                Get-TestBytes (Join-Path $testHome 'models.json')
                Get-TestBytes (Join-Path $testHome 'api-switcher-state.json')
            ) -join '|'
            Assert-V2Equal $safetySnapshot $actualSnapshot "V1 restore hard-kill prefix $prefix did not recover generic-model safety"
            Assert-V2 ($probe.ExitCode -ne 0 -and $recovery.Recovered -and $recovery.Status -eq 'prepared') "V1 restore prefix $prefix did not exercise prepared hard-kill recovery"
        }
        finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
    }
}

function Test-AutomaticLatestRestoreSkipsV1ForV2AndLegacy {
    foreach ($eligibleKind in @('v2','legacy')) {
        $testHome = New-V2TestHome "model = `"eligible-$eligibleKind`"`r`n"
        try {
            $root = Join-Path $testHome 'backups/api-switcher'
            if ($eligibleKind -eq 'v2') {
                $eligible = New-CodexApiSwitcherBackup -CodexHome $testHome
            }
            else {
                $eligible = Join-Path $root '20200101-eligible-legacy'
                New-Item -ItemType Directory -Path $eligible -Force | Out-Null
                Write-TestUtf8NoBom (Join-Path $eligible 'config.toml') "model = `"eligible-legacy`"`r`n"
            }
            $v1 = New-V2V1BackupFixture -CodexHome $testHome -Name '99999999-newest-v1' -ConfigText "model = `"unsafe-v1`"`r`n" -ModelsText '{"unsafe":"v1"}'
            Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"current`"`r`n"
            Write-TestUtf8NoBom (Join-Path $testHome 'models.json') '{"user":"preserve"}'
            $genericBefore = Get-TestBytes (Join-Path $testHome 'models.json')
            $restored = Restore-LatestCodexApiSwitcherBackup -CodexHome $testHome
            Assert-V2Equal $eligible $restored "automatic latest selected V1 instead of $eligibleKind"
            Assert-V2 ((Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')) -match "eligible-$eligibleKind") "automatic latest did not restore $eligibleKind config"
            Assert-V2Equal $genericBefore (Get-TestBytes (Join-Path $testHome 'models.json')) "automatic latest via $eligibleKind changed generic models.json"
            Assert-V2 (Test-Path -LiteralPath $v1 -PathType Container) 'V1 fixture unexpectedly removed'
        }
        finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
    }
}

function Test-TypedMutationAndManifestV2 {
    Assert-V2Throws { New-CodexFileMutation -Name 'config.toml' -Action Replace } 'Bytes|replacement'
    Assert-V2Throws { New-CodexFileMutation -Name 'C:\absolute.toml' -Action Delete -Owner 'codex-api-switcher-v2' } 'relative|allowlist'
    Assert-V2Throws { New-CodexFileMutation -Name 'api-switcher/deepseek-models.json' -Action Delete } 'Owner|guard'
    Assert-V2Throws { New-CodexFileMutation -Name 'config.toml' -Action Preserve -Bytes ([byte[]](1,2,3)) } 'Preserve|Bytes'
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        Write-TestUtf8NoBom (Join-Path $testHome 'models.json') '{"user":true}'
        $id = [guid]::NewGuid().ToString()
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $id -SourceMode codex -TargetMode deepseek
        $manifest = Get-Content -Raw (Join-Path $backup 'backup-manifest.json') | ConvertFrom-Json
        Assert-V2Utf8NoBom (Join-Path $backup 'backup-manifest.json')
        Assert-V2Equal 2 $manifest.schema_version 'manifest schema mismatch'
        Assert-V2Equal $id $manifest.operation_id 'manifest operation mismatch'
        Assert-V2Equal 'codex' $manifest.source_mode 'manifest source mode mismatch'
        Assert-V2Equal 'deepseek' $manifest.target_mode 'manifest target mode mismatch'
        Assert-V2 $manifest.complete 'manifest not committed'
        Assert-V2 (-not (Test-Path (Join-Path $backup 'models.json'))) 'V2 backup copied generic models.json'
        Assert-V2 (-not (Test-Path (Join-Path $backup 'auth.json'))) 'V2 backup copied auth.json'
        Assert-V2Equal 'config.toml,api-switcher-state.json,api-switcher/deepseek-models.json' (($manifest.files.name) -join ',') 'manifest allowlist mismatch'
        $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $backup
        Assert-V2 $descriptor.IsValid 'fresh V2 descriptor is invalid'
        Assert-V2Equal 2 $descriptor.SchemaVersion 'descriptor schema mismatch'

        $beforePreserve = Get-TestBytes (Join-Path $testHome 'config.toml')
        $env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE = '1'
        try {
            $preserves = @(
                (New-CodexFileMutation -Name 'config.toml' -Action Preserve),
                (New-CodexFileMutation -Name 'api-switcher-state.json' -Action Preserve),
                (New-CodexFileMutation -Name 'api-switcher/deepseek-models.json' -Action Preserve)
            )
            Invoke-CodexApiSwitcherTransaction -CodexHome $testHome -Mutations $preserves -OperationName 'Preserve test' -Verify {} | Out-Null
        }
        finally { Remove-Item Env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE -ErrorAction SilentlyContinue }
        Assert-V2Equal $beforePreserve (Get-TestBytes (Join-Path $testHome 'config.toml')) 'Preserve performed a target filesystem operation'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-V2RestoreExactPresenceAndPreservesGenericModels {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $generic = Join-Path $testHome 'models.json'
        Write-TestUtf8NoBom $generic '{"user":"before-backup"}'
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId ([guid]::NewGuid().ToString()) -SourceMode codex -TargetMode lanyi
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"changed`"`r`n"
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2}'
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher/deepseek-models.json') '{"temporary":true}'
        Write-TestUtf8NoBom $generic '{"user":"after-backup"}'
        Restore-CodexApiSwitcherBackup -CodexHome $testHome -BackupPath $backup | Out-Null
        Assert-V2Equal "model = `"o4-mini`"`r`n" (Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')) 'V2 config restore mismatch'
        Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher-state.json'))) 'V2 restore did not restore absent state'
        Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/deepseek-models.json'))) 'V2 restore did not restore absent dedicated catalog'
        Assert-V2Equal '{"user":"after-backup"}' (Get-Content -Raw -LiteralPath $generic) 'V2 restore changed unrecorded generic models.json'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ExplicitV1AndLegacyRestoreCompatibility {
    $testHome = New-V2TestHome "model = `"current`"`r`n"
    try {
        $root = Join-Path $testHome 'backups/api-switcher'
        $v1 = Join-Path $root '20200102-v1'
        New-Item -ItemType Directory -Path $v1 -Force | Out-Null
        Write-TestUtf8NoBom (Join-Path $v1 'config.toml') "model = `"v1`"`r`n"
        Write-TestUtf8NoBom (Join-Path $v1 'models.json') '{"from":"v1"}'
        $entries = @(
            @{ name='config.toml'; exists=$true; sha256=(Get-V2Sha256 (Join-Path $v1 'config.toml')) },
            @{ name='models.json'; exists=$true; sha256=(Get-V2Sha256 (Join-Path $v1 'models.json')) },
            @{ name='api-switcher-state.json'; exists=$false; sha256=$null }
        )
        Write-TestUtf8NoBom (Join-Path $v1 'backup-manifest.json') ((@{ schema_version=1; created_at=[DateTime]::UtcNow.ToString('o'); complete=$true; files=$entries } | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        Write-TestUtf8NoBom (Join-Path $testHome 'models.json') '{"from":"current"}'
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2}'
        Restore-CodexApiSwitcherBackup -CodexHome $testHome -BackupPath $v1 | Out-Null
        Assert-V2Equal '{"from":"v1"}' (Get-Content -Raw -LiteralPath (Join-Path $testHome 'models.json')) 'explicit V1 restore did not honor recorded models.json'
        Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher-state.json'))) 'explicit V1 restore did not honor recorded state absence'

        $legacy = Join-Path $root '20200101-legacy'
        New-Item -ItemType Directory -Path $legacy -Force | Out-Null
        Write-TestUtf8NoBom (Join-Path $legacy 'config.toml') "model = `"legacy`"`r`n"
        Write-TestUtf8NoBom (Join-Path $testHome 'models.json') '{"preserve":"legacy-unrecorded"}'
        Restore-CodexApiSwitcherBackup -CodexHome $testHome -BackupPath $legacy | Out-Null
        Assert-V2Equal '{"preserve":"legacy-unrecorded"}' (Get-Content -Raw -LiteralPath (Join-Path $testHome 'models.json')) 'legacy restore changed unrecorded models.json'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-V2NestedCatalogContainmentAndHashValidation {
    $testHome = New-V2TestHome "model = `"deepseek-v4-flash`"`r`n"
    try {
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher/deepseek-models.json') '{"models":[]}'
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId ([guid]::NewGuid().ToString()) -SourceMode deepseek -TargetMode codex
        Assert-V2 (Test-Path -LiteralPath (Join-Path $backup 'api-switcher/deepseek-models.json')) 'nested catalog was not backed up'
        $descriptor = Get-CodexApiSwitcherBackupDescriptor -BackupPath $backup
        Assert-V2 $descriptor.IsValid 'nested catalog descriptor is invalid'
        Write-TestUtf8NoBom (Join-Path $backup 'api-switcher/deepseek-models.json') '{"tampered":true}'
        $tampered = Get-CodexApiSwitcherBackupDescriptor -BackupPath $backup
        Assert-V2 (-not $tampered.IsValid) 'tampered nested catalog hash was accepted'

        $manifestPath = Join-Path $backup 'backup-manifest.json'
        $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
        $manifest.files[2].name = 'api-switcher/../models.json'
        Write-TestUtf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        $traversal = Get-CodexApiSwitcherBackupDescriptor -BackupPath $backup
        Assert-V2 (-not $traversal.IsValid) 'traversal manifest path was accepted'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-TomlHeaderScannerCases {
    $cases = @(
        @{ Line='[simple]'; Kind='Table'; Path='simple' },
        @{ Line='[[mcp.targets]] # keep'; Kind='ArrayTable'; Path='mcp.targets' },
        @{ Line="[projects.'c:\work[2026]'] # keep"; Kind='Table'; Path="projects.'c:\work[2026]'" },
        @{ Line='[plugins."name#with.dot and space"]'; Kind='Table'; Path='plugins."name#with.dot and space"' },
        @{ Line='[projects."escaped\"quote[ok]"]'; Kind='Table'; Path='projects."escaped\"quote[ok]"' }
    )
    foreach ($case in $cases) {
        $actual = Get-CodexTomlTableHeader -Line $case.Line
        Assert-V2Equal $case.Kind $actual.Kind "wrong kind for $($case.Line)"
        Assert-V2Equal $case.Path $actual.Path "wrong path for $($case.Line)"
    }
    Assert-V2 ($null -eq (Get-CodexTomlTableHeader -Line '[x] trailing')) 'non-comment suffix accepted'
    Assert-V2 ($null -eq (Get-CodexTomlTableHeader -Line '["unterminated]')) 'unterminated quote accepted'
}

function Test-StateV2FallbackAndUnsupportedSchema {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $state = Read-CodexSwitcherState -CodexHome $testHome
        Assert-V2Equal 2 $state.schema_version 'missing state did not fall back to V2'
        Assert-V2Equal 'gpt-5.6-sol' $state.last_models.subscription 'fallback subscription model mismatch'
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":99}'
        $fallback = Read-CodexSwitcherState -CodexHome $testHome
        Assert-V2Equal 'gpt-5.6-sol' $fallback.last_models.non_deepseek 'unsupported schema did not use safe fallback'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-StateV2SerializationExcludesUnexpectedData {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2,"last_models":{"subscription":"o4-mini","non_deepseek":"gpt-5.6-sol"},"managed_artifacts":{"deepseek_catalog":null},"last_completed_operation_id":null,"auth":{"token":"must-not-persist"},"environment":{"DEEPSEEK_API_KEY":"must-not-persist"}}'
        $serialized = ConvertTo-CodexSwitcherStateJson (Read-CodexSwitcherState -CodexHome $testHome)
        Assert-V2 ($serialized -notmatch 'must-not-persist|"auth"|"environment"') 'state serialization retained unexpected data'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-SubscriptionPreflightUsesExitCodeAndRestoresEnvironment {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    $oldCodexHome = [Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')
    try {
        $success = New-CodexTestShim $testHome 0 'etat-authentifie-sans-marqueur-anglais'
        $failure = New-CodexTestShim $testHome 7 'not logged in'
        [Environment]::SetEnvironmentVariable('CODEX_HOME', 'preflight-restore-sentinel', 'Process')

        Assert-CodexSubscriptionPreflight -CodexHome $testHome -CodexCommand $success
        Assert-V2Equal 'preflight-restore-sentinel' ([Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')) 'subscription preflight did not restore CODEX_HOME after success'
        Assert-V2Throws { Assert-CodexSubscriptionPreflight -CodexHome $testHome -CodexCommand $failure } 'login status|subscription'
        Assert-V2Equal 'preflight-restore-sentinel' ([Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')) 'subscription preflight did not restore CODEX_HOME after failure'
    }
    finally {
        [Environment]::SetEnvironmentVariable('CODEX_HOME', $oldCodexHome, 'Process')
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-DeepSeekCatalogPreflightUsesIsolatedTemporaryHome {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    $oldCodexHome = [Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')
    try {
        $capture = Join-Path $testHome 'captured-codex-home.txt'
        $success = New-CodexTestShim $testHome 0 'deepseek-v4-flash deepseek-v4-pro' $capture
        $missingSlug = New-CodexTestShim $testHome 0 'deepseek-v4-flash'
        $failure = New-CodexTestShim $testHome 9 'catalog rejected'
        [Environment]::SetEnvironmentVariable('CODEX_HOME', 'preflight-restore-sentinel', 'Process')

        Assert-DeepSeekCatalogPreflight -CodexHome $testHome -CatalogSourcePath (Get-DeepSeekModelCatalogSourcePath) -CodexCommand $success
        $isolatedHome = (Get-Content -Raw -LiteralPath $capture).Trim()
        Assert-V2 ($isolatedHome -ne $testHome) 'catalog preflight used the live Codex home'
        Assert-V2 (-not (Test-Path -LiteralPath $isolatedHome)) 'catalog preflight did not remove its isolated temporary home'
        Assert-V2Equal 'preflight-restore-sentinel' ([Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')) 'catalog preflight did not restore CODEX_HOME after success'
        Assert-V2Throws { Assert-DeepSeekCatalogPreflight -CodexHome $testHome -CatalogSourcePath (Get-DeepSeekModelCatalogSourcePath) -CodexCommand $missingSlug } 'debug models|catalog'
        Assert-V2Throws { Assert-DeepSeekCatalogPreflight -CodexHome $testHome -CatalogSourcePath (Get-DeepSeekModelCatalogSourcePath) -CodexCommand $failure } 'debug models|catalog'
        Assert-V2Equal 'preflight-restore-sentinel' ([Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')) 'catalog preflight did not restore CODEX_HOME after failure'
    }
    finally {
        [Environment]::SetEnvironmentVariable('CODEX_HOME', $oldCodexHome, 'Process')
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-ExternalPreflightsAbortBeforeBackup {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $fail = New-CodexTestShim $testHome 7 'not logged in'
        Assert-V2Throws { Set-CodexLoginMode -CodexHome $testHome -CodexCommand $fail | Out-Null } 'login status|subscription'
        Assert-V2 (-not (Test-Path (Join-Path $testHome 'backups/api-switcher'))) 'failed login preflight created backup'
        Assert-V2Throws { Set-DeepSeekMode -CodexHome $testHome -CodexCommand $fail | Out-Null } 'debug models|catalog'
        Assert-V2 (-not (Test-Path (Join-Path $testHome 'backups/api-switcher'))) 'failed catalog preflight created backup'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-SkipExternalPreflightRejectedOutsideTestMode {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    $oldTestMode = [Environment]::GetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', 'Process')
    try {
        [Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', $null, 'Process')
        foreach ($functionName in @('Set-LanYiMode','Set-DeepSeekMode','Set-CodexLoginMode')) {
            Assert-V2Throws { & $functionName -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'SkipExternalPreflight|test mode'
        }
        Assert-V2 (-not (Test-Path (Join-Path $testHome 'backups/api-switcher'))) 'production skip rejection created a backup'
    }
    finally {
        [Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', $oldTestMode, 'Process')
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-ExternalPreflightsRejectNonNativeCommandsBeforeBackup {
    $functionName = 'InvokeCodexV2NonNativeCommand'
    $aliasName = 'codex-v2-nonnative-alias'
    Set-Item -LiteralPath "Function:\global:$functionName" -Value {
        'Logged in ChatGPT deepseek-v4-flash deepseek-v4-pro'
        $global:LASTEXITCODE = 0
    }
    Set-Alias -Name $aliasName -Value $functionName -Scope Global
    try {
        $scriptHome = New-V2TestHome "model = `"o4-mini`"`r`n"
        $scriptPath = Join-Path $scriptHome 'codex-nonnative.ps1'
        Write-TestUtf8NoBom $scriptPath "'Logged in ChatGPT deepseek-v4-flash deepseek-v4-pro'`r`n`$global:LASTEXITCODE = 0`r`n"
        foreach ($case in @(
            @{ Name = 'Function'; Command = $functionName },
            @{ Name = 'Alias'; Command = $aliasName },
            @{ Name = 'ExternalScript'; Command = $scriptPath }
        )) {
            $testHome = if ($case.Name -eq 'ExternalScript') { $scriptHome } else { New-V2TestHome "model = `"o4-mini`"`r`n" }
            try {
                $loginError = $null
                $catalogError = $null
                $global:LASTEXITCODE = 0
                try { Set-CodexLoginMode -CodexHome $testHome -CodexCommand $case.Command | Out-Null }
                catch { $loginError = $_.Exception.Message }
                $global:LASTEXITCODE = 0
                try { Set-DeepSeekMode -CodexHome $testHome -CodexCommand $case.Command | Out-Null }
                catch { $catalogError = $_.Exception.Message }

                Assert-V2 ($loginError -match 'native|application|command') "$($case.Name) subscription preflight was not rejected: $loginError"
                Assert-V2 ($catalogError -match 'native|application|command') "$($case.Name) catalog preflight was not rejected: $catalogError"
                Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'backups/api-switcher'))) "$($case.Name) rejection created a backup"
            }
            finally {
                if ($case.Name -ne 'ExternalScript') { Remove-Item -LiteralPath $testHome -Recurse -Force }
            }
        }
    }
    finally {
        Remove-Item -LiteralPath "Alias:\$aliasName" -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath "Function:\global:$functionName" -Force -ErrorAction SilentlyContinue
        if ($scriptHome -and (Test-Path -LiteralPath $scriptHome)) { Remove-Item -LiteralPath $scriptHome -Recurse -Force }
    }
}

function Test-GenericModelsSurviveAllTransitions {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $generic = Join-Path $testHome 'models.json'
        Write-TestUtf8NoBom $generic '{"owner":"user","models":[{"slug":"private"}]}'
        $before = Get-TestBytes $generic
        Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-V2Utf8NoBom (Join-Path $testHome 'config.toml')
        Assert-V2Utf8NoBom (Join-Path $testHome 'api-switcher-state.json')
        Assert-V2Utf8NoBom (Join-Path $testHome 'api-switcher/deepseek-models.json')
        Assert-V2Equal $before (Get-TestBytes $generic) 'DeepSeek changed generic models.json'
        $config = Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')
        Assert-V2 ($config -match 'api-switcher/deepseek-models\.json') 'DeepSeek did not use dedicated catalog'
        Assert-V2 (Test-Path (Join-Path $testHome 'api-switcher/deepseek-models.json')) 'dedicated catalog missing'
        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-V2Equal $before (Get-TestBytes $generic) 'LanYi changed generic models.json'
        Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Set-CodexLoginMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-V2Equal $before (Get-TestBytes $generic) 'Codex changed generic models.json'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ManagedCatalogDeletionRequiresOwnershipAndHash {
    $testHome = New-V2TestHome "model = `"deepseek-v4-flash`"`r`nmodel_provider = `"deepseek`"`r`n"
    try {
        $managed = Join-Path $testHome 'api-switcher/deepseek-models.json'
        Write-TestUtf8NoBom $managed '{"user_modified":true}'
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2,"last_models":{"subscription":"o4-mini","non_deepseek":"o4-mini"},"managed_artifacts":{"deepseek_catalog":{"relative_path":"api-switcher/deepseek-models.json","owner":"codex-api-switcher-v2","source_sha256":"0000"}},"last_completed_operation_id":null}'
        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-V2 (Test-Path $managed) 'hash-mismatched managed catalog was deleted'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ManagedCatalogUsesPackagedBytesAndDeletesWhenOwned {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        $managed = Get-CodexManagedCatalogPath $testHome
        $state = Get-Content -Raw -LiteralPath (Join-Path $testHome 'api-switcher-state.json') | ConvertFrom-Json
        $packagedSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath (Get-DeepSeekModelCatalogSourcePath)).Hash.ToLowerInvariant()
        Assert-V2Equal $packagedSha256 ((Get-FileHash -Algorithm SHA256 -LiteralPath $managed).Hash.ToLowerInvariant()) 'managed catalog bytes differ from packaged bytes'
        Assert-V2 (Test-CodexManagedArtifactOwnership -CodexHome $testHome -Artifact $state.managed_artifacts.deepseek_catalog -PackagedSha256 $packagedSha256) 'managed catalog was not recognized as owned'
        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        Assert-V2 (-not (Test-Path -LiteralPath $managed)) 'owned managed catalog was not deleted'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ManagedOwnershipRejectsBlankPackagedHash {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $managed = Get-CodexManagedCatalogPath $testHome
        Write-TestUtf8NoBom $managed '{"user_modified":true}'
        $artifact = [pscustomobject]@{ relative_path='api-switcher/deepseek-models.json'; owner='codex-api-switcher-v2'; source_sha256='0000' }
        Assert-V2 (-not (Test-CodexManagedArtifactOwnership -CodexHome $testHome -Artifact $artifact -PackagedSha256 '')) 'blank packaged hash was accepted or threw'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-V2RollbackPreservesGenericModels {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $generic = Join-Path $testHome 'models.json'
        Write-TestUtf8NoBom $generic '{"owner":"user","models":[{"slug":"private"}]}'
        $before = Get-TestBytes $generic
        $env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE = '1'
        Assert-V2Throws { Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'Injected|rollback'
        Assert-V2Equal $before (Get-TestBytes $generic) 'caught V2 rollback changed generic models.json'
    }
    finally {
        Remove-Item Env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-V2RollbackRestoresDedicatedCatalogAfterDedicatedMutation {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $config = Join-Path $testHome 'config.toml'
        $state = Join-Path $testHome 'api-switcher-state.json'
        $managed = Get-CodexManagedCatalogPath $testHome
        Write-TestUtf8NoBom $managed '{"existing":"dedicated-user-file"}'
        $configBefore = Get-TestBytes $config
        $stateBefore = Get-TestBytes $state
        $managedBefore = Get-TestBytes $managed
        $env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT = '3'
        Assert-V2Throws { Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'Injected|rollback'
        Assert-V2Equal $configBefore (Get-TestBytes $config) 'dedicated-mutation rollback changed config'
        Assert-V2Equal $stateBefore (Get-TestBytes $state) 'dedicated-mutation rollback changed state presence or bytes'
        Assert-V2Equal $managedBefore (Get-TestBytes $managed) 'dedicated-mutation rollback did not restore dedicated catalog'
    }
    finally {
        Remove-Item Env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-V2RollbackRestoresDedicatedCatalogAfterDedicatedDeletion {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        $config = Join-Path $testHome 'config.toml'
        $state = Join-Path $testHome 'api-switcher-state.json'
        $managed = Get-CodexManagedCatalogPath $testHome
        $configBefore = Get-TestBytes $config
        $stateBefore = Get-TestBytes $state
        $managedBefore = Get-TestBytes $managed
        $env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT = '3'
        Assert-V2Throws { Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'Injected|rollback'
        Assert-V2Equal $configBefore (Get-TestBytes $config) 'dedicated-delete rollback changed config'
        Assert-V2Equal $stateBefore (Get-TestBytes $state) 'dedicated-delete rollback changed state presence or bytes'
        Assert-V2Equal $managedBefore (Get-TestBytes $managed) 'dedicated-delete rollback did not restore dedicated catalog'
    }
    finally {
        Remove-Item Env:CODEX_API_SWITCHER_FAULT_AFTER_REPLACE_COUNT -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-QuotedTomlHeadersRemainTables {
    $config = @'
model = "o4-mini"
[projects.'c:\work[2026]'] # bracket inside literal key
model_provider = "nested-one"
[plugins."name#with.dot and space"]
model_provider = "nested-two"
[projects."escaped\"quote[ok]"] # escaped quote and bracket
model_provider = "nested-three"
[[mcp_servers.sample.targets]] # array table
name = "keep"
'@
    $testHome = New-V2TestHome $config
    try {
        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        $after = Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')
        Assert-V2Equal 4 ([regex]::Matches($after, '(?m)^\s*model_provider\s*=').Count) 'nested provider values were mistaken for top-level values'
        Assert-V2 ($after.Contains("[projects.'c:\work[2026]'] # bracket inside literal key")) 'literal quoted header changed'
        Assert-V2 ($after.Contains('[[mcp_servers.sample.targets]] # array table')) 'array table changed'
        Assert-V2Equal 'lanyi' (Get-CodexTomlSemanticTopLevelValue -Path (Join-Path $testHome 'config.toml') -Name 'model_provider') 'semantic top-level provider mismatch'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-SemanticQuotedManagedTomlIdentityAvoidsDuplicates {
    $cases = @(
        [pscustomobject]@{
            Name = 'lanyi-exact-quoted'
            Target = 'LanYi'
            Provider = 'lanyi'
            ManagedHeader = '[model_providers."lanyi"]'
            Config = @'
"model" = "o4-mini"
'model_provider' = 'lanyi'
# preserve-before-managed-table
[model_providers."lanyi"]
name = "old-lanyi"
[unknown."keep.segment"] # preserve unknown table
value = "keep"
[[tools.items]] # preserve array table
name = "keep-array"
'@
        },
        [pscustomobject]@{
            Name = 'deepseek-escaped-quoted'
            Target = 'DeepSeek'
            Provider = 'deepseek'
            ManagedHeader = "['model_providers'.'deepseek']"
            Config = @'
"\u006dodel" = "o4-mini"
"model_provider" = "deepseek"
# preserve-before-managed-table
['model_providers'.'deepseek']
name = "old-deepseek"
[unknown."keep.segment"] # preserve unknown table
value = "keep"
[[tools.items]] # preserve array table
name = "keep-array"
'@
        }
    )
    foreach ($case in $cases) {
        $testHome = New-V2TestHome $case.Config
        try {
            if ($case.Target -eq 'LanYi') { Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null }
            else { Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null }
            $configPath = Join-Path $testHome 'config.toml'
            Assert-CodexTomlFile -Path $configPath
            $after = Get-Content -Raw -LiteralPath $configPath
            Assert-V2Equal $case.Provider (Get-CodexTomlSemanticTopLevelValue -Path $configPath -Name 'model_provider') "$($case.Name) semantic provider mismatch"
            Assert-V2Equal 1 ([regex]::Matches($after, '(?m)^\s*model\s*=').Count) "$($case.Name) did not canonicalize model to one key"
            Assert-V2Equal 1 ([regex]::Matches($after, '(?m)^\s*model_provider\s*=').Count) "$($case.Name) did not canonicalize provider to one key"
            Assert-V2 (-not $after.Contains($case.ManagedHeader)) "$($case.Name) retained the quoted managed provider table"
            Assert-V2Equal 1 ([regex]::Matches($after, ('(?m)^\s*\[model_providers\.' + [regex]::Escape($case.Provider) + '\]\s*$')).Count) "$($case.Name) did not leave exactly one semantic provider table"
            Assert-V2 ($after.Contains('[unknown."keep.segment"] # preserve unknown table')) "$($case.Name) changed an unknown table"
            Assert-V2 ($after.Contains('[[tools.items]] # preserve array table')) "$($case.Name) changed an array table"
        }
        finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
    }
}

function Test-ManagedTableIdentityDoesNotFlattenUnknownDottedSegment {
    $cases = @(
        [pscustomobject]@{
            Name = 'lanyi-single-segment-collision'
            Target = 'LanYi'
            Provider = 'lanyi'
            UnknownHeader = '["model_providers.lanyi"] # preserve unknown single segment'
            ManagedHeader = "['model_providers'.'lanyi']"
        },
        [pscustomobject]@{
            Name = 'deepseek-single-segment-collision'
            Target = 'DeepSeek'
            Provider = 'deepseek'
            UnknownHeader = "['model_providers.deepseek'] # preserve unknown single segment"
            ManagedHeader = '[model_providers."deepseek"]'
        }
    )
    foreach ($case in $cases) {
        $unknownLines = @(
            $case.UnknownHeader,
            '# preserve this unknown-table block byte-for-byte',
            ('sentinel = "preserve-' + $case.Provider + '"')
        )
        $configLines = @(
            'model = "o4-mini"',
            'model_provider = "codex"'
        ) + $unknownLines + @(
            '[unknown.keep]',
            'value = "keep"',
            $case.ManagedHeader,
            'name = "replace-managed-table"'
        )
        $config = [string]::Join([Environment]::NewLine, $configLines) + [Environment]::NewLine
        $expectedUnknownBlock = [string]::Join([Environment]::NewLine, $unknownLines + @('[unknown.keep]'))
        $testHome = New-V2TestHome $config
        try {
            if ($case.Target -eq 'LanYi') { Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null }
            else { Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null }
            $configPath = Join-Path $testHome 'config.toml'
            Assert-CodexTomlFile -Path $configPath
            Assert-V2Utf8NoBom $configPath
            $after = Get-Content -Raw -LiteralPath $configPath
            Assert-V2 ($after.Contains($expectedUnknownBlock)) "$($case.Name) deleted or changed the unknown single-segment table block"
            Assert-V2 (-not $after.Contains($case.ManagedHeader)) "$($case.Name) retained the quoted managed two-segment table"
            Assert-V2Equal 1 ([regex]::Matches($after, ('(?m)^\s*\[model_providers\.' + [regex]::Escape($case.Provider) + '\]\s*$')).Count) "$($case.Name) did not leave exactly one canonical managed table"
        }
        finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
    }
}

function Test-MalformedTomlHeaderAbortsBeforeBackup {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n[projects.'unterminated]`r`n"
    try {
        $before = Get-TestBytes (Join-Path $testHome 'config.toml')
        Assert-V2Throws { Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null } 'TOML|table|unterminated'
        Assert-V2Equal $before (Get-TestBytes (Join-Path $testHome 'config.toml')) 'invalid TOML was mutated'
        Assert-V2 (-not (Test-Path (Join-Path $testHome 'backups/api-switcher'))) 'invalid TOML created backup'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-V1StateMigratesToV2 {
    $testHome = New-V2TestHome "model = `"deepseek-v4-flash`"`r`nmodel_provider = `"deepseek`"`r`n"
    try {
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":1,"last_non_deepseek_model":"gpt-5.6-sol","last_subscription_model":"o4-mini"}'
        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        $state = Get-Content -Raw (Join-Path $testHome 'api-switcher-state.json') | ConvertFrom-Json
        Assert-V2Equal 2 $state.schema_version 'state was not migrated'
        Assert-V2Equal 'o4-mini' $state.last_models.subscription 'subscription model lost'
        Assert-V2Equal 'gpt-5.6-sol' $state.last_models.non_deepseek 'non-DeepSeek model lost'
        Assert-V2 ($null -ne $state.last_completed_operation_id) 'completed operation id missing'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-PreparedJournalRestoresExactBackup {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $before = Get-TestBytes (Join-Path $testHome 'config.toml')
        $operation = [guid]::NewGuid().ToString()
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"deepseek-v4-flash`"`r`n"
        Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup
        Recover-CodexApiSwitcherTransaction -CodexHome $testHome | Out-Null
        Assert-V2Equal $before (Get-TestBytes (Join-Path $testHome 'config.toml')) 'prepared recovery was not byte-exact'
        Assert-V2 (-not (Test-Path (Join-Path $testHome 'api-switcher/transaction-journal.json'))) 'recovered journal remains'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-AllPreparedPartialStatesRecover {
    foreach ($appliedCount in 0..3) {
        $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
        try {
            $originalConfig = Get-TestBytes (Join-Path $testHome 'config.toml')
            $operation = [guid]::NewGuid().ToString()
            $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
            if ($appliedCount -ge 1) { Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher/deepseek-models.json') '{"partial":1}' }
            if ($appliedCount -ge 2) { Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2}' }
            if ($appliedCount -ge 3) { Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"deepseek-v4-flash`"`r`n" }
            Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup

            Recover-CodexApiSwitcherTransaction -CodexHome $testHome | Out-Null

            Assert-V2Equal $originalConfig (Get-TestBytes (Join-Path $testHome 'config.toml')) "config recovery failed at prefix $appliedCount"
            Assert-V2Equal '<absent>' (Get-TestBytes (Join-Path $testHome 'api-switcher-state.json')) "state presence failed at prefix $appliedCount"
            Assert-V2Equal '<absent>' (Get-TestBytes (Join-Path $testHome 'api-switcher/deepseek-models.json')) "catalog presence failed at prefix $appliedCount"
            Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/transaction-journal.json'))) "prepared journal remains at prefix $appliedCount"
        }
        finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
    }
}

function Test-CommittedJournalReconcilesWithoutRollback {
    $testHome = New-V2TestHome "model = `"deepseek-v4-flash`"`r`nmodel_provider = `"deepseek`"`r`n"
    try {
        $operation = [guid]::NewGuid().ToString()
        Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') ((@{ schema_version=2; last_models=@{subscription='o4-mini';non_deepseek='o4-mini'}; managed_artifacts=@{deepseek_catalog=$null}; last_completed_operation_id=$operation } | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
        Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup -Status committed
        $configBefore = Get-TestBytes (Join-Path $testHome 'config.toml')
        $stateBefore = Get-TestBytes (Join-Path $testHome 'api-switcher-state.json')

        $result = Recover-CodexApiSwitcherTransaction -CodexHome $testHome

        Assert-V2Equal $configBefore (Get-TestBytes (Join-Path $testHome 'config.toml')) 'committed recovery rolled back config'
        Assert-V2Equal $stateBefore (Get-TestBytes (Join-Path $testHome 'api-switcher-state.json')) 'committed recovery changed state'
        Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/transaction-journal.json'))) 'committed journal remains'
        Assert-V2Equal 'committed' $result.Status 'committed recovery status mismatch'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-InvalidJournalsBlockWithoutMutation {
    $cases = @('malformed','journal-directory','outside','missing','hash-mismatch','committed-mismatch')
    foreach ($case in $cases) {
        $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
        try {
            Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2,"last_models":{"subscription":"o4-mini","non_deepseek":"o4-mini"},"managed_artifacts":{"deepseek_catalog":null},"last_completed_operation_id":null}'
            Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher/deepseek-models.json') '{"keep":true}'
            $operation = [guid]::NewGuid().ToString()
            if ($case -eq 'malformed') {
                Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher/transaction-journal.json') '{not-json'
            }
            elseif ($case -eq 'journal-directory') {
                New-Item -ItemType Directory -Path (Join-Path $testHome 'api-switcher/transaction-journal.json') -Force | Out-Null
            }
            elseif ($case -eq 'outside') {
                Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath 'C:\outside-api-switcher-backup'
            }
            elseif ($case -eq 'missing') {
                Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath (Join-Path $testHome 'backups/api-switcher/missing')
            }
            else {
                $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
                if ($case -eq 'hash-mismatch') {
                    Write-TestUtf8NoBom (Join-Path $backup 'config.toml') "model = `"tampered`"`r`n"
                    Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup
                }
                else {
                    Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup -Status committed
                }
            }
            $fixtureLock = Enter-CodexApiSwitcherLock -CodexHome $testHome
            Exit-CodexApiSwitcherLock -Lock $fixtureLock
            $before = Get-V2HomeFileSnapshot $testHome

            $status = Get-CodexApiSwitcherRecoveryStatus -CodexHome $testHome
            Assert-V2 ($status.Required -and $status.Blocked) "$case recovery status was not blocked"
            Assert-V2Throws { Recover-CodexApiSwitcherTransaction -CodexHome $testHome | Out-Null } 'journal|recovery|backup|blocked|operation'
            Assert-V2Equal $before (Get-V2HomeFileSnapshot $testHome) "$case recovery changed managed evidence"
        }
        finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
    }
}

function Test-StatusOnlyReportsRecoveryWithoutWrites {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    $oldHome = $env:CODEX_HOME
    try {
        $operation = [guid]::NewGuid().ToString()
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"partial`"`r`n"
        Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup
        $before = Get-V2HomeFileSnapshot $testHome

        $status = Get-CodexApiSwitcherStatus -CodexHome $testHome
        Assert-V2 ($status.RecoveryRequired -and -not $status.RecoveryBlocked) 'status did not expose prepared recovery requirement'
        Assert-V2Equal $before (Get-V2HomeFileSnapshot $testHome) 'Get-CodexApiSwitcherStatus wrote during status inspection'

        $env:CODEX_HOME = $testHome
        $output = (& (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'codex-api-switcher.ps1') -StatusOnly 2>&1 | Out-String)
        Assert-V2Equal 0 $LASTEXITCODE 'StatusOnly child process failed'
        Assert-V2 ($output -match 'Recovery required:\s*True') 'StatusOnly output omitted RecoveryRequired'
        Assert-V2Equal $before (Get-V2HomeFileSnapshot $testHome) 'StatusOnly wrote during recovery inspection'
    }
    finally {
        $env:CODEX_HOME = $oldHome
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

function Test-PublicStatusOnlyIsWriteFreeAcrossCodexHomeAndControlledTemp {
    $testHome = New-V2TestHome "model = `"status-safety`"`r`n"
    $controlledTemp = Join-Path ([IO.Path]::GetTempPath()) ('codex-switcher-status-temp-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $controlledTemp -Force | Out-Null
    $watcher = [IO.FileSystemWatcher]::new($controlledTemp)
    $watcher.IncludeSubdirectories = $true
    $watcher.NotifyFilter = [IO.NotifyFilters]::FileName -bor [IO.NotifyFilters]::DirectoryName -bor [IO.NotifyFilters]::LastWrite
    $sourceId = 'codex-switcher-status-watch-' + [guid]::NewGuid().ToString('N')
    Register-ObjectEvent -InputObject $watcher -EventName Created -SourceIdentifier $sourceId | Out-Null
    try {
        $operation = [guid]::NewGuid().ToString()
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"prepared-partial`"`r`n"
        Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup
        $homeBefore = Get-V2HomeFileSnapshot $testHome
        $tempBefore = Get-V2HomeFileSnapshot $controlledTemp

        $probeCode = @'
$ErrorActionPreference = 'Stop'
& (Join-Path $env:CODEX_API_SWITCHER_REPO_ROOT 'codex-api-switcher.ps1') -StatusOnly
'@
        $probe = Invoke-V2FreshPowerShellProbe -Code $probeCode -Environment @{
            CODEX_API_SWITCHER_REPO_ROOT = $repoRoot
            CODEX_HOME = $testHome
            TEMP = $controlledTemp
            TMP = $controlledTemp
        }
        Start-Sleep -Milliseconds 250
        $createdEvents = @(Get-Event -SourceIdentifier $sourceId -ErrorAction SilentlyContinue)
        $switcherTempWrites = @($createdEvents | Where-Object {
            [IO.Path]::GetFileName([string]$_.SourceEventArgs.FullPath) -match '^codex-api-switcher-toml-[0-9a-f]{32}\.py$'
        })

        Assert-V2Equal 0 $probe.ExitCode 'public StatusOnly failed for the prepared recovery fixture'
        Assert-V2 ($probe.StdOut -match 'Recovery required:\s*True' -and $probe.StdOut -match 'Recovery status:\s*prepared') 'public StatusOnly did not report prepared recovery'
        Assert-V2Equal $homeBefore (Get-V2HomeFileSnapshot $testHome) 'public StatusOnly changed CODEX_HOME presence or bytes'
        Assert-V2Equal $tempBefore (Get-V2HomeFileSnapshot $controlledTemp) 'public StatusOnly changed controlled TEMP presence or bytes'
        Assert-V2Equal 0 $switcherTempWrites.Count 'public StatusOnly wrote a TOML helper into controlled TEMP'
    }
    finally {
        Unregister-Event -SourceIdentifier $sourceId -ErrorAction SilentlyContinue
        Remove-Event -SourceIdentifier $sourceId -ErrorAction SilentlyContinue
        $watcher.Dispose()
        if (Test-Path -LiteralPath $testHome) { Remove-Item -LiteralPath $testHome -Recurse -Force }
        if (Test-Path -LiteralPath $controlledTemp) { Remove-Item -LiteralPath $controlledTemp -Recurse -Force }
    }
}

function Test-ModeSafeMutationOrderAndCrashRecovery {
    $cases = @(
        @{ source='codex'; target='deepseek'; expected='api-switcher/deepseek-models.json' },
        @{ source='deepseek'; target='codex'; expected='config.toml' },
        @{ source='codex'; target='lanyi'; expected='api-switcher-state.json' }
    )
    foreach ($case in $cases) {
        $testHome = New-V2TestHome "model = `"old`"`r`n"
        try {
            $operation = [guid]::NewGuid().ToString()
            if ($case.source -eq 'deepseek') {
                Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2,"last_models":{"subscription":"old","non_deepseek":"old"},"managed_artifacts":{"deepseek_catalog":null},"last_completed_operation_id":null}'
                Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher/deepseek-models.json') '{"old":true}'
            }
            $original = Get-V2ManagedFileSnapshot $testHome
            $state = @{ schema_version=2; last_models=@{subscription='new';non_deepseek='new'}; managed_artifacts=@{deepseek_catalog=$null}; last_completed_operation_id=$operation } | ConvertTo-Json -Depth 8
            $mutations = @(
                (New-CodexFileMutation -Name 'config.toml' -Action Replace -Bytes (Convert-DesiredValueToBytes "model = `"new`"`r`n")),
                (New-CodexFileMutation -Name 'api-switcher-state.json' -Action Replace -Bytes (Convert-DesiredValueToBytes $state))
            )
            if ($case.target -eq 'deepseek') {
                $mutations += New-CodexFileMutation -Name 'api-switcher/deepseek-models.json' -Action Replace -Bytes (Convert-DesiredValueToBytes '{"new":true}')
            }
            elseif ($case.source -eq 'deepseek') {
                $oldCatalogHash = Get-V2Sha256 (Join-Path $testHome 'api-switcher/deepseek-models.json')
                $mutations += New-CodexFileMutation -Name 'api-switcher/deepseek-models.json' -Action Delete -ExpectedSha256 $oldCatalogHash -Owner 'codex-api-switcher-v2'
            }
            $env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_MUTATION_COUNT = '1'
            Assert-V2Throws {
                Invoke-CodexApiSwitcherTransaction -CodexHome $testHome -Mutations $mutations -OperationName 'ordered crash' -OperationId $operation -SourceMode $case.source -TargetMode $case.target -Verify {} | Out-Null
            } 'Injected crash'
            Remove-Item Env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_MUTATION_COUNT -ErrorAction SilentlyContinue

            $journalPath = Join-Path $testHome 'api-switcher/transaction-journal.json'
            $journalText = Get-Content -Raw -LiteralPath $journalPath
            $journal = $journalText | ConvertFrom-Json
            Assert-V2Equal 'prepared' $journal.status 'crash did not retain prepared journal'
            Assert-V2Equal $case.expected $journal.mutations[0].name "wrong first mutation for $($case.source)->$($case.target)"
            Assert-V2Equal 'schema_version,operation_id,operation_name,status,created_at,backup_path,source_mode,target_mode,mutations' (($journal.PSObject.Properties.Name) -join ',') 'journal top-level fields differ from the approved schema'
            Assert-V2 ($journalText -notmatch 'model\s*=|\{"new"|Bytes|Owner') 'journal persisted mutation contents or internal fields'
            Recover-CodexApiSwitcherTransaction -CodexHome $testHome | Out-Null
            Assert-V2Equal $original (Get-V2ManagedFileSnapshot $testHome) "crash recovery was not exact for $($case.source)->$($case.target)"
        }
        finally {
            Remove-Item Env:CODEX_API_SWITCHER_FAULT_CRASH_AFTER_MUTATION_COUNT -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $testHome -Recurse -Force
        }
    }
}

function Test-HardKillBeforeJournalCleansAllowlistedStageResidue {
    $testHome = New-V2TestHome "model = `"pre-stage-safety`"`r`n"
    try {
        $before = Get-V2ManagedFileSnapshot $testHome
        $probeCode = @'
$ErrorActionPreference = 'Stop'
$env:CODEX_API_SWITCHER_TEST_MODE = '1'
. (Join-Path $env:CODEX_API_SWITCHER_REPO_ROOT 'codex-api-switcher.ps1')
$mutation = New-CodexFileMutation -Name 'config.toml' -Action Replace -Bytes (Convert-DesiredValueToBytes "model = `"staged-only`"`r`n")
Invoke-CodexApiSwitcherTransaction -CodexHome $env:CODEX_HOME -Mutations @($mutation) -OperationName 'stage hard-kill fixture' -SourceMode codex -TargetMode lanyi -Verify {} | Out-Null
'@
        $probe = Invoke-V2FreshPowerShellProbe -Code $probeCode -Environment @{
            CODEX_API_SWITCHER_REPO_ROOT = $repoRoot
            CODEX_HOME = $testHome
            CODEX_API_SWITCHER_TEST_MODE = '1'
            CODEX_API_SWITCHER_FAULT_CRASH_AFTER_STAGE_COUNT = '1'
        }

        $journalPath = Join-Path $testHome 'api-switcher/transaction-journal.json'
        $residueBefore = @(Get-ChildItem -LiteralPath $testHome -Recurse -Force -File | Where-Object {
            $_.Name -match '^(?:config\.toml|api-switcher-state\.json|deepseek-models\.json)\.(?:stage|durable|replace)-[0-9a-f]{32}$'
        })
        $recovery = Recover-CodexApiSwitcherTransaction -CodexHome $testHome
        $residueAfter = @(Get-ChildItem -LiteralPath $testHome -Recurse -Force -File | Where-Object {
            $_.Name -match '^(?:config\.toml|api-switcher-state\.json|deepseek-models\.json)\.(?:stage|durable|replace)-[0-9a-f]{32}$'
        })

        Assert-V2 ($probe.ExitCode -ne 0) 'stage hard-kill fixture returned success instead of terminating'
        Assert-V2 ($residueBefore.Count -ge 1) 'hard termination did not leave the expected pre-journal stage residue'
        Assert-V2 (-not (Test-Path -LiteralPath $journalPath)) 'pre-journal hard termination unexpectedly left a journal'
        Assert-V2Equal $before (Get-V2ManagedFileSnapshot $testHome) 'pre-journal reconciliation changed live managed files'
        Assert-V2Equal 0 $residueAfter.Count 'pre-journal reconciliation left allowlisted stage residue'
        Assert-V2 (-not $recovery.Recovered -and $recovery.Status -eq 'none') 'stage-only reconciliation reported a journal recovery'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ModeEntryRecoversBeforeSourcePreflight {
    $testHome = New-V2TestHome "model = `"old`"`r`n"
    try {
        $operation = [guid]::NewGuid().ToString()
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') 'model = "unterminated'
        Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup

        Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null

        Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/transaction-journal.json'))) 'mode entry did not reconcile prepared journal'
        Assert-V2Equal 'lanyi' (Get-CodexTomlSemanticTopLevelValue -Path (Join-Path $testHome 'config.toml') -Name 'model_provider') 'mode entry did not continue after recovery'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-PreparedRecoveryPrecedesEveryTargetPreflight {
    foreach ($target in @('DeepSeek','Codex','LanYi')) {
        $testHome = New-V2TestHome "model = `"safety-$target`"`r`n"
        try {
            $operation = [guid]::NewGuid().ToString()
            $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
            $safetyConfig = Get-TestBytes (Join-Path $testHome 'config.toml')
            Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"partial-$target`"`r`n[broken`r`n"
            Write-TestUtf8NoBom (Join-Path $testHome 'api-switcher-state.json') '{"schema_version":2}'
            Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup
            $backupCountBefore = Get-V2BackupCount $testHome

            if ($target -eq 'DeepSeek') {
                $shim = New-CodexTestShim -Root $testHome -ExitCode 9 -Output 'fixture target preflight failure'
                Assert-V2Throws { Set-DeepSeekMode -CodexHome $testHome -CodexCommand $shim | Out-Null } 'TOML|preflight|catalog|debug models'
            }
            elseif ($target -eq 'Codex') {
                $shim = New-CodexTestShim -Root $testHome -ExitCode 9 -Output 'fixture target preflight failure'
                Assert-V2Throws { Set-CodexLoginMode -CodexHome $testHome -CodexCommand $shim | Out-Null } 'preflight|login status|subscription'
            }
            else {
                Set-LanYiMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
            }

            Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/transaction-journal.json'))) "$target entrypoint left the interrupted journal unrecovered"
            if ($target -in @('DeepSeek','Codex')) {
                Assert-V2Equal $safetyConfig (Get-TestBytes (Join-Path $testHome 'config.toml')) "$target failed target preflight did not preserve recovered safety config"
                Assert-V2Equal $backupCountBefore (Get-V2BackupCount $testHome) "$target failed target preflight created a new switch backup"
            }
            else {
                Assert-V2 ((Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')) -match 'model_provider\s*=\s*"lanyi"') 'LanYi direct entrypoint did not continue from recovered state'
            }
        }
        finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
    }
}

function Test-MutationStartupRecoversPreparedJournal {
    $testHome = New-V2TestHome "model = `"old`"`r`n"
    try {
        $interruptedOperation = [guid]::NewGuid().ToString()
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $interruptedOperation -SourceMode codex -TargetMode deepseek
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"partial`"`r`n"
        Write-V2TransactionJournal -CodexHome $testHome -OperationId $interruptedOperation -BackupPath $backup

        Invoke-CodexApiSwitcherTransaction -CodexHome $testHome -DesiredFiles @{ 'config.toml' = "model = `"new`"`r`n" } -OperationName 'post-recovery mutation' -SourceMode codex -TargetMode lanyi -Verify {} | Out-Null

        Assert-V2Equal "model = `"new`"`r`n" (Get-Content -Raw -LiteralPath (Join-Path $testHome 'config.toml')) 'mutation did not run after startup recovery'
        Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/transaction-journal.json'))) 'mutation startup left a journal'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-ProviderModeEntriesPassStableSourceSnapshot {
    $testHome = New-V2TestHome "model = `"old`"`r`n"
    try {
        $snapshot = Get-CodexApiSwitcherSourceSnapshot -CodexHome $testHome
        Assert-V2Equal 'source_mode,files' (($snapshot.PSObject.Properties.Name) -join ',') 'source snapshot top-level shape is unstable'
        Assert-V2Equal 'codex' $snapshot.source_mode 'source snapshot did not include source mode'
        Assert-V2Equal 'config.toml,api-switcher-state.json,api-switcher/deepseek-models.json' ((@($snapshot.files) | ForEach-Object { $_.name }) -join ',') 'source snapshot file order or names differ'
        foreach ($file in @($snapshot.files)) {
            Assert-V2Equal 'name,present,sha256' (($file.PSObject.Properties.Name) -join ',') "source snapshot entry shape differs for $($file.name)"
        }
        Assert-V2 $snapshot.files[0].present 'source snapshot did not record config presence'
        Assert-V2 ($snapshot.files[0].sha256 -match '^[0-9a-f]{64}$') 'source snapshot did not record config SHA256'
        Assert-V2 (-not $snapshot.files[1].present -and $null -eq $snapshot.files[1].sha256) 'source snapshot did not record absent state exactly'
        Assert-V2 (-not $snapshot.files[2].present -and $null -eq $snapshot.files[2].sha256) 'source snapshot did not record absent catalog exactly'

        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'lib/CodexApiSwitcher.Core.Implementation.ps1'), [ref]$tokens, [ref]$parseErrors)
        Assert-V2Equal 0 @($parseErrors).Count 'core implementation has parser errors'
        foreach ($functionName in @('Set-LanYiMode','Set-DeepSeekMode','Set-CodexLoginMode')) {
            $definition = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName }, $true))
            Assert-V2Equal 1 $definition.Count "provider function definition count differs for $functionName"
            $commands = @($definition[0].Body.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))
            Assert-V2 (@($commands | Where-Object { $_.GetCommandName() -eq 'Get-CodexApiSwitcherSourceSnapshot' }).Count -eq 1) "$functionName does not capture exactly one source snapshot while planning"
            $transaction = @($commands | Where-Object { $_.GetCommandName() -eq 'Invoke-CodexApiSwitcherTransaction' })
            Assert-V2Equal 1 $transaction.Count "$functionName transaction invocation count differs"
            Assert-V2 (@($transaction[0].CommandElements | Where-Object { $_.Extent.Text -ceq '-SourceSnapshot' }).Count -eq 1) "$functionName does not pass SourceSnapshot to the transaction"
        }
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-CoreModuleOwnsDomainAndRestrictsProductionExports {
    $corePath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Core.psm1'
    $implementationPath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Core.Implementation.ps1'
    $transactionPath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Transaction.ps1'
    $entryPath = Join-Path $repoRoot 'codex-api-switcher.ps1'
    Assert-V2 (Test-Path -LiteralPath $corePath -PathType Leaf) 'core module is missing'
    Assert-V2 (Test-Path -LiteralPath $implementationPath -PathType Leaf) 'core implementation is missing'

    $tokens = $null
    $parseErrors = $null
    $coreAst = [Management.Automation.Language.Parser]::ParseFile($corePath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'core module has parser errors'
    Assert-V2Equal 0 @($coreAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)).Count 'core wrapper duplicates implementation functions'
    Assert-V2 ((Get-Content -Raw -LiteralPath $corePath) -match [regex]::Escape('CodexApiSwitcher.Core.Implementation.ps1')) 'core wrapper does not load the single implementation source'

    $tokens = $null
    $parseErrors = $null
    $implementationAst = [Management.Automation.Language.Parser]::ParseFile($implementationPath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'core implementation has parser errors'
    $coreFunctions = @($implementationAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
    $tokens = $null
    $parseErrors = $null
    $transactionAst = [Management.Automation.Language.Parser]::ParseFile($transactionPath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'transaction component has parser errors'
    $transactionFunctions = @($transactionAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
    $implementationFunctions = @($coreFunctions + $transactionFunctions | Sort-Object -Unique)
    $public = @(
        'Get-CodexApiSwitcherStatus','Show-Status','Set-LanYiMode','Set-DeepSeekMode','Set-CodexLoginMode',
        'New-CodexApiSwitcherBackup','Restore-CodexApiSwitcherBackup','Restore-LatestCodexApiSwitcherBackup',
        'Set-LanYiApiKeyEnvironment','Set-DeepSeekApiKeyEnvironment'
    )
    foreach ($name in @($public + @('Assert-CodexSubscriptionPreflight','Assert-DeepSeekCatalogPreflight'))) {
        Assert-V2 ($implementationFunctions -contains $name) "module implementation does not own $name"
    }

    $tokens = $null
    $parseErrors = $null
    $entryAst = [Management.Automation.Language.Parser]::ParseFile($entryPath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'entry script has parser errors'
    $entryFunctions = @($entryAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
    foreach ($name in $coreFunctions) { Assert-V2 ($entryFunctions -notcontains $name) "entry script duplicates core function $name" }

    $probe = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
[Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', '1', 'Process')
Import-Module -Name '$($corePath.Replace("'", "''"))' -Force -DisableNameChecking
`$testModeNames = @((Get-Command -Module CodexApiSwitcher.Core).Name | Sort-Object)
[Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', `$null, 'Process')
Import-Module -Name '$($corePath.Replace("'", "''"))' -Force -DisableNameChecking
`$productionNames = @((Get-Command -Module CodexApiSwitcher.Core).Name | Sort-Object)
[pscustomobject]@{ test_mode = `$testModeNames; production = `$productionNames } | ConvertTo-Json -Compress
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe))
    $moduleExports = (& (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded | ConvertFrom-Json)
    Assert-V2Equal (($public | Sort-Object) -join ',') ((@($moduleExports.test_mode) | Sort-Object) -join ',') 'TEST_MODE direct module import exports differ from the ten compatibility commands'
    Assert-V2Equal (($public | Sort-Object) -join ',') ((@($moduleExports.production) | Sort-Object) -join ',') 'production re-import exports differ from the ten compatibility commands'

    $functionLiterals = ($implementationFunctions | Sort-Object -Unique | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ','
    $entryProbe = @"
`$ErrorActionPreference = 'Stop'
[Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', '1', 'Process')
. '$($entryPath.Replace("'", "''"))'
`$missing = @(@($functionLiterals) | Where-Object { -not (Get-Command `$_ -CommandType Function -ErrorAction SilentlyContinue) })
[pscustomobject]@{ missing = `$missing; module_count = @(Get-Module CodexApiSwitcher.Core).Count } | ConvertTo-Json -Compress
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($entryProbe))
    $entryExposure = (& (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded | ConvertFrom-Json)
    Assert-V2Equal 0 @($entryExposure.missing).Count "TEST_MODE entry dot-source omitted core functions: $(@($entryExposure.missing) -join ',')"
    Assert-V2Equal 0 $entryExposure.module_count 'TEST_MODE entry imported the wrapper instead of dot-sourcing the single implementation source'
}

function Test-TransactionOwnsBoundedOrchestrationWithoutCoreReverseEdges {
    $corePath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Core.Implementation.ps1'
    $transactionPath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Transaction.ps1'
    $tokens = $null
    $parseErrors = $null
    $coreAst = [Management.Automation.Language.Parser]::ParseFile($corePath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'core implementation has parser errors'
    $tokens = $null
    $parseErrors = $null
    $transactionAst = [Management.Automation.Language.Parser]::ParseFile($transactionPath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'transaction component has parser errors'
    $coreFunctions = @($coreAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
    $transactionDefinitions = @($transactionAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true))
    $transactionFunctions = @($transactionDefinitions | ForEach-Object { $_.Name })
    $owned = @(
        'Enter-CodexApiSwitcherLock','Exit-CodexApiSwitcherLock',
        'New-CodexApiSwitcherBackup','Get-CodexApiSwitcherBackupDescriptor','Get-LatestCodexApiSwitcherBackup',
        'Assert-CodexRestoreDestinationPreflight','Restore-BackupFilesInternal',
        'Invoke-CodexApiSwitcherTransaction','Restore-CodexApiSwitcherBackup','Restore-LatestCodexApiSwitcherBackup'
    )
    foreach ($name in $owned) {
        Assert-V2 ($transactionFunctions -contains $name) "Transaction does not own bounded orchestration function $name"
        Assert-V2 ($coreFunctions -notcontains $name) "Core still owns bounded orchestration function $name"
    }
    $reverseOwnedNames = @($coreFunctions | Where-Object { $_ -eq 'Get-CodexApiSwitcherModeName' -or $_ -match '(?:Backup|Restore|Lock)' })
    $transactionCommands = @($transactionAst.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
    foreach ($name in $reverseOwnedNames) {
        Assert-V2 ($transactionCommands -notcontains $name) "Transaction calls Core-owned orchestration/mode helper $name"
    }
}

function Test-EveryTransactionMutationEntrypointRecoversBeforeOwnPreflight {
    $transactionPath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Transaction.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($transactionPath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'transaction component has parser errors'
    $requirements = @(
        [pscustomobject]@{ Function='New-CodexApiSwitcherBackup'; Recovery='Recover-CodexApiSwitcherTransactionInternal'; Preflight='New-CodexApiSwitcherBackupInternal' },
        [pscustomobject]@{ Function='Restore-LatestCodexApiSwitcherBackup'; Recovery='Recover-CodexApiSwitcherTransaction'; Preflight='Get-LatestCodexApiSwitcherBackup' }
    )
    foreach ($requirement in $requirements) {
        $definition = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $requirement.Function }, $true))
        Assert-V2Equal 1 $definition.Count "$($requirement.Function) definition count differs"
        $commands = @($definition[0].Body.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))
        $recovery = @($commands | Where-Object { $_.GetCommandName() -eq $requirement.Recovery })
        $preflight = @($commands | Where-Object { $_.GetCommandName() -eq $requirement.Preflight })
        Assert-V2Equal 1 $recovery.Count "$($requirement.Function) does not perform exactly one recovery"
        Assert-V2Equal 1 $preflight.Count "$($requirement.Function) own preflight/operation call count differs"
        Assert-V2 ($recovery[0].Extent.StartOffset -lt $preflight[0].Extent.StartOffset) "$($requirement.Function) performs its own preflight/operation before recovery"
    }
}

function Test-CoreImplementationRequiresModuleOrProcessTestContext {
    $corePath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Core.psm1'
    $implementationPath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Core.Implementation.ps1'
    $entryPath = Join-Path $repoRoot 'codex-api-switcher.ps1'
    $public = @(
        'Get-CodexApiSwitcherStatus','Show-Status','Set-LanYiMode','Set-DeepSeekMode','Set-CodexLoginMode',
        'New-CodexApiSwitcherBackup','Restore-CodexApiSwitcherBackup','Restore-LatestCodexApiSwitcherBackup',
        'Set-LanYiApiKeyEnvironment','Set-DeepSeekApiKeyEnvironment'
    )

    $tokens = $null
    $parseErrors = $null
    $implementationAst = [Management.Automation.Language.Parser]::ParseFile($implementationPath, [ref]$tokens, [ref]$parseErrors)
    Assert-V2Equal 0 @($parseErrors).Count 'core implementation has parser errors'
    $internalFunctions = @(
        $implementationAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) |
            ForEach-Object { $_.Name } |
            Where-Object { $public -notcontains $_ } |
            Sort-Object -Unique
    )
    $internalLiterals = ($internalFunctions | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ','
    $expectedExports = ($public | Sort-Object) -join ','

    $probe = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
[Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', `$null, 'Process')
`$directError = `$null
try { . '$($implementationPath.Replace("'", "''"))' }
catch { `$directError = `$_.Exception.Message }
`$leaked = @(@($internalLiterals) | Where-Object { Test-Path -LiteralPath ("Function:\{0}" -f `$_) })
if (`$leaked.Count -gt 0) { throw "Production direct dot-source exposed protected implementation commands: `$(`$leaked -join ',')" }
if ([string]::IsNullOrWhiteSpace(`$directError)) { throw 'Production direct dot-source did not throw.' }
if (`$directError -notmatch '(?i)protected implementation|test-only') { throw "Production direct dot-source returned an unclear error: `$directError" }

Import-Module -Name '$($corePath.Replace("'", "''"))' -Force -DisableNameChecking
`$actualExports = @((Get-Command -Module CodexApiSwitcher.Core).Name | Sort-Object) -join ','
if (`$actualExports -cne '$expectedExports') { throw "Production wrapper exports differ: [`$actualExports]" }
Remove-Module -Name CodexApiSwitcher.Core -Force

[Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', '1', 'Process')
. '$($entryPath.Replace("'", "''"))'
if (-not (Get-Command Assert-CodexSubscriptionPreflight -CommandType Function -ErrorAction SilentlyContinue)) {
    throw 'TEST_MODE entry dot-source did not expose internal commands.'
}
if (@(Get-Module CodexApiSwitcher.Core).Count -ne 0) { throw 'TEST_MODE entry dot-source loaded the wrapper module.' }
'BOUNDARY_OK'
"@
    $result = Invoke-V2FreshPowerShellProbe -Code $probe
    Assert-V2Equal 0 $result.ExitCode "core implementation boundary child failed: $($result.StdErr) $($result.StdOut)"
    Assert-V2 ($result.StdOut -match '(?m)^BOUNDARY_OK\s*$') "core implementation boundary child did not complete: $($result.StdOut)"
}

function Test-ProductionDotSourceEntryReturnsWithoutSideEffects {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        $operation = [guid]::NewGuid().ToString()
        $backup = New-CodexApiSwitcherBackup -CodexHome $testHome -OperationId $operation -SourceMode codex -TargetMode deepseek
        Write-TestUtf8NoBom (Join-Path $testHome 'config.toml') "model = `"partial`"`r`n"
        Write-V2TransactionJournal -CodexHome $testHome -OperationId $operation -BackupPath $backup
        $before = Get-V2HomeFileSnapshot $testHome
        $entryPath = Join-Path $repoRoot 'codex-api-switcher.ps1'
        $corePath = Join-Path $repoRoot 'lib/CodexApiSwitcher.Core.psm1'
        $public = @(
            'Get-CodexApiSwitcherStatus','Show-Status','Set-LanYiMode','Set-DeepSeekMode','Set-CodexLoginMode',
            'New-CodexApiSwitcherBackup','Restore-CodexApiSwitcherBackup','Restore-LatestCodexApiSwitcherBackup',
            'Set-LanYiApiKeyEnvironment','Set-DeepSeekApiKeyEnvironment'
        )
        $probe = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
[Environment]::SetEnvironmentVariable('CODEX_HOME', '$($testHome.Replace("'", "''"))', 'Process')
[Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', '1', 'Process')
Import-Module -Name '$($corePath.Replace("'", "''"))' -Force -Global -DisableNameChecking
[Environment]::SetEnvironmentVariable('CODEX_API_SWITCHER_TEST_MODE', `$null, 'Process')
. '$($entryPath.Replace("'", "''"))'
`$expected = '$((($public | Sort-Object) -join ','))'
`$actual = @((Get-Command -Module CodexApiSwitcher.Core).Name | Sort-Object) -join ','
if (`$actual -cne `$expected) { throw "Production dot-source exports differ: [`$actual]" }
foreach (`$name in @('Assert-CodexSubscriptionPreflight','Invoke-CodexApiSwitcherTransaction','Start-CodexApiSwitcher','Read-ApiKeyInput')) {
    if (Get-Command `$name -ErrorAction SilentlyContinue) { throw "Production dot-source exposed non-public command: `$name" }
}
'AFTER'
"@
        $result = Invoke-V2FreshPowerShellProbe -Code $probe -TimeoutMilliseconds 2000
        Assert-V2Equal 0 $result.ExitCode "production dot-source child failed: $($result.StdErr)"
        Assert-V2 ($result.StdOut -match '(?m)^AFTER\s*$') "production dot-source did not return to its caller: $($result.StdOut)"
        Assert-V2 ($result.StdOut -notmatch 'Codex API Switcher|View current status|Choose') "production dot-source printed or read the interactive menu: $($result.StdOut)"
        Assert-V2Equal $before (Get-V2HomeFileSnapshot $testHome) 'production dot-source created or recovered an artifact'
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Assert-V2StaleSourceSnapshotRejected([ValidateSet('source_mode','presence','hash')][string]$Mismatch) {
    $testHome = New-V2TestHome "model = `"planned-old`"`r`n"
    try {
        $staleSnapshot = Get-CodexApiSwitcherSourceSnapshot -CodexHome $testHome
        $operation = [guid]::NewGuid().ToString()
        $plannedState = @{ schema_version=2; last_models=@{subscription='planned';non_deepseek='planned'}; managed_artifacts=@{deepseek_catalog=$null}; last_completed_operation_id=$operation } | ConvertTo-Json -Depth 8
        $staleMutations = @(
            (New-CodexFileMutation -Name 'config.toml' -Action Replace -Bytes (Convert-DesiredValueToBytes "model = `"stale-plan`"`r`n")),
            (New-CodexFileMutation -Name 'api-switcher-state.json' -Action Replace -Bytes (Convert-DesiredValueToBytes $plannedState)),
            (New-CodexFileMutation -Name 'api-switcher/deepseek-models.json' -Action Preserve)
        )

        Set-DeepSeekMode -CodexHome $testHome -SkipExternalPreflight | Out-Null
        $currentSnapshot = Get-CodexApiSwitcherSourceSnapshot -CodexHome $testHome
        $attemptSnapshot = Copy-V2SourceSnapshot $currentSnapshot
        switch ($Mismatch) {
            'source_mode' { $attemptSnapshot.source_mode = $staleSnapshot.source_mode }
            'presence' {
                $attemptSnapshot.files[2].present = $staleSnapshot.files[2].present
                $attemptSnapshot.files[2].sha256 = $staleSnapshot.files[2].sha256
            }
            'hash' { $attemptSnapshot.files[0].sha256 = $staleSnapshot.files[0].sha256 }
        }
        $managedBefore = Get-V2ManagedFileSnapshot $testHome
        $backupCountBefore = Get-V2BackupCount $testHome
        $homeBefore = Get-V2HomeFileSnapshot $testHome

        Assert-V2Throws {
            Invoke-CodexApiSwitcherTransaction -CodexHome $testHome -Mutations $staleMutations -OperationName "stale $Mismatch" -OperationId $operation -SourceMode $attemptSnapshot.source_mode -TargetMode lanyi -SourceSnapshot $attemptSnapshot -Verify {} | Out-Null
        } 'concurrent|source.changed|source changed'

        Assert-V2Equal $managedBefore (Get-V2ManagedFileSnapshot $testHome) "stale $Mismatch rejection changed current managed bytes or presence"
        Assert-V2Equal $backupCountBefore (Get-V2BackupCount $testHome) "stale $Mismatch rejection created a backup"
        Assert-V2 (-not (Test-Path -LiteralPath (Join-Path $testHome 'api-switcher/transaction-journal.json'))) "stale $Mismatch rejection created a journal"
        Assert-V2Equal $homeBefore (Get-V2HomeFileSnapshot $testHome) "stale $Mismatch rejection created or changed an artifact"
    }
    finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
}

function Test-StaleSourceSnapshotRejectsSourceModeMismatch {
    Assert-V2StaleSourceSnapshotRejected -Mismatch source_mode
}

function Test-StaleSourceSnapshotRejectsPresenceMismatch {
    Assert-V2StaleSourceSnapshotRejected -Mismatch presence
}

function Test-StaleSourceSnapshotRejectsHashMismatch {
    Assert-V2StaleSourceSnapshotRejected -Mismatch hash
}

function Test-JournalWriteRejectsApiSwitcherParentJunction {
    $fixture = New-V2JunctionFixture
    $junction = Join-Path $fixture.CodexHome 'api-switcher'
    New-Item -ItemType Junction -Path $junction -Target $fixture.OutsideRoot | Out-Null
    $sentinelBefore = Get-TestBytes $fixture.Sentinel
    $outsideBefore = Get-V2HomeFileSnapshot $fixture.OutsideRoot
    try {
        $errorMessage = $null
        try {
            Write-CodexApiSwitcherTransactionJournal -CodexHome $fixture.CodexHome -OperationId ([guid]::NewGuid().ToString()) -OperationName 'junction journal rejection' -Status prepared -BackupPath (Join-Path $fixture.CodexHome 'backups/api-switcher/not-created') -SourceMode codex -TargetMode deepseek -Mutations @()
        }
        catch { $errorMessage = $_.Exception.Message }
        Assert-V2Equal $sentinelBefore (Get-TestBytes $fixture.Sentinel) 'journal junction attempt changed the outside sentinel'
        Assert-V2Equal $outsideBefore (Get-V2HomeFileSnapshot $fixture.OutsideRoot) 'journal junction attempt created an outside artifact'
        Assert-V2 ($errorMessage -match 'reparse|junction|ancestor') "journal api-switcher parent junction was not rejected: $errorMessage"
    }
    finally { Remove-V2JunctionFixture -Junction $junction -TestRoot $fixture.TestRoot -OutsideRoot $fixture.OutsideRoot }
}

function Test-BackupCreationRejectsBackupsAncestorJunction {
    $fixture = New-V2JunctionFixture
    $junction = Join-Path $fixture.CodexHome 'backups'
    New-Item -ItemType Junction -Path $junction -Target $fixture.OutsideRoot | Out-Null
    $sentinelBefore = Get-TestBytes $fixture.Sentinel
    $outsideBefore = Get-V2HomeFileSnapshot $fixture.OutsideRoot
    try {
        $errorMessage = $null
        try { New-CodexApiSwitcherBackup -CodexHome $fixture.CodexHome | Out-Null }
        catch { $errorMessage = $_.Exception.Message }
        Assert-V2Equal $sentinelBefore (Get-TestBytes $fixture.Sentinel) 'backup junction attempt changed the outside sentinel'
        Assert-V2Equal $outsideBefore (Get-V2HomeFileSnapshot $fixture.OutsideRoot) 'backup junction attempt created an outside artifact'
        Assert-V2 ($errorMessage -match 'reparse|junction|ancestor') "backups ancestor junction was not rejected: $errorMessage"
    }
    finally { Remove-V2JunctionFixture -Junction $junction -TestRoot $fixture.TestRoot -OutsideRoot $fixture.OutsideRoot }
}

function Test-ManagedCatalogRejectsCodexHomeJunctionAncestor {
    $fixture = New-V2JunctionFixture -CodexHomeIsJunction
    $sentinelBefore = Get-TestBytes $fixture.Sentinel
    $outsideBefore = Get-V2HomeFileSnapshot $fixture.OutsideRoot
    try {
        $mutation = New-CodexFileMutation -Name 'api-switcher/deepseek-models.json' -Action Replace -Bytes ([IO.File]::ReadAllBytes((Get-DeepSeekModelCatalogSourcePath)))
        $errorMessage = $null
        try {
            Invoke-CodexApiSwitcherTransaction -CodexHome $fixture.CodexHome -Mutations @($mutation) -OperationName 'junction catalog rejection' -SourceMode codex -TargetMode deepseek -Verify {} -RequireDeepSeekCatalog | Out-Null
        }
        catch { $errorMessage = $_.Exception.Message }
        Assert-V2Equal $sentinelBefore (Get-TestBytes $fixture.Sentinel) 'managed catalog junction attempt changed the outside sentinel'
        Assert-V2Equal $outsideBefore (Get-V2HomeFileSnapshot $fixture.OutsideRoot) 'managed catalog junction attempt created an outside artifact'
        Assert-V2 ($errorMessage -match 'reparse|junction|ancestor') "managed catalog CodexHome junction ancestor was not rejected: $errorMessage"
    }
    finally { Remove-V2JunctionFixture -Junction $fixture.HomeJunction -TestRoot $fixture.TestRoot -OutsideRoot $fixture.OutsideRoot }
}

function Test-PreflightCleanupRevalidatesAncestorChainBeforeRecursiveDelete {
    $fixtureRoot = Assert-V2SafeTempRoot (Join-Path ([IO.Path]::GetTempPath()) ('codex-switcher-v2-cleanup-' + [guid]::NewGuid().ToString('N')))
    $tempBase = Join-Path $fixtureRoot 'controlled-temp'
    $outsideRoot = Join-Path $fixtureRoot 'outside'
    $shimRoot = Join-Path $fixtureRoot 'shim'
    New-Item -ItemType Directory -Path $tempBase,$outsideRoot,$shimRoot -Force | Out-Null
    $capturedLeafPath = Join-Path $shimRoot 'captured-leaf.txt'
    $shim = Join-Path $shimRoot 'replace-temp-ancestor.cmd'
    $shimLines = @(
        '@echo off',
        'setlocal EnableDelayedExpansion',
        'for /d %%D in ("%CODEX_SWITCHER_TEST_TEMP_BASE%\codex-api-switcher-preflight-*") do set "SWITCHER_LEAF=%%~nxD"',
        'rmdir /s /q "%CODEX_SWITCHER_TEST_TEMP_BASE%"',
        'mkdir "%CODEX_SWITCHER_TEST_OUTSIDE_ROOT%\!SWITCHER_LEAF!"',
        'echo outside-sentinel>"%CODEX_SWITCHER_TEST_OUTSIDE_ROOT%\!SWITCHER_LEAF!\sentinel.bin"',
        'echo !SWITCHER_LEAF!>"%CODEX_SWITCHER_TEST_CAPTURED_LEAF%"',
        'mklink /J "%CODEX_SWITCHER_TEST_TEMP_BASE%" "%CODEX_SWITCHER_TEST_OUTSIDE_ROOT%" >nul',
        'echo deepseek-v4-flash deepseek-v4-pro',
        'exit /b 0'
    )
    [IO.File]::WriteAllLines($shim, $shimLines, [Text.ASCIIEncoding]::new())

    $oldTemp = [Environment]::GetEnvironmentVariable('TEMP', 'Process')
    $oldTmp = [Environment]::GetEnvironmentVariable('TMP', 'Process')
    $oldBase = [Environment]::GetEnvironmentVariable('CODEX_SWITCHER_TEST_TEMP_BASE', 'Process')
    $oldOutside = [Environment]::GetEnvironmentVariable('CODEX_SWITCHER_TEST_OUTSIDE_ROOT', 'Process')
    $oldCaptured = [Environment]::GetEnvironmentVariable('CODEX_SWITCHER_TEST_CAPTURED_LEAF', 'Process')
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    try {
        [Environment]::SetEnvironmentVariable('TEMP', $tempBase, 'Process')
        [Environment]::SetEnvironmentVariable('TMP', $tempBase, 'Process')
        [Environment]::SetEnvironmentVariable('CODEX_SWITCHER_TEST_TEMP_BASE', $tempBase, 'Process')
        [Environment]::SetEnvironmentVariable('CODEX_SWITCHER_TEST_OUTSIDE_ROOT', $outsideRoot, 'Process')
        [Environment]::SetEnvironmentVariable('CODEX_SWITCHER_TEST_CAPTURED_LEAF', $capturedLeafPath, 'Process')

        $observedTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
        Assert-V2Equal ([IO.Path]::GetFullPath($tempBase).TrimEnd('\')) $observedTemp 'test process did not adopt the controlled TEMP root'

        $message = $null
        try { Assert-DeepSeekCatalogPreflight -CodexHome $testHome -CatalogSourcePath (Get-DeepSeekModelCatalogSourcePath) -CodexCommand $shim }
        catch { $message = $_.Exception.Message }
        Assert-V2 (Test-Path -LiteralPath $capturedLeafPath -PathType Leaf) 'substitution shim did not capture the generated preflight leaf'
        $capturedLeaf = (Get-Content -Raw -LiteralPath $capturedLeafPath).Trim()
        $sentinel = Join-Path (Join-Path $outsideRoot $capturedLeaf) 'sentinel.bin'
        Assert-V2 ($message -match 'reparse|ancestor|temporary') "cleanup did not fail closed after ancestor substitution: $message"
        Assert-V2 (Test-Path -LiteralPath $sentinel -PathType Leaf) 'cleanup followed a substituted ancestor and deleted outside data'
    }
    finally {
        [Environment]::SetEnvironmentVariable('TEMP', $oldTemp, 'Process')
        [Environment]::SetEnvironmentVariable('TMP', $oldTmp, 'Process')
        [Environment]::SetEnvironmentVariable('CODEX_SWITCHER_TEST_TEMP_BASE', $oldBase, 'Process')
        [Environment]::SetEnvironmentVariable('CODEX_SWITCHER_TEST_OUTSIDE_ROOT', $oldOutside, 'Process')
        [Environment]::SetEnvironmentVariable('CODEX_SWITCHER_TEST_CAPTURED_LEAF', $oldCaptured, 'Process')
        if (Test-Path -LiteralPath $tempBase) {
            $item = Get-Item -Force -LiteralPath $tempBase
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { [IO.Directory]::Delete($tempBase) }
        }
        if (Test-Path -LiteralPath $testHome) { Remove-Item -LiteralPath $testHome -Recurse -Force }
        if (Test-Path -LiteralPath $fixtureRoot) { Remove-Item -LiteralPath $fixtureRoot -Recurse -Force }
    }
}

function Initialize-V2TransitionSource {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][ValidateSet('Codex','LanYi','DeepSeek')][string]$Mode
    )
    $configPath = Join-Path $CodexHome 'config.toml'
    $catalogPath = Join-Path $CodexHome 'api-switcher/deepseek-models.json'
    $state = New-CodexSwitcherStateV2 -Subscription 'o4-mini' -NonDeepSeek 'o4-mini'
    switch ($Mode) {
        'Codex' {
            Write-TestUtf8NoBom $configPath "model = `"o4-mini`"`r`n"
        }
        'LanYi' {
            $config = [string]::Join([Environment]::NewLine, @('model = "o4-mini"','model_provider = "lanyi"') + @(Get-LanYiProviderTomlLines)) + [Environment]::NewLine
            Write-TestUtf8NoBom $configPath $config
        }
        'DeepSeek' {
            New-Item -ItemType Directory -Path (Split-Path -Parent $catalogPath) -Force | Out-Null
            [IO.File]::WriteAllBytes($catalogPath, [IO.File]::ReadAllBytes((Get-DeepSeekModelCatalogSourcePath)))
            $config = Get-DeepSeekStagedConfigText -CodexHome $CodexHome -CatalogPath $catalogPath
            Write-TestUtf8NoBom $configPath $config
            $state.managed_artifacts.deepseek_catalog = [pscustomobject]@{
                relative_path = 'api-switcher/deepseek-models.json'
                owner = 'codex-api-switcher-v2'
                source_sha256 = Get-V2Sha256 (Get-DeepSeekModelCatalogSourcePath)
            }
        }
    }
    Write-TestUtf8NoBom (Join-Path $CodexHome 'api-switcher-state.json') (ConvertTo-CodexSwitcherStateJson $state)
}

function Invoke-V2TargetTransition {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][ValidateSet('Codex','LanYi','DeepSeek')][string]$Mode
    )
    switch ($Mode) {
        'Codex' { return Set-CodexLoginMode -CodexHome $CodexHome -SkipExternalPreflight }
        'LanYi' { return Set-LanYiMode -CodexHome $CodexHome -SkipExternalPreflight }
        'DeepSeek' { return Set-DeepSeekMode -CodexHome $CodexHome -SkipExternalPreflight }
    }
}

function Assert-V2UniqueManagedTomlKeysAndTables([string]$ConfigPath) {
    $lines = @(Get-Content -Encoding UTF8 -LiteralPath $ConfigPath)
    $topLevel = [Collections.Generic.List[string]]::new()
    foreach ($line in $lines) {
        if (Get-CodexTomlTableHeader -Line $line) { break }
        $topLevel.Add($line)
    }
    foreach ($name in @('model','model_provider','model_catalog_json')) {
        $count = @($topLevel | Where-Object { $_ -match ('^\s*' + [regex]::Escape($name) + '\s*=') }).Count
        Assert-V2 ($count -le 1) "duplicate top-level $name keys"
    }
    foreach ($table in @('model_providers.lanyi','model_providers.deepseek')) {
        $count = Get-V2ManagedTomlTableCount -ConfigPath $ConfigPath -TablePath $table
        Assert-V2 ($count -le 1) "duplicate provider table $table"
    }
}

function Get-V2ManagedTomlTableCount([string]$ConfigPath, [string]$TablePath) {
    $lines = @(Get-Content -Encoding UTF8 -LiteralPath $ConfigPath)
    return @($lines | ForEach-Object { Get-CodexTomlTableHeader -Line $_ } | Where-Object { $_ -and $_.Kind -eq 'Table' -and $_.Path -eq $TablePath }).Count
}

function Get-V2MarkedTextSpan {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][string]$StartMarker,
        [Parameter(Mandatory = $true)][string]$EndMarker
    )
    $start = $Text.IndexOf($StartMarker, [StringComparison]::Ordinal)
    Assert-V2 ($start -ge 0) "missing multiline fixture start marker: $StartMarker"
    $end = $Text.IndexOf($EndMarker, $start, [StringComparison]::Ordinal)
    Assert-V2 ($end -ge 0) "missing multiline fixture end marker: $EndMarker"
    $end += $EndMarker.Length
    if ($Text.Substring($end).StartsWith("`r`n", [StringComparison]::Ordinal)) { $end += 2 }
    elseif ($end -lt $Text.Length -and $Text[$end] -eq "`n") { $end++ }
    else { throw "ASSERT: multiline fixture end marker has no line ending: $EndMarker" }
    return $Text.Substring($start, $end - $start)
}

function Join-V2LinesWithEndings {
    param(
        [Parameter(Mandatory = $true)][string[]]$Lines,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string[]]$Endings
    )
    Assert-V2Equal @($Lines).Count @($Endings).Count 'line-ending fixture count mismatch'
    $builder = [Text.StringBuilder]::new()
    for ($index = 0; $index -lt $Lines.Count; $index++) {
        [void]$builder.Append($Lines[$index])
        [void]$builder.Append($Endings[$index])
    }
    return $builder.ToString()
}

function Insert-V2TextBeforeFirstTomlTable {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][string]$Insertion,
        [Parameter(Mandatory = $true)][string]$Newline
    )
    $match = [regex]::Match($Text, '(?m)^[ \t]*\[')
    if ($match.Success) { return $Text.Insert($match.Index, $Insertion) }
    $prefix = if ($Text.Length -gt 0 -and -not ($Text.EndsWith("`n") -or $Text.EndsWith("`r"))) { $Newline } else { '' }
    return $Text + $prefix + $Insertion
}

function Assert-V2MultilineTomlKindSurvivesEveryProviderTransition {
    param([Parameter(Mandatory = $true)][ValidateSet('Basic','Literal')][string]$Kind)
    $newline = "`r`n"
    $assignmentStart = "# multiline-$($Kind.ToLowerInvariant())-assignment-start"
    $assignmentEnd = "# multiline-$($Kind.ToLowerInvariant())-assignment-end"
    $headerStart = "# multiline-$($Kind.ToLowerInvariant())-header-start"
    $headerEnd = "# multiline-$($Kind.ToLowerInvariant())-header-end"

    if ($Kind -eq 'Basic') {
        $assignmentLines = @(
            $assignmentStart,
            'basic_assignment = """opening basic content with \"quoted\" text and \\backslash',
            'escaped basic delimiter \""" remains inside the string',
            'model = "embedded-basic-model"',
            'model_provider = "embedded-basic-provider"',
            'model_catalog_json = "embedded-basic-catalog.json"',
            'closing basic assignment content""" # outside basic comment contains """',
            'same_line_basic = """model_provider = embedded-same-line"""',
            'after_basic_close = "kept"',
            $assignmentEnd
        )
        $headerLines = @(
            $headerStart,
            'basic_header = """opening basic header content with \\path and \"quote\"',
            'model = "embedded-basic-header-model"',
            'model_provider = "embedded-basic-header-provider"',
            'model_catalog_json = "embedded-basic-header-catalog.json"',
            '[table]',
            '[model_providers.lanyi]',
            '[model_providers.deepseek]',
            'closing basic header content""" # outside basic header comment contains """',
            '# outside comment contains """ but does not reopen a string',
            $headerEnd
        )
    }
    else {
        $assignmentLines = @(
            $assignmentStart,
            "literal_assignment = '''opening literal content with # text and `"quotes`"",
            'model = "embedded-literal-model"',
            'model_provider = "embedded-literal-provider"',
            'model_catalog_json = "embedded-literal-catalog.json"',
            "closing literal assignment content''' # outside literal comment contains '''",
            "same_line_literal = '''model_provider = embedded-same-line'''",
            'after_literal_close = "kept"',
            $assignmentEnd
        )
        $headerLines = @(
            $headerStart,
            "literal_header = '''opening literal header content with # text and `"quotes`"",
            'model = "embedded-literal-header-model"',
            'model_provider = "embedded-literal-header-provider"',
            'model_catalog_json = "embedded-literal-header-catalog.json"',
            '[table]',
            '[model_providers.lanyi]',
            '[model_providers.deepseek]',
            "closing literal header content''' # outside literal header comment contains '''",
            "# outside comment contains ''' but does not reopen a string",
            $headerEnd
        )
    }

    foreach ($source in @('Codex','LanYi','DeepSeek')) {
        foreach ($target in @('LanYi','DeepSeek','Codex')) {
            $testHome = New-V2TestHome "model = `"o4-mini`"$newline"
            try {
                Initialize-V2TransitionSource -CodexHome $testHome -Mode $source
                $configPath = Join-Path $testHome 'config.toml'
                $base = [IO.File]::ReadAllText($configPath, [Text.UTF8Encoding]::new($false, $true))
                $insertion = [string]::Join($newline, @($assignmentLines) + @($headerLines)) + $newline
                $config = Insert-V2TextBeforeFirstTomlTable -Text $base -Insertion $insertion -Newline $newline
                Write-TestUtf8NoBom $configPath $config
                $before = [IO.File]::ReadAllText($configPath, [Text.UTF8Encoding]::new($false, $true))
                $assignmentBefore = Get-V2MarkedTextSpan -Text $before -StartMarker $assignmentStart -EndMarker $assignmentEnd
                $headerBefore = Get-V2MarkedTextSpan -Text $before -StartMarker $headerStart -EndMarker $headerEnd

                Invoke-V2TargetTransition -CodexHome $testHome -Mode $target | Out-Null

                $after = [IO.File]::ReadAllText($configPath, [Text.UTF8Encoding]::new($false, $true))
                $headerAfter = Get-V2MarkedTextSpan -Text $after -StartMarker $headerStart -EndMarker $headerEnd
                Assert-V2Equal $headerBefore $headerAfter "$source->$target changed $Kind multiline header-looking content or its line endings"
                $assignmentAfter = Get-V2MarkedTextSpan -Text $after -StartMarker $assignmentStart -EndMarker $assignmentEnd
                Assert-V2Equal $assignmentBefore $assignmentAfter "$source->$target changed $Kind multiline assignment-looking content or its line endings"
            }
            finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
        }
    }
}

function Test-MultilineBasicStringsSurviveEveryProviderTransition {
    Assert-V2MultilineTomlKindSurvivesEveryProviderTransition -Kind Basic
}

function Test-MultilineLiteralStringsSurviveEveryProviderTransition {
    Assert-V2MultilineTomlKindSurvivesEveryProviderTransition -Kind Literal
}

function Test-MultilineManagedValuesAreReplacedAsWholeSpans {
    foreach ($kind in @('Basic','Literal')) {
        $delimiter = if ($kind -eq 'Basic') { '"""' } else { "'''" }
        foreach ($target in @('LanYi','DeepSeek','Codex')) {
            $marker = "obsolete-$($kind.ToLowerInvariant())-$($target.ToLowerInvariant())"
            $configLines = @(
                "model = $delimiter$marker-model",
                "continued-model$delimiter",
                "model_provider = $delimiter$marker-provider",
                "continued-provider$delimiter",
                "model_catalog_json = $delimiter$marker-catalog",
                "continued-catalog$delimiter",
                '[fixture_table]',
                'enabled = true'
            )
            $testHome = New-V2TestHome ([string]::Join("`r`n", $configLines) + "`r`n")
            try {
                Invoke-V2TargetTransition -CodexHome $testHome -Mode $target | Out-Null

                $configPath = Join-Path $testHome 'config.toml'
                $after = [IO.File]::ReadAllText($configPath, [Text.UTF8Encoding]::new($false, $true))
                Assert-V2 (-not $after.Contains($marker)) "$target retained an obsolete $kind multiline managed value"
                Assert-V2 (-not $after.Contains('continued-model')) "$target retained the $kind model continuation"
                Assert-V2 (-not $after.Contains('continued-provider')) "$target retained the $kind provider continuation"
                Assert-V2 (-not $after.Contains('continued-catalog')) "$target retained the $kind catalog continuation"
                Assert-CodexTomlFile -Path $configPath

                $status = Get-CodexApiSwitcherStatus -CodexHome $testHome
                $expectedProvider = if ($target -eq 'Codex') { $null } else { $target.ToLowerInvariant() }
                Assert-V2Equal $expectedProvider $status.ModelProvider "$target provider mismatch after replacing $kind multiline managed values"
                if ($target -eq 'DeepSeek') {
                    Assert-V2Equal 'deepseek-v4-flash' $status.Model "$target model mismatch after replacing $kind multiline managed values"
                    Assert-V2 ($null -ne $status.ModelCatalogJson) "$target catalog missing after replacing $kind multiline managed values"
                }
                else {
                    Assert-V2 ($null -ne $status.Model) "$target model missing after replacing $kind multiline managed values"
                    Assert-V2Equal $null $status.ModelCatalogJson "$target catalog remained after replacing $kind multiline managed values"
                }
            }
            finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
        }
    }
}

function Test-MultilineSpansPreserveOriginalLineEndings {
    $lines = @(
        'model = "o4-mini"',
        '# line-ending-span-start',
        'unrelated = """opening',
        'model = "embedded-model"',
        '[model_providers.deepseek]',
        'closing"""',
        'after_close = "kept"',
        '# line-ending-span-end',
        '[fixture_table]',
        'enabled = true'
    )
    $styles = @(
        [pscustomobject]@{ Name='LF'; Endings=@("`n","`n","`n","`n","`n","`n","`n","`n","`n","`n"); HasFinal=$true },
        [pscustomobject]@{ Name='Mixed'; Endings=@("`r`n","`n","`r`n","`n","`n","`r`n","`n","`r`n","`n","`r`n"); HasFinal=$true },
        [pscustomobject]@{ Name='NoFinal'; Endings=@("`r`n","`r`n","`r`n","`r`n","`r`n","`r`n","`r`n","`r`n","`r`n",''); HasFinal=$false }
    )
    foreach ($style in $styles) {
        foreach ($target in @('LanYi','DeepSeek','Codex')) {
            $config = Join-V2LinesWithEndings -Lines $lines -Endings $style.Endings
            $testHome = New-V2TestHome $config
            try {
                $configPath = Join-Path $testHome 'config.toml'
                $before = [IO.File]::ReadAllText($configPath, [Text.UTF8Encoding]::new($false, $true))
                $spanBefore = Get-V2MarkedTextSpan -Text $before -StartMarker '# line-ending-span-start' -EndMarker '# line-ending-span-end'
                $bytesBefore = [Convert]::ToBase64String([Text.UTF8Encoding]::new($false).GetBytes($spanBefore))

                Invoke-V2TargetTransition -CodexHome $testHome -Mode $target | Out-Null

                $after = [IO.File]::ReadAllText($configPath, [Text.UTF8Encoding]::new($false, $true))
                $spanAfter = Get-V2MarkedTextSpan -Text $after -StartMarker '# line-ending-span-start' -EndMarker '# line-ending-span-end'
                $bytesAfter = [Convert]::ToBase64String([Text.UTF8Encoding]::new($false).GetBytes($spanAfter))
                Assert-V2Equal $bytesBefore $bytesAfter "$target changed $($style.Name) multiline span bytes"
                $hasFinal = $after.EndsWith("`n") -or $after.EndsWith("`r")
                Assert-V2Equal $style.HasFinal $hasFinal "$target changed $($style.Name) final-newline presence"
            }
            finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
        }
    }
}

function Test-FullNinePairTransitionMatrixAndSameModeRules {
    $expected = @{
        Codex = @{ Model='o4-mini'; Provider=$null; Catalog=$null }
        LanYi = @{ Model='o4-mini'; Provider='lanyi'; Catalog=$null }
        DeepSeek = @{ Model='deepseek-v4-flash'; Provider='deepseek'; Catalog='api-switcher/deepseek-models.json' }
    }
    $sameModeBranches = [ordered]@{}
    foreach ($source in @('Codex','LanYi','DeepSeek')) {
        foreach ($target in @('Codex','LanYi','DeepSeek')) {
            $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
            try {
                Initialize-V2TransitionSource -CodexHome $testHome -Mode $source
                $generic = Join-Path $testHome 'models.json'
                Write-TestUtf8NoBom $generic ('{"owner":"user","pair":"' + $source + '-to-' + $target + '"}')
                $genericBefore = Get-TestBytes $generic
                $backupCountBefore = Get-V2BackupCount $testHome

                $result = Invoke-V2TargetTransition -CodexHome $testHome -Mode $target
                $status = Get-CodexApiSwitcherStatus -CodexHome $testHome
                Assert-V2Equal $expected[$target].Model $status.Model "$source->$target model mismatch"
                Assert-V2Equal $expected[$target].Provider $status.ModelProvider "$source->$target provider mismatch"
                if ($null -eq $expected[$target].Catalog) {
                    Assert-V2Equal $null $status.ModelCatalogJson "$source->$target catalog should be absent"
                }
                else {
                    $expectedCatalog = [IO.Path]::GetFullPath((Join-Path $testHome $expected[$target].Catalog)).Replace('\','/')
                    Assert-V2Equal $expectedCatalog $status.ModelCatalogJson "$source->$target catalog mismatch"
                }
                Assert-V2Equal $genericBefore (Get-TestBytes $generic) "$source->$target changed generic models.json"

                $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $testHome 'api-switcher-state.json') | ConvertFrom-Json
                Assert-V2Equal 2 $state.schema_version "$source->$target state schema mismatch"
                Assert-V2Equal 'o4-mini' $state.last_models.subscription "$source->$target subscription memory mismatch"
                Assert-V2Equal 'o4-mini' $state.last_models.non_deepseek "$source->$target non-DeepSeek memory mismatch"
                $parsedOperation = [guid]::Empty
                $hasValidOperationId = $state.last_completed_operation_id -is [string] -and [guid]::TryParse($state.last_completed_operation_id, [ref]$parsedOperation) -and $parsedOperation -ne [guid]::Empty
                if ($target -eq 'DeepSeek') {
                    Assert-V2Equal 'api-switcher/deepseek-models.json' $state.managed_artifacts.deepseek_catalog.relative_path "$source->$target ownership path mismatch"
                    Assert-V2Equal 'codex-api-switcher-v2' $state.managed_artifacts.deepseek_catalog.owner "$source->$target ownership marker mismatch"
                }
                else { Assert-V2 ($null -eq $state.managed_artifacts.deepseek_catalog) "$source->$target retained managed catalog ownership" }

                Assert-V2UniqueManagedTomlKeysAndTables -ConfigPath (Join-Path $testHome 'config.toml')
                $expectedLanYiTables = if ($source -eq 'LanYi' -or $target -eq 'LanYi') { 1 } else { 0 }
                $expectedDeepSeekTables = if ($source -eq 'DeepSeek' -or $target -eq 'DeepSeek') { 1 } else { 0 }
                Assert-V2Equal $expectedLanYiTables (Get-V2ManagedTomlTableCount -ConfigPath (Join-Path $testHome 'config.toml') -TablePath 'model_providers.lanyi') "$source->$target LanYi provider-table retention mismatch"
                Assert-V2Equal $expectedDeepSeekTables (Get-V2ManagedTomlTableCount -ConfigPath (Join-Path $testHome 'config.toml') -TablePath 'model_providers.deepseek') "$source->$target DeepSeek provider-table retention mismatch"
                if ($source -eq $target) {
                    $changedProperty = $result.PSObject.Properties['Changed']
                    $reportedNoChange = $null -ne $changedProperty -and $result.Changed -eq $false
                    $backupCreated = (Get-V2BackupCount $testHome) -gt $backupCountBefore
                    Assert-V2 ($reportedNoChange -or $backupCreated) "$source->$target neither reported Changed=false nor created a rollback backup"
                    if ($backupCreated) {
                        Assert-V2 $hasValidOperationId "$source->$target normalization state operation ID invalid"
                        $descriptor = Get-LatestCodexApiSwitcherBackup -CodexHome $testHome
                        Assert-V2 ($descriptor -and $descriptor.IsValid) "$source->$target normalization backup is invalid"
                    }
                    $sameModeBranches[$target] = if ($backupCreated) { 'valid-backup' } else { 'Changed=false' }
                }
                else { Assert-V2 $hasValidOperationId "$source->$target state operation ID invalid" }
            }
            finally { Remove-Item -LiteralPath $testHome -Recurse -Force }
        }
    }
    Write-Host ('INFO same-mode acceptance branches: ' + (($sameModeBranches.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
}

function Test-GeneratedArtifactsAreNoBomAndSecretsStayAbsent {
    $secretNames = @('LANYI_API_KEY','DEEPSEEK_API_KEY','OPENAI_API_KEY')
    $oldValues = @{}
    $secrets = @{}
    foreach ($name in $secretNames) {
        $oldValues[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        $secrets[$name] = 'fixture-' + $name.ToLowerInvariant() + '-' + [guid]::NewGuid().ToString('N')
        [Environment]::SetEnvironmentVariable($name, $secrets[$name], 'Process')
    }
    try {
        foreach ($target in @('Codex','LanYi','DeepSeek')) {
            $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
            try {
                Write-TestUtf8NoBom (Join-Path $testHome 'auth.json') ((@{ auth_mode='chatgpt'; OPENAI_API_KEY=$secrets.OPENAI_API_KEY } | ConvertTo-Json -Compress))
                $transitionCode = @"
`$ErrorActionPreference = 'Stop'
`$OutputEncoding = [Text.UTF8Encoding]::new(`$false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false)
. (Join-Path `$env:V2_REPO_ROOT 'codex-api-switcher.ps1')
switch (`$env:V2_TARGET_MODE) {
    'Codex' { Set-CodexLoginMode -CodexHome `$env:CODEX_HOME -SkipExternalPreflight | Out-Null }
    'LanYi' { Set-LanYiMode -CodexHome `$env:CODEX_HOME -SkipExternalPreflight | Out-Null }
    'DeepSeek' { Set-DeepSeekMode -CodexHome `$env:CODEX_HOME -SkipExternalPreflight | Out-Null }
    default { throw 'Unsupported fixture target mode.' }
}
Write-Output ('ROUTE_MUTATION_OK_' + `$env:V2_TARGET_MODE.ToUpperInvariant())
"@
                $childEnvironment = @{
                    CODEX_API_SWITCHER_TEST_MODE = '1'
                    CODEX_HOME = $testHome
                    V2_REPO_ROOT = $repoRoot
                    V2_TARGET_MODE = $target
                    LANYI_API_KEY = $secrets.LANYI_API_KEY
                    DEEPSEEK_API_KEY = $secrets.DEEPSEEK_API_KEY
                    OPENAI_API_KEY = $secrets.OPENAI_API_KEY
                }
                $transitionProbe = Invoke-V2FreshPowerShellProbe -Code $transitionCode -Environment $childEnvironment -UseScriptFile

                $recordCode = @"
`$ErrorActionPreference = 'Stop'
`$OutputEncoding = [Text.UTF8Encoding]::new(`$false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false)
. (Join-Path `$env:V2_REPO_ROOT 'codex-api-switcher.ps1')
`$operationId = [guid]::NewGuid().ToString()
`$modeName = `$env:V2_TARGET_MODE.ToLowerInvariant()
`$backup = New-CodexApiSwitcherBackup -CodexHome `$env:CODEX_HOME -OperationId `$operationId -SourceMode `$modeName -TargetMode `$modeName
Write-CodexApiSwitcherTransactionJournal -CodexHome `$env:CODEX_HOME -OperationId `$operationId -OperationName 'captured mutation acceptance' -Status prepared -BackupPath `$backup -SourceMode `$modeName -TargetMode `$modeName -Mutations @()
Write-Output ('RECORD_MUTATION_OK_' + `$env:V2_TARGET_MODE.ToUpperInvariant())
"@
                $recordProbe = Invoke-V2FreshPowerShellProbe -Code $recordCode -Environment $childEnvironment -UseScriptFile
                $probes = @($transitionProbe, $recordProbe)

                foreach ($secret in $secrets.Values) {
                    foreach ($text in @($probes | ForEach-Object { $_.StdOut; $_.StdErr })) { Assert-V2 ($text -notmatch [regex]::Escape($secret)) "$target mutation stdout/stderr disclosed a fixture secret" }
                }
                Assert-V2Equal 0 $transitionProbe.ExitCode "$target captured route mutation failed"
                Assert-V2Equal 0 $recordProbe.ExitCode "$target captured backup/journal mutation failed"
                Assert-V2 ($transitionProbe.StdOut -match ('(?m)^ROUTE_MUTATION_OK_' + $target.ToUpperInvariant() + '\s*$')) "$target captured route mutation did not complete"
                Assert-V2 ($recordProbe.StdOut -match ('(?m)^RECORD_MUTATION_OK_' + $target.ToUpperInvariant() + '\s*$')) "$target captured backup/journal mutation did not complete"

                $generatedPaths = @(Get-ChildItem -LiteralPath $testHome -Recurse -File | Where-Object { $_.Extension -in @('.json','.toml') } | ForEach-Object { $_.FullName })
                Assert-V2 ($generatedPaths.Count -gt 0) "$target route generated no JSON/TOML artifacts"
                foreach ($path in @($generatedPaths | Select-Object -Unique)) { Assert-V2Utf8NoBom $path }

                $secretScanPaths = @(
                    (Join-Path $testHome 'api-switcher-state.json'),
                    (Join-Path $testHome 'api-switcher/transaction-journal.json')
                ) + @(Get-ChildItem -LiteralPath (Join-Path $testHome 'backups/api-switcher') -Recurse -Filter 'backup-manifest.json' -File | ForEach-Object { $_.FullName })
                $scanTexts = @($probes | ForEach-Object { $_.StdOut; $_.StdErr }) + @($secretScanPaths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | ForEach-Object { [IO.File]::ReadAllText($_, [Text.UTF8Encoding]::new($false, $true)) })
                foreach ($secret in $secrets.Values) {
                    foreach ($text in $scanTexts) { Assert-V2 ($text -notmatch [regex]::Escape($secret)) "$target fixture secret appeared in state, journal, manifest, stdout, or stderr" }
                }
            }
            finally { if (Test-Path -LiteralPath $testHome) { Remove-Item -LiteralPath $testHome -Recurse -Force } }
        }
    }
    finally {
        foreach ($name in $secretNames) { [Environment]::SetEnvironmentVariable($name, $oldValues[$name], 'Process') }
    }
}

function Test-LatestBackupStopsAtFirstValidNewestCandidate {
    $testHome = New-V2TestHome "model = `"o4-mini`"`r`n"
    $originalDescriptor = (Get-Command Get-CodexApiSwitcherBackupDescriptor -CommandType Function).ScriptBlock
    try {
        $validNewest = New-CodexApiSwitcherBackup -CodexHome $testHome -SourceMode codex -TargetMode lanyi
        $root = Split-Path -Parent $validNewest
        Copy-Item -LiteralPath $validNewest -Destination (Join-Path $root '00000000-older-valid') -Recurse
        foreach ($index in 1..30) {
            $name = 'zzzzzzzz-invalid-{0:D2}' -f $index
            New-Item -ItemType Directory -Path (Join-Path $root $name) | Out-Null
        }
        $script:V2DescriptorCallCount = 0
        $script:V2OriginalDescriptor = $originalDescriptor
        Set-Item -LiteralPath Function:\Get-CodexApiSwitcherBackupDescriptor -Value {
            param([string]$BackupPath, [string]$CodexHome)
            $script:V2DescriptorCallCount++
            & $script:V2OriginalDescriptor @PSBoundParameters
        }
        $selected = Get-LatestCodexApiSwitcherBackup -CodexHome $testHome
        Assert-V2Equal $validNewest $selected.Path 'latest backup did not select the first valid newest candidate'
        Assert-V2Equal 31 $script:V2DescriptorCallCount 'latest backup validated candidates older than the first valid newest candidate'
    }
    finally {
        Set-Item -LiteralPath Function:\Get-CodexApiSwitcherBackupDescriptor -Value $originalDescriptor
        Remove-Variable -Name V2DescriptorCallCount,V2OriginalDescriptor -Scope Script -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $testHome -Recurse -Force
    }
}

$tests = @(
    'Test-EqualityAssertionFailureRedactsOperands',
    'Test-FreshPowerShellProbeTimeoutRedactsCapturedStreams',
    'Test-PathChainAcceptsAlternateCaseCodexHomeEquality',
    'Test-PathChainRejectsLexicalPrefixConfusion',
    'Test-BackupCreatorRejectsEmptyOperationIdBeforeArtifacts',
    'Test-BackupCreatorRejectsNonGuidOperationIdBeforeArtifacts',
    'Test-BackupCreatorGeneratesOperationIdWhenBlankOrOmitted',
    'Test-BackupFaultHookIgnoredOutsideTestMode',
    'Test-ReplacementCountFaultHookIgnoredOutsideTestMode',
    'Test-ReplacementFaultHookIgnoredOutsideTestMode',
    'Test-BackupInterruptionLeavesDurableIncompleteManifest',
    'Test-DescriptorRejectsNonNumericSchemaAndLatestSkipsIt',
    'Test-DescriptorRejectsStringCompleteAndInvalidV2Metadata',
    'Test-V2RestoreDirectoryConflictAbortsBeforeManagedMutation',
    'Test-ExplicitRestoreHardKillRecoversPreRestoreSafetyBackup',
    'Test-ExplicitV1RestoreHardKillRecoversGenericModelSafety',
    'Test-AutomaticLatestRestoreSkipsV1ForV2AndLegacy',
    'Test-TypedMutationAndManifestV2',
    'Test-V2RestoreExactPresenceAndPreservesGenericModels',
    'Test-ExplicitV1AndLegacyRestoreCompatibility',
    'Test-V2NestedCatalogContainmentAndHashValidation',
    'Test-TomlHeaderScannerCases',
    'Test-StateV2FallbackAndUnsupportedSchema',
    'Test-StateV2SerializationExcludesUnexpectedData',
    'Test-SubscriptionPreflightUsesExitCodeAndRestoresEnvironment',
    'Test-DeepSeekCatalogPreflightUsesIsolatedTemporaryHome',
    'Test-ExternalPreflightsAbortBeforeBackup',
    'Test-SkipExternalPreflightRejectedOutsideTestMode',
    'Test-ExternalPreflightsRejectNonNativeCommandsBeforeBackup',
    'Test-GenericModelsSurviveAllTransitions',
    'Test-ManagedCatalogDeletionRequiresOwnershipAndHash',
    'Test-ManagedCatalogUsesPackagedBytesAndDeletesWhenOwned',
    'Test-ManagedOwnershipRejectsBlankPackagedHash',
    'Test-V2RollbackPreservesGenericModels',
    'Test-V2RollbackRestoresDedicatedCatalogAfterDedicatedMutation',
    'Test-V2RollbackRestoresDedicatedCatalogAfterDedicatedDeletion',
    'Test-QuotedTomlHeadersRemainTables',
    'Test-SemanticQuotedManagedTomlIdentityAvoidsDuplicates',
    'Test-ManagedTableIdentityDoesNotFlattenUnknownDottedSegment',
    'Test-MalformedTomlHeaderAbortsBeforeBackup',
    'Test-V1StateMigratesToV2',
    'Test-PreparedJournalRestoresExactBackup',
    'Test-AllPreparedPartialStatesRecover',
    'Test-CommittedJournalReconcilesWithoutRollback',
    'Test-InvalidJournalsBlockWithoutMutation',
    'Test-StatusOnlyReportsRecoveryWithoutWrites',
    'Test-PublicStatusOnlyIsWriteFreeAcrossCodexHomeAndControlledTemp',
    'Test-ModeSafeMutationOrderAndCrashRecovery',
    'Test-HardKillBeforeJournalCleansAllowlistedStageResidue',
    'Test-MutationStartupRecoversPreparedJournal',
    'Test-ModeEntryRecoversBeforeSourcePreflight',
    'Test-PreparedRecoveryPrecedesEveryTargetPreflight',
    'Test-ProviderModeEntriesPassStableSourceSnapshot',
    'Test-CoreModuleOwnsDomainAndRestrictsProductionExports',
    'Test-TransactionOwnsBoundedOrchestrationWithoutCoreReverseEdges',
    'Test-EveryTransactionMutationEntrypointRecoversBeforeOwnPreflight',
    'Test-CoreImplementationRequiresModuleOrProcessTestContext',
    'Test-ProductionDotSourceEntryReturnsWithoutSideEffects',
    'Test-StaleSourceSnapshotRejectsSourceModeMismatch',
    'Test-StaleSourceSnapshotRejectsPresenceMismatch',
    'Test-StaleSourceSnapshotRejectsHashMismatch',
    'Test-JournalWriteRejectsApiSwitcherParentJunction',
    'Test-BackupCreationRejectsBackupsAncestorJunction',
    'Test-ManagedCatalogRejectsCodexHomeJunctionAncestor',
    'Test-PreflightCleanupRevalidatesAncestorChainBeforeRecursiveDelete',
    'Test-MultilineBasicStringsSurviveEveryProviderTransition',
    'Test-MultilineLiteralStringsSurviveEveryProviderTransition',
    'Test-MultilineManagedValuesAreReplacedAsWholeSpans',
    'Test-MultilineSpansPreserveOriginalLineEndings',
    'Test-FullNinePairTransitionMatrixAndSameModeRules',
    'Test-GeneratedArtifactsAreNoBomAndSecretsStayAbsent',
    'Test-LatestBackupStopsAtFirstValidNewestCandidate'
)

$requestedTests = @()
if (-not [string]::IsNullOrWhiteSpace($env:CODEX_API_SWITCHER_V2_TESTS)) {
    $requestedTests = @($env:CODEX_API_SWITCHER_V2_TESTS.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $unknownTests = @($requestedTests | Where-Object { $_ -notin $tests })
    if ($unknownTests.Count -gt 0) { throw "Unknown focused V2 tests: $($unknownTests -join ', ')" }
    $tests = @($requestedTests)
}

$failures = @()
foreach ($test in $tests) {
    try {
        & $test
        Write-Host "PASS $test"
    }
    catch {
        $failures += "${test}: $($_.Exception.Message)"
        Write-Host "FAIL ${test}: $($_.Exception.Message)"
    }
}
if ($failures.Count -gt 0) {
    throw "V2 RED failures ($($failures.Count)/$($tests.Count)):`n$($failures -join "`n")"
}
Write-Host "All $($tests.Count) V2 tests passed."
