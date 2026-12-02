"""Arweave data_root (Merkle root) and sha256 of local files. usage: python3 merkle.py FILE..."""
import hashlib,sys,base64
H=lambda b: hashlib.sha256(b).digest()
def ib(n): return n.to_bytes(32,'big')
MAX=256*1024; MIN=32*1024
def root(data):
    chunks=[]; cur=0; rest=data
    while len(rest)>=MAX:
        cs=MAX; nxt=len(rest)-MAX
        if 0<nxt<MIN: cs=-(-len(rest)//2)
        c=rest[:cs]; cur+=len(c); chunks.append((H(c),cur)); rest=rest[cs:]
    chunks.append((H(rest),cur+len(rest)))
    nodes=[(H(H(dh)+H(ib(mx))),mx) for dh,mx in chunks]
    while len(nodes)>1:
        nxt=[]
        for i in range(0,len(nodes),2):
            if i+1<len(nodes):
                l,r=nodes[i],nodes[i+1]
                nxt.append((H(H(l[0])+H(r[0])+H(ib(l[1]))),r[1]))
            else: nxt.append(nodes[i])
        nodes=nxt
    return base64.urlsafe_b64encode(nodes[0][0]).decode().rstrip('=')
if __name__=='__main__':
  for f in sys.argv[1:]:
      d=open(f,'rb').read(); print(f,len(d),'data_root',root(d),'sha256',hashlib.sha256(d).hexdigest())
