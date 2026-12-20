#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Chair subtitle QC: timing sanity, overlaps, reading speed, ASS font availability and cmap glyph coverage (stdlib only)."""
import argparse, json, os, re, struct, sys, tempfile
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass
try:
    import winreg
except Exception:
    winreg=None

TIME_RE = re.compile(r'(?:(\d+):)?(\d{1,2}):(\d{2})[.,:](\d{2,3})')
ASS_TIME_RE = re.compile(r'^(\d+):(\d{2}):(\d{2})[.,](\d{2})$')

def sec(h,m,s,ms):
    if ms is None: ms='0'
    return int(h or 0)*3600+int(m)*60+int(s)+int(ms.ljust(3,'0')[:3])/1000.0

def parse_srt(path):
    raw=open(path,'r',encoding='utf-8-sig',errors='replace').read().replace('\r\n','\n').replace('\r','\n')
    blocks=re.split(r'\n\s*\n',raw)
    cues=[]
    for b in blocks:
        lines=[l for l in b.split('\n') if l.strip()!='']
        if not lines: continue
        ti=0
        if '-->' not in lines[0]:
            if len(lines)>1 and '-->' in lines[1]: ti=1
            else: continue
        m=re.match(r'\s*(\S+)\s*-->\s*(\S+)(?:\s.*)?$',lines[ti])
        if not m: continue
        a=TIME_RE.search(m.group(1)); b2=TIME_RE.search(m.group(2))
        if not a or not b2: continue
        st=sec(a.group(1),a.group(2),a.group(3),a.group(4)); en=sec(b2.group(1),b2.group(2),b2.group(3),b2.group(4))
        text='\n'.join(lines[ti+1:])
        cues.append(dict(start=st,end=en,text=text,style=None,raw=lines[ti]))
    return dict(kind='srt' if '-->' in raw else 'srt', playRes=None, styles={}, cues=cues)

def parse_vtt(path):
    raw=open(path,'r',encoding='utf-8-sig',errors='replace').read().replace('\r\n','\n').replace('\r','\n')
    blocks=re.split(r'\n\s*\n',raw)
    cues=[]
    for b in blocks:
        lines=[l for l in b.split('\n') if l.strip()!='']
        if not lines or lines[0].startswith('WEBVTT') or lines[0].startswith('NOTE'): continue
        ti=0
        if '-->' not in lines[0] and len(lines)>1 and '-->' in lines[1]: ti=1
        if '-->' not in lines[ti]: continue
        m=re.match(r'\s*(\S+)\s*-->\s*(\S+)',lines[ti])
        if not m: continue
        a=TIME_RE.search(m.group(1)); b2=TIME_RE.search(m.group(2))
        if not a or not b2: continue
        cues.append(dict(start=sec(a.group(1),a.group(2),a.group(3),a.group(4)),end=sec(b2.group(1),b2.group(2),b2.group(3),b2.group(4)),text='\n'.join(lines[ti+1:]),style=None))
    return dict(kind='vtt',playRes=None,styles={},cues=cues)

def parse_ass(path):
    raw=open(path,'r',encoding='utf-8-sig',errors='replace').read().replace('\r\n','\n').replace('\r','\n')
    section=''; play=None; fmt_styles=None; fmt_events=None; styles={}; cues=[]; comments=0
    for ln in raw.split('\n'):
        s=ln.strip()
        if not s: continue
        if s.startswith('[') and s.endswith(']'): section=s[1:-1].lower(); continue
        if section=='script info' and s.lower().startswith('playresx:'):
            try: play=int(s.split(':',1)[1].strip())
            except Exception: pass
        if section=='script info' and s.lower().startswith('playresy:'):
            try:
                py=int(s.split(':',1)[1].strip())
                if play: play=(play,py)
            except Exception: pass
        if section.startswith('v4+ styles') and s.startswith('Format:'):
            fmt_styles=[x.strip().lower() for x in s.split(':',1)[1].split(',')]; continue
        if section.startswith('v4+ styles') and s.startswith('Style:') and fmt_styles:
            parts=[x.strip() for x in s.split(':',1)[1].split(',')]
            d=dict(zip(fmt_styles,parts))
            styles[d.get('name','Default')]=d
            continue
        if section=='events' and s.startswith('Format:'):
            fmt_events=[x.strip().lower() for x in s.split(':',1)[1].split(',')]; continue
        if section=='events' and fmt_events:
            if s.startswith('Dialogue:') or s.startswith('Comment:'):
                is_comment=s.startswith('Comment:')
                rest=s.split(':',1)[1]
                parts=rest.split(',',len(fmt_events)-1)
                if len(parts)<len(fmt_events): continue
                d=dict(zip(fmt_events,parts))
                if is_comment: comments+=1; continue
                ma=ASS_TIME_RE.match(d.get('start','').strip()); mb=ASS_TIME_RE.match(d.get('end','').strip())
                if not ma or not mb: continue
                st=sec(ma.group(1),ma.group(2),ma.group(3),ma.group(4)); en=sec(mb.group(1),mb.group(2),mb.group(3),mb.group(4))
                txt=d.get('text','')
                cues.append(dict(start=st,end=en,text=txt,style=d.get('style','Default'),actor=d.get('name','')))
    return dict(kind='ass',playRes=play,styles=styles,cues=cues,comments=comments)

def ass_clean(text):
    t=re.sub(r'\{[^}]*\}','',text)
    t=t.replace('\\N','\n').replace('\\n','\n').replace('\\h',' ')
    return t

def visible_chars(text, kind):
    t=ass_clean(text) if kind=='ass' else re.sub(r'<[^>]+>','',text)
    t=t.replace('&nbsp;',' ').replace('&amp;','&').replace('&lt;','<').replace('&gt;','>')
    return ''.join(ch for ch in t if ch.strip() and ch not in '\u200b\ufeff\n\r\t')

# ---------- minimal OpenType cmap reader ----------
def read_cmap(path, char_list):
    """Return set of chars NOT covered by the font's best unicode cmap. Supports TTC/OTF/TTF."""
    with open(path,'rb') as f: data=f.read()
    def u16(o): return struct.unpack_from('>H',data,o)[0]
    def u32(o): return struct.unpack_from('>I',data,o)[0]
    base=0
    if data[:4]==b'ttcf':
        n=u32(8)
        if n<1: raise ValueError('empty ttc')
        base=u32(12)
    if data[base:base+4] not in (b'OTTO',b'\x00\x01\x00\x00',b'true',b'ttcf') and data[base:base+4]!=b'\x00\x01\x00\x00':
        pass
    nt=u16(base+4)
    cmap_off=None
    for i in range(nt):
        o=base+12+16*i
        tag=data[o:o+4]
        if tag==b'cmap': cmap_off=u32(o+8); break
    if cmap_off is None: raise ValueError('no cmap')
    n=u16(cmap_off+2); subs=[]
    for i in range(n):
        p=cmap_off+4+8*i; pid=u16(p); eid=u16(p+2); off=u32(p+4); subs.append((pid,eid,cmap_off+off))
    best=None
    for pid,eid,off in subs:
        fmt=u16(off)
        score=0
        if fmt==12: score=3 if pid in (3,0) else 2
        elif fmt==4: score=2 if pid in (3,0) else 1
        if best is None or score>best[0]: best=(score,off,fmt)
    if not best or best[0]==0: raise ValueError('no unicode cmap')
    _,off,fmt=best
    missing=set()
    if fmt==4:
        segCount=u16(off+6)//2
        endBase=off+14; startBase=endBase+2*segCount+2; deltaBase=startBase+2*segCount; rangeBase=deltaBase+2*segCount
        for ch in char_list:
            cp=ord(ch)
            if cp>0xFFFF: missing.add(ch); continue
            found=False
            lo=0; hi=segCount-1
            # linear is fine for the few chars we check; segments ~thousands
            for si in range(segCount):
                end=u16(endBase+2*si)
                if cp<=end:
                    start=u16(startBase+2*si)
                    if cp<start: break
                    delta=u16(deltaBase+2*si); ro=u16(rangeBase+2*si)
                    if ro==0: g=(cp+delta)&0xFFFF
                    else:
                        pos=rangeBase+2*si+ro+2*(cp-start)
                        if pos+2>len(data): g=0
                        else:
                            g=u16(pos)
                            if g!=0: g=(g+delta)&0xFFFF
                    if g!=0: found=True
                    break
            if not found: missing.add(ch)
    elif fmt==12:
        ng=u32(off+12); groups=[]
        for i in range(ng):
            o=off+16+12*i; groups.append((u32(o),u32(o+4),u32(o+8)))
        for ch in char_list:
            cp=ord(ch); found=False
            for st,en,sg in groups:
                if st<=cp<=en:
                    if sg+(cp-st)!=0: found=True
                    break
                if st>cp: break
            if not found: missing.add(ch)
    else:
        missing=set(char_list)
    return missing

def installed_font_map():
    m={}
    if not winreg: return m
    try:
        k=winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE,r'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts')
        i=0
        while True:
            try: name,val,typ=winreg.EnumValue(k,i)
            except OSError: break
            i+=1
            clean=re.sub(r'\s*\((TrueType|OpenType|All res)\)\s*$','',name,flags=re.I)
            for part in clean.split('&'):
                p=part.strip()
                if not p: continue
                fp=val if os.path.isabs(val) else os.path.join(os.environ.get('WINDIR',r'C:\Windows'),'Fonts',val)
                if os.path.exists(fp): m.setdefault(p.lower(),fp)
    except Exception:
        pass
    return m

def check_glyphs(font_path, chars):
    try: return read_cmap(font_path, chars)
    except Exception:
        return None

def main():
    ap=argparse.ArgumentParser()
    ap.add_argument('--subtitle',required=True)
    ap.add_argument('--video',default='')
    ap.add_argument('--ffprobe',default='tools/ffprobe/ffprobe.exe')
    ap.add_argument('--out',default='')
    ap.add_argument('--json',action='store_true')
    a=ap.parse_args()
    sp=a.subtitle
    if not os.path.exists(sp):
        print('subtitle not found: '+sp,file=sys.stderr); sys.exit(2)
    ext=os.path.splitext(sp)[1].lower()
    if ext=='.ass' or ext=='.ssa': sub=parse_ass(sp)
    elif ext=='.vtt': sub=parse_vtt(sp)
    else: sub=parse_srt(sp)
    cues=sub['cues']; kind=sub['kind']
    vdur=None
    if a.video and os.path.exists(a.video):
        try:
            import subprocess
            j=json.loads(subprocess.check_output([a.ffprobe,'-v','error','-show_entries','format=duration','-of','json',a.video]).decode('utf-8','replace'))
            vdur=float(j.get('format',{}).get('duration',0) or 0) or None
        except Exception: pass
    issues=[]; warn=False
    def add(kind_,severity,**kw):
        nonlocal warn
        issues.append(dict(type=kind_,severity=severity,**kw))
        if severity in ('warn','error'): warn=True
    # timing / ordering
    prev=None; negative=0; zero=0; overlaps=0; dur_sum=0.0
    for idx,c in enumerate(cues):
        st=float(c['start']); en=float(c['end']); dur=en-st
        if dur<=0:
            zero+=1; add('zero_or_negative_duration','warn',index=idx,start=round(st,3),end=round(en,3))
        else: dur_sum+=dur
        if st<0: negative+=1; add('negative_start','warn',index=idx,start=round(st,3))
        if vdur and en>vdur+0.1: add('cue_past_video_end','warn',index=idx,start=round(st,3),end=round(en,3),videoDuration=round(vdur,3))
        if prev is not None:
            if st < prev['start']-1e-4: add('out_of_order','warn',index=idx,start=round(st,3))
            if st < prev['end']-0.02:
                overlaps+=1
                sameStyle = (kind!='ass' or not c.get('style') or c.get('style')==prev.get('style'))
                if st < prev['end']-0.5:
                    if sameStyle: add('overlap','warn',index=idx,start=round(st,3),prevEnd=round(prev['end'],3),overlap=round(prev['end']-st,3),style=c.get('style'))
                    else: add('layered_overlap','info',index=idx,start=round(st,3),prevEnd=round(prev['end'],3),overlap=round(prev['end']-st,3),style=c.get('style'),prevStyle=prev.get('style'))
        prev=c
    # text metrics
    total_chars=0; max_cps=[]; empty=0; long_lines=[]; many_lines=[]; short_cues=[]
    for idx,c in enumerate(cues):
        txt=c['text']
        chars=visible_chars(txt,kind)
        dur=max(0.001,float(c['end'])-float(c['start']))
        total_chars+=len(chars)
        if not chars.strip(): empty+=1; add('empty_cue','warn',index=idx,start=round(float(c['start']),3))
        cps=len(chars)/dur if dur>0.05 else 0.0
        if chars and 0.05<dur<0.35: short_cues.append(idx); add('very_short_cue','info',index=idx,start=round(float(c['start']),3),duration=round(dur,2),chars=len(chars))
        if cps>10.0 and len(chars)>=4: max_cps.append((round(cps,1),idx,round(float(c['start']),2),chars[:20]))
        vis=ass_clean(txt) if kind=='ass' else re.sub(r'<[^>]+>','',txt)
        lines=vis.split('\n')
        if len(lines)>3: many_lines.append(idx)
        for ln in lines:
            if len(ln.strip())>44 and kind!='ass': long_lines.append((idx,len(ln.strip())))
    if max_cps:
        max_cps.sort(reverse=True)
        add('high_reading_speed','warn',count=len(max_cps),top=max_cps[:8],thresholdCps=10.0)
    if long_lines: add('long_line','info',count=len(long_lines),top=long_lines[:8],thresholdChars=44)
    if many_lines: add('too_many_lines','info',count=len(many_lines),top=many_lines[:8])
    # fonts & glyphs
    font_report=[]; missing_fonts=[]; missing_glyphs=[]; fm=installed_font_map()
    styles=sub.get('styles') or {}
    if kind=='ass':
        used_styles={c.get('style') for c in cues if c.get('style')}
        all_text_chars=set(''.join(visible_chars(c['text'],kind) for c in cues))
        for sn in sorted(used_styles):
            st=styles.get(sn)
            fontname=(st or {}).get('fontname','')
            fp=fm.get(fontname.lower()) if fontname else None
            status='ok' if fp else 'missing_font'
            if fp:
                miss=check_glyphs(fp,all_text_chars)
                if miss is None: status='font_found_cmap_unreadable'
                elif miss:
                    status='missing_glyphs'
                    for ch in sorted(miss)[:60]: missing_glyphs.append(dict(style=sn,font=fontname,char=ch,codepoint='U+%04X'%ord(ch)))
            else:
                missing_fonts.append(dict(style=sn,font=fontname))
                # fallback glyph check with Microsoft YaHei / SimHei / SimSun
                for fb in ('Microsoft YaHei','SimHei','SimSun','KaiTi'):
                    if fb.lower() in fm:
                        miss=check_glyphs(fm[fb.lower()],all_text_chars)
                        if miss is None or len(miss)==0: break
                        for ch in sorted(miss)[:30]: missing_glyphs.append(dict(style=sn,font=fb,char=ch,codepoint='U+%04X'%ord(ch),fallbackFor=fontname))
                        break
            font_report.append(dict(style=sn,font=fontname,found=bool(fp),file=os.path.basename(fp) if fp else None,status=status))
    else:
        fallback=None
        for fb in ('Microsoft YaHei','SimHei','SimSun'):
            if fb.lower() in fm: fallback=(fb,fm[fb.lower()]); break
        if fallback:
            chars=set(''.join(visible_chars(c['text'],kind) for c in cues))
            miss=check_glyphs(fallback[1],chars)
            if miss:
                for ch in sorted(miss)[:60]: missing_glyphs.append(dict(char=ch,codepoint='U+%04X'%ord(ch),font=fallback[0]))
            font_report.append(dict(style='(default)',font=fallback[0],found=True,file=os.path.basename(fallback[1]),status='missing_glyphs' if miss else 'ok'))
            if miss: add('missing_glyph','warn',count=len(miss),sample=[dict(char=ch,codepoint='U+%04X'%ord(ch)) for ch in sorted(miss)[:12]],font=fallback[0],note='default fallback font glyph gap; player may use another font')
    if missing_fonts:
        add('missing_font','warn',count=len(missing_fonts),fonts=missing_fonts,note='font not installed; libass/player will fall back to another font (may change look/metrics)')
    if kind=='ass' and missing_glyphs:
        add('missing_glyph','warn',count=len(missing_glyphs),sample=missing_glyphs[:12])
    verdict='warning' if warn else 'clean'
    res=dict(schema='chair.subtitle_qc.v1',subtitle=os.path.abspath(sp),video=os.path.abspath(a.video) if a.video else None,kind=kind,playRes=sub.get('playRes'),cueCount=len(cues),durationSumSeconds=round(dur_sum,2),videoDuration=round(vdur,3) if vdur else None,counts=dict(zeroOrNegativeDuration=zero,negativeStart=negative,overlapCues=overlaps,emptyCues=empty,highReadingSpeedCues=len(max_cps),longLines=len(long_lines),tooManyLines=len(many_lines),shortCues=len(short_cues),missingFonts=len(missing_fonts),missingGlyphs=len(missing_glyphs)),verdict=verdict,fonts=font_report,missingFonts=missing_fonts,missingGlyphs=missing_glyphs[:200],issues=issues)
    outdir=a.out if a.out else os.path.dirname(os.path.abspath(sp))
    if outdir.lower().endswith('.json'): jp=a.out; outdir=os.path.dirname(jp)
    else:
        os.makedirs(outdir,exist_ok=True); jp=os.path.join(outdir,os.path.splitext(os.path.basename(sp))[0]+'_sub_qc.json')
    with open(jp,'w',encoding='utf-8') as f: json.dump(res,f,ensure_ascii=False,indent=1)
    md=['# 字幕质量体检报告','',f'- 字幕: {res["subtitle"]}',f'- 类型: {kind}；条数: {len(cues)}；字幕总时长: {dur_sum:.1f}s','- 结论: '+verdict,f'- 计数: {res["counts"]}','']
    if font_report:
        md += ['## 字体/字形','', '| 样式 | 声明字体 | 系统找到 | 文件 | 状态 |','|---|---|---|---|---|']
        for fr in font_report: md.append(f'| {fr["style"]} | {fr["font"]} | {fr["found"]} | {fr.get("file") or ""} | {fr["status"]} |')
        md.append('')
    if missing_fonts:
        md.append('缺少字体（播放器会回退）：'+', '.join(sorted({x['font'] for x in missing_fonts})))
    if missing_glyphs:
        md.append('缺字样例：'+' '.join(f'{x["char"]}(U+{ord(x["char"]):04X})' for x in missing_glyphs[:20]))
    md += ['','## 问题摘要','']
    if issues:
        for it in issues[:40]:
            extra={k:v for k,v in it.items() if k not in ('type','severity')}
            md.append(f'- [{it["severity"]}] {it["type"]}: {json.dumps(extra,ensure_ascii=False)[:500]}')
    else:
        md.append('未发现时序/可读性/字体字形问题。')
    mp=os.path.join(os.path.dirname(jp),os.path.splitext(os.path.basename(jp))[0].replace('_sub_qc','')+'_sub_qc.md')
    with open(mp,'w',encoding='utf-8') as f: f.write('\n'.join(md)+'\n')
    if a.json: print(json.dumps(res,ensure_ascii=False,indent=1))
    else: print(f'SUB_QC verdict={verdict} cues={len(cues)} counts={res["counts"]} report={mp}')
if __name__=='__main__': main()
