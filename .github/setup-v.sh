#!/bin/sh
# Bootstrap the pinned V and vc with the runner's system C compiler.
# usage: setup-v.sh [dir]
set -eu
export GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60
retry() {
	n=1
	until "$@"; do
		[ "$n" -ge 3 ] && return 1
		n=$((n + 1))
		echo "retrying ($n/3): $*" >&2
		sleep 10
	done
}

pins=$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)
pin=$(tr -d '[:space:]' < "$pins/../.v-version")
vc=$(tr -d '[:space:]' < "$pins/vc-version")
for sha in "$pin" "$vc"; do
	[ "${#sha}" -eq 40 ] && ! printf '%s' "$sha" | grep -q '[^0-9a-f]' || exit 1
done
vroot=${1:-$(mktemp -d "${RUNNER_TEMP:-/tmp}/v.XXXXXXXX")}
mkdir -p "$vroot"
vroot=$(CDPATH='' cd -- "$vroot" && pwd -P)
git init --quiet "$vroot"
retry git -C "$vroot" fetch --quiet https://github.com/vlang/v master
git -C "$vroot" merge-base --is-ancestor "$pin" FETCH_HEAD
git -C "$vroot" checkout --quiet --detach "$pin"

git init --quiet "$vroot/vc"
retry git -C "$vroot/vc" fetch --quiet --depth 1 https://github.com/vlang/vc "$vc"
git -C "$vroot/vc" checkout --quiet --force --detach "$vc"
echo "V $pin from vc $vc; system C compiler:"
"${CC:-cc}" --version
for c in "$vroot/vc/v.c" "$vroot/vc/v_win.c"; do
	if [ -f "$c" ]; then
		VROOT="$vroot" perl -pi -e 's{^#include "/home/runner/work/v/v/}{#include "$ENV{VROOT}/}' "$c"
	fi
done
# local=1 suppresses toolchain downloads, including prebuilt tcc bundles.
make -C "$vroot" local=1 CC="${CC:-cc}" VFLAGS="-cc ${CC:-cc}"
if [ -n "${GITHUB_PATH:-}" ]; then
	echo "$vroot" >> "$GITHUB_PATH"
fi
if [ -n "${GITHUB_ENV:-}" ]; then
	echo "VFLAGS=-cc ${CC:-cc}" >> "$GITHUB_ENV"
fi
"$vroot/v" version
