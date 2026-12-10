#!/bin/sh
# Host-wide priority queue for shared build, test, Simulator and design resources:
# resource-queue.sh run|acquire|wait|heartbeat|release|status|pool|capacity|host|prune ...
# resource_queue.swift, compiled once per script revision into a fixed cache folder, holds the
# commands; references/resource-queue.md says how a session uses them.

here=$(dirname "$0")
source="$here/resource_queue.swift"
# The cache the deadline wrapper uses, so every client on this Mac runs one binary per revision.
cache="${APE_DEADLINE_CACHE:-$HOME/Library/Caches/apple-platform-engineer}"
if revision=$(/sbin/md5 -q "$source" 2>/dev/null); then
  binary="$cache/resource-queue-$revision"
  if [ ! -x "$binary" ]; then
    mkdir -p "$cache" 2>/dev/null
    xcrun swiftc -swift-version 5 -O -o "$binary.$$" "$source" 2>/dev/null && mv -f "$binary.$$" "$binary"
  fi
  if [ -x "$binary" ]; then
    exec "$binary" "$@"
  fi
fi
echo "resource-queue: cannot compile $source; select a full Xcode for xcrun swiftc" >&2
exit 125
