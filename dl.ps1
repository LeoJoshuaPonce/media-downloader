#Requires -Version 7.0
<#
.SYNOPSIS
  Media downloader (yt-dlp + ffmpeg) for Windows 11.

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
    [switch]$NoArchive,         # ignore archive and re-download items
    [string]$Cookies,           # path to cookies.txt
    [string]$CookiesFromBrowser,# browser name for yt-dlp --cookies-from-browser
    [switch]$Yes,               # skip the download confirmation (never skips install prompts)
    [switch]$Update             # update yt-dlp and exit
)

$ErrorActionPreference = 'Stop'

# ---------- environment & config ----------
$DataDir = Join-Path $HOME '.mediadl'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
$ConfigPath = Join-Path $DataDir 'config.json'

function Get-DefaultMediaDir([string]$Kind) {
    if ($IsWindows) {
        $special = if ($Kind -eq 'mp3') { [Environment]::GetFolderPath('MyMusic') } else { [Environment]::GetFolderPath('MyVideos') }
        if ($special) { return $special }
    }
    return (Join-Path $HOME ($Kind -eq 'mp3' ? 'Music' : 'Videos'))
}

function Get-DefaultConfig {
    [pscustomobject][ordered]@{
        musicDir   = Get-DefaultMediaDir 'mp3'
        videoDir   = Get-DefaultMediaDir 'mp4'
        maxHeight  = 1080
        mp3Bitrate = 192
        jobs       = 3
    }
}

if (-not (Test-Path $ConfigPath)) {
    Get-DefaultConfig | ConvertTo-Json | Set-Content -Path $ConfigPath -Encoding utf8
}
try {
    $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    if ($null -eq $cfg -or $cfg -is [string] -or $cfg -is [array]) { throw 'Config root must be a JSON object.' }
}
catch {
    Write-Host "Warning: Could not read $ConfigPath ($_); using defaults." -ForegroundColor Yellow
    $cfg = Get-DefaultConfig
}

function ConvertTo-IntSetting($Value, [int]$Default) {
    $parsed = 0
    if ($null -ne $Value -and [int]::TryParse([string]$Value, [ref]$parsed)) { return $parsed }
    return $Default
}

function Resolve-Dir([string]$p) {
    $p = [Environment]::ExpandEnvironmentVariables($p)
    if ($p -eq '~' -or $p.StartsWith('~/') -or $p.StartsWith('~\')) { $p = $HOME + $p.Substring(1) }
    $p
}

# ---------- helpers ----------
function Confirm-Action([string]$Message, [switch]$AllowYes) {
    if ($AllowYes -and $Yes) { return $true }
    $a = Read-Host "$Message [Y/n]"
    if ($null -eq $a) { return $false }
    $a = $a.Trim()
    return ($a -eq '' -or $a -match '^[yY]')
}

function Confirm-Continue {
    if ($Yes -or [Console]::IsInputRedirected) { return $false }
    Write-Host ''
    $a = Read-Host 'Continue downloading? [Y/n]'
    if ($null -eq $a) { return $false }
    $a = $a.Trim()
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

function Assert-ValidUrl([string]$Target) {
    $cleaned = if ($null -eq $Target) { '' } else { $Target.Trim() }
    if (-not $cleaned) { throw 'A URL is required.' }
    if ($cleaned.StartsWith('-') -or $cleaned -notmatch '^https?://') {
        throw "Invalid URL '$cleaned'. Expected an http:// or https:// URL."
    }
    return $cleaned
}

function New-YtDlpProcessStartInfo([string]$ExePath, [string[]]$ArgList) {
    $psi = [Diagnostics.ProcessStartInfo]::new($ExePath)
    foreach ($x in $ArgList) { $psi.ArgumentList.Add($x) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    return $psi
}

function ConvertFrom-DoneLine([string]$Line, [string]$FallbackId = '') {
    $payload = $Line.Substring(5)
    $parts = $payload.Split('|', 3)
    if ($parts.Count -eq 3) {
        return @{ ExtKey = $parts[0].Trim().ToLower(); VidId = $parts[1].Trim(); DonePath = $parts[2].Trim() }
    }
    return @{ ExtKey = 'youtube'; VidId = $FallbackId; DonePath = $payload.Trim() }
}

# ---------- preview ----------
function Get-Preview([string]$Target, [bool]$IsSingle, [string]$ItemRange, [string]$CookiesPath = '', [string]$CookiesBrowser = '') {
    $Target = Assert-ValidUrl $Target
    $argList = [System.Collections.Generic.List[string]]::new()
    foreach ($x in @('-J', '--flat-playlist', '--no-warnings')) { $argList.Add($x) }
    if ($IsSingle) { $argList.Add('--no-playlist') }
    if ($ItemRange) { $argList.Add('--playlist-items'); $argList.Add($ItemRange) }
    if ($CookiesPath) { $argList.Add('--cookies'); $argList.Add((Resolve-Dir $CookiesPath)) }
    if ($CookiesBrowser) { $argList.Add('--cookies-from-browser'); $argList.Add($CookiesBrowser) }
    $argList.Add('--')
    $argList.Add($Target)
    $psi = New-YtDlpProcessStartInfo (Get-Command yt-dlp).Source $argList.ToArray()

    $p = [Diagnostics.Process]::Start($psi)
    try {
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $p.WaitForExit()
        $stdout = $outTask.GetAwaiter().GetResult()
        $stderr = $errTask.GetAwaiter().GetResult()
        if ($p.ExitCode -ne 0) {
            $detail = if ($stderr.Trim()) { $stderr.Trim() } else { "yt-dlp exited with code $($p.ExitCode)" }
            throw "Could not read URL:`n$detail"
        }
        $stdout | ConvertFrom-Json
    }
    finally {
        $p.Dispose()
    }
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
    $clean = $sb.ToString().Trim().TrimEnd('. ')
    if (-not $clean) { return 'Playlist' }
    if ($clean.ToUpperInvariant() -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') { return "_$clean" }
    $clean
}

function New-DownloadArgs([string]$Fmt, [bool]$IsPlaylist, [string]$TypeDir, [string]$Archive, [int]$Height, [int]$Kbps, [bool]$Metadata, [bool]$IsSingle, [string]$ItemRange, [string]$CustomStem, [switch]$NoArchive, [string]$TempDir = '', [string]$CookiesPath = '', [string]$CookiesBrowser = '') {
    $stem = if ($CustomStem) { $CustomStem }
            elseif ($IsPlaylist) { '%(playlist_title)s/%(playlist_index)03d - %(title)s [%(id)s]' }
            else { '%(title)s [%(id)s]' }

    $a = @(
        '--newline', '--progress', '--no-warnings', '--no-simulate', '--ignore-errors',
        '--windows-filenames',
        '-P', $TypeDir
    )
    if ($TempDir) { $a += @('-P', "temp:$TempDir") }
    $a += @(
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

    $a += @('--embed-metadata', '--embed-thumbnail', '--convert-thumbnails', 'jpg')
    if ($Metadata) {
        $a += @('--write-info-json', '--write-description',
                '-o', "infojson:_meta/$stem", '-o', "description:_meta/$stem")
    }
    if ($IsSingle) { $a += '--no-playlist' }
    if ($ItemRange) { $a += @('--playlist-items', $ItemRange) }
    if ($CookiesPath) { $a += @('--cookies', (Resolve-Dir $CookiesPath)) }
    if ($CookiesBrowser) { $a += @('--cookies-from-browser', $CookiesBrowser) }
    $a
}

# ---------- runner (progress + cancel) ----------
function Invoke-YtDlp([string[]]$ArgList, [string]$Target) {
    $Target = Assert-ValidUrl $Target
    $psi = New-YtDlpProcessStartInfo (Get-Command yt-dlp).Source ($ArgList + @('--', $Target))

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

    $lastErr = ''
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
                    if ($l.Trim()) { $lastErr = $l }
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
        if (-not $st.Cancelled -and $p.ExitCode -ne 0 -and $st.Errors.Count -eq 0) {
            $msg = if ($lastErr) { $lastErr } else { "yt-dlp exited with code $($p.ExitCode)" }
            $st.Errors.Add($msg)
            Clear-Line; Write-Host $msg -ForegroundColor Red
        }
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
        $doneInfo = ConvertFrom-DoneLine $l
        $donePath = $doneInfo.DonePath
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
    $max = Get-LineWidth
    if ($max -lt 80) {
        $parts = foreach ($w in $Active) {
            $compact = $w.Status -replace '\s*\([^)]*\)', ''
            "#$($w.Item.Index) $compact"
        }
        $line = "[{0}/{1}] {2}" -f $DoneCount, $TotalCount, ($parts -join ' | ')
    }
    else {
        $parts = foreach ($w in $Active) {
            "#$($w.Item.Index): $($w.Status)"
        }
        $line = "[{0}/{1} done | {2} active]  {3}" -f $DoneCount, $TotalCount, $Active.Count, ($parts -join ' | ')
    }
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
    [bool]$Metadata,
    [int]$MaxJobs,
    [string]$TempDir = '',
    [switch]$SkipArchive,
    [string]$CookiesPath = '',
    [string]$CookiesBrowser = ''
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
                    New-DownloadArgs $Fmt $true $TypeDir $Archive $Height $Kbps $Metadata $true '' $stem -NoArchive -TempDir $TempDir -CookiesPath $CookiesPath -CookiesBrowser $CookiesBrowser
                } else {
                    New-DownloadArgs $Fmt $true $TypeDir $Archive $Height $Kbps $Metadata $false "$($item.Index)" '' -NoArchive -TempDir $TempDir -CookiesPath $CookiesPath -CookiesBrowser $CookiesBrowser
                }
                $tgt = Assert-ValidUrl (if ($item.Url) { $item.Url } else { $TargetUrl })

                $psi = New-YtDlpProcessStartInfo $ytExe ($argList + @('--', $tgt))

                $p = [Diagnostics.Process]::Start($psi)
                $active.Add(@{
                    Process  = $p
                    OutTask  = $p.StandardOutput.ReadLineAsync()
                    OutOpen  = $true
                    ErrTask  = $p.StandardError.ReadLineAsync()
                    ErrOpen  = $true
                    Item     = $item
                    Status   = 'starting'
                    LastErr  = ''
                    HadError = $false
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
                            $doneInfo = ConvertFrom-DoneLine $l $w.Item.Id
                            $extKey   = $doneInfo.ExtKey
                            $vidId    = $doneInfo.VidId
                            $donePath = $doneInfo.DonePath
                            if ($donePath) {
                                $fsItem = Get-Item -LiteralPath $donePath -ErrorAction SilentlyContinue
                                $full = if ($fsItem) { $fsItem.FullName } else { [IO.Path]::GetFullPath($donePath) }
                                [void]$st.Completed.Add($full)
                            }
                            if ($vidId -and -not $SkipArchive) {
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
                        if ($l.Trim()) { $w.LastErr = $l }
                        if ($l -match '^ERROR:') {
                            $w.HadError = $true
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
                    $rc = $w.Process.ExitCode
                    if (-not $st.Cancelled -and $rc -ne 0 -and -not $w.HadError) {
                        $msg = if ($w.LastErr) { $w.LastErr } else { "Item #$($w.Item.Index) exited with code $rc" }
                        $st.Errors.Add($msg)
                        Clear-Line
                        Write-Host $msg -ForegroundColor Red
                        $lastDraw = [DateTime]::MinValue
                    }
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

function Update-YtDlp {
    Write-Host 'Updating yt-dlp...' -ForegroundColor DarkGray
    & yt-dlp -U
    if ($LASTEXITCODE -ne 0 -and (Get-Command winget -ErrorAction SilentlyContinue)) {
        winget upgrade --id yt-dlp.yt-dlp -e --accept-source-agreements --accept-package-agreements
    }
    return $LASTEXITCODE
}

# ---------- main ----------
try {
    Assert-Tools
    if ($Update) { exit (Update-YtDlp) }
}
catch {
    if ($Yes -or [Console]::IsInputRedirected) { throw }
    Write-Host $_ -ForegroundColor Red
    [void](Read-Host 'Press Enter to exit')
    exit 1
}

$height  = $MaxHeight -ge 0 ? $MaxHeight : (ConvertTo-IntSetting $cfg.maxHeight 1080)
$kbps    = $Bitrate -ge 0 ? $Bitrate : (ConvertTo-IntSetting $cfg.mp3Bitrate 192)
$cfgJobs = if ($null -ne $cfg.PSObject.Properties['jobs']) { ConvertTo-IntSetting $cfg.jobs 3 } else { 3 }
$jobs    = [math]::Clamp(($Jobs -gt 0 ? $Jobs : $cfgJobs), 1, 8)
$cookiesPath = if ($Cookies) { $Cookies } elseif ($null -ne $cfg.PSObject.Properties['cookies'] -and $cfg.cookies) { [string]$cfg.cookies } else { '' }
$cookiesBrowser = if ($CookiesFromBrowser) { $CookiesFromBrowser } elseif ($null -ne $cfg.PSObject.Properties['cookiesFromBrowser'] -and $cfg.cookiesFromBrowser) { [string]$cfg.cookiesFromBrowser } else { '' }
$lastFormat = if ($Format) { $Format } else { 'mp4' }

function Remove-TempDir([string]$TempDir) {
    if (-not (Test-Path -LiteralPath $TempDir)) { return 0 }
    $count = @(Get-ChildItem -LiteralPath $TempDir -Recurse -File -ErrorAction SilentlyContinue).Count
    Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    $count
}

function Get-EntryExtractorKey($Entry, $ParentInfo) {
    $raw = if ($Entry.ie_key) { [string]$Entry.ie_key }
           elseif ($Entry.extractor_key) { [string]$Entry.extractor_key }
           elseif ($Entry -eq $ParentInfo -and $ParentInfo.extractor_key) { [string]$ParentInfo.extractor_key }
           elseif ($Entry -eq $ParentInfo -and $ParentInfo.extractor) { [string]$ParentInfo.extractor }
           else { '' }
    $raw.Trim().ToLower()
}

function Test-EntryUnavailable($Entry) {
    if (-not $Entry.id) { return $true }
    $title = ([string]$Entry.title).Trim()
    return $title -in @('[Private video]', '[Deleted video]', '[Unavailable video]')
}

function Test-EntryKnown($Entry, $ParentInfo, [System.Collections.Generic.HashSet[string]]$KnownPairs, [System.Collections.Generic.HashSet[string]]$KnownIds) {
    $id = [string]$Entry.id
    if (-not $id) { return $false }
    $extKey = Get-EntryExtractorKey $Entry $ParentInfo
    if ($extKey) { return $KnownPairs.Contains("$extKey`t$id") }
    return $KnownIds.Contains($id)
}

function Invoke-DownloadSession([string]$TargetUrl, [string]$TargetFormat, [string]$ItemRange, [bool]$IsSingle) {
    if (-not $TargetUrl) {
        $rawUrl = Read-Host 'URL'
        if ($null -eq $rawUrl) { return 0 }
        $TargetUrl = $rawUrl.Trim()
    }
    $TargetUrl = Assert-ValidUrl $TargetUrl
    if (-not $TargetFormat) {
        $rawFmt = Read-Host "Format (mp3/mp4) [$script:lastFormat]"
        if ($null -eq $rawFmt) { return 0 }
        $f = $rawFmt.Trim().ToLower()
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
    $info = Get-Preview $TargetUrl $IsSingle $ItemRange $cookiesPath $cookiesBrowser
    $isPlaylist = ($info._type -eq 'playlist')
    $entries = @(if ($isPlaylist) { $info.entries } else { $info }) | Where-Object { $_ }

    # IDs already downloaded in this format (keyed by extractor + id)
    $knownPairs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $knownIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if (-not $NoArchive -and (Test-Path $archive)) {
        foreach ($line in Get-Content $archive) {
            $parts = $line.Trim() -split '\s+'
            if ($parts.Count -ge 2) {
                [void]$knownPairs.Add("$($parts[0].ToLower())`t$($parts[1])")
                [void]$knownIds.Add($parts[1])
            }
        }
    }

    $unavailable = @($entries | Where-Object { Test-EntryUnavailable $_ }).Count
    $have = @($entries | Where-Object { -not (Test-EntryUnavailable $_) -and (Test-EntryKnown $_ $info $knownPairs $knownIds) }).Count
    $new = $entries.Count - $have - $unavailable

    Write-Host ''
    Write-Host ("{0}: {1}" -f ($isPlaylist ? 'Playlist' : 'Video'), $info.title) -ForegroundColor Cyan
    $shown = 0
    foreach ($e in $entries) {
        if ($shown -ge 10) { break }
        $tag = if (Test-EntryUnavailable $e) { '[skip]' }
               elseif (Test-EntryKnown $e $info $knownPairs $knownIds) { '[have]' }
               else { '[new] ' }
        Write-Host ('  {0} {1}  ({2})' -f $tag, $e.title, (Format-Duration $e.duration))
        $shown++
    }
    if ($entries.Count -gt $shown) { Write-Host "  ... and $($entries.Count - $shown) more" }
    $q = $TargetFormat -eq 'mp3' ? "mp3 ${kbps}k" : ($height -gt 0 ? "mp4 up to ${height}p" : 'mp4 best')
    $jobsNote = if ($isPlaylist -and $new -gt 1 -and $jobs -gt 1) { " | parallel: $jobs" } else { '' }
    $unavailNote = if ($unavailable -gt 0) { ", $unavailable unavailable" } else { '' }
    Write-Host ("`n{0} new, {1} already downloaded{2} | {3} | metadata: {4}{5}" -f $new, $have, $unavailNote, $q, ($Metadata ? 'yes' : 'no'), $jobsNote)
    Write-Host "Saving to: $typeDir`n"

    if ($new -eq 0) { Write-Host 'Nothing to download.'; return 0 }
    if (-not (Confirm-Action "Download $new item(s)?" -AllowYes)) { Write-Host 'Aborted.'; return 0 }

    New-Item -ItemType Directory -Force -Path $typeDir | Out-Null
    $tempDir = Join-Path $typeDir (".mediadl-tmp-{0}-{1}" -f $PID, [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    $plDir = if ($isPlaylist) { Get-SafeDirName ([string]$info.title) } else { '' }
    try {
        if ($isPlaylist -and $new -gt 1 -and $jobs -gt 1) {
            $seenKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $toDownload = [System.Collections.Generic.List[object]]::new()
            $fallbackIdx = 0
            foreach ($e in $entries) {
                $fallbackIdx++
                if (Test-EntryUnavailable $e) { continue }
                $id = [string]$e.id
                $extKey = Get-EntryExtractorKey $e $info
                if (Test-EntryKnown $e $info $knownPairs $knownIds) { continue }
                if ($id -and -not $seenKeys.Add("$extKey`t$id")) { continue }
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
            $r = Invoke-YtDlpParallel $toDownload.ToArray() $plDir $TargetUrl $TargetFormat $typeDir $archive $height $kbps ([bool]$Metadata) $jobs $tempDir -SkipArchive:$NoArchive -CookiesPath $cookiesPath -CookiesBrowser $cookiesBrowser
        }
        else {
            $seqStem = if ($isPlaylist) { "$plDir/%(playlist_index)03d - %(title)s [%(id)s]" } else { '' }
            $ytArgs = New-DownloadArgs $TargetFormat $isPlaylist $typeDir $archive $height $kbps ([bool]$Metadata) $IsSingle $ItemRange $seqStem -NoArchive:$NoArchive -TempDir $tempDir -CookiesPath $cookiesPath -CookiesBrowser $cookiesBrowser
            $r = Invoke-YtDlp $ytArgs $TargetUrl
        }

        Clear-Line
        if ($r.Cancelled) {
            $deleted = Remove-TempDir $tempDir
            Write-Host ("Cancelled. {0} completed. Deleted {1} partial file(s)." -f $r.Done, $deleted) -ForegroundColor Yellow
            return 130
        }
    }
    finally {
        [void](Remove-TempDir $tempDir)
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
