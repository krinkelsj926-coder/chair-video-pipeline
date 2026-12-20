#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Chair VFI/SR temporal artifact radar (numpy only).
Reads downscaled grayscale frames from ffmpeg and flags duplicate/frozen frames,
isolated flash/ghost-like spikes, motion jerks and sustained sharpness drops.
Reports are advisory; thresholds can be tuned via CLI."""
import argparse, json, os, subprocess, sys, time
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass
import numpy as np

def run_probe(ffprobe, path):
    cmd=[ffprobe,'-v','error','-select_streams','v:0','-show_entries','stream=width,height,r_frame_rate,avg_frame_rate,codec_name:format=duration','-of','json',path]
    out=subprocess.check_output(cmd)
    j=json.loads(out.decode('utf-8','replace'))
    st=j['streams'][0]
    fr=st.get('r_frame_rate') or st.get('avg_frame_rate') or '30/1'
    if '/' in fr:
        a,b=fr.split('/')[:2]; fps=float(a)/float(b) if float(b) else 30.0
    else:
        fps=float(fr)
    return dict(width=int(st['width']),height=int(st['height']),fps=fps,codec=st.get('codec_name'),duration=float(j.get('format',{}).get('duration',0) or 0))

def fmt_time(t):
    h=int(t//3600); m=int((t%3600)//60); s=t%60
    return f'{h:02d}:{m:02d}:{s:06.3f}'

def main():
    ap=argparse.ArgumentParser()
    ap.add_argument('--video',required=True)
    ap.add_argument('--ffmpeg',default='tools/ffmpeg/ffmpeg.exe')
    ap.add_argument('--ffprobe',default='tools/ffmpeg/ffprobe.exe')
    ap.add_argument('--out',default='')
    ap.add_argument('--sample-width',type=int,default=160)
    ap.add_argument('--start',type=float,default=0.0)
    ap.add_argument('--end',type=float,default=-1.0)
    ap.add_argument('--threads',type=int,default=4)
    ap.add_argument('--dup-threshold',type=float,default=0.15)
    ap.add_argument('--dup-min-frames',type=int,default=3)
    ap.add_argument('--dup-min-seconds',type=float,default=0.10)
    ap.add_argument('--freeze-diff',type=float,default=0.03)
    ap.add_argument('--freeze-seconds',type=float,default=0.5)
    ap.add_argument('--flash-ratio',type=float,default=4.0)
    ap.add_argument('--flash-abs',type=float,default=6.0)
    ap.add_argument('--flash-luma',type=float,default=18.0)
    ap.add_argument('--blur-ratio',type=float,default=0.55)
    ap.add_argument('--blur-min-seconds',type=float,default=0.35)
    ap.add_argument('--black-thresh',type=float,default=8.0)
    ap.add_argument('--black-min-seconds',type=float,default=0.25)
    ap.add_argument('--json',action='store_true')
    a=ap.parse_args()
    ffmpeg=a.ffmpeg; ffprobe=a.ffprobe
    if not os.path.isabs(a.video) and not os.path.exists(a.video):
        print('video not found: '+a.video,file=sys.stderr); sys.exit(2)
    info=run_probe(ffprobe,a.video)
    fps=info['fps'] or 30.0
    sw=a.sample_width
    sh=max(2,int(round(sw*info['height']/info['width']/2.0))*2)
    cmd=[ffmpeg,'-v','error','-threads',str(a.threads)]
    if a.start>0: cmd += ['-ss',str(a.start)]
    if a.end>0: cmd += ['-t',str(a.end-a.start)]
    cmd += ['-i',a.video,'-an','-vf',f'scale={sw}:{sh}:flags=bilinear,format=gray','-f','rawvideo','-pix_fmt','gray','-']
    proc=subprocess.Popen(cmd,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    n=sw*sh
    means=[];stds=[];edges=[];diffs=[];prev=None;cnt=0
    t0=time.time()
    while True:
        buf=proc.stdout.read(n)
        if len(buf)<n: break
        f=np.frombuffer(buf,dtype=np.uint8).astype(np.float32).reshape(sh,sw)
        means.append(float(f.mean())); stds.append(float(f.std()))
        if sh>2 and sw>2:
            edges.append(float(np.abs(4*f[1:-1,1:-1]-f[:-2,1:-1]-f[2:,1:-1]-f[1:-1,:-2]-f[1:-1,2:]).mean()))
        else: edges.append(0.0)
        if prev is not None: diffs.append(float(np.abs(f-prev).mean()))
        else: diffs.append(0.0)
        prev=f; cnt+=1
        if cnt%2000==0:
            print(f'progress frames={cnt} elapsed={time.time()-t0:.1f}s',file=sys.stderr)
    try: proc.stdout.close(); proc.wait(timeout=5)
    except Exception: pass
    dur_frames=cnt
    if cnt==0:
        err=proc.stderr.read().decode('utf-8','replace') if proc.stderr else ''
        print('ffmpeg decode failed: '+err[:500],file=sys.stderr); sys.exit(3)
    means=np.array(means); stds=np.array(stds); edges=np.array(edges); diffs=np.array(diffs)
    base_t=a.start
    events=[]
    def tm(i): return base_t + i/fps
    # helper rolling median excluding +-2 frames around point
    def local_median(arr,i,half=15):
        lo=max(0,i-half); hi=min(len(arr),i+half+1)
        idx=np.r_[lo:max(lo,i-2), min(hi,i+3):hi]
        if len(idx)==0: return float(np.median(arr[lo:hi]))
        return float(np.median(arr[idx]))
    # 1) duplicate runs / freezes
    dup_thr=a.dup_threshold
    runs=[]; i=1
    while i<cnt:
        if diffs[i] < dup_thr:
            j=i
            while j+1<cnt and diffs[j+1] < dup_thr: j+=1
            length=j-i+1
            if length>=a.dup_min_frames and length/fps >= a.dup_min_seconds:
                runs.append((i,j,length,float(np.mean(diffs[i:j+1]))))
            i=j+1
        else: i+=1
    freeze_min=max(1,int(round(a.freeze_seconds*fps)))
    dup_reported=set()
    for (i,j,length,md) in runs:
        if length>=freeze_min and md < a.freeze_diff*2:
            events.append(dict(type='freeze',startFrame=i,endFrame=j,start=tm(i),end=tm(j+1),duration=length/fps,value=round(md,4),note='identical/near-identical frames (possible missing interpolation or real still)'))
            for k in range(i,j+1): dup_reported.add(k)
        else:
            events.append(dict(type='duplicate_run',startFrame=i,endFrame=j,start=tm(i),end=tm(j+1),duration=length/fps,value=round(md,4),note='consecutive near-identical frames'))
            for k in range(i,j+1): dup_reported.add(k)
    # 2) flash / isolated spike
    flash_ratio=a.flash_ratio; flash_abs=a.flash_abs; flash_luma=a.flash_luma
    for i in range(2,cnt-2):
        if i in dup_reported: continue
        mprev=local_median(diffs,i); medge=local_median(edges,i)
        if i>=3 and i+3<cnt and diffs[i] > max(flash_abs, flash_ratio*mprev) and diffs[i+1] > max(flash_abs, flash_ratio*mprev):
            lum=abs(means[i]-0.5*(means[i-1]+means[i+1]))
            if lum>=flash_luma and diffs[i+1] < diffs[i]*1.8 and diffs[i-1] < max(1.5, diffs[i]*0.45) and diffs[i+2] < max(1.5, diffs[i+1]*0.45):
                events.append(dict(type='flash_or_ghost_frame',frame=i,start=tm(i),end=tm(i+1),luma_jump=round(float(lum),2),diff_in=round(float(diffs[i]),2),diff_out=round(float(diffs[i+1]),2),note='isolated luma spike between neighbors; verify ghosting/brightness pop'))
    # 3) motion jerk / drop: high one-sided diff relative to neighbors
    for i in range(2,cnt-2):
        if i in dup_reported: continue
        m=local_median(diffs,i)
        if diffs[i] > max(15.0, 6.0*m) and diffs[i+1] < diffs[i]*0.35 and diffs[i-1] < max(2.0, diffs[i]*0.4) and abs(means[i]-means[i-1]) < 12.0 and abs(means[i+1]-means[i]) < 12.0:
            events.append(dict(type='motion_jerk',frame=i,start=tm(i),diff_in=round(float(diffs[i]),2),diff_out=round(float(diffs[i+1]),2),note='single-frame motion discontinuity without luma cut (possible bad warp/drop)'))
    # 4) sharpness collapse runs
    blur_min=max(2,int(round(a.blur_min_seconds*fps)))
    flagged=np.zeros(cnt,bool)
    ratios=np.zeros(cnt)
    for i in range(2,cnt-2):
        med=local_median(edges,i,half=max(30,int(round(fps*1.5))))
        if med>0.3 and means[i] >= max(15.0, a.black_thresh*1.5) and stds[i] > 3.0:
            ratios[i]=edges[i]/med
            if ratios[i] < a.blur_ratio: flagged[i]=True
    i=0
    while i<cnt:
        if flagged[i]:
            j=i
            while j+1<cnt and flagged[j+1]: j+=1
            if j-i+1>=blur_min:
                events.append(dict(type='sharpness_drop',startFrame=i,endFrame=j,start=tm(i),end=tm(j+1),duration=(j-i+1)/fps,min_ratio=round(float(ratios[i:j+1].min()),3),note='sustained edge-energy drop vs local baseline; possible blur/low-detail interpolation or SR smoothing'))
            i=j+1
        else: i+=1
    # 5) black runs
    is_black=means < a.black_thresh
    i=0
    while i<cnt:
        if is_black[i]:
            j=i
            while j+1<cnt and is_black[j+1]: j+=1
            if j-i+1>=max(2,int(round(a.black_min_seconds*fps))) and i>1 and j<cnt-2:
                events.append(dict(type='black_run',startFrame=i,endFrame=j,start=tm(i),end=tm(j+1),duration=(j-i+1)/fps,mean_luma=round(float(means[i:j+1].mean()),2)))
            i=j+1
        else: i+=1
    # scene cut count
    cuts=0
    for i in range(2,cnt-2):
        m=local_median(diffs,i)
        if diffs[i] > max(12.0, 5.0*m) and abs(means[i]-means[i-1]) >= 12.0 and diffs[i+1] > max(4.0, 2.5*m): cuts+=1
    events.sort(key=lambda e:(e.get('start',0),e.get('type','')))
    counts={}
    for e in events: counts[e['type']]=counts.get(e['type'],0)+1
    warn_types=['flash_or_ghost_frame','motion_jerk','sharpness_drop','duplicate_run']
    verdict='warning' if any(counts.get(k,0)>0 for k in warn_types) else 'clean'
    res=dict(schema='chair.vfi_qc.v1',video=os.path.abspath(a.video),probe=info,analysis=dict(sampleWidth=sw,sampleHeight=sh,frames=int(cnt),fps=round(fps,3),seconds=round(cnt/fps,3),start=a.start,elapsed=round(time.time()-t0,2)),thresholds=dict(dup=a.dup_threshold,dupMinFrames=a.dup_min_frames,freezeDiff=a.freeze_diff,freezeSeconds=a.freeze_seconds,flashRatio=a.flash_ratio,flashAbs=a.flash_abs,flashLuma=a.flash_luma,blurRatio=a.blur_ratio,blurMinSeconds=a.blur_min_seconds,blackThresh=a.black_thresh,dupMinSeconds=a.dup_min_seconds,blackMinSeconds=a.black_min_seconds),verdict=verdict,counts=counts,sceneCutCandidates=cuts,events=events)
    outdir=os.path.dirname(os.path.abspath(a.video)) if not a.out else a.out
    if a.out and not a.out.lower().endswith('.json'):
        os.makedirs(a.out,exist_ok=True); outdir=a.out
    base=os.path.splitext(os.path.basename(a.video))[0]
    jp=os.path.join(outdir,base+'_vfi_qc.json') if not (a.out and a.out.lower().endswith('.json')) else a.out
    with open(jp,'w',encoding='utf-8') as f: json.dump(res,f,ensure_ascii=False,indent=1)
    md=['# 补帧/超分伪影体检报告','',f'- 视频: {res["video"]}',f'- 规格: {info["width"]}x{info["height"]} @ {fps:.3f} fps',f'- 分析: {cnt} 帧 / {cnt/fps:.1f}s（缩小到 {sw}x{sh} 灰度）',f'- 结论: {verdict}；可疑项 {counts}',f'- 场景切换候选: {cuts} 个','']
    if events:
        md += ['| 类型 | 时间 | 时长 | 详情 |','|---|---|---|---|']
        for e in events:
            md.append(f'| {e["type"]} | {fmt_time(e.get("start",0))} | {e.get("duration",0):.2f}s | {json.dumps({k:v for k,v in e.items() if k not in ("type","start","end","startFrame","endFrame","duration","note")},ensure_ascii=False)} {e.get("note","")} |')
    else:
        md.append('未发现可疑项（也可调整阈值复测；分析为缩小灰度代理，不替代目视抽检）。')
    mp=os.path.join(os.path.dirname(jp),base+'_vfi_qc.md')
    with open(mp,'w',encoding='utf-8') as f: f.write('\n'.join(md)+'\n')
    if a.json:
        print(json.dumps(res,ensure_ascii=False,indent=1))
    else:
        print(f'VFI_QC verdict={verdict} frames={cnt} seconds={cnt/fps:.1f} counts={counts} report={mp}')

if __name__=='__main__':
    main()
