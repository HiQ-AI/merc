& {
    $ErrorActionPreference = 'Stop'
    if (!$IsWindows -or $PSVersionTable.PSVersion -lt [version]'7.2') { throw 'Use PowerShell 7.2+ on Windows 11.' }
    $base = $env:MERC_RELEASE_BASE_URL ? $env:MERC_RELEASE_BASE_URL : 'https://github.com/HiQ-AI/merc/releases/latest/download'
    $bin = "$HOME/.local/bin"
    $tmp = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString()))
    try {
        Invoke-WebRequest "$base/checksums.txt" -OutFile "$tmp/checksums.txt"
        $entry = Select-String -Path "$tmp/checksums.txt" -Pattern '^([a-fA-F0-9]{64})  (merc-v\d+\.\d+\.\d+\.zip)$'
        if (!$entry) { throw 'Missing Merc archive checksum' }
        $archive = $entry.Matches[0].Groups[2].Value
        Invoke-WebRequest "$base/$archive" -OutFile "$tmp/$archive"
        if ((Get-FileHash "$tmp/$archive" -Algorithm SHA256).Hash -ne $entry.Matches[0].Groups[1].Value) {
            throw 'Merc SHA-256 mismatch'
        }
        Expand-Archive -LiteralPath "$tmp/$archive" -DestinationPath "$tmp/package"
        New-Item -ItemType Directory -Force -Path "$bin/skills/merc" | Out-Null
        Copy-Item "$tmp/package/merc.ps1" "$bin/merc.ps1" -Force
        Copy-Item "$tmp/package/skills/merc/SKILL.md" "$bin/skills/merc/SKILL.md" -Force
        Set-Content "$bin/merc.cmd" '@pwsh.exe -NoProfile -File "%~dp0merc.ps1" %*' -Encoding ascii
        & "$bin/merc.ps1" skill install
        if ($LASTEXITCODE) { throw 'Merc skill installation failed' }
        "Installed merc in $bin. Add it to PATH and run merc help."
    } finally {
        Remove-Item -LiteralPath $tmp.FullName -Recurse -Force
    }
}
