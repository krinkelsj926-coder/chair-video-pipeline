# -*- coding: utf-8 -*-
import argparse, os, re, sys, json, time, threading, subprocess, datetime
from concurrent.futures import ThreadPoolExecutor
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception: pass
ROOT = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(ROOT, 'chair_mobile.ps1')
SUFFIX = {'standard120':'_mobile120.mp4','lite':'_mobile_lite.mp4','uhd':'_mobile_uhd.mp4','standard':'_mobile.mp4'}
NON_SOURCE = re.compile(r'(_BAD|_mobile(\d*|_lite|_uhd)?\.mp4$|\.remuxtest\.mp4$|\.partial\.mp4$)', re.I)
lock = threading.RLock()
def now(): return datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')
def clock(): return datetime.datetime.now().strftime('%H:%M:%S')
def atomic_json(path, obj):
    tmp = path + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as f: json.dump(obj, f, ensure_ascii=False, indent=2)
    os.replace(tmp, path)
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--source-dir', default=r'E:\Video\Complete')
    ap.add_argument('--out-dir', default=r'E:\Video\Mobile120')
    ap.add_argument('--tier', default='standard120', choices=list(SUFFIX.keys()))
    ap.add_argument('--workers', type=int, default=3)
    ap.add_argument('--force', action='store_true')
    ap.add_argument('--ref-out-dir', default='')
    ap.add_argument('--slice', default='')
    args = ap.parse_args()
    os.makedirs(args.out_dir, exist_ok=True)
    ref_dir = args.ref_out_dir or args.out_dir
    log_file = os.path.join(args.out_dir, '_mobile_batch.log')
    state_file = os.path.join(args.out_dir, '_mobile_batch_state.json')
    manifest_file = os.path.join(args.out_dir, '_mobile_batch_manifest.json')
    done_file = os.path.join(args.out_dir, '_mobile_batch_done.txt')
    def log(msg):
        line = f'[{clock()}] {msg}'
        with lock:
            with open(log_file, 'a', encoding='utf-8') as f: f.write(line + '\n')
        print(line, flush=True)
    if not os.path.exists(TOOL): raise SystemExit('找不到 chair_mobile.ps1: ' + TOOL)
    suffix = SUFFIX[args.tier]
    files = sorted([f for f in os.listdir(args.source_dir) if f.lower().endswith('.mp4') and not NON_SOURCE.search(f)], key=lambda s: s.lower())
    total = len(files)
    entries = {}
    if os.path.exists(state_file):
        try:
            old = json.load(open(state_file, encoding='utf-8-sig'))
            if old.get('schema') == 'chair.mobile_batch.v1' and old.get('tier') == args.tier:
                for e in old.get('entries') or []:
                    if e.get('source'): entries[e['source']] = e
        except Exception: pass
    state = {'schema':'chair.mobile_batch.v1','tier':args.tier,'sourceDir':args.source_dir,'outDir':args.out_dir,'startedAt':now(),'updatedAt':now(),'total':total,'done':0,'failed':0,'skipped':0,'active':'','workers':args.workers,'entries':[]}
    def save():
        state['updatedAt'] = now()
        state['entries'] = sorted(entries.values(), key=lambda e: e.get('source',''))
        state['done'] = sum(1 for e in entries.values() if e.get('status') == 'done')
        state['failed'] = sum(1 for e in entries.values() if e.get('status') == 'failed')
        state['skipped'] = sum(1 for e in entries.values() if e.get('status') == 'skipped')
        atomic_json(state_file, state); atomic_json(manifest_file, state)
    if os.path.exists(done_file): os.remove(done_file)
    log(f'PARALLEL BATCH start tier={args.tier} workers={args.workers} total={total} src={args.source_dir} out={args.out_dir}')
    pending = []
    for idx, name in enumerate(files, 1):
        src_path = os.path.join(args.source_dir, name)
        base = os.path.splitext(name)[0]
        out_path = os.path.join(args.out_dir, base + suffix)
        ref_path = os.path.join(ref_dir, base + suffix)
        skip = False
        if not args.force and os.path.exists(ref_path):
            try:
                if os.path.getsize(ref_path) > 1000000 and os.path.getmtime(ref_path) >= os.path.getmtime(src_path): skip = True
            except OSError: pass
        if skip:
            prev = entries.get(src_path)
            if args.ref_out_dir and ref_path != out_path: continue
            if not prev or prev.get('status') not in ('done',):
                entries[src_path] = {'source':src_path,'file':name,'output':out_path,'status':'skipped','bytes':os.path.getsize(out_path),'at':now()}
            log(f'[{idx}/{total}] SKIP {name} (已生成且比源新)')
        else:
            pending.append((idx, src_path, name, out_path))
    state['active'] = ''
    save()
    if args.slice:
        a, b = args.slice.split(':'); pending = pending[int(a):int(b)]
        log(f'SLICE {args.slice} -> {len(pending)} files')
    workers = max(1, int(args.workers))
    def run_one(item):
        idx, src_path, name, out_path = item
        src_mb = os.path.getsize(src_path) / 1048576.0
        with lock:
            log(f'[{idx}/{total}] START {name} ({src_mb:.1f}MB) [slot]')
        t0 = time.time()
        cmd = ['powershell.exe','-NoProfile','-ExecutionPolicy','Bypass','-File',TOOL,'-Video',src_path,'-Tier',args.tier,'-OutDir',args.out_dir,'-Json']
        try:
            p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=28800, creationflags=0x08000000)
            rc = p.returncode
            err = (p.stderr or b'').decode('utf-8', errors='replace').strip()
            out = (p.stdout or b'').decode('utf-8', errors='replace').strip()
        except Exception as ex:
            rc = -1; err = str(ex); out = ''
        sec = int(round(time.time() - t0))
        ok = rc == 0 and os.path.exists(out_path) and os.path.getsize(out_path) > 1000000
        with lock:
            if ok:
                size = os.path.getsize(out_path)
                log(f'[{idx}/{total}] DONE {name} -> {os.path.basename(out_path)} {size/1048576.0:.1f}MB {sec}s')
                entries[src_path] = {'source':src_path,'file':name,'output':out_path,'status':'done','bytes':size,'sec':sec,'at':now()}
            else:
                msg = (err + ' ' + out).strip().replace('\r',' ').replace('\n',' ')
                if len(msg) > 400: msg = msg[-400:]
                log(f'[{idx}/{total}] FAIL {name} rc={rc} sec={sec} {msg}')
                entries[src_path] = {'source':src_path,'file':name,'output':out_path,'status':'failed','rc':rc,'sec':sec,'error':msg,'at':now()}
            save()
    if pending:
        log(f'待编码 {len(pending)} 个，并发 worker={workers}')
        with ThreadPoolExecutor(max_workers=workers) as ex:
            list(ex.map(run_one, pending))
    state['active'] = ''; save()
    summary = f'BATCH FINISHED total={total} done={state["done"]} skipped={state["skipped"]} failed={state["failed"]}'
    log(summary)
    with open(done_file, 'w', encoding='utf-8') as f: f.write(summary + ' at ' + now() + '\n')
if __name__ == '__main__':
    main()