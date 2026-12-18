param(
    [ValidateSet("check", "apply")]
    [string]$Mode = "check",
    [string]$AppRoot = "",
    [string]$DataRoot = "",
    [string]$CurrentVersion = "",
    [string]$Repository = "",
    [string]$ResultPath = "",
    [switch]$AutoDownload,
    [string]$MockFeedPath = "",
    [string]$InstallerPath = "",
    [string]$ExpectedSha256 = "",
    [int]$PetPid = 0,
    [string]$LaunchPath = ""
)

$ErrorActionPreference = "Stop"
$here = $PSScriptRoot
. (Join-Path $here "updater.ps1")

if ([string]::IsNullOrWhiteSpace($AppRoot)) { $AppRoot = $here }
if ([string]::IsNullOrWhiteSpace($DataRoot)) {
    $DataRoot = Join-Path $env:LOCALAPPDATA "DesktopPetUpdate"
}

if ($Mode -eq "check") {
    try {
        Invoke-UpdateCheck `
            -DataRoot $DataRoot `
            -CurrentVersion $CurrentVersion `
            -Repository $Repository `
            -ResultPath $ResultPath `
            -AutoDownload:$AutoDownload `
            -MockFeedPath $MockFeedPath | Out-Null
        exit 0
    }
    catch {
        exit 1
    }
}

if ($Mode -eq "apply") {
    try {
        Invoke-UpdateApply `
            -AppRoot $AppRoot `
            -DataRoot $DataRoot `
            -InstallerPath $InstallerPath `
            -ExpectedSha256 $ExpectedSha256 `
            -PetPid $PetPid `
            -LaunchPath $LaunchPath
        exit 0
    }
    catch {
        exit 1
    }
}
