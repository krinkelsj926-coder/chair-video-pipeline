#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Apply chair_shot_grade plan in DaVinci Resolve Studio: per-shot highlight-rolloff LUTs, optional loudness normalization, render.
Requires Resolve Studio running; run via chair_shot_apply.ps1 using Resolve bundled Python.
"""
import argparse, hashlib, json, os, sys, time, traceback
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import chair_resolve as cr
CODEC_MAP = {'h264': ('Chair_4K120_H264_NVENC', 'H264_NVIDIA', 'mp4'), 'h265': ('Chair_4K120_HEVC_NVENC', 'H265_NVIDIA', 'mp4')}
def log(*a): print('[shot-apply]', *a, flush=True)
def resolve_lut_path(p, plan_dir):
    cands = [p, os.path.join(plan_dir, p), os.path.join(plan_dir, 'luts', os.path.basename(p)), os.path.join(plan_dir, '..', 'luts', os.path.basename(p))]
    for c in cands:
        if c and os.path.isfile(c): return os.path.abspath(c)
    raise RuntimeError('找不到 LUT 文件: %s' % p)
def build_segments(plan, plan_dir):
    info = plan['info']; n = int(info['nb_frames']); fps = float(info['fps'])
    shots = sorted(plan['shots'], key=lambda s: s['start_frame'])
    if not shots: raise RuntimeError('plan 中没有镜头')
    # 用帧号切段并强制覆盖 [0,n)，相邻同 LUT 合并
    segs = []
    for i, sh in enumerate(shots):
        a = 0 if i == 0 else int(round(sh['start_frame']))
        b = n if i == len(shots)-1 else int(round(sh['end_frame']))
        a = max(0, min(n, a)); b = max(0, min(n, b))
        if b <= a: continue
        lut = None
        if sh.get('action') == 'grade_lut' and sh.get('grade') and sh['grade'].get('file'):
            lut = resolve_lut_path(sh['grade']['file'], plan_dir)
        if segs and segs[-1][2] == lut and segs[-1][1] == a:
            segs[-1][1] = b
        else:
            segs.append([a, b, lut])
    if not segs or segs[0][0] != 0 or segs[-1][1] != n: raise RuntimeError('镜头计划未覆盖整片 [0,%d): %s' % (n, [(x[0],x[1]) for x in segs][:3]))
    return segs, n, fps
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--video', required=True)
    ap.add_argument('--plan', required=True)
    ap.add_argument('--out-dir', required=True)
    ap.add_argument('--codec', default='h265', choices=['h264','h265'])
    ap.add_argument('--suffix', default='_graded')
    ap.add_argument('--loudness', type=float, default=-14.0)
    ap.add_argument('--no-loudness', action='store_true')
    ap.add_argument('--attach-cover', action='store_true')
    ap.add_argument('--force', action='store_true')
    ap.add_argument('--keep-project', action='store_true')
    ap.add_argument('--project-prefix', default='ChairShotApply')
    ap.add_argument('--timeout-sec', type=int, default=7200)
    args = ap.parse_args()
    plan = json.load(open(args.plan, 'r', encoding='utf-8'))
    if plan.get('schema') != 'chair.shot_grade.plan.v1': raise SystemExit('不支持的 plan schema: %s' % plan.get('schema'))
    plan_dir = os.path.dirname(os.path.abspath(args.plan))
    segs, n, fps = build_segments(plan, plan_dir)
    info = cr.probe(args.video)
    if int(info['nf'] or 0) != n: log('警告: 实际帧数 %s 与 plan %d 不一致' % (info['nf'], n))
    if abs(float(info['fps']) - fps) > 0.05: log('警告: 实际 fps %.5f 与 plan %.5f 不一致' % (info['fps'], fps))
    base = os.path.splitext(os.path.basename(args.video))[0]
    out_name = base + (args.suffix or '')
    os.makedirs(args.out_dir, exist_ok=True)
    out_path = os.path.join(args.out_dir, out_name + '.mp4')
    if os.path.exists(out_path) and not args.force: raise SystemExit('输出已存在（用 --force 覆盖）: ' + out_path)
    lut_segs = [s for s in segs if s[2]]
    log('视频 %s %dx%d %.3ffps %d frames' % (args.video, info['width'], info['height'], info['fps'], n))
    log('切段 %d 个（其中 %d 个套 LUT），覆盖 %d 帧' % (len(segs), len(lut_segs), n))
    for a, b, lut in segs:
        if lut: log('  [%d,%d) %.3f-%.3fs LUT=%s' % (a, b, a/fps, b/fps, os.path.basename(lut)))
    r = cr.connect(); pm = r.GetProjectManager(); prev_name = None
    try:
        p = pm.GetCurrentProject(); prev_name = p.GetName() if p else None
    except Exception: pass
    proj_name = '%s_%s_%s' % (args.project_prefix, time.strftime('%Y%m%d_%H%M%S'), hashlib.sha1((args.video + str(time.time())).encode('utf-8','ignore')).hexdigest()[:8])
    proj = None; ok = False
    try:
        proj = pm.CreateProject(proj_name)
        if not proj: raise RuntimeError('CreateProject 失败: ' + proj_name)
        fstr = cr.fps_str(fps)
        mp = proj.GetMediaPool()
        ok = proj.SetSettings({'timelineResolutionWidth': str(info['width']), 'timelineResolutionHeight': str(info['height']), 'timelineOutputResolutionWidth': str(info['width']), 'timelineOutputResolutionHeight': str(info['height']), 'timelineFrameRate': fstr, 'timelinePlaybackFrameRate': fstr, 'timelineSampleRate': '48000', 'colorScienceMode': 'davinciYRGB', 'isAutoColorManage': '0', 'colorSpaceTimeline': 'Rec.709 (Scene)', 'colorSpaceInput': 'Rec.709 Gamma 2.4', 'colorSpaceOutput': 'Rec.709 (Scene)', 'perfCacheClipsLocation': r'F:\Resolve Cache\CacheClip', 'colorGalleryStillsLocation': r'F:\Resolve Cache\.gallery', 'projectMediaLocation': r'F:\Resolve Media', 'perfOptimisedMediaOn': '0', 'perfProxyMediaMode': '0', 'perfRenderCacheMode': 'none'})
        if not ok: log('警告: 部分项目设置未接受')
        ms = r.GetMediaStorage()
        added = ms.AddItemListToMediaPool([{'media': os.path.abspath(args.video)}])
        if not added: raise RuntimeError('导入媒体失败')
        item = added[0]
        tl = mp.CreateEmptyTimeline('ChairShotGrade_TL', '00:00:00:00')
        if not tl: raise RuntimeError('CreateEmptyTimeline 失败')
        proj.SetCurrentTimeline(tl)
        infos = []
        for a, b, lut in segs:
            infos.append({'mediaPoolItem': item, 'startFrame': a, 'endFrame': b, 'recordFrame': a, 'trackIndex': 1, 'mediaType': 1})
        if info['has_audio']:
            infos.append({'mediaPoolItem': item, 'startFrame': 0, 'endFrame': n, 'recordFrame': 0, 'trackIndex': 1, 'mediaType': 2})
        added_items = mp.AppendToTimeline(infos)
        if added_items is None: raise RuntimeError('AppendToTimeline 失败')
        vitems = tl.GetItemListInTrack('video', 1) or []
        log('时间线范围 %s..%s，视频项 %d' % (tl.GetStartFrame(), tl.GetEndFrame(), len(vitems)))
        # 应用 LUT：按段起点排序后与 AppendToTimeline 返回顺序对齐（按 GetStart 匹配）
        for a, b, lut in segs:
            if not lut: continue
            found = None
            for it in vitems:
                try:
                    if int(it.GetStart()) == a: found = it; break
                except Exception: continue
            if found is None: raise RuntimeError('找不到时间线片段 start=%d' % a)
            cr.apply_lut(proj, found.GetNodeGraph(), lut, 1)
            back = found.GetNodeGraph().GetLUT(1)
            if back and os.path.basename(back).lower() != os.path.basename(lut).lower(): log('  警告: LUT 回读 %s != %s' % (back, os.path.basename(lut)))
            log('  LUT applied @%.3fs: %s' % (a/fps, os.path.basename(lut)))
        if info['has_audio'] and not args.no_loudness and args.loudness is not None:
            aitems = tl.GetItemListInTrack('audio', 1) or []
            if aitems:
                nok = tl.NormalizeAudioLevel(aitems, {'normalizationMode': 'ITU-R BS.1770-4', 'targetLoudness': float(args.loudness)})
                log('响度归一化 target=%.1f -> %s' % (args.loudness, nok))
        preset, codec, fmt = CODEC_MAP[args.codec]
        if not proj.LoadRenderPreset(preset): raise RuntimeError('LoadRenderPreset 失败: ' + preset)
        if not proj.SetCurrentRenderFormatAndCodec(fmt, codec): raise RuntimeError('SetCurrentRenderFormatAndCodec 失败')
        settings = {'TargetDir': os.path.abspath(args.out_dir), 'CustomName': out_name, 'SelectAllFrames': True, 'ExportVideo': True, 'ExportAudio': bool(info['has_audio']), 'FormatWidth': info['width'], 'FormatHeight': info['height'], 'FrameRate': fstr, 'UseUniqueFilenames': False}
        if not proj.SetRenderSettings(settings): raise RuntimeError('SetRenderSettings 返回 False')
        jid = proj.AddRenderJob()
        if not jid: raise RuntimeError('AddRenderJob 失败')
        if not proj.StartRendering([jid]): raise RuntimeError('StartRendering 失败')
        status, st, dt = cr.wait_render(proj, jid, args.timeout_sec)
        log('render %s in %.1fs %s' % (status, dt, st))
        if status != 'Complete': raise RuntimeError('渲染未完成: ' + str(status))
        if not os.path.exists(out_path): raise RuntimeError('找不到渲染输出: ' + out_path)
        ff = cr.which_tool('ffmpeg', 'CHAIR_FFMPEG')
        if args.attach_cover and info.get('cover_index') is not None:
            cr.remux_attach_cover(out_path, args.video, info['cover_index'], ff); log('已嵌回源封面 + faststart')
        # 校验输出
        out_info = cr.probe(out_path)
        log('OK %dx%d %.4ffps %d frames %.3fs audio=%s size=%.1fMB elapsed=%.1fs' % (out_info['width'], out_info['height'], out_info['fps'], out_info['nf'], out_info['dur'], out_info['has_audio'], os.path.getsize(out_path)/1e6, dt))
        res = {'schema': 'chair.shot_apply.result.v1', 'ok': True, 'video': args.video, 'plan': args.plan, 'output': out_path, 'segments': len(segs), 'luts': len(lut_segs), 'audio': bool(out_info['has_audio']), 'renderSec': round(dt, 2), 'info': out_info, 'project': proj_name}
        with open(os.path.join(args.out_dir, out_name + '.apply.json'), 'w', encoding='utf-8') as f: json.dump(res, f, ensure_ascii=False, indent=1)
        return 0
    except Exception as e:
        log('ERROR:', repr(e)); traceback.print_exc()
        return 1
    finally:
        try:
            if proj is not None:
                try: pm.SaveProject()
                except Exception: pass
                if not args.keep_project:
                    if prev_name:
                        try: pm.LoadProject(prev_name)
                        except Exception: pass
                    if pm.GetCurrentProject() and pm.GetCurrentProject().GetName() == proj_name:
                        try: pm.LoadProject('Chair_4K120_Master')
                        except Exception: pass
                    try:
                        d = pm.DeleteProject(proj_name); log('删除临时项目 %s -> %s' % (proj_name, d))
                    except Exception as e: log('删除临时项目失败(可手动删):', repr(e))
                try:
                    cp = pm.GetCurrentProject()
                    if cp:
                        cp.LoadRenderPreset('Chair_4K120_HEVC_NVENC'); cp.SetCurrentRenderFormatAndCodec('mp4', 'H265_NVIDIA'); cp.SetRenderSettings({'SelectAllFrames': True, 'ExportVideo': True, 'ExportAudio': True}); pm.SaveProject()
                except Exception: pass
        except Exception: pass
if __name__ == '__main__': sys.exit(main())