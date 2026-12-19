"""Metadata-only matching; playback delegated to the existing public-track Coda worker."""
import concurrent.futures
import hmac
import html
import json
import math
import os
import re
import socket
import threading
import time
import unicodedata
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = os.environ["YTMUSIC_CODA_TOKEN"]
SOCKET = "/run/musicxstudio-coda/resolve.sock"
METADATA_SOCKET = "/run/musicxstudio-metadata/query.sock"
SLOTS = threading.BoundedSemaphore(2)

def norm(s):
    raw = unicodedata.normalize("NFKC", html.unescape(str(s or ""))).casefold()
    return "".join(c for c in raw if c.isalnum())

def title_keys(s):
    # Presentation annotations are not part of the song title; retain other version names.
    raw = unicodedata.normalize("NFKC", str(s or "")).strip()
    base = re.sub(r"\s*[\(\[【]\s*(?:女生版|女声版|男生版|男声版|official audio|official music video|官方音频|官方MV)\s*[\)\]】]\s*$", "", raw, flags=re.I)
    return {norm(raw), norm(base)} - {""}

def artists(s):
    return sorted(norm(x) for x in re.split(r"\s*(?:/|,|、|，| & | feat\.? )\s*", s, flags=re.I) if norm(x))

def seconds(value):
    if isinstance(value, str) and re.fullmatch(r"\d{1,4}:\d{2}", value):
        m,s = map(int,value.split(":"))
        value = m*60+s
    if type(value) in (int,float) and math.isfinite(value) and value>0:
        return value
    return None

def metadata_rows(value, depth=0):
    # Official extension returns MusicInfo records inside its paginated result.
    if depth>8:
        return
    if isinstance(value,list):
        for item in value:
            yield from metadata_rows(item,depth+1)
    elif isinstance(value,dict):
        if isinstance(value.get("meta"),dict) and isinstance(value.get("name"),str) and isinstance(value.get("singer"),str):
            yield value
        else:
            for item in value.values():
                if isinstance(item,(dict,list)):
                    yield from metadata_rows(item,depth+1)

def search(platform, keyword):
    req = {"action":"musicSearch","source":platform,"name":keyword[:128],"page":1,"limit":30}
    with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as sock:
        sock.settimeout(3.4)
        sock.connect(METADATA_SOCKET)
        sock.sendall(json.dumps(req,ensure_ascii=False).encode()+b"\n")
        with sock.makefile("rb") as f:
            line=f.readline(16000001)
        if len(line)>16000000:
            raise ValueError("metadata response limit")
    reply=json.loads(line)
    if reply.get("ok") is not True:
        raise ValueError("metadata unavailable")
    for row in metadata_rows(reply.get("result")):
        meta=row["meta"]
        if meta.get("source")!=platform:
            continue
        sid=str(meta.get("musicId") or "")
        if platform=="tx" and not re.fullmatch(r"[A-Za-z0-9]{1,64}",sid):
            continue
        if platform=="wy" and not re.fullmatch(r"[1-9][0-9]{0,18}",sid):
            continue
        yield sid,row["name"],row["singer"],seconds(row.get("interval"))

def matches(platform, q):
    matched=[]
    seen=set()
    count=0
    try:
        for sid,title,artist,duration in search(platform,q["title"]+" "+q["artist"]):
            count+=1
            if sid in seen or not title_keys(title)&title_keys(q["title"]) or artists(artist)!=artists(q["artist"]):
                continue
            seen.add(sid)
            # Exact spelling first, then equivalent display annotations. No album/duration filter.
            matched.append((int(norm(title)==norm(q["title"])),sid,duration))
        print(f"coda metadata platform={platform} rows={count} matches={len(matched)}",flush=True)
    except (OSError,ValueError,TypeError,KeyError,AttributeError) as exc:
        print(f"coda metadata platform={platform} error={type(exc).__name__}",flush=True)
    return sorted(matched,key=lambda row:-row[0])

def worker(platform, sid, timeout):
    if timeout <= 0:
        return None
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(min(timeout,2.1))
            sock.connect(SOCKET)
            sock.sendall(json.dumps({"version":1,"platform":platform,"source_id":sid,"quality":"128k"}).encode()+b"\n")
            with sock.makefile("rb") as f:
                line = f.readline(16385)
            if len(line)>16384:
                return None
            answer = json.loads(line)
        print(f"coda worker platform={platform} status={answer.get('status','unknown')}",flush=True)
        if (answer.get("status")=="ok" and answer.get("version")==1
            and answer.get("platform")==platform and answer.get("source_id")==sid
            and answer.get("quality")=="128k" and answer.get("public_full_track_verified") is True
            and type(answer.get("expires_in")) is int and 6<=answer["expires_in"]<=30):
            return answer
    except (OSError, ValueError, TypeError) as exc:
        print(f"coda worker platform={platform} error={type(exc).__name__}",flush=True)
    return None

def resolve(q):
    end = time.monotonic()+6.3
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures = {p:pool.submit(matches,p,q) for p in ("wy","tx")}
        groups = {p:f.result() for p,f in futures.items()}
    # Alternate platforms rather than exhaust one; preserve metadata provider order.
    candidates = [(rank,p,sid,duration) for idx in range(max(map(len,groups.values()),default=0))
                  for p,rows in groups.items() if idx<len(rows)
                  for rank,sid,duration in [rows[idx]]]
    candidates.sort(key=lambda row:-row[0])
    for _,p,sid,duration in candidates:
        if end-time.monotonic()<0.25:
            break
        answer=worker(p,sid,end-time.monotonic())
        if answer:
            return {"status":"ok","videoId":q["videoId"],"url":answer["url"],
                    "platform":p,"duration":duration,"expiresIn":answer["expires_in"],
                    "publicFullTrackVerified":True}
    return {"status":"no_match","videoId":q["videoId"]}

class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args):
        pass
    def send(self,code,value):
        data=json.dumps(value,separators=(",",":")).encode()
        self.send_response(code)
        self.send_header("Content-Type","application/json")
        self.send_header("Cache-Control","no-store")
        self.send_header("Content-Length",str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        self.send(200 if self.path=="/ytmusic-coda/health" else 404,
                  {"status":"ok","version":2} if self.path=="/ytmusic-coda/health" else {"status":"not_found"})
    def do_POST(self):
        if self.path!="/ytmusic-coda/resolve":
            return self.send(404,{"status":"not_found"})
        if not hmac.compare_digest(self.headers.get("Authorization","").encode(),("Bearer "+TOKEN).encode()):
            return self.send(401,{"status":"denied"})
        if not SLOTS.acquire(blocking=False):
            return self.send(503,{"status":"busy"})
        try:
            self.connection.settimeout(3)
            n=int(self.headers.get("Content-Length","0"))
            if not 0<n<=4096:
                raise ValueError()
            q=json.loads(self.rfile.read(n))
            if not isinstance(q,dict) or not all(isinstance(q.get(k),str) and 0<len(q[k])<=256 for k in ("videoId","title","artist")):
                raise ValueError()
            if not re.fullmatch(r"[A-Za-z0-9_-]{11}",q["videoId"]):
                raise ValueError()
            self.send(200,resolve(q))
        except (ValueError,TypeError,KeyError):
            self.send(400,{"status":"error"})
        except Exception:
            self.send(503,{"status":"error"})
        finally:
            SLOTS.release()

if __name__=="__main__":
    ThreadingHTTPServer(("127.0.0.1",18794),Handler).serve_forever()
