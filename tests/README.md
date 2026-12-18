# 槲寄生桌宠测试

## 一键运行

```powershell
pwsh -NoProfile -File .\tests\run-tests.ps1 -IncludeVoice
```

- 默认运行：CommandParseTest、SmokeTest、SettingsSmokeTest、TodoSmokeTest、ReminderSmokeTest、DialogSmokeTest、VoiceLibrarySmokeTest、CountdownBubbleSmokeTest。
- `EmptyStateSmokeTest` 已包含在默认套件中：真实打开“待办事项”“提醒”窗口并强制重绘空态插画，通过 UI 线程异常钩子断言无 `ThreadException`（覆盖 DrawCurve 参数类型报错）。
- `-IncludeVoice` 追加 VoiceSmokeTest、IdleSpeechSmokeTest（会真实启动 9880 本地语音服务并合成 WAV）。
- `-IncludeLive` 追加 ConversationSmokeTest、QuickChatSmokeTest（会调用真实 AI 接口、消耗少量额度；需要本机 `%LOCALAPPDATA%\HujishengDesktopPet\config` 已配置 Key，不会打印 Key）。

所有非 live 测试由 `-DataDirectory` 指向 `tests\.test-data`；主脚本在检测到测试开关且未指定数据目录时也会自动使用 `app\voice-runtime\smoke-settings\test-data`，不会改写正式设置/提醒/聊天记录。live 测试使用真实配置读取 API Key，但聊天记录写入 `app\voice-runtime\smoke-settings`，并在结束时停止语音服务。

## 手工检查建议（每次大改版）

- 右键 → 立即散步，确认左右 GIF 移动且拖动时暂停；再右键停止散步。
- 右键 → 和我说话，发送一条消息，检查原文/中文气泡、语音、聊天记录。
- 修改设置（例如声音开关、人设）保存后重启，确认保留。
- 添加临时提醒/倒计时，确认到点播放；退出后确认无残留进程与 9880 监听。
