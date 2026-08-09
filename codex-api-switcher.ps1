param(
    [switch]$StatusOnly
)

# CODEX_API_SWITCHER_CANONICAL_V2
$ErrorActionPreference = 'Stop'
$coreModulePath = Join-Path $PSScriptRoot 'lib/CodexApiSwitcher.Core.psm1'
$coreImplementationPath = Join-Path $PSScriptRoot 'lib/CodexApiSwitcher.Core.Implementation.ps1'
$isDirectInvocation = $MyInvocation.InvocationName -ne '.'
Remove-Module -Name 'CodexApiSwitcher.Core' -Force -ErrorAction SilentlyContinue
if (-not $isDirectInvocation -and $env:CODEX_API_SWITCHER_TEST_MODE -eq '1') {
    . $coreImplementationPath
    $script:CodexApiSwitcherCoreModule = $null
    $script:CodexApiSwitcherDefaultHome = Get-DefaultCodexHome
}
else {
    $script:CodexApiSwitcherCoreModule = Import-Module -Name $coreModulePath -Force -Global -PassThru -DisableNameChecking
    $script:CodexApiSwitcherDefaultHome = & $script:CodexApiSwitcherCoreModule { Get-DefaultCodexHome }
}

if ($isDirectInvocation) {
function Convert-SecureStringToPlainText {
    param([Security.SecureString]$SecureString)
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function Read-ApiKeyInput {
    param([string]$Name)
    Write-Host "Copy the complete $Name to the clipboard, then press Enter. Type T for hidden manual input."
    $method = Read-Host 'Input method [Enter=clipboard/T=hidden typing]'
    if ([string]::IsNullOrWhiteSpace($method) -or $method -match '^(c|clipboard)$') {
        $clipboard = [string](Get-Clipboard -Raw -ErrorAction Stop)
        if ([string]::IsNullOrWhiteSpace($clipboard)) { throw "Clipboard does not contain a non-empty $Name." }
        return [PSCustomObject]@{ Value = $clipboard.Trim(); FromClipboard = $true }
    }
    if ($method -notmatch '^(t|type)$') { throw 'Unknown input method. Press Enter for clipboard or type T.' }
    $secure = Read-Host "Enter $Name" -AsSecureString
    return [PSCustomObject]@{ Value = (Convert-SecureStringToPlainText $secure); FromClipboard = $false }
}

function Read-AndSetApiKey {
    param([ValidateSet('LANYI_API_KEY', 'DEEPSEEK_API_KEY')][string]$Name)
    $inputValue = $null
    $plain = $null
    try {
        $inputValue = Read-ApiKeyInput -Name $Name
        $plain = [string]$inputValue.Value
        if ($Name -eq 'LANYI_API_KEY') { Set-LanYiApiKeyEnvironment -ApiKey $plain -Scope User }
        else { Set-DeepSeekApiKeyEnvironment -ApiKey $plain -Scope User }
        if ($inputValue.FromClipboard) {
            $current = [string](Get-Clipboard -Raw -ErrorAction SilentlyContinue)
            if ($current -ceq $plain) { Set-Clipboard -Value '' }
            $current = $null
        }
        Write-Host "$Name saved to the user environment. Restart Codex and new terminals to pick it up."
    }
    finally {
        if ($inputValue) { $inputValue.Value = $null }
        $plain = $null
        $inputValue = $null
    }
}

function Read-AndSetLanYiApiKey { Read-AndSetApiKey -Name 'LANYI_API_KEY' }
function Read-AndSetDeepSeekApiKey { Read-AndSetApiKey -Name 'DEEPSEEK_API_KEY' }

function Start-CodexApiSwitcher {
    param([string]$CodexHome = $script:CodexApiSwitcherDefaultHome)
    & $script:CodexApiSwitcherCoreModule {
        param([string]$StartupCodexHome)
        $startupLock = $null
        try {
            $startupLock = Enter-CodexApiSwitcherLock -CodexHome $StartupCodexHome
            Recover-CodexApiSwitcherTransactionInternal -CodexHome $StartupCodexHome | Out-Null
        }
        finally { if ($startupLock) { Exit-CodexApiSwitcherLock -Lock $startupLock } }
    } $CodexHome

    while ($true) {
        Write-Host ''
        Write-Host 'Codex API Switcher'
        Write-Host '1. View current status'
        Write-Host '2. Switch to LanYi API mode'
        Write-Host '3. Switch to Codex login/default mode'
        Write-Host '4. Set LANYI_API_KEY in user environment'
        Write-Host '5. Restore latest backup'
        Write-Host '6. Switch to DeepSeek API mode'
        Write-Host '7. Set DEEPSEEK_API_KEY in user environment'
        Write-Host '0. Exit'
        $choice = Read-Host 'Choose'
        try {
            switch ($choice) {
                '1' { Show-Status -CodexHome $CodexHome | ForEach-Object { Write-Host $_ } }
                '2' { Set-LanYiMode -CodexHome $CodexHome | Out-Null; Write-Host 'Switched to LanYi API mode. Restart Codex.' }
                '3' { Set-CodexLoginMode -CodexHome $CodexHome | Out-Null; Write-Host 'Switched to Codex subscription/default mode. Restart Codex.' }
                '4' { Read-AndSetLanYiApiKey }
                '5' { $restored = Restore-LatestCodexApiSwitcherBackup -CodexHome $CodexHome; Write-Host "Restored valid backup: $restored"; Write-Host 'Restart Codex.' }
                '6' { Set-DeepSeekMode -CodexHome $CodexHome | Out-Null; Write-Host 'Switched to DeepSeek API mode (deepseek-v4-flash). Restart Codex.' }
                '7' { Read-AndSetDeepSeekApiKey }
                '0' { return }
                default { Write-Host "Unknown choice: $choice" }
            }
        }
        catch { Write-Host "Error: $($_.Exception.Message)" }
    }
}

if ($StatusOnly) { Show-Status | ForEach-Object { Write-Host $_ } }
elseif ($env:CODEX_API_SWITCHER_TEST_MODE -ne '1') { Start-CodexApiSwitcher }
}
