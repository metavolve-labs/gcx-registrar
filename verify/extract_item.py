"""Fetch an ANS-104 bundle from public Arweave gateways, find one data item by id,
check that the item id equals sha256(signature), and write the item's data to a file.

usage: python3 extract_item.py <bundle_tx_id> <item_id> <out_file>
"""
import base64, hashlib, json, sys, urllib.request

GATEWAYS = ['https://arweave.net/raw/', 'https://ar-io.dev/raw/']

def b64(x): return base64.urlsafe_b64encode(x).decode().rstrip('=')

def fetch(tx):
    last = None
    for gw in GATEWAYS:
        try:
            b = urllib.request.urlopen(urllib.request.Request(gw + tx, headers={'User-Agent': 'curl/8'}), timeout=120).read()
            if b[:1] == b'{':  # some gateways wrap the body in a JSON envelope
                j = json.loads(b); b = base64.urlsafe_b64decode(j['body'] + '=' * (-len(j['body']) % 4))
            return gw, b
        except Exception as e:
            last = e
    raise SystemExit(f'could not fetch {tx}: {last}')

def items(b):
    n = int.from_bytes(b[:32], 'little'); hdr = b[32:32 + 64 * n]; off = 32 + 64 * n
    for i in range(n):
        size = int.from_bytes(hdr[i*64:i*64+32], 'little'); iid = b64(hdr[i*64+32:i*64+64])
        it = b[off:off + size]; off += size
        sigtype = int.from_bytes(it[0:2], 'little')
        if sigtype != 1: raise SystemExit(f'item {iid}: signature type {sigtype} not handled (only Arweave RSA-4096)')
        sig = it[2:514]; p = 1026
        p += 1 + (32 if it[p] else 0)          # target
        p += 1 + (32 if it[p] else 0)          # anchor
        p += 8                                  # number of tags
        ntb = int.from_bytes(it[p:p+8], 'little'); p += 8 + ntb   # tag bytes
        yield iid, b64(hashlib.sha256(sig).digest()) == iid, it[p:]

if __name__ == '__main__':
    bundle, want, out = sys.argv[1:4]
    gw, b = fetch(bundle)
    for iid, idok, data in items(b):
        if iid == want:
            open(out, 'wb').write(data)
            print(f'bundle {bundle} via {gw}')
            print(f'item {iid} id==sha256(signature): {idok}')
            print(f'wrote {out} {len(data)} B sha256 {hashlib.sha256(data).hexdigest()}')
            sys.exit(0 if idok else 1)
    raise SystemExit(f'item {want} not in bundle {bundle}')
