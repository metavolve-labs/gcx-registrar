"""Unbundle every ANS-104 bundle signed by the Registrar scheduler; check item ids and slot continuity."""
import json,urllib.request,hashlib,base64,datetime,sys
import os
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
from gql import all_
def b64(x): return base64.urlsafe_b64encode(x).decode().rstrip('=')
H=lambda b: hashlib.sha256(b).digest()
def fetch(id):
  for gw in ['https://arweave.net/raw/','https://ar-io.dev/raw/']:
    try:
      b=urllib.request.urlopen(urllib.request.Request(gw+id,headers={'User-Agent':'curl/8'}),timeout=120).read()
      if b[:1]==b'{':
        j=json.loads(b); b=base64.urlsafe_b64decode(j['body']+'='*(-len(j['body'])%4))
      return gw,b
    except Exception as e: last=e
  return None,None
def items(b):
  n=int.from_bytes(b[:32],'little'); e=b[32:32+64*n]; off=32+64*n; out=[]
  for i in range(n):
    size=int.from_bytes(e[i*64:i*64+32],'little'); hid=b64(e[i*64+32:i*64+64]); it=b[off:off+size]; off+=size
    sig=it[2:514]; own=it[514:1026]; p=1026; tf=it[p]; p+=1; tgt=b64(it[p:p+32]) if tf else ''; p+=32 if tf else 0
    af=it[p]; p+=1; p+=32 if af else 0; nt=int.from_bytes(it[p:p+8],'little'); p+=16
    def rv(p):
      r=s=0
      while True:
        c=it[p]; p+=1; r|=(c&0x7f)<<s; s+=7
        if c<0x80: break
      return (r>>1)^-(r&1),p
    tags={}
    if nt:
      cnt,p=rv(p)
      while cnt:
        for _ in range(abs(cnt)):
          l,p=rv(p); k=it[p:p+l].decode('utf8','replace'); p+=l
          l,p=rv(p); v=it[p:p+l].decode('utf8','replace'); p+=l; tags[k.lower()]=v
        cnt,p=rv(p)
    out.append((hid,b64(H(sig))==hid,b64(H(own)),tgt,tags))
  return out
seen=set(); rows=[]
for gw in ['https://arweave.net','https://ar-io.dev']:
  for x in all_(gw,['LZu2Sscs_gExrbhVdohYCwPhb9FURrFdlv6WKXCY_UM']):
    if x['id'] in seen: continue
    seen.add(x['id']); rows.append(x)
rows.sort(key=lambda x:x['block']['height'])
procs={}
for x in rows:
  tg={t['name']:t['value'] for t in x['tags']}
  if tg.get('Type')=='Scheduler-Location': continue
  src,b=fetch(x['id'])
  if b is None: print(x['id'],'NOT FETCHED'); continue
  its=items(b); asg=[t for t in its if t[4].get('type')=='Assignment']
  ok=all(t[1] for t in its)
  for t in asg:
    procs.setdefault(t[4].get('process'),[]).append(int(t[4].get('slot',-1)))
  ts=datetime.datetime.fromtimestamp(x['block']['timestamp'],datetime.UTC).strftime('%Y-%m-%dT%H:%MZ')
  print(x['id'],x['block']['height'],ts,len(b),'B items',len(its),'idsOK' if ok else 'IDBAD','assign',[(t[4].get('process','')[:8],t[4].get('slot')) for t in asg][:16],'via',src.split('/')[2])
for p,s in procs.items():
  s=sorted(s); print('PROCESS',p,'assignments',len(s),'slots',s[0],'..',s[-1],'gapfree',s==list(range(s[0],s[-1]+1)))
