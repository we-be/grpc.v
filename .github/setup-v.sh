#!/bin/sh
# Build the V commit pinned in .v-version and put it on PATH.
#
# V's own `make` bootstraps from whatever vlang/vc publishes today and
# downloads a prebuilt tcc from a branch head, so a pin that built yesterday
# can stop building, and an unpinned binary compiles everything we test.
# Here every input is a commit: V from .v-version (proven to be on vlang/v
# master), its bootstrap C source from the vc commit in vc-version (the
# snapshot published just before the pin; update both together), and the
# runner's own C compiler in place of tcc. The tcc bundle is also where V's
# prebuilt collector comes from, so the collector is built from V's source
# here and installed where the bundle would have put it.
#
# usage: setup-v.sh [dir]
set -eu

# A runner's fetch can stall rather than fail (a macos-15-intel release
# build sat 9 minutes on one blob, then died): abort a transfer that
# drops under 1 KB/s for a minute, and retry the network steps.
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
	[ "${#sha}" -eq 40 ] && ! printf '%s' "$sha" | grep -q '[^0-9a-f]' || {
		echo "pins must be full commit ids: $sha" >&2
		exit 1
	}
done
vroot=${1:-$(mktemp -d "${RUNNER_TEMP:-/tmp}/v.XXXXXXXX")}
mkdir -p "$vroot"
vroot=$(CDPATH='' cd -- "$vroot" && pwd -P)

# commits only (tree:0): enough to prove the pin is on master without
# downloading V's whole history; the checkout then fetches one tree
retry git clone --quiet --filter=tree:0 --no-checkout --single-branch --branch master https://github.com/vlang/v "$vroot"
git -C "$vroot" merge-base --is-ancestor "$pin" origin/master || {
	echo "$pin is not on vlang/v master" >&2
	exit 1
}
retry git -C "$vroot" checkout --quiet --detach "$pin"

git init --quiet "$vroot/vc"
retry git -C "$vroot/vc" fetch --quiet --depth 1 https://github.com/vlang/vc "$vc"
git -C "$vroot/vc" checkout --quiet --force --detach "$vc"
echo "V $pin from vc $vc; system C compiler:"
"${CC:-cc}" --version
# vc's v.c includes headers by V's CI checkout path (vlang/v#32312)
for c in "$vroot/vc/v.c" "$vroot/vc/v_win.c"; do
	if [ -f "$c" ]; then
		VROOT="$vroot" perl -pi -e 's{^#include "/home/runner/work/v/v/}{#include "$ENV{VROOT}/}' "$c"
	fi
done

# local=1: no downloads (vc is already here, and no tcc bundle)
bundled="-cc ${CC:-cc} -d use_bundled_libgc"
make -C "$vroot" local=1 CC="${CC:-cc}" VFLAGS="$bundled"

# V links thirdparty/tcc/lib/libgc.a by default. A flag cannot stand in for
# the missing archive: `v test` (0.5.3) does not pass VFLAGS on to the
# programs a test compiles. So V builds its collector once, with its own
# flags, and that object becomes the archive. The program must allocate: V
# links no collector into one that does not.
vtmp=$(mktemp -d "${RUNNER_TEMP:-/tmp}/vtmp.XXXXXXXX")
echo 'fn main() { println([]int{len: 3}.len) }' > "$vtmp/alloc.v"
VTMP="$vtmp" VFLAGS="$bundled" "$vroot/v" -o "$vtmp/alloc" "$vtmp/alloc.v"
gc=$(find "$vtmp" -name 'gc_o_*.o')
if [ -z "$gc" ] || [ "$(printf '%s\n' "$gc" | wc -l)" -ne 1 ]; then
	echo "expected one collector object under $vtmp, found: ${gc:-none}" >&2
	exit 1
fi
mkdir -p "$vroot/thirdparty/tcc/lib"
ar rcs "$vroot/thirdparty/tcc/lib/libgc.a" "$gc"
# no flags from here on: the archive has to be enough
env -u VFLAGS "$vroot/v" run "$vtmp/alloc.v"
rm -rf "${vtmp:?}"

if [ -n "${GITHUB_PATH:-}" ]; then
	echo "$vroot" >> "$GITHUB_PATH"
fi
"$vroot/v" version
