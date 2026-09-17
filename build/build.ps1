<#
.SYNOPSIS
    Builds dist\Reinstall-vX.Y.Z.exe using the csc.exe bundled with Windows. No SDK or extra tooling.

.PARAMETER Version
    Release version, e.g. 1.2.0 or v1.2.0. Goes into the file name, the exe's file properties, and the
    tool's window title. Anything that isn't a version number (such as a branch name) is used as-is in
    the file name.
#>
[CmdletBinding()]
param(
    [string]$Version = 'dev',
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$src = Join-Path $repoRoot 'src'
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'dist' }

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw "In-box C# compiler not found at $csc" }

# --- Fail fast on broken inputs, before they get baked into a release -------------------------
$script = Join-Path $src 'Reinstall.ps1'
$tokens = $null
$parseErrors = $null
[System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$parseErrors) | Out-Null
if ($parseErrors.Count -gt 0) {
    $parseErrors | ForEach-Object { Write-Host ("Reinstall.ps1:{0}: {1}" -f $_.Extent.StartLineNumber, $_.Message) -ForegroundColor Red }
    throw 'Reinstall.ps1 has syntax errors.'
}

$catalog = @(Import-Csv -LiteralPath (Join-Path $src 'catalog.csv'))
if ($catalog.Count -eq 0) { throw 'catalog.csv is empty.' }
$duplicates = $catalog | Group-Object Name | Where-Object { $_.Count -gt 1 }
if ($duplicates) { throw ('catalog.csv has duplicate names: {0}' -f (($duplicates | ForEach-Object Name) -join ', ')) }
Write-Host "Checked: Reinstall.ps1 parses, catalog.csv has $($catalog.Count) apps."

# --- Version stamp -------------------------------------------------------------------------------
# AssemblyVersion only accepts numbers, so strip a leading v and any -prerelease suffix.
$numeric = ($Version -replace '^v', '') -replace '[^0-9.].*$', ''
$parts = @($numeric.Split('.') | Where-Object { $_ -ne '' })
while ($parts.Count -lt 4) { $parts += '0' }
$assemblyVersion = ($parts[0..3] -join '.')

# The version in the file name makes it obvious which copy is which in a Downloads folder.
if ($Version -match '^v?\d') {
    $displayVersion = 'v' + ($Version -replace '^v', '')
}
else {
    $displayVersion = $Version -replace '[^\w.-]', '-'
}
$exeName = "Reinstall-$displayVersion.exe"

$generated = Join-Path ([IO.Path]::GetTempPath()) ('pc-rebuild-build-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $generated | Out-Null
$assemblyInfo = Join-Path $generated 'AssemblyInfo.g.cs'
@"
using System.Reflection;
[assembly: AssemblyTitle("PC Rebuild Reinstall Tool")]
[assembly: AssemblyProduct("pc-rebuild-tool")]
[assembly: AssemblyDescription("Pick programs, install with winget, stage the rest.")]
[assembly: AssemblyVersion("$assemblyVersion")]
[assembly: AssemblyFileVersion("$assemblyVersion")]
[assembly: AssemblyInformationalVersion("$displayVersion")]
"@ | Out-File -LiteralPath $assemblyInfo -Encoding UTF8

# --- Compile -------------------------------------------------------------------------------------
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
# Clear earlier builds so dist\ only ever holds one exe to upload.
Get-ChildItem -LiteralPath $OutDir -File -Filter 'Reinstall*.exe*' | Remove-Item -Force
$exe = Join-Path $OutDir $exeName

$cscArgs = @(
    '/nologo',
    '/target:exe',
    '/platform:anycpu',
    '/optimize+',
    "/out:$exe",
    ('/win32manifest:' + (Join-Path $src 'app.manifest')),
    ('/resource:' + (Join-Path $src 'Reinstall.ps1') + ',Reinstall.ps1'),
    ('/resource:' + (Join-Path $src 'catalog.csv') + ',catalog.csv'),
    (Join-Path $src 'Launcher.cs'),
    $assemblyInfo
)

try {
    & $csc @cscArgs
    if ($LASTEXITCODE -ne 0) { throw "csc.exe failed with exit code $LASTEXITCODE" }
}
finally {
    Remove-Item -LiteralPath $generated -Recurse -Force -ErrorAction SilentlyContinue
}

# Published with each release so a downloaded copy can be checked against the build, since the
# exe is not code-signed.
$hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
"$hash  $exeName" | Out-File -LiteralPath "$exe.sha256" -Encoding ASCII

Write-Host ''
Write-Host "Built $exe ($assemblyVersion)" -ForegroundColor Green
Write-Host "SHA256 $hash"
