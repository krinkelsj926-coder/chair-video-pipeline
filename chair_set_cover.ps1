param([Parameter(Mandatory=$true)][string]$Video,[Parameter(Mandatory=$true)][string]$NewCover,[string]$ThumbPath='',[switch]$Json)
$ErrorActionPreference='Stop'; try{[Console]::OutputEncoding=[Text.Encoding]::UTF8}catch{}
if(-not (Test-Path -LiteralPath $Video)){throw ('video not found: '+$Video)}
if(-not (Test-Path -LiteralPath $NewCover)){throw ('cover not found: '+$NewCover)}
$v=(Resolve-Path -LiteralPath $Video).Path; $dir=Split-Path -Parent $v; $base=[IO.Path]::GetFileNameWithoutExtension($v)
$dest=Join-Path $dir ($base+'_cover.jpg')
if((Resolve-Path -LiteralPath $NewCover).Path -ne $dest){ Copy-Item -LiteralPath $NewCover -Destination $dest -Force }
$out=[ordered]@{ schema='chair.setcover.v1'; video=$v; cover=$dest; thumbPath='' }
if($ThumbPath){ $tDir=Split-Path -Parent $ThumbPath; if($tDir -and -not (Test-Path -LiteralPath $tDir)){ New-Item -ItemType Directory -Path $tDir -Force | Out-Null }; Copy-Item -LiteralPath $NewCover -Destination $ThumbPath -Force; $out.thumbPath=$ThumbPath }
if($Json){ $out|ConvertTo-Json -Depth 4 } else { 'COVER_SET ' + $dest + $(if($ThumbPath){' THUMB '+$ThumbPath}else{''}) }