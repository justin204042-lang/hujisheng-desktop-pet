# 停止本桌宠启动的语音服务（只按本应用的 voice-api.pid 和本目录路径匹配，不误杀另一只桌宠）。
$runtimeRoot = Join-Path $PSScriptRoot "voice-runtime"
$pidPath = Join-Path $runtimeRoot "voice-api.pid"

if (Test-Path -LiteralPath $pidPath) {
    try {
        $processId = [int](Get-Content -Raw -LiteralPath $pidPath)
        $process = Get-CimInstance Win32_Process -Filter "ProcessId=$processId" -ErrorAction SilentlyContinue
        # 只结束确实是本应用 tts_server.py 的进程，防止 PID 复用时误杀无关程序。
        if ($null -ne $process -and $process.CommandLine -match "tts_server\.py" -and
            $process.CommandLine -match [regex]::Escape($PSScriptRoot)) {
            Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
    Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
}

try {
    $needle = [regex]::Escape($PSScriptRoot)
    $orphans = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -match "^(python|pythonw)\.exe$" -and
            $_.CommandLine -match "tts_server\.py" -and
            $_.CommandLine -match $needle
        }
    foreach ($orphan in @($orphans)) {
        if ($null -ne $orphan) {
            Stop-Process -Id $orphan.ProcessId -Force -ErrorAction SilentlyContinue
        }
    }
}
catch {
    # 兜底清理是尽力而为。
}
