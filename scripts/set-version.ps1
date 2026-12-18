param([Parameter(Mandatory = $true)][string]$Version)

# 更新版本号的唯一入口：app\VERSION、app\config\pet-profile.json、主脚本内置默认档案、安装脚本默认值。
$ErrorActionPreference = "Stop"
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "版本号必须为 x.y.z 格式：$Version" }
$root = Split-Path -Parent $PSScriptRoot
$appDir = Join-Path $root "app"
$utf8Bom = [System.Text.UTF8Encoding]::new($true)
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

[System.IO.File]::WriteAllText((Join-Path $appDir "VERSION"), "$Version`n", $utf8NoBom)

$profilePath = Join-Path $appDir "config\pet-profile.json"
$profile = Get-Content -Raw -Encoding UTF8 -LiteralPath $profilePath | ConvertFrom-Json
$profile | Add-Member -NotePropertyName version -NotePropertyValue $Version -Force
$profile | Add-Member -NotePropertyName versionLabel -NotePropertyValue "v$Version" -Force
[System.IO.File]::WriteAllText($profilePath, ($profile | ConvertTo-Json -Depth 12) + "`n", $utf8NoBom)

$mainScript = Get-ChildItem -LiteralPath $appDir -Filter "*-pet.ps1" -File | Select-Object -First 1
if ($null -eq $mainScript) { throw "找不到主脚本 *-pet.ps1" }
$content = [System.IO.File]::ReadAllText($mainScript.FullName)
$start = $content.IndexOf("function Get-DefaultPetProfile")
$end = $content.IndexOf("function ConvertTo-ProfileDictionary", $start)
if ($start -lt 0 -or $end -lt 0) { throw "找不到 Get-DefaultPetProfile 默认档案块。" }
$block = $content.Substring($start, $end - $start)
if ($block -match '\$defaultsJson\s*=\s*@''') {
    $block = [regex]::Replace($block, '"version"\s*:\s*"[^"]+"', '"version": "' + $Version + '"')
    $block = [regex]::Replace($block, '"versionLabel"\s*:\s*"[^"]+"', '"versionLabel": "v' + $Version + '"')
}
else {
    $block = [regex]::Replace($block, '(?m)^(\s*)version\s*=\s*"[^"]+"', ('${1}version = "' + $Version + '"'))
    $block = [regex]::Replace($block, '(?m)^(\s*)versionLabel\s*=\s*"[^"]+"', ('${1}versionLabel = "v' + $Version + '"'))
}
$content = $content.Substring(0, $start) + $block + $content.Substring($end)
[System.IO.File]::WriteAllText($mainScript.FullName, $content, $utf8Bom)

$iss = Get-ChildItem -LiteralPath (Join-Path $root "installer") -Filter "*.iss" -File | Select-Object -First 1
if ($null -ne $iss) {
    $issText = [System.IO.File]::ReadAllText($iss.FullName)
    $issText = [regex]::Replace($issText, '#define AppVersion "[^"]+"', '#define AppVersion "' + $Version + '"')
    [System.IO.File]::WriteAllText($iss.FullName, $issText, $utf8NoBom)
}

Write-Host "Version set to v$Version in app\VERSION, pet-profile.json, $($mainScript.Name) and installer default."
