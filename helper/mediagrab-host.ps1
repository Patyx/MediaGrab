# MediaGrab Helper: Chrome native messaging host for Windows (PowerShell 5.1+).
#  - Shows the Windows Save dialog at the last folder you used and writes files sent by the extension.
#  - Runs yt-dlp (+ ffmpeg) for sites MediaGrab can't handle itself, and for MP3 audio.
# Protocol: 4-byte little-endian length + UTF-8 JSON, both directions. Nothing else may be
# written to stdout, so every expression's output is discarded explicitly.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Version = '1.8.0'
$null = Add-Type -AssemblyName System.Windows.Forms
$null = Add-Type -AssemblyName System.Drawing

$Root = Join-Path $env:LOCALAPPDATA 'MediaGrab'
$Bin = Join-Path $Root 'bin'
$StateFile = Join-Path $Root 'state.json'
# Our own bin first, then the current PATH from the registry (Chrome's copy may be stale).
$env:Path = (@($Bin, [Environment]::GetEnvironmentVariable('Path', 'User'), [Environment]::GetEnvironmentVariable('Path', 'Machine')) | Where-Object { $_ }) -join ';'

$stdin = [Console]::OpenStandardInput()
$stdout = [Console]::OpenStandardOutput()
$open = @{}   # save id -> FileStream
$paths = @{}  # save id -> path
$temps = @{}  # save id -> temporary .m4a awaiting MP3 conversion
$staged = @{} # save id -> original video kept aside for compression

# ------------------------------------------------------------------ messaging

function Read-Exact([byte[]]$buf, [int]$count) {
  $off = 0
  while ($off -lt $count) {
    $r = $stdin.Read($buf, $off, $count - $off)
    if ($r -le 0) { return $false }
    $off += $r
  }
  return $true
}

function Read-Message {
  $len = New-Object byte[] 4
  if (-not (Read-Exact $len 4)) { return $null }
  $n = [BitConverter]::ToInt32($len, 0)
  $buf = New-Object byte[] $n
  if (-not (Read-Exact $buf $n)) { return $null }
  return [Text.Encoding]::UTF8.GetString($buf)
}

function Send([hashtable]$obj) {
  $bytes = [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Compress -Depth 4))
  $stdout.Write([BitConverter]::GetBytes([int32]$bytes.Length), 0, 4)
  $stdout.Write($bytes, 0, $bytes.Length)
  $stdout.Flush()
}

# ------------------------------------------------------------------ saving

function Read-State {
  $h = @{}
  try {
    $o = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
    foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }
  } catch {}
  return $h
}

function Write-State([hashtable]$h) {
  $null = New-Item -ItemType Directory -Force -Path $Root
  [IO.File]::WriteAllText($StateFile, ($h | ConvertTo-Json -Depth 5))
}

function Get-LastDir {
  $d = (Read-State).lastDir
  if ($d -and (Test-Path -LiteralPath $d -PathType Container)) { return $d }
  $dl = Join-Path $env:USERPROFILE 'Downloads'
  if (Test-Path -LiteralPath $dl) { return $dl }
  return [Environment]::GetFolderPath('MyDocuments')
}

function Set-LastDir([string]$dir) {
  $s = Read-State
  $s.lastDir = $dir
  Write-State $s
}

function Get-UniquePath([string]$p) {
  if (-not (Test-Path -LiteralPath $p)) { return $p }
  $d = [IO.Path]::GetDirectoryName($p)
  $b = [IO.Path]::GetFileNameWithoutExtension($p)
  $e = [IO.Path]::GetExtension($p)
  for ($i = 2; ; $i++) {
    $c = [IO.Path]::Combine($d, "$b ($i)$e")
    if (-not (Test-Path -LiteralPath $c)) { return $c }
  }
}

$Filters = @{
  mp4 = 'MP4 video (*.mp4)|*.mp4'; webm = 'WebM video (*.webm)|*.webm'
  m4a = 'M4A audio (*.m4a)|*.m4a'; mp3 = 'MP3 audio (*.mp3)|*.mp3'
  jpg = 'JPEG image (*.jpg)|*.jpg'; png = 'PNG image (*.png)|*.png'; gif = 'GIF image (*.gif)|*.gif'
  webp = 'WebP image (*.webp)|*.webp'; heic = 'HEIC image (*.heic)|*.heic'; avif = 'AVIF image (*.avif)|*.avif'
}

# Windows PowerShell isn't DPI-aware, so on scaled displays Windows bitmap-stretches its
# dialogs (blurry). Declare per-monitor DPI awareness once, before the first window.
$script:dpiReady = $false
function Enable-SharpDialogs {
  if ($script:dpiReady) { return }
  $script:dpiReady = $true
  try {
    Add-Type -Namespace MediaGrab -Name Dpi -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
'@
    try { $null = [MediaGrab.Dpi]::SetProcessDpiAwarenessContext([IntPtr](-4)) }  # per-monitor v2 (Windows 10 1703+)
    catch { $null = [MediaGrab.Dpi]::SetProcessDPIAware() }                         # older Windows: system DPI
  } catch {}
  try { [System.Windows.Forms.Application]::EnableVisualStyles() } catch {}
}

# Returns the chosen path, or $null if the user cancelled. With $dir set (later files of a
# "Download all"), saves next to the first file without asking.
function Select-SavePath([string]$name, [string]$ext, [string]$dir) {
  # '*last' (Quick save, 1.7.1): no dialog, into the last folder a file was saved to.
  if ($dir -eq '*last') { $dir = Get-LastDir }
  if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
    return Get-UniquePath ([IO.Path]::Combine($dir, "$name.$ext"))
  }
  Enable-SharpDialogs
  # An invisible top-most owner window brings the dialog in front of Chrome.
  $owner = New-Object System.Windows.Forms.Form
  $owner.TopMost = $true
  $owner.ShowInTaskbar = $false
  $owner.Opacity = 0
  $owner.StartPosition = 'CenterScreen'
  $owner.Size = New-Object System.Drawing.Size(1, 1)
  $owner.Show()
  $owner.Activate()
  $dlg = New-Object System.Windows.Forms.SaveFileDialog
  $dlg.Title = 'Save with MediaGrab'
  $dlg.InitialDirectory = Get-LastDir
  $dlg.FileName = "$name.$ext"
  $f = $Filters[$ext]
  $dlg.Filter = $(if ($f) { "$f|All files (*.*)|*.*" } else { 'All files (*.*)|*.*' })
  $dlg.DefaultExt = $ext
  $dlg.AddExtension = $true
  $dlg.OverwritePrompt = $true
  try { $res = $dlg.ShowDialog($owner) } finally { $owner.Close(); $owner.Dispose() }
  if ($res -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
  Set-LastDir ([IO.Path]::GetDirectoryName($dlg.FileName))
  return $dlg.FileName
}

# ------------------------------------------------------------------ yt-dlp

function Get-Ytdlp {
  $c = Get-Command yt-dlp -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  return $null
}

function ConvertTo-Arg([string]$a) {
  if ($a -eq '') { return '""' }
  if ($a -notmatch '[\s"]') { return $a }
  $sb = New-Object Text.StringBuilder
  $null = $sb.Append('"')
  $bs = 0
  foreach ($ch in $a.ToCharArray()) {
    if ($ch -eq '\') { $bs++; continue }
    if ($ch -eq '"') { $null = $sb.Append('\' * ($bs * 2 + 1)).Append('"') }
    else { $null = $sb.Append('\' * $bs).Append($ch) }
    $bs = 0
  }
  $null = $sb.Append('\' * ($bs * 2)).Append('"')
  return $sb.ToString()
}

# Runs yt-dlp; calls $onLine for each stdout line. Returns @{ code; err }.
function Invoke-Ytdlp([string[]]$argv, [scriptblock]$onLine) {
  $exe = Get-Ytdlp
  if (-not $exe) { throw 'yt-dlp not found. Run install.bat from the MediaGrab helper folder.' }
  return Invoke-Tool $exe $argv $onLine
}

# Runs an executable without a window; stdout lines go to $onLine. Returns @{ code; err }.
function Invoke-Tool([string]$exe, [string[]]$argv, [scriptblock]$onLine) {
  $psi = New-Object Diagnostics.ProcessStartInfo $exe
  $psi.Arguments = ($argv | ForEach-Object { ConvertTo-Arg $_ }) -join ' '
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
  $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
  $psi.EnvironmentVariables['PYTHONUTF8'] = '1'
  $psi.EnvironmentVariables['PATH'] = $env:Path
  $p = [Diagnostics.Process]::Start($psi)
  if ($script:currentRid) { Send @{ rid = $script:currentRid; event = 'progress'; pid = $p.Id } }
  $errTask = $p.StandardError.ReadToEndAsync()
  $aborted = $false
  while ($null -ne ($line = $p.StandardOutput.ReadLine())) {
    if (-not $onLine) { continue }
    # A callback may return 'abort' to stop the process early (e.g. compression not worth it).
    if (@(& $onLine $line) -contains 'abort') {
      $aborted = $true
      try { $p.Kill() } catch {}
      break
    }
  }
  $p.WaitForExit()
  return @{ code = $p.ExitCode; err = $errTask.Result; aborted = $aborted }
}

# Runs ffmpeg and reads its stderr live, splitting on CR as well as LF (the console
# status line rewrites itself with CR). Progress comes from both that status line and
# -progress pipe:2 key=value blocks. Every line is also written to $logPath.
function Invoke-Ffmpeg([string]$exe, [string[]]$argv, [scriptblock]$onLine, [string]$logPath) {
  $psi = New-Object Diagnostics.ProcessStartInfo $exe
  $psi.Arguments = ($argv | ForEach-Object { ConvertTo-Arg $_ }) -join ' '
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
  $p = [Diagnostics.Process]::Start($psi)
  if ($script:currentRid) { Send @{ rid = $script:currentRid; event = 'progress'; pid = $p.Id } }
  $outTask = $p.StandardOutput.ReadToEndAsync()
  $log = $null
  try { $log = New-Object IO.StreamWriter($logPath, $false, [Text.Encoding]::UTF8); $log.AutoFlush = $true; $log.WriteLine("ffmpeg $($psi.Arguments)") } catch {}
  $err = New-Object Text.StringBuilder
  $sb = New-Object Text.StringBuilder
  $buf = New-Object char[] 4096
  $cr = [char]13; $lf = [char]10
  $aborted = $false
  $sr = $p.StandardError
  while (-not $aborted -and ($n = $sr.Read($buf, 0, $buf.Length)) -gt 0) {
    for ($i = 0; $i -lt $n; $i++) {
      $c = $buf[$i]
      if ($c -ne $cr -and $c -ne $lf) { $null = $sb.Append($c); continue }
      if ($sb.Length -eq 0) { continue }
      $l = $sb.ToString()
      $null = $sb.Clear()
      if ($log) { $log.WriteLine($l) }
      if ($l -notmatch '^[a-z_0-9]+=\S*$' -and $l -notmatch '^frame=\s*\d+\s+fps=') { $null = $err.AppendLine($l) }
      if ($onLine -and (@(& $onLine $l) -contains 'abort')) { $aborted = $true; break }
    }
  }
  if ($aborted) { try { $p.Kill() } catch {} }
  $p.WaitForExit()
  if ($log) { $log.WriteLine("exit $($p.ExitCode)$(if ($aborted) { ' (stopped early)' })"); $log.Dispose() }
  $null = $outTask.Result
  return @{ code = $p.ExitCode; err = $err.ToString(); aborted = $aborted; pid = $p.Id }
}

function Get-YtdlpError([string]$err) {
  $lines = $err -split "`r?`n" | Where-Object { $_ -match '^ERROR' }
  if ($lines) { return (($lines | Select-Object -Last 1) -replace '^ERROR:\s*', '') }
  $t = $err.Trim()
  if ($t.Length -gt 300) { $t = $t.Substring($t.Length - 300) }
  if ($t) { return $t }
  return 'yt-dlp failed'
}

# YouTube sometimes offers no usable formats with login cookies; retry once without them.
function Test-FormatError([string]$err) {
  return $err -match 'Requested format is not available|Only images are available|No video formats found'
}

function Remove-CookieArgs([string[]]$argv) {
  $out = @()
  for ($i = 0; $i -lt $argv.Count; $i++) {
    if ($argv[$i] -eq '--cookies') { $i++; continue }
    $out += $argv[$i]
  }
  return ,$out
}

function Get-YoutubeHint([string]$err) {
  if ((Test-FormatError $err) -and -not (Get-Command deno -CommandType Application -ErrorAction SilentlyContinue)) {
    return ' (YouTube needs Deno: run install.bat from the MediaGrab helper folder again)'
  }
  return ''
}

function New-CookieFile($m) {
  if (-not $m.cookies) { return $null }
  $cf = Join-Path $env:TEMP ('mg-cookies-' + [guid]::NewGuid() + '.txt')
  [IO.File]::WriteAllText($cf, [string]$m.cookies)
  return $cf
}

function Get-BaseArgs($m, $cookieFile) {
  $a = @('--no-mtime', '--newline', '--no-colors', '--encoding', 'utf-8')
  if ($m.playlistItem) { $a += @('--yes-playlist', '--playlist-items', [string]$m.playlistItem) } else { $a += '--no-playlist' }
  if ($cookieFile) { $a += @('--cookies', $cookieFile) }
  # 1.8.0: extra request headers (a page's video stream: the page as Referer).
  if ($m.headers) { foreach ($p in $m.headers.PSObject.Properties) { if ($p.Name -match '^[A-Za-z-]+$' -and [string]$p.Value) { $a += @('--add-header', "$($p.Name):$([string]$p.Value)") } } }
  return $a
}

function Invoke-Info($m) {
  $cf = New-CookieFile $m
  try {
    $tmp = Join-Path $env:TEMP ('mg-info-' + [guid]::NewGuid())
    $out = New-Object Collections.Generic.List[string]
    $argv = (Get-BaseArgs $m $cf) + @('--no-simulate', '--skip-download', '--write-info-json', '-o', "$tmp.%(ext)s",
      '-O', '%(uploader_id)s', '-O', '%(uploader)s', '-O', '%(title)s', '-O', '%(id)s',
      '-O', '%(formats.:.width)j', '-O', '%(formats.:.height)j', '-O', '%(formats.:.vcodec)j', '-O', '%(formats.:.acodec)j',
      '-O', '%(formats.:.filesize)j', '-O', '%(formats.:.filesize_approx)j', '-O', '%(formats.:.vbr)j', '-O', '%(formats.:.abr)j',
      '-O', '%(formats.:.tbr)j', '-O', '%(duration)s', '--', [string]$m.url)
    $r = Invoke-Ytdlp $argv { param($l) $out.Add($l) }
    if ($r.code -ne 0 -and $cf -and (Test-FormatError $r.err)) {
      $out.Clear()
      $r = Invoke-Ytdlp (Remove-CookieArgs $argv) { param($l) $out.Add($l) }
    }
    if ($r.code -ne 0) { throw ((Get-YtdlpError $r.err) + (Get-YoutubeHint $r.err)) }
    $v = @(@($out | Select-Object -Last 14) | ForEach-Object { if ($_ -eq 'NA') { '' } else { $_ } })
    $info = "$tmp.info.json"
    Send @{ rid = $m.rid; event = 'info'; uploader_id = $v[0]; uploader = $v[1]; title = $v[2]; id = $v[3]
      widths = $v[4]; heights = $v[5]; vcodecs = $v[6]; acodecs = $v[7]; filesizes = $v[8]; approx = $v[9]
      vbrs = $v[10]; abrs = $v[11]; tbrs = $v[12]; duration = $v[13]
      infoFile = $(if (Test-Path -LiteralPath $info) { $info } else { $null }) }
  } finally {
    if ($cf) { Remove-Item -LiteralPath $cf -Force -ErrorAction SilentlyContinue }
  }
}

function Invoke-Download($m) {
  $ext = [string]$m.ext
  $path = Select-SavePath ([string]$m.name) $ext ([string]$m.dir)
  if (-not $path) { Send @{ rid = $m.rid; event = 'cancelled' }; return }
  $dir = [IO.Path]::GetDirectoryName($path)
  $stem = [IO.Path]::Combine($dir, [IO.Path]::GetFileNameWithoutExtension($path))
  $cf = New-CookieFile $m
  try {
    $argv = Get-BaseArgs $m $cf
    if ($m.audio) {
      $argv += @('-f', 'ba/b', '-x', '--audio-format', [string]$m.audio)
      if ($m.audio -eq 'mp3' -and $m.mp3Quality) { $argv += @('--audio-quality', [string]$m.mp3Quality) }
    } else {
      $sort = @()
      $res = $(if ([int]$m.maxHeight -gt 0) { "res:$([int]$m.maxHeight)" } else { 'res' })
      if ($m.resFirst) {
        # Quality picked in the popup: highest resolution at or below it wins.
        $sort += $res
        if ($m.preferH264) { $sort += 'vcodec:h264' }
      } else {
        if ($m.preferH264) { $sort += 'vcodec:h264' }
        $sort += $res
      }
      $sort += 'ext:mp4:m4a'
      $argv += @('-f', 'bv*+ba/b', '-S', ($sort -join ','), '--merge-output-format', 'mp4', '--remux-video', 'mp4')
    }
    $argv += @('-o', ($stem.Replace('%', '%%') + '.%(ext)s'), '--progress-template', 'download:MGP %(progress._percent_str)s')
    if ($m.infoFile -and (Test-Path -LiteralPath $m.infoFile)) { $argv += @('--load-info-json', [string]$m.infoFile) }
    else { $argv += @('--', [string]$m.url) }

    $state = @{ last = -1 }
    $onLine = {
      param($l)
      if ($l -match '^MGP\s+([\d.]+)%') {
        $pct = [int][double]$Matches[1]
        if ($pct -ne $state.last) { $state.last = $pct; Send @{ rid = $m.rid; event = 'progress'; pct = $pct } }
      }
    }
    $r = Invoke-Ytdlp $argv $onLine
    if ($r.code -ne 0 -and $cf -and (Test-FormatError $r.err)) {
      $r = Invoke-Ytdlp (Remove-CookieArgs $argv) $onLine
    }
    if ($r.code -ne 0) {
      # Cancelled or failed: remove yt-dlp's partial files for this download.
      $leaf = [IO.Path]::GetFileName($stem)
      Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name.StartsWith($leaf) -and $_.Name -match '\.(part|ytdl)$|\.part-Frag\d+' } |
        Remove-Item -Force -ErrorAction SilentlyContinue
      throw ((Get-YtdlpError $r.err) + (Get-YoutubeHint $r.err))
    }
    $final = "$stem.$ext"
    if (-not (Test-Path -LiteralPath $final)) {
      $hit = Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.BaseName -eq [IO.Path]::GetFileName($stem) } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
      if ($hit) { $final = $hit.FullName }
    }
    $size = $(if (Test-Path -LiteralPath $final) { (Get-Item -LiteralPath $final).Length } else { $null })
    Send @{ rid = $m.rid; event = 'saved'; path = $final; size = $size }
  } finally {
    if ($cf) { Remove-Item -LiteralPath $cf -Force -ErrorAction SilentlyContinue }
    if ($m.infoFile) { Remove-Item -LiteralPath ([string]$m.infoFile) -Force -ErrorAction SilentlyContinue }
  }
}

function Invoke-Update($m) {
  $out = New-Object Collections.Generic.List[string]
  $r = Invoke-Ytdlp @('-U') { param($l) $out.Add($l) }
  $text = (($out -join "`n") + "`n" + $r.err).Trim()
  if ($text.Length -gt 2000) { $text = $text.Substring($text.Length - 2000) }
  Send @{ rid = $m.rid; event = 'updated'; output = $text; ok = ($r.code -eq 0) }
}

function Get-Hello($m) {
  $ver = $null
  if ($m.full -and (Get-Ytdlp)) {
    $out = New-Object Collections.Generic.List[string]
    try { $null = Invoke-Ytdlp @('--version') { param($l) $out.Add($l) }; $ver = ($out | Select-Object -First 1) } catch {}
  }
  $ff = [bool](Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue)
  $deno = [bool](Get-Command deno -CommandType Application -ErrorAction SilentlyContinue)
  Send @{ rid = $m.rid; event = 'hello'; version = $Version; ytdlp = $ver; hasYtdlp = [bool](Get-Ytdlp); ffmpeg = $ff; deno = $deno }
}

# ------------------------------------------------------------------ compression (HEVC)

function Get-Ff([string]$name) {
  $c = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  return $null
}

# Resolution, video bitrate and duration of a file.
function Get-Probe([string]$path) {
  $ffprobe = Get-Ff 'ffprobe'
  if (-not $ffprobe) { throw 'ffprobe not found. Run install.bat from the MediaGrab helper folder.' }
  $out = New-Object Collections.Generic.List[string]
  $r = Invoke-Tool $ffprobe @('-v', 'error', '-select_streams', 'v:0', '-show_entries',
    'stream=codec_name,width,height,bit_rate,nb_frames,avg_frame_rate:format=duration,size', '-of', 'json', $path) { param($l) $out.Add($l) }
  if ($r.code -ne 0) { throw "ffprobe failed: $($r.err.Trim())" }
  $j = ($out -join "`n") | ConvertFrom-Json
  $s = @($j.streams)[0]
  if (-not $s) { throw 'no video stream found' }
  $dur = [double]$j.format.duration
  $size = [int64]$j.format.size
  $vbr = 0.0
  if ($s.bit_rate) { $vbr = [double]$s.bit_rate } elseif ($dur -gt 0) { $vbr = [math]::Max(0.0, $size * 8 / $dur - 128000) }
  # Total video frames (for progress): the container's count, else duration x frame rate.
  $frames = [int64]0
  $null = [int64]::TryParse([string]$s.nb_frames, [ref]$frames)
  if ($frames -le 0 -and $dur -gt 0) {
    $fr = ([string]$s.avg_frame_rate) -split '/'
    $num = 0.0; $den = 1.0
    if ($fr.Count -ge 1) { $null = [double]::TryParse($fr[0], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$num) }
    if ($fr.Count -ge 2) { $null = [double]::TryParse($fr[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$den) }
    if ($num -gt 0 -and $den -gt 0) { $frames = [int64]($dur * $num / $den) }
  }
  $audioBytes = [math]::Max(0.0, $size - $vbr / 8 * $dur)
  # Audio stream bitrate (0 = no audio).
  $akbps = 0
  $outA = New-Object Collections.Generic.List[string]
  $ra = Invoke-Tool $ffprobe @('-v', 'error', '-select_streams', 'a:0', '-show_entries', 'stream=codec_name,bit_rate', '-of', 'json', $path) { param($l) $outA.Add($l) }
  if ($ra.code -eq 0) {
    $sa = @((($outA -join "`n") | ConvertFrom-Json).streams)[0]
    if ($sa) {
      if ($sa.bit_rate) { $akbps = [int]([double]$sa.bit_rate / 1000) }
      elseif ($dur -gt 0) { $akbps = [int]($audioBytes * 8 / $dur / 1000) }
    }
  }
  return @{ codec = [string]$s.codec_name; w = [int]$s.width; h = [int]$s.height; vkbps = [int][math]::Round($vbr / 1000); dur = $dur; size = $size; frames = $frames; audioBytes = $audioBytes; akbps = $akbps }
}

# Bitrate limit (kbps) for a resolution: a curve through the 720p and 1080p settings.
# Bitrate limit (kbps) for a resolution (short side): a log-log curve through the 720p,
# 1080p and 4K settings; below 720p the 720-1080 slope continues.
function Get-LimitKbps([int]$short, [double]$a720, [double]$a1080, [double]$a2160) {
  if ($a720 -le 0 -or $a1080 -le $a720) { $a720 = 3000; $a1080 = 5000 }
  if ($a2160 -le $a1080) { $a2160 = 8000 }
  $s = [math]::Max(144.0, $short)
  if ($s -le 1080) {
    $k = [math]::Log($a1080 / $a720) / [math]::Log(1080 / 720.0)
  } else {
    $k = [math]::Log($a2160 / $a1080) / [math]::Log(2.0)
  }
  return $a1080 * [math]::Pow($s / 1080.0, $k)
}

# Quality value per encoder for each preset (lower = better quality, bigger file).
# Order: max, high, balanced, small, smaller, tiny.
# $level: a step on the x265 CRF scale (20 = max ... 32 = tiny) or a preset name.
# GPU values are interpolated between the preset anchors.
function Get-Quality([string]$enc, [string]$level) {
  $names = @{ max = 20; high = 22; balanced = 24; small = 27; smaller = 29; tiny = 32 }
  $x = 24.0
  if ($names.ContainsKey($level)) { $x = [double]$names[$level] }
  elseif (-not [double]::TryParse($level, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$x)) { $x = 24.0 }
  $x = [math]::Max(20.0, [math]::Min(32.0, $x))
  $ax = @(20, 22, 24, 27, 29, 32)
  $t = @{
    x265  = @(20, 22, 24, 27, 29, 32)
    nvenc = @(22, 24, 27, 30, 32, 35)
    qsv   = @(20, 22, 25, 28, 30, 33)
    amf   = @(20, 22, 25, 28, 30, 33)
  }[$enc]
  if (-not $t) { $t = $ax }
  for ($i = 0; $i -lt 5; $i++) {
    if ($x -le $ax[$i + 1]) {
      $v = $t[$i] + ($t[$i + 1] - $t[$i]) * ($x - $ax[$i]) / ($ax[$i + 1] - $ax[$i])
      return [int][math]::Round($v, [MidpointRounding]::AwayFromZero)
    }
  }
  return $t[5]
}

# AV1 CQ per resolution class (short side): the Library Scanner's HQ baselines for NVENC AV1
# (about VMAF 96.5 over ~3000 compressed files), moved by the offset from Settings (-4..+4).
# Mirrors av1Cq in lib/compress.js.
function Get-Av1Cq([int]$short, [int]$offset) {
  if ($short -le 0) { $short = 1080 }
  $base = $(if ($short -le 600) { 29 } elseif ($short -le 900) { 33 } elseif ($short -le 1260) { 36 } elseif ($short -le 1800) { 38 } else { 40 })
  $off = [math]::Max(-4, [math]::Min(4, $offset))
  return [int][math]::Max(10, [math]::Min(63, $base + $off))
}

# NVENC AV1 (RTX 40 / 50), as the Library Scanner's Slow route: p7, UHQ tune with its temporal
# filter off, spatial AQ strength 6, lookahead 16, 10-bit. $tier: what the driver accepts:
# 'uhq' (with temporal AQ and B-frame references), 'uhq-lite', 'hq' (no UHQ tune).
function Get-Av1Args([int]$q, [int]$capK, [string]$tier) {
  $cap = @()
  if ($capK -gt 0) { $cap = @('-maxrate', "${capK}k", '-bufsize', "$($capK * 2)k") }
  $a = @('-c:v', 'av1_nvenc', '-preset', 'p7', '-tune', $(if ($tier -eq 'hq') { 'hq' } else { 'uhq' }), '-multipass', 'disabled',
    '-rc', 'vbr', '-cq', "$q", '-b:v', '0', '-spatial-aq', '1', '-aq-strength', '6', '-rc-lookahead', '16', '-g', '600')
  if ($tier -ne 'hq') { $a += @('-tf_level', '0') }
  if ($tier -eq 'uhq') { $a += @('-temporal-aq', '1', '-bf', '4', '-b_ref_mode', 'middle') }
  return $a + @('-pix_fmt', 'p010le') + $cap
}

# ffmpeg video encoder arguments. GPU encoders use their slowest, most efficient presets
# ('full'); 'basic' drops the options older GPUs/drivers reject.
function Get-EncoderArgs([string]$enc, [int]$q, [int]$capK, [string]$tier, [string]$x265Preset) {
  $cap = @()
  if ($capK -gt 0) { $cap = @('-maxrate', "${capK}k", '-bufsize', "$($capK * 2)k") }
  switch ($enc) {
    'nvenc' {
      if ($tier -eq 'basic') { return @('-c:v', 'hevc_nvenc', '-preset', 'p7', '-rc', 'vbr', '-cq', "$q", '-b:v', '0') + $cap }
      return @('-c:v', 'hevc_nvenc', '-preset', 'p7', '-tune', 'hq', '-multipass', 'fullres', '-rc', 'vbr', '-cq', "$q", '-b:v', '0',
        '-spatial-aq', '1', '-temporal-aq', '1', '-rc-lookahead', '32') + $cap
    }
    'qsv' {
      if ($tier -eq 'basic') { return @('-c:v', 'hevc_qsv', '-global_quality', "$q") }
      return @('-c:v', 'hevc_qsv', '-preset', 'veryslow', '-global_quality', "$q")
    }
    'amf' {
      if ($tier -eq 'basic') { return @('-c:v', 'hevc_amf', '-rc', 'cqp', '-qp_i', "$q", '-qp_p', "$q") }
      return @('-c:v', 'hevc_amf', '-quality', 'quality', '-rc', 'cqp', '-qp_i', "$q", '-qp_p', "$q", '-qp_b', "$q")
    }
    default {
      $preset = $(if ($x265Preset) { $x265Preset } else { 'slow' })
      return @('-c:v', 'libx265', '-preset', $preset, '-crf', "$q", '-pix_fmt', 'yuv420p', '-x265-params', 'log-level=error') + $cap
    }
  }
}

# Which HEVC encoders actually work here (a 1-second test encode each). Cached per ffmpeg build.
function Get-Encoders([bool]$force) {
  $ff = Get-Ff 'ffmpeg'
  if (-not $ff) { throw 'ffmpeg not found. Run install.bat from the MediaGrab helper folder.' }
  $stamp = "$ff|$((Get-Item -LiteralPath $ff).LastWriteTimeUtc.Ticks)|av1"
  $s = Read-State
  if (-not $force -and $s.encoders -and $s.encoders.stamp -eq $stamp) { return $s.encoders }
  $out = New-Object Collections.Generic.List[string]
  $null = Invoke-Tool $ff @('-hide_banner', '-encoders') { param($l) $out.Add($l) }
  $listed = $out -join "`n"
  $res = [ordered]@{ stamp = $stamp; x265 = [bool]($listed -match '\blibx265\b') }
  foreach ($e in 'nvenc', 'qsv', 'amf') {
    $tier = $null
    if ($listed -match "\bhevc_$e\b") {
      foreach ($t in 'full', 'basic') {
        $argv = @('-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=30', '-t', '1') +
          (Get-EncoderArgs $e 28 0 $t 'slow') + @('-f', 'null', '-')
        if ((Invoke-Tool $ff $argv $null).code -eq 0) { $tier = $t; break }
      }
    }
    $res[$e] = $tier
  }
  # NVENC AV1 (1.7.0): the tier the driver accepts, or $null.
  $res.av1_nvenc = $null
  if ($listed -match '\bav1_nvenc\b') {
    foreach ($t in 'uhq', 'uhq-lite', 'hq') {
      $argv = @('-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=30', '-t', '1') + (Get-Av1Args 40 0 $t) + @('-f', 'null', '-')
      if ((Invoke-Tool $ff $argv $null).code -eq 0) { $res.av1_nvenc = $t; break }
    }
  }
  $s.encoders = $res
  Write-State $s
  return $res
}

function Move-Result([string]$from, [string]$to) {
  if ($from -ne $to) { Move-Item -LiteralPath $from -Destination $to -Force }
}

# Re-encode the video to HEVC (audio copied). mode 'auto' only compresses when the video
# bitrate is over the limit; 'force' always tries. The original is kept when the saving is
# below minSavings %. The result always ends up at $m.output.
function Invoke-Compress($m) {
  $in = [string]$m.input
  $outPath = [string]$m.output
  try {
    $probe = Get-Probe $in
    $short = [math]::Min($probe.w, $probe.h)
    if ($short -le 0) { $short = [math]::Max($probe.w, $probe.h) }
    $limit = [int](Get-LimitKbps $short ([double]$m.limit720) ([double]$m.limit1080) ([double]$m.limit2160))
    # Audio above the limit is re-encoded to AAC at the target bitrate (with the video).
    $aLimit = $(if ([double]$m.audioLimit -gt 0) { [double]$m.audioLimit } else { 200 })
    $aTarget = $(if ([int]$m.audioTarget -gt 0) { [int]$m.audioTarget } else { 128 })
    $reAudio = ($m.audioCompress -ne $false) -and $probe.akbps -gt $aLimit
    $base = @{ rid = $m.rid; event = 'compressed'; vkbps = $probe.vkbps; limit = $limit; origSize = $probe.size
      akbps = $probe.akbps; reAudio = $reAudio; audioTarget = $aTarget }
    if ($m.mode -eq 'auto' -and $probe.vkbps -le $limit) {
      Move-Result $in $outPath
      Send ($base + @{ path = $outPath; size = $probe.size; outcome = 'under-limit' })
      return
    }

    $encs = Get-Encoders $false
    $choice = [string]$m.encoder
    if ($choice -eq 'auto' -or -not $choice) {
      $choice = 'x265'
      foreach ($e in 'nvenc', 'qsv', 'amf') { if ($encs.$e) { $choice = $e; break } }
    }
    $tier = $null
    if ($choice -ne 'x265') { $tier = $encs.$choice; if (-not $tier) { $choice = 'x265' } }
    $cap = [int][math]::Min($limit, [math]::Max(300.0, $probe.vkbps))
    # AV1 (1.7.0, the default): NVENC AV1 when the card has it and the encoder setting allows a GPU;
    # otherwise HEVC as before, and the result says why.
    $hevcChoice = $choice; $hevcTier = $tier
    $av1Why = $null
    if ([string]$m.codec -ne 'hevc') {
      if (-not $encs.av1_nvenc) { $av1Why = 'no AV1 encoder on this PC (needs an NVIDIA RTX 40/50)' }
      elseif (@('auto', 'nvenc', '') -notcontains [string]$m.encoder) { $av1Why = "the encoder setting is $([string]$m.encoder)" }
      else { $choice = 'av1_nvenc'; $tier = $encs.av1_nvenc }
    }

    $ff = Get-Ff 'ffmpeg'
    $tmp = "$outPath.mg-comp.mp4"
    # The compressed file is saved next to the original's name with "_comp" appended.
    $compPath = Get-UniquePath ([IO.Path]::Combine([IO.Path]::GetDirectoryName($outPath), [IO.Path]::GetFileNameWithoutExtension($outPath) + '_comp.mp4'))
    $state = @{ last = -1; dur = $probe.dur; frames = [double]$probe.frames; f = 0.0; t = 0.0; bytes = 0.0; kbps = 0
      orig = [double]$probe.size; min = [double]$m.minSavings; projected = 0.0; sent = 0; q = 0
      audio = $(if ($reAudio) { $aTarget * 1000 / 8 * $probe.dur } else { [double]$probe.audioBytes }) }
    $onLine = {
      param($l)
      if ($l -match '^frame=\s*(\d+)\s+fps=') {
        # Console status line: "frame= 1234 fps= 56 q=28.0 size=  12345KiB time=00:01:23.45 bitrate=1234.5kbits/s speed=1.9x"
        $state.f = [double]$Matches[1]
        if ($l -match 'size=\s*(\d+)\s*(?:kB|KiB)') { $state.bytes = [double]$Matches[1] * 1024 }
        if ($l -match 'time=(\d+):(\d+):([\d.]+)') { $state.t = [double]$Matches[1] * 3600 + [double]$Matches[2] * 60 + [double]$Matches[3] }
        if ($l -match 'bitrate=\s*([\d.]+)kbits') { $state.kbps = [int][double]$Matches[1] }
      } else {
        if ($l -match '^frame=(\d+)$') { $state.f = [double]$Matches[1]; return }
        if ($l -match '^out_time_(?:us|ms)=(\d+)') { $state.t = [double]$Matches[1] / 1e6; return }
        if ($l -match '^total_size=(\d+)') { $state.bytes = [double]$Matches[1]; return }
        if ($l -match '^bitrate=\s*([\d.]+)kbits') { $state.kbps = [int][double]$Matches[1]; return }
        if ($l -notmatch '^progress=') { return }
      }
      # Progress = encoded video frames / total. (out_time follows the copied audio, which
      # races ahead of the video encoder, so it is only a fallback.)
      if ($state.frames -gt 0) { $frac = [math]::Min(1.0, $state.f / $state.frames) }
      elseif ($state.dur -gt 0) { $frac = [math]::Min(1.0, $state.t / $state.dur) }
      else { return }
      $pct = [int][math]::Min(99.0, $frac * 100)
      $now = [Environment]::TickCount
      if ($pct -ne $state.last -or ($now - $state.sent) -ge 1000) {
        $state.last = $pct
        $state.sent = $now
        Send @{ rid = $m.rid; event = 'progress'; pct = $pct; kbps = $state.kbps }
      }
      # From 20% on, project the final size (audio is copied as-is, video scales with
      # progress); stop early if it won't save enough.
      if ($frac -ge 0.2 -and $state.bytes -gt 0) {
        $audioDone = $state.audio * $(if ($state.dur -gt 0) { [math]::Min(1.0, $state.t / $state.dur) } else { $frac })
        $state.projected = $state.audio + [math]::Max(0.0, $state.bytes - $audioDone) / $frac
        if ($state.projected -gt $state.orig * (1 - $state.min / 100)) { return 'abort' }
      }
    }
    $encode = {
      param($enc, $tr)
      if ($enc -eq 'av1_nvenc') { $q = Get-Av1Cq $short ([int]$m.av1Offset); $vArgs = Get-Av1Args $q $cap $tr; $tag = @() }
      else { $q = Get-Quality $enc ([string]$m.quality); $vArgs = Get-EncoderArgs $enc $q $cap $tr ([string]$m.x265Preset); $tag = @('-tag:v', 'hvc1') }
      $state.q = $q
      $audioArgs = $(if ($reAudio) { @('-c:a', 'aac', '-b:a', "${aTarget}k") } else { @('-c:a', 'copy') })
      # -fps_mode passthrough: keep every frame with its timestamp (MP4 output would otherwise
      # turn variable-frame-rate video, e.g. TikTok/Instagram/phone clips, into constant frame
      # rate by duplicating or dropping frames).
      $argv = @('-hide_banner', '-nostdin', '-y', '-v', 'error', '-i', $in, '-map', '0:v:0', '-map', '0:a?', '-fps_mode', 'passthrough') + $audioArgs +
        $vArgs + $tag + @('-movflags', '+faststart', '-map_metadata', '0', '-stats', '-stats_period', '0.5', '-progress', 'pipe:2', $tmp)
      return Invoke-Ffmpeg $ff $argv $onLine (Join-Path $Root 'last-compress.log')
    }
    $abortResult = {
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
      Move-Result $in $outPath
      $proj = [math]::Round((1 - $state.projected / $state.orig) * 100)
      Send ($base + @{ path = $outPath; size = $probe.size; outcome = 'aborted'; savedPct = $proj; encoder = $choice; codec = $(if ($choice -eq 'av1_nvenc') { 'av1' } else { 'hevc' }); cq = $state.q; av1Why = $av1Why })
    }
    $wasCancelled = {
      param($res)
      $mark = Join-Path $Root "cancel-$($res.pid)"
      if (-not (Test-Path -LiteralPath $mark)) { return $false }
      Remove-Item -LiteralPath $mark -Force -ErrorAction SilentlyContinue
      return $true
    }
    $cancelResult = {
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
      Move-Result $in $outPath
      Send ($base + @{ path = $outPath; size = $probe.size; outcome = 'cancelled' })
    }
    $r = & $encode $choice $tier
    if (& $wasCancelled $r) { & $cancelResult; return }
    if ($r.aborted) { & $abortResult; return }
    if ($r.code -ne 0 -and $choice -eq 'av1_nvenc') {
      # AV1 failed on this file: HEVC with the encoder it would have used.
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
      $av1Why = "AV1 failed: $(($r.err.Trim() -split "`r?`n" | Select-Object -Last 1) -join ' ')"
      $choice = $hevcChoice; $tier = $hevcTier
      $r = & $encode $choice $tier
      if (& $wasCancelled $r) { & $cancelResult; return }
      if ($r.aborted) { & $abortResult; return }
    }
    if ($r.code -ne 0 -and $choice -ne 'x265') {
      # GPU encoder failed on this file: fall back to the CPU.
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
      $choice = 'x265'
      $r = & $encode 'x265' $null
      if (& $wasCancelled $r) { & $cancelResult; return }
      if ($r.aborted) { & $abortResult; return }
    }
    if ($r.code -ne 0) {
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
      throw "ffmpeg failed: $(($r.err.Trim() -split "`r?`n" | Select-Object -Last 2) -join ' ')"
    }

    $newSize = (Get-Item -LiteralPath $tmp).Length
    $saved = [math]::Round((1 - $newSize / [double]$probe.size) * 100)
    if ($saved -lt [double]$m.minSavings) {
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
      Move-Result $in $outPath
      Send ($base + @{ path = $outPath; size = $probe.size; outcome = 'kept'; savedPct = $saved; encoder = $choice; codec = $(if ($choice -eq 'av1_nvenc') { 'av1' } else { 'hevc' }); cq = $state.q; av1Why = $av1Why })
      return
    }
    Move-Item -LiteralPath $tmp -Destination $compPath -Force
    Remove-Item -LiteralPath $in -Force -ErrorAction SilentlyContinue
    Send ($base + @{ path = $compPath; size = $newSize; outcome = 'compressed'; savedPct = $saved; encoder = $choice; codec = $(if ($choice -eq 'av1_nvenc') { 'av1' } else { 'hevc' }); cq = $state.q; av1Why = $av1Why })
  } catch {
    # Never lose the download: put the original where the user asked for it.
    if ((Test-Path -LiteralPath $in) -and -not (Test-Path -LiteralPath $outPath)) { Move-Result $in $outPath }
    elseif ((Test-Path -LiteralPath $in) -and $in -ne $outPath) { Move-Result $in $outPath }
    $size = $(if (Test-Path -LiteralPath $outPath) { (Get-Item -LiteralPath $outPath).Length } else { $null })
    Send @{ rid = $m.rid; event = 'compressed'; path = $outPath; size = $size; outcome = 'failed'; error = $_.Exception.Message }
  }
}

# ------------------------------------------------------------------ main loop

function Invoke-HostCommand($m) {
  switch ([string]$m.cmd) {
    'hello' { Get-Hello $m }
    'save-begin' {
      $p = Select-SavePath ([string]$m.name) ([string]$m.ext) ([string]$m.dir)
      if (-not $p) { Send @{ rid = $m.rid; event = 'cancelled' }; return }
      $target = $p
      if ($m.convert -eq 'mp3') {
        $target = "$p.mg-part.m4a"
        $temps[[string]$m.id] = $target
      } elseif ($m.stage) {
        # Will be compressed next: keep the original under a temporary name for now.
        $target = "$p.mg-src.mp4"
        $staged[[string]$m.id] = $target
      }
      $open[[string]$m.id] = [IO.File]::Open($target, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
      $paths[[string]$m.id] = $p
      Send @{ rid = $m.rid; event = 'save-ready'; path = $p }
    }
    'save-end' {
      $id = [string]$m.id
      $open[$id].Close(); $open.Remove($id)
      $p = $paths[$id]; $paths.Remove($id)
      $tmp = $temps[$id]
      if ($tmp) {
        $temps.Remove($id)
        try {
          $ff = Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
          if (-not $ff) { throw 'ffmpeg not found. Run install.bat from the MediaGrab helper folder.' }
          $q = [string]$m.mp3Quality
          $qa = $(if ($q -match '^\d+K$') { @('-b:a', $q.ToLower()) } else { @('-q:a', $(if ($q) { $q } else { '0' })) })
          $r = Invoke-Tool $ff.Source (@('-y', '-hide_banner', '-loglevel', 'error', '-i', $tmp, '-vn', '-c:a', 'libmp3lame') + $qa + @($p)) $null
          if ($r.code -ne 0) { throw "MP3 conversion failed: $($r.err.Trim())" }
        } finally {
          Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
      }
      $st = $staged[$id]
      if ($st) {
        $staged.Remove($id)
        Send @{ rid = $m.rid; event = 'saved'; path = $p; staged = $st; size = (Get-Item -LiteralPath $st).Length }
      } else {
        Send @{ rid = $m.rid; event = 'saved'; path = $p; size = (Get-Item -LiteralPath $p).Length }
      }
    }
    'save-abort' {
      $id = [string]$m.id
      if ($open[$id]) { $open[$id].Close(); $open.Remove($id) }
      if ($paths[$id]) { Remove-Item -LiteralPath $paths[$id] -Force -ErrorAction SilentlyContinue; $paths.Remove($id) }
      if ($temps[$id]) { Remove-Item -LiteralPath $temps[$id] -Force -ErrorAction SilentlyContinue; $temps.Remove($id) }
      if ($staged[$id]) { Remove-Item -LiteralPath $staged[$id] -Force -ErrorAction SilentlyContinue; $staged.Remove($id) }
      Send @{ rid = $m.rid; event = 'aborted' }
    }
    'ytdlp-info' { Invoke-Info $m }
    'ytdlp-download' { Invoke-Download $m }
    'ytdlp-update' { Invoke-Update $m }
    'compress' { Invoke-Compress $m }
    'encoders' { Send @{ rid = $m.rid; event = 'encoders'; encoders = (Get-Encoders ([bool]$m.force)) } }
    'kill' {
      # Stop a running ffmpeg / yt-dlp (and its children) started by a MediaGrab Helper.
      $proc = Get-Process -Id ([int]$m.pid) -ErrorAction SilentlyContinue
      if ($proc -and $proc.ProcessName -match '^(ffmpeg|ffprobe|yt-dlp|deno)$') {
        # Marker so the waiting helper treats the exit as a cancel (no CPU retry).
        try { [IO.File]::WriteAllText((Join-Path $Root "cancel-$([int]$m.pid)"), '') } catch {}
        $null = Invoke-Tool (Join-Path $env:WINDIR 'System32\taskkill.exe') @('/PID', [string]$m.pid, '/T', '/F') $null
      }
      Send @{ rid = $m.rid; event = 'killed' }
    }
    'open-file' {
      $p = [string]$m.path
      if (-not ($p -and (Test-Path -LiteralPath $p -PathType Leaf))) { throw 'File not found (moved or deleted?)' }
      Invoke-Item -LiteralPath $p
      Send @{ rid = $m.rid; event = 'opened' }
    }
    'open-folder' {
      $p = [string]$m.path
      if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$p`"" }
      else { Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$(Get-LastDir)`"" }
      Send @{ rid = $m.rid; event = 'opened' }
    }
    default { Send @{ rid = $m.rid; event = 'error'; error = "unknown command $($m.cmd)" } }
  }
}

while ($true) {
  $raw = Read-Message
  if ($null -eq $raw) { break }
  $rid = $null
  try {
    if ($raw.StartsWith('{"cmd":"save-chunk"')) {
      # Fast path for file data: {"cmd":"save-chunk","rid":"..","id":"..","data":"<base64>"}
      $rid = [regex]::Match($raw, '"rid":"([^"]+)"').Groups[1].Value
      $id = [regex]::Match($raw, '"id":"([^"]+)"').Groups[1].Value
      $i = $raw.IndexOf('"data":"') + 8
      $bytes = [Convert]::FromBase64String($raw.Substring($i, $raw.Length - $i - 2))
      $open[$id].Write($bytes, 0, $bytes.Length)
      Send @{ rid = $rid; event = 'ack' }
    } else {
      $m = $raw | ConvertFrom-Json
      $rid = $m.rid
      $script:currentRid = $rid
      $null = Invoke-HostCommand $m
      $script:currentRid = $null
    }
  } catch {
    Send @{ rid = $rid; event = 'error'; error = $_.Exception.Message }
  }
}
foreach ($fs in $open.Values) { try { $fs.Close() } catch {} }
