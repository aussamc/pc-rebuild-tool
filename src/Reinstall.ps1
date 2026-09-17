<#
.SYNOPSIS
    PC Rebuild reinstall tool. Pick apps from a catalog, install them silently with winget
    where possible, and download installers (or record manual links) where not.

.DESCRIPTION
    Runs on stock Windows 11 only: Windows PowerShell 5.1, winget (App Installer) and Windows Forms.
    Nothing else needs to be installed first.

    Every ticked app ends up installed, downloaded, or on a links page - never silently dropped.

    Catalog methods:
      winget - winget install (modes 1 and 3) / winget download (mode 2, and mode 3 when an install fails)
      store  - winget install from the msstore source
      url    - download the file at Url (in every mode; never auto-run)
      github - download the newest release asset of repo Id whose name matches Pattern (every mode)
      scrape - read the page at Url and download the first link matching Pattern (every mode)
      cmd    - shell command stored in the Url column, run in install mode (e.g. npm global)
      page   - needs a browser or sign-in: listed on the links page, using the Page column

    Optional columns: Pattern (regex for github/scrape) and Page (where a person gets the app by hand;
    used for page rows and as the fallback link when anything else fails).

.PARAMETER StagingRoot
    Where downloaded installers, the links page and logs go. Defaults to a local Downloads folder
    rather than OneDrive, so many GB of installers are never synced.

.PARAMETER Mode
    1 = Install now, 2 = Download only, 3 = Both. Prompts if omitted.

.PARAMETER CatalogPath
    Explicit catalog. Otherwise a catalog.csv beside Reinstall-vX.Y.Z.exe wins, then the bundled copy.

.PARAMETER IncludeRuntimes
    Start the picker with VC++ / .NET / DirectX runtime rows shown (hidden by default; they arrive as
    dependencies). They can also be toggled in the picker itself.

.PARAMETER ValidateCatalog
    Check every winget/Store ID, resolve every download, and test every link, without installing
    or downloading anything.

.PARAMETER NoOpen
    Do not open the links page or the downloads folder automatically.

.PARAMETER NoElevate
    Skip the automatic relaunch as Administrator.

.PARAMETER Select
    App names to process without opening the picker, e.g. -Select 'Git','7-Zip'. For scripted runs.

.PARAMETER NoPause
    Do not wait for Enter before closing. Implied when input is redirected.

.EXAMPLE
    Reinstall-vX.Y.Z.exe -Mode 2 -StagingRoot E:\Installers
    Stage installers onto a USB drive before wiping.

.EXAMPLE
    Reinstall-vX.Y.Z.exe -Mode 1 -Select 'Git','Visual Studio Code','7-Zip'
#>
[CmdletBinding()]
param(
    [string]$StagingRoot = (Join-Path $env:USERPROFILE 'Downloads\PC-Rebuild-Installers'),
    [ValidateSet('1', '2', '3')]
    [string]$Mode,
    [string]$CatalogPath,
    [switch]$IncludeRuntimes,
    [switch]$ValidateCatalog,
    [switch]$NoElevate,
    [string[]]$Select,
    [switch]$NoPause,
    [switch]$NoOpen
)

$ErrorActionPreference = 'Stop'
$RequiredColumns = @('Name', 'Category', 'Source', 'Method', 'Id', 'Url', 'Notes')
$ValidMethods = @('winget', 'store', 'url', 'github', 'scrape', 'cmd', 'page')
$DownloadMethods = @('url', 'github', 'scrape')
# Several vendor sites reject PowerShell's default user agent outright.
$BrowserUserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
# Stamped into Reinstall-vX.Y.Z.exe by the build and handed over by the launcher.
$ToolVersion = $env:PCREBUILD_VERSION
if (-not $ToolVersion) { $ToolVersion = 'dev' }

# Starting guesses, in seconds, for how long one app of each kind takes. Each is blended with the
# real durations measured during the run, so the time-remaining figures sharpen as apps finish.
$CategoryPriors = @{
    'winget-install'  = 90
    'winget-download' = 25
    'store-install'   = 60
    'download'        = 45
    'cmd'             = 30
    'link'            = 1
}

# Live state behind the two progress bars (whole run, current app). A hashtable so that functions can
# update it in place.
$Run = @{
    Categories     = @()
    Index          = 0
    Done           = 0
    RunTimer       = New-Object System.Diagnostics.Stopwatch
    AppTimer       = New-Object System.Diagnostics.Stopwatch
    AppName        = ''
    Verb           = ''
    Category       = ''
    Phase          = ''
    Expected       = 0.0
    AppPercent     = 0
    RunPercent     = 0
    InstallerBytes = 0L
    LastDraw       = -100000L
    Durations      = @{}
    SpeedBytes     = 0.0
    SpeedSeconds   = 0.0
    InstallMB      = 0.0
    InstallSeconds = 0.0
}

function Write-Banner {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
}

function Test-CanPrompt {
    return (-not $NoPause -and -not [Console]::IsInputRedirected)
}

function Wait-BeforeExit {
    # A double-clicked window closes instantly otherwise, before the summary can be read.
    if (-not (Test-CanPrompt)) { return }
    Write-Host ''
    Read-Host 'Press Enter to close' | Out-Null
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-SafeName {
    param([string]$Name)
    $invalid = [IO.Path]::GetInvalidFileNameChars()
    $clean = -join ($Name.ToCharArray() | ForEach-Object { if ($invalid -contains $_) { '_' } else { $_ } })
    return $clean.Trim()
}

function Invoke-Winget {
    # winget reports failure through its exit code rather than throwing, so capture both.
    param([string[]]$Arguments)
    $output = & winget @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function Get-WingetFailureDetail {
    param($Result)
    $lines = $Result.Output -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '^[\s\-\\|/]+$' -and $_ -notmatch '\d+(\.\d+)? ?[KMG]?B /' }
    $last = $lines | Select-Object -Last 1
    if (-not $last) { $last = 'no output' }
    return ('exit {0}: {1}' -f $Result.ExitCode, $last.Trim())
}

function Test-Link {
    # Returns State ok | blocked | dead. Only a missing page or unreachable host counts as dead:
    # 401/403/429 are usually bot protection (e.g. a Cloudflare challenge) in front of a page that
    # exists, and reporting those as broken would make the check cry wolf.
    param([string]$Url)
    $code = 0
    $message = ''
    $status = $null
    foreach ($verb in @('HEAD', 'GET')) {
        $response = $null
        try {
            $request = [System.Net.HttpWebRequest]::Create($Url)
            $request.Method = $verb
            $request.UserAgent = $BrowserUserAgent
            $request.Timeout = 20000
            $request.AllowAutoRedirect = $true
            # GetResponse returns once headers arrive, and closing it skips the body, so checking
            # an installer URL does not download the installer.
            $response = $request.GetResponse()
            return [pscustomobject]@{ State = 'ok'; Detail = '' }
        }
        catch [System.Net.WebException] {
            $message = $_.Exception.Message
            $status = $_.Exception.Status
            if ($_.Exception.Response) {
                $code = [int]$_.Exception.Response.StatusCode
                $_.Exception.Response.Close()
            }
            # A missing page won't appear on a retry; keep the 404 message rather than the GET error.
            if ($code -eq 404 -or $code -eq 410) { break }
        }
        catch {
            $message = $_.Exception.Message
        }
        finally {
            if ($response) { $response.Close() }
        }
    }

    $unreachable = @('NameResolutionFailure', 'ConnectFailure')
    if ($code -eq 404 -or $code -eq 410 -or ($code -eq 0 -and $unreachable -contains "$status")) {
        return [pscustomobject]@{ State = 'dead'; Detail = $message }
    }
    return [pscustomobject]@{ State = 'blocked'; Detail = $message }
}

function Format-Eta {
    param([double]$Seconds)
    if ($Seconds -lt 5) { return 'a few seconds' }
    if ($Seconds -lt 55) { return 'about {0} sec' -f ([int][Math]::Ceiling($Seconds / 5) * 5) }
    $minutes = [int][Math]::Ceiling($Seconds / 60)
    if ($minutes -lt 60) { return 'about {0} min' -f $minutes }
    $hours = [int][Math]::Floor($minutes / 60)
    $minutes = $minutes % 60
    if ($minutes -eq 0) { return 'about {0} h' -f $hours }
    return 'about {0} h {1} min' -f $hours, $minutes
}

function Get-RunCategory {
    param($Row)
    if ($Row.Method -eq 'winget') {
        if ($doInstall) { return 'winget-install' }
        return 'winget-download'
    }
    if ($Row.Method -eq 'store' -and $doInstall) { return 'store-install' }
    if ($DownloadMethods -contains $Row.Method) { return 'download' }
    if ($Row.Method -eq 'cmd' -and $doInstall) { return 'cmd' }
    return 'link'
}

function Get-CategoryEstimate {
    param([string]$Category)
    $prior = [double]$CategoryPriors[$Category]
    $samples = $Run.Durations[$Category]
    if (-not $samples -or $samples.Count -eq 0) { return $prior }
    # The prior counts as one extra sample, so one unusually quick app can't collapse the estimate.
    $sum = $prior
    foreach ($sample in $samples) { $sum += $sample }
    return $sum / (1 + $samples.Count)
}

function Get-NetworkSpeed {
    # Bytes per second, measured from downloads finished during this run.
    if ($Run.SpeedSeconds -ge 2) { return [Math]::Max(100KB, $Run.SpeedBytes / $Run.SpeedSeconds) }
    return 5MB
}

function Get-InstallEstimate {
    # Seconds to install once downloaded, scaled by installer size and learned during the run.
    # Starts at 0.4 s per MB, weighted as if 50 MB of installs had already been seen at that rate.
    param([long]$Bytes)
    if ($Bytes -le 0) { return 45.0 }
    $rate = ($Run.InstallSeconds + 20) / ($Run.InstallMB + 50)
    return [Math]::Max(10.0, ($Bytes / 1MB) * $rate)
}

function Get-RemoteSize {
    param([string]$Url)
    $response = $null
    try {
        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.Method = 'HEAD'
        $request.UserAgent = $BrowserUserAgent
        $request.Timeout = 5000
        $response = $request.GetResponse()
        return [long]$response.ContentLength
    }
    catch {
        return -1L
    }
    finally {
        if ($response) { $response.Close() }
    }
}

function Get-BarText {
    # PowerShell 5.1 always draws its own bar with 'o', so the bars are built here instead. The block
    # characters come from their code points because a BOM-less .ps1 is read as ANSI in 5.1.
    param([int]$Percent)
    $width = 50
    try {
        $width = [Math]::Max(20, [Math]::Min(60, $Host.UI.RawUI.WindowSize.Width - 20))
    }
    catch {
        # No console to measure (redirected output); the default width is fine.
    }
    $filled = [int][Math]::Round($width * $Percent / 100)
    return ([string]::new([char]0x2588, $filled) + [string]::new([char]0x2591, $width - $filled) + (' {0,3}%' -f $Percent))
}

function Show-RunProgress {
    # Two bars: the whole run, and the current app nested under it. Redrawn at most twice a second.
    param([switch]$Force)
    if ($Run.Index -le 0) { return }
    $ProgressPreference = 'Continue'
    $now = $Run.RunTimer.ElapsedMilliseconds
    if (-not $Force -and $now - $Run.LastDraw -lt 500) { return }
    $Run.LastDraw = $now

    $appElapsed = $Run.AppTimer.Elapsed.TotalSeconds
    $appRemaining = $Run.Expected - $appElapsed
    $overdue = ($appRemaining -le 0)
    if ($overdue) { $appRemaining = 0 }

    $future = 0.0
    for ($i = $Run.Index; $i -lt $Run.Categories.Count; $i++) { $future += Get-CategoryEstimate $Run.Categories[$i] }

    $runElapsed = $Run.RunTimer.Elapsed.TotalSeconds
    $runRemaining = $appRemaining + $future
    # Estimates can grow (say, once an installer turns out to be large), but a bar that slides backwards
    # looks broken, so both bars only ever move forward.
    $runPercent = [int][Math]::Min(99, 100 * $runElapsed / [Math]::Max(1, $runElapsed + $runRemaining))
    $runPercent = [Math]::Max($Run.RunPercent, $runPercent)
    $Run.RunPercent = $runPercent
    $runStatus = 'App {0} of {1}   |   {2} finished   |   {3} left for everything' -f $Run.Index, $Run.Categories.Count, $Run.Done, (Format-Eta $runRemaining)
    # No -PercentComplete, which would add PowerShell's own 'o' bar; the block bar goes in CurrentOperation.
    Write-Progress -Id 1 -Activity ('PC Rebuild {0} - {1} app(s)' -f $ToolVersion, $Run.Categories.Count) -Status $runStatus -CurrentOperation (Get-BarText $runPercent)

    $appPercent = [int][Math]::Min(99, 100 * $appElapsed / [Math]::Max(1, $Run.Expected))
    $appPercent = [Math]::Max($Run.AppPercent, $appPercent)
    $Run.AppPercent = $appPercent
    $appStatus = $Run.Phase
    if ($overdue) { $appStatus += '   |   taking a little longer than expected' }
    else { $appStatus += '   |   ' + (Format-Eta $appRemaining) + ' left' }
    Write-Progress -Id 2 -ParentId 1 -Activity ('{0} {1}' -f $Run.Verb, $Run.AppName) -Status $appStatus -CurrentOperation (Get-BarText $appPercent)
}

function Start-AppProgress {
    param($Row)
    $Run.AppName = $Row.Name
    $Run.Category = $Run.Categories[$Run.Index - 1]
    $verbs = @{
        'winget-install'  = 'Installing'
        'winget-download' = 'Downloading'
        'store-install'   = 'Installing from the Microsoft Store:'
        'download'        = 'Downloading'
        'cmd'             = 'Running the command for'
        'link'            = 'Adding a link for'
    }
    $Run.Verb = $verbs[$Run.Category]
    $Run.Phase = 'Starting'
    $Run.Expected = Get-CategoryEstimate $Run.Category
    $Run.AppPercent = 0
    $Run.InstallerBytes = 0L
    $Run.AppTimer.Restart()
    Show-RunProgress -Force
}

function Set-AppPhase {
    # Describes what the current app is doing and, when known, how much longer it should take.
    param([string]$Phase, [double]$RemainingSeconds = -1)
    $Run.Phase = $Phase
    if ($RemainingSeconds -ge 0) { $Run.Expected = $Run.AppTimer.Elapsed.TotalSeconds + $RemainingSeconds }
    Show-RunProgress -Force
}

function Complete-AppProgress {
    $elapsed = $Run.AppTimer.Elapsed.TotalSeconds
    if (-not $Run.Durations.ContainsKey($Run.Category)) {
        $Run.Durations[$Run.Category] = New-Object System.Collections.Generic.List[double]
    }
    $Run.Durations[$Run.Category].Add($elapsed)
    $Run.Done++
    Show-RunProgress -Force
}

function ConvertTo-CommandLine {
    # Quotes arguments using the Windows command-line rules, where backslashes only matter before a quote.
    param([string[]]$Arguments)
    $parts = foreach ($arg in $Arguments) {
        if ($arg.Length -gt 0 -and $arg -notmatch '[\s"]') { $arg; continue }
        $builder = [System.Text.StringBuilder]::new('"')
        $backslashes = 0
        foreach ($ch in $arg.ToCharArray()) {
            if ($ch -eq [char]'\') { $backslashes++; continue }
            if ($ch -eq [char]'"') { [void]$builder.Append([char]'\', $backslashes * 2 + 1).Append([char]'"') }
            else { [void]$builder.Append([char]'\', $backslashes).Append($ch) }
            $backslashes = 0
        }
        [void]$builder.Append([char]'\', $backslashes * 2).Append([char]'"')
        $builder.ToString()
    }
    return ($parts -join ' ')
}

function Invoke-LiveProcess {
    # Runs a program while keeping the progress bars moving, instead of blocking silently until it exits.
    # With -Winget, its output is read for phase changes (downloading, verified, installing).
    param([string]$FilePath, [string[]]$Arguments, [string]$RawArguments, [switch]$Winget)

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    if ($RawArguments) { $startInfo.Arguments = $RawArguments } else { $startInfo.Arguments = ConvertTo-CommandLine $Arguments }
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $process = [System.Diagnostics.Process]::Start($startInfo)
    $errorTask = $process.StandardError.ReadToEndAsync()
    $lines = New-Object System.Collections.Generic.List[string]
    $downloadStarted = -1.0
    $installStarted = -1.0
    # By command rather than app category: mode 3 runs "winget download" for an app whose install failed.
    $isInstall = ($Arguments.Count -gt 0 -and $Arguments[0] -eq 'install')

    $pending = $process.StandardOutput.ReadLineAsync()
    while ($true) {
        if ($pending.Wait(250)) {
            $line = $pending.Result
            if ($null -eq $line) { break }
            $lines.Add($line)
            if ($Winget) {
                if ($line -match '^\s*Downloading (https?://\S+)') {
                    # winget prints no byte progress when its output is captured, so size the file
                    # ourselves and estimate from the connection speed measured so far.
                    $size = Get-RemoteSize $matches[1]
                    $Run.InstallerBytes = $size
                    $downloadStarted = $Run.AppTimer.Elapsed.TotalSeconds
                    $afterDownload = 2.0
                    if ($isInstall) { $afterDownload = Get-InstallEstimate $size }
                    if ($size -gt 0) {
                        Set-AppPhase ('Downloading the installer ({0})' -f (Format-Size $size)) ($size / (Get-NetworkSpeed) + $afterDownload)
                    }
                    else {
                        Set-AppPhase 'Downloading the installer' (20 + $afterDownload)
                    }
                }
                elseif ($line -match 'Successfully verified installer hash') {
                    $now = $Run.AppTimer.Elapsed.TotalSeconds
                    # Under 2 s means it came from cache, which says nothing about the connection.
                    if ($downloadStarted -ge 0 -and $Run.InstallerBytes -gt 0 -and ($now - $downloadStarted) -ge 2) {
                        $Run.SpeedBytes += $Run.InstallerBytes
                        $Run.SpeedSeconds += ($now - $downloadStarted)
                    }
                    if ($isInstall) {
                        $installStarted = $now
                        Set-AppPhase 'Installing' (Get-InstallEstimate $Run.InstallerBytes)
                    }
                    else {
                        Set-AppPhase 'Saving the installer' 2
                    }
                }
                elseif ($line -match 'Starting package install' -and $installStarted -lt 0) {
                    $installStarted = $Run.AppTimer.Elapsed.TotalSeconds
                    Set-AppPhase 'Installing'
                }
            }
            $pending = $process.StandardOutput.ReadLineAsync()
        }
        Show-RunProgress
    }
    $process.WaitForExit()

    if ($Winget -and $process.ExitCode -eq 0 -and $installStarted -ge 0 -and $Run.InstallerBytes -gt 0) {
        $Run.InstallMB += $Run.InstallerBytes / 1MB
        $Run.InstallSeconds += $Run.AppTimer.Elapsed.TotalSeconds - $installStarted
    }

    $output = ($lines -join "`n") + "`n" + $errorTask.Result
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output }
}

function Invoke-WingetLive {
    param([string[]]$Arguments)
    return Invoke-LiveProcess -FilePath $WingetPath -Arguments $Arguments -Winget
}

function Get-ActionLabel {
    # What the picker shows instead of the internal method name.
    param([string]$Method)
    if ($Method -eq 'winget') { return 'Install' }
    if ($Method -eq 'store') { return 'Install (Store)' }
    if ($Method -eq 'cmd') { return 'Run command' }
    if ($Method -eq 'page') { return 'Link only' }
    return 'Download'
}

function Get-HtmlText {
    param($Text)
    return [System.Net.WebUtility]::HtmlEncode([string]$Text)
}

function Open-UserFile {
    # Going through explorer.exe hands the file to the normal, non-elevated shell. Opening it directly
    # from this elevated process would start the browser as Administrator, and sign-ins with it.
    param([string]$Path)
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"{0}"' -f $Path)
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    return '{0:N1} MB' -f ($Bytes / 1MB)
}

function Get-WingetHomepage {
    param([string]$Id)
    $r = Invoke-Winget @('show', '--id', $Id, '-e', '--accept-source-agreements', '--disable-interactivity')
    foreach ($key in @('Homepage', 'Publisher Url', 'Publisher Support Url')) {
        $match = [regex]::Match($r.Output, "(?m)^\s*$key\s*:\s*(https?://\S+)")
        if ($match.Success) { return $match.Groups[1].Value }
    }
    return 'https://winstall.app/apps/' + $Id
}

function Get-FallbackLink {
    # Where a person should go to get an app by hand.
    param($Row)
    if ($Row.Page) { return $Row.Page }
    if ($Row.Method -eq 'store') { return 'https://apps.microsoft.com/detail/' + $Row.Id }
    if ($Row.Method -eq 'github') { return 'https://github.com/{0}/releases/latest' -f $Row.Id }
    if ($Row.Method -eq 'winget') { return Get-WingetHomepage $Row.Id }
    if ($Row.Method -eq 'cmd') { return '' }
    # page rows without a Page column, url rows, and scrape rows (whose Url is a human download page).
    return $Row.Url
}

function Resolve-DownloadUrl {
    # Finds the current installer at run time, so the catalog never pins a version that goes stale.
    param($Row)
    $ProgressPreference = 'SilentlyContinue'

    if ($Row.Method -eq 'url') { return $Row.Url }

    if ($Row.Method -eq 'github') {
        $api = 'https://api.github.com/repos/{0}/releases?per_page=20' -f $Row.Id
        try {
            $releases = Invoke-RestMethod -Uri $api -UserAgent 'pc-rebuild-tool' -TimeoutSec 30
        }
        catch {
            throw "could not read GitHub releases for $($Row.Id): $($_.Exception.Message)"
        }
        # Search recent releases rather than only /latest: some repos publish other products too.
        foreach ($release in $releases) {
            if ($release.draft -or $release.prerelease) { continue }
            foreach ($asset in $release.assets) {
                if ($asset.name -match $Row.Pattern) { return $asset.browser_download_url }
            }
        }
        throw "no file matching '$($Row.Pattern)' in recent releases of $($Row.Id)"
    }

    if ($Row.Method -eq 'scrape') {
        $page = Invoke-WebRequest -Uri $Row.Url -UseBasicParsing -UserAgent $BrowserUserAgent -TimeoutSec 30
        $html = [System.Net.WebUtility]::HtmlDecode($page.Content)
        $match = [regex]::Match($html, $Row.Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $match.Success) { throw "the download link was not found on $($Row.Url) - the site may have changed" }
        return ([Uri]::new([Uri]$Row.Url, $match.Value)).AbsoluteUri
    }

    throw "$($Row.Method) rows have no download"
}

function Get-DownloadFileName {
    param($Response, [string]$Label)
    $name = $null
    $disposition = $Response.Headers['Content-Disposition']
    if ($disposition) {
        $match = [regex]::Match($disposition, "filename\*\s*=\s*[^']*'[^']*'([^;]+)", 'IgnoreCase')
        if ($match.Success) {
            $name = [Uri]::UnescapeDataString($match.Groups[1].Value.Trim('"', ' '))
        }
        else {
            $match = [regex]::Match($disposition, 'filename\s*=\s*"?([^";]+)"?', 'IgnoreCase')
            if ($match.Success) { $name = $match.Groups[1].Value.Trim() }
        }
    }
    if (-not $name) {
        # After redirects, so signed CDN links still yield the real file name.
        $name = [Uri]::UnescapeDataString([IO.Path]::GetFileName($Response.ResponseUri.AbsolutePath))
    }
    if ($name) { $name = Get-SafeName ([IO.Path]::GetFileName($name)) }
    if (-not $name -or $name -notmatch '\.[A-Za-z0-9]{2,4}$') {
        $extension = '.exe'
        if ($Response.ContentType -match 'zip') { $extension = '.zip' }
        elseif ($Response.ContentType -match 'msi') { $extension = '.msi' }
        $name = (Get-SafeName $Label) + $extension
    }
    return $name
}

function Save-Download {
    # Streams to disk, feeding real bytes into the progress bars. Invoke-WebRequest -OutFile is
    # unusably slow in Windows PowerShell 5.1 for installers of several hundred MB.
    param([string]$Url, [string]$Folder, [string]$Label)
    New-Item -ItemType Directory -Force -Path $Folder | Out-Null

    $request = [System.Net.HttpWebRequest]::Create([Uri]$Url)
    $request.UserAgent = $BrowserUserAgent
    $request.AllowAutoRedirect = $true
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 300000
    $response = $request.GetResponse()
    try {
        if ($response.ContentType -match '^text/html') {
            throw 'the site returned a web page instead of a file (it probably needs a browser or a sign-in)'
        }
        $target = Join-Path $Folder (Get-DownloadFileName $response $Label)
        $total = $response.ContentLength
        if ($total -gt 0 -and (Test-Path -LiteralPath $target) -and (Get-Item -LiteralPath $target).Length -eq $total) {
            return [pscustomobject]@{ Path = $target; Reused = $true }
        }

        $partial = $target + '.partial'
        $inStream = $response.GetResponseStream()
        $outStream = [IO.File]::Create($partial)
        $done = 0L
        # Unpacking a zip afterwards takes a little extra time of its own.
        $afterDownload = 0.0
        if ([IO.Path]::GetExtension($target) -eq '.zip' -and $total -gt 0) { $afterDownload = 2 + ($total / 1MB) * 0.05 }
        if ($total -gt 0) {
            Set-AppPhase ('Downloading {0}' -f (Format-Size $total)) ($total / (Get-NetworkSpeed) + $afterDownload)
        }
        try {
            $buffer = New-Object byte[] 262144
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $lastReport = -1000
            while (($read = $inStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $outStream.Write($buffer, 0, $read)
                $done += $read
                if ($timer.ElapsedMilliseconds - $lastReport -ge 500) {
                    $lastReport = $timer.ElapsedMilliseconds
                    $seconds = $timer.Elapsed.TotalSeconds
                    $speed = $done / [Math]::Max(0.5, $seconds)
                    if ($total -gt 0) {
                        # Real bytes: use this download's own speed once it has run long enough to be steady.
                        $rate = Get-NetworkSpeed
                        if ($seconds -ge 3) { $rate = $speed }
                        $phase = 'Downloading: {0} of {1} at {2}/s' -f (Format-Size $done), (Format-Size $total), (Format-Size $speed)
                        Set-AppPhase $phase (($total - $done) / [Math]::Max(1, $rate) + $afterDownload)
                    }
                    else {
                        Set-AppPhase ('Downloading: {0} so far at {1}/s (size unknown)' -f (Format-Size $done), (Format-Size $speed))
                    }
                }
            }
            if ($timer.Elapsed.TotalSeconds -ge 2) {
                $Run.SpeedBytes += $done
                $Run.SpeedSeconds += $timer.Elapsed.TotalSeconds
            }
        }
        finally {
            $outStream.Dispose()
            $inStream.Dispose()
        }

        if ($total -gt 0 -and $done -ne $total) {
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            throw ('the download was cut short ({0} of {1})' -f (Format-Size $done), (Format-Size $total))
        }
        Move-Item -LiteralPath $partial -Destination $target -Force
        return [pscustomobject]@{ Path = $target; Reused = $false }
    }
    finally {
        $response.Close()
    }
}

function Expand-DownloadedZip {
    # Unpacks next to the zip and removes the zip, leaving just the installer files.
    param([string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $target = Join-Path (Split-Path -Parent $ZipPath) ([IO.Path]::GetFileNameWithoutExtension($ZipPath))
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
    [IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $target)
    Remove-Item -LiteralPath $ZipPath -Force
    return $target
}

function Save-WingetInstaller {
    # Returns the folder the installer was saved to, or $null if winget could not download it.
    param($Row)
    $dest = Join-Path $StagingRoot (Get-SafeName $Row.Name)
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Write-Host '  downloading installer...' -ForegroundColor Gray
    $script:LastWingetError = ''
    # One retry: winget downloads occasionally fail on a network or Delivery Optimization hiccup
    # and succeed straight away when run again.
    foreach ($attempt in 1, 2) {
        $r = Invoke-WingetLive @('download', '--id', $Row.Id, '-e', '-d', $dest,
            '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
        if ($r.ExitCode -eq 0) {
            Write-Host "  downloaded -> $dest" -ForegroundColor Green
            return $dest
        }
        $script:LastWingetError = Get-WingetFailureDetail $r
        if ($attempt -eq 1) {
            Write-Host "  download failed ($($script:LastWingetError)) - trying once more" -ForegroundColor Yellow
            Set-AppPhase 'Retrying the download'
        }
    }
    # Some packages forbid downloading the installer outside an install.
    Write-Host ('  could not download - {0}' -f $script:LastWingetError) -ForegroundColor Yellow
    if (-not (Get-ChildItem -LiteralPath $dest -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
    }
    return $null
}

function Write-LinksPage {
    # A local HTML page rather than a dialog: it stays open while installs run, and every link opens
    # in the browser where the sign-in happens.
    param([object[]]$Items, [string]$Path)

    $css = @'
:root { --bg:#f5f6f8; --card:#ffffff; --text:#1b1f24; --muted:#5d6672; --line:#e2e5ea; --accent:#0b62d6; --accent-text:#ffffff; --code:#eef1f5; }
@media (prefers-color-scheme: dark) {
  :root { --bg:#111418; --card:#1a1f26; --text:#e7e9ec; --muted:#9aa3ae; --line:#2b313a; --accent:#5aa2ff; --accent-text:#0a1422; --code:#232a33; }
}
* { box-sizing:border-box; }
body { margin:0; background:var(--bg); color:var(--text); font:15px/1.5 "Segoe UI Variable Text","Segoe UI",system-ui,sans-serif; }
main { max-width:780px; margin:40px auto; padding:0 16px; }
h1 { font-size:1.6rem; margin:0 0 6px; }
.lede { color:var(--muted); margin:0 0 4px; }
.meta { color:var(--muted); font-size:.85rem; margin:0 0 20px; overflow-wrap:anywhere; }
.progress { font-weight:600; margin:0 0 8px; }
ol { list-style:none; margin:0; padding:0; }
li { display:grid; grid-template-columns:auto 1fr auto; gap:2px 12px; align-items:center; background:var(--card);
     border:1px solid var(--line); border-radius:10px; padding:14px 16px; margin:0 0 10px; }
li input { width:20px; height:20px; accent-color:var(--accent); margin:0; cursor:pointer; }
.title { display:flex; flex-wrap:wrap; align-items:baseline; gap:4px 10px; }
.name { font-weight:600; }
.category { font-size:.78rem; color:var(--muted); border:1px solid var(--line); border-radius:99px; padding:0 8px; }
.detail { grid-column:2 / 4; color:var(--muted); font-size:.9rem; margin:0; }
.button { background:var(--accent); color:var(--accent-text); text-decoration:none; font-weight:600; padding:8px 14px;
          border-radius:6px; white-space:nowrap; }
.button:hover { filter:brightness(1.08); }
.button:focus-visible { outline:3px solid var(--text); outline-offset:2px; }
code { background:var(--code); border-radius:4px; padding:2px 6px; font-family:Consolas,monospace; font-size:.9em; }
li.done .name { text-decoration:line-through; }
li.done { opacity:.55; }
@media (max-width:560px) { li { grid-template-columns:auto 1fr; } .button, .detail { grid-column:2; justify-self:start; } }
'@

    $js = @'
(function () {
  var items = [].slice.call(document.querySelectorAll('li[data-key]'));
  var counter = document.getElementById('progress');
  function read(key) { try { return localStorage.getItem(key) === '1'; } catch (e) { return false; } }
  function write(key, on) { try { if (on) { localStorage.setItem(key, '1'); } else { localStorage.removeItem(key); } } catch (e) {} }
  function update() {
    var done = items.filter(function (li) { return li.classList.contains('done'); }).length;
    counter.textContent = done + ' of ' + items.length + ' done';
  }
  items.forEach(function (li) {
    var box = li.querySelector('input');
    var key = 'pc-rebuild-done:' + li.getAttribute('data-key');
    box.checked = read(key);
    li.classList.toggle('done', box.checked);
    box.addEventListener('change', function () { li.classList.toggle('done', box.checked); write(key, box.checked); update(); });
  });
  update();
})();
'@

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">')
    [void]$sb.Append('<meta name="viewport" content="width=device-width, initial-scale=1">')
    [void]$sb.Append('<title>PC Rebuild - sign in and download</title><style>').Append($css).Append('</style></head><body><main>')
    [void]$sb.Append('<h1>Sign in and download</h1>')
    [void]$sb.Append('<p class="lede">These apps couldn&rsquo;t be installed or downloaded automatically. Open each link, sign in if asked, download the Windows version, then tick it off.</p>')
    [void]$sb.Append('<p class="meta">Updated ').Append((Get-HtmlText (Get-Date -Format 'd MMM yyyy, h:mm tt')))
    [void]$sb.Append(' &middot; Installers the tool downloaded are in <code>').Append((Get-HtmlText $StagingRoot)).Append('</code></p>')
    [void]$sb.Append('<p class="progress" id="progress"></p><ol>')

    foreach ($item in $Items) {
        $name = Get-HtmlText $item.Name
        [void]$sb.Append('<li data-key="').Append($name).Append('">')
        [void]$sb.Append('<input type="checkbox" aria-label="Done: ').Append($name).Append('">')
        [void]$sb.Append('<div class="title"><span class="name">').Append($name).Append('</span>')
        [void]$sb.Append('<span class="category">').Append((Get-HtmlText $item.Category)).Append('</span></div>')
        if ($item.Url -and $item.Url -match '^https?://') {
            [void]$sb.Append('<a class="button" target="_blank" rel="noopener noreferrer" href="').Append((Get-HtmlText $item.Url)).Append('">Open download page</a>')
        }
        else {
            [void]$sb.Append('<span></span>')
        }
        if ($item.Command) {
            [void]$sb.Append('<p class="detail">Command: <code>').Append((Get-HtmlText $item.Command)).Append('</code></p>')
        }
        [void]$sb.Append('<p class="detail">').Append((Get-HtmlText $item.Reason)).Append('</p>')
        if ($item.Notes) {
            [void]$sb.Append('<p class="detail">').Append((Get-HtmlText $item.Notes)).Append('</p>')
        }
        [void]$sb.Append('</li>')
    }

    [void]$sb.Append('</ol></main><script>').Append($js).Append('</script></body></html>')
    [IO.File]::WriteAllText($Path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
}

function Show-AppPicker {
    # Checkbox list built on Windows Forms, which ships with Windows. Replaces Out-GridView, whose
    # multi-select only works with Ctrl/Shift+click and gives no on-screen hint that it exists.
    param(
        [object[]]$Apps,
        [bool]$ShowRuntimes
    )

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    try {
        # Without this, Windows bitmap-stretches the window on scaled displays and it looks blurry.
        if (-not ('PcRebuild.NativeDpi' -as [type])) {
            Add-Type -Namespace PcRebuild -Name NativeDpi -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
        }
        [void][PcRebuild.NativeDpi]::SetProcessDPIAware()
    }
    catch {
        # Cosmetic only: the picker still works, just less crisply.
    }
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $viewAll = 'Everything'
    $viewInstalled = 'Apps from my old PC'
    $viewSuggested = 'Suggested extras'
    $viewTicked = 'Ticked so far'

    $checked = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    $form = New-Object System.Windows.Forms.Form
    $graphics = $form.CreateGraphics()
    $scale = $graphics.DpiX / 96.0
    $graphics.Dispose()
    function Get-Px([double]$Value) { return [int][Math]::Round($Value * $scale) }

    $form.Text = 'PC Rebuild ' + $ToolVersion + ' - choose programs'
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.Size = [System.Drawing.Size]::new((Get-Px 1150), (Get-Px 740))
    $form.MinimumSize = [System.Drawing.Size]::new((Get-Px 1000), (Get-Px 450))
    $form.ShowIcon = $false

    # --- Toolbar ---------------------------------------------------------------------------------
    $top = New-Object System.Windows.Forms.TableLayoutPanel
    $top.Dock = 'Top'
    $top.AutoSize = $true
    $top.Padding = [System.Windows.Forms.Padding]::new((Get-Px 8), (Get-Px 8), (Get-Px 8), 0)
    $top.RowCount = 1
    $top.ColumnCount = 8
    for ($c = 0; $c -lt 7; $c++) { [void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize))) }
    [void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    $searchLabel = New-Object System.Windows.Forms.Label
    $searchLabel.Text = 'Search'
    $searchLabel.AutoSize = $true

    $searchBox = New-Object System.Windows.Forms.TextBox
    $searchBox.Width = Get-Px 240

    $viewLabel = New-Object System.Windows.Forms.Label
    $viewLabel.Text = 'Show'
    $viewLabel.AutoSize = $true
    $viewLabel.Margin = [System.Windows.Forms.Padding]::new((Get-Px 14), 3, 3, 3)

    $viewCombo = New-Object System.Windows.Forms.ComboBox
    $viewCombo.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $viewCombo.Width = Get-Px 170
    [void]$viewCombo.Items.AddRange(@($viewAll, $viewInstalled, $viewSuggested, $viewTicked))
    $viewCombo.SelectedIndex = 0

    $runtimesBox = New-Object System.Windows.Forms.CheckBox
    $runtimesBox.Text = 'Include runtimes'
    $runtimesBox.AutoSize = $true
    $runtimesBox.Margin = [System.Windows.Forms.Padding]::new((Get-Px 14), 3, 3, 3)
    $runtimesBox.Checked = $ShowRuntimes

    $tickAllButton = New-Object System.Windows.Forms.Button
    $tickAllButton.Text = 'Tick all shown'
    $tickAllButton.AutoSize = $true
    $tickAllButton.Margin = [System.Windows.Forms.Padding]::new((Get-Px 14), 3, 3, 3)

    $untickAllButton = New-Object System.Windows.Forms.Button
    $untickAllButton.Text = 'Untick all shown'
    $untickAllButton.AutoSize = $true

    $column = 0
    foreach ($control in @($searchLabel, $searchBox, $viewLabel, $viewCombo, $runtimesBox, $tickAllButton, $untickAllButton)) {
        # Anchoring to Left only centres each control vertically within the toolbar row.
        $control.Anchor = [System.Windows.Forms.AnchorStyles]::Left
        $top.Controls.Add($control, $column, 0)
        $column++
    }

    $hint = New-Object System.Windows.Forms.Label
    $hint.Dock = 'Top'
    $hint.Height = Get-Px 30
    $hint.Padding = [System.Windows.Forms.Padding]::new((Get-Px 10), 0, 0, 0)
    $hint.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $hint.ForeColor = [System.Drawing.Color]::DimGray
    $hint.Text = 'Click a row to tick or untick it, then press Continue.   Install = done for you  |  Download = saved to your Downloads folder  |  Link only = you sign in and download it'

    # --- List ------------------------------------------------------------------------------------
    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    # Read-only for the user: every tick goes through the click handler, which keeps the grid and
    # the selection set in step and avoids the checkbox cell's commit-on-leave behaviour.
    $grid.ReadOnly = $true
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersVisible = $false
    $grid.SelectionMode = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
    $grid.MultiSelect = $false
    $grid.AutoSizeColumnsMode = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
    $grid.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $grid.BackgroundColor = [System.Drawing.SystemColors]::Window
    $grid.CellBorderStyle = [System.Windows.Forms.DataGridViewCellBorderStyle]::SingleHorizontal
    $grid.GridColor = [System.Drawing.Color]::FromArgb(232, 232, 232)
    $grid.ColumnHeadersHeightSizeMode = [System.Windows.Forms.DataGridViewColumnHeadersHeightSizeMode]::AutoSize
    $grid.RowTemplate.Height = Get-Px 26
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(204, 228, 247)
    $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::Black
    $grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    # Stops the list flickering while it is rebuilt on each keystroke in the search box.
    $grid.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($grid, $true, $null)

    $tickColumn = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
    $tickColumn.HeaderText = ''
    $tickColumn.AutoSizeMode = [System.Windows.Forms.DataGridViewAutoSizeColumnMode]::None
    $tickColumn.Width = Get-Px 36
    $tickColumn.Resizable = [System.Windows.Forms.DataGridViewTriState]::False
    $tickColumn.SortMode = [System.Windows.Forms.DataGridViewColumnSortMode]::NotSortable
    [void]$grid.Columns.Add($tickColumn)

    foreach ($spec in @(@('Name', 27), @('Category', 12), @('Source', 9), @('Action', 10), @('Notes', 42))) {
        $textColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $textColumn.Name = $spec[0]
        $textColumn.HeaderText = $spec[0]
        $textColumn.FillWeight = $spec[1]
        $textColumn.SortMode = [System.Windows.Forms.DataGridViewColumnSortMode]::Automatic
        [void]$grid.Columns.Add($textColumn)
    }

    # --- Footer ----------------------------------------------------------------------------------
    $bottom = New-Object System.Windows.Forms.TableLayoutPanel
    $bottom.Dock = 'Bottom'
    $bottom.Height = Get-Px 56
    $bottom.Padding = [System.Windows.Forms.Padding]::new((Get-Px 8))
    $bottom.RowCount = 1
    $bottom.ColumnCount = 3
    [void]$bottom.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bottom.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$bottom.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $countLabel = New-Object System.Windows.Forms.Label
    $countLabel.AutoSize = $true
    $countLabel.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $countLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Left

    $okButton = New-Object System.Windows.Forms.Button
    $okButton.Text = 'Continue'
    $okButton.Size = [System.Drawing.Size]::new((Get-Px 130), (Get-Px 34))
    $okButton.Anchor = [System.Windows.Forms.AnchorStyles]::Right
    $okButton.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $okButton.Enabled = $false

    $cancelButton = New-Object System.Windows.Forms.Button
    $cancelButton.Text = 'Cancel'
    $cancelButton.Size = [System.Drawing.Size]::new((Get-Px 100), (Get-Px 34))
    $cancelButton.Anchor = [System.Windows.Forms.AnchorStyles]::Right
    $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $bottom.Controls.Add($countLabel, 0, 0)
    $bottom.Controls.Add($okButton, 1, 0)
    $bottom.Controls.Add($cancelButton, 2, 0)

    # Docking is applied from the back of the z-order forwards, so the fill control goes to the front.
    $form.Controls.Add($hint)
    $form.Controls.Add($top)
    $form.Controls.Add($bottom)
    $form.Controls.Add($grid)
    $grid.BringToFront()

    # --- Behaviour -------------------------------------------------------------------------------
    # These run as event handlers while ShowDialog is on the stack, so they can read this function's
    # variables. Anything they change lives in reference types ($checked, the controls).
    $updateCount = {
        $shownTicked = 0
        foreach ($gridRow in $grid.Rows) { if ([bool]$gridRow.Cells[0].Value) { $shownTicked++ } }
        $hidden = $checked.Count - $shownTicked
        $text = '{0} selected' -f $checked.Count
        if ($hidden -gt 0) { $text += ' ({0} hidden by the current search or filter)' -f $hidden }
        $countLabel.Text = $text
        $okButton.Enabled = ($checked.Count -gt 0)
    }

    $applyFilter = {
        $term = $searchBox.Text.Trim()
        $view = [string]$viewCombo.SelectedItem
        $sortColumn = $grid.SortedColumn
        $sortOrder = $grid.SortOrder

        $grid.SuspendLayout()
        $grid.Rows.Clear()
        foreach ($app in $Apps) {
            if (-not $runtimesBox.Checked -and $app.Category -eq 'Runtimes') { continue }
            if ($view -eq $viewInstalled -and $app.Source -ne 'Installed') { continue }
            if ($view -eq $viewSuggested -and $app.Source -ne 'Suggested') { continue }
            if ($view -eq $viewTicked -and -not $checked.Contains($app.Name)) { continue }
            if ($term) {
                $haystack = '{0} {1} {2}' -f $app.Name, $app.Category, $app.Notes
                if ($haystack.IndexOf($term, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            }
            [void]$grid.Rows.Add($checked.Contains($app.Name), $app.Name, $app.Category, $app.Source, (Get-ActionLabel $app.Method), $app.Notes)
        }
        if ($sortColumn -and $sortOrder -ne [System.Windows.Forms.SortOrder]::None) {
            $direction = [System.ComponentModel.ListSortDirection]::Ascending
            if ($sortOrder -eq [System.Windows.Forms.SortOrder]::Descending) { $direction = [System.ComponentModel.ListSortDirection]::Descending }
            $grid.Sort($sortColumn, $direction)
        }
        $grid.ResumeLayout()
        & $updateCount
    }

    $toggleRow = {
        param([int]$Index)
        if ($Index -lt 0 -or $Index -ge $grid.Rows.Count) { return }
        $gridRow = $grid.Rows[$Index]
        $name = [string]$gridRow.Cells[1].Value
        $tick = -not [bool]$gridRow.Cells[0].Value
        $gridRow.Cells[0].Value = $tick
        if ($tick) { [void]$checked.Add($name) } else { [void]$checked.Remove($name) }
        & $updateCount
    }

    $setShown = {
        param([bool]$Tick)
        if ($Tick -and $grid.Rows.Count -gt 30) {
            $answer = [System.Windows.Forms.MessageBox]::Show($form,
                ('Tick all {0} apps currently shown?' -f $grid.Rows.Count), 'PC Rebuild',
                [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }
        foreach ($gridRow in $grid.Rows) {
            $gridRow.Cells[0].Value = $Tick
            $name = [string]$gridRow.Cells[1].Value
            if ($Tick) { [void]$checked.Add($name) } else { [void]$checked.Remove($name) }
        }
        & $updateCount
    }

    # Header clicks arrive with RowIndex -1 and are ignored, leaving them free to sort.
    $grid.Add_CellClick({ param($control, $cell) & $toggleRow $cell.RowIndex })
    $grid.Add_KeyDown({
            param($control, $key)
            if ($key.KeyCode -eq [System.Windows.Forms.Keys]::Space -and $grid.CurrentCell) {
                & $toggleRow $grid.CurrentCell.RowIndex
                $key.Handled = $true
                $key.SuppressKeyPress = $true
            }
        })
    $searchBox.Add_TextChanged({ & $applyFilter })
    # No form CancelButton, so Escape clears the search instead of discarding every tick.
    $searchBox.Add_KeyDown({
            param($control, $key)
            if ($key.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
                $searchBox.Clear()
                $key.SuppressKeyPress = $true
            }
        })
    $viewCombo.Add_SelectedIndexChanged({ & $applyFilter })
    $runtimesBox.Add_CheckedChanged({ & $applyFilter })
    $tickAllButton.Add_Click({ & $setShown $true })
    $untickAllButton.Add_Click({ & $setShown $false })
    $form.Add_Shown({
            # The elevated console window can otherwise stay on top of the picker.
            $form.TopMost = $true
            $form.Activate()
            $form.TopMost = $false
            [void]$searchBox.Focus()
        })

    & $applyFilter
    $result = $form.ShowDialog()

    $selected = @()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $selected = @($Apps | Where-Object { $checked.Contains($_.Name) })
    }
    $form.Dispose()
    return $selected
}

function New-Result {
    param($Row, [string]$Status, [string]$Detail)
    return [pscustomobject]@{
        Name     = $Row.Name
        Category = $Row.Category
        Method   = $Row.Method
        Status   = $Status
        Detail   = $Detail
    }
}

# Resolve the catalog before elevating: an elevated relaunch does not inherit this process's
# environment, so PCREBUILD_EXEDIR would be lost and must be passed on as an explicit path.
if (-not $CatalogPath) {
    # A catalog.csv placed beside Reinstall-vX.Y.Z.exe overrides the bundled copy, so the app list can be
    # edited without rebuilding the exe.
    if ($env:PCREBUILD_EXEDIR) {
        $beside = Join-Path $env:PCREBUILD_EXEDIR 'catalog.csv'
        if (Test-Path -LiteralPath $beside) { $CatalogPath = $beside }
    }
    if (-not $CatalogPath) { $CatalogPath = Join-Path $PSScriptRoot 'catalog.csv' }
}

# ---------------------------------------------------------------------------------------------
# Elevation
# ---------------------------------------------------------------------------------------------
if (-not $NoElevate -and -not (Test-IsAdmin)) {
    # Machine-scope installs otherwise raise a UAC prompt for every single package.
    $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath),
        '-StagingRoot', ('"{0}"' -f $StagingRoot))
    if ($Mode) { $relaunch += @('-Mode', $Mode) }
    if ($CatalogPath) { $relaunch += @('-CatalogPath', ('"{0}"' -f $CatalogPath)) }
    if ($IncludeRuntimes) { $relaunch += '-IncludeRuntimes' }
    if ($ValidateCatalog) { $relaunch += '-ValidateCatalog' }
    if ($NoPause) { $relaunch += '-NoPause' }
    if ($NoOpen) { $relaunch += '-NoOpen' }
    if ($Select) { $relaunch += @('-Select', (($Select | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ',')) }

    try {
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $relaunch -Verb RunAs -PassThru
        # The launcher deletes the extracted script when this process exits, so wait for the
        # elevated copy to finish rather than returning immediately.
        $proc.WaitForExit()
        exit $proc.ExitCode
    }
    catch {
        Write-Warning 'Administrator access was declined. Continuing without it - expect a UAC prompt per package.'
    }
}

# ---------------------------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------------------------
# Windows PowerShell 5.1 defaults to TLS versions some download hosts now reject.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Write-Banner "PC Rebuild - Reinstall Tool $ToolVersion"
try { $Host.UI.RawUI.WindowTitle = "PC Rebuild $ToolVersion" } catch { }

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Host ''
    Write-Host 'winget was not found.' -ForegroundColor Red
    Write-Host 'Install "App Installer" from the Microsoft Store, then run this again:'
    Write-Host '  https://apps.microsoft.com/detail/9NBLGGH4NNS1'
    Wait-BeforeExit
    exit 1
}
# Full path, because the live runner starts winget as a process rather than as a PowerShell command.
$WingetPath = (Get-Command winget).Source

# ---------------------------------------------------------------------------------------------
# Catalog
# ---------------------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $CatalogPath)) {
    Write-Host "Catalog not found: $CatalogPath" -ForegroundColor Red
    Wait-BeforeExit
    exit 1
}

$catalog = @(Import-Csv -LiteralPath $CatalogPath)
Write-Host "Catalog: $CatalogPath ($($catalog.Count) apps)"

$missingColumns = $RequiredColumns | Where-Object { $catalog.Count -gt 0 -and $catalog[0].PSObject.Properties.Name -notcontains $_ }
if ($missingColumns) {
    Write-Host ('Catalog is missing columns: {0}' -f ($missingColumns -join ', ')) -ForegroundColor Red
    Wait-BeforeExit
    exit 1
}

# Fail loudly on bad rows instead of silently dropping apps from the picker.
$badRows = @()
for ($i = 0; $i -lt $catalog.Count; $i++) {
    $row = $catalog[$i]
    $line = $i + 2
    if (-not $row.Name) { $badRows += "line ${line}: empty Name"; continue }
    $label = "line ${line} ($($row.Name))"
    $method = $row.Method
    if ($ValidMethods -notcontains $method) { $badRows += "${label}: unknown Method '$method'"; continue }
    if (($method -eq 'winget' -or $method -eq 'store') -and -not $row.Id) { $badRows += "${label}: $method row has no Id" }
    if ($method -eq 'github' -and $row.Id -notmatch '^[\w.-]+/[\w.-]+$') { $badRows += "${label}: github row needs Id as owner/repo" }
    if (($method -eq 'url' -or $method -eq 'scrape' -or $method -eq 'cmd') -and -not $row.Url) { $badRows += "${label}: $method row has no Url" }
    if ($method -eq 'page' -and -not $row.Page -and -not $row.Url) { $badRows += "${label}: page row has no Page link" }
    if ($method -eq 'github' -or $method -eq 'scrape') {
        if (-not $row.Pattern) {
            $badRows += "${label}: $method row has no Pattern"
        }
        else {
            try { [void][regex]::new($row.Pattern) } catch { $badRows += "${label}: Pattern is not a valid regular expression" }
        }
    }
    if ($method -ne 'cmd') {
        foreach ($linkColumn in @('Url', 'Page')) {
            $value = $row.$linkColumn
            if ($value -and $value -notmatch '^https?://') { $badRows += "${label}: $linkColumn must start with http:// or https://" }
        }
    }
}
if ($badRows.Count -gt 0) {
    Write-Host 'Catalog has invalid rows:' -ForegroundColor Red
    $badRows | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    Wait-BeforeExit
    exit 1
}

# ---------------------------------------------------------------------------------------------
# -ValidateCatalog: check every ID and link, install nothing
# ---------------------------------------------------------------------------------------------
if ($ValidateCatalog) {
    Write-Banner 'Validating catalog (nothing will be installed or downloaded)'
    $dead = @()
    $blocked = @()
    foreach ($row in $catalog) {
        $problem = $null
        $blockedUrl = $null
        $shown = ''
        if ($row.Method -eq 'winget') {
            $r = Invoke-Winget @('search', '--id', $row.Id, '-e', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
            # Use the exit code, not the text: winget truncates long IDs in its table output.
            if ($r.ExitCode -ne 0 -or $r.Output -match 'No package found') { $problem = "winget id $($row.Id) not found" }
        }
        elseif ($row.Method -eq 'store') {
            $r = Invoke-Winget @('show', '--id', $row.Id, '-e', '--source', 'msstore', '--accept-source-agreements', '--disable-interactivity')
            if ($r.ExitCode -ne 0 -or $r.Output -match 'No package found') { $problem = "Store id $($row.Id) not found" }
        }
        elseif ($DownloadMethods -contains $row.Method) {
            try {
                $url = Resolve-DownloadUrl $row
                $link = Test-Link $url
                if ($link.State -eq 'dead') { $problem = "download is dead: $url" }
                elseif ($link.State -eq 'blocked') { $blockedUrl = $url }
                else { $shown = [Uri]::UnescapeDataString(([Uri]$url).Segments[-1]) }
            }
            catch {
                $problem = $_.Exception.Message
            }
        }
        elseif ($row.Method -eq 'page') {
            $target = Get-FallbackLink $row
            $link = Test-Link $target
            if ($link.State -eq 'dead') { $problem = "link is dead: $target" }
            elseif ($link.State -eq 'blocked') { $blockedUrl = $target }
        }
        else {
            continue
        }

        if ($problem) {
            $dead += "$($row.Name): $problem"
            Write-Host "  DEAD  $($row.Name) - $problem" -ForegroundColor Red
        }
        elseif ($blockedUrl) {
            $blocked += "$($row.Name)  [$blockedUrl]"
            Write-Host "  ??    $($row.Name)  (site blocks automated checks)" -ForegroundColor Yellow
        }
        elseif ($shown) {
            Write-Host "  ok    $($row.Name)  -> $shown" -ForegroundColor DarkGray
        }
        else {
            Write-Host "  ok    $($row.Name)" -ForegroundColor DarkGray
        }
    }
    Write-Host ''
    if ($dead.Count -eq 0) {
        Write-Host 'No dead entries.' -ForegroundColor Green
    }
    else {
        Write-Host "$($dead.Count) dead entries - fix these in catalog.csv:" -ForegroundColor Red
        $dead | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    }
    if ($blocked.Count -gt 0) {
        Write-Host ''
        Write-Host "$($blocked.Count) link(s) refuse automated checks - open them in a browser to confirm:" -ForegroundColor Yellow
        $blocked | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
    }
    Wait-BeforeExit
    if ($dead.Count -eq 0) { exit 0 } else { exit 2 }
}

# ---------------------------------------------------------------------------------------------
# Mode
# ---------------------------------------------------------------------------------------------
if (-not $Mode) {
    if (-not (Test-CanPrompt)) {
        Write-Host 'No -Mode given and no console to prompt on. Pass -Mode 1, 2 or 3.' -ForegroundColor Red
        exit 1
    }
    Write-Host ''
    Write-Host '  [1] Install now    - install apps silently with winget'
    Write-Host '  [2] Download only  - save installers to the folder below, install nothing'
    Write-Host '  [3] Both           - install apps, and save the installer for any install that fails'
    Write-Host ''
    Write-Host "  Folder: $StagingRoot" -ForegroundColor DarkGray
    Write-Host '  In every mode, apps marked "Download" are saved there, and apps that need a sign-in' -ForegroundColor DarkGray
    Write-Host '  are listed on a page of links that opens in your browser.' -ForegroundColor DarkGray
    Write-Host ''
    do { $Mode = (Read-Host 'Choice').Trim() } while (@('1', '2', '3') -notcontains $Mode)
}
$doInstall = ($Mode -eq '1' -or $Mode -eq '3')
$doStage = ($Mode -eq '2' -or $Mode -eq '3')

# ---------------------------------------------------------------------------------------------
# Picker
# ---------------------------------------------------------------------------------------------
if ($Select) {
    # Scripted selection matches names exactly; an unknown name is an error, not a silent skip.
    $selection = @()
    $unknown = @()
    foreach ($wanted in $Select) {
        $match = @($catalog | Where-Object { $_.Name -eq $wanted })
        if ($match.Count -eq 0) { $unknown += $wanted } else { $selection += $match[0] }
    }
    if ($unknown.Count -gt 0) {
        Write-Host ('Not in catalog: {0}' -f ($unknown -join ', ')) -ForegroundColor Red
        Wait-BeforeExit
        exit 1
    }
}
else {
    Write-Host ''
    Write-Host 'Opening the app picker window...'
    $selection = @(Show-AppPicker -Apps $catalog -ShowRuntimes ([bool]$IncludeRuntimes))
}

if ($selection.Count -eq 0) {
    Write-Host 'Nothing selected.' -ForegroundColor Yellow
    Wait-BeforeExit
    exit 0
}

# Installs run first (so Node.js exists before npm commands), then downloads, links, and commands.
$methodOrder = @{ 'winget' = 0; 'store' = 1; 'url' = 2; 'github' = 2; 'scrape' = 2; 'page' = 3; 'cmd' = 4 }
# @() matters: sorting a single row yields a bare object, which has no .Count in PowerShell 5.1.
$selection = @($selection | Sort-Object @{ Expression = { $methodOrder[$_.Method] } }, Name)

New-Item -ItemType Directory -Force -Path $StagingRoot | Out-Null
$logDir = Join-Path $StagingRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$linksFile = Join-Path $StagingRoot 'Sign-in-and-download.html'

$links = New-Object System.Collections.Generic.List[object]
$linkNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

function Add-ManualLink {
    # Every ticked app ends up installed, downloaded, or on the links page - never silently dropped.
    param($Row, [string]$Reason)
    if (-not $script:linkNames.Add($Row.Name)) { return }
    $command = ''
    $url = ''
    if ($Row.Method -eq 'cmd') { $command = $Row.Url } else { $url = Get-FallbackLink $Row }
    $script:links.Add([pscustomobject]@{
            Name     = $Row.Name
            Category = $Row.Category
            Url      = $url
            Command  = $command
            Reason   = $Reason
            Notes    = $Row.Notes
        })
}

foreach ($row in $selection) {
    if ($row.Method -eq 'page') {
        Add-ManualLink $row 'This site needs a browser or a sign-in, so it can''t be downloaded automatically.'
    }
    elseif ($row.Method -eq 'store' -and -not $doInstall) {
        Add-ManualLink $row 'Microsoft Store apps can''t be saved as installer files - install it from the Store.'
    }
    elseif ($row.Method -eq 'cmd' -and -not $doInstall) {
        Add-ManualLink $row 'Run this command once Node.js is installed.'
    }
}

# Opened straight after the picker, so sign-ins can happen while installs and downloads run.
$linksShown = 0
if ($links.Count -gt 0) {
    Write-LinksPage -Items $links -Path $linksFile
    $linksShown = $links.Count
    Write-Host ''
    Write-Host ('{0} app(s) need you to sign in or download them yourself: {1}' -f $links.Count, $linksFile) -ForegroundColor Yellow
    if (-not $NoOpen) {
        Open-UserFile $linksFile
        Write-Host 'That page has opened in your browser.' -ForegroundColor Yellow
    }
}

Write-Banner ("Processing {0} app(s)" -f $selection.Count)

# ---------------------------------------------------------------------------------------------
# Execute
# ---------------------------------------------------------------------------------------------
$results = @()
$index = 0
$Run.Categories = @($selection | ForEach-Object { Get-RunCategory $_ })
$Run.RunTimer.Start()

foreach ($row in $selection) {
    $index++
    $Run.Index = $index
    Start-AppProgress $row
    Write-Host ''
    Write-Host ("[{0}/{1}] {2}" -f $index, $selection.Count, $row.Name) -ForegroundColor White

    try {
        if ($row.Method -eq 'winget') {
            if ($doInstall) {
                Set-AppPhase 'Checking whether it is already installed'
                $present = Invoke-WingetLive @('list', '--id', $row.Id, '-e', '--accept-source-agreements', '--disable-interactivity')
                # Exit code only: long IDs are truncated in winget's table output.
                if ($present.ExitCode -eq 0) {
                    Write-Host '  already installed - skipped' -ForegroundColor DarkGray
                    $results += New-Result $row 'Skipped' 'Already installed'
                }
                else {
                    Write-Host '  installing...' -ForegroundColor Gray
                    Set-AppPhase 'Finding the package'
                    $r = Invoke-WingetLive @('install', '--id', $row.Id, '-e', '--silent',
                        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
                    if ($r.ExitCode -eq 0) {
                        Write-Host '  installed' -ForegroundColor Green
                        $results += New-Result $row 'Installed' ''
                    }
                    elseif ($r.Output -match 'already installed|No available upgrade|No applicable upgrade') {
                        Write-Host '  already installed - skipped' -ForegroundColor DarkGray
                        $results += New-Result $row 'Skipped' 'Already installed'
                    }
                    else {
                        $detail = Get-WingetFailureDetail $r
                        Write-Host "  install FAILED - $detail" -ForegroundColor Red
                        $saved = $null
                        if ($doStage) { $saved = Save-WingetInstaller $row }
                        if ($saved) {
                            $results += New-Result $row 'Downloaded' "Install failed ($detail); installer saved to $saved"
                        }
                        else {
                            if ($doStage) { $detail = "$detail; download also failed: $script:LastWingetError" }
                            Add-ManualLink $row "The automatic install failed ($detail)."
                            Write-Host '  added to the links page' -ForegroundColor Yellow
                            $results += New-Result $row 'Failed' $detail
                        }
                    }
                }
            }
            else {
                $saved = Save-WingetInstaller $row
                if ($saved) {
                    $results += New-Result $row 'Downloaded' $saved
                }
                else {
                    Add-ManualLink $row "winget couldn't download this installer ($script:LastWingetError)."
                    Write-Host '  added to the links page' -ForegroundColor Yellow
                    $results += New-Result $row 'Link' "winget download failed: $script:LastWingetError"
                }
            }
        }
        elseif ($row.Method -eq 'store') {
            if ($doInstall) {
                Write-Host '  installing from the Microsoft Store...' -ForegroundColor Gray
                Set-AppPhase 'Installing from the Microsoft Store'
                $r = Invoke-WingetLive @('install', '--id', $row.Id, '-s', 'msstore',
                    '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
                if ($r.ExitCode -eq 0) {
                    Write-Host '  installed' -ForegroundColor Green
                    $results += New-Result $row 'Installed' ''
                }
                elseif ($r.Output -match 'already installed|No available upgrade|No applicable upgrade') {
                    Write-Host '  already installed - skipped' -ForegroundColor DarkGray
                    $results += New-Result $row 'Skipped' 'Already installed'
                }
                else {
                    $detail = Get-WingetFailureDetail $r
                    Write-Host "  install FAILED - $detail" -ForegroundColor Red
                    Add-ManualLink $row "The Microsoft Store install failed ($detail)."
                    Write-Host '  added to the links page' -ForegroundColor Yellow
                    $results += New-Result $row 'Failed' $detail
                }
            }
            else {
                Write-Host '  Store app - on the links page' -ForegroundColor Yellow
                $results += New-Result $row 'Link' 'Store apps cannot be saved as installers'
            }
        }
        elseif ($DownloadMethods -contains $row.Method) {
            # Downloaded in every mode: these apps have no silent install, so the file is the goal.
            Write-Host '  finding the latest download...' -ForegroundColor Gray
            Set-AppPhase 'Finding the latest download'
            $url = Resolve-DownloadUrl $row
            $folder = Join-Path $StagingRoot (Get-SafeName $row.Name)
            $download = Save-Download -Url $url -Folder $folder -Label $row.Name
            $savedTo = $download.Path
            if ($download.Reused) {
                Write-Host '  already downloaded' -ForegroundColor DarkGray
            }
            if ([IO.Path]::GetExtension($savedTo) -eq '.zip') {
                Write-Host '  extracting...' -ForegroundColor Gray
                Set-AppPhase 'Unpacking' (2 + ((Get-Item -LiteralPath $savedTo).Length / 1MB) * 0.05)
                $savedTo = Expand-DownloadedZip $savedTo
            }
            Write-Host "  downloaded -> $savedTo" -ForegroundColor Green
            $results += New-Result $row 'Downloaded' $savedTo
        }
        elseif ($row.Method -eq 'cmd') {
            if ($doInstall) {
                # Refresh PATH so tools installed earlier in this run (e.g. Node) are found.
                $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [Environment]::GetEnvironmentVariable('Path', 'User')
                Write-Host "  running: $($row.Url)" -ForegroundColor Gray
                Set-AppPhase "Running: $($row.Url)"
                $c = Invoke-LiveProcess -FilePath (Join-Path $env:WINDIR 'System32\cmd.exe') -RawArguments ('/c ' + $row.Url)
                if ($c.ExitCode -eq 0) {
                    Write-Host '  done' -ForegroundColor Green
                    $results += New-Result $row 'Installed' $row.Url
                }
                elseif ($c.ExitCode -eq 3010) {
                    # 3010 is the standard "succeeded, restart required" code (dism, msiexec).
                    Write-Host '  done - restart Windows to finish' -ForegroundColor Green
                    $results += New-Result $row 'Installed' "$($row.Url) (restart required)"
                }
                else {
                    $last = ($c.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
                    Write-Host "  FAILED (exit $($c.ExitCode)) - $last" -ForegroundColor Red
                    Add-ManualLink $row "The command failed (exit $($c.ExitCode))."
                    $results += New-Result $row 'Failed' ("exit {0}: {1}" -f $c.ExitCode, $last)
                }
            }
            else {
                Write-Host '  command - on the links page' -ForegroundColor Yellow
                $results += New-Result $row 'Link' "Run later: $($row.Url)"
            }
        }
        elseif ($row.Method -eq 'page') {
            Write-Host '  needs a sign-in or browser - on the links page' -ForegroundColor Yellow
            $results += New-Result $row 'Link' (Get-FallbackLink $row)
        }
    }
    catch {
        $message = $_.Exception.Message
        Write-Host "  FAILED - $message" -ForegroundColor Red
        try {
            Add-ManualLink $row "It couldn't be done automatically: $message"
            Write-Host '  added to the links page so you can get it yourself' -ForegroundColor Yellow
        }
        catch {
            # Finding a fallback link must never hide the original failure.
        }
        $results += New-Result $row 'Failed' $message
    }
    Complete-AppProgress
}
Write-Progress -Id 2 -Activity 'Done' -Completed
Write-Progress -Id 1 -Activity 'Done' -Completed

# ---------------------------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------------------------
$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$logFile = Join-Path $logDir "run-$stamp.csv"
$results | Export-Csv -LiteralPath $logFile -NoTypeInformation -Encoding UTF8

if ($links.Count -gt 0) {
    Write-LinksPage -Items $links -Path $linksFile
    if ($links.Count -ne $linksShown) {
        Write-Host ''
        if ($linksShown -gt 0) {
            Write-Host 'Some apps failed and were added to the links page, which has been updated.' -ForegroundColor Yellow
        }
        if (-not $NoOpen) { Open-UserFile $linksFile }
    }
}

Write-Banner 'Summary'
$statusLabels = [ordered]@{
    'Installed'  = 'Installed'
    'Downloaded' = 'Downloaded'
    'Skipped'    = 'Already installed'
    'Link'       = 'On links page'
    'Failed'     = 'Failed'
}
foreach ($status in $statusLabels.Keys) {
    $count = @($results | Where-Object { $_.Status -eq $status }).Count
    if ($count -gt 0) {
        $colour = 'Gray'
        if ($status -eq 'Installed' -or $status -eq 'Downloaded') { $colour = 'Green' }
        elseif ($status -eq 'Link') { $colour = 'Yellow' }
        elseif ($status -eq 'Failed') { $colour = 'Red' }
        Write-Host ('  {0,-18} {1}' -f $statusLabels[$status], $count) -ForegroundColor $colour
    }
}

$failed = @($results | Where-Object { $_.Status -eq 'Failed' })
if ($failed.Count -gt 0) {
    Write-Host ''
    Write-Host 'Failures (each one is on the links page):' -ForegroundColor Red
    $failed | ForEach-Object { Write-Host "  $($_.Name) - $($_.Detail)" -ForegroundColor Red }
}

Write-Host ''
Write-Host "Log: $logFile"
if ($links.Count -gt 0) {
    Write-Host "Links page: $linksFile" -ForegroundColor Yellow
}
$downloadedCount = @($results | Where-Object { $_.Status -eq 'Downloaded' }).Count
if ($downloadedCount -gt 0) {
    Write-Host "Downloaded installers: $StagingRoot" -ForegroundColor Green
    if (-not $NoOpen -and (Test-CanPrompt)) {
        $open = Read-Host 'Open the downloads folder now? [Y/n]'
        if ($open -notmatch '^[Nn]') { Open-UserFile $StagingRoot }
    }
}

Wait-BeforeExit
if ($failed.Count -gt 0) { exit 3 } else { exit 0 }
