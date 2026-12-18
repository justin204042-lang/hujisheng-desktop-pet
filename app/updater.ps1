# 桌宠自动更新核心库（同时被主程序与 update-worker.ps1 使用）。
# 只依赖 Windows 自带的 PowerShell 5.1 / .NET Framework，不依赖第三方工具。

function ConvertTo-NormalizedVersion {
    param([string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return [version]"0.0.0" }
    $text = $Version.Trim().TrimStart("v", "V")
    $text = ($text -split "[-+]")[0]
    $parsed = $null
    if ([version]::TryParse($text, [ref]$parsed)) {
        return [version]$parsed
    }
    return [version]"0.0.0"
}

function Test-UpdateVersionNewer {
    param([string]$LatestVersion, [string]$CurrentVersion)
    return ((ConvertTo-NormalizedVersion $LatestVersion) -gt (ConvertTo-NormalizedVersion $CurrentVersion))
}

function Get-UpdaterWebClient {
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    }
    catch {
        # 旧系统没有 Tls12 枚举时忽略，由运行时默认协议处理。
    }
    $client = [System.Net.WebClient]::new()
    $client.Encoding = [System.Text.Encoding]::UTF8
    $client.Headers["User-Agent"] = "DesktopPet-Updater/1.0"
    $client.Headers["Accept"] = "application/vnd.github+json, application/json, */*"
    $client.Headers["Cache-Control"] = "no-cache"
    return $client
}

function Get-UpdateHostExe {
    # 优先使用当前 PowerShell 7（宿主）；没有时回退系统自带的 Windows PowerShell 5.1。
    if ($PSVersionTable.PSEdition -eq "Core") {
        try {
            $pwshCandidate = Join-Path $PSHOME "pwsh.exe"
            if (Test-Path -LiteralPath $pwshCandidate) { return $pwshCandidate }
        }
        catch { }
    }
    $winPs = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path -LiteralPath $winPs) { return $winPs }
    return "powershell.exe"
}

function Get-FileSha256Hex {
    param([string]$Path)
    # 用 .NET 直接算 SHA-256，不依赖 Get-FileHash cmdlet；避免子进程继承异常 PSModulePath 时找不到命令。
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $hash = $sha.ComputeHash($stream)
            return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
        }
        finally {
            $stream.Dispose()
        }
    }
    finally {
        $sha.Dispose()
    }
}

function Get-UpdaterText {
    param([string]$Url)
    $client = Get-UpdaterWebClient
    try {
        return $client.DownloadString($Url)
    }
    finally {
        $client.Dispose()
    }
}

function Save-UpdaterFile {
    param([string]$Url, [string]$Path)
    $parent = Split-Path -Parent $Path
    if ($parent) { [System.IO.Directory]::CreateDirectory($parent) | Out-Null }
    $tempPath = "$Path.download"
    if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue }
    $client = Get-UpdaterWebClient
    try {
        $client.DownloadFile($Url, $tempPath)
    }
    finally {
        $client.Dispose()
    }
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tempPath -Destination $Path -Force
}

function Get-UpdaterFeedUrl {
    param([string]$Repository, [string]$MockFeedPath = "")
    if (-not [string]::IsNullOrWhiteSpace($MockFeedPath)) {
        if ($MockFeedPath -match '^[a-zA-Z][a-zA-Z0-9+.-]*://') { return $MockFeedPath }
        return ([System.Uri]::new([System.IO.Path]::GetFullPath($MockFeedPath))).AbsoluteUri
    }
    if ([string]::IsNullOrWhiteSpace($Repository)) {
        throw "尚未配置更新仓库。"
    }
    return "https://api.github.com/repos/$($Repository.Trim('/'))/releases/latest"
}

function Get-LatestReleaseInfo {
    param(
        [string]$Repository,
        [string]$MockFeedPath = "",
        [string]$InstallerPattern = "*-Setup-*.exe"
    )
    $repo = $Repository.Trim('/')

    if ([string]::IsNullOrWhiteSpace($MockFeedPath)) {
        # 正式 GitHub 更新：直接走 releases/latest/download 与 releases/download 的静态下载，
        # 不调用 api.github.com，避免匿名 API 每小时 60 次的限流（共享出口 IP 很容易触发）。
        if ([string]::IsNullOrWhiteSpace($repo)) { throw "尚未配置更新仓库。" }
        $manifestUrl = "https://github.com/$repo/releases/latest/download/latest.json"
        $manifest = (Get-UpdaterText -Url $manifestUrl) | ConvertFrom-Json
        if ($null -eq $manifest -or $null -eq $manifest.installer) {
            throw "更新清单格式不正确。"
        }
        $version = ([string]$manifest.version).Trim()
        if ([string]::IsNullOrWhiteSpace($version)) { throw "更新清单缺少版本号。" }
        $tag = ([string]$manifest.tag).Trim()
        if ([string]::IsNullOrWhiteSpace($tag)) { $tag = "v$version" }
        $installer = $manifest.installer
        $installerName = [string]$installer.name
        if ([string]::IsNullOrWhiteSpace($installerName)) { throw "更新清单缺少安装包文件名。" }
        $installerUrl = "https://github.com/$repo/releases/download/$tag/$installerName"
        $sha256 = ([string]$installer.sha256).Trim().ToLowerInvariant()
        if ($sha256 -notmatch '^[0-9a-f]{64}$') {
            throw "更新清单缺少有效的安装包 SHA-256。"
        }
        return [pscustomobject]@{
            Version = $version
            TagName = $tag
            PublishedAt = [string]$manifest.publishedAt
            Notes = if ($null -ne $manifest.notes) { [string]$manifest.notes } else { "" }
            InstallerName = $installerName
            InstallerUrl = $installerUrl
            InstallerSha256 = $sha256
            InstallerSize = if ($null -ne $installer.size) { [long]$installer.size } else { 0 }
            ReleaseUrl = "https://github.com/$repo/releases/tag/$tag"
        }
    }

    # 测试/内网镜像模式：读取模拟的 GitHub Release JSON 与清单文件。
    $feedUrl = Get-UpdaterFeedUrl -Repository $Repository -MockFeedPath $MockFeedPath
    $rawRelease = Get-UpdaterText -Url $feedUrl
    $release = $rawRelease | ConvertFrom-Json
    if ($null -eq $release -or [string]::IsNullOrWhiteSpace([string]$release.tag_name)) {
        throw "更新源返回的数据无效（缺少版本标签）。"
    }
    $assets = @($release.assets)
    $manifestAsset = $assets | Where-Object { $_.name -eq "latest.json" } | Select-Object -First 1
    if ($null -eq $manifestAsset) { throw "更新源缺少 latest.json 更新清单。" }
    $manifest = (Get-UpdaterText -Url ([string]$manifestAsset.browser_download_url)) | ConvertFrom-Json
    if ($null -eq $manifest -or $null -eq $manifest.installer) { throw "更新清单格式不正确。" }
    $version = [string]$manifest.version
    if ([string]::IsNullOrWhiteSpace($version)) { $version = ([string]$release.tag_name).TrimStart("v", "V") }
    $installer = $manifest.installer
    $installerName = [string]$installer.name
    $installerAsset = $assets | Where-Object { $_.name -eq $installerName } | Select-Object -First 1
    $installerUrl = if ($null -ne $installerAsset) { [string]$installerAsset.browser_download_url } else { [string]$installer.url }
    if ([string]::IsNullOrWhiteSpace($installerUrl)) { throw "更新清单缺少安装包下载地址。" }
    $sha256 = ([string]$installer.sha256).Trim().ToLowerInvariant()
    if ($sha256 -notmatch '^[0-9a-f]{64}$') { throw "更新清单缺少有效的安装包 SHA-256。" }
    return [pscustomobject]@{
        Version = $version
        TagName = [string]$release.tag_name
        PublishedAt = [string]$release.published_at
        Notes = if ($null -ne $manifest.notes) { [string]$manifest.notes } else { [string]$release.body }
        InstallerName = $installerName
        InstallerUrl = $installerUrl
        InstallerSha256 = $sha256
        InstallerSize = if ($null -ne $installer.size) { [long]$installer.size } else { 0 }
        ReleaseUrl = [string]$release.html_url
    }
}

function Write-UpdaterResult {
    param([string]$ResultPath, [hashtable]$Result)
    if ([string]::IsNullOrWhiteSpace($ResultPath)) { return }
    $parent = Split-Path -Parent $ResultPath
    if ($parent) { [System.IO.Directory]::CreateDirectory($parent) | Out-Null }
    $tempPath = "$ResultPath.tmp"
    $json = $Result | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($tempPath, $json, [System.Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $ResultPath) { Remove-Item -LiteralPath $ResultPath -Force }
    Move-Item -LiteralPath $tempPath -Destination $ResultPath -Force
}

function Invoke-UpdateCheck {
    param(
        [string]$DataRoot,
        [string]$CurrentVersion,
        [string]$Repository,
        [string]$ResultPath,
        [switch]$AutoDownload,
        [string]$MockFeedPath = "",
        [string]$InstallerPattern = "*-Setup-*.exe"
    )
    $result = [ordered]@{
        status = "error"
        currentVersion = $CurrentVersion
        latestVersion = ""
        checkedAt = [DateTime]::UtcNow.ToString("o")
        message = ""
        installerPath = ""
        installerSha256 = ""
        notes = ""
        releaseUrl = ""
    }
    try {
        $latest = Get-LatestReleaseInfo -Repository $Repository -MockFeedPath $MockFeedPath -InstallerPattern $InstallerPattern
        $result.latestVersion = $latest.Version
        $result.notes = $latest.Notes
        $result.releaseUrl = $latest.ReleaseUrl
        if (-not (Test-UpdateVersionNewer -LatestVersion $latest.Version -CurrentVersion $CurrentVersion)) {
            $result.status = "up-to-date"
            Write-UpdaterResult -ResultPath $ResultPath -Result $result
            return $result
        }
        if (-not $AutoDownload) {
            $result.status = "available"
            Write-UpdaterResult -ResultPath $ResultPath -Result $result
            return $result
        }

        $downloadDir = Join-Path (Join-Path $DataRoot "updates") $latest.Version
        [System.IO.Directory]::CreateDirectory($downloadDir) | Out-Null
        $target = Join-Path $downloadDir $latest.InstallerName
        if (Test-Path -LiteralPath $target) {
            $existingHash = Get-FileSha256Hex -Path $target
            if ($existingHash -ne $latest.InstallerSha256) {
                Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not (Test-Path -LiteralPath $target)) {
            Save-UpdaterFile -Url $latest.InstallerUrl -Path $target
        }
        $actualHash = Get-FileSha256Hex -Path $target
        if ($actualHash -ne $latest.InstallerSha256) {
            Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            throw "安装包校验失败（SHA-256 不匹配），已删除下载文件。"
        }
        $actualSize = (Get-Item -LiteralPath $target).Length
        if ($latest.InstallerSize -gt 0 -and $actualSize -ne $latest.InstallerSize) {
            Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            throw "安装包大小校验失败，已删除下载文件。"
        }
        $result.status = "available"
        $result.installerPath = $target
        $result.installerSha256 = $latest.InstallerSha256
        Write-UpdaterResult -ResultPath $ResultPath -Result $result
        return $result
    }
    catch {
        $result.status = "error"
        $result.message = $_.Exception.Message
        try { Write-UpdaterResult -ResultPath $ResultPath -Result $result } catch { }
        throw
    }
}

function Invoke-UpdateApply {
    param(
        [string]$AppRoot,
        [string]$DataRoot,
        [string]$InstallerPath,
        [string]$ExpectedSha256,
        [int]$PetPid = 0,
        [string]$LaunchPath = ""
    )
    $updateRoot = Join-Path $DataRoot "update"
    [System.IO.Directory]::CreateDirectory($updateRoot) | Out-Null
    $logPath = Join-Path $updateRoot "apply.log"
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("$(Get-Date -Format o) update apply start")
    try {
        if (-not (Test-Path -LiteralPath $InstallerPath)) { throw "安装包不存在：$InstallerPath" }
        $actualHash = Get-FileSha256Hex -Path $InstallerPath
        if ([string]::IsNullOrWhiteSpace($ExpectedSha256) -or $actualHash -ne $ExpectedSha256.ToLowerInvariant()) {
            throw "安装包 SHA-256 校验失败，已中止更新。"
        }
        $lines.Add("hash ok: $actualHash")

        if ($PetPid -gt 0) {
            $deadline = [DateTime]::UtcNow.AddSeconds(20)
            while ([DateTime]::UtcNow -lt $deadline) {
                $proc = Get-Process -Id $PetPid -ErrorAction SilentlyContinue
                if ($null -eq $proc -or $proc.HasExited) { break }
                Start-Sleep -Milliseconds 250
            }
            $proc = Get-Process -Id $PetPid -ErrorAction SilentlyContinue
            if ($null -ne $proc -and -not $proc.HasExited) {
                Stop-Process -Id $PetPid -Force -ErrorAction SilentlyContinue
                $lines.Add("stopped pet pid $PetPid")
            }
        }
        Start-Sleep -Milliseconds 500

        $stopVoice = Join-Path $AppRoot "stop-voice-api.ps1"
        if (Test-Path -LiteralPath $stopVoice) {
            try {
                $ps = Get-UpdateHostExe
                & $ps -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $stopVoice | Out-Null
                $lines.Add("voice stopped")
            }
            catch {
                $lines.Add("voice stop warning: $($_.Exception.Message)")
            }
        }

        $installerLog = Join-Path $updateRoot "installer.log"
        $arguments = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /FORCECLOSEAPPLICATIONS /CURRENTUSER /LOG=`"$installerLog`""
        $lines.Add("run installer: $InstallerPath $arguments")
        $setup = Start-Process -FilePath $InstallerPath -ArgumentList $arguments -Wait -PassThru
        $lines.Add("installer exit code: $($setup.ExitCode)")
        if ($setup.ExitCode -ne 0) {
            throw "安装程序返回错误码 $($setup.ExitCode)。"
        }

        # 升级成功后删除已下载的安装包缓存（约 170MB），避免每次更新累积占空间。
        try {
            $downloadDir = Split-Path -Parent $InstallerPath
            if (-not [string]::IsNullOrWhiteSpace($downloadDir) -and $downloadDir -match '\\updates\\' -and (Test-Path -LiteralPath $downloadDir)) {
                Remove-Item -LiteralPath $downloadDir -Recurse -Force -ErrorAction SilentlyContinue
                $lines.Add("cleaned update cache: $downloadDir")
            }
        }
        catch {
            $lines.Add("update cache cleanup warning: $($_.Exception.Message)")
        }

        Start-Sleep -Milliseconds 800
        $relaunch = $LaunchPath
        if ([string]::IsNullOrWhiteSpace($relaunch) -or -not (Test-Path -LiteralPath $relaunch)) {
            foreach ($candidate in @("DieqiPet.exe", "HujishengPet.exe")) {
                $try = Join-Path $AppRoot $candidate
                if (Test-Path -LiteralPath $try) { $relaunch = $try; break }
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($relaunch) -and (Test-Path -LiteralPath $relaunch)) {
            Start-Process -FilePath $relaunch | Out-Null
            $lines.Add("relaunched: $relaunch")
        }
        else {
            $lines.Add("relaunch skipped: launcher not found")
        }
        $lines.Add("$(Get-Date -Format o) update apply success")
        [System.IO.File]::WriteAllLines($logPath, $lines, [System.Text.UTF8Encoding]::new($false))
    }
    catch {
        $lines.Add("ERROR: $($_.Exception.Message)")
        try { [System.IO.File]::WriteAllLines($logPath, $lines, [System.Text.UTF8Encoding]::new($false)) } catch { }
        throw
    }
}
