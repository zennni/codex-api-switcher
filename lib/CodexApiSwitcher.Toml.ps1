function Read-CodexTomlQuotedKeyToken {
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][int]$Start)
    if ($Start -ge $Text.Length -or $Text[$Start] -notin @("'", '"')) { return $null }
    $quote = $Text[$Start]
    $builder = [Text.StringBuilder]::new()
    $index = $Start + 1
    while ($index -lt $Text.Length) {
        $ch = $Text[$index]
        if ($ch -eq $quote) {
            return [pscustomobject]@{ Value=$builder.ToString(); Next=$index + 1 }
        }
        if ([int]$ch -lt 0x20 -or [int]$ch -eq 0x7f) { return $null }
        if ($quote -eq "'" -or $ch -ne '\') {
            [void]$builder.Append($ch)
            $index++
            continue
        }
        $index++
        if ($index -ge $Text.Length) { return $null }
        $escape = $Text[$index]
        $simple = @{
            '"'='"'; '\'='\'; 'b'=[char]8; 't'=[char]9; 'n'=[char]10;
            'f'=[char]12; 'r'=[char]13
        }
        if ($simple.ContainsKey([string]$escape)) {
            [void]$builder.Append($simple[[string]$escape])
            $index++
            continue
        }
        if ($escape -notin @('u','U')) { return $null }
        $digits = if ($escape -eq 'u') { 4 } else { 8 }
        if ($index + $digits -ge $Text.Length) { return $null }
        $hex = $Text.Substring($index + 1, $digits)
        if ($hex -notmatch ('^[0-9a-fA-F]{' + $digits + '}$')) { return $null }
        try { $codePoint = [Convert]::ToInt32($hex, 16) } catch { return $null }
        if ($codePoint -gt 0x10ffff -or ($codePoint -ge 0xd800 -and $codePoint -le 0xdfff)) { return $null }
        [void]$builder.Append([char]::ConvertFromUtf32($codePoint))
        $index += $digits + 1
    }
    return $null
}

function ConvertFrom-CodexTomlKeyPath {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $segments = [Collections.Generic.List[string]]::new()
    $index = 0
    while ($true) {
        while ($index -lt $Text.Length -and [char]::IsWhiteSpace($Text[$index])) { $index++ }
        if ($index -ge $Text.Length) { return $null }
        if ($Text[$index] -in @("'", '"')) {
            $token = Read-CodexTomlQuotedKeyToken -Text $Text -Start $index
            if (-not $token) { return $null }
            $segments.Add([string]$token.Value)
            $index = [int]$token.Next
        }
        else {
            $start = $index
            while ($index -lt $Text.Length -and $Text[$index] -match '[A-Za-z0-9_-]') { $index++ }
            if ($index -eq $start) { return $null }
            $segments.Add($Text.Substring($start, $index - $start))
        }
        while ($index -lt $Text.Length -and [char]::IsWhiteSpace($Text[$index])) { $index++ }
        if ($index -eq $Text.Length) { break }
        if ($Text[$index] -ne '.') { return $null }
        $index++
    }
    if ($segments.Count -eq 0) { return $null }
    return [pscustomobject]@{ Segments=$segments.ToArray(); SemanticPath=($segments.ToArray() -join '.') }
}

function Get-CodexTomlTableHeader {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)
    $trimmed = $Line.TrimStart()
    if (-not $trimmed.StartsWith('[')) { return $null }
    $isArray = $trimmed.StartsWith('[[')
    $openCount = if ($isArray) { 2 } else { 1 }
    $i = $openCount; $quote = [char]0; $escaped = $false; $closeAt = -1
    while ($i -lt $trimmed.Length) {
        $ch = $trimmed[$i]
        if ($quote -ne [char]0) {
            if ($quote -eq '"' -and $escaped) { $escaped = $false; $i++; continue }
            if ($quote -eq '"' -and $ch -eq '\') { $escaped = $true; $i++; continue }
            if ($ch -eq $quote) { $quote = [char]0 }
            $i++; continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $quote = $ch; $i++; continue }
        if ($ch -eq ']') {
            if ($isArray -and ($i + 1 -ge $trimmed.Length -or $trimmed[$i + 1] -ne ']')) { return $null }
            $closeAt = $i; $suffixAt = $i + $openCount; break
        }
        $i++
    }
    if ($quote -ne [char]0 -or $closeAt -lt 0) { return $null }
    $suffix = $trimmed.Substring($suffixAt).TrimStart()
    if ($suffix.Length -gt 0 -and -not $suffix.StartsWith('#')) { return $null }
    $path = $trimmed.Substring($openCount, $closeAt - $openCount).Trim()
    if (-not $path) { return $null }
    $parsedPath = ConvertFrom-CodexTomlKeyPath -Text $path
    if (-not $parsedPath) { return $null }
    [pscustomobject]@{
        Kind = if ($isArray) { 'ArrayTable' } else { 'Table' }
        Path = $path
        SemanticPath = $parsedPath.SemanticPath
        Segments = $parsedPath.Segments
        Original = $Line
    }
}

function Get-CodexTomlTopLevelAssignment {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)
    $quote = [char]0; $escaped = $false
    for ($index = 0; $index -lt $Line.Length; $index++) {
        $ch = $Line[$index]
        if ($quote -ne [char]0) {
            if ($quote -eq '"' -and $escaped) { $escaped = $false; continue }
            if ($quote -eq '"' -and $ch -eq '\') { $escaped = $true; continue }
            if ($ch -eq $quote) { $quote = [char]0 }
            continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $quote = $ch; continue }
        if ($ch -eq '#') { return $null }
        if ($ch -ne '=') { continue }
        $parsedPath = ConvertFrom-CodexTomlKeyPath -Text $Line.Substring(0, $index).Trim()
        if (-not $parsedPath) { return $null }
        return [pscustomobject]@{ Segments=$parsedPath.Segments; SemanticPath=$parsedPath.SemanticPath; ValueText=$Line.Substring($index + 1).TrimStart() }
    }
    return $null
}

function Test-CodexTomlTopLevelName {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Line, [Parameter(Mandatory)][string]$Name)
    $assignment = Get-CodexTomlTopLevelAssignment -Line $Line
    return $null -ne $assignment -and @($assignment.Segments).Count -eq 1 -and $assignment.Segments[0] -ceq $Name
}

function Test-CodexTomlLineStartsOutsideMultilineString {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Line,
        [Parameter(Mandatory)][psobject]$State
    )
    $startsOutside = $null -eq $State.MultilineString
    $multiline = $State.MultilineString
    $singleLineQuote = [char]0
    $escaped = $false
    $index = 0
    while ($index -lt $Line.Length) {
        $ch = $Line[$index]
        if ($multiline -eq 'Basic') {
            if ($escaped) { $escaped = $false; $index++; continue }
            if ($ch -eq '\') { $escaped = $true; $index++; continue }
            if ($ch -eq '"' -and $index + 2 -lt $Line.Length -and $Line.Substring($index, 3) -ceq '"""') {
                $multiline = $null
                $index += 3
                continue
            }
            $index++
            continue
        }
        if ($multiline -eq 'Literal') {
            if ($ch -eq "'" -and $index + 2 -lt $Line.Length -and $Line.Substring($index, 3) -ceq "'''") {
                $multiline = $null
                $index += 3
                continue
            }
            $index++
            continue
        }
        if ($singleLineQuote -eq '"') {
            if ($escaped) { $escaped = $false; $index++; continue }
            if ($ch -eq '\') { $escaped = $true; $index++; continue }
            if ($ch -eq '"') { $singleLineQuote = [char]0 }
            $index++
            continue
        }
        if ($singleLineQuote -eq "'") {
            if ($ch -eq "'") { $singleLineQuote = [char]0 }
            $index++
            continue
        }
        if ($ch -eq '#') { break }
        if ($ch -eq '"') {
            if ($index + 2 -lt $Line.Length -and $Line.Substring($index, 3) -ceq '"""') {
                $multiline = 'Basic'
                $index += 3
                continue
            }
            $singleLineQuote = '"'
            $index++
            continue
        }
        if ($ch -eq "'") {
            if ($index + 2 -lt $Line.Length -and $Line.Substring($index, 3) -ceq "'''") {
                $multiline = 'Literal'
                $index += 3
                continue
            }
            $singleLineQuote = "'"
            $index++
            continue
        }
        $index++
    }
    $State.MultilineString = $multiline
    return $startsOutside
}

function Get-CodexTomlTopLevelValue {
    param([string[]]$Lines, [string]$Name)
    $lexicalState = [pscustomobject]@{ MultilineString = $null }
    foreach ($line in $Lines) {
        $lineStartsOutside = Test-CodexTomlLineStartsOutsideMultilineString -Line $line -State $lexicalState
        if (-not $lineStartsOutside) { continue }
        if (Get-CodexTomlTableHeader -Line $line) { break }
        if (-not (Test-CodexTomlTopLevelName -Line $line -Name $Name)) { continue }
        $assignment = Get-CodexTomlTopLevelAssignment -Line $line
        if ($assignment.ValueText -match '^[''"]([^''"]*)[''"]\s*(?:#.*)?$') { return $Matches[1] }
    }
    return $null
}

function Set-CodexTomlTopLevelValue {
    param([string[]]$Lines, [string]$Name, [string]$Value)
    $result = [Collections.Generic.List[string]]::new(); $inside = $false; $inserted = $false
    $lexicalState = [pscustomobject]@{ MultilineString = $null }
    $droppingManagedMultiline = $false
    foreach ($line in $Lines) {
        $lineStartsOutside = Test-CodexTomlLineStartsOutsideMultilineString -Line $line -State $lexicalState
        if ($droppingManagedMultiline) {
            if ($null -eq $lexicalState.MultilineString) { $droppingManagedMultiline = $false }
            continue
        }
        $header = if (-not $inside -and $lineStartsOutside) { Get-CodexTomlTableHeader -Line $line } else { $null }
        if ($header) {
            if (-not $inserted) { $result.Add("$Name = $Value"); $inserted = $true }
            $inside = $true
        }
        if (-not $inside -and $lineStartsOutside -and (Test-CodexTomlTopLevelName -Line $line -Name $Name)) {
            if ($null -ne $lexicalState.MultilineString) { $droppingManagedMultiline = $true }
            continue
        }
        $result.Add($line)
    }
    if (-not $inserted) { $result.Add("$Name = $Value") }
    return $result.ToArray()
}

function Remove-CodexTomlTopLevelValue {
    param([string[]]$Lines, [string]$Name)
    $result = [Collections.Generic.List[string]]::new(); $inside = $false
    $lexicalState = [pscustomobject]@{ MultilineString = $null }
    $droppingManagedMultiline = $false
    foreach ($line in $Lines) {
        $lineStartsOutside = Test-CodexTomlLineStartsOutsideMultilineString -Line $line -State $lexicalState
        if ($droppingManagedMultiline) {
            if ($null -eq $lexicalState.MultilineString) { $droppingManagedMultiline = $false }
            continue
        }
        if (-not $inside -and $lineStartsOutside -and (Get-CodexTomlTableHeader -Line $line)) { $inside = $true }
        if (-not $inside -and $lineStartsOutside -and (Test-CodexTomlTopLevelName -Line $line -Name $Name)) {
            if ($null -ne $lexicalState.MultilineString) { $droppingManagedMultiline = $true }
            continue
        }
        $result.Add($line)
    }
    return $result.ToArray()
}

function Test-CodexTomlKeyPathSegmentsEqual {
    param([string[]]$Left, [string[]]$Right)
    $leftSegments = @($Left)
    $rightSegments = @($Right)
    if ($leftSegments.Count -ne $rightSegments.Count) { return $false }
    for ($index = 0; $index -lt $leftSegments.Count; $index++) {
        if ($leftSegments[$index] -cne $rightSegments[$index]) { return $false }
    }
    return $true
}

function Remove-CodexTomlExactTable {
    param([string[]]$Lines, [string]$ExactPath)
    $expectedPath = ConvertFrom-CodexTomlKeyPath -Text $ExactPath
    if (-not $expectedPath) { throw "Invalid exact TOML table path: $ExactPath" }
    $result = [Collections.Generic.List[string]]::new(); $dropping = $false
    $lexicalState = [pscustomobject]@{ MultilineString = $null }
    foreach ($line in $Lines) {
        $lineStartsOutside = Test-CodexTomlLineStartsOutsideMultilineString -Line $line -State $lexicalState
        $header = if ($lineStartsOutside) { Get-CodexTomlTableHeader -Line $line } else { $null }
        if ($header) {
            if ($dropping) { $dropping = $false }
            if ($header.Kind -eq 'Table' -and (Test-CodexTomlKeyPathSegmentsEqual -Left $header.Segments -Right $expectedPath.Segments)) { $dropping = $true; continue }
        }
        if (-not $dropping) { $result.Add($line) }
    }
    return $result.ToArray()
}

function Get-CodexTomlPython {
    foreach ($candidate in @(
        [pscustomobject]@{ Name = 'py'; Prefix = @('-3') },
        [pscustomobject]@{ Name = 'python3'; Prefix = @() },
        [pscustomobject]@{ Name = 'python'; Prefix = @() }
    )) {
        $command = Get-Command $candidate.Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $command) { continue }
        & $command.Source @($candidate.Prefix) -c 'import tomllib' 2>$null
        if ($LASTEXITCODE -eq 0) { return [pscustomobject]@{ Executable = $command.Source; Prefix = @($candidate.Prefix) } }
    }
    throw 'Python 3.11+ with tomllib is required to validate config.toml.'
}

function Invoke-CodexTomlSemanticRead {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)
    $allowed = @('model', 'model_provider', 'model_catalog_json')
    if ($Name -notin $allowed) { throw "TOML semantic reads only allow routing keys: $($allowed -join ', ')." }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Missing TOML file: $Path" }
    $pythonCode = 'import base64,json,sys,tomllib;path=base64.b64decode(sys.argv[1]).decode(''utf-8'');raw=open(path,''rb'').read();raw=raw[3:] if raw.startswith(b''\xef\xbb\xbf'') else raw;data=tomllib.loads(raw.decode(''utf-8''));name=sys.argv[2];print(json.dumps({''exists'':name in data,''value'':data.get(name)}))'
    $python = Get-CodexTomlPython
    $encodedPath = [Convert]::ToBase64String([Text.UTF8Encoding]::new($false).GetBytes([IO.Path]::GetFullPath($Path)))
    $arguments = @($python.Prefix) + @('-c', $pythonCode, $encodedPath, $Name)
    $oldPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $python.Executable @arguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $oldPreference }
    if ($exitCode -ne 0) { throw "Invalid TOML at $Path." }
    try { return (($output -join "`n") | ConvertFrom-Json -ErrorAction Stop) }
    catch { throw "TOML semantic validation returned invalid JSON for $Path." }
}

function Get-CodexTomlSemanticTopLevelValue {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)
    $parsed = Invoke-CodexTomlSemanticRead -Path $Path -Name $Name
    if (-not [bool]$parsed.exists) { return $null }
    return $parsed.value
}

function Assert-CodexTomlFile {
    param([Parameter(Mandatory)][string]$Path, [hashtable]$ExpectedTopLevel = @{})
    $allowed = @('model', 'model_provider', 'model_catalog_json')
    foreach ($name in $ExpectedTopLevel.Keys) {
        if ($name -notin $allowed) { throw "TOML semantic reads only allow routing keys: $($allowed -join ', ')." }
    }
    if ($ExpectedTopLevel.Count -eq 0) {
        Invoke-CodexTomlSemanticRead -Path $Path -Name 'model' | Out-Null
        return
    }
    foreach ($name in $ExpectedTopLevel.Keys) {
        $actual = Get-CodexTomlSemanticTopLevelValue -Path $Path -Name $name
        if ($actual -ne $ExpectedTopLevel[$name]) { throw "TOML top-level '$name' mismatch at $Path." }
    }
}
