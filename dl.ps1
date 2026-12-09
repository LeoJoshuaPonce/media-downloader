#Requires -Version 7.0
<#
.SYNOPSIS
  Media downloader (yt-dlp + ffmpeg) for Windows 11 and Termux (Android).

.EXAMPLE
  ./dl.ps1 -Url https://youtu.be/XXXXXXXXXXX -Format mp3
.EXAMPLE
  ./dl.ps1 -Url "https://www.youtube.com/playlist?list=PL..." -Format mp4 -Metadata -Range 1-5
.NOTES
  Controls while downloading:  C (or Ctrl+C) = cancel.
  Partial files are kept; rerunning the same command resumes them.
  Config: ~/.mediadl/config.json   Archives: ~/.mediadl/archive-<format>.txt
#>
[CmdletBinding()]
param(
    [string]$Url,
    [ValidateSet('mp3', 'mp4')][string]$Format,
    [switch]$Metadata,          # embed tags + cover art, and write .info.json/.description to _meta/
    [switch]$Single,            # URL has both video and list: download only the video
    [string]$Range,             # playlist items, e.g. 1-5 or 1,3,7
    [int]$MaxHeight = -1,       # mp4 max resolution; 0 = best available
    [int]$Bitrate = -1,         # mp3 kbps
    [string]$OutDir,
    [switch]$Yes                # skip the download confirmation (never skips install prompts)
)

$ErrorActionPreference = 'Stop'

# ---------- environment & config ----------
$IsTermux = $IsLinux -and (Test-Path '/data/data/com.termux')
$DataDir = Join-Path $HOME '.mediadl'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
$ConfigPath = Join-Path $DataDir 'config.json'

if (-not (Test-Path $ConfigPath)) {
    $defOut = if ($IsTermux) {
        if (Test-Path "$HOME/storage/downloads") { "$HOME/storage/downloads/media" } else { "$HOME/media" }
    } else { Join-Path $HOME 'Downloads/media' }
    [ordered]@{ outDir = $defOut; maxHeight = 1080; mp3Bitrate = 192 } |
        ConvertTo-Json | Set-Content -Path $ConfigPath -Encoding utf8
}
$cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json

function Resolve-Dir([string]$p) {
    $p = [Environment]::ExpandEnvironmentVariables($p)
    if ($p -eq '~' -or $p.StartsWith('~/') -or $p.StartsWith('~\')) { $p = $HOME + $p.Substring(1) }
    $p
}

# ---------- helpers ----------
function Confirm-Action([string]$Message, [switch]$AllowYes) {
    if ($AllowYes -and $Yes) { return $true }
    $a = Read-Host "$Message [Y/n]"
    return ($a -eq '' -or $a -match '^[yY]')
}

function Update-PathFromSystem {
    if ($IsWindows) {
        $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                    [Environment]::GetEnvironmentVariable('Path', 'User')
    }
}

function Install-Tool([string]$Name) {
    if ($IsWindows) {
        $id = @{ 'yt-dlp' = 'yt-dlp.yt-dlp'; 'ffmpeg' = 'Gyan.FFmpeg' }[$Name]
        winget install --id $id -e --accept-source-agreements --accept-package-agreements
    }
    elseif ($IsTermux) { pkg install -y $Name }
    else { throw "Auto-install is not supported on this OS. Install '$Name' manually." }
    Update-PathFromSystem
}

function Assert-Tools {
    foreach ($t in 'yt-dlp', 'ffmpeg') {
        if (Get-Command $t -ErrorAction SilentlyContinue) { continue }
        if (-not (Confirm-Action "'$t' was not found. Install it now?")) { throw "'$t' is required." }
        Install-Tool $t
        if (-not (Get-Command $t -ErrorAction SilentlyContinue)) {
            throw "'$t' still not found after install. Restart the terminal and retry."
        }
    }
}

function Get-LineWidth {
    try { $w = $Host.UI.RawUI.WindowSize.Width - 1 } catch { $w = 0 }
    if ($w -lt 20) { 79 } else { $w }
}

function Clear-Line { Write-Host ("`r" + (' ' * (Get-LineWidth)) + "`r") -NoNewline }

function Write-Bar([double]$Pct, [string]$Text) {
    $w = 24
    $fill = [int][math]::Round([math]::Min(100, [math]::Max(0, $Pct)) / 100 * $w)
    $line = '[{0}{1}] {2,5:0.0}%  {3}' -f ('#' * $fill), ('-' * ($w - $fill)), $Pct, $Text
    $max = Get-LineWidth
    if ($line.Length -gt $max) { $line = $line.Substring(0, $max) }
    Write-Host ("`r" + $line.PadRight($max)) -NoNewline
}

function ConvertTo-Double([string]$s) {
    $v = 0.0
    [void][double]::TryParse($s.Trim().TrimEnd('%'), [Globalization.NumberStyles]::Float,
                             [Globalization.CultureInfo]::InvariantCulture, [ref]$v)
    $v
}

# ---------- preview ----------
function Get-Preview([string]$Target) {
    $a = @('-J', '--flat-playlist', '--no-warnings')
    if ($Single) { $a += '--no-playlist' }
    if ($Range) { $a += @('--playlist-items', $Range) }
    $a += $Target
    $raw = & yt-dlp @a 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not read URL:`n$($raw -join "`n")" }
    $json = ($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $json | ConvertFrom-Json
}

function Format-Duration($sec) {
    if (-not $sec) { return '--:--' }
    $t = [TimeSpan]::FromSeconds([double]$sec)
    if ($t.TotalHours -ge 1) { '{0}:{1:00}:{2:00}' -f [int]$t.TotalHours, $t.Minutes, $t.Seconds }
    else { '{0}:{1:00}' -f $t.Minutes, $t.Seconds }
}

# ---------- yt-dlp arguments ----------
function New-DownloadArgs([bool]$IsPlaylist, [string]$TypeDir, [string]$Archive, [int]$Height, [int]$Kbps) {
    $stem = if ($IsPlaylist) { '%(playlist_title)s/%(playlist_index)03d - %(title)s [%(id)s]' }
            else { '%(title)s [%(id)s]' }

    $a = @(
        '--newline', '--progress', '--no-warnings', '--no-simulate', '--ignore-errors',
        '--windows-filenames',
        '--download-archive', $Archive,
        '-P', $TypeDir,
        '-o', "$stem.%(ext)s",
        '--progress-template', 'download:@@%(info.playlist_index)s|%(info.n_entries)s|%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(info.title).60s',
        '--progress-template', 'postprocess:##%(info.title).60s',
        '--print', 'after_move:DONE|%(filepath)s'
    )

    if ($Format -eq 'mp3') {
        $a += @('-f', 'bestaudio/best', '-x', '--audio-format', 'mp3', '--audio-quality', "${Kbps}K")
    } else {
        $sort = if ($Height -gt 0) { "res:$Height,ext:mp4:m4a" } else { 'ext:mp4:m4a' }
        $a += @('-f', 'bv*+ba/b', '-S', $sort, '--merge-output-format', 'mp4')
    }

    if ($Metadata) {
        $a += @('--embed-metadata', '--embed-thumbnail', '--convert-thumbnails', 'jpg',
                '--write-info-json', '--write-description',
                '-o', "infojson:_meta/$stem", '-o', "description:_meta/$stem")
    }
    if ($Single) { $a += '--no-playlist' }
    if ($Range) { $a += @('--playlist-items', $Range) }
    $a
}

# ---------- runner (progress + cancel) ----------
function Invoke-YtDlp([string[]]$ArgList, [string]$Target) {
    $psi = [Diagnostics.ProcessStartInfo]::new((Get-Command yt-dlp).Source)
    foreach ($x in ($ArgList + $Target)) { $psi.ArgumentList.Add($x) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8

    $st = @{ Done = 0; Errors = [System.Collections.Generic.List[string]]::new(); Cancelled = $false }

    $canKey = -not [Console]::IsInputRedirected
    $oldCtrlC = $false
    if ($canKey) { try { $oldCtrlC = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true } catch { $canKey = $false } }

    $p = [Diagnostics.Process]::Start($psi)
    try {
        $outTask = $p.StandardOutput.ReadLineAsync(); $outOpen = $true
        $errTask = $p.StandardError.ReadLineAsync();  $errOpen = $true
        Write-Host 'Press C to cancel.' -ForegroundColor DarkGray

        while ($outOpen -or $errOpen) {
            if ($outOpen -and $outTask.IsCompleted) {
                $l = $outTask.Result
                if ($null -eq $l) { $outOpen = $false }
                else { Read-OutLine $l $st; $outTask = $p.StandardOutput.ReadLineAsync() }
            }
            if ($errOpen -and $errTask.IsCompleted) {
                $l = $errTask.Result
                if ($null -eq $l) { $errOpen = $false }
                else {
                    if ($l -match '^ERROR:') {
                        $st.Errors.Add($l)
                        Clear-Line; Write-Host $l -ForegroundColor Red
                    }
                    $errTask = $p.StandardError.ReadLineAsync()
                }
            }
            if ($canKey -and [Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq [ConsoleKey]::C) {
                    $st.Cancelled = $true
                    $p.Kill($true)          # kills yt-dlp and its ffmpeg child
                    break
                }
            }
            Start-Sleep -Milliseconds 40
        }
        $p.WaitForExit()
    }
    finally {
        if ($canKey) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
    }
    $st
}

function Read-OutLine([string]$l, [hashtable]$st) {
    if ($l.StartsWith('@@')) {
        $f = $l.Substring(2).Split('|', 6)
        if ($f.Count -lt 6) { return }
        $prefix = if ($f[0] -match '^\d+$' -and $f[1] -match '^\d+$') { "[$($f[0])/$($f[1])] " } else { '' }
        $text = "$prefix$($f[3].Trim()) ETA $($f[4].Trim())  $($f[5])"
        Write-Bar (ConvertTo-Double $f[2]) $text
    }
    elseif ($l.StartsWith('##')) {
        Clear-Line
        Write-Host ("Processing (ffmpeg): " + $l.Substring(2)) -NoNewline
    }
    elseif ($l.StartsWith('DONE|')) {
        $st.Done++
        Clear-Line
        Write-Host ('[OK] ' + (Split-Path -Leaf $l.Substring(5))) -ForegroundColor Green
    }
}

# ---------- main ----------
if (-not $Url) { $Url = Read-Host 'URL' }
if (-not $Url) { throw 'A URL is required.' }
if (-not $Format) {
    $f = (Read-Host 'Format (mp3/mp4) [mp4]').Trim().ToLower()
    $Format = if ($f) { $f } else { 'mp4' }
}
if ($Format -notin 'mp3', 'mp4') { throw "Unsupported format '$Format'. Use mp3 or mp4." }

Assert-Tools

$outRoot = Resolve-Dir ($OutDir ? $OutDir : $cfg.outDir)
$height  = $MaxHeight -ge 0 ? $MaxHeight : [int]$cfg.maxHeight
$kbps    = $Bitrate -ge 0 ? $Bitrate : [int]$cfg.mp3Bitrate
$typeDir = Join-Path $outRoot $Format
$archive = Join-Path $DataDir "archive-$Format.txt"

Write-Host 'Reading URL...' -ForegroundColor DarkGray
$info = Get-Preview $Url
$isPlaylist = ($info._type -eq 'playlist')
$entries = @(if ($isPlaylist) { $info.entries } else { $info }) | Where-Object { $_ }

# IDs already downloaded in this format
$known = [System.Collections.Generic.HashSet[string]]::new()
if (Test-Path $archive) {
    foreach ($line in Get-Content $archive) {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Count -ge 2) { [void]$known.Add($parts[1]) }
    }
}

$have = @($entries | Where-Object { $known.Contains([string]$_.id) }).Count
$new = $entries.Count - $have

Write-Host ''
Write-Host ("{0}: {1}" -f ($isPlaylist ? 'Playlist' : 'Video'), $info.title) -ForegroundColor Cyan
$shown = 0
foreach ($e in $entries) {
    if ($shown -ge 10) { break }
    $tag = $known.Contains([string]$e.id) ? '[have]' : '[new] '
    Write-Host ('  {0} {1}  ({2})' -f $tag, $e.title, (Format-Duration $e.duration))
    $shown++
}
if ($entries.Count -gt $shown) { Write-Host "  ... and $($entries.Count - $shown) more" }
$q = $Format -eq 'mp3' ? "mp3 ${kbps}k" : ($height -gt 0 ? "mp4 up to ${height}p" : 'mp4 best')
Write-Host ("`n{0} new, {1} already downloaded | {2} | metadata: {3}" -f $new, $have, $q, ($Metadata ? 'yes' : 'no'))
Write-Host "Saving to: $typeDir`n"

if ($new -eq 0) { Write-Host 'Nothing to download.'; exit 0 }
if (-not (Confirm-Action "Download $new item(s)?" -AllowYes)) { Write-Host 'Aborted.'; exit 0 }

New-Item -ItemType Directory -Force -Path $typeDir | Out-Null
$ytArgs = New-DownloadArgs $isPlaylist $typeDir $archive $height $kbps
$r = Invoke-YtDlp $ytArgs $Url

Clear-Line
if ($r.Cancelled) {
    Write-Host "Cancelled. $($r.Done) completed. Partial files kept; rerun the same command to resume." -ForegroundColor Yellow
    exit 130
}
Write-Host ("Done: {0} downloaded, {1} skipped (already downloaded), {2} failed." -f $r.Done, $have, $r.Errors.Count)
if ($r.Errors.Count -gt 0) { exit 1 }
