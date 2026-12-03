#!/bin/bash
# Checks the Jamendo client ID (from Secrets.xcconfig, or $1) and FLAC availability.
set -u
cd "$(dirname "$0")/.."
ID="${1:-$(sed -n 's/^JAMENDO_CLIENT_ID *= *//p' Secrets.xcconfig | tr -d ' \r')}"
[ -z "$ID" ] && { echo "FAIL: no client ID (Secrets.xcconfig empty, none passed)"; exit 1; }
echo "ID: ${ID:0:4}…${ID: -4} (${#ID} chars)"
API="https://api.jamendo.com/v3.0/tracks/"
fail=0

echo "1. plain request"
r=$(curl -s "$API?client_id=$ID&format=json&limit=1")
echo "$r" | python3 -c 'import sys,json; h=json.load(sys.stdin)["headers"]; print("  ",h["status"],h["code"],h.get("error_message",""))' || { echo "  FAIL: bad response: ${r:0:200}"; fail=1; }

echo "2. app query (FLAC, download allowed, popularity_week)"
r=$(curl -s "$API?client_id=$ID&format=json&limit=5&audiodlformat=flac&audiodownload_allowed=true&include=licenses&order=popularity_week")
echo "$r" > /tmp/jam.json
python3 - <<'PY' || fail=1
import json
d=json.load(open('/tmp/jam.json')); h=d["headers"]
print("  ",h["status"],h["code"],h.get("error_message",""))
if h["code"]!=0: raise SystemExit(1)
for t in d["results"]: print("  ",t["id"],t["name"],"| dl_allowed",t.get("audiodownload_allowed"),"|",(t.get("audiodownload") or "")[:60],"|",t.get("license_ccurl"))
if not d["results"]: raise SystemExit(1)
PY

echo "3. FLAC signature of first result"
url=$(python3 -c 'import json;r=json.load(open("/tmp/jam.json"))["results"];print(r[0]["audiodownload"] if r else "")' 2>/dev/null)
if [ -n "$url" ]; then
  sig=$(curl -sL -r 0-3 "$url" | head -c4)
  [ "$sig" = "fLaC" ] && echo "   OK fLaC" || { echo "   FAIL: got '$sig'"; fail=1; }
else echo "   skipped"; fail=1; fi
rm -f /tmp/jam.json
[ $fail = 0 ] && echo "ALL GOOD" || echo "PROBLEMS FOUND"; exit $fail
