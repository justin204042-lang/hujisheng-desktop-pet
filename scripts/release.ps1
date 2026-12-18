param(
    [string]$Version = "",
    [string]$NotesFile = "",
    [string]$Notes = "",
    [string]$IsccPath = "",
    [string[]]$KnownSecretFiles = @(),
    [switch]$SkipBuild,
    [switch]$DryRun
)

# 一键发布：构建 -> 隐私扫描 -> Git 提交/标签 -> 推送 GitHub -> 创建 Release 并上传安装包/更新清单。
# 任何隐私扫描失败都会中止，绝不推送或上传。
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$appDir = Join-Path $root "app"
$profile = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $appDir "config\pet-profile.json") | ConvertFrom-Json
$productName = [string]$profile.appTitle
$repoName = "hujisheng-desktop-pet"
$mainVersion = (Get-Content -Raw -LiteralPath (Join-Path $appDir "VERSION")).Trim()
if ([string]::IsNullOrWhiteSpace($Version)) { $Version = $mainVersion }
if ($Version -ne $mainVersion) {
    & (Join-Path $PSScriptRoot "set-version.ps1") -Version $Version
    $profile = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $appDir "config\pet-profile.json") | ConvertFrom-Json
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "版本号必须为 x.y.z：$Version" }

function Find-Tool {
    param([string]$Name, [string[]]$Candidates)
    $fromEnv = [Environment]::GetEnvironmentVariable("PET_" + $Name.ToUpperInvariant() + "_EXE")
    if (-not [string]::IsNullOrWhiteSpace($fromEnv) -and (Test-Path -LiteralPath $fromEnv)) { return $fromEnv }
    foreach ($candidate in $Candidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    $command = Get-Command ($Name + ".exe") -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $command) { return $command.Source }
    return ""
}

$git = Find-Tool -Name "git" -Candidates @(
    (Join-Path $env:LOCALAPPDATA "github-copilot-git-2.53.0-4\cmd\git.exe"),
    "C:\Program Files\Git\cmd\git.exe"
)
$gh = Find-Tool -Name "gh" -Candidates @(
    (Join-Path $env:LOCALAPPDATA "copilot-desktop-gh-2.102.0\gh.exe"),
    "C:\Program Files\GitHub CLI\gh.exe"
)
if ([string]::IsNullOrWhiteSpace($git)) { throw "找不到 git.exe，请通过 PET_GIT_EXE 指定。" }
if ([string]::IsNullOrWhiteSpace($gh)) { throw "找不到 gh.exe，请通过 PET_GH_EXE 指定。" }

# git 凭据助手（gh auth git-credential）需要能找到 git；若系统启用了代理则自动复用。
$gitDir = Split-Path -Parent $git
if ($env:PATH -notlike "*$gitDir*") { $env:PATH = "$gitDir;$env:PATH" }
if ([string]::IsNullOrWhiteSpace($env:HTTPS_PROXY) -and [string]::IsNullOrWhiteSpace($env:HTTP_PROXY)) {
    try {
        $inet = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
        if ($null -ne $inet -and [int]$inet.ProxyEnable -eq 1 -and -not [string]::IsNullOrWhiteSpace([string]$inet.ProxyServer)) {
            $proxy = [string]$inet.ProxyServer
            if ($proxy -notmatch '^https?://') { $proxy = "http://$proxy" }
            $env:HTTP_PROXY = $proxy
            $env:HTTPS_PROXY = $proxy
        }
    }
    catch { }
}

& $gh auth status 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "GitHub CLI 尚未登录。请先在终端运行 gh auth login 完成浏览器授权，再执行发布。"
}
$owner = (& $gh api user --jq ".login").Trim()
if ([string]::IsNullOrWhiteSpace($owner)) { throw "无法获取 GitHub 用户名。" }
$repo = "$owner/$repoName"
$repoUrl = "https://github.com/$repo"

# 把更新仓库写入模板配置（用户数据里的旧配置不参与此字段的发布构建）。
$profile.update.repository = $repo
[System.IO.File]::WriteAllText(
    (Join-Path $appDir "config\pet-profile.json"),
    (($profile | ConvertTo-Json -Depth 12) + "`n"),
    [System.Text.UTF8Encoding]::new($false)
)
Write-Host "Release target: $productName v$Version -> $repo"

$notesFileFull = if (-not [string]::IsNullOrWhiteSpace($NotesFile)) { [System.IO.Path]::GetFullPath($NotesFile) } else { "" }
if ([string]::IsNullOrWhiteSpace($Notes)) {
    if (-not [string]::IsNullOrWhiteSpace($notesFileFull) -and (Test-Path -LiteralPath $notesFileFull)) {
        $Notes = [System.IO.File]::ReadAllText($notesFileFull).Trim()
    }
    else {
        $changelog = Join-Path $root "CHANGELOG.md"
        if (Test-Path -LiteralPath $changelog) {
            $lines = Get-Content -Encoding UTF8 -LiteralPath $changelog
            $collect = $false
            $collected = @()
            foreach ($line in $lines) {
                if ($line -match ('^##\s+\[?v?' + [regex]::Escape($Version) + '\]?')) { $collect = $true; continue }
                if ($collect -and $line -match '^##\s+') { break }
                if ($collect) { $collected += $line }
            }
            $Notes = ($collected -join "`n").Trim()
        }
        if ([string]::IsNullOrWhiteSpace($Notes)) { $Notes = "更新内容见仓库 CHANGELOG.md。" }
    }
}
$notesPath = Join-Path (Join-Path $root "dist") "release-notes-v$Version.md"
[System.IO.Directory]::CreateDirectory((Split-Path -Parent $notesPath)) | Out-Null
[System.IO.File]::WriteAllText($notesPath, $Notes, [System.Text.UTF8Encoding]::new($false))

# 1) 构建与 payload 扫描。
if (-not $SkipBuild) {
    & (Join-Path $PSScriptRoot "build.ps1") -Version $Version -IsccPath $IsccPath -Notes $Notes -KnownSecretFiles $KnownSecretFiles
    if ($LASTEXITCODE -ne 0) { throw "构建失败，已中止发布。" }
}
$manifestPath = Join-Path (Join-Path $root "dist") "latest.json"
$sumsPath = Join-Path (Join-Path $root "dist") "SHA256SUMS.txt"
if (-not (Test-Path -LiteralPath $manifestPath)) { throw "缺少 dist\latest.json，无法发布。" }
$manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath $manifestPath | ConvertFrom-Json
$setupPath = Join-Path (Join-Path $root "dist") ([string]$manifest.installer.name)
if (-not (Test-Path -LiteralPath $setupPath)) { throw "缺少安装包：$setupPath" }

# 2) 整个工作树 + Git 历史隐私扫描（排除运行时第三方库与构建目录）。
& (Join-Path $PSScriptRoot "scan-secrets.ps1") -Root $root -SkipRuntime -KnownSecretFiles $KnownSecretFiles -GitHistory
if ($LASTEXITCODE -ne 0) { throw "隐私扫描未通过，已中止发布。" }
& (Join-Path $PSScriptRoot "scan-secrets.ps1") -Root $root -Target $setupPath -KnownSecretFiles $KnownSecretFiles
if ($LASTEXITCODE -ne 0) { throw "安装包隐私扫描未通过，已中止发布。" }

if ($DryRun) {
    Write-Host "DRY RUN: build + secret scan passed; nothing has been committed, pushed or published."
    Write-Host "Installer: $setupPath"
    Write-Host "Manifest:  $manifestPath"
    return
}

# 3) 初始化/检查 Git 仓库与身份。
if (-not (Test-Path -LiteralPath (Join-Path $root ".git"))) {
    & $git -C $root init -b main | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git init 失败。" }
}
$gitName = (& $git -C $root config user.name 2>$null)
if ([string]::IsNullOrWhiteSpace($gitName)) {
    & $git -C $root config user.name $owner
    & $git -C $root config user.email "$owner@users.noreply.github.com"
}
$tagOutput = & $git -C $root tag -l "v$Version"
$existingTag = if ($null -eq $tagOutput) { "" } else { ([string]$tagOutput).Trim() }
if (-not [string]::IsNullOrWhiteSpace($existingTag)) {
    throw "本地已存在标签 v$Version。请先用 scripts\set-version.ps1 提升到新版本号后再发布。"
}

# 4) 创建远端仓库（若不存在）并绑定 origin。
& $gh repo view $repo 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Host "Creating GitHub repository $repo ..."
    & $gh repo create $repo --public --description "$productName 独立桌宠（安装包 + 自动更新）"
    if ($LASTEXITCODE -ne 0) { throw "创建 GitHub 仓库失败。" }
}
$origin = (& $git -C $root remote get-url origin 2>$null)
if ([string]::IsNullOrWhiteSpace($origin)) {
    & $git -C $root remote add origin "$repoUrl.git"
}
elseif ($origin -notmatch [regex]::Escape($repo)) {
    & $git -C $root remote set-url origin "$repoUrl.git"
}

# 5) 提交并打标签。
& $git -C $root add -A
$statusOutput = & $git -C $root status --porcelain
$status = if ($null -eq $statusOutput) { "" } else { ([string]$statusOutput).Trim() }
if (-not [string]::IsNullOrWhiteSpace($status)) {
    & $git -C $root commit -m "release: $productName v$Version"
    if ($LASTEXITCODE -ne 0) { throw "git commit 失败。" }
}
& $git -C $root tag -a "v$Version" -m "$productName v$Version"
if ($LASTEXITCODE -ne 0) { throw "git tag 失败。" }

# 6) 提交后再次扫描历史和暂存内容；失败则撤回本地提交/标签，不推送。
& (Join-Path $PSScriptRoot "scan-secrets.ps1") -Root $root -SkipRuntime -KnownSecretFiles $KnownSecretFiles -GitHistory
if ($LASTEXITCODE -ne 0) {
    & $git -C $root tag -d "v$Version" | Out-Null
    & $git -C $root reset --soft HEAD~1 | Out-Null
    throw "提交后隐私扫描未通过，已撤回本地提交和标签，未推送。"
}

# 7) 推送主分支和标签，创建 GitHub Release 并上传资产。
& $git -C $root push -u origin main
if ($LASTEXITCODE -ne 0) { throw "git push main 失败。" }
& $git -C $root push origin "v$Version"
if ($LASTEXITCODE -ne 0) { throw "git push tag 失败。" }
$releaseArgs = @(
    "release", "create", "v$Version", $setupPath, $manifestPath, $sumsPath,
    "--repo", $repo,
    "--title", "$productName v$Version",
    "--notes-file", $notesPath,
    "--latest"
)
& $gh @releaseArgs
if ($LASTEXITCODE -ne 0) { throw "创建 GitHub Release 失败。" }
$releaseInfo = (& $gh release view "v$Version" --repo $repo --json tagName,isDraft,isPrerelease,url,assets) | ConvertFrom-Json
if ($releaseInfo.isDraft -or $releaseInfo.isPrerelease) { throw "Release 状态异常（draft/prerelease）。" }
Write-Host "RELEASE OK: $($releaseInfo.url)"
Write-Host "Assets: $(@($releaseInfo.assets).Count)"
Write-Host "Installer SHA256: $($manifest.installer.sha256)"
