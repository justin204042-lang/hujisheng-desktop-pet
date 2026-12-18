# 只结束“本目录这个主脚本”启动的旧实例，不会误杀另一只桌宠、测试副本或旧安装位置。
$mainScript = Join-Path $PSScriptRoot "hujisheng-pet.ps1"
$escaped = [regex]::Escape($mainScript)
$oldPets = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object {
        $_.Name -in @("powershell.exe", "pwsh.exe") -and
        $_.CommandLine -match $escaped -and
        $_.ProcessId -ne $PID
    }

foreach ($process in @($oldPets)) {
    if ($null -ne $process) {
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    }
}
