#!/usr/bin/env python3
# Chair ASR helper: faster-whisper -> SRT/VTT/JSON
import argparse, json, os, sys, time, wave
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass
import numpy as np
# Make bundled NVIDIA cublas/cudnn DLLs discoverable on Windows (pip wheels live under site-packages/nvidia/*/bin)
try:
    _sp = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'tools', 'asr', 'venv', 'Lib', 'site-packages')
    for _sub in ('nvidia/cublas/bin', 'nvidia/cudnn/bin', 'nvidia/cuda_runtime/bin', 'nvidia/cuda_nvrtc/bin'):
        _d = os.path.join(_sp, _sub)
        if os.path.isdir(_d):
            os.environ['PATH'] = _d + os.pathsep + os.environ.get('PATH', '')
            try: os.add_dll_directory(_d)
            except Exception: pass
except Exception:
    pass
from faster_whisper import WhisperModel

def fmt_ts(t, sep=','):
    if t < 0: t = 0.0
    ms = int(round(float(t) * 1000.0))
    h = ms // 3600000; ms %= 3600000; m = ms // 60000; ms %= 60000; s = ms // 1000; ms %= 1000
    return f'{h:02d}:{m:02d}:{s:02d}{sep}{ms:03d}'

def write_srt(path, segs):
    with open(path, 'w', encoding='utf-8', newline='\n') as f:
        for i, s in enumerate(segs, 1):
            f.write(f'{i}\n{fmt_ts(s[0])} --> {fmt_ts(s[1])}\n{s[2]}\n\n')

def write_vtt(path, segs):
    with open(path, 'w', encoding='utf-8', newline='\n') as f:
        f.write('WEBVTT\n\n')
        for s in segs:
            f.write(f'{fmt_ts(s[0], ".")} --> {fmt_ts(s[1], ".")}\n{s[2]}\n\n')

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--input', required=True)
    ap.add_argument('--out-srt', required=True)
    ap.add_argument('--out-vtt', required=True)
    ap.add_argument('--model', default='large-v3-turbo')
    ap.add_argument('--language', default='auto')
    ap.add_argument('--task', default='transcribe', choices=['transcribe','translate'])
    ap.add_argument('--device', default='auto')
    ap.add_argument('--compute-type', default='auto')
    ap.add_argument('--beam-size', type=int, default=5)
    ap.add_argument('--no-vad', action='store_true')
    ap.add_argument('--initial-prompt', default='')
    ap.add_argument('--download-root', default='')
    ap.add_argument('--json', action='store_true')
    args = ap.parse_args()
    if args.language in ('', 'auto', 'Auto', 'AUTO'): lang = None
    else: lang = args.language
    dev = args.device; ct = args.compute_type
    if dev == 'auto':
        try:
            import ctranslate2
            dev = 'cuda' if ctranslate2.get_cuda_device_count() > 0 else 'cpu'
        except Exception: dev = 'cpu'
    if ct == 'auto': ct = 'int8_float16' if dev == 'cuda' else 'int8'
    t0 = time.time()
    kwargs = dict(device=dev, compute_type=ct)
    if args.download_root: kwargs['download_root'] = args.download_root
    try: model = WhisperModel(args.model, **kwargs)
    except Exception as e:
        if dev == 'cuda':
            dev = 'cpu'; ct = 'int8'; kwargs = dict(device=dev, compute_type=ct)
            if args.download_root: kwargs['download_root'] = args.download_root
            model = WhisperModel(args.model, **kwargs)
        else: raise
    tr_kwargs = dict(language=lang, task=args.task, beam_size=args.beam_size, vad_filter=not args.no_vad)
    if args.initial_prompt: tr_kwargs['initial_prompt'] = args.initial_prompt
    audio_in = args.input
    if args.input.lower().endswith('.wav'):
        with wave.open(args.input, 'rb') as wf:
            sr = wf.getframerate(); ch = wf.getnchannels(); sw = wf.getsampwidth(); n = wf.getnframes(); raw = wf.readframes(n)
        if sw != 2: raise RuntimeError('only 16-bit PCM wav supported, got sampwidth=' + str(sw))
        audio_in = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
        if ch > 1: audio_in = audio_in.reshape(-1, ch).mean(axis=1)
        if sr != 16000: raise RuntimeError('wav must be 16kHz, got ' + str(sr))
    segments_iter, info = model.transcribe(audio_in, **tr_kwargs)
    segs = []; lines = []
    for s in segments_iter:
        txt = (s.text or '').strip()
        if not txt: continue
        segs.append((float(s.start), float(s.end), txt)); lines.append(txt)
    write_srt(args.out_srt, segs); write_vtt(args.out_vtt, segs)
    res = dict(ok=True, language=getattr(info,'language',None), languageProbability=round(float(getattr(info,'language_probability',0.0) or 0.0),4), duration=round(float(getattr(info,'duration',0.0) or 0.0),3), cues=len(segs), model=args.model, device=dev, compute_type=ct, task=args.task, elapsedSec=round(time.time()-t0,2), outSrt=args.out_srt, outVtt=args.out_vtt, preview=' '.join(lines)[:240])
    if args.json: print(json.dumps(res, ensure_ascii=False))
    else: print(f'ASR_OK cues={len(segs)} lang={res["language"]} prob={res["languageProbability"]} sec={res["elapsedSec"]}')

if __name__ == '__main__':
    main()