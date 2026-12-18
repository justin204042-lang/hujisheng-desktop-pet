param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [string]$Target = "",
    [string[]]$KnownSecretFiles = @(),
    [switch]$SkipRuntime,
    [switch]$GitHistory
)

# 发布前隐私扫描：禁止密钥/个人数据文件进入仓库或安装包，并扫描已知 Key 与常见凭据模式。
# 本脚本只报告文件路径与脱敏信息，绝不打印 Key 本身。
$ErrorActionPreference = "Stop"
$Root = [System.IO.Path]::GetFullPath($Root)
$scanRoot = if ([string]::IsNullOrWhiteSpace($Target)) { $Root } elseif ([System.IO.Path]::IsPathRooted($Target)) { [System.IO.Path]::GetFullPath($Target) } else { [System.IO.Path]::GetFullPath((Join-Path $Root $Target)) }
$findings = [System.Collections.Generic.List[string]]::new()
$knownSecrets = [System.Collections.Generic.List[string]]::new()
$seenSecretValues = [System.Collections.Generic.HashSet[string]]::new()

function Add-KnownSecretValue {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return }
    $trimmed = $Value.Trim()
    if ($trimmed.Length -lt 8) { return }
    if ($seenSecretValues.Add($trimmed)) { $knownSecrets.Add($trimmed) }
}

function Add-KnownSecretFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return }
    $name = [System.IO.Path]::GetFileName($Path)
    if ($name -match '(secret|key).*\.xml$') {
        try {
            $credential = Import-Clixml -LiteralPath $Path
            $plain = $credential.GetNetworkCredential().Password
            Add-KnownSecretValue $plain
        }
        catch { }
        return
    }
    if ($name -match '\.(txt|json|env|ini)$') {
        try {
            $text = [System.IO.File]::ReadAllText($Path).Trim()
            if ($name -eq "ai-config.json") {
                try {
                    $obj = $text | ConvertFrom-Json
                    if ($null -ne $obj.apiKey) { Add-KnownSecretValue ([string]$obj.apiKey) }
                }
                catch { }
            }
            else {
                Add-KnownSecretValue $text
            }
        }
        catch { }
    }
}

# 自动收集本机可能存在的真实 Key（明文兜底 + DPAPI 解密），用于比对泄漏。
$dataDirName = "DieqiDesktopPet"
try {
    $profilePath = Join-Path $Root "app\config\pet-profile.json"
    if (Test-Path -LiteralPath $profilePath) {
        $profile = Get-Content -Raw -Encoding UTF8 -LiteralPath $profilePath | ConvertFrom-Json
        if (-not [string]::IsNullOrWhiteSpace([string]$profile.dataDirectory)) { $dataDirName = [string]$profile.dataDirectory }
    }
}
catch { }
$autoSecretFiles = @(
    (Join-Path $Root "app\config\deepseek-key.txt"),
    (Join-Path $Root "app\config\deepseek-secret.xml"),
    (Join-Path $env:LOCALAPPDATA (Join-Path $dataDirName "config\deepseek-key.txt")),
    (Join-Path $env:LOCALAPPDATA (Join-Path $dataDirName "config\deepseek-secret.xml"))
)
foreach ($path in $autoSecretFiles) { Add-KnownSecretFile -Path $path }
foreach ($path in $KnownSecretFiles) {
    if (-not [string]::IsNullOrWhiteSpace($path)) { Add-KnownSecretFile -Path $path }
}

$forbiddenNames = @(
    "deepseek-key.txt", "deepseek-secret.xml", "ai-secret.xml", ".env",
    "chat-history.json", "settings.json", "todos.json", "reminders.json",
    "id_rsa", "id_ed25519", "credentials.json", "secrets.json"
)
$textExtensions = @(".ps1", ".psm1", ".psd1", ".json", ".md", ".txt", ".yml", ".yaml", ".xml", ".ini", ".cfg", ".conf", ".cs", ".iss", ".py", ".js", ".mjs", ".cjs", ".cmd", ".bat", ".toml", ".sh", ".gitignore", ".gitattributes")
$genericPatterns = @(
    @{ Name = "OpenAI/DeepSeek 风格密钥 (sk-...)"; Regex = 'sk-[A-Za-z0-9_\-]{20,}' },
    @{ Name = "Bearer 令牌"; Regex = '(?i)Authorization\s*[:=]\s*["'']?Bearer\s+[A-Za-z0-9._\-]{20,}' },
    @{ Name = "硬编码 apiKey/token 字符串"; Regex = '(?i)(?:api[_-]?key|secret[_-]?key|access[_-]?token)\s*[:=]\s*["''][A-Za-z0-9._\-]{20,}["'']' }
)

$skipDirPattern = '(?i)[\\/](\.git|node_modules|voice-runtime)([\\/]|$)'
# 扫描项目根目录时跳过构建产物；扫描 build\payload 或 dist\*.exe 时不能跳过（否则会 0 文件漏扫）。
if ($scanRoot.TrimEnd('\', '/') -ieq $Root.TrimEnd('\', '/')) {
    $skipDirPattern = '(?i)[\\/](\.git|build|dist|node_modules|voice-runtime)([\\/]|$)'
}
$runtimePattern = '(?i)[\\/](app[\\/])?runtime([\\/]|$)'

if (-not (Test-Path -LiteralPath $scanRoot)) { throw "扫描目标不存在：$scanRoot" }
$files = @(Get-ChildItem -LiteralPath $scanRoot -Recurse -File -Force | Where-Object { $_.FullName -notmatch $skipDirPattern })
$scannedText = 0
$scannedBinary = 0
$scannedTotal = 0

foreach ($file in $files) {
    $relative = $file.FullName.Substring($scanRoot.TrimEnd('\', '/').Length).TrimStart('\', '/')
    $inRuntime = ($file.FullName -match $runtimePattern)
    if ($SkipRuntime -and $inRuntime) { continue }
    $scannedTotal++

    if (-not $inRuntime) {
        if ($forbiddenNames -contains $file.Name.ToLowerInvariant() -or $file.Name -match '(?i)^\.?env(\..+)?$' -or
            $file.Name -match '(?i)\.(pem|pfx|p12|key)$' -or $file.Name -match '(?i)\.pid$' -or
            $file.Name -match '(?i)^(deepseek-key|deepseek-secret|chat-history|ai-secret)' -or
            $file.Name -match '(?i)\.bak-') {
            $findings.Add("禁止文件: $relative ($($file.Length) B)")
        }
    }

    if ($file.Length -gt 200MB) { continue }
    if ($inRuntime) {
        # 运行时不扫通用模式（第三方库可能含示例 token），但必须扫真实 Key。
        if ($knownSecrets.Count -gt 0) {
            try {
                $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
                $ascii = [System.Text.Encoding]::UTF8.GetString($bytes)
                foreach ($secret in $knownSecrets) {
                    if ($ascii.Contains($secret)) { $findings.Add("运行时文件包含真实 API Key（已脱敏）: $relative") }
                }
            }
            catch { }
        }
        $scannedBinary++
        continue
    }

    if ($file.Length -le 5MB) {
        $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
        $isText = ($textExtensions -contains $file.Extension.ToLowerInvariant()) -or $file.Name -in @(".gitignore", ".gitattributes", "LICENSE", "VERSION")
        $content = [System.Text.Encoding]::UTF8.GetString($bytes)
        foreach ($secret in $knownSecrets) {
            if ($content.Contains($secret)) {
                $relativeDisplay = $relative
                $findings.Add("发现真实 API Key（已脱敏）: $relativeDisplay")
                break
            }
        }
        if ($isText) {
            $scannedText++
            foreach ($pattern in $genericPatterns) {
                $match = [regex]::Match($content, $pattern.Regex)
                if ($match.Success) {
                    # 配置模板允许留空字段；仅对非空、像真实凭据的值报告。
                    $findings.Add("疑似凭据（$($pattern.Name)，已脱敏）: $relative")
                }
            }
            if ($file.Name -eq "ai-config.json") {
                try {
                    $cfg = $content | ConvertFrom-Json
                    if ($null -ne $cfg.PSObject.Properties["apiKey"] -and -not [string]::IsNullOrWhiteSpace([string]$cfg.apiKey)) {
                        $findings.Add("ai-config.json 含非空 apiKey 字段（已脱敏）: $relative")
                    }
                }
                catch { }
            }
        }
        else {
            $scannedBinary++
        }
    }
    else {
        # 大型非运行时文件（例如安装包本体）：仅用已知真实 Key 做原文比对。
        if ($knownSecrets.Count -gt 0) {
            try {
                $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
                $text = [System.Text.Encoding]::UTF8.GetString($bytes)
                foreach ($secret in $knownSecrets) {
                    if ($text.Contains($secret)) { $findings.Add("发现真实 API Key（已脱敏）: $relative") }
                }
            }
            catch { }
        }
        $scannedBinary++
    }
}

if ($GitHistory -and -not (Test-Path -LiteralPath (Join-Path $Root ".git"))) {
    Write-Host "Git history scan: no .git repository yet, skipped."
}
elseif ($GitHistory) {
    $git = $null
    foreach ($candidate in @(
        (Join-Path $env:LOCALAPPDATA "github-copilot-git-2.53.0-4\cmd\git.exe"),
        "C:\Program Files\Git\cmd\git.exe"
    )) {
        if (Test-Path -LiteralPath $candidate) { $git = $candidate; break }
    }
    if ($null -eq $git) { $git = "git" }
    try {
        $history = & $git -C $Root log --all --format="commit %H" -p 2>$null | Out-String
        if (-not [string]::IsNullOrWhiteSpace($history)) {
            foreach ($secret in $knownSecrets) {
                if ($history.Contains($secret)) { $findings.Add("Git 历史中发现真实 API Key（已脱敏）") }
            }
            foreach ($pattern in $genericPatterns) {
                if ([regex]::IsMatch($history, $pattern.Regex)) {
                    $findings.Add("Git 历史中发现疑似凭据（$($pattern.Name)，已脱敏）")
                }
            }
        }
    }
    catch {
        $findings.Add("无法扫描 Git 历史: $($_.Exception.Message)")
    }
}

if ($scannedTotal -eq 0) {
    Write-Host "SECRET SCAN FAILED: 没有扫描到任何文件（目标路径错误或过滤规则过宽），拒绝视为通过。"
    exit 1
}
Write-Host "Secret scan target: $scanRoot"
Write-Host "Files scanned: $scannedTotal (text=$scannedText, binary/runtime=$scannedBinary); known real secrets loaded: $($knownSecrets.Count)"
if ($findings.Count -gt 0) {
    Write-Host "SECRET SCAN FAILED: $($findings.Count) finding(s)"
    foreach ($finding in ($findings | Select-Object -Unique)) { Write-Host "  - $finding" }
    exit 1
}
Write-Host "SECRET SCAN PASSED: no key or private user data found."
exit 0
