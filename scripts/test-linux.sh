#!/bin/sh
# The four test suites on Linux, inside shoji's Docker image:
#
#   docker build -t shoji . && scripts/test-linux.sh [image]      (default image: shoji)
#
# The image has no Python and runs as user shoji, so this starts it as root, installs
# python3, and runs the suites as shoji (as root, file:// pages load blank).
set -eu
cd "$(dirname "$0")/.."
image=${1:-shoji}
docker run --rm --user root -v "$PWD/tests:/tests:ro" --entrypoint /bin/sh "$image" -c '
  apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 >/dev/null 2>&1
  cp -r /tests /home/shoji/tests && chown -R shoji /home/shoji/tests && cd /home/shoji
  shoji --version; uname -m
  failed=""
  for t in agent more terminal embed; do
    echo "== ${t}_test"
    su shoji -c "python3 -I tests/${t}_test.py /usr/local/bin/shoji" > /tmp/out 2>&1 || failed="$failed $t"
    grep -B1 -A3 FAIL /tmp/out || true
    tail -1 /tmp/out
  done
  [ -z "$failed" ] || { echo "failed:$failed"; exit 1; }'
