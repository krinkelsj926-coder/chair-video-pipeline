param(
    [Parameter(Mandatory=$true)][string]$Directory,
    [string]$OutDir='',
    [int]$MaxWidth=320,
    [int]$Limit=0,
    [switch]$NoContactSheet,
    [switch]$Json
)
$ErrorActionPreference='Continue'
try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}
$root=$PSScriptRoot
if(-not (Test-Path -LiteralPath $Directory)){ throw ('目录不存在: '+$Directory) }
$dir=(Resolve-Path -LiteralPath $Directory).Path
if(-not $OutDir){ $OutDir=Join-Path $dir '_inspect_batch' }; if(-not (Test-Path -LiteralPath $OutDir)){ New-Item -ItemType Directory -Path $OutDir -Force|Out-Null }
$OutDir=(Resolve-Path -LiteralPath $OutDir).Path
$vids=@(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -match '^\.(mp4|mkv|mov|webm|m4v)$' } | Sort-Object Name); if($Limit -gt 0){ $vids=@($vids | Select-Object -First $Limit) }
$items=@(); $n=0
foreach($v in $vids){ $n++; $a=@('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_inspect.ps1'),'-Video',$v.FullName,'-OutDir',$OutDir,'-MaxWidth',[string]$MaxWidth,'-Json'); if($NoContactSheet){ $a+='-NoContactSheet' }
    $out=(& powershell.exe @a | Out-String); $j=$null; try{ $j=$out|ConvertFrom-Json }catch{}
    if($j){ $items += [pscustomobject]@{ file=$v.Name; ok=$true; warnCount=$j.warnCount; flagCount=$j.flagCount; report=$j.report; html=$j.html; contact=$j.contact; durationSec=$j.specs.duration; flags=@($j.flags | Where-Object { $_.severity -eq 'warn' } | ForEach-Object { [pscustomobject]@{ type=$_.type; start=$_.start; end=$_.end } }) }; Write-Output ('OK ' + $v.Name + ' warn=' + $j.warnCount) }
    else{ $items += [pscustomobject]@{ file=$v.Name; ok=$false; error=$out.Substring(0,[math]::Min(180,$out.Length)) }; Write-Output ('FAIL ' + $v.Name) }
}
$summary=[ordered]@{ schema='chair.inspect.batch.v1'; directory=$dir; outDir=$OutDir; generatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); total=$vids.Count; ok=@($items | Where-Object {$_.ok}).Count; failed=@($items | Where-Object {-not $_.ok}).Count; items=$items }
$sp=Join-Path $OutDir 'inspect_batch_summary.json'; $summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $sp -Encoding UTF8
$md=@('# 批量体检摘要','', ('目录: ' + $dir), ('共 ' + $vids.Count + ' 个，成功 ' + $summary.ok + '，失败 ' + $summary.failed), '', '| 文件 | 时长(s) | 警告数 | 警告类型 |','|---|---:|---:|---|')
foreach($it in $items){ if($it.ok){ $types=(@($it.flags | ForEach-Object { $_.type }) | Select-Object -Unique) -join ', '; $md += ('| ' + $it.file + ' | ' + $it.durationSec + ' | ' + $it.warnCount + ' | ' + $types + ' |') } else { $md += ('| ' + $it.file + ' | - | - | FAIL: ' + $it.error + ' |') } }
$mp=Join-Path $OutDir 'inspect_batch_summary.md'; [IO.File]::WriteAllLines($mp,$md,(New-Object Text.UTF8Encoding($true)))
if($Json){ $summary|ConvertTo-Json -Depth 8 } else { 'BATCH total=' + $vids.Count + ' ok=' + $summary.ok + ' failed=' + $summary.failed + ' summary=' + $sp }