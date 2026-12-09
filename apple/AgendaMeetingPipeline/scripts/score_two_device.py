#!/usr/bin/env python3
"""Score a two-device test (make_two_device_dialogue.py) against the truth.

Expects in OUTDIR: truth.json, devices.json, phone.out.json and mac.out.json
(each recording processed with `agenda-meeting-helper process`, owner
"Sam", attendee "Robin"), and combined.json from `agenda-meeting-helper
combine`. Prints word error rate and the share of lines with the right
speaker, for each device alone and combined.

Usage: score_two_device.py OUTDIR
"""
import json
import re
import sys

S = sys.argv[1]
truth=json.load(open(f"{S}/truth.json"))
def toks(t): return re.findall(r"[a-z0-9]+",t.lower())
ref=[w for x in truth for w in toks(x["text"])]
def wer(h):
    n,m=len(ref),len(h); d=list(range(m+1))
    for i in range(1,n+1):
        p,d[0]=d[0],i
        for j in range(1,m+1):
            p,d[j]=d[j],min(d[j]+1,d[j-1]+1,p+(ref[i-1]!=h[j-1]))
    return d[m]/n
def spk(turns,labels,offset=0):
    # share of truth lines whose midpoint falls in a turn labelled right
    ok=0
    for x in truth:
        mid=(x["start"]+x["end"])/2-offset
        t=[t for t in turns if t["start"]-.3<=mid<=t["end"]+.3]
        want="Sam" if x["speaker"]=="A" else "Robin"
        ok+=bool(t) and labels[t[0]["speakerKey"]]==want
    return ok/len(truth)
off=json.load(open(f"{S}/devices.json"))["offset_seconds"]
for d,o in [("phone",0),("mac",off)]:
    t=json.load(open(f"{S}/{d}.out.json"))["transcript"]
    lab={s["key"]:s["label"] for s in t["speakers"]}
    print(f"{d:9} WER {wer([w for x in t['turns'] for w in toks(x['text'])]):.3f}  speakers {spk(t['turns'],lab,o):.2f}")
c=json.load(open(f"{S}/combined.json"))
lab={s["key"]:s["label"] for s in c["speakers"]}
print(f"combined  WER {wer([w for x in c['turns'] for w in toks(x['text'])]):.3f}  speakers {spk(c['turns'],lab):.2f}  open {sum(p['status']=='open' for p in c['passages'])}/{len(c['passages'])}")
mac=[r for r in c["recordings"] if r["device"]=="Mac"][0]
print(f"offset found {mac['offsetSeconds']:.2f} (true {off}) via {mac['offsetSource']}")
