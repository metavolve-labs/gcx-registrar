"""Census of every asset registered by the Authority, via the public register-api, checked against Arweave. usage: python3 census.py [out.json]"""
import sys,json,urllib.request,re,datetime,concurrent.futures as cf,collections
U='https://register-api-mrxpfmpeia-uw.a.run.app'
A='C6T6uIhujnVKnIG9stbO2AqXqPuMpWt7AyXKyK8gF2s'
def get(url,t=90):
  try:
    r=urllib.request.urlopen(urllib.request.Request(url,headers={'User-Agent':'curl/8'}),timeout=t); return r.status,r.read()
  except urllib.error.HTTPError as e: return e.code,e.read()
  except Exception as e: return None,str(e).encode()
now=lambda: datetime.datetime.now(datetime.UTC).strftime('%Y-%m-%dT%H:%M:%SZ')
t0=now(); s,b=get(U+'/assets-of/'+A); ids=json.loads(b)['data']['assets']
print('assets-of',t0,s,len(ids))
TX=re.compile(r'^[A-Za-z0-9_-]{43}$')
def prov(i):
  for k in range(3):
    s,b=get(U+'/provenance/'+i)
    if s==200: return i,json.loads(b)['data']
  return i,{'_err':s}
with cf.ThreadPoolExecutor(6) as ex: P=dict(ex.map(prov,ids))
t1=now(); print('provenance reads done',t1,'errors',[i for i,v in P.items() if '_err' in v])
rec={}
for i,d in P.items():
  base=(d.get('provenance') or {}).get('arweave_tx')
  F=lambda a: a.get('fields') if isinstance(a.get('fields'),dict) else {}
  am=[F(a).get('arweave_tx') for a in (d.get('amendments') or []) if F(a).get('arweave_tx')]
  cands=[x for x in [base]+am if x and not str(x).startswith('pending')]
  rec[i]={'base':base,'am':am,'tx':cands[-1] if cands else None,'n_am':len(d.get('amendments') or [])}
txs=sorted({r['tx'] for r in rec.values() if r['tx'] and TX.match(r['tx'])})
def st(tx):
  for gw in ['https://arweave.net','https://ar-io.dev']:
    s,b=get(f'{gw}/tx/{tx}/status',40)
    if s==200:
      j=json.loads(b); return tx,(gw,s,j.get('block_height'),j.get('number_of_confirmations'))
  return tx,(gw,s,None,None)
with cf.ThreadPoolExecutor(8) as ex: S=dict(ex.map(st,txs))
t2=now(); print('status reads done',t2)
share=collections.Counter(r['tx'] for r in rec.values() if r['tx'])
cls=collections.Counter(); dev=[]; conf=[]
for i,r in sorted(rec.items()):
  tx=r['tx']
  if not tx or not TX.match(tx) or S.get(tx,(0,0,None))[2] is None:
    cls['dev_placeholder_or_unconfirmed']+=1; dev.append((i,tx,S.get(tx))); continue
  if share[tx]>1:
    cls['dev_shared_tx']+=1; dev.append((i,tx,'shared x%d'%share[tx])); continue
  cls['work_own_confirmed']+=1; conf.append(S[tx][3])
print('TOTAL',len(rec),dict(cls))
print('placeholder in base, mined in amendment:',sum(1 for r in rec.values() if str(r['base']).startswith('pending') and r['tx']))
print('fallback to ar-io.dev:',sum(1 for v in S.values() if 'ar-io' in v[0]))
conf.sort(); print('confirmations min/median/max',conf[0],conf[len(conf)//2],conf[-1])
for x in dev: print('DEV',x)
print('VGR0056',json.dumps(rec.get('VGR0056')),S.get(rec.get('VGR0056',{}).get('tx')))
json.dump({'t':[t0,t1,t2],'rec':rec,'status':S},open(sys.argv[1] if len(sys.argv)>1 else 'census_raw.json','w'))
