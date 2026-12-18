param(
    [switch]$WaitReady,
    [string]$ModelId = ""
)

# 启动随桌宠分发的便携语音服务 voice-lite\tts_server.py。
# 运行时 Python 在应用目录 runtime\python.exe，不依赖系统 Python、GPT-SoVITS 或 OpenMontage。
$ErrorActionPreference = "Stop"
$projectRoot = $PSScriptRoot
$runtimeRoot = Join-Path $projectRoot "voice-runtime"
$liteDir = Join-Path $projectRoot "voice-lite"
$serverScript = Join-Path $liteDir "tts_server.py"
$pidPath = Join-Path $runtimeRoot "voice-api.pid"
$stdoutPath = Join-Path $runtimeRoot "voice-api.out.log"
$stderrPath = Join-Path $runtimeRoot "voice-api.err.log"

$modelPath = Join-Path $liteDir "model.onnx"
$modelConfigPath = Join-Path $liteDir "model.onnx.json"
if (-not (Test-Path -LiteralPath $serverScript)) {
    throw "Missing voice-lite\tts_server.py."
}
if (-not (Test-Path -LiteralPath $modelPath) -or -not (Test-Path -LiteralPath $modelConfigPath)) {
    Write-Host "Voice model not installed; voice service skipped."
    exit 0
}

# 端口以 pet-profile.json 为唯一事实来源（默认 9880）。
$port = 9880
$profilePath = Join-Path $projectRoot "config\pet-profile.json"
if (Test-Path -LiteralPath $profilePath) {
    try {
        $profile = Get-Content -Raw -Encoding UTF8 -LiteralPath $profilePath | ConvertFrom-Json
        if ($null -ne $profile.voicePort -and [int]$profile.voicePort -ge 1 -and [int]$profile.voicePort -le 65535) {
            $port = [int]$profile.voicePort
        }
    }
    catch {
        # 档案损坏时仍可用默认端口启动。
    }
}
if (-not [string]::IsNullOrWhiteSpace($env:TTS_LITE_PORT)) {
    $override = 0
    if ([int]::TryParse($env:TTS_LITE_PORT, [ref]$override) -and $override -ge 1 -and $override -le 65535) {
        $port = $override
    }
}

if (-not [string]::IsNullOrWhiteSpace($ModelId)) {
    [System.IO.Directory]::CreateDirectory($runtimeRoot) | Out-Null
    $activeFile = Join-Path $runtimeRoot "active-model.txt"
    [System.IO.File]::WriteAllText($activeFile, $ModelId, [System.Text.UTF8Encoding]::new($false))
}

$python = Join-Path $projectRoot "runtime\python.exe"
if (-not (Test-Path -LiteralPath $python)) {
    # 开发模式兼容：旧 voice-lite\runtime.json 可指定外部 Python；正式安装包不依赖它。
    $runtimeConfig = Join-Path $liteDir "runtime.json"
    if (Test-Path -LiteralPath $runtimeConfig) {
        try {
            $cfg = Get-Content -Raw -Encoding UTF8 -LiteralPath $runtimeConfig | ConvertFrom-Json
            if (-not [string]::IsNullOrWhiteSpace([string]$cfg.python) -and (Test-Path -LiteralPath ([string]$cfg.python))) {
                $python = [string]$cfg.python
            }
        }
        catch { }
    }
}
if (-not (Test-Path -LiteralPath $python)) {
    throw "Voice runtime not found: $python. Please reinstall the pet so the bundled runtime folder is complete."
}

function Test-VoiceApiPort {
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync("127.0.0.1", $port)
        return $task.Wait(300) -and $client.Connected
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

[System.IO.Directory]::CreateDirectory($runtimeRoot) | Out-Null

if (Test-VoiceApiPort) {
    Write-Host "Voice API (lite) already listening on $port."
    exit 0
}

if (Test-Path -LiteralPath $pidPath) {
    try {
        $existingId = [int](Get-Content -Raw -LiteralPath $pidPath)
        $existingProcess = Get-Process -Id $existingId -ErrorAction SilentlyContinue
        if ($existingProcess) {
            if ($WaitReady) {
                $deadline = [DateTime]::UtcNow.AddSeconds(30)
                while ([DateTime]::UtcNow -lt $deadline) {
                    if (Test-VoiceApiPort) { Write-Host "Voice API ready."; exit 0 }
                    Start-Sleep -Milliseconds 300
                }
            }
            Write-Host "Voice API (lite) is already starting with PID $existingId."
            exit 0
        }
    }
    catch {
        # 过期 PID 文件会被覆盖。
    }
}

$env:TTS_LITE_PORT = [string]$port
$env:PYTHONUTF8 = "1"
$env:PYTHONIOENCODING = "utf-8"
$process = Start-Process `
    -FilePath $python `
    -ArgumentList @("-u", "`"$serverScript`"") `
    -WorkingDirectory $liteDir `
    -WindowStyle Hidden `
    -RedirectStandardOutput $stdoutPath `
    -RedirectStandardError $stderrPath `
    -PassThru

[System.IO.File]::WriteAllText($pidPath, [string]$process.Id)

if ($WaitReady) {
    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($process.HasExited) {
            $tail = if (Test-Path -LiteralPath $stderrPath) { (Get-Content -Raw -LiteralPath $stderrPath).Trim() } else { "" }
            throw "Voice API (lite) exited with code $($process.ExitCode). $tail"
        }
        if (Test-VoiceApiPort) {
            Write-Host "Voice API ready."
            exit 0
        }
        Start-Sleep -Milliseconds 300
    }
    throw "Voice API (lite) did not become ready within 45 seconds."
}

Write-Host "Voice API (lite) starting with PID $($process.Id)."
