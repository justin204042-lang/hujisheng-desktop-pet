param(
    [string]$Version = "",
    [string]$IsccPath = "",
    [string]$Notes = "",
    [string[]]$KnownSecretFiles = @(),
    [switch]$SkipSecretScan,
    [switch]$SkipInstaller
)

# 构建槲寄生桌宠安装包：整理 payload -> 编译启动器 -> 隐私扫描 -> Inno Setup -> 更新清单。
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$appDir = Join-Path $root "app"
$profilePath = Join-Path $appDir "config\pet-profile.json"
$profile = Get-Content -Raw -Encoding UTF8 -LiteralPath $profilePath | ConvertFrom-Json
$versionFile = Join-Path $appDir "VERSION"
$sourceVersion = if (Test-Path -LiteralPath $versionFile) { (Get-Content -Raw -LiteralPath $versionFile).Trim() } else { "" }
if ([string]::IsNullOrWhiteSpace($sourceVersion)) { $sourceVersion = ([string]$profile.version).Trim() }
if ([string]::IsNullOrWhiteSpace($Version)) { $Version = $sourceVersion }
if ($Version -ne $sourceVersion) {
    throw "构建版本 $Version 与 app\VERSION 的 $sourceVersion 不一致；请先用 scripts\set-version.ps1 更新版本号。"
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "版本号必须为 x.y.z：$Version" }

$productName = "槲寄生桌宠"
$exeName = "HujishengPet.exe"
$issName = "HujishengPet.iss"
$mainScript = "hujisheng-pet.ps1"
$defaultRepo = "hujisheng-desktop-pet"
$buildDir = Join-Path $root "build"
$payloadDir = Join-Path $buildDir "payload"
$distDir = Join-Path $root "dist"
[System.IO.Directory]::CreateDirectory($buildDir) | Out-Null
[System.IO.Directory]::CreateDirectory($distDir) | Out-Null

Write-Host "== [$productName] build v$Version =="
$required = @(
    (Join-Path $appDir $mainScript),
    (Join-Path $appDir "runtime\python.exe"),
    (Join-Path $appDir "voice-lite\model.onnx"),
    (Join-Path $appDir "voice-lite\model.onnx.json"),
    (Join-Path $appDir "voice-lite\tts_server.py")
)
foreach ($path in $required) {
    if (-not (Test-Path -LiteralPath $path)) { throw "缺少构建所需文件：$path" }
}

# 1) 整理干净的 payload（排除密钥、日志、运行时状态、缓存）。
if (Test-Path -LiteralPath $payloadDir) { Remove-Item -LiteralPath $payloadDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $payloadDir | Out-Null
$roboArgs = @(
    $appDir, $payloadDir, "/E", "/NFL", "/NDL", "/NJH", "/NJS", "/NP", "/R:2", "/W:1",
    "/XD", "voice-runtime", "__pycache__", "smoke-settings",
    "/XF", "deepseek-key.txt", "deepseek-secret.xml", "ai-secret.xml", "*.log", "*.pid", "*.bak-*", "*.tmp", "*.download", "chat-history.json"
)
& robocopy @roboArgs | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy 复制 payload 失败，exit=$LASTEXITCODE" }
$global:LASTEXITCODE = 0

foreach ($docName in @("使用说明.md", "THIRD_PARTY_NOTICES.txt")) {
    $docSource = Join-Path $root $docName
    if (Test-Path -LiteralPath $docSource) { Copy-Item -LiteralPath $docSource -Destination (Join-Path $payloadDir $docName) -Force }
}
if (-not (Test-Path -LiteralPath (Join-Path $payloadDir "使用说明.md"))) {
    throw "缺少用户文档 使用说明.md"
}

# 2) 编译无控制台启动器（Windows 自带 .NET Framework csc，无需额外工具）。
$csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path -LiteralPath $csc)) { $csc = Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319\csc.exe" }
if (-not (Test-Path -LiteralPath $csc)) { throw "找不到 .NET Framework csc.exe，无法编译启动器。" }
$iconPath = Join-Path $root "installer\assets\icon.ico"
$launcherSource = Join-Path $root "installer\launcher.cs"
& $csc /nologo /target:winexe /optimize+ "/win32icon:$iconPath" "/out:$(Join-Path $payloadDir $exeName)" $launcherSource
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $payloadDir $exeName))) {
    throw "启动器编译失败。"
}

# 3) 对最终进入安装包的全部文件做隐私/密钥扫描。
if (-not $SkipSecretScan) {
    $scanScript = Join-Path $PSScriptRoot "scan-secrets.ps1"
    & $scanScript -Root $root -Target $payloadDir -KnownSecretFiles $KnownSecretFiles
    if ($LASTEXITCODE -ne 0) { throw "隐私扫描未通过，已中止构建。" }
}

if ($SkipInstaller) {
    Write-Host "Payload ready: $payloadDir (installer skipped)"
    return
}

# 4) 定位 Inno Setup 并编译安装包。
if ([string]::IsNullOrWhiteSpace($IsccPath)) { $IsccPath = [string]$env:ISCC_EXE }
if ([string]::IsNullOrWhiteSpace($IsccPath) -or -not (Test-Path -LiteralPath $IsccPath)) {
    $candidates = @(
        (Join-Path $root "tools\inno\ISCC.exe"),
        (Join-Path (Split-Path -Parent $root) "tools\inno\ISCC.exe"),
        "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
        "C:\Program Files\Inno Setup 6\ISCC.exe"
    )
    $IsccPath = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
if ([string]::IsNullOrWhiteSpace($IsccPath) -or -not (Test-Path -LiteralPath $IsccPath)) {
    throw "找不到 ISCC.exe。请通过 -IsccPath 或环境变量 ISCC_EXE 指定 Inno Setup 编译器。"
}

$repo = ([string]$profile.update.repository).Trim()
$repoUrl = if ($repo -match '^[^/\s]+/[^/\s]+$') { "https://github.com/$repo" } else { "https://github.com/REPLACE_ME/$defaultRepo" }
$issPath = Join-Path $root "installer\$issName"
$setupPath = Join-Path $distDir ("{0}-Setup-{1}.exe" -f ($exeName -replace '\.exe$', ''), $Version)
if (Test-Path -LiteralPath $setupPath) { Remove-Item -LiteralPath $setupPath -Force }
& $IsccPath "/DAppVersion=$Version" "/DRepoUrl=$repoUrl" "/Qp" $issPath
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $setupPath)) {
    throw "Inno Setup 编译失败，exit=$LASTEXITCODE"
}

# 5) 生成更新清单与校验文件。
$hash = (Get-FileHash -LiteralPath $setupPath -Algorithm SHA256).Hash.ToLowerInvariant()
$size = (Get-Item -LiteralPath $setupPath).Length
$installerName = Split-Path -Leaf $setupPath
$manifest = [ordered]@{
    version = $Version
    tag = "v$Version"
    publishedAt = [DateTime]::UtcNow.ToString("o")
    notes = $Notes
    installer = [ordered]@{
        name = $installerName
        sha256 = $hash
        size = $size
    }
}
$manifestPath = Join-Path $distDir "latest.json"
[System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
[System.IO.File]::WriteAllText((Join-Path $distDir "SHA256SUMS.txt"), "$hash  $installerName`n", [System.Text.UTF8Encoding]::new($false))
[System.IO.File]::WriteAllText((Join-Path $distDir "build-info.json"), ([ordered]@{
    product = $productName
    version = $Version
    builtAt = [DateTime]::UtcNow.ToString("o")
    installer = $installerName
    sha256 = $hash
    size = $size
    repo = $repo
} | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

Write-Host "Installer: $setupPath"
Write-Host "Size: $size bytes; SHA256: $hash"
Write-Host "Manifest: $manifestPath"
Write-Host "BUILD OK"
