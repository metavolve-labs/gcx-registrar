"""GraphQL listing of the Registrar scheduler's transactions on two public gateways."""
import json,urllib.request,sys,datetime
def q(gw,query,var):
  r=urllib.request.urlopen(urllib.request.Request(gw+'/graphql',data=json.dumps({'query':query,'variables':var}).encode(),headers={'Content-Type':'application/json','User-Agent':'curl/8'}),timeout=60)
  return json.load(r)
Q='''query($o:[String!],$after:String,$tags:[TagFilter!]){transactions(owners:$o,tags:$tags,first:100,after:$after,sort:HEIGHT_ASC){pageInfo{hasNextPage} edges{cursor node{id block{height timestamp} data{size} tags{name value}}}}}'''
def all_(gw,owners,tags=None):
  out=[];after=None
  while True:
    j=q(gw,Q,{'o':owners,'after':after,'tags':tags})
    t=j['data']['transactions']; out+= [e['node'] for e in t['edges']]
    if not t['pageInfo']['hasNextPage'] or not t['edges']: break
    after=t['edges'][-1]['cursor']
  return out
if __name__=='__main__':
  for gw in ['https://arweave.net','https://ar-io.dev']:
    ts=datetime.datetime.now(datetime.UTC).strftime('%H:%M:%SZ')
    try:
      n=all_(gw,['LZu2Sscs_gExrbhVdohYCwPhb9FURrFdlv6WKXCY_UM'])
      kinds={}
      for x in n:
        tg={t['name']:t['value'] for t in x['tags']}
        k=tg.get('Type') or ('bundle' if 'bundle-format' in tg or 'Bundle-Format' in tg else 'other'); kinds[k]=kinds.get(k,0)+1
      mined=[x for x in n if x['block']]
      print(gw,ts,'LZu2Sscs txs',len(n),kinds,'mined',len(mined),'first',n[0]['id'] if n else None, n[0]['block'] if n else None,'last',n[-1]['id'] if n else None,n[-1]['block'] if n else None)
      for x in n:
        tg={t['name']:t['value'] for t in x['tags']}
        if tg.get('Type')=='Scheduler-Location': print('  SL',x['id'],x['block'],tg.get('nonce'),tg.get('Url'))
    except Exception as e: print(gw,ts,'ERR',e)
    try:
      n=all_(gw,None,[{'name':'GCX-ID','values':['GCX-AAt-01']}])
      print(gw,'GCX-ID=GCX-AAt-01:',[(x['id'],x['block']['height'] if x['block'] else None,x['data']['size']) for x in n])
      n=all_(gw,['C6T6uIhujnVKnIG9stbO2AqXqPuMpWt7AyXKyK8gF2s'],[{'name':'App-Name','values':['gcx-registrar']}])
      print(gw,'W4 gcx-registrar notices:',[(x['id'],x['block']['height'] if x['block'] else None,{t['name']:t['value'] for t in x['tags']}.get('Phase') or {t['name']:t['value'] for t in x['tags']}.get('Type')) for x in n])
    except Exception as e: print(gw,'ERR2',e)
