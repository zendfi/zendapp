#!/usr/bin/env bash
# Turns a Flutter web build of lib/main_ziro.dart into the Ziro site: its own name when installed
# on a home screen, its own page title and share preview, and none of the Zend-only pieces.
#
#   tool/ziro_web_overlay.sh build/web
#
# Run after `flutter build web -t lib/main_ziro.dart`, before deploying. Both builds share web/,
# so this is where they differ. It fails if a replacement didn't happen, so a change to web/index.html
# can't quietly leave "Zend" in the Ziro site.
set -euo pipefail
dir=${1:?build directory, e.g. build/web}
[ -f "$dir/index.html" ] || { echo "no $dir/index.html" >&2; exit 1; }

python3 - "$dir" <<'PY'
import re, sys, pathlib, json
d = pathlib.Path(sys.argv[1])

# --- index.html ---
p = d / "index.html"
s = p.read_text()
preview = '''<!-- link-preview -->
  <title>Ziro</title>
  <meta name="description" content="Take payments with a palm scan. Money goes straight to your Zend.">
  <meta property="og:type" content="website">
  <meta property="og:site_name" content="Ziro">
  <meta property="og:url" content="https://ziro.usezend.app/">
  <meta property="og:title" content="Ziro">
  <meta property="og:description" content="Take payments with a palm scan.">
  <meta property="og:image" content="https://ziro.usezend.app/icons/Icon-512.png">
  <meta name="twitter:card" content="summary">
  <!-- /link-preview -->'''
s, n = re.subn(r"<!-- link-preview -->.*?<!-- /link-preview -->", lambda m: preview, s, flags=re.S)
if n != 1:
    sys.exit("index.html: the link-preview block wasn't found exactly once")
s, n = re.subn(r'(<meta name="apple-mobile-web-app-title" content=")(?:Zend|Ziro)(">)', r"\1Ziro\2", s)
if n != 1:
    sys.exit("index.html: apple-mobile-web-app-title not found")
p.write_text(s)

# --- manifest.json (what the home screen shows) ---
m = d / "manifest.json"
j = json.loads(m.read_text())
j.update({
    "name": "Ziro by Zend",
    "short_name": "Ziro",
    "description": "Take payments with a palm scan.",
    # A till sits on a counter, often on a tablet turned either way.
    "orientation": "any",
})
m.write_text(json.dumps(j, indent=2) + "\n")
PY

# The money-link preview function belongs to app.usezend.app.
rm -rf "$dir/api"

# The Ziro Android app (com.zendfi.ziro) gets its sign-in back through https://ziro.usezend.app/auth/callback,
# an App Link Android only trusts if this site says the app may have it. Same signing keys as the
# Zend app, so the same fingerprints; only the package differs.
python3 - "$dir" <<'PY'
import json, pathlib, sys
f = pathlib.Path(sys.argv[1]) / ".well-known" / "assetlinks.json"
if not f.exists():
    sys.exit("no .well-known/assetlinks.json in the build to base the Ziro one on")
links = json.loads(f.read_text())
if any(e.get("target", {}).get("package_name") == "com.zendfi.ziro" for e in links):
    sys.exit(0)  # already converted
ziro = []
for entry in links:
    t = entry.get("target", {})
    if t.get("namespace") == "android_app" and t.get("package_name") == "com.zendfi.zendapp":
        ziro.append({**entry, "target": {**t, "package_name": "com.zendfi.ziro"}})
if not ziro:
    sys.exit("assetlinks.json has no entry for com.zendfi.zendapp to copy")
f.write_text(json.dumps(ziro, indent=2) + "\n")
PY

# Nothing of Zend's left in what people see.
if grep -q "<title>Zend</title>" "$dir/index.html"; then
  echo "index.html still says Zend" >&2
  exit 1
fi
echo "Ziro overlay applied to $dir"
