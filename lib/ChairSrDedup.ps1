# ChairSrDedup.ps1 - reuse identical input frames during Real-ESRGAN super-resolution
# Identical JPEG frames (HoldFix/CutFix copies of the same source frame) only need to be upscaled once.
function Get-ChairFileMd5 {
    param([string]$Path)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $bytes = $md5.ComputeHash($fs)
        return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        if ($fs) { $fs.Dispose() }
        $md5.Dispose()
    }
}
function Prepare-ChairSrDedup {
    param([string]$InDir, [string]$OutDir, [string]$StageDir, [string]$Manifest)
    $files = @(Get-ChildItem -LiteralPath $InDir -Filter *.jpg -File | Sort-Object Name)
    $bySize = @{}
    foreach ($f in $files) {
        $key = [string]$f.Length
        if (-not $bySize.ContainsKey($key)) { $bySize[$key] = New-Object System.Collections.Generic.List[object] }
        $bySize[$key].Add($f)
    }
    $unique = 0; $dup = 0; $already = 0
    $need = New-Object System.Collections.Generic.List[object]
    $dups = New-Object System.Collections.Generic.List[object]
    foreach ($key in @($bySize.Keys)) {
        $sameSize = $bySize[$key]
        $byHash = @{}
        if ($sameSize.Count -eq 1) {
            $byHash['_single'] = $sameSize
        } else {
            foreach ($f in $sameSize) {
                $h = Get-ChairFileMd5 -Path $f.FullName
                if (-not $byHash.ContainsKey($h)) { $byHash[$h] = New-Object System.Collections.Generic.List[object] }
                $byHash[$h].Add($f)
            }
        }
        foreach ($h in @($byHash.Keys)) {
            $g = $byHash[$h]
            $rep = $g[0]
            $unique++
            $outRep = Join-Path $OutDir $rep.Name
            $okOut = $false
            try { $fi = New-Object System.IO.FileInfo($outRep); if ($fi.Exists -and $fi.Length -gt 1024) { $okOut = $true } } catch { }
            if ($okOut) { $already++ } else { $need.Add($rep) }
            for ($i = 1; $i -lt $g.Count; $i++) {
                $dup++
                $dups.Add([pscustomobject]@{ dup = $g[$i].Name; rep = $rep.Name })
            }
        }
    }
    $nothingToDo = ($need.Count -eq 0)
    $useOriginal = ($dup -eq 0 -and $need.Count -eq $unique)
    if (-not $nothingToDo -and -not $useOriginal) {
        if (Test-Path -LiteralPath $StageDir) { Remove-Item -LiteralPath $StageDir -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $StageDir -Force | Out-Null
        foreach ($f in $need) {
            $dst = Join-Path $StageDir $f.Name
            $linked = $false
            try { New-Item -ItemType HardLink -Path $dst -Target $f.FullName -ErrorAction Stop | Out-Null; $linked = $true } catch { $linked = $false }
            if (-not $linked) { try { [System.IO.File]::Copy($f.FullName, $dst, $true); $linked = $true } catch { $linked = $false } }
            if (-not $linked) { throw ('hardlink/copy failed: ' + $f.Name) }
        }
    }
    $man = [ordered]@{ schema = 'chair.sr_dedup.v1'; inDir = $InDir; outDir = $OutDir; stageDir = $StageDir; total = $files.Count; unique = $unique; duplicate = $dup; already = $already; need = $need.Count; useOriginalInput = $useOriginal; nothingToDo = $nothingToDo; dups = $dups.ToArray() }
    $manParent = Split-Path -Parent $Manifest
    if ($manParent -and -not (Test-Path -LiteralPath $manParent)) { New-Item -ItemType Directory -Path $manParent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Manifest, ($man | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    return [pscustomobject]@{ total = $files.Count; unique = $unique; duplicate = $dup; already = $already; need = $need.Count; useOriginalInput = $useOriginal; nothingToDo = $nothingToDo; stageDir = $StageDir; manifest = $Manifest }
}
function Complete-ChairSrDedup {
    param([string]$Manifest)
    if (-not (Test-Path -LiteralPath $Manifest)) { return $null }
    $m = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    $copied = 0; $failed = 0
    foreach ($d in @($m.dups)) {
        if (-not $d) { continue }
        $src = Join-Path $m.outDir ([string]$d.rep)
        $dst = Join-Path $m.outDir ([string]$d.dup)
        $okSrc = $false
        try { $fi = New-Object System.IO.FileInfo($src); if ($fi.Exists -and $fi.Length -gt 1024) { $okSrc = $true } } catch { }
        if ($okSrc) {
            try { [System.IO.File]::Copy($src, $dst, $true); $copied++ } catch { $failed++ }
        } else { $failed++ }
    }
    $present = @(Get-ChildItem -LiteralPath $m.outDir -Filter *.jpg -File -ErrorAction SilentlyContinue).Count
    return [pscustomobject]@{ total = [int]$m.total; unique = [int]$m.unique; duplicate = [int]$m.duplicate; already = [int]$m.already; need = [int]$m.need; copied = $copied; failed = $failed; present = $present }
}
