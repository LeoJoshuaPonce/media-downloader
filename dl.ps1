#Requires -Version 7.0
<#
.SYNOPSIS
  Media downloader (yt-dlp + ffmpeg) for Windows 11 and Termux (Android).

.EXAMPLE
  ./dl.ps1 -Url https://youtu.be/XXXXXXXXXXX -Format mp3
.EXAMPLE
  ./dl.ps1 -Url "https://www.youtube.com/playlist?list=PL..." -Format mp4 -Metadata -Range 1-5
.NOTES
  Controls while downloading:  C (or Ctrl+C) = cancel (deletes partial files).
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
    [int]$Jobs = -1,            # parallel downloads for playlists (1 = sequential)
    [switch]$Yes                # skip the download confirmation (never skips install prompts)
)

$ErrorActionPreference = 'Stop'

# ---------- environment & config ----------
$IsTermux = $IsLinux -and (Test-Path '/data/data/com.termux')
$DataDir = Join-Path $HOME '.mediadl'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
$ConfigPath = Join-Path $DataDir 'config.json'

function Get-DefaultMediaDir([string]$Kind) {
    if ($IsTermux) {
        if ($Kind -eq 'mp3') {
            if (Test-Path "$HOME/storage/music") { return "$HOME/storage/music" }
            return "$HOME/Music"
        }
        if (Test-Path "$HOME/storage/movies") { return "$HOME/storage/movies" }
        return "$HOME/Videos"
    }
    if ($IsWindows) {
        $special = if ($Kind -eq 'mp3') { [Environment]::GetFolderPath('MyMusic') } else { [Environment]::GetFolderPath('MyVideos') }
        if ($special) { return $special }
    }
    return (Join-Path $HOME ($Kind -eq 'mp3' ? 'Music' : 'Videos'))
}

if (-not (Test-Path $ConfigPath)) {
    [ordered]@{
        musicDir   = Get-DefaultMediaDir 'mp3'
        videoDir   = Get-DefaultMediaDir 'mp4'
        maxHeight  = 1080
        mp3Bitrate = 192
        jobs       = 3
    } | ConvertTo-Json | Set-Content -Path $ConfigPath -Encoding utf8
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

function Confirm-Continue {
    if ($Yes -or [Console]::IsInputRedirected) { return $false }
    Write-Host ''
    $a = (Read-Host 'Continue downloading? [Y/n]').Trim()
    return ($a -eq '' -or $a -match '^[yYcC]')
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
function Get-Preview([string]$Target, [bool]$IsSingle, [string]$ItemRange) {
    $a = @('-J', '--flat-playlist', '--no-warnings')
    if ($IsSingle) { $a += '--no-playlist' }
    if ($ItemRange) { $a += @('--playlist-items', $ItemRange) }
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
function Get-SafeDirName([string]$Name) {
    if (-not $Name) { return 'Playlist' }
    $invalid = [IO.Path]::GetInvalidFileNameChars() + [char[]]@('<','>',':','"','/','\','|','?','*')
    $sb = [Text.StringBuilder]::new($Name.Length)
    foreach ($ch in $Name.ToCharArray()) {
        if ($ch -in $invalid -or [int]$ch -lt 32) { [void]$sb.Append('_') }
        else { [void]$sb.Append($ch) }
    }
    $clean = $sb.ToString().Trim().TrimEnd('.')
    if ($clean) { $clean } else { 'Playlist' }
}

function New-DownloadArgs([string]$Fmt, [bool]$IsPlaylist, [string]$TypeDir, [string]$Archive, [int]$Height, [int]$Kbps, [bool]$IsSingle, [string]$ItemRange, [string]$CustomStem, [switch]$NoArchive) {
    $stem = if ($CustomStem) { $CustomStem }
            elseif ($IsPlaylist) { '%(playlist_title)s/%(playlist_index)03d - %(title)s [%(id)s]' }
            else { '%(title)s [%(id)s]' }

    $a = @(
        '--newline', '--progress', '--no-warnings', '--no-simulate', '--ignore-errors',
        '--windows-filenames',
        '-P', $TypeDir,
        '-o', "$stem.%(ext)s",
        '--progress-template', 'download:@@%(info.playlist_index)s|%(info.n_entries)s|%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(info.title).60s',
        '--progress-template', 'postprocess:##%(info.title).60s',
        '--print', 'after_move:DONE|%(extractor_key)s|%(id)s|%(filepath)s'
    )
    if (-not $NoArchive -and $Archive) { $a += @('--download-archive', $Archive) }

    if ($Fmt -eq 'mp3') {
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
    if ($IsSingle) { $a += '--no-playlist' }
    if ($ItemRange) { $a += @('--playlist-items', $ItemRange) }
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

    $pathCmp = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    $st = @{
        Done      = 0
        Completed = [System.Collections.Generic.HashSet[string]]::new($pathCmp)
        Errors    = [System.Collections.Generic.List[string]]::new()
        Cancelled = $false
    }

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
        $parts = $l.Substring(5).Split('|', 3)
        $donePath = if ($parts.Count -eq 3) { $parts[2].Trim() } else { $l.Substring(5).Trim() }
        if ($donePath) {
            $item = Get-Item -LiteralPath $donePath -ErrorAction SilentlyContinue
            $full = if ($item) { $item.FullName } else { [IO.Path]::GetFullPath($donePath) }
            [void]$st.Completed.Add($full)
        }
        Clear-Line
        Write-Host ('[OK] ' + (Split-Path -Leaf $donePath)) -ForegroundColor Green
    }
}

function Write-ParallelStatus([System.Collections.Generic.List[hashtable]]$Active, [int]$DoneCount, [int]$TotalCount) {
    $parts = foreach ($w in $Active) {
        "#$($w.Item.Index): $($w.Status)"
    }
    $line = "[{0}/{1} done | {2} active]  {3}" -f $DoneCount, $TotalCount, $Active.Count, ($parts -join ' | ')
    $max = Get-LineWidth
    if ($line.Length -gt $max) { $line = $line.Substring(0, $max) }
    Write-Host ("`r" + $line.PadRight($max)) -NoNewline
}

function Invoke-YtDlpParallel(
    [object[]]$Items,
    [string]$PlaylistDir,
    [string]$TargetUrl,
    [string]$Fmt,
    [string]$TypeDir,
    [string]$Archive,
    [int]$Height,
    [int]$Kbps,
    [int]$MaxJobs
) {
    $ytExe = (Get-Command yt-dlp).Source
    $pathCmp = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    $st = @{
        Done      = 0
        Completed = [System.Collections.Generic.HashSet[string]]::new($pathCmp)
        Errors    = [System.Collections.Generic.List[string]]::new()
        Cancelled = $false
    }

    $queue = [System.Collections.Generic.Queue[object]]::new()
    foreach ($it in $Items) { $queue.Enqueue($it) }
    $active = [System.Collections.Generic.List[hashtable]]::new()

    $canKey = -not [Console]::IsInputRedirected
    $oldCtrlC = $false
    if ($canKey) { try { $oldCtrlC = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true } catch { $canKey = $false } }

    $lastDraw = [DateTime]::MinValue
    try {
        Write-Host ("Downloading {0} item(s) with {1} parallel workers. Press C to cancel." -f $Items.Count, $MaxJobs) -ForegroundColor DarkGray

        while ($queue.Count -gt 0 -or $active.Count -gt 0) {
            while ($active.Count -lt $MaxJobs -and $queue.Count -gt 0 -and -not $st.Cancelled) {
                $item = $queue.Dequeue()
                $stem = "$PlaylistDir/$($item.Index.ToString('000')) - %(title)s [%(id)s]"
                $argList = if ($item.Url) {
                    New-DownloadArgs $Fmt $true $TypeDir $Archive $Height $Kbps $true '' $stem -NoArchive
                } else {
                    New-DownloadArgs $Fmt $true $TypeDir $Archive $Height $Kbps $false "$($item.Index)" '' -NoArchive
                }
                $tgt = if ($item.Url) { $item.Url } else { $TargetUrl }

                $psi = [Diagnostics.ProcessStartInfo]::new($ytExe)
                foreach ($x in ($argList + $tgt)) { $psi.ArgumentList.Add($x) }
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [Text.Encoding]::UTF8

                $p = [Diagnostics.Process]::Start($psi)
                $active.Add(@{
                    Process = $p
                    OutTask = $p.StandardOutput.ReadLineAsync()
                    OutOpen = $true
                    ErrTask = $p.StandardError.ReadLineAsync()
                    ErrOpen = $true
                    Item    = $item
                    Status  = 'starting'
                })
            }

            for ($i = $active.Count - 1; $i -ge 0; $i--) {
                $w = $active[$i]
                while ($w.OutOpen -and $w.OutTask.IsCompleted) {
                    $l = $w.OutTask.Result
                    if ($null -eq $l) { $w.OutOpen = $false }
                    else {
                        if ($l.StartsWith('@@')) {
                            $f = $l.Substring(2).Split('|', 6)
                            if ($f.Count -ge 6) {
                                $pct = $f[2].Trim()
                                $spd = $f[3].Trim()
                                $w.Status = if ($spd -and $spd -ne 'N/A') { "$pct ($spd)" } else { $pct }
                            }
                        }
                        elseif ($l.StartsWith('##')) {
                            $w.Status = 'ffmpeg'
                        }
                        elseif ($l.StartsWith('DONE|')) {
                            $st.Done++
                            $parts = $l.Substring(5).Split('|', 3)
                            $extKey = if ($parts.Count -eq 3) { $parts[0].Trim().ToLower() } else { 'youtube' }
                            $vidId  = if ($parts.Count -eq 3) { $parts[1].Trim() } else { $w.Item.Id }
                            $donePath = if ($parts.Count -eq 3) { $parts[2].Trim() } else { $l.Substring(5).Trim() }
                            if ($donePath) {
                                $fsItem = Get-Item -LiteralPath $donePath -ErrorAction SilentlyContinue
                                $full = if ($fsItem) { $fsItem.FullName } else { [IO.Path]::GetFullPath($donePath) }
                                [void]$st.Completed.Add($full)
                            }
                            if ($vidId) {
                                Add-Content -LiteralPath $Archive -Value "$extKey $vidId" -Encoding utf8
                            }
                            Clear-Line
                            Write-Host ('[OK] ' + (Split-Path -Leaf $donePath)) -ForegroundColor Green
                            $lastDraw = [DateTime]::MinValue
                        }
                        $w.OutTask = $w.Process.StandardOutput.ReadLineAsync()
                    }
                }
                while ($w.ErrOpen -and $w.ErrTask.IsCompleted) {
                    $l = $w.ErrTask.Result
                    if ($null -eq $l) { $w.ErrOpen = $false }
                    else {
                        if ($l -match '^ERROR:') {
                            $st.Errors.Add($l)
                            Clear-Line
                            Write-Host $l -ForegroundColor Red
                            $lastDraw = [DateTime]::MinValue
                        }
                        $w.ErrTask = $w.Process.StandardError.ReadLineAsync()
                    }
                }
                if (-not $w.OutOpen -and -not $w.ErrOpen) {
                    $w.Process.WaitForExit()
                    $w.Process.Dispose()
                    $active.RemoveAt($i)
                }
            }

            if ($canKey -and [Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq [ConsoleKey]::C) {
                    $st.Cancelled = $true
                    foreach ($w in $active) { try { $w.Process.Kill($true) } catch {} }
                    break
                }
            }

            if ($active.Count -gt 0 -and ([DateTime]::UtcNow - $lastDraw).TotalMilliseconds -ge 120) {
                Write-ParallelStatus $active $st.Done $Items.Count
                $lastDraw = [DateTime]::UtcNow
            }
            Start-Sleep -Milliseconds 40
        }
    }
    finally {
        foreach ($w in $active) {
            try { if ($st.Cancelled) { $w.Process.Kill($true) } } catch {}
            try { $w.Process.WaitForExit() } catch {}
            try { $w.Process.Dispose() } catch {}
        }
        if ($canKey) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
    }
    $st
}

# ---------- main ----------
Assert-Tools

$height  = $MaxHeight -ge 0 ? $MaxHeight : [int]$cfg.maxHeight
$kbps    = $Bitrate -ge 0 ? $Bitrate : [int]$cfg.mp3Bitrate
$cfgJobs = if ($null -ne $cfg.PSObject.Properties['jobs']) { [int]$cfg.jobs } else { 3 }
$jobs    = [math]::Clamp(($Jobs -gt 0 ? $Jobs : $cfgJobs), 1, 8)
$lastFormat = if ($Format) { $Format } else { 'mp4' }

function Remove-PartialDownloads(
    [string]$RootDir,
    [System.Collections.Generic.HashSet[string]]$BeforeFiles,
    [System.Collections.Generic.HashSet[string]]$BeforeDirs,
    [System.Collections.Generic.HashSet[string]]$Completed
) {
    $cmp = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $strCmp = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    $metaRoot = Join-Path (Get-Item -LiteralPath $RootDir).FullName '_meta'
    $completedStems = [System.Collections.Generic.HashSet[string]]::new($strCmp)
    foreach ($c in $Completed) {
        [void]$completedStems.Add([IO.Path]::GetFileNameWithoutExtension($c))
    }

    $deleted = 0
    foreach ($f in Get-ChildItem -LiteralPath $RootDir -Recurse -File -ErrorAction SilentlyContinue) {
        if ($BeforeFiles.Contains($f.FullName) -or $Completed.Contains($f.FullName)) { continue }
        if ($f.FullName.StartsWith($metaRoot, $cmp)) {
            $keepMeta = $false
            foreach ($stem in $completedStems) {
                if ($f.Name.StartsWith($stem, $cmp)) { $keepMeta = $true; break }
            }
            if ($keepMeta) { continue }
        }
        try {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            $deleted++
        } catch {}
    }

    $newDirs = Get-ChildItem -LiteralPath $RootDir -Recurse -Directory -ErrorAction SilentlyContinue |
        Where-Object { -not $BeforeDirs.Contains($_.FullName) } |
        Sort-Object { $_.FullName.Length } -Descending
    foreach ($d in $newDirs) {
        if (-not (Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    $deleted
}

function Invoke-DownloadSession([string]$TargetUrl, [string]$TargetFormat, [string]$ItemRange, [bool]$IsSingle) {
    if (-not $TargetUrl) { $TargetUrl = (Read-Host 'URL').Trim() }
    if (-not $TargetUrl) { throw 'A URL is required.' }
    if (-not $TargetFormat) {
        $f = (Read-Host "Format (mp3/mp4) [$script:lastFormat]").Trim().ToLower()
        $TargetFormat = if ($f) { $f } else { $script:lastFormat }
    }
    if ($TargetFormat -notin 'mp3', 'mp4') { throw "Unsupported format '$TargetFormat'. Use mp3 or mp4." }
    $script:lastFormat = $TargetFormat

    $typeDir = if ($OutDir) {
        Resolve-Dir $OutDir
    }
    elseif ($TargetFormat -eq 'mp3') {
        $d = if ($null -ne $cfg.PSObject.Properties['musicDir'] -and $cfg.musicDir) { $cfg.musicDir } else { Get-DefaultMediaDir 'mp3' }
        Resolve-Dir $d
    }
    else {
        $d = if ($null -ne $cfg.PSObject.Properties['videoDir'] -and $cfg.videoDir) { $cfg.videoDir } else { Get-DefaultMediaDir 'mp4' }
        Resolve-Dir $d
    }
    $archive = Join-Path $DataDir "archive-$TargetFormat.txt"

    Write-Host 'Reading URL...' -ForegroundColor DarkGray
    $info = Get-Preview $TargetUrl $IsSingle $ItemRange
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
    $q = $TargetFormat -eq 'mp3' ? "mp3 ${kbps}k" : ($height -gt 0 ? "mp4 up to ${height}p" : 'mp4 best')
    $jobsNote = if ($isPlaylist -and $new -gt 1 -and $jobs -gt 1) { " | parallel: $jobs" } else { '' }
    Write-Host ("`n{0} new, {1} already downloaded | {2} | metadata: {3}{4}" -f $new, $have, $q, ($Metadata ? 'yes' : 'no'), $jobsNote)
    Write-Host "Saving to: $typeDir`n"

    if ($new -eq 0) { Write-Host 'Nothing to download.'; return 0 }
    if (-not (Confirm-Action "Download $new item(s)?" -AllowYes)) { Write-Host 'Aborted.'; return 0 }

    New-Item -ItemType Directory -Force -Path $typeDir | Out-Null
    $pathCmp = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    $beforeFiles = [System.Collections.Generic.HashSet[string]]::new($pathCmp)
    foreach ($f in Get-ChildItem -LiteralPath $typeDir -Recurse -File -ErrorAction SilentlyContinue) {
        [void]$beforeFiles.Add($f.FullName)
    }
    $beforeDirs = [System.Collections.Generic.HashSet[string]]::new($pathCmp)
    foreach ($d in Get-ChildItem -LiteralPath $typeDir -Recurse -Directory -ErrorAction SilentlyContinue) {
        [void]$beforeDirs.Add($d.FullName)
    }

    if ($isPlaylist -and $new -gt 1 -and $jobs -gt 1) {
        $seenIds = [System.Collections.Generic.HashSet[string]]::new()
        $toDownload = [System.Collections.Generic.List[object]]::new()
        $fallbackIdx = 0
        foreach ($e in $entries) {
            $fallbackIdx++
            $id = [string]$e.id
            if ($known.Contains($id)) { continue }
            if ($id -and -not $seenIds.Add($id)) { continue }
            $idx = if ($null -ne $e.playlist_index) { [int]$e.playlist_index } else { $fallbackIdx }
            $itemUrl = if ($e.webpage_url -and $e.webpage_url -match '^https?://') { $e.webpage_url }
                       elseif ($e.url -and $e.url -match '^https?://') { $e.url }
                       else { $null }
            $toDownload.Add([pscustomobject]@{
                Index = $idx
                Id    = $id
                Title = [string]$e.title
                Url   = $itemUrl
            })
        }
        $plDir = Get-SafeDirName ([string]$info.title)
        $r = Invoke-YtDlpParallel $toDownload.ToArray() $plDir $TargetUrl $TargetFormat $typeDir $archive $height $kbps $jobs
    }
    else {
        $ytArgs = New-DownloadArgs $TargetFormat $isPlaylist $typeDir $archive $height $kbps $IsSingle $ItemRange ''
        $r = Invoke-YtDlp $ytArgs $TargetUrl
    }

    Clear-Line
    if ($r.Cancelled) {
        $deleted = Remove-PartialDownloads $typeDir $beforeFiles $beforeDirs $r.Completed
        Write-Host ("Cancelled. {0} completed. Deleted {1} partial file(s)." -f $r.Done, $deleted) -ForegroundColor Yellow
        return 130
    }
    Write-Host ("Done: {0} downloaded, {1} skipped (already downloaded), {2} failed." -f $r.Done, $have, $r.Errors.Count)
    if ($r.Errors.Count -gt 0) { return 1 }
    return 0
}

$sessionUrl    = $Url
$sessionFormat = $Format
$sessionRange  = $Range
$sessionSingle = [bool]$Single
$exitCode = 0
do {
    try {
        $exitCode = Invoke-DownloadSession $sessionUrl $sessionFormat $sessionRange $sessionSingle
    }
    catch {
        if ($Yes -or [Console]::IsInputRedirected) { throw }
        Write-Host $_ -ForegroundColor Red
        $exitCode = 1
    }
    finally {
        $sessionUrl    = $null
        $sessionFormat = $null
        $sessionRange  = $null
        $sessionSingle = $false
    }
} while (Confirm-Continue)

exit $exitCode
