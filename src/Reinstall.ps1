<#
.SYNOPSIS
    PC Rebuild reinstall tool. Pick apps from a catalog, install them silently with winget
    where possible, and download installers (or record manual links) where not.

.DESCRIPTION
    Runs on stock Windows 11 only: Windows PowerShell 5.1, winget (App Installer) and Out-GridView.
    Nothing else needs to be installed first.

    Catalog methods:
      winget - winget install (install mode) / winget download (stage mode)
      store  - winget install from the msstore source
      url    - direct installer download to the staging folder (never auto-run)
      cmd    - shell command stored in the Url column, run in install mode (e.g. npm global)
      page   - licence-walled / not packaged: written to ManualDownloads.txt

.PARAMETER StagingRoot
    Where installers, ManualDownloads.txt and logs go. Defaults to a local Downloads folder
    rather than OneDrive, so many GB of installers are never synced.

.PARAMETER Mode
    1 = Install now, 2 = Stage installers only, 3 = Both. Prompts if omitted.

.PARAMETER CatalogPath
    Explicit catalog. Otherwise a catalog.csv beside Reinstall.exe wins, then the bundled copy.

.PARAMETER IncludeRuntimes
    Show VC++ / .NET / DirectX runtime rows in the picker (hidden by default; they arrive as dependencies).

.PARAMETER ValidateCatalog
    Check every winget ID and every page/url link without installing anything.

.PARAMETER NoElevate
    Skip the automatic relaunch as Administrator.

.PARAMETER Select
    App names to process without opening the picker, e.g. -Select 'Git','7-Zip'. For scripted runs.

.PARAMETER NoPause
    Do not wait for Enter before closing. Implied when input is redirected.

.EXAMPLE
    Reinstall.exe -Mode 2 -StagingRoot E:\Installers
    Stage installers onto a USB drive before wiping.

.EXAMPLE
    Reinstall.exe -Mode 1 -Select 'Git','Visual Studio Code','7-Zip'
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
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
$RequiredColumns = @('Name', 'Category', 'Source', 'Method', 'Id', 'Url', 'Notes')
$ValidMethods = @('winget', 'store', 'url', 'cmd', 'page')
# Several vendor sites reject PowerShell's default user agent outright.
$BrowserUserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'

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
    # A catalog.csv placed beside Reinstall.exe overrides the bundled copy, so the app list can be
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

Write-Banner 'PC Rebuild - Reinstall Tool'

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Host ''
    Write-Host 'winget was not found.' -ForegroundColor Red
    Write-Host 'Install "App Installer" from the Microsoft Store, then run this again:'
    Write-Host '  https://apps.microsoft.com/detail/9NBLGGH4NNS1'
    Wait-BeforeExit
    exit 1
}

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
    if ($ValidMethods -notcontains $row.Method) { $badRows += "line ${line} ($($row.Name)): unknown Method '$($row.Method)'" }
    elseif (($row.Method -eq 'winget' -or $row.Method -eq 'store') -and -not $row.Id) { $badRows += "line ${line} ($($row.Name)): $($row.Method) row has no Id" }
    elseif (($row.Method -eq 'url' -or $row.Method -eq 'page' -or $row.Method -eq 'cmd') -and -not $row.Url) { $badRows += "line ${line} ($($row.Name)): $($row.Method) row has no Url" }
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
    Write-Banner 'Validating catalog (nothing will be installed)'
    $dead = @()
    $blocked = @()
    foreach ($row in $catalog) {
        if ($row.Method -eq 'winget') {
            $r = Invoke-Winget @('search', '--id', $row.Id, '-e', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
            # Use the exit code, not the text: winget truncates long IDs in its table output.
            if ($r.ExitCode -ne 0 -or $r.Output -match 'No package found') {
                $dead += "winget  $($row.Name)  [$($row.Id)]"
                Write-Host "  DEAD  $($row.Name)  [$($row.Id)]" -ForegroundColor Red
            }
            else {
                Write-Host "  ok    $($row.Name)" -ForegroundColor DarkGray
            }
        }
        elseif ($row.Method -eq 'page' -or $row.Method -eq 'url') {
            $link = Test-Link $row.Url
            if ($link.State -eq 'ok') {
                Write-Host "  ok    $($row.Name)" -ForegroundColor DarkGray
            }
            elseif ($link.State -eq 'blocked') {
                $blocked += "$($row.Name)  [$($row.Url)]"
                Write-Host "  ??    $($row.Name)  (site blocks automated checks)" -ForegroundColor Yellow
            }
            else {
                $dead += "link    $($row.Name)  [$($row.Url)]  $($link.Detail)"
                Write-Host "  DEAD  $($row.Name)  [$($row.Url)]" -ForegroundColor Red
            }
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
    Write-Host '  [1] Install now           - winget installs silently'
    Write-Host "  [2] Stage installers only - download to $StagingRoot"
    Write-Host '  [3] Both                  - install what it can, stage the rest'
    Write-Host ''
    do { $Mode = (Read-Host 'Choice').Trim() } while (@('1', '2', '3') -notcontains $Mode)
}
$doInstall = ($Mode -eq '1' -or $Mode -eq '3')
$doStage = ($Mode -eq '2' -or $Mode -eq '3')

# ---------------------------------------------------------------------------------------------
# Picker
# ---------------------------------------------------------------------------------------------
$pickable = $catalog
if (-not $IncludeRuntimes) { $pickable = $catalog | Where-Object { $_.Category -ne 'Runtimes' } }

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
    Write-Host 'Opening the picker. Ctrl+click or Shift+click to select several, type in the filter box to search,'
    Write-Host 'then press OK. Tip: add a criteria filter on Source = Installed to restore just this PC''s apps.'

    $selection = @($pickable |
        Select-Object Name, Category, Source, Method, Notes, Id, Url |
        Out-GridView -Title 'PC Rebuild - select programs, then OK' -PassThru)
}

if ($selection.Count -eq 0) {
    Write-Host 'Nothing selected.' -ForegroundColor Yellow
    Wait-BeforeExit
    exit 0
}

# Install Node before anything that depends on it (cmd rows such as npm globals run last).
$methodOrder = @{ 'winget' = 0; 'store' = 1; 'url' = 2; 'page' = 3; 'cmd' = 4 }
# @() matters: sorting a single row yields a bare object, which has no .Count in PowerShell 5.1.
$selection = @($selection | Sort-Object @{ Expression = { $methodOrder[$_.Method] } }, Name)

New-Item -ItemType Directory -Force -Path $StagingRoot | Out-Null
$logDir = Join-Path $StagingRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$manualFile = Join-Path $StagingRoot 'ManualDownloads.txt'

Write-Banner ("Processing {0} app(s)" -f $selection.Count)

# ---------------------------------------------------------------------------------------------
# Execute
# ---------------------------------------------------------------------------------------------
$results = @()
$manual = @()
$index = 0

foreach ($row in $selection) {
    $index++
    Write-Host ''
    Write-Host ("[{0}/{1}] {2}" -f $index, $selection.Count, $row.Name) -ForegroundColor White

    try {
        switch ($row.Method) {
            'winget' {
                if ($doInstall) {
                    $present = Invoke-Winget @('list', '--id', $row.Id, '-e', '--accept-source-agreements', '--disable-interactivity')
                    # Exit code only: long IDs are truncated in winget's table output.
                    if ($present.ExitCode -eq 0) {
                        Write-Host '  already installed - skipped' -ForegroundColor DarkGray
                        $results += New-Result $row 'Skipped' 'Already installed'
                    }
                    else {
                        Write-Host '  installing...' -ForegroundColor Gray
                        $r = Invoke-Winget @('install', '--id', $row.Id, '-e', '--silent',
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
                            Write-Host "  FAILED - $detail" -ForegroundColor Red
                            $results += New-Result $row 'Failed' $detail
                        }
                    }
                }
                if ($doStage -and -not $doInstall) {
                    $dest = Join-Path $StagingRoot (Get-SafeName $row.Name)
                    New-Item -ItemType Directory -Force -Path $dest | Out-Null
                    Write-Host '  downloading installer...' -ForegroundColor Gray
                    $r = Invoke-Winget @('download', '--id', $row.Id, '-e', '-d', $dest,
                        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
                    if ($r.ExitCode -eq 0) {
                        Write-Host "  staged -> $dest" -ForegroundColor Green
                        $results += New-Result $row 'Staged' $dest
                    }
                    else {
                        # Some packages forbid downloading the installer outside an install.
                        $detail = Get-WingetFailureDetail $r
                        Write-Host "  could not stage - $detail" -ForegroundColor Yellow
                        $manual += $row
                        $results += New-Result $row 'Manual' "winget download refused ($detail)"
                    }
                }
            }

            'store' {
                if ($doInstall) {
                    Write-Host '  installing from Microsoft Store...' -ForegroundColor Gray
                    $r = Invoke-Winget @('install', '--id', $row.Id, '-s', 'msstore',
                        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
                    if ($r.ExitCode -eq 0) {
                        Write-Host '  installed' -ForegroundColor Green
                        $results += New-Result $row 'Installed' ''
                    }
                    else {
                        $detail = Get-WingetFailureDetail $r
                        Write-Host "  FAILED - $detail" -ForegroundColor Red
                        $results += New-Result $row 'Failed' $detail
                    }
                }
                else {
                    # Store packages cannot be downloaded as standalone installers.
                    Write-Host '  Store app - recorded for manual install' -ForegroundColor Yellow
                    $manual += $row
                    $results += New-Result $row 'Manual' 'Store apps cannot be staged'
                }
            }

            'url' {
                # Never auto-run a raw installer: unknown silent switches can hang the whole batch.
                $dest = Join-Path $StagingRoot (Get-SafeName $row.Name)
                New-Item -ItemType Directory -Force -Path $dest | Out-Null
                $fileName = [IO.Path]::GetFileName(([Uri]$row.Url).AbsolutePath)
                if (-not $fileName) { $fileName = (Get-SafeName $row.Name) + '.exe' }
                $outFile = Join-Path $dest $fileName
                Write-Host '  downloading...' -ForegroundColor Gray
                Invoke-WebRequest -Uri $row.Url -OutFile $outFile -UseBasicParsing
                Write-Host "  staged -> $outFile (run it manually)" -ForegroundColor Green
                $results += New-Result $row 'Staged' $outFile
            }

            'cmd' {
                if ($doInstall) {
                    # Refresh PATH so tools installed earlier in this run (e.g. Node) are found.
                    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                        [Environment]::GetEnvironmentVariable('Path', 'User')
                    Write-Host "  running: $($row.Url)" -ForegroundColor Gray
                    $cmdOutput = & cmd.exe /c $row.Url 2>&1 | Out-String
                    if ($LASTEXITCODE -eq 0) {
                        Write-Host '  done' -ForegroundColor Green
                        $results += New-Result $row 'Installed' $row.Url
                    }
                    else {
                        $last = ($cmdOutput -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
                        Write-Host "  FAILED (exit $LASTEXITCODE) - $last" -ForegroundColor Red
                        $results += New-Result $row 'Failed' ("exit {0}: {1}" -f $LASTEXITCODE, $last)
                    }
                }
                else {
                    Write-Host '  command - recorded for later' -ForegroundColor Yellow
                    $manual += $row
                    $results += New-Result $row 'Manual' "Run later: $($row.Url)"
                }
            }

            'page' {
                Write-Host '  manual download - added to ManualDownloads.txt' -ForegroundColor Yellow
                $manual += $row
                $results += New-Result $row 'Manual' $row.Url
            }
        }
    }
    catch {
        Write-Host "  FAILED - $($_.Exception.Message)" -ForegroundColor Red
        $results += New-Result $row 'Failed' $_.Exception.Message
    }
}

# ---------------------------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------------------------
$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$logFile = Join-Path $logDir "run-$stamp.csv"
$results | Export-Csv -LiteralPath $logFile -NoTypeInformation -Encoding UTF8

if ($manual.Count -gt 0) {
    $lines = @(
        "PC Rebuild - manual downloads ($stamp)",
        'These could not be installed or staged automatically.',
        ''
    )
    foreach ($m in $manual) {
        $lines += $m.Name
        if ($m.Method -eq 'cmd') { $lines += "  Command: $($m.Url)" }
        elseif ($m.Url) { $lines += "  $($m.Url)" }
        elseif ($m.Id) { $lines += "  winget id: $($m.Id)" }
        if ($m.Notes) { $lines += "  Note: $($m.Notes)" }
        $lines += ''
    }
    $lines | Out-File -LiteralPath $manualFile -Encoding UTF8
}

Write-Banner 'Summary'
foreach ($status in @('Installed', 'Staged', 'Skipped', 'Manual', 'Failed')) {
    $count = @($results | Where-Object { $_.Status -eq $status }).Count
    if ($count -gt 0) {
        $colour = 'Gray'
        if ($status -eq 'Installed' -or $status -eq 'Staged') { $colour = 'Green' }
        elseif ($status -eq 'Manual') { $colour = 'Yellow' }
        elseif ($status -eq 'Failed') { $colour = 'Red' }
        Write-Host ('  {0,-10} {1}' -f $status, $count) -ForegroundColor $colour
    }
}

$failed = @($results | Where-Object { $_.Status -eq 'Failed' })
if ($failed.Count -gt 0) {
    Write-Host ''
    Write-Host 'Failures:' -ForegroundColor Red
    $failed | ForEach-Object { Write-Host "  $($_.Name) - $($_.Detail)" -ForegroundColor Red }
}

Write-Host ''
Write-Host "Log: $logFile"
if ($manual.Count -gt 0) {
    Write-Host "Manual downloads: $manualFile" -ForegroundColor Yellow
    if (Test-CanPrompt) {
        $open = Read-Host 'Open the manual download list now? [Y/n]'
        if ($open -notmatch '^[Nn]') { Start-Process notepad.exe -ArgumentList ('"{0}"' -f $manualFile) }
    }
}

Wait-BeforeExit
if ($failed.Count -gt 0) { exit 3 } else { exit 0 }
