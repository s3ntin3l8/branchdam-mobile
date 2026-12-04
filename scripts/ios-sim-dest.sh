#!/bin/sh
# Print an xcodebuild destination (id=<UDID>) for an available iPhone simulator.
#
# Picks an iPhone under the newest "-- iOS x.y --" runtime section of
# `xcrun simctl list devices available`: the booted one in that section if
# any, otherwise the first one listed. Non-iOS runtimes and non-iPhone
# devices are ignored. Set SIMCTL_LIST_FILE to read a saved listing instead
# (used by TestIOSSimDestScript). Exits 1 with a hint when no iPhone exists.
set -eu

if [ -n "${SIMCTL_LIST_FILE:-}" ]; then
	listing=$(cat "$SIMCTL_LIST_FILE")
else
	listing=$(xcrun simctl list devices available) || {
		echo "ios-sim-dest: 'xcrun simctl list devices available' failed" >&2
		exit 1
	}
fi

udid=$(printf '%s\n' "$listing" | awk '
	function vkey(v,    n, p) {
		n = split(v, p, ".")
		return (p[1] + 0) * 1000000 + (n > 1 ? p[2] + 0 : 0) * 1000 + (n > 2 ? p[3] + 0 : 0)
	}
	/^-- / {
		in_ios = 0
		if ($0 ~ /^-- iOS [0-9][0-9.]* --[ \t]*$/) {
			in_ios = 1
			key = vkey($3)
			if (!seen || key > best) {
				best = key; seen = 1; first = ""; booted = ""
			} else if (key < best) {
				in_ios = 0
			}
		}
		next
	}
	in_ios {
		line = $0
		sub(/[ \t]+$/, "", line)
		if (!match(line, /\([0-9A-Fa-f-]+\) \([A-Za-z ]+\)$/)) next
		name = substr(line, 1, RSTART - 1)
		sub(/^[ \t]+/, "", name)
		if (name !~ /^iPhone/) next
		rest = substr(line, RSTART + 1)
		id = substr(rest, 1, index(rest, ")") - 1)
		if (first == "") first = id
		if (booted == "" && rest ~ /\(Booted\)$/) booted = id
	}
	END {
		if (booted != "") print booted
		else if (first != "") print first
	}
')

if [ -z "$udid" ]; then
	echo "ios-sim-dest: no available iPhone simulator found." >&2
	echo "Install an iOS Simulator runtime in Xcode (Settings -> Components), or pass IOS_DEST=id=<udid>." >&2
	exit 1
fi

echo "id=$udid"
