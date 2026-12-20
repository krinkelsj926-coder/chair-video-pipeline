param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir='',
    [string]$OutFile='',
    [string]$ReportJson='',
    [string]$VfiJson='',
    [int]$Cq=20,
    [int]$MaxSegments=5,
    [double]$MergeGap=0.3,
    [switch]$DryRun,
    [switch]$Json
)
$ErrorActionPreference='Continue'
try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}
$root=$PSScriptRoot; $ffprobe=Join-Path $root 'tools\ffmpeg\ffprobe.exe'
if(-not (Test-Path -LiteralPath $Video)){ throw ('找不到视频: '+$Video) }
$full=(Resolve-Path -LiteralPath $Video).Path; $vdir=Split-Path -Parent $full; $base=[IO.Path]::GetFileNameWithoutExtension($full)
if(-not $OutDir){ $OutDir=$vdir }; if(-not (Test-Path -LiteralPath $OutDir)){ New-Item -ItemType Directory -Path $OutDir -Force|Out-Null }
$OutDir=(Resolve-Path -LiteralPath $OutDir).Path; if(-not $OutFile){ $OutFile=Join-Path $OutDir ($base+'_autorepaired.mp4') }
$map=@{ 'blur_suspect'='deblur'; 'block_spike'='deblock'; 'sharpness_drop'='deblur' }
$skipTypes=@{ 'black'='黑场需换源/补帧或剪除'; 'black_run'='黑场需换源/补帧或剪除'; 'freeze'='冻结/重复帧需换源或重插帧'; 'duplicate_run'='补帧重复帧：需重插帧/重跑，不要用滤镜硬修'; 'flash_or_ghost_frame'='单帧闪/鬼影：需重插帧或核源，不自动修'; 'motion_jerk'='运动跳变：多为补帧/场景切换边界，需人工核对'; 'silence'='静音属音频修复范围'; 'brightness_jump'='亮度跳变多为场景切换'; 'loudness'='响度问题属音频修复范围'; 'loudness_low'='响度问题属音频修复范围'; 'true_peak'='真峰值问题属音频修复范围' }
$inspectDir=$null; $report=$null; $source='inspect'
if($VfiJson){
    if(-not (Test-Path -LiteralPath $VfiJson)){ throw ('找不到 VFI 质检报告: '+$VfiJson) }
    $report=(Resolve-Path -LiteralPath $VfiJson).Path; $source='vfi_qc'
    $vj=Get-Content -Raw -Encoding UTF8 -LiteralPath $report | ConvertFrom-Json
    $data=@{ flags=@($vj.events) }
}
elseif($ReportJson){ if(-not (Test-Path -LiteralPath $ReportJson)){ throw ('找不到体检报告: '+$ReportJson) }; $report=(Resolve-Path -LiteralPath $ReportJson).Path }
else{ $inspectDir=Join-Path $OutDir ('_inspect_'+$base); $a=@('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_inspect.ps1'),'-Video',$full,'-OutDir',$inspectDir,'-Json'); $out=(& powershell.exe @a | Out-String); try{ $ij=$out|ConvertFrom-Json; $report=$ij.report; if(-not $report){ $report=Join-Path $inspectDir ($base+'_inspect.json') } }catch{ throw ('体检输出解析失败: '+$out.Substring(0,[math]::Min(200,$out.Length))) } }
if(-not $report -or -not (Test-Path -LiteralPath $report)){ throw ('体检报告不存在: '+$report) }
if(-not $data){ $data=Get-Content -Raw -Encoding UTF8 -LiteralPath $report | ConvertFrom-Json }
$flags=@($data.flags | Where-Object { $map.ContainsKey([string]$_.type) -and (($source -eq 'vfi_qc' -and ([double]$_.duration -ge 0.15 -or ($_.end - $_.start) -ge 0.15)) -or ($source -eq 'inspect' -and $_.severity -in @('warn','info'))) }) | Sort-Object start
$segments=@()
foreach($f in $flags){ $fix=$map[[string]$f.type]; $s=[double]$f.start; $e=[double]$f.end; if($e -le $s){ continue }
    if($segments.Count -gt 0 -and $segments[$segments.Count-1].fix -eq $fix -and $s -le ($segments[$segments.Count-1].end + $MergeGap)){ $segments[$segments.Count-1].end=[math]::Max($segments[$segments.Count-1].end,$e); $segments[$segments.Count-1].types+=([string]$f.type) }
    else{ $segments += [pscustomobject]@{ start=$s; end=$e; fix=$fix; types=@([string]$f.type) } }
}
if($segments.Count -gt $MaxSegments){ $segments=$segments[0..($MaxSegments-1)] }
$skipped=@(); foreach($f in @($data.flags)){ if(-not $map.ContainsKey([string]$f.type)){ $why=if($skipTypes.ContainsKey([string]$f.type)){ $skipTypes[[string]$f.type] } else { '非滤镜可修类型' }; $skipped += [pscustomobject]@{ type=$f.type; start=$f.start; end=$f.end; reason=$why } } }
$actions=@(); $cur=$full; $idx=0
foreach($seg in $segments){ $idx++; $stepOut=Join-Path $OutDir ($base+'_autorepair_step'+$idx+'.mp4'); if($DryRun){ $actions += [pscustomobject]@{ step=$idx; start=$seg.start; end=$seg.end; fix=$seg.fix; output='(dry-run)' }; continue }
    $a=@('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_repair.ps1'),'-Video',$cur,'-Start',([string]$seg.start),'-End',([string]$seg.end),'-Fix',$seg.fix,'-OutDir',$OutDir,'-OutFile',$stepOut,'-Cq',[string]$Cq,'-Json'); $ro=(& powershell.exe @a | Out-String); if($LASTEXITCODE -ne 0){ throw ('局部修复第 '+$idx+' 段失败: '+$ro.Substring(0,[math]::Min(240,$ro.Length))) }; $rj=$null; try{ $rj=$ro|ConvertFrom-Json }catch{}; $actions += [pscustomobject]@{ step=$idx; start=$seg.start; end=$seg.end; fix=$seg.fix; output=$stepOut; snapped=if($rj){ "$($rj.keyframeStart)..$($rj.keyframeEnd)" } else { '' } }; $cur=$stepOut
}
if(-not $DryRun -and $segments.Count -gt 0){ Move-Item -LiteralPath $cur -Destination $OutFile -Force; $cur=$OutFile }
$res=[ordered]@{ schema='chair.repair.auto.v1'; video=$full; report=$report; source=$source; output=if($segments.Count -gt 0 -and -not $DryRun){ $OutFile } else { $null }; dryRun=[bool]$DryRun; segments=$segments; actions=$actions; skipped=$skipped; note='仅自动修可映射的模糊(sharpness_drop/blur_suspect→deblur)与块状(block_spike→deblock)；冻结/重复帧/闪帧/鬼影/运动跳变/黑场/静音/响度不自动用滤镜修，请人工核对或重插帧' }
if($Json){ $res|ConvertTo-Json -Depth 8 } else { 'AUTO_REPAIR segments='+$segments.Count+' output='+$res.output }