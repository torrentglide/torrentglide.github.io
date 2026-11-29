<#
  Sets up TorrentGlide's torrent service on Windows: downloads rqbit
  (https://github.com/ikatson/rqbit), checks it against the sha256 GitHub
  publishes for it, installs TorrentGlide's native messaging host
  (io.github.torrentglide) for Chrome, Edge, Brave, Vivaldi, Chromium and
  Firefox, and starts rqbit, whose HTTP API is then on http://127.0.0.1:3030.
  No administrator rights are needed.

  Nothing starts at logon. The extension asks the host to start rqbit when
  its page finds it not running, and rqbit runs until you sign out.
  Everything goes in %LOCALAPPDATA%\TorrentGlide; the browsers find the host
  through HKCU\Software\<browser>\NativeMessagingHosts\io.github.torrentglide.

    powershell -ExecutionPolicy Bypass -File install.ps1              install, update or repair, and start rqbit
    powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall   remove the host, its registrations and rqbit
    powershell -ExecutionPolicy Bypass -File install.ps1 -HostOnly    write the host and register it, nothing else
    powershell -ExecutionPolicy Bypass -File install.ps1 -RqbitExe <file>
                                         install that rqbit.exe, no download (TorrentGlide-Setup.exe)

  TorrentGlide's Start window runs it from the landing page's site:
    irm https://torrentglide.github.io/install.ps1 | iex
    & ([scriptblock]::Create((irm https://torrentglide.github.io/install.ps1))) -Uninstall

  Environment (optional), or the -Version parameter:
    TORRENTGLIDE_RQBIT_VERSION   rqbit release to install (default v9.1.0)
    TORRENTGLIDE_URL             where rqbit listens (default http://127.0.0.1:3030)
#>
param(
    [switch]$Uninstall,
    [switch]$HostOnly,
    [string]$RqbitExe,
    [string]$Version = $env:TORRENTGLIDE_RQBIT_VERSION
)

# A child scope, so `irm ... | iex` leaves the caller's session settings alone.
& {
    $ErrorActionPreference = 'Stop'
    # Invoke-WebRequest is very slow with a progress bar in Windows PowerShell.
    $ProgressPreference = 'SilentlyContinue'
    Set-StrictMode -Version 3.0
    # Windows PowerShell 5.1 can default to TLS 1.0, which GitHub refuses.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $Name = 'torrentglide'
    $HostName = 'io.github.torrentglide'
    $HostVersion = '1.0.0'
    $Repo = 'ikatson/rqbit'
    $DefaultVersion = 'v9.1.0'
    # Who may run the host: the Chrome Web Store's TorrentGlide (Edge, Brave
    # and Vivaldi install it from there too), and the Firefox add-on's gecko id.
    $ChromeOrigin = 'chrome-extension://ankgbfpkdlajgojmgijifehjbkfekhpb/'
    $FirefoxId = '@rangeglide'
    $AppDir = Join-Path $env:LOCALAPPDATA 'TorrentGlide'
    $Exe = Join-Path $AppDir 'rqbit.exe'
    $Download = Join-Path $AppDir 'rqbit.download.exe'
    $HostScript = Join-Path $AppDir 'torrentglide-host.ps1'
    $HostCmd = Join-Path $AppDir 'torrentglide-host.cmd'
    $Manifests = @{ chrome = (Join-Path $AppDir "$HostName.chrome.json"); firefox = (Join-Path $AppDir "$HostName.firefox.json") }
    $Log = Join-Path $AppDir 'rqbit.log'
    $FirewallRule = 'rqbit (TorrentGlide)'
    # Key: where the browser looks for native messaging hosts; Data: its
    # profile folder, there when it's installed.
    $Browsers = @(
        @{ Name = 'Chrome'; Kind = 'chrome'; Key = 'HKCU:\Software\Google\Chrome\NativeMessagingHosts'; Data = Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data' },
        @{ Name = 'Edge'; Kind = 'chrome'; Key = 'HKCU:\Software\Microsoft\Edge\NativeMessagingHosts'; Data = Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data' },
        @{ Name = 'Brave'; Kind = 'chrome'; Key = 'HKCU:\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts'; Data = Join-Path $env:LOCALAPPDATA 'BraveSoftware\Brave-Browser\User Data' },
        @{ Name = 'Vivaldi'; Kind = 'chrome'; Key = 'HKCU:\Software\Vivaldi\NativeMessagingHosts'; Data = Join-Path $env:LOCALAPPDATA 'Vivaldi\User Data' },
        @{ Name = 'Chromium'; Kind = 'chrome'; Key = 'HKCU:\Software\Chromium\NativeMessagingHosts'; Data = Join-Path $env:LOCALAPPDATA 'Chromium\User Data' },
        @{ Name = 'Firefox'; Kind = 'firefox'; Key = 'HKCU:\Software\Mozilla\NativeMessagingHosts'; Data = Join-Path $env:APPDATA 'Mozilla\Firefox' }
    )

    function Write-Status([string]$Message) { Write-Host "${Name}: $Message" }

    function Test-Elevated {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    function Get-RqbitVersion([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        try { return [string](& $Path --version) } catch { return $null }
    }

    # The release to install: its tag, download URL and published sha256
    # (empty when the GitHub API is out of reach).
    function Resolve-Release {
        $v = $Version
        if (-not $v) { $v = $DefaultVersion }
        $tag = 'v' + $v.TrimStart('v')
        $hash = $null
        try {
            $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$tag" -UseBasicParsing
            $asset = $release.assets | Where-Object { $_.name -eq 'rqbit.exe' } | Select-Object -First 1
            if (-not $asset) { throw "rqbit $tag has no rqbit.exe download" }
            if ($asset.PSObject.Properties['digest'] -and "$($asset.digest)" -like 'sha256:*') {
                $hash = "$($asset.digest)".Substring(7)
            } else {
                Write-Warning "GitHub has no sha256 for rqbit.exe, so the download isn't checked"
            }
        } catch [System.Net.WebException] {
            Write-Warning "couldn't reach the GitHub API ($($_.Exception.Message)), so the download can't be checked against its published sha256"
        }
        return @{ Tag = $tag; Url = "https://github.com/$Repo/releases/download/$tag/rqbit.exe"; Hash = $hash }
    }

    # Downloads and checks rqbit.exe; returns its path, or $null when the
    # installed one is already that version.
    function Get-Rqbit($Release) {
        $want = 'rqbit ' + $Release.Tag.TrimStart('v')
        if ((Get-RqbitVersion $Exe) -eq $want) {
            Write-Status "$want is already installed"
            return $null
        }
        New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
        Write-Status "downloading $($Release.Url)"
        try {
            Invoke-WebRequest -Uri $Release.Url -OutFile $Download -UseBasicParsing
        } catch {
            throw "couldn't download $($Release.Url): $($_.Exception.Message)"
        }
        if ($Release.Hash) {
            $actual = (Get-FileHash -LiteralPath $Download -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -ne $Release.Hash) {
                Remove-Item -LiteralPath $Download -Force
                throw "rqbit.exe doesn't match its published sha256 (expected $($Release.Hash), got $actual)"
            }
            Write-Status 'its sha256 matches the one GitHub published'
        }
        Unblock-File -LiteralPath $Download
        if ((Get-RqbitVersion $Download) -notmatch '^rqbit \d') {
            Remove-Item -LiteralPath $Download -Force
            throw "the downloaded rqbit.exe doesn't run on this system"
        }
        return $Download
    }

    # The same for -RqbitExe: a copy of it, or $null when the installed one is that same file.
    function Copy-Rqbit([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "there's no rqbit.exe at $Path" }
        if ((Test-Path -LiteralPath $Exe) -and (Get-FileHash -LiteralPath $Exe).Hash -eq (Get-FileHash -LiteralPath $Path).Hash) {
            Write-Status "$(Get-RqbitVersion $Exe) is already installed"
            return $null
        }
        New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
        Copy-Item -LiteralPath $Path -Destination $Download -Force
        if ((Get-RqbitVersion $Download) -notmatch '^rqbit \d') {
            Remove-Item -LiteralPath $Download -Force
            throw "$Path doesn't run on this system"
        }
        return $Download
    }

    # rqbit.exe processes running $Exe, and the headless conhost.exe hosting them.
    function Stop-OurRqbit {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'rqbit.exe' OR Name = 'conhost.exe'" | Where-Object {
                if ($_.Name -eq 'conhost.exe') { return "$($_.CommandLine)".IndexOf($Exe, [StringComparison]::OrdinalIgnoreCase) -ge 0 }
                return "$($_.ExecutablePath)" -eq $Exe
            })
        foreach ($proc in $procs) {
            try {
                Stop-Process -Id $proc.ProcessId -Force -ErrorAction Stop
                if ($proc.Name -eq 'rqbit.exe') { Write-Status "stopped rqbit (pid $($proc.ProcessId))" }
            } catch { }
        }
        if ($procs) {
            Wait-Process -Id ($procs | ForEach-Object { $_.ProcessId }) -Timeout 10 -ErrorAction SilentlyContinue
        }
    }

    # The browser runs torrentglide-host.cmd for each message TorrentGlide
    # sends, which runs this script. It finds rqbit.exe next to itself.
    $HostSource = @'
# TorrentGlide native messaging host io.github.torrentglide, written by
# install.ps1. The browser starts torrentglide-host.cmd, which runs this, for
# each message: 4 bytes of length, then that much JSON. It answers the same
# way and exits.
#
#   {"type":"ping"}   -> {"ok":true,"host":"<its version>","rqbit":"<rqbit's>"|null}
#   {"type":"start","url":"http://localhost:3030"}
#                     -> {"ok":true,"started":true|false,"version":"9.1.0"}
#                        {"ok":false,"error":"<code>","message":"<text>"}
#
# start creates `rqbit server start <Downloads>` through WMI when nothing
# answers at the address: the browser runs its hosts in a job object that
# ends their child processes with them, and WMI's aren't in it. rqbit runs
# until you sign out, through `conhost.exe --headless`, without a window.
#
# With TORRENTGLIDE_HOST_CLI=start it starts rqbit and says so on the console
# instead (install.ps1 does that).

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version 3.0
$Exe = Join-Path $PSScriptRoot 'rqbit.exe'
$Log = Join-Path $PSScriptRoot 'rqbit.log'
$Conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
$DefaultUrl = 'http://127.0.0.1:3030'
# rqbit's own crate logs a line per torrent every second at info.
$RustLog = 'info,rqbit=warn'

function Get-RqbitVersion {
    if (-not (Test-Path -LiteralPath $Exe)) { return $null }
    try { if ([string](& $Exe --version) -match '^rqbit (\S+)') { return $Matches[1] } } catch { }
    return $null
}

function Get-DownloadsFolder {
    try {
        $folders = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
        $path = $folders.'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($path) { return [Environment]::ExpandEnvironmentVariables($path).TrimEnd('\') }
    } catch { }
    return Join-Path $env:USERPROFILE 'Downloads'
}

# One argument of a Windows command line.
function ConvertTo-Argument([string]$Value) {
    if ($Value -and $Value -notmatch '[\s"]') { return $Value }
    return '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

# What rqbit listens on for a local http:// URL, or $null.
function ConvertTo-ListenAddress([string]$Url) {
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'http') { return $null }
    $h = $uri.Host
    if ($h -eq '[::1]') { return "[::1]:$($uri.Port)" }
    if ($h -eq 'localhost' -or $h.EndsWith('.localhost') -or $h -eq '127.0.0.1') { return "127.0.0.1:$($uri.Port)" }
    return $null
}

# rqbit's version when rqbit answers at $Addr, '' when something else does, $null when nothing does.
function Get-Answer([string]$Addr) {
    try {
        $body = (Invoke-WebRequest -Uri "http://$Addr/" -TimeoutSec 2 -UseBasicParsing).Content
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) { return '' }
        return $null
    } catch {
        return $null
    }
    try {
        $json = $body | ConvertFrom-Json
        if ($json.server -eq 'rqbit') { return "$($json.version)" }
    } catch { }
    return ''
}

function Start-Rqbit([string]$Url) {
    if (-not $Url) { $Url = $DefaultUrl }
    $addr = ConvertTo-ListenAddress $Url
    if (-not $addr) { return [ordered]@{ ok = $false; error = 'bad-url'; message = "not a local http:// address: $Url" } }
    $answer = Get-Answer $addr
    if ($answer) { return [ordered]@{ ok = $true; started = $false; version = $answer } }
    if ($null -ne $answer) { return [ordered]@{ ok = $false; error = 'port-taken'; message = "something other than rqbit answers at $addr" } }
    if (-not (Test-Path -LiteralPath $Exe)) {
        return [ordered]@{ ok = $false; error = 'no-rqbit'; message = "rqbit.exe isn't installed in $PSScriptRoot; run install.ps1 again" }
    }
    $downloads = Get-DownloadsFolder
    New-Item -ItemType Directory -Force -Path $downloads | Out-Null
    $port = [int]($addr -replace '^.*:', '')
    $logFile = $Log
    $own = @()
    $session = @()
    # Another port gets a peer port, a session and DHT of its own: with rqbit's
    # defaults it would want the port, session and DHT file of the rqbit on
    # 3030, and exit ("Address already in use") while that one runs.
    if ($port -ne ([Uri]$DefaultUrl).Port) {
        $peer = if ($port + 1210 -le 65535) { $port + 1210 } else { $port - 1210 }
        $logFile = Join-Path $PSScriptRoot "rqbit-$port.log"
        $own = @('--listen-port', "$peer", '--disable-dht-persistence')
        $session = @('--persistence-location', (Join-Path $PSScriptRoot "sessions\$port"))
    }
    if (Test-Path -LiteralPath $logFile) { Move-Item -LiteralPath $logFile -Destination "$logFile.1" -Force }
    $arguments = @($Conhost, '--headless', $Exe, '--log-file', $logFile, '--log-file-rust-log', $RustLog,
        '--http-api-listen-addr', $addr) + $own + @('server', 'start') + $session + @($downloads)
    $line = ($arguments | ForEach-Object { ConvertTo-Argument $_ }) -join ' '
    $startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
    $created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine = $line; CurrentDirectory = $PSScriptRoot; ProcessStartupInformation = $startup
    }
    if ($created.ReturnValue -ne 0) {
        return [ordered]@{ ok = $false; error = 'exited'; message = "Windows didn't start rqbit (Win32_Process.Create returned $($created.ReturnValue))" }
    }
    for ($i = 0; $i -lt 30; $i++) {
        $answer = Get-Answer $addr
        if ($answer) { return [ordered]@{ ok = $true; started = $true; version = $answer } }
        if (-not (Get-Process -Id $created.ProcessId -ErrorAction SilentlyContinue)) {
            $tail = if (Test-Path -LiteralPath $logFile) { (Get-Content -LiteralPath $logFile -Tail 3) -join ' ' } else { '' }
            return [ordered]@{ ok = $false; error = 'exited'; message = "rqbit stopped: $tail" }
        }
        Start-Sleep -Seconds 1
    }
    return [ordered]@{ ok = $false; error = 'not-answering'; message = "rqbit started but doesn't answer at $addr; see $logFile" }
}

function Read-Exactly($Stream, [int]$Count) {
    $buffer = New-Object byte[] $Count
    $read = 0
    while ($read -lt $Count) {
        $n = $Stream.Read($buffer, $read, $Count - $read)
        if ($n -le 0) { return $null }
        $read += $n
    }
    return , $buffer
}

function Send-Message($Reply) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Reply | ConvertTo-Json -Compress))
    $stdout = [Console]::OpenStandardOutput()
    $stdout.Write([BitConverter]::GetBytes([int]$bytes.Length), 0, 4)
    $stdout.Write($bytes, 0, $bytes.Length)
    $stdout.Flush()
}

if ($env:TORRENTGLIDE_HOST_CLI -eq 'start') {
    $result = Start-Rqbit $env:TORRENTGLIDE_HOST_URL
    if (-not $result.ok) {
        [Console]::Error.WriteLine($result.message)
        exit 1
    }
    if ($result.started) { "started rqbit $($result.version) (log: $Log)" } else { "rqbit $($result.version) is already running" }
    exit 0
}

try {
    $stdin = [Console]::OpenStandardInput()
    $length = Read-Exactly $stdin 4
    if ($null -eq $length) { exit 0 }
    $message = [Text.Encoding]::UTF8.GetString((Read-Exactly $stdin ([BitConverter]::ToInt32($length, 0)))) | ConvertFrom-Json
    $type = if ($message.PSObject.Properties['type']) { "$($message.type)" } else { '' }
    switch ($type) {
        'ping' { Send-Message ([ordered]@{ ok = $true; host = $HostVersion; rqbit = (Get-RqbitVersion) }) }
        'start' {
            $url = if ($message.PSObject.Properties['url']) { "$($message.url)" } else { '' }
            Send-Message (Start-Rqbit $url)
        }
        default { Send-Message ([ordered]@{ ok = $false; error = 'unknown-type'; message = "unknown message: $type" }) }
    }
} catch {
    Send-Message ([ordered]@{ ok = $false; error = 'host-error'; message = "$($_.Exception.Message)" })
}
'@

    function Write-HostFiles {
        New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
        [IO.File]::WriteAllText($HostScript, "`$HostVersion = '$HostVersion'`r`n" + $HostSource)
        [IO.File]::WriteAllText($HostCmd, "@echo off`r`nrem TorrentGlide native messaging host $HostName, written by install.ps1.`r`n" +
            "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"%~dp0torrentglide-host.ps1`" %*`r`n")
        foreach ($kind in 'chrome', 'firefox') {
            $manifest = [ordered]@{ name = $HostName; description = 'TorrentGlide: starts the torrent service (rqbit)'; path = $HostCmd; type = 'stdio' }
            if ($kind -eq 'chrome') { $manifest.allowed_origins = @($ChromeOrigin) } else { $manifest.allowed_extensions = @($FirefoxId) }
            [IO.File]::WriteAllText($Manifests[$kind], ($manifest | ConvertTo-Json))
        }
    }

    function Register-Host {
        $added = @()
        foreach ($browser in $Browsers) {
            if (-not (Test-Path -LiteralPath $browser.Data)) { continue }
            try {
                $key = "$($browser.Key)\$HostName"
                New-Item -Path $key -Force | Out-Null
                Set-Item -Path $key -Value $Manifests[$browser.Kind]
                $added += $browser.Name
            } catch {
                Write-Warning "couldn't add the host to $($browser.Name): $($_.Exception.Message)"
            }
        }
        if ($added.Count -gt 0) {
            Write-Status "installed the native messaging host $HostName for $($added -join ', ')"
        } else {
            Write-Warning 'found none of Chrome, Edge, Brave, Vivaldi, Chromium or Firefox; run this again after installing one'
        }
    }

    function Unregister-Host {
        foreach ($browser in $Browsers) {
            $key = "$($browser.Key)\$HostName"
            if (-not (Test-Path -Path $key)) { continue }
            Remove-Item -Path $key -Recurse -Force
            Write-Status "removed the native messaging host from $($browser.Name)"
        }
    }

    # Lets peers connect in. Only possible elevated; returns whether it did.
    function Set-FirewallRule {
        if (-not (Test-Elevated)) { return $false }
        # Drop every rule for this program first: dismissing Windows' firewall
        # prompt leaves block rules behind, and a block rule beats an allow rule.
        Get-NetFirewallApplicationFilter -Program $Exe -ErrorAction SilentlyContinue |
            Get-NetFirewallRule -ErrorAction SilentlyContinue |
            Remove-NetFirewallRule -ErrorAction SilentlyContinue
        New-NetFirewallRule -DisplayName $FirewallRule -Description 'Incoming BitTorrent peer connections for rqbit, added by TorrentGlide.' `
            -Direction Inbound -Program $Exe -Action Allow -Profile Any | Out-Null
        return $true
    }

    function Install-Service {
        if ($RqbitExe) {
            $newExe = Copy-Rqbit $RqbitExe
        } else {
            $newExe = Get-Rqbit (Resolve-Release)
        }
        if ($newExe) {
            Stop-OurRqbit
            # Antivirus scanners can hold a fresh .exe open for a moment.
            for ($i = 0; ; $i++) {
                try {
                    Move-Item -LiteralPath $newExe -Destination $Exe -Force
                    break
                } catch {
                    if ($i -ge 9) { throw "couldn't replace $($Exe): $($_.Exception.Message)" }
                    Start-Sleep -Seconds 1
                }
            }
        }
        $firewall = Set-FirewallRule
        Write-HostFiles
        Register-Host

        $env:TORRENTGLIDE_HOST_CLI = 'start'
        $env:TORRENTGLIDE_HOST_URL = $env:TORRENTGLIDE_URL
        try {
            & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $HostScript
            $code = $LASTEXITCODE
        } finally {
            Remove-Item Env:TORRENTGLIDE_HOST_CLI
            Remove-Item Env:TORRENTGLIDE_HOST_URL -ErrorAction SilentlyContinue
        }
        if ($code -ne 0) { throw "$(Get-RqbitVersion $Exe) is installed, but didn't start" }

        Write-Host "  folder     $AppDir"
        if (-not $firewall) {
            Write-Host '  firewall   no rule added (that needs an elevated PowerShell); Windows may ask once whether rqbit can accept incoming connections'
        }
        Write-Host '  uninstall  & ([scriptblock]::Create((irm https://torrentglide.github.io/install.ps1))) -Uninstall'
        Write-Status 'done. Nothing starts at logon: TorrentGlide starts rqbit when it needs it.'
    }

    function Uninstall-Service {
        Unregister-Host
        Stop-OurRqbit
        if (Get-NetFirewallRule -DisplayName $FirewallRule -ErrorAction SilentlyContinue) {
            if (Test-Elevated) {
                Remove-NetFirewallRule -DisplayName $FirewallRule
            } else {
                Write-Warning "the firewall rule '$FirewallRule' is still there; removing it needs an elevated PowerShell"
            }
        }
        Remove-Item -LiteralPath $Exe, $Download, $HostScript, $HostCmd, $Manifests.chrome, $Manifests.firefox, $Log, "$Log.1" -Force -ErrorAction SilentlyContinue
        # sessions\, the torrent lists of the rqbits on other ports than 3030, stays.
        Get-ChildItem -LiteralPath $AppDir -Filter 'rqbit-*.log*' -ErrorAction SilentlyContinue | Remove-Item -Force
        if ((Test-Path -LiteralPath $AppDir) -and -not (Get-ChildItem -LiteralPath $AppDir -Force)) {
            Remove-Item -LiteralPath $AppDir -Force
        }
        Write-Status "uninstalled. Downloaded files and rqbit's own session data were kept."
    }

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'install.ps1 is for Windows; on macOS and Linux, use install.sh'
    }
    if (-not [Environment]::Is64BitOperatingSystem) {
        throw 'rqbit only has a 64-bit Windows build'
    }
    if ($Uninstall) {
        Uninstall-Service
    } elseif ($HostOnly) {
        Write-HostFiles
        Register-Host
    } else {
        Install-Service
    }
}
