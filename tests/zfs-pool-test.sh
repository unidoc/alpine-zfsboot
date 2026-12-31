#!/bin/sh
# zfs-pool-test.sh - the pool import code of init/init and boot-dataset.sh
# against REAL pools on loop devices. run-tests.sh stubs zpool, so it shows
# which commands run, not what ZFS does with them: two pools of one name, an
# import by GUID, a read-only import and the read-write re-import.
#
# Needs root and a working zfs (modprobe zfs, zfsutils). Creates and destroys
# only its own pools, named azbtest and azbother.
set -u

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"
LOOPS=""
pass=0 failed=0
ok() { pass=$((pass + 1)); echo "  ok - $*"; }
bad() { failed=$((failed + 1)); echo "  FAIL - $*"; }
die() { echo "cannot run: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "not root"
command -v zpool >/dev/null || die "no zpool"
zpool list -H -o name 2>/dev/null | grep -qxE 'azbtest|azbother' && die "a pool named azbtest or azbother is already imported"

cleanup() {
    zpool export azbtest 2>/dev/null
    zpool export azbother 2>/dev/null
    for l in $LOOPS; do losetup -d "$l" 2>/dev/null; done
    rm -rf "$W"
}
trap cleanup EXIT

# new_disk NAME - a 128 MB file on a loop device; its path is left in $dev.
new_disk() {
    truncate -s 128M "$W/$1" || die "truncate"
    dev="$(losetup --show -f "$W/$1")" || die "losetup"
    LOOPS="$LOOPS $dev"
}

# new_pool NAME DISK - a pool with a bootfs, exported; its GUID in $guid.
new_pool() {
    new_disk "$2"
    zpool create -f -O mountpoint=none "$1" "$dev" || die "zpool create $1"
    zfs create -p "$1/ROOT/alpine" || die "zfs create"
    zpool set bootfs="$1/ROOT/alpine" "$1" || die "zpool set bootfs"
    guid="$(zpool get -H -o value guid "$1")"
    zpool export "$1" || die "zpool export $1"
}

new_pool azbtest mine
mine="$guid" mine_dev="$dev"
new_pool azbtest foreign
foreign="$guid"
new_pool azbother other

# The code under test, taken from the scripts themselves.
msg() { echo "MSG: $*"; }
fail() { echo "FAIL: $*"; }
start_rescue_ssh() { :; }
esp_check_pool_identity() { :; }
eval "$(sed -n '/^attempt_pool_import() {/,/^}/p' "$REPO_ROOT/init/init")"
import_extras="$(sed -n '/^for extra in .*zpool import -d \/dev/,/^done/p' "$REPO_ROOT/init/init")"
reimport="$(sed -n '/^if \[ "$(zpool get -H -o value readonly/,/^fi/p' "$REPO_ROOT/init/boot-dataset.sh")"
[ -n "$import_extras" ] && [ -n "$reimport" ] || die "the code under test was not found"

POOL=azbtest
ALPINE_ZFSBOOT_BOOTCHECK="" ALPINE_ZFSBOOT_BOOTCHECK_MAX=""

imported_guid() { zpool get -H -o value guid azbtest 2>/dev/null; }

echo "== two pools of one name =="
POOL_GUID=""
attempt_pool_import >/dev/null 2>&1
if [ -n "$POOL_IMPORT_ERROR" ] && [ -z "$(imported_guid)" ]; then
    ok "without a pin neither is imported"
else
    bad "without a pin: guid $(imported_guid), error '$POOL_IMPORT_ERROR'"
fi

for want in "$mine" "$foreign"; do
    POOL_GUID="azbtest:$want"
    attempt_pool_import >/dev/null 2>&1
    if [ -z "$POOL_IMPORT_ERROR" ] && [ "$(imported_guid)" = "$want" ] && [ "$BOOTFS" = azbtest/ROOT/alpine ]; then
        ok "the pin imports exactly pool $want"
    else
        bad "pin $want: imported '$(imported_guid)', error '$POOL_IMPORT_ERROR'"
    fi
    zpool export azbtest || die "zpool export azbtest"
done

echo "== no ESP selected, one pin, two pools of the name =="
mkdir -p "$W/tmp"
echo "azbtest:$foreign" > "$W/tmp/esp-pins"
POOL_GUID=""
ROOTFS="$W" attempt_pool_import >/dev/null 2>&1
if [ -n "$POOL_IMPORT_ERROR" ] && [ -z "$(imported_guid)" ]; then
    ok "the pin does not choose between them"
else
    bad "one pin, two pools: imported '$(imported_guid)', error '$POOL_IMPORT_ERROR'"
    zpool export azbtest 2>/dev/null
fi
rm -f "$W/tmp/esp-pins"

echo "== the pinned pool is missing =="
losetup -d "$mine_dev" || die "losetup -d"
POOL_GUID="azbtest:$mine"
attempt_pool_import >/dev/null 2>&1
if [ -n "$POOL_IMPORT_ERROR" ] && [ -z "$(imported_guid)" ]; then
    ok "the other pool of the same name is not imported in its place"
else
    bad "missing pool: imported '$(imported_guid)', error '$POOL_IMPORT_ERROR'"
fi

echo "== other pools are read-only until booted from =="
eval "$import_extras"
if [ "$(zpool get -H -o value readonly azbother 2>/dev/null)" = on ]; then
    ok "the other pool is imported read-only"
else
    bad "azbother readonly='$(zpool get -H -o value readonly azbother 2>&1)'"
    # the loop under test hides these, so show what it saw and what ZFS said
    echo "--- zpool import -d /dev:"; zpool import -d /dev 2>&1 | cat -A
    echo "--- the read-only import itself:"; zpool import -f -N -o readonly=on -d /dev azbother 2>&1
    echo "--- exit $?"
fi
POOL=azbother
eval "$reimport"
if [ "$(zpool get -H -o value readonly azbother 2>/dev/null)" = off ]; then
    ok "booting from it re-imports it read-write"
else
    bad "after re-import: readonly='$(zpool get -H -o value readonly azbother 2>&1)'"
fi

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
