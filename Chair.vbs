' Chair 视频流水线：无控制台窗口启动器
' 双击即可。用 sh.Run 的窗口参数 0 隐藏控制台；不给 PowerShell 传 -WindowStyle Hidden（那会把 WPF 窗口一起隐藏）。

Option Explicit
Dim fso, sh, base, ps, cmd

Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")

base = fso.GetParentFolderName(WScript.ScriptFullName)
ps = sh.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"

If Not fso.FileExists(base & "\gui.ps1") Then
    MsgBox "找不到 gui.ps1，请确认它和本文件在同一文件夹。", 16, "Chair"
    WScript.Quit 1
End If

sh.CurrentDirectory = base

cmd = """" & ps & """ -NoProfile -STA -ExecutionPolicy Bypass -File """ & base & "\gui.ps1"""
sh.Run cmd, 0, False
