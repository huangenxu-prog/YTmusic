#!/usr/bin/env bash
# Run on the MusicXStudio server, not the separate YouTube VPS.
set -euo pipefail
[[ $(id -u) == 0 ]] || { echo "Run with sudo"; exit 1; }
base=/opt/ytmusic-coda-bridge
sock=/run/musicxstudio-coda/resolve.sock
[[ -S "$sock" ]] || { echo "Coda socket not found"; exit 1; }
group=$(stat -c %G "$sock")
metadata_sock=/run/musicxstudio-metadata/query.sock
[[ -S "$metadata_sock" ]] || { echo "Metadata socket not found"; exit 1; }
metadata_group=$(stat -c %G "$metadata_sock")
install -d -m 755 "$base"
if [[ -f "$(dirname "$0")/ytmusic-coda-bridge.py" ]]; then
    install -m 644 "$(dirname "$0")/ytmusic-coda-bridge.py" "$base/bridge.py"
else
    curl -fsSL --connect-timeout 10 --max-time 30 'https://raw.githubusercontent.com/huangenxu-prog/YTmusic/experiment/dual-resolver/tools/ytmusic-coda-bridge.py' -o "$base/bridge.py"
fi
python3 -m py_compile "$base/bridge.py"
if [[ ! -f "$base/token.env" ]]; then
    (umask 077; printf 'YTMUSIC_CODA_TOKEN=%s\n' "$(openssl rand -hex 32)" > "$base/token.env")
fi
cat >/etc/systemd/system/ytmusic-coda-bridge.service <<EOF
[Unit]
Description=YTmusic Coda public-track matching bridge
After=network-online.target musicxstudio-coda.service musicxstudio-metadata-bridge.service
[Service]
DynamicUser=yes
SupplementaryGroups=$group $metadata_group
EnvironmentFile=$base/token.env
ExecStart=/usr/bin/python3 $base/bridge.py
Restart=on-failure
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now ytmusic-coda-bridge.service
systemctl restart ytmusic-coda-bridge.service
# Match the existing TLS virtual host proxying MusicXStudio (port 8734).
# Optional explicit site config can be supplied as first argument.
python3 - "$base" "${1:-}" <<'PY'
import pathlib,re,sys,subprocess
base=pathlib.Path(sys.argv[1])
paths=[pathlib.Path(sys.argv[2])] if sys.argv[2] else list(pathlib.Path('/etc/nginx/sites-enabled').glob('*'))+list(pathlib.Path('/etc/nginx/conf.d').glob('*.conf'))
found=[]
for p in set(x.resolve() for x in paths if x.is_file()):
    raw=p.read_text()
    masked=re.sub(r'#[^\n]*',lambda m:' '*len(m[0]),raw)
    for m in re.finditer(r'\bserver\s*\{',masked):
        pos=m.end(); depth=1
        for i in range(pos,len(masked)):
            depth += (masked[i]=='{')-(masked[i]=='}')
            if depth==0: break
        else: continue
        block=masked[pos:i]
        if not re.search(r'\blisten\s+[^;]*\b443\b',block) or not re.search(r'proxy_pass\s+http://(?:127\.0\.0\.1|localhost):8734\b',block):
            continue
        names=re.search(r'\bserver_name\s+([^;]+);',block)
        host=next((n for n in names[1].split() if re.fullmatch(r'(?:[A-Za-z0-9.-]+\.[A-Za-z]{2,}|(?:[0-9]{1,3}\.){3}[0-9]{1,3})',n)),None) if names else None
        if host: found.append((p,raw,pos,host,block))
if len(found)!=1:
    raise SystemExit("Cannot identify a unique HTTPS MusicXStudio vhost; rerun with its nginx site file as argument.")
p,raw,pos,host,block=found[0]
if '/ytmusic-coda/' not in block:
    backup=base/'nginx-site.original'
    if not backup.exists(): backup.write_text(raw)
    route='\n    location ^~ /ytmusic-coda/ {\n        proxy_pass http://127.0.0.1:18794;\n        proxy_read_timeout 9s;\n        client_max_body_size 4k;\n        access_log off;\n    }\n'
    p.write_text(raw[:pos]+route+raw[pos:])
    try:
        subprocess.run(['nginx','-t'],check=True)
        subprocess.run(['systemctl','reload','nginx'],check=True)
    except Exception:
        p.write_text(raw)
        raise
token=(base/'token.env').read_text().strip().split('=',1)[1]
from urllib.parse import urlencode
print('YTMUSIC_CODA_READY')
print('ytmusic://coda?'+urlencode({'url':f'https://{host}/ytmusic-coda/resolve','token':token}))
PY
