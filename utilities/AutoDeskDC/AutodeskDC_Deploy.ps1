param (
    [string]$TargetVersion = ""
)

#For use in ConnectWise Automate
#@DCVersion@ is passed in by Automate. Leave blank for latest, or enter a version like 2027.1.0.59

$LogDir          = "C:\ProgramData\Automation\Logs"
$LogFile         = "C:\ProgramData\Automation\Logs\AutodeskDC_Deploy.log"
$WorkDir         = "C:\ProgramData\Automation\Apps\AutodeskDC"
$Installer       = "C:\ProgramData\Automation\Apps\AutodeskDC\DesktopConnector-x64.exe"
$ExtractDir      = "C:\ProgramData\Automation\Apps\AutodeskDC\Extracted"
$SetupDir        = "C:\ProgramData\Automation\Apps\AutodeskDC\Setup"
$SevenZip        = "C:\Program Files\7-Zip\7z.exe"
$DCInstallDir    = "C:\Program Files\Autodesk\Desktop Connector"
$DCTrayExe       = "C:\Program Files\Autodesk\Desktop Connector\DesktopConnector.Applications.Tray.exe"
$ReleaseNotesURL = "https://help.autodesk.com/cloudhelp/ENU/CONNECT-Release-Notes/files/GUID-03D59AAD-65B0-45E3-84F2-A12AAA5BB267.htm"
$VersionPattern  = '\(v(\.)?(?<Version>[\d\.]+)\)'
$PinnedBase      = "https://up.autodesk.com/2017/CDX/AB4AADCC-F890-4B4F-A7A6-B0FBD2386796"

# Exit codes: 0 success/already current, 1 failure, 2 downgrade blocked, 3 major upgrade blocked, 4 invalid or unavailable target version

function Get-TimeStamp { return "[{0:MM/dd/yyyy HH:mm:ss}]" -f (Get-Date) }
function Write-Log {
    param([string]$Message)
    $entry = "$(Get-TimeStamp) $Message"
    Write-Output $entry
    Add-Content -Path $LogFile -Value $entry
}

function Get-DCInstalledVersion {
    if (Test-Path $DCTrayExe) { return [version](Get-Item $DCTrayExe).VersionInfo.FileVersion }
    return $null
}

function Get-HttpCode {
    param([string]$Url)
    return curl.exe -sL -r 0-0 -o NUL -w "%{http_code}" $Url
}

# Exits if no install is needed or allowed; otherwise returns and the script continues
function Test-InstallNeeded {
    param([version]$Installed, [version]$Target)
    if (-not $Installed) { Write-Log "Not installed. Will install $Target."; return }
    if ($Installed -eq $Target) { Write-Log "Already on $Target. Exiting."; exit 0 }
    if ($Installed.Major -ne $Target.Major) {
        Write-Log "Installed $Installed and target $Target are different major releases. Reset/uninstall path required. Exiting."
        exit 3
    }
    if ($Installed -gt $Target) {
        Write-Log "Installed $Installed is newer than target $Target. Downgrade requires uninstall. Exiting."
        exit 2
    }
    Write-Log "Will upgrade $Installed to $Target."
}

New-Item -ItemType Directory -Force -Path $LogDir, $WorkDir | Out-Null

#region Resolve target version
$Installed = Get-DCInstalledVersion
Write-Log "Installed version: $(if ($Installed) { $Installed } else { 'none' })"

$TargetVersion = $TargetVersion.Trim()
$DownloadURL = $null

if ($TargetVersion -eq '' -or $TargetVersion -like '@*@') {
    Write-Log "No pinned version. Checking release notes for latest."
    $page = (curl.exe -sL $ReleaseNotesURL) -join "`n"
    if ($LASTEXITCODE -ne 0 -or -not $page) { Write-Log "ERROR: Could not read release notes page (curl exit $LASTEXITCODE)."; exit 1 }

    $versions = [regex]::Matches($page, $VersionPattern) | ForEach-Object { $_.Groups['Version'].Value } | Select-Object -Unique
    if (-not $versions) { Write-Log "ERROR: No versions found on release notes page. Page format may have changed."; exit 1 }

    foreach ($v in $versions) {
        $url  = "$PinnedBase/DesktopConnector-x64-$v.exe"
        $code = Get-HttpCode $url
        if ($code -in '200', '206') { $TargetVersion = $v; $DownloadURL = $url; break }
        Write-Log "Skipping $v (HTTP $code)."
    }
    if (-not $DownloadURL) { Write-Log "ERROR: No listed version has a working download link."; exit 1 }
    Write-Log "Latest available: $TargetVersion"

} elseif ($TargetVersion -match '^\d+\.\d+\.\d+\.\d+$') {
    Write-Log "Pinned target: $TargetVersion"
    $DownloadURL = "$PinnedBase/DesktopConnector-x64-$TargetVersion.exe"
    $code = Get-HttpCode $DownloadURL
    if ($code -eq '404') {
        Write-Log "ERROR: Version $TargetVersion not found on Autodesk's server. Check for a typo, or the build may have been pulled. Exiting."
        exit 4
    }
    if ($code -notin '200', '206') { Write-Log "ERROR: Unexpected HTTP $code from $DownloadURL."; exit 1 }

} else {
    Write-Log "ERROR: '$TargetVersion' is not a valid version. Expected format like 2027.1.0.59. Exiting."
    exit 4
}

Write-Log "Download URL: $DownloadURL"
$Expected = [version]$TargetVersion
Test-InstallNeeded -Installed $Installed -Target $Expected

if (-not (Test-Path $SevenZip)) { Write-Log "ERROR: 7-Zip not found. Aborting."; exit 1 }
#endregion

#region Download
curl.exe -sSfL -o $Installer $DownloadURL
if ($LASTEXITCODE -ne 0) { Write-Log "ERROR: Download failed (curl exit $LASTEXITCODE)."; exit 1 }
Write-Log "Download complete: $((Get-Item $Installer).Length) bytes."

$sig = Get-AuthenticodeSignature $Installer
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notlike '*Autodesk*') {
    Write-Log "ERROR: Downloaded file is not a valid Autodesk-signed installer ($((Get-Item $Installer).Length) bytes). Exiting."
    exit 1
}
Write-Log "Signature valid: $($sig.SignerCertificate.Subject)"
#endregion

#region Stop Desktop Connector
Get-CimInstance Win32_Process |
    Where-Object { $_.ExecutablePath -like "$DCInstallDir\*" } |
    ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Log "Stopped $($_.Name)."
    }
Start-Sleep -Seconds 3
#endregion

#region Extract
Remove-Item -Path $ExtractDir, $SetupDir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $ExtractDir, $SetupDir | Out-Null

& $SevenZip e $Installer "-o$ExtractDir" "*.7z" -y | Out-Null
$archives = Get-ChildItem -Path $ExtractDir -Filter "*.7z"
if (-not $archives) { Write-Log "ERROR: No inner .7z found in installer."; exit 1 }

foreach ($a in $archives) {
    & $SevenZip x $a.FullName "-o$SetupDir" -y | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "ERROR: Failed to extract $($a.Name)."; exit 1 }
}
Write-Log "Extraction complete."
#endregion

#region Install
$setup = Get-ChildItem -Path $SetupDir -Filter "Setup.exe" -Recurse |
         Sort-Object { $_.FullName.Length } | Select-Object -First 1
if (-not $setup) { Write-Log "ERROR: Setup.exe not found."; exit 1 }

Write-Log "Running $($setup.FullName) -i install --silent"
$proc = Start-Process -FilePath $setup.FullName -ArgumentList "-i install --silent" -PassThru
$proc.WaitForExit()
Write-Log "Setup exit code: $($proc.ExitCode)"
if ($proc.ExitCode -notin 0, 3010) { Write-Log "ERROR: Install failed."; exit 1 }
#endregion

#region Verify
Start-Sleep -Seconds 10
$After = Get-DCInstalledVersion
if (-not $After) { Write-Log "ERROR: Desktop Connector not found after install."; exit 1 }
Write-Log "Installed version after update: $After"

if ($After -ne $Expected) {
    Write-Log "WARNING: Expected $Expected, found $After."
    exit 1
}
Write-Log "SUCCESS."
#endregion

#region Cleanup
Remove-Item -Path $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
if (Test-Path $WorkDir) {
    Write-Log "WARNING: Could not fully remove $WorkDir. Install succeeded; leftover files need manual cleanup."
} else {
    Write-Log "Cleanup complete: removed $WorkDir."
}
exit 0
#endregion