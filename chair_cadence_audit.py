#!/usr/bin/env python3
"""Chair full-film cadence audit (read-only source scan; optional meta update).
Schema: chair.cadence_audit.v1. Detects freeze-then-jump cadence anomalies using
full-frame-rate 160x90 luma frame differences with a rolling median baseline."""
import argparse, json, math, os, subprocess, sys, time
from datetime import datetime
import numpy as np
SCHEMA='chair.cadence_audit.v1'
def now(): return datetime.now().strftime('%Y-%m-%d %H:%M:%S')
def probe(path, ffprobe):
    r=subprocess.run([ffprobe,'-v','error','-select_streams','v:0','-show_entries','stream=width,height,r_frame_rate,avg_frame_rate,nb_frames,duration,codec_name:format=duration,size','-of','json',path],capture_output=True,text=True,encoding='utf-8')
    if r.returncode!=0: raise RuntimeError('ffprobe failed: '+r.stderr[-200:])
    j=json.loads(r.stdout); st=(j.get('streams') or [{}])[0]; fmt=j.get('format') or {}
    def rate(s):
        try:
            a,b=s.split('/'); return float(a)/float(b) if float(b) else 0.0
        except Exception: return 0.0
    fps=rate(st.get('r_frame_rate') or '') or rate(st.get('avg_frame_rate') or '') or 30.0
    return dict(width=int(st.get('width') or 0), height=int(st.get('height') or 0), codec=st.get('codec_name'), fps=round(fps,4), frames=int(st.get('nb_frames') or 0), duration=round(float(st.get('duration') or fmt.get('duration') or 0),3), size=int(fmt.get('size') or 0))
def scan(path, ffmpeg, W=160, H=90):
    FRAME=W*H*3//2; YSIZE=W*H
    def run(cmd):
        t0=time.time(); p=subprocess.Popen(cmd,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=FRAME*16)
        diffs=[]; means=[]; prev=None; n=0; buf=b''
        while True:
            chunk=p.stdout.read(FRAME*64)
            if not chunk: break
            buf+=chunk; k=len(buf)//FRAME
            for j in range(k):
                off=j*FRAME; y=np.frombuffer(buf,dtype=np.uint8,count=YSIZE,offset=off).reshape(H,W).astype(np.int16); means.append(float(y.mean()))
                if prev is not None: diffs.append(float(np.abs(y-prev).mean()))
                prev=y; n+=1
            buf=buf[k*FRAME:]
        err=p.stderr.read().decode('utf-8','replace'); rc=p.wait()
        return dict(frames=n,rc=rc,err=err[-400:],sec=round(time.time()-t0,1),diffs=np.asarray(diffs,dtype=np.float32),means=np.asarray(means,dtype=np.float32))
    cmd=[ffmpeg,'-hide_banner','-v','error','-hwaccel','cuda','-hwaccel_output_format','cuda','-i',path,'-an','-vf',f'scale_cuda={W}:{H},hwdownload,format=nv12','-f','rawvideo','-pix_fmt','nv12','-']
    r=run(cmd)
    if r['rc']==0 and r['frames']>1: r['decode']='cuda'; return r
    cmd2=[ffmpeg,'-hide_banner','-v','error','-i',path,'-an','-vf',f'scale={W}:{H}:flags=area,format=yuv420p','-f','rawvideo','-pix_fmt','yuv420p','-']
    r2=run(cmd2); r2['decode']='sw'; r2['cuda_err']=r['err']; return r2
def rolling_median(d, win=61):
    n=len(d); h=win//2
    if n==0: return np.zeros(0,dtype=np.float32)
    pad=np.pad(d.astype(np.float32), (h,h), mode='edge')
    if win%2==0: win+=1; h=win//2; pad=np.pad(d.astype(np.float32),(h,h),mode='edge')
    sw=np.lib.stride_tricks.sliding_window_view(pad, win)
    return np.median(sw, axis=1).astype(np.float32)
def detect(d, fps, ratio=4.0):
    n=len(d)
    if n<8: return [], []
    med=rolling_median(d,61); low_abs=0.35; low_ratio=0.12; min_motion=0.30; min_run=3; look=int(math.ceil(ratio))+4; jump_abs=3.5; jump_ratio=1.8; peak_abs=4.0; peak_ratio=2.0
    low=(d<=low_abs)&(d<=low_ratio*med)&(med>=min_motion)
    events=[]; i=0
    while i<n:
        if low[i]:
            j=i
            while j+1<n and low[j+1]: j+=1
            run_len=j-i+1
            if run_len>=min_run:
                best=None
                for k in range(i+run_len, min(n, j+1+look)):
                    if d[k]>=jump_abs and med[k]>=min_motion and (d[k]>=jump_ratio*med[k] or (d[k]>=peak_abs and d[k]>=peak_ratio*med[k])):
                        if best is None or d[k]>d[best]: best=k
                if best is not None:
                    events.append(dict(kind='freeze_then_jump', start_sec=round((i+1)/fps,4), end_sec=round((j+1)/fps,4), jump_sec=round((best+1)/fps,4), low_frames=int(run_len), low_mean=round(float(d[i:j+1].mean()),4), jump_peak=round(float(d[best]),4), local_med=round(float(med[best]),4), jump_ratio=round(float(d[best]/max(med[best],1e-3)),3)))
            i=j+1
        else: i+=1
    stat=[]; min_static=max(6,int(round(2*ratio))); i=0
    while i<n:
        if d[i]<=low_abs:
            j=i
            while j+1<n and d[j+1]<=low_abs: j+=1
            if j-i+1>=min_static: stat.append(dict(start_sec=round((i+1)/fps,4), end_sec=round((j+1)/fps,4), frames=int(j-i+1), mean_diff=round(float(d[i:j+1].mean()),4)))
            i=j+1
        else: i+=1
    return events, stat
def find_period(ts):
    if len(ts)<5: return None
    ts=np.array(sorted(ts),dtype=float); gaps=np.diff(ts); cands=set()
    for g in gaps:
        for m in (1,2,3,4):
            p=g/m
            if 0.4<=p<=30.0: cands.add(round(float(p),3))
    best=None
    for p in sorted(cands, reverse=True):
        tol=max(0.05,0.08*p); ang=2*math.pi*ts/p; ph=math.atan2(np.sin(ang).mean(), np.cos(ang).mean()); phase=(ph/(2*math.pi))*p % p
        res=np.abs(((ts-phase+p/2)%p)-p/2); score=float((res<=tol).mean())
        if score>=0.85:
            cand=dict(period=round(float(p),3), aligned_fraction=round(score,3), phase=round(float(phase),3), median_residual=round(float(np.median(res)),3))
            if best is None or p>best['period']+1e-9: best=cand
    return best
def merge_windows(events, buf_sec):
    ws=[]
    for e in events:
        a=max(0.0,e['start_sec']-buf_sec); b=e['jump_sec']+buf_sec; ws.append([round(a,3),round(b,3)])
    ws.sort(); out=[]
    for a,b in ws:
        if out and a<=out[-1][1]+0.02: out[-1][1]=max(out[-1][1],b)
        else: out.append([a,b])
    return out
def update_meta(meta_file, section):
    if not meta_file or not os.path.exists(meta_file): return None
    try:
        with open(meta_file,'r',encoding='utf-8-sig') as f: meta=json.load(f)
    except Exception as e:
        return 'meta read error: '+str(e)[:120]
    q=meta.get('quality')
    if not isinstance(q,dict): q={}; meta['quality']=q
    q['cadenceAudit']=section
    tmp=meta_file+'.cad.tmp'
    with open(tmp,'w',encoding='utf-8') as f: json.dump(meta,f,ensure_ascii=False,indent=2)
    os.replace(tmp, meta_file)
    return None
def main():
    ap=argparse.ArgumentParser(description='Chair full-film cadence audit (read-only)')
    ap.add_argument('--video', required=True); ap.add_argument('--out-dir', default=''); ap.add_argument('--meta-file', default='')
    ap.add_argument('--ffmpeg', default=''); ap.add_argument('--ffprobe', default=''); ap.add_argument('--json', action='store_true'); ap.add_argument('--min-events-warn', type=int, default=1)
    a=ap.parse_args()
    root=os.path.dirname(os.path.abspath(__file__))
    ffmpeg=a.ffmpeg or os.path.join(root,'tools','ffmpeg','ffmpeg.exe'); ffprobe=a.ffprobe or os.path.join(root,'tools','ffmpeg','ffprobe.exe')
    if not os.path.exists(a.video): print('video not found: '+a.video, file=sys.stderr); return 2
    out_dir=a.out_dir or os.path.join(os.path.dirname(a.video),'quality_gate')
    os.makedirs(out_dir, exist_ok=True)
    base=os.path.splitext(os.path.basename(a.video))[0]
    json_path=os.path.join(out_dir, base+'_cadence_audit.json'); md_path=os.path.join(out_dir, base+'_cadence_audit.md')
    started=now(); t0=time.time()
    try:
        info=probe(a.video, ffprobe); fps=float(info['fps'] or 30.0); ratio=4.0 if fps>=60 else (2.0 if fps>=40 else 1.0)
        scanr=scan(a.video, ffmpeg); d=scanr['diffs']; means=scanr['means']; frames=int(scanr['frames'])
        if scanr['rc']!=0 or frames<2: raise RuntimeError('decode failed rc=%s frames=%s err=%s' % (scanr['rc'], frames, scanr.get('err') or scanr.get('cuda_err','')[:200]))
        events, stat=detect(d, fps, ratio); period=find_period([e['start_sec'] for e in events]) if len(events)>=5 else None
        buf_frames=max(12,int(round(3*ratio))); buf_sec=buf_frames/fps; windows=merge_windows(events, buf_sec)
        for e in events:
            e['window']=[round(max(0.0,e['start_sec']-buf_sec),3), round(e['jump_sec']+buf_sec,3)]
        risk='clean'; reasons=[]
        if len(events)>=5 and period: risk='A_periodic'; reasons.append('periodic freeze-jump every ~%ss (aligned %.0f%%)' % (period['period'], period['aligned_fraction']*100))
        elif len(events)>=1: risk='C_isolated_candidates'; reasons.append('%d freeze-then-jump candidate(s) (auto triage; inspect windows)' % len(events))
        else: reasons.append('no freeze-then-jump candidates')
        summary=dict(frames=frames, durationSec=round(frames/fps,3), fps=round(fps,3), ratio=ratio, medianDiff=round(float(np.median(d)),4), meanDiff=round(float(d.mean()),4), events=len(events), longStatic=len(stat), periodic=period, windows=len(windows), bufferFrames=buf_frames, risk=risk, reasons=reasons, decode=scanr.get('decode','cuda'), scanSec=round(float(scanr['sec']),1), totalSec=round(time.time()-t0,1), sourceFramesInfo=info.get('frames',0))
        result=dict(schema=SCHEMA, generatedAt=now(), video=os.path.abspath(a.video), info=info, summary=summary, events=events, longStatic=stat, windows=windows, report=md_path, json=json_path)
        with open(json_path,'w',encoding='utf-8') as f: json.dump(result,f,ensure_ascii=False,indent=1)
        lines=['# Chair 全片节奏审计','',f'- 视频：`{a.video}`',f'- 规格：{info["width"]}x{info["height"]} @ {info["fps"]} fps，{info["frames"]} 帧，{info["duration"]}s，{info["codec"]}',f'- 扫描：{frames} 帧，{summary["scanSec"]}s，解码={summary["decode"]}，中位帧差={summary["medianDiff"]}',f'- 判定：**{risk}** — {"; ".join(reasons)}',f'- 事件：freeze_then_jump {len(events)} 处；long_static {len(stat)} 段；缓冲窗口 {len(windows)} 个（每处前后 ±{buf_frames} 帧 ≈ {round(buf_sec,3)}s）','', '## 疑似卡顿窗口（自动初筛，需抽看确认）','', '| # | 起始 | 结束 | 缓冲窗口 | 低差异帧 | 低均差 | 突跳峰 | 倍数 |','|---:|---:|---:|---|---:|---:|---:|---:|']
        for i,e in enumerate(events): lines.append('| %d | %.3f | %.3f | %.3f–%.3f | %d | %.3f | %.3f | %.2fx |' % (i, e['start_sec'], e['jump_sec'], e['window'][0], e['window'][1], e['low_frames'], e['low_mean'], e['jump_peak'], e['jump_ratio']))
        if not events: lines.append('| - | - | - | - | - | - | - | - |')
        lines += ['', '说明：审计只读扫描，不改视频；事件仅为自动初筛（自然定格/硬切/闪白也可触发），请先按窗口抽帧或看片确认；重大改动前保留备份。', '']
        with open(md_path,'w',encoding='utf-8') as f: f.write('\n'.join(lines))
        meta_sec=dict(status='done', schema=SCHEMA, risk=risk, events=len(events), longStatic=len(stat), windows=len(windows), period=period, medianDiff=summary['medianDiff'], frames=frames, durationSec=summary['durationSec'], bufferFrames=buf_frames, report=md_path, json=json_path, scannedAt=now(), reasons=reasons)
        merr=update_meta(a.meta_file, meta_sec)
        if merr: result['metaUpdateError']=merr; meta_sec['metaUpdateError']=merr
        out=dict(schema=SCHEMA, ok=True, risk=risk, events=len(events), longStatic=len(stat), windows=len(windows), frames=frames, durationSec=summary['durationSec'], report=md_path, json=json_path, metaUpdated=(merr is None and bool(a.meta_file)), summary=summary)
        print(json.dumps(out,ensure_ascii=False)); return 0
    except Exception as e:
        err=dict(schema=SCHEMA, ok=False, risk='error', events=0, error=str(e)[:500], scannedAt=now())
        try:
            with open(json_path,'w',encoding='utf-8') as f: json.dump(err,f,ensure_ascii=False,indent=1)
            merr=update_meta(a.meta_file, dict(status='error', schema=SCHEMA, error=str(e)[:500], scannedAt=now(), json=json_path))
        except Exception: pass
        print(json.dumps(err,ensure_ascii=False)); return 1
if __name__=='__main__': sys.exit(main())