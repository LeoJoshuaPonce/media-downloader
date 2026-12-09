# Run once after cloning (works in Windows PowerShell 5.1 or 7+):
#   powershell -ExecutionPolicy Bypass -File .\install.ps1
$ErrorActionPreference = 'Stop'

$script = Join-Path $PSScriptRoot 'dl.ps1'
if (-not (Test-Path $script)) { throw "dl.ps1 not found next to install.ps1." }

# PowerShell 7 is required by dl.ps1
$pwsh = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwsh) {
    $a = Read-Host 'PowerShell 7 not found. Install it with winget? [Y/n]'
    if ($a -ne '' -and $a -notmatch '^[yY]') { throw 'PowerShell 7 is required.' }
    winget install --id Microsoft.PowerShell -e --accept-source-agreements --accept-package-agreements
    $pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    if (-not (Test-Path $pwsh)) { throw 'pwsh.exe not found after install. Restart the terminal and rerun.' }
}

# Desktop shortcut: opens pwsh and runs dl.ps1 (it prompts for URL/format)
$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop 'Media Downloader.lnk'
$lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($lnkPath)
$lnk.TargetPath = $pwsh
$lnk.Arguments = "-NoExit -ExecutionPolicy Bypass -File `"$script`""
$lnk.WorkingDirectory = $PSScriptRoot
$lnk.IconLocation = "$pwsh,0"
$lnk.Description = 'yt-dlp media downloader'
$lnk.Save()

Write-Host "Shortcut created: $lnkPath" -ForegroundColor Green
