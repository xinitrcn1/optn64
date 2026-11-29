#!/bin/sh
# systest.sh [ROM] -- run n64-systemtest on the LLE core (debug build), which
# logs through emux XLOG and exits when the suite is done.  Writes
# work/systest/{log.txt,fails.txt} and prints totals.
rom=${1:-/tank/n64/tests/n64-systemtest.z64}
here=$(cd "$(dirname "$0")/.." && pwd)
out=$here/work/systest
rm -rf "$out" && mkdir -p "$out/h"
cd "$out" || exit 1
HOME=$out/h timeout 1500 "$here/build/debug/optn64-lle" --headless --nopace \
    --frames 2000000 "$rom" > out.txt 2> log.txt
rc=$?
tests=$(grep -ac '^Running' log.txt)
grep -a 'failed' log.txt | sed -E "s/^Test '([^']*)'.*/\1/" | uniq -c |
    awk '{c=$1; $1=""; print c" "$0}' > fails.txt
nf=$(sed 's/^[0-9]* //' fails.txt | sort -u | wc -l | tr -d ' ')
echo "rc=$rc tests=$tests failing=$nf (failure lines: $(grep -ac failed log.txt))"
