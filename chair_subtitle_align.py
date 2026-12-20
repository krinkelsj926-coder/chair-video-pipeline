#!/usr/bin/env python3
# Chair subtitle <-> speech alignment QC using faster-whisper speech segment timestamps
import argparse, json, os, re, sys, time
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass
import numpy as np
try:
    _sp = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'tools', 'asr', 'venv', 'Lib', 'site-packages')
    for _sub in ('nvidia/cublas/bin', 'nvidia/cudnn/bin', 'nvidia/cuda_runtime/bin', 'nvidia/cuda_nvrtc/bin'):
        _d = os.path.join(_sp, _sub)
        if os.path.isdir(_d):
            os.environ['PATH'] = _d + os.pathsep + os.environ.get('PATH', '')
            try: os.add_dll_directory(_d)
            except Exception: pass
except Exception: pass
from faster_whisper import WhisperModel

def parse_srt_ts(s):
    m = re.match(r'(\d+):(\d+):(\d+)[,.](\d+)', s.strip())
    if not m: return None
    h,mi,se,ms = m.groups(); return int(h)*3600+int(mi)*60+int(se)+int(ms.ljust(3,'0')[:3])/1000.0
def fmt_srt_ts(t):
    t=max(0.0,t); ms=int(round(t*1000)); h=ms//3600000; ms%=3600000; mi=ms//60000; ms%=60000; se=ms//1000; ms%=1000
    return f'{h:02d}:{mi:02d}:{se:02d},{ms:03d}'
def parse_ass_ts(s):
    m = re.match(r'(\d+):(\d+):(\d+)\.(\d+)', s.strip())
    if not m: return None
    h,mi,se,cs = m.groups(); return int(h)*3600+int(mi)*60+int(se)+int(cs.ljust(2,'0')[:2])/100.0
def fmt_ass_ts(t):
    t=max(0.0,t); cs=int(round(t*100)); h=cs//360000; cs%=360000; mi=cs//6000; cs%=6000; se=cs//100; cs%=100
    return f'{h}:{mi:02d}:{se:02d}.{cs:02d}'
def clean_text(t):
    t=re.sub(r'\{[^}]*\}','',t); t=re.sub(r'<[^>]+>','',t); t=t.replace('\\N',' ').replace('\\n',' '); return re.sub(r'\s+',' ',t).strip()
def load_cues(path):
    raw=open(path,'r',encoding='utf-8-sig',errors='replace').read().splitlines()
    ext=os.path.splitext(path)[1].lower(); cues=[]
    if ext=='.ass' or any(l.strip()=='[Events]' for l in raw[:40]):
        fmt=None; in_events=False
        for line in raw:
            s=line.strip()
            if s.startswith('['): in_events = s.lower()=='[events]'; continue
            if not in_events: continue
            if s.lower().startswith('format:'): fmt=[x.strip().lower() for x in s.split(':',1)[1].split(',')]; continue
            if s.lower().startswith('dialogue:') and fmt:
                parts=s.split(':',1)[1].split(',',len(fmt)-1)
                if len(parts)<len(fmt): continue
                d=dict(zip(fmt,parts)); st=parse_ass_ts(d.get('start','')); en=parse_ass_ts(d.get('end','')); txt=clean_text(d.get('text',''))
                if st is not None and en is not None and txt: cues.append((st,en,txt))
    else:
        i=0; n=len(raw)
        while i<n:
            line=raw[i].strip()
            if '-->' in line:
                a,b=line.split('-->',1); st=parse_srt_ts(a); en=parse_srt_ts(b.split()[0]) if b.strip() else None
                j=i+1; text=[]
                while j<n and raw[j].strip()!='' and '-->' not in raw[j]: text.append(raw[j].strip()); j+=1
                txt=clean_text(' '.join(text))
                if st is not None and en is not None and txt: cues.append((st,en,txt))
                i=j; continue
            i+=1
    return cues
def merge_intervals(iv, gap=0.12):
    if not iv: return []
    iv=sorted(iv); out=[list(iv[0])]
    for s,e in iv[1:]:
        if s <= out[-1][1]+gap: out[-1][1]=max(out[-1][1],e)
        else: out.append([s,e])
    return [(a,b) for a,b in out]
def overlap(a,b,ivs):
    tot=0.0
    for s,e in ivs:
        if e<=a: continue
        if s>=b: break
        tot += max(0.0, min(b,e)-max(a,s))
    return tot
def score_shift(cues, speech, delta):
    tot=0.0; dur=0.0
    for st,en,_ in cues:
        d=max(0.001,en-st); tot += overlap(st+delta,en+delta,speech); dur += d
    return (tot/dur) if dur>0 else 0.0
def load_wav(path):
    import wave
    with wave.open(path,'rb') as wf:
        sr=wf.getframerate(); ch=wf.getnchannels(); sw=wf.getsampwidth(); raw=wf.readframes(wf.getnframes())
    if sw!=2: raise RuntimeError('only 16-bit PCM wav supported')
    a=np.frombuffer(raw,dtype=np.int16).astype(np.float32)/32768.0
    if ch>1: a=a.reshape(-1,ch).mean(axis=1)
    if sr!=16000: raise RuntimeError('wav must be 16kHz')
    return a
def shift_file(path, cues, delta, out):
    ext=os.path.splitext(path)[1].lower(); raw=open(path,'r',encoding='utf-8-sig',errors='replace').read()
    if ext=='.ass':
        lines=raw.splitlines(); in_ev=False; fmt=None; ci=0; outl=[]
        for line in lines:
            s=line.strip()
            if s.startswith('['): in_ev = s.lower()=='[events]'; outl.append(line); continue
            if in_ev and s.lower().startswith('format:'): fmt=[x.strip().lower() for x in s.split(':',1)[1].split(',')]; outl.append(line); continue
            if in_ev and s.lower().startswith('dialogue:') and fmt and ci < len(cues):
                orig=line; prefix,rest=line.split(':',1); parts=rest.split(',',len(fmt)-1); d=dict(zip(fmt,parts)); st=parse_ass_ts(d.get('start','')); en=parse_ass_ts(d.get('end',''))
                if st is not None and en is not None and clean_text(d.get('text','')): 
                    # map to cue by order (only cues with text were stored)
                    d[fmt[[k.lower() for k in fmt].index('start')]]=fmt_ass_ts(st+delta); d[fmt[[k.lower() for k in fmt].index('end')]]=fmt_ass_ts(en+delta)
                    parts=[d[k] for k in fmt]; outl.append(prefix+':'+','.join(parts)); ci+=1; continue
            outl.append(line)
        open(out,'w',encoding='utf-8',newline='').write('\n'.join(outl)+'\n'); return
    lines=raw.splitlines(); outl=[]; i=0; ci=0
    while i < len(lines):
        line=lines[i]
        if '-->' in line and ci < len(cues):
            st,en,txt=cues[ci]; a,b=line.split('-->',1); tail=b.strip().split()
            suffix=(' '+tail[1]) if len(tail)>1 else ''
            sep=',' if ext=='.srt' else '.'
            def f(t):
                t=max(0.0,t); ms=int(round(t*1000)); h=ms//3600000; ms%=3600000; mi=ms//60000; ms%=60000; se=ms//1000; ms%=1000; return f'{h:02d}:{mi:02d}:{se:02d}'+sep+f'{ms:03d}'
            outl.append(f(st+delta)+' --> '+f(en+delta)+suffix); ci+=1; i+=1; continue
        outl.append(line); i+=1
    open(out,'w',encoding='utf-8',newline='').write('\n'.join(outl)+'\n')
def main():
    ap=argparse.ArgumentParser(); ap.add_argument('--wav',required=True); ap.add_argument('--subtitle',required=True); ap.add_argument('--model',default='small'); ap.add_argument('--language',default='auto'); ap.add_argument('--device',default='auto'); ap.add_argument('--compute-type',default='auto'); ap.add_argument('--download-root',default=''); ap.add_argument('--write-shifted',default=''); ap.add_argument('--json',action='store_true')
    args=ap.parse_args(); t0=time.time()
    cues=load_cues(args.subtitle)
    if not cues: raise RuntimeError('no subtitle cues parsed')
    dev=args.device; ct=args.compute_type
    if dev=='auto':
        try:
            import ctranslate2; dev='cuda' if ctranslate2.get_cuda_device_count()>0 else 'cpu'
        except Exception: dev='cpu'
    if ct=='auto': ct='int8_float16' if dev=='cuda' else 'int8'
    kw=dict(device=dev,compute_type=ct)
    if args.download_root: kw['download_root']=args.download_root
    try: model=WhisperModel(args.model,**kw)
    except Exception:
        if dev=='cuda': dev='cpu'; ct='int8'; kw=dict(device=dev,compute_type=ct); model=WhisperModel(args.model,**kw)
        else: raise
    audio=load_wav(args.wav); lang=None if args.language.lower() in ('auto','') else args.language
    it,info=model.transcribe(audio,language=lang,task='transcribe',beam_size=5,vad_filter=True,condition_on_previous_text=False,word_timestamps=False)
    segs=[]
    for s in it:
        txt=(s.text or '').strip()
        if txt: segs.append((float(s.start),float(s.end),txt))
    speech=merge_intervals([(a,b) for a,b,_ in segs])
    speechDur=sum(b-a for a,b in speech); cueDur=sum(max(0.001,e-s) for s,e,_ in cues)
    matched=sum(1 for s,e,_ in cues if overlap(s,e,speech) >= min(0.25, 0.2*(e-s)))
    coverage=matched/len(cues)
    speechCover=sum(overlap(s,e,speech) for s,e,_ in cues)/max(speechDur,0.001)
    grid=np.arange(-8.0,8.001,0.05); scores=[score_shift(cues,speech,d) for d in grid]; bi=int(np.argmax(scores)); best=float(grid[bi]); scoreBest=float(scores[bi]); score0=float(score_shift(cues,speech,0.0));
    # prefer smallest |shift| among near-best
    if scoreBest-score0 < 1e-6: best=0.0
    med_off=0.0
    if matched>0:
        offs=[]
        for s,e,_ in cues:
            ov=overlap(s+best,e+best,speech)
            if ov>0: offs.append(0.0)
        med_off=0.0
    issues=[]; verdict='ok'; shift_suspected=(abs(best)>=0.35 and (scoreBest-score0)>=0.08 and (scoreBest-score0)/max(score0,0.05)>=0.10)
    if speechDur<0.5: verdict='unknown'; issues.append(dict(type='no_speech_detected',severity='info',message='ASR 未识别到对白，无法做语音对齐（可能纯音乐/无对白/语言不符）'))
    else:
        if shift_suspected: verdict='warning'; issues.append(dict(type='timeline_shift_suspected',severity='warn',message='字幕整体与语音存在时间偏移，建议平移 %.2f 秒（当前对齐分 %.2f → 平移后 %.2f）' % (best,score0,scoreBest),suggestedShiftSec=round(best,2),scoreNow=round(score0,3),scoreShifted=round(scoreBest,3)))
        if coverage < 0.35: verdict='warning'; issues.append(dict(type='low_speech_alignment',severity='warn',message='只有 %.0f%% 的字幕与识别出的语音重叠，字幕可能漏句、语言不匹配或时间轴错位' % (coverage*100),coverage=round(coverage,3)))
    res=dict(schema='chair.subtitle_align.v1',subtitle=args.subtitle,wav=args.wav,language=getattr(info,'language',None),languageProbability=round(float(getattr(info,'language_probability',0) or 0),4),model=args.model,device=dev,computeType=ct,cues=len(cues),speechSegments=len(segs),speechSeconds=round(speechDur,2),coverage=round(coverage,3),speechCoverage=round(speechCover,3),scoreAtZero=round(score0,4),scoreAtBest=round(scoreBest,4),bestShiftSec=round(best,2),verdict=verdict,issues=issues,asrPreview=' '.join(t for _,_,t in segs)[:240],elapsedSec=round(time.time()-t0,2))
    if args.write_shifted and abs(best)>0.001:
        shift_file(args.subtitle,cues,best,args.write_shifted); res['shiftedSubtitle']=args.write_shifted
    if args.json: print(json.dumps(res,ensure_ascii=False))
    else: print('SUB_ALIGN verdict=%s cues=%d coverage=%.0f%% bestShift=%.2fs' % (verdict,len(cues),coverage*100,best))
if __name__=='__main__': main()