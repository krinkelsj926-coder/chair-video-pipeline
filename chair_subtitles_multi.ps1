param([Parameter(Mandatory=$true)][string]$Source,[string]$OutDir='',[string]$Base='',[switch]$Json,[switch]$NoSidecars,[switch]$NoEmbedded,[switch]$Asr,[string]$AsrModel='large-v3-turbo',[string]$AsrPython='',[string]$AsrDevice='auto',[string]$AsrLanguage='auto')
$ErrorActionPreference='Stop'; try{[Console]::OutputEncoding=[Text.Encoding]::UTF8}catch{}
$root=$PSScriptRoot; $ffmpeg=Join-Path $root 'tools\ffmpeg\ffmpeg.exe'; $ffprobe=Join-Path $root 'tools\ffmpeg\ffprobe.exe'
if(-not (Test-Path -LiteralPath $Source)){throw ('source not found: '+$Source)}
if(-not $OutDir){$OutDir=Split-Path -Parent (Resolve-Path -LiteralPath $Source).Path}; if(-not (Test-Path -LiteralPath $OutDir)){New-Item -ItemType Directory -Path $OutDir -Force|Out-Null}
if(-not $Base){$Base=[IO.Path]::GetFileNameWithoutExtension($Source)}
$textCodecs=@('subrip','srt','ass','ssa','webvtt','mov_text','text','utf8','tzgalaxy','microdvd','sami','jacosub','mpl2','pjs','realtext','stl','subviewer','subviewer1','vplayer')
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('chair_subsm_'+[Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force|Out-Null
function Convert-SrtToVtt([string]$srtPath,[string]$vttPath){ $lines=@(Get-Content -LiteralPath $srtPath -Encoding UTF8); $out=New-Object System.Collections.Generic.List[string]; $out.Add('WEBVTT'); $out.Add(''); foreach($ln in $lines){ if($ln -match '^\s*\d+\s*$'){continue}; if($ln -match '^(\d{2}:\d{2}:\d{2}),(\d{3})\s*-->\s*(\d{2}:\d{2}:\d{2}),(\d{3})'){ $out.Add((($ln -replace ',','.') -replace '\s+$','')); continue }; $out.Add($ln) }; [IO.File]::WriteAllText($vttPath, (($out -join "`n")+"`n"), (New-Object System.Text.UTF8Encoding($false))) }
function Count-Cues([string]$p){ if(Test-Path -LiteralPath $p){ return @(Select-String -LiteralPath $p -Pattern '^\s*\d{2}:\d{2}:\d{2},\d{3}\s*-->').Count }; return 0 }
function Norm-Lang([string]$l){ if(-not $l){return 'und'}; $l=$l.Trim().ToLower(); if($l -match '^(zh|chi|zho)(-.*)?$'){return 'zh'}; if($l -match '^(en|eng)(-.*)?$'){return 'en'}; if($l -match '^(ja|jpn)(-.*)?$'){return 'ja'}; if($l -match '^(ko|kor)(-.*)?$'){return 'ko'}; return $l }
$tracks=@(); $used=@{}; $next=0
function NextOut([string]$lang,[string]$tag){ $script:next++; if(-not $script:used.ContainsKey($lang)){ $script:used[$lang]=0 }; $script:used[$lang]++; $suffix=if($script:used[$lang] -eq 1){$lang}else{$lang+'.'+$script:used[$lang]}; return (Join-Path $OutDir ($Base+'.'+$suffix)) }
try{
  if(-not $NoEmbedded){
    $probe=& $ffprobe -v error -show_entries 'stream=index,codec_type,codec_name:stream_tags=language,title' -of json $Source 2>$null | Out-String | ConvertFrom-Json
    if($probe -and $probe.streams){ foreach($st in @($probe.streams)){ if($st.codec_type -ne 'subtitle'){continue}; $cn=[string]$st.codec_name; if($textCodecs -notcontains $cn){continue}; $lang=if($st.tags -and $st.tags.language){Norm-Lang ([string]$st.tags.language)}else{'und'}; $title=if($st.tags -and $st.tags.title){[string]$st.tags.title}else{''}; $tmpSrt=Join-Path $tmp ('in_'+$script:next+'.srt'); & $ffmpeg -y -v error -i $Source -map ('0:'+$st.index) -c:s srt $tmpSrt 2>$null | Out-Null; if(-not (Test-Path -LiteralPath $tmpSrt)){continue}; $stem=NextOut $lang 'emb'; $srtOut=$stem+'.srt'; $vttOut=$stem+'.vtt'; Copy-Item -LiteralPath $tmpSrt -Destination $srtOut -Force; Convert-SrtToVtt $srtOut $vttOut; $tracks+= [ordered]@{ language=$lang; title=$title; source='embedded'; codec=$cn; srt=$srtOut; vtt=$vttOut; cues=(Count-Cues $srtOut) } } }
  }
  if(-not $NoSidecars){
    $dir=Split-Path -Parent (Resolve-Path -LiteralPath $Source).Path; $stem0=[IO.Path]::GetFileNameWithoutExtension($Source)
    $side=@(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match ('^'+[regex]::Escape($stem0)+'(?:[._-]([A-Za-z]{2,3}(?:-[A-Za-z0-9]+)?))?\.(srt|vtt|ass|ssa)$') } | Sort-Object Name)
    foreach($sd in $side){ $m=[regex]::Match($sd.Name, '^'+[regex]::Escape($stem0)+'(?:[._-]([A-Za-z]{2,3}(?:-[A-Za-z0-9]+)?))?\.(srt|vtt|ass|ssa)$'); $lang=if($m.Groups[1].Success){Norm-Lang $m.Groups[1].Value}else{'und'}; if($script:used.ContainsKey($lang) -and $tracks.Count -gt 0 -and $tracks | Where-Object { $_.source -eq 'sidecar' -and $_.srt -eq $sd.FullName }){continue}; $tmpSrt=Join-Path $tmp ('side_'+$script:next+'.srt'); if($sd.Extension.ToLower() -eq '.srt'){ Copy-Item -LiteralPath $sd.FullName -Destination $tmpSrt -Force } else { & $ffmpeg -y -v error -i $sd.FullName $tmpSrt 2>$null | Out-Null }; if(-not (Test-Path -LiteralPath $tmpSrt)){continue}; $stem=NextOut $lang 'side'; $srtOut=$stem+'.srt'; $vttOut=$stem+'.vtt'; Copy-Item -LiteralPath $tmpSrt -Destination $srtOut -Force; Convert-SrtToVtt $srtOut $vttOut; $tracks += [ordered]@{ language=$lang; title=''; source='sidecar'; codec=$sd.Extension.TrimStart('.'); srt=$srtOut; vtt=$vttOut; cues=(Count-Cues $srtOut) } }
  }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
if($Asr -and $tracks.Count -eq 0){
  $asrArgs=@('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_asr_subs.ps1'),'-Video',$Source,'-OutDir',$OutDir,'-Base',$Base,'-Model',$AsrModel,'-Language',$AsrLanguage,'-Device',$AsrDevice,'-Json')
  if($AsrPython){ $asrArgs += @('-Python',$AsrPython) }
  $asrRaw=(& powershell.exe @asrArgs | Out-String)
  try{ $a=$asrRaw.Trim() | ConvertFrom-Json }catch{ throw ('ASR 调用失败: '+$asrRaw.Trim()) }
  if(-not $a -or -not $a.srt -or -not (Test-Path -LiteralPath $a.srt)){ throw ('ASR 未产出字幕: '+$asrRaw.Trim()) }
  $lang=Norm-Lang ([string]$a.language)
  $tracks += [ordered]@{ language=$lang; title='ASR'; source='asr'; codec='whisper'; srt=$a.srt; vtt=$a.vtt; cues=[int]$a.cues; model=$a.model; device=$a.device }
}
$res=[ordered]@{ schema='chair.subtitles.multi.v1'; video=$Source; tracks=$tracks }
if($Json){ $res | ConvertTo-Json -Depth 6 } else { 'MULTI_SUBS ' + $tracks.Count + ' track(s)'; foreach($t in $tracks){ '  ' + $t.language + ' [' + $t.source + '] ' + $t.srt } }