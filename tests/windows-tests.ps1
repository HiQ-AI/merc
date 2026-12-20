# Dependency-free argument and --check tests. Never launch a real Claude CLI.
# All child processes receive a restricted PATH with an optional canary launcher.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($args.Count -gt 1 -or ($args.Count -eq 1 -and $args[0] -cne '--check')) {
    throw 'Usage: pwsh -NoProfile -File tests/windows-tests.ps1 [--check]'
}
$Check = $args.Count -eq 1
$EntryPoint = Join-Path $PSScriptRoot '../merc.ps1'
if (-not $IsWindows -or $PSVersionTable.PSVersion -lt [version] '7.2') {
    throw 'These tests require Windows and PowerShell 7.2 or later.'
}
$EntryPoint = [IO.Path]::GetFullPath($EntryPoint)
if (-not (Test-Path -LiteralPath $EntryPoint -PathType Leaf)) {
    throw "Windows entry point does not exist: $EntryPoint"
}
$root = Split-Path $PSScriptRoot -Parent
$entryHash = (Get-FileHash -LiteralPath $EntryPoint -Algorithm SHA256).Hash
$pwsh = (Get-Process -Id $PID).Path
$compiler = Join-Path $env:SystemRoot 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
    throw "The Windows .NET Framework compiler is required for the canary: $compiler"
}
if ($Check) {
    $tokens = $null
    $errors = $null
    [void] [Management.Automation.Language.Parser]::ParseFile($EntryPoint, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) { throw ($errors.Message -join [Environment]::NewLine) }
    Write-Output 'PASS: Windows entry point exists and parses; no fixtures or processes created.'
    exit 0
}

$runDirectory = Join-Path $root ('docs/tmp/windows-tests-' + [guid]::NewGuid().ToString('N'))
$bin = Join-Path $runDirectory 'bin'
$cmdBin = Join-Path $runDirectory 'cmd-bin'
$ps1Bin = Join-Path $runDirectory 'ps1-bin'
$project = Join-Path $runDirectory 'project'
$literalDirectory = Join-Path $runDirectory 'literal[1]'
$spaceDirectory = Join-Path $runDirectory 'space directory'
$quotedDirectory = Join-Path $runDirectory "quote'dir"
$metaDirectory = Join-Path $runDirectory 'literal;$()&`dir'
$unicodeDirectory = Join-Path $runDirectory ([string] [char] 0x4e2d + [char] 0x6587)
$configDirectory = Join-Path $runDirectory 'claude-config'
$resumeId = '01234567-89ab-4cde-8fab-0123456789ab'
$missingResumeId = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'
foreach ($directory in @($bin, $cmdBin, $ps1Bin, $project, $literalDirectory, $spaceDirectory, $quotedDirectory, $metaDirectory, $unicodeDirectory, $configDirectory)) {
    [void] [IO.Directory]::CreateDirectory($directory)
}
# Only fixture transcripts are discoverable in child processes; preflight must not parse them.
foreach ($directory in @($project, $literalDirectory, $spaceDirectory, $quotedDirectory, $metaDirectory, $unicodeDirectory)) {
    $projectKey = [regex]::Replace($directory, '[^A-Za-z0-9]', '-')
    $transcriptDirectory = Join-Path $configDirectory ('projects/' + $projectKey)
    [void] [IO.Directory]::CreateDirectory($transcriptDirectory)
    [IO.File]::WriteAllText((Join-Path $transcriptDirectory ($resumeId + '.jsonl')), "fixture; not parsed by preflight`n")
}
function Get-FixtureConfigManifest {
    return (@(Get-ChildItem -LiteralPath $configDirectory -File -Recurse | Sort-Object FullName | ForEach-Object {
        [pscustomobject] @{ Path = [IO.Path]::GetRelativePath($configDirectory, $_.FullName); Hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
    }) | ConvertTo-Json -Compress)
}
$configManifest = Get-FixtureConfigManifest
$noTranscriptDirectory = Join-Path $runDirectory 'no-transcript-project'
[void] [IO.Directory]::CreateDirectory($noTranscriptDirectory)
$fileDirectory = Join-Path $runDirectory 'not-a-directory.txt'
[IO.File]::WriteAllText($fileDirectory, 'fixture')
$canaries = @($bin, $cmdBin, $ps1Bin) | ForEach-Object { Join-Path $_ 'launcher-invoked.txt' }
$canarySource = Join-Path $runDirectory 'Canary.cs'
[IO.File]::WriteAllText($canarySource, @'
using System.IO;
using System.Reflection;
internal static class Canary {
    public static int Main(string[] args) {
        File.WriteAllText(Path.Combine(Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location),
            "launcher-invoked.txt"), "unexpected-launch");
        return 73;
    }
}
'@)
$compilerOutput = & $compiler /nologo /target:exe ("/out:" + (Join-Path $bin 'claude.exe')) $canarySource 2>&1
if ($LASTEXITCODE -ne 0) { throw "Cannot compile native-executable canary: $compilerOutput" }
[IO.File]::WriteAllText((Join-Path $cmdBin 'claude.cmd'), @'
@echo off
> "%~dp0launcher-invoked.txt" echo unexpected-launch
exit /b 73
'@)
[IO.File]::WriteAllText((Join-Path $ps1Bin 'claude.ps1'), @'
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'launcher-invoked.txt'), 'unexpected-launch')
exit 73
'@)
$driver = Join-Path $runDirectory 'invoke-case.ps1'
[IO.File]::WriteAllText($driver, @'
param([string] $CaseFile)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$case = Get-Content -LiteralPath $CaseFile -Raw | ConvertFrom-Json
$arguments = [string[]] $case.Arguments
& $case.EntryPoint @arguments
exit $LASTEXITCODE
'@)
$copyOnlyRoot = Join-Path $runDirectory 'copy-only'
[IO.Directory]::CreateDirectory($copyOnlyRoot) | Out-Null
$copyOnlyEntry = Join-Path $copyOnlyRoot 'merc.ps1'
Copy-Item -LiteralPath $EntryPoint -Destination $copyOnlyEntry
$semicolonCopyRoot = Join-Path $runDirectory 'copy;only'
[IO.Directory]::CreateDirectory($semicolonCopyRoot) | Out-Null
$semicolonCopyEntry = Join-Path $semicolonCopyRoot 'merc.ps1'
Copy-Item -LiteralPath $EntryPoint -Destination $semicolonCopyEntry
$missingTerminal = Join-Path $runDirectory 'missing-terminal.exe'
$relativeTerminal = '.\relative-terminal.exe'
Copy-Item -LiteralPath (Join-Path $bin 'claude.exe') -Destination (Join-Path $project 'relative-terminal.exe')
$canaries += Join-Path $project 'launcher-invoked.txt'
$terminalCmd = Join-Path $cmdBin 'claude.cmd'
$terminalExe = Join-Path $bin 'terminal.EXE'
Copy-Item -LiteralPath (Join-Path $bin 'claude.exe') -Destination $terminalExe
$spaceTerminal = Join-Path $spaceDirectory 'terminal.exe'
Copy-Item -LiteralPath (Join-Path $bin 'claude.exe') -Destination $spaceTerminal
$canaries += Join-Path $spaceDirectory 'launcher-invoked.txt'
$semicolonTerminal = Join-Path $bin 'terminal;literal.exe'
Copy-Item -LiteralPath (Join-Path $bin 'claude.exe') -Destination $semicolonTerminal
$readmePath = Join-Path $runDirectory 'README.md'
[IO.File]::WriteAllText($readmePath, 'Ordinary file; not an internal bootstrap.')
$ordinaryBootstrap = Join-Path $project 'bootstrap.json'
[IO.File]::WriteAllText($ordinaryBootstrap, '{}')
$missingInternalBootstrap = Join-Path $runDirectory ('internal/state/startup-' + [guid]::NewGuid().ToString('N') + '/bootstrap.json')

$cases = [Collections.Generic.List[object]]::new()
function Add-Case {
    param(
        [string] $Id,
        [string[]] $Arguments,
        [int] $ExpectedExit = 1,
        [string] $Diagnostic = '',
        [switch] $NoLauncher,
        [switch] $RelativeState,
        [ValidateSet('exe', 'cmd', 'ps1')]
        [string] $Launcher = 'exe',
        [string] $StateSuffix = '',
        [string] $EntryPointOverride = '',
        [AllowEmptyString()][string] $ConfigRoot = $configDirectory,
        [string] $ProjectDirectoryName = ''
    )
    $cases.Add([pscustomobject] @{
        Id = $Id
        Arguments = $Arguments
        ExpectedExit = $ExpectedExit
        Diagnostic = $Diagnostic
        NoLauncher = $NoLauncher.IsPresent
        RelativeState = $RelativeState.IsPresent
        Launcher = $Launcher
        StateSuffix = $StateSuffix
        EntryPointOverride = $EntryPointOverride
        ConfigRoot = $ConfigRoot
        ProjectDirectoryName = $ProjectDirectoryName
    })
}

Add-Case 'usage-empty' @() 2
Add-Case 'usage-unknown' @('not-a-command') 2
Add-Case 'help' @('help') 0
Add-Case 'help-long' @('--help') 0
Add-Case 'help-short' @('-h') 0
Add-Case 'open-missing-name' @('open')
Add-Case 'resume-missing-name' @('resume') 1 'resume.*name'
Add-Case 'resume-no-record-no-uuid' @('resume', 'not-owned') 1 'session.*record|UUID'
Add-Case 'check-resume-no-record-no-uuid' @('--check', 'resume', 'not-owned') 1 'session.*record|UUID'
Add-Case 'resume-no-record-with-directory' @('resume', 'not-owned', $project) 1 'session.*record|UUID'
Add-Case 'resume-uuid-without-transcript' @('resume', 'test', $missingResumeId, $project) 1 'transcript'
Add-Case 'check-resume-uuid-without-transcript' @('--check', 'resume', 'test', $missingResumeId, $project) 1 'transcript'
Add-Case 'resume-invalid-directory' @('resume', 'test', $resumeId, (Join-Path $runDirectory 'missing')) 1 'director'
Add-Case 'resume-file-directory' @('resume', 'test', $resumeId, $fileDirectory) 1 'director'
Add-Case 'resume-empty-directory' @('resume', 'test', $resumeId, '') 1 'director'
Add-Case 'resume-missing-separator' @('resume', 'test', $resumeId, $project, '--model', 'opus') 1 'must follow --'
Add-Case 'resume-extra-positionals' @('resume', 'test', $resumeId, $project, 'extra') 1 'must follow --'
Add-Case 'resume-argv-nul' @('resume', 'test', $resumeId, $project, '--', ('left' + [char]0 + 'right')) 1 'NUL'
Add-Case 'clear-missing-name' @('clear')
Add-Case 'clear-extra' @('clear', 'test', 'extra')
Add-Case 'close-missing-name' @('close')
Add-Case 'close-extra' @('close', 'test', 'extra')
Add-Case 'compact-missing-name' @('compact')
Add-Case 'compact-extra' @('compact', 'test', 'one', 'two')
Add-Case 'list-extra' @('list', 'extra')
Add-Case 'open-missing-separator' @('open', 'test', $project, '--model', 'opus')
Add-Case 'option-after-command' @('open', 'test', '--check')
Add-Case 'check-option-duplicate' @('--check', '--check', 'list') 1 'duplicate'
Add-Case 'state-option-missing-value' @('--state-dir') 1 'state-dir'
Add-Case 'state-option-duplicate' @('--state-dir', $project, 'list') 1 'state-dir'

Add-Case 'terminal-path-missing-value' @('--terminal-path') 1 'terminal-path.*value'
Add-Case 'terminal-arg-missing-value' @('--terminal-arg') 1 'terminal-arg.*value'
Add-Case 'terminal-path-duplicate' @('--terminal-path', $terminalExe, '--terminal-path', $terminalExe, '--check', 'open', 'test', $project) 1 'duplicate'
foreach ($invalidTerminal in @(
    @('empty', ''), @('relative', $relativeTerminal), @('missing', $missingTerminal),
    @('directory', $project), @('cmd', $terminalCmd), @('ps1', (Join-Path $ps1Bin 'claude.ps1'))
)) {
    Add-Case ('terminal-path-' + $invalidTerminal[0]) @('--terminal-path', $invalidTerminal[1], '--check', 'open', 'test', $project) 1 'terminal path.*absolute.*\.exe'
}
foreach ($control in @((0..31) + 127)) {
    $pathWithControl = $terminalExe + [char]$control
    Add-Case ('terminal-path-control-{0:d3}' -f $control) @('--terminal-path', $pathWithControl, '--check', 'open', 'test', $project) 1 'terminal path'
}
foreach ($action in @('list', 'clear', 'compact', 'close')) {
    $target = if ($action -eq 'list') { @($action) } else { @($action, 'not-owned') }
    Add-Case ('terminal-path-non-open-' + $action) (@('--terminal-path', $terminalExe) + $target) 1 'terminal options.*only.*open'
    Add-Case ('terminal-arg-non-open-' + $action) (@('--terminal-arg', '{command}') + $target) 1 'terminal options.*only.*open'
}
Add-Case 'terminal-argv-nul' @('--terminal-path', $terminalExe, '--terminal-arg', ('left' + [char]0 + 'right'), '--check', 'open', 'test', $project) 1 'terminal arguments.*NUL'
Add-Case 'terminal-marker-embedded' @('--terminal-path', $terminalExe, '--terminal-arg', 'prefix{command}', '--check', 'open', 'test', $project) 1 'complete terminal argument'
Add-Case 'terminal-marker-suffix' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}suffix', '--check', 'open', 'test', $project) 1 'complete terminal argument'
Add-Case 'terminal-marker-embedded-twice' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}{command}', '--check', 'open', 'test', $project) 1 'complete terminal argument'
Add-Case 'terminal-marker-repeated' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--terminal-arg', '{command}', '--check', 'open', 'test', $project) 1 'at most once'
Add-Case 'check-terminal-explicit-host' @('--terminal-path', $terminalExe, '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-wrapper-marker' @('--terminal-path', $terminalExe, '--terminal-arg', 'new-window', '--terminal-arg', '{command}', '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-space-path' @('--terminal-path', $spaceTerminal, '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-default-host-arg' @('--terminal-arg', '-NoLogo', '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-empty-arg' @('--terminal-path', $terminalExe, '--terminal-arg', '', '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-literal-check-arg' @('--terminal-path', $terminalExe, '--terminal-arg', '--check', '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-quoted-args' @('--terminal-path', $terminalExe, '--terminal-arg', '"quoted value"', '--terminal-arg', "single'quote", '--terminal-arg', 'C:\trailing\', '--terminal-arg', 'literal;$()&|>`%!*?[0]', '--check', 'open', 'test', $project) 0
foreach ($control in @(9, 10, 13, 27, 127)) {
    Add-Case ('check-terminal-control-arg-{0:d3}' -f $control) @('--terminal-path', $terminalExe, '--terminal-arg', ('left' + [char]$control + 'right'), '--check', 'open', 'test', $project) 0
}

Add-Case 'terminal-wrapper-semicolon-arg' @('--terminal-path', $terminalExe, '--terminal-arg', 'literal;argument', '--terminal-arg', '{command}', '--check', 'open', 'test', $project) 1 'wrapper.*semicolons'
Add-Case 'terminal-wrapper-semicolon-state' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--check', 'open', 'test', $project) 1 'wrapper.*semicolons' -StateSuffix ';literal'
Add-Case 'terminal-wrapper-semicolon-path' @('--terminal-path', $semicolonTerminal, '--terminal-arg', '{command}', '--check', 'open', 'test', $project) 1 'wrapper.*semicolons'
Add-Case 'terminal-wrapper-semicolon-self' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--check', 'open', 'test', $project) 1 'wrapper.*semicolons' -EntryPointOverride $semicolonCopyEntry
Add-Case 'check-terminal-direct-semicolon-state' @('--terminal-path', $terminalExe, '--check', 'open', 'test', $project) 0 -StateSuffix ';literal'
Add-Case 'check-terminal-direct-semicolon-arg' @('--terminal-path', $terminalExe, '--terminal-arg', 'literal;argument', '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-direct-semicolon-path' @('--terminal-path', $semicolonTerminal, '--check', 'open', 'test', $project) 0
Add-Case 'check-terminal-direct-semicolon-self' @('--check', 'open', 'test', $project) 0 -EntryPointOverride $semicolonCopyEntry
Add-Case 'check-terminal-wrapper-semicolon-claude-argv' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--check', 'open', 'test', $project, '--', 'literal;argument') 0

Add-Case 'internal-leading-missing-path' @('--internal-host') 1 'exactly one bootstrap'
Add-Case 'internal-leading-extra-path' @('--internal-host', $readmePath, $readmePath) 1 'exactly one bootstrap'
Add-Case 'internal-leading-relative-path' @('--internal-host', 'relative/bootstrap.json') 1 'internal bootstrap'
Add-Case 'internal-leading-readme-path' @('--internal-host', $readmePath) 1 'internal bootstrap'
Add-Case 'internal-leading-ordinary-bootstrap' @('--internal-host', $ordinaryBootstrap) 1 'internal startup'
Add-Case 'internal-leading-missing-bootstrap' @('--internal-host', $missingInternalBootstrap) 1 'internal startup'
Add-Case 'internal-leading-control-path' @('--internal-host', ($ordinaryBootstrap + [char]1)) 1 'internal bootstrap'
Add-Case 'internal-leading-extra-check' @('--internal-host', $readmePath, '--check') 1 'exactly one bootstrap'
Add-Case 'check-internal-global-rejected' @('--check', '--internal-host', $readmePath) 2 'Usage|internal'
Add-Case 'check-internal-claude-literal' @('--check', 'open', 'test', $project, '--', '--internal-host', $readmePath) 0
Add-Case 'check-copy-only-entry' @('--check', 'open', 'test', $project) 0 -EntryPointOverride $copyOnlyEntry
Add-Case 'check-copy-only-wrapper' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--check', 'open', 'test', $project) 0 -EntryPointOverride $copyOnlyEntry

Add-Case 'check-resume-explicit-uuid' @('--check', 'resume', 'test', $resumeId, $project) 0
Add-Case 'check-resume-uppercase-uuid' @('--check', 'resume', 'test', $resumeId.ToUpperInvariant(), $project) 0
Add-Case 'check-resume-default-directory' @('--check', 'resume', 'test', $resumeId) 0
Add-Case 'check-resume-relative-directory' @('--check', 'resume', 'test', $resumeId, '.') 0
Add-Case 'check-resume-allowed-argv' @('--check', 'resume', 'test', $resumeId, $project, '--', '--model', 'opus', '--permission-mode', 'bypassPermissions', '', 'literal;argument', "line1`nline2") 0
Add-Case 'check-resume-internal-claude-literal' @('--check', 'resume', 'test', $resumeId, $project, '--', '--internal-host', $readmePath) 0
Add-Case 'check-resume-terminal-host' @('--terminal-path', $terminalExe, '--terminal-arg', '-NoLogo', '--check', 'resume', 'test', $resumeId, $project) 0
Add-Case 'check-resume-terminal-wrapper' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--check', 'resume', 'test', $resumeId, $project) 0
Add-Case 'resume-terminal-invalid-path' @('--terminal-path', $missingTerminal, '--check', 'resume', 'test', $resumeId, $project) 1 'terminal path'
Add-Case 'resume-terminal-marker-repeated' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--terminal-arg', '{command}', '--check', 'resume', 'test', $resumeId, $project) 1 'at most once'
Add-Case 'resume-terminal-wrapper-semicolon-state' @('--terminal-path', $terminalExe, '--terminal-arg', '{command}', '--check', 'resume', 'test', $resumeId, $project) 1 'wrapper.*semicolons' -StateSuffix ';literal'
Add-Case 'check-resume-copy-only-entry' @('--check', 'resume', 'test', $resumeId, $project) 0 -EntryPointOverride $copyOnlyEntry
Add-Case 'resume-wrong-project-transcript' @('--check', 'resume', 'test', $resumeId, $noTranscriptDirectory) 1 'transcript'
Add-Case 'resume-config-relative-rejected' @('--check', 'resume', 'test', $resumeId, $project) 1 'absolute CLAUDE_CONFIG_DIR' -ConfigRoot '.\claude-config'
Add-Case 'resume-config-empty-rejected' @('--check', 'resume', 'test', $resumeId, $project) 1 'absolute CLAUDE_CONFIG_DIR' -ConfigRoot ''
Add-Case 'resume-config-control-rejected' @('--check', 'resume', 'test', $resumeId, $project) 1 'absolute CLAUDE_CONFIG_DIR' -ConfigRoot ($configDirectory + [char]1)
Add-Case 'resume-project-dir-name-rejected' @('--check', 'resume', 'test', $resumeId, $project) 1 'CLAUDE_CODE_PROJECT_DIR_NAME' -ProjectDirectoryName 'fixture-override'
foreach ($directory in @($literalDirectory, $spaceDirectory, $quotedDirectory, $metaDirectory, $unicodeDirectory)) {
    Add-Case ('check-resume-directory-' + (Split-Path $directory -Leaf)) @('--check', 'resume', 'test', $resumeId, $directory) 0
}

$invalidNames = @(
    '', '-bad', '.bad', '_bad', '../bad', 'a/b', 'a\b', 'a b', 'a:b', 'a*',
    'a?', 'a[0]', 'a$', 'a;', 'a&', 'a"', "a'", ('a' * 65),
    ([string] [char] 0x4e2d), "a`tb", "a`nb", "a`rb", "a`n", "a`r`n", ('a' + [char] 0 + 'b'),
    ('a' + [char] 27 + 'b'), ('a' + [char] 127 + 'b')
)
for ($index = 0; $index -lt $invalidNames.Count; $index++) {
    Add-Case ('name-invalid-{0:d2}' -f $index) @('open', $invalidNames[$index], $project) 1 'name'
    Add-Case ('resume-name-invalid-{0:d2}' -f $index) @('resume', $invalidNames[$index], $resumeId, $project) 1 'name'
}
foreach ($action in @('clear', 'compact', 'close')) {
    Add-Case "name-invalid-$action" @($action, '../bad') 1 'name'
}

# Keep the original macOS cases and add boundary variants of the same rule.
$reserved = @(
    @('-p'), @('--print'), @('--print=true'), @('-phello'), @('-cp'), @('-vphello'),
    @('--bg'), @('--bg=true'), @('--background'), @('--background=true'),
    @('-n', 'other'), @('-nother'), @('-vnother'), @('-cnother'),
    @('--name', 'other'), @('--name=other'),
    @('--permission-mode', 'bypassPermissions', '--name=other'),
    @('--model', 'opus', '--bg'), @('-p=hello'), @('-n=other'), @('-mopus'),
    @('--', '--name=other')
)
for ($index = 0; $index -lt $reserved.Count; $index++) {
    Add-Case ('reserved-{0:d2}' -f $index) (@('open', 'argument-test', $project, '--') + $reserved[$index]) 1 'reserved Claude mode/name argument'
    Add-Case ('resume-reserved-{0:d2}' -f $index) (@('resume', 'argument-test', $resumeId, $project, '--') + $reserved[$index]) 1 'reserved Claude mode/name argument'
}
Add-Case 'reserved-before-directory-lookup' @('open', 'test', (Join-Path $runDirectory 'missing'), '--', '--print') 1 'reserved' -NoLauncher
Add-Case 'reserved-without-explicit-directory' @('open', 'test', '--', '--name=other') 1 'reserved' -NoLauncher

$sessionReserved = @(
    @('--resume'), @('--resume=' + $resumeId), @('--resume='),
    @('--continue'), @('--continue=true'), @('--continue='),
    @('--session-id', $resumeId), @('--session-id=' + $resumeId), @('--session-id='),
    @('--fork-session'), @('--fork-session=true'), @('--fork-session='),
    @('-r'), @('-r' + $resumeId), @('-vr'), @('-r=' + $resumeId),
    @('-c'), @('-vc'), @('-cc'), @('-cr'), @('-rc'), @('-cNP'),
    @('--model', 'opus', '--continue'), @('--', '--resume')
)
foreach ($action in @('open', 'resume')) {
    $positionals = if ($action -eq 'resume') { @($resumeId, $project) } else { @($project) }
    for ($index = 0; $index -lt $sessionReserved.Count; $index++) {
        Add-Case ('session-reserved-{0}-{1:d2}' -f $action, $index) (@($action, 'test') + $positionals + @('--') + $sessionReserved[$index]) 1 'reserved Claude session argument' -NoLauncher
    }
    foreach ($cluster in @('-rcp', '-crn', '-rnp', '-cnother', '-vrp', '-crp')) {
        Add-Case ('reserved-mode-priority-' + $action + '-' + $cluster.TrimStart('-')) (@($action, 'test') + $positionals + @('--', $cluster)) 1 'reserved Claude mode/name argument' -NoLauncher
    }
}

# At the accepted length, validation must reach ownership checks without a session.
Add-Case 'compact-instructions-4096' @('compact', 'not-owned', ('a' * 4096)) 1 'owned|record|exist'
Add-Case 'compact-instructions-4097' @('compact', 'not-owned', ('a' * 4097)) 1 '4096'
Add-Case 'check-compact-instructions-4096' @('--check', 'compact', 'not-owned', ('a' * 4096)) 1 'owned|record|exist'
Add-Case 'check-compact-instructions-4097' @('--check', 'compact', 'not-owned', ('a' * 4097)) 1 '4096'

Add-Case 'directory-empty' @('open', 'test', '') 1 'director'
Add-Case 'directory-missing' @('open', 'test', (Join-Path $runDirectory 'missing')) 1 'director'
Add-Case 'directory-is-file' @('open', 'test', $fileDirectory) 1 'director'
foreach ($control in @((0..31) + 127)) {
    $value = 'before' + [char] $control + 'after'
    Add-Case ('directory-control-{0:d3}' -f $control) @('open', 'test', $value) 1 'control' -NoLauncher
    Add-Case ('resume-directory-control-{0:d3}' -f $control) @('resume', 'test', $resumeId, $value) 1 'control' -NoLauncher
    Add-Case ('compact-control-{0:d3}' -f $control) @('compact', 'test', $value) 1 'control' -NoLauncher
    Add-Case ('state-control-{0:d3}' -f $control) @('list') 1 'control' -NoLauncher -StateSuffix ([string] [char] $control + 'after')
}

foreach ($name in @('a', '0', 'A.b-_09', ('a' * 64), 'CON', 'NUL', 'AUX', 'COM1', 'LPT9', 'name.', 'CON.txt')) {
    Add-Case ('check-name-' + $name) @('--check', 'open', $name, $project) 0
}
Add-Case 'check-default-directory' @('--check', 'open', 'test') 0
Add-Case 'check-default-directory-with-separator' @('--check', 'open', 'test', '--') 0
Add-Case 'check-relative-directory' @('--check', 'open', 'test', '.') 0
Add-Case 'check-relative-state' @('--check', 'open', 'test', $project) 0 -RelativeState
foreach ($pair in @(
    @('spaces', $spaceDirectory), @('literal-brackets', $literalDirectory),
    @('single-quote', $quotedDirectory), @('shell-metacharacters', $metaDirectory), @('unicode', $unicodeDirectory)
)) {
    Add-Case ('check-directory-' + $pair[0]) @('--check', 'open', 'test', $pair[1]) 0
}
$allowed = @(
    @('--permission-mode', 'bypassPermissions', '--model', 'opus'),
    @('--PRINT'), @('--NAME=other'), @('--BG'), @('-P'), @('-N'), @('-CNP'),
    @('--printable'), @('--backgrounded'), @('--names'), @('-C'), @('-R'),
    @('--RESUME'), @('--CONTINUE'), @('--SESSION-ID=literal'), @('--FORK-SESSION'),
    @('--resume-more'), @('--session-id-extra'),
    @(''), @('space value'), @('"quoted"'), @("single'quote"), @('C:\trailing\'),
    @('literal;$()&|>`%!*?[0]'), @(([string] [char] 0x4e2d + [char] 0x6587)),
    @("line1`nline2"), @("tab`tvalue"), @('left' + [char] 127 + 'right')
)
for ($index = 0; $index -lt $allowed.Count; $index++) {
    Add-Case ('check-allowed-argv-{0:d2}' -f $index) (@('--check', 'open', 'test', $project, '--') + $allowed[$index]) 0
}
Add-Case 'check-launcher-missing' @('--check', 'open', 'test', $project) 1 'claude' -NoLauncher
Add-Case 'check-launcher-cmd-rejected' @('--check', 'open', 'test', $project) 1 'native \.exe' -Launcher cmd
Add-Case 'check-launcher-ps1-rejected' @('--check', 'open', 'test', $project) 1 'claude|native \.exe' -Launcher ps1
Add-Case 'check-resume-launcher-missing' @('--check', 'resume', 'test', $resumeId, $project) 1 'claude' -NoLauncher
Add-Case 'check-resume-launcher-cmd-rejected' @('--check', 'resume', 'test', $resumeId, $project) 1 'native \.exe' -Launcher cmd
Add-Case 'check-resume-launcher-ps1-rejected' @('--check', 'resume', 'test', $resumeId, $project) 1 'claude|native \.exe' -Launcher ps1
Add-Case 'argv-nul-rejected' @('--check', 'open', 'test', $project, '--', ('left' + [char] 0 + 'right')) 1 'NUL|Nul|invalid|argument' -NoLauncher
Add-Case 'list-empty' @('list') 0
Add-Case 'check-list-empty' @('--check', 'list') 0
foreach ($action in @('clear', 'compact', 'close')) {
    Add-Case "non-owned-$action" @($action, 'not-owned') 1 'owned|record|exist'
    Add-Case "check-non-owned-$action" @('--check', $action, 'not-owned') 1 'owned|record|exist'
}

Add-Case 'owner-missing-value' @('--owner') 1 'owner'
Add-Case 'owner-duplicate' @('--owner', 'alpha', '--owner', 'beta', 'list') 1 'owner'
foreach ($invalidOwner in @('', '../alpha', 'a/b', '-alpha', 'two words', 'a;echo', ('a' * 65))) {
    Add-Case ('owner-invalid-{0:d2}' -f $cases.Count) @('--owner', $invalidOwner, 'list') 1 'owner'
}
Add-Case 'owner-scoped-list-empty' @('--owner', 'alpha', 'list') 0
Add-Case 'owner-scoped-check-list-empty' @('--owner', 'ALPHA', '--check', 'list') 0
Add-Case 'owner-scoped-check-open' @('--owner', 'alpha', '--check', 'open', 'test', $project, '--', '--permission-mode', 'bypassPermissions') 0
Add-Case 'owner-scoped-check-resume' @('--owner', 'alpha', '--check', 'resume', 'test', $resumeId, $project, '--', '--permission-mode', 'bypassPermissions') 0
foreach ($action in @('clear', 'compact', 'close', 'resume')) {
    Add-Case "owner-scoped-missing-$action" @('--owner', 'alpha', $action, 'not-owned') 1 'owned|record|exist|UUID'
}

$results = [Collections.Generic.List[object]]::new()
$basePath = @($PSHOME, (Join-Path $env:SystemRoot 'System32'), $env:SystemRoot) -join [IO.Path]::PathSeparator
Write-Output "Runtime fixtures and results: $runDirectory"
foreach ($case in $cases) {
    $caseDirectory = Join-Path $runDirectory $case.Id
    [void] [IO.Directory]::CreateDirectory($caseDirectory)
    $state = Join-Path $caseDirectory 'state'
    $stateArgument = if ($case.RelativeState) { [IO.Path]::GetRelativePath($project, $state) } else { $state }
    $stateArgument += $case.StateSuffix
    $arguments = if ($case.Arguments.Count -gt 0 -and $case.Arguments[0] -ceq '--internal-host') {
        # The private dispatch requires its token first; invalid bootstrap paths cannot select state.
        $case.Arguments
    } else { @('--state-dir', $stateArgument) + $case.Arguments }
    $caseEntryPoint = if ($case.EntryPointOverride) { $case.EntryPointOverride } else { $EntryPoint }
    $caseFile = Join-Path $caseDirectory 'request.json'
    [IO.File]::WriteAllText($caseFile, (@{ EntryPoint = $caseEntryPoint; Arguments = $arguments } | ConvertTo-Json -Depth 5 -Compress))
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $pwsh
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.WorkingDirectory = $project
    $launcherBin = switch ($case.Launcher) { 'cmd' { $cmdBin } 'ps1' { $ps1Bin } default { $bin } }
    $start.Environment['PATH'] = if ($case.NoLauncher) { $basePath } else { $launcherBin + [IO.Path]::PathSeparator + $basePath }
    $start.Environment['CLAUDE_CONFIG_DIR'] = $case.ConfigRoot
    [void] $start.Environment.Remove('CLAUDE_CODE_PROJECT_DIR_NAME')
    if ($case.ProjectDirectoryName) { $start.Environment['CLAUDE_CODE_PROJECT_DIR_NAME'] = $case.ProjectDirectoryName }
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $driver, '-CaseFile', $caseFile)) {
        $start.ArgumentList.Add($argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    $failure = ''
    $output = ''
    $exitCode = $null
    try {
        [void] $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) {
            # Only this exact process was created by the test. Never kill a process by name.
            $process.Kill()
            $process.WaitForExit()
            throw 'CLI exceeded the 30-second case timeout.'
        }
        $output = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
        $exitCode = $process.ExitCode
        if ($exitCode -ne $case.ExpectedExit) {
            throw "Expected exit $($case.ExpectedExit), received $exitCode."
        }
        if ($case.ExpectedExit -ne 0 -and [string]::IsNullOrWhiteSpace($output)) {
            throw 'Rejected arguments without an explanation.'
        }
        if ($case.Diagnostic -and $output -notmatch $case.Diagnostic) {
            throw "Expected diagnostic matching '$($case.Diagnostic)'."
        }
        if ($case.ExpectedExit -eq 0) {
            foreach ($action in @('open', 'resume')) {
                if ($case.Arguments -ccontains $action -and $output -notmatch ('Checked ' + $action)) {
                    throw "Successful $action preflight did not acknowledge Checked $action."
                }
            }
        }
        if (@(Get-ChildItem -LiteralPath $caseDirectory -Directory -Force).Count) {
            throw 'Command created an isolated state directory.'
        }
        foreach ($canary in $canaries) {
            if (Test-Path -LiteralPath $canary) { throw 'Command executed a canary launcher.' }
        }
        if ($case.Arguments.Count -gt 0 -and $case.Arguments[0] -ceq '--internal-host') {
            $diagnostics = @(Get-ChildItem -LiteralPath $runDirectory -Filter 'startup-error.json' -File -Recurse)
            if ($diagnostics.Count) { throw 'Invalid internal invocation persisted a startup diagnostic.' }
        }
        if ($case.EntryPointOverride) {
            $copyFiles = @(Get-ChildItem -LiteralPath (Split-Path $caseEntryPoint -Parent) -Force -Recurse)
            if ($copyFiles.Count -ne 1 -or $copyFiles[0].FullName -cne $caseEntryPoint -or
                (Get-FileHash -LiteralPath $caseEntryPoint -Algorithm SHA256).Hash -cne $entryHash) {
                throw 'Copy-only entry required extra files or did not match the source entry.'
            }
        }
        if ($case.Id -eq 'list-empty' -or $case.Id -eq 'check-list-empty') {
            if ($output.Trim() -cne "NAME`tSTATE`tPROCESS_ID`tCLAUDE_SESSION`tDIRECTORY") {
                throw 'Empty list did not return exactly the documented TSV header.'
            }
        }
    }
    catch {
        $failure = $_.Exception.Message
    }
    finally {
        $process.Dispose()
    }
    $status = if ($failure) { 'FAIL' } else { 'PASS' }
    $results.Add([pscustomobject] @{ Case = $case.Id; Status = $status; ExitCode = $exitCode; Failure = $failure; Output = $output })
    [IO.File]::WriteAllText((Join-Path $caseDirectory 'output.txt'), $output)
    Write-Output "$status $($case.Id)$(if ($failure) { ': ' + $failure })"
}

# Detect only processes attributable to this run, not other users' or peers' consoles.
$remaining = @(Get-CimInstance Win32_Process | Where-Object {
    $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine.Contains($runDirectory, [StringComparison]::OrdinalIgnoreCase)
})
if ($remaining.Count -gt 0) {
    $results.Add([pscustomobject] @{
        Case = 'no-residual-processes'; Status = 'FAIL'; ExitCode = $null
        Failure = 'Processes from this test run remain alive; no process was closed automatically.'
        Output = (($remaining | Select-Object ProcessId, ParentProcessId, Name, CommandLine | ConvertTo-Json -Depth 3) -join '')
    })
}
else {
    $results.Add([pscustomobject] @{ Case = 'no-residual-processes'; Status = 'PASS'; ExitCode = $null; Failure = ''; Output = '' })
}
$createdStates = @(Get-ChildItem -LiteralPath $runDirectory -Directory -Recurse | Where-Object {
    $_.Name -like 'state*' -and $_.Parent.FullName -ine $runDirectory
})
$executedCanaries = @($canaries | Where-Object { Test-Path -LiteralPath $_ })
$results.Add([pscustomobject] @{
    Case = 'no-state-creation'; Status = $(if ($createdStates.Count) { 'FAIL' } else { 'PASS' }); ExitCode = $null
    Failure = $(if ($createdStates.Count) { 'One or more test state directories were created.' } else { '' })
    Output = (($createdStates | ForEach-Object FullName) -join [Environment]::NewLine)
})
$results.Add([pscustomobject] @{
    Case = 'no-launcher-execution'; Status = $(if ($executedCanaries.Count) { 'FAIL' } else { 'PASS' }); ExitCode = $null
    Failure = $(if ($executedCanaries.Count) { 'One or more test canary launchers were executed.' } else { '' })
    Output = ($executedCanaries -join [Environment]::NewLine)
})
$unexpectedDiagnostics = @(Get-ChildItem -LiteralPath $runDirectory -Filter 'startup-error.json' -File -Recurse)
$results.Add([pscustomobject] @{
    Case = 'no-internal-startup-diagnostics'; Status = $(if ($unexpectedDiagnostics.Count) { 'FAIL' } else { 'PASS' }); ExitCode = $null
    Failure = $(if ($unexpectedDiagnostics.Count) { 'Invalid internal invocation persisted a startup diagnostic.' } else { '' })
    Output = (($unexpectedDiagnostics | ForEach-Object FullName) -join [Environment]::NewLine)
})
$configUnchanged = $configManifest -ceq (Get-FixtureConfigManifest)
$results.Add([pscustomobject] @{
    Case = 'fixture-config-unchanged'; Status = $(if ($configUnchanged) { 'PASS' } else { 'FAIL' }); ExitCode = $null
    Failure = $(if ($configUnchanged) { '' } else { 'Preflight changed the isolated Claude config/transcripts.' })
    Output = ''
})
$finalEntryHash = (Get-FileHash -LiteralPath $EntryPoint -Algorithm SHA256).Hash
$results.Add([pscustomobject] @{
    Case = 'entry-source-unchanged'; Status = $(if ($entryHash -ceq $finalEntryHash) { 'PASS' } else { 'FAIL' }); ExitCode = $null
    Failure = $(if ($entryHash -ceq $finalEntryHash) { '' } else { 'Entry point changed during the test run; rerun against stable source.' })
    Output = "SHA256 before=$entryHash after=$finalEntryHash; PowerShell=$($PSVersionTable.PSVersion)"
})
$resultsFile = Join-Path $runDirectory 'results.json'
[IO.File]::WriteAllText($resultsFile, (ConvertTo-Json -InputObject $results.ToArray() -Depth 5))
$failures = @($results | Where-Object Status -eq 'FAIL')
Write-Output "$($results.Count - $failures.Count)/$($results.Count) cases passed. Results: $resultsFile"
if ($failures.Count -gt 0) { exit 1 }
exit 0
