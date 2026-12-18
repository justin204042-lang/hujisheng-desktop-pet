param(
    [switch]$SmokeTest,
    [switch]$ChatSmokeTest,
    [switch]$ConversationSmokeTest,
    [switch]$QuickChatSmokeTest,
    [switch]$IdleSpeechSmokeTest,
    [switch]$VoiceLibrarySmokeTest,
    [switch]$SettingsSmokeTest,
    [switch]$TodoSmokeTest,
    [switch]$ReminderSmokeTest,
    [switch]$DialogSmokeTest,
    [switch]$VoiceSmokeTest,
    [switch]$CommandParseTest,
    [switch]$CountdownBubbleSmokeTest,
    [switch]$EmptyStateSmokeTest,
    [switch]$UpdateHelperTest,
    [string]$DataDirectory = "",
    [string]$CapturePath
)

$ErrorActionPreference = "Stop"

# 测试模式（任意 *Test 开关）下不发起自动更新网络请求。
$script:IsTestMode = @($PSBoundParameters.Keys | Where-Object { $_ -match 'Test$' }).Count -gt 0
# 除需要真实 AI 配置的对话测试外，所有内置测试默认写入独立测试数据目录，
# 不会读写用户的正式设置、聊天记录、待办或提醒。
if ($script:IsTestMode -and -not ($ChatSmokeTest -or $ConversationSmokeTest -or $QuickChatSmokeTest) -and [string]::IsNullOrWhiteSpace($DataDirectory)) {
    $DataDirectory = Join-Path $PSScriptRoot "voice-runtime\smoke-settings\test-data"
}
$script:UpdaterPath = Join-Path $PSScriptRoot "updater.ps1"
if (Test-Path -LiteralPath $script:UpdaterPath) {
    . $script:UpdaterPath
}

# 单实例：同一个 Windows 会话只允许一个正式桌宠进程，避免两个实例争抢窗口/语音端口。
$script:SingleInstanceMutex = $null
if (-not $script:IsTestMode) {
    try {
        $script:SingleInstanceMutex = [System.Threading.Mutex]::new($false, "Local\HujishengDesktopPet.SingleInstance")
        if (-not $script:SingleInstanceMutex.WaitOne(0)) {
            exit 0
        }
    }
    catch [System.Threading.AbandonedMutexException] {
        # 上一个实例异常退出，Mutex 已归当前进程所有，继续启动。
    }
    catch {
        # 无法创建 Mutex 时不影响启动。
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http
try {
    Add-Type -AssemblyName System.ComponentModel.Primitives -ErrorAction Stop
}
catch {
    # Windows PowerShell 5.1 provides this type through mscorlib.
}
try {
    Add-Type -AssemblyName System.Drawing.Primitives -ErrorAction Stop
}
catch {
    # Windows PowerShell 5.1 provides this type through System.Drawing.
}

# 捕获 WinForms UI 线程未处理异常：写入用户数据目录 error.log；测试模式下仅记录，不弹模态框。
$script:LastUiException = $null
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $eventArgs)
    $script:LastUiException = $eventArgs.Exception
    try {
        if (-not [string]::IsNullOrWhiteSpace($script:DataRoot)) {
            $logPath = Join-Path $script:DataRoot "error.log"
            Add-Content -LiteralPath $logPath -Value ("[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $eventArgs.Exception.ToString()) -Encoding UTF8
        }
    }
    catch { }
    if (-not $script:IsTestMode) {
        try {
            [System.Windows.Forms.MessageBox]::Show(
                "界面操作遇到错误，详情已写入用户数据目录的 error.log。`r`n`r`n$($eventArgs.Exception.Message)",
                [string]$script:PetProfile["appTitle"],
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
        }
        catch { }
    }
})

# 深色滚动条助手：给深色界面里的 ListView/RichTextBox/TextBox 启用 Windows 深色滚动条主题。
# 老系统不支持 DarkMode_Explorer 时 SetWindowTheme 静默失效，无副作用。
if (-not ("HujishengNativeTheme" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace Hujisheng
{
    public static class NativeTheme
    {
        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
        public static extern int SetWindowTheme(IntPtr hWnd, string subAppName, string subIdName);
    }
}
"@
}

# Windows 深色滚动条：uxtheme 的未公开接口（Win11 上仍可生效；失败时静默保持原样）。
if (-not ("Hujisheng.DarkModeKit" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

namespace Hujisheng
{
    public static class DarkModeKit
    {
        [DllImport("uxtheme.dll", EntryPoint = "#135")]
        private static extern int SetPreferredAppMode(int mode);

        [DllImport("uxtheme.dll", EntryPoint = "#104")]
        private static extern bool AllowDarkModeForWindow(IntPtr hWnd, bool allow);

        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
        private static extern int SetWindowTheme(IntPtr hWnd, string subAppName, string subIdName);

        private static bool _initialized;

        public static void Init()
        {
            if (_initialized) return;
            _initialized = true;
            try { SetPreferredAppMode(2); } catch { }
        }

        public static void Apply(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero) return;
            Init();
            try { AllowDarkModeForWindow(hWnd, true); } catch { }
            try { SetWindowTheme(hWnd, "DarkMode_Explorer", null); } catch { }
        }
    }
}
"@
}

# 无边框窗口：拖拽移动（WM_NCLBUTTONDOWN）与四边/四角缩放命中（WM_NCHITTEST）。
if (-not ("Hujisheng.FramelessWindowKit" -as [type])) {
    $framelessSource = @"
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace Hujisheng
{
    public static class WindowDrag
    {
        [DllImport("user32.dll")]
        public static extern bool ReleaseCapture();

        [DllImport("user32.dll")]
        public static extern IntPtr SendMessage(IntPtr hWnd, int msg, int wParam, int lParam);

        [DllImport("user32.dll")]
        public static extern bool ShowScrollBar(IntPtr hWnd, int wBar, bool bShow);

        [DllImport("user32.dll")]
        public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll")]
        public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

        [DllImport("user32.dll")]
        public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

        public static void HideVerticalBar(IntPtr hWnd)
        {
            try { ShowScrollBar(hWnd, 1, false); } catch { }
            try
            {
                int style = GetWindowLong(hWnd, -16);
                SetWindowLong(hWnd, -16, style & ~0x00200000); // WS_VSCROLL
                SetWindowPos(hWnd, IntPtr.Zero, 0, 0, 0, 0, 0x0027); // FRAMECHANGED|NOMOVE|NOSIZE|NOZORDER
            }
            catch { }
        }
    }

    public class FramelessResizer : NativeWindow
    {
        public Form Target;
        public int Border = 7;

        public FramelessResizer(Form form)
        {
            Target = form;
            if (form.IsHandleCreated)
            {
                AssignHandle(form.Handle);
            }
            form.HandleCreated += delegate { AssignHandle(Target.Handle); };
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x84 && Target != null)
            {
                long lp = m.LParam.ToInt64();
                short sx = (short)(lp & 0xFFFF);
                short sy = (short)((lp >> 16) & 0xFFFF);
                Point p = Target.PointToClient(new Point(sx, sy));
                bool left = p.X <= Border;
                bool right = p.X >= Target.ClientSize.Width - Border;
                bool top = p.Y <= Border;
                bool bottom = p.Y >= Target.ClientSize.Height - Border;
                if (top && left) { m.Result = (IntPtr)13; return; }
                if (top && right) { m.Result = (IntPtr)14; return; }
                if (bottom && left) { m.Result = (IntPtr)16; return; }
                if (bottom && right) { m.Result = (IntPtr)17; return; }
                if (left) { m.Result = (IntPtr)10; return; }
                if (right) { m.Result = (IntPtr)11; return; }
                if (top) { m.Result = (IntPtr)12; return; }
                if (bottom) { m.Result = (IntPtr)15; return; }
            }
            base.WndProc(ref m);
        }
    }
}
"@
    # Windows PowerShell 5.1 需要显式引用 WinForms 程序集；
    # PowerShell 7 使用引用程序集模型，显式传 Forms 路径会漏掉 Forms.Primitives（CS1069），因此交给运行时解析。
    if ($PSVersionTable.PSEdition -eq "Desktop") {
        Add-Type -ReferencedAssemblies @(
            [System.Windows.Forms.Form].Assembly.Location,
            [System.Drawing.Bitmap].Assembly.Location
        ) -TypeDefinition $framelessSource
    }
    else {
        # PowerShell 7 (.NET 9)：Roslyn 只引用传入清单，需把已加载的 WinForms/Drawing 及其 Primitives 一并传入。
        $refs = [System.Collections.Generic.List[string]]::new()
        foreach ($assembly in [AppDomain]::CurrentDomain.GetAssemblies()) {
            try {
                if ($assembly.IsDynamic) { continue }
                $location = $assembly.Location
                if (-not [string]::IsNullOrWhiteSpace($location) -and (Test-Path -LiteralPath $location)) {
                    $refs.Add($location)
                }
            }
            catch {
                # 动态程序集没有 Location，忽略。
            }
        }
        $formsDirectory = Split-Path -Parent ([System.Windows.Forms.Form].Assembly.Location)
        foreach ($name in @("System.Windows.Forms.Primitives.dll", "System.Drawing.Common.dll", "System.Drawing.Primitives.dll", "System.Private.Windows.Core.dll")) {
            $candidate = Join-Path $formsDirectory $name
            if ((Test-Path -LiteralPath $candidate) -and -not $refs.Contains($candidate)) {
                $refs.Add($candidate)
            }
        }
        Add-Type -TypeDefinition $framelessSource -ReferencedAssemblies $refs.ToArray()
    }
}

# 统一 C# 编译入口：PS5.1 显式引用 Forms/Drawing；PS7 传全部已加载程序集 + Forms.Primitives。
function Add-HujishengCSharp {
    param([string]$Source)

    if ($PSVersionTable.PSEdition -eq "Desktop") {
        Add-Type -ReferencedAssemblies @(
            [System.Windows.Forms.Form].Assembly.Location,
            [System.Drawing.Bitmap].Assembly.Location
        ) -TypeDefinition $Source
        return
    }
    $references = [System.Collections.Generic.List[string]]::new()
    foreach ($assembly in [AppDomain]::CurrentDomain.GetAssemblies()) {
        try {
            if ($assembly.IsDynamic) { continue }
            $location = $assembly.Location
            if (-not [string]::IsNullOrWhiteSpace($location) -and (Test-Path -LiteralPath $location)) {
                $references.Add($location)
            }
        }
        catch {
            # 动态程序集没有 Location，忽略。
        }
    }
    $formsDirectory = Split-Path -Parent ([System.Windows.Forms.Form].Assembly.Location)
    foreach ($name in @("System.Windows.Forms.Primitives.dll", "System.Drawing.Common.dll", "System.Drawing.Primitives.dll", "System.Private.Windows.Core.dll")) {
        $candidate = Join-Path $formsDirectory $name
        if ((Test-Path -LiteralPath $candidate) -and -not $references.Contains($candidate)) {
            $references.Add($candidate)
        }
    }
    Add-Type -TypeDefinition $Source -ReferencedAssemblies $references.ToArray()
}

# Windows 11 系统级圆角（DWM 合成，自带抗锯齿与阴影）；失败时上层退回 Region 裁剪。
if (-not ("Hujisheng.DwmCorners" -as [type])) {
    $dwmSource = @"
using System;
using System.Windows.Forms;
using System.Runtime.InteropServices;

namespace Hujisheng
{
    public static class DwmCorners
    {
        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

        public static int Apply(IntPtr hwnd)
        {
            if (hwnd == IntPtr.Zero) return -1;
            int round = 2; // DWMWCP_ROUND
            int result = 1;
            try { result = DwmSetWindowAttribute(hwnd, 33, ref round, 4); } catch { result = 1; }
            try
            {
                int dark = 1;
                DwmSetWindowAttribute(hwnd, 20, ref dark, 4);
                // 边框颜色跟主题走（COLORREF：0x00BBGGRR）
                int border = 0x003D4933;
                DwmSetWindowAttribute(hwnd, 34, ref border, 4);
            }
            catch { }
            return result;
        }
    }

    // 保留系统厚边框样式（DWM 才会给圆角/阴影/边缘缩放），再用 WM_NCCALCSIZE 把非客户区清零。
    public class FramelessFrame : NativeWindow
    {
        private Form _form;
        private bool _resizable;

        [DllImport("user32.dll")]
        private static extern int GetWindowLong(IntPtr hWnd, int index);

        [DllImport("user32.dll")]
        private static extern int SetWindowLong(IntPtr hWnd, int index, int value);

        [DllImport("user32.dll")]
        private static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

        public FramelessFrame(Form form, bool resizable)
        {
            _form = form;
            _resizable = resizable;
            if (form.IsHandleCreated) AttachFrame(form.Handle);
            form.HandleCreated += delegate { AttachFrame(_form.Handle); };
        }

        private void AttachFrame(IntPtr handle)
        {
            try
            {
                int style = GetWindowLong(handle, -16);
                style |= 0x00040000; // WS_THICKFRAME（DWM 圆角与边缘缩放的前提）
                style |= 0x00C00000; // WS_CAPTION
                SetWindowLong(handle, -16, style);
                SetWindowPos(handle, IntPtr.Zero, 0, 0, 0, 0, 0x0027); // FRAMECHANGED|NOMOVE|NOSIZE|NOZORDER
            }
            catch { }
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x0083 && m.WParam != IntPtr.Zero) // WM_NCCALCSIZE：客户区铺满整窗
            {
                m.Result = IntPtr.Zero;
                return;
            }
            if (m.Msg == 0x0084) // WM_NCHITTEST
            {
                base.WndProc(ref m);
                if (!_resizable)
                {
                    int hit = m.Result.ToInt32();
                    if (hit >= 10 && hit <= 17) // 四边/四角缩放命中一律取消
                    {
                        m.Result = (IntPtr)1; // HTCLIENT
                    }
                }
                return;
            }
            base.WndProc(ref m);
        }
    }
}
"@
    Add-HujishengCSharp -Source $dwmSource
}

function Enable-DarkScrollbar {
    param([System.Windows.Forms.Control]$Control)
    if ($null -eq $Control) {
        return
    }
    $Control.Add_HandleCreated({
        param($sender, $eventArgs)
        try {
            [Hujisheng.DarkModeKit]::Apply($sender.Handle)
        }
        catch {
            # 深色模式接口不可用时保持原生外观。
        }
        try {
            [Hujisheng.NativeTheme]::SetWindowTheme($sender.Handle, "DarkMode_Explorer", $null) | Out-Null
        }
        catch {
            # 主题 API 不可用时保持原生外观
        }
    })
    if ($Control.IsHandleCreated) {
        try {
            [Hujisheng.NativeTheme]::SetWindowTheme($Control.Handle, "DarkMode_Explorer", $null) | Out-Null
        }
        catch {
        }
    }
}

if (-not ("LayeredPetWindow" -as [type])) {
    $references = @(
        [System.Windows.Forms.Form].Assembly.Location,
        [System.Drawing.Bitmap].Assembly.Location,
        [System.ComponentModel.Component].Assembly.Location,
        [System.Drawing.Size].Assembly.Location
    ) | Select-Object -Unique
    $gdiPlusPrivate = Join-Path (Split-Path -Parent ([System.Drawing.Bitmap].Assembly.Location)) "System.Private.Windows.GdiPlus.dll"
    if (Test-Path -LiteralPath $gdiPlusPrivate) {
        $references += $gdiPlusPrivate
    }
    $privateWindowsAssemblies = Get-ChildItem -LiteralPath (Split-Path -Parent $gdiPlusPrivate) -Filter "System.Private.Windows.*.dll" -ErrorAction SilentlyContinue
    if ($privateWindowsAssemblies) {
        $references += ($privateWindowsAssemblies | ForEach-Object { $_.FullName })
    }

    Add-Type -ReferencedAssemblies $references -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public sealed class LayeredPetWindow : Form
{
    private const int WS_EX_LAYERED = 0x00080000;
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int ULW_ALPHA = 0x00000002;
    private const byte AC_SRC_OVER = 0x00;
    private const byte AC_SRC_ALPHA = 0x01;
    private const int BI_RGB = 0;
    private const int DIB_RGB_COLORS = 0;

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SIZE
    {
        public int cx;
        public int cy;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFOHEADER
    {
        public int biSize;
        public int biWidth;
        public int biHeight;
        public short biPlanes;
        public short biBitCount;
        public int biCompression;
        public int biSizeImage;
        public int biXPelsPerMeter;
        public int biYPelsPerMeter;
        public int biClrUsed;
        public int biClrImportant;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFO
    {
        public BITMAPINFOHEADER bmiHeader;
        public int bmiColors;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct BLENDFUNCTION
    {
        public byte BlendOp;
        public byte BlendFlags;
        public byte SourceConstantAlpha;
        public byte AlphaFormat;
    }

    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UpdateLayeredWindow(
        IntPtr hwnd,
        IntPtr hdcDst,
        ref POINT pptDst,
        ref SIZE psize,
        IntPtr hdcSrc,
        ref POINT pptSrc,
        int crKey,
        ref BLENDFUNCTION pblend,
        int dwFlags);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateCompatibleDC(IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteDC(IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern IntPtr SelectObject(IntPtr hdc, IntPtr hObject);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr hObject);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateDIBSection(
        IntPtr hdc,
        ref BITMAPINFO pbmi,
        int usage,
        out IntPtr ppvBits,
        IntPtr hSection,
        int offset);

    private readonly Timer animationTimer;
    private Image currentImage;
    private Image[] frameImages;
    private bool flipHorizontal;
    private int frameIndex;
    private int frameCount = 1;
    private Bitmap lastFrame;

    public event Action<int> FrameChanged;

    public LayeredPetWindow()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        Text = "DesktopPet";

        animationTimer = new Timer();
        animationTimer.Interval = 80;
        animationTimer.Tick += AdvanceFrame;
    }

    public int CurrentFrameIndex
    {
        get { return frameIndex; }
    }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams parameters = base.CreateParams;
            parameters.ExStyle |= WS_EX_LAYERED | WS_EX_TOOLWINDOW;
            return parameters;
        }
    }

    public void ShowStatic(Image image)
    {
        animationTimer.Stop();
        frameImages = null;
        flipHorizontal = false;
        currentImage = image;
        frameIndex = 0;
        frameCount = 1;
        RenderCurrentFrame();
    }

    public void PlayGif(Image gif, int intervalMilliseconds)
    {
        animationTimer.Stop();
        frameImages = null;
        flipHorizontal = false;
        currentImage = gif;
        frameIndex = 0;
        frameCount = Math.Max(1, gif.GetFrameCount(FrameDimension.Time));
        if (frameCount > 1)
        {
            gif.SelectActiveFrame(FrameDimension.Time, 0);
        }
        animationTimer.Interval = intervalMilliseconds;
        RenderCurrentFrame();
        if (frameCount > 1)
        {
            animationTimer.Start();
        }
    }

    public void PlayFrames(Image[] frames, int intervalMilliseconds, bool flip)
    {
        animationTimer.Stop();
        currentImage = null;
        frameImages = frames;
        flipHorizontal = flip;
        frameIndex = 0;
        frameCount = (frames == null) ? 0 : frames.Length;
        animationTimer.Interval = intervalMilliseconds;
        RenderCurrentFrame();
        if (frameCount > 1)
        {
            animationTimer.Start();
        }
    }

    public void ResizePet(int width, int height)
    {
        ClientSize = new Size(width, height);
        if (IsHandleCreated)
        {
            RenderCurrentFrame();
        }
    }

    public Bitmap CaptureCurrentFrame()
    {
        if (lastFrame == null)
        {
            RenderCurrentFrame();
        }
        return lastFrame == null ? null : new Bitmap(lastFrame);
    }

    private void AdvanceFrame(object sender, EventArgs args)
    {
        if ((currentImage == null && (frameImages == null || frameImages.Length == 0)) || frameCount <= 1)
        {
            return;
        }

        frameIndex = (frameIndex + 1) % frameCount;
        if (currentImage != null)
        {
            currentImage.SelectActiveFrame(FrameDimension.Time, frameIndex);
        }
        RenderCurrentFrame();
        Action<int> callback = FrameChanged;
        if (callback != null)
        {
            callback(frameIndex);
        }
    }

    protected override void OnShown(EventArgs args)
    {
        base.OnShown(args);
        RenderCurrentFrame();
    }

    protected override void OnSizeChanged(EventArgs args)
    {
        base.OnSizeChanged(args);
        if (IsHandleCreated)
        {
            RenderCurrentFrame();
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            animationTimer.Stop();
            animationTimer.Dispose();
            if (lastFrame != null)
            {
                lastFrame.Dispose();
                lastFrame = null;
            }
        }
        base.Dispose(disposing);
    }

    private void RenderCurrentFrame()
    {
        Image source = currentImage;
        if (frameImages != null && frameImages.Length > 0)
        {
            source = frameImages[frameIndex % frameImages.Length];
        }
        if (source == null || ClientSize.Width <= 0 || ClientSize.Height <= 0)
        {
            return;
        }

        using (Bitmap frame = new Bitmap(ClientSize.Width, ClientSize.Height, PixelFormat.Format32bppPArgb))
        {
            using (Graphics graphics = Graphics.FromImage(frame))
            {
                graphics.CompositingMode = CompositingMode.SourceCopy;
                graphics.CompositingQuality = CompositingQuality.HighQuality;
                graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
                graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
                graphics.SmoothingMode = SmoothingMode.HighQuality;
                graphics.Clear(Color.Transparent);

                float scale = Math.Min(
                    (float)frame.Width / source.Width,
                    (float)frame.Height / source.Height);
                int drawWidth = Math.Max(1, (int)Math.Round(source.Width * scale));
                int drawHeight = Math.Max(1, (int)Math.Round(source.Height * scale));
                int x = (frame.Width - drawWidth) / 2;
                int y = (frame.Height - drawHeight) / 2;
                if (flipHorizontal)
                {
                    graphics.TranslateTransform(frame.Width, 0);
                    graphics.ScaleTransform(-1, 1);
                }
                graphics.DrawImage(source, new Rectangle(x, y, drawWidth, drawHeight));
                graphics.ResetTransform();
            }

            PushLayeredBitmap(frame);
            if (lastFrame != null)
            {
                lastFrame.Dispose();
            }
            lastFrame = new Bitmap(frame);
        }
    }

    private void PushLayeredBitmap(Bitmap frame)
    {
        IntPtr screenDc = GetDC(IntPtr.Zero);
        IntPtr memoryDc = CreateCompatibleDC(screenDc);
        IntPtr dib = IntPtr.Zero;
        IntPtr oldBitmap = IntPtr.Zero;

        try
        {
            BITMAPINFO info = new BITMAPINFO();
            info.bmiHeader.biSize = Marshal.SizeOf(typeof(BITMAPINFOHEADER));
            info.bmiHeader.biWidth = frame.Width;
            info.bmiHeader.biHeight = -frame.Height;
            info.bmiHeader.biPlanes = 1;
            info.bmiHeader.biBitCount = 32;
            info.bmiHeader.biCompression = BI_RGB;

            IntPtr pixels;
            dib = CreateDIBSection(screenDc, ref info, DIB_RGB_COLORS, out pixels, IntPtr.Zero, 0);
            if (dib == IntPtr.Zero)
            {
                return;
            }

            BitmapData data = frame.LockBits(
                new Rectangle(0, 0, frame.Width, frame.Height),
                ImageLockMode.ReadOnly,
                PixelFormat.Format32bppPArgb);
            try
            {
                int byteCount = Math.Abs(data.Stride) * frame.Height;
                byte[] bytes = new byte[byteCount];
                Marshal.Copy(data.Scan0, bytes, 0, byteCount);
                Marshal.Copy(bytes, 0, pixels, byteCount);
            }
            finally
            {
                frame.UnlockBits(data);
            }

            oldBitmap = SelectObject(memoryDc, dib);
            POINT destination = new POINT { X = Left, Y = Top };
            POINT source = new POINT { X = 0, Y = 0 };
            SIZE size = new SIZE { cx = frame.Width, cy = frame.Height };
            BLENDFUNCTION blend = new BLENDFUNCTION
            {
                BlendOp = AC_SRC_OVER,
                BlendFlags = 0,
                SourceConstantAlpha = 255,
                AlphaFormat = AC_SRC_ALPHA
            };

            UpdateLayeredWindow(
                Handle,
                screenDc,
                ref destination,
                ref size,
                memoryDc,
                ref source,
                0,
                ref blend,
                ULW_ALPHA);
        }
        finally
        {
            if (oldBitmap != IntPtr.Zero)
            {
                SelectObject(memoryDc, oldBitmap);
            }
            if (dib != IntPtr.Zero)
            {
                DeleteObject(dib);
            }
            if (memoryDc != IntPtr.Zero)
            {
                DeleteDC(memoryDc);
            }
            if (screenDc != IntPtr.Zero)
            {
                ReleaseDC(IntPtr.Zero, screenDc);
            }
        }
    }
}

public sealed class PetOverlayForm : Form
{
    private const int WS_EX_TOOLWINDOW = 0x00000080;

    public PetOverlayForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
    }

    protected override bool ShowWithoutActivation
    {
        get { return true; }
    }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams parameters = base.CreateParams;
            parameters.ExStyle |= WS_EX_TOOLWINDOW;
            return parameters;
        }
    }
}

public sealed class PetMenuColorTable : ProfessionalColorTable
{
    private static readonly Color Accent = Color.FromArgb(199, 167, 107);
    private static readonly Color Surface = Color.FromArgb(31, 45, 38);
    private static readonly Color Selection = Color.FromArgb(46, 74, 58);
    private static readonly Color Border = Color.FromArgb(51, 73, 61);

    public override Color MenuItemSelected
    {
        get { return Selection; }
    }

    public override Color MenuItemBorder
    {
        get { return Border; }
    }

    public override Color MenuItemSelectedGradientBegin
    {
        get { return Selection; }
    }

    public override Color MenuItemSelectedGradientEnd
    {
        get { return Selection; }
    }

    public override Color MenuItemPressedGradientBegin
    {
        get { return Selection; }
    }

    public override Color MenuItemPressedGradientEnd
    {
        get { return Selection; }
    }

    public override Color ToolStripDropDownBackground
    {
        get { return Surface; }
    }

    public override Color ImageMarginGradientBegin
    {
        get { return Surface; }
    }

    public override Color ImageMarginGradientMiddle
    {
        get { return Surface; }
    }

    public override Color ImageMarginGradientEnd
    {
        get { return Surface; }
    }

    public override Color SeparatorDark
    {
        get { return Border; }
    }

    public override Color SeparatorLight
    {
        get { return Color.FromArgb(51, 73, 61); }
    }
}
"@
}

# ===== 可自定义桌宠档案（config\pet-profile.json）=====
# 所有与具体角色有关的文案/提示词/回应/行为参数都在这里集中管理；
# 文件缺字段时自动回落到内置默认值，保证老版本配置仍可运行。
function Get-DefaultPetProfile {
    return [ordered]@{
        name = "槲寄生"
        appTitle = "槲寄生桌宠"
        version = "14.0.2"
        versionLabel = "v14.0.2"
        dataDirectory = "HujishengDesktopPet"
        tempFilePrefix = "hujisheng"
        voicePort = 9880
        modelId = "hujisheng-v1"
        art = [ordered]@{
            mode = "image"
            idleImage = "assets\hujisheng.png"
            walkLeft = "散步向左.gif"
            walkRight = "散步向右.gif"
            idleFramesDir = "assets\frames\idle"
            frameIntervalMs = 83
        }
        ui = [ordered]@{
            settingsSubtitle = "连接你的 AI 服务，并定义槲寄生如何说话"
            personaLabel = "槲寄生角色设定"
            personaHint = "每次对话都会发送角色设定；空闲主动说话只播放预生成语音库，不调用 AI。"
            voiceLibraryTitle = "语音库与存储"
            voiceLibrarySubtitle = "管理槲寄生的声音资产与本地存储"
            chatTitle = "与槲寄生对话"
            chatSubtitle = "静下来，说说你想说的话"
            chatPlaceholder = "输入你想对槲寄生说的话..."
            quickPlaceholder = "对槲寄生说点什么..."
            speakerSelf = "你"
            speakerZh = "槲寄生｜中文"
            speakerEn = "槲寄生｜原文"
            chatCleared = "本地聊天记录已清除。"
            todoEmptyTitle = "清清爽爽"
            todoEmptySubtitle = "今天还没有待办，在下方写下第一件事，槲寄生帮你记着"
            reminderDialogSubtitle = "到点槲寄生会轻声提醒你"
            reminderDialogHint = "到点后槲寄生会用自己的语气，把这件事轻轻说给你听。"
            countdownDialogSubtitle = "设定一段专注时光，槲寄生陪你"
            countdownCaption = "让槲寄生陪你专注一段时光"
            reminderManagerSubtitle = "到点槲寄生会轻声唤醒你"
            reminderEmptyTitle = "还没有任何提醒"
            reminderEmptySubtitle = "点击右下角「添加提醒」，槲寄生会记住时间，到点轻声唤你"
        }
        prompts = [ordered]@{
            reminderWording = "用户设置了一个定时提醒。请以槲寄生的口吻，结合提醒内容，说一句提醒用户的话。必须只返回严格 JSON，格式固定为 {""zh"":""简体中文"",""en"":""自然英文""}。"
            translateToZh = "把用户提供的文本翻译成简体中文。只输出译文，不要解释。"
            translateToEn = "Translate the user's text into natural English. Output only the translation."
        }
        language = [ordered]@{
            mode = "foreign"
            foreignName = "英文"
            ttsCode = "en"
            extraRequirement = ""
        }
        replies = [ordered]@{
            reminderConfirmed = "好的，{time} 提醒你：{label}。"
            reminderConfirmedEn = "Noted. I'll remind you at {time}."
            reminderNoLabel = "想让我提醒你做什么呢？比如「15 分钟后提醒我喝水」。"
            reminderNoLabelEn = "Tell me what to remind you of. For example, remind me to drink water in 15 minutes."
            reminderBubblePending = "已设置提醒：{time} {label}（语音生成中）"
            reminderBubble = "已设置提醒：{time} {label}"
            countdownDialogStarted = "好的，{minutes} 分钟后我叫你。"
            countdownDialogStartedLabeled = "好的，「{label}」{minutes} 分钟，到点我叫你。"
            countdownCommandStarted = "好的，「{label}」倒计时 {minutes} 分钟，到点我叫你。"
            countdownCommandStartedEn = "Got it. A {minutes}-minute timer is set."
            commandNotUnderstood = "嗯…我没太听懂，试试「倒计时 25 分钟」或「15 分钟后提醒我喝水」吧。"
            commandNotUnderstoodEn = "I didn't quite catch that. Try a 25-minute timer, or remind me in 15 minutes."
            busy = "上一句话还在回应中，请稍等片刻。"
            connectFailed = "连接失败：{message}"
            voiceNotReady = "语音未就绪，本条以文字显示"
            farewellFallback = "愿你前路温柔，后会有期。"
            countdownDoneZh = "时间到了。"
            countdownDoneEn = "Time is up."
        }
        behavior = [ordered]@{
            greetingDelayMs = 900
            bubbleDurationMs = 8000
            autoWalkMinMinutes = 25
            autoWalkMaxMinutes = 35
            autoWalkDurationMinSeconds = 5
            autoWalkDurationMaxSeconds = 9
            reminderDefaultOffsetMinutes = 5
            windowDefaultWidth = 70
            windowDefaultHeight = 158
            windowMinWidth = 58
            windowMaxWidth = 96
        }
        update = [ordered]@{
            repository = ""
            checkOnStartup = $true
            checkIntervalHours = 24
            autoDownload = $true
        }
    }
}

function ConvertTo-ProfileDictionary {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in $Value.Keys) { $copy[$key] = ConvertTo-ProfileDictionary $Value[$key] }
        return $copy
    }
    if ($Value -is [pscustomobject]) {
        $copy = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) {
            $copy[$property.Name] = ConvertTo-ProfileDictionary $property.Value
        }
        return $copy
    }
    return $Value
}

function Merge-ProfileDictionary {
    param($Base, $Override)
    if ($Override -is [System.Collections.IDictionary] -and $Base -is [System.Collections.IDictionary]) {
        foreach ($key in @($Override.Keys)) {
            if ($Base.Contains($key)) {
                $Base[$key] = Merge-ProfileDictionary $Base[$key] $Override[$key]
            }
            else {
                $Base[$key] = $Override[$key]
            }
        }
        return $Base
    }
    if ($null -eq $Override) { return $Base }
    return $Override
}

function Load-PetProfile {
    $profile = Get-DefaultPetProfile
    try {
        if (Test-Path -LiteralPath $script:PetProfilePath) {
            $raw = [System.IO.File]::ReadAllText($script:PetProfilePath, [System.Text.Encoding]::UTF8)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $loaded = $raw | ConvertFrom-Json
                $profile = Merge-ProfileDictionary $profile (ConvertTo-ProfileDictionary $loaded)
            }
        }
    }
    catch {
        # 档案损坏时保持内置默认值，不阻塞启动。
        $profile = Get-DefaultPetProfile
    }
    $script:PetProfile = $profile
    $name = [string]$profile["name"]
    $script:PetName = if ([string]::IsNullOrWhiteSpace($name)) { "桌宠" } else { $name }
}

function Save-PetProfile {
    $json = $script:PetProfile | ConvertTo-Json -Depth 12
    [System.IO.File]::WriteAllText($script:PetProfilePath, $json, [System.Text.UTF8Encoding]::new($false))
}

function Get-PetProfileNode {
    param([string]$Path)
    $node = $script:PetProfile
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $node -or $node -isnot [System.Collections.IDictionary]) { return $null }
        if (-not $node.Contains($part)) { return $null }
        $node = $node[$part]
    }
    return $node
}

function Get-PetText {
    param([string]$Path, [hashtable]$Vars = @{})
    $raw = Get-PetProfileNode $Path
    if ($null -eq $raw) { return "" }
    $text = [string]$raw
    $all = @{ name = $script:PetName }
    foreach ($key in $Vars.Keys) { $all[$key] = [string]$Vars[$key] }
    foreach ($key in $all.Keys) { $text = $text.Replace("{$key}", $all[$key]) }
    return $text
}

function Set-PetProfileValue {
    param([string]$Path, $Value)
    $parts = $Path.Split('.')
    $node = $script:PetProfile
    for ($index = 0; $index -lt $parts.Length - 1; $index++) {
        if (-not $node.Contains($parts[$index])) { $node[$parts[$index]] = [ordered]@{} }
        $node = $node[$parts[$index]]
    }
    $node[$parts[-1]] = $Value
}

function Get-PetInt {
    param([string]$Path, [int]$Fallback)
    $value = Get-PetProfileNode $Path
    $number = 0
    if ($null -ne $value -and [int]::TryParse([string]$value, [ref]$number)) { return $number }
    return $Fallback
}

# ===== 说话语言与输出格式 =====
# 说话方式：zh=只说中文；foreign=说外语（外语原文 + 括号中文翻译，语音只读外语那一段）。
function Get-PetLanguageMode {
    $mode = ([string](Get-PetProfileNode "language.mode")).Trim().ToLowerInvariant()
    if ($mode -eq "zh") { return "zh" }
    return "foreign"
}

function Get-PetForeignName {
    $name = ([string](Get-PetProfileNode "language.foreignName")).Trim()
    if ([string]::IsNullOrWhiteSpace($name)) { $name = "英文" }
    return $name
}

function Get-PetSpeechLanguageCode {
    $code = ([string](Get-PetProfileNode "language.ttsCode")).Trim().ToLowerInvariant()
    if (-not [string]::IsNullOrWhiteSpace($code)) { return $code }
    $name = Get-PetForeignName
    if ($name -match "日") { return "ja" }
    if ($name -match "英") { return "en" }
    if ($name -match "韩|韓") { return "ko" }
    if ($name -match "法") { return "fr" }
    if ($name -match "德") { return "de" }
    if ($name -match "俄") { return "ru" }
    if ($name -match "中") { return "zh" }
    return "en"
}

# 内置的输出格式要求：由程序拼在角色设定后面，不写进用户的角色设定里。
function Get-OutputFormatInstruction {
    if ((Get-PetLanguageMode) -eq "zh") {
        return "输出要求：只使用简体中文回答，固定输出一段简体中文；不要输出外语，不要加括号翻译；不要使用 Markdown 或代码块，不要提及系统提示、模型或 API。回答自然简洁，1~3 句。"
    }
    $lang = Get-PetForeignName
    $extra = ([string](Get-PetProfileNode "language.extraRequirement")).Trim()
    $extraClause = if ([string]::IsNullOrWhiteSpace($extra)) { "" } else { "（$extra）" }
    $exampleSource = "The forest is quiet tonight."
    $exampleZh = "今晚的森林很安静。"
    if ((Get-PetSpeechLanguageCode) -eq "ja" -or $lang -match "日") {
        $exampleSource = "こんばんは。そばにいるよ。"
        $exampleZh = "晚上好。我在你身边。"
    }
    return "输出固定为两行：第一行是你说出口的${lang}原文${extraClause}（不含括号、不要加引号、不含中文）；第二行是这段${lang}的中文翻译，必须整行用括号括起来。示例：第一行写 $exampleSource 第二行写 （$exampleZh）不要使用 Markdown 或代码块，不要提及系统提示、模型或 API。回答自然简洁，1~3 句。"
}

# ===== 应用目录 / 用户数据目录 =====
# 程序文件只读（安装目录），可变数据（配置、密钥、聊天记录、语音库）都放在
# %LOCALAPPDATA%\<dataDirectory>。首次运行从安装目录的 config / voice-library
# 种子目录复制缺失的文件，升级或卸载程序不会覆盖/删除用户数据。
$script:AppRoot = $PSScriptRoot
$script:TemplateConfigDir = Join-Path $PSScriptRoot "config"
$script:TemplateVoiceLibraryRoot = Join-Path $PSScriptRoot "voice-library"

function Copy-AppDataSeed {
    param([string]$SourceDir, [string]$DestinationDir)
    if ([string]::IsNullOrWhiteSpace($SourceDir) -or -not (Test-Path -LiteralPath $SourceDir)) { return }
    [System.IO.Directory]::CreateDirectory($DestinationDir) | Out-Null
    $prefixLength = $SourceDir.TrimEnd('\', '/').Length
    foreach ($file in @(Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force)) {
        $relative = $file.FullName.Substring($prefixLength).TrimStart('\', '/')
        $target = Join-Path $DestinationDir $relative
        if (-not (Test-Path -LiteralPath $target)) {
            $parent = Split-Path -Parent $target
            if ($parent) { [System.IO.Directory]::CreateDirectory($parent) | Out-Null }
            Copy-Item -LiteralPath $file.FullName -Destination $target -Force
        }
    }
}

$bootstrapProfile = $null
try {
    $bootstrapProfilePath = Join-Path $script:TemplateConfigDir "pet-profile.json"
    if (Test-Path -LiteralPath $bootstrapProfilePath) {
        $bootstrapProfile = Get-Content -Raw -Encoding UTF8 -LiteralPath $bootstrapProfilePath | ConvertFrom-Json
    }
}
catch {
    $bootstrapProfile = $null
}
$bootstrapDataDirectory = if ($null -ne $bootstrapProfile) { [string]$bootstrapProfile.dataDirectory } else { "" }
if ([string]::IsNullOrWhiteSpace($bootstrapDataDirectory)) { $bootstrapDataDirectory = "HujishengDesktopPet" }
if (-not [string]::IsNullOrWhiteSpace($DataDirectory)) {
    $script:DataRoot = if ([System.IO.Path]::IsPathRooted($DataDirectory)) {
        [System.IO.Path]::GetFullPath($DataDirectory)
    }
    else {
        [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $DataDirectory))
    }
}
else {
    $script:DataRoot = Join-Path $env:LOCALAPPDATA $bootstrapDataDirectory
}
$script:ConfigDir = Join-Path $script:DataRoot "config"
[System.IO.Directory]::CreateDirectory($script:DataRoot) | Out-Null
[System.IO.Directory]::CreateDirectory($script:ConfigDir) | Out-Null

# 配置模板 -> 用户配置（只补缺失文件，不覆盖用户修改）。
Copy-AppDataSeed -SourceDir $script:TemplateConfigDir -DestinationDir $script:ConfigDir
$script:VoiceLibraryRoot = Join-Path $script:DataRoot "voice-library"
Copy-AppDataSeed -SourceDir $script:TemplateVoiceLibraryRoot -DestinationDir $script:VoiceLibraryRoot
$script:VoiceLibraryPath = Join-Path $script:VoiceLibraryRoot "library.json"

$script:PetProfilePath = Join-Path $script:ConfigDir "pet-profile.json"
$script:PetProfile = $null
$script:PetName = "桌宠"
$script:VoicePort = 9880
$script:ArtMode = "image"
$script:IdleFrames = $null
Load-PetProfile
$tempPrefix = [string](Get-PetProfileNode "tempFilePrefix")
if ([string]::IsNullOrWhiteSpace($tempPrefix)) { $tempPrefix = "hujisheng" }
$script:TempFilePrefix = $tempPrefix

$script:ArtMode = [string](Get-PetProfileNode "art.mode")
if ([string]::IsNullOrWhiteSpace($script:ArtMode)) { $script:ArtMode = "image" }
if ($script:ArtMode -eq "frames") {
    # 帧序列模式：指定文件夹下按文件名排序的 PNG 帧循环播放（可用镜像实现向左散步）。
    $framesDir = [string](Get-PetProfileNode "art.idleFramesDir")
    if ([string]::IsNullOrWhiteSpace($framesDir)) { $framesDir = "assets\frames\idle" }
    $script:IdleFramesDir = Join-Path $PSScriptRoot $framesDir
    $frameFiles = @()
    if (Test-Path -LiteralPath $script:IdleFramesDir) {
        $frameFiles = @(Get-ChildItem -LiteralPath $script:IdleFramesDir -Filter "*.png" | Sort-Object Name | ForEach-Object { $_.FullName })
    }
    if ($frameFiles.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "Missing frames: $script:IdleFramesDir",
            [string]$script:PetProfile["appTitle"],
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
        exit 1
    }
    $script:IdleFrames = @()
    foreach ($frameFile in $frameFiles) {
        $script:IdleFrames += [System.Drawing.Image]::FromFile($frameFile)
    }
    $script:IdleImagePath = $frameFiles[0]
    $script:IdleImage = $script:IdleFrames[0]
    $script:LeftGifPath = ""
    $script:RightGifPath = ""
    $script:LeftGif = $null
    $script:RightGif = $null
}
else {
    $script:IdleImagePath = Join-Path $PSScriptRoot ([string](Get-PetProfileNode "art.idleImage"))
    $script:LeftGifPath = Join-Path $PSScriptRoot ([string](Get-PetProfileNode "art.walkLeft"))
    $script:RightGifPath = Join-Path $PSScriptRoot ([string](Get-PetProfileNode "art.walkRight"))
    foreach ($file in @($script:IdleImagePath, $script:LeftGifPath, $script:RightGifPath)) {
        if (-not (Test-Path -LiteralPath $file)) {
            [System.Windows.Forms.MessageBox]::Show(
                "Missing file: $file",
                [string]$script:PetProfile["appTitle"],
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
            exit 1
        }
    }
    $script:IdleImage = [System.Drawing.Image]::FromFile($script:IdleImagePath)
    $script:LeftGif = [System.Drawing.Image]::FromFile($script:LeftGifPath)
    $script:RightGif = [System.Drawing.Image]::FromFile($script:RightGifPath)
}
$script:PetName = [string]$script:PetProfile["name"]
if ([string]::IsNullOrWhiteSpace($script:PetName)) { $script:PetName = "桌宠" }
$script:IsWalking = $false
$script:IsAutoWalking = $false
$script:AutoWalkEnabled = $true
$script:IdleSpeechEnabled = $true
$script:AutoWalkEndsAt = [DateTime]::MaxValue
$script:NextDirectionChangeAt = [DateTime]::UtcNow
$script:LastInteractionAt = [DateTime]::UtcNow
$script:NextAutoWalkAt = [DateTime]::UtcNow.AddMinutes((Get-PetInt "behavior.autoWalkMinMinutes" 25))
$script:CurrentDirection = -1
$script:Random = [System.Random]::new()
$script:VoicePort = Get-PetInt "voicePort" 9880
$script:DefaultWidth = Get-PetInt "behavior.windowDefaultWidth" 70
$script:DefaultHeight = Get-PetInt "behavior.windowDefaultHeight" 158
$script:MinimumWidth = Get-PetInt "behavior.windowMinWidth" 58
$script:MaximumWidth = Get-PetInt "behavior.windowMaxWidth" 96
$script:Dragging = $false
$script:DragOffset = [System.Drawing.Point]::Empty
$dataDirectoryName = [string](Get-PetProfileNode "dataDirectory")
if ([string]::IsNullOrWhiteSpace($dataDirectoryName)) { $dataDirectoryName = "HujishengDesktopPet" }
$script:SettingsDirectory = $script:DataRoot
$script:SettingsPath = Join-Path $script:SettingsDirectory "settings.json"
$script:AiConfigPath = Join-Path $script:ConfigDir "ai-config.json"
$script:AiSecretPath = Join-Path $script:ConfigDir "deepseek-secret.xml"
$script:FallbackAiConfigPath = Join-Path $script:ConfigDir "ai-config.json"
$script:FallbackAiSecretPath = Join-Path $script:ConfigDir "deepseek-secret.xml"
$script:ChatHelperPath = Join-Path $PSScriptRoot "voice-training\chat_request.py"
$script:FallbackAiPlainKeyPath = Join-Path $script:ConfigDir "deepseek-key.txt"
$script:GptSovitsRoot = ""
$script:RuntimePython = Join-Path $PSScriptRoot "runtime\python.exe"
if (-not (Test-Path -LiteralPath $script:RuntimePython)) {
    $systemPython = Get-Command "python.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    $script:RuntimePython = if ($null -ne $systemPython) { [string]$systemPython.Source } else { "" }
}
$script:ChatHistoryPath = Join-Path $script:SettingsDirectory "chat-history.json"
$script:VoiceModelsDirectory = Join-Path $PSScriptRoot "voice-models"
$script:VoiceLibrary = @()
$script:VoiceLibraryModelId = ""
$script:VoiceLibraryViews = @{}
$script:RecentVoiceLibraryIds = @{}
$script:ActiveVoiceModel = $null
$script:VoiceModelMenuItems = @()
$script:ChatForm = $null
$script:ChatHistoryBox = $null
$script:ChatInputBox = $null
$script:ChatStatusLabel = $null
$script:QuickInputForm = $null
$script:QuickInputBox = $null
$script:QuickInputVisible = $false
$script:SpeechBubbleForm = $null
$script:SpeechBubbleMessageLabel = $null
$script:SpeechBubbleRevealTimer = $null
$script:SpeechBubbleHideTimer = $null
$script:SpeechPlaybackTimer = $null
$script:SpeechBubbleFullText = ""
$script:SpeechBubbleEnglishTokens = @()
$script:SpeechBubbleChineseTokens = @()
$script:SpeechBubbleEnglishIndex = 0
$script:SpeechBubbleChineseIndex = 0
$script:SpeechBubblePhase = ""
$script:SpeechBubbleRevealedText = ""
$script:SpeechPlaybackCompleted = $false
$script:PendingSpeechEnglish = ""
$script:PendingSpeechChinese = ""
$script:PendingSpeechChineseOnly = $false
$script:PendingSpeechKind = "chat"
$script:VoiceEnabled = $true
$script:ChatBusy = $false
$script:DialogOpen = $false
$script:ActiveSettingsDialog = $null
$script:SettingsUi = $null
$script:VoiceLibraryWindow = $null
$script:ChatApiProcess = $null
$script:ChatApiContext = $null
$script:ChatApiPollTimer = $null
$script:QuickInputPinned = $false
$script:CurrentVoicePlayer = $null
$script:CurrentVoiceSpeaker = $null
$script:VoiceHttpClient = $null
$script:VoiceHttpContent = $null
$script:VoiceHttpTask = $null
$script:VoicePollTimer = $null
$script:LastSpeechText = ""
$script:VoiceRetryAttempted = $false
$script:VoiceRetryTimer = $null
$script:OpeningGreetingPlayed = $false
$script:AllowClose = $false
$script:FarewellPending = $false
$script:AiConfig = $null
$script:ChatHistory = @()
$script:FrameChangeCount = 0
$script:LeftFrameChangeCount = 0
$script:RightFrameChangeCount = 0
$script:DirectionSegmentCount = 0
$script:VoiceUnavailable = $false
$script:TrayIcon = $null
$script:BubblePriority = 0
$script:ActiveBubbleKind = ""
$script:Todos = @()
$script:Reminders = @()
$script:CountdownEndsAt = $null
$script:CountdownLabel = ""
$script:CountdownTotalSeconds = $null
$script:CountdownBubbleForm = $null
$script:CountdownBubbleNameLabel = $null
$script:CountdownBubbleTimeLabel = $null
$script:CountdownBubbleTimer = $null
$script:ReminderTempAudio = @()
$script:MorningReminderEnabled = $true
$script:NightReminderEnabled = $true
$script:MorningReminderTime = "08:30"
$script:NightReminderTime = "23:30"
$script:LastMorningDate = ""
$script:LastNightDate = ""
$script:TodosPath = Join-Path $script:SettingsDirectory "todos.json"
$script:RemindersPath = Join-Path $script:SettingsDirectory "reminders.json"
$script:TodoBubbleForm = $null
$script:TodoBubbleLabel = $null
$script:TodoManagerWindow = $null
$script:TodoListUpdating = $false
$script:TodoListView = $null
$script:ReminderManagerWindow = $null
$script:ReminderListView = $null
$script:ReminderEmptyState = $null
$script:ReminderStatusLabel = $null
$script:ReminderStatusTimer = $null
$script:TodoInputBox = $null
$script:TodoAddButton = $null
$script:TodoEmptyState = $null
$script:TodoCountLabel = $null
$script:TodoStatusTimer = $null
$script:PendingReminder = $null
$script:ReminderCheckTimer = $null
$script:ReminderGenJobs = @()
$script:ReminderGenPollTimer = $null
$script:ReminderGenHelperPath = Join-Path $PSScriptRoot "voice-training\reminder_gen.py"

$script:Form = [LayeredPetWindow]::new()
$script:Form.Text = [string]$script:PetProfile["appTitle"]
$script:Form.ResizePet($script:DefaultWidth, $script:DefaultHeight)
$script:MovementTimer = [System.Windows.Forms.Timer]::new()
$script:MovementTimer.Interval = 50
$script:AutoWalkTimer = [System.Windows.Forms.Timer]::new()
$script:AutoWalkTimer.Interval = 1000
$script:HoverTimer = [System.Windows.Forms.Timer]::new()
$script:HoverTimer.Interval = 320
$script:QuickInputHideTimer = [System.Windows.Forms.Timer]::new()
$script:QuickInputHideTimer.Interval = 450
$script:SpeechBubbleRevealTimer = [System.Windows.Forms.Timer]::new()
$script:SpeechBubbleRevealTimer.Interval = 145
$script:SpeechBubbleHideTimer = [System.Windows.Forms.Timer]::new()
$script:SpeechBubbleHideTimer.Interval = Get-PetInt "behavior.bubbleDurationMs" 8000
$script:SpeechPlaybackTimer = [System.Windows.Forms.Timer]::new()
$script:SpeechPlaybackTimer.Interval = 1000
$script:ChatApiPollTimer = [System.Windows.Forms.Timer]::new()
$script:ChatApiPollTimer.Interval = 120
$script:VoicePollTimer = [System.Windows.Forms.Timer]::new()
$script:VoicePollTimer.Interval = 150
$script:CloseAfterFarewellTimer = [System.Windows.Forms.Timer]::new()
$script:CloseAfterFarewellTimer.Interval = 1000
$script:OpeningGreetingTimer = [System.Windows.Forms.Timer]::new()
$script:OpeningGreetingTimer.Interval = Get-PetInt "behavior.greetingDelayMs" 900

$script:Form.add_FrameChanged({
    param([int]$index)
    $script:FrameChangeCount++
    if ($script:CurrentDirection -lt 0) {
        $script:LeftFrameChangeCount++
    }
    else {
        $script:RightFrameChangeCount++
    }
})

function Get-WorkArea {
    return [System.Windows.Forms.Screen]::FromControl($script:Form).WorkingArea
}

function Clamp-WindowPosition {
    $area = Get-WorkArea
    $left = [Math]::Max($area.Left, [Math]::Min($script:Form.Left, $area.Right - $script:Form.Width))
    $top = [Math]::Max($area.Top, [Math]::Min($script:Form.Top, $area.Bottom - $script:Form.Height))
    $script:Form.Location = [System.Drawing.Point]::new($left, $top)
}

function Save-Settings {
    try {
        [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
        [ordered]@{
            version = 13
            left = $script:Form.Left
            top = $script:Form.Top
            width = $script:Form.Width
            height = $script:Form.Height
            topmost = [bool]$script:Form.TopMost
            autoWalk = [bool]$script:AutoWalkEnabled
            idleSpeech = [bool]$script:IdleSpeechEnabled
            voiceEnabled = [bool]$script:VoiceEnabled
            voiceModel = if ($null -ne $script:ActiveVoiceModel) { $script:ActiveVoiceModel.id } else { "" }
            morningReminderEnabled = [bool]$script:MorningReminderEnabled
            nightReminderEnabled = [bool]$script:NightReminderEnabled
            morningReminderTime = [string]$script:MorningReminderTime
            nightReminderTime = [string]$script:NightReminderTime
        } | ConvertTo-Json | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8
    }
    catch {
        # Saving is optional.
    }
}

function Save-Reminders {
    try {
        [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
        $payload = @{
            reminders = @($script:Reminders | Where-Object { -not $_.fired } | ForEach-Object {
                [ordered]@{
                    id = [string]$_.id
                    fireDate = [string]$_.fireDate
                    time = [string]$_.time
                    text = [string]$_.text
                    zh = [string]$_.zh
                    en = [string]$_.en
                    audio = [string]$_.audio
                }
            })
            countdown = if ($null -ne $script:CountdownEndsAt -and $script:CountdownEndsAt -gt [DateTime]::Now) {
                [ordered]@{
                    endsAt = $script:CountdownEndsAt.ToString("o")
                    label = [string]$script:CountdownLabel
                    totalSeconds = $(if ($null -ne $script:CountdownTotalSeconds) { [int]$script:CountdownTotalSeconds } else { 0 })
                }
            }
            else {
                $null
            }
        } | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText($script:RemindersPath, $payload, [System.Text.UTF8Encoding]::new($false))
    }
    catch {
        # Saving reminders is best effort.
    }
}

function Load-Reminders {
    if (-not (Test-Path -LiteralPath $script:RemindersPath)) {
        return
    }
    try {
        $data = Get-Content -Raw -LiteralPath $script:RemindersPath | ConvertFrom-Json
        $now = [DateTime]::Now
        if ($null -ne $data.reminders) {
            foreach ($r in @($data.reminders)) {
                $fireDate = [DateTime]$r.fireDate
                if ($fireDate -le $now) {
                    continue  # 已过期的不再恢复。
                }
                $script:Reminders += [pscustomobject]@{
                    id = [string]$r.id
                    fireDate = $fireDate.ToString("o")
                    time = [string]$r.time
                    text = [string]$r.text
                    zh = [string]$r.zh
                    en = [string]$r.en
                    audio = [string]$r.audio
                    fired = $false
                }
            }
        }
        if ($null -ne $data.countdown -and -not [string]::IsNullOrWhiteSpace([string]$data.countdown.endsAt)) {
            $endsAt = [DateTime]$data.countdown.endsAt
            if ($endsAt -gt $now) {
                $script:CountdownEndsAt = $endsAt
                $script:CountdownLabel = [string]$data.countdown.label
                $restoredTotal = [int]$data.countdown.totalSeconds
                if ($restoredTotal -gt 0) {
                    $script:CountdownTotalSeconds = $restoredTotal
                }
                else {
                    # 旧文件没有 totalSeconds：按剩余秒数近似，保证进度环可用。
                    $script:CountdownTotalSeconds = [int]($endsAt - $now).TotalSeconds
                }
            }
        }
    }
    catch {
        # Corrupt reminder file is ignored.
    }
}

function Schedule-NextAutoWalk {
    $minMinutes = Get-PetInt "behavior.autoWalkMinMinutes" 25
    $maxMinutes = Get-PetInt "behavior.autoWalkMaxMinutes" 35
    if ($maxMinutes -lt $minMinutes) { $maxMinutes = $minMinutes }
    $script:NextAutoWalkAt = [DateTime]::UtcNow.AddMinutes($minMinutes + ($script:Random.NextDouble() * ($maxMinutes - $minMinutes)))
}

function Set-PetSize {
    param([int]$Width)
    $width = [Math]::Max($script:MinimumWidth, [Math]::Min($Width, $script:MaximumWidth))
    $height = [int][Math]::Round($width * ($script:DefaultHeight / $script:DefaultWidth))
    $script:Form.ResizePet($width, $height)
    Clamp-WindowPosition
    Resize-OverlayForPetSize
    Save-Settings
}

function Reset-PetPosition {
    $area = Get-WorkArea
    $script:Form.Location = [System.Drawing.Point]::new(
        $area.Right - $script:Form.Width - 18,
        $area.Bottom - $script:Form.Height - 14
    )
    Save-Settings
}

function Restore-Settings {
    try {
        if (-not (Test-Path -LiteralPath $script:SettingsPath)) {
            Reset-PetPosition
            Schedule-NextAutoWalk
            return
        }

        $settings = Get-Content -Raw -LiteralPath $script:SettingsPath | ConvertFrom-Json
        if ([int]$settings.version -notin @(12, 13)) {
            Set-PetSize $script:DefaultWidth
            Reset-PetPosition
            Schedule-NextAutoWalk
            return
        }

        $width = [Math]::Max($script:MinimumWidth, [Math]::Min([int]$settings.width, $script:MaximumWidth))
        $height = [int][Math]::Round($width * ($script:DefaultHeight / $script:DefaultWidth))
        $script:Form.ResizePet($width, $height)
        $script:Form.Location = [System.Drawing.Point]::new([int]$settings.left, [int]$settings.top)
        $script:Form.TopMost = [bool]$settings.topmost
        $script:AutoWalkEnabled = [bool]$settings.autoWalk
        if ($null -ne $settings.idleSpeech) {
            $script:IdleSpeechEnabled = [bool]$settings.idleSpeech
        }
        if ($null -ne $settings.voiceEnabled) {
            $script:VoiceEnabled = [bool]$settings.voiceEnabled
        }
        if ($null -ne $settings.morningReminderEnabled) {
            $script:MorningReminderEnabled = [bool]$settings.morningReminderEnabled
        }
        if ($null -ne $settings.nightReminderEnabled) {
            $script:NightReminderEnabled = [bool]$settings.nightReminderEnabled
        }
        if ($null -ne $settings.morningReminderTime) {
            $script:MorningReminderTime = [string]$settings.morningReminderTime
        }
        if ($null -ne $settings.nightReminderTime) {
            $script:NightReminderTime = [string]$settings.nightReminderTime
        }
        $autoWalkItem.Checked = $script:AutoWalkEnabled
        $idleSpeechItem.Checked = $script:IdleSpeechEnabled
        $voiceToggleItem.Checked = $script:VoiceEnabled
        if ($null -ne $settings.voiceModel -and -not [string]::IsNullOrWhiteSpace([string]$settings.voiceModel)) {
            $selected = Get-VoiceModels | Where-Object { $_.id -eq [string]$settings.voiceModel } | Select-Object -First 1
            if ($selected) {
                $script:ActiveVoiceModel = $selected
            }
        }
        $topmostItem.Checked = [bool]$script:Form.TopMost
        Clamp-WindowPosition
        Schedule-NextAutoWalk
    }
    catch {
        Set-PetSize $script:DefaultWidth
        Reset-PetPosition
        Schedule-NextAutoWalk
    }
}

function Get-DefaultAiConfig {
    return [ordered]@{
        provider = "自定义兼容 API"
        apiUrl = ""
        baseUrl = ""
        chatPath = "/chat/completions"
        model = ""
        temperature = 0.8
        timeoutSeconds = 30
        historyLimit = 20
        extraHeaders = "{}"
        extraBody = "{}"
        personaPrompt = ''
    }
}

function Load-AiConfig {
    $config = $null
    if (Test-Path -LiteralPath $script:AiConfigPath) {
        try {
            $config = Get-Content -Raw -LiteralPath $script:AiConfigPath | ConvertFrom-Json
        }
        catch {
            $config = $null
        }
    }
    if (($null -eq $config -or [string]::IsNullOrWhiteSpace([string]$config.apiUrl)) -and
        (Test-Path -LiteralPath $script:FallbackAiConfigPath)) {
        try {
            $config = Get-Content -Raw -LiteralPath $script:FallbackAiConfigPath | ConvertFrom-Json
        }
        catch {
            $config = $null
        }
    }
    $merged = [ordered]@{}
    foreach ($entry in (Get-DefaultAiConfig).GetEnumerator()) {
        $merged[$entry.Key] = $entry.Value
    }
    if ($null -ne $config) {
        foreach ($property in $config.PSObject.Properties) {
            $merged[$property.Name] = $property.Value
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$merged.apiUrl) -and
        -not [string]::IsNullOrWhiteSpace([string]$merged.baseUrl)) {
        $merged.apiUrl = "$(([string]$merged.baseUrl).TrimEnd('/'))/$(([string]$merged.chatPath).TrimStart('/'))"
    }
    return [pscustomobject]$merged
}

function Save-AiConfig {
    [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
    $script:AiConfig | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:AiConfigPath -Encoding UTF8
}

function Get-ApiKey {
    foreach ($path in @($script:AiSecretPath, $script:FallbackAiSecretPath)) {
        if (Test-Path -LiteralPath $path) {
            try {
                $credential = Import-Clixml -LiteralPath $path
                $password = $credential.GetNetworkCredential().Password
                if (-not [string]::IsNullOrWhiteSpace($password)) {
                    return $password
                }
            }
            catch {
                # DPAPI 解密失败时继续尝试下一个来源。
            }
        }
    }
    if (Test-Path -LiteralPath $script:FallbackAiPlainKeyPath) {
        try {
            $plain = ([System.IO.File]::ReadAllText($script:FallbackAiPlainKeyPath)).Trim()
            if (-not [string]::IsNullOrWhiteSpace($plain)) {
                return $plain
            }
        }
        catch {
            # 明文兜底读取失败时返回空。
        }
    }
    return ""
}

function Save-ApiKey {
    param([string]$ApiKey)

    if ([string]::IsNullOrWhiteSpace($ApiKey)) {
        if (Test-Path -LiteralPath $script:AiSecretPath) {
            Remove-Item -LiteralPath $script:AiSecretPath -Force
        }
        # 清空 Key 时一并清除旧版明文兜底，避免“清空后旧 Key 仍生效”。
        if (Test-Path -LiteralPath $script:FallbackAiPlainKeyPath) {
            Remove-Item -LiteralPath $script:FallbackAiPlainKeyPath -Force -ErrorAction SilentlyContinue
        }
        return
    }

    $secure = ConvertTo-SecureString -String $ApiKey -AsPlainText -Force
    $credential = [System.Management.Automation.PSCredential]::new("api-key", $secure)
    $credential | Export-Clixml -LiteralPath $script:AiSecretPath -Force
    # 新 Key 已安全保存到 DPAPI，删除可能遗留的旧版明文 Key。
    if (Test-Path -LiteralPath $script:FallbackAiPlainKeyPath) {
        Remove-Item -LiteralPath $script:FallbackAiPlainKeyPath -Force -ErrorAction SilentlyContinue
    }
}

function Load-ChatHistory {
    try {
        if (Test-Path -LiteralPath $script:ChatHistoryPath) {
            $data = Get-Content -Raw -LiteralPath $script:ChatHistoryPath | ConvertFrom-Json
            $script:ChatHistory = @($data)
            return
        }
    }
    catch {
        # Corrupt history should not prevent startup.
    }
    $script:ChatHistory = @()
}

function Save-ChatHistory {
    [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
    $recent = @($script:ChatHistory | Select-Object -Last 200)
    $recent | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:ChatHistoryPath -Encoding UTF8
}

function Get-JsonObject {
    param(
        [string]$Json,
        [string]$Label
    )

    if ([string]::IsNullOrWhiteSpace($Json)) {
        return [pscustomobject]@{}
    }

    try {
        return $Json | ConvertFrom-Json
    }
    catch {
        throw "$Label 不是有效 JSON：$($_.Exception.Message)"
    }
}

function New-Label {
    param([string]$Text)
    $label = [System.Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.AutoSize = $true
    $label.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $label.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    return $label
}

function New-TextBox {
    param([string]$Text = "")
    $box = [System.Windows.Forms.TextBox]::new()
    $box.Text = $Text
    $box.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $box.BackColor = [System.Drawing.Color]::FromArgb(38, 56, 48)
    $box.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $box.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    return $box
}

function Set-RoundedRegion {
    param(
        [System.Windows.Forms.Control]$Control,
        [int]$Radius = 12
    )

    if ($null -eq $Control -or $Control.Width -lt 2 -or $Control.Height -lt 2) {
        return
    }
    $radius = [Math]::Max(2, [Math]::Min($Radius, [Math]::Min($Control.Width, $Control.Height) / 2))
    $diameter = $radius * 2
    $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
    try {
        $path.AddArc(0, 0, $diameter, $diameter, 180, 90)
        $path.AddArc($Control.Width - $diameter - 1, 0, $diameter, $diameter, 270, 90)
        $path.AddArc(
            $Control.Width - $diameter - 1,
            $Control.Height - $diameter - 1,
            $diameter,
            $diameter,
            0,
            90
        )
        $path.AddArc(0, $Control.Height - $diameter - 1, $diameter, $diameter, 90, 90)
        $path.CloseFigure()
        $oldRegion = $Control.Region
        $Control.Region = [System.Drawing.Region]::new($path)
        if ($null -ne $oldRegion) {
            $oldRegion.Dispose()
        }
    }
    finally {
        $path.Dispose()
    }
}

function New-ChromeGlyphButton {
    param(
        [string]$Glyph,
        [bool]$IsClose = $false
    )

    $button = [System.Windows.Forms.Button]::new()
    $button.Text = $Glyph
    $button.Size = [System.Drawing.Size]::new(34, 26)
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.FlatAppearance.BorderSize = 0
    $button.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $button.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139)
    $button.Font = [System.Drawing.Font]::new("Segoe UI", 10)
    $button.TabStop = $false
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $button.Margin = [System.Windows.Forms.Padding]::new(2, 0, 2, 0)
    if ($IsClose) {
        $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(126, 62, 56)
        $button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(150, 74, 66)
        $button.Add_MouseEnter({ param($sender, $eventArgs) $sender.ForeColor = [System.Drawing.Color]::FromArgb(245, 238, 228) })
        $button.Add_MouseLeave({ param($sender, $eventArgs) $sender.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139) })
    }
    else {
        $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(44, 66, 55)
        $button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(54, 78, 65)
        $button.Add_MouseEnter({ param($sender, $eventArgs) $sender.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224) })
        $button.Add_MouseLeave({ param($sender, $eventArgs) $sender.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139) })
    }
    return $button
}

function Enable-AppWindow {
    # 统一窗口外壳：无边框、圆角、深色描边、右上角最小化/关闭、标题栏可拖动。
    param(
        [System.Windows.Forms.Form]$Form,
        [System.Windows.Forms.Control]$Header,
        [int]$Radius = 18,
        [switch]$Resizable,
        [switch]$ShowMinimize
    )

    if ($null -eq $Form) {
        return
    }
    $Form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $Form.MaximizeBox = $false
    $Form.MinimizeBox = $false
    # 1px 描边：窗体背景当边线，内容整体内缩 1px。
    $Form.BackColor = [System.Drawing.Color]::FromArgb(51, 73, 61)
    $Form.Padding = [System.Windows.Forms.Padding]::new(1)

    if ($null -ne $Header) {
        $bar = [System.Windows.Forms.FlowLayoutPanel]::new()
        $bar.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
        $bar.WrapContents = $false
        $bar.Dock = [System.Windows.Forms.DockStyle]::Right
        $bar.Width = if ($ShowMinimize) { 84 } else { 46 }
        $bar.BackColor = $Header.BackColor
        $bar.Margin = [System.Windows.Forms.Padding]::new(0)
        $bar.Padding = [System.Windows.Forms.Padding]::new(0, 14, 6, 0)

        $closeButton = New-ChromeGlyphButton -Glyph "✕" -IsClose $true
        $closeButton.Add_Click({ param($sender, $eventArgs) $sender.FindForm().Close() })
        $bar.Controls.Add($closeButton)
        if ($ShowMinimize) {
            $minButton = New-ChromeGlyphButton -Glyph "—"
            $minButton.Add_Click({
                param($sender, $eventArgs)
                $sender.FindForm().WindowState = [System.Windows.Forms.FormWindowState]::Minimized
            })
            $bar.Controls.Add($minButton)
        }
        $Header.Controls.Add($bar)
        $bar.BringToFront()

        $dragHandler = {
            param($sender, $eventArgs)
            if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
                [Hujisheng.WindowDrag]::ReleaseCapture() | Out-Null
                [Hujisheng.WindowDrag]::SendMessage($sender.FindForm().Handle, 0xA1, 0x2, 0) | Out-Null
            }
        }
        $Header.Add_MouseDown($dragHandler)
        $Header.Add_DoubleClick({
            param($sender, $eventArgs)
            $target = $sender.FindForm()
            if ($target.MinimizeBox -or $target.FormBorderStyle -eq [System.Windows.Forms.FormBorderStyle]::None) {
                # 无边框窗口双击标题栏不再最大化，避免布局错乱。
            }
        })
        foreach ($child in @($Header.Controls)) {
            if ($child -is [System.Windows.Forms.Label]) {
                $child.Add_MouseDown($dragHandler)
            }
        }
    }

    # 先挂系统厚边框（DWM 圆角前提），再打开 DWM 圆角；失败才退回 Region。
    if ($null -eq $script:WindowFrameRefs) {
        $script:WindowFrameRefs = @()
    }
    $script:WindowFrameRefs += [Hujisheng.FramelessFrame]::new($Form, [bool]$Resizable)

    $applyWindowShape = {
        param($sender, $eventArgs)
        try {
            $result = [Hujisheng.DwmCorners]::Apply($sender.Handle)
            if ($result -ne 0) {
                Set-RoundedRegion -Control $sender -Radius 18
            }
        }
        catch {
            try {
                Set-RoundedRegion -Control $sender -Radius 18
            }
            catch {
                # 圆角失败不影响窗口可用性。
            }
        }
    }
    $Form.Add_HandleCreated($applyWindowShape)
    if ($Form.IsHandleCreated) {
        & $applyWindowShape $Form $null
    }
}

function Enable-SystemRounding {
    # 浮层窗口（快捷输入、气泡等）同样走 DWM 抗锯齿圆角；老系统退回 Region。
    param(
        [System.Windows.Forms.Form]$Form,
        [int]$Radius = 14
    )

    if ($null -eq $Form) {
        return
    }
    if ($null -eq $script:SystemRoundedHandles) {
        $script:SystemRoundedHandles = @{}
    }
    $Form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None

    if ($Form.IsHandleCreated) {
        $key = [string]$Form.Handle
        if ($script:SystemRoundedHandles.ContainsKey($key)) {
            return
        }
        $script:SystemRoundedHandles[$key] = $true
        if ($null -eq $script:WindowFrameRefs) {
            $script:WindowFrameRefs = @()
        }
        $script:WindowFrameRefs += [Hujisheng.FramelessFrame]::new($Form, $false)
        try {
            $result = [Hujisheng.DwmCorners]::Apply($Form.Handle)
            if ($result -ne 0) {
                Set-RoundedRegion -Control $Form -Radius $Radius
            }
        }
        catch {
            try {
                Set-RoundedRegion -Control $Form -Radius $Radius
            }
            catch {
                # 圆角失败不影响可用性。
            }
        }
    }
    else {
        $Form.Add_HandleCreated({
            param($sender, $eventArgs)
            try {
                $script:SystemRoundedHandles = $script:SystemRoundedHandles
                if ($null -eq $script:SystemRoundedHandles) { $script:SystemRoundedHandles = @{} }
                $key = [string]$sender.Handle
                if ($script:SystemRoundedHandles.ContainsKey($key)) { return }
                $script:SystemRoundedHandles[$key] = $true
                if ($null -eq $script:WindowFrameRefs) { $script:WindowFrameRefs = @() }
                $script:WindowFrameRefs += [Hujisheng.FramelessFrame]::new($sender, $false)
                $result = [Hujisheng.DwmCorners]::Apply($sender.Handle)
                if ($result -ne 0) {
                    Set-RoundedRegion -Control $sender -Radius 14
                }
            }
            catch {
                # 失败时保持系统默认矩形。
            }
        })
    }
}

function Set-ButtonStyle {
    param(
        [System.Windows.Forms.Button]$Button,
        [ValidateSet("Primary", "Secondary", "Ghost", "Danger")]
        [string]$Kind = "Secondary"
    )

    $colors = switch ($Kind) {
        "Primary" {
            @{
                Back = [System.Drawing.Color]::FromArgb(199, 167, 107)
                Hover = [System.Drawing.Color]::FromArgb(177, 143, 82)
                Text = [System.Drawing.Color]::FromArgb(23, 33, 28)
                Border = [System.Drawing.Color]::FromArgb(143, 115, 68)
            }
        }
        "Ghost" {
            @{
                Back = [System.Drawing.Color]::FromArgb(38, 56, 48)
                Hover = [System.Drawing.Color]::FromArgb(46, 74, 58)
                Text = [System.Drawing.Color]::FromArgb(241, 236, 224)
                Border = [System.Drawing.Color]::FromArgb(51, 73, 61)
            }
        }
        "Danger" {
            @{
                Back = [System.Drawing.Color]::FromArgb(186, 104, 86)
                Hover = [System.Drawing.Color]::FromArgb(166, 88, 72)
                Text = [System.Drawing.Color]::FromArgb(246, 236, 228)
                Border = [System.Drawing.Color]::FromArgb(146, 78, 62)
            }
        }
        default {
            @{
                Back = [System.Drawing.Color]::FromArgb(51, 73, 61)
                Hover = [System.Drawing.Color]::FromArgb(62, 88, 74)
                Text = [System.Drawing.Color]::FromArgb(241, 236, 224)
                Border = [System.Drawing.Color]::FromArgb(51, 73, 61)
            }
        }
    }

    $Button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $Button.FlatAppearance.BorderSize = 1
    $Button.FlatAppearance.BorderColor = $colors.Border
    # 悬停变色用 WinForms 原生 MouseOverBackColor（FlatStyle=Flat 时自动生效/还原）。
    # 不要用 Tag 存悬停配色：Tag 会被业务代码占用（如快捷时长按钮存 Minutes），
    # 一旦覆盖，悬停处理器读到 null 会触发 JIT 崩溃（倒计时窗口已踩过此坑）。
    $Button.FlatAppearance.MouseOverBackColor = $colors.Hover
    $Button.BackColor = $colors.Back
    $Button.ForeColor = $colors.Text
    $Button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $Button.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9, [System.Drawing.FontStyle]::Bold)
    $Button.UseVisualStyleBackColor = $false
    Set-RoundedRegion -Control $Button -Radius 8
}

# 主题色常量（森林木调，符合槲寄生森女/德鲁伊美术风格）
# 层次：Bg(窗口底) → Surface(卡片) → SurfaceAlt/Field(输入框) → Hover
$script:Theme = @{
    Bg = [System.Drawing.Color]::FromArgb(23, 33, 28)
    Surface = [System.Drawing.Color]::FromArgb(31, 45, 38)
    SurfaceAlt = [System.Drawing.Color]::FromArgb(38, 56, 48)
    Field = [System.Drawing.Color]::FromArgb(38, 56, 48)
    FieldHover = [System.Drawing.Color]::FromArgb(44, 66, 55)
    RowAlt = [System.Drawing.Color]::FromArgb(35, 49, 41)
    Text = [System.Drawing.Color]::FromArgb(241, 236, 224)
    TextDim = [System.Drawing.Color]::FromArgb(167, 158, 139)
    TextFaint = [System.Drawing.Color]::FromArgb(156, 148, 128)
    Accent = [System.Drawing.Color]::FromArgb(199, 167, 107)
    AccentDark = [System.Drawing.Color]::FromArgb(177, 143, 82)
    AccentBorder = [System.Drawing.Color]::FromArgb(143, 115, 68)
    Green = [System.Drawing.Color]::FromArgb(91, 138, 110)
    GreenBright = [System.Drawing.Color]::FromArgb(122, 176, 142)
    Leaf = [System.Drawing.Color]::FromArgb(96, 142, 108)
    LeafDark = [System.Drawing.Color]::FromArgb(64, 104, 80)
    Berry = [System.Drawing.Color]::FromArgb(214, 178, 116)
    Border = [System.Drawing.Color]::FromArgb(51, 73, 61)
    BorderSoft = [System.Drawing.Color]::FromArgb(43, 61, 51)
    Danger = [System.Drawing.Color]::FromArgb(186, 104, 86)
    DangerHover = [System.Drawing.Color]::FromArgb(166, 88, 72)
    DangerText = [System.Drawing.Color]::FromArgb(231, 210, 200)
}

# 自绘开关（替代原生 CheckBox，消除 Windows 原生痕迹，自带状态反馈）
function New-ToggleSwitch {
    param(
        [string]$Text = "",
        [bool]$Checked = $false,
        [scriptblock]$OnToggle = $null
    )

    $toggle = [System.Windows.Forms.Panel]::new()
    $toggle.Height = 24
    $toggle.Cursor = [System.Windows.Forms.Cursors]::Hand
    # 文字存入 Tag：Paint 事件触发时函数局部变量可能已不可靠，Tag 是确定性来源
    $toggle.Tag = [pscustomobject]@{
        Checked = $Checked
        OnToggle = $OnToggle
        Text = $Text
    }

    $toggle.Add_Paint({
        param($sender, $eventArgs)
        $state = $sender.Tag
        $g = $eventArgs.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $w = $sender.Width
        $h = $sender.Height
        $trackW = 44
        $trackH = 22
        $trackY = [int](($h - $trackH) / 2)
        # 轨道
        if ($state.Checked) {
            $trackBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(122, 176, 142))
        }
        else {
            $trackBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(58, 82, 68))
        }
        try {
            $g.FillEllipse($trackBrush, 0, $trackY, $trackH, $trackH)
            $g.FillEllipse($trackBrush, $trackW - $trackH, $trackY, $trackH, $trackH)
            $g.FillRectangle($trackBrush, [int]($trackH / 2), $trackY, $trackW - $trackH, $trackH)
        }
        finally {
            $trackBrush.Dispose()
        }
        # 滑块
        $knobD = 18
        $knobY = [int](($h - $knobD) / 2)
        if ($state.Checked) {
            $knobX = $trackW - $knobD - 2
        }
        else {
            $knobX = 2
        }
        $knobBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(241, 236, 224))
        try {
            $g.FillEllipse($knobBrush, $knobX, $knobY, $knobD, $knobD)
        }
        finally {
            $knobBrush.Dispose()
        }
        # 文字
        $labelRect = [System.Drawing.RectangleF]::new($trackW + 10, 0, $w - $trackW - 10, $h)
        $textBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(241, 236, 224))
        $fmt = [System.Drawing.StringFormat]::new()
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $fmt.Alignment = [System.Drawing.StringAlignment]::Near
        try {
            $g.DrawString([string]$state.Text, [System.Drawing.Font]::new("Microsoft YaHei UI", 9), $textBrush, $labelRect, $fmt)
        }
        finally {
            $textBrush.Dispose()
            $fmt.Dispose()
        }
    })

    $toggle.Add_Click({
        param($sender, $eventArgs)
        $state = $sender.Tag
        $state.Checked = -not $state.Checked
        $sender.Invalidate()
        if ($null -ne $state.OnToggle) {
            & $state.OnToggle $state.Checked
        }
    })

    $toggle.Width = 200
    return $toggle
}

# 统一标题栏：左侧金色竖条装饰 + 标题 + 副标题，底部细分隔线（槲寄生森林木调风格）
function New-HeaderBar {
    param(
        [string]$Title,
        [string]$Subtitle = "",
        [int]$Height = 76,
        [System.Windows.Forms.Form]$Owner = $null
    )

    $header = [System.Windows.Forms.Panel]::new()
    $header.Dock = [System.Windows.Forms.DockStyle]::Top
    $header.Height = $Height
    $header.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $header.Add_Paint({
        param($sender, $eventArgs)
        $g = $eventArgs.Graphics
        $accentPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(199, 167, 107), 3)
        $borderPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(51, 73, 61), 1)
        try {
            $g.DrawLine($accentPen, 24, 16, 24, $sender.Height - 18)
            $g.DrawLine($borderPen, 0, $sender.Height - 1, $sender.Width, $sender.Height - 1)
        }
        finally {
            $accentPen.Dispose()
            $borderPen.Dispose()
        }
    })

    $titleLabel = [System.Windows.Forms.Label]::new()
    $titleLabel.Text = $Title
    $titleLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 15, [System.Drawing.FontStyle]::Bold)
    $titleLabel.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $titleLabel.AutoSize = $true
    $titleLabel.Location = [System.Drawing.Point]::new(40, 14)
    $header.Controls.Add($titleLabel)

    if (-not [string]::IsNullOrWhiteSpace($Subtitle)) {
        $subtitleLabel = [System.Windows.Forms.Label]::new()
        $subtitleLabel.Text = $Subtitle
        $subtitleLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
        $subtitleLabel.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139)
        $subtitleLabel.AutoSize = $false
        $subtitleLabel.AutoEllipsis = $true
        $subtitleLabel.Location = [System.Drawing.Point]::new(42, 46)
        $subtitleLabel.Size = [System.Drawing.Size]::new([Math]::Max(40, 420), 20)
        $subtitleLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left
        $header.Controls.Add($subtitleLabel)
        # 窗口变窄时给右上角窗口按钮让位，副标题自动省略，绝不与关闭按钮重叠。
        $fitSubtitle = {
            param($sender, $eventArgs)
            try {
                $label = $sender.Tag
                if ($null -ne $label -and -not $label.IsDisposed) {
                    $label.Width = [Math]::Max(40, $sender.ClientSize.Width - 42 - 96)
                }
            }
            catch {
                # 布局失败不影响主功能。
            }
        }
        $header.Tag = $subtitleLabel
        $header.Add_Resize($fitSubtitle)
        & $fitSubtitle $header $null
    }

    return $header
}

function Add-SlimScrollbar {
    # 隐藏原生白色滚动条，换成与主题一致的细条（可拖动/可滚轮）。
    param(
        [System.Windows.Forms.Control]$TextBox,
        [System.Windows.Forms.Control]$HostPanel,
        [int]$ThumbWidth = 5
    )

    if ($null -eq $TextBox -or $null -eq $HostPanel) {
        return
    }
    # 直接关掉控件自身的滚动条（比隐藏更彻底），滚动交给滚轮 + 自绘细条。
    try {
        if ($TextBox -is [System.Windows.Forms.RichTextBox]) {
            $TextBox.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::None
        }
        elseif ($TextBox -is [System.Windows.Forms.TextBox]) {
            $TextBox.ScrollBars = [System.Windows.Forms.ScrollBars]::None
        }
    }
    catch {
        # 少数控件不支持动态改滚动条，保持原样。
    }
    $bar = [System.Windows.Forms.Panel]::new()
    $bar.Dock = [System.Windows.Forms.DockStyle]::Right
    $bar.Width = 10
    $bar.BackColor = $HostPanel.BackColor

    $thumb = [System.Windows.Forms.Panel]::new()
    $thumb.Size = [System.Drawing.Size]::new($ThumbWidth, 36)
    $thumb.BackColor = [System.Drawing.Color]::FromArgb(96, 116, 102)
    $thumb.Cursor = [System.Windows.Forms.Cursors]::Hand
    Set-RoundedRegion -Control $thumb -Radius 3
    $thumb.Add_Resize({ param($sender, $eventArgs) Set-RoundedRegion -Control $sender -Radius 3 })
    $bar.Controls.Add($thumb)

    $box = $TextBox
    $track = $bar
    $handle = $thumb

    $refresh = {
        try {
            if ($box.IsDisposed -or $track.IsDisposed) {
                return
            }
            $hwnd = $box.Handle
            $lines = $box.GetLineFromCharIndex([Math]::Max(0, $box.TextLength - 1)) + 1
            $first = [int][Hujisheng.WindowDrag]::SendMessage($hwnd, 0xCE, 0, 0)
            $probe = [System.Drawing.Point]::new(2, [Math]::Max(1, $box.ClientSize.Height - 3))
            $lastVisible = $box.GetLineFromCharIndex($box.GetCharIndexFromPosition($probe))
            $visible = [Math]::Max(1, $lastVisible - $first + 1)
            if ($lines -le $visible) {
                $track.Visible = $false
                return
            }
            $track.Visible = $true
            $thumbHeight = [Math]::Max(24, [int]($track.ClientSize.Height * $visible / $lines))
            $handle.Height = [Math]::Min($track.ClientSize.Height, $thumbHeight)
            $maxTop = [Math]::Max(0, $track.ClientSize.Height - $handle.Height)
            $ratio = $first / [double]([Math]::Max(1, $lines - $visible))
            $handle.Top = [Math]::Max(0, [Math]::Min($maxTop, [int]([Math]::Round($ratio * $maxTop))))
        }
        catch {
            # 控件销毁过程中忽略刷新错误。
        }
    }.GetNewClosure()

    $onDown = {
        param($sender, $eventArgs)
        if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            $sender.Tag = [pscustomobject]@{ Offset = $eventArgs.Y }
            $sender.Capture = $true
        }
    }.GetNewClosure()

    $onMove = {
        param($sender, $eventArgs)
        if (-not $sender.Capture) {
            return
        }
        try {
            $hwnd = $box.Handle
            $lines = $box.GetLineFromCharIndex([Math]::Max(0, $box.TextLength - 1)) + 1
            $first = [int][Hujisheng.WindowDrag]::SendMessage($hwnd, 0xCE, 0, 0)
            $probe = [System.Drawing.Point]::new(2, [Math]::Max(1, $box.ClientSize.Height - 3))
            $lastVisible = $box.GetLineFromCharIndex($box.GetCharIndexFromPosition($probe))
            $visible = [Math]::Max(1, $lastVisible - $first + 1)
            if ($lines -le $visible) {
                return
            }
            $maxTop = [Math]::Max(1, $track.ClientSize.Height - $sender.Height)
            $offset = if ($null -ne $sender.Tag) { [int]$sender.Tag.Offset } else { 0 }
            $targetTop = [Math]::Max(0, [Math]::Min($maxTop, $eventArgs.Y + $sender.Top - $offset))
            $targetFirst = [int]([Math]::Round(($targetTop / [double]$maxTop) * ($lines - $visible)))
            [Hujisheng.WindowDrag]::SendMessage($hwnd, 0xB6, 0, ($targetFirst - $first)) | Out-Null
            & $refresh
        }
        catch {
            # 拖动失败保持原位置。
        }
    }.GetNewClosure()

    $onUp = {
        param($sender, $eventArgs)
        $sender.Capture = $false
    }.GetNewClosure()

    $thumb.Add_MouseDown($onDown)
    $thumb.Add_MouseMove($onMove)
    $thumb.Add_MouseUp($onUp)

    $TextBox.Add_TextChanged($refresh)
    if ($TextBox -is [System.Windows.Forms.RichTextBox]) {
        $TextBox.Add_VScroll($refresh)
    }
    $TextBox.Add_MouseWheel($refresh)
    $TextBox.Add_Resize($refresh)
    $bar.Add_Resize($refresh)
    $TextBox.Add_HandleCreated({
        param($sender, $eventArgs)
        try {
            [Hujisheng.WindowDrag]::HideVerticalBar($sender.Handle)
        }
        catch {
            # 旧系统不支持时保留原生滚动条。
        }
    }.GetNewClosure())

    $timer = [System.Windows.Forms.Timer]::new()
    $timer.Interval = 180
    $timer.Add_Tick({
        param($sender, $eventArgs)
        if ($box.IsDisposed -or $track.IsDisposed) {
            $sender.Stop()
            $sender.Dispose()
            return
        }
        & $refresh
    }.GetNewClosure())
    $timer.Start()

    $HostPanel.Controls.Add($bar)
}

function New-ModernTextBox {
    param(
        [string]$Text = "",
        [bool]$Multiline = $false,
        [string]$Placeholder = "",
        [int]$Height = 38,
        [bool]$ReadOnly = $false
    )

    # 圆角描边输入框：默认暗绿细边，聚焦时切换为雾金描边（focus ring），
    # 消除 WinForms 原生 FixedSingle 白边黑框的突兀感。
    $container = [System.Windows.Forms.Panel]::new()
    $container.Height = $Height
    $container.BackColor = [System.Drawing.Color]::FromArgb(38, 56, 48)
    $container.Tag = [pscustomobject]@{ Focused = $false; ReadOnly = $ReadOnly }

    $box = [System.Windows.Forms.TextBox]::new()
    $box.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $box.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.75)
    $box.ReadOnly = $ReadOnly
    $box.BackColor = [System.Drawing.Color]::FromArgb(38, 56, 48)
    $box.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $box.Dock = [System.Windows.Forms.DockStyle]::Fill
    $innerPanel = [System.Windows.Forms.Panel]::new()
    $innerPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $innerPanel.BackColor = [System.Drawing.Color]::FromArgb(38, 56, 48)
    $innerPanel.Padding = [System.Windows.Forms.Padding]::new(11, 7, 11, 6)
    $box.Multiline = $Multiline
    Enable-DarkScrollbar -Control $box
    if ($Multiline) {
        $box.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $box.AcceptsReturn = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($Placeholder)) {
        $box.Tag = [pscustomobject]@{ Placeholder = $Placeholder; ShowingPlaceholder = $true }
        $box.Text = $Placeholder
        $box.ForeColor = [System.Drawing.Color]::FromArgb(140, 152, 134)
        $box.Add_MouseDown({
            param($sender, $eventArgs)
            if ($sender.Tag.ShowingPlaceholder) {
                $sender.Text = ""
                $sender.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
                $sender.Tag.ShowingPlaceholder = $false
            }
            $sender.Parent.Parent.Invalidate()
        })
        $box.Add_KeyDown({
            param($sender, $eventArgs)
            if ($sender.Tag.ShowingPlaceholder -and
                $eventArgs.KeyCode -notin @(
                    [System.Windows.Forms.Keys]::ShiftKey,
                    [System.Windows.Forms.Keys]::ControlKey,
                    [System.Windows.Forms.Keys]::Menu,
                    [System.Windows.Forms.Keys]::Enter,
                    [System.Windows.Forms.Keys]::Escape
                )) {
                $sender.Text = ""
                $sender.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
                $sender.Tag.ShowingPlaceholder = $false
            }
        })
        $box.Add_Enter({
            param($sender, $eventArgs)
            $sender.Parent.Parent.Invalidate()
        })
        $box.Add_Leave({
            param($sender, $eventArgs)
            if ([string]::IsNullOrWhiteSpace($sender.Text)) {
                $sender.Tag.ShowingPlaceholder = $true
                $sender.Text = $sender.Tag.Placeholder
                $sender.ForeColor = [System.Drawing.Color]::FromArgb(140, 152, 134)
            }
            $sender.Parent.Parent.Invalidate()
        })
    }
    else {
        $box.Text = $Text
    }
    $innerPanel.Controls.Add($box)
    if ($Multiline) {
        $innerPanel.Padding = [System.Windows.Forms.Padding]::new(11, 7, 4, 6)
        Add-SlimScrollbar -TextBox $box -HostPanel $innerPanel
    }
    # 聚焦时不要整段选中（占位符会被蓝色高亮，观感很差）。
    $box.Add_GotFocus({
        param($sender, $eventArgs)
        try {
            $sender.SelectionLength = 0
        }
        catch {
            # 某些控件不支持选区，忽略即可。
        }
    })
    $container.Controls.Add($innerPanel)

    # 聚焦状态 → 容器重绘金色描边
    $box.Add_GotFocus({
        param($sender, $eventArgs)
        $sender.Parent.Parent.Tag.Focused = $true
        $sender.Parent.Parent.Invalidate()
    })
    $box.Add_LostFocus({
        param($sender, $eventArgs)
        $sender.Parent.Parent.Tag.Focused = $false
        $sender.Parent.Parent.Invalidate()
    })
    if (-not $ReadOnly) {
        $container.Add_Click({
            param($sender, $eventArgs)
            [void]$sender.Controls[0].Controls[0].Focus()
        })
    }
    # 描边绘制：2px 内缩留出抗锯齿余量；聚焦金色、只读虚化、常规暗绿。
    $container.Add_Paint({
        param($sender, $eventArgs)
        $state = $sender.Tag
        $g = $eventArgs.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
        $r = 10
        $d = $r * 2
        $w = $sender.Width
        $h = $sender.Height
        try {
            $path.AddArc(1, 1, $d, $d, 180, 90)
            $path.AddArc($w - $d - 2, 1, $d, $d, 270, 90)
            $path.AddArc($w - $d - 2, $h - $d - 2, $d, $d, 0, 90)
            $path.AddArc(1, $h - $d - 2, $d, $d, 90, 90)
            $path.CloseFigure()
            if ($state.Focused) {
                $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(199, 167, 107), 1.6)
            }
            elseif ($state.ReadOnly) {
                $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(43, 61, 51), 1)
            }
            else {
                $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(56, 78, 66), 1)
            }
            try {
                $g.DrawPath($pen, $path)
            }
            finally {
                $pen.Dispose()
            }
        }
        finally {
            $path.Dispose()
        }
    })
    $container.Add_SizeChanged({
        param($sender, $eventArgs)
        Set-RoundedRegion -Control $sender -Radius 10
    })
    Set-RoundedRegion -Control $container -Radius 10
    return [pscustomobject]@{
        Container = $container
        TextBox = $box
    }
}

function Get-TextInputValue {
    param([System.Windows.Forms.TextBox]$TextBox)
    if ($null -eq $TextBox) {
        return ""
    }
    if ($null -ne $TextBox.Tag -and $TextBox.Tag.ShowingPlaceholder) {
        return ""
    }
    return $TextBox.Text.Trim()
}

# ---------- 统一设计系统组件（槲寄生 · 森林木调） ----------

# 按钮工厂：统一尺寸/字体/风格，可选 Primary(雾金) / Secondary(暗绿) / Ghost(幽灵) / Danger(赤陶)
function New-ThemeButton {
    param(
        [string]$Text,
        [string]$Kind = "Secondary",
        [int]$Width = 104,
        [int]$Height = 38
    )
    $button = [System.Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.Size = [System.Drawing.Size]::new($Width, $Height)
    Set-ButtonStyle -Button $button -Kind $Kind
    return $button
}

# 表单小标签：置于输入框上方，柔和灰绿色
function New-FieldLabel {
    param([string]$Text)
    $label = [System.Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.AutoSize = $true
    $label.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $label.ForeColor = $script:Theme.TextDim
    return $label
}

# 圆角卡片容器：暗绿面板 + 细描边，用于包裹列表/内容区
function New-Card {
    param([int]$Radius = 14)
    $card = [System.Windows.Forms.Panel]::new()
    $card.BackColor = $script:Theme.Surface
    $card.Padding = [System.Windows.Forms.Padding]::new(1)
    $card.Add_Paint({
        param($sender, $eventArgs)
        $g = $eventArgs.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
        $r = 13
        $d = $r * 2
        try {
            $path.AddArc(0, 0, $d, $d, 180, 90)
            $path.AddArc($sender.Width - $d - 1, 0, $d, $d, 270, 90)
            $path.AddArc($sender.Width - $d - 1, $sender.Height - $d - 1, $d, $d, 0, 90)
            $path.AddArc(0, $sender.Height - $d - 1, $d, $d, 90, 90)
            $path.CloseFigure()
            $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(43, 61, 51), 1)
            try {
                $g.DrawPath($pen, $path)
            }
            finally {
                $pen.Dispose()
            }
        }
        finally {
            $path.Dispose()
        }
    })
    $card.Add_SizeChanged({
        param($sender, $eventArgs)
        Set-RoundedRegion -Control $sender -Radius $Radius
    })
    Set-RoundedRegion -Control $card -Radius $Radius
    return $card
}

# 空态占位组件：居中手绘槲寄生小枝（叶+浆果）+ 标题 + 副文案
function New-EmptyState {
    param(
        [string]$Title = "这里空空如也",
        [string]$Subtitle = ""
    )
    $panel = [System.Windows.Forms.Panel]::new()
    $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $panel.BackColor = $script:Theme.Surface
    $panel.Tag = [pscustomobject]@{ Title = $Title; Subtitle = $Subtitle }
    # 尺寸变化时重绘：插画/文案按当前 Width/Height 居中计算，拉伸窗口后仍保持居中
    $panel.Add_Resize({
        param($sender, $eventArgs)
        $sender.Invalidate()
    })
    $panel.Add_Paint({
        param($sender, $eventArgs)
        $meta = $sender.Tag
        $g = $eventArgs.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        $cx = [int]($sender.Width / 2)
        $cy = [int]($sender.Height / 2) - 26
        try {
            # 茎：一条柔和的曲线
            $stemPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(84, 124, 96), 2.4)
            $stemPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
            try {
                [System.Drawing.PointF[]]$pts = @(
                    [System.Drawing.PointF]::new($cx - 34, $cy + 16),
                    [System.Drawing.PointF]::new($cx - 10, $cy + 3),
                    [System.Drawing.PointF]::new($cx + 12, $cy + 5),
                    [System.Drawing.PointF]::new($cx + 32, $cy - 6)
                )
                $g.DrawCurve($stemPen, $pts, [single]0.55)
            }
            finally {
                $stemPen.Dispose()
            }
            # 叶子：旋转椭圆，三片错落
            foreach ($leaf in @(
                @{ X = $cx - 24; Y = $cy + 7; Angle = -32 },
                @{ X = $cx + 4; Y = $cy - 1; Angle = -10 },
                @{ X = $cx + 24; Y = $cy + 4; Angle = 26 }
            )) {
                $g.ResetTransform()
                $g.TranslateTransform($leaf.X, $leaf.Y)
                $g.RotateTransform($leaf.Angle)
                $brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(96, 142, 108))
                $outline = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(64, 104, 80), 1.2)
                try {
                    $g.FillEllipse($brush, -19, -8, 38, 16)
                    $g.DrawEllipse($outline, -19, -8, 38, 16)
                }
                finally {
                    $brush.Dispose()
                    $outline.Dispose()
                }
            }
            $g.ResetTransform()
            # 浆果：三颗雾金小果
            foreach ($berry in @(
                @{ X = $cx - 3; Y = $cy - 13; R = 5.5 },
                @{ X = $cx + 8; Y = $cy - 18; R = 4.5 },
                @{ X = $cx + 15; Y = $cy - 9; R = 5 }
            )) {
                $brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(214, 178, 116))
                $outline = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(150, 120, 70), 1)
                try {
                    $g.FillEllipse($brush, $berry.X - $berry.R, $berry.Y - $berry.R, $berry.R * 2, $berry.R * 2)
                    $g.DrawEllipse($outline, $berry.X - $berry.R, $berry.Y - $berry.R, $berry.R * 2, $berry.R * 2)
                }
                finally {
                    $brush.Dispose()
                    $outline.Dispose()
                }
            }
            # 标题
            $titleFont = [System.Drawing.Font]::new("Microsoft YaHei UI", 11.5, [System.Drawing.FontStyle]::Bold)
            $titleBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(167, 158, 139))
            $fmt = [System.Drawing.StringFormat]::new()
            $fmt.Alignment = [System.Drawing.StringAlignment]::Center
            $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
            try {
                $titleRect = [System.Drawing.RectangleF]::new(40, $cy + 42, $sender.Width - 80, 30)
                $g.DrawString($meta.Title, $titleFont, $titleBrush, $titleRect, $fmt)
                if (-not [string]::IsNullOrWhiteSpace($meta.Subtitle)) {
                    $subFont = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
                    $subBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(129, 138, 121))
                    try {
                        $subRect = [System.Drawing.RectangleF]::new(40, $cy + 72, $sender.Width - 80, 40)
                        $g.DrawString($meta.Subtitle, $subFont, $subBrush, $subRect, $fmt)
                    }
                    finally {
                        $subFont.Dispose()
                        $subBrush.Dispose()
                    }
                }
            }
            finally {
                $titleFont.Dispose()
                $titleBrush.Dispose()
                $fmt.Dispose()
            }
        }
        finally {
            $g.ResetTransform()
        }
    })
    return $panel
}

# 对话框脚手架：统一窗口尺寸/底色/标题栏/内容区/底部按钮栏（按钮右对齐横排）
function New-FormScaffold {
    param(
        [string]$Title,
        [string]$Subtitle = "",
        [int]$Width = 560,
        [int]$Height = 420,
        [int]$HeaderHeight = 66,
        [int]$FooterHeight = 78
    )
    $form = [System.Windows.Forms.Form]::new()
    $form.Text = $Title
    $form.ClientSize = [System.Drawing.Size]::new($Width, $Height)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $form.BackColor = $script:Theme.Bg

    $header = New-HeaderBar -Title $Title -Subtitle $Subtitle -Height $HeaderHeight

    # 内容宿主负责留白（Padding 只对停靠子控件生效），内层 content 供绝对定位控件使用。
    $contentHost = [System.Windows.Forms.Panel]::new()
    $contentHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $contentHost.Padding = [System.Windows.Forms.Padding]::new(26, 18, 26, 10)
    $contentHost.BackColor = $script:Theme.Bg

    $content = [System.Windows.Forms.Panel]::new()
    $content.Dock = [System.Windows.Forms.DockStyle]::Fill
    $content.BackColor = $script:Theme.Bg
    $contentHost.Controls.Add($content)

    $footer = [System.Windows.Forms.FlowLayoutPanel]::new()
    $footer.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $footer.Height = $FooterHeight
    $footer.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
    $footer.WrapContents = $false
    $footer.Padding = [System.Windows.Forms.Padding]::new(0, 20, 26, 0)
    $footer.BackColor = $script:Theme.Bg
    $footer.Add_Paint({
        param($sender, $eventArgs)
        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(43, 61, 51), 1)
        try {
            $eventArgs.Graphics.DrawLine($pen, 0, 0, $sender.Width, 0)
        }
        finally {
            $pen.Dispose()
        }
    })

    # Dock 布局：Fill 最先加入，Bottom 次之，Top 最后（WinForms 逆序停靠）。
    $form.Controls.Add($contentHost)
    $form.Controls.Add($footer)
    $form.Controls.Add($header)
    Enable-AppWindow -Form $form -Header $header -Radius 18
    return [pscustomobject]@{
        Form = $form
        Content = $content
        Footer = $footer
        Header = $header
    }
}

function Get-OverlayScale {
    if ($null -eq $script:Form -or $script:DefaultWidth -le 0) {
        return 1.0
    }
    return [Math]::Max(
        0.8,
        [Math]::Min(1.4, [double]$script:Form.Width / [double]$script:DefaultWidth)
    )
}

function Resize-QuickInputForPet {
    if ($null -eq $script:QuickInputForm -or $script:QuickInputForm.IsDisposed) {
        return
    }
    $scale = Get-OverlayScale
    $width = [int][Math]::Round(330 * $scale)
    $height = [int][Math]::Round(48 * $scale)
    $script:QuickInputForm.ClientSize = [System.Drawing.Size]::new($width, $height)
    $panel = $script:QuickInputForm.Controls[0]
    $panel.Padding = [System.Windows.Forms.Padding]::new(5, 5, 5, 5)
    $inputContainer = $panel.Controls[0]
    $inputContainer.Location = [System.Drawing.Point]::new(5, 5)
    $inputContainer.Size = [System.Drawing.Size]::new($width - 10, $height - 10)
    Enable-SystemRounding -Form $script:QuickInputForm -Radius 14
    Set-RoundedRegion -Control $inputContainer -Radius ([int][Math]::Round(9 * $scale))
}

function Resize-OverlayForPetSize {
    Resize-QuickInputForPet
    if ($null -ne $script:SpeechBubbleForm -and
        -not $script:SpeechBubbleForm.IsDisposed -and
        $script:SpeechBubbleForm.Visible) {
        $measurement = if (-not [string]::IsNullOrWhiteSpace($script:SpeechBubbleFullText)) {
            $script:SpeechBubbleFullText
        }
        else {
            "..."
        }
        Set-SpeechBubbleSize -MeasurementText $measurement
    }
    Update-OverlayPositions
}

function Save-ControlScreenshot {
    param(
        [System.Windows.Forms.Control]$Control,
        [string]$Path
    )

    if ($null -eq $Control -or $Control.Width -lt 1 -or $Control.Height -lt 1) {
        return
    }
    $directory = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($directory)) {
        [System.IO.Directory]::CreateDirectory($directory) | Out-Null
    }
    $bitmap = [System.Drawing.Bitmap]::new($Control.Width, $Control.Height)
    try {
        # 可见的顶层窗口优先用屏幕拷贝：DrawToBitmap(WM_PRINT) 对 OwnerDraw TabControl 等会退回原生渲染，结果失真。
        $asForm = $Control -as [System.Windows.Forms.Form]
        if ($null -ne $asForm -and $asForm.Visible -and -not $asForm.IsDisposed) {
            try {
                # DPI 缩放屏上，DPI 感知进程的虚拟化坐标会让 CopyFromScreen 截偏；
                # 通过 P/Invoke 临时把当前线程切到 Per-Monitor V2，用物理像素矩形截屏。
                if (-not ("HujishengSmoke.NativeCapture" -as [type])) {
                    Add-Type -ReferencedAssemblies @("System.Drawing", "System.Windows.Forms") -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

namespace HujishengSmoke
{
    public static class NativeCapture
    {
        [DllImport("user32.dll")]
        static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);

        [DllImport("user32.dll")]
        static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

        [StructLayout(LayoutKind.Sequential)]
        private struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

        public static bool Capture(IntPtr hwnd, string path)
        {
            IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
            try
            {
                RECT r;
                if (!GetWindowRect(hwnd, out r)) { return false; }
                int w = r.Right - r.Left;
                int h = r.Bottom - r.Top;
                if (w < 1 || h < 1) { return false; }
                using (Bitmap bmp = new Bitmap(w, h))
                {
                    using (Graphics g = Graphics.FromImage(bmp))
                    {
                        g.CopyFromScreen(r.Left, r.Top, 0, 0, new Size(w, h));
                    }
                    bmp.Save(path, ImageFormat.Png);
                }
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                SetThreadDpiAwarenessContext(old);
            }
        }
    }
}
'@ | Out-Null
                }
                if ([HujishengSmoke.NativeCapture]::Capture($asForm.Handle, $Path)) {
                    return
                }
            }
            catch {
                # 物理坐标捕获失败（如类型编译失败），退回逻辑坐标屏幕拷贝。
            }
            try {
                $topLeft = $asForm.PointToScreen([System.Drawing.Point]::Empty)
                $screenBounds = [System.Drawing.Rectangle]::new($topLeft.X, $topLeft.Y, $Control.Width, $Control.Height)
                $screenBmp = [System.Drawing.Bitmap]::new($Control.Width, $Control.Height)
                try {
                    $g = [System.Drawing.Graphics]::FromImage($screenBmp)
                    try {
                        $g.CopyFromScreen($screenBounds.X, $screenBounds.Y, 0, 0, $screenBmp.Size)
                    }
                    finally {
                        $g.Dispose()
                    }
                    $screenBmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
                    return
                }
                finally {
                    $screenBmp.Dispose()
                }
            }
            catch {
                # 屏幕拷贝失败（例如窗口被遮挡导致 GDI 错误）时退回 DrawToBitmap。
            }
        }
        $Control.DrawToBitmap($bitmap, [System.Drawing.Rectangle]::new(0, 0, $Control.Width, $Control.Height))
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
    }
}

function Get-CaptureVariantPath {
    param(
        [string]$BasePath,
        [string]$Suffix
    )
    if ([string]::IsNullOrWhiteSpace($BasePath)) {
        return ""
    }
    $directory = Split-Path -Parent $BasePath
    $name = [System.IO.Path]::GetFileNameWithoutExtension($BasePath)
    $extension = [System.IO.Path]::GetExtension($BasePath)
    if ([string]::IsNullOrWhiteSpace($extension)) {
        $extension = ".png"
    }
    return Join-Path $directory "$name-$Suffix$extension"
}

# ===== 设置：可自定义档案字段的编辑页 =====
function Get-PetCopyFields {
    return @(
        @{ Kind = "section"; Label = "身份" }
        @{ Path = "name"; Label = "桌宠名字"; Hint = "替换文案里的 {name}" }
        @{ Path = "appTitle"; Label = "应用标题"; Hint = "托盘提示、弹窗标题" }
        @{ Path = "versionLabel"; Label = "版本标签" }
        @{ Kind = "section"; Label = "提示词" }
        @{ Path = "prompts.translateToZh"; Label = "翻译提示词（→ 中文）"; Kind = "multiline"; Height = 58 }
        @{ Path = "prompts.translateToEn"; Label = "翻译提示词（→ 外语原文）"; Kind = "multiline"; Height = 58 }
        @{ Path = "prompts.reminderWording"; Label = "提醒措辞提示词"; Kind = "multiline"; Height = 92; Hint = "留空 = 提醒到点只显示提醒原文、不调用 AI 改写；{name} 会替换为桌宠名" }
        @{ Kind = "section"; Label = "回应（指令 / 提醒 / 倒计时；留空 = 不作回应）" }
        @{ Path = "replies.reminderConfirmed"; Label = "提醒确认（中文）"; Hint = "{time} {label}" }
        @{ Path = "replies.reminderConfirmedEn"; Label = "提醒确认（外语）"; Hint = "{time} / {time24}" }
        @{ Path = "replies.reminderNoLabel"; Label = "提醒缺内容（中文）" }
        @{ Path = "replies.reminderNoLabelEn"; Label = "提醒缺内容（外语）" }
        @{ Path = "replies.reminderBubblePending"; Label = "提醒气泡-语音生成中"; Hint = "{time} {label}" }
        @{ Path = "replies.reminderBubble"; Label = "提醒气泡-静音"; Hint = "{time} {label}" }
        @{ Path = "replies.countdownDialogStarted"; Label = "倒计时确认-无备注"; Hint = "{minutes}" }
        @{ Path = "replies.countdownDialogStartedLabeled"; Label = "倒计时确认-有备注"; Hint = "{label} {minutes}" }
        @{ Path = "replies.countdownCommandStarted"; Label = "指令倒计时确认（中文）"; Hint = "{label} {minutes}" }
        @{ Path = "replies.countdownCommandStartedEn"; Label = "指令倒计时确认（外语）"; Hint = "{label} {minutes}" }
        @{ Path = "replies.commandNotUnderstood"; Label = "指令没听懂（中文）" }
        @{ Path = "replies.commandNotUnderstoodEn"; Label = "指令没听懂（外语）" }
        @{ Path = "replies.busy"; Label = "上一条还在回应" }
        @{ Path = "replies.connectFailed"; Label = "连接失败提示"; Hint = "{message}" }
        @{ Path = "replies.voiceNotReady"; Label = "语音未就绪提示" }
        @{ Path = "replies.farewellFallback"; Label = "关机告别（无语音库时）" }
        @{ Path = "replies.countdownDoneZh"; Label = "倒计时到点（中文）" }
        @{ Path = "replies.countdownDoneEn"; Label = "倒计时到点（外语）" }
        @{ Kind = "section"; Label = "界面文案（可用 {name}）" }
        @{ Path = "ui.settingsSubtitle"; Label = "设置窗副标题" }
        @{ Path = "ui.personaLabel"; Label = "角色设定标签" }
        @{ Path = "ui.personaHint"; Label = "角色设定提示" }
        @{ Path = "ui.voiceLibraryTitle"; Label = "语音库窗口标题" }
        @{ Path = "ui.voiceLibrarySubtitle"; Label = "语音库副标题" }
        @{ Path = "ui.chatTitle"; Label = "对话窗标题" }
        @{ Path = "ui.chatSubtitle"; Label = "对话窗副标题" }
        @{ Path = "ui.chatPlaceholder"; Label = "聊天输入占位符" }
        @{ Path = "ui.quickPlaceholder"; Label = "快捷输入占位符" }
        @{ Path = "ui.speakerSelf"; Label = "聊天窗-用户称呼" }
        @{ Path = "ui.speakerZh"; Label = "聊天窗-中文说话人" }
        @{ Path = "ui.speakerEn"; Label = "聊天窗-原文说话人" }
        @{ Path = "ui.chatCleared"; Label = "清空记忆提示" }
        @{ Path = "ui.todoEmptyTitle"; Label = "待办空态标题" }
        @{ Path = "ui.todoEmptySubtitle"; Label = "待办空态副标题" }
        @{ Path = "ui.reminderDialogSubtitle"; Label = "添加提醒副标题" }
        @{ Path = "ui.reminderDialogHint"; Label = "添加提醒底部提示" }
        @{ Path = "ui.countdownDialogSubtitle"; Label = "倒计时窗副标题" }
        @{ Path = "ui.countdownCaption"; Label = "倒计时状态窗字幕" }
        @{ Path = "ui.reminderManagerSubtitle"; Label = "提醒列表副标题" }
        @{ Path = "ui.reminderEmptyTitle"; Label = "提醒空态标题" }
        @{ Path = "ui.reminderEmptySubtitle"; Label = "提醒空态副标题" }
    )
}

function Get-PetBehaviorFields {
    return @(
        @{ Kind = "section"; Label = "时间节奏" }
        @{ Path = "behavior.greetingDelayMs"; Label = "启动问候延迟（毫秒）"; Kind = "number" }
        @{ Path = "behavior.bubbleDurationMs"; Label = "气泡停留时长（毫秒）"; Kind = "number" }
        @{ Path = "behavior.autoWalkMinMinutes"; Label = "自动散步间隔-最短（分钟）"; Kind = "number" }
        @{ Path = "behavior.autoWalkMaxMinutes"; Label = "自动散步间隔-最长（分钟）"; Kind = "number" }
        @{ Path = "behavior.autoWalkDurationMinSeconds"; Label = "每次自动散步-最短（秒）"; Kind = "number" }
        @{ Path = "behavior.autoWalkDurationMaxSeconds"; Label = "每次自动散步-最长（秒）"; Kind = "number" }
        @{ Path = "behavior.reminderDefaultOffsetMinutes"; Label = "添加提醒默认延后（分钟）"; Kind = "number" }
        @{ Kind = "section"; Label = "窗口尺寸（重启后生效）" }
        @{ Path = "behavior.windowDefaultWidth"; Label = "默认宽度（像素）"; Kind = "number" }
        @{ Path = "behavior.windowDefaultHeight"; Label = "默认高度（像素）"; Kind = "number" }
        @{ Path = "behavior.windowMinWidth"; Label = "最小宽度（像素）"; Kind = "number" }
        @{ Path = "behavior.windowMaxWidth"; Label = "最大宽度（像素）"; Kind = "number" }
    )
}

function Get-PetLanguageFields {
    return @(
        @{ Kind = "section"; Label = "说话语言" }
        @{ Path = "language.mode"; Label = "说话方式"; Kind = "choice"; Options = @("说外语（外语原文 + 括号中文）", "只说中文"); Values = @("foreign", "zh"); Hint = "说外语：语音只读外语原文，气泡显示外语原文 + 括号里的中文翻译；说中文：只输出中文并直接朗读。" }
        @{ Path = "language.foreignName"; Label = "外语名称"; Hint = "例如：英文 / 日语（会写进内置的输出要求）" }
        @{ Path = "language.ttsCode"; Label = "语音语言代码"; Hint = "英文=en、日语=ja；留空则按外语名称自动判断" }
        @{ Path = "language.extraRequirement"; Label = "附加要求"; Kind = "multiline"; Height = 66; Hint = "追加到外语输出要求里，例如：只能使用平假名和片假名书写，不要出现汉字" }
        @{ Kind = "section"; Label = "内置输出格式（固定在程序里，改上面即可自动生效）" }
        @{ Kind = "static"; Text = "说外语：固定输出两行——第一行是外语原文（只把这一行送进语音合成；不含括号、不含中文）；第二行是用括号（）包住的中文翻译。`r`n只说中文：固定输出一段简体中文，不做双语、不加括号翻译，直接朗读中文。" }
    )
}

function New-ProfileFieldsPage {
    param([object[]]$Fields)

    $panel = [System.Windows.Forms.Panel]::new()
    $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $panel.AutoScroll = $true
    $panel.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $panel.Padding = [System.Windows.Forms.Padding]::new(16, 12, 8, 12)

    $containers = @()
    $y = 12
    foreach ($field in $Fields) {
        if ([string]$field.Kind -eq "section") {
            $section = [System.Windows.Forms.Label]::new()
            $section.Text = [string]$field.Label
            $section.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 10, [System.Drawing.FontStyle]::Bold)
            $section.ForeColor = [System.Drawing.Color]::FromArgb(199, 167, 107)
            $section.AutoSize = $true
            $section.Location = [System.Drawing.Point]::new(14, $y + 4)
            $panel.Controls.Add($section)
            $y += 34
            continue
        }
        $kind = if ($field.ContainsKey("Kind") -and -not [string]::IsNullOrWhiteSpace([string]$field.Kind)) { [string]$field.Kind } else { "text" }
        if ($kind -eq "static") {
            $note = [System.Windows.Forms.Label]::new()
            $note.Text = [string]$field.Text
            $note.ForeColor = [System.Drawing.Color]::FromArgb(156, 148, 128)
            $note.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 8.5)
            $note.AutoSize = $false
            $note.Location = [System.Drawing.Point]::new(250, $y + 2)
            $note.Size = [System.Drawing.Size]::new(600, 46)
            $panel.Controls.Add($note)
            $containers += $note
            $y += 52
            continue
        }
        $label = [System.Windows.Forms.Label]::new()
        $label.Text = [string]$field.Label
        $label.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
        $label.AutoSize = $false
        $label.Location = [System.Drawing.Point]::new(14, $y + 6)
        $label.Size = [System.Drawing.Size]::new(228, 20)
        $panel.Controls.Add($label)

        $hasHint = $field.ContainsKey("Hint") -and -not [string]::IsNullOrWhiteSpace([string]$field.Hint)
        if ($hasHint) {
            $hint = [System.Windows.Forms.Label]::new()
            $hint.Text = [string]$field.Hint
            $hint.ForeColor = [System.Drawing.Color]::FromArgb(156, 148, 128)
            $hint.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 8)
            $hint.AutoSize = $false
            $hint.Location = [System.Drawing.Point]::new(14, $y + 26)
            $hint.Size = [System.Drawing.Size]::new(228, 30)
            $panel.Controls.Add($hint)
        }

        $value = [string](Get-PetProfileNode ([string]$field.Path))
        if ($kind -eq "choice") {
            $combo = [System.Windows.Forms.ComboBox]::new()
            $combo.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
            $combo.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
            $combo.BackColor = [System.Drawing.Color]::FromArgb(38, 56, 48)
            $combo.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
            $combo.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.75)
            $combo.Location = [System.Drawing.Point]::new(250, $y + 2)
            $combo.Size = [System.Drawing.Size]::new(600, 32)
            $options = @($field.Options)
            foreach ($option in $options) { [void]$combo.Items.Add([string]$option) }
            $values = @($field.Values)
            $selected = 0
            for ($index = 0; $index -lt $values.Count; $index++) {
                if ([string]$values[$index] -eq $value) { $selected = $index; break }
            }
            if ($combo.Items.Count -gt 0) { $combo.SelectedIndex = [Math]::Min($selected, $combo.Items.Count - 1) }
            $panel.Controls.Add($combo)
            $containers += $combo
            $script:ProfileFieldEditors[[string]$field.Path] = @{
                Kind = $kind
                Path = [string]$field.Path
                Label = [string]$field.Label
                Combo = $combo
                Values = $values
            }
            $rowHeight = if ($hasHint) { [Math]::Max(34, 56) } else { 34 }
            $y += $rowHeight + 14
            continue
        }

        $isMultiline = ($kind -eq "multiline")
        $boxHeight = if ($isMultiline -and $field.ContainsKey("Height")) { [int]$field.Height } else { 34 }
        $box = New-ModernTextBox -Text $value -Multiline $isMultiline -Height $boxHeight
        $box.Container.Location = [System.Drawing.Point]::new(250, $y)
        $box.Container.Size = [System.Drawing.Size]::new(600, $boxHeight)
        $panel.Controls.Add($box.Container)
        $containers += $box.Container
        $script:ProfileFieldEditors[[string]$field.Path] = @{
            Box = $box.TextBox
            Kind = $kind
            Path = [string]$field.Path
            Label = [string]$field.Label
        }
        $rowHeight = if ($hasHint) { [Math]::Max($boxHeight, 56) } else { $boxHeight }
        $y += $rowHeight + 14
    }
    $panel.AutoScrollMinSize = [System.Drawing.Size]::new(0, $y + 12)

    $fitWidth = {
        param($sender, $eventArgs)
        $width = [Math]::Max(220, $sender.ClientSize.Width - 250 - 8 - 22)
        foreach ($container in $containers) {
            if (-not $container.IsDisposed) {
                $container.Width = $width
            }
        }
    }.GetNewClosure()
    $panel.Add_Resize($fitWidth)
    return $panel
}

function Show-AiSettingsDialog {
    if ($null -ne $script:ActiveSettingsDialog -and -not $script:ActiveSettingsDialog.IsDisposed) {
        $script:ActiveSettingsDialog.Show()
        $script:ActiveSettingsDialog.BringToFront()
        $script:ActiveSettingsDialog.Activate()
        return
    }
    $config = Load-AiConfig
    $currentUrl = if (-not [string]::IsNullOrWhiteSpace([string]$config.apiUrl)) {
        [string]$config.apiUrl
    }
    elseif (-not [string]::IsNullOrWhiteSpace([string]$config.baseUrl)) {
        "$($config.baseUrl.TrimEnd('/'))/$(([string]$config.chatPath).TrimStart('/'))"
    }
    else {
        ""
    }

    $dialog = [System.Windows.Forms.Form]::new()
    $dialog.Text = "$($script:PetName)设置 $([string]$script:PetProfile['versionLabel'])"
    $dialog.ClientSize = [System.Drawing.Size]::new(1280, 1000)
    $dialog.MinimumSize = [System.Drawing.Size]::new(1120, 840)
    $dialog.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $dialog.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::Sizable
    $dialog.MaximizeBox = $true
    $dialog.MinimizeBox = $true
    $dialog.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $dialog.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)
    $script:ActiveSettingsDialog = $dialog

    $header = [System.Windows.Forms.Panel]::new()
    $header.Dock = [System.Windows.Forms.DockStyle]::Top
    $header.Height = 84
    $header.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $header.Add_Paint({
        param($sender, $eventArgs)
        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(51, 73, 61), 1)
        try {
            $eventArgs.Graphics.DrawLine($pen, 0, $sender.Height - 1, $sender.Width, $sender.Height - 1)
        }
        finally {
            $pen.Dispose()
        }
    })
    $title = [System.Windows.Forms.Label]::new()
    $title.Text = "$($script:PetName)设置 · $([string]$script:PetProfile['versionLabel'])"
    $title.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 16, [System.Drawing.FontStyle]::Bold)
    $title.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $title.AutoSize = $true
    $title.Location = [System.Drawing.Point]::new(28, 17)
    $subtitle = [System.Windows.Forms.Label]::new()
    $subtitle.Text = Get-PetText "ui.settingsSubtitle"
    $subtitle.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $subtitle.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139)
    $subtitle.AutoSize = $true
    $subtitle.Location = [System.Drawing.Point]::new(30, 54)
    $versionLabel = [System.Windows.Forms.Label]::new()
    $versionLabel.Text = [string]$script:PetProfile["versionLabel"]
    $versionLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9, [System.Drawing.FontStyle]::Bold)
    $versionLabel.ForeColor = [System.Drawing.Color]::FromArgb(199, 167, 107)
    $versionLabel.AutoSize = $true
    # 右上角版本号：Header 是 Dock=Top 面板，锚定快照会跑偏；用 Resize 显式右对齐。
    # 事件处理器不捕获函数局部变量，控件引用走 Tag 传递。
    $header.Tag = $versionLabel
    $header.Add_Resize({
        param($sender, $eventArgs)
        $v = $sender.Tag
        $v.Location = [System.Drawing.Point]::new($sender.ClientSize.Width - $v.Width - 68, 24)
    })
    $header.Controls.AddRange(@($title, $subtitle, $versionLabel))

    $contentHost = [System.Windows.Forms.Panel]::new()
    $contentHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $contentHost.Padding = [System.Windows.Forms.Padding]::new(28, 22, 28, 18)
    $contentHost.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)

    $card = [System.Windows.Forms.TableLayoutPanel]::new()
    $card.Dock = [System.Windows.Forms.DockStyle]::Fill
    $card.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $card.Padding = [System.Windows.Forms.Padding]::new(22, 18, 22, 14)
    $card.ColumnCount = 2
    $card.RowCount = 6
    $card.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Absolute, 170)) | Out-Null
    $card.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Absolute, 980)) | Out-Null
    $card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 58)) | Out-Null
    $card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 58)) | Out-Null
    $card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 58)) | Out-Null
    $card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 340)) | Out-Null
    $card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 44)) | Out-Null
    $card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 0)) | Out-Null
    $card.Add_SizeChanged({
        param($sender, $eventArgs)
        if ($sender.ColumnStyles.Count -lt 2) {
            return
        }
        # 输入列 = 卡片可用宽度 - 标签列(170)。不能 Math.Max(980,…)：
        # 窗口缩到 1120 时会把输入框顶出卡片右缘（贴边裁切的根因）。
        $inputWidth = [Math]::Max(320, $sender.ClientSize.Width - $sender.Padding.Horizontal - 170 - 8)
        if ([Math]::Abs($sender.ColumnStyles[1].Width - $inputWidth) -gt 1) {
            $sender.ColumnStyles[1].SizeType = [System.Windows.Forms.SizeType]::Absolute
            $sender.ColumnStyles[1].Width = $inputWidth
            $sender.PerformLayout()
        }
    })
    # 卡片圆角包裹，消除直角面板的生硬感
    $cardWrapper = New-Card -Radius 14
    $cardWrapper.Dock = [System.Windows.Forms.DockStyle]::Fill
    $cardWrapper.Controls.Add($card)

    $urlLabel = New-Label "API 地址（必填）"
    $urlLabel.AutoSize = $false
    $urlLabel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $urlLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $urlResult = New-ModernTextBox -Text $currentUrl -Height 38
    $urlBox = $urlResult.TextBox
    $urlResult.Container.Dock = [System.Windows.Forms.DockStyle]::Fill
    $urlResult.Container.Margin = [System.Windows.Forms.Padding]::new(0, 9, 0, 9)
    $card.Controls.Add($urlLabel, 0, 0)
    $card.Controls.Add($urlResult.Container, 1, 0)

    $keyLabel = New-Label "API Key（可选）"
    $keyLabel.AutoSize = $false
    $keyLabel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $keyLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $keyResult = New-ModernTextBox -Text (Get-ApiKey) -Height 38
    $keyBox = $keyResult.TextBox
    $keyBox.UseSystemPasswordChar = $true
    $keyResult.Container.Dock = [System.Windows.Forms.DockStyle]::Fill
    $keyResult.Container.Margin = [System.Windows.Forms.Padding]::new(0, 9, 0, 9)
    $card.Controls.Add($keyLabel, 0, 1)
    $card.Controls.Add($keyResult.Container, 1, 1)

    $modelLabel = New-Label "模型名称（可选）"
    $modelLabel.AutoSize = $false
    $modelLabel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $modelLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $modelResult = New-ModernTextBox -Text ([string]$config.model) -Height 38
    $modelBox = $modelResult.TextBox
    $modelResult.Container.Dock = [System.Windows.Forms.DockStyle]::Fill
    $modelResult.Container.Margin = [System.Windows.Forms.Padding]::new(0, 9, 0, 9)
    $card.Controls.Add($modelLabel, 0, 2)
    $card.Controls.Add($modelResult.Container, 1, 2)

    $personaLabel = New-Label (Get-PetText "ui.personaLabel")
    $personaLabel.AutoSize = $false
    $personaLabel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $personaLabel.TextAlign = [System.Drawing.ContentAlignment]::TopLeft
    $personaResult = New-ModernTextBox -Text ([string]$config.personaPrompt) -Multiline $true -Height 104
    $personaBox = $personaResult.TextBox
    $personaResult.Container.Dock = [System.Windows.Forms.DockStyle]::Fill
    $personaResult.Container.Margin = [System.Windows.Forms.Padding]::new(0, 8, 0, 8)
    $card.Controls.Add($personaLabel, 0, 3)
    $card.Controls.Add($personaResult.Container, 1, 3)

    $hintLabel = New-Label (Get-PetText "ui.personaHint")
    $hintLabel.AutoSize = $false
    $hintLabel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $hintLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $hintLabel.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139)
    $card.Controls.Add($hintLabel, 0, 4)
    $card.SetColumnSpan($hintLabel, 2)

    # ----- 多页导航：AI 与角色 / 回应与文案 / 行为参数 -----
    $contentHost.Padding = [System.Windows.Forms.Padding]::new(22, 14, 22, 12)
    $pageHost = [System.Windows.Forms.Panel]::new()
    $pageHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $pageHost.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)
    $pageHost.Controls.Add($cardWrapper)

    $script:ProfileFieldEditors = @{}
    $languagePage = New-ProfileFieldsPage -Fields (Get-PetLanguageFields)
    $languagePage.Visible = $false
    $pageHost.Controls.Add($languagePage)
    $copyPage = New-ProfileFieldsPage -Fields (Get-PetCopyFields)
    $copyPage.Visible = $false
    $pageHost.Controls.Add($copyPage)
    $behaviorPage = New-ProfileFieldsPage -Fields (Get-PetBehaviorFields)
    $behaviorPage.Visible = $false
    $pageHost.Controls.Add($behaviorPage)

    $navPanel = [System.Windows.Forms.Panel]::new()
    $navPanel.Dock = [System.Windows.Forms.DockStyle]::Left
    $navPanel.Width = 176
    $navPanel.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)
    $navSpecs = @(
        @{ Text = "AI 与角色"; Page = $cardWrapper },
        @{ Text = "语言与输出"; Page = $languagePage },
        @{ Text = "提示词 · 回应 · 文案"; Page = $copyPage },
        @{ Text = "行为参数"; Page = $behaviorPage }
    )
    $script:SettingsNav = @{ Buttons = @(); Pages = @(); Handlers = @() }
    $navY = 6
    foreach ($spec in $navSpecs) {
        $navButton = [System.Windows.Forms.Button]::new()
        $navButton.Text = [string]$spec.Text
        $navButton.Size = [System.Drawing.Size]::new(162, 40)
        $navButton.Location = [System.Drawing.Point]::new(2, $navY)
        $navButton.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
        $navButton.FlatAppearance.BorderSize = 0
        $navButton.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)
        $navButton.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139)
        $navButton.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.5)
        $navButton.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
        $navButton.Padding = [System.Windows.Forms.Padding]::new(12, 0, 0, 0)
        $navButton.Cursor = [System.Windows.Forms.Cursors]::Hand
        $navButton.TabStop = $false
        $navButton.Tag = $spec.Page
        $navButton.Add_Click({
            param($sender, $eventArgs)
            $nav = $script:SettingsNav
            if ($null -eq $nav) { return }
            for ($i = 0; $i -lt $nav.Buttons.Count; $i++) {
                $active = ($nav.Buttons[$i] -eq $sender)
                $nav.Pages[$i].Visible = $active
                $nav.Buttons[$i].BackColor = if ($active) { [System.Drawing.Color]::FromArgb(46, 74, 58) } else { [System.Drawing.Color]::FromArgb(23, 33, 28) }
                $nav.Buttons[$i].ForeColor = if ($active) { [System.Drawing.Color]::FromArgb(241, 236, 224) } else { [System.Drawing.Color]::FromArgb(167, 158, 139) }
            }
        })
        $navPanel.Controls.Add($navButton)
        $script:SettingsNav.Buttons += $navButton
        $script:SettingsNav.Pages += $spec.Page
        $navY += 46
    }
    $navHint = New-Label "改动后点「保存」生效`n名称/尺寸类建议重启桌宠"
    $navHint.Location = [System.Drawing.Point]::new(14, $navY + 14)
    $navHint.ForeColor = [System.Drawing.Color]::FromArgb(140, 132, 114)
    $navHint.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 8)
    $navHint.AutoSize = $true
    $navPanel.Controls.Add($navHint)

    $contentHost.Controls.Add($pageHost)
    $contentHost.Controls.Add($navPanel)
    # 默认选中第一页
    $script:SettingsNav.Buttons[0].BackColor = [System.Drawing.Color]::FromArgb(46, 74, 58)
    $script:SettingsNav.Buttons[0].ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)

    $testButton = [System.Windows.Forms.Button]::new()
    $testButton.Text = "测试连接"
    $togglePanel = [System.Windows.Forms.Panel]::new()
    $togglePanel.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $togglePanel.Height = 118
    $togglePanel.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $togglePanel.Add_Paint({
        param($sender, $eventArgs)
        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(51, 73, 61), 1)
        try {
            $eventArgs.Graphics.DrawLine($pen, 0, 0, $sender.Width, 0)
        }
        finally {
            $pen.Dispose()
        }
    })
    $autoWalkCheck = New-ToggleSwitch -Text "空闲时自动散步" -Checked $script:AutoWalkEnabled -OnToggle {
        param([bool]$checked)
        $script:AutoWalkEnabled = $checked
        if ($checked) { $script:AutoWalkStateLabel.Text = "开启 · 空闲时四处走走" }
        else { $script:AutoWalkStateLabel.Text = "关闭 · 安静待着" }
        $script:AutoWalkStateLabel.ForeColor = $(if ($checked) { $script:Theme.GreenBright } else { $script:Theme.TextFaint })
    }
    $autoWalkCheck.Location = [System.Drawing.Point]::new(32, 14)
    $autoWalkCheck.Width = 240
    $idleSpeechCheck = New-ToggleSwitch -Text "空闲时主动说话" -Checked $script:IdleSpeechEnabled -OnToggle {
        param([bool]$checked)
        $script:IdleSpeechEnabled = $checked
        if ($checked) { $script:IdleSpeechStateLabel.Text = "开启 · 偶尔主动搭话" }
        else { $script:IdleSpeechStateLabel.Text = "关闭 · 只在你找我时说话" }
        $script:IdleSpeechStateLabel.ForeColor = $(if ($checked) { $script:Theme.GreenBright } else { $script:Theme.TextFaint })
    }
    $idleSpeechCheck.Location = [System.Drawing.Point]::new(302, 14)
    $idleSpeechCheck.Width = 250
    # 开关状态文字（实时反馈当前状态）
    $script:AutoWalkStateLabel = New-Label $(if ($script:AutoWalkEnabled) { "开启 · 空闲时四处走走" } else { "关闭 · 安静待着" })
    $script:AutoWalkStateLabel.Location = [System.Drawing.Point]::new(32, 40)
    $script:AutoWalkStateLabel.ForeColor = $(if ($script:AutoWalkEnabled) { $script:Theme.GreenBright } else { $script:Theme.TextFaint })
    $script:IdleSpeechStateLabel = New-Label $(if ($script:IdleSpeechEnabled) { "开启 · 偶尔主动搭话" } else { "关闭 · 只在你找我时说话" })
    $script:IdleSpeechStateLabel.Location = [System.Drawing.Point]::new(302, 40)
    $script:IdleSpeechStateLabel.ForeColor = $(if ($script:IdleSpeechEnabled) { $script:Theme.GreenBright } else { $script:Theme.TextFaint })
    # 早晨/深夜提醒：与全局风格一致的自绘开关 + 圆角时间输入框（替换原生 CheckBox/TextBox）
    $morningCheck = New-ToggleSwitch -Text "早晨问候" -Checked $script:MorningReminderEnabled
    $morningCheck.Location = [System.Drawing.Point]::new(32, 68)
    $morningCheck.Width = 150
    $morningTimeResult = New-ModernTextBox -Text ([string]$script:MorningReminderTime) -Height 34
    $morningTimeBox = $morningTimeResult.TextBox
    $morningTimeResult.Container.Size = [System.Drawing.Size]::new(70, 34)
    $morningTimeResult.Container.Location = [System.Drawing.Point]::new(186, 64)
    $nightCheck = New-ToggleSwitch -Text "深夜提醒" -Checked $script:NightReminderEnabled
    $nightCheck.Location = [System.Drawing.Point]::new(302, 68)
    $nightCheck.Width = 150
    $nightTimeResult = New-ModernTextBox -Text ([string]$script:NightReminderTime) -Height 34
    $nightTimeBox = $nightTimeResult.TextBox
    $nightTimeResult.Container.Size = [System.Drawing.Size]::new(70, 34)
    $nightTimeResult.Container.Location = [System.Drawing.Point]::new(456, 64)
    $timeHint = New-Label "时间 HH:mm"
    $timeHint.Location = [System.Drawing.Point]::new(538, 74)
    $timeHint.ForeColor = [System.Drawing.Color]::FromArgb(156, 148, 128)
    $timeHint.AutoSize = $true
    $togglePanel.Controls.AddRange(@($autoWalkCheck, $idleSpeechCheck, $script:AutoWalkStateLabel, $script:IdleSpeechStateLabel, $morningCheck, $morningTimeResult.Container, $nightCheck, $nightTimeResult.Container, $timeHint))

    $testButton.Size = [System.Drawing.Size]::new(104, 38)
    Set-ButtonStyle -Button $testButton -Kind "Ghost"
    $saveButton = [System.Windows.Forms.Button]::new()
    $saveButton.Text = "保存"
    $saveButton.Size = [System.Drawing.Size]::new(94, 38)
    Set-ButtonStyle -Button $saveButton -Kind "Primary"
    $cancelButton = [System.Windows.Forms.Button]::new()
    $cancelButton.Text = "取消"
    $cancelButton.Size = [System.Drawing.Size]::new(92, 38)
    Set-ButtonStyle -Button $cancelButton -Kind "Secondary"
    $libraryButton = [System.Windows.Forms.Button]::new()
    $libraryButton.Text = "语音库与存储"
    $libraryButton.Size = [System.Drawing.Size]::new(132, 38)
    Set-ButtonStyle -Button $libraryButton -Kind "Ghost"

    $buttonPanel = [System.Windows.Forms.FlowLayoutPanel]::new()
    $buttonPanel.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $buttonPanel.Height = 76
    $buttonPanel.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
    $buttonPanel.WrapContents = $false
    $buttonPanel.Padding = [System.Windows.Forms.Padding]::new(0, 18, 28, 0)
    $buttonPanel.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)
    $buttonPanel.Controls.AddRange(@($cancelButton, $saveButton, $testButton, $libraryButton))

    $dialog.Controls.Add($contentHost)
    $dialog.Controls.Add($buttonPanel)
    $dialog.Controls.Add($togglePanel)
    $dialog.Controls.Add($header)
    Enable-AppWindow -Form $dialog -Header $header -Radius 20 -Resizable
    $dialog.AcceptButton = $saveButton

    $script:SettingsUi = @{
        Dialog = $dialog
        Card = $card
        CardWrapper = $cardWrapper
        Config = $config
        UrlBox = $urlBox
        KeyBox = $keyBox
        ModelBox = $modelBox
        PersonaBox = $personaBox
        AutoWalkCheck = $autoWalkCheck
        IdleSpeechCheck = $idleSpeechCheck
        MorningCheck = $morningCheck
        MorningTimeBox = $morningTimeBox
        NightCheck = $nightCheck
        NightTimeBox = $nightTimeBox
        SaveButton = $saveButton
    }

    $testButton.Add_Click({
        try {
            $ui = $script:SettingsUi
            $config = $ui.Config
            $tempConfig = [pscustomobject][ordered]@{
                provider = "自定义 API"
                apiUrl = $ui.UrlBox.Text.Trim()
                baseUrl = ""
                chatPath = ""
                model = $ui.ModelBox.Text.Trim()
                temperature = [double]$config.temperature
                timeoutSeconds = [int]$config.timeoutSeconds
                historyLimit = [int]$config.historyLimit
                extraHeaders = [string]$config.extraHeaders
                extraBody = [string]$config.extraBody
                personaPrompt = $ui.PersonaBox.Text.Trim()
            }
            $reply = Invoke-ChatApi -Config $tempConfig -ApiKey $ui.KeyBox.Text -Messages @(
                [pscustomobject]@{ role = "user"; content = "只回复 OK" }
            )
            [System.Windows.Forms.MessageBox]::Show("连接成功，模型回复：$reply", "测试连接") | Out-Null
        }
        catch {
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "连接失败", "OK", "Error") | Out-Null
        }
    })

    $saveButton.Add_Click({
        try {
            $ui = $script:SettingsUi
            $config = $ui.Config
            if ([string]::IsNullOrWhiteSpace($ui.UrlBox.Text)) {
                throw "API 地址不能为空。"
            }
            $script:AiConfig = [pscustomobject][ordered]@{
                provider = "自定义 API"
                apiUrl = $ui.UrlBox.Text.Trim()
                baseUrl = ""
                chatPath = ""
                model = $ui.ModelBox.Text.Trim()
                temperature = [double]$config.temperature
                timeoutSeconds = [int]$config.timeoutSeconds
                historyLimit = [int]$config.historyLimit
                extraHeaders = [string]$config.extraHeaders
                extraBody = [string]$config.extraBody
                personaPrompt = $ui.PersonaBox.Text.Trim()
            }
            Save-ApiKey $ui.KeyBox.Text
            Save-AiConfig
            $script:AutoWalkEnabled = [bool]$ui.AutoWalkCheck.Tag.Checked
            $script:IdleSpeechEnabled = [bool]$ui.IdleSpeechCheck.Tag.Checked
            $autoWalkItem.Checked = $script:AutoWalkEnabled
            $idleSpeechItem.Checked = $script:IdleSpeechEnabled
            $script:MorningReminderEnabled = [bool]$ui.MorningCheck.Tag.Checked
            $script:NightReminderEnabled = [bool]$ui.NightCheck.Tag.Checked
            $morningTime = $ui.MorningTimeBox.Text.Trim()
            $nightTime = $ui.NightTimeBox.Text.Trim()
            if ($morningTime -match '^\d{1,2}:\d{2}$') { $script:MorningReminderTime = $morningTime }
            if ($nightTime -match '^\d{1,2}:\d{2}$') { $script:NightReminderTime = $nightTime }
            foreach ($field in @($script:ProfileFieldEditors.Values)) {
                if ($field.Kind -eq "choice") {
                    $selectedIndex = [int]$field.Combo.SelectedIndex
                    if ($selectedIndex -lt 0 -or $selectedIndex -ge @($field.Values).Count) {
                        throw "请选择「$($field.Label)」。"
                    }
                    $fieldValue = [string]@($field.Values)[$selectedIndex]
                }
                else {
                    $fieldValue = [string]$field.Box.Text
                    if ($field.Kind -eq "number") {
                        $parsed = 0
                        if (-not [int]::TryParse($fieldValue.Trim(), [ref]$parsed)) {
                            throw "「$($field.Label)」需要填写整数。"
                        }
                        $fieldValue = $parsed
                    }
                }
                Set-PetProfileValue $field.Path $fieldValue
            }
            Save-PetProfile
            $savedName = [string]$script:PetProfile["name"]
            if (-not [string]::IsNullOrWhiteSpace($savedName)) { $script:PetName = $savedName }
            Save-Settings
            $ui.Dialog.Close()
        }
        catch {
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "保存失败", "OK", "Error") | Out-Null
        }
    })

    $cancelButton.Add_Click({
        $script:SettingsUi.Dialog.Close()
    })

    $libraryButton.Add_Click({
        Open-VoiceLibraryWindow
    })

    $dialog.Add_Shown({
        param($sender, $eventArgs)
        $ui = $script:SettingsUi
        if ($null -eq $ui) {
            return
        }
        # 初始焦点移出输入框，避免 URL 框被自动全选的蓝色高亮突兀感（sender=窗体，勿引用函数局部变量）
        $sender.ActiveControl = $ui.CardWrapper
        $inputWidth = [Math]::Max(
            520,
            $ui.Card.ClientSize.Width - $ui.Card.Padding.Horizontal - 190
        )
        $ui.Card.ColumnStyles[1].SizeType = [System.Windows.Forms.SizeType]::Absolute
        $ui.Card.ColumnStyles[1].Width = $inputWidth
        $ui.Card.PerformLayout()
    })

    $dialog.Add_FormClosed({
        $script:DialogOpen = $false
        $script:ActiveSettingsDialog = $null
        $script:SettingsUi = $null
    })

    $script:DialogOpen = $true
    $dialog.Show()
}

function Get-VoiceLibraryCategoryLabels {
    return [ordered]@{
        opening = "打开问候"
        idle = "空闲对话"
        farewell = "告别语"
        morning = "早晨问候"
        night = "深夜提醒"
        countdown = "倒计时"
    }
}

function Update-VoiceLibraryViews {
    if ($null -eq $script:VoiceLibraryViews) { return }
    foreach ($category in @($script:VoiceLibraryViews.Keys)) {
        $view = $script:VoiceLibraryViews[$category]
        if ($null -eq $view -or $view.IsDisposed) { continue }
        $items = @(Get-VoiceLibraryEntries -Category $category)
        $lines = @()
        for ($index = 0; $index -lt $items.Count; $index++) {
            $item = $items[$index]
            $audioText = if (-not [string]::IsNullOrWhiteSpace([string]$item.audio)) {
                Join-Path $script:VoiceLibraryRoot ([string]$item.audio)
            } else {
                "（无预录音频：有音色模型时按需合成，否则只显示文字）"
            }
            $lines += "$($index + 1). $($item.zh)"
            $lines += "原文（$(Get-PetForeignName)）：$($item.en)"
            $lines += "音频：$audioText"
            $lines += ""
        }
        if ($lines.Count -eq 0) { $lines = @("当前分类还没有台词，点下方「编辑本类台词」添加。") }
        $view.Text = $lines -join "`r`n"
    }
}

function Save-VoiceLinesFromEditor {
    param([hashtable]$State)
    $category = [string]$State.Category
    $raw = [string]$State.Box.Text
    $entries = @()
    foreach ($line in ($raw -split "`r?`n")) {
        $trimmed = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
        $en = ""
        $zh = ""
        if ($trimmed.Contains("|")) {
            $parts = $trimmed.Split("|", 2)
            $en = $parts[0].Trim()
            $zh = $parts[1].Trim()
        }
        else {
            $zh = $trimmed
        }
        if ([string]::IsNullOrWhiteSpace($en) -and [string]::IsNullOrWhiteSpace($zh)) { continue }
        $entries += [pscustomobject]@{ en = $en; zh = $zh }
    }
    $old = @(Get-VoiceLibraryEntries -Category $category)
    $used = @{}
    $newItems = @()
    foreach ($e in $entries) {
        $match = $null
        for ($i = 0; $i -lt $old.Count; $i++) {
            if ($used.ContainsKey($i)) { continue }
            if (([string]$old[$i].en) -eq $e.en -and ([string]$old[$i].zh) -eq $e.zh) {
                $match = $old[$i]
                $used[$i] = $true
                break
            }
        }
        if ($null -ne $match) {
            $newItems += [pscustomobject]@{ id = [string]$match.id; category = $category; zh = $e.zh; en = $e.en; audio = [string]$match.audio }
        }
        else {
            $newItems += [pscustomobject]@{ id = ("{0}-{1}" -f $category, [Guid]::NewGuid().ToString("N").Substring(0, 8)); category = $category; zh = $e.zh; en = $e.en; audio = "" }
        }
    }
    $all = @()
    foreach ($item in @($script:VoiceLibrary)) {
        if ([string]$item.category -ne $category) { $all += $item }
    }
    $all += $newItems
    $modelId = [string]$script:VoiceLibraryModelId
    if ([string]::IsNullOrWhiteSpace($modelId)) { $modelId = [string]$script:PetProfile["modelId"] }
    $payload = [ordered]@{ version = 1; modelId = $modelId; items = $all }
    $json = $payload | ConvertTo-Json -Depth 8
    [System.IO.Directory]::CreateDirectory($script:VoiceLibraryRoot) | Out-Null
    [System.IO.File]::WriteAllText($script:VoiceLibraryPath, $json, [System.Text.UTF8Encoding]::new($false))
    Load-VoiceLibrary
    Update-VoiceLibraryViews
}

function Show-VoiceLinesEditor {
    param([string]$Category)

    $labels = Get-VoiceLibraryCategoryLabels
    $categoryName = if ($labels.Contains($Category)) { [string]$labels[$Category] } else { $Category }
    $existing = @(Get-VoiceLibraryEntries -Category $Category)

    $scaffold = New-FormScaffold -Title "编辑台词 · $categoryName" -Subtitle "每行一条：$(Get-PetForeignName)原文 | 中文翻译（没有外语原文可写成 | 中文）" -Width 660 -Height 500 -HeaderHeight 66 -FooterHeight 80
    $dialog = $scaffold.Form
    $content = $scaffold.Content
    $script:ActiveDialogForm = $dialog

    $editorResult = New-ModernTextBox -Multiline $true -Height 300
    $editorBox = $editorResult.TextBox
    $editorResult.Container.Size = [System.Drawing.Size]::new(600, 300)
    $editorResult.Container.Location = [System.Drawing.Point]::new(0, 0)

    $lines = @()
    foreach ($item in $existing) {
        $en = [string]$item.en
        $zh = [string]$item.zh
        if (-not [string]::IsNullOrWhiteSpace($en)) { $lines += ("{0} | {1}" -f $en, $zh) }
        else { $lines += ("| " + $zh) }
    }
    $editorBox.Text = ($lines -join "`r`n")

    $hint = New-FieldLabel "提示：保存后，缺预录音频的新条目在有音色模型时自动合成；没有模型则只显示文字气泡。"
    $hint.Location = [System.Drawing.Point]::new(0, 312)
    $hint.AutoSize = $true
    $hint.MaximumSize = [System.Drawing.Size]::new(600, 0)
    $content.Controls.AddRange(@($editorResult.Container, $hint))

    $cancelButton = New-ThemeButton -Text "取消" -Kind "Secondary" -Width 96 -Height 40
    $saveButton = New-ThemeButton -Text "保存" -Kind "Primary" -Width 96 -Height 40
    $scaffold.Footer.Controls.AddRange(@($cancelButton, $saveButton))

    $script:VoiceLineEditorState = @{ Box = $editorBox; Category = $Category }
    $cancelButton.Add_Click({ param($sender, $eventArgs) $sender.FindForm().Close() })
    $saveButton.Add_Click({
        param($sender, $eventArgs)
        try {
            Save-VoiceLinesFromEditor -State $script:VoiceLineEditorState
            $sender.FindForm().Close()
        }
        catch {
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "保存失败", "OK", "Error") | Out-Null
        }
    })

    $dialog.ShowDialog()
    $dialog.Dispose()
    $script:ActiveDialogForm = $null
}

function Open-VoiceLibraryWindow {
    if ($null -ne $script:VoiceLibraryWindow -and -not $script:VoiceLibraryWindow.IsDisposed) {
        $script:VoiceLibraryWindow.Show()
        $script:VoiceLibraryWindow.BringToFront()
        $script:VoiceLibraryWindow.Activate()
        return
    }

    Load-VoiceLibrary
    $form = [System.Windows.Forms.Form]::new()
    $form.Text = Get-PetText "ui.voiceLibraryTitle"
    $form.ClientSize = [System.Drawing.Size]::new(860, 640)
    $form.MinimumSize = [System.Drawing.Size]::new(720, 520)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::Sizable
    $form.MaximizeBox = $true
    $form.MinimizeBox = $true
    $form.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $form.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)

    $header = New-HeaderBar -Title (Get-PetText "ui.voiceLibraryTitle") -Subtitle (Get-PetText "ui.voiceLibrarySubtitle") -Height 68

    # 存储信息：只读圆角字段（与全局输入框风格一致）
    $storageResult = New-ModernTextBox -Multiline $true -ReadOnly $true -Height 120
    $storageText = $storageResult.TextBox
    $storageResult.Container.Location = [System.Drawing.Point]::new(24, 86)
    $storageResult.Container.Size = [System.Drawing.Size]::new(812, 120)
    $storageResult.Container.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor
        [System.Windows.Forms.AnchorStyles]::Left -bor
        [System.Windows.Forms.AnchorStyles]::Right
    $storageText.Lines = @(
        "语音库目录：$($script:VoiceLibraryRoot)",
        "聊天记录：$($script:ChatHistoryPath)",
        "临时对话语音：$(Join-Path $env:TEMP "$($script:TempFilePrefix)-speech.wav")",
        "说明：台词库按分类保存；每类可点标签页下方「编辑本类台词」增删改。无预录音频的条目在有音色模型时自动合成，否则只显示文字。"
    )

    $tabs = [System.Windows.Forms.TabControl]::new()
    $tabs.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $tabs.Location = [System.Drawing.Point]::new(24, 218)
    $tabs.Size = [System.Drawing.Size]::new(812, 374)
    $tabs.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor
        [System.Windows.Forms.AnchorStyles]::Bottom -bor
        [System.Windows.Forms.AnchorStyles]::Left -bor
        [System.Windows.Forms.AnchorStyles]::Right
    $tabs.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $tabs.DrawMode = [System.Windows.Forms.TabDrawMode]::OwnerDrawFixed
    $tabs.SizeMode = [System.Windows.Forms.TabSizeMode]::Fixed
    $tabs.ItemSize = [System.Drawing.Size]::new(110, 34)
    $tabs.Padding = [System.Drawing.Point]::new(12, 4)
    $tabs.Add_DrawItem({
        param($sender, $e)
        $tab = $sender.TabPages[$e.Index]
        $selected = ($e.Index -eq $sender.SelectedIndex)
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $bg = if ($selected) { [System.Drawing.Color]::FromArgb(46, 74, 58) } else { [System.Drawing.Color]::FromArgb(31, 45, 38) }
        $bgBrush = [System.Drawing.SolidBrush]::new($bg)
        try {
            $g.FillRectangle($bgBrush, $e.Bounds)
        }
        finally {
            $bgBrush.Dispose()
        }
        if ($selected) {
            $accentPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(199, 167, 107), 2)
            try {
                $g.DrawLine($accentPen, $e.Bounds.X, $e.Bounds.Bottom - 2, $e.Bounds.Right, $e.Bounds.Bottom - 2)
            }
            finally {
                $accentPen.Dispose()
            }
        }
        $textColor = if ($selected) { [System.Drawing.Color]::FromArgb(241, 236, 224) } else { [System.Drawing.Color]::FromArgb(167, 158, 139) }
        $textBrush = [System.Drawing.SolidBrush]::new($textColor)
        $fmt = [System.Drawing.StringFormat]::new()
        $fmt.Alignment = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $rect = [System.Drawing.RectangleF]::new($e.Bounds.X, $e.Bounds.Y, $e.Bounds.Width, $e.Bounds.Height)
        try {
            $g.DrawString([string]$tab.Text, [System.Drawing.Font]::new("Microsoft YaHei UI", 9.5), $textBrush, $rect, $fmt)
        }
        finally {
            $textBrush.Dispose()
            $fmt.Dispose()
        }
    })

    $script:VoiceLibraryViews = @{}
    $categoryLabels = Get-VoiceLibraryCategoryLabels
    foreach ($entry in $categoryLabels.GetEnumerator()) {
        $tab = [System.Windows.Forms.TabPage]::new($entry.Value)
        $tab.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $view = [System.Windows.Forms.TextBox]::new()
        $view.Multiline = $true
        $view.ReadOnly = $true
        $view.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $view.BorderStyle = [System.Windows.Forms.BorderStyle]::None
        $view.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $view.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
        $view.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 10)
        $view.Dock = [System.Windows.Forms.DockStyle]::Fill
        $view.Padding = [System.Windows.Forms.Padding]::new(14)
        Enable-DarkScrollbar -Control $view

        $bar = [System.Windows.Forms.Panel]::new()
        $bar.Dock = [System.Windows.Forms.DockStyle]::Bottom
        $bar.Height = 48
        $bar.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $editButton = New-ThemeButton -Text "编辑本类台词" -Kind "Ghost" -Width 132 -Height 34
        $editButton.Location = [System.Drawing.Point]::new(12, 6)
        $editButton.Tag = [string]$entry.Key
        $editButton.Add_Click({
            param($sender, $eventArgs)
            Show-VoiceLinesEditor -Category ([string]$sender.Tag)
        })
        $bar.Controls.Add($editButton)

        $tab.Controls.Add($view)
        $tab.Controls.Add($bar)
        $script:VoiceLibraryViews[[string]$entry.Key] = $view
        Add-SlimScrollbar -TextBox $view -HostPanel $tab -ThumbWidth 6
        $tabs.TabPages.Add($tab) | Out-Null
    }

    $form.Controls.Add($header)
    Enable-AppWindow -Form $form -Header $header -Radius 20 -Resizable
    $form.Controls.Add($storageResult.Container)
    $form.Controls.Add($tabs)
    $form.Add_FormClosed({
        $script:VoiceLibraryWindow = $null
        $script:VoiceLibraryViews = @{}
    })
    $script:VoiceLibraryWindow = $form
    Update-VoiceLibraryViews
    $form.Show()
    # 焦点给 tabs，避免只读的存储信息文本框被自动全选高亮。
    $form.ActiveControl = $tabs
}

function Load-Todos {
    $script:Todos = @()
    if (-not (Test-Path -LiteralPath $script:TodosPath)) {
        return
    }
    try {
        $data = [System.IO.File]::ReadAllText($script:TodosPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $script:Todos = @($data)
    }
    catch {
        $script:Todos = @()
    }
}

function Save-Todos {
    try {
        [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
        @($script:Todos) | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:TodosPath -Encoding UTF8
    }
    catch {
        # 保存失败不阻塞。
    }
}

function Update-TodoList {
    if ($null -eq $script:TodoListView -or $script:TodoListView.IsDisposed) {
        return
    }
    $script:TodoListUpdating = $true
    $script:TodoListView.Items.Clear()
    foreach ($todo in @($script:Todos | Sort-Object { [bool]$_.done })) {
        $item = [System.Windows.Forms.ListViewItem]::new([string]$todo.text)
        $item.Checked = [bool]$todo.done
        $item.Tag = [string]$todo.id
        $script:TodoListView.Items.Add($item)
    }
    $script:TodoListUpdating = $false
    # 空态与计数反馈
    $all = @($script:Todos)
    $undone = @($all | Where-Object { -not [bool]$_.done })
    if ($null -ne $script:TodoEmptyState -and -not $script:TodoEmptyState.IsDisposed) {
        $script:TodoEmptyState.Visible = ($all.Count -eq 0)
    }
    if ($null -ne $script:TodoCountLabel -and -not $script:TodoCountLabel.IsDisposed) {
        if ($all.Count -eq 0) {
            $script:TodoCountLabel.Text = ""
        }
        elseif ($undone.Count -eq 0) {
            $script:TodoCountLabel.Text = "全部完成，辛苦啦"
        }
        else {
            $script:TodoCountLabel.Text = "共 $($all.Count) 项 · 未完成 $($undone.Count) 项"
        }
    }
}

function Show-TodoManagerWindow {
    if ($null -ne $script:TodoManagerWindow -and -not $script:TodoManagerWindow.IsDisposed) {
        $script:TodoManagerWindow.Show()
        $script:TodoManagerWindow.BringToFront()
        $script:TodoManagerWindow.Activate()
        Update-TodoList
        return
    }

    $form = [System.Windows.Forms.Form]::new()
    $form.Text = "待办事项"
    $form.ClientSize = [System.Drawing.Size]::new(600, 620)
    $form.MinimumSize = [System.Drawing.Size]::new(480, 460)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $form.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)

    $header = New-HeaderBar -Title "待办事项" -Subtitle "勾选表示已完成；鼠标悬停桌宠时会在头顶气泡显示未完成事项" -Height 76

    $content = [System.Windows.Forms.Panel]::new()
    $content.Dock = [System.Windows.Forms.DockStyle]::Fill
    $content.Padding = [System.Windows.Forms.Padding]::new(20, 14, 20, 12)
    $content.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)

    $list = [System.Windows.Forms.ListView]::new()
    $list.View = [System.Windows.Forms.View]::Details
    # 复选框完全自绘（CheckBoxes=false + 命中测试），消除原生白色复选框。
    $list.CheckBoxes = $false
    $list.FullRowSelect = $true
    $list.MultiSelect = $true
    $list.Dock = [System.Windows.Forms.DockStyle]::Fill
    $list.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $list.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $list.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $list.OwnerDraw = $true
    $list.HeaderStyle = [System.Windows.Forms.ColumnHeaderStyle]::None
    $list.HideSelection = $false
    $list.Columns.Add("待办内容", 420)
    # 行高撑到 40px + 圆角卡片 + 空态占位
    $rowSizingList = [System.Windows.Forms.ImageList]::new()
    $rowSizingList.ImageSize = [System.Drawing.Size]::new(1, 40)
    $list.SmallImageList = $rowSizingList
    $card = New-Card -Radius 14
    $card.Dock = [System.Windows.Forms.DockStyle]::Fill
    $card.Controls.Add($list)
    $emptyState = New-EmptyState -Title (Get-PetText "ui.todoEmptyTitle") -Subtitle (Get-PetText "ui.todoEmptySubtitle")
    $card.Controls.Add($emptyState)
    $emptyState.BringToFront()
    # 空态面板与卡片尺寸强同步：窗口拉伸后 Dock=Fill 的空态可能保留旧尺寸，插画会偏在一侧。
    # Resize 时显式把空态铺满卡片，插画在 Paint 里按 Width/2 绘制，图案自然始终居中。
    $card.Tag = $emptyState
    $card.Add_Resize({
        param($sender, $eventArgs)
        $es = $sender.Tag
        if ($null -ne $es) {
            $es.Bounds = [System.Drawing.Rectangle]::new([System.Drawing.Point]::Empty, $sender.ClientSize)
        }
    })
    Enable-DarkScrollbar -Control $list
    $content.Controls.Add($card)
    # 自绘：深色行 + 自绘复选框 + 选中高亮 + 完成项删除线，消除 Windows 原生列表痕迹。
    # Details 视图下子项文本由 DrawSubItem 原生绘制，必须在其中 DrawDefault=false 接管。
    $list.Add_DrawColumnHeader({
        param($sender, $e)
        $e.DrawDefault = $false
    })
    $list.Add_DrawItem({
        param($sender, $e)
        # 注意：DrawListViewItemEventArgs 没有 Index 属性（是 ItemIndex），统一用 $e.Item 取项。
        $e.DrawDefault = $false
        $item = $e.Item
        $back = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(31, 45, 38))
        $backSel = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(46, 74, 58))
        try {
            if ($null -ne $item -and $item.Selected) {
                $e.Graphics.FillRectangle($backSel, $e.Bounds)
            }
            else {
                $e.Graphics.FillRectangle($back, $e.Bounds)
            }
        }
        finally {
            $back.Dispose()
            $backSel.Dispose()
        }
    })
    $list.Add_DrawSubItem({
        param($sender, $e)
        $e.DrawDefault = $false
        $item = $e.Item
        $done = $item.Checked
        $g = $e.Graphics
        # 自绘复选框
        $boxSize = 15
        $boxX = $e.Bounds.X + 8
        $boxY = $e.Bounds.Y + [int](($e.Bounds.Height - $boxSize) / 2)
        $boxBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(38, 56, 48))
        $boxBorderPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(143, 115, 68), 1)
        try {
            $g.FillRectangle($boxBrush, $boxX, $boxY, $boxSize, $boxSize)
            $g.DrawRectangle($boxBorderPen, $boxX, $boxY, $boxSize - 1, $boxSize - 1)
        }
        finally {
            $boxBrush.Dispose()
            $boxBorderPen.Dispose()
        }
        if ($done) {
            $checkPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(199, 167, 107), 2)
            try {
                $g.DrawLine($checkPen, $boxX + 3, $boxY + 8, $boxX + 6, $boxY + 12)
                $g.DrawLine($checkPen, $boxX + 6, $boxY + 12, $boxX + 12, $boxY + 3)
            }
            finally {
                $checkPen.Dispose()
            }
        }
        # 文本：完成后删除线变灰
        $text = [string]$item.Text
        $fontStyle = if ($done) { [System.Drawing.FontStyle]::Strikeout } else { [System.Drawing.FontStyle]::Regular }
        $font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.5, $fontStyle)
        $textColor = if ($done) { [System.Drawing.Color]::FromArgb(156, 148, 128) } else { [System.Drawing.Color]::FromArgb(241, 236, 224) }
        $textBrush = [System.Drawing.SolidBrush]::new($textColor)
        $rect = [System.Drawing.RectangleF]::new($e.Bounds.X + 32, $e.Bounds.Y, $e.Bounds.Width - 36, $e.Bounds.Height)
        $fmt = [System.Drawing.StringFormat]::new()
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        try {
            $g.DrawString($text, $font, $textBrush, $rect, $fmt)
        }
        finally {
            $textBrush.Dispose()
            $font.Dispose()
            $fmt.Dispose()
        }
    })
    # 点击复选框区域切换完成状态（CheckBoxes=false 后由命中测试接管）
    $list.Add_MouseDown({
        param($sender, $e)
        $hit = $sender.HitTest($e.Location)
        if ($null -eq $hit.Item) {
            return
        }
        if ($e.X -le 28) {
            $id = [string]$hit.Item.Tag
            foreach ($todo in $script:Todos) {
                if ([string]$todo.id -eq $id) {
                    $todo.done = -not [bool]$todo.done
                }
            }
            Save-Todos
            Update-TodoList
        }
    })

    $bottomPanel = [System.Windows.Forms.Panel]::new()
    $bottomPanel.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $bottomPanel.Height = 124
    $bottomPanel.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)

    $inputResult = New-ModernTextBox -Placeholder "添加新的待办事项..." -Height 44
    $inputResult.Container.Location = [System.Drawing.Point]::new(24, 14)
    $inputResult.Container.Size = [System.Drawing.Size]::new(476, 44)
    $inputBox = $inputResult.TextBox

    $addButton = New-ThemeButton -Text "添加" -Kind "Primary" -Width 96 -Height 44
    $addButton.Location = [System.Drawing.Point]::new(492, 14)

    # 底部操作行：左侧计数，右侧删除（横排，替代原先的竖向堆叠）
    $countLabel = [System.Windows.Forms.Label]::new()
    $countLabel.Text = ""
    $countLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $countLabel.ForeColor = [System.Drawing.Color]::FromArgb(156, 148, 128)
    $countLabel.AutoSize = $true
    $countLabel.Location = [System.Drawing.Point]::new(24, 80)

    $deleteButton = New-ThemeButton -Text "删除选中" -Kind "Ghost" -Width 104 -Height 40
    $deleteButton.Location = [System.Drawing.Point]::new(488, 70)

    # 右对齐与输入框拉伸用 Resize 事件显式定位（锚定快照陷阱：见聊天窗口同款注释）。
    # 事件处理器不捕获函数局部变量：引用经 Tag 传递。
    $bottomPanel.Tag = [pscustomobject]@{
        Add = $addButton
        Delete = $deleteButton
        Input = $inputResult.Container
    }
    $bottomPanel.Add_Resize({
        param($sender, $eventArgs)
        $m = $sender.Tag
        $m.Add.Location = [System.Drawing.Point]::new($sender.ClientSize.Width - $m.Add.Width - 24, 14)
        $m.Delete.Location = [System.Drawing.Point]::new($sender.ClientSize.Width - $m.Delete.Width - 24, 70)
        $m.Input.Location = [System.Drawing.Point]::new(24, 14)
        $m.Input.Size = [System.Drawing.Size]::new([Math]::Max(160, $sender.ClientSize.Width - $m.Add.Width - 72), 44)
    })

    $bottomPanel.Controls.AddRange(@($inputResult.Container, $addButton, $countLabel, $deleteButton))
    # Dock 布局：Fill 控件必须最先加入，Top/Bottom 最后加入（WinForms 逆序停靠）。
    $form.Controls.Add($content)
    $form.Controls.Add($bottomPanel)
    $form.Controls.Add($header)
    Enable-AppWindow -Form $form -Header $header -Radius 20 -Resizable

    $script:TodoManagerWindow = $form
    $script:TodoListView = $list
    $script:TodoInputBox = $inputBox
    $script:TodoAddButton = $addButton
    $script:TodoEmptyState = $emptyState
    $script:TodoCountLabel = $countLabel

    # 状态提示自动还原
    $statusTimer = [System.Windows.Forms.Timer]::new()
    $statusTimer.Interval = 2400
    $statusTimer.Add_Tick({
        param($sender, $eventArgs)
        $sender.Stop()
        Update-TodoList
    })
    $script:TodoStatusTimer = $statusTimer

    $addButton.Add_Click({
        $text = Get-TextInputValue $script:TodoInputBox
        if ([string]::IsNullOrWhiteSpace($text)) { return }
        $script:Todos += [pscustomobject]@{
            id = [Guid]::NewGuid().ToString("N")
            text = $text
            done = $false
            createdAt = [DateTime]::UtcNow.ToString("o")
        }
        Save-Todos
        $script:TodoInputBox.Clear()
        Update-TodoList
    })

    $inputBox.Add_KeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
            $eventArgs.SuppressKeyPress = $true
            $eventArgs.Handled = $true
            $script:TodoAddButton.PerformClick()
        }
    })

    $deleteButton.Add_Click({
        param($sender, $eventArgs)
        $selected = @($script:TodoListView.SelectedItems)
        if ($selected.Count -eq 0) {
            if ($null -ne $script:TodoCountLabel -and -not $script:TodoCountLabel.IsDisposed) {
                $script:TodoCountLabel.Text = "先点选要删除的待办"
                $script:TodoCountLabel.ForeColor = $script:Theme.Danger
            }
            if ($null -ne $script:TodoStatusTimer) {
                $script:TodoStatusTimer.Stop()
                $script:TodoStatusTimer.Start()
            }
            return
        }
        $ids = @($selected | ForEach-Object { [string]$_.Tag })
        $script:Todos = @($script:Todos | Where-Object { $ids -notcontains [string]$_.id })
        Save-Todos
        Update-TodoList
    })

    $form.Add_FormClosed({
        $script:TodoManagerWindow = $null
        $script:TodoListView = $null
        $script:TodoInputBox = $null
        $script:TodoAddButton = $null
        $script:TodoEmptyState = $null
        $script:TodoCountLabel = $null
        if ($null -ne $script:TodoStatusTimer) {
            $script:TodoStatusTimer.Stop()
            $script:TodoStatusTimer.Dispose()
            $script:TodoStatusTimer = $null
        }
    })

    Update-TodoList
    $form.Show()
}

function Get-ChatRuntime {
    $pythonExe = [string]$script:RuntimePython
    $helperPath = [string]$script:ChatHelperPath
    if ([string]::IsNullOrWhiteSpace($helperPath) -or -not (Test-Path -LiteralPath $helperPath)) {
        $helperPath = Join-Path $PSScriptRoot "voice-training\chat_request.py"
    }
    if ([string]::IsNullOrWhiteSpace($pythonExe) -or -not (Test-Path -LiteralPath $pythonExe)) {
        throw "未找到 Python 运行时。请重新安装桌宠，或确认安装目录中的 runtime\python.exe 未被删除。"
    }
    if (-not (Test-Path -LiteralPath $helperPath)) {
        throw "未找到对话请求脚本。"
    }
    return [pscustomobject]@{
        Python = $pythonExe
        Helper = $helperPath
    }
}

function New-ChatApiPayload {
    param(
        [object]$Config,
        [string]$ApiKey,
        [object[]]$Messages
    )

    $apiUrl = [string]$Config.apiUrl
    if ([string]::IsNullOrWhiteSpace($apiUrl) -and -not [string]::IsNullOrWhiteSpace([string]$Config.baseUrl)) {
        $apiUrl = "$($Config.baseUrl.TrimEnd('/'))/$(([string]$Config.chatPath).TrimStart('/'))"
    }
    if ([string]::IsNullOrWhiteSpace($apiUrl)) {
        throw "尚未配置 API 地址。"
    }

    $extraHeaders = Get-JsonObject -Json $Config.extraHeaders -Label "自定义请求头"
    $extraBody = Get-JsonObject -Json $Config.extraBody -Label "附加请求参数"
    $headers = [ordered]@{}
    foreach ($property in $extraHeaders.PSObject.Properties) {
        $headers[$property.Name] = [string]$property.Value
    }
    $body = [ordered]@{}
    foreach ($property in $extraBody.PSObject.Properties) {
        $body[$property.Name] = $property.Value
    }

    return [ordered]@{
        apiUrl = $apiUrl
        apiKey = $ApiKey
        model = [string]$Config.model
        messages = @($Messages)
        temperature = [double]$Config.temperature
        timeoutSeconds = [int]$Config.timeoutSeconds
        extraHeaders = $headers
        extraBody = $body
    } | ConvertTo-Json -Depth 30
}

function Invoke-ChatApi {
    param(
        [object]$Config,
        [string]$ApiKey,
        [object[]]$Messages
    )

    $payload = New-ChatApiPayload -Config $Config -ApiKey $ApiKey -Messages $Messages
    $runtime = Get-ChatRuntime
    $requestPath = Join-Path $env:TEMP ("{0}-chat-request-{1}.json" -f $script:TempFilePrefix, [Guid]::NewGuid().ToString("N"))
    try {
        [System.IO.File]::WriteAllText($requestPath, $payload, [System.Text.UTF8Encoding]::new($false))
        $raw = & $runtime.Python -I $runtime.Helper --input $requestPath 2>&1
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) {
            throw "AI 请求失败。"
        }
        $result = $raw | ConvertFrom-Json
        if (-not $result.ok) {
            throw [string]$result.error
        }
        return [string]$result.content
    }
    finally {
        if (Test-Path -LiteralPath $requestPath) {
            Remove-Item -LiteralPath $requestPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function ConvertFrom-BilingualReply {
    param([string]$Reply)

    $clean = $Reply.Trim()
    $clean = $clean -replace '^```(?:json)?\s*', ''
    $clean = $clean -replace '\s*```$', ''
    if ($clean -notmatch '^\s*\{') {
        $jsonMatch = [regex]::Match($clean, '(?s)\{.*\}')
        if ($jsonMatch.Success) {
            $clean = $jsonMatch.Value
        }
    }

    try {
        $parsed = $clean | ConvertFrom-Json
        if ($null -ne $parsed.zh -or $null -ne $parsed.en) {
            return [pscustomobject]@{
                zh = [string]$parsed.zh
                en = [string]$parsed.en
            }
        }
    }
    catch {
        # Some providers may ignore JSON mode; fall back to plain text.
    }

    # 新格式：外语原文 + 换行 + 括号包中文。例：
    #   The forest is quiet tonight.
    #   （今晚的森林很安静。）
    # 规则：所有包含中文的括号片段都算“译文”（只给气泡看）；其余文本算“要说的话”（送给语音引擎）。
    $parenMatches = @(
        [regex]::Matches($clean, '[（(]([^（()）]{1,400})[）)]') |
            Where-Object { $_.Groups[1].Value -match '[\u4e00-\u9fff]' }
    )
    if ($parenMatches.Count -gt 0) {
        $zhText = (@($parenMatches | ForEach-Object { $_.Groups[1].Value.Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join " ").Trim()
        $spoken = $clean
        foreach ($pm in $parenMatches) {
            $spoken = $spoken.Replace($pm.Value, " ")
        }
        $spoken = (@($spoken -split "\r?\n" |
            ForEach-Object { $_.Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join " ").Trim()
        if (-not [string]::IsNullOrWhiteSpace($spoken)) {
            return [pscustomobject]@{
                zh = $zhText
                en = $spoken
            }
        }
    }

    $zh = ""
    $en = ""
    if ($clean -match "(?s)中文\s*[:：]\s*(.*?)(?:\r?\n|$).*?English\s*[:：]\s*(.*)") {
        $zh = $Matches[1].Trim()
        $en = $Matches[2].Trim()
    }
    else {
        $zh = $clean
    }

    return [pscustomobject]@{ zh = $zh; en = $en }
}

function Append-ChatLine {
    param(
        [string]$Speaker,
        [string]$Text
    )

    if ($null -eq $script:ChatHistoryBox) {
        return
    }
    $color = if ($Speaker -eq (Get-PetText "ui.speakerSelf")) {
        [System.Drawing.Color]::FromArgb(91, 138, 110)
    }
    else {
        [System.Drawing.Color]::FromArgb(199, 167, 107)
    }
    $script:ChatHistoryBox.SelectionColor = $color
    $script:ChatHistoryBox.SelectionFont = [System.Drawing.Font]::new("Microsoft YaHei UI", 10, [System.Drawing.FontStyle]::Bold)
    $script:ChatHistoryBox.AppendText("$Speaker`r`n")
    $script:ChatHistoryBox.SelectionColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $script:ChatHistoryBox.SelectionFont = [System.Drawing.Font]::new("Microsoft YaHei UI", 10)
    $script:ChatHistoryBox.AppendText("$Text`r`n")
    $script:ChatHistoryBox.SelectionColor = [System.Drawing.Color]::FromArgb(51, 73, 61)
    $script:ChatHistoryBox.SelectionFont = [System.Drawing.Font]::new("Microsoft YaHei UI", 6)
    $script:ChatHistoryBox.AppendText("────────────────────────────────`r`n`r`n")
    $script:ChatHistoryBox.SelectionStart = $script:ChatHistoryBox.TextLength
    $script:ChatHistoryBox.ScrollToCaret()
}

function Get-GptSoVitsSpeechRequest {
    param([string]$Text)
    if ($null -eq $script:ActiveVoiceModel) {
        $script:ActiveVoiceModel = Get-VoiceModels | Select-Object -First 1
    }
    if ($null -eq $script:ActiveVoiceModel) {
        return $null
    }

    $model = $script:ActiveVoiceModel
    $engine = [string]$model.engine
    $language = if ((Get-PetLanguageMode) -eq "zh") { "zh" } else { Get-PetSpeechLanguageCode }
    if ([string]::IsNullOrWhiteSpace($language)) { $language = "en" }
    $target = Join-Path $env:TEMP "$($script:TempFilePrefix)-speech.wav"
    $payload = [ordered]@{
        text = $Text
        text_lang = $language
        media_type = "wav"
        streaming_mode = $false
        seed = -1
    }
    # 轻量 piper 模型（voice-lite\model.onnx）不需要参考音频/参考文本。
    # 旧版 GPT-SoVITS 模型仍需参考音频与参考文本。
    if ($engine -ne "piper") {
        $referenceAudio = Join-Path $model.basePath ([string]$model.referenceAudio)
        $referenceTextPath = Join-Path $model.basePath ([string]$model.referenceText)
        if (-not (Test-Path -LiteralPath $referenceAudio) -or -not (Test-Path -LiteralPath $referenceTextPath)) {
            throw "声音模型缺少参考音频或参考文本文件：$($model.basePath)"
        }
        $promptText = (Get-Content -Raw -LiteralPath $referenceTextPath).Trim()
        $payload.ref_audio_path = $referenceAudio
        $payload.prompt_lang = if (-not [string]::IsNullOrWhiteSpace([string]$model.referenceLanguage)) { [string]$model.referenceLanguage } else { $language }
        $payload.prompt_text = $promptText
    }
    return [pscustomobject]@{
        Uri = "$(([string]$model.apiUrl).TrimEnd('/'))/tts"
        Body = ($payload | ConvertTo-Json -Depth 8)
        Target = $target
    }
}

function Play-ReminderSpeech {
    param([string]$Zh, [string]$En, [string]$Audio)
    $speechMode = Get-PetLanguageMode
    $zhText = if (-not [string]::IsNullOrWhiteSpace($Zh)) { $Zh } else { $En }

    if (-not [string]::IsNullOrWhiteSpace($Audio) -and (Test-Path -LiteralPath $Audio)) {
        try {
            $bytes = [System.IO.File]::ReadAllBytes($Audio)
            $duration = Get-WavDurationMilliseconds -Bytes $bytes
            if ($duration -le 0) {
                $duration = 3000
            }
            if ($null -ne $script:CurrentVoicePlayer) {
                $script:CurrentVoicePlayer.Dispose()
            }
            $player = [System.Media.SoundPlayer]::new($Audio)
            $script:CurrentVoicePlayer = $player
            $player.Play()
            Start-SpeechReveal -English $En -Chinese $zhText -DurationMilliseconds $duration -Kind "reminder" -ChineseOnly:($speechMode -eq "zh")
            return
        }
        catch {
            # 播放失败降级为气泡/现场合成。
        }
    }
    if ($speechMode -eq "zh") {
        if (-not [string]::IsNullOrWhiteSpace($Zh)) {
            Speak-Text -Text $Zh -Chinese $Zh -Kind "reminder" -ChineseOnly
        }
        return
    }
    if (-not [string]::IsNullOrWhiteSpace($En)) {
        # 没有预生成音频时，用当前音色模型现场合成提醒语音。
        Speak-Text -Text $En -English $En -Chinese $Zh -Kind "reminder"
        return
    }
    if (-not [string]::IsNullOrWhiteSpace($Zh)) {
        Start-SpeechReveal -English "" -Chinese $Zh -Kind "reminder" -ChineseOnly
        Finish-SpeechPlayback
    }
}

function Fire-CustomReminder {
    param([object]$Reminder)
    if ($Reminder.fired) {
        return
    }
    $Reminder.fired = $true
    Play-ReminderSpeech -Zh ([string]$Reminder.zh) -En ([string]$Reminder.en) -Audio ([string]$Reminder.audio)
}

function Play-MorningReminder {
    $entry = Get-RandomVoiceLibraryEntry -Category "morning"
    if ($null -ne $entry) {
        Play-VoiceLibraryEntry -Entry $entry -Kind "reminder" | Out-Null
    }
}

function Play-NightReminder {
    $entry = Get-RandomVoiceLibraryEntry -Category "night"
    if ($null -ne $entry) {
        Play-VoiceLibraryEntry -Entry $entry -Kind "reminder" | Out-Null
    }
}

function Play-CountdownFinished {
    $entry = Get-RandomVoiceLibraryEntry -Category "countdown"
    if ($null -ne $entry) {
        Play-VoiceLibraryEntry -Entry $entry -Kind "reminder" | Out-Null
    }
    else {
        $doneZh = Get-PetText "replies.countdownDoneZh"
        $doneEn = Get-PetText "replies.countdownDoneEn"
        if ([string]::IsNullOrWhiteSpace($doneZh) -and [string]::IsNullOrWhiteSpace($doneEn)) {
            return
        }
        if ($script:VoiceEnabled -and (Get-PetLanguageMode) -eq "foreign" -and -not [string]::IsNullOrWhiteSpace($doneEn)) {
            Speak-Text -Text $doneEn -English $doneEn -Chinese $doneZh -Kind "reminder"
            return
        }
        if ($script:VoiceEnabled) {
            Speak-Text -Text $doneZh -Chinese $doneZh -Kind "reminder" -ChineseOnly
            return
        }
        Start-SpeechReveal -English $doneEn -Chinese $doneZh -Kind "reminder" -ChineseOnly:((Get-PetLanguageMode) -eq "zh")
        Finish-SpeechPlayback
    }
}

function Check-Reminders {
    $now = [DateTime]::Now

    $changed = $false
    foreach ($reminder in @($script:Reminders)) {
        if (-not $reminder.fired -and $now -ge [DateTime]$reminder.fireDate) {
            Fire-CustomReminder -Reminder $reminder
            $changed = $true
        }
    }

    if ($null -ne $script:CountdownEndsAt -and $now -ge $script:CountdownEndsAt) {
        $script:CountdownEndsAt = $null
        Hide-CountdownBubble
        Play-CountdownFinished
        $changed = $true
    }

    if ($changed) {
        Save-Reminders
    }

    $hm = $now.ToString("HH:mm")
    $today = $now.ToString("yyyy-MM-dd")
    if ($script:MorningReminderEnabled -and $hm -eq $script:MorningReminderTime -and $script:LastMorningDate -ne $today) {
        $script:LastMorningDate = $today
        Play-MorningReminder
    }
    if ($script:NightReminderEnabled -and $hm -eq $script:NightReminderTime -and $script:LastNightDate -ne $today) {
        $script:LastNightDate = $today
        Play-NightReminder
    }
}

function Start-ReminderGeneration {
    param([string]$Id, [string]$Text, [string]$Time)

    $runtime = Get-ChatRuntime
    $config = Load-AiConfig
    $persona = [string]$config.personaPrompt
    $wordingPrompt = Get-PetText "prompts.reminderWording"
    if ([string]::IsNullOrWhiteSpace($wordingPrompt)) {
        # 提醒措辞提示词留空：不做 AI 改写，到点按提醒原文显示/朗读。
        return
    }
    $model = $script:ActiveVoiceModel
    if ($null -eq $model) {
        $model = Get-VoiceModels | Select-Object -First 1
    }
    if ($null -eq $model) {
        return
    }
    $engine = [string]$model.engine
    $refAudio = ""
    $promptText = ""
    if ($engine -ne "piper") {
        $refAudio = Join-Path $model.basePath ([string]$model.referenceAudio)
        $promptText = (Get-Content -Raw -LiteralPath (Join-Path $model.basePath ([string]$model.referenceText))).Trim()
    }
    $ttsLang = if ((Get-PetLanguageMode) -eq "zh") { "zh" } else { Get-PetSpeechLanguageCode }
    $ttsUrl = "$(([string]$model.apiUrl).TrimEnd('/'))/tts"
    $audioPath = Join-Path $env:TEMP ("{0}-reminder-{1}.wav" -f $script:TempFilePrefix, [Guid]::NewGuid().ToString("N"))
    $reqPath = Join-Path $env:TEMP ("{0}-reminder-req-{1}.json" -f $script:TempFilePrefix, [Guid]::NewGuid().ToString("N"))
    $resPath = Join-Path $env:TEMP ("{0}-reminder-res-{1}.json" -f $script:TempFilePrefix, [Guid]::NewGuid().ToString("N"))

    $apiUrl = [string]$config.apiUrl
    if ([string]::IsNullOrWhiteSpace($apiUrl) -and -not [string]::IsNullOrWhiteSpace([string]$config.baseUrl)) {
        $apiUrl = "$($config.baseUrl.TrimEnd('/'))/$(([string]$config.chatPath).TrimStart('/'))"
    }
    $payload = [ordered]@{
        apiUrl = $apiUrl
        apiKey = (Get-ApiKey)
        model = [string]$config.model
        persona = $persona
        wordingPrompt = $wordingPrompt
        time = $Time
        text = $Text
        ttsUrl = $ttsUrl
        ttsLang = $ttsLang
        refAudio = $refAudio
        promptText = $promptText
        audioPath = $audioPath
        resultPath = $resPath
    } | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($reqPath, $payload, [System.Text.UTF8Encoding]::new($false))

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = [string]$runtime.Python
    $startInfo.Arguments = "-I `"$($script:ReminderGenHelperPath)`" --input `"$reqPath`""
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    if (-not $process.Start()) {
        throw "无法启动提醒语音生成进程。"
    }
    $script:ReminderGenJobs += [pscustomobject]@{
        Id = $Id
        Process = $process
        RequestPath = $reqPath
        ResultPath = $resPath
        AudioPath = $audioPath
    }
    if ($null -eq $script:ReminderGenPollTimer) {
        $script:ReminderGenPollTimer = [System.Windows.Forms.Timer]::new()
        $script:ReminderGenPollTimer.Interval = 600
        $script:ReminderGenPollTimer.Add_Tick({ Poll-ReminderGeneration })
    }
    $script:ReminderGenPollTimer.Start()
}

function Poll-ReminderGeneration {
    if ($null -eq $script:ReminderGenJobs -or $script:ReminderGenJobs.Count -eq 0) {
        if ($null -ne $script:ReminderGenPollTimer) {
            $script:ReminderGenPollTimer.Stop()
        }
        return
    }
    $stillRunning = @()
    foreach ($job in @($script:ReminderGenJobs)) {
        try {
            if (-not $job.Process.HasExited) {
                $stillRunning += $job
                continue
            }
            if (Test-Path -LiteralPath $job.ResultPath) {
                try {
                    $res = [System.IO.File]::ReadAllText($job.ResultPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                    if ($res.ok) {
                        foreach ($reminder in $script:Reminders) {
                            if ([string]$reminder.id -eq [string]$job.Id) {
                                if (-not [string]::IsNullOrWhiteSpace([string]$res.zh)) { $reminder.zh = [string]$res.zh }
                                if (-not [string]::IsNullOrWhiteSpace([string]$res.en)) { $reminder.en = [string]$res.en }
                                if (-not [string]::IsNullOrWhiteSpace([string]$res.audio)) {
                                    $reminder.audio = [string]$res.audio
                                    $script:ReminderTempAudio += [string]$res.audio
                                }
                            }
                        }
                    }
                }
                catch {
                    # 结果解析失败则保持气泡降级。
                }
            }
            $job.Process.Dispose()
            Remove-Item -LiteralPath $job.ResultPath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $job.RequestPath -Force -ErrorAction SilentlyContinue
        }
        catch {
            # 单个任务清理失败不影响其它任务。
        }
    }
    $script:ReminderGenJobs = $stillRunning
    if ($script:ReminderGenJobs.Count -eq 0 -and $null -ne $script:ReminderGenPollTimer) {
        $script:ReminderGenPollTimer.Stop()
    }
}

# 创建一条提醒的纯逻辑（对话框按钮与语音指令共用同一数据源）。
# 返回创建好的提醒对象；校验失败抛出异常由调用方处理。
function Add-Reminder {
    param(
        [Parameter(Mandatory)][DateTime]$FireAt,
        [Parameter(Mandatory)][string]$Text
    )

    $text = $Text.Trim()
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "想提醒自己的是什么呢？说一句提醒内容吧。"
    }
    if ($FireAt -le [DateTime]::Now) {
        throw "提醒时间已经在过去了，换一个未来的时间吧。"
    }

    $reminderId = [Guid]::NewGuid().ToString("N")
    $time = $FireAt.ToString("HH:mm")
    $reminder = [pscustomobject]@{
        id = $reminderId
        fireDate = $FireAt.ToString("o")
        time = $time
        text = $text
        zh = $text
        en = ""
        audio = ""
        fired = $false
    }
    $script:Reminders += $reminder
    Save-Reminders
    # 语音后台异步生成（气泡文本兜底），不阻塞。
    if ($script:VoiceEnabled) {
        try {
            Start-ReminderGeneration -Id $reminderId -Text $text -Time $time
        }
        catch {
            # 后台生成启动失败时，到点只显示气泡文本。
        }
    }
    return $reminder
}

# 启动一个倒计时的纯逻辑（对话框按钮与语音指令共用）。
function Start-Countdown {
    param(
        [Parameter(Mandatory)][int]$Minutes,
        [string]$Label = ""
    )

    if ($Minutes -le 0 -or $Minutes -gt 1440) {
        throw "时长需要在 1 到 1440 分钟之间。"
    }
    $script:CountdownEndsAt = [DateTime]::Now.AddMinutes($Minutes)
    $script:CountdownTotalSeconds = $Minutes * 60
    $script:CountdownLabel = $Label.Trim()
    Save-Reminders
    # 桌宠头顶常驻显示倒计时剩余时间，直到结束
    Show-CountdownBubble
}

function Show-ReminderDialog {
    $scaffold = New-FormScaffold -Title "添加提醒" -Subtitle (Get-PetText "ui.reminderDialogSubtitle") -Width 560 -Height 432 -HeaderHeight 66 -FooterHeight 80
    $dialog = $scaffold.Form
    $content = $scaffold.Content
    $innerWidth = 560 - 52
    $script:ActiveDialogForm = $dialog

    # 行1：提醒时间 + 快捷时间按钮
    $timeLabel = New-FieldLabel "提醒时间（24 小时制）"
    $timeLabel.Location = [System.Drawing.Point]::new(0, 0)

    $timeResult = New-ModernTextBox -Text ([DateTime]::Now.AddMinutes((Get-PetInt "behavior.reminderDefaultOffsetMinutes" 5))).ToString("HH:mm") -Height 42
    $timeField = $timeResult.Container
    $timeBox = $timeResult.TextBox
    $timeField.Size = [System.Drawing.Size]::new(180, 42)
    $timeField.Location = [System.Drawing.Point]::new(0, 24)

    $quickButtons = @()
    foreach ($chip in @(
        @{ Text = "15分钟后"; Minutes = 15 },
        @{ Text = "30分钟后"; Minutes = 30 },
        @{ Text = "1小时后"; Minutes = 60 }
    )) {
        $btn = New-ThemeButton -Text $chip.Text -Kind "Ghost" -Width 96 -Height 42
        $btn.Tag = [pscustomobject]@{ Minutes = $chip.Minutes }
        $quickButtons += $btn
    }
    $quickButtons[0].Location = [System.Drawing.Point]::new(192, 24)
    $quickButtons[1].Location = [System.Drawing.Point]::new(296, 24)
    $quickButtons[2].Location = [System.Drawing.Point]::new(400, 24)
    foreach ($btn in $quickButtons) {
        $btn.Add_Click({
            param($sender, $eventArgs)
            $target = [DateTime]::Now.AddMinutes([int]$sender.Tag.Minutes)
            if ($null -ne $script:ReminderDialogControls.Time.Tag -and $script:ReminderDialogControls.Time.Tag.ShowingPlaceholder) {
                $script:ReminderDialogControls.Time.Tag.ShowingPlaceholder = $false
                $script:ReminderDialogControls.Time.ForeColor = $script:Theme.Text
            }
            $script:ReminderDialogControls.Time.Text = $target.ToString("HH:mm")
        })
    }

    # 行2：提醒内容
    $contentLabel = New-FieldLabel "提醒内容"
    $contentLabel.Location = [System.Drawing.Point]::new(0, 88)

    $textResult = New-ModernTextBox -Placeholder "比如：该喝水了 / 快开会了 / 起来走走..." -Multiline $true -Height 86
    $textResult.Container.Size = [System.Drawing.Size]::new($innerWidth, 86)
    $textResult.Container.Location = [System.Drawing.Point]::new(0, 112)
    $textBox = $textResult.TextBox

    # 内联错误提示（替代原生 MessageBox）
    $errorLabel = [System.Windows.Forms.Label]::new()
    $errorLabel.Text = ""
    $errorLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $errorLabel.ForeColor = [System.Drawing.Color]::FromArgb(214, 128, 106)
    $errorLabel.AutoSize = $false
    $errorLabel.Size = [System.Drawing.Size]::new($innerWidth, 20)
    $errorLabel.Location = [System.Drawing.Point]::new(0, 206)
    $errorLabel.Visible = $false

    $hint = [System.Windows.Forms.Label]::new()
    $hint.Text = Get-PetText "ui.reminderDialogHint"
    $hint.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 8.75)
    $hint.ForeColor = $script:Theme.TextFaint
    $hint.AutoSize = $true
    $hint.Location = [System.Drawing.Point]::new(0, 230)

    $cancelButton = New-ThemeButton -Text "取消" -Kind "Secondary" -Width 96 -Height 40
    $okButton = New-ThemeButton -Text "创建提醒" -Kind "Primary" -Width 112 -Height 40
    $scaffold.Footer.Controls.AddRange(@($cancelButton, $okButton))

    $content.Controls.AddRange(@(
        $timeLabel, $timeField, $quickButtons[0], $quickButtons[1], $quickButtons[2],
        $contentLabel, $textResult.Container, $errorLabel, $hint
    ))

    $cancelButton.Add_Click({
        param($sender, $eventArgs)
        $sender.FindForm().Close()
    })
    # 不占用按钮 Tag（Set-ButtonStyle 用 Tag 存悬停配色），改用脚本变量承载控件引用。
    $script:ReminderDialogControls = @{ Time = $timeBox; Content = $textBox; Error = $errorLabel }
    $okButton.Add_Click({
        param($sender, $eventArgs)
        try {
            $controls = $script:ReminderDialogControls
            $timeBox = $controls.Time
            $textBox = $controls.Content
            $errorLabel = $controls.Error
            $errorLabel.Visible = $false
            $time = $timeBox.Text.Trim()
            if ($textBox.Tag.ShowingPlaceholder) {
                $text = ""
            }
            else {
                $text = Get-TextInputValue $textBox
            }
            if ([string]::IsNullOrWhiteSpace($time) -or $time -notmatch '^\d{1,2}:\d{2}$') {
                throw "请按 HH:mm 格式填写提醒时间，例如 14:30。"
            }
            if ([string]::IsNullOrWhiteSpace($text)) {
                throw "想提醒自己的是什么呢？填一句提醒内容吧。"
            }
            $parts = $time -split ':'
            $hh = [int]$parts[0]
            $mm = [int]$parts[1]
            if ($hh -lt 0 -or $hh -gt 23 -or $mm -lt 0 -or $mm -gt 59) {
                throw "提醒时间无效，小时 0–23、分钟 0–59。"
            }
            $fireDate = [DateTime]::Today.AddHours($hh).AddMinutes($mm)
            if ($fireDate -le [DateTime]::Now) {
                $fireDate = $fireDate.AddDays(1)
            }
            Add-Reminder -FireAt $fireDate -Text $text | Out-Null
            $sender.FindForm().Close()
            $reminderBubble = if ($script:VoiceEnabled) {
                Get-PetText "replies.reminderBubblePending" @{ time = $time; label = $text }
            }
            else {
                Get-PetText "replies.reminderBubble" @{ time = $time; label = $text }
            }
            if (-not [string]::IsNullOrWhiteSpace($reminderBubble)) {
                Show-TransientSpeechBubble -Text $reminderBubble
            }
        }
        catch {
            $script:ReminderDialogControls.Error.Text = $_.Exception.Message
            $script:ReminderDialogControls.Error.Visible = $true
        }
    })

    $dialog.ShowDialog()
    $dialog.Dispose()
    $script:ActiveDialogForm = $null
}

function Show-CountdownDialog {
    $scaffold = New-FormScaffold -Title "倒计时" -Subtitle (Get-PetText "ui.countdownDialogSubtitle") -Width 560 -Height 386 -HeaderHeight 66 -FooterHeight 80
    $dialog = $scaffold.Form
    $content = $scaffold.Content
    $innerWidth = 560 - 52
    $script:ActiveDialogForm = $dialog

    # 行1：时长 + 快捷时长按钮
    $minLabel = New-FieldLabel "时长（分钟）"
    $minLabel.Location = [System.Drawing.Point]::new(0, 0)

    $minResult = New-ModernTextBox -Text "25" -Height 42
    $minField = $minResult.Container
    $minBox = $minResult.TextBox
    $minField.Size = [System.Drawing.Size]::new(180, 42)
    $minField.Location = [System.Drawing.Point]::new(0, 24)

    $quickButtons = @()
    foreach ($chip in @(
        @{ Text = "15 分钟"; Minutes = 15 },
        @{ Text = "25 分钟"; Minutes = 25 },
        @{ Text = "45 分钟"; Minutes = 45 }
    )) {
        $btn = New-ThemeButton -Text $chip.Text -Kind "Ghost" -Width 96 -Height 42
        $btn.Tag = [pscustomobject]@{ Minutes = $chip.Minutes }
        $quickButtons += $btn
    }
    $quickButtons[0].Location = [System.Drawing.Point]::new(192, 24)
    $quickButtons[1].Location = [System.Drawing.Point]::new(296, 24)
    $quickButtons[2].Location = [System.Drawing.Point]::new(400, 24)
    foreach ($btn in $quickButtons) {
        $btn.Add_Click({
            param($sender, $eventArgs)
            if ($null -ne $script:CountdownDialogControls.Minutes.Tag -and $script:CountdownDialogControls.Minutes.Tag.ShowingPlaceholder) {
                $script:CountdownDialogControls.Minutes.Tag.ShowingPlaceholder = $false
                $script:CountdownDialogControls.Minutes.ForeColor = $script:Theme.Text
            }
            $script:CountdownDialogControls.Minutes.Text = [string]$sender.Tag.Minutes
        })
    }

    # 行2：备注
    $labelLabel = New-FieldLabel "备注（可选）"
    $labelLabel.Location = [System.Drawing.Point]::new(0, 88)

    $labelResult = New-ModernTextBox -Placeholder "比如：写周报 / 读书 / 拉伸休息" -Height 42
    $labelResult.Container.Size = [System.Drawing.Size]::new($innerWidth, 42)
    $labelResult.Container.Location = [System.Drawing.Point]::new(0, 112)
    $labelBox = $labelResult.TextBox

    $errorLabel = [System.Windows.Forms.Label]::new()
    $errorLabel.Text = ""
    $errorLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $errorLabel.ForeColor = [System.Drawing.Color]::FromArgb(214, 128, 106)
    $errorLabel.AutoSize = $false
    $errorLabel.Size = [System.Drawing.Size]::new($innerWidth, 20)
    $errorLabel.Location = [System.Drawing.Point]::new(0, 168)
    $errorLabel.Visible = $false

    $hint = [System.Windows.Forms.Label]::new()
    $hint.Text = "开始后，随时可以从菜单打开「倒计时」查看剩余进度。"
    $hint.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 8.75)
    $hint.ForeColor = $script:Theme.TextFaint
    $hint.AutoSize = $true
    $hint.Location = [System.Drawing.Point]::new(0, 192)

    $cancelButton = New-ThemeButton -Text "取消" -Kind "Secondary" -Width 96 -Height 40
    $okButton = New-ThemeButton -Text "开始专注" -Kind "Primary" -Width 112 -Height 40
    $scaffold.Footer.Controls.AddRange(@($cancelButton, $okButton))

    $content.Controls.AddRange(@(
        $minLabel, $minField, $quickButtons[0], $quickButtons[1], $quickButtons[2],
        $labelLabel, $labelResult.Container, $errorLabel, $hint
    ))

    $cancelButton.Add_Click({
        param($sender, $eventArgs)
        $sender.FindForm().Close()
    })
    # 不占用按钮 Tag（Set-ButtonStyle 用 Tag 存悬停配色），改用脚本变量承载控件引用。
    $script:CountdownDialogControls = @{ Minutes = $minBox; Label = $labelBox; Error = $errorLabel }
    $okButton.Add_Click({
        param($sender, $eventArgs)
        try {
            $minBox = $script:CountdownDialogControls.Minutes
            $labelBox = $script:CountdownDialogControls.Label
            $script:CountdownDialogControls.Error.Visible = $false
            $raw = $minBox.Text.Trim()
            if ($raw -notmatch '^\d+$') {
                throw "请输入整数分钟（1–1440）。"
            }
            $minutes = [int]$raw
            if ($minutes -le 0 -or $minutes -gt 1440) {
                throw "请输入 1 到 1440 之间的分钟数。"
            }
            Start-Countdown -Minutes $minutes -Label $labelBox.Text.Trim()
            $sender.FindForm().Close()
            $countdownBubble = if ([string]::IsNullOrWhiteSpace($script:CountdownLabel)) {
                Get-PetText "replies.countdownDialogStarted" @{ minutes = [string]$minutes }
            }
            else {
                Get-PetText "replies.countdownDialogStartedLabeled" @{ label = [string]$script:CountdownLabel; minutes = [string]$minutes }
            }
            if (-not [string]::IsNullOrWhiteSpace($countdownBubble)) {
                Show-TransientSpeechBubble -Text $countdownBubble
            }
        }
        catch {
            $script:CountdownDialogControls.Error.Text = $_.Exception.Message
            $script:CountdownDialogControls.Error.Visible = $true
        }
    })

    $dialog.ShowDialog()
    $dialog.Dispose()
    $script:ActiveDialogForm = $null
}

# 提醒管理窗口：查看所有待触发提醒（时间+内容），支持删除，也可直接添加新提醒。
function Show-ReminderManagerWindow {
    if ($null -ne $script:ReminderManagerWindow -and -not $script:ReminderManagerWindow.IsDisposed) {
        $script:ReminderManagerWindow.Show()
        $script:ReminderManagerWindow.BringToFront()
        $script:ReminderManagerWindow.Activate()
        Update-ReminderList
        return
    }

    $form = [System.Windows.Forms.Form]::new()
    $form.Text = "提醒"
    $form.ClientSize = [System.Drawing.Size]::new(580, 520)
    $form.MinimumSize = [System.Drawing.Size]::new(520, 460)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $form.BackColor = $script:Theme.Bg

    $header = New-HeaderBar -Title "提醒" -Subtitle (Get-PetText "ui.reminderManagerSubtitle") -Height 76

    $content = [System.Windows.Forms.Panel]::new()
    $content.Dock = [System.Windows.Forms.DockStyle]::Fill
    $content.Padding = [System.Windows.Forms.Padding]::new(22, 16, 22, 8)
    $content.BackColor = $script:Theme.Bg

    # 圆角卡片包裹列表
    $card = New-Card -Radius 14
    $card.Dock = [System.Windows.Forms.DockStyle]::Fill

    $list = [System.Windows.Forms.ListView]::new()
    $list.View = [System.Windows.Forms.View]::Details
    $list.FullRowSelect = $true
    $list.MultiSelect = $false
    $list.Dock = [System.Windows.Forms.DockStyle]::Fill
    $list.ForeColor = $script:Theme.Text
    $list.BackColor = $script:Theme.Surface
    $list.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $list.OwnerDraw = $true
    $list.HeaderStyle = [System.Windows.Forms.ColumnHeaderStyle]::None
    $list.HideSelection = $false
    # 借助 1px ImageList 撑高行（46px），让两列信息有呼吸感
    $rowSizingList = [System.Windows.Forms.ImageList]::new()
    $rowSizingList.ImageSize = [System.Drawing.Size]::new(1, 46)
    $list.SmallImageList = $rowSizingList
    $list.Columns.Add("时间", 118)
    $list.Columns.Add("内容", 400)
    $card.Controls.Add($list)

    $list.Add_DrawColumnHeader({
        param($sender, $e)
        $e.DrawDefault = $false
    })
    $list.Add_DrawItem({
        param($sender, $e)
        $e.DrawDefault = $false
        $item = $e.Item
        $g = $e.Graphics
        $isSelected = ($null -ne $item -and $item.Selected)
        $rowIndex = 0
        if ($null -ne $item) { $rowIndex = $item.Index }
        $backColor = if ($isSelected) { [System.Drawing.Color]::FromArgb(46, 74, 58) }
            elseif (($rowIndex % 2) -eq 1) { [System.Drawing.Color]::FromArgb(35, 49, 41) }
            else { [System.Drawing.Color]::FromArgb(31, 45, 38) }
        $back = [System.Drawing.SolidBrush]::new($backColor)
        $sepPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(43, 61, 51), 1)
        try {
            $g.FillRectangle($back, $e.Bounds)
            $g.DrawLine($sepPen, $e.Bounds.Left, $e.Bounds.Bottom - 1, $e.Bounds.Right, $e.Bounds.Bottom - 1)
        }
        finally {
            $back.Dispose()
            $sepPen.Dispose()
        }
    })
    $list.Add_DrawSubItem({
        param($sender, $e)
        $e.DrawDefault = $false
        $item = $e.Item
        $g = $e.Graphics
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        if ($e.ColumnIndex -eq 0) {
            # 时间列：雾金加粗 + 左侧金色小圆点
            $dotBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(199, 167, 107))
            try {
                $g.FillEllipse($dotBrush, $e.Bounds.X + 16, $e.Bounds.Y + [int]($e.Bounds.Height / 2) - 3, 6, 6)
            }
            finally {
                $dotBrush.Dispose()
            }
            $font = [System.Drawing.Font]::new("Microsoft YaHei UI", 10, [System.Drawing.FontStyle]::Bold)
            $brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(199, 167, 107))
            $rect = [System.Drawing.RectangleF]::new($e.Bounds.X + 32, $e.Bounds.Y, $e.Bounds.Width - 36, $e.Bounds.Height)
        }
        else {
            $font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.75)
            $brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(241, 236, 224))
            $rect = [System.Drawing.RectangleF]::new($e.Bounds.X + 10, $e.Bounds.Y, $e.Bounds.Width - 24, $e.Bounds.Height)
        }
        $colText = [string]$item.SubItems[$e.ColumnIndex].Text
        $fmt = [System.Drawing.StringFormat]::new()
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $fmt.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        $fmt.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
        try {
            $g.DrawString($colText, $font, $brush, $rect, $fmt)
        }
        finally {
            $brush.Dispose()
            $font.Dispose()
            $fmt.Dispose()
        }
    })

    # 空态：居中槲寄生小枝 + 文案（覆盖在列表上层）
    $emptyState = New-EmptyState -Title (Get-PetText "ui.reminderEmptyTitle") -Subtitle (Get-PetText "ui.reminderEmptySubtitle")
    $card.Controls.Add($emptyState)
    $emptyState.BringToFront()
    # 窗口拉伸后空态可能与卡片尺寸脱节（插画偏左的根因），Resize 时强同步铺满卡片。
    $card.Tag = $emptyState
    $card.Add_Resize({
        param($sender, $eventArgs)
        $es = $sender.Tag
        if ($null -ne $es) {
            $es.Bounds = [System.Drawing.Rectangle]::new([System.Drawing.Point]::Empty, $sender.ClientSize)
        }
    })
    Enable-DarkScrollbar -Control $list

    $content.Controls.Add($card)

    # 底部操作栏：左侧状态计数，右侧横排按钮
    $bottomPanel = [System.Windows.Forms.Panel]::new()
    $bottomPanel.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $bottomPanel.Height = 84
    $bottomPanel.BackColor = $script:Theme.Bg

    $statusLabel = [System.Windows.Forms.Label]::new()
    $statusLabel.Text = ""
    $statusLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $statusLabel.ForeColor = $script:Theme.TextFaint
    $statusLabel.AutoSize = $true
    $statusLabel.Location = [System.Drawing.Point]::new(24, 32)
    $statusLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Top

    $buttonBar = [System.Windows.Forms.FlowLayoutPanel]::new()
    $buttonBar.Width = 250
    $buttonBar.Height = 48
    $buttonBar.Location = [System.Drawing.Point]::new(322, 18)
    $buttonBar.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
    $buttonBar.WrapContents = $false
    $buttonBar.BackColor = $script:Theme.Bg
    $buttonBar.Margin = [System.Windows.Forms.Padding]::new(0)

    $addButton = New-ThemeButton -Text "添加提醒" -Kind "Primary" -Width 112 -Height 42
    $deleteButton = New-ThemeButton -Text "删除选中" -Kind "Ghost" -Width 104 -Height 42
    # RightToLeft 流向：先加入的靠右 → 主操作「添加提醒」在最右
    $buttonBar.Controls.AddRange(@($addButton, $deleteButton))

    $bottomPanel.Controls.AddRange(@($statusLabel, $buttonBar))
    # 右对齐用 Resize 事件显式定位（Top|Right 锚定在停靠面板的尺寸快照下会把按钮推出窗外）。
    # 事件处理器不捕获函数局部变量：控件引用经 Tag 传递，sender 为触发事件的面板。
    $bottomPanel.Tag = $buttonBar
    $bottomPanel.Add_Resize({
        param($sender, $eventArgs)
        $bar = $sender.Tag
        $bar.Location = [System.Drawing.Point]::new($sender.ClientSize.Width - $bar.Width - 24, 18)
    })
    $form.Controls.Add($content)
    $form.Controls.Add($bottomPanel)
    $form.Controls.Add($header)
    Enable-AppWindow -Form $form -Header $header -Radius 20 -Resizable

    $script:ReminderManagerWindow = $form
    $script:ReminderListView = $list
    $script:ReminderEmptyState = $emptyState
    $script:ReminderStatusLabel = $statusLabel

    # 删除时未选中：状态栏短暂提示（避免生硬的原生弹窗）
    $statusTimer = [System.Windows.Forms.Timer]::new()
    $statusTimer.Interval = 2400
    $statusTimer.Add_Tick({
        param($sender, $eventArgs)
        $sender.Stop()
        Update-ReminderList
    })
    $script:ReminderStatusTimer = $statusTimer

    $addButton.Add_Click({
        Show-ReminderDialog
        Update-ReminderList
        if ($null -ne $script:ReminderManagerWindow -and -not $script:ReminderManagerWindow.IsDisposed) {
            $script:ReminderManagerWindow.Activate()
        }
    })

    $deleteButton.Add_Click({
        param($sender, $eventArgs)
        if ($script:ReminderListView.SelectedItems.Count -eq 0) {
            $script:ReminderStatusLabel.Text = "先选中一条提醒，再删除"
            $script:ReminderStatusLabel.ForeColor = $script:Theme.Danger
            $script:ReminderStatusTimer.Stop()
            $script:ReminderStatusTimer.Start()
            return
        }
        $id = [string]$script:ReminderListView.SelectedItems[0].Tag
        $script:Reminders = @($script:Reminders | Where-Object { [string]$_.id -ne $id })
        Save-Reminders
        Update-ReminderList
    })

    $list.Add_MouseDoubleClick({
        param($sender, $e)
        $hit = $sender.HitTest($e.Location)
        if ($null -ne $hit.Item) {
            Show-ReminderDialog
            Update-ReminderList
        }
    })

    $form.Add_FormClosed({
        $script:ReminderManagerWindow = $null
        $script:ReminderListView = $null
        $script:ReminderEmptyState = $null
        $script:ReminderStatusLabel = $null
        if ($null -ne $script:ReminderStatusTimer) {
            $script:ReminderStatusTimer.Stop()
            $script:ReminderStatusTimer.Dispose()
            $script:ReminderStatusTimer = $null
        }
    })

    Update-ReminderList
    $form.Show()
    $form.BringToFront()
}

function Update-ReminderList {
    if ($null -eq $script:ReminderListView -or $script:ReminderListView.IsDisposed) {
        return
    }
    $script:ReminderListView.Items.Clear()
    $pending = @($script:Reminders | Where-Object { -not $_.fired } | Sort-Object { [DateTime]$_.fireDate })
    foreach ($r in $pending) {
        $item = [System.Windows.Forms.ListViewItem]::new([string]$r.time)
        $item.SubItems.Add([string]$r.text)
        $item.Tag = [string]$r.id
        $script:ReminderListView.Items.Add($item)
    }
    if ($null -ne $script:ReminderEmptyState -and -not $script:ReminderEmptyState.IsDisposed) {
        $script:ReminderEmptyState.Visible = ($pending.Count -eq 0)
    }
    if ($null -ne $script:ReminderStatusLabel -and -not $script:ReminderStatusLabel.IsDisposed) {
        if ($pending.Count -eq 0) {
            $script:ReminderStatusLabel.Text = "到点的提醒会出现在桌宠头顶的气泡里"
        }
        else {
            $script:ReminderStatusLabel.Text = "共 $($pending.Count) 条提醒 · 到点轻声唤醒你"
        }
        $script:ReminderStatusLabel.ForeColor = $script:Theme.TextFaint
    }
}

# 倒计时状态窗口：环形进度 + 大号剩余时间，可取消；无进行中倒计时时引导进入设置。
function Show-CountdownStatusWindow {
    $scaffold = New-FormScaffold -Title "倒计时" -Subtitle "专注进行中" -Width 480 -Height 404 -HeaderHeight 66 -FooterHeight 80
    $dialog = $scaffold.Form
    $content = $scaffold.Content
    $script:ActiveCountdownStatusDialog = $dialog

    # 环形进度面板（自绘圆弧 + 中央时间）
    $ringPanel = [System.Windows.Forms.Panel]::new()
    $ringPanel.Size = [System.Drawing.Size]::new(190, 190)
    $ringPanel.Location = [System.Drawing.Point]::new([int]((($dialog.ClientSize.Width - 52) - 190) / 2), 10)
    $ringPanel.BackColor = $script:Theme.Bg
    $ringPanel.Tag = [pscustomobject]@{ TimeText = "--:--"; Progress = 0.0; Caption = "剩余时间"; Accent = $true }

    $ringPanel.Add_Paint({
        param($sender, $eventArgs)
        $state = $sender.Tag
        $g = $eventArgs.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        # 轨道
        $trackPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(43, 61, 51), 10)
        try {
            $g.DrawEllipse($trackPen, 12, 12, 166, 166)
        }
        finally {
            $trackPen.Dispose()
        }
        # 进度弧（自正上方顺时针）
        if ($state.Progress -gt 0.001) {
            $sweep = [Math]::Min(360.0, 360.0 * [double]$state.Progress)
            $arcColor = if ($state.Accent) { [System.Drawing.Color]::FromArgb(199, 167, 107) } else { [System.Drawing.Color]::FromArgb(122, 176, 142) }
            $arcPen = [System.Drawing.Pen]::new($arcColor, 10)
            $arcPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
            $arcPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
            try {
                $g.DrawArc($arcPen, 12, 12, 166, 166, -90, [float]$sweep)
            }
            finally {
                $arcPen.Dispose()
            }
        }
        # 中央时间
        $timeFont = [System.Drawing.Font]::new("Segoe UI", 27, [System.Drawing.FontStyle]::Bold)
        $timeColor = if ($state.Accent) { [System.Drawing.Color]::FromArgb(199, 167, 107) } else { [System.Drawing.Color]::FromArgb(156, 148, 128) }
        $timeBrush = [System.Drawing.SolidBrush]::new($timeColor)
        $capFont = [System.Drawing.Font]::new("Microsoft YaHei UI", 8.75)
        $capBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(140, 148, 132))
        $fmt = [System.Drawing.StringFormat]::new()
        $fmt.Alignment = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        try {
            $timeRect = [System.Drawing.RectangleF]::new(0, 62, 190, 58)
            $g.DrawString($state.TimeText, $timeFont, $timeBrush, $timeRect, $fmt)
            $capRect = [System.Drawing.RectangleF]::new(0, 122, 190, 24)
            $g.DrawString($state.Caption, $capFont, $capBrush, $capRect, $fmt)
        }
        finally {
            $timeFont.Dispose()
            $timeBrush.Dispose()
            $capFont.Dispose()
            $capBrush.Dispose()
            $fmt.Dispose()
        }
    })

    # 倒计时名称
    $nameLabel = [System.Windows.Forms.Label]::new()
    $nameLabel.Text = ""
    $nameLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 10.5)
    $nameLabel.ForeColor = $script:Theme.TextDim
    $nameLabel.AutoSize = $false
    $nameLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $nameLabel.Size = [System.Drawing.Size]::new($content.Width - $content.Padding.Horizontal, 28)
    $nameLabel.Location = [System.Drawing.Point]::new(0, 208)
    $nameLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right

    $cancelButton = New-ThemeButton -Text "取消倒计时" -Kind "Danger" -Width 118 -Height 40
    $closeButton = New-ThemeButton -Text "关闭" -Kind "Secondary" -Width 96 -Height 40
    $setupButton = New-ThemeButton -Text "设置倒计时" -Kind "Primary" -Width 118 -Height 40
    $scaffold.Footer.Controls.AddRange(@($closeButton, $cancelButton, $setupButton))

    $content.Controls.AddRange(@($ringPanel, $nameLabel))

    function Update-CountdownRing {
        $active = ($null -ne $script:CountdownEndsAt -and $script:CountdownEndsAt -gt [DateTime]::Now)
        if (-not $active) {
            $nameLabel.Text = "当前没有进行中的倒计时"
            $ringPanel.Tag.TimeText = "—"
            $ringPanel.Tag.Progress = 0.0
            $ringPanel.Tag.Caption = Get-PetText "ui.countdownCaption"
            $ringPanel.Tag.Accent = $false
            $cancelButton.Visible = $false
            $setupButton.Visible = $true
            $ringPanel.Invalidate()
            return "idle"
        }
        $remaining = $script:CountdownEndsAt - [DateTime]::Now
        if ($remaining.TotalSeconds -le 0) {
            $nameLabel.Text = ""
            $ringPanel.Tag.TimeText = "00:00"
            $ringPanel.Tag.Progress = 1.0
            $ringPanel.Tag.Caption = "时间到 · 辛苦啦"
            $ringPanel.Tag.Accent = $false
            $cancelButton.Visible = $false
            $setupButton.Visible = $true
            $ringPanel.Invalidate()
            return "done"
        }
        $total = if ($null -ne $script:CountdownTotalSeconds -and $script:CountdownTotalSeconds -gt 0) { [double]$script:CountdownTotalSeconds } else { [Math]::Max(1.0, $remaining.TotalSeconds) }
        $nameLabel.Text = if ([string]::IsNullOrWhiteSpace($script:CountdownLabel)) { "专注时段" } else { $script:CountdownLabel }
        $ringPanel.Tag.TimeText = [string]::Format("{0:00}:{1:00}", [int]$remaining.TotalMinutes, $remaining.Seconds)
        $ringPanel.Tag.Progress = [Math]::Min(1.0, [Math]::Max(0.0, $remaining.TotalSeconds / $total))
        $ringPanel.Tag.Caption = "剩余时间"
        $ringPanel.Tag.Accent = $true
        $cancelButton.Visible = $true
        $setupButton.Visible = $false
        $ringPanel.Invalidate()
        return "running"
    }

    $cancelButton.Add_Click({
        param($sender, $eventArgs)
        $script:CountdownEndsAt = $null
        $script:CountdownLabel = ""
        $script:CountdownTotalSeconds = $null
        Save-Reminders
        Hide-CountdownBubble
        Update-CountdownRing | Out-Null
    })

    $closeButton.Add_Click({
        param($sender, $eventArgs)
        $sender.FindForm().Close()
    })

    $setupButton.Add_Click({
        Show-CountdownDialog
        Update-CountdownRing | Out-Null
    })

    $timer = [System.Windows.Forms.Timer]::new()
    $timer.Interval = 500
    $timer.Add_Tick({
        try {
            $state = Update-CountdownRing
            if ($state -ne "running") {
                $timer.Stop()
            }
        }
        catch {
            $timer.Stop()
        }
    })
    $timer.Start()

    $dialog.Add_FormClosed({
        $timer.Stop()
        $timer.Dispose()
        $script:ActiveCountdownStatusDialog = $null
    })

    Update-CountdownRing | Out-Null
    $dialog.ShowDialog()
    $dialog.Dispose()
    $script:ActiveDialogForm = $null
}

function Get-WavDurationMilliseconds {
    param([byte[]]$Bytes)

    if ($null -eq $Bytes -or $Bytes.Length -lt 44) {
        return 0
    }
    try {
        $offset = 12
        $channels = 0
        $sampleRate = 0
        $bitsPerSample = 0
        $dataSize = 0
        while ($offset + 8 -le $Bytes.Length) {
            $chunkId = [System.Text.Encoding]::ASCII.GetString($Bytes, $offset, 4)
            $chunkSize = [BitConverter]::ToUInt32($Bytes, $offset + 4)
            if ($chunkId -eq "fmt " -and $offset + 24 -le $Bytes.Length) {
                $channels = [BitConverter]::ToUInt16($Bytes, $offset + 10)
                $sampleRate = [BitConverter]::ToUInt32($Bytes, $offset + 12)
                $bitsPerSample = [BitConverter]::ToUInt16($Bytes, $offset + 22)
            }
            elseif ($chunkId -eq "data") {
                $dataSize = $chunkSize
                break
            }
            $offset += 8 + [int]$chunkSize
            if ($chunkSize % 2 -eq 1) {
                $offset++
            }
        }
        if ($channels -gt 0 -and $sampleRate -gt 0 -and $bitsPerSample -gt 0 -and $dataSize -gt 0) {
            $bytesPerSecond = $sampleRate * $channels * ($bitsPerSample / 8)
            return [int][Math]::Round(($dataSize / $bytesPerSecond) * 1000)
        }
    }
    catch {
        # Fall through to the estimate.
    }
    return 0
}

function Clear-GeneratedSpeechCache {
    $targets = @(
        (Join-Path $env:TEMP "$($script:TempFilePrefix)-speech.wav")
    )
    $targets += @(
        Get-ChildItem -LiteralPath $env:TEMP -Filter "$($script:TempFilePrefix)-speech-*.wav" -File -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName }
    )
    foreach ($target in $targets) {
        if (Test-Path -LiteralPath $target) {
            try {
                [System.IO.File]::Delete($target)
            }
            catch {
                # Temporary cache cleanup is best effort.
            }
        }
    }
}

function Load-VoiceLibrary {
    $script:VoiceLibrary = @()
    if (-not (Test-Path -LiteralPath $script:VoiceLibraryPath)) {
        return
    }
    try {
        $data = [System.IO.File]::ReadAllText(
            $script:VoiceLibraryPath,
            [System.Text.Encoding]::UTF8
        ) | ConvertFrom-Json
        $script:VoiceLibrary = @($data.items)
        $script:VoiceLibraryModelId = [string]$data.modelId
    }
    catch {
        $script:VoiceLibrary = @()
    }
}

function Get-VoiceLibraryEntries {
    param([string]$Category)
    return @(
        $script:VoiceLibrary |
            Where-Object { $_.category -eq $Category }
    )
}

function Get-RandomVoiceLibraryEntry {
    param([string]$Category)

    $entries = @(Get-VoiceLibraryEntries -Category $Category)
    if ($entries.Count -eq 0) {
        return $null
    }
    $available = @($entries | Where-Object { -not $script:RecentVoiceLibraryIds.ContainsKey($_.id) })
    if ($available.Count -eq 0) {
        foreach ($entry in $entries) {
            $script:RecentVoiceLibraryIds.Remove($entry.id) | Out-Null
        }
        $available = $entries
    }
    $selected = $available[$script:Random.Next($available.Count)]
    $script:RecentVoiceLibraryIds[[string]$selected.id] = $true
    return $selected
}

function Play-VoiceLibraryEntry {
    param([object]$Entry, [string]$Kind = "chat")

    if ($null -eq $Entry) {
        return 0
    }
    $entryEn = [string]$Entry.en
    $entryZh = [string]$Entry.zh
    $speechMode = Get-PetLanguageMode
    $spoken = if ($speechMode -eq "zh") { $entryZh } else { $entryEn }
    $audioRel = [string]$Entry.audio
    $audioPath = if (-not [string]::IsNullOrWhiteSpace($audioRel)) { Join-Path $script:VoiceLibraryRoot $audioRel } else { "" }
    $hasAudio = (-not [string]::IsNullOrWhiteSpace($audioPath)) -and (Test-Path -LiteralPath $audioPath)
    if (-not $script:VoiceEnabled) {
        if (-not [string]::IsNullOrWhiteSpace($entryZh)) {
            Show-TransientSpeechBubble -Text $entryZh
            return 2200
        }
        return 0
    }
    if (-not $hasAudio) {
        # 没有预录音频：有音色模型就现场合成（外语模式读外语原文，中文模式读中文），否则只显示文字气泡。
        $models = @(Get-VoiceModels)
        if ($models.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($spoken)) {
            if ($speechMode -eq "zh") {
                Speak-Text -Text $entryZh -Chinese $entryZh -Kind $Kind -ChineseOnly
            }
            else {
                Speak-Text -Text $entryEn -English $entryEn -Chinese $entryZh -Kind $Kind
            }
            return [Math]::Max(2600, [Math]::Min(12000, ([int]($spoken.Length * 130)) + 800))
        }
        if (-not [string]::IsNullOrWhiteSpace($entryZh)) {
            Show-TransientSpeechBubble -Text $entryZh
            return 2200
        }
        return 0
    }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($audioPath)
        $duration = Get-WavDurationMilliseconds -Bytes $bytes
        if ($duration -le 0) {
            $duration = 2500
        }
        if ($null -ne $script:CurrentVoicePlayer) {
            $script:CurrentVoicePlayer.Dispose()
        }
        $player = [System.Media.SoundPlayer]::new($audioPath)
        $script:CurrentVoicePlayer = $player
        $player.Play()
        $zhText = if (-not [string]::IsNullOrWhiteSpace($entryZh)) { $entryZh } else { $entryEn }
        Start-SpeechReveal `
            -English $entryEn `
            -Chinese $zhText `
            -DurationMilliseconds $duration `
            -Kind $Kind `
            -ChineseOnly:($speechMode -eq "zh")
        return $duration
    }
    catch {
        return 0
    }
}

function Start-FarewellAndClose {
    if ($script:FarewellPending) {
        return
    }
    $script:FarewellPending = $true
    Hide-QuickInput
    $entry = Get-RandomVoiceLibraryEntry -Category "farewell"
    if (-not $script:VoiceEnabled -or $null -eq $entry) {
        # 声音关闭或无语音条目时，仍以文字气泡告别，让人感受到槲寄生的告别。
        if ($null -ne $entry) {
            Show-TransientSpeechBubble -Text $entry.zh
            $script:CloseAfterFarewellTimer.Interval = 2000
        }
        else {
            $farewellFallback = Get-PetText "replies.farewellFallback"
            if (-not [string]::IsNullOrWhiteSpace($farewellFallback)) {
                Show-TransientSpeechBubble -Text $farewellFallback
            }
            $script:CloseAfterFarewellTimer.Interval = 1500
        }
        $script:CloseAfterFarewellTimer.Start()
        return
    }
    $duration = Play-VoiceLibraryEntry -Entry $entry
    if ($duration -le 0) {
        $script:AllowClose = $true
        $script:Form.Close()
        return
    }
    $script:CloseAfterFarewellTimer.Interval = [Math]::Max(800, $duration + 700)
    $script:CloseAfterFarewellTimer.Start()
}

function Invoke-VoiceFallback {
    # 语音模型不可用时：只显示气泡，不朗读，绝不用系统语音。
    $script:VoiceUnavailable = $true
    if ($script:SpeechBubblePhase -ne "english" -and $script:SpeechBubblePhase -ne "chinese" -and $script:SpeechBubblePhase -ne "chineseOnly") {
        Start-SpeechReveal `
            -English $script:PendingSpeechEnglish `
            -Chinese $script:PendingSpeechChinese `
            -Kind ([string]$script:PendingSpeechKind) `
            -ChineseOnly:([bool]$script:PendingSpeechChineseOnly)
    }
    Finish-SpeechPlayback
    # 静音兜底：不再弹托盘气泡（气泡会触发 Windows 提示音），只更新聊天状态文字。
    if ($null -ne $script:ChatStatusLabel -and -not $script:ChatStatusLabel.IsDisposed) {
        $notReadyText = Get-PetText "replies.voiceNotReady"
        if (-not [string]::IsNullOrWhiteSpace($notReadyText)) {
            $script:ChatStatusLabel.Text = $notReadyText
        }
    }
}

function Stop-VoiceSynthesisRequest {
    $script:VoicePollTimer.Stop()
    if ($null -ne $script:VoiceHttpContent) {
        $script:VoiceHttpContent.Dispose()
        $script:VoiceHttpContent = $null
    }
    if ($null -ne $script:VoiceHttpClient) {
        $script:VoiceHttpClient.Dispose()
        $script:VoiceHttpClient = $null
    }
    $script:VoiceHttpTask = $null
}

function Start-VoiceSynthesisRequest {
    param([string]$Text)

    $request = Get-GptSoVitsSpeechRequest -Text $Text
    if ($null -eq $request) {
        throw "没有可用的声音模型。"
    }
    Stop-VoiceSynthesisRequest
    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(120)
    $content = [System.Net.Http.StringContent]::new(
        $request.Body,
        [System.Text.UTF8Encoding]::new($false),
        "application/json"
    )
    $script:VoiceHttpClient = $client
    $script:VoiceHttpContent = $content
    $script:VoiceHttpTask = $client.PostAsync($request.Uri, $content)
    $script:VoicePollTimer.Start()
}

function Speak-Text {
    param(
        [string]$Text,
        [string]$English = "",
        [string]$Chinese = "",
        [string]$Kind = "chat",
        [switch]$ChineseOnly
    )

    $script:PendingSpeechKind = $Kind
    $script:PendingSpeechChineseOnly = [bool]$ChineseOnly
    if ($ChineseOnly) {
        $script:PendingSpeechEnglish = ""
        $script:PendingSpeechChinese = if ([string]::IsNullOrWhiteSpace($Chinese)) { $Text } else { $Chinese }
        if ([string]::IsNullOrWhiteSpace($Text)) { $Text = $script:PendingSpeechChinese }
    }
    else {
        $script:PendingSpeechEnglish = if ([string]::IsNullOrWhiteSpace($English)) { $Text } else { $English }
        $script:PendingSpeechChinese = $Chinese
    }

    if (-not $script:VoiceEnabled -or [string]::IsNullOrWhiteSpace($Text)) {
        Start-SpeechReveal -English $script:PendingSpeechEnglish -Chinese $script:PendingSpeechChinese -Kind $Kind -ChineseOnly:$ChineseOnly
        return
    }
    $script:LastSpeechText = $Text
    $script:VoiceRetryAttempted = $false

    try {
        Start-VoiceSynthesisRequest -Text $Text
    }
    catch {
        Invoke-VoiceFallback
    }
}

$script:VoicePollTimer.Add_Tick({
    if ($null -eq $script:VoiceHttpTask -or -not $script:VoiceHttpTask.IsCompleted) {
        return
    }

    $task = $script:VoiceHttpTask
    $client = $script:VoiceHttpClient
    $content = $script:VoiceHttpContent
    $script:VoicePollTimer.Stop()
    try {
        $response = $task.GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) {
            throw "语音服务返回 $([int]$response.StatusCode)。"
        }
        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $target = Join-Path $env:TEMP "$($script:TempFilePrefix)-speech.wav"
        [System.IO.File]::WriteAllBytes($target, $bytes)
        if ($null -ne $script:CurrentVoicePlayer) {
            $script:CurrentVoicePlayer.Dispose()
        }
        $player = [System.Media.SoundPlayer]::new($target)
        $script:CurrentVoicePlayer = $player
        $player.Play()
        $durationMilliseconds = Get-WavDurationMilliseconds -Bytes $bytes
        if ($durationMilliseconds -le 0) {
            $durationMilliseconds = [Math]::Max(1500, [int]($script:LastSpeechText.Length * 70))
        }
        Start-SpeechReveal `
            -English $script:PendingSpeechEnglish `
            -Chinese $script:PendingSpeechChinese `
            -DurationMilliseconds $durationMilliseconds `
            -Kind ([string]$script:PendingSpeechKind) `
            -ChineseOnly:([bool]$script:PendingSpeechChineseOnly)
        $response.Dispose()
    }
    catch {
        # 第一次失败（服务可能还在加载）静默重试一次，不发出任何系统提示音。
        if (-not $script:VoiceRetryAttempted -and -not [string]::IsNullOrWhiteSpace([string]$script:LastSpeechText)) {
            $script:VoiceRetryAttempted = $true
            if ($null -ne $script:VoiceRetryTimer) {
                $script:VoiceRetryTimer.Dispose()
            }
            $script:VoiceRetryStarted = $false
            $script:VoiceRetryDeadline = [DateTime]::UtcNow.AddSeconds(12)
            $retryTimer = [System.Windows.Forms.Timer]::new()
            # 语音服务首次启动需要几秒加载模型：先启动一次，然后轮询端口，就绪后再发请求。
            $retryTimer.Interval = 400
            $retryTimer.Add_Tick({
                param($retrySender, $retryArgs)
                try {
                    if (-not [bool]$script:VoiceRetryStarted) {
                        $script:VoiceRetryStarted = $true
                        Ensure-VoiceApi
                    }
                    if (-not (Test-VoiceApiReady)) {
                        if ([DateTime]::UtcNow -lt [DateTime]$script:VoiceRetryDeadline) {
                            return
                        }
                    }
                    else {
                        if (-not [string]::IsNullOrWhiteSpace([string]$script:LastSpeechText)) {
                            Start-VoiceSynthesisRequest -Text $script:LastSpeechText
                            $retrySender.Stop()
                            $retrySender.Dispose()
                            return
                        }
                    }
                }
                catch {
                    # 重试仍失败则走静音兜底。
                }
                $retrySender.Stop()
                $retrySender.Dispose()
                Invoke-VoiceFallback
            })
            $script:VoiceRetryTimer = $retryTimer
            $retryTimer.Start()
        }
        else {
            Invoke-VoiceFallback
        }
    }
    finally {
        if ($null -ne $content) {
            $content.Dispose()
        }
        if ($null -ne $client) {
            $client.Dispose()
        }
        $script:VoiceHttpClient = $null
        $script:VoiceHttpContent = $null
        $script:VoiceHttpTask = $null
    }
})

$script:OpeningGreetingTimer.Add_Tick({
    $script:OpeningGreetingTimer.Stop()
    if ($script:OpeningGreetingPlayed) {
        return
    }
    $script:OpeningGreetingPlayed = $true
    $entry = Get-RandomVoiceLibraryEntry -Category "opening"
    if ($null -eq $entry) {
        return
    }
    if (-not $script:VoiceEnabled) {
        # 声音关闭时仍以文字气泡问候，让槲寄生不至于无声无息。
        Show-TransientSpeechBubble -Text $entry.zh
        return
    }
    if (Play-VoiceLibraryEntry -Entry $entry) {
        # 播放成功后无需额外处理。
    }
})

$script:CloseAfterFarewellTimer.Add_Tick({
    $script:CloseAfterFarewellTimer.Stop()
    $script:AllowClose = $true
    $script:Form.Close()
})

function Get-VoiceModels {
    if (-not (Test-Path -LiteralPath $script:VoiceModelsDirectory)) {
        return @()
    }

    $models = @()
    foreach ($directory in Get-ChildItem -LiteralPath $script:VoiceModelsDirectory -Directory) {
        $configPath = Join-Path $directory.FullName "model.json"
        if (-not (Test-Path -LiteralPath $configPath)) {
            continue
        }
        try {
            $model = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
            if ([string]::IsNullOrWhiteSpace([string]$model.apiUrl)) {
                $model | Add-Member -NotePropertyName apiUrl -NotePropertyValue "http://127.0.0.1:$script:VoicePort" -Force
            }
            $model | Add-Member -NotePropertyName basePath -NotePropertyValue $directory.FullName -Force
            $models += $model
        }
        catch {
            # Skip malformed model profiles.
        }
    }
    return $models
}

function Show-VoiceModelImportDialog {
    # 轻量语音引擎（piper/VITS）：导入 .onnx 模型 + 配套 .onnx.json，复制到 voice-lite 后立即生效。
    $liteDir = Join-Path $PSScriptRoot "voice-lite"
    [System.IO.Directory]::CreateDirectory($liteDir) | Out-Null

    $scaffold = New-FormScaffold -Title "导入声音模型" -Subtitle "选择 .onnx 模型与配套 .onnx.json，导入即生效" -Width 660 -Height 350 -HeaderHeight 66 -FooterHeight 80
    $dialog = $scaffold.Form
    $content = $scaffold.Content
    $fieldWidth = 660 - 54 - 84 - 10
    $script:ActiveDialogForm = $dialog

    $modelLabel = New-FieldLabel "模型文件 (.onnx)"
    $modelLabel.Location = [System.Drawing.Point]::new(0, 0)
    $modelResult = New-ModernTextBox -Height 38
    $modelBox = $modelResult.TextBox
    $modelResult.Container.Size = [System.Drawing.Size]::new($fieldWidth, 38)
    $modelResult.Container.Location = [System.Drawing.Point]::new(0, 20)
    $modelBrowse = New-ThemeButton -Text "浏览" -Kind "Ghost" -Width 84 -Height 38
    $modelBrowse.Location = [System.Drawing.Point]::new($fieldWidth + 10, 20)
    $modelBrowse.Add_Click({
        param($sender, $eventArgs)
        $ofd = [System.Windows.Forms.OpenFileDialog]::new()
        $ofd.Filter = "语音模型 (*.onnx)|*.onnx|所有文件 (*.*)|*.*"
        if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $script:VoiceImportControls.Model.Text = $ofd.FileName
            # 同名配置自动填充：xxx.onnx -> xxx.onnx.json（配置框为空时才覆盖）
            $guess = $ofd.FileName + ".json"
            if ([string]::IsNullOrWhiteSpace($script:VoiceImportControls.Config.Text) -and (Test-Path -LiteralPath $guess)) {
                $script:VoiceImportControls.Config.Text = $guess
            }
        }
        $ofd.Dispose()
    })

    $configLabel = New-FieldLabel "模型配置 (.onnx.json)"
    $configLabel.Location = [System.Drawing.Point]::new(0, 68)
    $configResult = New-ModernTextBox -Height 38
    $configBox = $configResult.TextBox
    $configResult.Container.Size = [System.Drawing.Size]::new($fieldWidth, 38)
    $configResult.Container.Location = [System.Drawing.Point]::new(0, 88)
    $configBrowse = New-ThemeButton -Text "浏览" -Kind "Ghost" -Width 84 -Height 38
    $configBrowse.Location = [System.Drawing.Point]::new($fieldWidth + 10, 88)
    $configBrowse.Add_Click({
        param($sender, $eventArgs)
        $ofd = [System.Windows.Forms.OpenFileDialog]::new()
        $ofd.Filter = "模型配置 (*.json)|*.json|所有文件 (*.*)|*.*"
        if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $script:VoiceImportControls.Config.Text = $ofd.FileName }
        $ofd.Dispose()
    })

    $content.Controls.AddRange(@(
        $modelLabel, $modelResult.Container, $modelBrowse,
        $configLabel, $configResult.Container, $configBrowse
    ))

    $hint = New-FieldLabel "选择 .onnx 时会自动带出同名的 .onnx.json；导入会替换 voice-lite 里的当前模型（旧文件自动备份为 .bak）。"
    $hint.Location = [System.Drawing.Point]::new(0, 146)
    $hint.AutoSize = $true
    $hint.MaximumSize = [System.Drawing.Size]::new($fieldWidth + 94, 0)
    $content.Controls.Add($hint)

    $cancelButton = New-ThemeButton -Text "取消" -Kind "Secondary" -Width 96 -Height 40
    $importButton = New-ThemeButton -Text "导入并应用" -Kind "Primary" -Width 118 -Height 40
    $scaffold.Footer.Controls.AddRange(@($cancelButton, $importButton))

    $cancelButton.Add_Click({
        param($sender, $eventArgs)
        $sender.FindForm().Close()
    })

    $script:VoiceImportControls = @{
        Model = $modelBox
        Config = $configBox
        Dir = $liteDir
    }
    $importButton.Add_Click({
        param($sender, $eventArgs)
        try {
            $controls = $script:VoiceImportControls
            $modelPath = $controls.Model.Text.Trim()
            $configPath = $controls.Config.Text.Trim()
            $liteDir = [string]$controls.Dir
            if ([string]::IsNullOrWhiteSpace($modelPath)) {
                throw "请选择模型文件（.onnx）。"
            }
            if ([string]::IsNullOrWhiteSpace($configPath)) {
                $configPath = $modelPath + ".json"
            }
            foreach ($f in @($modelPath, $configPath)) {
                if (-not (Test-Path -LiteralPath $f)) {
                    throw "文件不存在：$f"
                }
            }
            if ([System.IO.Path]::GetExtension($modelPath).ToLowerInvariant() -ne ".onnx") {
                throw "模型文件必须是 .onnx。"
            }
            if ([System.IO.Path]::GetExtension($configPath).ToLowerInvariant() -ne ".json") {
                throw "配置文件必须是 .json（.onnx.json）。"
            }
            $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
            foreach ($name in @("model.onnx", "model.onnx.json")) {
                $existing = Join-Path $liteDir $name
                if (Test-Path -LiteralPath $existing) {
                    [System.IO.File]::Copy($existing, "$existing.bak-$stamp", $true)
                }
            }
            [System.IO.File]::Copy($modelPath, (Join-Path $liteDir "model.onnx"), $true)
            [System.IO.File]::Copy($configPath, (Join-Path $liteDir "model.onnx.json"), $true)

            # 同步 voice-models 里的档案，保证列表里仍然只有“槲寄生”这一个音色。
            $modelId = [string]$script:PetProfile["modelId"]
            if ([string]::IsNullOrWhiteSpace($modelId)) { $modelId = "hujisheng-v1" }
            $modelDir = Join-Path $script:VoiceModelsDirectory $modelId
            [System.IO.Directory]::CreateDirectory($modelDir) | Out-Null
            $profilePath = Join-Path $modelDir "model.json"
            $profile = [ordered]@{}
            if (Test-Path -LiteralPath $profilePath) {
                try {
                    $existingProfile = Get-Content -Raw -LiteralPath $profilePath | ConvertFrom-Json
                    foreach ($p in $existingProfile.PSObject.Properties) {
                        $profile[$p.Name] = $p.Value
                    }
                }
                catch {
                    # 旧档案损坏时直接重建。
                }
            }
            $profile["id"] = $modelId
            $profile["displayName"] = $script:PetName
            $profile["engine"] = "piper"
            $profile["modelFile"] = "model.onnx"
            $profile["configFile"] = "model.onnx.json"
            $profile["apiUrl"] = "http://127.0.0.1:$script:VoicePort"
            if (-not $profile.Contains("referenceAudio")) { $profile["referenceAudio"] = "reference.wav" }
            if (-not $profile.Contains("referenceText")) { $profile["referenceText"] = "reference.txt" }
            $speechCode = Get-PetSpeechLanguageCode
            if (-not $profile.Contains("referenceLanguage")) { $profile["referenceLanguage"] = $speechCode }
            $profile["targetLanguage"] = $speechCode
            $profile | ConvertTo-Json | Set-Content -LiteralPath $profilePath -Encoding UTF8

            $script:ActiveVoiceModel = Get-VoiceModels | Select-Object -First 1
            Save-Settings
            $sender.FindForm().Close()
            Restart-VoiceApi
            [System.Windows.Forms.MessageBox]::Show("声音模型已导入并应用。`n模型：$([System.IO.Path]::GetFileName($modelPath))", "导入声音模型") | Out-Null
        }
        catch {
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "导入失败", "OK", "Error") | Out-Null
        }
    })

    $dialog.ShowDialog()
    $dialog.Dispose()
    $script:ActiveDialogForm = $null
}

function Restart-VoiceApi {
    if ($null -eq $script:ActiveVoiceModel) {
        return
    }
    $runtimeRoot = Join-Path $PSScriptRoot "voice-runtime"
    [System.IO.Directory]::CreateDirectory($runtimeRoot) | Out-Null
    [System.IO.File]::WriteAllText(
        (Join-Path $runtimeRoot "active-model.txt"),
        [string]$script:ActiveVoiceModel.id,
        [System.Text.UTF8Encoding]::new($false)
    )
    $stopper = Join-Path $PSScriptRoot "stop-voice-api.ps1"
    if (Test-Path -LiteralPath $stopper) {
        Start-Process `
            -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
            -ArgumentList @("-NoProfile", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-File", $stopper) `
            -WindowStyle Hidden | Out-Null
    }
    Start-Sleep -Milliseconds 600
    Ensure-VoiceApi
}

function Test-VoiceApiReady {
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync("127.0.0.1", $script:VoicePort)
        return $task.Wait(300) -and $client.Connected
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

function Ensure-VoiceApi {
    if (Test-VoiceApiReady) {
        $activeFile = Join-Path $PSScriptRoot "voice-runtime\active-model.txt"
        $activeId = if (Test-Path -LiteralPath $activeFile) { (Get-Content -Raw -LiteralPath $activeFile).Trim() } else { "" }
        if ($null -eq $script:ActiveVoiceModel -or $activeId -eq [string]$script:ActiveVoiceModel.id) {
            return
        }
        $stopper = Join-Path $PSScriptRoot "stop-voice-api.ps1"
        if (Test-Path -LiteralPath $stopper) {
            Start-Process `
                -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
                -ArgumentList @("-NoProfile", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-File", $stopper) `
                -WindowStyle Hidden | Out-Null
        }
        Start-Sleep -Milliseconds 600
    }

    $starter = Join-Path $PSScriptRoot "start-voice-api.ps1"
    if (Test-Path -LiteralPath $starter) {
        & $starter | Out-Null
    }
}

function Update-OverlayPositions {
    $area = Get-WorkArea

    if ($null -ne $script:QuickInputForm -and $script:QuickInputVisible) {
        $quickLeft = $script:Form.Left + [int](($script:Form.Width - $script:QuickInputForm.Width) / 2)
        $quickTop = $script:Form.Top + $script:Form.Height + 8
        if ($quickTop + $script:QuickInputForm.Height -gt $area.Bottom - 6) {
            $quickTop = $script:Form.Top - $script:QuickInputForm.Height - 8
        }
        $quickLeft = [Math]::Max($area.Left + 6, [Math]::Min($quickLeft, $area.Right - $script:QuickInputForm.Width - 6))
        $quickTop = [Math]::Max($area.Top + 6, [Math]::Min($quickTop, $area.Bottom - $script:QuickInputForm.Height - 6))
        $script:QuickInputForm.Location = [System.Drawing.Point]::new($quickLeft, $quickTop)
    }

    if ($null -ne $script:SpeechBubbleForm -and $script:SpeechBubbleForm.Visible) {
        $bubbleLeft = $script:Form.Left + [int](($script:Form.Width - $script:SpeechBubbleForm.Width) / 2)
        $bubbleTop = $script:Form.Top - $script:SpeechBubbleForm.Height - 10
        if ($bubbleTop -lt $area.Top + 6) {
            $bubbleTop = $script:Form.Top + $script:Form.Height + 8
            if ($null -ne $script:QuickInputForm -and $script:QuickInputVisible) {
                $bubbleTop = $script:QuickInputForm.Bottom + 8
            }
        }
        $bubbleLeft = [Math]::Max($area.Left + 6, [Math]::Min($bubbleLeft, $area.Right - $script:SpeechBubbleForm.Width - 6))
        $bubbleTop = [Math]::Max($area.Top + 6, [Math]::Min($bubbleTop, $area.Bottom - $script:SpeechBubbleForm.Height - 6))
        $script:SpeechBubbleForm.Location = [System.Drawing.Point]::new($bubbleLeft, $bubbleTop)
    }

    # 待办气泡同样随桌宠移动，保持相对位置不变。
    if ($null -ne $script:TodoBubbleForm -and -not $script:TodoBubbleForm.IsDisposed -and $script:TodoBubbleForm.Visible) {
        $todoWidth = $script:TodoBubbleForm.Width
        $todoHeight = $script:TodoBubbleForm.Height
        $todoLeft = $script:Form.Left + [int](($script:Form.Width - $todoWidth) / 2)
        $todoTop = $script:Form.Top - $todoHeight - 10
        if ($todoTop -lt $area.Top + 6) {
            $todoTop = $script:Form.Top + $script:Form.Height + 8
        }
        $todoLeft = [Math]::Max($area.Left + 6, [Math]::Min($todoLeft, $area.Right - $todoWidth - 6))
        $todoTop = [Math]::Max($area.Top + 6, [Math]::Min($todoTop, $area.Bottom - $todoHeight - 6))
        $script:TodoBubbleForm.Location = [System.Drawing.Point]::new($todoLeft, $todoTop)
    }

    # 倒计时常驻气泡：默认贴头顶上方；说话气泡也在上方时则再往上错开一层。
    if ($null -ne $script:CountdownBubbleForm -and -not $script:CountdownBubbleForm.IsDisposed -and $script:CountdownBubbleForm.Visible) {
        $cdWidth = $script:CountdownBubbleForm.Width
        $cdHeight = $script:CountdownBubbleForm.Height
        $cdLeft = $script:Form.Left + [int](($script:Form.Width - $cdWidth) / 2)
        $cdTop = $script:Form.Top - $cdHeight - 10
        if ($null -ne $script:SpeechBubbleForm -and $script:SpeechBubbleForm.Visible -and $script:SpeechBubbleForm.Bottom -le $script:Form.Top) {
            $cdTop = $script:SpeechBubbleForm.Top - $cdHeight - 6
        }
        if ($cdTop -lt $area.Top + 6) {
            $cdTop = $script:Form.Top + $script:Form.Height + 8
        }
        $cdLeft = [Math]::Max($area.Left + 6, [Math]::Min($cdLeft, $area.Right - $cdWidth - 6))
        $cdTop = [Math]::Max($area.Top + 6, [Math]::Min($cdTop, $area.Bottom - $cdHeight - 6))
        $script:CountdownBubbleForm.Location = [System.Drawing.Point]::new($cdLeft, $cdTop)
    }
}

function Show-QuickInput {
    if (-not $script:QuickInputVisible) {
        $script:QuickInputPinned = $false
    }
    if ($null -eq $script:QuickInputForm -or $script:QuickInputForm.IsDisposed) {
        $quickScale = Get-OverlayScale
        $quickWidth = [int][Math]::Round(330 * $quickScale)
        $quickHeight = [int][Math]::Round(48 * $quickScale)
        $form = [PetOverlayForm]::new()
        $form.ClientSize = [System.Drawing.Size]::new($quickWidth, $quickHeight)
        $form.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)

        $panel = [System.Windows.Forms.Panel]::new()
        $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $panel.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $panel.Padding = [System.Windows.Forms.Padding]::new(5, 5, 5, 5)

        $inputResult = New-ModernTextBox -Placeholder (Get-PetText "ui.quickPlaceholder") -Height ($quickHeight - 10)
        $inputBox = $inputResult.TextBox
        $inputContainer = $inputResult.Container
        $inputContainer.Location = [System.Drawing.Point]::new(5, 5)
        $inputContainer.Size = [System.Drawing.Size]::new($quickWidth - 10, $quickHeight - 10)
        $inputBox.Add_KeyDown({
            param($sender, $eventArgs)
            if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
                $eventArgs.SuppressKeyPress = $true
                $eventArgs.Handled = $true
                $text = Get-TextInputValue $sender
                if ([string]::IsNullOrWhiteSpace($text)) {
                    return
                }
                $sender.Clear()
                if ($null -ne $sender.Tag) {
                    $sender.Tag.ShowingPlaceholder = $false
                }
                Request-ChatSend -Text $text -Source "quick"
            }
        })

        $panel.Controls.Add($inputContainer)
        $form.Controls.Add($panel)
        Enable-SystemRounding -Form $form -Radius 14
        $form.Add_MouseEnter({
            $script:QuickInputHideTimer.Stop()
            Note-Interaction
        })
        $form.Add_MouseLeave({
            if (-not $script:QuickInputPinned) {
                $script:QuickInputHideTimer.Start()
            }
        })
        $form.Add_Deactivate({
            if (-not $script:QuickInputForm.Bounds.Contains([System.Windows.Forms.Cursor]::Position)) {
                $script:QuickInputPinned = $false
                $script:QuickInputHideTimer.Stop()
                $script:QuickInputHideTimer.Start()
            }
        })
        $form.Add_MouseDown({
            $script:QuickInputPinned = $true
            $script:QuickInputHideTimer.Stop()
        })
        $inputBox.Add_MouseDown({
            $script:QuickInputPinned = $true
            $script:QuickInputHideTimer.Stop()
        })
        $panel.Add_MouseEnter({
            $script:QuickInputHideTimer.Stop()
            Note-Interaction
        })
        $panel.Add_MouseLeave({
            if (-not $script:QuickInputPinned) {
                $script:QuickInputHideTimer.Start()
            }
        })

        $script:QuickInputForm = $form
        $script:QuickInputBox = $inputBox
    }

    Resize-QuickInputForPet
    $script:QuickInputVisible = $true
    Update-OverlayPositions
    $script:QuickInputForm.Show()
    $script:QuickInputForm.BringToFront()
    if (-not $script:QuickInputPinned) {
        $script:QuickInputForm.ActiveControl = $null
    }
}

function Hide-QuickInput {
    if ($null -eq $script:QuickInputForm -or $script:QuickInputForm.IsDisposed) {
        $script:QuickInputVisible = $false
        return
    }
    $script:QuickInputVisible = $false
    $script:QuickInputPinned = $false
    $script:QuickInputForm.Hide()
}

function Measure-SpeechBubble {
    param([string]$Text)

    $scale = Get-OverlayScale
    $textWidth = [Math]::Max(220, [Math]::Min(440, [int][Math]::Round(320 * $scale)))
    $paddingX = [int][Math]::Round(16 * $scale)
    $paddingY = [int][Math]::Round(12 * $scale)
    $font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.5)
    try {
        $flags = [System.Windows.Forms.TextFormatFlags]::WordBreak -bor
            [System.Windows.Forms.TextFormatFlags]::NoPadding -bor
            [System.Windows.Forms.TextFormatFlags]::TextBoxControl
        $measured = [System.Windows.Forms.TextRenderer]::MeasureText(
            $Text,
            $font,
            [System.Drawing.Size]::new($textWidth, 2000),
            $flags
        )
        $width = [Math]::Max(
            [int][Math]::Round(96 * $scale),
            [Math]::Min($textWidth + (2 * $paddingX), $measured.Width + (2 * $paddingX))
        )
        $height = [Math]::Max(
            [int][Math]::Round(50 * $scale),
            [Math]::Min(380, $measured.Height + (2 * $paddingY))
        )
        return [System.Drawing.Size]::new($width, $height)
    }
    finally {
        $font.Dispose()
    }
}

function Set-SpeechBubbleSize {
    param([string]$MeasurementText)
    $size = Measure-SpeechBubble -Text $MeasurementText
    $script:SpeechBubbleForm.ClientSize = $size
    Enable-SystemRounding -Form $script:SpeechBubbleForm -Radius 16
    Update-OverlayPositions
}

function Show-SpeechBubbleThinking {
    param([string]$Kind = "chat")

    $script:ActiveBubbleKind = $Kind
    Hide-TodoBubble
    if ($null -eq $script:SpeechBubbleForm -or $script:SpeechBubbleForm.IsDisposed) {
        $form = [PetOverlayForm]::new()
        $form.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $panel = [System.Windows.Forms.Panel]::new()
        $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $panel.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $scale = Get-OverlayScale
        $panel.Padding = [System.Windows.Forms.Padding]::new(
            [int][Math]::Round(14 * $scale),
            [int][Math]::Round(10 * $scale),
            [int][Math]::Round(14 * $scale),
            [int][Math]::Round(12 * $scale)
        )
        $message = [System.Windows.Forms.Label]::new()
        $message.AutoSize = $false
        $message.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 10)
        $message.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
        $message.Location = [System.Drawing.Point]::new(
            [int][Math]::Round(14 * $scale),
            [int][Math]::Round(10 * $scale)
        )
        $message.Size = [System.Drawing.Size]::new(340, 240)
        $panel.Controls.Add($message)
        $form.Controls.Add($panel)
        $script:SpeechBubbleForm = $form
        $script:SpeechBubbleMessageLabel = $message
    }

    $script:SpeechBubbleRevealTimer.Stop()
    $script:SpeechBubbleHideTimer.Stop()
    $script:SpeechPlaybackTimer.Stop()
    $script:SpeechBubblePhase = "waiting"
    $script:SpeechBubbleFullText = ""
    $script:SpeechBubbleMessageLabel.Text = "..."
    Set-SpeechBubbleSize -MeasurementText "..."
    Update-OverlayPositions
    $script:SpeechBubbleForm.Show()
    $script:SpeechBubbleForm.BringToFront()
    Update-OverlayPositions
}

function Set-SpeechBubbleMessage {
    param([string]$Text)
    $script:SpeechBubbleMessageLabel.Text = $Text
    $scale = Get-OverlayScale
    $paddingX = [int][Math]::Round(14 * $scale)
    $paddingY = [int][Math]::Round(10 * $scale)
    $script:SpeechBubbleMessageLabel.Size = [System.Drawing.Size]::new(
        [Math]::Max(64, $script:SpeechBubbleForm.ClientSize.Width - (2 * $paddingX)),
        [Math]::Max(26, $script:SpeechBubbleForm.ClientSize.Height - (2 * $paddingY))
    )
    $script:SpeechBubbleMessageLabel.Invalidate()
}

function Hide-SpeechBubble {
    $script:SpeechBubbleRevealTimer.Stop()
    $script:SpeechBubbleHideTimer.Stop()
    $script:SpeechPlaybackTimer.Stop()
    $script:ActiveBubbleKind = ""
    if ($null -ne $script:SpeechBubbleForm -and -not $script:SpeechBubbleForm.IsDisposed) {
        $script:SpeechBubbleForm.Hide()
    }
}

# ================= 倒计时常驻气泡 =================
# 倒计时进行中，桌宠头顶持续显示剩余时间（mm:ss），直到结束或取消。

function Show-CountdownBubble {
    if ($null -eq $script:CountdownBubbleForm -or $script:CountdownBubbleForm.IsDisposed) {
        $form = [PetOverlayForm]::new()
        $form.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $form.ClientSize = [System.Drawing.Size]::new(210, 72)

        $panel = [System.Windows.Forms.Panel]::new()
        $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $panel.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $panel.Padding = [System.Windows.Forms.Padding]::new(14, 8, 14, 8)

        $nameLabel = [System.Windows.Forms.Label]::new()
        $nameLabel.AutoSize = $false
        $nameLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
        $nameLabel.ForeColor = [System.Drawing.Color]::FromArgb(167, 158, 139)
        $nameLabel.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
        $nameLabel.Dock = [System.Windows.Forms.DockStyle]::Top
        $nameLabel.Height = 20

        $timeLabel = [System.Windows.Forms.Label]::new()
        $timeLabel.AutoSize = $false
        $timeLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
        $timeLabel.ForeColor = [System.Drawing.Color]::FromArgb(199, 167, 107)
        $timeLabel.Font = [System.Drawing.Font]::new("Segoe UI", 20, [System.Drawing.FontStyle]::Bold)
        $timeLabel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $timeLabel.Text = "25:00"

        $panel.Controls.Add($timeLabel)
        $panel.Controls.Add($nameLabel)
        $form.Controls.Add($panel)
        Enable-SystemRounding -Form $form -Radius 14

        $script:CountdownBubbleForm = $form
        $script:CountdownBubbleNameLabel = $nameLabel
        $script:CountdownBubbleTimeLabel = $timeLabel

        $timer = [System.Windows.Forms.Timer]::new()
        $timer.Interval = 500
        $timer.Add_Tick({ Update-CountdownBubble })
        $script:CountdownBubbleTimer = $timer
    }

    if (-not [string]::IsNullOrWhiteSpace($script:CountdownLabel)) {
        $script:CountdownBubbleNameLabel.Text = $script:CountdownLabel
    }
    else {
        $script:CountdownBubbleNameLabel.Text = "倒计时"
    }
    Update-CountdownBubble
    $script:CountdownBubbleTimer.Start()
    $script:CountdownBubbleForm.Show()
    $script:CountdownBubbleForm.BringToFront()
    Update-OverlayPositions
}

function Update-CountdownBubble {
    if ($null -eq $script:CountdownBubbleForm -or $script:CountdownBubbleForm.IsDisposed) {
        return
    }
    if ($null -eq $script:CountdownEndsAt) {
        Hide-CountdownBubble
        return
    }
    $remaining = $script:CountdownEndsAt - [DateTime]::Now
    if ($remaining.TotalSeconds -le 0) {
        $script:CountdownBubbleTimeLabel.Text = "00:00"
        Hide-CountdownBubble
        return
    }
    $script:CountdownBubbleTimeLabel.Text = [string]::Format("{0:00}:{1:00}", [int]$remaining.TotalMinutes, $remaining.Seconds)
    Update-OverlayPositions
}

function Hide-CountdownBubble {
    if ($null -ne $script:CountdownBubbleTimer) {
        $script:CountdownBubbleTimer.Stop()
    }
    if ($null -ne $script:CountdownBubbleForm -and -not $script:CountdownBubbleForm.IsDisposed) {
        $script:CountdownBubbleForm.Hide()
    }
}

function Show-TodoBubble {
    # 待办气泡优先级最低：只在没有说话/提醒气泡时显示。
    if ($null -ne $script:SpeechBubbleForm -and -not $script:SpeechBubbleForm.IsDisposed -and $script:SpeechBubbleForm.Visible) {
        return
    }
    $pending = @($script:Todos | Where-Object { -not $_.done })
    if ($pending.Count -eq 0) {
        return
    }
    if ($null -eq $script:TodoBubbleForm -or $script:TodoBubbleForm.IsDisposed) {
        $form = [PetOverlayForm]::new()
        $form.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $panel = [System.Windows.Forms.Panel]::new()
        $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $panel.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
        $panel.Padding = [System.Windows.Forms.Padding]::new(12, 10, 12, 10)
        $label = [System.Windows.Forms.Label]::new()
        $label.AutoSize = $false
        $label.Dock = [System.Windows.Forms.DockStyle]::Fill
        $label.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.5)
        $label.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
        $panel.Controls.Add($label)
        $form.Controls.Add($panel)
        $script:TodoBubbleForm = $form
        $script:TodoBubbleLabel = $label
    }
    $lines = @("待办")
    foreach ($item in $pending) {
        $lines += "· $($item.text)"
    }
    $script:TodoBubbleLabel.Text = $lines -join "`r`n"
    $scale = Get-OverlayScale
    $width = [int][Math]::Round(300 * $scale)
    # 按实际文本测量高度，避免条目少时气泡被截断。
    $font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9.5)
    try {
        $flags = [System.Windows.Forms.TextFormatFlags]::WordBreak -bor [System.Windows.Forms.TextFormatFlags]::NoPadding
        $measured = [System.Windows.Forms.TextRenderer]::MeasureText(
            $script:TodoBubbleLabel.Text,
            $font,
            [System.Drawing.Size]::new($width - 24, 2000),
            $flags
        )
        $contentHeight = $measured.Height
    }
    finally {
        $font.Dispose()
    }
    $height = [Math]::Max(
        [int][Math]::Round(54 * $scale),
        $contentHeight + [int][Math]::Round(24 * $scale)
    )
    $script:TodoBubbleForm.ClientSize = [System.Drawing.Size]::new($width, $height)
    Enable-SystemRounding -Form $script:TodoBubbleForm -Radius 14
    $script:TodoBubbleForm.Show()
    $script:TodoBubbleForm.BringToFront()
    Update-OverlayPositions
}

function Hide-TodoBubble {
    if ($null -ne $script:TodoBubbleForm -and -not $script:TodoBubbleForm.IsDisposed) {
        $script:TodoBubbleForm.Hide()
    }
}

function Complete-SpeechBubbleReveal {
    $script:SpeechBubbleRevealTimer.Stop()
    Set-SpeechBubbleMessage -Text $script:SpeechBubbleFullText
    $script:SpeechBubblePhase = "complete"
    if ((-not $script:VoiceEnabled) -and -not $script:SpeechPlaybackCompleted) {
        $script:SpeechPlaybackCompleted = $true
    }
    if ($script:SpeechPlaybackCompleted -and -not $script:SpeechBubbleHideTimer.Enabled) {
        $script:SpeechBubbleHideTimer.Interval = Get-PetInt "behavior.bubbleDurationMs" 8000
        $script:SpeechBubbleHideTimer.Start()
    }
}

function Finish-SpeechPlayback {
    $script:SpeechPlaybackTimer.Stop()
    $script:SpeechPlaybackCompleted = $true
    if ($script:SpeechBubblePhase -eq "complete") {
        $script:SpeechBubbleHideTimer.Stop()
        $script:SpeechBubbleHideTimer.Interval = Get-PetInt "behavior.bubbleDurationMs" 8000
        $script:SpeechBubbleHideTimer.Start()
    }
}

function Start-SpeechReveal {
    param(
        [string]$English,
        [string]$Chinese,
        [int]$DurationMilliseconds = 0,
        [string]$Kind = "chat",
        [switch]$ChineseOnly
    )

    $script:SpeechPlaybackTimer.Stop()
    $script:SpeechBubbleHideTimer.Stop()
    $script:SpeechPlaybackCompleted = $false
    Show-SpeechBubbleThinking -Kind $Kind
    $script:SpeechBubbleChineseTokens = @(
        $Chinese.ToCharArray() | ForEach-Object { [string]$_ }
    )
    if ($ChineseOnly) {
        $script:SpeechBubbleEnglishTokens = @()
        $script:SpeechBubbleEnglishIndex = 0
        $script:SpeechBubbleChineseIndex = 0
        $script:SpeechBubblePhase = "chineseOnly"
        $script:SpeechBubbleRevealedText = ""
        $script:SpeechBubbleFullText = $Chinese
        Set-SpeechBubbleSize -MeasurementText $script:SpeechBubbleFullText
        Set-SpeechBubbleMessage -Text $script:SpeechBubbleRevealedText
    }
    else {
        $script:SpeechBubbleEnglishTokens = @(
            [regex]::Matches($English, '\S+\s*') | ForEach-Object { $_.Value }
        )
        $script:SpeechBubbleEnglishIndex = 0
        $script:SpeechBubbleChineseIndex = 0
        $script:SpeechBubblePhase = "english"
        $script:SpeechBubbleRevealedText = "原文`r`n"
        $script:SpeechBubbleFullText = "原文`r`n$English`r`n`r`n中文`r`n$Chinese"
        Set-SpeechBubbleSize -MeasurementText $script:SpeechBubbleFullText
        Set-SpeechBubbleMessage -Text $script:SpeechBubbleRevealedText
    }
    $tokenCount = $script:SpeechBubbleEnglishTokens.Count + $script:SpeechBubbleChineseTokens.Count
    if ($tokenCount -eq 0) {
        Complete-SpeechBubbleReveal
        return
    }
    $script:SpeechBubbleRevealTimer.Interval = if ($DurationMilliseconds -gt 0) {
        [Math]::Max(45, [Math]::Min(500, [int][Math]::Floor($DurationMilliseconds / $tokenCount)))
    }
    else {
        120
    }
    if ($DurationMilliseconds -gt 0) {
        $script:SpeechPlaybackTimer.Interval = [Math]::Max(300, $DurationMilliseconds)
        $script:SpeechPlaybackTimer.Start()
    }
    $script:SpeechBubbleRevealTimer.Start()
}

function Show-TransientSpeechBubble {
    param([string]$Text)

    Show-SpeechBubbleThinking
    $script:SpeechBubbleFullText = $Text
    $script:SpeechBubblePhase = "complete"
    Set-SpeechBubbleSize -MeasurementText $Text
    Set-SpeechBubbleMessage -Text $Text
    $script:SpeechBubbleHideTimer.Stop()
    $script:SpeechBubbleHideTimer.Start()
}

$script:SpeechBubbleRevealTimer.Add_Tick({
    if ($script:SpeechBubblePhase -eq "chineseOnly") {
        if ($script:SpeechBubbleChineseIndex -lt $script:SpeechBubbleChineseTokens.Count) {
            $script:SpeechBubbleRevealedText += $script:SpeechBubbleChineseTokens[$script:SpeechBubbleChineseIndex]
            $script:SpeechBubbleChineseIndex++
            Set-SpeechBubbleMessage -Text $script:SpeechBubbleRevealedText
            return
        }
        Complete-SpeechBubbleReveal
        return
    }
    if ($script:SpeechBubblePhase -eq "english") {
        if ($script:SpeechBubbleEnglishIndex -lt $script:SpeechBubbleEnglishTokens.Count) {
            $script:SpeechBubbleRevealedText += $script:SpeechBubbleEnglishTokens[$script:SpeechBubbleEnglishIndex]
            $script:SpeechBubbleEnglishIndex++
            Set-SpeechBubbleMessage -Text $script:SpeechBubbleRevealedText
            return
        }
        $script:SpeechBubbleRevealedText += "`r`n`r`n中文`r`n"
        $script:SpeechBubblePhase = "chinese"
        Set-SpeechBubbleMessage -Text $script:SpeechBubbleRevealedText
        return
    }

    if ($script:SpeechBubblePhase -eq "chinese") {
        if ($script:SpeechBubbleChineseIndex -lt $script:SpeechBubbleChineseTokens.Count) {
            $script:SpeechBubbleRevealedText += $script:SpeechBubbleChineseTokens[$script:SpeechBubbleChineseIndex]
            $script:SpeechBubbleChineseIndex++
            Set-SpeechBubbleMessage -Text $script:SpeechBubbleRevealedText
            return
        }
        Complete-SpeechBubbleReveal
    }
})

$script:SpeechBubbleHideTimer.Add_Tick({
    $script:SpeechBubbleHideTimer.Stop()
    Hide-SpeechBubble
})

$script:SpeechPlaybackTimer.Add_Tick({
    Finish-SpeechPlayback
})

function Stop-ChatApiProcess {
    $script:ChatApiPollTimer.Stop()
    if ($null -ne $script:ChatApiProcess) {
        try {
            if (-not $script:ChatApiProcess.HasExited) {
                $script:ChatApiProcess.Kill()
            }
        }
        catch {
            # Process cleanup is best effort.
        }
        $script:ChatApiProcess.Dispose()
        $script:ChatApiProcess = $null
    }
    if ($null -ne $script:ChatApiContext -and
        -not [string]::IsNullOrWhiteSpace([string]$script:ChatApiContext.RequestPath) -and
        (Test-Path -LiteralPath $script:ChatApiContext.RequestPath)) {
        try {
            [System.IO.File]::Delete([string]$script:ChatApiContext.RequestPath)
        }
        catch {
            # Temporary request cleanup is optional.
        }
    }
}

function Complete-ChatRequest {
    param([object]$Bilingual)

    $context = $script:ChatApiContext
    if ($null -eq $context) {
        return
    }
    $speechMode = Get-PetLanguageMode

    if ($context.Kind -eq "chat") {
        $historyContent = if ($speechMode -eq "zh" -or [string]::IsNullOrWhiteSpace($Bilingual.en)) {
            [string]$Bilingual.zh
        }
        else {
            # 与提示词要求的输出格式保持一致：外语原文 + 换行 + 括号中文。
            "$($Bilingual.en)`n（$($Bilingual.zh)）"
        }
        $assistantMessage = [pscustomobject]@{
            role = "assistant"
            content = $historyContent
            timestamp = [DateTime]::UtcNow.ToString("o")
        }
        $script:ChatHistory += $assistantMessage
        try {
            Save-ChatHistory
        }
        catch {
            # A history write failure must not hide the actual reply.
        }
        if ($speechMode -eq "zh") {
            Append-ChatLine -Speaker $script:PetName -Text $Bilingual.zh
        }
        else {
            Append-ChatLine -Speaker (Get-PetText "ui.speakerZh") -Text $Bilingual.zh
            if (-not [string]::IsNullOrWhiteSpace($Bilingual.en)) {
                Append-ChatLine -Speaker (Get-PetText "ui.speakerEn") -Text $Bilingual.en
            }
        }
        if ($null -ne $script:ChatStatusLabel -and -not $script:ChatStatusLabel.IsDisposed) {
            $script:ChatStatusLabel.Text = "回答完成"
        }
    }

    if ($speechMode -eq "zh") {
        if (-not [string]::IsNullOrWhiteSpace([string]$Bilingual.zh)) {
            Speak-Text -Text ([string]$Bilingual.zh) -Chinese ([string]$Bilingual.zh) -ChineseOnly
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace([string]$Bilingual.en)) {
        Speak-Text `
            -Text ([string]$Bilingual.en) `
            -English ([string]$Bilingual.en) `
            -Chinese ([string]$Bilingual.zh)
    }
    else {
        Start-SpeechReveal -English "" -Chinese ([string]$Bilingual.zh) -ChineseOnly
        Finish-SpeechPlayback
    }
}

function Complete-ChatRequestFailure {
    param([string]$Message)

    $context = $script:ChatApiContext
    if ($null -eq $context) {
        return
    }
    if ($context.Kind -eq "chat") {
        Append-ChatLine -Speaker "系统" -Text $Message
        if ($null -ne $script:ChatStatusLabel -and -not $script:ChatStatusLabel.IsDisposed) {
            $script:ChatStatusLabel.Text = "请求失败"
        }
        $connectFailedText = Get-PetText "replies.connectFailed" @{ message = [string]$Message }
        if (-not [string]::IsNullOrWhiteSpace($connectFailedText)) {
            Show-TransientSpeechBubble -Text $connectFailedText
        }
    }
    else {
        Hide-SpeechBubble
    }
}

function Complete-ChatRequestCleanup {
    Stop-ChatApiProcess
    $script:ChatApiContext = $null
    $script:ChatBusy = $false
    Schedule-NextAutoWalk
}

function Continue-ChatTranslation {
    $context = $script:ChatApiContext
    if ($null -eq $context -or $null -eq $context.Bilingual) {
        Complete-ChatRequestCleanup
        return
    }

    $bilingual = $context.Bilingual
    if ((Get-PetLanguageMode) -eq "zh") {
        try {
            Complete-ChatRequest -Bilingual $bilingual
        }
        catch {
            Complete-ChatRequestFailure -Message $_.Exception.Message
        }
        finally {
            Complete-ChatRequestCleanup
        }
        return
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$bilingual.zh) -and
        ([string]$bilingual.zh) -notmatch "[\u4e00-\u9fff]") {
        $context.Stage = "translate-zh"
        try {
            Start-ChatApiProcess `
                -Config $context.Config `
                -ApiKey $context.ApiKey `
                -Messages @(
                    [pscustomobject]@{ role = "system"; content = (Get-PetText "prompts.translateToZh") },
                    [pscustomobject]@{ role = "user"; content = [string]$bilingual.zh }
                ) `
                -Context $context
        }
        catch {
            Complete-ChatRequestFailure -Message $_.Exception.Message
            Complete-ChatRequestCleanup
        }
        return
    }

    if ([string]::IsNullOrWhiteSpace([string]$bilingual.en) -and
        -not [string]::IsNullOrWhiteSpace([string]$bilingual.zh)) {
        $context.Stage = "translate-en"
        try {
            Start-ChatApiProcess `
                -Config $context.Config `
                -ApiKey $context.ApiKey `
                -Messages @(
                    [pscustomobject]@{ role = "system"; content = (Get-PetText "prompts.translateToEn") },
                    [pscustomobject]@{ role = "user"; content = [string]$bilingual.zh }
                ) `
                -Context $context
        }
        catch {
            Complete-ChatRequestFailure -Message $_.Exception.Message
            Complete-ChatRequestCleanup
        }
        return
    }

    try {
        Complete-ChatRequest -Bilingual $bilingual
    }
    catch {
        Complete-ChatRequestFailure -Message $_.Exception.Message
    }
    finally {
        Complete-ChatRequestCleanup
    }
}

function Continue-ChatApiReply {
    param([string]$Reply)

    $context = $script:ChatApiContext
    if ($null -eq $context) {
        return
    }
    if ($context.Stage -eq "translate-zh") {
        $context.Bilingual.zh = $Reply.Trim()
        Continue-ChatTranslation
        return
    }
    if ($context.Stage -eq "translate-en") {
        $context.Bilingual.en = $Reply.Trim()
        Continue-ChatTranslation
        return
    }

    $context.Bilingual = ConvertFrom-BilingualReply -Reply $Reply
    Continue-ChatTranslation
}

function Receive-ChatApiProcess {
    if ($null -eq $script:ChatApiProcess -or $null -eq $script:ChatApiContext) {
        $script:ChatApiPollTimer.Stop()
        return
    }
    if (-not $script:ChatApiProcess.HasExited) {
        return
    }

    $process = $script:ChatApiProcess
    $context = $script:ChatApiContext
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $exitCode = $process.ExitCode
    $process.Dispose()
    $script:ChatApiProcess = $null
    $script:ChatApiPollTimer.Stop()
    if (Test-Path -LiteralPath $context.RequestPath) {
        try {
            [System.IO.File]::Delete([string]$context.RequestPath)
        }
        catch {
            # Temporary request cleanup is optional.
        }
    }

    if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($stdout)) {
        $message = if (-not [string]::IsNullOrWhiteSpace($stderr)) {
            $stderr.Trim()
        }
        else {
            "AI 请求失败。"
        }
        Complete-ChatRequestFailure -Message $message
        Complete-ChatRequestCleanup
        return
    }

    try {
        $result = $stdout | ConvertFrom-Json
        if (-not $result.ok) {
            throw [string]$result.error
        }
        Continue-ChatApiReply -Reply ([string]$result.content)
    }
    catch {
        Complete-ChatRequestFailure -Message $_.Exception.Message
        Complete-ChatRequestCleanup
    }
}

function Start-ChatApiProcess {
    param(
        [object]$Config,
        [string]$ApiKey,
        [object[]]$Messages,
        [object]$Context
    )

    if ($null -ne $script:ChatApiProcess -and -not $script:ChatApiProcess.HasExited) {
        throw "已有对话请求正在处理中。"
    }

    $runtime = Get-ChatRuntime
    $payload = New-ChatApiPayload -Config $Config -ApiKey $ApiKey -Messages $Messages
    $requestPath = Join-Path $env:TEMP (
        "hujisheng-chat-{0}-{1}.json" -f $PID, [Guid]::NewGuid().ToString("N")
    )
    [System.IO.File]::WriteAllText($requestPath, $payload, [System.Text.UTF8Encoding]::new($false))

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = [string]$runtime.Python
    $startInfo.Arguments = "-I `"$($runtime.Helper)`" --input `"$requestPath`""
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    if (-not $process.Start()) {
        throw "无法启动 AI 请求进程。"
    }

    $Context.RequestPath = $requestPath
    $script:ChatApiProcess = $process
    $script:ChatApiContext = $Context
    $script:ChatApiPollTimer.Start()
}

$script:ChatApiPollTimer.Add_Tick({
    try {
        Receive-ChatApiProcess
    }
    catch {
        Complete-ChatRequestFailure -Message $_.Exception.Message
        Complete-ChatRequestCleanup
    }
})

# ================= 语音指令解析（本地规则，离线可用） =================
# 目标：用户对桌宠说「倒计时 25 分钟」「15 分钟后提醒我喝水」时，直接本地解析并执行，
# 不走 AI、零延迟、无需右键菜单。口语化表达由后续的 LLM 兜底层接管。

function Get-DurationMinutes {
    param([string]$Text)
    $minutes = $null
    $token = ""
    if ($Text -match '(\d+)\s*个\s*半\s*小时') { $minutes = [int]$Matches[1] * 90; $token = $Matches[0] }
    elseif ($Text -match '半\s*小时') { $minutes = 30; $token = $Matches[0] }
    elseif ($Text -match '(\d+)\s*小时') { $minutes = [int]$Matches[1] * 60; $token = $Matches[0] }
    elseif ($Text -match '(\d+)\s*分钟') { $minutes = [int]$Matches[1]; $token = $Matches[0] }
    elseif ($Text -match '(\d+)\s*分') { $minutes = [int]$Matches[1]; $token = $Matches[0] }
    elseif ($Text -match '(\d+)\s*秒') { $minutes = 1; $token = $Matches[0] }
    return [pscustomobject]@{ Minutes = $minutes; Token = $token }
}

function Get-AbsoluteTime {
    param([string]$Text)
    $dayOffset = 0
    if ($Text -match '后天') { $dayOffset = 2 }
    elseif ($Text -match '明天') { $dayOffset = 1 }
    elseif ($Text -match '今天') { $dayOffset = 0 }

    if ($Text -match '(\d{1,2}):(\d{2})') {
        $hh = [int]$Matches[1]
        $mm = [int]$Matches[2]
        if ($hh -gt 23 -or $mm -gt 59) {
            return [pscustomobject]@{ DateTime = $null; Token = "" }
        }
        $dt = [DateTime]::Today.AddDays($dayOffset).AddHours($hh).AddMinutes($mm)
        if ($dt -le [DateTime]::Now) { $dt = $dt.AddDays(1) }
        return [pscustomobject]@{ DateTime = $dt; Token = $Matches[0] }
    }

    if ($Text -match '(上午|早上|凌晨|下午|晚上|傍晚|中午|夜里)?\s*(\d{1,2})\s*点\s*(半|一刻|(\d{1,2})\s*分)?') {
        $meridiem = $Matches[1]
        $hour = [int]$Matches[2]
        $minute = 0
        if ($Matches[3] -eq '半') { $minute = 30 }
        elseif ($Matches[3] -eq '一刻') { $minute = 15 }
        elseif (-not [string]::IsNullOrEmpty($Matches[4])) { $minute = [int]$Matches[4] }
        if ($hour -gt 23 -or $minute -gt 59) {
            return [pscustomobject]@{ DateTime = $null; Token = "" }
        }
        switch ($meridiem) {
            '上午' { if ($hour -eq 12) { $hour = 0 } }
            '早上' { if ($hour -eq 12) { $hour = 0 } }
            '凌晨' { if ($hour -eq 12) { $hour = 0 } }
            '下午' { if ($hour -lt 12) { $hour += 12 } }
            '晚上' { if ($hour -lt 12) { $hour += 12 } }
            '傍晚' { if ($hour -lt 12) { $hour += 12 } }
            '夜里' { if ($hour -lt 12) { $hour += 12 } }
            '中午' { $hour = 12 }
            default {
                # 智能作息规则：未注明上下午的 0–11 点按下午理解
                if ($hour -lt 12) { $hour += 12 }
            }
        }
        $dt = [DateTime]::Today.AddDays($dayOffset).AddHours($hour).AddMinutes($minute)
        if ($dt -le [DateTime]::Now) { $dt = $dt.AddDays(1) }
        return [pscustomobject]@{ DateTime = $dt; Token = $Matches[0] }
    }

    return [pscustomobject]@{ DateTime = $null; Token = "" }
}

function Get-PetCommandLabel {
    param([string]$Text, [string]$Token)
    $s = $Text
    if (-not [string]::IsNullOrWhiteSpace($Token)) {
        $s = $s.Replace($Token, ' ')
    }
    $s = $s -replace '(倒计时|计时器|计时|番茄钟|提醒|叫醒|叫我|喊我|闹钟|别忘了|记得|待会|今天|明天|后天|告诉我|告诉|通知|说一声|记一下|提一下|到时候|给我|帮我|麻烦|请|设个|设置|一个|一下|之后|后|到|吧|啦|哦|哈|我|你)',' '
    $s = $s -replace '\s+',' '
    $s = $s.Trim(' ', '，', '。', '、', '：', ':', '！', '？', '?', '!')
    return $s
}

function Resolve-PetCommand {
    param([string]$Text)
    $result = [pscustomobject]@{ Action = $null; Minutes = 0; FireAt = $null; Label = "" }
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $result
    }

    $t = ($Text.Trim() -replace '\s+', ' ')
    $isReminder = $t -match '(提醒|叫醒|叫我|喊我|闹钟|别忘了|记得|告诉我|告诉|通知|说一声|记一下|提一下|到时候)'
    $isCountdown = $t -match '(倒计时|计时器|计时|番茄|专注|休息一下)'
    if (-not $isReminder -and -not $isCountdown) {
        return $result
    }

    # 绝对时间优先：避免「3 点 30 分」里的「30 分」被误当相对时长
    if ($isReminder) {
        $abs = Get-AbsoluteTime -Text $t
        if ($null -ne $abs.DateTime) {
            $result.Action = 'reminder'
            $result.FireAt = $abs.DateTime
            $result.Label = Get-PetCommandLabel -Text $t -Token $abs.Token
            return $result
        }
    }

    $dur = Get-DurationMinutes -Text $t
    if ($null -ne $dur.Minutes) {
        if ($isCountdown -and -not $isReminder) {
            $result.Action = 'countdown'
            $result.Minutes = $dur.Minutes
            $result.Label = Get-PetCommandLabel -Text $t -Token $dur.Token
        }
        elseif ($isReminder) {
            $result.Action = 'reminder'
            $result.FireAt = [DateTime]::Now.AddMinutes($dur.Minutes)
            $result.Label = Get-PetCommandLabel -Text $t -Token $dur.Token
        }
    }

    return $result
}

# 执行一条解析出的语音指令，并给出语音确认。
# 硬性要求：语音合成只用英文（英文语音模型），中文只出现在气泡里。
function Invoke-PetCommand {
    param(
        [psobject]$Command,
        [string]$Text,
        [string]$Source
    )

    $confirmZh = ""
    $confirmEn = ""
    try {
        Note-Interaction
        # 写入聊天窗口（若已打开）与持久化历史
        Append-ChatLine -Speaker (Get-PetText "ui.speakerSelf") -Text $Text
        $script:ChatHistory += [pscustomobject]@{
            role = "user"
            content = $Text
            timestamp = [DateTime]::UtcNow.ToString("o")
        }

        if ($Command.Action -eq 'countdown') {
            Start-Countdown -Minutes $Command.Minutes -Label $Command.Label
            $label = if ([string]::IsNullOrWhiteSpace($Command.Label)) { "专注时段" } else { $Command.Label }
            $confirmZh = Get-PetText "replies.countdownCommandStarted" @{ label = $label; minutes = [string]$Command.Minutes }
            $confirmEn = Get-PetText "replies.countdownCommandStartedEn" @{ label = $label; minutes = [string]$Command.Minutes }
        }
        elseif ($Command.Action -eq 'reminder') {
            if ([string]::IsNullOrWhiteSpace($Command.Label)) {
                $confirmZh = Get-PetText "replies.reminderNoLabel"
                $confirmEn = Get-PetText "replies.reminderNoLabelEn"
            }
            else {
                Add-Reminder -FireAt $Command.FireAt -Text $Command.Label | Out-Null
                $time12 = $Command.FireAt.ToString("h:mm tt", [System.Globalization.CultureInfo]::GetCultureInfo('en-US'))
                $time24 = $Command.FireAt.ToString('HH:mm')
                $confirmZh = Get-PetText "replies.reminderConfirmed" @{ time = $time24; label = [string]$Command.Label }
                $confirmEn = Get-PetText "replies.reminderConfirmedEn" @{ time = $time12; time12 = $time12; time24 = $time24 }
            }
        }
        else {
            return
        }

        if (-not [string]::IsNullOrWhiteSpace($confirmZh)) {
            Append-ChatLine -Speaker $script:PetName -Text $confirmZh
            $script:ChatHistory += [pscustomobject]@{
                role = "assistant"
                content = $confirmZh
                timestamp = [DateTime]::UtcNow.ToString("o")
            }
        }
    }
    catch {
        $confirmZh = Get-PetText "replies.commandNotUnderstood"
        $confirmEn = Get-PetText "replies.commandNotUnderstoodEn"
        if (-not [string]::IsNullOrWhiteSpace($confirmZh)) {
            Append-ChatLine -Speaker $script:PetName -Text $confirmZh
        }
    }

    if ((Get-PetLanguageMode) -eq "zh") {
        $confirmEn = ""
    }
    # 回复模板留空时静默跳过（不弹空气泡、不合成语音）。
    if ([string]::IsNullOrWhiteSpace($confirmZh) -and [string]::IsNullOrWhiteSpace($confirmEn)) {
        return
    }
    if ((Get-PetLanguageMode) -eq "zh") {
        # 说中文模式：直接朗读中文，气泡只显示中文。
        Speak-Text -Text $confirmZh -Chinese $confirmZh -ChineseOnly
    }
    else {
        # 外语模式：语音只读外语原文，气泡显示外语原文 + 括号中文（声音关时静音只显示气泡）。
        Speak-Text -Text $confirmEn -English $confirmEn -Chinese $confirmZh
    }
}

function Invoke-ChatSendQueue {
    while ($null -ne $script:ChatSendQueue -and $script:ChatSendQueue.Count -gt 0) {
        $item = $script:ChatSendQueue.Dequeue()
        Send-ChatText -Text ([string]$item.Text) -Source ([string]$item.Source)
    }
}

# 在 KeyDown 里不能直接调用 Send-ChatText：它内部有 DoEvents，
# 会把 Enter 的 WM_CHAR 提前派发给单行 TextBox，触发系统“叮”提示音。
# 所以这里把发送排到消息队列下一轮执行（KeyDown 先正常返回并抑制按键）。
function Request-ChatSend {
    param(
        [string]$Text,
        [string]$Source = "window"
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    if ($null -eq $script:ChatSendQueue) {
        $script:ChatSendQueue = [System.Collections.Queue]::new()
    }
    $script:ChatSendQueue.Enqueue([pscustomobject]@{ Text = $Text; Source = $Source })
    $target = $null
    if ($Source -eq "quick" -and $null -ne $script:QuickInputForm -and -not $script:QuickInputForm.IsDisposed) {
        $target = $script:QuickInputForm
    }
    elseif ($null -ne $script:ChatForm -and -not $script:ChatForm.IsDisposed) {
        $target = $script:ChatForm
    }
    if ($null -eq $target -or -not $target.IsHandleCreated) {
        Invoke-ChatSendQueue
        return
    }
    $target.BeginInvoke([System.Windows.Forms.MethodInvoker]{ Invoke-ChatSendQueue }) | Out-Null
}

function Send-ChatText {
    param(
        [string]$Text,
        [ValidateSet("window", "quick", "idle")]
        [string]$Source = "window"
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return
    }

    # 语音指令：倒计时/提醒直接本地执行，无需 AI、无需右键菜单。
    $command = Resolve-PetCommand -Text $Text
    if ($null -ne $command.Action) {
        Invoke-PetCommand -Command $command -Text $Text -Source $Source
        return
    }

    if ($script:ChatBusy) {
        $busyText = Get-PetText "replies.busy"
        if (-not [string]::IsNullOrWhiteSpace($busyText)) {
            Show-TransientSpeechBubble -Text $busyText
        }
        return
    }

    $script:AiConfig = Load-AiConfig
    $hasApiUrl = -not [string]::IsNullOrWhiteSpace([string]$script:AiConfig.apiUrl)
    $hasLegacyUrl = -not [string]::IsNullOrWhiteSpace([string]$script:AiConfig.baseUrl)
    if (-not $hasApiUrl -and -not $hasLegacyUrl) {
        Hide-SpeechBubble
        Show-AiSettingsDialog
        return
    }

    $script:ChatBusy = $true
    if ($Source -eq "quick") {
        Note-Interaction
    }
    Show-SpeechBubbleThinking
    Append-ChatLine -Speaker "你" -Text $Text
    if ($null -ne $script:ChatInputBox -and -not $script:ChatInputBox.IsDisposed) {
        $script:ChatInputBox.Clear()
    }
    if ($null -ne $script:ChatStatusLabel -and -not $script:ChatStatusLabel.IsDisposed) {
        $script:ChatStatusLabel.Text = "正在思考..."
    }
    [System.Windows.Forms.Application]::DoEvents()

    $userMessage = [pscustomobject]@{
        role = "user"
        content = $Text
        timestamp = [DateTime]::UtcNow.ToString("o")
    }
    $script:ChatHistory += $userMessage

    $limit = [Math]::Max(1, [Math]::Min([int]$script:AiConfig.historyLimit, 100))
    $history = @($script:ChatHistory | Select-Object -Last $limit | ForEach-Object {
        [pscustomobject]@{ role = $_.role; content = $_.content }
    })
    $persona = [string]$script:AiConfig.personaPrompt
    if ([string]::IsNullOrWhiteSpace($persona)) {
        $persona = [string](Get-DefaultAiConfig).personaPrompt
    }
    # 输出格式（外语两行+括号中文 / 只说中文）由程序按设置内置拼装，角色设定只写人设。
    $systemContent = (@($persona.Trim(), (Get-OutputFormatInstruction)) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`r`n`r`n"
    $messages = @([pscustomobject]@{ role = "system"; content = $systemContent }) + $history
    $context = [pscustomobject]@{
        Kind = "chat"
        Stage = "main"
        Config = $script:AiConfig
        ApiKey = Get-ApiKey
        Bilingual = $null
        RequestPath = ""
    }
    try {
        Start-ChatApiProcess `
            -Config $script:AiConfig `
            -ApiKey $context.ApiKey `
            -Messages $messages `
            -Context $context
    }
    catch {
        Complete-ChatRequestFailure -Message $_.Exception.Message
        Complete-ChatRequestCleanup
    }
}

function Send-IdleSpeech {
    if ($script:ChatBusy -or -not $script:IdleSpeechEnabled) {
        Schedule-NextAutoWalk
        return $false
    }

    # 空闲主动说话只播放预生成语音库，不调用 AI 临时生成。
    $libraryEntry = Get-RandomVoiceLibraryEntry -Category "idle"
    if ($null -ne $libraryEntry) {
        Play-VoiceLibraryEntry -Entry $libraryEntry | Out-Null
        Schedule-NextAutoWalk
        return $true
    }
    Schedule-NextAutoWalk
    return $false
}

function Open-ChatWindow {
    Note-Interaction
    if ($null -ne $script:ChatForm -and -not $script:ChatForm.IsDisposed) {
        $script:ChatForm.Show()
        $script:ChatForm.BringToFront()
        [void]$script:ChatInputBox.Focus()
        return
    }

    $form = [System.Windows.Forms.Form]::new()
    $form.Text = Get-PetText "ui.chatTitle"
    $form.ClientSize = [System.Drawing.Size]::new(780, 610)
    $form.MinimumSize = [System.Drawing.Size]::new(640, 500)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.TopMost = $true
    $form.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $form.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)

    $header = New-HeaderBar -Title (Get-PetText "ui.chatTitle") -Subtitle (Get-PetText "ui.chatSubtitle") -Height 76

    $historyHost = [System.Windows.Forms.Panel]::new()
    $historyHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $historyHost.Padding = [System.Windows.Forms.Padding]::new(24, 16, 24, 12)
    $historyHost.BackColor = [System.Drawing.Color]::FromArgb(23, 33, 28)
    $historyBox = [System.Windows.Forms.RichTextBox]::new()
    $historyBox.ReadOnly = $true
    $historyBox.Dock = [System.Windows.Forms.DockStyle]::Fill
    $historyBox.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $historyBox.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $historyBox.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 10)
    $historyBox.WordWrap = $true
    $historyBox.DetectUrls = $false
    $historyBox.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::Vertical
    $historyBox.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    # 圆角卡片包裹历史区
    Enable-DarkScrollbar -Control $historyBox
    $historyCard = New-Card -Radius 14
    $historyCard.Dock = [System.Windows.Forms.DockStyle]::Fill
    $historyCard.Controls.Add($historyBox)
    $historyCard.Padding = [System.Windows.Forms.Padding]::new(4, 4, 3, 4)
    Add-SlimScrollbar -TextBox $historyBox -HostPanel $historyCard -ThumbWidth 6
    $historyHost.Controls.Add($historyCard)

    $bottomPanel = [System.Windows.Forms.Panel]::new()
    $bottomPanel.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $bottomPanel.Height = 92
    $bottomPanel.BackColor = [System.Drawing.Color]::FromArgb(31, 45, 38)
    $bottomPanel.Add_Paint({
        param($sender, $eventArgs)
        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(51, 73, 61), 1)
        try {
            $eventArgs.Graphics.DrawLine($pen, 0, 0, $sender.Width, 0)
        }
        finally {
            $pen.Dispose()
        }
    })
    $inputResult = New-ModernTextBox -Placeholder (Get-PetText "ui.chatPlaceholder") -Height 44
    $inputBox = $inputResult.TextBox
    $inputContainer = $inputResult.Container
    $inputContainer.Location = [System.Drawing.Point]::new(24, 18)
    $inputContainer.Size = [System.Drawing.Size]::new(732, 44)
    # 不要用 Left|Right 锚定：锚定赋值时父面板还是默认 200px 宽，右侧锚距被算成负数，
    # 窗口一拉伸输入框就会冲出右边界（右侧圆角被裁）。改用 Resize 显式布局。
    $bottomPanel.Tag = $inputContainer
    $bottomPanel.Add_Resize({
        param($sender, $eventArgs)
        $c = $sender.Tag
        if ($null -eq $c) {
            return
        }
        $c.Location = [System.Drawing.Point]::new(24, 18)
        $c.Size = [System.Drawing.Size]::new([Math]::Max(200, $sender.ClientSize.Width - 48), 44)
    })
    $statusLabel = [System.Windows.Forms.Label]::new()
    $statusLabel.Text = "按 Enter 发送"
    $statusLabel.Location = [System.Drawing.Point]::new(26, 68)
    $statusLabel.AutoSize = $true
    $statusLabel.ForeColor = [System.Drawing.Color]::FromArgb(156, 148, 128)
    $bottomPanel.Controls.AddRange(@($inputContainer, $statusLabel))
    $form.Controls.Add($historyHost)
    $form.Controls.Add($bottomPanel)
    $form.Controls.Add($header)
    Enable-AppWindow -Form $form -Header $header -Radius 20 -Resizable -ShowMinimize

    $script:ChatForm = $form
    $script:ChatHistoryBox = $historyBox
    $script:ChatInputBox = $inputBox
    $script:ChatStatusLabel = $statusLabel

    $inputBox.Add_KeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
            $eventArgs.SuppressKeyPress = $true
            $eventArgs.Handled = $true
            $text = Get-TextInputValue $script:ChatInputBox
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                Request-ChatSend -Text $text -Source "window"
            }
        }
    })
    $form.Add_FormClosing({
        param($sender, $eventArgs)
        if ($eventArgs.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
            $eventArgs.Cancel = $true
            $script:ChatForm.Hide()
        }
    })

    foreach ($message in @($script:ChatHistory | Select-Object -Last 40)) {
        $speaker = if ($message.role -eq "user") { Get-PetText "ui.speakerSelf" } else { $script:PetName }
        Append-ChatLine -Speaker $speaker -Text $message.content
    }

    $form.Show()
    [void]$inputBox.Focus()
    # 聚焦后 TextBox 会自动全选（占位符被蓝色高亮），延迟一拍把光标挪到末尾。
    try {
        $clearSelect = [System.Action]{
            if (-not $script:ChatInputBox.IsDisposed) {
                $script:ChatInputBox.SelectionStart = $script:ChatInputBox.TextLength
                $script:ChatInputBox.SelectionLength = 0
            }
        }
        $inputBox.BeginInvoke($clearSelect) | Out-Null
    }
    catch {
        # 无法延迟清理时保持默认行为。
    }
}

function Show-Idle {
    if ($script:ArtMode -eq "frames" -and $null -ne $script:IdleFrames -and $script:IdleFrames.Count -gt 0) {
        $interval = Get-PetInt "art.frameIntervalMs" 83
        $script:Form.PlayFrames($script:IdleFrames, $interval, $false)
    }
    else {
        $script:Form.ShowStatic($script:IdleImage)
    }
}

function Show-DirectionGif {
    param([int]$Direction)
    $script:CurrentDirection = if ($Direction -lt 0) { -1 } else { 1 }
    if ($script:ArtMode -eq "frames" -and $null -ne $script:IdleFrames -and $script:IdleFrames.Count -gt 0) {
        $interval = Get-PetInt "art.frameIntervalMs" 83
        $script:Form.PlayFrames($script:IdleFrames, $interval, ($script:CurrentDirection -lt 0))
    }
    elseif ($script:CurrentDirection -lt 0) {
        $script:Form.PlayGif($script:RightGif, 80)
    }
    else {
        $script:Form.PlayGif($script:LeftGif, 80)
    }
}

function Start-WalkSegment {
    $area = Get-WorkArea
    $nearLeftEdge = $script:Form.Left -le ($area.Left + 8)
    $nearRightEdge = ($script:Form.Left + $script:Form.Width) -ge ($area.Right - 8)
    if ($nearLeftEdge) {
        $nextDirection = 1
    }
    elseif ($nearRightEdge) {
        $nextDirection = -1
    }
    else {
        $nextDirection = -$script:CurrentDirection
    }

    Show-DirectionGif -Direction $nextDirection
    $script:DirectionSegmentCount++
    $script:NextDirectionChangeAt = [DateTime]::UtcNow.AddSeconds(2.5 + ($script:Random.NextDouble() * 2.0))
}

function Start-Walking {
    param([bool]$Automatic = $false)
    if ($script:IsWalking) {
        return
    }

    Hide-QuickInput
    Hide-SpeechBubble
    $script:IsWalking = $true
    $script:IsAutoWalking = $Automatic
    $script:CurrentDirection = if ($script:Random.Next(2) -eq 0) { -1 } else { 1 }
    Start-WalkSegment
    $walkMinSeconds = Get-PetInt "behavior.autoWalkDurationMinSeconds" 5
    $walkMaxSeconds = Get-PetInt "behavior.autoWalkDurationMaxSeconds" 9
    if ($walkMaxSeconds -lt $walkMinSeconds) { $walkMaxSeconds = $walkMinSeconds }
    $script:AutoWalkEndsAt = if ($Automatic) {
        [DateTime]::UtcNow.AddSeconds($walkMinSeconds + ($script:Random.NextDouble() * ($walkMaxSeconds - $walkMinSeconds)))
    } else {
        [DateTime]::MaxValue
    }
    $script:MovementTimer.Start()
}

function Stop-Walking {
    $script:MovementTimer.Stop()
    $script:IsWalking = $false
    $script:IsAutoWalking = $false
    $script:AutoWalkEndsAt = [DateTime]::MaxValue
    Show-Idle
    Schedule-NextAutoWalk
}

function Note-Interaction {
    $script:LastInteractionAt = [DateTime]::UtcNow
    Schedule-NextAutoWalk
    if ($script:IsAutoWalking) {
        Stop-Walking
    }
}

# ================= 自动更新（GitHub Releases） =================
$script:UpdateCheckProcess = $null
$script:UpdatePollTimer = $null
$script:UpdateCheckResultPath = ""
$script:UpdateCheckManual = $false
$script:UpdateCheckDeadline = [DateTime]::MaxValue
$script:UpdateAvailable = $null
$script:AutoUpdateCheckTimer = $null

function Get-AppVersion {
    # 版本号以安装目录的 VERSION 文件为唯一事实来源：升级后立即生效，不受旧用户配置影响。
    try {
        $versionFile = Join-Path $PSScriptRoot "VERSION"
        if (Test-Path -LiteralPath $versionFile) {
            $fromFile = ([System.IO.File]::ReadAllText($versionFile)).Trim()
            if ($fromFile -match '^\d+\.\d+\.\d+$') { return $fromFile }
        }
    }
    catch { }
    $version = [string](Get-PetProfileNode "version")
    if ([string]::IsNullOrWhiteSpace($version)) {
        $version = ([string](Get-PetProfileNode "versionLabel")).TrimStart("v", "V")
    }
    if ([string]::IsNullOrWhiteSpace($version)) { return "0.0.0" }
    return $version
}

function Get-AppVersionLabel {
    return "v$(Get-AppVersion)"
}

function Get-UpdateStatePath {
    return (Join-Path (Join-Path $script:DataRoot "update") "last-check.json")
}

function Get-LastUpdateCheckTime {
    try {
        $path = Get-UpdateStatePath
        if (-not (Test-Path -LiteralPath $path)) { return [DateTime]::MinValue }
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json
        return [DateTime]::Parse([string]$state.checkedAt).ToUniversalTime()
    }
    catch {
        return [DateTime]::MinValue
    }
}

function Set-LastUpdateCheckTime {
    try {
        $path = Get-UpdateStatePath
        $parent = Split-Path -Parent $path
        [System.IO.Directory]::CreateDirectory($parent) | Out-Null
        [ordered]@{ checkedAt = [DateTime]::UtcNow.ToString("o"); latestVersion = $(if ($null -ne $script:UpdateAvailable) { [string]$script:UpdateAvailable.latestVersion } else { "" }) } |
            ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
    }
    catch {
        # 记录检查时间失败不影响更新功能。
    }
}

function Stop-AppUpdateCheckProcess {
    if ($null -ne $script:UpdateCheckProcess) {
        try {
            if (-not $script:UpdateCheckProcess.HasExited) { $script:UpdateCheckProcess.Kill() }
        }
        catch { }
        try { $script:UpdateCheckProcess.Dispose() } catch { }
        $script:UpdateCheckProcess = $null
    }
    if ($null -ne $script:UpdatePollTimer) { $script:UpdatePollTimer.Stop() }
}

function Update-UpdateMenuLabel {
    $item = Get-Variable -Name updateItem -Scope Script -ErrorAction SilentlyContinue
    if ($null -eq $item -or $null -eq $item.Value) { return }
    if ($null -ne $script:UpdateAvailable) {
        $item.Value.Text = "检查更新（发现 $($script:UpdateAvailable.latestVersion)）"
    }
    else {
        $item.Value.Text = "检查更新"
    }
}

function Get-UpdateConfigValue {
    param([string]$Name, [object]$Default = $null)
    # 更新策略以安装目录的模板配置为准：升级后即使旧用户配置还未更新，
    # 也能拿到新的仓库地址/检查频率，不会因为旧配置而反复提示同一版本。
    try {
        $templatePath = Join-Path $PSScriptRoot "config\pet-profile.json"
        if (Test-Path -LiteralPath $templatePath) {
            $template = Get-Content -Raw -Encoding UTF8 -LiteralPath $templatePath | ConvertFrom-Json
            if ($null -ne $template -and $null -ne $template.update) {
                $property = $template.update.PSObject.Properties[$Name]
                if ($null -ne $property) { return $property.Value }
            }
        }
    }
    catch { }
    $fallback = Get-PetProfileNode "update.$Name"
    if ($null -ne $fallback) { return $fallback }
    return $Default
}

function Start-AppUpdateCheck {
    param([bool]$Manual = $false)

    if ($null -ne $script:UpdateCheckProcess -and -not $script:UpdateCheckProcess.HasExited) {
        if ($Manual) { Show-TransientSpeechBubble -Text "正在检查更新，请稍等…" }
        return
    }
    if (-not (Get-Command Invoke-UpdateCheck -ErrorAction SilentlyContinue)) {
        if ($Manual) { Show-TransientSpeechBubble -Text "更新组件缺失，请重新安装桌宠。" }
        return
    }
    $repository = ([string](Get-UpdateConfigValue -Name "repository" -Default "")).Trim()
    $feedOverride = [string]$env:DESKTOP_PET_UPDATE_FEED
    if ([string]::IsNullOrWhiteSpace($repository) -and [string]::IsNullOrWhiteSpace($feedOverride)) {
        if ($Manual) { Show-TransientSpeechBubble -Text "当前版本还没有配置更新源。" }
        return
    }
    if (-not $Manual) {
        $checkOnStartup = [bool](Get-UpdateConfigValue -Name "checkOnStartup" -Default $true)
        if (-not $checkOnStartup) { return }
        $intervalHours = [Math]::Max(1, [int](Get-UpdateConfigValue -Name "checkIntervalHours" -Default 24))
        if (([DateTime]::UtcNow - (Get-LastUpdateCheckTime)).TotalHours -lt $intervalHours) { return }
    }
    $autoDownload = [bool](Get-UpdateConfigValue -Name "autoDownload" -Default $true)
    $updateDir = Join-Path $script:DataRoot "update"
    [System.IO.Directory]::CreateDirectory($updateDir) | Out-Null
    $token = [Guid]::NewGuid().ToString("N")
    $resultPath = Join-Path $updateDir "check-$token.json"
    $outLog = Join-Path $updateDir "check-$token.out.log"
    $errLog = Join-Path $updateDir "check-$token.err.log"
    $worker = Join-Path $PSScriptRoot "update-worker.ps1"
    if (-not (Test-Path -LiteralPath $worker)) {
        if ($Manual) { Show-TransientSpeechBubble -Text "更新组件缺失，请重新安装桌宠。" }
        return
    }
    $argLine = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$worker`" -Mode check" +
        " -AppRoot `"$PSScriptRoot`" -DataRoot `"$script:DataRoot`"" +
        " -CurrentVersion `"$(Get-AppVersion)`" -ResultPath `"$resultPath`""
    if (-not [string]::IsNullOrWhiteSpace($repository)) { $argLine += " -Repository `"$repository`"" }
    if (-not [string]::IsNullOrWhiteSpace($feedOverride)) { $argLine += " -MockFeedPath `"$feedOverride`"" }
    if ($autoDownload -or $Manual) { $argLine += " -AutoDownload" }
    try {
        $psExe = Get-UpdateHostExe
        $script:UpdateCheckProcess = Start-Process -FilePath $psExe -ArgumentList $argLine -WindowStyle Hidden `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru
        $script:UpdateCheckResultPath = $resultPath
        $script:UpdateCheckManual = $Manual
        $script:UpdateCheckDeadline = [DateTime]::UtcNow.AddSeconds(240)
        if ($null -eq $script:UpdatePollTimer) {
            $script:UpdatePollTimer = [System.Windows.Forms.Timer]::new()
            $script:UpdatePollTimer.Interval = 300
            $script:UpdatePollTimer.Add_Tick({ Complete-AppUpdateCheck })
        }
        $script:UpdatePollTimer.Start()
        if ($Manual) { Show-TransientSpeechBubble -Text "正在检查更新…" }
    }
    catch {
        if ($Manual) { Show-TransientSpeechBubble -Text ("检查更新失败：" + $_.Exception.Message) }
    }
}

function Show-UpdatePrompt {
    $info = $script:UpdateAvailable
    if ($null -eq $info) { return }
    $notes = ([string]$info.notes).Trim()
    if ($notes.Length -gt 600) { $notes = $notes.Substring(0, 600) + "…" }
    $message = "发现新版本 v$($info.latestVersion)（当前 v$(Get-AppVersion)）。"
    if (-not [string]::IsNullOrWhiteSpace($notes)) { $message += "`n`n更新内容：`n$notes" }
    $message += "`n`n安装包已下载并通过 SHA-256 校验。现在更新吗？`n更新时桌宠会短暂退出并自动重启；设置、聊天记录和提醒都会保留。"
    $answer = [System.Windows.Forms.MessageBox]::Show(
        $message,
        [string]$script:PetProfile["appTitle"],
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
        Start-AppUpdateInstall
    }
}

function Start-AppUpdateInstall {
    $info = $script:UpdateAvailable
    if ($null -eq $info) { return }
    $installerPath = [string]$info.installerPath
    if (-not (Test-Path -LiteralPath $installerPath)) {
        Show-TransientSpeechBubble -Text "更新安装包已不存在，请重新检查更新。"
        $script:UpdateAvailable = $null
        Update-UpdateMenuLabel
        return
    }
    $worker = Join-Path $PSScriptRoot "update-worker.ps1"
    $argLine = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$worker`" -Mode apply" +
        " -AppRoot `"$PSScriptRoot`" -DataRoot `"$script:DataRoot`"" +
        " -InstallerPath `"$installerPath`" -ExpectedSha256 `"$($info.installerSha256)`" -PetPid $PID"
    try {
        $psExe = Get-UpdateHostExe
        $applyOut = Join-Path (Join-Path $script:DataRoot "update") "apply.out.log"
        $applyErr = Join-Path (Join-Path $script:DataRoot "update") "apply.err.log"
        Start-Process -FilePath $psExe -ArgumentList $argLine -WindowStyle Hidden `
            -RedirectStandardOutput $applyOut -RedirectStandardError $applyErr | Out-Null
        $script:AllowClose = $true
        Save-Settings
        $script:Form.Close()
    }
    catch {
        [System.Windows.Forms.MessageBox]::Show("启动更新失败：$($_.Exception.Message)", [string]$script:PetProfile["appTitle"]) | Out-Null
    }
}

function Complete-AppUpdateCheck {
    try {
        if ($null -eq $script:UpdateCheckProcess) {
            $script:UpdatePollTimer.Stop()
            return
        }
        if (-not $script:UpdateCheckProcess.HasExited) {
            if ([DateTime]::UtcNow -lt $script:UpdateCheckDeadline) { return }
            Stop-AppUpdateCheckProcess
            if ($script:UpdateCheckManual) { Show-TransientSpeechBubble -Text "检查更新超时，请检查网络后重试。" }
            return
        }
        $process = $script:UpdateCheckProcess
        $script:UpdateCheckProcess = $null
        $script:UpdatePollTimer.Stop()
        try { $process.Dispose() } catch { }
        $manual = [bool]$script:UpdateCheckManual
        $resultPath = [string]$script:UpdateCheckResultPath
        $script:UpdateCheckResultPath = ""
        $result = $null
        if (-not [string]::IsNullOrWhiteSpace($resultPath) -and (Test-Path -LiteralPath $resultPath)) {
            try {
                $result = Get-Content -Raw -Encoding UTF8 -LiteralPath $resultPath | ConvertFrom-Json
            }
            catch { $result = $null }
            Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
        }
        if ($null -eq $result -or [string]$result.status -eq "error") {
            if ($manual) {
                $reason = if ($null -ne $result) { [string]$result.message } else { "更新服务未返回结果" }
                Show-TransientSpeechBubble -Text ("检查更新失败：" + $reason)
            }
            return
        }
        if ([string]$result.status -eq "up-to-date") {
            Set-LastUpdateCheckTime
            if ($manual) { Show-TransientSpeechBubble -Text "当前已是最新版本 v$(Get-AppVersion)。" }
            return
        }
        if ([string]$result.status -eq "available") {
            $script:UpdateAvailable = $result
            Set-LastUpdateCheckTime
            Update-UpdateMenuLabel
            if ($manual) {
                Show-UpdatePrompt
            }
            elseif (-not $script:ChatBusy -and -not $script:IsWalking -and
                ($null -eq $script:SpeechBubbleForm -or -not $script:SpeechBubbleForm.Visible)) {
                Show-TransientSpeechBubble -Text "发现新版本 v$($result.latestVersion)，已下载完成。右键「检查更新」即可升级。"
            }
        }
    }
    catch {
        if ($script:UpdateCheckManual) {
            Show-TransientSpeechBubble -Text ("检查更新失败：" + $_.Exception.Message)
        }
    }
}

function New-ActionMenuItem {
    param([object]$Action)
    $label = if ($Action.Name -eq $Action.Id) { $Action.Name } else { "$($Action.Name)（$($Action.Id)）" }
    $item = New-MenuItem -Text $label -Checkable $true -Checked ($Action.Id -eq $script:BaseActionId)
    $item.Tag = [string]$Action.Id
    $item.Add_Click({
        param($sender, $eventArgs)
        Note-Interaction
        Set-ActionBase -Id ([string]$sender.Tag) | Out-Null
    })
    return $item
}

function New-MenuItem {
    param(
        [string]$Text,
        [scriptblock]$OnClick,
        [bool]$Checkable = $false,
        [bool]$Checked = $false,
        [bool]$Enabled = $true
    )

    $item = [System.Windows.Forms.ToolStripMenuItem]::new($Text)
    $item.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
    $item.ForeColor = [System.Drawing.Color]::FromArgb(241, 236, 224)
    $item.Padding = [System.Windows.Forms.Padding]::new(5, 3, 5, 3)
    $item.CheckOnClick = $Checkable
    $item.Checked = $Checked
    $item.Enabled = $Enabled
    if ($null -ne $OnClick) {
        $item.Add_Click($OnClick)
    }
    return $item
}

$walkItem = New-MenuItem -Text "立即散步" -OnClick {
    Note-Interaction
    if ($script:IsWalking) { Stop-Walking } else { Start-Walking }
}
$chatItem = New-MenuItem -Text "和我说话" -OnClick {
    Note-Interaction
    Open-ChatWindow
}
$aiSettingsItem = New-MenuItem -Text "AI 接口设置" -OnClick {
    Note-Interaction
    Show-AiSettingsDialog
}
$voiceToggleItem = New-MenuItem -Text "声音开关" -Checkable $true -Checked $true -OnClick {
    $script:VoiceEnabled = $voiceToggleItem.Checked
    Save-Settings
    Show-TransientSpeechBubble -Text $(if ($script:VoiceEnabled) { "声音已开启" } else { "声音已关闭" })
}
$clearMemoryItem = New-MenuItem -Text "清除聊天记忆" -OnClick {
    $script:ChatHistory = @()
    Save-ChatHistory
    if ($null -ne $script:ChatHistoryBox) {
        $script:ChatHistoryBox.Clear()
    }
    [System.Windows.Forms.MessageBox]::Show((Get-PetText "ui.chatCleared"), $script:PetName) | Out-Null
}
$voiceModelsItem = New-MenuItem -Text "导入声音模型" -OnClick {
    Note-Interaction
    Show-VoiceModelImportDialog
}
$todoItem = New-MenuItem -Text "待办事项" -OnClick {
    Note-Interaction
    Show-TodoManagerWindow
}
$reminderItem = New-MenuItem -Text "提醒" -OnClick {
    Note-Interaction
    Show-ReminderManagerWindow
}
$countdownItem = New-MenuItem -Text "倒计时" -OnClick {
    Note-Interaction
    # 有进行中的倒计时则直接看进度，否则进入设置。
    if ($null -ne $script:CountdownEndsAt -and $script:CountdownEndsAt -gt [DateTime]::Now) {
        Show-CountdownStatusWindow
    }
    else {
        Show-CountdownDialog
    }
}
$autoWalkItem = New-MenuItem -Text "空闲时自动散步" -Checkable $true -Checked $true -OnClick {
    $script:AutoWalkEnabled = $autoWalkItem.Checked
    Note-Interaction
    Save-Settings
    Show-TransientSpeechBubble -Text $(if ($script:AutoWalkEnabled) { "散步已开启，空闲时我会四处走走" } else { "散步已关闭，我会安静待着" })
}
$idleSpeechItem = New-MenuItem -Text "空闲时主动说话" -Checkable $true -Checked $true -OnClick {
    $script:IdleSpeechEnabled = $idleSpeechItem.Checked
    Note-Interaction
    Save-Settings
    Show-TransientSpeechBubble -Text $(if ($script:IdleSpeechEnabled) { "主动说话已开启，我会偶尔和你搭话" } else { "主动说话已关闭，我只在你找我的时候说话" })
}
$smallerItem = New-MenuItem -Text "缩小" -OnClick { Set-PetSize ($script:Form.Width - 7) }
$largerItem = New-MenuItem -Text "放大" -OnClick { Set-PetSize ($script:Form.Width + 7) }
$defaultSizeItem = New-MenuItem -Text "默认大小" -OnClick { Set-PetSize $script:DefaultWidth }
$resetItem = New-MenuItem -Text "回到右下角" -OnClick { Reset-PetPosition }
$topmostItem = New-MenuItem -Text "始终置顶" -Checkable $true -Checked $true -OnClick {
    $script:Form.TopMost = $topmostItem.Checked
    Save-Settings
}
$updateItem = New-MenuItem -Text "检查更新" -OnClick {
    Note-Interaction
    Start-AppUpdateCheck -Manual $true
}
$versionItem = New-MenuItem -Text ("版本 " + (Get-AppVersionLabel)) -Enabled $false
$exitItem = New-MenuItem -Text "退出桌宠" -OnClick {
    Save-Settings
    $script:Form.Close()
}

$contextMenu = [System.Windows.Forms.ContextMenuStrip]::new()
$contextMenu.Font = [System.Drawing.Font]::new("Microsoft YaHei UI", 9)
$contextMenu.ShowImageMargin = $false
$contextMenu.Padding = [System.Windows.Forms.Padding]::new(5)
$contextMenu.Renderer = [System.Windows.Forms.ToolStripProfessionalRenderer]::new([PetMenuColorTable]::new())
$contextMenu.Items.Add($walkItem) | Out-Null
$contextMenu.Items.Add($autoWalkItem) | Out-Null
$contextMenu.Items.Add($idleSpeechItem) | Out-Null
$contextMenu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new()) | Out-Null
$contextMenu.Items.Add($chatItem) | Out-Null
$contextMenu.Items.Add($aiSettingsItem) | Out-Null
$contextMenu.Items.Add($voiceToggleItem) | Out-Null
$contextMenu.Items.Add($voiceModelsItem) | Out-Null
$contextMenu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new()) | Out-Null
$contextMenu.Items.Add($todoItem) | Out-Null
$contextMenu.Items.Add($reminderItem) | Out-Null
$contextMenu.Items.Add($countdownItem) | Out-Null
$contextMenu.Items.Add($clearMemoryItem) | Out-Null
$contextMenu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new()) | Out-Null
$contextMenu.Items.Add($smallerItem) | Out-Null
$contextMenu.Items.Add($largerItem) | Out-Null
$contextMenu.Items.Add($defaultSizeItem) | Out-Null
$contextMenu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new()) | Out-Null
$contextMenu.Items.Add($resetItem) | Out-Null
$contextMenu.Items.Add($topmostItem) | Out-Null
$contextMenu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new()) | Out-Null
$contextMenu.Items.Add($updateItem) | Out-Null
$contextMenu.Items.Add($versionItem) | Out-Null
$contextMenu.Items.Add($exitItem) | Out-Null
$contextMenu.Add_Opening({
    Note-Interaction
    $walkItem.Text = if ($script:IsWalking) { "停下散步" } else { "立即散步" }
    $autoWalkItem.Checked = $script:AutoWalkEnabled
    $idleSpeechItem.Checked = $script:IdleSpeechEnabled
    $topmostItem.Checked = $script:Form.TopMost
    $voiceToggleItem.Checked = $script:VoiceEnabled
    Update-UpdateMenuLabel
})
$script:Form.ContextMenuStrip = $contextMenu

$script:MovementTimer.Add_Tick({
    if (-not $script:IsWalking) { return }
    if ($script:Dragging) { return }
    if ($script:IsAutoWalking -and [DateTime]::UtcNow -ge $script:AutoWalkEndsAt) {
        Stop-Walking
        return
    }

    $area = Get-WorkArea
    $nextLeft = $script:Form.Left + (2 * $script:CurrentDirection)
    if ($nextLeft -lt $area.Left -or $nextLeft -gt ($area.Right - $script:Form.Width)) {
        Start-WalkSegment
    }
    elseif ([DateTime]::UtcNow -ge $script:NextDirectionChangeAt) {
        Start-WalkSegment
    }
    else {
        $script:Form.Left = $nextLeft
    }
})

$script:AutoWalkTimer.Add_Tick({
    if ($script:ChatBusy -or $script:DialogOpen -or $script:IsWalking -or [DateTime]::UtcNow -lt $script:NextAutoWalkAt) {
        if (($script:ChatBusy -or $script:DialogOpen -or $script:IsWalking) -and [DateTime]::UtcNow -ge $script:NextAutoWalkAt) {
            Schedule-NextAutoWalk
        }
        return
    }
    if ($null -ne $script:ChatForm -and $script:ChatForm.Visible) {
        Schedule-NextAutoWalk
        return
    }
    if ($script:QuickInputVisible -or ($null -ne $script:SpeechBubbleForm -and $script:SpeechBubbleForm.Visible)) {
        Schedule-NextAutoWalk
        return
    }
    if (-not $script:AutoWalkEnabled -and -not $script:IdleSpeechEnabled) {
        return
    }

    $speakRoll = $script:Random.NextDouble()
    if ($script:IdleSpeechEnabled -and (-not $script:AutoWalkEnabled -or $speakRoll -lt 0.42)) {
        $spoke = Send-IdleSpeech
        if ($spoke) { return }
        if (-not $script:AutoWalkEnabled) { Schedule-NextAutoWalk }
        else { Start-Walking -Automatic $true }
    }
    elseif ($script:AutoWalkEnabled) {
        Start-Walking -Automatic $true
    }
})

$script:HoverTimer.Add_Tick({
    $script:HoverTimer.Stop()
    if ($script:Form.Bounds.Contains([System.Windows.Forms.Cursor]::Position)) {
        Show-QuickInput
        Show-TodoBubble
    }
})

$script:QuickInputHideTimer.Add_Tick({
    $script:QuickInputHideTimer.Stop()
    if ($null -eq $script:QuickInputForm) {
        return
    }
    $cursor = [System.Windows.Forms.Cursor]::Position
    if ($script:QuickInputForm.Bounds.Contains($cursor) -or $script:QuickInputPinned) {
        return
    }
    Hide-QuickInput
})

$script:Form.Add_MouseDown({
    param($sender, $eventArgs)
    if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        if ($script:QuickInputVisible) {
            Hide-QuickInput
        }
        Note-Interaction
        $script:Dragging = $true
        $script:DragOffset = $eventArgs.Location
    }
})

$script:Form.Add_MouseEnter({
    Note-Interaction
    if (-not $script:QuickInputVisible) {
        $script:HoverTimer.Stop()
        $script:HoverTimer.Start()
    }
})

$script:Form.Add_MouseLeave({
    $script:HoverTimer.Stop()
    Hide-TodoBubble
    if ($script:QuickInputVisible) {
        $script:QuickInputHideTimer.Stop()
        $script:QuickInputHideTimer.Start()
    }
})

$script:Form.Add_Move({
    Update-OverlayPositions
})

$script:Form.Add_MouseMove({
    param($sender, $eventArgs)
    if ($script:Dragging -and $eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $screen = $script:Form.PointToScreen($eventArgs.Location)
        $script:Form.Location = [System.Drawing.Point]::new($screen.X - $script:DragOffset.X, $screen.Y - $script:DragOffset.Y)
        Clamp-WindowPosition
    }
})

$script:Form.Add_MouseUp({
    $script:Dragging = $false
    Save-Settings
})

$script:Form.Add_MouseWheel({
    param($sender, $eventArgs)
    Note-Interaction
    if ($eventArgs.Delta -gt 0) { Set-PetSize ($script:Form.Width + 6) } else { Set-PetSize ($script:Form.Width - 6) }
})

$script:Form.Add_Shown({
    Clear-GeneratedSpeechCache
    Load-VoiceLibrary
    $script:AiConfig = Load-AiConfig
    Load-ChatHistory
    Load-Todos
    if ($null -eq $script:ActiveVoiceModel) {
        $script:ActiveVoiceModel = Get-VoiceModels | Select-Object -First 1
    }
    if ($null -ne $script:ActiveVoiceModel) {
        $runtimeRoot = Join-Path $PSScriptRoot "voice-runtime"
        [System.IO.Directory]::CreateDirectory($runtimeRoot) | Out-Null
        [System.IO.File]::WriteAllText(
            (Join-Path $runtimeRoot "active-model.txt"),
            [string]$script:ActiveVoiceModel.id,
            [System.Text.UTF8Encoding]::new($false)
        )
    }
    if ($script:VoiceEnabled) {
        Ensure-VoiceApi
    }
    Show-Idle
    Restore-Settings
    Load-Reminders
    $script:AutoWalkTimer.Start()
    $script:OpeningGreetingTimer.Start()
    $script:ReminderCheckTimer = [System.Windows.Forms.Timer]::new()
    $script:ReminderCheckTimer.Interval = 30000
    $script:ReminderCheckTimer.Add_Tick({ Check-Reminders })
    $script:ReminderCheckTimer.Start()

    if ($null -eq $script:TrayIcon) {
        try {
            $trayBitmap = [System.Drawing.Bitmap]::FromFile($script:IdleImagePath)
            $trayIcon = [System.Drawing.Icon]::FromHandle($trayBitmap.GetHicon())
            $script:TrayIcon = [System.Windows.Forms.NotifyIcon]::new()
            $script:TrayIcon.Icon = $trayIcon
            $script:TrayIcon.Text = [string]$script:PetProfile["appTitle"]
            $script:TrayIcon.Visible = $true
            $script:TrayIcon.ContextMenuStrip = $contextMenu
            $script:TrayIcon.Add_DoubleClick({ Open-ChatWindow })
            $trayBitmap.Dispose()
        }
        catch {
            # 托盘初始化失败不影响主功能。
        }
    }

    if (-not $script:IsTestMode) {
        try {
            $script:AutoUpdateCheckTimer = [System.Windows.Forms.Timer]::new()
            $script:AutoUpdateCheckTimer.Interval = 4500
            $script:AutoUpdateCheckTimer.Add_Tick({
                $script:AutoUpdateCheckTimer.Stop()
                Start-AppUpdateCheck -Manual $false
            })
            $script:AutoUpdateCheckTimer.Start()
        }
        catch {
            # 自动更新检查失败不影响主功能。
        }
    }
})

$script:Form.Add_FormClosing({
    param($sender, $eventArgs)
    if (-not $script:AllowClose) {
        $eventArgs.Cancel = $true
        Start-FarewellAndClose
    }
})

$script:Form.Add_FormClosed({
    $script:MovementTimer.Stop()
    $script:AutoWalkTimer.Stop()
    $script:HoverTimer.Stop()
    $script:QuickInputHideTimer.Stop()
    $script:SpeechBubbleRevealTimer.Stop()
    $script:SpeechBubbleHideTimer.Stop()
    $script:SpeechPlaybackTimer.Stop()
    $script:OpeningGreetingTimer.Stop()
    $script:CloseAfterFarewellTimer.Stop()
    if ($null -ne $script:AutoUpdateCheckTimer) {
        $script:AutoUpdateCheckTimer.Stop()
        $script:AutoUpdateCheckTimer.Dispose()
        $script:AutoUpdateCheckTimer = $null
    }
    Stop-AppUpdateCheckProcess
    if ($null -ne $script:ReminderCheckTimer) {
        $script:ReminderCheckTimer.Stop()
        $script:ReminderCheckTimer.Dispose()
        $script:ReminderCheckTimer = $null
    }
    if ($null -ne $script:ReminderGenPollTimer) {
        $script:ReminderGenPollTimer.Stop()
        $script:ReminderGenPollTimer.Dispose()
        $script:ReminderGenPollTimer = $null
    }
    foreach ($job in @($script:ReminderGenJobs)) {
        try {
            if (-not $job.Process.HasExited) {
                $job.Process.Kill()
            }
            $job.Process.Dispose()
        }
        catch { }
        Remove-Item -LiteralPath $job.RequestPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $job.ResultPath -Force -ErrorAction SilentlyContinue
    }
    $script:ReminderGenJobs = @()
    foreach ($audio in $script:ReminderTempAudio) {
        if (-not [string]::IsNullOrWhiteSpace($audio) -and (Test-Path -LiteralPath $audio)) {
            try { [System.IO.File]::Delete($audio) } catch { }
        }
    }
    $script:ReminderTempAudio = @()
    Save-Todos
    if ($null -ne $script:TodoManagerWindow -and -not $script:TodoManagerWindow.IsDisposed) {
        $script:TodoManagerWindow.Close()
    }
    Hide-TodoBubble
    if ($null -ne $script:TrayIcon) {
        $script:TrayIcon.Visible = $false
        $script:TrayIcon.Dispose()
        $script:TrayIcon = $null
    }
    Stop-ChatApiProcess
    Stop-VoiceSynthesisRequest
    Clear-GeneratedSpeechCache
    if ($null -ne $script:CurrentVoicePlayer) {
        $script:CurrentVoicePlayer.Dispose()
    }
    if ($null -ne $script:CurrentVoiceSpeaker) {
        $script:CurrentVoiceSpeaker.Dispose()
    }
    if ($null -ne $script:ActiveSettingsDialog -and -not $script:ActiveSettingsDialog.IsDisposed) {
        $script:ActiveSettingsDialog.Close()
    }
    if ($null -ne $script:VoiceLibraryWindow -and -not $script:VoiceLibraryWindow.IsDisposed) {
        $script:VoiceLibraryWindow.Close()
    }
    $stopper = Join-Path $PSScriptRoot "stop-voice-api.ps1"
    if (Test-Path -LiteralPath $stopper) {
        Start-Process `
            -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
            -ArgumentList @("-NoProfile", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-File", $stopper) `
            -WindowStyle Hidden | Out-Null
    }
    Save-Settings
})

if ($SmokeTest) {
    $script:VoiceEnabled = $false
    $script:IdleSpeechEnabled = $false
    $script:SmokeStep = 0
    $script:SmokeFailure = $null
    $script:SmokeWalkDeadline = [DateTime]::MaxValue
    $smokeTimer = [System.Windows.Forms.Timer]::new()
    $smokeTimer.Interval = 20
    $smokeTimer.Add_Tick({
        # 验证逻辑全程 try-catch：失败时记录原因并安全关闭，绝不抛出未处理异常（避免弹出 JIT 调试对话框）。
        try {
            if ($CapturePath -and $script:SmokeStep -le 360 -and ($script:SmokeStep % 20 -eq 0)) {
                $captureDirectory = Split-Path -Parent $CapturePath
                if ($captureDirectory) {
                    [System.IO.Directory]::CreateDirectory($captureDirectory) | Out-Null
                }
                $captureBase = [System.IO.Path]::GetFileNameWithoutExtension($CapturePath)
                $captureExtension = [System.IO.Path]::GetExtension($CapturePath)
                $framePath = Join-Path $captureDirectory "$captureBase-step$($script:SmokeStep)$captureExtension"
                $bitmap = $script:Form.CaptureCurrentFrame()
                if ($null -ne $bitmap) {
                    try {
                        $bitmap.Save($framePath, [System.Drawing.Imaging.ImageFormat]::Png)
                    }
                    finally {
                        $bitmap.Dispose()
                    }
                }
            }

            if ($script:SmokeStep -eq 0) {
                $walkItem.PerformClick()
                $script:AutoWalkEndsAt = [DateTime]::UtcNow.AddSeconds(10)
                $script:NextDirectionChangeAt = [DateTime]::UtcNow.AddMilliseconds(3200)
            }
            elseif ($script:SmokeStep -eq 325) {
                if ($script:LeftFrameChangeCount -lt 25 -or
                    $script:RightFrameChangeCount -lt 25 -or
                    $script:DirectionSegmentCount -lt 2) {
                    $script:SmokeFailure = "GIF verification failed: left=$($script:LeftFrameChangeCount), right=$($script:RightFrameChangeCount), segments=$($script:DirectionSegmentCount)"
                    $smokeTimer.Stop()
                    $script:Form.Close()
                    return
                }
                # 开场问候气泡会停留约 8 秒（0.9s 出现 → 8.9s 消失），
                # 而气泡可见时 AutoWalkTimer 不触发散步，会遮蔽验证窗口。
                # 先收起问候气泡，并标记为已播放，防止慢启动时问候定时器晚到又把它弹出来。
                $script:OpeningGreetingPlayed = $true
                Hide-SpeechBubble
                Stop-Walking
                $script:AutoWalkEnabled = $true
                $script:AutoWalkEndsAt = [DateTime]::UtcNow.AddSeconds(30)
                $script:LastInteractionAt = [DateTime]::UtcNow.AddMinutes(-1)
                $script:NextAutoWalkAt = [DateTime]::UtcNow
                # 给自动散步定时器（1000ms）留足 6 秒墙钟窗口，用轮询而非单点判定。
                $script:SmokeWalkDeadline = [DateTime]::UtcNow.AddSeconds(6)
            }
            elseif ($script:SmokeStep -gt 325) {
                # 轮询等待空闲自动散步：不再依赖 step 计数（原先 425/475 单点判定与 1s 定时器竞态，间歇性失败）。
                if ($script:IsWalking -and $script:IsAutoWalking) {
                    Write-Host "Verified left GIF frames: $($script:LeftFrameChangeCount)"
                    Write-Host "Verified right GIF frames: $($script:RightFrameChangeCount)"
                    Write-Host "Verified direction segments: $($script:DirectionSegmentCount)"
                    Write-Host "Verified idle auto-walk trigger: true"
                    $smokeTimer.Stop()
                    Stop-Walking
                    $script:Form.Close()
                }
                elseif ([DateTime]::UtcNow -gt $script:SmokeWalkDeadline) {
                    $chatVisible = ($null -ne $script:ChatForm -and $script:ChatForm.Visible)
                    $bubbleVisible = ($null -ne $script:SpeechBubbleForm -and $script:SpeechBubbleForm.Visible)
                    $script:SmokeFailure = "Idle auto-walk verification failed: IsWalking=$($script:IsWalking), IsAutoWalking=$($script:IsAutoWalking), ChatBusy=$($script:ChatBusy), DialogOpen=$($script:DialogOpen), ChatVisible=$chatVisible, BubbleVisible=$bubbleVisible, BubbleKind=$($script:ActiveBubbleKind), QuickInput=$($script:QuickInputVisible)"
                    $smokeTimer.Stop()
                    $script:Form.Close()
                    return
                }
            }
            $script:SmokeStep++
        }
        catch {
            $script:SmokeFailure = "Smoke test exception: $($_.Exception.Message)"
            $smokeTimer.Stop()
            $script:Form.Close()
        }
    })
    $script:Form.Add_Shown({
        $smokeTimer.Start()
    })
    # 关闭后统一检查失败状态：不抛未处理异常，而是写错误到 stderr 并返回非零退出码。
    $script:Form.Add_FormClosed({
        if ($null -ne $script:SmokeFailure) {
            Write-Host "SMOKE TEST FAILED: $($script:SmokeFailure)"
            $script:SmokeExitCode = 1
        }
    })
}

if ($ChatSmokeTest) {
    if ([string]::IsNullOrWhiteSpace($env:HUJISHENG_CHAT_BASE_URL)) {
        $script:AiConfig = Load-AiConfig
        $apiKey = Get-ApiKey
    }
    else {
        $script:AiConfig = [pscustomobject][ordered]@{
            provider = "smoke"
            baseUrl = $env:HUJISHENG_CHAT_BASE_URL
            chatPath = $env:HUJISHENG_CHAT_PATH
            model = $env:HUJISHENG_CHAT_MODEL
            temperature = 0.2
            timeoutSeconds = 15
            historyLimit = 20
            extraHeaders = '{"X-Smoke-Test":"hujisheng"}'
            extraBody = '{}'
        }
        $apiKey = $env:HUJISHENG_CHAT_API_KEY
    }
    $reply = Invoke-ChatApi `
        -Config $script:AiConfig `
        -ApiKey $apiKey `
        -Messages @(
            [pscustomobject]@{ role = "system"; content = '你是《重返未来：1999》中的槲寄生。必须只返回严格 JSON，格式固定为 {"zh":"简体中文回答","en":"对应的自然英文翻译"}。zh 字段必须是简体中文，en 字段必须是自然英文。' },
            [pscustomobject]@{ role = "user"; content = "测试对话" }
        )
    $bilingual = ConvertFrom-BilingualReply -Reply $reply
    Write-Host "Chat smoke reply zh: $($bilingual.zh)"
    Write-Host "Chat smoke reply en: $($bilingual.en)"
    exit 0
}

if ($ConversationSmokeTest) {
    $script:SettingsDirectory = Join-Path $PSScriptRoot "voice-runtime\smoke-settings"
    [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
    $script:ChatHistoryPath = Join-Path $script:SettingsDirectory "chat-history.json"
    $script:SettingsPath = Join-Path $script:SettingsDirectory "settings.json"
    $script:TodosPath = Join-Path $script:SettingsDirectory "todos.json"
    $script:RemindersPath = Join-Path $script:SettingsDirectory "reminders.json"
    $script:AiConfig = Load-AiConfig
    Load-VoiceLibrary
    Load-ChatHistory
    $script:VoiceEnabled = $true
    Open-ChatWindow
    $script:ChatInputBox.Tag.ShowingPlaceholder = $false
    $script:ChatInputBox.Text = "你好，请用一句话介绍你自己。"
    $enterEvent = [System.Windows.Forms.KeyEventArgs]::new([System.Windows.Forms.Keys]::Enter)
    $onKeyDown = $script:ChatInputBox.GetType().GetMethod(
        "OnKeyDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    $initialAssistantCount = @($script:ChatHistory | Where-Object { $_.role -eq "assistant" }).Count
    $onKeyDown.Invoke($script:ChatInputBox, @($enterEvent))
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while ([DateTime]::UtcNow -lt $deadline) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 40
        $assistantCount = @($script:ChatHistory | Where-Object { $_.role -eq "assistant" }).Count
        if ($assistantCount -gt $initialAssistantCount -and -not $script:ChatBusy) { break }
    }
    $message = $script:ChatHistory |
        Where-Object { $_.role -eq "assistant" } |
        Select-Object -Last 1
    if ($null -eq $message -or [string]::IsNullOrWhiteSpace([string]$message.content)) {
        throw "Conversation smoke test did not receive an assistant reply."
    }
    Write-Host "Conversation smoke reply: $($message.content)"
    Hide-SpeechBubble
    try { & (Join-Path $PSScriptRoot "stop-voice-api.ps1") } catch { }
    $script:ChatForm.Dispose()
    if ($null -ne $script:SpeechBubbleForm) {
        $script:SpeechBubbleForm.Dispose()
    }
    [Environment]::Exit(0)
}

if ($QuickChatSmokeTest) {
    $script:SettingsDirectory = Join-Path $PSScriptRoot "voice-runtime\smoke-settings"
    [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
    $script:ChatHistoryPath = Join-Path $script:SettingsDirectory "chat-history.json"
    $script:SettingsPath = Join-Path $script:SettingsDirectory "settings.json"
    $script:TodosPath = Join-Path $script:SettingsDirectory "todos.json"
    $script:RemindersPath = Join-Path $script:SettingsDirectory "reminders.json"
    $script:AiConfig = Load-AiConfig
    Load-ChatHistory
    $script:VoiceEnabled = $false
    Show-QuickInput
    $script:QuickInputForm.Location = [System.Drawing.Point]::new(100, 220)
    [System.Windows.Forms.Application]::DoEvents()
    if (-not [string]::IsNullOrWhiteSpace($CapturePath)) {
        Save-ControlScreenshot -Control $script:QuickInputForm -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "quick-input")
    }
    Write-Host "Quick input placeholder text: $($script:QuickInputBox.Text)"
    $script:QuickInputBox.Tag.ShowingPlaceholder = $false
    $script:QuickInputBox.Text = "你好，请用一句话介绍你自己。"
    $enterEvent = [System.Windows.Forms.KeyEventArgs]::new([System.Windows.Forms.Keys]::Enter)
    $onKeyDown = $script:QuickInputBox.GetType().GetMethod(
        "OnKeyDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    $sendStartedAt = [DateTime]::UtcNow
    $onKeyDown.Invoke($script:QuickInputBox, @($enterEvent))
    $sendElapsed = ([DateTime]::UtcNow - $sendStartedAt).TotalMilliseconds

    # Request-ChatSend 通过 BeginInvoke 把发送排到下一轮消息循环；测试必须泵消息，
    # 否则请求还没发出就断言气泡，属于测试自身回归而非产品失败。
    $quickVisibleDeadline = [DateTime]::UtcNow.AddSeconds(4)
    while ([DateTime]::UtcNow -lt $quickVisibleDeadline) {
        if ($null -ne $script:SpeechBubbleForm -and $script:SpeechBubbleForm.Visible) { break }
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 20
    }
    if ($null -eq $script:SpeechBubbleForm -or -not $script:SpeechBubbleForm.Visible) {
        throw "Quick chat did not show the speech bubble."
    }
    if (-not $script:ChatBusy -or $sendElapsed -gt 800) {
        throw "Quick chat did not return to the UI thread promptly. elapsed=$sendElapsed ms"
    }
    $script:SpeechBubbleForm.Location = [System.Drawing.Point]::new(100, 80)
    $script:QuickSmokeInitialText = [string]$script:SpeechBubbleMessageLabel.Text
    $script:QuickSmokeRevealChanged = $false
    $script:QuickSmokeTimedOut = $false
    $quickSmokeDeadline = [DateTime]::UtcNow.AddSeconds(45)
    $quickSmokeTimer = [System.Windows.Forms.Timer]::new()
    $quickSmokeTimer.Interval = 50
    $quickSmokeTimer.Add_Tick({
        if ([string]$script:SpeechBubbleMessageLabel.Text -ne $script:QuickSmokeInitialText) {
            $script:QuickSmokeRevealChanged = $true
        }
        if ($script:SpeechBubblePhase -eq "complete") {
            $quickSmokeTimer.Stop()
            if (-not [string]::IsNullOrWhiteSpace($CapturePath)) {
                Save-ControlScreenshot `
                    -Control $script:SpeechBubbleForm `
                    -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "speech-bubble")
            }
            $script:SpeechBubbleForm.Close()
            return
        }
        if ([DateTime]::UtcNow -ge $quickSmokeDeadline) {
            $script:QuickSmokeTimedOut = $true
            $quickSmokeTimer.Stop()
            $script:SpeechBubbleForm.Close()
        }
    })
    $quickSmokeTimer.Start()
    [System.Windows.Forms.Application]::Run($script:SpeechBubbleForm)
    $quickSmokeTimer.Stop()
    $quickSmokeTimer.Dispose()

    if (-not $script:QuickSmokeRevealChanged) {
        throw "Speech bubble text did not reveal progressively. initial='$($script:QuickSmokeInitialText)' phase='$($script:SpeechBubblePhase)'"
    }
    if ($script:QuickSmokeTimedOut -or $script:SpeechBubblePhase -ne "complete") {
        throw "Speech bubble reveal did not complete."
    }
    if ($script:SpeechBubbleFullText -notmatch "(原文|English)" -or
        $script:SpeechBubbleFullText -notmatch "中文") {
        throw "Speech bubble did not contain foreign text and Chinese text."
    }
    $message = $script:ChatHistory |
        Where-Object { $_.role -eq "assistant" } |
        Select-Object -Last 1
    if ($null -eq $message -or [string]::IsNullOrWhiteSpace([string]$message.content)) {
        throw "Quick chat did not receive an assistant reply."
    }
    Write-Host "Quick chat bubble reveal verified."
    Write-Host "Quick chat reply: $($message.content)"
    $defaultQuickWidth = $script:QuickInputForm.Width
    $largeTestWidth = [Math]::Min($script:MaximumWidth, $script:DefaultWidth + 30)
    $smallTestWidth = [Math]::Max($script:MinimumWidth, $script:DefaultWidth - 20)
    if ($largeTestWidth -le $script:DefaultWidth) { $largeTestWidth = $script:MaximumWidth }
    if ($smallTestWidth -ge $script:DefaultWidth) { $smallTestWidth = $script:MinimumWidth }
    Set-PetSize $largeTestWidth
    $largeQuickWidth = $script:QuickInputForm.Width
    Set-PetSize $smallTestWidth
    $smallQuickWidth = $script:QuickInputForm.Width
    if (-not ($largeQuickWidth -gt $defaultQuickWidth -and $defaultQuickWidth -gt $smallQuickWidth)) {
        throw "Quick input did not scale with pet size."
    }
    Set-PetSize $script:DefaultWidth
    Write-Host "Quick input scaling verified."
    Open-ChatWindow
    $script:ChatForm.Location = [System.Drawing.Point]::new(120, 100)
    [System.Windows.Forms.Application]::DoEvents()
    Write-Host "Chat window history length: $($script:ChatHistoryBox.TextLength)"
    if (-not [string]::IsNullOrWhiteSpace($CapturePath)) {
        Save-ControlScreenshot -Control $script:ChatForm -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "chat-window")
    }
    Hide-SpeechBubble
    $script:QuickInputForm.Close()
    $script:ChatForm.Dispose()
    $script:Form.Close()
    exit 0
}

if ($IdleSpeechSmokeTest) {
    $script:SettingsDirectory = Join-Path $PSScriptRoot "voice-runtime\smoke-settings"
    [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
    $script:ChatHistoryPath = Join-Path $script:SettingsDirectory "chat-history.json"
    $script:SettingsPath = Join-Path $script:SettingsDirectory "settings.json"
    $script:TodosPath = Join-Path $script:SettingsDirectory "todos.json"
    $script:RemindersPath = Join-Path $script:SettingsDirectory "reminders.json"
    $script:AiConfig = Load-AiConfig
    Load-VoiceLibrary
    if (@(Get-VoiceLibraryEntries -Category "idle").Count -eq 0) {
        # 台词库为空（例如新建的桌宠档案）时，仅在内存里补一条测试台词用于冒烟。
        $script:VoiceLibrary += [pscustomobject]@{ id = "smoke-idle"; category = "idle"; zh = "测试空闲台词"; en = "Smoke idle line."; audio = "" }
    }
    Load-ChatHistory
    $script:VoiceEnabled = $true
    $script:IdleSpeechEnabled = $true
    $historyCount = @($script:ChatHistory).Count
    Send-IdleSpeech
    # 无预录音频的台词会现场合成语音，气泡在合成完成后才出现，需要泵消息等待。
    $appearDeadline = [DateTime]::UtcNow.AddSeconds(25)
    while (-not ($null -ne $script:SpeechBubbleForm -and $script:SpeechBubbleForm.Visible) -and
        [DateTime]::UtcNow -lt $appearDeadline) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 50
    }
    if ($null -eq $script:SpeechBubbleForm -or -not $script:SpeechBubbleForm.Visible) {
        throw "Idle speech did not show the speech bubble."
    }

    $script:IdleSpeechSmokeTimedOut = $false
    $idleSmokeDeadline = [DateTime]::UtcNow.AddSeconds(45)
    $idleSmokeTimer = [System.Windows.Forms.Timer]::new()
    $idleSmokeTimer.Interval = 50
    $idleSmokeTimer.Add_Tick({
        if ($script:SpeechBubblePhase -eq "complete") {
            $idleSmokeTimer.Stop()
            $script:SpeechBubbleForm.Close()
            return
        }
        if ([DateTime]::UtcNow -ge $idleSmokeDeadline) {
            $script:IdleSpeechSmokeTimedOut = $true
            $idleSmokeTimer.Stop()
            $script:SpeechBubbleForm.Close()
        }
    })
    $idleSmokeTimer.Start()
    [System.Windows.Forms.Application]::Run($script:SpeechBubbleForm)
    $idleSmokeTimer.Stop()
    $idleSmokeTimer.Dispose()

    if ($script:IdleSpeechSmokeTimedOut -or $script:SpeechBubblePhase -ne "complete") {
        throw "Idle speech reveal did not complete."
    }
    if ([string]::IsNullOrWhiteSpace([string]$script:SpeechBubbleFullText)) {
        throw "Idle speech bubble was empty."
    }
    if (@($script:ChatHistory).Count -ne $historyCount) {
        throw "Idle speech should not be appended to chat history."
    }
    Write-Host "Idle speech bubble verified."
    Write-Host "Idle speech reply: $($script:SpeechBubbleFullText)"
    Hide-SpeechBubble
    $script:AllowClose = $true
    $script:Form.Close()
    exit 0
}

if ($TodoSmokeTest) {
    # 预置示例待办，验证列表自绘与窗口渲染。
    $script:Todos = @(
        [pscustomobject]@{ id = "smoke-1"; text = "smoke sample alpha"; done = $false; createdAt = "2026-09-19T00:00:00.000Z" },
        [pscustomobject]@{ id = "smoke-2"; text = "smoke sample beta"; done = $false; createdAt = "2026-09-19T00:00:00.000Z" },
        [pscustomobject]@{ id = "smoke-3"; text = "smoke sample done"; done = $true; createdAt = "2026-09-18T00:00:00.000Z" }
    )
    $script:TodoCaptureTimer = [System.Windows.Forms.Timer]::new()
    $script:TodoCaptureTimer.Interval = 900
    $script:TodoCaptureTimer.Add_Tick({
        $script:TodoCaptureTimer.Stop()
        if (-not [string]::IsNullOrWhiteSpace($CapturePath) -and
            $null -ne $script:TodoManagerWindow) {
            Save-ControlScreenshot `
                -Control $script:TodoManagerWindow `
                -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "todo")
        }
        if ($null -ne $script:TodoManagerWindow) {
            $script:TodoManagerWindow.Close()
        }
    })
    Show-TodoManagerWindow
    if ($null -eq $script:TodoManagerWindow) {
        throw "Todo manager window did not open."
    }
    $script:TodoCaptureTimer.Start()
    [System.Windows.Forms.Application]::Run($script:TodoManagerWindow)
    $script:TodoCaptureTimer.Dispose()
    Write-Host "Todo window render verified."
    [Environment]::Exit(0)
}

if ($CommandParseTest) {
    # 语音指令解析单元测试：只测纯解析函数，不启动窗体。
    $cases = @(
        @{ In = "倒计时 25 分钟"; Action = "countdown"; Minutes = 25 },
        @{ In = "倒计时25分钟"; Action = "countdown"; Minutes = 25 },
        @{ In = "番茄钟 30 分钟"; Action = "countdown"; Minutes = 30 },
        @{ In = "计时 1 小时"; Action = "countdown"; Minutes = 60 },
        @{ In = "专注 45 分钟"; Action = "countdown"; Minutes = 45 },
        @{ In = "15 分钟后提醒我喝水"; Action = "reminder"; Minutes = 15; Label = "喝水" },
        @{ In = "提醒我 10 分钟后开会"; Action = "reminder"; Minutes = 10; Label = "开会" },
        @{ In = "半小时后叫我休息"; Action = "reminder"; Minutes = 30; Label = "休息" },
        @{ In = "1 小时后提醒我站起来走走"; Action = "reminder"; Minutes = 60; Label = "站起来走走" },
        @{ In = "下午 3 点提醒我打电话"; Action = "reminder"; HasFireAt = $true; Label = "打电话" },
        @{ In = "明天 9 点叫我起床"; Action = "reminder"; HasFireAt = $true; Label = "起床" },
        @{ In = "20:30 提醒我吃药"; Action = "reminder"; HasFireAt = $true; Label = "吃药" },
        @{ In = "晚上 11 点告诉我洗澡"; Action = "reminder"; HasFireAt = $true; Label = "洗澡" },
        @{ In = "8 点提醒我开会"; Action = "reminder"; HasFireAt = $true; Label = "开会" },
        @{ In = "提醒一下我 20 分钟后喝水"; Action = "reminder"; Minutes = 20; Label = "喝水" },
        @{ In = "今天天气怎么样"; Action = $null },
        @{ In = "给我讲个笑话"; Action = $null },
        @{ In = "你好呀槲寄生"; Action = $null }
    )
    $fail = 0
    foreach ($c in $cases) {
        $r = Resolve-PetCommand -Text $c.In
        $ok = ($r.Action -eq $c.Action)
        if ($ok -and $null -ne $c.Action) {
            if ($c.Action -eq 'countdown') { $ok = ($r.Minutes -eq $c.Minutes) }
            elseif ($c.Action -eq 'reminder') {
                if ($c.ContainsKey('Minutes')) {
                    $ok = ([Math]::Abs(($r.FireAt - [DateTime]::Now).TotalMinutes - $c.Minutes) -lt 2)
                }
                if ($ok -and $c.ContainsKey('Label')) { $ok = ($r.Label -eq $c.Label) }
                if ($ok -and $c.ContainsKey('HasFireAt')) { $ok = ($null -ne $r.FireAt) }
            }
        }
        if ($ok) {
            Write-Host ("OK:   {0}  ->  {1} | min={2} | label={3}" -f $c.In, $r.Action, $r.Minutes, $r.Label)
        }
        else {
            $fail++
            Write-Host ("FAIL: {0}  ->  got Action={1} min={2} label={3}" -f $c.In, $r.Action, $r.Minutes, $r.Label)
        }
    }
    Write-Host ("CommandParseTest: {0} passed, {1} failed" -f ($cases.Count - $fail), $fail)
    [Environment]::Exit($(if ($fail -gt 0) { 1 } else { 0 }))
}

if ($CountdownBubbleSmokeTest) {
    # 倒计时常驻气泡验证：显示 → 时间格式 → 每秒刷新 → 手动隐藏。
    $script:VoiceEnabled = $false
    $script:IdleSpeechEnabled = $false
    $script:Form.Add_Shown({
        try {
            Start-Countdown -Minutes 25 -Label "专注写作"
            [System.Windows.Forms.Application]::DoEvents()
            $vis1 = ($null -ne $script:CountdownBubbleForm -and $script:CountdownBubbleForm.Visible)
            $time1 = $script:CountdownBubbleTimeLabel.Text
            $fmtOk = ($time1 -match '^\d{2}:\d{2}$')
            Start-Sleep -Milliseconds 1200
            [System.Windows.Forms.Application]::DoEvents()
            $time2 = $script:CountdownBubbleTimeLabel.Text
            $changed = ($time2 -ne $time1)
            Hide-CountdownBubble
            $hidden = (-not $script:CountdownBubbleForm.Visible)
            Write-Host "visible=$vis1 fmt=$fmtOk time=$time1->$time2 changed=$changed hidden=$hidden"
            $all = $vis1 -and $fmtOk -and $changed -and $hidden
            Write-Host "CountdownBubbleSmokeTest: $(if ($all) { 'PASS' } else { 'FAIL' })"
            [Environment]::Exit($(if ($all) { 0 } else { 1 }))
        }
        catch {
            Write-Host "CountdownBubbleSmokeTest exception: $($_.Exception.Message)"
            [Environment]::Exit(1)
        }
    })
    [System.Windows.Forms.Application]::Run($script:Form)
}

if ($ReminderSmokeTest) {
    # 预置示例提醒和进行中的倒计时，验证管理窗口与状态窗口渲染。
    $script:SettingsDirectory = Join-Path $PSScriptRoot "voice-runtime\smoke-settings"
    [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
    $script:Reminders = @(
        [pscustomobject]@{ id = "smoke-r1"; fireDate = ([DateTime]::Now.AddMinutes(30)).ToString("o"); time = "20:45"; text = "喝水"; zh = "喝水"; en = ""; audio = ""; fired = $false },
        [pscustomobject]@{ id = "smoke-r2"; fireDate = ([DateTime]::Now.AddHours(2)).ToString("o"); time = "22:15"; text = "开会"; zh = "开会"; en = ""; audio = ""; fired = $false }
    )
    $script:CountdownEndsAt = [DateTime]::Now.AddMinutes(25)
    $script:CountdownTotalSeconds = 25 * 60
    $script:CountdownLabel = "专注写作"
    $script:ReminderCaptureTimer = [System.Windows.Forms.Timer]::new()
    $script:ReminderCaptureTimer.Interval = 900
    $script:ReminderCaptureTimer.Add_Tick({
        $script:ReminderCaptureTimer.Stop()
        if (-not [string]::IsNullOrWhiteSpace($CapturePath) -and
            $null -ne $script:ReminderManagerWindow) {
            # CopyFromScreen 只能截到屏幕真实像素：挪到屏幕右侧 + 置顶，避免被编辑器遮挡。
            $area = Get-WorkArea
            $script:ReminderManagerWindow.TopMost = $true
            $script:ReminderManagerWindow.Location = [System.Drawing.Point]::new(
                $area.Right - $script:ReminderManagerWindow.Width - 24,
                [int](($area.Top + $area.Bottom - $script:ReminderManagerWindow.Height) / 2))
            $script:ReminderManagerWindow.Activate()
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 200
            [System.Windows.Forms.Application]::DoEvents()
            Save-ControlScreenshot `
                -Control $script:ReminderManagerWindow `
                -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "reminder")
        }
        if ($null -ne $script:ReminderManagerWindow) {
            $script:ReminderManagerWindow.Close()
        }
    })
    Show-ReminderManagerWindow
    if ($null -eq $script:ReminderManagerWindow) {
        throw "Reminder manager window did not open."
    }
    $script:ReminderCaptureTimer.Start()
    [System.Windows.Forms.Application]::Run($script:ReminderManagerWindow)
    $script:ReminderCaptureTimer.Dispose()
    Write-Host "Reminder manager window render verified."

    # 第二阶段：清空提醒并把窗口拉大到 900x620，验证空态插画在大窗口下仍保持居中
    #（用户反馈：窗口放大后背景图案偏在一侧）。
    $script:Reminders = @()
    $script:ReminderEmptyCaptureTimer = [System.Windows.Forms.Timer]::new()
    $script:ReminderEmptyCaptureTimer.Interval = 900
    $script:ReminderEmptyCaptureTimer.Add_Tick({
        $script:ReminderEmptyCaptureTimer.Stop()
        if ($null -ne $script:ReminderManagerWindow -and -not $script:ReminderManagerWindow.IsDisposed) {
            $script:ReminderManagerWindow.ClientSize = [System.Drawing.Size]::new(900, 620)
            $area = Get-WorkArea
            $script:ReminderManagerWindow.TopMost = $true
            $script:ReminderManagerWindow.Location = [System.Drawing.Point]::new(
                $area.Right - $script:ReminderManagerWindow.Width - 24,
                [int](($area.Top + $area.Bottom - $script:ReminderManagerWindow.Height) / 2))
            $script:ReminderManagerWindow.Activate()
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 200
            [System.Windows.Forms.Application]::DoEvents()
            if (-not [string]::IsNullOrWhiteSpace($CapturePath)) {
                Save-ControlScreenshot `
                    -Control $script:ReminderManagerWindow `
                    -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "reminder-enlarged")
            }
            $script:ReminderManagerWindow.Close()
        }
    })
    Show-ReminderManagerWindow
    $script:ReminderEmptyCaptureTimer.Start()
    [System.Windows.Forms.Application]::Run($script:ReminderManagerWindow)
    $script:ReminderEmptyCaptureTimer.Dispose()
    Write-Host "Enlarged empty-state centering verified."

    # 第二阶段：验证倒计时状态窗口。Show-CountdownStatusWindow 是模态对话框，
    # 先启动关闭定时器（模态消息循环会泵它），定时器负责截图并关闭对话框。
    $countdownCloseTimer = [System.Windows.Forms.Timer]::new()
    $countdownCloseTimer.Interval = 900
    $countdownCloseTimer.Add_Tick({
        $countdownCloseTimer.Stop()
        if (-not [string]::IsNullOrWhiteSpace($CapturePath) -and
            $null -ne $script:ActiveCountdownStatusDialog) {
            # 同样挪到屏幕右侧 + 置顶再截图。
            $area = Get-WorkArea
            $script:ActiveCountdownStatusDialog.TopMost = $true
            $script:ActiveCountdownStatusDialog.Location = [System.Drawing.Point]::new(
                $area.Right - $script:ActiveCountdownStatusDialog.Width - 24,
                [int](($area.Top + $area.Bottom - $script:ActiveCountdownStatusDialog.Height) / 2))
            $script:ActiveCountdownStatusDialog.Activate()
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 200
            [System.Windows.Forms.Application]::DoEvents()
            Save-ControlScreenshot `
                -Control $script:ActiveCountdownStatusDialog `
                -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "countdown")
        }
        if ($null -ne $script:ActiveCountdownStatusDialog) {
            $script:ActiveCountdownStatusDialog.Close()
        }
    })
    $countdownCloseTimer.Start()
    Show-CountdownStatusWindow
    $countdownCloseTimer.Dispose()
    Write-Host "Countdown status window render verified."
    [Environment]::Exit(0)
}

if ($DialogSmokeTest) {
    # 对话框渲染验证：添加提醒 / 倒计时设置 / 导入声音模型 / 提醒管理空态。
    # 每阶段先启动截图定时器（模态消息循环会泵它），到点挪到屏幕右侧截图并关闭。
    $script:SettingsDirectory = Join-Path $PSScriptRoot "voice-runtime\smoke-settings"
    [System.IO.Directory]::CreateDirectory($script:SettingsDirectory) | Out-Null
    $script:DialogSmokeStep = 1
    $dialogSmokeLog = Join-Path $env:TEMP "hujisheng-dialog-smoke.log"
    [System.IO.File]::WriteAllText($dialogSmokeLog, "start$([Environment]::NewLine)")

    $dialogCaptureTimer = [System.Windows.Forms.Timer]::new()
    $dialogCaptureTimer.Interval = 900
    $dialogCaptureTimer.Add_Tick({
        param($sender, $eventArgs)
        try {
            $sender.Stop()
            # 后台进程拿不到前台激活，ActiveForm 可能取不到；直接用脚本引用定位当前对话框
            $active = $script:ActiveDialogForm
            if ($script:DialogSmokeStep -eq 4) {
                $active = $script:ReminderManagerWindow
            }
            if ($null -ne $active -and -not $active.IsDisposed) {
                $active.TopMost = $true
                $area = Get-WorkArea
                $active.Location = [System.Drawing.Point]::new(
                    $area.Right - $active.Width - 24,
                    [int](($area.Top + $area.Bottom - $active.Height) / 2))
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 250
                [System.Windows.Forms.Application]::DoEvents()
                if (-not [string]::IsNullOrWhiteSpace($CapturePath)) {
                    Save-ControlScreenshot -Control $active -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix ("dialog-" + $script:DialogSmokeStep))
                }
                $active.Close()
                [System.IO.File]::AppendAllText($dialogSmokeLog, "closed step=$($script:DialogSmokeStep)$( [Environment]::NewLine)")
            }
        }
        catch {
            [System.IO.File]::AppendAllText($dialogSmokeLog, "tick error: $($_.Exception.Message) @ $($_.InvocationInfo.ScriptLineNumber)$( [Environment]::NewLine)")
        }
    })

    $dialogCaptureTimer.Start()
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase1 enter$( [Environment]::NewLine)")
    Show-ReminderDialog
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase1 exit$( [Environment]::NewLine)")
    $script:DialogSmokeStep = 2
    $dialogCaptureTimer.Start()
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase2 enter$( [Environment]::NewLine)")
    Show-CountdownDialog
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase2 exit$( [Environment]::NewLine)")
    $script:DialogSmokeStep = 3
    $dialogCaptureTimer.Start()
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase3 enter$( [Environment]::NewLine)")
    Show-VoiceModelImportDialog
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase3 exit$( [Environment]::NewLine)")
    $script:DialogSmokeStep = 4
    # 第四阶段：清空提醒，验证管理窗口的槲寄生空态插画
    $script:Reminders = @()
    $dialogCaptureTimer.Start()
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase4 enter$( [Environment]::NewLine)")
    Show-ReminderManagerWindow
    if ($null -ne $script:ReminderManagerWindow) {
        [System.Windows.Forms.Application]::Run($script:ReminderManagerWindow)
    }
    [System.IO.File]::AppendAllText($dialogSmokeLog, "phase4 exit$( [Environment]::NewLine)")
    $dialogCaptureTimer.Dispose()
    Write-Host "Dialog renders verified."
    [Environment]::Exit(0)
}

if ($VoiceLibrarySmokeTest) {
    Load-VoiceLibrary
    foreach ($category in @((Get-VoiceLibraryCategoryLabels).Keys)) {
        $entries = @(Get-VoiceLibraryEntries -Category $category)
        foreach ($entry in $entries) {
            if ([string]::IsNullOrWhiteSpace([string]$entry.audio)) { continue }
            $audioPath = Join-Path $script:VoiceLibraryRoot ([string]$entry.audio)
            if (-not (Test-Path -LiteralPath $audioPath)) {
                throw "Missing voice library audio: $audioPath"
            }
        }
    }
    $script:VoiceLibraryCaptureTimer = [System.Windows.Forms.Timer]::new()
    $script:VoiceLibraryCaptureTimer.Interval = 900
    $script:VoiceLibraryCaptureTimer.Add_Tick({
        $script:VoiceLibraryCaptureTimer.Stop()
        if (-not [string]::IsNullOrWhiteSpace($CapturePath) -and
            $null -ne $script:VoiceLibraryWindow) {
            Save-ControlScreenshot `
                -Control $script:VoiceLibraryWindow `
                -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "voice-library")
        }
        if ($null -ne $script:VoiceLibraryWindow) {
            $script:VoiceLibraryWindow.Close()
        }
    })
    Open-VoiceLibraryWindow
    $script:VoiceLibraryCaptureTimer.Start()
    [System.Windows.Forms.Application]::Run($script:VoiceLibraryWindow)
    $script:VoiceLibraryCaptureTimer.Dispose()
    Write-Host "Voice library render verified."
    [Environment]::Exit(0)
}

if ($SettingsSmokeTest) {
    $script:SettingsCaptureTimer = [System.Windows.Forms.Timer]::new()
    $script:SettingsCaptureTimer.Interval = if ($env:HUJISHENG_KEEP_SETTINGS_OPEN) {
        30000
    }
    else {
        900
    }
    $script:SettingsCaptureTimer.Add_Tick({
        $script:SettingsCaptureTimer.Stop()
        if (-not [string]::IsNullOrWhiteSpace($CapturePath) -and
            $null -ne $script:ActiveSettingsDialog) {
            $script:ActiveSettingsDialog.ClientSize = [System.Drawing.Size]::new(1360, 1000)
            [System.Windows.Forms.Application]::DoEvents()
            Save-ControlScreenshot `
                -Control $script:ActiveSettingsDialog `
                -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "settings")
            # 最小尺寸 1120x840：验证输入列宽收缩后不再溢出卡片右缘（贴边裁切修复）
            $script:ActiveSettingsDialog.ClientSize = [System.Drawing.Size]::new(1120, 840)
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 200
            [System.Windows.Forms.Application]::DoEvents()
            Save-ControlScreenshot `
                -Control $script:ActiveSettingsDialog `
                -Path (Get-CaptureVariantPath -BasePath $CapturePath -Suffix "settings-min")
        }
        if ($null -ne $script:ActiveSettingsDialog) {
            $script:ActiveSettingsDialog.Close()
        }
    })
    $script:SettingsCaptureTimer.Start()
    Show-AiSettingsDialog
    if ($null -eq $script:ActiveSettingsDialog) {
        throw "Settings dialog did not open."
    }
    [System.Windows.Forms.Application]::Run($script:ActiveSettingsDialog)
    $script:SettingsCaptureTimer.Stop()
    $script:SettingsCaptureTimer.Dispose()
    Write-Host "Settings dialog render verified."
    [Environment]::Exit(0)
}

if ($VoiceSmokeTest) {
    $script:ActiveVoiceModel = Get-VoiceModels | Select-Object -First 1
    Ensure-VoiceApi
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while (-not (Test-VoiceApiReady) -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
    }
    if (-not (Test-VoiceApiReady)) {
        throw "Voice API did not become ready."
    }
    $script:VoiceEnabled = $true
    if ((Get-PetSpeechLanguageCode) -eq "ja") {
        $script:PendingSpeechEnglish = "きょうのかぜは、やさしいね。もうすこし、そばにいてね。"
    }
    else {
        $script:PendingSpeechEnglish = "The wind is gentle today. Stay with me for a while."
    }
    $script:PendingSpeechChinese = "今天的风很温柔，再陪我一会儿吧。"
    $target = Join-Path $env:TEMP "$($script:TempFilePrefix)-speech.wav"
    if (Test-Path -LiteralPath $target) {
        [System.IO.File]::Delete($target)
    }
    Speak-Text `
        -Text $script:PendingSpeechEnglish `
        -English $script:PendingSpeechEnglish `
        -Chinese $script:PendingSpeechChinese
    $deadline = [DateTime]::UtcNow.AddSeconds(120)
    while ($null -ne $script:VoiceHttpTask -and [DateTime]::UtcNow -lt $deadline) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 50
    }
    if ($null -ne $script:VoiceHttpTask) {
        throw "Asynchronous voice synthesis did not complete."
    }
    if (-not (Test-Path -LiteralPath $target) -or (Get-Item -LiteralPath $target).Length -le 0) {
        throw "GPT-SoVITS did not create an output WAV."
    }
    if (-not $script:SpeechBubbleForm.Visible -or
        ($script:SpeechBubblePhase -ne "english" -and $script:SpeechBubblePhase -ne "chinese")) {
        throw "Speech bubble did not start when voice playback began."
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    while ((-not $script:SpeechPlaybackCompleted -or $script:SpeechBubblePhase -ne "complete") -and
        [DateTime]::UtcNow -lt $deadline) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 50
    }
    if (-not $script:SpeechPlaybackCompleted -or
        $script:SpeechBubblePhase -ne "complete" -or
        $script:SpeechBubbleHideTimer.Interval -ne 8000 -or
        -not $script:SpeechBubbleHideTimer.Enabled) {
        throw "Speech bubble was not scheduled to hide 8 seconds after speech playback."
    }
    Write-Host "Voice smoke output: $target"
    Hide-SpeechBubble
    & (Join-Path $PSScriptRoot "stop-voice-api.ps1")
    exit 0
}

if ($EmptyStateSmokeTest) {
    # 真实 WinForms 绘制回归：待办/提醒窗口在“空列表”时都会绘制 New-EmptyState 插画。
    # 之前的 DrawCurve 数组类型错误只会弹出 ThreadException 对话框，渲染测试看不出来；
    # 这里通过 UI 线程异常钩子强制断言“窗口打开 + 重绘期间没有未处理异常”。
    $script:VoiceEnabled = $false
    $script:IdleSpeechEnabled = $false
    $script:AutoWalkEnabled = $false
    $script:Todos = @()
    $script:Reminders = @()
    $script:LastUiException = $null
    try {
        $script:Form.Show()
        [System.Windows.Forms.Application]::DoEvents()

        Show-TodoManagerWindow
        $deadline = [DateTime]::UtcNow.AddSeconds(1.2)
        while ([DateTime]::UtcNow -lt $deadline) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 40
        }
        if ($null -ne $script:LastUiException) { throw "待办空态绘制出现 UI 异常：$($script:LastUiException.Message)" }
        Write-Host "Todo empty-state rendered without UI exception."
        if ($null -ne $script:TodoManagerWindow -and -not $script:TodoManagerWindow.IsDisposed) { $script:TodoManagerWindow.Close() }
        [System.Windows.Forms.Application]::DoEvents()

        $script:LastUiException = $null
        Show-ReminderManagerWindow
        $deadline = [DateTime]::UtcNow.AddSeconds(1.2)
        while ([DateTime]::UtcNow -lt $deadline) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 40
        }
        if ($null -ne $script:LastUiException) { throw "提醒空态绘制出现 UI 异常：$($script:LastUiException.Message)" }
        Write-Host "Reminder empty-state rendered without UI exception."
        if ($null -ne $script:ReminderManagerWindow -and -not $script:ReminderManagerWindow.IsDisposed) { $script:ReminderManagerWindow.Close() }
        [System.Windows.Forms.Application]::DoEvents()

        Write-Host "EmptyStateSmokeTest: PASS"
        [Environment]::Exit(0)
    }
    catch {
        Write-Host "EmptyStateSmokeTest: FAIL - $($_.Exception.Message)"
        [Environment]::Exit(1)
    }
}

[void][System.Windows.Forms.Application]::Run($script:Form)

if ($script:ArtMode -eq "frames") {
    if ($null -ne $script:IdleFrames) {
        foreach ($frame in $script:IdleFrames) {
            if ($null -ne $frame) { $frame.Dispose() }
        }
    }
}
else {
    if ($null -ne $script:IdleImage) { $script:IdleImage.Dispose() }
    if ($null -ne $script:LeftGif) { $script:LeftGif.Dispose() }
    if ($null -ne $script:RightGif) { $script:RightGif.Dispose() }
}

# 冒烟测试失败时返回非零退出码，供调用方判断；绝不依赖未处理异常。
if ($null -ne $script:SmokeExitCode -and $script:SmokeExitCode -ne 0) {
    exit $script:SmokeExitCode
}
