# 更新日志

## v14.0.2 — 2026-12-18

### 修复
- **对话联调测试不再污染正式设置**：`ConversationSmokeTest` / `QuickChatSmokeTest` 在复用正式 API 配置时，改为把 `settings.json`、`todos.json`、`reminders.json` 一并写入 `voice-runtime\smoke-settings`；此前 `QuickChatSmokeTest` 调整宠物尺寸会调用 `Save-Settings`，把正式设置的语音开关/位置/尺寸改掉。

## v14.0.1 — 2026-12-18

### 修复
- **自动更新不再受 GitHub API 限流影响**：更新检查从 `api.github.com/repos/.../releases/latest` 改为直接下载 `https://github.com/<owner>/<repo>/releases/latest/download/latest.json`，安装包从 `releases/download/v<version>/<name>` 下载；共享出口 IP 触发匿名 60 次/小时限流时也能正常检查更新。
- **修复自动更新 worker 在 Windows PowerShell 5.1 下校验失败**：更新 worker 优先使用当前 PowerShell 7 宿主；SHA-256 改用 .NET `SHA256` 计算，不再依赖 `Get-FileHash` cmdlet，避免子进程继承 PowerShell 7 的 `PSModulePath` 时出现“无法识别 Get-FileHash”。
- 更新下载完成后会清理 `%LOCALAPPDATA%\HujishengDesktopPet\updates\<version>\` 安装包缓存，避免每次更新累积约 118MB。
- 移除遗留的 `app\voice-lite\runtime.json`（旧版本机绝对路径，不参与运行），仓库与安装包内不再包含该文件。

## v14.0.0 — 2026-12-18

首个独立发行版：安装包、卸载程序与 GitHub Releases 自动更新；从旧版 v13.7 的目录式脚本升级为独立软件。

### 新功能
- **安装/卸载/自动更新**：Inno Setup 安装包（按用户安装、无需管理员、桌面/开始菜单快捷方式、标准卸载）；内置离线语音运行时；自动检查 GitHub Releases、下载并校验 SHA-256、静默升级并自动重启。
- **用户数据隔离**：设置、AI 配置、加密 Key、聊天记录、待办提醒、语音库编辑统一存到 `%LOCALAPPDATA%\HujishengDesktopPet\`，升级/卸载不覆盖。
- **便携语音与 AI 运行时**：自带 Python 3.10.11 + piper-tts 1.9.2 + ONNX Runtime 1.23.2 与 espeak-ng 数据，不再依赖 OpenMontage venv、C:\hs、GPT-SoVITS runtime 或本机绝对路径；仅打包蒸馏后的 ONNX 模型与配套 JSON，不含老师权重 `.ckpt/.pth` 和参考音。

### 修复与加固
- **修复待办/提醒窗口打开即报错（遗留问题）**：空列表时 `New-EmptyState` 调用 `Graphics.DrawCurve` 传入 PowerShell 未强类型化的 `Object[]`，导致 .NET 参数转换异常（`无法将参数 points 转换为 Point[]`）。现改为 `[System.Drawing.PointF[]]` 强类型数组，并新增 `EmptyStateSmokeTest`；同时注册 UI 线程未处理异常日志到 `%LOCALAPPDATA%\HujishengDesktopPet\error.log`，测试模式直接判定失败，不再出现“测试通过但界面弹异常框”。
- API Key 不再存放在项目目录；保存/清空 Key 时同时清理旧版明文兜底；测试连接改用随机临时文件并在 finally 中删除。
- 右键版本号改为读取 `VERSION`（v14.0.0），修复此前“版本 13.7”硬编码与多处版本漂移。
- 所有内置测试默认使用隔离数据目录，不再改写正式 settings/reminders；修复 QuickChat/Conversation 测试未泵消息队列的问题。
- 自动散步/主动说话在被禁用、聊天窗或气泡遮挡时重新计时，解除后不会立刻触发；拖动时暂停散步；修复空闲库为空时吞掉散步机会的问题。
- 语音服务端口改由 profile 单点驱动，启动脚本读取 `voicePort` 并校验模型文件；停止脚本校验进程命令行，避免 PID 复用误杀；加入单实例 Mutex 与按路径精确清理旧实例。
- 测试连接、提醒生成与聊天请求的临时文件生命周期统一收紧；提醒 API 地址支持 `baseUrl + chatPath` 回退。
- 托盘/聊天入口统一记录交互。

### 移除的旧产物
- 删除旧版历史备份 `.bak-*`、GPT-SoVITS 回滚脚本、旧引擎运行缓存与指向外部目录的 junction、测试残留聊天记录。
- 不迁移旧的 `voice-models\hujisheng-v1` 老师权重（与训练工作区留档重复），仅保留运行所需的 `model.json`。
