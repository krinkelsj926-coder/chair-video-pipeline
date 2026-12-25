param([string]$AutoSource = '', [string]$AutoPostDir = '', [switch]$AutoUncheck, [switch]$AutoTestCycle, [switch]$NoSingleInstance, [string]$DeliverDir = 'E:\Video\Complete', [string]$MetaDir = '')
$script:AutoUncheckSw = [bool]$AutoUncheck
$ErrorActionPreference = 'Continue'
# 强制 WPF 走软件渲染：某些显卡驱动/远程会话下 D3D 合成失败，会只画窗口背景不画内容
try {
    [System.Windows.Media.RenderOptions]::ProcessRenderMode = [System.Windows.Interop.RenderMode]::SoftwareOnly
} catch {}
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
[System.Windows.Forms.Application]::EnableVisualStyles()

# 单实例锁：避免同一份 Chair 被重复打开后同时写同一个输出目录
if (-not $NoSingleInstance) {
    $script:SingleInstance = $null
    try {
        $createdNew = $false
        $script:SingleInstance = [System.Threading.Mutex]::new($true, 'Local\ChairVideoPipelineGui_SingleInstance', [ref]$createdNew)
        if (-not $createdNew) {
            try {
                $wshInst = New-Object -ComObject WScript.Shell
                [void]$wshInst.Popup('Chair 视频流水线已经在运行中，请切换到已打开的窗口。', 4, 'Chair 视频流水线', 64)
            } catch { }
            exit 0
        }
    } catch { }
}

$ChairRoot = Split-Path -Parent $PSCommandPath
$script:ChairVersion = 'dev'
try { $vTxt = Get-Content -LiteralPath (Join-Path $ChairRoot 'VERSION') -Raw -Encoding UTF8 -ErrorAction Stop; if ($vTxt -and $vTxt.Trim()) { $script:ChairVersion = $vTxt.Trim() } } catch { }
$VE = Join-Path $ChairRoot 've.ps1'
$POSTPROC = Join-Path $ChairRoot 'postproc.ps1'
$OutRoot = Join-Path $ChairRoot '输出'
if (-not (Test-Path -LiteralPath $OutRoot)) { New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null }
if ($DeliverDir -and -not $MetaDir) { $MetaDir = Join-Path $DeliverDir '_meta' }
if ($DeliverDir -and -not (Test-Path -LiteralPath $DeliverDir)) { New-Item -ItemType Directory -Path $DeliverDir -Force -ErrorAction SilentlyContinue | Out-Null }
if ($MetaDir -and -not (Test-Path -LiteralPath $MetaDir)) { New-Item -ItemType Directory -Path $MetaDir -Force -ErrorAction SilentlyContinue | Out-Null }
$script:SettingsFile = Join-Path $ChairRoot 'gui_settings.json'
$script:LoadingSettings = $false
$script:PreflightCache = $null

# Start-Process 用空格拼接参数数组，路径里带空格必须自己补引号，否则会被拆成多个参数
function Quote-Arg([string]$s) {
    if ($null -eq $s -or $s -eq '') { return '""' }
    if ($s -match '[\s"]') { return '"' + ($s -replace '"', '\"') + '"' }
    return $s
}

# 只结束给定进程及其子孙进程（绝不按进程名全局查杀）
function Rotate-BigLogs {
    foreach ($nm in @('_gui_run.log','_gui_err.log','_gui_post.log','_gui_post_err.log','_gui_ascii.log','_gui_dbg.txt','esrgan.err.log')) {
        $fp = Join-Path $OutRoot $nm
        if (Test-Path -LiteralPath $fp) {
            $fi = Get-Item -LiteralPath $fp -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -gt 4MB) {
                $bak = $fp + '.1'
                try { if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue }; Move-Item -LiteralPath $fp -Destination $bak -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
    }
}
Rotate-BigLogs

function Get-PreflightInfo([string]$path) {
    $fi = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if (-not $fi) { return @{ Key=''; Warnings=@(); Ok=$false } }
    $key = $fi.FullName + '|' + $fi.Length + '|' + $fi.LastWriteTimeUtc.Ticks
    if ($script:PreflightCache -and $script:PreflightCache.Key -eq $key) { return $script:PreflightCache }
    $res = @{ Key=$key; Warnings=@(); Ok=$false }
    try {
        $pf = Join-Path $ChairRoot 'preflight.ps1'
        if (Test-Path -LiteralPath $pf) {
            $raw = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pf -Path $path -Json 2>$null | Out-String)
            if ($raw -and $raw.Trim()) { $obj = $raw | ConvertFrom-Json; if ($obj) { $res.Ok = $true; if ($obj.warnings) { $res.Warnings = @($obj.warnings | ForEach-Object { [string]$_ }) } } }
        }
    } catch { }
    $script:PreflightCache = $res
    return $res
}

function Get-DescendantPids([int]$rootPid) {
    $parent = @{}
    try {
        Get-CimInstance Win32_Process | ForEach-Object { $parent[[int]$_.ProcessId] = [int]$_.ParentProcessId }
    } catch { return @() }
    $res = New-Object System.Collections.ArrayList
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($rootPid)
    $seen = @{ $rootPid = $true }
    while ($queue.Count -gt 0) {
        $p = [int]$queue.Dequeue()
        foreach ($k in @($parent.Keys)) {
            if ($parent[$k] -eq $p -and -not $seen.ContainsKey([int]$k)) {
                $seen[[int]$k] = $true
                [void]$res.Add([int]$k)
                $queue.Enqueue([int]$k)
            }
        }
    }
    return @($res)
}
function Stop-JobTree {
    if (-not $script:Job) { return }
    $rootPid = [int]$script:Job.Id
    $kids = @(Get-DescendantPids $rootPid)
    [array]::Reverse($kids)
    foreach ($kp in $kids) { Stop-Process -Id $kp -Force -ErrorAction SilentlyContinue }
    Stop-Process -Id $rootPid -Force -ErrorAction SilentlyContinue
    $script:Job = $null
}

# 选项候选值（下拉菜单选择）
$script:Opts = @{
    ColorKey = @{ '胶片 S 曲线'='s-curve'; '冷暖分离'='warm-cool'; '轻微校正'='soft' }
    DenoiseKey = @{ '中  medium'='medium'; '轻  light'='light'; '重  heavy'='heavy' }
    EncKey = @{ '快速 · NVEnc p7'='preview'; '归档 · AV1 cq34'='archive' }
    FxKey = @{ '画质增强 · 标准'='std'; '画质增强 · 强'='strong'; '关闭'='off' }
}
$script:OptOptions = [ordered]@{
    BtnFps = @('120 fps','60 fps')
    BtnScale = @('4x','2x')
    BtnDenoise = @('中  medium','轻  light','重  heavy')
    BtnColor = @('胶片 S 曲线','冷暖分离','轻微校正')
    BtnAsciiCols = @('320 列','480 列','160 列','240 列')
    BtnAsciiFps = @('30 fps','15 fps','60 fps')
    BtnEnc = @('快速 · NVEnc p7','归档 · AV1 cq34')
    BtnFx = @('画质增强 · 标准','画质增强 · 强','关闭')
}
$script:OptionButtonNames = @('BtnFps','BtnScale','BtnDenoise','BtnColor','BtnAsciiCols','BtnAsciiFps','BtnEnc','BtnFx')
$script:OptValues = @{}
foreach ($bn in $script:OptionButtonNames) { $script:OptValues[$bn] = [string]$script:OptOptions[$bn][0] }

$tooltips = @{
    DropZone = '可把视频/文件夹拖到窗口任意位置；成品视频（_120fps 或输出目录里的）会自动进入后处理模式'
    PickBtn = '选择一个或多个视频源文件（Ctrl+O）'
    PickDirBtn = '选择文件夹顶层的视频（Ctrl+Shift+O；不会递归子文件夹）'
    CkInterp = 'RIFE 补帧：把源帧率补到目标帧率。关闭后保持源帧率，只做其它步骤'
    BtnFps = '补帧目标帧率：点击展开可选 120 或 60 fps'
    CkSuper = 'Real-ESRGAN 超分：1080p 源 2x 出 4K；源宽已是 4K 时建议保持关闭'
    BtnScale = '超分倍数：4x 或 2x（1080p 源选 2x 即输出 4K）'
    CkDenoise = '降噪：hqdn3d 降噪 + 弱去块；干净源可关闭以保留细节'
    BtnDenoise = '降噪强度：中 / 轻 / 重'
    CkColor = '调色：轻微校正 / 胶片 S 曲线 / 冷暖分离（会烘焙进成片，不可逆；干净源可关闭）'
    BtnColor = '调色风格：轻微校正（对比/饱和/高光微暖）/ 胶片 S 曲线 / 冷暖分离'
    CkVhs = 'VHS 磁带风格：噪点、抖动、色散（强烈风格化）'
    CkCrt = 'CRT 显像管风格：扫描线、弯曲、暗角（强烈风格化）'
CkLowImpact = '低占用模式：降低进程优先级，并在每个补帧块之间暂停 2.5 秒给 GPU 留空档；检测到前台全屏/媒体播放器时在块间自动等待，切走后继续（会明显变慢，适合边看视频边挂机）'
    CkAscii = 'ASCII 字符画：只输出字符画，忽略补帧/超分/滤镜/编码设置'
    BtnAsciiCols = '字符画列数：320 / 480 / 160 / 240 列'
    BtnAsciiFps = '字符画帧率：30 / 15 / 60 fps'
    BtnEnc = '编码档：快速=NVENC HEVC p7 cq20（画质好、较快）；归档=AV1 NVENC p5 cq34（更省体积、较慢）'
    BtnFx = '画质增强：标准=时域去闪 4 + 抖动 2；强=去闪 6 + CAS 0.15 锐化 + 抖动 3；关闭=都不加'
    PreviewText = '根据源分辨率、帧率与当前勾选，实时估算输出规格与帧数'
    PauseBtn = '结束当前处理并保留进度，之后点「继续」从断点恢复（只影响本窗口启动的任务）'
    StopBtn = '立即结束当前任务并保留已生成的中间帧；Esc 快捷键'
    StartBtn = '开始处理；暂停或停止后变为「继续」，从已有断点恢复'
    RetryBtn = '只重新处理队列中尚未完成的文件，从断点继续'
    ClearBtn = '清空当前选择与队列计划（不会删除磁盘上的成片或中间帧）'
}

# ===== ASCII 终端风格主题（纯 WPF 原生模板，不依赖外部皮肤库）=====
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Chair 视频流水线" Height="980" Width="1080" MinHeight="820" MinWidth="960"
        WindowStartupLocation="CenterScreen"
        Background="#FF050805" Foreground="#FFC7FFD8"
        FontFamily="Cascadia Mono, Consolas, Microsoft YaHei UI" FontSize="13"
        UseLayoutRounding="True" AllowDrop="True">
  <Window.Resources>
    <ControlTemplate x:Key="TermButtonTemplate" TargetType="Button">
      <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
        <TextBlock x:Name="txt" Text="{Binding Content, RelativeSource={RelativeSource TemplatedParent}}" Foreground="{TemplateBinding Foreground}" FontWeight="{TemplateBinding FontWeight}" HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="bd" Property="Background" Value="#FF0D2416"/>
          <Setter TargetName="bd" Property="BorderBrush" Value="#FF5CFF8F"/>
          <Setter TargetName="txt" Property="Foreground" Value="#FFC7FFD8"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True">
          <Setter TargetName="bd" Property="Background" Value="#FF5CFF8F"/>
          <Setter TargetName="txt" Property="Foreground" Value="#FF050805"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter Property="Opacity" Value="0.35"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <Style x:Key="TermBtn" TargetType="Button">
      <Setter Property="Background" Value="#FF07120C"/>
      <Setter Property="Foreground" Value="#FF7CFF9E"/>
      <Setter Property="BorderBrush" Value="#FF2D7A4A"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="FontFamily" Value="Cascadia Mono, Consolas, Microsoft YaHei UI"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Padding" Value="10,4"/>
      <Setter Property="HorizontalContentAlignment" Value="Center"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template" Value="{StaticResource TermButtonTemplate}"/>
    </Style>
    <Style x:Key="SecondaryBtn" TargetType="Button" BasedOn="{StaticResource TermBtn}">
      <Setter Property="Padding" Value="12,5"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="PrimaryBtn" TargetType="Button" BasedOn="{StaticResource TermBtn}">
      <Setter Property="Background" Value="#FF5CFF8F"/>
      <Setter Property="Foreground" Value="#FF050805"/>
      <Setter Property="BorderBrush" Value="#FF5CFF8F"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Padding" Value="24,7"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#FFA8FFC4"/><Setter Property="BorderBrush" Value="#FFA8FFC4"/><Setter Property="Foreground" Value="#FF050805"/></Trigger>
        <Trigger Property="IsPressed" Value="True"><Setter Property="Background" Value="#FF2D7A4A"/><Setter Property="Foreground" Value="#FFC7FFD8"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="GhostBtn" TargetType="Button" BasedOn="{StaticResource TermBtn}">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="Padding" Value="7,3"/>
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="Foreground" Value="#FF6FA67D"/>
    </Style>
    <Style x:Key="CycleBtn" TargetType="Button" BasedOn="{StaticResource TermBtn}">
      <Setter Property="Padding" Value="8,3"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#FF9DFFB8"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel x:Name="ckRoot" Orientation="Horizontal" Background="Transparent" VerticalAlignment="Center">
              <TextBlock x:Name="ckMark" Text="[ ]" Foreground="#FF5CFF8F" FontWeight="Bold"/>
              <TextBlock Margin="6,0,0,0" VerticalAlignment="Center" Text="{Binding Content, RelativeSource={RelativeSource TemplatedParent}}" Foreground="#FF9DFFB8"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True"><Setter TargetName="ckMark" Property="Text" Value="[x]"/></Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="ckMark" Property="Foreground" Value="#FFC7FFD8"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="ckRoot" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Background" Value="#FF07120C"/>
      <Setter Property="Foreground" Value="#FF5CFF8F"/>
      <Setter Property="BorderBrush" Value="#FF2D7A4A"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1"/>
              <Border x:Name="PART_Indicator" Background="{TemplateBinding Foreground}" HorizontalAlignment="Left"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="CtxMenuStyle" TargetType="ContextMenu">
      <Setter Property="Background" Value="#FF07120C"/>
      <Setter Property="BorderBrush" Value="#FF2D7A4A"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="2"/>
      <Setter Property="Foreground" Value="#FFC7FFD8"/>
      <Setter Property="FontFamily" Value="Cascadia Mono, Consolas, Microsoft YaHei UI"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ContextMenu">
            <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
              <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle" Grid.IsSharedSizeScope="True"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="CtxItemStyle" TargetType="MenuItem">
      <Setter Property="Foreground" Value="#FFC7FFD8"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Padding" Value="9,5"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="MenuItem">
            <Border x:Name="miBd" Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}">
              <ContentPresenter ContentSource="Header" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="miBd" Property="Background" Value="#FF0F2A18"/><Setter Property="Foreground" Value="#FF5CFF8F"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Foreground" Value="#FF2D5A3C"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="10"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Border Background="#FF2D7A4A" Margin="2,0"/>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageDownCommand" Opacity="0" Focusable="False" IsTabStop="False"/></Track.IncreaseRepeatButton>
                <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageUpCommand" Opacity="0" Focusable="False" IsTabStop="False"/></Track.DecreaseRepeatButton>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/><Setter Property="Height" Value="10"/>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Grid Margin="22,18,22,18">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
    </Grid.RowDefinitions>

    <!-- 顶部命令行标题行 -->
    <Grid Grid.Row="0">
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <TextBlock Text="C:\&gt;" FontSize="13" FontWeight="Bold" Foreground="#FF4E8F62" Margin="0,0,8,0" VerticalAlignment="Center"/>
        <TextBlock Text="chair" FontSize="17" FontWeight="Bold" Foreground="#FF5CFF8F" VerticalAlignment="Center"/>
        <TextBlock Text=".exe" FontSize="12" Foreground="#FF6FA67D" VerticalAlignment="Center"/>
        <TextBlock Text="  // video pipeline" FontSize="12" Foreground="#FF6FA67D" VerticalAlignment="Center"/>
        <TextBlock Text="_" FontSize="15" FontWeight="Bold" Foreground="#FF5CFF8F" Margin="2,0,0,0" VerticalAlignment="Center"/>
      </StackPanel>
      <TextBlock Text="[LOCAL]  FINAL -&gt; E:\Video\Complete\" HorizontalAlignment="Right" VerticalAlignment="Center" FontSize="11" Foreground="#FF6FA67D"/>
    </Grid>

    <!-- 拖放区 -->
    <Border Grid.Row="1" x:Name="DropZone" Height="90" Margin="0,12,0,0" CornerRadius="0"
            Background="#FF07110B" BorderBrush="#FF2D7A4A" BorderThickness="1" AllowDrop="True">
      <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
        <TextBlock Text="[ DROP ZONE ]" FontSize="10" HorizontalAlignment="Center" Foreground="#FF4E8F62"/>
        <TextBlock x:Name="DropLabel" Text="把视频拖到窗口任意位置" FontSize="15" FontWeight="Bold"
                   HorizontalAlignment="Center" Foreground="#FFC7FFD8" Margin="0,4,0,0"/>
        <TextBlock x:Name="DropHint" Text="或点下面的「选择文件」；支持拖文件夹；mp4 / mkv / mov / webm / m2ts"
                   FontSize="11" Margin="0,4,0,0" Foreground="#FF6FA67D" HorizontalAlignment="Center"/>
      </StackPanel>
    </Border>

    <!-- 文件选择 + 快捷键提示 -->
    <Grid Grid.Row="2" Margin="0,9,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>
      <StackPanel Grid.Column="0" Orientation="Horizontal">
        <Button x:Name="PickBtn" Content="选择文件" Style="{StaticResource SecondaryBtn}" Margin="0,0,8,0"/>
        <Button x:Name="PickDirBtn" Content="选择文件夹" Style="{StaticResource SecondaryBtn}"/>
        <Button x:Name="ToolsBtn" Content="工具箱 [v]" Style="{StaticResource SecondaryBtn}" Margin="8,0,0,0"/>
      </StackPanel>
      <TextBlock Grid.Column="1" Text="Ctrl+O 选文件   Ctrl+Shift+O 选文件夹   F5 开始   Esc 停止"
                 HorizontalAlignment="Right" VerticalAlignment="Center" Foreground="#FF6FA67D" FontSize="11"/>
    </Grid>

    <!-- 参数卡片 -->
    <Border Grid.Row="3" Margin="0,12,0,0" Padding="14,12" CornerRadius="0" Background="#FF07100B" BorderBrush="#FF1C3D26" BorderThickness="1">
      <StackPanel>
        <Grid>
          <TextBlock Text="[ PARAMS ] 处理参数" FontSize="13" FontWeight="Bold" Foreground="#FF5CFF8F" VerticalAlignment="Center"/>
          <TextBlock Text="[x] 开  [ ] 关   点参数 [v] 切换" HorizontalAlignment="Right" FontSize="11" Foreground="#FF6FA67D" VerticalAlignment="Center"/>
        </Grid>
        <Grid Margin="0,10,0,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="38"/>
            <RowDefinition Height="38"/>
            <RowDefinition Height="38"/>
            <RowDefinition Height="38"/>
            <RowDefinition Height="38"/>
            <RowDefinition Height="38"/>
          </Grid.RowDefinitions>
          <StackPanel Grid.Row="0" Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
            <CheckBox x:Name="CkInterp" Content="补帧" IsChecked="True" VerticalAlignment="Center" Width="76"/>
            <Button x:Name="BtnFps" Content="120 fps [v]" Style="{StaticResource CycleBtn}" Width="132"/>
          </StackPanel>
          <StackPanel Grid.Row="0" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
            <CheckBox x:Name="CkSuper" Content="超分" VerticalAlignment="Center" Width="76"/>
            <Button x:Name="BtnScale" Content="4x [v]" Style="{StaticResource CycleBtn}" Width="132"/>
          </StackPanel>
          <StackPanel Grid.Row="1" Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
            <CheckBox x:Name="CkDenoise" Content="降噪" VerticalAlignment="Center" Width="76"/>
            <Button x:Name="BtnDenoise" Content="中  medium [v]" Style="{StaticResource CycleBtn}" Width="132"/>
          </StackPanel>
          <StackPanel Grid.Row="1" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
            <CheckBox x:Name="CkColor" Content="调色" VerticalAlignment="Center" Width="76"/>
            <Button x:Name="BtnColor" Content="胶片 S 曲线 [v]" Style="{StaticResource CycleBtn}" Width="132"/>
          </StackPanel>
          <StackPanel Grid.Row="2" Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
            <CheckBox x:Name="CkVhs" Content="VHS 磁带" VerticalAlignment="Center"/>
          </StackPanel>
          <StackPanel Grid.Row="2" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
            <CheckBox x:Name="CkCrt" Content="CRT 显像管" VerticalAlignment="Center"/>
            <CheckBox x:Name="CkLowImpact" Content="低占用" VerticalAlignment="Center" Margin="16,0,0,0"/>
          </StackPanel>
          <StackPanel Grid.Row="3" Grid.Column="0" Grid.ColumnSpan="2" Orientation="Horizontal" VerticalAlignment="Center">
            <CheckBox x:Name="CkAscii" Content="ASCII 字符画" VerticalAlignment="Center" Width="122"/>
            <Button x:Name="BtnAsciiCols" Content="320 列 [v]" Style="{StaticResource CycleBtn}" Width="104"/>
            <Button x:Name="BtnAsciiFps" Content="30 fps [v]" Style="{StaticResource CycleBtn}" Width="100" Margin="8,0,0,0"/>
            <TextBlock Text="只输出字符画，忽略其它步骤" VerticalAlignment="Center" Margin="10,0,0,0" FontSize="11" Foreground="#FF6FA67D"/>
          </StackPanel>
          <StackPanel Grid.Row="4" Grid.Column="0" Grid.ColumnSpan="2" Orientation="Horizontal" VerticalAlignment="Center">
            <TextBlock Text="输出编码" VerticalAlignment="Center" Width="76" Foreground="#FF6FA67D" FontSize="12"/>
            <Button x:Name="BtnEnc" Content="快速 · NVEnc p7 [v]" Style="{StaticResource CycleBtn}" Width="190"/>
            <TextBlock Text="快速=HEVC p7 cq20 · 归档=AV1 p5 cq34（更慢更省体积）" VerticalAlignment="Center" Margin="10,0,0,0" FontSize="11" Foreground="#FF6FA67D" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
          <StackPanel Grid.Row="5" Grid.Column="0" Grid.ColumnSpan="2" Orientation="Horizontal" VerticalAlignment="Center">
            <TextBlock Text="画质增强" VerticalAlignment="Center" Width="76" Foreground="#FF6FA67D" FontSize="12"/>
            <Button x:Name="BtnFx" Content="画质增强 · 标准 [v]" Style="{StaticResource CycleBtn}" Width="190"/>
            <TextBlock Text="强档=时域去闪+CAS锐化+抖动；关闭=不加锐化/抖动" VerticalAlignment="Center" Margin="10,0,0,0" FontSize="11" Foreground="#FF6FA67D" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
        </Grid>
        <Border Margin="0,10,0,0" Padding="10,8" CornerRadius="0" Background="#FF08140D" BorderBrush="#FF24402C" BorderThickness="1">
          <TextBlock x:Name="PreviewText" Text="输出预览：拖入视频后显示源分辨率与目标分辨率"
                     Foreground="#FFB7FFD0" FontSize="12" TextWrapping="Wrap"/>
        </Border>
        <TextBlock Text="# 补帧默认开启；成品视频拖回会进入后处理，只套滤镜、不补帧也不超分。"
                   FontSize="11" Margin="0,8,0,0" Foreground="#FF6FA67D" TextWrapping="Wrap"/>
      </StackPanel>
    </Border>

    <!-- 队列卡片 -->
    <Border Grid.Row="4" Margin="0,10,0,0" Padding="14,10" CornerRadius="0" Background="#FF07100B" BorderBrush="#FF1C3D26" BorderThickness="1">
      <StackPanel>
        <Grid>
          <TextBlock Text="[ QUEUE ] 处理队列" FontSize="13" FontWeight="Bold" Foreground="#FF5CFF8F" VerticalAlignment="Center"/>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
            <CheckBox x:Name="CkAsr" Content="自动字幕" VerticalAlignment="Center" Margin="0,0,12,0"/>
            <Button x:Name="SetCoverBtn" Content="换封面" Style="{StaticResource GhostBtn}" Margin="0,0,4,0"/>
            <Button x:Name="RetryBtn" Content="重试失败" Style="{StaticResource GhostBtn}" Margin="0,0,4,0" IsEnabled="False"/>
            <Button x:Name="ClearBtn" Content="清空列表" Style="{StaticResource GhostBtn}"/>
          </StackPanel>
        </Grid>
        <ScrollViewer MaxHeight="82" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,6,0,0">
          <StackPanel x:Name="QueuePanel"/>
        </ScrollViewer>
      </StackPanel>
    </Border>

    <!-- 状态 + 操作 -->
    <Grid Grid.Row="5" Margin="0,12,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <StackPanel Grid.Column="0" VerticalAlignment="Center" Margin="2,0,16,0">
        <StackPanel Orientation="Horizontal">
          <TextBlock Text="&gt; " FontWeight="Bold" FontSize="13" Foreground="#FF5CFF8F" VerticalAlignment="Center"/>
          <TextBlock x:Name="StatusText" Text="等待素材" FontWeight="Bold" FontSize="13" Foreground="#FFC7FFD8" VerticalAlignment="Center"/>
          <TextBlock Text="_" FontWeight="Bold" FontSize="13" Foreground="#FF5CFF8F" VerticalAlignment="Center"/>
        </StackPanel>
        <ProgressBar x:Name="Bar" Margin="0,9,0,0" Height="8" Minimum="0" Maximum="1" Value="0"/>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="PauseBtn" Content="暂停" Style="{StaticResource SecondaryBtn}" Margin="0,0,8,0" IsEnabled="False"/>
        <Button x:Name="StopBtn" Content="停止" Style="{StaticResource SecondaryBtn}" Margin="0,0,8,0" IsEnabled="False"/>
        <Button x:Name="StartBtn" Content="开始" Style="{StaticResource PrimaryBtn}"/>
      </StackPanel>
    </Grid>

    <!-- 日志区 -->
    <Border Grid.Row="6" Margin="0,10,0,0" CornerRadius="0" Background="#FF030704" BorderBrush="#FF1C3D26" BorderThickness="1" Padding="10,8">
      <TextBox x:Name="LogBox" Background="Transparent" Foreground="#FF9DFFB8"
               BorderThickness="0" FontFamily="Cascadia Mono, Consolas, Microsoft YaHei UI" FontSize="11.5" IsReadOnly="True" AcceptsReturn="True"
               TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" FocusVisualStyle="{x:Null}" CaretBrush="#FF5CFF8F" SelectionBrush="#FF2D7A4A"/>
    </Border>
  </Grid>
</Window>
'@
$win = [Windows.Markup.XamlReader]::Parse($xaml)
$ctl = @{}
foreach ($n in 'DropZone','DropLabel','DropHint','PickBtn','PickDirBtn','ToolsBtn','CkInterp','BtnFps','CkSuper','BtnScale','CkDenoise','BtnDenoise','CkColor','BtnColor','CkVhs','CkCrt','CkLowImpact','CkAscii','CkAsr','SetCoverBtn','BtnAsciiCols','BtnAsciiFps','BtnEnc','BtnFx','PreviewText','QueuePanel','RetryBtn','ClearBtn','PauseBtn','StatusText','Bar','StopBtn','StartBtn','LogBox') {
    $ctl[$n] = $win.FindName($n)
}
foreach ($tk in $tooltips.Keys) {
    if ($ctl.ContainsKey($tk) -and $ctl[$tk]) { $ctl[$tk].ToolTip = $tooltips[$tk] }
}

$script:Sources = @()
$script:PostDirs = @()
$script:PostFile = ''
$script:InPostMode = $false
$script:Job = $null
$script:JobKind = $null
$script:StateFile = $null
$script:Timer = $null
$script:LiveLogCache = @()
$script:LiveLogOK = $false
$script:LogOutFile = $null
$script:PostLogOut2 = $null
$script:SrProbeTime = $null
$script:SrDone = 0
$script:SrTotal = 0
$script:ProbeCache = @{}
$script:ActiveRun = $null
$script:UiLocked = $false
$script:Paused = $false
$script:EtaKey = ''
$script:EtaTime = $null
$script:EtaUnits = 0
$script:EtaRate = 0.0
$script:AutoStatusFile = Join-Path $OutRoot '_auto_shortest\status.json'
$script:AutoRunnerPidFile = Join-Path $OutRoot '_auto_shortest\runner.pid'
$script:AutoWasActive = $false
$script:AutoLogKey = ''
$script:AutoLogCache = @()
$script:AutoLogCount = -1
$script:AutoLogFirst = ''
$script:LiveLogCount = -1
$script:LiveLogFirst = ''
$script:AutoMonitorTimer = $null

function Add-LogBoxText([string]$text) {
    if (-not $text) { return }
    $ctl.LogBox.AppendText($text)
    if ($ctl.LogBox.Text.Length -gt 160000) {
        $allText = $ctl.LogBox.Text; $keep = $allText.Substring($allText.Length - 120000)
        $nl = $keep.IndexOf("`n")
        if ($nl -ge 0 -and $nl -lt 2000) { $keep = $keep.Substring($nl + 1) }
        $ctl.LogBox.Text = $keep
        $ctl.LogBox.CaretIndex = $ctl.LogBox.Text.Length
    }
    $ctl.LogBox.ScrollToEnd()
}
function Log($m) {
    Add-LogBoxText (("[{0}] {1}`r`n" -f (Get-Date -Format 'HH:mm:ss'), $m))
}
function Format-Eta([double]$sec) {
    if ($sec -lt 0 -or [double]::IsNaN($sec) -or [double]::IsInfinity($sec)) { return '' }
    if ($sec -ge 3600) {
        $h = [int][math]::Floor($sec / 3600)
        $m = [int][math]::Round(($sec - $h * 3600) / 60)
        if ($m -ge 60) { $h = $h + 1; $m = 0 }
        return ("{0} 小时 {1} 分" -f $h, $m)
    }
    if ($sec -ge 60) { return ("{0} 分" -f [int][math]::Round($sec / 60)) }
    return ("{0} 秒" -f [int][math]::Round($sec))
}
function Format-DurationHuman([double]$sec) {
    if ($sec -lt 60) { return ("{0:0.#} 秒" -f $sec) }
    if ($sec -ge 3600) { return ("{0} 小时 {1} 分" -f [int][math]::Floor($sec / 3600), [int][math]::Floor(($sec % 3600) / 60)) }
    return ("{0} 分 {1} 秒" -f [int][math]::Floor($sec / 60), [int][math]::Floor($sec % 60))
}
function Format-Fps([double]$f) {
    if ($f -le 0) { return '?' }
    if ([math]::Abs($f - [math]::Round($f)) -lt 0.02) { return ([string][int][math]::Round($f)) }
    return ("{0:0.##}" -f $f)
}
function Parse-Fraction([string]$s) {
    if ($s -match '^(\d+)/(\d+)$' -and [int]$matches[2] -gt 0) { return ([double]$matches[1] / [double]$matches[2]) }
    return 0.0
}
function Parse-IntValue([string]$v, [int]$def) {
    if ($v -match '(\d+)') { return [int]$matches[1] }
    return $def
}
function Format-OptionDisplay([string]$v) { return ($v + ' [v]') }

function Get-VideoProbe([string]$path) {
    if ($script:ProbeCache.ContainsKey($path)) { return $script:ProbeCache[$path] }
    $res = @{ Width = 0; Height = 0; Fps = 0.0; Duration = 0.0; Ok = $false }
    $fp = Join-Path $ChairRoot 'tools\ffmpeg\ffprobe.exe'
    if (Test-Path -LiteralPath $fp) {
        try {
            $fpArgs = @('-v','error','-select_streams','v:0','-show_entries','stream=width,height,avg_frame_rate,r_frame_rate:format=duration','-of','default=nw=1',$path)
            $lines = @(& $fp @fpArgs 2>$null)
            $avg = ''; $rfr = ''; $dur = ''
            foreach ($ln in $lines) {
                $s = [string]$ln
                if ($s -match '^width=(\d+)') { $res.Width = [int]$matches[1] }
                elseif ($s -match '^height=(\d+)') { $res.Height = [int]$matches[1] }
                elseif ($s -match '^avg_frame_rate=(.+)$') { $avg = $matches[1].Trim() }
                elseif ($s -match '^r_frame_rate=(.+)$') { $rfr = $matches[1].Trim() }
                elseif ($s -match '^duration=([\d.]+)') { $dur = $matches[1] }
            }
            $f1 = Parse-Fraction $avg; $f2 = Parse-Fraction $rfr
            if ($f1 -gt 0) { $res.Fps = $f1 } elseif ($f2 -gt 0) { $res.Fps = $f2 }
            if ($dur -ne '') { try { $res.Duration = [double]$dur } catch { } }
            if ($res.Width -gt 0 -and $res.Height -gt 0) { $res.Ok = $true }
        } catch { }
    }
    $script:ProbeCache[$path] = $res
    return $res
}
function Get-MainOptions {
    $interpOn = [bool]$ctl.CkInterp.IsChecked
    $fps = Parse-IntValue ([string]$script:OptValues['BtnFps']) 120
    $scale = Parse-IntValue ([string]$script:OptValues['BtnScale']) 4
    $super = [bool]$ctl.CkSuper.IsChecked
    $sr = if ($super) { ("{0}x" -f $scale) } else { 'none' }
    $dk = 'none'
    if ([bool]$ctl.CkDenoise.IsChecked) { $dk = [string]$script:Opts.DenoiseKey[[string]$script:OptValues['BtnDenoise']] }
    if (-not $dk) { $dk = 'medium' }
    $ck = 'none'
    if ([bool]$ctl.CkColor.IsChecked) { $ck = [string]$script:Opts.ColorKey[[string]$script:OptValues['BtnColor']] }
    if (-not $ck) { $ck = 's-curve' }
    $vh = if ([bool]$ctl.CkVhs.IsChecked) { 'heavy' } else { 'none' }
    $ct = if ([bool]$ctl.CkCrt.IsChecked) { 'heavy' } else { 'none' }
    $enc = [string]$script:Opts.EncKey[[string]$script:OptValues['BtnEnc']]
    if (-not $enc) { $enc = 'preview' }
    $fxKey = [string]$script:Opts.FxKey[[string]$script:OptValues['BtnFx']]
    if (-not $fxKey) { $fxKey = 'std' }
    $fxTdn = 0; $fxCas = 0.0; $fxDither = 0
    if ($fxKey -eq 'std') { $fxTdn = 4; $fxCas = 0.0; $fxDither = 2 }
    elseif ($fxKey -eq 'strong') { $fxTdn = 6; $fxCas = 0.15; $fxDither = 3 }
    return @{ Interp = $interpOn; Fps = $fps; Scale = $scale; Super = $super; Sr = $sr; Denoise = $dk; Color = $ck;
              Vhs = $vh; Crt = $ct; EncMode = $enc; FxKey = $fxKey; Tdn = $fxTdn; Cas = $fxCas; Dither = $fxDither; Asr = [bool]$ctl.CkAsr.IsChecked }
}
function Get-OptionSignature($opt) {
    return ([string]$opt.Interp + '|' + [string]$opt.Fps + '|' + [string]$opt.Scale + '|' + [string]$opt.Sr + '|' +
            [string]$opt.Denoise + '|' + [string]$opt.Color + '|' + [string]$opt.Vhs + '|' + [string]$opt.Crt + '|' +
            [string]$opt.EncMode + '|' + [string]$opt.Tdn + '|' + [string]$opt.Cas + '|' + [string]$opt.Dither)
}
function Get-SourceState([string]$src) {
    $b = [System.IO.Path]::GetFileNameWithoutExtension($src)
    $sf = Join-Path (Join-Path $OutRoot $b) '.state.json'
    if (-not (Test-Path -LiteralPath $sf)) { return $null }
    try { return (Get-Content -LiteralPath $sf -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null }
}
function Test-SourceDone([string]$src) {
    $st = Get-SourceState $src
    return ($null -ne $st -and [string]$st.stage -eq 'done')
}
function Save-Settings {
    if ($script:LoadingSettings -or $script:InPostMode) { return }
    try {
        $obj = [ordered]@{
            Interp = [bool]$ctl.CkInterp.IsChecked
            Super = [bool]$ctl.CkSuper.IsChecked
            Denoise = [bool]$ctl.CkDenoise.IsChecked
            Color = [bool]$ctl.CkColor.IsChecked
            Vhs = [bool]$ctl.CkVhs.IsChecked
            Crt = [bool]$ctl.CkCrt.IsChecked
            LowImpact = [bool]$ctl.CkLowImpact.IsChecked
            Ascii = [bool]$ctl.CkAscii.IsChecked
            Asr = [bool]$ctl.CkAsr.IsChecked
            Options = $script:OptValues
            WindowWidth = [double]$win.ActualWidth
            WindowHeight = [double]$win.ActualHeight
        }
        $json = $obj | ConvertTo-Json -Depth 4
        $tmp = $script:SettingsFile + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $script:SettingsFile) { Remove-Item -LiteralPath $script:SettingsFile -Force -ErrorAction SilentlyContinue }
        Move-Item -LiteralPath $tmp -Destination $script:SettingsFile -Force -ErrorAction SilentlyContinue
    } catch { }
}
function Load-Settings {
    if (-not (Test-Path -LiteralPath $script:SettingsFile)) { return }
    $script:LoadingSettings = $true
    try {
        $s = Get-Content -LiteralPath $script:SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($pair in @(@('CkInterp','Interp'), @('CkSuper','Super'), @('CkDenoise','Denoise'), @('CkColor','Color'), @('CkVhs','Vhs'), @('CkCrt','Crt'), @('CkLowImpact','LowImpact'), @('CkAscii','Ascii'), @('CkAsr','Asr'))) {
            $prop = $s.PSObject.Properties[$pair[1]]
            if ($null -ne $prop -and $null -ne $prop.Value) { $ctl[$pair[0]].IsChecked = [bool]$prop.Value }
        }
        if ($null -ne $s.PSObject.Properties['Options'] -and $s.Options) {
            foreach ($bn in $script:OptionButtonNames) {
                $p = $s.Options.PSObject.Properties[$bn]
                if ($null -ne $p -and ($script:OptOptions[$bn] -contains [string]$p.Value)) { $script:OptValues[$bn] = [string]$p.Value }
            }
        }
        if ($null -ne $s.PSObject.Properties['WindowWidth'] -and [double]$s.WindowWidth -ge 920 -and [double]$s.WindowWidth -le 4000) { $win.Width = [double]$s.WindowWidth }
        if ($null -ne $s.PSObject.Properties['WindowHeight'] -and [double]$s.WindowHeight -ge 760 -and [double]$s.WindowHeight -le 3000) { $win.Height = [double]$s.WindowHeight }
    } catch { }
    foreach ($bn in $script:OptionButtonNames) { $ctl[$bn].Content = Format-OptionDisplay ([string]$script:OptValues[$bn]) }
    $script:LoadingSettings = $false
}
function Get-FiltersSummary {
    $opt = Get-MainOptions
    $parts = @()
    if ($opt.Denoise -ne 'none') { $parts += ('降噪 ' + $opt.Denoise) }
    if ($opt.Color -ne 'none') { $parts += ('调色 ' + $opt.Color) }
    if ($opt.Vhs -ne 'none') { $parts += 'VHS' }
    if ($opt.Crt -ne 'none') { $parts += 'CRT' }
    if ($parts.Count -eq 0) { return '尚未勾选任何滤镜（降噪/调色/VHS/CRT）' }
    return ('滤镜：' + ($parts -join ' + '))
}
function Update-Preview {
    if (-not $ctl.PreviewText) { return }
    if ($script:InPostMode) {
        $nl = [string][char]10
        $ctl.PreviewText.Text = ("输出预览：后处理模式（直接读成品视频，不补帧、不超分）" + $nl + (Get-FiltersSummary))
        return
    }
    if ([bool]$ctl.CkAscii.IsChecked) {
        $ctl.PreviewText.Text = ("输出预览：ASCII 字符画 · " + [string]$script:OptValues['BtnAsciiCols'] + " / " + [string]$script:OptValues['BtnAsciiFps'] + "（忽略补帧/超分/编码设置）")
        return
    }
    if ($script:Sources.Count -eq 0) {
        $ctl.PreviewText.Text = '输出预览：拖入视频后显示源分辨率与目标分辨率'
        return
    }
    $opt = Get-MainOptions
    $first = [string]$script:Sources[0]
    $pr = Get-VideoProbe $first
    if (-not $pr.Ok) {
        $ctl.PreviewText.Text = '输出预览：无法读取源视频信息（ffprobe 失败或不是受支持的视频）'
        return
    }
    $fpsTxt = Format-Fps $pr.Fps
    $srcLine = ("{0}x{1} @ {2}fps" -f $pr.Width, $pr.Height, $fpsTxt)
    $nl = [string][char]10
    $warn = ''
    $fpsLabel = ''
    $framesTxt = ''
    if ($opt.Interp) {
        if ($pr.Fps -le 0) {
            $fpsLabel = ("{0}fps" -f $opt.Fps)
        } elseif ($pr.Fps -gt ($opt.Fps + 0.01)) {
            $ctl.PreviewText.Text = ("输出预览：源 " + $srcLine + " 高于目标 " + $opt.Fps + "fps，不支持降帧；请关闭「补帧」或改用更高目标帧率")
            return
        } else {
            $ratio = [double]$opt.Fps / [double]$pr.Fps
            $fpsLabel = ("{0}fps" -f $opt.Fps)
            if ($pr.Duration -gt 0) { $framesTxt = ("约 {0} 帧" -f [int][math]::Floor($pr.Duration * $pr.Fps * $ratio + 0.5)) }
            if ([math]::Abs($ratio - [math]::Round($ratio)) -gt 0.01) { $warn += ("源 " + $fpsTxt + "fps 补到 " + $opt.Fps + "fps 为非整数倍率 x" + ("{0:0.###}" -f $ratio) + "，会按时间位置插值。") }
        }
    } else {
        $fpsLabel = ("{0}fps（保持源帧率）" -f $fpsTxt)
        if ($pr.Duration -gt 0 -and $pr.Fps -gt 0) { $framesTxt = ("约 {0} 帧" -f [int][math]::Floor($pr.Duration * $pr.Fps + 0.5)) }
    }
    $ow = $pr.Width; $oh = $pr.Height
    $srLabel = '不超分'
    if ($opt.Super) {
        $m = [int]$opt.Scale
        $ow = $pr.Width * $m; $oh = $pr.Height * $m
        $srLabel = ("超分 {0}x" -f $opt.Scale)
        if ($pr.Width -ge 3840) { $warn += ("源宽已经是 4K 档，再超分会放大到 " + $ow + "x" + $oh + "；通常应取消「超分」保持原生 4K。") }
        elseif ($ow -gt 4096 -or $oh -gt 4096) { $warn += ("超分后尺寸 " + $ow + "x" + $oh + " 超过 4K；请确认是否确实要这个尺寸。") }
    }
    $outLine = ("{0}x{1} @ {2}" -f $ow, $oh, $fpsLabel)
    $meta = @()
    if ($pr.Duration -gt 0) { $meta += ('源时长 ' + (Format-DurationHuman $pr.Duration)) }
    if ($framesTxt) { $meta += $framesTxt }
    $prefix = if ($script:Sources.Count -gt 1) { ("共 {0} 个文件，预览首个：" -f $script:Sources.Count) } else { '' }
    $text = $prefix + '输出预览：' + $srcLine + '  ->  ' + $outLine + '（' + $srLabel + '）'
    if ($meta.Count -gt 0) { $text += $nl + ($meta -join ' · ') }
    if ($warn) { $text += $nl + '[!] ' + $warn }
    $pfinfo = Get-PreflightInfo $first
    if ($pfinfo.Warnings.Count -gt 0) { $pw = [string]$pfinfo.Warnings[0]; if ($pw.Length -gt 54) { $pw = $pw.Substring(0,54) + '...' }; $text += $nl + ('[!] 前检 ' + $pfinfo.Warnings.Count + ' 条提示：' + $pw + $(if ($pfinfo.Warnings.Count -gt 1) { '（详见日志）' } else { '' })) }
    $ctl.PreviewText.Text = $text
}
function Update-QueueList {
    if (-not $ctl.QueuePanel) { return }
    $ctl.QueuePanel.Children.Clear()
    $nl = [string][char]10
    if ($script:InPostMode -and $script:PostDirs.Count -eq 1) {
        $nm = if ($script:PostFile) { Split-Path -Leaf $script:PostFile } else { Split-Path -Leaf $script:PostDirs[0] }
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = ("1.  " + $nm + "   ·   后处理模式（不补帧 / 不超分）")
        $tb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF5CE1FF')
        $tb.FontSize = 12
        $tb.TextTrimming = 'CharacterEllipsis'
        $tb.ToolTip = [string]$script:PostDirs[0]
        [void]$ctl.QueuePanel.Children.Add($tb)
        return
    }
    $aq = $null
    if (-not $script:Job -and -not $script:InPostMode) { $aq = Get-AutoQueueInfo }
    if ($aq) {
        $tb = New-Object System.Windows.Controls.TextBlock
        $showCur = if ($aq.CurrentRel) { $aq.CurrentRel } else { '（切换下一个任务中）' }
        $tb.Text = ('> [AUTO] 当前：{0}  ·  自动队列处理中' -f $showCur)
        $tb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF5CFF8F')
        $tb.FontSize = 12; $tb.TextTrimming = 'CharacterEllipsis'; $tb.ToolTip = [string]$aq.CurrentBase
        [void]$ctl.QueuePanel.Children.Add($tb)
        $tb2 = New-Object System.Windows.Controls.TextBlock
        $tb2.Text = ('  待跑 {0} 个 · 已处理 {1} · 失败 {2} · 状态 {3}  （队列独立运行，关闭窗口不影响）' -f $aq.Pending, $aq.Done, $aq.Failed, $aq.State)
        $tb2.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF6FA67D')
        $tb2.FontSize = 11; $tb2.TextTrimming = 'CharacterEllipsis'
        [void]$ctl.QueuePanel.Children.Add($tb2)
        return
    }
    if ($script:Sources.Count -eq 0) {
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = '尚未选择素材。拖入视频或文件夹，点「选择文件」也行。'
        $tb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF6FA67D')
        $tb.FontSize = 12
        [void]$ctl.QueuePanel.Children.Add($tb)
        return
    }
    $running = ($null -ne $script:Job -and $script:JobKind -eq 'main')
    $runSet = @{}
    if ($script:ActiveRun) { foreach ($s in @($script:ActiveRun.Sources)) { $runSet[[string]$s] = $true } }
    $currentIdx = -1
    if ($running) {
        $bestTime = $null
        for ($i = 0; $i -lt $script:Sources.Count; $i++) {
            $b = [System.IO.Path]::GetFileNameWithoutExtension([string]$script:Sources[$i])
            $sf = Join-Path (Join-Path $OutRoot $b) '.state.json'
            if (Test-Path -LiteralPath $sf) {
                try {
                    $t = (Get-Item -LiteralPath $sf).LastWriteTime
                    if ($null -eq $bestTime -or $t -gt $bestTime) { $bestTime = $t; $currentIdx = $i }
                } catch { }
            }
        }
    }
    $maxShow = 60
    $n = [math]::Min($script:Sources.Count, $maxShow)
    for ($i = 0; $i -lt $n; $i++) {
        $src = [string]$script:Sources[$i]
        $leaf = Split-Path -Leaf $src
        $st = Get-SourceState $src
        $status = '待处理'; $color = '#FF6FA67D'; $detail = ''
        if ($null -ne $st) {
            if ([string]$st.stage -eq 'done') {
                $status = '已完成'; $color = '#FF5CFF8F'
                try {
                    $mp4Path = ''
                    if ($st.PSObject.Properties['deliveredOutput'] -and $st.deliveredOutput) { $mp4Path = [string]$st.deliveredOutput }
                    if ($mp4Path -and (Test-Path -LiteralPath $mp4Path)) {
                        $detail = ("{0:N1} MB" -f ((Get-Item -LiteralPath $mp4Path).Length / 1MB))
                    } else {
                        $od = Join-Path $OutRoot ([System.IO.Path]::GetFileNameWithoutExtension($src))
                        $mp4 = @(Get-ChildItem -LiteralPath $od -Filter '*.mp4' -File -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1)
                        if ($mp4.Count -gt 0) { $detail = ("{0:N1} MB" -f ($mp4[0].Length / 1MB)) }
                    }
                } catch { }
            } elseif ($running) {
                if ($i -eq $currentIdx) { $status = '处理中'; $color = '#FF5CE1FF' }
                elseif ($runSet.ContainsKey($src)) { $status = '等待'; $color = '#FF6FA67D' }
                else { $status = '未完成'; $color = '#FFFFC857' }
            } else {
                $status = '未完成（可继续）'; $color = '#FFFFC857'
            }
        } else {
            if ($running -and $runSet.ContainsKey($src)) { $status = '等待'; $color = '#FF6FA67D' }
        }
        $tb = New-Object System.Windows.Controls.TextBlock
        $line = ("{0}.  {1}   ·   {2}" -f ($i + 1), $leaf, $status)
        if ($detail) { $line += ('   ' + $detail) }
        $tb.Text = $line
        $tb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString($color)
        $tb.FontSize = 12
        $tb.Margin = '0,2,0,2'
        $tb.TextTrimming = 'CharacterEllipsis'
        $tb.ToolTip = ($src + $nl + '状态：' + $status)
        [void]$ctl.QueuePanel.Children.Add($tb)
    }
    if ($script:Sources.Count -gt $maxShow) {
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = ("… 还有 {0} 项未显示（仍会全部处理）" -f ($script:Sources.Count - $maxShow))
        $tb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF6FA67D')
        $tb.FontSize = 12
        [void]$ctl.QueuePanel.Children.Add($tb)
    }
}

function Get-BrushHex([string]$hex) { return [System.Windows.Media.BrushConverter]::new().ConvertFromString($hex) }
function Reset-DropZoneBrush {
    if ($script:InPostMode) { $ctl.DropZone.BorderBrush = Get-BrushHex '#FF5CE1FF' }
    elseif ($script:Sources.Count -gt 0) { $ctl.DropZone.BorderBrush = Get-BrushHex '#FF5CFF8F' }
    else { $ctl.DropZone.BorderBrush = Get-BrushHex '#FF1C3D26' }
}
function Update-UiState {
    $locked = [bool]$script:UiLocked
    $post = [bool]$script:InPostMode
    $ascii = ([bool]$ctl.CkAscii.IsChecked) -and (-not $post)
    $cbs = @($ctl.CkInterp, $ctl.CkSuper, $ctl.CkDenoise, $ctl.CkColor, $ctl.CkVhs, $ctl.CkCrt, $ctl.CkAscii)
    foreach ($c in $cbs) {
        if (-not $c) { continue }
        if ($c.Name -eq 'CkInterp' -or $c.Name -eq 'CkSuper' -or $c.Name -eq 'CkAscii') {
            $c.IsEnabled = (-not $locked) -and (-not $post)
            $c.Opacity = if ($post) { 0.45 } else { 1.0 }
        } else {
            $en = (-not $locked) -and (-not $ascii)
            $c.IsEnabled = $en
            $c.Opacity = if ($en) { 1.0 } else { 0.42 }
        }
    }
    if ($ctl.CkLowImpact) { $enLI = (-not $locked) -and (-not $post) -and (-not $ascii); $ctl.CkLowImpact.IsEnabled = $enLI; $ctl.CkLowImpact.Opacity = if ($enLI) { 1.0 } else { 0.42 } }
    $btnStates = @{
        BtnFps = (-not $locked) -and (-not $post) -and (-not $ascii) -and [bool]$ctl.CkInterp.IsChecked
        BtnScale = (-not $locked) -and (-not $post) -and (-not $ascii) -and [bool]$ctl.CkSuper.IsChecked
        BtnDenoise = (-not $locked) -and (-not $ascii) -and [bool]$ctl.CkDenoise.IsChecked
        BtnColor = (-not $locked) -and (-not $ascii) -and [bool]$ctl.CkColor.IsChecked
        BtnAsciiCols = (-not $locked) -and (-not $post) -and $ascii
        BtnAsciiFps = (-not $locked) -and (-not $post) -and $ascii
        BtnEnc = (-not $locked) -and (-not $post) -and (-not $ascii)
        BtnFx = (-not $locked) -and (-not $post) -and (-not $ascii)
    }
    foreach ($bn in $btnStates.Keys) {
        $b = $ctl[$bn]
        if (-not $b) { continue }
        $b.IsEnabled = [bool]$btnStates[$bn]
        $b.Opacity = if ($btnStates[$bn]) { 1.0 } else { 0.42 }
    }
    $asrEn = (-not $locked) -and (-not $post) -and (-not $ascii)
    if ($ctl.CkAsr) { $ctl.CkAsr.IsEnabled = $asrEn; $ctl.CkAsr.Opacity = if ($asrEn) { 1.0 } else { 0.42 } }
    $ctl.PickBtn.IsEnabled = -not $locked
    $ctl.PickDirBtn.IsEnabled = -not $locked
    $ctl.ClearBtn.IsEnabled = -not $locked
    $ctl.SetCoverBtn.IsEnabled = -not $locked
    $ctl.ToolsBtn.IsEnabled = -not $locked
    $ctl.ToolsBtn.Opacity = if ($locked) { 0.42 } else { 1.0 }
    $ctl.PickBtn.Opacity = if ($locked) { 0.42 } else { 1.0 }
    $ctl.PickDirBtn.Opacity = if ($locked) { 0.42 } else { 1.0 }
    $ctl.ClearBtn.Opacity = if ($locked) { 0.42 } else { 1.0 }
    $ctl.SetCoverBtn.Opacity = if ($locked) { 0.42 } else { 1.0 }
}
function Refresh-PlanUi {
    $ctl.PauseBtn.IsEnabled = ($script:UiLocked -and $script:JobKind -eq 'main' -and ($null -ne $script:Job))
    if ($script:UiLocked) { $ctl.RetryBtn.IsEnabled = $false; return }
    $ctl.RetryBtn.IsEnabled = $false
    $ctl.StartBtn.IsEnabled = $true
    if ($script:InPostMode) { $ctl.StartBtn.Content = '开始'; return }
    if ($script:Sources.Count -eq 0) { $ctl.StartBtn.Content = '开始'; return }
    if ([bool]$ctl.CkAscii.IsChecked) { $ctl.StartBtn.Content = '开始'; return }
    $plan = $script:ActiveRun
    if (-not $plan) { $ctl.StartBtn.Content = '开始'; return }
    $opt = Get-MainOptions
    $sig = Get-OptionSignature $opt
    if ($plan.Signature -ne $sig -or (@($plan.Sources).Count -ne $script:Sources.Count)) { $ctl.StartBtn.Content = '开始'; return }
    $same = $true
    for ($i = 0; $i -lt $script:Sources.Count; $i++) { if ([string]$plan.Sources[$i] -ne [string]$script:Sources[$i]) { $same = $false; break } }
    if (-not $same) { $ctl.StartBtn.Content = '开始'; return }
    $pending = @($plan.Sources | Where-Object { -not (Test-SourceDone ([string]$_)) })
    if ($pending.Count -gt 0) { $ctl.StartBtn.Content = '继续'; $ctl.RetryBtn.IsEnabled = $true }
    else { $ctl.StartBtn.Content = '开始'; $ctl.RetryBtn.IsEnabled = $false }
}
function Set-Busy([bool]$busy) {
    $script:UiLocked = $busy
    $ctl.StopBtn.IsEnabled = $busy
    $ctl.PauseBtn.IsEnabled = ($busy -and $script:JobKind -eq 'main' -and ($null -ne $script:Job))
    $ctl.StartBtn.IsEnabled = (-not $busy)
    if ($busy) { $ctl.StartBtn.Content = '处理中…' } else { Refresh-PlanUi }
    Update-UiState
    Update-QueueList
}
function On-SettingsChanged {
    if ($script:LoadingSettings) { return }
    Update-UiState
    Update-Preview
    Refresh-PlanUi
    Save-Settings
}
function Set-Sources($paths) {
    $incoming = @($paths | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) })
    $accepted = @()
    $rejected = @()
    $postItems = @()
    foreach ($f in $incoming) {
        $full = [System.IO.Path]::GetFullPath([string]$f)
        $leaf = Split-Path -Leaf $full
        $dir = Split-Path -Parent $full
        $hasInterp = Test-Path -LiteralPath (Join-Path $dir 'w\interp')
        $hasFrames = Test-Path -LiteralPath (Join-Path $dir 'w\frames')
        $isProduct = ($full.StartsWith($OutRoot, [StringComparison]::OrdinalIgnoreCase)) -or ($DeliverDir -and $full.StartsWith($DeliverDir, [StringComparison]::OrdinalIgnoreCase)) -or ($leaf -match '_(120fps|60fps|30fps|post)(_|\.|$)')
        if ($isProduct) {
            if ($hasInterp -or $hasFrames) { $postItems += @{ Dir = $dir; File = '' } }
            elseif ($leaf -match '\.(mp4|mkv|mov|webm|m2ts)$') { $postItems += @{ Dir = $dir; File = $full } }
            else { $rejected += ("{0}  -  成品不是视频文件，旁边也没有 w\interp 或 w\frames 中间帧目录，没法后处理" -f $leaf) }
        } elseif ($leaf -match '^_') {
            $rejected += ("{0}  -  文件名以 _ 开头，是测试用的临时文件" -f $leaf)
        } else {
            $accepted += $full
        }
    }
    if ($postItems.Count -gt 1) {
        $rejected += ("一次只能后处理一个视频，你给了 {0} 个：{1}" -f $postItems.Count, (($postItems | ForEach-Object { Split-Path -Leaf $_.Dir }) -join ', '))
        $postItems = @()
    }
    if ($rejected.Count -gt 0) {
        [System.Windows.MessageBox]::Show(
            ("下面这些文件没被接受：`n`n" + ($rejected -join "`n`n") + "`n`n`n说明：原始素材走完整流水线；成品视频可直接拖入套滤镜（降噪/调色/VHS/CRT，不补帧）。"),
            'Chair - 拒绝了这个文件', [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Warning) | Out-Null
        Log ("拒绝了 {0} 个文件：{1}" -f $rejected.Count, (($rejected | ForEach-Object { ($_ -split '  -  ')[0] }) -join ', '))
    }
    $script:ActiveRun = $null
    $script:Paused = $false
    $script:PostDirs = @($postItems | ForEach-Object { $_.Dir })
    $script:PostFile = if ($postItems.Count -eq 1) { [string]$postItems[0].File } else { '' }
    if ($postItems.Count -eq 1) { Set-PostMode $postItems[0].Dir $postItems[0].File; return }
    $script:PostFile = ''
    $script:Sources = @($accepted)
    if ($script:Sources.Count -eq 0) { Update-QueueList; Refresh-PlanUi; return }
    if ($script:Sources.Count -eq 1) { $ctl.DropLabel.Text = Split-Path -Leaf $script:Sources[0] }
    else { $ctl.DropLabel.Text = ("已选 {0} 个文件" -f $script:Sources.Count) }
    $ctl.DropHint.Text = (($script:Sources | ForEach-Object { Split-Path -Leaf $_ }) -join '   ·   ')
    if ($script:InPostMode) {
        $ctl.CkInterp.IsChecked = $true
        $ctl.CkSuper.IsChecked = $false
        $ctl.CkDenoise.IsChecked = $false
        $ctl.CkColor.IsChecked = $false
        $ctl.CkVhs.IsChecked = $false
        $ctl.CkCrt.IsChecked = $false
        $ctl.CkAscii.IsChecked = $false
        $script:InPostMode = $false
    }
    Reset-DropZoneBrush
    $ctl.StatusText.Text = '就绪，点「开始」'
    Update-UiState
    try { $pf0 = Get-PreflightInfo ([string]$script:Sources[0]); foreach ($w0 in @($pf0.Warnings)) { Log ('[前检] ' + $w0) } } catch { }
    Update-Preview
    Update-QueueList
    Refresh-PlanUi
    Log ("已选择 {0} 个文件" -f $script:Sources.Count)
}
function Set-PostMode($pd, $video = '') {
    $script:PostDirs = @($pd)
    $script:PostFile = $video
    $script:Sources = @()
    $script:ActiveRun = $null
    $script:Paused = $false
    $prodLeaf = if ($video) { Split-Path -Leaf $video } else { Split-Path -Leaf $pd }
    $ctl.DropLabel.Text = ("后处理模式：{0}" -f $prodLeaf)
    $ctl.DropHint.Text = if ($video) { '直接读成品视频套滤镜；不补帧、不超分' } else { '只套降噪/调色/VHS/CRT，不重新补帧' }
    $script:InPostMode = $true
    $ctl.CkInterp.IsChecked = $false
    $ctl.CkSuper.IsChecked = $false
    $ctl.CkAscii.IsChecked = $false
    Reset-DropZoneBrush
    $ctl.StatusText.Text = '后处理模式，点「开始」'
    Update-UiState
    Update-Preview
    Update-QueueList
    Refresh-PlanUi
    Log ("检测到已完成视频，进入后处理模式：{0}" -f $prodLeaf)
    if ($video) { Log '  将直接读取成品视频 + 滤镜 + 重新编码，不重新补帧' } else { Log '  将直接读取中间帧 + 滤镜 + 重新编码，不重新补帧' }
}
function Set-OptionValue($btnName, $val) {
    if (-not ($script:OptOptions[$btnName] -contains $val)) { return }
    $script:OptValues[$btnName] = $val
    $ctl[$btnName].Content = Format-OptionDisplay $val
    On-SettingsChanged
}
function Open-OptionMenu($btn) {
    $bn = [string]$btn.Name
    if (-not $script:OptOptions.Contains($bn)) { return }
    $vals = @($script:OptOptions[$bn])
    if ($vals.Count -eq 0) { return }
    $cur = [string]$script:OptValues[$bn]
    $menu = New-Object System.Windows.Controls.ContextMenu
    try { $menu.Style = $win.FindResource('CtxMenuStyle') } catch { }
    $firstItem = $null
    foreach ($v in $vals) {
        $mi = New-Object System.Windows.Controls.MenuItem
        $ht = New-Object System.Windows.Controls.TextBlock
        $ht.Text = $(if ($v -eq $cur) { '[x] ' + $v } else { '    ' + $v })
        $ht.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FFC7FFD8')
        $mi.Header = $ht
        $mi.Tag = @{ Btn = $bn; Val = [string]$v }
        try { $mi.Style = $win.FindResource('CtxItemStyle') } catch { }
        $mi.Add_Click({
            param($s, $e)
            $tagInfo = $s.Tag
            if (-not $tagInfo) { return }
            $bn2 = [string]$tagInfo.Btn
            $val2 = [string]$tagInfo.Val
            $script:OptValues[$bn2] = $val2
            $ctl[$bn2].Content = Format-OptionDisplay $val2
            try { $menuOwner = $s.Parent; if ($menuOwner -and $menuOwner.IsOpen) { $menuOwner.IsOpen = $false } } catch { }
            On-SettingsChanged
        })
        [void]$menu.Items.Add($mi)
    }
    $menu.PlacementTarget = $btn
    $menu.Placement = [System.Windows.Controls.Primitives.PlacementMode]::Bottom
    $menu.Add_Opened({ param($s, $e) try { if ($s.Items.Count -gt 0) { [void]$s.Items[0].Focus() } } catch { } })
    $menu.IsOpen = $true
}
function Get-VideosFromDroppedPaths($paths) {
    $vids = New-Object System.Collections.ArrayList
    foreach ($pth in @($paths)) {
        $p = [string]$pth
        if (-not $p) { continue }
        try {
            if (Test-Path -LiteralPath $p -PathType Container) {
                Get-ChildItem -LiteralPath $p -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(mp4|mkv|mov|webm|m2ts)$' } | ForEach-Object { [void]$vids.Add($_.FullName) }
            } elseif (Test-Path -LiteralPath $p -PathType Leaf) {
                if ($p -match '\.(mp4|mkv|mov|webm|m2ts)$') { [void]$vids.Add($p) }
            }
        } catch { }
    }
    return @($vids)
}

# 选项按钮：点击弹出自定义深色下拉菜单
foreach ($bn in $script:OptionButtonNames) {
    $b = $ctl[$bn]
    $b.Add_Click({ param($s, $e) Open-OptionMenu $s })
}
# 复选框：每次切换后刷新可用状态、输出预览并保存设置
foreach ($cn in @('CkInterp','CkSuper','CkDenoise','CkColor','CkVhs','CkCrt','CkLowImpact','CkAscii')) {
    $cbx = $ctl[$cn]
    $cbx.Add_Click({ On-SettingsChanged })
}
# 整窗拖放（含文件夹，只取顶层视频）
$win.Add_DragEnter({
    param($s, $e)
    if ($script:UiLocked) { $e.Effects = 'None'; $e.Handled = $true; return }
    if ($e.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) { $e.Effects = 'Copy'; $ctl.DropZone.BorderBrush = Get-BrushHex '#FF5CFF8F' } else { $e.Effects = 'None' }
    $e.Handled = $true
})
$win.Add_DragLeave({ param($s, $e) Reset-DropZoneBrush })
$win.Add_Drop({
    param($s, $e)
    if ($script:UiLocked) { $e.Handled = $true; return }
    $paths = $e.Data.GetData([Windows.DataFormats]::FileDrop)
    if (-not $paths) { $e.Handled = $true; return }
    $vids = @(Get-VideosFromDroppedPaths $paths)
    if ($vids.Count -gt 0) { Set-Sources $vids } else { Log '拖进来的内容里没有视频文件（文件夹只取顶层）' }
    Reset-DropZoneBrush
    $e.Handled = $true
})
# ---------------- 离线工具箱（统一入口） ----------------
function Quote-ToolArg([string]$s) {
    if ($null -eq $s -or $s -eq '') { return '""' }
    if ($s -match '[\s"]') { return '"' + ($s -replace '"', '\"') + '"' }
    return $s
}
function Start-ToolConsole([string]$scriptName, [string[]]$ArgumentList, [string]$desc) {
    $sp = Join-Path $ChairRoot $scriptName
    if (-not (Test-Path -LiteralPath $sp)) { Log ('[tool] 缺少脚本：' + $scriptName); return }
    $q = @('-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-File',(Quote-ToolArg $sp))
    foreach ($a in @($ArgumentList)) { $q += (Quote-ToolArg ([string]$a)) }
    try {
        Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList ($q -join ' ') -WorkingDirectory $ChairRoot | Out-Null
        Log ('[tool] 已在新控制台启动：' + $desc)
    } catch { Log ('[tool] 启动失败：' + $_.Exception.Message) }
}
function Invoke-ChildCapture([string]$scriptPath, [string[]]$ArgList) {
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $q = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Quote-ToolArg $scriptPath))
    foreach ($x in @($ArgList)) { $q += (Quote-ToolArg ([string]$x)) }
    $tmpOut = [IO.Path]::GetTempFileName(); $tmpErr = [IO.Path]::GetTempFileName()
    try {
        Start-Process -FilePath $exe -ArgumentList ($q -join ' ') -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr -WindowStyle Hidden -Wait | Out-Null
        $o = ''
        if (Test-Path -LiteralPath $tmpOut) { $o = [IO.File]::ReadAllText($tmpOut, [Text.Encoding]::UTF8) }
        if (Test-Path -LiteralPath $tmpErr) { $e = [IO.File]::ReadAllText($tmpErr, [Text.Encoding]::UTF8); if ($e -and $e.Trim().Length -gt 0) { if ($o) { $o = $o + [char]10 + $e } else { $o = $e } } }
        return $o
    } finally {
        Remove-Item -LiteralPath $tmpOut, $tmpErr -Force -ErrorAction SilentlyContinue
    }
}
function Invoke-ToolboxCleanup([bool]$apply) {
    if ($apply) {
        $nl = [string][char]10
        $msg = '将清理：旧隔离产物、根 __pycache__、旧 *.embedtmp.mp4 / *.tmp.mp4 / *.partial.mp4。' + $nl + $nl + '不会删除：活动/未完成任务目录、w 断点、源文件、成片。' + $nl + $nl + '继续执行清理？'
        $ans = [System.Windows.MessageBox]::Show($msg, 'Chair 安全清理', [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Warning)
        if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { Log '[tool] 清理已取消'; return }
    }
    $sp = Join-Path $ChairRoot 'chair_cleanup.ps1'
    if (-not (Test-Path -LiteralPath $sp)) { Log '[tool] 缺少 chair_cleanup.ps1'; return }
    $ta = @('-OutRoot',$OutRoot,'-Json')
    if ($apply) { $ta += '-Apply' }
    try {
        $out = [string](Invoke-ChildCapture $sp $ta)
        $j = $null
        $bi = $out.IndexOf('{')
        if ($bi -ge 0) { try { $j = ($out.Substring($bi)) | ConvertFrom-Json } catch { } }
        if ($j) {
            $cnt = @($j.candidates).Count
            if ($apply) { Log ("[clean] 已清理 {0} 项，释放 {1} MB；runnerAlive={2}；活动任务 {3} 个；错误 {4} 个" -f @($j.deleted).Count, $j.freedMB, [string]$j.runnerAlive, @($j.activeBases).Count, @($j.errors).Count) }
            else { Log ("[clean] 演练：候选 {0} 项 / {1} MB；runnerAlive={2}；活动任务 {3} 个（未删除任何文件）" -f $cnt, $j.totalCandidateMB, [string]$j.runnerAlive, @($j.activeBases).Count) }
            if (@($j.errors).Count -gt 0) { Log ('[clean] 错误：' + ((@($j.errors) | Select-Object -First 3) -join ' | ')) }
        } else {
            $flat = ($out.Trim() -replace '\r?\n', ' | ')
            Log ('[clean] 输出：' + $flat.Substring(0, [Math]::Min(260, $flat.Length)))
        }
    } catch { Log ('[clean] 失败：' + $_.Exception.Message) }
}
function New-ToolMenuItem([string]$text) {
    $mi = New-Object System.Windows.Controls.MenuItem
    $ht = New-Object System.Windows.Controls.TextBlock
    $ht.Text = $text
    $ht.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FFC7FFD8')
    $mi.Header = $ht
    try { $mi.Style = $win.FindResource('CtxItemStyle') } catch { }
    return $mi
}
function Invoke-ToolboxAction([string]$tag) {
    switch ($tag) {
        'cleanDry' { Invoke-ToolboxCleanup $false }
        'cleanApply' { Invoke-ToolboxCleanup $true }
        'dupe' {
            $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
            $dlg.Description = '选择要查重的视频目录（递归扫描全部子目录）'
            if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
            $od = Join-Path $ChairRoot ('cache\dupe_scan_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
            Log ('[tool] 查重输出目录：' + $od)
            Start-ToolConsole 'chair_dupe_scan.ps1' @('-Paths', $dlg.SelectedPath, '-Recurse', '-OutDir', $od) '递归查重扫描（结果 dupe_scan.json/md）'
        }
        'inspect' {
            $dlg = New-Object Microsoft.Win32.OpenFileDialog
            $dlg.Filter = '视频文件|*.mp4;*.mkv;*.mov;*.webm;*.m2ts|所有文件|*.*'
            $dlg.Title = '选择要体检的视频'
            if ($dlg.ShowDialog() -ne $true) { return }
            $od = Join-Path (Split-Path -Parent $dlg.FileName) '_chair_inspect'
            Start-ToolConsole 'chair_inspect.ps1' @('-Video', $dlg.FileName, '-OutDir', $od) '成片体检（黑场/冻结/模糊/响度/疑似帧拼图）'
        }
        'vfi' {
            $dlg = New-Object Microsoft.Win32.OpenFileDialog
            $dlg.Filter = '视频文件|*.mp4;*.mkv;*.mov;*.webm;*.m2ts|所有文件|*.*'
            $dlg.Title = '选择要检查 VFI/超分伪影的视频'
            if ($dlg.ShowDialog() -ne $true) { return }
            Start-ToolConsole 'chair_vfi_qc.ps1' @('-Video', $dlg.FileName) 'VFI/SR 时序伪影雷达（报告在视频同目录）'
        }
        'subqc' {
            $dlg = New-Object Microsoft.Win32.OpenFileDialog
            $dlg.Filter = '字幕文件|*.srt;*.ass;*.ssa;*.vtt|所有文件|*.*'
            $dlg.Title = '选择要质检的字幕文件'
            if ($dlg.ShowDialog() -ne $true) { return }
            Start-ToolConsole 'chair_subtitle_qc.ps1' @('-Subtitle', $dlg.FileName) '字幕质检（时间轴/重叠/语速/行数/缺字/缺字体）'
        }
        'subalign' {
            $vd = New-Object Microsoft.Win32.OpenFileDialog
            $vd.Filter = '视频文件|*.mp4;*.mkv;*.mov;*.webm;*.m2ts|所有文件|*.*'
            $vd.Title = '第一步：选择视频'
            if ($vd.ShowDialog() -ne $true) { return }
            $sd = New-Object Microsoft.Win32.OpenFileDialog
            $sd.Filter = '字幕文件|*.srt;*.ass;*.ssa;*.vtt|所有文件|*.*'
            $sd.Title = '第二步：选择要检查对齐的字幕'
            if ($sd.ShowDialog() -ne $true) { return }
            Start-ToolConsole 'chair_subtitle_align.ps1' @('-Video', $vd.FileName, '-Subtitle', $sd.FileName) '字幕-语音对齐检测（ASR，CPU small 较慢）'
        }
        'compat' {
            $dlg = New-Object Microsoft.Win32.OpenFileDialog
            $dlg.Filter = '视频文件|*.mp4;*.mkv;*.mov;*.webm;*.m2ts|所有文件|*.*'
            $dlg.Title = '选择要生成 1080p60/4K60 兼容副档的视频'
            if ($dlg.ShowDialog() -ne $true) { return }
            Start-ToolConsole 'chair_compat.ps1' @('-Video', $dlg.FileName) '兼容副档（默认 1080p60,4k60 HEVC）'
        }
        'looks' {
            $dlg = New-Object Microsoft.Win32.OpenFileDialog
            $dlg.Filter = '视频文件|*.mp4;*.mkv;*.mov;*.webm;*.m2ts|所有文件|*.*'
            $dlg.Title = '选择要生成观感预览的视频'
            if ($dlg.ShowDialog() -ne $true) { return }
            Start-ToolConsole 'chair_looks.ps1' @('-Video', $dlg.FileName, '-Look', 'crt-lite') '观感预览（8 秒 crt-lite，不覆盖成片）'
        }
    }
    Update-UiState
}
$ctl.ToolsBtn.Add_Click({
    param($s, $e)
    $menu = New-Object System.Windows.Controls.ContextMenu
    try { $menu.Style = $win.FindResource('CtxMenuStyle') } catch { }
    $items = @(
        @{ T = '▸ 清理演练（只报告，不删除）'; A = 'cleanDry' },
        @{ T = '▸ 清理执行（删除旧隔离产物）'; A = 'cleanApply' },
        @{ T = '▸ 递归查重扫描（选文件夹）'; A = 'dupe' },
        @{ T = '▸ 成片体检（inspect）'; A = 'inspect' },
        @{ T = '▸ VFI/SR 时序伪影雷达'; A = 'vfi' },
        @{ T = '▸ 字幕质检（QC）'; A = 'subqc' },
        @{ T = '▸ 字幕-语音对齐（ASR）'; A = 'subalign' },
        @{ T = '▸ 兼容副档（1080p60 / 4K60）'; A = 'compat' },
        @{ T = '▸ 观感预览（8 秒 crt-lite）'; A = 'looks' }
    )
    foreach ($it in $items) {
        $mi = New-ToolMenuItem ([string]$it.T)
        $mi.Tag = [string]$it.A
        $mi.Add_Click({ param($s2, $e2) try { $m = $s2.Parent; if ($m -and $m.IsOpen) { $m.IsOpen = $false } } catch { }; Invoke-ToolboxAction ([string]$s2.Tag) })
        [void]$menu.Items.Add($mi)
    }
    $menu.PlacementTarget = $s
    $menu.Placement = [System.Windows.Controls.Primitives.PlacementMode]::Bottom
    $menu.Add_Opened({ param($s3, $e3) try { if ($s3.Items.Count -gt 0) { [void]$s3.Items[0].Focus() } } catch { } })
    $menu.IsOpen = $true
})

$ctl.PickBtn.Add_Click({
    if ($script:UiLocked) { return }
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = '视频文件|*.mp4;*.mkv;*.mov;*.webm;*.m2ts|所有文件|*.*'
    $dlg.Multiselect = $true
    $dlg.Title = '选择视频素材（可多选）'
    if ($dlg.ShowDialog() -eq $true) { Set-Sources $dlg.FileNames }
})
$ctl.PickDirBtn.Add_Click({
    if ($script:UiLocked) { return }
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择包含视频的文件夹（只处理顶层视频，不递归子文件夹）'
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $vids = @(Get-VideosFromDroppedPaths @($dlg.SelectedPath))
        if ($vids.Count -gt 0) { Set-Sources $vids } else { Log '该文件夹顶层没有视频文件' }
    }
})
$ctl.SetCoverBtn.Add_Click({
    if ($script:UiLocked) { Log '任务运行中，先暂停或停止后再换封面'; return }
    $vd = New-Object Microsoft.Win32.OpenFileDialog
    $vd.Filter = '视频文件|*.mp4;*.mkv;*.mov;*.webm|所有文件|*.*'
    $vd.Title = '选择要更换封面的成片'
    if ($vd.ShowDialog() -ne $true) { return }
    $cd = New-Object Microsoft.Win32.OpenFileDialog
    $cd.Filter = '图片文件|*.jpg;*.jpeg;*.png;*.webp|所有文件|*.*'
    $cd.Title = '选择新的封面图（jpg/png）'
    if ($cd.ShowDialog() -ne $true) { return }
    try {
        $sc = Join-Path $ChairRoot 'chair_set_cover.ps1'
        if (-not (Test-Path -LiteralPath $sc)) { throw '找不到 chair_set_cover.ps1' }
        $out = [string](Invoke-ChildCapture $sc @('-Video',$vd.FileName,'-NewCover',$cd.FileName,'-Json'))
        $r = $out.Trim() | ConvertFrom-Json
        if ($r -and $r.cover) { Log ('已更换封面：' + $r.cover) } else { Log ('换封面失败：' + $out.Trim()) }
    } catch { Log ('换封面失败：' + $_.Exception.Message) }
})
$ctl.ClearBtn.Add_Click({
    if ($script:UiLocked) { Log '任务运行中，先暂停或停止后再清空列表'; return }
    if ($script:Timer) { $script:Timer.Stop(); $script:Timer = $null }
    $script:Sources = @()
    $script:PostDirs = @()
    $script:PostFile = ''
    $script:InPostMode = $false
    $script:ActiveRun = $null
    $script:Paused = $false
    $script:StateFile = $null
    $script:LogOutFile = $null
    $ctl.DropLabel.Text = '把视频拖到窗口任意位置'
    $ctl.DropHint.Text = '或点下面的「选择文件」。支持拖文件夹；mp4 / mkv / mov / webm / m2ts'
    $ctl.CkInterp.IsChecked = $true
    $ctl.CkSuper.IsChecked = $false
    $ctl.CkDenoise.IsChecked = $false
    $ctl.CkColor.IsChecked = $false
    $ctl.CkVhs.IsChecked = $false
    $ctl.CkCrt.IsChecked = $false
    $ctl.CkLowImpact.IsChecked = $false
    $ctl.CkAscii.IsChecked = $false
    $ctl.CkAsr.IsChecked = $false
    $ctl.Bar.Value = 0.0
    $ctl.StatusText.Text = '等待素材'
    Reset-DropZoneBrush
    Update-UiState
    Update-Preview
    Update-QueueList
    Refresh-PlanUi
    Log '已清空列表（磁盘上的成片与中间帧未删除）'
})
# 快捷键：Ctrl+O 选文件，Ctrl+Shift+O 选文件夹，Esc 停止，F5 开始/继续；Enter 在非按钮/输入框/下拉焦点下开始
$win.Add_PreviewKeyDown({
    param($s, $e)
    $k = $e.Key
    $mods = [System.Windows.Input.Keyboard]::Modifiers
    $ctrl = (([int]$mods -band [int][System.Windows.Input.ModifierKeys]::Control) -ne 0)
    $shift = (([int]$mods -band [int][System.Windows.Input.ModifierKeys]::Shift) -ne 0)
    if ($ctrl -and $k -eq [System.Windows.Input.Key]::O) {
        if (-not $script:UiLocked) {
            if ($shift) { if ($ctl.PickDirBtn.IsEnabled) { $ctl.PickDirBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) } }
            else { if ($ctl.PickBtn.IsEnabled) { $ctl.PickBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) } }
        }
        $e.Handled = $true
        return
    }
    if ($k -eq [System.Windows.Input.Key]::Escape) {
        if ($script:Job -and $ctl.StopBtn.IsEnabled) { $ctl.StopBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))); $e.Handled = $true }
        return
    }
    if ($k -eq [System.Windows.Input.Key]::F5 -or $k -eq [System.Windows.Input.Key]::Return) {
        if ($script:UiLocked -or -not $ctl.StartBtn.IsEnabled) { return }
        if ($k -eq [System.Windows.Input.Key]::Return) {
            $f = [System.Windows.Input.Keyboard]::FocusedElement
            $block = ($f -is [System.Windows.Controls.Primitives.ButtonBase]) -or ($f -is [System.Windows.Controls.Primitives.Selector]) -or ($f -is [System.Windows.Controls.TextBox]) -or ($mods -ne [System.Windows.Input.ModifierKeys]::None)
            if ($block) { return }
        }
        $ctl.StartBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent)))
        $e.Handled = $true
    }
})

function Get-ProgressInfo {
    $list = @()
    if ($script:ActiveRun) { $list = @($script:ActiveRun.Sources) } else { $list = @($script:Sources) }
    $best = $null; $bestTime = $null; $bestSrc = ''
    foreach ($s in $list) {
        $b = [System.IO.Path]::GetFileNameWithoutExtension([string]$s)
        $sf = Join-Path (Join-Path $OutRoot $b) '.state.json'
        if (Test-Path -LiteralPath $sf) {
            try {
                $fi = Get-Item -LiteralPath $sf
                if ($null -eq $bestTime -or $fi.LastWriteTime -gt $bestTime) { $bestTime = $fi.LastWriteTime; $best = $sf; $bestSrc = [string]$s }
            } catch { }
        }
    }
    return @{ File = $best; Source = $bestSrc }
}
function Get-AutoQueueInfo {
    $sf = $script:AutoStatusFile
    if (-not $sf -or -not (Test-Path -LiteralPath $sf)) { return $null }
    try { $st = Get-Content -LiteralPath $sf -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch { return $null }
    if (-not $st) { return $null }
    $state = [string]$st.state
    if ($state -ne 'running' -and $state -ne 'waiting') { return $null }
    $alive = $true
    if (Test-Path -LiteralPath $script:AutoRunnerPidFile) {
        try { $rpid = [int](Get-Content -LiteralPath $script:AutoRunnerPidFile -ErrorAction Stop | Select-Object -First 1); if ($rpid -gt 0) { $alive = [bool](Get-Process -Id $rpid -ErrorAction SilentlyContinue) } } catch { }
    }
    if (-not $alive) { return $null }
    $base = [string]$st.currentBase
    $stateFile = if ($base) { Join-Path (Join-Path $OutRoot $base) '.state.json' } else { '' }
    $logFile = [string]$st.currentLog
    return @{ State=$state; Index=[int]$st.currentIndex; Total=[int]$st.total; CurrentBase=$base; CurrentRel=[string]$st.currentRel; StateFile=$stateFile; LogFile=$logFile; Done=[int]$st.doneCount; Failed=[int]$st.failedCount; Pending=[int]$st.pendingCount }
}
function Update-Progress {
    param([string]$StateFileOverride = '', [string]$Prefix = '')
    $stateFile = [string]$StateFileOverride
    if (-not $stateFile -or -not (Test-Path -LiteralPath $stateFile)) { $info = Get-ProgressInfo; $stateFile = [string]$info.File }
    if (-not $stateFile -or -not (Test-Path -LiteralPath $stateFile)) { return }
    $outDir = Split-Path -Parent $stateFile
    try { $st = Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return }
    if (-not $st) { return }
    $stage = [string]$st.stage
    $hasSuper = $true
    if ($st.PSObject.Properties['paramsKey'] -and [string]$st.paramsKey) {
        $pkParts = @([string]$st.paramsKey -split '\|')
        if ($pkParts.Count -gt 1 -and [string]$pkParts[1] -eq 'none') { $hasSuper = $false }
    }
    $frac = 0.0; $label = $stage; $units = 0.0; $totalUnits = 0.0
    switch ($stage) {
        'extract' { $frac = 0.02; $label = '拆帧' }
        'interpolate' {
            $w = Join-Path $outDir 'w'
            $done = 0
            if (Test-Path -LiteralPath $w) { $done = @(Get-ChildItem -LiteralPath $w -Directory -EA SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName '.done') }).Count }
            $total = [int][math]::Ceiling([double]$st.srcFrames / [double]$st.chunkSize)
            if ($total -gt 0) {
                $interpWeight = if ($hasSuper) { 0.58 } else { 0.83 }
                $frac = 0.02 + $interpWeight * ($done / [double]$total)
            }
            $label = ("补帧 {0}/{1} 块" -f $done, $total)
            $units = [double]$done; $totalUnits = [double]$total
        }
        'cutfix' { $frac = if ($hasSuper) { 0.60 } else { 0.86 }; $label = '硬切检测/修复' }
        'superres' {
            $nowSr = Get-Date
            if (-not $script:SrProbeTime -or (($nowSr - $script:SrProbeTime).TotalSeconds -ge 8)) {
                $sd = 0; $stt = 0
                try {
                    $srDirP = Join-Path $outDir 'w\sr'
                    if (Test-Path -LiteralPath $srDirP) { $sd = [System.IO.Directory]::GetFiles($srDirP, '*.jpg').Length }
                    $inDirP = Join-Path $outDir 'w\interp'
                    if (-not (Test-Path -LiteralPath $inDirP)) { $inDirP = Join-Path $outDir 'w\frames' }
                    if (Test-Path -LiteralPath $inDirP) { $stt = [System.IO.Directory]::GetFiles($inDirP, '*.jpg').Length }
                } catch { }
                $script:SrProbeTime = $nowSr; $script:SrDone = $sd; $script:SrTotal = $stt
            }
            $sd = [int]$script:SrDone; $stt = [int]$script:SrTotal
            if ($stt -gt 0) {
                $frac = 0.66 + 0.24 * ($sd / [double]$stt)
                $label = ("超分 {0}/{1}" -f $sd, $stt)
                $units = [double]$sd; $totalUnits = [double]$stt
            } else { $frac = 0.65; $label = '超分' }
        }
        'encode' {
            $frac = 0.90; $label = '编码'
            $pf = Join-Path $outDir '.encode_progress.txt'
            if (-not (Test-Path -LiteralPath $pf)) { $pf = Join-Path $outDir 'w\interp\.encode_progress.txt' }
            if (-not (Test-Path -LiteralPath $pf)) { $pf = Join-Path $outDir 'w\frames\.encode_progress.txt' }
            if (Test-Path -LiteralPath $pf) {
                try { $plines = @(Get-Content -LiteralPath $pf -Tail 100 -ErrorAction Stop) } catch { $plines = @() }
                $last = $plines | Where-Object { $_ -match '^frame=\d+' } | Select-Object -Last 1
                $fpsVal = 0.0
                foreach ($pl in $plines) { if ($pl -match '^fps=([\d.]+)') { $fpsVal = [double]$matches[1] } }
                if ($last -and $last -match '^frame=(\d+)' -and [double]$st.targetFrames -gt 0) {
                    $doneF = [int]$matches[1]; $tf = [math]::Max(1.0, [double]$st.targetFrames)
                    $frac = 0.90 + 0.09 * ($doneF / $tf)
                    $label = ("编码 {0}/{1}" -f $doneF, [int]$tf)
                    if ($fpsVal -gt 0 -and $doneF -lt $tf) {
                        $label += ("  {0:0.0} 帧/秒  剩约 " -f $fpsVal) + (Format-Eta (($tf - $doneF) / $fpsVal))
                    }
                }
            }
        }
        'done' { $frac = 1.0; $label = '完成' }
    }
    if ($totalUnits -gt 0 -and $stage -ne 'encode' -and $stage -ne 'done') {
        $now = Get-Date
        $mkey = ($stage + '|' + $stateFile)
        if ($script:EtaKey -ne $mkey) {
            $script:EtaKey = $mkey; $script:EtaTime = $now; $script:EtaUnits = $units; $script:EtaRate = 0.0
        } elseif ($units -gt $script:EtaUnits) {
            $dt = ($now - $script:EtaTime).TotalSeconds
            if ($dt -ge 1.0) {
                $inst = ($units - $script:EtaUnits) / $dt
                if ($script:EtaRate -le 0) { $script:EtaRate = $inst } else { $script:EtaRate = 0.35 * $inst + 0.65 * $script:EtaRate }
                $script:EtaTime = $now; $script:EtaUnits = $units
            }
        }
        if ($script:EtaRate -gt 0 -and $units -gt 0 -and $units -lt $totalUnits) {
            if ($stage -eq 'superres') { $label += ("  {0:0.0} 帧/秒" -f $script:EtaRate) }
            $etaSec = ($totalUnits - $units) / $script:EtaRate
            if ($etaSec -gt 0 -and $etaSec -lt 604800) { $label += ("  剩约 " + (Format-Eta $etaSec)) }
        }
    }
    $barVal = [double]$frac
    if ($barVal -lt 0.0) { $barVal = 0.0 } elseif ($barVal -gt 1.0) { $barVal = 1.0 }
    $ctl.Bar.Value = $barVal
    $ctl.StatusText.Text = ($Prefix + ("{0}    {1:N0}%" -f $label, ($barVal * 100)))
}
function Read-LinesShared([string]$lf) {
    $fs = $null; $sr = $null; $text = ''
    try {
        $fs = [System.IO.FileStream]::new($lf, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
        $text = $sr.ReadToEnd()
    } finally {
        if ($sr) { $sr.Dispose() }
        if ($fs) { $fs.Dispose() }
    }
    if (-not $text) { return }
    $arr = @($text -split "`r?`n")
    if ($arr.Count -gt 0 -and $arr[$arr.Count - 1] -eq '') { if ($arr.Count -eq 1) { return }; $arr = @($arr[0..($arr.Count - 2)]) }
    return $arr
}
function Update-LiveLog {
    $lf = $script:LogOutFile
    if (-not $lf -or -not (Test-Path -LiteralPath $lf)) { return }
    try { $lines = @(Read-LinesShared $lf) } catch { return }
    if ($lines.Count -eq 0) { return }
    $first = [string]$lines[0]
    if ($script:LiveLogCount -lt 0 -or $script:LiveLogFirst -ne $first -or $lines.Count -lt $script:LiveLogCount) {
        $start = [Math]::Max(0, $lines.Count - 60)
    } else {
        $start = $script:LiveLogCount
    }
    $script:LiveLogCount = $lines.Count; $script:LiveLogFirst = $first
    if ($start -ge $lines.Count) { $script:LiveLogOK = $true; return }
    $sb = New-Object System.Text.StringBuilder
    for ($i = $start; $i -lt $lines.Count; $i++) {
        $ln = [string]$lines[$i]
        if ($ln.Trim() -ne '') { [void]$sb.Append('  ' + $ln.TrimEnd() + "`r`n") }
    }
    if ($sb.Length -gt 0) { Add-LogBoxText $sb.ToString() }
    $script:LiveLogOK = $true
}
function Update-AutoLog([string]$lf) {
    if (-not $lf -or -not (Test-Path -LiteralPath $lf)) { return }
    try { $lines = @(Read-LinesShared $lf) } catch { return }
    if ($lines.Count -eq 0) { return }
    $first = [string]$lines[0]
    if ($script:AutoLogCount -lt 0 -or $script:AutoLogFirst -ne $first -or $lines.Count -lt $script:AutoLogCount) {
        $start = [Math]::Max(0, $lines.Count - 60)
    } else {
        $start = $script:AutoLogCount
    }
    $script:AutoLogCount = $lines.Count; $script:AutoLogFirst = $first
    if ($start -ge $lines.Count) { return }
    $sb = New-Object System.Text.StringBuilder
    for ($i = $start; $i -lt $lines.Count; $i++) { $ln = [string]$lines[$i]; if ($ln.Trim() -ne '') { [void]$sb.Append($ln.TrimEnd() + "`r`n") } }
    if ($sb.Length -gt 0) { Add-LogBoxText $sb.ToString() }
}
function Update-AutoQueueUi {
    if ($script:Job -or $script:InPostMode) { return }
    $aq = Get-AutoQueueInfo
    if (-not $aq) {
        if ($script:AutoWasActive) {
            $script:AutoWasActive = $false; $script:AutoLogKey = ''; $script:AutoLogCache = @(); $script:AutoLogCount = -1; $script:AutoLogFirst = ''
            if (-not $script:Job -and -not $script:InPostMode) { $ctl.StatusText.Text = '自动队列已结束'; $ctl.Bar.Value = 1.0; Update-QueueList }
        }
        return
    }
    $script:AutoWasActive = $true
    if ($script:AutoLogKey -ne $aq.LogFile) {
        $script:AutoLogKey = $aq.LogFile; $script:AutoLogCache = @(); $script:AutoLogCount = -1; $script:AutoLogFirst = ''
        Log ("[自动队列] 当前：{0}" -f $aq.CurrentRel)
    }
    Update-Progress -StateFileOverride $aq.StateFile -Prefix "[自动队列] "
    Update-AutoLog $aq.LogFile
    Update-QueueList
}

# ================= 开始 / 暂停 / 停止 =================
$ctl.StartBtn.Add_Click({
    # ---- 后处理模式 ----
    if ($script:PostDirs -and $script:PostDirs.Count -eq 1) {
        if ($script:Job) { return }
        $pd = [string]$script:PostDirs[0]
        $denoise2 = if ([bool]$ctl.CkDenoise.IsChecked) { [string]$script:Opts.DenoiseKey[[string]$script:OptValues['BtnDenoise']] } else { 'none' }
        $color2 = if ([bool]$ctl.CkColor.IsChecked) { [string]$script:Opts.ColorKey[[string]$script:OptValues['BtnColor']] } else { 'none' }
        $vhs2 = if ([bool]$ctl.CkVhs.IsChecked) { 'heavy' } else { 'none' }
        $crt2 = if ([bool]$ctl.CkCrt.IsChecked) { 'heavy' } else { 'none' }
        if ($denoise2 -eq 'none' -and $color2 -eq 'none' -and $vhs2 -eq 'none' -and $crt2 -eq 'none') {
            [System.Windows.MessageBox]::Show('后处理模式下至少要勾选一项：降噪 / 调色 / VHS / CRT。', 'Chair', [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Information) | Out-Null
            Log '后处理模式下至少勾选一项（降噪 / 调色 / VHS / CRT）'
            return
        }
        Log ("后处理：降噪={0} 调色={1} VHS={2} CRT={3}" -f $denoise2, $color2, $vhs2, $crt2)
        $logOut2 = Join-Path $OutRoot '_gui_post.log'
        $logErr2 = Join-Path $OutRoot '_gui_post_err.log'
        $script:PostLogOut2 = $logOut2
        $postArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Quote-Arg $POSTPROC),'-Dir',(Quote-Arg $pd),'-Denoise',$denoise2,'-Color',$color2,'-Vhs',$vhs2,'-Crt',$crt2,'-Suffix','_post')
        if ($script:PostFile) { $postArgs += @('-Video',(Quote-Arg $script:PostFile)) }
        $script:JobKind = 'post'
        $script:Job = Start-Process powershell.exe -ArgumentList $postArgs -PassThru -WindowStyle Hidden -RedirectStandardOutput $logOut2 -RedirectStandardError $logErr2
        $null = $script:Job.Handle
        Set-Busy $true
        $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
        $script:Timer.Interval = [TimeSpan]::FromSeconds(3)
        $script:Timer.Add_Tick({
            if ($script:Job -and $script:Job.HasExited) {
                $script:Timer.Stop(); $script:Timer = $null
                $code = $script:Job.ExitCode
                $script:Job = $null; $script:JobKind = $null
                $ctl.Bar.Value = 1.0
                if ($code -eq 0) { $ctl.StatusText.Text = '后处理完成' } else { $ctl.StatusText.Text = ("后处理结束，exit={0}（失败，看日志）" -f $code) }
                Log ("后处理结束，exit={0}" -f $code)
                try { if ($script:PostLogOut2 -and (Test-Path -LiteralPath $script:PostLogOut2)) { Get-Content -LiteralPath $script:PostLogOut2 -Tail 10 | ForEach-Object { Log ('  ' + ([string]$_).TrimEnd()) } } } catch { }
                $dirP = [string]$script:PostDirs[0]
                if ($code -eq 0 -and $dirP -and (Test-Path -LiteralPath $dirP)) { Start-Process explorer.exe $dirP }
                Set-Busy $false
            }
        })
        $script:Timer.Start()
        return
    }
    # ---- ASCII 字符画模式 ----
    if ([bool]$ctl.CkAscii.IsChecked) {
        if ($script:Job) { return }
        if ($script:Sources.Count -eq 0) { Log '先拖入素材'; return }
        $cols = Parse-IntValue ([string]$script:OptValues['BtnAsciiCols']) 320
        $afps = Parse-IntValue ([string]$script:OptValues['BtnAsciiFps']) 30
        $firstA = [string]$script:Sources[0]
        if ($script:Sources.Count -gt 1) { Log ("ASCII 模式一次只处理第一个文件（共选 {0} 个）" -f $script:Sources.Count) }
        Log ("ASCII 字符画：{0}  {1} 列  {2} fps" -f (Split-Path -Leaf $firstA), $cols, $afps)
        $srcDirA = Split-Path -Parent $firstA
        $baseA = [System.IO.Path]::GetFileNameWithoutExtension($firstA)
        $outA = Join-Path $srcDirA ($baseA + '_ascii.mp4')
        $logA = Join-Path $OutRoot '_gui_ascii.log'
        $logAe = Join-Path $OutRoot '_gui_ascii_err.log'
        $script:AsciiLogA = $logA
        $asiArg = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Quote-Arg (Join-Path $ChairRoot 'ascii.ps1')),'-Source',(Quote-Arg $firstA),'-Output',(Quote-Arg $outA),'-Cols',"$cols",'-Res','2560x1440','-Fps',"$afps")
        $script:JobKind = 'ascii'
        $script:Job = Start-Process powershell.exe -ArgumentList $asiArg -PassThru -WindowStyle Hidden -RedirectStandardOutput $logA -RedirectStandardError $logAe
        $null = $script:Job.Handle
        Set-Busy $true
        $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
        $script:Timer.Interval = [TimeSpan]::FromMilliseconds(1200)
        $script:Timer.Add_Tick({
            if ($script:Job -and $script:Job.HasExited) {
                $script:Timer.Stop(); $script:Timer = $null
                $code = $script:Job.ExitCode
                $script:Job = $null; $script:JobKind = $null
                if ($code -eq 0) { $ctl.StatusText.Text = 'ASCII 完成' } else { $ctl.StatusText.Text = ("ASCII 结束，exit={0}" -f $code) }
                Log ("ASCII 结束，exit={0}" -f $code)
                try { if ($script:AsciiLogA -and (Test-Path -LiteralPath $script:AsciiLogA)) { Get-Content -LiteralPath $script:AsciiLogA -Tail 8 | ForEach-Object { Log ('  ' + ([string]$_).TrimEnd()) } } } catch { }
                Set-Busy $false
            }
        })
        $script:Timer.Start()
        return
    }
    # ---- 主流程 ----
    if ($script:Sources.Count -eq 0) { Log '先拖入素材'; return }
    if ($script:Job) { return }
    $opt = Get-MainOptions
    $sig = Get-OptionSignature $opt
    $samePlan = $false
    if ($script:ActiveRun -and $script:ActiveRun.Signature -eq $sig -and (@($script:ActiveRun.Sources).Count -eq $script:Sources.Count)) {
        $samePlan = $true
        for ($i = 0; $i -lt $script:Sources.Count; $i++) { if ([string]$script:ActiveRun.Sources[$i] -ne [string]$script:Sources[$i]) { $samePlan = $false; break } }
    }
    $resume = $false
    $sourcesToRun = @()
    if ($samePlan) {
        $pending = @($script:ActiveRun.Sources | Where-Object { -not (Test-SourceDone ([string]$_)) })
        if ($pending.Count -eq 0) { Log '所选素材已全部完成；拖入新素材或改变参数后再开始。'; Refresh-PlanUi; return }
        $sourcesToRun = @($pending)
        $resume = $true
        Log ("继续队列：待处理 {0}/{1} 个文件，从断点恢复" -f $pending.Count, @($script:ActiveRun.Sources).Count)
    } else {
        $notDone = @($script:Sources | Where-Object { -not (Test-SourceDone ([string]$_)) })
        if ($notDone.Count -eq 0) { Log '所选素材已全部完成；拖入新素材或改变参数后再开始。'; Refresh-PlanUi; return }
        $script:ActiveRun = @{ Sources = @($script:Sources); Signature = $sig; Options = $opt; CreatedAt = (Get-Date) }
        $sourcesToRun = @($notDone)
        $resume = $false
        # 若存在参数匹配的未完成断点，自动带上 -Resume 接着跑；参数不匹配则从头开始，避免误续旧中间帧
        $curKey = ('{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}|{9}|limit' -f $(if ([bool]$opt.Interp) { $opt.Fps } else { 30 }), $opt.Sr, $opt.Denoise, $opt.Color, $opt.Vhs, $opt.Crt, $opt.EncMode, $opt.Tdn, $opt.Cas, $opt.Dither)
        $anyResumable = $false; $hasMismatch = $false
        foreach ($ss in $sourcesToRun) {
            $sst = Get-SourceState ([string]$ss)
            if ($sst -and [string]$sst.stage -ne 'done') {
                $stKey = ''
                if ($null -ne $sst.PSObject.Properties['paramsKey'] -and $sst.paramsKey) { $stKey = [string]$sst.paramsKey }
                if (-not $stKey -or $stKey -eq $curKey) { $anyResumable = $true } else { $hasMismatch = $true }
            }
        }
        if ($anyResumable -and -not $hasMismatch) { $resume = $true; Log '发现与当前参数匹配的未完成断点，自动从断点恢复' }
        elseif ($hasMismatch) { Log '有未完成文件但参数已变化，将从头处理这些文件' }
    }
    $first = [string]$sourcesToRun[0]
    $base = [System.IO.Path]::GetFileNameWithoutExtension($first)
    $script:StateFile = Join-Path (Join-Path $OutRoot $base) '.state.json'
    $queueFile = Join-Path $OutRoot '_gui_sources.txt'
    try { [System.IO.File]::WriteAllLines($queueFile, [string[]]$sourcesToRun, (New-Object System.Text.UTF8Encoding($false))) } catch { Log ('写清单失败：' + $_.Exception.Message); return }
    Log ("本次输入 {0} 个文件（清单：{1}）" -f $sourcesToRun.Count, $queueFile)
    $interpOn = [bool]$opt.Interp
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Quote-Arg $VE),'-ListFile',(Quote-Arg $queueFile),'-OutRoot',(Quote-Arg $OutRoot),
        '-TargetFps',$(if ($interpOn) { $opt.Fps } else { 30 }),'-Scale',$opt.Scale,'-SuperRes',$opt.Sr,'-Denoise',$opt.Denoise,'-Color',$opt.Color,'-Vhs',$opt.Vhs,'-Crt',$opt.Crt,
        '-EncMode',$opt.EncMode,'-TemporalDenoise',$opt.Tdn,'-Cas',$opt.Cas,'-Dither',$opt.Dither,'-NoPopup')
    if ($DeliverDir) { $argList += @('-DeliverDir',(Quote-Arg $DeliverDir),'-MetaDir',(Quote-Arg $MetaDir)) } else { $argList += '-NoDeliver' }
    if (-not $interpOn) { $argList += '-NoInterp' }
    if ([bool]$ctl.CkLowImpact.IsChecked) { $argList += @('-LowImpact','-LowImpactDelayMs','2500') }
    if ([bool]$ctl.CkAsr.IsChecked) { $argList += @('-AsrSubs','-AsrModel','large-v3-turbo') }
    if ($resume) { $argList += '-Resume' }
    try {
        Add-Content -LiteralPath (Join-Path $OutRoot '_gui_dbg.txt') -Value ("[{0}] CkInterp={1} CkSuper={2} CkDenoise={3} CkColor={4} CkVhs={5} CkCrt={6} -> denoise={7} color={8} resume={9}" -f (Get-Date -Format 'HH:mm:ss'), $ctl.CkInterp.IsChecked, $ctl.CkSuper.IsChecked, $ctl.CkDenoise.IsChecked, $ctl.CkColor.IsChecked, $ctl.CkVhs.IsChecked, $ctl.CkCrt.IsChecked, $opt.Denoise, $opt.Color, $resume)
    } catch { }
    Log ('启动：补帧=' + $(if ($interpOn) { "$($opt.Fps) fps" } else { '跳过（保持原帧率）' }) + '  超分=' + $opt.Sr + '  降噪=' + $opt.Denoise + '  调色=' + $opt.Color + '  VHS=' + $opt.Vhs + '  CRT=' + $opt.Crt + '  编码=' + $opt.EncMode + $(if ([bool]$ctl.CkLowImpact.IsChecked) { '  低占用=开' } else { '' }) + $(if ($resume) { '  [续跑]' } else { '' }))
    $logOut = Join-Path $OutRoot '_gui_run.log'
    $logErr = Join-Path $OutRoot '_gui_err.log'
    $script:LogOutFile = $logOut
    $script:LiveLogCache = @()
    $script:LiveLogCount = -1; $script:LiveLogFirst = ''
    $script:LiveLogOK = $false
    $script:SrProbeTime = $null; $script:SrDone = 0; $script:SrTotal = 0
    $script:EtaKey = ''; $script:EtaTime = $null; $script:EtaUnits = 0; $script:EtaRate = 0.0
    $script:Paused = $false
    $script:JobKind = 'main'
    $script:Job = Start-Process powershell.exe -ArgumentList $argList -PassThru -WindowStyle Hidden -RedirectStandardOutput $logOut -RedirectStandardError $logErr
    $null = $script:Job.Handle
    Set-Busy $true
    $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromSeconds(3)
    $script:Timer.Add_Tick({
        try { Update-Progress } catch { }
        try { Update-LiveLog } catch { }
        try { Update-QueueList } catch { }
        if ($script:Job -and $script:Job.HasExited) {
            $script:Timer.Stop(); $script:Timer = $null
            try { Update-LiveLog } catch { }
            $code = $script:Job.ExitCode
            $script:Job = $null; $script:JobKind = $null
            $pendingAfter = @()
            if ($script:ActiveRun) { $pendingAfter = @($script:ActiveRun.Sources | Where-Object { -not (Test-SourceDone ([string]$_)) }) }
            if ($code -eq 0 -and $pendingAfter.Count -eq 0) {
                $ctl.Bar.Value = 1.0
                $ctl.StatusText.Text = '全部完成'
                Log '任务结束，exit=0：队列全部完成'
            } elseif ($code -eq 0) {
                $ctl.StatusText.Text = ("结束：还有 {0} 个文件未完成，可点「继续」" -f $pendingAfter.Count)
                Log ("任务结束，exit=0，但仍有 {0} 个文件未完成，可点「继续」或「重试失败」" -f $pendingAfter.Count)
            } else {
                $ctl.StatusText.Text = ("结束，exit={0}（有文件失败或未处理，可点「重试失败」或看日志）" -f $code)
                Log ("任务结束，exit={0}；未完成 {1} 个，可点「重试失败」或「继续」从断点恢复" -f $code, $pendingAfter.Count)
            }
            if (-not $script:LiveLogOK -and $script:LogOutFile -and (Test-Path -LiteralPath $script:LogOutFile)) {
                try { Get-Content -LiteralPath $script:LogOutFile -Tail 12 | ForEach-Object { Log ('  ' + ([string]$_).TrimEnd()) } } catch { }
            }
            if ($code -eq 0 -and $script:StateFile) {
                $dirDone = Split-Path -Parent $script:StateFile
                if ($DeliverDir -and (Test-Path -LiteralPath $DeliverDir)) { $dirDone = $DeliverDir }
                if ($dirDone -and (Test-Path -LiteralPath $dirDone)) { Start-Process explorer.exe $dirDone }
            }
            Set-Busy $false
        }
    })
    $script:Timer.Start()
})

$ctl.RetryBtn.Add_Click({
    if ($script:UiLocked -or $script:Job) { return }
    if ($script:Sources.Count -eq 0) { Log '没有可重试的素材'; return }
    Log '重试失败/未完成的文件（已完成的会自动跳过；参数已变的文件会从头处理）'
    $ctl.StartBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent)))
})

$ctl.PauseBtn.Add_Click({
    if (-not $script:Job -or $script:JobKind -ne 'main') { Log '只有主流程（补帧/超分/编码）可以暂停并保留进度'; return }
    if ($script:Timer) { $script:Timer.Stop(); $script:Timer = $null }
    try { Stop-JobTree } catch { }
    $script:Job = $null; $script:JobKind = $null
    $script:Paused = $true
    Set-Busy $false
    $ctl.StatusText.Text = '已暂停（进度已保留，点「继续」恢复）'
    Log '已暂停：只结束本窗口启动的任务及子进程；已完成分块/中间帧保留，点「继续」从断点恢复'
    Update-QueueList
})

$ctl.StopBtn.Add_Click({
    if ($script:Timer) { $script:Timer.Stop(); $script:Timer = $null }
    if ($script:Job) {
        $kind = [string]$script:JobKind
        try { Stop-JobTree } catch { }
        $script:Job = $null; $script:JobKind = $null
        Set-Busy $false
        if ($kind -eq 'main' -and $script:ActiveRun) {
            $ctl.StatusText.Text = '已停止（本窗口进度保留；已写入的中间帧不会自动删除）'
            Log '已停止（只结束本窗口启动的任务及其子进程；中间帧保留，可点「继续/重试」恢复）'
        } else {
            $ctl.StatusText.Text = '已停止'
            Log '已停止（只结束本窗口启动的任务及其子进程）'
        }
        Update-QueueList
    } else {
        Log '当前没有运行中的任务'
        $ctl.StopBtn.IsEnabled = $false
    }
})

# ================= 启动 =================
Load-Settings
$win.Add_Closing({
    try { Save-Settings } catch { }
})
if ($AutoPostDir) {
    $win.Dispatcher.InvokeAsync([Action]{
        $pdInit = Join-Path $OutRoot $AutoPostDir
        if (Test-Path -LiteralPath $pdInit) { Set-PostMode $pdInit }
    }) | Out-Null
}
if ($AutoSource) {
    $win.Dispatcher.InvokeAsync([Action]{
        Set-Sources @($AutoSource)
        if ($AutoUncheck) {
            $ctl.CkInterp.IsChecked = $false
            $ctl.CkSuper.IsChecked = $false
            $ctl.CkDenoise.IsChecked = $false
            $ctl.CkColor.IsChecked = $false
            $ctl.CkVhs.IsChecked = $false
            $ctl.CkCrt.IsChecked = $false
            $ctl.CkLowImpact.IsChecked = $false
            $ctl.CkAscii.IsChecked = $false
            Update-UiState; Update-Preview; Refresh-PlanUi
        }
        if ($AutoTestCycle) {
            $msg = '[AutoTestCycle] ' + (($script:OptionButtonNames | ForEach-Object { $_ + '=' + [string]$script:OptValues[$_] }) -join ' ; ')
            Log $msg
        }
        $ctl.StartBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent)))
    }) | Out-Null
}
Update-UiState
Update-Preview
Update-AutoQueueUi
Update-QueueList
Refresh-PlanUi
$script:AutoMonitorTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:AutoMonitorTimer.Interval = [TimeSpan]::FromMilliseconds(1500)
$script:AutoMonitorTimer.Add_Tick({ Update-AutoQueueUi })
$script:AutoMonitorTimer.Start()
Log 'Chair 视频流水线已就绪'
Log ('Chair 版本 v' + $script:ChairVersion)
Log ('工具目录：' + $ChairRoot)
Log '补帧/超分/降噪/调色/VHS/CRT 全部可独立开关；点击参数按钮弹出下拉菜单；快捷键 Ctrl+O 选文件 / Ctrl+Shift+O 选文件夹 / F5 开始 / Esc 停止'
$win.ShowDialog() | Out-Null
