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
from urllib.parse import urlencode
from urllib.request import Request, urlopen

TOKEN = os.environ["YTMUSIC_CODA_TOKEN"]
SOCKET = "/run/musicxstudio-coda/resolve.sock"
SLOTS = threading.BoundedSemaphore(2)

def norm(s):
    return " ".join(unicodedata.normalize("NFKC", html.unescape(str(s or ""))).casefold().split())

def artists(s):
    return sorted(norm(x) for x in re.split(r"\s*(?: / |,|、|，| & | feat\.? )\s*", s, flags=re.I) if norm(x))

def get_json(url, timeout=2.0):
    req = Request(url, headers={"Accept":"application/json", "User-Agent":"MusicXStudio-Coda-Bridge/1"})
    with urlopen(req, timeout=timeout) as r:
        raw = r.read(1024 * 1024 + 1)
        if len(raw) > 1024 * 1024:
            raise ValueError("metadata too large")
        return json.loads(raw)

def search(platform, keyword):
    try:
        if platform == "wy":
            obj = get_json("https://music.163.com/api/search/get/web?" + urlencode(
                {"s":keyword,"type":1,"limit":15,"offset":0}))
            for row in obj.get("result", {}).get("songs", []):
                yield (str(row["id"]),row["name"],
                       " / ".join(a["name"] for a in row.get("artists",row.get("ar",[]))),
                       (row.get("album") or row.get("al") or {}).get("name",""),
                       float(row.get("duration",row.get("dt",0)))/1000)
        else:
            body = {"comm":{"uin":"0","format":"json","ct":24,"cv":0},
                    "req_0":{"module":"music.search.SearchCgiService","method":"DoSearchForQQMusicDesktop",
                             "param":{"query":keyword,"page_num":1,"num_per_page":15,"search_type":0}}}
            obj = get_json("https://u.y.qq.com/cgi-bin/musicu.fcg?" + urlencode(
                {"format":"json","data":json.dumps(body,separators=(",",":"))}))
            for row in obj.get("req_0",{}).get("data",{}).get("body",{}).get("song",{}).get("list",[]):
                yield (str(row["mid"]),row.get("title") or row["name"],
                       " / ".join(a["name"] for a in row.get("singer",[])),
                       (row.get("album") or {}).get("name",""),float(row.get("interval",0)))
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return

def matches(platform, q):
    rows = []
    for sid, title, artist, album, duration in search(platform,q["title"]+" "+q["artist"]):
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}",sid):
            continue
        if norm(title) != norm(q["title"]) or artists(artist) != artists(q["artist"]):
            continue
        if not math.isfinite(duration) or abs(duration-q["duration"]) > 4:
            continue
        rank = (int(bool(q.get("album")) and norm(album) == norm(q["album"])), -abs(duration-q["duration"]))
        rows.append((rank, sid, duration))
    rows.sort(reverse=True)
    # Avoid choosing between equally plausible different recordings.
    if len(rows)>1 and rows[0][0]==rows[1][0] and rows[0][1]!=rows[1][1]:
        return None
    return rows[0] if rows else None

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
        if (answer.get("status")=="ok" and answer.get("version")==1
            and answer.get("platform")==platform and answer.get("source_id")==sid
            and answer.get("quality")=="128k" and answer.get("public_full_track_verified") is True
            and type(answer.get("expires_in")) is int and 6<=answer["expires_in"]<=30):
            return answer
    except (OSError, ValueError, TypeError):
        pass
    return None

def resolve(q):
    end = time.monotonic()+5.5
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures = {p:pool.submit(matches,p,q) for p in ("wy","tx")}
        candidates = []
        for p,f in futures.items():
            result = f.result()
            if result:
                rank,sid,duration=result
                candidates.append((rank,p,sid,duration))
    for _,p,sid,duration in sorted(candidates,reverse=True):
        answer = worker(p,sid,end-time.monotonic())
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
                  {"status":"ok","version":1} if self.path=="/ytmusic-coda/health" else {"status":"not_found"})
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
            if type(q.get("duration")) not in (float,int) or not 1<=q["duration"]<=7200:
                raise ValueError()
            if not isinstance(q.get("album",""),str) or len(q.get("album",""))>256:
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
