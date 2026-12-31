#!/bin/bash
# update_lists.sh [folder of distribution-pitayaOS]: takes its lists into the app, after its own check. local.json stays out: it names folders on this Mac
set -euo pipefail
from="$(cd "${1:-$(dirname "$0")/../../distribution-pitayaOS}" && pwd)"; to="$(cd "$(dirname "$0")/../pitayaOS Installer/Lists" && pwd)"
python3 -B "$from/Tools/check.py" "$from"
new="$(mktemp -d)"; trap 'rm -rf "$new"' EXIT
# In the app they lie in one folder, so two files must not have the same name
for file in "$from"/release.json "$from"/common.json "$from"/macOS/*.json "$from"/chips/*.json "$from"/boards/*/*.json; do
    name="$(basename "$file")"; [ ! -e "$new/$name" ] || { echo "two files are called $name"; exit 1; }
    cp "$file" "$new/"
done
# The last signature comes along, also if the lists were changed since: the app takes no older release than that
if [ -f "$from/SIGNED.json" ]; then python3 -B "$from/Tools/sign.py" --signature "$from"; cp "$from"/SIGNED.json "$from"/SIGNED.json.sig "$new/"; else echo "NOTE: nothing was signed yet. An app that is given out needs a signed release"; fi
rm -f "$to"/*.json "$to"/*.sig; cp "$new"/* "$to/"; ls "$to"
