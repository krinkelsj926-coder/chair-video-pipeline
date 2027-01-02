#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Chair 可选收尾：DaVinci Resolve Studio 自动调色(LUT/CDL) + 音频归一化/人声分离 + 渲染。

由 chair_resolve.ps1 调用（使用 Resolve 自带 Python + 官方脚本 API）。
每次任务新建独立测试项目并在结束后清理，不修改用户已有项目；渲染前强制重置预设并显式指定范围/导出开关，
避免 Resolve Deliver 页持久状态（Audio Only 预设、MarkIn/MarkOut、SelectAllFrames=False）污染结果。
"""
import argparse, hashlib, json, os, shutil, subprocess, sys, time, traceback

CODEC_MAP = {
    'h264': ('Chair_4K120_H264_NVENC', 'H264_NVIDIA', 'mp4'),
    'h265': ('Chair_4K120_HEVC_NVENC', 'H265_NVIDIA', 'mp4'),
    'prores': ('ProRes 422 HQ', 'ProRes422HQ', 'mov'),
}

def log(*a):
    print(*a, flush=True)

def connect():
    try:
        import DaVinciResolveScript as dvr
    except Exception as e:
        raise SystemExit('无法导入 DaVinciResolveScript：请通过 chair_resolve.ps1 或在 Resolve 脚本环境中运行。' + str(e))
    r = dvr.scriptapp('Resolve')
    if not r:
        raise SystemExit('无法连接 Resolve：请确认 DaVinci Resolve Studio 已启动并进入项目管理器/项目。')
    return r

def which_tool(name, env_key):
    p = os.environ.get(env_key) or shutil.which(name)
    if not p:
        raise SystemExit('找不到 ' + name + '（可用环境变量 ' + env_key + ' 指定，或把 ffmpeg 目录加入 PATH）。')
    return p

def ffprobe_path(path):
    p = os.environ.get('CHAIR_FFPROBE') or shutil.which('ffprobe')
    if not p:
        cand = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'tools', 'ffmpeg', 'ffprobe.exe')
        if os.path.exists(cand): p = cand
        else: raise SystemExit('找不到 ffprobe（需加入 PATH 或设置 CHAIR_FFPROBE）。')
    return p

def probe(path, allow_audio_only=False):
    fp = ffprobe_path(path)
    r = subprocess.run([fp, '-v', 'error', '-show_streams', '-show_format', '-of', 'json', path], capture_output=True, text=True, encoding='utf-8', errors='replace')
    if r.returncode != 0: raise RuntimeError('ffprobe 失败: ' + r.stderr[:300])
    j = json.loads(r.stdout); streams = j.get('streams', [])
    v = next((s for s in streams if s.get('codec_type') == 'video' and not int(s.get('disposition', {}).get('attached_pic', 0))), None)
    if not v:
        if not allow_audio_only: raise RuntimeError('未找到视频流: ' + path)
        a = next((s for s in streams if s.get('codec_type') == 'audio'), None)
        if not a: raise RuntimeError('未找到音频流: ' + path)
        return {'width': 0, 'height': 0, 'fps': 0.0, 'nf': 0, 'dur': float(j.get('format', {}).get('duration') or 0), 'has_audio': True, 'audio_ch': int(a.get('channels', 0)), 'audio_rate': int(a.get('sample_rate', 0)), 'cover_index': None, 'cover_codec': None, 'vcodec': None}
    a = next((s for s in streams if s.get('codec_type') == 'audio'), None)
    cover = next((s for s in streams if s.get('codec_type') == 'video' and int(s.get('disposition', {}).get('attached_pic', 0))), None)
    fr = v.get('avg_frame_rate') or v.get('r_frame_rate') or '0/1'
    num, den = (fr.split('/') + ['1'])[:2]; fps = float(num) / float(den) if float(den) else 0.0
    dur = float(v.get('duration') or j.get('format', {}).get('duration') or 0)
    try: nf = int(v.get('nb_frames') or 0)
    except Exception: nf = 0
    return {'width': int(v['width']), 'height': int(v['height']), 'fps': fps, 'nf': nf, 'dur': dur, 'has_audio': a is not None, 'audio_ch': int(a.get('channels', 0)) if a else 0, 'audio_rate': int(a.get('sample_rate', 0)) if a else 0, 'cover_index': int(cover['index']) if cover else None, 'cover_codec': cover.get('codec_name') if cover else None, 'vcodec': v.get('codec_name')}

def fps_str(fps):
    if abs(fps - round(fps)) < 0.005: return str(int(round(fps)))
    return ('%.3f' % fps).rstrip('0').rstrip('.')

def parse_cdl(val):
    if not val: return None
    txt = val
    if not val.strip().startswith('{'):
        with open(val, 'r', encoding='utf-8-sig') as f: txt = f.read()
    d = json.loads(txt)
    if 'NodeIndex' in d: d['NodeIndex'] = int(d['NodeIndex'])
    for k in ('Slope', 'Offset', 'Power'):
        if k in d and isinstance(d[k], (list, tuple)): d[k] = ' '.join(str(x) for x in d[k])
    return d

def apply_lut(proj, graph, lut, node):
    lut_abs = os.path.abspath(lut)
    if not os.path.exists(lut_abs): raise RuntimeError('LUT 文件不存在: ' + lut_abs)
    proj.RefreshLUTList()
    if graph.SetLUT(node, lut_abs): return 'path:' + lut_abs
    # 某些版本只接受 LUT 目录内的名字：复制到 Resolve 公共 LUT 目录后重试
    lut_dir = r'C:/ProgramData/Blackmagic Design/DaVinci Resolve/Support/LUT'
    os.makedirs(lut_dir, exist_ok=True)
    dst = os.path.join(lut_dir, os.path.basename(lut_abs))
    shutil.copy2(lut_abs, dst); proj.RefreshLUTList()
    if graph.SetLUT(node, os.path.basename(dst)): return 'installed:' + dst
    raise RuntimeError('SetLUT 失败（绝对路径与安装目录均无效）: ' + lut_abs)

def remux_attach_cover(out_path, src_path, cover_index, ffmpeg):
    tmp = out_path + '.cover.tmp.mp4'
    cmd = [ffmpeg, '-y', '-v', 'error', '-i', out_path, '-i', src_path, '-map', '0:v:0', '-map', '0:a?', '-dn', '-map', '1:%d' % cover_index, '-c', 'copy', '-disposition:v:1', 'attached_pic', '-movflags', '+faststart', tmp]
    r = subprocess.run(cmd, capture_output=True, text=True, encoding='utf-8', errors='replace')
    if r.returncode != 0 or not os.path.exists(tmp):
        try: os.remove(tmp)
        except Exception: pass
        raise RuntimeError('内嵌封面/封装失败: ' + (r.stderr or '')[:400])
    os.replace(tmp, out_path)

def faststart_remux(out_path, ffmpeg):
    tmp = out_path + '.fast.tmp.mp4'
    cmd = [ffmpeg, '-y', '-v', 'error', '-i', out_path, '-map', '0:v:0', '-map', '0:a?', '-dn', '-c', 'copy', '-movflags', '+faststart', tmp]
    r = subprocess.run(cmd, capture_output=True, text=True, encoding='utf-8', errors='replace')
    if r.returncode != 0 or not os.path.exists(tmp):
        try: os.remove(tmp)
        except Exception: pass
        raise RuntimeError('faststart 重封装失败: ' + (r.stderr or '')[:300])
    os.replace(tmp, out_path)

def wait_render(proj, jid, timeout):
    t0 = time.time(); last = -1
    while True:
        st = proj.GetRenderJobStatus(jid) or {}
        status = st.get('JobStatus'); pct = st.get('CompletionPercentage')
        if pct is not None and pct != last:
            if pct < 100: log('  render %s%%' % pct)
            last = pct
        if status in ('Complete', 'Failed', 'Cancelled'): return status, st, time.time() - t0
        if time.time() - t0 > timeout: return 'Timeout', st, time.time() - t0
        time.sleep(1.0)

def process_one(r, pm, args, in_path):
    codec_key = args.codec
    preset, codec, fmt = CODEC_MAP[codec_key]
    info = probe(in_path)
    base = os.path.splitext(os.path.basename(in_path))[0]
    os.makedirs(args.out_dir, exist_ok=True)
    suf = args.suffix if args.suffix else ('_audio' if args.audio_only else '_resolve')
    if args.audio_only:
        out_name = base + suf
        out_path = os.path.join(args.out_dir, out_name + '.wav')
        ext = '.wav'
    else:
        out_name = base + suf
        out_path = os.path.join(args.out_dir, out_name + '.' + fmt)
        ext = '.' + fmt
    if os.path.exists(out_path) and not args.force:
        raise RuntimeError('输出已存在（加 --force 覆盖）: ' + out_path)
    log('=== ' + os.path.basename(in_path) + ' -> ' + out_path + ' ===')
    log('  source %dx%d %.4ffps %d frames %.3fs audio=%s cover=%s' % (info['width'], info['height'], info['fps'], info['nf'], info['dur'], info['has_audio'], info['cover_codec']))
    h = hashlib.sha1((in_path + str(time.time())).encode('utf-8', 'ignore')).hexdigest()[:8]
    proj_name = '%s_%s_%s' % (args.project_prefix, time.strftime('%Y%m%d_%H%M%S'), h)
    proj = None
    try:
        try: prev_name = pm.GetCurrentProject().GetName()
        except Exception: prev_name = None
        proj = pm.CreateProject(proj_name)
        if not proj: raise RuntimeError('无法创建 Resolve 项目: ' + proj_name)
        fstr = fps_str(info['fps'])
        ok = proj.SetSettings({'timelineResolutionWidth': str(info['width']), 'timelineResolutionHeight': str(info['height']), 'timelineOutputResolutionWidth': str(info['width']), 'timelineOutputResolutionHeight': str(info['height']), 'timelineFrameRate': fstr, 'timelinePlaybackFrameRate': fstr, 'timelineSampleRate': '48000', 'colorScienceMode': 'davinciYRGB', 'isAutoColorManage': '0', 'colorSpaceTimeline': 'Rec.709 (Scene)', 'colorSpaceInput': 'Rec.709 Gamma 2.4', 'colorSpaceOutput': 'Rec.709 (Scene)', 'perfCacheClipsLocation': r'F:\Resolve Cache\CacheClip', 'colorGalleryStillsLocation': r'F:\Resolve Cache\.gallery', 'projectMediaLocation': r'F:\Resolve Media'})
        if not ok: raise RuntimeError('项目分辨率/帧率设置失败 (%dx%d @ %s)' % (info['width'], info['height'], fstr))
        mp = proj.GetMediaPool(); ms = r.GetMediaStorage()
        items = ms.AddItemListToMediaPool([{'media': os.path.abspath(in_path)}])
        if not items: raise RuntimeError('导入媒体失败')
        tl = mp.CreateTimelineFromClips('ChairResolve_TL', [{'mediaPoolItem': items[0]}])
        if not tl: raise RuntimeError('创建时间线失败')
        proj.SetCurrentTimeline(tl)
        log('  timeline frames %d..%d' % (tl.GetStartFrame(), tl.GetEndFrame()))
        # 调色（仅视频输出；音频模式不影响时间线）
        if not args.audio_only and (args.lut or args.cdl):
            vitems = tl.GetItemListInTrack('video', 1) or []
            if not vitems: raise RuntimeError('时间线无视频片段，无法调色')
            item = vitems[0]; g = item.GetNodeGraph()
            cdl = parse_cdl(args.cdl)
            if cdl:
                if not item.SetCDL(cdl): raise RuntimeError('SetCDL 失败: ' + repr(cdl))
                log('  CDL applied (node %s)' % cdl.get('NodeIndex', 1))
            if args.lut:
                where = apply_lut(proj, g, args.lut, args.lut_node)
                log('  LUT applied: ' + where)
        # 音频
        if info['has_audio']:
            aitems = tl.GetItemListInTrack('audio', 1) or []
            if args.loudness is not None or args.peak is not None:
                if not aitems: raise RuntimeError('时间线无音频片段，无法归一化')
                if args.loudness is not None:
                    mode = args.loudness_mode or 'ITU-R BS.1770-4'
                    opts = {'normalizationMode': mode, 'targetLoudness': float(args.loudness)}
                else:
                    mode = args.loudness_mode or 'Sample Peak Program'
                    opts = {'normalizationMode': mode, 'targetLevel': float(args.peak)}
                modes = tl.GetNormalizeAudioModes() or []
                if modes and mode not in modes: raise RuntimeError('不支持的响度模式: %s（可用: %s）' % (mode, modes))
                if not tl.NormalizeAudioLevel(aitems, opts): raise RuntimeError('音频归一化失败: ' + repr(opts))
                log('  audio normalized: ' + json.dumps(opts, ensure_ascii=False))
            if args.voice_isolation is not None:
                vi = {'isEnabled': args.voice_isolation > 0, 'amount': int(args.voice_isolation)}
                if not tl.SetVoiceIsolationState(1, vi): raise RuntimeError('SetVoiceIsolationState 失败: ' + repr(vi))
                log('  voice isolation: ' + json.dumps(vi))
        # 渲染：必须先重置预设，再显式设置全部关键状态（Resolve 渲染设置会在项目内持久化）
        if args.audio_only:
            if not proj.LoadRenderPreset('Audio Only'): raise RuntimeError('LoadRenderPreset 失败: Audio Only')
            settings = {'TargetDir': os.path.abspath(args.out_dir), 'CustomName': out_name, 'SelectAllFrames': True, 'ExportVideo': False, 'ExportAudio': True, 'AudioFormat': 'wav', 'AudioCodec': 'lpcm', 'AudioBitDepth': 24, 'AudioSampleRate': 48000, 'UseUniqueFilenames': False}
        else:
            preset_list = proj.GetRenderPresetList() or []
            use_preset = preset if preset in preset_list else ('H.265 Master' if codec_key == 'h265' else ('H.264 Master' if codec_key == 'h264' else preset))
            if not proj.LoadRenderPreset(use_preset): raise RuntimeError('LoadRenderPreset 失败: ' + use_preset)
            if not proj.SetCurrentRenderFormatAndCodec(fmt, codec): raise RuntimeError('SetCurrentRenderFormatAndCodec 失败: %s/%s' % (fmt, codec))
            settings = {'TargetDir': os.path.abspath(args.out_dir), 'CustomName': out_name, 'SelectAllFrames': True, 'ExportVideo': True, 'ExportAudio': info['has_audio'], 'FormatWidth': info['width'], 'FormatHeight': info['height'], 'FrameRate': info['fps'], 'UseUniqueFilenames': False}
            if fmt == 'mp4': settings['NetworkOptimization'] = True
            if args.prores_10bit and codec_key == 'prores': settings['EncodingProfile'] = 'HQ'
        for j in (proj.GetRenderJobList() or []):
            try: proj.DeleteRenderJob(j['JobId'])
            except Exception: pass
        if not proj.SetRenderSettings(settings): raise RuntimeError('SetRenderSettings 返回 False: ' + json.dumps(settings, ensure_ascii=False))
        jid = proj.AddRenderJob()
        if not jid: raise RuntimeError('AddRenderJob 失败')
        if not proj.StartRendering([jid]): raise RuntimeError('StartRendering 失败')
        status, st, dt = wait_render(proj, jid, args.timeout_sec)
        log('  render %s in %.2fs (%s)' % (status, dt, st))
        if status != 'Complete': raise RuntimeError('Resolve 渲染未完成: status=%s detail=%s' % (status, st))
        if not os.path.exists(out_path): raise RuntimeError('渲染完成但找不到输出文件: ' + out_path)
        # 后处理：视频输出内嵌原封面 + faststart（保持音视频流复制）
        if not args.audio_only and fmt == 'mp4':
            ffmpeg = which_tool('ffmpeg', 'CHAIR_FFMPEG')
            if args.attach_cover and info['cover_index'] is not None:
                remux_attach_cover(out_path, in_path, info['cover_index'], ffmpeg); log('  cover attached (attached_pic) + faststart')
            elif args.faststart:
                faststart_remux(out_path, ffmpeg); log('  faststart remuxed')
        # 校验输出
        oi = probe(out_path, allow_audio_only=args.audio_only)
        if args.audio_only:
            if oi['has_audio'] is False: raise RuntimeError('WAV 输出无音频流')
        else:
            if oi['width'] != info['width'] or oi['height'] != info['height']: raise RuntimeError('输出分辨率不符: %dx%d' % (oi['width'], oi['height']))
            if abs(oi['fps'] - info['fps']) > 0.02: raise RuntimeError('输出帧率不符: %.4f' % oi['fps'])
            if info['nf'] and oi['nf'] and oi['nf'] != info['nf']: raise RuntimeError('输出帧数不符: %d vs 源 %d' % (oi['nf'], info['nf']))
            if info['has_audio'] and not oi['has_audio']: raise RuntimeError('输出缺少音轨')
        res = {'input': in_path, 'output': out_path, 'ok': True, 'codec': codec_key, 'preset': preset, 'render_sec': round(dt, 2), 'source': info, 'result': oi, 'lut': args.lut, 'cdl': bool(args.cdl), 'loudness': args.loudness, 'peak': args.peak, 'voice_isolation': args.voice_isolation, 'project': proj_name}
        log('  OK %dx%d %.4ffps %d frames %.3fs audio=%s cover=%s size=%.1fMB elapsed=%.2fs' % (oi['width'], oi['height'], oi['fps'], oi['nf'], oi['dur'], oi['has_audio'], oi['cover_codec'], os.path.getsize(out_path)/1048576.0, dt))
        return res
    finally:
        if proj is not None:
            try: pm.SaveProject()
            except Exception: pass
            # 必须先切走当前项目再删除，Resolve 不允许删除正在加载的项目
            prev_proj = None
            try:
                if prev_name: prev_proj = pm.LoadProject(prev_name)
            except Exception as e: log('  warn: 读取原项目失败 %s: %s' % (prev_name, e))
            if not prev_proj and prev_name != 'Chair_4K120_Master':
                try: prev_proj = pm.LoadProject('Chair_4K120_Master')
                except Exception: prev_proj = None
            if not args.keep_project:
                try:
                    if hasattr(pm, 'DeleteProject'):
                        deleted = pm.DeleteProject(proj_name)
                        if not deleted: log('  warn: 清理项目失败 %s' % proj_name)
                except Exception as e: log('  warn: 清理项目失败 %s: %s' % (proj_name, e))
            # 恢复进入前的项目并把 Deliver 页预设重置为 Chair 视频主预设，避免把 Audio Only / 上次导出状态留给用户界面
            try:
                if prev_proj:
                    presets = prev_proj.GetRenderPresetList() or []
                    main_preset = 'Chair_4K120_HEVC_NVENC' if 'Chair_4K120_HEVC_NVENC' in presets else 'H.265 Master'
                    prev_proj.LoadRenderPreset(main_preset)
                    prev_proj.SetCurrentRenderFormatAndCodec('mp4', 'H265_NVIDIA')
                    prev_proj.SetRenderSettings({'SelectAllFrames': True, 'ExportVideo': True, 'ExportAudio': True})
                    pm.SaveProject()
            except Exception as e: log('  warn: 恢复界面预设失败: %s' % e)

def main():
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    ap = argparse.ArgumentParser(description='Chair x DaVinci Resolve Studio 可选收尾（LUT/CDL 调色、音频归一化、渲染输出 4K120）')
    ap.add_argument('--doctor', action='store_true', help='检查 Resolve 连接与渲染能力')
    ap.add_argument('--input', help='输入视频文件或目录（目录会逐文件处理）')
    ap.add_argument('--out-dir', help='输出目录')
    ap.add_argument('--codec', choices=sorted(CODEC_MAP.keys()), default='h265')
    ap.add_argument('--suffix', default=None, help='输出文件名后缀（默认 _resolve；音频默认 _audio）')
    ap.add_argument('--lut', help='LUT 文件路径（.cube 等；应用到 --lut-node）')
    ap.add_argument('--lut-node', type=int, default=1)
    ap.add_argument('--cdl', help='CDL JSON 字符串或 JSON 文件路径（NodeIndex/Slope/Offset/Power/Saturation）')
    ap.add_argument('--loudness', type=float, help='目标响度 LKFS（默认模式 ITU-R BS.1770-4），例如 -14')
    ap.add_argument('--peak', type=float, help='目标峰值 dBFS（默认模式 Sample Peak Program），例如 -1')
    ap.add_argument('--loudness-mode', help='覆盖归一化模式（见 Timeline.GetNormalizeAudioModes()）')
    ap.add_argument('--voice-isolation', type=int, help='人声分离强度 0-100（0=关闭；对话/演唱会可选，较慢）')
    ap.add_argument('--audio-only', action='store_true', help='只导出 24bit/48k WAV（不渲染视频）')
    ap.add_argument('--attach-cover', action='store_true', help='MP4 输出时把源文件的内嵌封面重新附加（attached_pic）并 faststart')
    ap.add_argument('--faststart', action='store_true', help='无封面时也做 faststart 重封装')
    ap.add_argument('--prores-10bit', action='store_true', help='ProRes 使用 10bit 配置（默认已是 HQ yuv422p10le）')
    ap.add_argument('--force', action='store_true', help='覆盖已存在输出')
    ap.add_argument('--keep-project', action='store_true', help='保留自动创建的临时项目（默认完成后删除）')
    ap.add_argument('--project-prefix', default='ChairResolve', help='自动创建项目的前缀')
    ap.add_argument('--timeout-sec', type=int, default=7200, help='单项渲染超时（秒）')
    args = ap.parse_args()
    if args.voice_isolation is not None and not (0 <= args.voice_isolation <= 100): ap.error('--voice-isolation 必须在 0-100')
    r = connect()
    pm = r.GetProjectManager()
    if args.doctor:
        try: proj_cur = pm.GetCurrentProject()
        except Exception: proj_cur = None
        out_d = {'ok': True, 'resolve_version': r.GetVersionString() if hasattr(r, 'GetVersionString') else None, 'current_project': proj_cur.GetName() if proj_cur else None}
        if proj_cur:
            try: out_d['render_formats'] = sorted((proj_cur.GetRenderFormats() or {}).keys())
            except Exception as e: out_d['render_formats_error'] = str(e)
            try: out_d['presets'] = proj_cur.GetRenderPresetList()
            except Exception as e: out_d['presets_error'] = str(e)
        print(json.dumps(out_d, ensure_ascii=False, indent=2))
        return 0
    if not args.input or not args.out_dir: ap.error('需要 --input 与 --out-dir（或使用 --doctor）')
    inputs = []
    if os.path.isdir(args.input):
        for fn in sorted(os.listdir(args.input)):
            if os.path.splitext(fn)[1].lower() in ('.mp4', '.mov', '.mkv', '.webm', '.m4v'): inputs.append(os.path.join(args.input, fn))
        if not inputs: raise SystemExit('目录内没有可处理的视频: ' + args.input)
    else:
        if not os.path.exists(args.input): raise SystemExit('输入不存在: ' + args.input)
        inputs = [args.input]
    results = []
    for inp in inputs:
        try:
            results.append(process_one(r, pm, args, inp))
        except Exception as e:
            log('  FAILED: ' + str(e))
            results.append({'input': inp, 'ok': False, 'error': str(e)})
    try:
        with open(os.path.join(args.out_dir, 'resolve_result.json'), 'w', encoding='utf-8') as f: json.dump(results, f, ensure_ascii=False, indent=2)
    except Exception: pass
    ok = sum(1 for x in results if x.get('ok')); log('SUMMARY ok=%d failed=%d' % (ok, len(results) - ok))
    return 0 if ok == len(results) else 1

if __name__ == '__main__': sys.exit(main())