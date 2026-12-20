param([Parameter(Mandatory=$true)][string]$Video,[Parameter(Mandatory=$true)][string]$SubtitleSpec,[string]$Output='',[switch]$Json)
$ErrorActionPreference='Stop'; try{[Console]::OutputEncoding=[Text.Encoding]::UTF8}catch{}
$root=$PSScriptRoot; $ffmpeg=Join-Path $root 'tools\ffmpeg\ffmpeg.exe'; $ffprobe=Join-Path $root 'tools\ffmpeg\ffprobe.exe'
if(-not (Test-Path -LiteralPath $Video)){throw ('video not found: '+$Video)}
if(-not $Output){$Output=Join-Path (Split-Path -Parent (Resolve-Path -LiteralPath $Video).Path) ([IO.Path]::GetFileNameWithoutExtension($Video)+'_multi.mp4')}
$items=@(); $tmp=Join-Path ([IO.Path]::GetTempPath()) ('chair_embs_'+[Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force|Out-Null
try{
  $idx=0; foreach($part in ($SubtitleSpec -split ';')){ if(-not $part.Trim()){continue}; $f=@($part -split '\|'); if($f.Count -lt 1 -or -not (Test-Path -LiteralPath $f[0])){throw ('subtitle not found: '+$f[0])}; $idx++; $lang=if($f.Count -ge 2 -and $f[1].Trim()){$f[1].Trim()}else{'und'}; $title=if($f.Count -ge 3){$f[2].Trim()}else{''}; $def=($f.Count -ge 4 -and $f[3].Trim() -ieq 'default'); $src=$f[0]; $srt=Join-Path $tmp ('s'+$idx+'.srt'); if([IO.Path]::GetExtension($src).ToLower() -eq '.srt'){ Copy-Item -LiteralPath $src -Destination $srt -Force } else { & $ffmpeg -y -v error -i $src $srt 2>$null | Out-Null }; if(-not (Test-Path -LiteralPath $srt)){throw ('subtitle convert failed: '+$src)}; $items += [pscustomobject]@{ file=$srt; lang=$lang; title=$title; default=$def } }
  if($items.Count -eq 0){throw 'SubtitleSpec is empty'}
  $probe=& $ffprobe -v error -show_entries 'stream=index,codec_type' -of json $Video | Out-String | ConvertFrom-Json; $existSubs=@($probe.streams | Where-Object { $_.codec_type -eq 'subtitle' }).Count
  $a=@('-y','-v','error','-i',$Video); foreach($it in $items){ $a+=@('-i',$it.file) }; $a+=@('-map','0:v:0','-map','0:a?','-map','0:s?'); for($i=0;$i -lt $items.Count;$i++){ $a+=@('-map',((1+$i).ToString()+':0')) }; $a+=@('-c','copy','-c:s','mov_text')
  for($i=0;$i -lt $items.Count;$i++){ $sidx=$existSubs+$i; $a+=('-metadata:s:s:'+$sidx); $a+=('language='+$items[$i].lang); if($items[$i].title){ $a+=('-metadata:s:s:'+$sidx); $a+=('title='+$items[$i].title) }; $disp='0'; if($items[$i].default){$disp='default'}; $a+=('-disposition:s:'+$sidx); $a+=$disp }
  $a+=@('-movflags','+faststart',$Output); & $ffmpeg @a; if($LASTEXITCODE -ne 0){throw ('ffmpeg failed '+$LASTEXITCODE)}
  $outInfo=[ordered]@{ schema='chair.embed.subs.multi.v1'; output=$Output; tracks=@($items | ForEach-Object { [ordered]@{ language=$_.lang; title=$_.title; default=$_.default } }) }
  if($Json){ $outInfo|ConvertTo-Json -Depth 5 } else { 'EMBEDDED ' + $items.Count + ' track(s) -> ' + $Output }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }