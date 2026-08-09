$implementationPath = Join-Path $PSScriptRoot 'CodexApiSwitcher.Core.Implementation.ps1'
. $implementationPath

$publicCommands = @(
    'Get-CodexApiSwitcherStatus',
    'Show-Status',
    'Set-LanYiMode',
    'Set-DeepSeekMode',
    'Set-CodexLoginMode',
    'New-CodexApiSwitcherBackup',
    'Restore-CodexApiSwitcherBackup',
    'Restore-LatestCodexApiSwitcherBackup',
    'Set-LanYiApiKeyEnvironment',
    'Set-DeepSeekApiKeyEnvironment'
)
Export-ModuleMember -Function $publicCommands
