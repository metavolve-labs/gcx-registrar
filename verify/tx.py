"""Read tx headers (owner, tags, data_root) and status from two public gateways. usage: python3 tx.py TXID..."""
import json,base64,hashlib,sys,urllib.request,datetime
def d(s): return base64.urlsafe_b64decode(s+'='*(-len(s)%4)).decode('utf8','replace')
for id in sys.argv[1:]:
  for gw in ['https://arweave.net','https://ar-io.dev']:
    ts=datetime.datetime.now(datetime.UTC).strftime('%H:%M:%SZ')
    try:
      r=urllib.request.urlopen(urllib.request.Request(f'{gw}/tx/{id}',headers={'User-Agent':'curl/8'}),timeout=40); t=json.load(r)
      own=base64.urlsafe_b64decode(t['owner']+'=='[:(-len(t['owner'])%4)])
      addr=base64.urlsafe_b64encode(hashlib.sha256(own).digest()).decode().rstrip('=')
      tags={d(x['name']):d(x['value']) for x in t.get('tags',[])}
      print(f"{id} {gw} {ts} 200 owner={addr} data_size={t.get('data_size')} data_root={t.get('data_root')} tags={json.dumps(tags)[:600]}")
    except Exception as e:
      print(f"{id} {gw} {ts} ERR {e}")
    try:
      r=urllib.request.urlopen(urllib.request.Request(f'{gw}/tx/{id}/status',headers={'User-Agent':'curl/8'}),timeout=40); s=json.load(r)
      print(f"   status block_height={s.get('block_height')} confirmations={s.get('number_of_confirmations')}")
    except Exception as e: print('   status ERR',e)
