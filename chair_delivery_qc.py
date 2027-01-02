#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""chair_delivery_qc.py - 源素材基线档案 + 成片对照双检（只读）
只依赖 numpy 与 ffmpeg/ffprobe。省略 --final 时生成源基线档案；提供 --final 时逐项对比硬规格、
音画时长、对齐抽样的画面亮度/高光剪切/饱和/对比/清晰度/内容相关性与音频响度真峰。
"""
import argparse, json, math, os, subprocess, sys, time, tempfile
import numpy as np
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass
LW = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
TOOL_VERSION = '1.0.0'
SCHEMA_PROFILE = 'chair.source_profile.v1'
SCHEMA_COMPARE = 'chair.delivery_qc.v1'
GW, GH = 240, 135

def log(msg):
    try:
        sys.stderr.write(str(msg) + '\n'); sys.stderr.flush()
    except Exception:
        pass

def run_capture(cmd, timeout=120):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)

def parse_rate(text):
    try:
        t = str(text or '0')
        if '/' in t:
            a, b = t.split('/', 1)
            return float(a) / float(b) if float(b) != 0 else 0.0
        return float(t)
    except Exception:
        return 0.0

def parse_ratio(text, default=1.0):
    try:
        t = str(text or '')
        if ':' in t:
            a, b = t.split(':', 1)
            if float(b) != 0: return float(a) / float(b)
        elif '/' in t:
            a, b = t.split('/', 1)
            if float(b) != 0: return float(a) / float(b)
        return float(t) if t else default
    except Exception:
        return default

def as_float(x, default=0.0):
    try:
        v = float(x)
        return v if math.isfinite(v) else default
    except Exception:
        return default

def probe(path, ffprobe):
    r = run_capture([ffprobe, '-v', 'error', '-show_format', '-show_streams', '-of', 'json', path], timeout=40)
    try:
        j = json.loads((r.stdout or b'{}').decode('utf-8', 'replace') or '{}')
    except Exception as e:
        raise RuntimeError('ffprobe output parse failed: %s' % e)
    fmt = j.get('format') or {}
    streams = j.get('streams') or []
    vids = [s for s in streams if s.get('codec_type') == 'video' and not (s.get('disposition') or {}).get('attached_pic')]
    auds = [s for s in streams if s.get('codec_type') == 'audio']
    if not vids:
        raise RuntimeError('no video stream: ' + path)
    v = vids[0]
    fps = parse_rate(v.get('avg_frame_rate') or v.get('r_frame_rate') or '0')
    if fps <= 0: fps = parse_rate(v.get('r_frame_rate') or '0')
    fdur = as_float(fmt.get('duration'), 0.0)
    vdur = as_float(v.get('duration'), 0.0)
    if vdur <= 0: vdur = fdur
    if fdur <= 0: fdur = vdur
    nf = int(as_float(v.get('nb_frames'), 0))
    if nf <= 0 and vdur > 0 and fps > 0:
        nf = int(round(vdur * fps))
    sar = parse_ratio(v.get('sample_aspect_ratio'), 1.0)
    w = int(as_float(v.get('width'), 0)); h = int(as_float(v.get('height'), 0))
    rot = 0
    for sd in (v.get('side_data_list') or []):
        if 'rotation' in sd:
            rot = int(as_float(sd.get('rotation'), 0))
    try: rot = int(as_float((v.get('tags') or {}).get('rotate'), rot))
    except Exception: pass
    dar = (w * sar / h) if h else 0.0
    audio = []
    for a in auds:
        audio.append({
            'index': a.get('index'), 'codec': a.get('codec_name') or '',
            'sample_rate': int(as_float(a.get('sample_rate'), 0)),
            'channels': int(as_float(a.get('channels'), 0)),
            'channel_layout': a.get('channel_layout') or '',
            'bit_rate': int(as_float(a.get('bit_rate'), 0)),
            'duration': round(as_float(a.get('duration'), 0.0), 6),
            'start_time': round(as_float(a.get('start_time'), 0.0), 6),
        })
    return {
        'path': path, 'size': int(as_float(fmt.get('size'), 0)),
        'container_duration': round(fdur, 6),
        'duration': round(vdur, 6),
        'start_time': round(as_float(v.get('start_time'), 0.0), 6),
        'fps': round(fps, 6), 'fps_text': v.get('avg_frame_rate') or v.get('r_frame_rate') or '',
        'nb_frames': nf, 'width': w, 'height': h,
        'sar': round(sar, 6), 'dar': round(dar, 6), 'rotation': rot,
        'codec': v.get('codec_name') or '', 'profile': v.get('profile') or '',
        'pix_fmt': v.get('pix_fmt') or '', 'bit_rate': int(as_float(v.get('bit_rate'), 0)),
        'color_transfer': str(v.get('color_transfer') or '').lower(),
        'color_primaries': str(v.get('color_primaries') or '').lower(),
        'color_space': str(v.get('color_space') or '').lower(),
        'color_range': str(v.get('color_range') or '').lower(),
        'audio': audio,
    }

def grab_frame(path, ffmpeg, t_abs, timeout=40):
    # 统一缩放到 240x135（不保留黑边，避免竖屏/宽银幕黑边稀释亮度与饱和度统计；源与成片同画幅同比缩放）
    vf = ('scale=%d:%d:flags=area,format=rgb24' % (GW, GH))
    base = ['-hide_banner', '-v', 'error', '-ss', '%.3f' % max(0.0, t_abs), '-i', path, '-frames:v', '1', '-an', '-vf', vf, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-']
    for mode, hw in (('cuda', ['-hwaccel', 'cuda']), ('software', [])):
        try:
            cmd = [ffmpeg, base[0], base[1], base[2]] + hw + base[3:]
            p = run_capture(cmd, timeout=timeout)
            data = p.stdout or b''
            n = GW * GH * 3
            if p.returncode == 0 and len(data) >= n:
                a = np.frombuffer(data[:n], dtype=np.uint8).reshape(GH, GW, 3).astype(np.float32) / 255.0
                return a, mode, None
            err = (p.stderr or b'').decode('utf-8', 'replace')[-300:]
        except Exception as e:
            err = str(e)
    return None, None, err or 'frame extract failed'

def frame_metrics(a):
    y = a @ LW
    p1, p5, p50, p95, p99 = [float(x) for x in np.percentile(y, [1, 5, 50, 95, 99])]
    clip_hi = float((y >= 0.98).mean()); clip_lo = float((y <= 0.02).mean())
    mx = a.max(-1); mn = a.min(-1)
    sat_map = (mx - mn) / np.maximum(mx, 1e-4)
    sat = float(sat_map.mean())
    sel = (sat_map < 0.12) & (y > 0.12) & (y < 0.92)
    tint = None; tint_dev = None
    if int(sel.sum()) >= 40:
        rgb = [float(a[..., c][sel].mean()) for c in range(3)]
        tint_dev = max(rgb) - min(rgb); tint = rgb
    dy = np.abs(np.diff(y, axis=0)).mean() if y.shape[0] > 1 else 0.0
    dx = np.abs(np.diff(y, axis=1)).mean() if y.shape[1] > 1 else 0.0
    sharp = float(dx + dy)
    return {
        'y_mean': round(float(y.mean()), 4), 'y_std': round(float(y.std()), 4),
        'p1': round(p1, 4), 'p5': round(p5, 4), 'p50': round(p50, 4), 'p95': round(p95, 4), 'p99': round(p99, 4),
        'span': round(p95 - p5, 4), 'clip_hi': round(clip_hi, 4), 'clip_lo': round(clip_lo, 4),
        'sat': round(sat, 4), 'tint_dev': (round(tint_dev, 4) if tint_dev is not None else None),
        'sharpness': round(sharp, 5),
        '_tint': tint, '_luma': y,
    }

def clean_metrics(m):
    return {k: v for k, v in m.items() if not k.startswith('_')}

def audio_loudness(path, ffmpeg):
    try:
        r = run_capture([ffmpeg, '-hide_banner', '-nostats', '-i', path, '-vn', '-map', '0:a:0', '-af', 'ebur128=peak=true', '-f', 'null', '-'], timeout=240)
        err = (r.stderr or b'').decode('utf-8', 'replace')
        idx = err.rfind('Summary:')
        seg = err[idx:] if idx >= 0 else err
        def find(pat):
            import re
            m = re.search(pat, seg)
            return float(m.group(1)) if m else None
        return {'integrated_lufs': find(r'I:\s+(-?[\d.]+)\s+LUFS'), 'lra': find(r'LRA:\s+([\d.]+)\s+LU'), 'true_peak_dbfs': find(r'Peak:\s+(-?[\d.]+)\s+dBFS')}
    except Exception as e:
        return {'error': str(e)}

def write_ppm_sheet(rows, path_ppm, cols=2):
    # rows: list of list of frames (H,W,3) float; pack as cols x len(rows)
    if not rows: return False
    nrows = len(rows); grid = np.zeros((GH * nrows, GW * cols, 3), dtype=np.float32)
    for r, fr in enumerate(rows):
        for c, a in enumerate(fr[:cols]):
            grid[r * GH:(r + 1) * GH, c * GW:(c + 1) * GW] = a
    arr = (np.clip(grid, 0, 1) * 255 + 0.5).astype(np.uint8)
    with open(path_ppm, 'wb') as f:
        f.write(('P6\n%d %d\n255\n' % (arr.shape[1], arr.shape[0])).encode('ascii'))
        f.write(arr.tobytes())
    return True

def conv_ppm_jpg(ffmpeg, ppm, jpg):
    try:
        r = run_capture([ffmpeg, '-y', '-hide_banner', '-v', 'error', '-i', ppm, '-q:v', '3', jpg], timeout=60)
        return r.returncode == 0 and os.path.exists(jpg)
    except Exception:
        return False

def analyze_samples(path, ffmpeg, ffprobe, samples, prefix='', sheet_dir=None):
    info = probe(path, ffprobe)
    dur = info['duration']; start = info['start_time']
    pts = []
    for i in range(samples):
        frac = 0.03 + (i + 0.5) / max(1, samples) * 0.94
        t_rel = max(0.0, min(dur - 0.02, frac * dur))
        pts.append(t_rel)
    out = []
    frames = []
    sheet_rows = []
    for i, t_rel in enumerate(pts):
        a, mode, err = grab_frame(path, ffmpeg, start + t_rel)
        if a is None:
            out.append({'index': i, 't_rel': round(t_rel, 3), 'error': err}); frames.append(None); sheet_rows.append([np.zeros((GH, GW, 3), dtype=np.float32)] * 2); continue
        m = frame_metrics(a); frames.append(a); out.append({'index': i, 't_rel': round(t_rel, 3), 'metrics': clean_metrics(m), 'decode_mode': mode})
        sheet_rows.append([a, a])
    return info, out, frames, sheet_rows

def make_profile_sheet_rows(src_frames, fin_frames=None):
    rows = []
    n = len(src_frames)
    for i in range(n):
        s = src_frames[i] if src_frames[i] is not None else np.zeros((GH, GW, 3), dtype=np.float32)
        f = fin_frames[i] if (fin_frames is not None and i < len(fin_frames) and fin_frames[i] is not None) else s
        rows.append([s, f])
    return rows

def pearson(a, b):
    x = a.reshape(-1).astype(np.float64); y = b.reshape(-1).astype(np.float64)
    sx = x.std(); sy = y.std()
    if sx < 1e-5 or sy < 1e-5: return None
    return float(((x - x.mean()) * (y - y.mean())).mean() / (sx * sy))

def summarize_samples(src_s, fin_s):
    ds = {'dp50': [], 'dclip_hi': [], 'dsat': [], 'dspan': [], 'dsharp': [], 'corr': [], 'dtint': []}
    hot = []
    for s, f in zip(src_s, fin_s):
        if 'metrics' not in s or 'metrics' not in f: continue
        ms = s['metrics']; mf = f['metrics']
        d = {'dp50': mf['p50'] - ms['p50'], 'dclip_hi': mf['clip_hi'] - ms['clip_hi'], 'dsat': mf['sat'] - ms['sat'],
             'dspan': mf['span'] - ms['span'], 'dsharp': (mf['sharpness'] / ms['sharpness']) if ms['sharpness'] > 1e-6 else None}
        for k in ('dp50', 'dclip_hi', 'dsat', 'dspan'): ds[k].append(d[k])
        if d['dsharp'] is not None: ds['dsharp'].append(d['dsharp'])
        # correlation requires luma; revert from clean metrics? we only kept clean; compute from tint? pass later
        ds['dtint'].append(0.0)
    summary = {}
    for k, arr in ds.items():
        if arr:
            summary['mean_' + k] = round(float(np.mean(arr)), 4)
            summary['max_' + k] = round(float(np.max(arr)), 4)
            summary['min_' + k] = round(float(np.min(arr)), 4)
    if ds['dsharp']:
        summary['mean_dsharp'] = round(float(np.mean(ds['dsharp'])), 4)
    return summary

def build_compare(src_info, fin_info, src_samples, fin_samples, src_frames, fin_frames, src_audio, fin_audio, sheet_rel, report_rel):
    hard = []; flags = []
    def fail(code, msg): hard.append({'code': code, 'message': msg})
    def warn(code, msg): flags.append({'code': code, 'severity': 'warn', 'message': msg})
    # --- hard spec / timing ---
    sd, fd = src_info['duration'], fin_info['duration']
    dur_delta = fd - sd
    if abs(dur_delta) > max(0.5, 0.01 * max(sd, fd)):
        fail('duration_mismatch', '成片时长 %.3fs 与源 %.3fs 相差 %.3fs，超过 1%%/0.5s 容差' % (fd, sd, dur_delta))
    else:
        pass
    if sd > 0 and fin_info['nb_frames'] > 0 and src_info['nb_frames'] > 0 and src_info['fps'] > 0 and fin_info['fps'] > 0:
        expected = int(round(src_info['nb_frames'] * (fin_info['fps'] / src_info['fps']) * (fd / sd)))
        fdlt = fin_info['nb_frames'] - expected
        tol = max(4, int(math.ceil(0.005 * expected)))
        if abs(fdlt) > tol:
            fail('frame_count_mismatch', '成片帧数 %d 与按源时长比例预期 %d 相差 %+d 帧（容差 ±%d）' % (fin_info['nb_frames'], expected, fdlt, tol))
    # aspect ratio
    if src_info['dar'] > 0 and fin_info['dar'] > 0 and abs(fin_info['dar'] - src_info['dar']) / src_info['dar'] > 0.03:
        fail('aspect_mismatch', '画幅比例变化: 源 %.4f → 成片 %.4f' % (src_info['dar'], fin_info['dar']))
    # fps relation
    fps_ratio = (fin_info['fps'] / src_info['fps']) if src_info['fps'] > 0 else 0.0
    if src_info['fps'] > 0 and (fps_ratio < 0.99 or fps_ratio > 16.1):
        warn('fps_ratio_unusual', '帧率比 %.4f（源 %.4f → 成片 %.4f）不在常见范围' % (fps_ratio, src_info['fps'], fin_info['fps']))
    # audio presence & sync
    if src_info['audio'] and not fin_info['audio']:
        fail('audio_missing', '源有音频而 成片无音频流')
    av_drift = None
    if fin_info['audio']:
        adur = max(a['duration'] for a in fin_info['audio'] if a.get('duration'))
        av_drift = adur - fin_info['duration']
        if abs(av_drift) > 0.5:
            fail('av_drift_large', '成片音轨与视频时长差 %.3fs（>0.5s）' % av_drift)
        elif abs(av_drift) > 0.15:
            warn('av_drift', '成片音轨与视频时长差 %.3fs（>0.15s）' % av_drift)
    if abs((fin_info['start_time'] or 0.0) - (src_info['start_time'] or 0.0)) > 0.1:
        warn('start_time_changed', '起始时间: 源 %.3fs → 成片 %.3fs' % (src_info['start_time'], fin_info['start_time']))
    # --- sample metrics / time mapping ---
    per = []
    ds = {k: [] for k in ('dp50', 'dclip_hi', 'dsat', 'dspan', 'dsharp', 'corr', 'tint_dist')}
    hot = []
    for s, f in zip(src_samples, fin_samples):
        if 'metrics' not in s or 'metrics' not in f:
            continue
        ms = s['metrics']; mf = f['metrics']
        t = s['t_rel']
        row = {'index': s['index'], 't_rel': t, 'source': ms, 'final': mf}
        d = {'dp50': round(mf['p50'] - ms['p50'], 4), 'dclip_hi': round(mf['clip_hi'] - ms['clip_hi'], 4),
             'dsat': round(mf['sat'] - ms['sat'], 4), 'dspan': round(mf['span'] - ms['span'], 4)}
        if ms['sharpness'] > 1e-6:
            d['sharpness_ratio'] = round(mf['sharpness'] / ms['sharpness'], 4); ds['dsharp'].append(d['sharpness_ratio'])
        # tint distance
        td = None
        if ms.get('_tint') is not None and mf.get('_tint') is not None:
            td = float(np.sqrt(np.mean((np.array(mf['_tint']) - np.array(ms['_tint'])) ** 2))); ds['tint_dist'].append(td)
        # correlation & sharpness from frames (frames stored separately in order; align by index if all ok)
        corr = None; sharp_ratio = d.get('sharpness_ratio')
        si = s['index']; fi = f['index']
        if si < len(src_frames) and fi < len(fin_frames) and src_frames[si] is not None and fin_frames[fi] is not None:
            corr = pearson(src_frames[si] @ LW, fin_frames[fi] @ LW)
            d['corr'] = (round(corr, 4) if corr is not None else None)
            if corr is not None: ds['corr'].append(corr)
        row['delta'] = d
        per.append(row)
        for k in ('dp50', 'dclip_hi', 'dsat', 'dspan'): ds[k].append(d[k])
        why = []
        if d['dclip_hi'] >= 0.12: why.append('高光剪切 +%.1fpp' % (d['dclip_hi'] * 100))
        if d['dp50'] >= 0.10: why.append('中位亮度 +%.2f' % d['dp50'])
        if d['dp50'] <= -0.10: why.append('中位亮度 %.2f' % d['dp50'])
        if d['dsat'] <= -0.12: why.append('饱和度 %.2f' % d['dsat'])
        if corr is not None and corr < 0.55: why.append('内容相关 %.2f' % corr)
        if sharp_ratio is not None and sharp_ratio < 0.5: why.append('清晰度比 %.2f' % sharp_ratio)
        if why: hot.append({'index': s['index'], 't_rel': t, 'reasons': why})
    if not per:
        fail('frame_sampling_failed', '没有任何一对抽样帧成功解码对比')
    summ = {}
    for k, arr in ds.items():
        if arr:
            summ['mean_' + k] = round(float(np.mean(arr)), 4); summ['median_' + k] = round(float(np.median(arr)), 4)
            summ['min_' + k] = round(float(np.min(arr)), 4); summ['max_' + k] = round(float(np.max(arr)), 4)
    n_ok = len(per)
    if n_ok >= max(3, int(len(src_samples) * 0.5)):
        def gm(k): return summ.get('mean_' + k)
        avg_corr = gm('corr'); avg_dp50 = gm('dp50'); avg_dclip = gm('dclip_hi'); avg_dsat = gm('dsat'); avg_dspan = gm('dspan'); avg_sharp = gm('dsharp')
        if avg_corr is not None and avg_corr < 0.5:
            fail('time_mapping_suspect', '抽帧内容平均相关 %.2f 过低，成片与源的时间/画面对应可能不对' % avg_corr)
        elif avg_corr is not None and avg_corr < 0.72:
            warn('time_mapping_weak_corr', '抽帧内容平均相关 %.2f 偏低，建议复核时间映射或风格化滤镜' % avg_corr)
        if avg_dclip is not None and avg_dclip >= 0.04 and avg_dp50 is not None and avg_dp50 >= 0.015:
            warn('highlight_clipping_up', '成片平均高光剪切比源高 %.1fpp 且中位亮度提高 %.3f，存在提亮/泛白风险' % (avg_dclip * 100, avg_dp50))
        elif avg_dp50 is not None and avg_dp50 >= 0.05:
            warn('brighter_than_source', '成片平均中位亮度比源提高 %.3f' % avg_dp50)
        if avg_dp50 is not None and avg_dp50 <= -0.06:
            warn('darker_than_source', '成片平均中位亮度比源降低 %.3f' % avg_dp50)
        if avg_dsat is not None and avg_dsat <= -0.06:
            warn('desaturation', '成片平均饱和度比源降低 %.3f' % avg_dsat)
        elif avg_dsat is not None and avg_dsat >= 0.12:
            warn('saturation_raised', '成片平均饱和度比源提高 %.3f（滤镜/调色风格变化明显）' % avg_dsat)
        if avg_dspan is not None and avg_dspan <= -0.08:
            warn('contrast_loss', '成片平均对比跨度(95%%-5%%)比源降低 %.3f' % avg_dspan)
        if avg_sharp is not None and avg_sharp < 0.65:
            warn('softened', '成片梯度清晰度仅为源的 %.2f 倍，可能偏软或多次转码损失' % avg_sharp)
        elif avg_sharp is not None and avg_sharp > 2.2:
            warn('sharpening_strong', '成片梯度清晰度为源的 %.2f 倍，锐化/超分较强，建议看振铃' % avg_sharp)
        td_mean = gm('tint_dist')
        if td_mean is not None and td_mean >= 0.045:
            warn('color_shift', '近中性区域平均 RGB 偏差 %.3f，存在偏色或风格化改色' % td_mean)
    # --- audio ---
    audio_cmp = {'source': src_audio, 'final': fin_audio}
    if src_audio and fin_audio and 'error' not in src_audio and 'error' not in fin_audio:
        si = src_audio.get('integrated_lufs'); fi = fin_audio.get('integrated_lufs')
        sp = src_audio.get('true_peak_dbfs'); fp = fin_audio.get('true_peak_dbfs')
        if si is not None and fi is not None:
            d = fi - si; audio_cmp['loudness_delta_lu'] = round(d, 2)
            if abs(d) > 1.5: warn('loudness_changed', '响度变化 %.2f LU（源 %.2f → 成片 %.2f LUFS）' % (d, si, fi))
        if fp is not None and sp is not None:
            pd = fp - sp; audio_cmp['true_peak_delta_db'] = round(pd, 2)
            if fp > -0.5: warn('true_peak_hot', '成片真峰值 %.2f dBFS 接近 0dB，有削波风险' % fp)
            elif pd >= 2.5 and fp > -2.0: warn('true_peak_raised', '真峰值比源提高 %.2f dB（源 %.2f → 成片 %.2f dBFS）' % (pd, sp, fp))
    verdict = 'FAIL' if hard else ('WARN' if (flags or hot) else 'PASS')
    return {'verdict': verdict, 'hard_failures': hard, 'flags': flags, 'hot_samples': hot,
            'timing': {'source_duration': sd, 'final_duration': fd, 'duration_delta': round(dur_delta, 6),
                       'fps_ratio': round(fps_ratio, 6), 'source_frames': src_info['nb_frames'], 'final_frames': fin_info['nb_frames'],
                       'av_drift_final': (round(av_drift, 6) if av_drift is not None else None)},
            'summary': summ, 'audio_compare': audio_cmp, 'samples': per, 'sheet': sheet_rel, 'report': report_rel}

def fmt_spec_table(s, f=None):
    lines = ['| 项目 | 源素材 | 成片 |', '|---|---|---|']
    def row(k, sv, fv): lines.append('| %s | %s | %s |' % (k, sv, fv))
    row('文件', os.path.basename(s['path']), os.path.basename(f['path']) if f else '-')
    row('分辨率 / 画幅', '%dx%d DAR %.4f' % (s['width'], s['height'], s['dar']), ('%dx%d DAR %.4f' % (f['width'], f['height'], f['dar'])) if f else '-')
    row('帧率 / 帧数', '%.4f fps / %d' % (s['fps'], s['nb_frames']), ('%.4f fps / %d' % (f['fps'], f['nb_frames'])) if f else '-')
    row('视频时长 / 起始时间', '%.3fs / %.3fs' % (s['duration'], s['start_time']), ('%.3fs / %.3fs' % (f['duration'], f['start_time'])) if f else '-')
    row('视频编码', '%s %s %s' % (s['codec'], s['profile'], s['pix_fmt']), ('%s %s %s' % (f['codec'], f['profile'], f['pix_fmt'])) if f else '-')
    row('色彩标记', '%s/%s/%s/%s' % (s['color_space'], s['color_primaries'], s['color_transfer'], s['color_range']), ('%s/%s/%s/%s' % (f['color_space'], f['color_primaries'], f['color_transfer'], f['color_range'])) if f else '-')
    row('绝对路径', '`%s`' % s['path'], ('`%s`' % f['path']) if f else '-')
    return lines

def write_report(path, data, final=None):
    src = data['source']; mode = data['mode']
    L = ['# Chair 成片对照双检报告' if mode == 'compare' else '# Chair 源素材基线档案', '']
    if mode == 'compare':
        L.append('- 结论：**%s**（硬失败 %d，警告 %d，热样本 %d）' % (data['verdict'], len(data['hard_failures']), len(data['flags']), len(data['hot_samples'])))
    L.append('- 生成时间：%s；工具：chair_delivery_qc %s' % (data['generated_at'], TOOL_VERSION))
    L.append('- 检测方式：只读抽样对比（%d 个均匀时间点，240x135 归一化画幅）；不修改任何文件。' % len(data['samples']))
    L.append('')
    L.extend(fmt_spec_table(src, data.get('final')))
    L.append('')
    if mode == 'compare':
        t = data['timing']
        L += ['## 硬规格与同步', '', '- 时长差 %+.3fs；帧率比 %.4f；帧数 %s → %s；成片音画时长差 %s s' % (t['duration_delta'], t['fps_ratio'], t['source_frames'], t['final_frames'], ('%+.3f' % t['av_drift_final']) if t['av_drift_final'] is not None else '无音轨'), '']
        if data['hard_failures']:
            L += ['### 硬失败', ''] + ['- `%s`: %s' % (x['code'], x['message']) for x in data['hard_failures']] + ['']
        if data['flags']:
            L += ['### 警告', ''] + ['- `%s`: %s' % (x['code'], x['message']) for x in data['flags']] + ['']
        if data['hot_samples']:
            L += ['### 明显差异采样点（抽样时间点，非视频帧号映射）', ''] + ['- t≈%.2fs：%s' % (x['t_rel'], '；'.join(x['reasons'])) for x in data['hot_samples']] + ['']
        s = data['summary']
        L += ['## 画面抽样统计（成片 − 源）', '', '| 指标 | 均值 | 中位 | 最小 | 最大 |', '|---|---:|---:|---:|---:|']
        labels = [('dp50', '中位亮度 Y p50 变化'), ('dclip_hi', '高光剪切比变化'), ('dsat', '平均饱和度变化'), ('dspan', '对比跨度 p95-p5 变化'), ('dsharp', '梯度清晰度比（成片/源）'), ('corr', '内容相关系数'), ('tint_dist', '近中性 RGB 偏差')]
        for k, lab in labels:
            if 'mean_' + k in s: L.append('| %s | %.4f | %.4f | %.4f | %.4f |' % (lab, s['mean_' + k], s.get('median_' + k, 0), s['min_' + k], s['max_' + k]))
        L.append('')
        ac = data['audio_compare']; sa = ac.get('source') or {}; fa = ac.get('final') or {}
        L += ['## 音频对照（首条音轨，ebur128）', '', '| 项目 | 源素材 | 成片 |', '|---|---:|---:|']
        L.append('| 综合响度 LUFS | %s | %s |' % (sa.get('integrated_lufs'), fa.get('integrated_lufs')))
        L.append('| 响度范围 LRA | %s | %s |' % (sa.get('lra'), fa.get('lra')))
        L.append('| 真峰值 dBFS | %s | %s |' % (sa.get('true_peak_dbfs'), fa.get('true_peak_dbfs')))
        L.append('| 响度变化 / 真峰变化 | - | %s LU / %s dB |' % (ac.get('loudness_delta_lu', '-'), ac.get('true_peak_delta_db', '-')))
        L.append('')
        L.append('对比图：`%s`（每行左=源、右=成片；行序与上表样本时间点一致）' % data['sheet'])
        L += ['', '## 逐样本明细', '', '| # | t≈s | 源 p50 | 成片 p50 | 源 clipHi | 成片 clipHi | 源 sat | 成片 sat | 清晰度比 | 相关 |', '|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|']
        for r in data['samples']:
            ms = r['source']; mf = r['final']; d = r.get('delta') or {}
            L.append('| %d | %.2f | %.3f | %.3f | %.1f%% | %.1f%% | %.3f | %.3f | %s | %s |' % (r['index'], r['t_rel'], ms['p50'], mf['p50'], ms['clip_hi']*100, mf['clip_hi']*100, ms['sat'], mf['sat'], ('%.2f' % d['sharpness_ratio']) if 'sharpness_ratio' in d else '-', ('%.3f' % d['corr']) if d.get('corr') is not None else '-'))
    else:
        s = data['summary']
        L += ['## 基线画面统计（%d 个抽样点）' % len(data['samples']), '', '| 指标 | 均值 | 最小 | 最大 |', '|---|---:|---:|---:|']
        for k, lab in [('p50','中位亮度 p50'), ('p95','亮度 p95'), ('clip_hi','高光剪切比'), ('clip_lo','暗部剪切比'), ('sat','平均饱和度'), ('span','对比跨度 p95-p5'), ('sharpness','梯度清晰度')]:
            if 'mean_' + k in s: L.append('| %s | %.4f | %.4f | %.4f |' % (lab, s['mean_' + k], s['min_' + k], s['max_' + k]))
        L += ['', '## 基线音频', '', '- 综合响度 %s LUFS；LRA %s LU；真峰值 %s dBFS' % (data['audio'].get('integrated_lufs'), data['audio'].get('lra'), data['audio'].get('true_peak_dbfs')), '', '抽样帧图：`%s`' % data['sheet']]
    L += ['', '说明：本报告为自动抽样初筛，WARN/热样本需按时间点人工看片；PASS 仅代表本次抽样未发现明显异常，不替代逐帧内容验收。', '']
    with open(path, 'w', encoding='utf-8') as fh: fh.write('\n'.join(L) + '\n')

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--source', required=True)
    ap.add_argument('--final', default='')
    ap.add_argument('--out-dir', required=True)
    ap.add_argument('--ffmpeg', default='ffmpeg'); ap.add_argument('--ffprobe', default='ffprobe')
    ap.add_argument('--samples', type=int, default=12)
    ap.add_argument('--json', action='store_true')
    a = ap.parse_args()
    samples = max(4, min(40, int(a.samples)))
    os.makedirs(a.out_dir, exist_ok=True)
    try:
        src_info = probe(a.source, a.ffprobe)
    except Exception as e:
        log('source probe failed: %s' % e); return 2
    src_audio = audio_loudness(a.source, a.ffmpeg) if src_info['audio'] else None
    # align sample points with final when final exists
    if not a.final:
        info, samples_s, frames_s, rows = analyze_samples(a.source, a.ffmpeg, a.ffprobe, samples)
    else:
        try:
            fin_info = probe(a.final, a.ffprobe)
        except Exception as e:
            log('final probe failed: %s' % e); return 2
        fin_audio = audio_loudness(a.final, a.ffmpeg) if fin_info['audio'] else None
        common = min(src_info['duration'], fin_info['duration'])
        if common <= 0: common = max(src_info['duration'], fin_info['duration'])
        fin_info_common = dict(fin_info); fin_info_common['duration'] = common
        src_pts = []
        src_samples = []; fin_samples = []
        src_frames = []; fin_frames = []
        for i in range(samples):
            frac = 0.03 + (i + 0.5) / samples * 0.94
            t_rel = max(0.0, min(common - 0.02 if common > 0.05 else 0.0, frac * common))
            sa, smode, serr = grab_frame(a.source, a.ffmpeg, src_info['start_time'] + t_rel)
            fa, fmode, ferr = grab_frame(a.final, a.ffmpeg, fin_info['start_time'] + t_rel)
            if sa is None:
                src_samples.append({'index': i, 't_rel': round(t_rel, 3), 'error': serr}); src_frames.append(None)
            else:
                ms = frame_metrics(sa); src_samples.append({'index': i, 't_rel': round(t_rel, 3), 'metrics': clean_metrics(ms), 'decode_mode': smode})
                # keep tint separately
                src_samples[-1]['metrics']['_tint'] = ms.get('_tint')
                src_frames.append(sa)
            if fa is None:
                fin_samples.append({'index': i, 't_rel': round(t_rel, 3), 'error': ferr}); fin_frames.append(None)
            else:
                mf = frame_metrics(fa); fin_samples.append({'index': i, 't_rel': round(t_rel, 3), 'metrics': clean_metrics(mf), 'decode_mode': fmode}); fin_samples[-1]['metrics']['_tint'] = mf.get('_tint')
                fin_frames.append(fa)
        # sheet & compare (build_compare accesses private _tint via metrics dict; keep it)
        sheet_rel = 'compare_sheet.jpg'; report_rel = 'delivery_report.md'
        ppm = os.path.join(a.out_dir, 'compare_sheet.ppm')
        write_ppm_sheet(make_profile_sheet_rows(src_frames, fin_frames), ppm, 2)
        ok = conv_ppm_jpg(a.ffmpeg, ppm, os.path.join(a.out_dir, sheet_rel));
        try: os.remove(ppm)
        except Exception: pass
        # strip private keys before writing json/report
        def clean_samples(arr):
            out = []
            for x in arr:
                y = json.loads(json.dumps(x, ensure_ascii=False, default=str))
                if isinstance(y.get('metrics'), dict): y['metrics'] = clean_metrics(y['metrics'])
                for side in ('source', 'final'):
                    if isinstance(y.get(side), dict) and '_tint' in y[side]: y[side].pop('_tint', None)
                out.append(y)
            return out
        cc = build_compare(src_info, fin_info, src_samples, fin_samples, src_frames, fin_frames, src_audio, fin_audio, sheet_rel, report_rel)
        data = {'schema': SCHEMA_COMPARE, 'generated_at': time.strftime('%Y-%m-%d %H:%M:%S'), 'tool_version': TOOL_VERSION, 'mode': 'compare',
                'source': src_info, 'final': fin_info, 'samples': cc['samples'], 'verdict': cc['verdict'], 'hard_failures': cc['hard_failures'],
                'flags': cc['flags'], 'hot_samples': cc['hot_samples'], 'timing': cc['timing'], 'summary': cc['summary'], 'audio_compare': cc['audio_compare'], 'sheet': sheet_rel, 'report': report_rel}
        # clean_samples before assignment
        data['samples'] = clean_samples(data['samples'])
        write_report(os.path.join(a.out_dir, report_rel), data)
        with open(os.path.join(a.out_dir, 'delivery_qc.json'), 'w', encoding='utf-8') as fh: json.dump(data, fh, ensure_ascii=False, indent=1)
        if a.json:
            print(json.dumps(data, ensure_ascii=False))
        else:
            print('DELIVERY_QC verdict=%s flags=%d hot=%d sheet=%s report=%s' % (data['verdict'], len(data['flags']), len(data['hot_samples']), sheet_rel, report_rel))
        return 0
    # profile-only mode
    try:
        info, samples_s, frames_s, rows = analyze_samples(a.source, a.ffmpeg, a.ffprobe, samples)
    except Exception as e:
        log('sample failed: %s' % e); return 2
    ppm = os.path.join(a.out_dir, 'source_sheet.ppm')
    write_ppm_sheet(make_profile_sheet_rows(frames_s, None), ppm, 2)
    conv_ppm_jpg(a.ffmpeg, ppm, os.path.join(a.out_dir, 'source_sheet.jpg'))
    try: os.remove(ppm)
    except Exception: pass
    arrs = {k: [] for k in ('p50','p95','clip_hi','clip_lo','sat','span','sharpness','y_mean')}
    clean = []
    for x in samples_s:
        m = x.get('metrics')
        if not m: clean.append(x); continue
        clean.append({'index': x['index'], 't_rel': x['t_rel'], 'metrics': clean_metrics(m), 'decode_mode': x.get('decode_mode')})
        for k in arrs: arrs[k].append(m[k])
    summ = {}
    for k, arr in arrs.items():
        if arr: summ['mean_' + k] = round(float(np.mean(arr)), 4); summ['min_' + k] = round(float(np.min(arr)), 4); summ['max_' + k] = round(float(np.max(arr)), 4)
    data = {'schema': SCHEMA_PROFILE, 'generated_at': time.strftime('%Y-%m-%d %H:%M:%S'), 'tool_version': TOOL_VERSION, 'mode': 'source_profile',
            'source': src_info, 'audio': src_audio, 'samples': clean, 'summary': summ, 'sheet': 'source_sheet.jpg', 'flags': []}
    if src_info['fps'] <= 0 or src_info['width'] <= 0: data['flags'].append({'code': 'probe_incomplete', 'severity': 'warn', 'message': '源规格信息不完整'})
    if src_info['color_transfer'] in ('smpte2084','arib-std-b67'): data['flags'].append({'code': 'hdr_source', 'severity': 'warn', 'message': 'HDR 源（%s），基线亮度/饱和度仅作 HDR 解码抽样参考' % src_info['color_transfer']})
    write_report(os.path.join(a.out_dir, 'source_profile.md'), data)
    with open(os.path.join(a.out_dir, 'source_profile.json'), 'w', encoding='utf-8') as fh: json.dump(data, fh, ensure_ascii=False, indent=1)
    if a.json: print(json.dumps(data, ensure_ascii=False))
    else: print('SOURCE_PROFILE samples=%d spec=%dx%d@%.3f flags=%d sheet=source_sheet.jpg' % (len(clean), src_info['width'], src_info['height'], src_info['fps'], len(data['flags'])))
    return 0

if __name__ == '__main__':
    try: sys.exit(main())
    except SystemExit: raise
    except Exception as e:
        import traceback; traceback.print_exc(); sys.exit(1)
