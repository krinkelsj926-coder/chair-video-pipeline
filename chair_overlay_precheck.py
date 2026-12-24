#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""chair_overlay_precheck.py - 开工前抽帧 + 常驻叠加物(水印/台标/硬字幕)可疑提示（需人工复核，不自动擦除）
仅依赖 numpy + ffmpeg/ffprobe，使用 Chair tools/asr/venv 的 Python 即可。
输出 <out-dir>/<base>/overlay_check.jpg（带帧序号）与 <out-dir>/<base>/overlay_precheck.json。
检测思路：在抽样的多帧里，位置固定、高对比的亮/暗细线若在 >=60% 帧重复出现，统计其在角落/上下带内的像素面积占比；
分数超过阈值的区域记为可疑候选；早期 5 秒额外单独检查一次，用于捕捉只在片头出现的水印。"""
import argparse, json, os, subprocess, sys
import numpy as np
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace'); sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass

def run_capture(cmd):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

def probe(video, ffprobe):
    r = run_capture([ffprobe, '-v', 'error', '-select_streams', 'v:0', '-show_entries',
                     'stream=width,height,color_transfer,duration:format=duration', '-of', 'json', video])
    j = json.loads((r.stdout or b'{}').decode('utf-8', 'replace') or '{}')
    s = (j.get('streams') or [{}])[0]
    dur = float(s.get('duration') or (j.get('format') or {}).get('duration') or 0)
    return dur, int(s.get('width') or 0), int(s.get('height') or 0), str(s.get('color_transfer') or '')

def sample_times(dur, samples):
    ts = []
    for t in (0.5, 1.5, 3.0, 5.0):
        if dur > 0.4 and t < dur - 0.2:
            ts.append(t)
    for i in range(max(1, samples)):
        t = dur * (0.06 + 0.88 * i / max(1, samples - 1))
        if dur > 0.4 and t < dur - 0.2:
            ts.append(t)
    return sorted(set(round(t, 2) for t in ts))

def extract_frame(video, t, out_jpg, ffmpeg, width, hdr):
    vf = []
    if hdr:
        vf.append('zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p')
    vf.append('scale=%d:-2:flags=lanczos' % width)
    r = run_capture([ffmpeg, '-y', '-v', 'error', '-ss', '%.3f' % t, '-i', video, '-frames:v', '1', '-vf', ','.join(vf), '-q:v', '2', out_jpg])
    return r.returncode == 0 and os.path.exists(out_jpg)

def gray_from_jpg(jpg, ffmpeg, width, height):
    r = run_capture([ffmpeg, '-v', 'error', '-i', jpg, '-pix_fmt', 'rgb24', '-f', 'rawvideo', 'pipe:1'])
    a = np.frombuffer(r.stdout, dtype=np.uint8)
    if a.size < width * height * 3:
        return None
    a = a[:width * height * 3].reshape((height, width, 3)).astype(np.float32)
    return a.mean(axis=2)

def feature_mask(g):
    h, w = g.shape
    rad = 7
    pad = np.pad(g, ((rad, rad), (rad, rad)), mode='edge')
    ii = np.cumsum(np.cumsum(pad, axis=0), axis=1)
    ii = np.pad(ii, ((1, 0), (1, 0)), mode='constant')
    y0 = np.arange(h); x0 = np.arange(w); y1 = y0 + 2 * rad + 1; x1 = x0 + 2 * rad + 1
    lm = (ii[np.ix_(y1, x1)] - ii[np.ix_(y0, x1)] - ii[np.ix_(y1, x0)] + ii[np.ix_(y0, x0)]) / ((2 * rad + 1) ** 2)
    diff = g - lm
    return ((g > 170) & (diff > 28)) | ((g < 80) & (diff < -28))

def zone_defs(h, w):
    return {
        'top_left': (0, int(h * 0.20), 0, int(w * 0.35)),
        'top_center': (0, int(h * 0.20), int(w * 0.35), int(w * 0.65)),
        'top_right': (0, int(h * 0.20), int(w * 0.65), w),
        'bottom_left': (int(h * 0.80), h, 0, int(w * 0.35)),
        'bottom_center': (int(h * 0.80), h, int(w * 0.35), int(w * 0.65)),
        'bottom_right': (int(h * 0.80), h, int(w * 0.65), w),
    }

def score_persistence(arrs, zones, pers_min=0.6):
    h, w = arrs[0].shape
    pers = np.zeros((h, w), dtype=np.float32)
    for g in arrs:
        pers += feature_mask(g).astype(np.float32)
    pers /= max(1, len(arrs))
    out = {}
    for k, (y0, y1, x0, x1) in zones.items():
        z = pers[y0:y1, x0:x1]
        cnt = int((z >= pers_min).sum())
        ratio = round(float(cnt) / max(1, z.size), 4)
        out[k] = dict(persistent_pixels=cnt, ratio=ratio)
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--video', required=True)
    ap.add_argument('--ffmpeg', default='ffmpeg')
    ap.add_argument('--ffprobe', default='ffprobe')
    ap.add_argument('--out-dir', required=True)
    ap.add_argument('--samples', type=int, default=12)
    ap.add_argument('--width', type=int, default=640)
    ap.add_argument('--json', action='store_true')
    args = ap.parse_args()
    if not os.path.isfile(args.video):
        print(json.dumps(dict(schema='chair.overlay_precheck.v1', error='video_not_found', video=args.video), ensure_ascii=False)); return 2
    dur, sw, sh, transfer = probe(args.video, args.ffprobe)
    if dur <= 0 or sw <= 0 or sh <= 0:
        print(json.dumps(dict(schema='chair.overlay_precheck.v1', error='probe_failed', video=args.video), ensure_ascii=False)); return 3
    base = os.path.splitext(os.path.basename(args.video))[0]
    safe = ''.join(c if (c.isalnum() or c in '._-') else '_' for c in base)[:60]
    odir = args.out_dir
    # 每片一个子目录，避免同名覆盖；如果调用方已传片名专属目录也可以
    os.makedirs(odir, exist_ok=True)
    hdr = transfer in ('smpte2084', 'arib-std-b67')
    times = sample_times(dur, args.samples)
    frames = []
    W = args.width
    H = 0
    for idx, t in enumerate(times):
        jpg = os.path.join(odir, 'f_%02d.jpg' % idx)
        if not extract_frame(args.video, t, jpg, args.ffmpeg, W, hdr):
            continue
        if not H:
            # 读取原始尺寸得到等比高度：由第一次成功解码到 raw 时确定
            r = run_capture([args.ffprobe, '-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=p=0', jpg])
            try:
                ww, hh = [int(x) for x in (r.stdout or b'').decode().strip().split(',')[:2]]
                H = int(round(hh * W / max(1, ww) / 2.0) * 2)
            except Exception:
                H = int(round(W * sh / sw / 2.0) * 2)
        g = gray_from_jpg(jpg, args.ffmpeg, W, H)
        if g is None:
            continue
        frames.append(dict(t=t, jpg=jpg, gray=g))
    if not frames:
        print(json.dumps(dict(schema='chair.overlay_precheck.v1', error='no_frames', video=args.video), ensure_ascii=False)); return 4
    h, w = frames[0]['gray'].shape
    zones = zone_defs(h, w)
    all_scores = score_persistence([f['gray'] for f in frames], zones)
    early = [f for f in frames if f['t'] <= 5.1]
    early_scores = score_persistence([f['gray'] for f in early], zones) if len(early) >= 3 else {}
    def candidates(scores, window, pers_min_frames):
        cands = []
        for z, v in scores.items():
            # 仅四角带做自动可疑提示（中带常被舞台灯/地板/字幕内容触发，仅保留分数供人工看拼图）
            if z not in ('top_left', 'top_right', 'bottom_left', 'bottom_right'):
                continue
            if v['persistent_pixels'] >= 160 and v['ratio'] >= 0.02:
                cands.append(dict(window=window, zone=z, persistent_pixels=v['persistent_pixels'], ratio=v['ratio'], persists_min_frames=pers_min_frames))
        return cands
    cands = candidates(all_scores, 'full', int(round(len(frames) * 0.6)))
    if early_scores:
        cands += candidates(early_scores, 'early', int(round(len(early) * 0.6)))
    # 接触表：4 列 tile；带帧序号，index 对应 JSON frames
    sheet = os.path.join(odir, 'overlay_check.jpg')
    tile = 'scale=480:270:force_original_aspect_ratio=decrease,pad=480:270:(ow-iw)/2:(oh-ih)/2:color=black,tile=layout=4x4:padding=4:margin=4:color=black'
    rr = run_capture([args.ffmpeg, '-y', '-v', 'error', '-framerate', '1', '-start_number', '0', '-i', os.path.join(odir, 'f_%02d.jpg'), '-vf', tile, '-frames:v', '1', '-q:v', '3', sheet])
    out = dict(schema='chair.overlay_precheck.v1', video=args.video, duration=round(dur, 3), sourceWidth=sw, sourceHeight=sh,
               hdr=hdr, samples=len(frames), frames=[dict(index=i, t=f['t']) for i, f in enumerate(frames)],
               suspect=bool(cands), candidates=cands, full_scores=all_scores, early_scores=early_scores, sheet=sheet if os.path.exists(sheet) else '',
               note='仅对抽帧四角带(上/下 20% 高、左/右 30% 宽)的固定位置高对比叠加物(水印/台标)给可疑提示，中带只给分数不自动报；需看 overlay_check.jpg 人工确认；不自动擦除、不自动跳过。')
    report = os.path.join(odir, 'overlay_precheck.json')
    try:
        with open(report, 'w', encoding='utf-8') as fh:
            json.dump(out, fh, ensure_ascii=False, indent=1)
        out['report'] = report
    except Exception:
        pass
    if args.json:
        print(json.dumps(out, ensure_ascii=False, indent=1))
    else:
        print('OVERLAY_PRE suspect=%s candidates=%s sheet=%s' % (out['suspect'], ','.join(c['window']+':'+c['zone'] for c in cands) or '-', out['sheet']))
    return 0

if __name__ == '__main__':
    sys.exit(main())
