#!/usr/bin/env bash
# Syntax check (macOS): Swift sources, shell scripts, property lists, JSON and project.yml.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "[*] Swift syntax..."
find BringToNano Tools -name '*.swift' -not -path '*/ThirdParty/*' -print0 | xargs -0 -n1 xcrun swiftc -parse

echo "[*] Shell syntax..."
for f in release.sh Scripts/*.sh Tools/*/build.sh; do bash -n "$f"; done

echo "[*] Property lists..."
plutil -lint -s BringToNano/Resources/Info.plist BringToNano/Resources/*.entitlements Tools/hw_probe/*.plist

echo "[*] JSON..."
find . -name '*.json' -not -path './build/*' -not -path '*/ThirdParty/*' -not -path './node_modules/*' -print0 |
    xargs -0 -n1 python3 -m json.tool >/dev/null
python3 -m json.tool .swift-format >/dev/null

echo "[*] project.yml..."
ruby -ryaml -e 'YAML.load_file("project.yml")'

echo "[v] Syntax OK"
