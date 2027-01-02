#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""chair_shot_grade.py - 按镜头只读调色体检助手（不修改原视频）
检测镜头切点 -> 逐镜头统计亮度分位/高光剪切/对比/饱和/白平衡 -> 只对确认过曝泛白的镜头给出高光肩部压缩 LUT 建议 -> 生成可复核报告与前后对比图。

安全原则：默认只读；不覆盖源文件；正常镜头保持不动；黑白高调风格镜头跳过自动处理；输出 plan JSON/LUT/预览图供人工确认后再用 Resolve 渲染。
仅依赖 numpy 与 ffmpeg/ffprobe。
"""
import argparse, json, os, subprocess, sys
import numpy as np

try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass

LW = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
SCHEMA = 'chair.shot_grade.plan.v1'


def log(msg):
    try:
        sys.stderr.write(str(msg) + '\n'); sys.stderr.flush()
    except Exception:
        pass


def run_capture(cmd, timeout=None):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)


def parse_rate(text):
    try:
        if '/' in str(text):
            a, b = str(text).split('/', 1)
            if float(b) != 0:
                return float(a) / float(b)
        return float(text)
    except Exception:
        return 0.0


def probe_video(video, ffprobe):
    r = run_capture([ffprobe, '-v', 'error', '-show_entries',
                     'format=duration,size:stream=codec_type,codec_name,width,height,r_frame_rate,avg_frame_rate,nb_frames,duration,color_transfer,color_primaries,pix_fmt',
                     '-of', 'json', video])
    j = json.loads((r.stdout or b'{}').decode('utf-8', 'replace') or '{}')
    streams = j.get('streams') or []
    v = next((s for s in streams if s.get('codec_type') == 'video'), None)
    if not v:
        raise RuntimeError('no video stream: ' + video)
    fmt = j.get('format') or {}
    fps = parse_rate(v.get('avg_frame_rate') or v.get('r_frame_rate') or '0')
    if fps <= 0:
        fps = parse_rate(v.get('r_frame_rate') or '0')
    dur = 0.0
    for x in (v.get('duration'), fmt.get('duration')):
        try:
            if x and float(x) > 0:
                dur = float(x); break
        except Exception:
            pass
    nf = 0
    try:
        nf = int(str(v.get('nb_frames') or '0'))
    except Exception:
        nf = 0
    if nf <= 0 and dur > 0 and fps > 0:
        nf = int(round(dur * fps))
    return {
        'width': int(v.get('width') or 0), 'height': int(v.get('height') or 0),
        'fps': round(fps, 6), 'fps_text': v.get('r_frame_rate') or '',
        'nb_frames': nf, 'duration': round(dur, 6),
        'codec': v.get('codec_name') or '', 'pix_fmt': v.get('pix_fmt') or '',
        'color_transfer': str(v.get('color_transfer') or '').lower(),
        'color_primaries': str(v.get('color_primaries') or '').lower(),
        'size': int(fmt.get('size') or 0),
        'has_audio': any(s.get('codec_type') == 'audio' for s in streams),
    }


def decode_samples(video, ffmpeg, start, span, fps, w=160, h=90):
    """Decode sampled RGB frames [N,H,W,3] float32 0..1. Try CUDA hw-buffer (fast), CUDA download, then software."""
    vf = 'fps=%s,scale=%d:%d:flags=area,format=rgb24' % (str(fps), w, h)
    vf_hw = 'fps=%s,scale_cuda=%d:%d,hwdownload,format=nv12,scale=%d:%d:flags=area,format=rgb24' % (str(fps), w, h, w, h)
    attempts = [
        ('cuda_hw', [ffmpeg, '-hide_banner', '-v', 'error', '-hwaccel', 'cuda', '-hwaccel_output_format', 'cuda', '-ss', '%.6f' % start, '-t', '%.6f' % span, '-i', video, '-an', '-vf', vf_hw, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-']),
        ('cuda', [ffmpeg, '-hide_banner', '-v', 'error', '-hwaccel', 'cuda', '-ss', '%.6f' % start, '-t', '%.6f' % span, '-i', video, '-an', '-vf', vf, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-']),
        ('software', [ffmpeg, '-hide_banner', '-v', 'error', '-ss', '%.6f' % start, '-t', '%.6f' % span, '-i', video, '-an', '-vf', vf, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-']),
    ]
    last_err = ''
    for mode, cmd in attempts:
        try:
            p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            data = p.stdout or b''
            n = w * h * 3
            cnt = len(data) // n
            if p.returncode == 0 and cnt >= 2:
                arr = np.frombuffer(data[:cnt * n], dtype=np.uint8).reshape(cnt, h, w, 3).astype(np.float32) / 255.0
                return arr, mode, None
            last_err = (p.stderr or b'').decode('utf-8', 'replace')[-400:]
        except Exception as e:
            last_err = str(e)
    return None, None, last_err or 'decode failed'


def rgb_to_hsv_units(frames):
    '''RGB [N,H,W,3] 0..1 -> OpenCV-like HSV float32 units: H 0..180, S 0..255, V 0..255.'''
    r = frames[..., 0]; g = frames[..., 1]; b = frames[..., 2]
    mx = frames.max(axis=-1); mn = frames.min(axis=-1); df = mx - mn
    v = mx * 255.0
    s = np.where(mx > 1e-6, df / np.maximum(mx, 1e-6) * 255.0, 0.0)
    safe = np.maximum(df, 1e-6)
    h = np.zeros_like(mx)
    m = df > 1e-6
    rm = m & (mx == r); gm = m & (mx == g) & (~rm); bm = m & (mx == b) & (~rm) & (~gm)
    h[rm] = (((g - b) / safe)[rm] % 6.0)
    h[gm] = ((g - b) / safe)[gm] + 2.0
    h[bm] = ((g - b) / safe)[bm] + 4.0
    h = (h * 60.0 / 2.0) % 180.0
    return np.stack([h.astype(np.float32), s.astype(np.float32), v.astype(np.float32)], axis=-1)

def edge_map(frame):
    '''单帧边缘图（0/255），用亮度 Sobel 梯度幅度 + 自适应阈值近似 Canny 边缘差特征。'''
    gray = (frame @ LW) * 255.0
    gy, gx = np.gradient(gray)
    mag = np.sqrt(gx * gx + gy * gy)
    med = float(np.median(mag))
    thr = max(4.0, med * 1.5)
    return (mag > thr).astype(np.float32) * 255.0

def compute_content_metrics(frames, use_edges=False, edge_weight=0.5):
    '''PySceneDetect ContentDetector 思路：HSV 三通道逐像素平均差加权 + 可选边缘差；另保留 RGB MAE 做细化/闪光回弹判定。'''
    n = frames.shape[0]
    hsv = rgb_to_hsv_units(frames)
    dh = np.zeros(n, dtype=np.float32); ds = np.zeros(n, dtype=np.float32); dv = np.zeros(n, dtype=np.float32)
    mae = np.zeros(n, dtype=np.float32); de = np.zeros(n, dtype=np.float32)
    prev_e = edge_map(frames[0]) if use_edges else None
    wsum = 3.0 + (float(edge_weight) if use_edges else 0.0)
    for i in range(1, n):
        h0 = hsv[i - 1]; h1 = hsv[i]
        d = np.abs(h1 - h0)
        # 亮度很低像素的色相/饱和度是噪声（V→0 时 S 会剧烈抖动），只在可见像素上统计色度差
        vis = np.maximum(h1[..., 2], h0[..., 2]) > 18.0
        if bool(vis.any()):
            dh[i] = float(np.minimum(d[..., 0], 180.0 - d[..., 0])[vis].mean())
            ds[i] = float(d[..., 1][vis].mean())
        else:
            dh[i] = 0.0; ds[i] = 0.0
        dv[i] = float(d[..., 2].mean())
        mae[i] = float(np.abs(frames[i] - frames[i - 1]).mean())
        if use_edges:
            ce = edge_map(frames[i])
            de[i] = float(np.abs(ce - prev_e).mean())
            prev_e = ce
    if use_edges:
        score = (dh + ds + dv + float(edge_weight) * de) / max(wsum, 1e-6)
    else:
        score = (dh + ds + dv) / 3.0
    return {'score': score.astype(np.float32), 'mae': mae, 'delta_hue': dh, 'delta_sat': ds, 'delta_lum': dv, 'delta_edges': de}

def _filter_cuts_flash_merge(cuts, metrics, frames, min_len_samples):
    '''FlashFilter 思路：先消除“切出又快速切回原画面”的闪光双切点，再对间隔小于最短镜头的相邻切点做 MERGE（保留强切点）。'''
    cuts = sorted([(int(i), float(sc)) for i, sc in cuts], key=lambda x: x[0])
    mae = metrics['mae']
    n = frames.shape[0]
    changed = True
    while changed and len(cuts) >= 2:
        changed = False
        for k in range(len(cuts) - 1):
            i = cuts[k][0]; j = cuts[k + 1][0]
            if j - i <= max(1, int(min_len_samples)) and 0 < i - 1 and j < n:
                back = float(np.abs(frames[j] - frames[i - 1]).mean())
                strength = max(float(mae[i]), 1e-6)
                if back < 0.5 * strength and float(mae[j]) >= 0.5 * strength * 0.5:
                    del cuts[k:k + 2]; changed = True; break
    if min_len_samples and int(min_len_samples) > 1 and len(cuts) >= 2:
        merged = True
        while merged and len(cuts) >= 2:
            merged = False
            for k in range(len(cuts) - 1):
                if cuts[k + 1][0] - cuts[k][0] < int(min_len_samples):
                    a, b = cuts[k], cuts[k + 1]
                    keep = a if a[1] >= b[1] else b
                    cuts[k:k + 2] = [keep]
                    merged = True; break
    return cuts

def detect_cut_indices(frames, cut_thresh=50.0, rel=2.0, win=2, use_edges=False, edge_weight=0.5, min_score=15.0, min_len_samples=3, flash_merge=True):
    '''自适应镜头切点初筛（参考 PySceneDetect ContentDetector/AdaptiveDetector/FlashFilter）：
    1) HSV 三通道逐像素差加权(+可选边缘) 得到 0..255 级 content score；
    2) 与邻域窗口(不含自身)平均分比较 adaptive_ratio，结合绝对阈值/min_score；
    3) FlashFilter：抑制切出又切回的闪光双切点；对过近切点 MERGE 保留更强切点；
    4) 切点精确帧时刻由 refine_cut_times() 在源帧率窗口内细化。
    返回 (cuts, metrics)；cuts=[(sample_index, score)]。'''
    metrics = compute_content_metrics(frames, use_edges=use_edges, edge_weight=edge_weight)
    scores = metrics['score']
    n = frames.shape[0]
    cuts = []
    for i in range(1, n):
        lo = max(1, i - int(win)); hi = min(n, i + int(win) + 1)
        neigh = np.concatenate([scores[lo:i], scores[i + 1:hi]])
        avg = float(neigh.mean()) if neigh.size > 0 else 0.0
        if avg > 1e-6:
            ratio = float(scores[i] / avg)
        else:
            ratio = 999.0 if float(scores[i]) >= float(min_score) else 0.0
        if float(scores[i]) >= float(min_score) and (ratio >= float(rel) or float(scores[i]) >= float(cut_thresh)):
            cuts.append((i, float(scores[i])))
    if flash_merge:
        cuts = _filter_cuts_flash_merge(cuts, metrics, frames, int(min_len_samples))
    return cuts, metrics

def refine_cut_times(video, ffmpeg, fps_src, start, afps, n_samples, cut_indices, win_margin=0.08):
    '''把 4fps 初筛得到的切点区间用源帧率（上限 120fps）在局部窗口内重新解码定位到具体帧时刻。
    返回 {sample_index: refined_time}，失败时保留 None。'''
    out = {}
    fps_ref = min(max(float(fps_src or 0.0), 8.0), 120.0)
    for b in cut_indices:
        if b <= 0 or b >= n_samples: continue
        t_lo = start + (b - 1) / afps
        t_hi = start + b / afps
        w0 = max(0.0, t_lo - win_margin)
        wlen = max(0.05, (t_hi - t_lo) + 2 * win_margin)
        wf, wmode, werr = decode_samples(video, ffmpeg, w0, wlen, fps_ref, 160, 90)
        if wf is None or wf.shape[0] < 2:
            out[b] = None; continue
        wd = np.zeros(wf.shape[0], dtype=np.float32)
        for j in range(1, wf.shape[0]):
            wd[j] = float(np.mean(np.abs(wf[j] - wf[j - 1])))
        j = int(np.argmax(wd[1:])) + 1
        # 只在窗口中部附近接受（避免把窗口边缘的运动误当切点）
        if wd[j] < 0.05:
            out[b] = None; continue
        cut_t = w0 + j / fps_ref
        if cut_t < t_lo - win_margin - 1.0 / fps_ref or cut_t > t_hi + win_margin + 1.0 / fps_ref:
            out[b] = None; continue
        mid = 0.5 * (t_lo + t_hi)
        if abs(cut_t - mid) > 0.5 * (t_hi - t_lo) + win_margin + 0.05:
            cut_t = mid
        out[b] = float(cut_t)
    return out


def build_shots(n, fps, cuts, start, end, min_shot_sec, max_shots):
    # boundaries: list of (sample_index, score)
    b = [(0, 0.0)] + [(int(i), float(sc)) for i, sc in cuts] + [(n, 0.0)]
    segs = []
    for j in range(len(b) - 1):
        segs.append({'a': b[j][0], 'c': b[j + 1][0], 'score': b[j][1]})
    min_n = max(1, int(round(min_shot_sec * fps)))
    # merge tiny segments with next (or prev if last)
    changed = True
    while changed and len(segs) > 1:
        changed = False
        for k, s in enumerate(segs):
            if (s['c'] - s['a']) < min_n:
                if k < len(segs) - 1:
                    segs[k]['c'] = segs[k + 1]['c']
                    del segs[k + 1]
                else:
                    segs[k - 1]['c'] = segs[k]['c']
                    del segs[k]
                changed = True
                break
    # cap shot count by keeping strongest cut scores
    if max_shots and len(segs) > max_shots:
        while len(segs) > max_shots:
            # remove boundary with smallest score (segments[k].score for k>=1)
            w = min(range(1, len(segs)), key=lambda k: segs[k]['score'])
            segs[w - 1]['c'] = segs[w]['c']
            del segs[w]
    out = []
    for s in segs:
        t0 = start + s['a'] / fps
        t1 = start + s['c'] / fps
        if t1 > end:
            t1 = end
        if t1 - t0 <= 0:
            continue
        out.append({'a': int(s['a']), 'c': int(s['c']), 'start': float(t0), 'end': float(t1), 'cut_score': float(s.get('score', 0.0))})
    return out


def shot_metrics(frames):
    # frames [N,H,W,3] float 0..1
    ys = frames @ LW
    N = frames.shape[0]
    flat = ys.reshape(N, -1)
    ps = np.percentile(flat, [1, 5, 50, 95, 99], axis=1)  # [5,N]
    p1, p5, p50, p95, p99 = [round(float(v), 4) for v in ps.mean(axis=1)]
    ymean = round(float(flat.mean()), 4)
    ystd = round(float(flat.std()), 4)  # spatial+luma overall spread
    clip_hi = round(float((flat >= 0.98).mean()), 5)
    clip_lo = round(float((flat <= 0.02).mean()), 5)
    mx = frames.max(axis=-1); mn = frames.min(axis=-1)
    sat_map = (mx - mn) / np.maximum(mx, 1e-4)
    sat = round(float(sat_map.mean()), 4)
    # near-neutral midtone tint
    sel = (sat_map < 0.12) & (ys > 0.12) & (ys < 0.92)
    c = frames.shape[-1]
    if int(sel.sum()) > 50:
        neut = [float(frames[..., k][sel].mean()) for k in range(c)]
    else:
        neut = None
    if neut is not None:
        tint_dev = round(max(neut) - min(neut), 4)
        # suggested WB gains toward neutral gray (blend 0.5, clamp 0.92..1.08)
        gm = sum(neut) / 3.0
        wb_gains = [round(float(np.clip(1 + (gm / max(v, 1e-4) - 1) * 0.5, 0.92, 1.08)), 4) for v in neut]
    else:
        tint_dev = 0.0; wb_gains = [1.0, 1.0, 1.0]
    return {
        'p1': p1, 'p5': p5, 'p50': p50, 'p95': p95, 'p99': p99,
        'luma_mean': ymean, 'luma_std': ystd, 'span': round(p99 - p1, 4),
        'clip_hi': clip_hi, 'clip_lo': clip_lo, 'sat': sat,
        'tint_dev': tint_dev, 'wb_gains_suggest': wb_gains,
    }


def decide_shot(m, hdr):
    """Return (action, grade, review, reason).
    action: keep | grade_lut | review
    """
    if hdr:
        return 'review', None, [{'type': 'hdr', 'message': 'HDR 源（PQ/HLG）：请在 Resolve 中按 HDR 流程审片，本工具不自动给 LUT'}], 'hdr_source_skip_auto'
    sat = m['sat']; td = m['tint_dev']
    stylized_bw = (sat < 0.035 and td < 0.025)
    if stylized_bw:
        reason = 'stylized_bw_skip_auto'
        if m['clip_hi'] >= 0.25:
            reason += ';high_key_bw_kept'
        return 'keep', None, [], reason
    high_candidate = ((m['clip_hi'] >= 0.08 and m['p95'] >= 0.86 and m['p50'] >= 0.35) or m['clip_hi'] >= 0.25)
    if high_candidate:
        severe = (m['clip_hi'] >= 0.30 or m['p50'] >= 0.70)
        if severe:
            knee, ceil, satg = 0.58, 0.88, 1.07
        else:
            knee, ceil, satg = 0.66, 0.91, 1.05
        return 'grade_lut', {'type': 'highlight_rolloff', 'knee': knee, 'ceil': ceil, 'sat': satg}, [], 'highlight_overload'
    reviews = []
    # low-contrast / hazy mid shot (review only, no auto grade)
    if m['span'] < 0.55 and m['luma_std'] < 0.17 and m['clip_hi'] < 0.05 and 0.10 < m['p50'] < 0.75:
        reviews.append({'type': 'low_contrast_haze', 'message': '画面偏灰/反差偏软，建议人工看是否加轻对比（未自动应用）'})
    # color cast suggestion
    if td >= 0.045 and sat >= 0.08:
        reviews.append({'type': 'color_cast', 'message': '近中性像素有偏色；可试白平衡增益（未自动应用）', 'wb_gains': m['wb_gains_suggest']})
    if reviews:
        return 'review', None, reviews, ';'.join(r['type'] for r in reviews)
    return 'keep', None, [], 'ok'


def shoulder_curve(x, knee, ceil):
    t = np.clip((x - knee) / (1.0 - knee), 0.0, 1.0)
    sm = t * t * (3.0 - 2.0 * t)
    return x - (1.0 - ceil) * sm


def apply_grade(rgb, g):
    """rgb float [0..1]; g={'knee','ceil','sat'}."""
    x = np.clip(rgb, 0.0, 1.0).astype(np.float64)
    y = shoulder_curve(x, float(g['knee']), float(g['ceil']))
    l = y @ np.array([0.2126, 0.7152, 0.0722], dtype=np.float64)
    y = l[..., None] + float(g['sat']) * (y - l[..., None])
    return np.clip(y, 0.0, 1.0)


def write_cube(path, knee, ceil, sat, n=33):
    axis = np.linspace(0.0, 1.0, n)
    with open(path, 'w', encoding='ascii', newline='\n') as f:
        f.write('TITLE "Chair highlight rolloff k%.2f c%.2f s%.2f"\n' % (knee, ceil, sat))
        f.write('LUT_3D_SIZE %d\n' % n)
        f.write('DOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n')
        for b in axis:
            for g in axis:
                for r in axis:
                    x = np.array([r, g, b], dtype=np.float64)
                    t = np.clip((x - knee) / (1.0 - knee), 0.0, 1.0)
                    sm = t * t * (3.0 - 2.0 * t)
                    y = x - (1.0 - ceil) * sm
                    l = float(y @ np.array([0.2126, 0.7152, 0.0722]))
                    y = l + sat * (y - l)
                    y = np.clip(y, 0.0, 1.0)
                    f.write('%.6f %.6f %.6f\n' % (y[0], y[1], y[2]))


def grab_preview(video, ffmpeg, t, w=320, h=180):
    vf = 'scale=%d:%d:force_original_aspect_ratio=decrease,pad=%d:%d:(ow-iw)/2:(oh-ih)/2,format=rgb24' % (w, h, w, h)
    for hw in (['-hwaccel', 'cuda'], []):
        cmd = [ffmpeg, '-hide_banner', '-v', 'error'] + hw + ['-ss', '%.3f' % t, '-i', video, '-frames:v', '1', '-an', '-vf', vf, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-']
        try:
            p = run_capture(cmd)
            data = p.stdout or b''
            if p.returncode == 0 and len(data) >= w * h * 3:
                return np.frombuffer(data[:w * h * 3], dtype=np.uint8).reshape(h, w, 3).astype(np.float32) / 255.0
        except Exception:
            pass
    return None


def write_ppm(path, arr_u8):
    h, w, _ = arr_u8.shape
    with open(path, 'wb') as f:
        f.write(('P6\n%d %d\n255\n' % (w, h)).encode('ascii'))
        f.write(arr_u8.tobytes())


def run_pyscenedetect_crosscheck(video, start, end, threshold=27.0, min_scene_len=15, python_exe=None, content_only=False):
    '''可选复核：调用外部 PySceneDetect（若解释器已安装 scenedetect）检测全片镜头边界，过滤到当前分析范围内与 Chair 切点比对。失败不阻断主流程。'''
    exe = python_exe or sys.executable
    code = ("import sys, json; sys.stdout.reconfigure(encoding='utf-8'); \n"
            "from scenedetect import open_video, SceneManager\n"
            "try:\n from scenedetect.detectors import AdaptiveDetector\nexcept Exception:\n AdaptiveDetector=None\n"
            "from scenedetect.detectors import ContentDetector\n"
            "v=open_video(sys.argv[1]); sm=SceneManager(); thr=float(sys.argv[2]); msl=int(sys.argv[3]); use_content=sys.argv[4]=='1'\n"
            "det=ContentDetector(threshold=thr, min_scene_len=msl) if (use_content or AdaptiveDetector is None) else AdaptiveDetector(adaptive_threshold=float(sys.argv[5]), min_scene_len=msl, min_content_val=float(sys.argv[6]))\n"
            "sm.add_detector(det); sm.detect_scenes(video=v, show_progress=False); sl=sm.get_scene_list(start_in_scene=False); print(json.dumps({'cuts':[float(x[0].get_seconds()) for x in sl[1:]],'method':det.__class__.__name__}))")
    cmd = [exe, '-c', code, video, str(threshold), str(min_scene_len), '1' if content_only else '0', '3.0', '15.0']
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=600)
        if r.returncode != 0:
            err = (r.stderr or b'').decode('utf-8', 'replace').strip().splitlines()[-1:] or ['rc=%s' % r.returncode]
            return {'method': 'pyscenedetect', 'available': False, 'error': '; '.join(err)[:300]}
        j = json.loads((r.stdout or b'{}').decode('utf-8', 'replace') or '{}')
        cuts = [round(float(t), 4) for t in (j.get('cuts') or []) if start - 0.25 <= float(t) <= end + 0.25]
        return {'method': 'pyscenedetect', 'available': True, 'detector': j.get('method'), 'cuts': cuts}
    except Exception as e:
        return {'method': 'pyscenedetect', 'available': False, 'error': str(e)[:300]}

def compare_cut_sets(chair_times, other_times, tol=0.5):
    chair = sorted(float(t) for t in chair_times); other = sorted(float(t) for t in other_times)
    used = set(); matched_chair = []; chair_only = []; other_only = []
    for t in chair:
        cand = [(abs(t - u), j) for j, u in enumerate(other) if j not in used and abs(t - u) <= tol]
        if cand:
            cand.sort(); used.add(cand[0][1]); matched_chair.append(round(t, 4))
        else:
            chair_only.append(round(t, 4))
    for j, u in enumerate(other):
        if j not in used: other_only.append(round(u, 4))
    return {'matched': len(matched_chair), 'chair_only': chair_only, 'other_only': other_only, 'tolerance_sec': tol}

def main():
    ap = argparse.ArgumentParser(description='Chair shot-aware grading assistant (read-only)')
    ap.add_argument('--video', required=True)
    ap.add_argument('--ffmpeg', required=True)
    ap.add_argument('--ffprobe', required=True)
    ap.add_argument('--out-dir', required=True)
    ap.add_argument('--start', type=float, default=0.0, help='analysis start seconds')
    ap.add_argument('--duration', type=float, default=0.0, help='analysis duration seconds (0=to end)')
    ap.add_argument('--analyze-fps', type=float, default=4.0)
    ap.add_argument('--cut-thresh', type=float, default=50.0, help='strong absolute content score threshold (0..255 HSV-weighted mean diff fallback)')
    ap.add_argument('--cut-rel', type=float, default=2.0, help='adaptive ratio threshold vs local neighbor average score')
    ap.add_argument('--min-cut-score', type=float, default=15.0, help='minimum content score for a candidate cut')
    ap.add_argument('--adaptive-window', type=int, default=2, help='neighbor window size (samples each side, excluding self)')
    ap.add_argument('--detect-edges', action='store_true', help='add edge-difference feature (Sobel edge map) to content score')
    ap.add_argument('--edge-weight', type=float, default=0.5, help='edge component weight when --detect-edges is enabled')
    ap.add_argument('--no-flash-merge', action='store_true', help='disable FlashFilter-style flash suppression and close-cut merge')
    ap.add_argument('--min-shot-sec', type=float, default=0.75)
    ap.add_argument('--samples', type=int, default=4)
    ap.add_argument('--max-shots', type=int, default=80)
    ap.add_argument('--no-preview', action='store_true')
    ap.add_argument('--no-cut-refine', action='store_true')
    ap.add_argument('--cut-refine-fps', type=float, default=0.0, help='refinement fps cap (0=auto min(src,120))')
    ap.add_argument('--cross-check', choices=['none', 'pyscenedetect'], default='none', help='optional external PySceneDetect cross-check (unavailable is non-fatal)')
    ap.add_argument('--pyscenedetect-python', default='', help='python executable with scenedetect installed (default current interpreter)')
    ap.add_argument('--pyscenedetect-content', action='store_true', help='use PySceneDetect ContentDetector instead of AdaptiveDetector for cross-check')
    args = ap.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    luts_dir = os.path.join(args.out_dir, 'luts'); os.makedirs(luts_dir, exist_ok=True)
    prev_dir = os.path.join(args.out_dir, 'previews'); os.makedirs(prev_dir, exist_ok=True)

    info = probe_video(args.video, args.ffprobe)
    fps = info['fps']; vid_dur = info['duration'] or 0.0
    start = max(0.0, float(args.start))
    if vid_dur > 0 and start >= vid_dur:
        raise RuntimeError('start beyond video duration')
    span = (vid_dur - start) if vid_dur > 0 else (float(args.duration) or 0.0)
    if args.duration and args.duration > 0:
        span = min(span, float(args.duration)) if vid_dur > 0 else float(args.duration)
    if span <= 0:
        raise RuntimeError('invalid analysis span')
    afps = max(0.5, min(15.0, float(args.analyze_fps)))
    hdr = info['color_transfer'] in ('smpte2084', 'arib-std-b67', 'smpte428')
    log('[shot_grade] decoding %s (%.2fs..%.2fs), fps=%s, %dx%d' % (args.video, start, start + span, afps, info['width'], info['height']))
    frames, mode, err = decode_samples(args.video, args.ffmpeg, start, span, afps, 160, 90)
    if frames is None:
        raise RuntimeError('无法解码分析帧: ' + str(err))
    n = frames.shape[0]
    end = start + n / afps
    cuts, cut_metrics = detect_cut_indices(frames, float(args.cut_thresh), float(args.cut_rel), win=int(args.adaptive_window),
                                            use_edges=bool(args.detect_edges), edge_weight=float(args.edge_weight),
                                            min_score=float(args.min_cut_score), min_len_samples=max(2, int(round(args.min_shot_sec * afps))),
                                            flash_merge=(not bool(args.no_flash_merge)))
    shots = build_shots(n, afps, cuts, start, end, float(args.min_shot_sec), int(args.max_shots))
    refined = {}
    if not args.no_cut_refine and len(shots) > 1:
        cut_bi = sorted(set(int(s_['c']) for s_ in shots[:-1] if 0 < int(s_['c']) < n))
        if len(cut_bi) <= 160:
            fps_cap = args.cut_refine_fps if args.cut_refine_fps and args.cut_refine_fps > 0 else (fps if fps > 0 else 30.0)
            refined = refine_cut_times(args.video, args.ffmpeg, min(fps_cap, fps if fps > 0 else fps_cap), start, afps, n, cut_bi)
            okn = sum(1 for v in refined.values() if v is not None)
            log('[shot_grade] cut refinement: %d/%d boundaries refined at up to %.2ffps' % (okn, len(cut_bi), min(fps_cap, fps if fps > 0 else fps_cap)))
            # apply refined times to shot boundaries (start of next shot / end of prev shot)
            for k in range(len(shots) - 1):
                b = int(shots[k]['c'])
                rt = refined.get(b)
                if rt is not None:
                    prev_start = shots[k]['start']; next_end = shots[k + 1]['end']
                    # keep within neighbors & min shot length approximately
                    lo = prev_start + 0.05; hi = next_end - 0.05
                    if hi > lo:
                        rt2 = max(lo, min(hi, rt))
                        shots[k]['end'] = float(rt2); shots[k + 1]['start'] = float(rt2)
    log('[shot_grade] frames=%d analyzed=%.2fs..%.2fs cuts=%d shots=%d decode=%s detector=%s(hsv%s, thresh=%.1f, rel=%.2f, min=%.1f, win=%d, flash_merge=%s)' % (
        n, start, end, len(cuts), len(shots), mode, 'content', '+edges' if args.detect_edges else '', float(args.cut_thresh), float(args.cut_rel), float(args.min_cut_score), int(args.adaptive_window), not bool(args.no_flash_merge)))
    # optional external detector cross-check (non-fatal)
    cross_check = None
    if args.cross_check == 'pyscenedetect':
        msl = max(2, int(round(float(args.min_shot_sec) * (fps if fps > 0 else 30.0))))
        cc = run_pyscenedetect_crosscheck(args.video, start, end, threshold=float(args.cut_thresh), min_scene_len=msl, python_exe=(args.pyscenedetect_python or None), content_only=bool(args.pyscenedetect_content))
        cross_check = cc
        if cc.get('available'):
            chair_times = [shots[k]['start'] for k in range(1, len(shots))] if len(shots) > 0 else []
            cc.update(compare_cut_sets(chair_times, cc.get('cuts') or []))
            log('[shot_grade] cross-check %s: ref=%d cuts matched=%d chair_only=%d ref_only=%d' % (cc.get('detector') or 'pyscenedetect', len(cc.get('cuts') or []), cc.get('matched', 0), len(cc.get('chair_only') or []), len(cc.get('other_only') or [])))
        else:
            log('[shot_grade] cross-check skipped (pyscenedetect unavailable): %s' % cc.get('error'))
    # write per-sample component metrics archive
    cut_archive = os.path.join(args.out_dir, 'cut_detection.json')
    cut_rows = []
    cut_set = set(int(i) for i, _ in cuts)
    for i in range(n):
        cut_rows.append({'i': i, 't': round(start + i / afps, 5), 'cut': i in cut_set,
                         'score': round(float(cut_metrics['score'][i]), 4), 'mae': round(float(cut_metrics['mae'][i]), 5),
                         'delta_hue': round(float(cut_metrics['delta_hue'][i]), 4), 'delta_sat': round(float(cut_metrics['delta_sat'][i]), 4),
                         'delta_lum': round(float(cut_metrics['delta_lum'][i]), 4), 'delta_edges': round(float(cut_metrics['delta_edges'][i]), 4)})
    with open(cut_archive, 'w', encoding='utf-8', newline='\n') as f:
        json.dump({'schema': 'chair.cut_detection.v1', 'video': os.path.abspath(args.video), 'analyze_fps': afps, 'start': start, 'end': round(end, 4),
                   'params': {'cut_thresh': float(args.cut_thresh), 'cut_rel': float(args.cut_rel), 'min_cut_score': float(args.min_cut_score), 'adaptive_window': int(args.adaptive_window), 'detect_edges': bool(args.detect_edges), 'edge_weight': float(args.edge_weight), 'min_shot_sec': float(args.min_shot_sec), 'flash_merge': not bool(args.no_flash_merge)},
                   'cuts': [{'sample': int(i), 't': round(start + i / afps, 4), 'score': round(float(sc), 4)} for i, sc in cuts],
                   'cross_check': cross_check, 'samples': cut_rows}, f, ensure_ascii=False)

    fps_src = fps if fps > 0 else 30.0
    total_frames = info['nb_frames'] or int(round(vid_dur * fps_src))
    lut_cache = {}
    out_shots = []
    counts = {'keep': 0, 'grade_lut': 0, 'review': 0}
    auto_previews = []
    for idx, sh in enumerate(shots):
        a = max(0, min(n - 1, sh['a'])); c = max(a + 1, min(n, sh['c']))
        if c <= a:
            continue
        # choose evenly spaced sample indices inside [a, c)
        k = min(max(1, args.samples), c - a)
        if c - a <= k:
            sel = list(range(a, c))
        else:
            sel = [int(round(a + (j + 0.5) * (c - a) / k - 0.5)) for j in range(k)]
            sel = [min(c - 1, max(a, s)) for s in sel]
        m = shot_metrics(frames[sel])
        action, grade, review, reason = decide_shot(m, hdr)
        counts[action] = counts.get(action, 0) + 1
        srec = {
            'index': idx,
            'start': round(sh['start'], 4), 'end': round(sh['end'], 4), 'duration': round(sh['end'] - sh['start'], 4),
            'start_frame': int(round(sh['start'] * fps_src)), 'end_frame': int(min(total_frames, round(sh['end'] * fps_src))) if total_frames else int(round(sh['end'] * fps_src)),
            'cut_score': round(float(sh.get('cut_score', 0.0)), 4),
            'metrics': m, 'action': action, 'grade': None, 'review': review, 'reason': reason,
        }
        if action == 'grade_lut' and grade:
            key = (grade['knee'], grade['ceil'], grade['sat'])
            fname = 'rolloff_k%02d_c%02d_s%03d.cube' % (int(round(grade['knee'] * 100)), int(round(grade['ceil'] * 100)), int(round(grade['sat'] * 100)))
            if key not in lut_cache:
                fp = os.path.join(luts_dir, fname)
                write_cube(fp, grade['knee'], grade['ceil'], grade['sat'], 33)
                lut_cache[key] = {'file': fp, 'name': fname}
            grade2 = dict(grade); grade2.update(lut_cache[key])
            srec['grade'] = grade2
            if not args.no_preview and len(auto_previews) < 10:
                mid_t = min(sh['end'] - 0.05, sh['start'] + (sh['end'] - sh['start']) * 0.5)
                if mid_t <= sh['start']:
                    mid_t = sh['start']
                before = grab_preview(args.video, args.ffmpeg, mid_t, 320, 180)
                if before is not None:
                    after = apply_grade(before.astype(np.float64), grade2).astype(np.float32)
                    gap = np.ones((180, 8, 3), dtype=np.float32) * 0.08
                    row = np.concatenate([before, gap, after], axis=1)
                    png_ppm = os.path.join(prev_dir, 'shot_%03d.ppm' % idx)
                    jpg = os.path.join(prev_dir, 'shot_%03d_%07.2fs_to_%07.2fs.jpg' % (idx, sh['start'], sh['end']))
                    write_ppm(png_ppm, (np.clip(row, 0, 1) * 255 + 0.5).astype(np.uint8))
                    r = run_capture([args.ffmpeg, '-y', '-v', 'error', '-i', png_ppm, '-q:v', '3', jpg])
                    try: os.remove(png_ppm)
                    except Exception: pass
                    if r.returncode == 0 and os.path.exists(jpg):
                        auto_previews.append({'shot': idx, 'preview': jpg, 'time': round(mid_t, 3)})
        out_shots.append(srec)

    # overall sheet: stack auto previews (640x180 -> scale? already 648x180) vertically using PPM then convert
    sheet = None
    if auto_previews:
        rows = []
        for ap_ in auto_previews:
            # read jpg via ffmpeg raw rgb24 648x180
            p = run_capture([args.ffmpeg, '-hide_banner', '-v', 'error', '-i', ap_['preview'], '-vf', 'scale=648:180', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'])
            if p.returncode == 0 and len(p.stdout) >= 648 * 180 * 3:
                rows.append(np.frombuffer(p.stdout[:648 * 180 * 3], dtype=np.uint8).reshape(180, 648, 3))
        if rows:
            sep = np.full((6, 648, 3), 24, dtype=np.uint8)
            stacked = np.concatenate([np.concatenate([r, sep], axis=0) for r in rows], axis=0)
            sheet_ppm = os.path.join(args.out_dir, 'grade_sheet.ppm')
            sheet_jpg = os.path.join(args.out_dir, 'grade_sheet.jpg')
            write_ppm(sheet_ppm, stacked)
            run_capture([args.ffmpeg, '-y', '-v', 'error', '-i', sheet_ppm, '-q:v', '3', sheet_jpg])
            try: os.remove(sheet_ppm)
            except Exception: pass
            if os.path.exists(sheet_jpg):
                sheet = sheet_jpg

    # report markdown
    rpt = os.path.join(args.out_dir, 'grade_report.md')
    lines = []
    lines.append('# Chair 按镜头调色体检报告')
    lines.append('')
    lines.append('- 源视频：`%s`' % args.video)
    lines.append('- 规格：%sx%s @ %s fps，%s 帧，时长 %.3fs，%s，pix_fmt=%s' % (info['width'], info['height'], round(info['fps'], 4), info['nb_frames'], info['duration'], info['codec'], info['pix_fmt']))
    lines.append('- 分析范围：%.2fs – %.2fs（%.2f fps 抽样，解码=%s，Content 分数阈值=%.1f/0..255，自适应比值=%.2f，最小分=%.1f，邻域=%d，最短镜头=%.2fs；HSV 加权%s+FlashFilter 闪光抑制/近切点合并，切点按源帧率局部细化）' % (start, end, afps, mode, args.cut_thresh, args.cut_rel, args.min_cut_score, args.adaptive_window, args.min_shot_sec, '+边缘' if args.detect_edges else ''))
    lines.append('- 镜头统计：共 %d 个；自动建议高光压缩 %d 个；需人工复核 %d 个；保持不动 %d 个' % (len(out_shots), counts.get('grade_lut', 0), counts.get('review', 0), counts.get('keep', 0)))
    lines.append('- 说明：本工具只读，未修改源视频；自动建议仅针对高光严重剪切/泛白的镜头，先看 `grade_sheet.jpg` 预览，确认后用 Resolve 按镜头套 LUT。')
    lines.append('')
    lines.append('## 镜头明细')
    lines.append('')
    lines.append('| # | 起止 (s) | 时长 | Y p50 | Y p95 | clipHi | sat | 动作 | 说明 / 建议 |')
    lines.append('|---:|---|---:|---:|---:|---:|---:|---|---|')
    for s in out_shots:
        m = s['metrics']
        dec = s['action']
        if s['grade']:
            dec += ' (%s; knee=%.2f ceil=%.2f sat=%.2f)' % (s['grade']['name'], s['grade']['knee'], s['grade']['ceil'], s['grade']['sat'])
        if s['review']:
            dec += ' : ' + '; '.join(x['message'] for x in s['review'])
        if s['action'] == 'grade_lut' and s['grade']:
            dec += ' → %s' % s['grade']['file']
        lines.append('| %d | %.2f–%.2f | %.2fs | %.3f | %.3f | %.1f%% | %.2f | %s | %s |' % (
            s['index'], s['start'], s['end'], s['duration'], m['p50'], m['p95'], m['clip_hi'] * 100.0, m['sat'], dec, s['reason']))
    lines.append('')
    if auto_previews:
        lines.append('## 自动建议镜头预览（每行左=原图 右=肩部压缩后；顺序与下表一致）')
        lines.append('')
        for j, ap_ in enumerate(auto_previews):
            s = out_shots[ap_['shot']]
            lines.append('- 第 %d 行：镜头 #%d %.2fs–%.2fs（抽帧 %.2fs） %s' % (j + 1, ap_['shot'], s['start'], s['end'], ap_['time'], s['grade']['file'] if s['grade'] else ''))
        lines.append('')
        if sheet:
            lines.append('汇总预览图：`%s`' % sheet)
            lines.append('')
    if cross_check is not None:
        lines.append('## 外部检测器复核（PySceneDetect）')
        lines.append('')
        if cross_check.get('available'):
            lines.append('- 检测器=%s，复核切点=%d，与 Chair 匹配=%d（±%.2fs），Chair 独有=%s，外部独有=%s' % (cross_check.get('detector') or 'pyscenedetect', len(cross_check.get('cuts') or []), cross_check.get('matched', 0), cross_check.get('tolerance_sec', 0.5), cross_check.get('chair_only'), cross_check.get('other_only')))
        else:
            lines.append('- 未安装/无法运行 scenedetect（不影响 Chair 主检测）：%s' % cross_check.get('error'))
        lines.append('')
    lines.append('## 人工复核建议')
    lines.append('')
    revs = [s for s in out_shots if s['review']]
    if not revs:
        lines.append('无。')
    else:
        for s in revs:
            lines.append('- 镜头 #%d %.2fs–%.2fs：%s' % (s['index'], s['start'], s['end'], '; '.join(x['message'] for x in s['review'])))
    lines.append('')
    with open(rpt, 'w', encoding='utf-8', newline='\n') as f:
        f.write('\n'.join(lines) + '\n')

    result = {
        'schema': SCHEMA, 'video': os.path.abspath(args.video), 'info': info,
        'params': {'start': start, 'analyzed_end': round(end, 4), 'analyze_fps': afps, 'cut_thresh': args.cut_thresh, 'cut_rel': args.cut_rel, 'min_cut_score': args.min_cut_score, 'adaptive_window': args.adaptive_window, 'detect_edges': bool(args.detect_edges), 'edge_weight': args.edge_weight, 'flash_merge': not bool(args.no_flash_merge),
                   'cut_rel': args.cut_rel, 'min_shot_sec': args.min_shot_sec, 'samples': args.samples, 'max_shots': args.max_shots, 'decode': mode},
        'summary': {'shots': len(out_shots), 'auto_lut': counts.get('grade_lut', 0), 'review': counts.get('review', 0), 'keep': counts.get('keep', 0),
                    'luts': sorted(set(v['file'] for v in lut_cache.values())), 'cut_detection_file': cut_archive, 'cuts': len(cuts)},
        'report': rpt, 'sheet': sheet, 'previews': auto_previews, 'cut_detection': cut_archive, 'cross_check': cross_check, 'shots': out_shots,
    }
    jpath = os.path.join(args.out_dir, 'grade_plan.json')
    with open(jpath, 'w', encoding='utf-8', newline='\n') as f:
        json.dump(result, f, ensure_ascii=False, indent=1)
    print(json.dumps(result, ensure_ascii=False, indent=1))


if __name__ == '__main__':
    try:
        main()
    except Exception as e:
        try:
            sys.stderr.write('[shot_grade] ERROR: %s\n' % e); sys.stderr.flush()
        except Exception:
            pass
        sys.exit(1)
