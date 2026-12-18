# 槲寄生桌宠

独立 Windows 桌面宠物：静态立绘 + 左右散步 GIF + 本地离线英文语音 + AI 对话 + 待办/提醒/倒计时 + 安装包 + GitHub Releases 自动更新。

**快速使用：** 双击 `dist\HujishengPet-Setup-14.0.2.exe` 安装，之后双击桌面「槲寄生桌宠」。完整操作见 [使用说明.md](使用说明.md)。

## 功能

- 桌面常驻：透明无边框窗口（默认 70×158）、拖动记忆、滚轮缩放、置顶、托盘菜单、自动散步（左右 GIF）。
- AI 对话（DeepSeek / OpenAI 兼容接口）；英语原文 + 括号中文译文；本地 Piper 英文语音。
- 预录语音库 15 条（打开问候 3 / 空闲 3 / 告别 3 / 早晨 2 / 深夜 2 / 倒计时 2），全部含预录 WAV；可在界面编辑台词。
- 待办、提醒、专注倒计时、早晚提醒、空闲主动说话、语音指令（「倒计时 25 分钟」「15 分钟后提醒我喝水」等）。
- 安装/卸载、自动更新（GitHub Releases + SHA-256 校验 + 静默升级重启）。
- 与蝶祈桌宠完全独立：独立仓库、独立端口（9880）、独立数据目录、独立安装位置与 AppId，可同时运行。

## 目录结构

```
槲寄生桌宠/
├─ app/                     # 运行时（安装包 payload 来源）
│  ├─ hujisheng-pet.ps1     # 主程序（PowerShell + WinForms + 内嵌 C#）
│  ├─ updater.ps1 / update-worker.ps1
│  ├─ start-voice-api.ps1 / stop-voice-api.ps1 / stop-old-pet.ps1
│  ├─ assets/hujisheng.png  # 静态立绘
│  ├─ 散步向左.gif / 散步向右.gif
│  ├─ config/               # 模板配置（不含 API Key）
│  ├─ voice-library/        # 15 条台词 + 预录 WAV
│  ├─ voice-lite/           # tts_server.py + 蒸馏英文模型 model.onnx/.onnx.json
│  ├─ voice-models/hujisheng-v1/model.json
│  ├─ runtime/              # 便携 Python 3.10 + piper-tts（.gitignore，不提交 Git）
│  └─ voice-training/       # chat_request.py、reminder_gen.py（仅标准库）
├─ installer/               # Inno Setup 脚本、启动器 launcher.cs、图标、中文语言文件
├─ scripts/                 # build / release / set-version / scan-secrets
├─ tests/                   # 测试说明与运行脚本
├─ dist/                    # 构建产物（.gitignore）
├─ CHANGELOG.md / 使用说明.md / THIRD_PARTY_NOTICES.txt
```

## 运行与测试（开发）

```powershell
# 直接以源码运行（本机 app\runtime\python.exe 已就绪）
pwsh -NoProfile -STA -ExecutionPolicy Bypass -File .\app\hujisheng-pet.ps1

# 构建安装包（Inno Setup 6.7.4）
pwsh -NoProfile -File .\scripts\build.ps1 -IsccPath "<Inno Setup 6.7.4>\ISCC.exe"

# 单元/冒烟测试（默认写入 app\voice-runtime\smoke-settings 的隔离测试数据目录）
pwsh -NoProfile -STA -ExecutionPolicy Bypass -File .\app\hujisheng-pet.ps1 -CommandParseTest
pwsh -NoProfile -STA -ExecutionPolicy Bypass -File .\app\hujisheng-pet.ps1 -SmokeTest
pwsh -NoProfile -STA -ExecutionPolicy Bypass -File .\app\hujisheng-pet.ps1 -VoiceSmokeTest
# 其余：IdleSpeechSmokeTest / SettingsSmokeTest / TodoSmokeTest / ReminderSmokeTest /
#       DialogSmokeTest / VoiceLibrarySmokeTest / CountdownBubbleSmokeTest
```

真实 AI 联调（消耗 API 额度，使用 `%LOCALAPPDATA%\HujishengDesktopPet\config` 的配置；不会打印 Key）：

```powershell
pwsh -NoProfile -STA -ExecutionPolicy Bypass -File .\app\hujisheng-pet.ps1 -ConversationSmokeTest
pwsh -NoProfile -STA -ExecutionPolicy Bypass -File .\app\hujisheng-pet.ps1 -QuickChatSmokeTest
```

## 自动更新与发布

### 更新原理

- 版本唯一来源：`app\VERSION`（`Get-AppVersion` 优先读取；旧用户配置不会引起更新循环）。`scripts\set-version.ps1 -Version x.y.z` 同步 `VERSION`、模板 profile、主脚本内置默认档案与 `.iss`。
- `updater.ps1` 直接下载 `https://github.com/<owner>/<repo>/releases/latest/download/latest.json`（不调用 `api.github.com`，不受匿名 60 次/小时限流影响）；比较版本，从 `releases/download/v<version>/HujishengPet-Setup-<version>.exe` 下载到 `%LOCALAPPDATA%\HujishengDesktopPet\updates\<version>\`，校验 SHA-256 与大小。
- `update-worker.ps1` 等待主进程退出 → 停 9880 语音服务 → 静默运行安装包（`/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /FORCECLOSEAPPLICATIONS /CURRENTUSER`）→ 清理安装包缓存 → 自动重新启动 `HujishengPet.exe`。
- 固定 AppId 原地升级，用户数据在 `%LOCALAPPDATA%\HujishengDesktopPet`，安装包不包含用户配置/密钥。
- 启动后 4.5 秒检查一次（按 `update.checkIntervalHours` 限制频率，默认 24h）；也可右键 →「检查更新」；公开仓库无需 Token。测试更新检查可设 `DESKTOP_PET_UPDATE_FEED` 指向本地 `release.json`。

### 发布步骤

1. 安装并登录 GitHub CLI（`gh auth login`）。
2. `pwsh -NoProfile -File .\scripts\set-version.ps1 -Version 14.1.0`，更新 `CHANGELOG.md`。
3. 干跑：`pwsh -NoProfile -File .\scripts\release.ps1 -IsccPath "<ISCC>" -DryRun`
4. 正式发布：`pwsh -NoProfile -File .\scripts\release.ps1 -IsccPath "<ISCC>"`
   脚本依次：构建 → payload/工作树/Git 历史/安装包隐私扫描 → 提交/标签 → 必要时 `gh repo create --public` → 推送 → `gh release create --latest` 上传安装包、`latest.json`、`SHA256SUMS.txt` → 校验 Release。
5. 发布前把本机真实 Key 所在文件（`%LOCALAPPDATA%\HujishengDesktopPet\config\deepseek-key.txt` / `deepseek-secret.xml`）提供给扫描器；每次发布必须重新扫描，任何命中都会中止。

## 安全与隐私约定

- API Key 只在 `%LOCALAPPDATA%\HujishengDesktopPet\config\`，DPAPI 加密；保存/清空 Key 会删除旧明文兜底；聊天/测试连接临时文件随机命名并在 `finally` 清理。
- 仓库和安装包不含 API Key、聊天记录、设置、待办、提醒、测试残留或日志。
- **不打包老师模型**：`.ckpt`（155MB）与 `.pth`（135MB）、`reference.wav/.txt` 不迁入新项目、不进安装包；这些在训练工作区 `buddy\2026-12-08-15-25-57\hujisheng-tts\models\hujisheng-1\` 仍有留档。安装包只带 `voice-lite\model.onnx` 与 `.onnx.json`。
- 不迁移旧版 `.bak-*`、GPT-SoVITS 回滚脚本、指向外部目录的 junction、测试残留聊天记录。

## 已知限制

- 仅支持 Windows 10/11 x64；安装包未做代码签名，首次运行可能有 SmartScreen 提示。
- 内置测试经 PowerShell 7 验证；PS 5.1 在 DSH 构建沙箱中受 `Add-Type` 权限限制未完成全套实测。启动器优先 `pwsh.exe`，没有时回退系统 PowerShell 5.1。
- 语音模型语言硬限制：槲寄生英文模型只接受英文文本；中文只作翻译显示。
- 单实例限制仅针对同一 Windows 用户会话。
- 使用说明中已修正旧版过时内容（模型导入、语音库现场合成、GPT-SoVITS 依赖等）。

## 测试清单

见 [tests/README.md](tests/README.md)。发布前至少通过：`CommandParseTest`、`SmokeTest`、`VoiceSmokeTest`、`IdleSpeechSmokeTest`、`SettingsSmokeTest`；涉及对话流程时再跑 `ConversationSmokeTest` / `QuickChatSmokeTest`（真实 Key，可选）。
