#!/bin/zsh
# Tools/shot.sh <moduleID> [out.png] — opens the notch on a module and screenshots the top of the built-in screen.
# Never moves the mouse. Needs the app running (./build.sh --run).
cd "$(dirname "$0")/.."
[[ -x Tools/notchctl ]] || swiftc -O Tools/notchctl.swift -o Tools/notchctl 2>/dev/null
OUT=${2:-/private/var/folders/n0/7vskydb14hlbgqgd31mx0w840000gn/T/opencode/notch-$1.png}
Tools/notchctl "open:$1"; sleep 1.2
screencapture -x -R 270,0,900,330 "$OUT"
Tools/notchctl collapse
echo "$OUT"
