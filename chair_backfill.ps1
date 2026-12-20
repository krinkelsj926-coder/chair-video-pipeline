param([string]$Directory='E:\Video\Complete',[switch]$Recurse,[switch]$Force,[int]$Limit=0,[switch]$NoCover,[switch]$NoSubs,[switch]$DryRun)
$ErrorActionPreference='Stop'; try{[Console]::OutputEncoding=[Text.Encoding]::UTF8}catch{}
if(-not (Test-Path -LiteralPath $Directory)){throw ('directory not found: '+$Directory)}
$root=$PSScriptRoot; $ffp=Join-Path $root 'tools\ffmpeg\ffprobe.exe'
$ext='^\.(mp4|mkv|mov|webm|m4v)$'
$files=@(Get-ChildItem -LiteralPath $Directory -File -Recurse:$Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match $ext } | Sort-Object Name)
$done=0; $made=0; $failed=0
foreach($f in $files){ if($Limit -gt 0 -and $done -ge $Limit){ break }; $base=[IO.Path]::GetFileNameWithoutExtension($f.Name); $dir=$f.DirectoryName
  $metaPath=Join-Path $dir ($base+'.meta.json'); $coverPath=Join-Path $dir ($base+'_cover.jpg'); $srtPath=Join-Path $dir ($base+'.srt'); $vttPath=Join-Path $dir ($base+'.vtt')
  $needMeta=($Force -or -not (Test-Path -LiteralPath $metaPath)); $needCover=((-not $NoCover) -and ($Force -or -not (Test-Path -LiteralPath $coverPath))); $needSubs=((-not $NoSubs) -and ($Force -or -not (Test-Path -LiteralPath $srtPath) -or -not (Test-Path -LiteralPath $vttPath)))
  if(-not ($needMeta -or $needCover -or $needSubs)){ continue }
  $done++
  if($DryRun){ 'WOULD ' + $f.FullName; continue }
  try{
    if($needMeta){
      $j=& $ffp -v error -show_entries 'format=duration,size:stream=index,codec_type,codec_name,width,height,r_frame_rate,avg_frame_rate,nb_frames,duration,sample_rate,channels' -of json $f.FullName | Out-String | ConvertFrom-Json
      $vs=$j.streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1; $au=$j.streams | Where-Object { $_.codec_type -eq 'audio' } | Select-Object -First 1
      $dur=0.0; if($j.format.duration){ $dur=[double]$j.format.duration }; $vd=0.0; if($vs.duration){ $vd=[double]$vs.duration } else { $vd=$dur }; $ad=0.0; if($au -and $au.duration){ $ad=[double]$au.duration }
      $meta=[ordered]@{ schema='chair.meta.v1'; generatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); output=$f.FullName; outputFile=$f.Name; video=[ordered]@{ codec=$vs.codec_name; width=[int]$vs.width; height=[int]$vs.height; fps=$vs.r_frame_rate; avgFps=$vs.avg_frame_rate; frames=$vs.nb_frames; duration=[math]::Round($vd,3); sizeMB=[math]::Round($f.Length/1MB,2) }; audio=[ordered]@{ present=[bool]$au; duration=[math]::Round($ad,3); codec=$(if($au){$au.codec_name}else{''}) }; source=[ordered]@{ note='backfill'; containerDuration=[math]::Round($dur,3) }; tags=@('chair','video','backfill') }
      [IO.File]::WriteAllText($metaPath, ($meta | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    }
    if($needCover){ & (Join-Path $root 'chair_cover.ps1') -Video $f.FullName -OutDir $dir -Base $base -Title $base -Json | Out-Null }
    if($needSubs){ & (Join-Path $root 'chair_subtitles.ps1') -Source $f.FullName -OutDir $dir -Base $base -Json | Out-Null }
    $made++; 'OK ' + $f.FullName
  } catch { $failed++; 'FAIL ' + $f.FullName + ' : ' + $_.Exception.Message }
}
'SUMMARY files=' + $files.Count + ' processed=' + $made + ' failed=' + $failed