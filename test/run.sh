#!/bin/bash
# Runs every engine test against the pretend camera, then again with a Wi-Fi link that keeps dropping.
cd "$(dirname "$0")"; [ -f /tmp/footage/drive-F.small.mp4 ] || python3 footage.py /tmp/footage
code=0
rm -rf /tmp/fakenas; python3 -W ignore fakehome.py /tmp/fakenas & H=$!; trap "kill $H 2>/dev/null" EXIT
for mode in "" "--drop"; do
  python3 fakecam.py /tmp/footage $mode & P=$!; sleep 1.5
  F=(); [ -n "$mode" ] && F=(--filter "Cut|Live|List")
  (cd ../Kit && DASH_CAM=1 swift test "${F[@]}" 2>&1 | grep -vE "Compiling|started|passed \(" | tail -40; exit ${PIPESTATUS[0]}) || code=1
  kill $P; wait $P 2>/dev/null
done
exit $code
