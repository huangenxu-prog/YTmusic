#!/usr/bin/env bash
set -euo pipefail
if [[ "$(id -u)" != 0 ]]; then exec sudo bash "$0" "$@"; fi
ROOT=/opt/ytmusic-resolver
test -x "$ROOT/venv/bin/yt-dlp"
test -f "$ROOT/server.py"
backup="$ROOT/server.py.bak.$(date +%Y%m%d-%H%M%S)"
cp -p "$ROOT/server.py" "$backup"
if [[ ! -f "$ROOT/resolver-token" ]]; then
  umask 027
  python3 -c 'import secrets; print(secrets.token_hex(32))' > "$ROOT/resolver-token"
fi
chown root:nogroup "$ROOT/resolver-token"
chmod 640 "$ROOT/resolver-token"
cat > "$ROOT/server.py.new" <<'PY'
import hmac
import json
import math
import re
import subprocess
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs

ROOT = Path("/opt/ytmusic-resolver")
YTDLP = str(ROOT / "venv/bin/yt-dlp")
TOKEN = (ROOT / "resolver-token").read_text().strip()
LIMIT = threading.BoundedSemaphore(2)
RATE_LOCK = threading.Lock()
REQUESTS = deque()
TEST_ID = "aqz-KE-bpKQ"
ID_PATTERN = re.compile(r"[A-Za-z0-9_-]{11}\Z")

def rate_allowed():
    now = time.monotonic()
    with RATE_LOCK:
        while REQUESTS and REQUESTS[0] < now - 60:
            REQUESTS.popleft()
        if len(REQUESTS) >= 60:
            return False
        REQUESTS.append(now)
        return True

def rendition(info, f, video_id):
    try:
        itag = int(f["format_id"])
        if itag not in (139, 140) or f.get("vcodec") != "none" or f.get("ext") != "m4a":
            return None
        url = f["url"]
        u = urlparse(url)
        q = parse_qs(u.query)
        if u.scheme != "https" or not u.hostname.endswith(".googlevideo.com") or u.path != "/videoplayback":
            return None
        if u.username or u.password or u.port not in (None, 443):
            return None
        if q.get("itag") != [str(itag)] or q.get("mime") != ["audio/mp4"]:
            return None
        size = int(q["clen"][0])
        expiry = int(q["expire"][0])
        duration = float(info.get("duration") or q.get("dur", [0])[0])
        if size <= 0 or expiry <= time.time() + 600 or not math.isfinite(duration) or duration <= 0:
            return None
        return dict(videoId=video_id, url=url, itag=itag, mimeType="audio/mp4",
                    contentLength=size, duration=duration, expiresAt=expiry)
    except (KeyError, TypeError, ValueError, AttributeError):
        return None

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        # Never log credentials, signed media URLs, or query IDs.
        pass

    def reply(self, status, data):
        body = json.dumps(data, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        req = urlparse(self.path)
        if req.path == "/health":
            return self.reply(200, {"status": "ok", "version": 2})
        if req.path != "/resolve":
            return self.reply(404, {"error": "not_found"})
        ids = parse_qs(req.query).get("id", [])
        if len(ids) != 1 or not ID_PATTERN.fullmatch(ids[0]):
            return self.reply(400, {"error": "invalid_id"})
        video_id = ids[0]
        auth = self.headers.get("Authorization", "")
        authorized = hmac.compare_digest(auth.encode(), ("Bearer " + TOKEN).encode())
        if not authorized and video_id != TEST_ID:
            return self.reply(401, {"error": "unauthorized"})
        if not rate_allowed() or not LIMIT.acquire(blocking=False):
            return self.reply(503, {"error": "busy"})
        start = time.monotonic()
        try:
            r = subprocess.run([
                YTDLP, "--ignore-config", "--no-cache-dir", "--no-playlist",
                "--socket-timeout", "6", "--retries", "0", "--extractor-retries", "0",
                "--skip-download", "--dump-single-json", "-f", "140/139",
                "https://www.youtube.com/watch?v=" + video_id,
            ], capture_output=True, text=True, timeout=10)
            if r.returncode:
                err = r.stderr.lower()
                if any(x in err for x in ("sign in", "login", "private", "members-only", "not a bot", "403", "not available in your country", "age-restricted", "premium")):
                    return self.reply(403, {"error": "upstream_denied"})
                if any(x in err for x in ("timed out", "temporary failure in name resolution", "connection reset", "network is unreachable", "connection refused")):
                    return self.reply(503, {"error": "upstream_network"})
                return self.reply(422, {"error": "no_playable_audio"})
            info = json.loads(r.stdout)
            if info.get("id") != video_id:
                return self.reply(422, {"error": "wrong_resource"})
            if info.get("availability") in {"private", "premium_only", "subscriber_only", "needs_auth"}:
                return self.reply(403, {"error": "upstream_denied"})
            formats = {}
            for f in info.get("formats", []):
                stream = rendition(info, f, video_id)
                if stream:
                    formats[stream["itag"]] = stream
            if not formats:
                return self.reply(422, {"error": "no_playable_audio"})
            best = formats.get(140) or formats[139]
            light = formats.get(139) or best
            elapsed = round((time.monotonic() - start) * 1000)
            print(f"resolve ok ms={elapsed}", flush=True)
            if not authorized:
                return self.reply(200, dict(best, resolveMs=elapsed))
            return self.reply(200, {"videoId": video_id, "best": best, "light": light, "resolveMs": elapsed})
        except subprocess.TimeoutExpired:
            return self.reply(504, {"error": "timeout"})
        except Exception:
            return self.reply(500, {"error": "internal_error"})
        finally:
            LIMIT.release()

ThreadingHTTPServer(("127.0.0.1", 18793), Handler).serve_forever()
PY
"$ROOT/venv/bin/python" -m py_compile "$ROOT/server.py.new"
chmod 644 "$ROOT/server.py.new"
mv "$ROOT/server.py.new" "$ROOT/server.py"
if ! systemctl restart ytmusic-resolver || ! sleep 2 || ! curl -fsS --max-time 5 http://127.0.0.1:18793/health; then
  cp -p "$backup" "$ROOT/server.py"
  systemctl restart ytmusic-resolver
  echo "UPGRADE_FAILED_ROLLED_BACK"
  exit 1
fi
echo
echo "YTMUSIC_VPS_V2_READY"
printf 'ytmusic://resolver?token='
cat "$ROOT/resolver-token"
