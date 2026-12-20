# Parse and exercise the public owner parser on any PowerShell 7.2+ host.
# Windows-only tests remain in windows-tests.ps1; this suite opens no terminals.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$entry = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../merc.ps1'))
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($entry, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors.Message -join [Environment]::NewLine) }
$count = 1
$runtime = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })

function Invoke-Case([string[]] $Arguments, [string] $Expected, [int] $ExitCode) {
    $start = [Diagnostics.ProcessStartInfo]::new($runtime)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', $entry) + $Arguments) {
        $start.ArgumentList.Add($argument)
    }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) { $process.Kill(); throw 'Own parser-test process exceeded deadline' }
        $output = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne $ExitCode -or $output -notmatch $Expected) {
            throw "Unexpected parser result (exit $($process.ExitCode)): $output"
        }
    } finally { $process.Dispose() }
    $script:count++
}
Invoke-Case @('help') '--owner' 0
Invoke-Case @('--owner', 'alpha', 'help') '--owner' 0
Invoke-Case @('--owner') 'owner' 1
Invoke-Case @('--owner', 'alpha', '--owner', 'beta', 'list') 'owner' 1
foreach ($invalid in @('', '../alpha', 'a/b', '-alpha', 'two words', 'a;echo', ('a' * 65))) {
    Invoke-Case @('--owner', $invalid, 'list') 'owner' 1
}

# Execute the real namespace-selection block with fixture inputs, before any OS boundary.
$source = [IO.File]::ReadAllText($entry)
$startText = '    $stateDirectories = @($state)'
$endText = '    if ($isLaunch -and $commandMarkerCount -eq 1) {'
$start = $source.IndexOf($startText, [StringComparison]::Ordinal)
$end = $source.IndexOf($endText, $start, [StringComparison]::Ordinal)
if ($start -lt 0 -or $end -le $start) { throw 'Cannot locate namespace selection block' }
$selection = [scriptblock]::Create($source.Substring($start, $end - $start))
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('merc-selection-' + [guid]::NewGuid().ToString('N'))
foreach ($id in @($null, 'alpha', 'ALPHA', 'con', 'nul', 'alpha.')) {
    $state = $fixtureRoot
    $owner = $id
    . $selection
    $expected = if ($null -eq $id) { $fixtureRoot } else {
        Join-Path (Join-Path $fixtureRoot 'owners') ('owner-' + $id.ToLowerInvariant() + '.state')
    }
    if ($state -cne $expected) { throw "Wrong selected state: $state" }
    if ($null -eq $id) {
        if ($stateDirectories.Count -ne 1) { throw 'Unscoped selection changed legacy directories' }
    } elseif ($stateDirectories.Count -ne 3 -or $stateDirectories[-1] -cne $expected) {
        throw 'Owner namespace did not include private root, owners directory and scoped leaf'
    }
    if ([IO.Directory]::Exists($fixtureRoot)) { throw 'Namespace selection created state' }
    $count++
}
Write-Output "$count PowerShell parse/owner cases passed; native Windows ACL/console lifecycle not exercised."
