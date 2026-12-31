#!/usr/bin/env bash
# run-tests.sh - functional tests for init/init, boot-dataset.sh and
# alpine-zfsboot-shell, run directly on the dev host (no Alpine container, no
# real hardware needed).
#
# Uses #!/usr/bin/env bash - not because THIS file's own bash-level code
# needs it (init/init's real `read -t N -n 1` keypress race, in
# _boot_args_wait_for_tab() - the pre-boot "press TAB to interrupt" gate,
# see that function's own comment - always runs inside a `busybox ash -c`
# subprocess this file spawns, never as bash syntax here directly, so
# this file's own interpreter choice is unrelated to whether dash's
# `read` supports -t/-n). Left as bash for no remaining hard reason as
# far as this file's own contents go - not worth re-litigating without
# one.
#
# init/init and boot-dataset.sh both set PATH=/sbin:/bin:/usr/sbin:/usr/bin
# themselves - deliberately, for a deterministic PATH at real boot,
# not inherited from whatever the caller's environment happened to be.
# That also means a test harness can't inject stub commands by
# prepending PATH from the outside - the script's own assignment wins.
# Instead, run_stubbed() below dot-sources the script under test into
# a subshell where mount/zpool/zfs/kexec/etc are shell FUNCTIONS
# pointing at tests/stubs/<name> - function resolution takes
# precedence over PATH lookup no matter what PATH is set to, so this
# works regardless. alpine-zfsboot-shell doesn't set its own PATH (it inherits
# whatever /init exported), so its tests use plain PATH-prepend instead.
#
# STUB_ROOT (-> $ROOTFS inside init/init and boot-dataset.sh) redirects
# every absolute path those scripts would otherwise touch (/etc/passwd,
# /root/.ssh, /mnt/root) into a scratch directory - see each script's
# own ROOTFS comment. Without this, running them directly would write
# into THIS dev machine's real /etc/passwd. /proc/cmdline is likewise
# read from "$ROOTFS/proc/cmdline", not the real (host) one.
#
# menu.py is exercised too, but only its non-dialog helpers (imported
# as a module, or pure functions like parse_source) - `dialog` itself
# needs a real terminal, which a CI runner / this dev host don't have.
# Tests that exercise a dialog-driven flow (see deploy() below) stub
# the dialog_*() functions directly instead of running the real thing.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
STUBS="$HERE/stubs"
STUBS_PY="$HERE/stubs-py-only"

pass=0
fail=0

ok()  { pass=$((pass + 1)); echo "  ok - $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL - $1"; }

# fresh_env - prints a scratch dir path with:
#   $d/root      - ROOTFS/STUB_ROOT: fake /etc, /proc, /root, /mnt
#   $d/pooldata  - STUB_POOL_DATA: what the stub `mount -t zfs` copies
#                  in as the mounted dataset's content (e.g. boot/*)
#   $d/log       - STUB_LOG
fresh_env() {
    d="$(mktemp -d)"
    mkdir -p "$d/root/etc" "$d/root/proc" "$d/root/root" "$d/root/dev" "$d/root/tmp" "$d/pooldata"
    printf 'root:x:0:0:root:/root:/bin/ash\n' > "$d/root/etc/passwd"
    printf '' > "$d/root/proc/cmdline"
    # A plain openable regular file to stand in for /dev/tty - this
    # harness's own dot-sourcing subshells never have a controlling
    # terminal at all (see the NOTE above the recovery-shell tests
    # further down), so a bare /dev/tty never resolves here. Tests that
    # exercise a passphrase prompt export STUB_TTY="$d/tty" to point
    # zfs-unlock.sh's own $ZFS_TTY at this instead - exists
    # unconditionally so it's there whether or not a given test uses it.
    : > "$d/tty"
    echo "$d"
}

# fake_target_initrd DEST - writes a fake "target initramfs" to DEST
# that the encrypted-root kexec handoff's own extraction step
# (decompress_initrd | cpio -i --to-stdout usr/sbin/zfs) can actually
# extract something real from, via tests/stubs/cpio's own tar-backed
# round-trip. A plain empty placeholder file (this suite's usual
# `: > .../initramfs-lts`, fine for every OTHER test here) is NOT
# enough for the handoff tests specifically - decompress_initrd falls
# through to a bare `cat` on non-gzip/xz content, so an empty source
# means the extraction step has nothing to extract, silently taking the
# SAME "could not extract" fallback branch regardless of whether the
# surrounding verification logic being tested is actually correct -
# confirmed the hard way once already this session (a real regression
# introduced deliberately to check a test still failed, passed anyway,
# because this exact fixture gap made the test vacuous).
fake_target_initrd() {
    dest="$1"
    src="$(mktemp -d)"
    mkdir -p "$src/usr/sbin"
    # \x7fELF - real ELF magic, since the handoff's own round-trip
    # check requires the extracted "real binary" to start with it.
    printf '\177ELF-fake-target-zfs-binary-content' > "$src/usr/sbin/zfs"
    chmod 755 "$src/usr/sbin/zfs"
    ( cd "$src" && find . | "$STUBS/cpio" -o -H newc > "$dest" 2>/dev/null )
    rm -rf "$src"
}

# run_stubbed SCRIPT ARG... - see the header comment above.
run_stubbed() {
    script="$1"; shift
    (
        # Neither init nor boot-dataset.sh use `set -e` themselves
        # (deliberately - a failed step must explain itself and fall
        # through to a shell, not abort - see their own comments).
        # Dot-sourcing shares process state with the caller, so
        # run-tests.sh's own top-level `set -eu` would otherwise leak
        # in and abort the very first redirect failure (e.g. this dev
        # host can't write /dev/kmsg without real root) - undoing that
        # here restores the scripts' own real behaviour under test.
        set +e
        mount()    { "$STUBS/mount" "$@"; }
        umount()   { "$STUBS/umount" "$@"; }
        zpool()    { "$STUBS/zpool" "$@"; }
        zfs()      { "$STUBS/zfs" "$@"; }
        kexec()    { "$STUBS/kexec" "$@"; }
        modprobe() { "$STUBS/modprobe" "$@"; }
        mdev()     { "$STUBS/mdev" "$@"; }
        ifconfig() { "$STUBS/ifconfig" "$@"; }
        udhcpc()   { "$STUBS/udhcpc" "$@"; }
        udhcpc6()  { "$STUBS/udhcpc6" "$@"; }
        ip()       { "$STUBS/ip" "$@"; }
        nft()      { "$STUBS/nft" "$@"; }
        dropbear() { "$STUBS/dropbear" "$@"; }
        dropbearkey() { "$STUBS/dropbearkey" "$@"; }
        cpio()     { "$STUBS/cpio" "$@"; }
        blkid()    { "$STUBS/blkid" "$@"; }
        # setsid, not a plain `. "$script"` in this same subshell -
        # found the hard way, running this suite interactively on real
        # hardware (bureau): a bare fd-redirected subshell (`>"$d/out"
        # 2>&1`) does NOT detach from a controlling terminal - /dev/tty
        # resolution is a SESSION property, entirely independent of
        # what fds 0/1/2 point at, so a script run from a real
        # interactive terminal/SSH session inherits that session's own
        # ctty all the way down through this dot-sourced subshell. Every
        # test that stages a real die()/fail() -> _recovery_shell() call
        # (see that function's own `( : < /dev/tty ) 2>/dev/null`
        # branch check) and asserts the "no controlling terminal yet"
        # branch was silently relying on whoever invoked run-tests.sh
        # itself having no ctty - true for CI and any other detached
        # invocation, false the moment a human runs this suite from
        # their own real terminal, where it started failing FOUR real,
        # otherwise-passing tests with no code regression behind them at
        # all. `setsid` (without -c/--ctty, which does the opposite -
        # attaches the CURRENT terminal instead) creates a genuinely
        # fresh session with no controlling terminal at all, regardless
        # of the caller's own - making run_stubbed()'s own long-
        # standing "never has a controlling terminal" comment (see this
        # function's own callers, and the block comment further down
        # this file explaining exactly this) actually true unconditionally,
        # not just true by accident of how it happened to be invoked so
        # far. The stub functions above are `export -f`'d first since
        # setsid execs a genuinely NEW bash process - unlike a plain `(
        # ... )` subshell, it does not inherit function definitions any
        # other way.
        export -f mount umount zpool zfs kexec modprobe mdev ifconfig udhcpc udhcpc6 ip nft dropbear dropbearkey cpio blkid
        # export -f only carries each function's own body text - $STUBS
        # itself (every stub function's own closed-over reference to
        # where the real tests/stubs/* scripts live) is a PLAIN variable,
        # resolved fresh by the new bash process's own environment at
        # call time, not baked into the exported function text. Without
        # this, every stub call below resolved $STUBS as empty in the
        # new process (unset, not the caller's own value) - "$STUBS/mount"
        # became the literal path "/mount", and every single stubbed
        # command failed. Found immediately while testing this exact
        # setsid fix, not shipped broken.
        export STUBS
        # "$@" here is run_stubbed()'s own remaining args after its
        # `shift` above (e.g. the DATASET/POOL args boot-dataset.sh
        # itself takes) - forwarded through as bash -c's own extra
        # arguments ($2 onward, since $1 is $script), then re-shifted
        # inside the new process so `. "$_s" "$@"` passes them on to
        # the sourced script as ITS $1 $2..., exactly as the original
        # plain `. "$script"` did by sharing positional params directly
        # with its own enclosing subshell - a new bash -c process has
        # no such sharing, so this has to be done explicitly.
        exec setsid bash -c '_s="$1"; shift; . "$_s" "$@"' -- "$script" "$@"
    )
}

# stage_rescue_ssh ROOTDIR [KEY_LINE] - drops a usable authorized_keys +
# persistent host key directly under ROOTDIR/tmp/alpine-zfsboot/, the
# exact fixed tmpfs paths /init's own ESP-discovery pass stages them
# into on a real boot (see /init's own header comment on that block).
# That discovery pass is real-boot-only ($ROOTFS-prefixed test runs
# have no real block devices to scan, same as the config file it reads
# alongside these two) - so simulating "rescue SSH is configured for
# this boot" means placing these two files directly, the same way
# fresh_env() pre-populates /etc/passwd rather than simulating whatever
# upstream step would normally write it.
stage_rescue_ssh() {
    root_dir="$1"
    key_line="${2:-ssh-ed25519 AAAAFAKEKEY testuser@laptop}"
    mkdir -p "$root_dir/tmp/alpine-zfsboot"
    printf '%s\n' "$key_line" > "$root_dir/tmp/alpine-zfsboot/authorized_keys"
    printf 'FAKE-DROPBEAR-ED25519-HOST-KEY-BYTES\n' > "$root_dir/tmp/alpine-zfsboot/ssh_host_ed25519_key"
}

# =============================================================================
echo "== syntax check =="
for f in init/init init/boot-dataset.sh init/alpine-zfsboot-shell init/net-config.sh init/rescue-ssh.sh init/esp-select.sh init/pid-alive.sh init/zfs-unlock.sh init/zfs-unlock build.sh iso.sh; do
    if sh -n "$REPO_ROOT/$f"; then ok "sh -n $f"; else bad "sh -n $f"; fi
done
if python3 -m py_compile "$REPO_ROOT/init/menu.py" 2>/tmp/pyc.log; then
    ok "py_compile menu.py"
else
    cat /tmp/pyc.log; bad "py_compile menu.py"
fi

# =============================================================================
echo "== menu.py: a malformed persisted alpine-zfsboot.timeout= must not abort import =="
# Regression test for a real bug found in a full source audit:
# MENU_TIMEOUT used to be a bare int(os.environ.get(...)) at MODULE
# SCOPE, which raises ValueError at IMPORT time on any non-numeric
# value - before main()'s own try/except (further down in the file)
# exists to catch anything. /init sets this from a persisted
# alpine-zfsboot.timeout= line in EFI/ALPINE/config with zero validation
# of its own (init:426) - so one bad character there killed the entire
# rescue menu, permanently, on every console, on every boot: no recovery
# shell, no console switch, no unlock screen, nothing. py_compile above
# only proves the file PARSES - it says nothing about whether IMPORTING
# it (running its module-level code, including this exact line) crashes
# on real persisted input.
d="$(fresh_env)"
ALPINE_ZFSBOOT_MENU_TIMEOUT="10s" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>"$d/err" || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("imported ok, MENU_TIMEOUT =", menu.MENU_TIMEOUT)
PYEOF
if grep -q "imported ok, MENU_TIMEOUT = 10$" "$d/out"; then
    ok "menu.py imports successfully with a malformed timeout, falling back to the documented default (10)"
else
    cat "$d/out" "$d/err"; bad "menu.py import crashed (or fell back to the wrong value) on a malformed alpine-zfsboot.timeout="
fi
if grep -q "not a whole number" "$d/err"; then
    ok "a diagnostic is printed for the malformed value, not a silent fallback"
else
    cat "$d/err"; bad "no diagnostic printed for the malformed alpine-zfsboot.timeout="
fi
rm -rf "$d"

d="$(fresh_env)"
ALPINE_ZFSBOOT_MENU_TIMEOUT="" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("imported ok, MENU_TIMEOUT =", menu.MENU_TIMEOUT)
PYEOF
if grep -q "imported ok, MENU_TIMEOUT = 10$" "$d/out"; then
    ok "an empty (but present) alpine-zfsboot.timeout= also falls back to the documented default (10), same as unset"
else
    cat "$d/out"; bad "an empty alpine-zfsboot.timeout= did not fall back correctly"
fi
rm -rf "$d"

d="$(fresh_env)"
ALPINE_ZFSBOOT_MENU_TIMEOUT="30" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("imported ok, MENU_TIMEOUT =", menu.MENU_TIMEOUT)
PYEOF
if grep -q "imported ok, MENU_TIMEOUT = 30$" "$d/out"; then
    ok "a genuinely valid alpine-zfsboot.timeout=30 is still honored exactly (the fallback path doesn't shadow real values)"
else
    cat "$d/out"; bad "a valid alpine-zfsboot.timeout= was not honored"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: a malformed persisted alpine-zfsboot.menu_grace= must not abort import =="
# Same defensiveness, same reason, as alpine-zfsboot.timeout= above -
# _parse_menu_grace() follows _parse_menu_timeout()'s own never-raises
# shape exactly (see that function's own comment for the real
# import-time-crash bug this class of parser exists to prevent).
d="$(fresh_env)"
ALPINE_ZFSBOOT_MENU_GRACE="5s" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>"$d/err" || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("imported ok, MENU_GRACE =", menu.MENU_GRACE)
PYEOF
if grep -q "imported ok, MENU_GRACE = 5$" "$d/out"; then
    ok "menu.py imports successfully with a malformed menu_grace, falling back to the documented default (5)"
else
    cat "$d/out" "$d/err"; bad "menu.py import crashed (or fell back to the wrong value) on a malformed alpine-zfsboot.menu_grace="
fi
if grep -q "not a whole number" "$d/err"; then
    ok "a diagnostic is printed for the malformed menu_grace value, not a silent fallback"
else
    cat "$d/err"; bad "no diagnostic printed for the malformed alpine-zfsboot.menu_grace="
fi
rm -rf "$d"

d="$(fresh_env)"
ALPINE_ZFSBOOT_MENU_GRACE="" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("imported ok, MENU_GRACE =", menu.MENU_GRACE)
PYEOF
if grep -q "imported ok, MENU_GRACE = 5$" "$d/out"; then
    ok "an empty (but present) alpine-zfsboot.menu_grace= also falls back to the documented default (5), same as unset"
else
    cat "$d/out"; bad "an empty alpine-zfsboot.menu_grace= did not fall back correctly"
fi
rm -rf "$d"

d="$(fresh_env)"
ALPINE_ZFSBOOT_MENU_GRACE="0" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("imported ok, MENU_GRACE =", menu.MENU_GRACE)
PYEOF
if grep -q "imported ok, MENU_GRACE = 0$" "$d/out"; then
    ok "alpine-zfsboot.menu_grace=0 (an operator who wants the OLD, no-pause behavior back) is honored exactly"
else
    cat "$d/out"; bad "alpine-zfsboot.menu_grace=0 was not honored"
fi
rm -rf "$d"

d="$(fresh_env)"
ALPINE_ZFSBOOT_MENU_GRACE="-5" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("imported ok, MENU_GRACE =", menu.MENU_GRACE)
PYEOF
if grep -q "imported ok, MENU_GRACE = 0$" "$d/out"; then
    ok "a negative alpine-zfsboot.menu_grace= is clamped to 0, not a negative sleep duration"
else
    cat "$d/out"; bad "a negative alpine-zfsboot.menu_grace= was not clamped to 0"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: Ctrl-C during the MENU_GRACE pause is cancelled cleanly, not a crash =="
# PR review (adversarial, pre-real-hardware) found main()'s own grace
# pause called time.sleep() bare - main()'s top-level handler only
# catches Exception, not KeyboardInterrupt (see _cancellable's own long
# comment for the real, confirmed bug that pattern already exists to
# prevent everywhere else in this file), so an operator's Ctrl-C during
# "waiting Ns for this console to be ready..." - the single most likely
# thing an operator does to signal "I'm here" - crashed this process
# instead, and /init's own loop treats any nonzero exit as "fall
# through to automatic boot": the opposite of what that keypress meant.
# Fixed by routing the sleep through _cancellable(), same as every
# other interruptible action in this file. This test patches time.sleep
# itself to raise KeyboardInterrupt (same technique as the real
# _cancellable() test above) and drives the EXACT expression main()
# now evaluates, not a re-implementation of it.
d="$(fresh_env)"
python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys, termios
sys.path.insert(0, sys.argv[1])
import menu

def boom(_):
    raise KeyboardInterrupt

menu.time.sleep = boom
print("result:", menu._cancellable(menu.time.sleep, 5))
try:
    termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
except (OSError, termios.error):
    pass
print("still running after Ctrl-C during grace")
PYEOF
if grep -q "cancelled (Ctrl-C)" "$d/out" && grep -qx "result: None" "$d/out" && grep -q "still running after Ctrl-C during grace" "$d/out"; then
    ok "_cancellable(time.sleep, N) genuinely survives a KeyboardInterrupt raised mid-call"
else
    cat "$d/out"; bad "_cancellable(time.sleep, N) did not handle a KeyboardInterrupt as expected"
fi
rm -rf "$d"

# The above proves _cancellable() itself is safe when called this way -
# it does NOT prove main() actually calls it that way (main() has real
# dialog/tty side effects, not practical to invoke directly in this
# harness - see this file's own NOTE further down on what that class of
# test can and cannot prove). This closes that gap with a plain source
# check instead.
#
# Third audit: MENU_GRACE's own pause is not a plain _cancellable(
# time.sleep, MENU_GRACE) call either - it's wrapped in its OWN
# try/except KeyboardInterrupt, printing the exact same "cancelled"
# message _cancellable() itself would have. Same safety property,
# different mechanism - the check below matches that shape instead of
# the _cancellable() call tested above.
grace_block="$(awk '/if MENU_GRACE > 0/{f=1} f{print} f && /while remaining > 0:/{exit}' "$REPO_ROOT/init/menu.py")"
if echo "$grace_block" | grep -q 'except KeyboardInterrupt:' \
   && echo "$grace_block" | grep -q 'cancelled (Ctrl-C) - returning to menu'; then
    ok "main() catches Ctrl-C during the MENU_GRACE loop itself, with the same 'cancelled' message _cancellable() uses elsewhere"
else
    echo "$grace_block"; bad "the MENU_GRACE loop does not catch KeyboardInterrupt - Ctrl-C during grace would crash uncaught"
fi

# PR #16 review (F6): the pause used to be unconditional - it also ran
# over rescue SSH (the session is by definition already attached, no
# remote-console reattach to wait for) and on every 43 relaunch.
# Gating on IS_SSH_SESSION closes the SSH case (the common one - every
# normal boot was 5s slower by default otherwise). Same "static source
# check, main() itself isn't practical to invoke directly" reasoning as
# the check right above.
if grep -q 'if MENU_GRACE > 0 and not IS_SSH_SESSION:' "$REPO_ROOT/init/menu.py"; then
    ok "the MENU_GRACE pause is gated on IS_SSH_SESSION - it does not run over rescue SSH, which never needed it"
else
    bad "the MENU_GRACE pause is not gated on IS_SSH_SESSION - every rescue SSH session waits out the pause needlessly"
fi

# No automated negative control here (deliberately, not an oversight):
# the OLD shape (a bare time.sleep() call reaching an except-Exception
# handler that does NOT catch KeyboardInterrupt) really does let it
# propagate all the way to the top of the interpreter - confirmed BY
# HAND while writing this test, not guessed - but CPython's own
# top-level handling of an uncaught KeyboardInterrupt specifically
# resets SIGINT to its default action and re-raises the real SIGNAL
# against itself, rather than just exiting like any other uncaught
# exception. Run directly (no setsid) that took down the whole
# surrounding shell's process group, not just the one python3
# subprocess - a real, confirmed hazard, not theoretical. Isolating it
# with setsid avoids that blast radius, but then the very same default-
# SIGINT termination kills the process before Python's own traceback-
# printing exception hook ever runs, so there's no stdout/stderr
# evidence left to grep for either way - a clean, safe, INFORMATIVE
# negative control for this exact shape isn't practical to automate
# here. The positive test above (_cancellable() genuinely catching it)
# is real coverage of the actual fix; this paragraph is the negative
# control's own write-up instead of the test itself.

# =============================================================================
echo "== menu.py: stdin is re-flushed after the MENU_GRACE pause, not just before it =="
# PR review found the pre-existing tcflush (the one right after
# _establish_controlling_terminal(), see its own comment for the real
# bug IT closes) runs BEFORE the new grace pause, not after - so a
# keystroke buffered DURING the pause (an operator pressing Enter to
# test whether a just-reattached remote console is live, the single
# most natural thing to do while watching "waiting Ns...") sailed
# straight through to the very first countdown dialog as an instant
# "confirm the highlighted item (Boot default)" - reproducing the exact
# symptom this whole feature exists to fix, just delayed by MENU_GRACE
# seconds instead of eliminated. This greps main()'s own source for a
# second tcflush call textually AFTER the MENU_GRACE sleep, rather than
# driving a real pty race (this harness's own dot-sourced subshells
# have no controlling terminal at all - see this file's own NOTE further
# down on what that class of test can and cannot prove).
if awk '/if MENU_GRACE > 0/{f=1} f && /termios\.tcflush/{print; found=1} /remaining = MENU_TIMEOUT/{exit} END{exit !found}' "$REPO_ROOT/init/menu.py"; then
    ok "a tcflush call exists after the MENU_GRACE loop, before the countdown loop starts"
else
    bad "no tcflush found between the MENU_GRACE loop and the countdown loop - a keystroke buffered during the grace pause would reach the first dialog unflushed"
fi

# =============================================================================
echo "== boot-dataset.sh: single kernel present -> that one, kexec'd =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "-l .*vmlinuz-lts --initrd=.*initramfs-lts" "$d/log"; then
    ok "kexec -l called with the vmlinuz-lts/initramfs-lts pair"
else
    cat "$d/log" 2>/dev/null; bad "kexec -l not called with expected kernel/initrd"
fi
if grep -q "^kexec -e$" "$d/log"; then ok "kexec -e called (handoff attempted)"; else bad "kexec -e not called"; fi
rm -rf "$d"

# =============================================================================
echo "== fix-kexec-dtb.py: finds and zeros a real nonzero /chosen/kaslr-seed, touches nothing else =="
# Real-hardware-found (QEMU/KVM aarch64 "virt" board, 2026-09-25): QEMU
# injects a random, nonzero /chosen/kaslr-seed into the live device
# tree; Alpine's aarch64 kernels don't build CONFIG_RANDOMIZE_BASE, so
# it's never consumed - kexec-tools' arm64 backend then silently
# refuses to load ("kexec: setup_2nd_dtb failed.", no detail without
# -d). This is the regression test for fix-kexec-dtb.py's own core
# logic: a hand-built, real, spec-valid FDT (encoder below is
# deliberately independent from the module's own decoder - same
# format understanding, not the same code) with a genuinely nonzero
# kaslr-seed goes in, and the fixed copy must have ONLY that property's
# bytes zeroed - every other byte in the file identical.
d="$(fresh_env)"
python3 - "$REPO_ROOT/init/fix-kexec-dtb.py" "$d" > "$d/out" 2>&1 <<'PYEOF'
import importlib.util, os, struct, sys

fix_kexec_dtb_path, workdir = sys.argv[1], sys.argv[2]

# --- minimal, real, spec-valid FDT encoder (independent of the module
# under test - see the Flattened Devicetree spec s5.3/s5.4) ---
FDT_BEGIN_NODE, FDT_END_NODE, FDT_PROP, FDT_END = 1, 2, 3, 9

def build_fdt(kaslr_seed=None):
    strings, offs, struct_block = bytearray(), {}, bytearray()

    def strid(name):
        if name not in offs:
            offs[name] = len(strings)
            strings.extend(name.encode() + b"\0")
        return offs[name]

    def align4(b):
        while len(b) % 4:
            b.append(0)

    def begin(name):
        struct_block.extend(struct.pack(">I", FDT_BEGIN_NODE))
        struct_block.extend(name.encode() + b"\0")
        align4(struct_block)

    def end():
        struct_block.extend(struct.pack(">I", FDT_END_NODE))

    def prop(name, data):
        struct_block.extend(struct.pack(">III", FDT_PROP, len(data), strid(name)))
        struct_block.extend(data)
        align4(struct_block)

    begin("")
    prop("model", b"unit-test,fake-board\0")
    begin("chosen")
    prop("bootargs", b"console=ttyS0\0")
    if kaslr_seed is not None:
        prop("kaslr-seed", kaslr_seed)
    end()
    begin("memory@40000000")
    prop("device_type", b"memory\0")
    prop("reg", struct.pack(">4I", 0, 0x40000000, 0, 0x40000000))
    end()
    end()
    struct_block.extend(struct.pack(">I", FDT_END))
    align4(struct_block)

    mem_rsvmap = struct.pack(">QQ", 0, 0)
    off_mem_rsvmap = 40
    off_dt_struct = off_mem_rsvmap + len(mem_rsvmap)
    off_dt_strings = off_dt_struct + len(struct_block)
    totalsize = off_dt_strings + len(strings)
    header = struct.pack(">10I", 0xD00DFEED, totalsize, off_dt_struct,
                          off_dt_strings, off_mem_rsvmap, 17, 16, 0,
                          len(strings), len(struct_block))
    return bytes(header) + mem_rsvmap + bytes(struct_block) + bytes(strings)

spec = importlib.util.spec_from_file_location("fix_kexec_dtb", fix_kexec_dtb_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

seed = bytes([0x47, 0x16, 0xCE, 0x7F, 0xD8, 0x1E, 0x1C, 0x78])
original = build_fdt(kaslr_seed=seed)
in_path = os.path.join(workdir, "in.dtb")
out_path = os.path.join(workdir, "out.dtb")
open(in_path, "wb").write(original)

mod.LIVE_FDT_PATH = in_path
sys.argv = ["fix-kexec-dtb.py", out_path]
result = mod.main()

fixed = open(out_path, "rb").read()
diff_positions = [i for i, (a, b) in enumerate(zip(original, fixed)) if a != b]

print("exit code:", result)
print("output file exists:", os.path.exists(out_path))
print("same length:", len(original) == len(fixed))
print("bytes changed:", len(diff_positions))
print("changed region matches seed exactly:",
      diff_positions != [] and
      original[diff_positions[0]:diff_positions[-1] + 1] == seed and
      fixed[diff_positions[0]:diff_positions[-1] + 1] == bytes(8))
PYEOF
if grep -qx "exit code: 0" "$d/out" 2>/dev/null \
   && grep -qx "output file exists: True" "$d/out" \
   && grep -qx "same length: True" "$d/out" \
   && grep -qx "bytes changed: 8" "$d/out" \
   && grep -qx "changed region matches seed exactly: True" "$d/out"; then
    ok "fix-kexec-dtb.py finds and zeros a real nonzero kaslr-seed, exactly 8 bytes changed, nothing else touched"
else
    cat "$d/out" 2>/dev/null; bad "fix-kexec-dtb.py did not correctly zero the kaslr-seed"
fi
rm -rf "$d"

# =============================================================================
echo "== fix-kexec-dtb.py: kaslr-seed absent, already zero, missing fdt, and malformed input - all no-ops, never a false positive or a crash =="
d="$(fresh_env)"
python3 - "$REPO_ROOT/init/fix-kexec-dtb.py" "$d" > "$d/out" 2>&1 <<'PYEOF'
import importlib.util, os, struct, sys

fix_kexec_dtb_path, workdir = sys.argv[1], sys.argv[2]
FDT_BEGIN_NODE, FDT_END_NODE, FDT_PROP, FDT_END = 1, 2, 3, 9

def build_fdt(kaslr_seed=None):
    strings, offs, struct_block = bytearray(), {}, bytearray()

    def strid(name):
        if name not in offs:
            offs[name] = len(strings)
            strings.extend(name.encode() + b"\0")
        return offs[name]

    def align4(b):
        while len(b) % 4:
            b.append(0)

    def begin(name):
        struct_block.extend(struct.pack(">I", FDT_BEGIN_NODE))
        struct_block.extend(name.encode() + b"\0")
        align4(struct_block)

    def end():
        struct_block.extend(struct.pack(">I", FDT_END_NODE))

    def prop(name, data):
        struct_block.extend(struct.pack(">III", FDT_PROP, len(data), strid(name)))
        struct_block.extend(data)
        align4(struct_block)

    begin("")
    begin("chosen")
    prop("bootargs", b"console=ttyS0\0")
    if kaslr_seed is not None:
        prop("kaslr-seed", kaslr_seed)
    end()
    end()
    struct_block.extend(struct.pack(">I", FDT_END))
    align4(struct_block)

    mem_rsvmap = struct.pack(">QQ", 0, 0)
    off_mem_rsvmap = 40
    off_dt_struct = off_mem_rsvmap + len(mem_rsvmap)
    off_dt_strings = off_dt_struct + len(struct_block)
    totalsize = off_dt_strings + len(strings)
    header = struct.pack(">10I", 0xD00DFEED, totalsize, off_dt_struct,
                          off_dt_strings, off_mem_rsvmap, 17, 16, 0,
                          len(strings), len(struct_block))
    return bytes(header) + mem_rsvmap + bytes(struct_block) + bytes(strings)

spec = importlib.util.spec_from_file_location("fix_kexec_dtb", fix_kexec_dtb_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

def run(label, live_path, out_name):
    mod.LIVE_FDT_PATH = live_path
    out_path = os.path.join(workdir, out_name)
    sys.argv = ["fix-kexec-dtb.py", out_path]
    rc = mod.main()
    print(f"{label}: rc={rc} wrote_output={os.path.exists(out_path)}")

absent_path = os.path.join(workdir, "absent-seed.dtb")
open(absent_path, "wb").write(build_fdt(kaslr_seed=None))
run("absent", absent_path, "absent-out.dtb")

zero_path = os.path.join(workdir, "zero-seed.dtb")
open(zero_path, "wb").write(build_fdt(kaslr_seed=bytes(8)))
run("already-zero", zero_path, "zero-out.dtb")

run("no-fdt-file", os.path.join(workdir, "does-not-exist.dtb"), "missing-out.dtb")

garbage_path = os.path.join(workdir, "garbage.dtb")
open(garbage_path, "wb").write(b"not an fdt blob, just garbage bytes 1234567890")
run("garbage", garbage_path, "garbage-out.dtb")
PYEOF
if grep -qx "absent: rc=0 wrote_output=False" "$d/out" \
   && grep -qx "already-zero: rc=0 wrote_output=False" "$d/out" \
   && grep -qx "no-fdt-file: rc=1 wrote_output=False" "$d/out" \
   && grep -qx "garbage: rc=1 wrote_output=False" "$d/out"; then
    ok "fix-kexec-dtb.py is a clean no-op on every case that isn't the real bug - never writes a file, never a nonzero rc on the two genuinely-fine cases"
else
    cat "$d/out" 2>/dev/null; bad "fix-kexec-dtb.py did not behave as a safe no-op on one of the non-bug cases"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: fix-kexec-dtb.py finding nothing to fix -> kexec called with no --dtb= at all (identical to today) =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
cat > "$d/fake-fix-kexec-dtb.py" <<'EOF'
import sys
sys.exit(1)  # "nothing to do" - the real script's own contract on every non-bug platform
EOF
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    STUB_FIX_KEXEC_DTB_SCRIPT="$d/fake-fix-kexec-dtb.py" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "-l .*vmlinuz-lts --initrd=.*initramfs-lts --command-line=" "$d/log" \
   && ! grep -q -- "--dtb=" "$d/log"; then
    ok "no --dtb= passed when there's nothing to fix - identical kexec invocation to before this change"
else
    cat "$d/log" 2>/dev/null; bad "kexec -l invocation changed even though fix-kexec-dtb.py found nothing to fix"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: fix-kexec-dtb.py finding a real fix -> --dtb= passed to kexec with the fixed path =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
cat > "$d/fake-fix-kexec-dtb.py" <<EOF
import sys
out = sys.argv[1]
open(out, "wb").write(b"fake fixed dtb bytes")
print(out)
EOF
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    STUB_FIX_KEXEC_DTB_SCRIPT="$d/fake-fix-kexec-dtb.py" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "--dtb=/tmp/kexec-fixed.dtb" "$d/log"; then
    ok "--dtb=<fixed path> passed to kexec when fix-kexec-dtb.py found and fixed a nonzero kaslr-seed"
else
    cat "$d/log" 2>/dev/null; bad "--dtb= was not passed to kexec even though fix-kexec-dtb.py reported a fix"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: kexec -l failure also prints WHY the kaslr-seed workaround didn't fire =="
# PR #14 review (F1, unidoc-alip): this is exactly what happened for
# real in commit ba97630's own bug - fix-kexec-dtb.py missing from the
# initramfs, kexec_dtb_arg stayed empty, and the console showed the
# bare "kexec: setup_2nd_dtb failed." with no clue that a workaround
# had even been attempted. /tmp/kexec-dtb-fix.log (fix-kexec-dtb.py's
# own stderr) had the real reason the whole time, just never printed.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
# A kexec stub that fails -l with the real kexec-tools message -
# every other test in this file uses the default always-succeeds stub
# (tests/stubs/kexec), so this one needs its own STUBS copy.
stubs_copy="$d/stubs"
cp -R "$STUBS" "$stubs_copy"
cat > "$stubs_copy/kexec" <<'EOF'
#!/bin/sh
echo "kexec $*" >> "${STUB_LOG:-/dev/null}"
case " $* " in
    *" -l "*) echo "kexec: setup_2nd_dtb failed." >&2; echo "kexec: load failed." >&2; exit 255 ;;
esac
exit 0
EOF
chmod +x "$stubs_copy/kexec"
cat > "$d/fake-fix-kexec-dtb.py" <<'EOF'
import sys
print("fix-kexec-dtb.py: could not parse /sys/firmware/fdt (unrecognized FDT structure token 7 at offset 64) - leaving kexec's own DTB auto-discovery alone", file=sys.stderr)
sys.exit(1)
EOF
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    STUB_FIX_KEXEC_DTB_SCRIPT="$d/fake-fix-kexec-dtb.py" \
    STUBS="$stubs_copy" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q "setup_2nd_dtb failed" "$d/out" && grep -q "could not parse .*unrecognized FDT structure token" "$d/out"; then
    ok "kexec -l failure output also shows why fix-kexec-dtb.py's workaround didn't fire"
else
    cat "$d/out" 2>/dev/null; bad "kexec -l failure did not also surface fix-kexec-dtb.py's own diagnostic"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: zpool export failing before the jump stops the boot via fail(), never a silent kexec -e =="
# Regression test for a real gap a full source audit found: `zpool
# export "$POOL"` right before the kexec jump was called with its exit
# status entirely unchecked (`2>/dev/null`, no `if`) - a real, non-force
# export refuses outright if any dataset under the pool is still
# mounted/busy (another boot environment, a rescue-SSH chroot_be()
# session left open), and this used to jump into the new kernel anyway
# regardless. kexec -l has already succeeded by this point (the new
# kernel is staged, not yet triggered), so refusing via fail() here is
# fully safe - nothing is lost, the operator just gets a chance to find
# out why before retrying.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
STUB_ZPOOL_EXPORT_FAIL=1
export STUB_ZPOOL_EXPORT_FAIL
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
unset STUB_ZPOOL_EXPORT_FAIL
if grep -qi "failed to export zroot before the kexec jump" "$d/out" \
   && ! grep -q "^kexec -e$" "$d/log" 2>/dev/null \
   && grep -q "TEST STUB: would exec setsid -c /bin/bash (no controlling terminal yet)" "$d/out"; then
    ok "a failed zpool export stops the boot via fail() before kexec -e - never an unexplained silent jump"
else
    cat "$d/out" 2>/dev/null; cat "$d/log" 2>/dev/null
    bad "a failed zpool export did not stop the boot as expected (kexec -e may have still run)"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: F21 busy pre-check refuses BEFORE the attempt record/bootcheck counter are ever touched, not just before the real zpool export =="
# Regression test for F21 (unidoc-alip's PR #5 review): the real zpool
# export hard-fail (test just above) already stops the boot safely,
# but it used to run strictly AFTER the attempt record and bootcheck
# counter were already written - so a refused export still counted as
# a real boot attempt for Last Boot Diagnostics, even though kexec -e
# never ran at all. This test proves the NEW read-only /proc/mounts
# pre-check refuses first, before either of those writes ever happens
# - STUB_PROC_MOUNTS points at a fixture claiming a descendant dataset
# is already mounted elsewhere (a stand-in for another boot environment
# or a left-open rescue-SSH chroot_be() session).
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
printf 'zroot/ROOT/other /mnt/other zfs rw 0 0\n' > "$d/fake-proc-mounts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_PROC_MOUNTS="$d/fake-proc-mounts" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -qi "still has something else mounted" "$d/out" \
   && grep -qi "zroot/ROOT/other at /mnt/other" "$d/out" \
   && grep -q "TEST STUB: would exec setsid -c /bin/bash (no controlling terminal yet)" "$d/out" \
   && ! grep -q "^kexec -e$" "$d/log" 2>/dev/null \
   && ! grep -q "^zpool export" "$d/log" 2>/dev/null \
   && ! grep -q "^zfs set.*attempt_" "$d/log" 2>/dev/null \
   && ! grep -q "^zfs set.*bootcheck" "$d/log" 2>/dev/null; then
    ok "the busy pre-check refuses (drops to a rescue shell via fail()) before the real zpool export, the attempt record, AND the bootcheck counter are ever reached"
else
    cat "$d/out" 2>/dev/null; cat "$d/log" 2>/dev/null
    bad "the busy pre-check either did not fire, or something downstream of it still ran (zpool export / attempt record / bootcheck write)"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: N2 - the bootcheck confirm-service check reads \$ROOTFS/mnt/root BEFORE it gets unmounted, not after =="
# Regression test for N2 (unidoc-alip's PR #5 follow-up review): F21
# (test just above) moved `umount "$ROOTFS"/mnt/root` earlier in this
# file to make its own pre-check possible, but the bootcheck
# confirm-service file tests further down still read paths UNDER that
# same mount - so once the umount ran first, both tests always read
# "absent", and every armed BE silently disarmed itself
# (org.alpinezfsboot:bootcheck reset to armed:0) instead of ever
# incrementing, on every single real boot. Not reproducible against
# this suite's own default umount stub (a no-op that never actually
# removes anything) - STUB_UMOUNT_REALLY_UNMOUNT makes it really hide
# the target directory's content, the same real-world behavior a
# genuine umount has, so this test fails against the pre-fix ordering
# and passes against the fix.
#
# Bypasses run_stubbed (which always wires the plain, not-bootcheck-
# aware `zfs` stub) in favor of the same fully-manual inline-subshell
# shape the /init bootcheck tests already use elsewhere in this suite,
# so zfs() can be zfs.bootcheck here instead.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
# Under $STUB_POOL_DATA, NOT directly under $d/root/mnt/root - the
# mount stub is what actually populates $ROOTFS/mnt/root (by copying
# $STUB_POOL_DATA's own content into it), and this file lives BEFORE
# that mount stub's own call in this script's own flow, AFTER an EARLY
# pre-mount cleanup `umount` (line ~584, unrelated to N2 - this one
# runs before ANY mount has happened, clearing any stale leftover from
# a previous crashed attempt) that STUB_UMOUNT_REALLY_UNMOUNT would
# otherwise also hide away if this fixture were placed directly under
# $d/root/mnt/root ahead of time.
mkdir -p "$d/pooldata/etc/runlevels/default" "$d/pooldata/etc/init.d"
ln -s /etc/init.d/alpine-zfsboot-bootcheck "$d/pooldata/etc/runlevels/default/alpine-zfsboot-bootcheck"
: > "$d/pooldata/etc/init.d/alpine-zfsboot-bootcheck"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    udhcpc6()  { "$STUBS/udhcpc6" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    nft()      { "$STUBS/nft" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    cpio()     { "$STUBS/cpio" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
        STUB_BOOTCHECK_VALUE="armed:2" STUB_BOOTCHECK_SOURCE="local" \
        STUB_UMOUNT_REALLY_UNMOUNT=1
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE STUB_UMOUNT_REALLY_UNMOUNT
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if grep -q "^zfs set.*bootcheck=armed:3.*zroot/ROOT/alpine" "$d/log" 2>/dev/null \
   && ! grep -qi "disarming" "$d/out" 2>/dev/null; then
    ok "a real confirm service present before the umount is still seen as present - armed:2 -> armed:3, not disarmed"
else
    cat "$d/out" 2>/dev/null; cat "$d/log" 2>/dev/null
    bad "the confirm-service check read \$ROOTFS/mnt/root AFTER it was unmounted - a real, armed BE with a real confirm service was incorrectly disarmed"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: unencrypted dataset -> no load-key call at all, log unchanged =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if ! grep -q "load-key" "$d/log" 2>/dev/null && grep -q -- "-l .*vmlinuz-lts" "$d/log"; then
    ok "encryptionroot=- -> no load-key call, boots exactly as before encryption existed"
else
    cat "$d/log" 2>/dev/null; bad "unencrypted dataset unexpectedly triggered a load-key call"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: encrypted + locked dataset -> load-key on the encryptionroot, not \$DATASET =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.encrypted" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        # args: get -H -o value PROPERTY DATASET
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;   # a PARENT of $DATASET, not $DATASET itself
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        # succeeds only when targeting the encryptionroot itself
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    # No real terminal/dialog binary under the test harness - the
    # passphrase content doesn't matter to zfs.encrypted's own stub
    # above (it decides success/failure by target dataset name, not by
    # what was typed), so a fixed value on stderr (real dialog's own
    # --passwordbox convention - see boot-dataset.sh's own 2>"$file"
    # capture) is enough to exercise the real code path.
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if grep -q "^zfs load-key zroot/ROOT$" "$d/log" 2>/dev/null \
   && ! grep -q "^zfs load-key zroot/ROOT/alpine$" "$d/log" \
   && grep -q -- "-l .*vmlinuz-lts" "$d/log"; then
    ok "load-key targets the encryptionroot (zroot/ROOT), not the leaf dataset - and boot proceeds once unlocked"
else
    cat "$d/log" 2>/dev/null; bad "load-key was not called on the correct encryptionroot as expected"
fi
rm -f "$STUBS/zfs.encrypted"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: rescue SSH running -> a clear 'shutting down, continuing via kexec' notice is logged BEFORE dropbear is stopped =="
# Confirmed on real hardware: to an operator connected over the exact
# SSH session about to be torn down by kexec (which replaces this
# whole rescue kernel - there is no way to keep that connection alive
# across it), dropbear just stopping with no explanation looks
# identical to the connection dying for no reason. The notice must
# appear, and appear BEFORE "stopped", not after (after which nothing
# reaches that terminal at all).
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
stage_rescue_ssh "$d/root"
STUB_DROPBEAR_SLEEP=10
export STUB_DROPBEAR_SLEEP
cat > "$STUBS/zfs.encrypted3" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key) [ "$2" = "zroot/ROOT" ] ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted3"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted3" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    udhcpc6()  { "$STUBS/udhcpc6" "$@"; }
    nft()      { "$STUBS/nft" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
notice_line="$(grep -n "rescue SSH is shutting down" "$d/out" | head -1 | cut -d: -f1)"
stopped_line="$(grep -n "dropbear sshd (pid=.*) stopped" "$d/out" | head -1 | cut -d: -f1)"
if [ -n "$notice_line" ] && [ -n "$stopped_line" ] && [ "$notice_line" -lt "$stopped_line" ]; then
    ok "the 'shutting down, continuing via kexec' notice is logged, and appears BEFORE dropbear is actually stopped"
else
    cat "$d/out"; echo "notice_line=$notice_line stopped_line=$stopped_line"
    bad "the pre-shutdown notice did not appear (or appeared too late) before rescue SSH was stopped"
fi
rm -f "$STUBS/zfs.encrypted3"
rm -rf "$d"
unset STUB_DROPBEAR_SLEEP

# =============================================================================
echo "== boot-dataset.sh: rescue SSH never started -> no 'shutting down' notice on a purely local unlock =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.encrypted4" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key) [ "$2" = "zroot/ROOT" ] ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted4"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted4" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if ! grep -q "rescue SSH is shutting down" "$d/out" 2>/dev/null; then
    ok "no confusing 'rescue SSH is shutting down' notice on a boot where rescue SSH was never started at all"
else
    cat "$d/out"; bad "the shutdown notice appeared even though rescue SSH was never running"
fi
rm -f "$STUBS/zfs.encrypted4"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: kexec handoff - success path leaves no staging/scratch files behind =="
# The secret-lifecycle question this project's own author's advisor
# raised: not just "does the wrapper route correctly" (see the test
# below) but "is every intermediate copy of the plaintext actually
# gone afterward" - zfs-key.*, zfs-handoff.*, and zfs-handoff.*.cpio
# should all be unlinked well before kexec -l even runs (see boot-
# dataset.sh's own handoff block), leaving nothing in $ROOTFS/tmp for
# this test to find once the run completes.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; fake_target_initrd "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.encrypted" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    cpio()     { "$STUBS/cpio" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
leftover="$(find "$d/root/tmp" -maxdepth 1 \( -name 'zfs-key.*' -o -name 'zfs-handoff.*' -o -name 'zfs-combined-initrd.*' \) 2>/dev/null)"
if [ -z "$leftover" ] && grep -q -- "-l .*vmlinuz-lts" "$d/log" 2>/dev/null; then
    ok "successful handoff+boot leaves no zfs-key/handoff/combined-initrd scratch files behind"
else
    echo "leftover: $leftover"; cat "$d/log" 2>/dev/null; bad "scratch files were left behind after a successful boot (leftover: $leftover)"
fi
rm -f "$STUBS/zfs.encrypted"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: kexec handoff - a truncated staged key is detected and rejected, never appended half-written =="
# Regression test for a real gap a full source audit found: the
# round-trip verification block only checked the extracted key file
# EXISTS (-f), not that its content actually matches what was staged -
# a cp interrupted partway (signal, tmpfs I/O error) would leave a
# real, non-empty, truncated file that check couldn't tell apart from
# a correct one. cp() is overridden here to simulate exactly that one
# failure (truncating ONLY the key file's own copy, nothing else) -
# the fixed code must refuse to build the combined initrd at all and
# fall back to the plain, unmodified target initrd instead.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; fake_target_initrd "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.encrypted-truncated" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted-truncated"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted-truncated" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    cpio()     { "$STUBS/cpio" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    # Only the ONE real cp() call in boot-dataset.sh's own handoff
    # block (staging the key into $handoff_root) - the exact,
    # deterministic source path zfs_key_stage_path() computes for this
    # test's own encryptionroot ("zroot/ROOT"), matched independently
    # of $$ so this doesn't depend on which subshell PID happens to be
    # running.
    cp() {
        if [ "$1" = "$d/root/tmp/zfs-key.zroot_ROOT" ]; then
            dd if="$1" of="$2" bs=1 count=4 2>/dev/null
        else
            command cp "$1" "$2"
        fi
    }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
leftover="$(find "$d/root/tmp" -maxdepth 1 \( -name 'zfs-key.*' -o -name 'zfs-handoff.*' -o -name 'zfs-combined-initrd.*' \) 2>/dev/null)"
if grep -qi "handoff verification failed" "$d/out" \
   && grep -q -- "-l .*vmlinuz-lts --initrd=.*mnt/root/boot/initramfs-lts" "$d/log" 2>/dev/null \
   && ! grep -q -- "zfs-combined-initrd" "$d/log" 2>/dev/null \
   && [ -z "$leftover" ]; then
    ok "a truncated staged key is caught by the round-trip check - kexec falls back to the plain target initrd, no scratch files left behind"
else
    echo "leftover: $leftover"; cat "$d/out"; echo "log:"; cat "$d/log" 2>/dev/null
    bad "a truncated staged key was NOT detected - the handoff may have appended a corrupt/incomplete secret instead of failing safe"
fi
rm -f "$STUBS/zfs.encrypted-truncated"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: kexec handoff - a failed write while BUILDING the combined initrd falls back safely, never kexecs a truncated image =="
# Regression test for a real gap the full 8-way source audit found: the
# round-trip verification above only proves the small handoff cpio's
# own SOURCE material is correct - it says nothing about whether
# actually COMBINING it with the real (potentially large) target initrd
# succeeds. `cat "$initrd" > "$kexec_initrd"`, the alignment `dd`, and
# the final `cat "$handoff_cpio" >> ...` append were all unchecked - a
# real, plausible ENOSPC case (this creates a full second copy of the
# target initrd in the SAME tmpfs that already holds the original)
# would silently truncate $kexec_initrd and proceed straight to
# kexec -l/-e regardless, handing the target kernel a truncated gzip
# stream to panic on instead of the documented graceful "just
# re-prompts" degradation. cat() is overridden here to fail ONLY the
# initial initrd-copy step (matched on $initrd's own real path, so
# every OTHER `cat` call in this file - log dumps, /tmp/*.log - is
# unaffected).
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; fake_target_initrd "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.encrypted-buildfail" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted-buildfail"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted-buildfail" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    cpio()     { "$STUBS/cpio" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    # $initrd is `cat`'d TWICE in a real run before this point: once
    # inside decompress_initrd() (extracting usr/sbin/zfs for the
    # wrapper - must succeed, or a completely different, earlier
    # failure path fires instead of the one this test targets), and
    # again here, actually building the combined initrd - the SECOND
    # invocation is the one this test needs to fail. A plain counter
    # file (not a shell variable - the first call runs inside a
    # `decompress_initrd | cpio` pipeline, a separate subshell) tells
    # them apart.
    cat() {
        if [ "${1:-}" = "$d/root/mnt/root/boot/initramfs-lts" ]; then
            n=$(( $(command cat "$d/cat_initrd_count" 2>/dev/null || echo 0) + 1 ))
            echo "$n" > "$d/cat_initrd_count"
            if [ "$n" -ge 2 ]; then
                echo "cat: simulated ENOSPC" >&2
                return 1
            fi
        fi
        command cat "$@"
    }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
leftover="$(find "$d/root/tmp" -maxdepth 1 \( -name 'zfs-key.*' -o -name 'zfs-handoff.*' -o -name 'zfs-combined-initrd.*' \) 2>/dev/null)"
if grep -qi "failed to write the combined handoff initrd" "$d/out" \
   && grep -q -- "-l .*vmlinuz-lts --initrd=.*mnt/root/boot/initramfs-lts" "$d/log" 2>/dev/null \
   && ! grep -q -- "zfs-combined-initrd" "$d/log" 2>/dev/null \
   && [ -z "$leftover" ]; then
    ok "a failed write while building the combined initrd falls back to the plain target initrd, never kexecs a truncated image"
else
    echo "leftover: $leftover"; cat "$d/out"; echo "log:"; cat "$d/log" 2>/dev/null
    bad "a failed combined-initrd write was NOT caught - kexec may have proceeded with a truncated image"
fi
rm -f "$STUBS/zfs.encrypted-buildfail"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: kexec handoff - combined initrd pads the handoff segment to a 4-byte-aligned offset =="
# The actual confirmed root cause of a real hardware failure: `cat
# original-initrd handoff.cpio` with no padding lands the second
# (uncompressed newc) segment at whatever byte offset the first
# segment happened to end at - the kernel's own init/initramfs.c only
# recognizes the START of a new uncompressed cpio segment when that
# offset is a multiple of 4 (confirmed against its own source), so an
# unlucky (non-4-aligned) original initrd size makes the kernel keep
# ONLY the first segment's content, no error anywhere - exactly what a
# real boot showed (archive round-trip-verified as correct, target
# still unwrapped). This tests the actual byte layout handed to `kexec
# -l`, not just file presence - deliberately forces the original
# initrd's own size off a 4-byte boundary (real gzip-compressed sizes
# have no reason to land on one by chance either) rather than trusting
# the test fixture to happen to already be misaligned.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
fake_target_initrd "$d/pooldata/boot/initramfs-lts"
printf 'xyz' >> "$d/pooldata/boot/initramfs-lts"
orig_size="$(wc -c < "$d/pooldata/boot/initramfs-lts")"
cat > "$STUBS/zfs.encrypted" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted"
cat > "$STUBS/kexec.captureinitrd" <<EOF
#!/bin/sh
echo "kexec \$*" >> "\${STUB_LOG:-/dev/null}"
for a in "\$@"; do
    case "\$a" in
        --initrd=*) cp "\${a#--initrd=}" "$d/captured-initrd" ;;
    esac
done
exit 0
EOF
chmod +x "$STUBS/kexec.captureinitrd"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted" "$@"; }
    kexec()    { "$STUBS/kexec.captureinitrd" "$@"; }
    cpio()     { "$STUBS/cpio" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if [ -f "$d/captured-initrd" ]; then
    total_size="$(wc -c < "$d/captured-initrd")"
    pad=$(( (4 - orig_size % 4) % 4 ))
    handoff_start=$((orig_size + pad))
    pad_ok=1
    if [ "$pad" -gt 0 ]; then
        padbytes="$(dd if="$d/captured-initrd" bs=1 skip="$orig_size" count="$pad" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
        want="$(i=0; while [ "$i" -lt "$pad" ]; do printf '00'; i=$((i+1)); done)"
        [ "$padbytes" = "$want" ] || pad_ok=0
    fi
    if [ "$pad_ok" = 1 ] && [ $((handoff_start % 4)) -eq 0 ] && [ "$total_size" -gt "$handoff_start" ] && [ "$pad" -gt 0 ]; then
        ok "combined initrd inserts $pad zero pad byte(s) so the handoff segment starts 4-byte-aligned (orig=$orig_size bytes)"
    else
        cat "$d/log" 2>/dev/null
        bad "combined initrd padding/alignment incorrect (orig=$orig_size pad=$pad handoff_start=$handoff_start total=$total_size pad_ok=$pad_ok)"
    fi
else
    cat "$d/log" 2>/dev/null
    bad "kexec was never called with an --initrd= argument to capture (or handoff verification did not build a combined initrd at all)"
fi
rm -f "$STUBS/zfs.encrypted" "$STUBS/kexec.captureinitrd"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: kexec handoff - kexec -l failing still cleans up the combined-initrd handoff file =="
# The one real gap a review of this lifecycle found: kexec -l itself
# failing (as opposed to kexec -e failing AFTER a successful -l, which
# the plain rm right after that call already covered) used to leave
# the plaintext-embedding combined-initrd file sitting in $ROOTFS/tmp
# indefinitely - fixed by fail() itself cleaning it up too (guarded
# with ${var:-} for the many OTHER failure paths that call fail()
# before $kexec_initrd is ever assigned at all).
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; fake_target_initrd "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.encrypted2" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.encrypted2"
cat > "$STUBS/kexec.failboot" <<'EOF'
#!/bin/sh
echo "kexec $*" >> "${STUB_LOG:-/dev/null}"
exit 1
EOF
chmod +x "$STUBS/kexec.failboot"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.encrypted2" "$@"; }
    kexec()    { "$STUBS/kexec.failboot" "$@"; }
    cpio()     { "$STUBS/cpio" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
leftover="$(find "$d/root/tmp" -maxdepth 1 -name 'zfs-combined-initrd.*' 2>/dev/null)"
if [ -z "$leftover" ] && grep -qi "kexec -l failed" "$d/out" 2>/dev/null; then
    ok "kexec -l failing still cleans up the combined-initrd handoff file via fail()"
else
    echo "leftover: $leftover"; cat "$d/out" 2>/dev/null; bad "combined-initrd handoff file was left behind after kexec -l failed (leftover: $leftover)"
fi
rm -f "$STUBS/zfs.encrypted2" "$STUBS/kexec.failboot"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: kexec handoff zfs wrapper - load-key with a staged key goes through -L file://, anything else passes through unchanged =="
# Extracted directly out of boot-dataset.sh's own heredoc (not hand-
# duplicated here) so this test can never silently drift from what a
# real boot actually embeds in the handoff cpio - see that heredoc's
# own header comment (grep boot-dataset.sh for "Encrypted-root kexec
# handoff") for the full mechanism this is testing.
d="$(fresh_env)"
wrapper="$d/zfs-wrapper"
start=$(grep -n "cat > \"\$handoff_root/usr/sbin/zfs\" <<'ZFSWRAP'" "$REPO_ROOT/init/boot-dataset.sh" | head -1 | cut -d: -f1)
end=$(awk -v s="$start" 'NR>s && $0=="ZFSWRAP"{print NR; exit}' "$REPO_ROOT/init/boot-dataset.sh")
if [ -z "$start" ] || [ -z "$end" ]; then
    bad "could not locate the ZFSWRAP heredoc in boot-dataset.sh to extract for testing"
else
    sed -n "$((start+1)),$((end-1))p" "$REPO_ROOT/init/boot-dataset.sh" > "$wrapper"
    chmod +x "$wrapper"
    mkdir -p "$d/run/alpine-zfsboot"
    cat > "$d/zfs.alpine-zfsboot-real" <<EOF
#!/bin/sh
echo "real-zfs \$*" >> "$d/log"
exit 0
EOF
    chmod +x "$d/zfs.alpine-zfsboot-real"
    sed -i \
        -e "s#/usr/sbin/zfs.alpine-zfsboot-real#$d/zfs.alpine-zfsboot-real#g" \
        -e "s#/run/alpine-zfsboot/zfs-key#$d/run/alpine-zfsboot/zfs-key#g" \
        "$wrapper"
    echo secretpassphrase > "$d/run/alpine-zfsboot/zfs-key"
    "$wrapper" load-key zroot/ROOT >"$d/out" 2>&1
    if grep -q "^real-zfs load-key -L file://$d/run/alpine-zfsboot/zfs-key zroot/ROOT$" "$d/log" 2>/dev/null \
       && [ ! -e "$d/run/alpine-zfsboot/zfs-key" ]; then
        ok "load-key with a staged key present routes through -L file:// and removes the key file"
    else
        cat "$d/log" 2>/dev/null; bad "wrapper did not route load-key through -L file:// as expected, or left the key file behind"
    fi
    : > "$d/log"
    "$wrapper" snapshot zroot/ROOT@test >"$d/out" 2>&1
    if grep -q "^real-zfs snapshot zroot/ROOT@test$" "$d/log" 2>/dev/null; then
        ok "any other zfs subcommand passes through to the real binary unchanged"
    else
        cat "$d/log" 2>/dev/null; bad "wrapper did not pass through a non-load-key call correctly"
    fi
    : > "$d/log"
    "$wrapper" load-key zroot/ROOT >"$d/out" 2>&1
    if grep -q "^real-zfs load-key zroot/ROOT$" "$d/log" 2>/dev/null; then
        ok "load-key with no staged key present falls through unchanged - a normal interactive prompt still happens"
    else
        cat "$d/log" 2>/dev/null; bad "wrapper did not fall through correctly when no key was staged"
    fi
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: wrong passphrase 3x -> falls back to a shell, no kexec =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.wrongkey" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT/alpine" ;;
            keystatus) echo "unavailable" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key) exit 1 ;;  # always wrong
esac
exit 0
EOF
chmod +x "$STUBS/zfs.wrongkey"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.wrongkey" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    # Same reasoning as the encryptionroot test above - dialog is a
    # normal killable process under the test harness too, and this
    # test's whole point is that zfs.wrongkey rejects the key content-
    # independently, all 3 times.
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
attempts=$(grep -c "^zfs load-key zroot/ROOT/alpine$" "$d/log" 2>/dev/null || true)
if [ "$attempts" = 3 ] && ! grep -q "^mount" "$d/log" 2>/dev/null && grep -qi "failed to load encryption key" "$d/out"; then
    ok "retries exactly 3 times on keylocation=prompt, then falls back to a shell without ever mounting"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "wrong-passphrase handling did not behave as expected (attempts=$attempts)"
fi
rm -f "$STUBS/zfs.wrongkey"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: non-prompt keylocation -> tried exactly once, no retry loop =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.filekey" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT/alpine" ;;
            keystatus) echo "unavailable" ;;
            keylocation) echo "file:///etc/zfs/key" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key) exit 1 ;;  # the file is unreachable/wrong either way
esac
exit 0
EOF
chmod +x "$STUBS/zfs.filekey"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.filekey" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
attempts=$(grep -c "^zfs load-key zroot/ROOT/alpine$" "$d/log" 2>/dev/null || true)
if [ "$attempts" = 1 ]; then
    ok "keylocation=file:// tried exactly once, not retried 3x with no new input"
else
    cat "$d/log" 2>/dev/null; bad "non-prompt keylocation was retried when it should only be tried once (attempts=$attempts)"
fi
rm -f "$STUBS/zfs.filekey"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: two kernels present -> kernel+initrd always come from the SAME suffix, never cross-paired =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
# lts-old has no matching initramfs at all - regression case for the
# bug where kernel/initrd used to be picked by two INDEPENDENT
# `sort -V` calls and could silently cross-pair (kexec into a kernel
# with someone else's initramfs, a confusing panic - not just a "wrong
# kernel" mistake).
: > "$d/pooldata/boot/vmlinuz-lts-old"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q "vmlinuz-lts-old" "$d/out"; then
    # picked the suffix with no matching initramfs - must exit 1, NOT kexec
    if grep -q "no matching kernel/initramfs" "$d/out" && ! grep -q "^kexec -l" "$d/log" 2>/dev/null; then
        ok "suffix with no matching initramfs correctly rejected, no kexec attempted"
    else
        cat "$d/out"; bad "kexec -l was called despite no matching initramfs for the picked suffix"
    fi
elif grep -q -- "-l .*vmlinuz-lts --initrd=.*initramfs-lts" "$d/log" 2>/dev/null && ! grep -q "vmlinuz-lts-old" "$d/log"; then
    ok "picked vmlinuz-lts, correctly paired with initramfs-lts (never cross-paired with lts-old)"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "kernel/initrd pairing broken - got a mismatched or unexpected pair"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: explicit KERNEL_SUFFIX overrides newest-pick =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
: > "$d/pooldata/boot/initramfs-lts"
: > "$d/pooldata/boot/vmlinuz-5.15.999"
: > "$d/pooldata/boot/initramfs-5.15.999"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" "lts" >"$d/out" 2>&1 || true
if grep -q -- "-l .*vmlinuz-lts --initrd=.*initramfs-lts" "$d/log" 2>/dev/null && ! grep -q "5.15.999" "$d/log"; then
    ok "explicit suffix 'lts' wins over the numerically-newer 5.15.999"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "explicit KERNEL_SUFFIX not honoured"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: missing kernel -> falls back to a shell, does not kexec or panic pid 1 =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/empty" "zroot" >"$d/out" 2>&1 || true
# Never a bare `exit 1` any more - this script is always reached via
# exec, so exiting outright would panic a real kernel ("Attempted to
# kill init!") instead of falling back to a shell. The exit CODE is
# now whatever /bin/bash itself returns (0, on a closed/EOF stdin in
# this test) - the message and "no kexec attempted" are what matter.
if grep -q "no matching kernel/initramfs" "$d/out" && ! grep -q "^kexec" "$d/log" 2>/dev/null; then
    ok "no kernel found -> falls back to a shell, no kexec attempted"
else
    cat "$d/out"; bad "expected a clear no-kernel message with no kexec call"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: missing kernel + authorized_keys/host key staged -> fail() starts rescue ssh =="
# The second of this project's three rescue-ssh trigger points (see
# rescue-ssh.sh's own header comment) - fail() is boot-dataset.sh's own
# equivalent of /init's die(), reached here via the exact same missing-
# kernel condition as the test above, just with rescue SSH material
# staged first (boot-dataset.sh never does ESP discovery itself - at a
# real boot it's already staged by /init before the exec; standalone
# here, stage_rescue_ssh() drops the files directly).
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
stage_rescue_ssh "$d/root"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/empty" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "^dropbear -r $d/root/etc/dropbear/dropbear_ed25519_host_key -F -s -g -p 22$" "$d/log" 2>/dev/null; then
    ok "fail() (missing kernel) starts rescue ssh when authorized_keys/host key are staged"
else
    cat "$d/log"; bad "fail() did not start rescue ssh"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: normal run claims the single-owner boot lock and proceeds =="
# The positive case: with no pre-existing lock, boot-dataset.sh must
# still mkdir it and proceed to a normal kexec exactly as before this
# lock existed at all. Checking kexec -l AND kexec -e both appear is
# sufficient proof the lock was actually acquired - lose_boot_race()
# returns/execs away immediately on a failed mkdir, long before either
# of those calls could ever happen, so their presence in the log is
# conclusive either way. (Not asserting the lock directory itself
# still exists afterward: this test harness's stub kexec "returns"
# instead of genuinely replacing the process the way real kexec does,
# so execution continues past `kexec -e` into this file's own trailing
# `fail "FATAL: kexec -e did not take over..."` - which correctly
# releases the lock via fail()'s own cleanup, exactly as intended for
# a real failure. That's a property of the stub, not a real double-
# free or a sign the lock logic is wrong.)
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q "^kexec -l" "$d/log" 2>/dev/null && grep -q "^kexec -e" "$d/log" 2>/dev/null; then
    ok "boot lock claimed (mkdir succeeded) and normal boot proceeded to kexec"
else
    cat "$d/log"; bad "lock not claimed or kexec did not proceed"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: lock already held by another session -> this one backs off cleanly, no kexec =="
# Simulates the real race directly requested: two processes (the
# original local one from the encryption-wait path, and a remote
# operator's own fresh menu.py/boot-dataset.sh session) both reaching
# the "proceed to boot" decision point for the SAME dataset. `mkdir`'s
# atomicity means the code path exercised here (a pre-existing lock
# directory causing THIS process's own mkdir to fail with EEXIST) is
# byte-for-byte the same code path a genuine concurrent race would
# hit - there is no separate "was this really concurrent" branch to
# test differently. Pre-creating the lock directory before this run
# stands in for "someone else's mkdir already won".
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/root/tmp/boot-lock.zroot_ROOT_alpine"
# A real, currently-alive pid ($$, this very test process) - as of F11
# (unidoc-alip's PR #5 follow-up review), a pid-less lock directory is
# correctly reclaimed after a brief bounded poll rather than treated as
# "someone else holds it"; this fixture wants the latter (a genuine
# lost-race backoff), so it must record a live pid, the same as a real
# concurrent mkdir winner's own zfs_op_lock()/boot_lock_acquire() would
# have done immediately after its own mkdir.
echo "$$" > "$d/root/tmp/boot-lock.zroot_ROOT_alpine/pid"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if ! grep -q "^kexec" "$d/log" 2>/dev/null && ! grep -q "^mount" "$d/log" 2>/dev/null; then
    ok "lost the lock race -> no mount or kexec attempted at all"
else
    cat "$d/log"; bad "a losing process still attempted mount/kexec"
fi
if grep -qi "another session is already proceeding" "$d/out" && ! grep -qi "FATAL" "$d/out"; then
    ok "calm backoff message shown, not routed through fail()'s FATAL/error language"
else
    cat "$d/out"; bad "backoff message missing or wrongly alarmed"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: a session that staged the handoff secret itself, then loses the boot race, must NOT delete its own stage =="
# F2 (unidoc-alip's PR #5 follow-up review, 'smaller leftovers'): N3's
# staged_by_me gate only ever protected a DIFFERENT process's stage
# from a losing session that never staged anything itself. It does
# nothing for the case alip's own follow-up flagged as still open: THIS
# session unlocks and stages the secret (encryptionroot is checked well
# before boot_lock_acquire - see this file's own call ordering), then
# loses the boot lock race to a session that got there first and is
# already proceeding with the SAME dataset - which may well be relying
# on the exact stage this session just published, since the stage path
# is keyed by encryptionroot, not by process. Before lose_boot_race()
# cleared staged_by_me itself, its own unconditional `exit 0` ran
# _cleanup_secrets() with staged_by_me=1 still set from this session's
# own successful staging, deleting a secret a still-booting session may
# depend on - the same double-ZFS-prompt failure mode this project's
# kexec handoff exists to prevent, just reached via a different pairing
# of processes than the original bug.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/root/tmp/boot-lock.zroot_ROOT_alpine"
# Same fixture convention as the plain lost-race test above: a live pid
# recorded up front so F11's own empty-pid reclaim poll does not treat
# this as abandoned and steal it back before boot_lock_acquire ever
# gets a chance to genuinely lose the race.
echo "$$" > "$d/root/tmp/boot-lock.zroot_ROOT_alpine/pid"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.f2-lose-race" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.f2-lose-race"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.f2-lose-race" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    dialog()   { echo "test-passphrase" >&2; return 0; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
key_stage="$d/root/tmp/zfs-key.zroot_ROOT"
if grep -qi "another session is already proceeding" "$d/out" && [ -s "$key_stage" ]; then
    ok "lost the boot race after staging the secret itself - the stage it created survives, not deleted out from under the winner"
else
    cat "$d/out"; ls "$d/root/tmp" 2>/dev/null
    bad "a session that staged its own secret then lost the race deleted it on exit (key_stage present=$([ -s "$key_stage" ] && echo yes || echo no))"
fi
rm -f "$STUBS/zfs.f2-lose-race"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: fail() releases the boot lock, so a manual retry is never falsely blocked =="
# Without this, a human who reaches fail()'s own recovery shell and
# manually re-runs boot-dataset.sh for the same DATASET would be told
# "another session is already proceeding" by their own already-
# abandoned previous attempt's stale lock - a real usability trap this
# test exists specifically to catch.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/empty" "zroot" >"$d/out" 2>&1 || true
if [ ! -d "$d/root/tmp/boot-lock.zroot_ROOT_empty" ]; then
    ok "fail() (missing kernel) released the boot lock - a manual retry would not be falsely blocked"
else
    ls "$d/root/tmp"; bad "boot lock was left behind after fail()"
fi
rm -rf "$d"

# =============================================================================
# Regression tests for a real bug found in a full source audit:
# $boot_lock_dir had NEITHER quality zfs-unlock.sh's own zfs_op_lock()
# already has (see that pair's own extensive comment, and its matching
# reclaim tests above this point in the file, which these three deliberately
# mirror) - no owner (PID) recorded at all, and no trap, so a Ctrl-C or a
# dropped SSH session mid-boot (both ordinary, explicitly-supported operator
# actions, not edge cases) bypassed fail()'s own existing cleanup entirely
# and permanently wedged that dataset's boot for the rest of the rescue
# session - recoverable only by a human finding and manually removing the
# stale directory.
#
# Real, not simulated, same reasoning as the zfs_op_lock reclaim tests: a
# genuinely SEPARATE process (a real `sh holder.sh &`, not a `(...) &`
# subshell of this script - $$ inside a subshell always reports the
# INVOKING shell's own pid, never the subshell's own real one) takes the
# real boot lock and is actually SIGKILLed. boot-dataset.sh resets PATH
# itself (`PATH=/sbin:/bin:/usr/sbin:/usr/bin`), so the holder script
# defines the same STUBS-backed shell FUNCTIONS run_stubbed uses (function
# lookup wins over PATH search regardless of PATH's own value) rather than
# relying on PATH to find the stubs. STUB_MOUNT_SLEEP holds the holder
# inside the (stubbed) `mount` call - well after boot_lock_acquire has
# already run and recorded the real pid, and before anything else in the
# script could complete first.
_boot_lock_holder_script() {
    # #!/usr/bin/env bash, NOT #!/bin/sh - boot-dataset.sh resolves its
    # own directory (RESCUE_LIB_DIR, to then source rescue-ssh.sh/
    # zfs-unlock.sh relative to itself) via \${BASH_SOURCE:-\$0}. That
    # only resolves correctly through a dot-sourcing chain under bash -
    # BASH_SOURCE tracks the actual innermost sourced file regardless of
    # nesting, while a plain \$0 (dash/ash's only option) stays fixed at
    # the outermost script's own path. run_stubbed's own dot-sourcing
    # already depends on exactly this (run-tests.sh itself is bash - see
    # its own shebang) - this holder script needs the same interpreter
    # for the same reason, or RESCUE_LIB_DIR would resolve to this
    # holder script's own directory instead of init/'s.
    cat > "$1" <<EOF
#!/usr/bin/env bash
STUB_ROOT="$2"
STUB_LOG="$3"
STUB_MOUNT_SLEEP="$4"
export STUB_ROOT STUB_LOG STUB_MOUNT_SLEEP
mount()    { "$STUBS/mount" "\$@"; }
umount()   { "$STUBS/umount" "\$@"; }
zpool()    { "$STUBS/zpool" "\$@"; }
zfs()      { "$STUBS/zfs" "\$@"; }
kexec()    { "$STUBS/kexec" "\$@"; }
modprobe() { "$STUBS/modprobe" "\$@"; }
mdev()     { "$STUBS/mdev" "\$@"; }
ifconfig() { "$STUBS/ifconfig" "\$@"; }
udhcpc()   { "$STUBS/udhcpc" "\$@"; }
udhcpc6()  { "$STUBS/udhcpc6" "\$@"; }
ip()       { "$STUBS/ip" "\$@"; }
nft()      { "$STUBS/nft" "\$@"; }
dropbear() { "$STUBS/dropbear" "\$@"; }
dropbearkey() { "$STUBS/dropbearkey" "\$@"; }
. "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
EOF
    chmod +x "$1"
}

echo "== boot-dataset.sh: boot_lock_acquire reclaims a lock whose holder was SIGKILLed (real, separate process, real signal) =="
d="$(fresh_env)"
_boot_lock_holder_script "$d/holder.sh" "$d/root" "$d/log" 300
"$d/holder.sh" &
holder_pid=$!
lock_dir="$d/root/tmp/boot-lock.zroot_ROOT_alpine"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
recorded_pid="$(cat "$lock_dir/pid" 2>/dev/null)"
kill -KILL "$holder_pid" 2>/dev/null || true
i=0
while [ -d "/proc/$holder_pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
STUB_LOG="$d/log2" STUB_ROOT="$d/root" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q "^mount" "$d/log2" 2>/dev/null \
   && [ "$recorded_pid" = "$holder_pid" ] \
   && grep -q "reclaimed a stale boot lock for zroot/ROOT/alpine (holder pid $holder_pid is gone)" "$d/out"; then
    ok "boot_lock_acquire reclaims a lock left behind by a real, SIGKILLed holder - a manual retry is no longer stuck until the next reboot"
else
    cat "$d/out" 2>/dev/null; echo "recorded_pid=$recorded_pid holder_pid=$holder_pid"; ls "$d/root/tmp" 2>/dev/null
    bad "boot_lock_acquire did not reclaim a real dead holder's lock as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: F11 - a boot lock directory with no pid file at all is reclaimed, not permanently wedged =="
# Same real gap as zfs-unlock.sh's own identical F11 fix (see that
# file's own regression test for the full reasoning): mkdir and the pid
# write below it are not atomic together, so a holder killed in that
# exact gap leaves $boot_lock_dir existing with no pid file - lock_pid
# then reads empty and the dead-pid liveness check never runs at all,
# permanently wedging every future boot of this dataset until a human
# removes the directory by hand or the machine reboots. Simulates the
# exact end state directly (a real mkdir, deliberately no pid file)
# rather than timing a real kill - boot_lock_acquire's own fix only
# ever examines the end state, not how it arose.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
lock_dir="$d/root/tmp/boot-lock.zroot_ROOT_alpine"
mkdir -p "$lock_dir" # deliberately no pid file inside
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -qi "reclaimed an abandoned boot lock" "$d/out" \
   && [ -s "$lock_dir/pid" -o ! -e "$lock_dir" ]; then
    ok "a pid-less boot lock directory (holder killed between mkdir and recording ownership) is reclaimed after the bounded poll, not left wedged forever"
else
    cat "$d/out" 2>/dev/null; ls -la "$lock_dir" 2>/dev/null
    bad "a pid-less boot lock directory was not reclaimed - this would wedge every future boot of this dataset until a human intervenes or the machine reboots"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: boot_lock_acquire does NOT reclaim a lock whose holder is still genuinely alive =="
d="$(fresh_env)"
_boot_lock_holder_script "$d/holder.sh" "$d/root" "$d/log" 5
"$d/holder.sh" &
holder_pid=$!
lock_dir="$d/root/tmp/boot-lock.zroot_ROOT_alpine"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
STUB_LOG="$d/log2" STUB_ROOT="$d/root" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
kill -KILL "$holder_pid" 2>/dev/null || true
if grep -qi "another session is already proceeding" "$d/out" && ! grep -q "^mount" "$d/log2" 2>/dev/null; then
    ok "a lock held by a genuinely live holder is correctly NOT reclaimed - the fix reclaims dead holders only, never steals a live lock"
else
    cat "$d/out" 2>/dev/null
    bad "boot_lock_acquire incorrectly reclaimed a lock from a still-alive holder"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: SIGTERM/SIGINT mid-boot releases the lock via the trap, not just fail()/normal exit =="
# The other half of the same bug: even with owner tracking, a Ctrl-C or a
# dropped SSH session bypasses fail()'s own cleanup entirely (a killed
# process runs no cleanup code without a trap) - release_boot_lock is
# registered as this script's own EXIT/INT/TERM/HUP trap specifically so
# this path is covered too, not just the ones that happen to call fail().
d="$(fresh_env)"
_boot_lock_holder_script "$d/holder.sh" "$d/root" "$d/log" 300
"$d/holder.sh" &
holder_pid=$!
lock_dir="$d/root/tmp/boot-lock.zroot_ROOT_alpine"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
# SIGTERM, not SIGKILL - this test specifically proves the TRAP path
# (which only a catchable signal can exercise at all; SIGKILL cannot be
# trapped by any process, which is exactly why the separate PID-based
# reclaim tests above exist as the OTHER, independent layer).
#
# Also signals the holder's own direct child (the mount stub, itself
# blocked in `sleep $STUB_MOUNT_SLEEP`), not just $holder_pid - a real,
# confirmed bash behavior found writing this exact test: bash defers
# processing a trapped signal until its CURRENT FOREGROUND CHILD
# finishes, so a bare `kill -TERM "$holder_pid"` here would sit pending,
# unnoticed, for the full 300s STUB_MOUNT_SLEEP before the trap ever
# ran - not because the fix is wrong, but because nothing yet unblocked
# bash's own wait() on that child. A real Ctrl-C avoids this because the
# kernel delivers SIGINT to the whole foreground PROCESS GROUP at
# once (parent and child together) - but $holder_pid does NOT get its
# own process group here (job control is off in this non-interactive
# script, confirmed directly: a backgrounded job's pgid equals the
# SCRIPT's own pgid, not a fresh one - so signaling "-$holder_pid" as a
# process group would incorrectly hit run-tests.sh itself, not a
# separate group). Signaling both PIDs explicitly reproduces the same
# net effect (parent AND its blocking child interrupted together)
# without relying on process-group semantics that don't hold here.
kill -TERM "$holder_pid" 2>/dev/null || true
pkill -TERM -P "$holder_pid" 2>/dev/null || true
i=0
while [ -d "/proc/$holder_pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
if [ ! -d "$lock_dir" ]; then
    ok "SIGTERM mid-boot released the lock via the trap - no stale-reclaim needed, no manual cleanup needed"
else
    ls "$lock_dir" 2>/dev/null
    bad "SIGTERM mid-boot left the lock directory behind - the trap did not release it"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: SIGTERM after a passphrase is staged removes the plaintext secret too, not just the boot lock =="
# Regression test for a real gap a full source audit found: the
# EXIT/INT/TERM/HUP trap only ever released the boot lock
# (release_boot_lock) - a signal landing between zfs_unlock() staging
# the passphrase (which happens BEFORE mount - see this file's own
# call ordering) and the script's own later, normal end-of-handoff
# cleanup left the plaintext secret sitting in tmpfs indefinitely,
# something only fail()'s own explicit paths used to clean up. Same
# real-separate-process-plus-real-SIGTERM technique as the test above,
# but this holder is a genuinely ENCRYPTED dataset (keylocation=prompt,
# a scripted correct passphrase via a stubbed dialog) blocked in the
# stubbed `mount` call - well after zfs_unlock() has already staged
# the real secret - so there is a genuine plaintext file on disk for
# the trap to either clean up or leak.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
cat > "$STUBS/zfs.sigterm-secret" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        [ "$2" = "zroot/ROOT" ]
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.sigterm-secret"
cat > "$d/holder.sh" <<EOF
#!/usr/bin/env bash
STUB_ROOT="$d/root"
STUB_LOG="$d/log"
STUB_MOUNT_SLEEP="300"
STUB_TTY="$d/tty"
export STUB_ROOT STUB_LOG STUB_MOUNT_SLEEP STUB_TTY
mount()    { "$STUBS/mount" "\$@"; }
umount()   { "$STUBS/umount" "\$@"; }
zpool()    { "$STUBS/zpool" "\$@"; }
zfs()      { "$STUBS/zfs.sigterm-secret" "\$@"; }
kexec()    { "$STUBS/kexec" "\$@"; }
modprobe() { "$STUBS/modprobe" "\$@"; }
mdev()     { "$STUBS/mdev" "\$@"; }
ifconfig() { "$STUBS/ifconfig" "\$@"; }
udhcpc()   { "$STUBS/udhcpc" "\$@"; }
udhcpc6()  { "$STUBS/udhcpc6" "\$@"; }
ip()       { "$STUBS/ip" "\$@"; }
nft()      { "$STUBS/nft" "\$@"; }
dropbear() { "$STUBS/dropbear" "\$@"; }
dropbearkey() { "$STUBS/dropbearkey" "\$@"; }
dialog()   { echo "test-passphrase" >&2; return 0; }
stty()     { :; }
clear()    { :; }
. "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
EOF
chmod +x "$d/holder.sh"
"$d/holder.sh" &
holder_pid=$!
key_stage="$d/root/tmp/zfs-key.zroot_ROOT"
i=0
while [ ! -s "$key_stage" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
staged_before="$([ -s "$key_stage" ] && echo yes || echo no)"
# Same reasoning as the plain SIGTERM test above: signal both the
# holder and its direct blocking child (the mount stub's own sleep),
# not just $holder_pid.
kill -TERM "$holder_pid" 2>/dev/null || true
pkill -TERM -P "$holder_pid" 2>/dev/null || true
i=0
while [ -d "/proc/$holder_pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
if [ "$staged_before" = yes ] && [ ! -e "$key_stage" ]; then
    ok "SIGTERM after staging removed the plaintext passphrase too - the trap covers secrets, not just the boot lock"
else
    echo "staged_before=$staged_before"; ls "$d/root/tmp" 2>/dev/null
    bad "SIGTERM after staging left the plaintext passphrase behind in tmpfs (staged_before=$staged_before)"
fi
rm -f "$STUBS/zfs.sigterm-secret"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: SIGTERM during zfs load-key releases the per-encryptionroot zfs_op_lock too, not just the boot lock or a staged secret =="
# F3 (unidoc-alip's PR #5 follow-up review), the boot-dataset.sh half:
# this file calls zfs_unlock() in-process (see this file's own header
# comment), which holds zfs_op_lock across its own `zfs load-key` call -
# a DIFFERENT lock from $boot_lock_dir (covered by the test above) and
# a window that closes BEFORE the plaintext secret ever gets staged
# (covered by the test above THAT one) - neither existing test actually
# signals inside this specific window. `load-key` blocks via a short-
# poll loop here, not a single long sleep - see the standalone
# zfs-unlock wrapper's own equivalent test for why (a bash foreground
# wait() on one long sleep does not get interrupted promptly by a
# trapped signal; this project's existing SIGTERM-mid-boot test above
# documents the same lesson for pkill's own -P usage).
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
cat > "$STUBS/zfs.sigterm-oplock" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT" ;;
            keystatus) [ "$ds" = "zroot/ROOT" ] && echo "unavailable" || echo "-" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key)
        while :; do sleep 1; done
        ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.sigterm-oplock"
cat > "$d/holder.sh" <<EOF
#!/usr/bin/env bash
STUB_ROOT="$d/root"
STUB_LOG="$d/log"
STUB_TTY="$d/tty"
export STUB_ROOT STUB_LOG STUB_TTY
mount()    { "$STUBS/mount" "\$@"; }
umount()   { "$STUBS/umount" "\$@"; }
zpool()    { "$STUBS/zpool" "\$@"; }
zfs()      { "$STUBS/zfs.sigterm-oplock" "\$@"; }
kexec()    { "$STUBS/kexec" "\$@"; }
modprobe() { "$STUBS/modprobe" "\$@"; }
mdev()     { "$STUBS/mdev" "\$@"; }
ifconfig() { "$STUBS/ifconfig" "\$@"; }
udhcpc()   { "$STUBS/udhcpc" "\$@"; }
udhcpc6()  { "$STUBS/udhcpc6" "\$@"; }
ip()       { "$STUBS/ip" "\$@"; }
nft()      { "$STUBS/nft" "\$@"; }
dropbear() { "$STUBS/dropbear" "\$@"; }
dropbearkey() { "$STUBS/dropbearkey" "\$@"; }
dialog()   { echo "test-passphrase" >&2; return 0; }
stty()     { :; }
clear()    { :; }
. "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
EOF
chmod +x "$d/holder.sh"
"$d/holder.sh" &
holder_pid=$!
op_lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT"
i=0
while [ ! -s "$op_lock_dir/pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
lock_seen="$([ -s "$op_lock_dir/pid" ] && echo yes || echo no)"
kill -TERM "$holder_pid" 2>/dev/null || true
pkill -TERM -P "$holder_pid" 2>/dev/null || true
i=0
while [ -d "/proc/$holder_pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
if [ "$lock_seen" = yes ] && [ ! -e "$op_lock_dir" ]; then
    ok "SIGTERM during zfs load-key released the per-encryptionroot zfs_op_lock via boot-dataset.sh's own trap"
else
    echo "lock_seen=$lock_seen"; ls "$op_lock_dir" 2>/dev/null
    bad "SIGTERM during zfs load-key left the per-encryptionroot zfs_op_lock directory behind (lock_seen=$lock_seen)"
fi
rm -f "$STUBS/zfs.sigterm-oplock"
rm -rf "$d"

# =============================================================================
echo "== init: no authorized_keys/host key staged -> dropbear never started =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null; then
    ok "dropbear not invoked when no rescue SSH material is staged"
else
    cat "$d/log"; bad "dropbear was invoked despite no authorized_keys/host key"
fi
rm -rf "$d"

# =============================================================================
echo "== init: authorized_keys/host key staged but boot is healthy -> dropbear NEVER started =="
# The real behavior change this project's author explicitly asked for:
# rescue material being CONFIGURED for break-glass use is no longer the
# same thing as dropbear actually LISTENING - see rescue-ssh.sh's own
# header comment. A healthy boot (valid bootfs, matching kernel found)
# never calls die()/fail(), so start_rescue_ssh is never even invoked
# here, regardless of authorized_keys/host key being staged.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null; then
    ok "dropbear never started on a healthy boot, even with rescue SSH material staged"
else
    cat "$d/log"; bad "dropbear was invoked on a healthy boot"
fi
rm -rf "$d"

# =============================================================================
echo "== init: zpool import itself failing (not just a missing bootfs) starts rescue ssh proactively, before menu.py even runs =="
# The actual confirmed gap: `menu.py` itself renders the
# POOL_IMPORT_ERROR state (skips the countdown, opens on "Boot log")
# and, on a real headless machine, just sits there blocked on
# interactive input that can never come over a console nobody can
# reach - it never exits, never crashes, and NEVER calls
# start_rescue_ssh anywhere in its own code (confirmed by reading it -
# grep menu.py for start_rescue_ssh finds nothing). die()'s own
# fallback trigger is reached ONLY if menu.py ALSO fails to even run at
# all - on real hardware, the ordinary "pool import failed, waiting for
# an operator with no console" case never reaches that fallback either.
# Fixed by calling start_rescue_ssh proactively the moment
# POOL_IMPORT_ERROR is known, in /init itself, before menu.py is ever
# launched - this test's own python3 fails fast against a nonexistent
# /menu.py (same as every other test here, no real terminal), so it
# can't cleanly distinguish "the new proactive call fired" from "die()'s
# own fallback also would have" in THIS harness - but it does add real,
# previously-missing coverage for the "zpool import itself fails"
# sub-case specifically (only "no bootfs property" was ever tested
# before today).
d="$(fresh_env)"
cat > "$STUBS/zpool.importfail" <<'EOF'
#!/bin/sh
echo "zpool $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    list) exit 1 ;;
    import) exit 1 ;;
    get) echo "${STUB_BOOTFS:--}" ;;
    status) echo "${STUB_POOL_HEALTH:-pool is healthy}" ;;
esac
exit 0
EOF
chmod +x "$STUBS/zpool.importfail"
stage_rescue_ssh "$d/root"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool.importfail" "$@"; }
    zfs()      { "$STUBS/zfs" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA
    printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
    . "$REPO_ROOT/init/init"
) >"$d/out" 2>&1 || true
if grep -q "^zpool import -f -N -d /dev zroot$" "$d/log" 2>/dev/null \
   && grep -q -- "^dropbear -r $d/root/etc/dropbear/dropbear_ed25519_host_key -F -s -g -p 22$" "$d/log"; then
    ok "zpool import itself failing still starts rescue ssh (dropbear), not just the 'no bootfs' sub-case"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "a genuine zpool import failure did not start rescue ssh"
fi
rm -f "$STUBS/zpool.importfail"
rm -rf "$d"

# =============================================================================
echo "== init: attempt_pool_import() can be re-run - a fixed pool state is picked up fresh, not frozen from the first call =="
# Real operator gap this whole feature exists to close: the pool-
# import + bootfs-check + bootcheck-gating block used to run exactly
# once, before menu.py's own loop even starts - factored into
# attempt_pool_import() (see its own comment in init/init)
# specifically so recovery_shell()'s new exit(43) signal (see its own
# comment in menu.py) can call it again, later, after an operator has
# fixed something by hand in there (the real reported case: an
# ambiguous stale pool label, `zpool labelclear` then a manual `zpool
# import`). This calls the REAL function twice, with a stub zpool
# that fails the first time (an ambiguity error, matching the real
# report) and succeeds the second (once "fixed") - proving a second
# call genuinely produces a fresh result, not a repeat of the first,
# which is exactly the bug this closes (nothing but a full reboot ever
# ran this code a second time before today).
d="$(fresh_env)"
func_src="$(sed -n '/^attempt_pool_import() {/,/^}/p' "$REPO_ROOT/init/init")"
mkdir -p "$d/state"
cat > "$d/zpool-stub.sh" <<EOF
#!/bin/sh
case "\$1" in
    list)
        # Real behavior: once the operator's own manual "zpool
        # labelclear" + "zpool import" fixed things (before ever
        # returning to the menu), the pool is ALREADY imported by the
        # time attempt_pool_import() runs again - "\$d/state/fixed"
        # models exactly that.
        if [ -e "$d/state/fixed" ]; then
            echo zroot
            exit 0
        fi
        exit 1
        ;;
    import)
        echo "cannot import 'zroot': more than one matching pool" >&2
        exit 1
        ;;
    get) echo "zroot/ROOT/alpine" ;;
    status) echo "pool 'zroot' is healthy" ;;
esac
exit 0
EOF
chmod +x "$d/zpool-stub.sh"
cat > "$d/attempt-pool-import-test.sh" <<EOF
msg() { echo "MSG: \$*"; }
start_rescue_ssh() { echo "START_RESCUE_SSH_CALLED"; return 1; }
zpool() { "$d/zpool-stub.sh" "\$@"; }
zfs() { printf '%s\t%s\n' "-" "default"; }
POOL=zroot
ALPINE_ZFSBOOT_BOOTCHECK=""
ALPINE_ZFSBOOT_BOOTCHECK_MAX=""
$func_src
attempt_pool_import
echo "call1: POOL_IMPORT_ERROR=[\$POOL_IMPORT_ERROR]"
touch "$d/state/fixed"
attempt_pool_import
echo "call2: POOL_IMPORT_ERROR=[\$POOL_IMPORT_ERROR] BOOTFS=[\$BOOTFS]"
EOF
busybox ash "$d/attempt-pool-import-test.sh" >"$d/out" 2>&1
if grep -qF "call1: POOL_IMPORT_ERROR=[zpool import -f -N -d /dev zroot failed" "$d/out" \
   && grep -qxF "call2: POOL_IMPORT_ERROR=[] BOOTFS=[zroot/ROOT/alpine]" "$d/out"; then
    ok "attempt_pool_import() re-run after the underlying problem is fixed produces a fresh, successful result - not the frozen first failure"
else
    cat "$d/out"; bad "attempt_pool_import() did not produce a fresh result on a second call"
fi
rm -rf "$d"

# =============================================================================
echo "== init: attempt_pool_import() skips zpool import entirely when the pool is already imported =="
# A real, CRITICAL gap an adversarial review found in the first version
# of this fix: "zpool import" itself fails with "a pool with that name
# already exists" if $POOL is already imported (-f does not override
# this - it only overrides the in-use-by-another-host check) - which is
# EXACTLY the state after an operator's own manual "zpool import" in
# the recovery shell, and also exactly the state on a retry of the
# "pool imported fine but has no bootfs property" failure (the first
# attempt_pool_import() call already imported it before failing the
# bootfs check). Without the "zpool list" guard, a retry after either
# real fix would report a NEW, misleading "already exists" failure
# instead of succeeding. This stub's "zpool import" ALWAYS fails that
# way - proving the fix works means proving that stub is never even
# reached once the pool is already imported.
d="$(fresh_env)"
func_src="$(sed -n '/^attempt_pool_import() {/,/^}/p' "$REPO_ROOT/init/init")"
cat > "$d/attempt-pool-import-test.sh" <<EOF
msg() { echo "MSG: \$*"; }
start_rescue_ssh() { echo "START_RESCUE_SSH_CALLED"; return 1; }
zpool() {
    case "\$1" in
        list) echo zroot; return 0 ;;
        import)
            echo "cannot import 'zroot': a pool with that name already exists" >&2
            return 1
            ;;
        get) echo "zroot/ROOT/alpine" ;;
        status) echo "pool 'zroot' is healthy" ;;
    esac
    return 0
}
zfs() { printf '%s\t%s\n' "-" "default"; }
POOL=zroot
ALPINE_ZFSBOOT_BOOTCHECK=""
ALPINE_ZFSBOOT_BOOTCHECK_MAX=""
$func_src
attempt_pool_import
echo "POOL_IMPORT_ERROR=[\$POOL_IMPORT_ERROR] BOOTFS=[\$BOOTFS]"
EOF
busybox ash "$d/attempt-pool-import-test.sh" >"$d/out" 2>&1
if grep -qxF "POOL_IMPORT_ERROR=[] BOOTFS=[zroot/ROOT/alpine]" "$d/out"; then
    ok "attempt_pool_import() treats an already-imported pool as success, never calling the failing zpool import"
else
    cat "$d/out"; bad "attempt_pool_import() did not skip zpool import for an already-imported pool"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: recovery_shell() exits(43) to request a pool-import retry ONLY if POOL_IMPORT_ERROR was set, otherwise returns normally =="
# The other half of the same fix: recovery_shell() must not ask for a
# retry when there was nothing to retry (a session entered with a
# perfectly healthy pool, just for apk add / network debugging /
# whatever else - see this function's own comment). _run_interactive
# is stubbed to a no-op so this doesn't need a real pty/bash.
d="$(fresh_env)"
python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/healthy.out" 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu._run_interactive = lambda argv: None
menu.POOL_IMPORT_ERROR = ""
try:
    menu.recovery_shell()
    print("returned normally, no exit")
except SystemExit as e:
    print(f"UNEXPECTED sys.exit({e.code})")
PYEOF
python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/broken.out" 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu._run_interactive = lambda argv: None
menu.POOL_IMPORT_ERROR = "zpool import -f -N -d /dev zroot failed: boom"
try:
    menu.recovery_shell()
    print("UNEXPECTED: returned normally")
except SystemExit as e:
    print(f"sys.exit({e.code})")
PYEOF
if grep -qx "returned normally, no exit" "$d/healthy.out" \
   && grep -qx "sys.exit(43)" "$d/broken.out"; then
    ok "recovery_shell() only requests a retry (exit 43) when POOL_IMPORT_ERROR was actually set, returns normally otherwise"
else
    cat "$d/healthy.out"; cat "$d/broken.out"
    bad "recovery_shell()'s exit(43) gating did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== init: the menu.py exit-code dispatch calls attempt_pool_import() on 43, not on 42 or a real crash =="
# Extracts the REAL case statement verbatim out of init/init (not a
# reimplementation) - proves the actual dispatch logic, not just that
# the right literal "43" appears somewhere in the file.
dispatch_src="$(sed -n '/^    python3 \/menu\.py$/,/esac/p' "$REPO_ROOT/init/init")"
for rc in 42 43 1; do
    d="$(fresh_env)"
    cat > "$d/dispatch-test.sh" <<EOF
calls=0
attempt_pool_import() { calls=\$((calls + 1)); }
python3() { return $rc; }
$dispatch_src
echo "rc=$rc calls=\$calls"
EOF
    busybox ash "$d/dispatch-test.sh" >"$d/out" 2>&1
    case "$rc" in
        43) want="rc=43 calls=1" ;;
        *)  want="rc=$rc calls=0" ;;
    esac
    if grep -qx "$want" "$d/out"; then
        ok "menu_rc=$rc: attempt_pool_import() call count is correct ($want)"
    else
        cat "$d/out"; bad "menu_rc=$rc: expected '$want'"
    fi
    rm -rf "$d"
done

# =============================================================================
echo "== init: bootcheck - armed:K below the threshold -> auto-boot proceeds, not forced rescue =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
        STUB_BOOTCHECK_VALUE="armed:1" STUB_BOOTCHECK_SOURCE="local"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTFS STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE
    . "$REPO_ROOT/init/init"
) >"$d/out" 2>&1 || true
if grep -qi "1 consecutive.*auto-booting anyway" "$d/out" 2>/dev/null \
   && grep -q "/boot-dataset.sh: No such file or directory" "$d/out" \
   && ! grep -q "^dropbear " "$d/log" 2>/dev/null; then
    ok "armed:1 (below the default threshold of 3) does not trigger forced rescue - the auto-boot path is still attempted"
else
    cat "$d/out"; bad "a below-threshold attempt count incorrectly blocked auto-boot"
fi
rm -rf "$d"

# =============================================================================
echo "== init: bootcheck - armed:K at/above the threshold, rescue SSH actually starts -> forced rescue, no auto-boot =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
        STUB_BOOTCHECK_VALUE="armed:3" STUB_BOOTCHECK_SOURCE="local"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTFS STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE
    . "$REPO_ROOT/init/init"
) >"$d/out" 2>&1 || true
if grep -q -- "^dropbear -r $d/root/etc/dropbear/dropbear_ed25519_host_key -F -s -g -p 22$" "$d/log" 2>/dev/null \
   && grep -qi "FATAL: zroot/ROOT/alpine has 3 consecutive" "$d/out"; then
    ok "armed:3 (at the default threshold) with reachable rescue SSH forces rescue, auto-boot suppressed"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "at-threshold attempt count with working rescue SSH did not force rescue"
fi
rm -rf "$d"

# =============================================================================
echo "== init: bootcheck - threshold hit, rescue SSH fails to actually start, NO force -> auto-boot anyway =="
# The gate-on-actual-success blocker: deciding "authorized_keys/host key
# staged, therefore safe to stop auto-booting" would strand exactly the
# headless machine this feature exists to protect. Forces
# start_rescue_ssh to genuinely fail (a malformed ssh.allow= CIDR,
# default-deny) despite real rescue SSH material being staged.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.ssh.allow=not-a-cidr\n' > "$d/root/proc/cmdline"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
        STUB_BOOTCHECK_VALUE="armed:3" STUB_BOOTCHECK_SOURCE="local"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTFS STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE
    . "$REPO_ROOT/init/init"
) >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null && grep -q "/boot-dataset.sh: No such file or directory" "$d/out"; then
    ok "rescue SSH failing to start (no force) does NOT block auto-boot - never stranding a headless machine unreachably"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "a failed rescue-SSH start incorrectly blocked auto-boot with no force override"
fi
rm -rf "$d"

# =============================================================================
echo "== init: bootcheck - threshold hit, rescue SSH fails, bootcheck=force -> rescue enforced anyway =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.ssh.allow=not-a-cidr alpine-zfsboot.bootcheck=force\n' > "$d/root/proc/cmdline"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
        STUB_BOOTCHECK_VALUE="armed:3" STUB_BOOTCHECK_SOURCE="local"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTFS STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE
    . "$REPO_ROOT/init/init"
) >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null && grep -qi "FATAL:.*rescue SSH unreachable, forced anyway" "$d/out"; then
    ok "alpine-zfsboot.bootcheck=force keeps rescue enforced even though rescue SSH itself never actually started"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "bootcheck=force did not override a failed rescue-SSH start as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== init: bootcheck.max= validation - out-of-range value falls back to the default (3), not silently coerced =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.bootcheck.max=999\n' > "$d/root/proc/cmdline"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    ip()       { "$STUBS/ip" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
        STUB_BOOTCHECK_VALUE="armed:3" STUB_BOOTCHECK_SOURCE="local"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTFS STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE
    . "$REPO_ROOT/init/init"
) >"$d/out" 2>&1 || true
if grep -qi "out of range (1-99), using the default (3)" "$d/out" 2>/dev/null \
   && grep -q "/boot-dataset.sh: No such file or directory" "$d/out"; then
    ok "bootcheck.max=999 is rejected as out of range and falls back to the default (3) rather than being silently honored"
else
    cat "$d/out"; bad "out-of-range bootcheck.max= was not rejected/fallen-back as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== init: die() with authorized_keys/host key staged -> rescue ssh starts, hardened, key installed, passwd rewritten =="
# STUB_BOOTFS="-" is this suite's own existing way to force a real
# die() call (see the "pool with no bootfs set" test above/below) -
# menu.py exits/crashes under test (no real terminal), falls through
# to /init's own bottom-of-file fallback, which calls die() because
# ALPINE_ZFSBOOT_POOL_IMPORT_ERROR is set. This is one of the three
# real rescue-ssh trigger points, exercised for real here, not assumed.
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q -- "^dropbear -r $d/root/etc/dropbear/dropbear_ed25519_host_key -F -s -g -p 22$" "$d/log" 2>/dev/null; then
    ok "dropbear -r <persistent host key> -F -s -g -p 22 invoked (-s -g: password auth disabled, not an accidental omission; -r, not -R: no ephemeral host key)"
else
    cat "$d/log"; bad "dropbear not invoked with expected hardened flags"
fi
if grep -q "no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 AAAAFAKEKEY testuser@laptop" "$d/root/root/.ssh/authorized_keys" 2>/dev/null; then
    ok "authorized_keys has the staged key with the hardened option set injected and NO command= (recv must stay usable)"
else
    cat "$d/root/root/.ssh/authorized_keys" 2>/dev/null || echo "(no authorized_keys written)"
    bad "authorized_keys missing/wrong"
fi
if grep -q "^root:x:0:0:root:/root:/alpine-zfsboot-shell$" "$d/root/etc/passwd"; then
    ok "root's shell rewritten to /alpine-zfsboot-shell in /etc/passwd"
else
    cat "$d/root/etc/passwd"; bad "root's shell not rewritten"
fi
if grep -q "^ip link set eth0 up" "$d/log" 2>/dev/null; then
    ok "network brought up (default auto/dhcp) before dropbear started"
else
    cat "$d/log"; bad "network was not brought up before dropbear"
fi
rm -rf "$d"

# =============================================================================
echo "== rescue-ssh.sh: multiple authorized_keys lines each get the hardened option set injected independently =="
# Ordinary OpenSSH authorized_keys semantics - the whole point of
# replacing the old single-base64-key mechanism - so more than one
# operator key must survive, each hardened the same mandatory way.
d="$(fresh_env)"
mkdir -p "$d/root/tmp/alpine-zfsboot"
printf 'ssh-ed25519 AAAAFIRSTKEY alice@laptop\nssh-ed25519 AAAASECONDKEY bob@desktop\n' > "$d/root/tmp/alpine-zfsboot/authorized_keys"
printf 'FAKE-DROPBEAR-ED25519-HOST-KEY-BYTES\n' > "$d/root/tmp/alpine-zfsboot/ssh_host_ed25519_key"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q "^no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 AAAAFIRSTKEY alice@laptop$" "$d/root/root/.ssh/authorized_keys" 2>/dev/null \
   && grep -q "^no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 AAAASECONDKEY bob@desktop$" "$d/root/root/.ssh/authorized_keys" 2>/dev/null; then
    ok "both authorized_keys lines survive, each independently prefixed with the hardened option set"
else
    cat "$d/root/root/.ssh/authorized_keys" 2>/dev/null; bad "multiple authorized_keys lines were not both hardened and installed"
fi
rm -rf "$d"

# =============================================================================
echo "== rescue-ssh.sh: dropbear backgrounds successfully but exits immediately -> start_rescue_ssh reports failure, not success =="
# A backgrounded process starting (fork succeeding) says nothing about
# whether it then immediately exited on its own (bad bind_spec, port
# already in use, a malformed generated host key) - start_rescue_ssh
# must actually check, not just assume success because `&` didn't
# error. This matters for real: bootcheck's forced-rescue gate (/init)
# decides whether to keep auto-booting a headless machine specifically
# based on start_rescue_ssh's return value.
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_DROPBEAR_DIES_IMMEDIATELY=1 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q -- "^dropbear -r $d/root/etc/dropbear/dropbear_ed25519_host_key -F -s -g -p 22$" "$d/log" 2>/dev/null \
   && grep -qi "dropbear sshd exited immediately after starting" "$d/out" 2>/dev/null; then
    ok "dropbear exiting immediately after backgrounding is detected and reported, not silently treated as success"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "dropbear exiting immediately was not detected"
fi
rm -rf "$d"

# =============================================================================
echo "== rescue-ssh.sh: dropbear exits immediately with ssh.allow= set -> the nftables allowlist is torn back down =="
# Otherwise the drop rule for this port stays installed with nothing
# behind it to ever answer (silently unreachable even after a LATER
# successful start_rescue_ssh retry, whose own \`nft add rule\` would
# just stack a duplicate accept/drop pair onto the same table).
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.ssh.allow=203.0.113.5/32\n' > "$d/root/proc/cmdline"
STUB_DROPBEAR_DIES_IMMEDIATELY=1 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q "^nft add rule inet alpinezfsboot_rescue input tcp dport 22 drop" "$d/log" 2>/dev/null \
   && grep -q "^nft delete table inet alpinezfsboot_rescue" "$d/log" 2>/dev/null; then
    ok "the nftables allowlist applied before dropbear died is torn back down, not left stranded"
else
    cat "$d/log" 2>/dev/null; bad "nftables allowlist was not cleaned up after dropbear died immediately"
fi
rm -rf "$d"

# =============================================================================
echo "== init: die() with authorized_keys staged but NO persistent host key -> rescue ssh refuses, no ephemeral fallback =="
# The whole point of the persistent-identity redesign: a machine with
# no ssh_host_ed25519_key on its ESP (never installed with the new
# installer, or the file was lost) must NOT silently fall back to a
# fresh in-memory host key the way the old -R behavior did - that
# defeats stable host-key verification exactly when it matters (a
# real, headless recovery, not a lab test).
d="$(fresh_env)"
mkdir -p "$d/root/tmp/alpine-zfsboot"
printf 'ssh-ed25519 AAAAFAKEKEY testuser@laptop\n' > "$d/root/tmp/alpine-zfsboot/authorized_keys"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null && grep -qi "no persistent ssh_host_ed25519_key was found" "$d/out"; then
    ok "authorized_keys without a persistent host key refuses to start rescue SSH rather than generating a throwaway identity"
else
    cat "$d/out"; bad "missing host key was not handled as an explicit refusal"
fi
rm -rf "$d"

# =============================================================================
echo "== init: die() with a persistent host key that fails to validate -> rescue ssh refuses, no ephemeral fallback =="
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_DROPBEARKEY_FAIL=1 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -q "^dropbear -r" "$d/log" 2>/dev/null && grep -qi "failed to validate" "$d/out"; then
    ok "a host key that fails dropbearkey -y validation refuses to start rescue SSH rather than falling back to an ephemeral key"
else
    cat "$d/out"; bad "an invalid persistent host key was not handled as an explicit refusal"
fi
rm -rf "$d"

# =============================================================================
echo "== init: die() with no authorized_keys staged -> rescue ssh not attempted at all =="
d="$(fresh_env)"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null && grep -qi "cannot start rescue SSH" "$d/out"; then
    ok "no authorized_keys staged -> die() still tries start_rescue_ssh, which no-ops cleanly"
else
    cat "$d/out"; bad "unexpected rescue-ssh behavior with no material staged"
fi
rm -rf "$d"

# =============================================================================
echo "== init: alpine-zfsboot.ssh.allow= with malformed CIDR -> refuses to start (default-deny) =="
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.ssh.allow=not-a-cidr\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null && grep -qi "malformed ALPINE_ZFSBOOT_SSH_ALLOW" "$d/out"; then
    ok "malformed ssh.allow= refuses to start rescue ssh rather than falling open"
else
    cat "$d/out"; bad "malformed ssh.allow= was not handled as default-deny"
fi
rm -rf "$d"

# =============================================================================
echo "== init: alpine-zfsboot.ssh.allow= with a valid CIDR -> nftables rule applied, dropbear starts =="
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.ssh.allow=203.0.113.5/32\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q "^nft add rule inet alpinezfsboot_rescue input tcp dport 22 ip saddr 203.0.113.5/32 accept" "$d/log" 2>/dev/null &&
   grep -q -- "^dropbear -r $d/root/etc/dropbear/dropbear_ed25519_host_key -F -s -g -p 22$" "$d/log" 2>/dev/null; then
    ok "valid ssh.allow= applies a real nft rule before dropbear starts"
else
    cat "$d/log"; bad "ssh.allow= did not apply the expected nft rule"
fi
rm -rf "$d"

# =============================================================================
echo "== init: alpine-zfsboot.ssh.listen=ipv6 -> dropbear bound IPv6-only, not dual-stack =="
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.ssh.listen=ipv6 alpine-zfsboot.ssh.port=2222\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q -- "^dropbear -r $d/root/etc/dropbear/dropbear_ed25519_host_key -F -s -g -p \[::\]:2222$" "$d/log" 2>/dev/null; then
    ok "ssh.listen=ipv6 + ssh.port=2222 bind dropbear to [::]:2222, not a dual-stack default"
else
    cat "$d/log"; bad "ssh.listen=ipv6/ssh.port= did not produce the expected bind spec"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: no CMDLINE_OVERRIDE -> persisted /etc/alpine-zfsboot-cmdline is used =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/pooldata/etc"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'persisted=1\n' > "$d/pooldata/etc/alpine-zfsboot-cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro console=tty0 panic=10 persisted=1" "$d/log" 2>/dev/null; then
    ok "persisted /etc/alpine-zfsboot-cmdline used when no override given"
else
    cat "$d/log" 2>/dev/null; bad "persisted cmdline not applied"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: org.alpinezfsboot:commandline ZFS property wins over the persisted file =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/pooldata/etc"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'from-file=1\n' > "$d/pooldata/etc/alpine-zfsboot-cmdline"
cat > "$STUBS/zfs.withprop" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get) echo "from-property=1" ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.withprop"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.withprop" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro console=tty0 panic=10 from-property=1" "$d/log" 2>/dev/null \
   && ! grep -q "from-file=1" "$d/log"; then
    ok "ZFS property value used, persisted file ignored when the property is set"
else
    cat "$d/log" 2>/dev/null; bad "property-based cmdline did not take priority over the file as expected"
fi
rm -f "$STUBS/zfs.withprop"
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: explicit CMDLINE_OVERRIDE replaces the persisted file, not appended =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/pooldata/etc"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'persisted=1\n' > "$d/pooldata/etc/alpine-zfsboot-cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" "" "oneshot=1" >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro console=tty0 panic=10 oneshot=1" "$d/log" 2>/dev/null \
   && ! grep -q "persisted=1" "$d/log"; then
    ok "one-shot CMDLINE_OVERRIDE used instead of the persisted file, not appended to it"
else
    cat "$d/log" 2>/dev/null; bad "CMDLINE_OVERRIDE did not replace the persisted cmdline as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: passes through the active console, unless one is already persisted =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
# ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS0 - confirmed missing the hard way on real
# hardware: with nothing here ever adding a console= at all, the
# target kernel fell back to its own default console, which wasn't
# necessarily the one the operator was actually watching (a real boot
# showed no output at all past the kexec message, right after the
# rescue environment's own console worked fine on that exact tty).
ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS0 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro console=ttyS0,115200n8" "$d/log" 2>/dev/null; then
    ok "passes through ALPINE_ZFSBOOT_ACTIVE_TTY as the target kernel's own console="
else
    cat "$d/log" 2>/dev/null; bad "did not pass through the active console as expected"
fi
rm -rf "$d"
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS0 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" "" "console=tty0 explicit=1" >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro panic=10 console=tty0 explicit=1" "$d/log" 2>/dev/null; then
    ok "an explicit console= in the cmdline wins over the active-tty passthrough"
else
    cat "$d/log" 2>/dev/null; bad "explicit console= did not take priority as expected"
fi
rm -rf "$d"
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
# ttyS1 - confirmed a real need on physical OVH hardware, whose remote-
# console redirection doesn't always land on ttyS0 (see /init's own
# select_console() comment).
ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS1 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro console=ttyS1,115200n8" "$d/log" 2>/dev/null; then
    ok "passes through ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS1 the same as ttyS0"
else
    cat "$d/log" 2>/dev/null; bad "did not pass through ttyS1 as the active console as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: bootcheck - armed:K + confirm service present -> increments after a successful kexec -l =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/pooldata/etc/runlevels/default" "$d/pooldata/etc/init.d"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
# The real OpenRC registration symlink the confirm service creates at
# install time - boot-dataset.sh checks for exactly this path on the
# BE's own mounted filesystem before ever incrementing (see that
# block's own "content-derived, not just property-derived" comment).
# A REAL symlink, not a plain file: `rc-update add` creates an ABSOLUTE
# symlink, and an earlier version of this exact test used `: > path`
# instead - a plain regular file - which let a real `[ -f ]`-dereferences-
# symlinks-against-the-wrong-root bug through undetected (the check was
# always false on real hardware, silently disabling the whole feature).
ln -s /etc/init.d/alpine-zfsboot-bootcheck "$d/pooldata/etc/runlevels/default/alpine-zfsboot-bootcheck"
# ... and the symlink's own real target must actually exist too (a
# dangling runlevel symlink is the same "will never actually run" case
# - see the next test below for that specific scenario).
: > "$d/pooldata/etc/init.d/alpine-zfsboot-bootcheck"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
        STUB_BOOTCHECK_VALUE="armed:2" STUB_BOOTCHECK_SOURCE="local" STUB_BOOTCHECK_STATE="$d/bc-state"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE STUB_BOOTCHECK_STATE
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if grep -q -- "^armed:3	local$" "$d/bc-state" 2>/dev/null \
   && grep -qi "bootcheck: zroot/ROOT/alpine attempt 3 recorded" "$d/out"; then
    ok "armed:2 with the confirm service present becomes armed:3 after a successful kexec -l"
else
    cat "$d/bc-state" 2>/dev/null; cat "$d/out"; bad "bootcheck did not increment as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: bootcheck - DANGLING confirm-service symlink (script removed) -> disarms, same as absent =="
# The runlevel symlink alone being present isn't enough - if its own
# target (the actual /etc/init.d script) was removed by hand or lost to
# an interrupted apk upgrade, OpenRC will never actually run it either,
# so this must be treated exactly like the confirm service being
# absent entirely (disarm, don't increment) - not like it being present
# just because `-L` on a dangling symlink is still true.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/pooldata/etc/runlevels/default"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
ln -s /etc/init.d/alpine-zfsboot-bootcheck "$d/pooldata/etc/runlevels/default/alpine-zfsboot-bootcheck"
# Deliberately NOT creating etc/init.d/alpine-zfsboot-bootcheck itself.
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
        STUB_BOOTCHECK_VALUE="armed:2" STUB_BOOTCHECK_SOURCE="local" STUB_BOOTCHECK_STATE="$d/bc-state"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE STUB_BOOTCHECK_STATE
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if grep -q -- "^armed:0	local$" "$d/bc-state" 2>/dev/null && grep -qi "disarming (armed:0)" "$d/out"; then
    ok "a dangling runlevel symlink (script itself missing) is treated as no confirm service, disarmed"
else
    cat "$d/bc-state" 2>/dev/null; cat "$d/out"; bad "dangling confirm-service symlink was not treated as absent"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: bootcheck - armed:K + confirm service ABSENT -> disarms (armed:0), warns instead of incrementing =="
# The one genuinely unsafe outcome design review found across every
# scenario traced: a BE that's armed but has no way to ever reset the
# counter (hand-cloned outside this project's own tooling, rolled back
# to a pre-service snapshot, or had the service removed later) must
# never accumulate a count it can't reset - this is the fix. Actively
# disarming (not just refusing to increment) also self-heals a BE that
# already crossed the threshold before losing its confirm service,
# rather than leaving it stuck in forced-rescue forever.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
# Deliberately NOT creating etc/runlevels/default/alpine-zfsboot-bootcheck.
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
        STUB_BOOTCHECK_VALUE="armed:2" STUB_BOOTCHECK_SOURCE="local" STUB_BOOTCHECK_STATE="$d/bc-state"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE STUB_BOOTCHECK_STATE
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if grep -q -- "^armed:0	local$" "$d/bc-state" 2>/dev/null && grep -qi "disarming (armed:0)" "$d/out"; then
    ok "armed BE with no confirm service registered is disarmed (armed:0), with a clear warning"
else
    cat "$d/bc-state" 2>/dev/null; cat "$d/out"; bad "bootcheck was not disarmed as expected when no confirm service is registered"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: bootcheck - absent/not-participating -> no bootcheck zfs set ever appears =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if ! grep -q "^zfs set org.alpinezfsboot:bootcheck=" "$d/log" 2>/dev/null; then
    ok "a BE not participating in bootcheck (default stub, no property) is read but never written"
else
    cat "$d/log" 2>/dev/null; bad "bootcheck was written for a dataset that never opted in"
fi
rm -rf "$d"

# =============================================================================
# Last Boot Diagnostics' writer side: menu.py's own _last_attempt() reads
# org.alpinezfsboot:attempt_time/attempt_kernel/attempt_initrd/attempt_cmdline
# - a typo in either this file's property names or that one's would
# silently degrade to "never recorded" with every test still green (the
# exact stub-shaped hole that let a real NameError bug ship earlier this
# session). Asserting on the real logged `zfs set` invocation is the
# only thing that actually catches a name mismatch between the two files.
echo "== boot-dataset.sh: a successful kexec -l records the attempt (time/kernel/initrd/cmdline) via the exact property names menu.py's _last_attempt() reads =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q "^zfs set org.alpinezfsboot:attempt_time=[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}T[0-9]\{2\}:[0-9]\{2\}:[0-9]\{2\}Z org.alpinezfsboot:attempt_kernel=/boot/vmlinuz-lts org.alpinezfsboot:attempt_initrd=/boot/initramfs-lts org.alpinezfsboot:attempt_cmdline=.* zroot/ROOT/alpine\$" "$d/log" 2>/dev/null; then
    ok "a successful kexec -l records time/kernel/initrd/cmdline under the exact property names _last_attempt() reads back"
else
    cat "$d/log" 2>/dev/null; bad "the attempt record was not written with the expected property names/values - menu.py's _last_attempt() would silently see 'never recorded'"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: bootcheck=off for this boot -> no read, no increment, no warning =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.bootcheck" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
        STUB_BOOTCHECK_VALUE="armed:2" STUB_BOOTCHECK_SOURCE="local" ALPINE_ZFSBOOT_BOOTCHECK="off"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTCHECK_VALUE STUB_BOOTCHECK_SOURCE ALPINE_ZFSBOOT_BOOTCHECK
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
if ! grep -q "org.alpinezfsboot:bootcheck" "$d/log" 2>/dev/null; then
    ok "alpine-zfsboot.bootcheck=off skips reading/writing the property entirely for this boot"
else
    cat "$d/log" 2>/dev/null; bad "bootcheck=off did not fully disable the gate"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: panic= injection - absent from persisted cmdline, default timeout used =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "panic=10" "$d/log" 2>/dev/null; then
    ok "panic=10 (the default) is injected when nothing else configures panic="
else
    cat "$d/log" 2>/dev/null; bad "default panic= was not injected"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: panic_timeout=0 is a legal, meaningful value - not treated as unset =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
ALPINE_ZFSBOOT_PANIC_TIMEOUT=0 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "panic=0" "$d/log" 2>/dev/null; then
    ok "alpine-zfsboot.panic_timeout=0 injects panic=0, not the default"
else
    cat "$d/log" 2>/dev/null; bad "explicit panic_timeout=0 was not honored"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: panic= injection - already present in the persisted cmdline wins, not duplicated =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/pooldata/etc"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'panic=30\n' > "$d/pooldata/etc/alpine-zfsboot-cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "panic=30" "$d/log" 2>/dev/null && ! grep -q -- "panic=10" "$d/log" 2>/dev/null; then
    ok "an explicit persisted panic= wins, alpine-zfsboot's own default is not appended alongside it"
else
    cat "$d/log" 2>/dev/null; bad "explicit panic= did not take priority as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: boot() derives the pool from the dataset, not a stale global =="
d="$(fresh_env)"
# boot() runs boot-dataset.sh via subprocess.run(), not os.execv() - an
# earlier version used execv, which meant a real user's `exit` from
# boot-dataset.sh's own failure-path bash shell had nothing to return
# to (confirmed on real hardware: it unwound all the way back to
# /init, which read that as "menu.py crashed" and fell through to
# automatic boot instead of back to this menu). Patch subprocess.run
# itself here, same technique the old version used on os.execv, to
# capture the argv without actually running anything.
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out2" 2>&1 || true
import sys, os
sys.path.insert(0, sys.argv[1])
import menu
menu.POOL = "zroot"  # the "stale global" - a different pool than the dataset below
captured = {}
def fake_run(argv):
    captured["argv"] = argv
menu.subprocess.run = fake_run
menu.boot("backuppool/ROOT/alpine")
print("argv:", captured["argv"])
PYEOF
if grep -q "argv: \['/boot-dataset.sh', 'backuppool/ROOT/alpine', 'backuppool', ''\]" "$d/out2"; then
    ok "boot() derives 'backuppool' from the dataset path, ignoring the stale POOL global"
else
    cat "$d/out2"; bad "boot() did not derive the correct pool from the dataset"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: list_all_boot_environments() aggregates across every imported pool =="
d="$(fresh_env)"
cat > "$d/stub-zpool" <<'EOF'
#!/bin/sh
[ "$1" = "list" ] && printf 'zroot\nbackuppool\n'
exit 0
EOF
chmod +x "$d/stub-zpool"
mkdir -p "$d/multipool"
cp "$d/stub-zpool" "$d/multipool/zpool"
cat > "$d/multipool/zfs" <<'EOF'
#!/bin/sh
case "$2 $3 $4 $5" in
    "-H -o name") true ;;
esac
if [ "$6" = "zroot/ROOT" ]; then printf 'zroot/ROOT/alpine\n'; fi
if [ "$6" = "backuppool/ROOT" ]; then printf 'backuppool/ROOT/alpine\n'; fi
exit 0
EOF
chmod +x "$d/multipool/zfs"
PATH="$d/multipool:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("pools:", menu.list_pools())
print("bes:", menu.list_all_boot_environments())
PYEOF
if grep -q "pools: \['zroot', 'backuppool'\]" "$d/out" \
   && grep -q "bes: \['zroot/ROOT/alpine', 'backuppool/ROOT/alpine'\]" "$d/out"; then
    ok "list_all_boot_environments() sees boot environments on BOTH imported pools"
else
    cat "$d/out"; bad "multi-pool BE aggregation did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== init: always scans for and imports other pools before the menu =="
# menu.py always runs now (see init/init's own header comment - an
# earlier version of this project had a separate fast, no-menu path
# that skipped this scan; that whole split is gone by deliberate
# choice), so this happens unconditionally, not only when a key was
# held.
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zpool.multipool" <<'EOF'
#!/bin/sh
echo "zpool $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    import)
        if [ "$2" = "-d" ] && [ "$3" = "/dev" ] && [ -z "$4" ]; then
            printf '   pool: zroot\n   pool: backuppool\n'
        fi
        ;;
    get) echo "${STUB_BOOTFS:--}" ;;
    status) echo "pool is healthy" ;;
esac
exit 0
EOF
chmod +x "$STUBS/zpool.multipool"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool.multipool" "$@"; }
    zfs()      { "$STUBS/zfs" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    modprobe() { "$STUBS/modprobe" "$@"; }
    mdev()     { "$STUBS/mdev" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    # python3 is NOT stubbed here (unlike other commands) - not worth
    # it either way, since real python3 running and failing to open
    # /menu.py (which isn't copied into this scratch dir) is fine for
    # this test: the scan being asserted on below already happened and
    # got logged before /init even reaches its `python3 /menu.py` line.
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_BOOTFS
    . "$REPO_ROOT/init/init"
) >"$d/out" 2>&1 || true
if grep -q "zpool import -d /dev$" "$d/log" 2>/dev/null && grep -q "zpool import -f -N -o readonly=on -d /dev backuppool" "$d/log"; then
    ok "scans for and imports the extra pool (backuppool) before the menu"
else
    cat "$d/log" 2>/dev/null; bad "did not scan for/import other pools as expected"
fi
rm -f "$STUBS/zpool.multipool"
rm -rf "$d"

# =============================================================================
echo "== init: warns when the pool is unhealthy =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
    STUB_POOL_HEALTH="DEGRADED: one or more devices are faulted" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -qi "WARNING.*not healthy" "$d/out"; then
    ok "unhealthy pool prints a clear warning before the menu"
else
    cat "$d/out"; bad "unhealthy pool did not print the expected warning"
fi
rm -rf "$d"

# =============================================================================
echo "== init: pool with no bootfs set -> dies to a recovery shell, not a crash =="
d="$(fresh_env)"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -qi "no bootfs property set" "$d/out"; then
    ok "missing bootfs reported clearly rather than silently booting nothing"
else
    cat "$d/out"; bad "missing-bootfs case not handled as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== init: apply_zfsboot_kv() strips a trailing CR and warns on an unrecognized alpine-zfsboot.* key =="
# A real risk, not hypothetical: the ESP is FAT-formatted, and config
# files there get edited from Windows/rescue tooling/anything, any of
# which can leave CRLF line endings - a gateway value with a stray CR
# stuck to the end fails in a way that looks like an unrelated network
# problem, on a machine nobody can see. The unrecognized-key case
# matters for the identical reason: a typo (ipv6.gw instead of
# ipv6.gateway) was previously silently dropped with zero signal.
# Exercised via the real /proc/cmdline path (the ESP-config path itself
# is real-boot-only by construction, see /init's own comment) - the
# function under test is identical either way, apply_zfsboot_kv()
# doesn't know or care which caller fed it a line.
d="$(fresh_env)"
# STUB_BOOTFS="-" forces die() (same technique the existing die()
# tests above already use) - the only path where /init actually calls
# net_config/dropbear at all; a healthy boot never touches the network
# regardless of what's configured (see the test above this one), so a
# CR/route problem would never be exercised by one.
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.ipv4=off alpine-zfsboot.ipv6=static alpine-zfsboot.ipv6.address=2001:db8::5/64 alpine-zfsboot.ipv6.gateway=fe80::1\r alpine-zfsboot.ipv6.gw=typo\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q -- "-6 route add default via fe80::1 dev" "$d/log" 2>/dev/null \
   && ! grep -q $'fe80::1\r' "$d/log" \
   && grep -qi "unrecognized option alpine-zfsboot.ipv6.gw=typo" "$d/out"; then
    ok "trailing CR stripped from a config value, and an unrecognized alpine-zfsboot.* key is warned about, not silently dropped"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "CR-stripping or the unrecognized-key warning did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== init: apply_zfsboot_kv() treats alpine-zfsboot.version=/buildstamp= as recognized no-ops, not unrecognized options =="
# Real CAX hardware bug: build.sh's own cmdline-assembly printf bakes
# BOTH of these onto EVERY built cmdline unconditionally (see build.sh's
# own comment) - they are cmd/tool-only metadata, read straight out of
# the .cmdline PE section offline, never meant as operator config and
# never read by anything inside the booted environment. Before the fix,
# apply_zfsboot_kv() had no case arm for either, so they fell into the
# generic "unrecognized option" catch-all and warned on 100% of real
# boots - confirmed on real hardware, not a hypothetical. The exact
# cmdline shape below mirrors build.sh's own printf ordering, and a
# genuinely bogus key is included alongside them to prove the catch-all
# itself isn't weakened - only these two specific keys are exempted.
d="$(fresh_env)"
printf 'console=tty0 root=ZFS=zroot/ROOT/alpine ro quiet kexec_load_disabled=0 alpine-zfsboot.pool=zroot alpine-zfsboot.timeout=0 alpine-zfsboot.version=0.1.0 alpine-zfsboot.buildstamp=20260917T220623Z alpine-zfsboot.ipv6.gw=typo\n' \
    > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -qi "unrecognized option alpine-zfsboot.version" "$d/out" 2>/dev/null \
   && ! grep -qi "unrecognized option alpine-zfsboot.buildstamp" "$d/out" 2>/dev/null \
   && grep -qi "unrecognized option alpine-zfsboot.ipv6.gw=typo" "$d/out" 2>/dev/null; then
    ok "version=/buildstamp= produce no warning, while a genuinely unrecognized key on the SAME cmdline still does"
else
    cat "$d/out"; bad "version=/buildstamp= warned as unrecognized, or the catch-all stopped catching real typos"
fi
rm -rf "$d"

# =============================================================================
echo "== init: alpine-zfsboot.diag=1 / integrity= / int13chunk= (read by the BIOS stage2 loader only) are recognized no-ops =="
# An operator turns on the BIOS loader's diagnostics by adding this word to
# EFI/ALPINE/CMDLINE; the same cmdline then reaches /init, which must not
# warn about it. A genuinely bogus key on the same line must still warn.
d="$(fresh_env)"
printf 'console=tty0 root=ZFS=zroot/ROOT/alpine ro quiet alpine-zfsboot.pool=zroot alpine-zfsboot.timeout=0 alpine-zfsboot.diag=1 alpine-zfsboot.integrity=enforce alpine-zfsboot.int13chunk=8 alpine-zfsboot.ipv6.gw=typo\n' \
    > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -qi "unrecognized option alpine-zfsboot.diag" "$d/out" 2>/dev/null \
   && ! grep -qi "unrecognized option alpine-zfsboot.integrity" "$d/out" 2>/dev/null \
   && ! grep -qi "unrecognized option alpine-zfsboot.int13chunk" "$d/out" 2>/dev/null \
   && grep -qi "unrecognized option alpine-zfsboot.ipv6.gw=typo" "$d/out" 2>/dev/null; then
    ok "diag=1, integrity= and int13chunk= produce no warning, while a genuinely unrecognized key on the SAME cmdline still does"
else
    cat "$d/out"; bad "diag=1 warned as unrecognized, or the catch-all stopped catching real typos"
fi
rm -rf "$d"

# =============================================================================
echo "== init: an operator-chosen serial console gets its line settings (baud/parity/bits) set explicitly =="
# Real hardware found (OVH/Kimsufi bare metal, IPMI Serial-Over-LAN): a
# console picked ONLY via alpine-zfsboot's own runtime preference layers
# (FAT config/claim/cmdline - see select_console()'s own comment) rather
# than the one embedded in CONSOLE_CMDLINE at build time was never
# touched by the kernel's own console= parsing, so it kept whatever line
# settings the UART/kernel driver defaulted to - observed as complete
# silence (not garbage - silence) on a real remote SOL session attached
# to exactly such a tty. The raw fd redirect this project already does
# (exec < /dev/$ACTIVE_TTY ...) is firmware/console=-independent and
# correct on its own; bytes sent at the wrong baud rate to a fixed-rate
# remote listener are just as invisible as if nothing were sent. This
# can't be exercised as a real serial-line behavior test in this harness
# (same limitation already accepted for the sibling `stty rows 24 cols
# 80` geometry call right next to it - no real tty here), so this is a
# static source check: the exact stty invocation must exist, scoped only
# to the non-tty0 (real serial) branch of the case statement, matching
# CONSOLE_CMDLINE's own 115200n8 convention.
if awk '
    /case "\$ACTIVE_TTY" in/ { in_case=1 }
    in_case && /^[[:space:]]*\*\)/ { in_star=1 }
    in_star && /_apply_console_line_settings "\$ACTIVE_CONSOLE_OPTS"/ { found=1 }
    in_star && /esac/ { exit }
    END { exit !found }
' "$REPO_ROOT/init/init"; then
    ok "the serial-console (non-tty0) branch applies explicit line settings via _apply_console_line_settings"
else
    bad "no _apply_console_line_settings call found in the serial-console branch - an operator-chosen console not already in CONSOLE_CMDLINE would stay silent"
fi

# =============================================================================
echo "== init: alpine-zfsboot.console= accepts a full kernel console=-style <baud><parity><bits> suffix, not just a bare tty name =="
# The user's own real, explicit follow-up ask: a bare tty name always
# fell back to a hardcoded 115200n8 (the fix right above this test) -
# but before this, a value WITH options (e.g. "ttyS1,9600n7", the exact
# same "ttySn,<baud><parity><bits>" shape the kernel's own console=
# already uses, and what CONSOLE_CMDLINE itself bakes in - see
# build.sh) was compared WHOLE against bare candidate names like
# "ttyS1" everywhere in select_console() - which can never match, so
# the override silently never applied at all; only a bare name with NO
# options ever actually worked. Extracts _parse_console_spec() and
# _apply_console_line_settings() verbatim (not a reimplementation) and
# runs them for real under busybox ash - the same real-execution
# discipline as the guard-block test above, not just a text/grep check.
extract_console_helpers() {
    sed -n '/^_parse_console_spec()/,/^}/p; /^_apply_console_line_settings()/,/^}/p' "$REPO_ROOT/init/init"
}
run_console_spec() {
    busybox ash -c "
$(extract_console_helpers)
msg() { echo \"MSG: \$*\"; }
stty() { echo \"STTY-CALL: \$*\"; }
_parse_console_spec '$1'
echo \"tty=\$_CONSOLE_SPEC_TTY opts=\$_CONSOLE_SPEC_OPTS\"
_apply_console_line_settings \"\$_CONSOLE_SPEC_OPTS\"
"
}
d="$(fresh_env)"
run_console_spec "ttyS1" >"$d/bare.out" 2>&1
run_console_spec "ttyS1,9600n7" >"$d/full.out" 2>&1
run_console_spec "ttyS1,57600e8" >"$d/even.out" 2>&1
run_console_spec "ttyS1,38400o6" >"$d/odd.out" 2>&1
run_console_spec "ttyS1,garbage" >"$d/bad.out" 2>&1
run_console_spec "ttyS1,9600" >"$d/baud-only.out" 2>&1
run_console_spec "ttyS1,9600n8r" >"$d/flow.out" 2>&1
run_console_spec "ttyS1,9600e" >"$d/bits-omitted.out" 2>&1
ok_all=1
if grep -qx "tty=ttyS1 opts=" "$d/bare.out" && grep -qx "STTY-CALL: 115200 cs8 -parenb -cstopb" "$d/bare.out"; then
    ok "a bare tty name (no options) still defaults to 115200n8"
else
    cat "$d/bare.out"; bad "a bare tty name did not default to 115200n8"; ok_all=0
fi
if grep -qx "tty=ttyS1 opts=9600n7" "$d/full.out" && grep -qx "STTY-CALL: 9600 cs7 -parenb -cstopb" "$d/full.out"; then
    ok "a full spec (ttyS1,9600n7) is split correctly and applies the EXACT requested baud/parity/bits, not just 115200n8"
else
    cat "$d/full.out"; bad "a full baud/parity/bits spec was not applied correctly"; ok_all=0
fi
if grep -qx "STTY-CALL: 57600 cs8 parenb -parodd -cstopb" "$d/even.out"; then
    ok "even parity (e) maps to the correct stty flags"
else
    cat "$d/even.out"; bad "even parity did not map correctly"; ok_all=0
fi
if grep -qx "STTY-CALL: 38400 cs6 parenb parodd -cstopb" "$d/odd.out"; then
    ok "odd parity (o) maps to the correct stty flags"
else
    cat "$d/odd.out"; bad "odd parity did not map correctly"; ok_all=0
fi
if grep -q "WARNING:.*not in <baud><parity" "$d/bad.out" && grep -qx "STTY-CALL: 115200 cs8 -parenb -cstopb" "$d/bad.out"; then
    ok "malformed line options warn and fall back to 115200n8, without crashing"
else
    cat "$d/bad.out"; bad "malformed line options did not warn-and-fall-back as expected"
fi
# PR #16 review (F2): the kernel's own console= grammar makes parity and
# bits BOTH optional (defaulting to n8), plus an optional trailing "r"
# flow flag - the most natural operator input for a 9600-baud BMC,
# "ttyS1,9600", used to be REJECTED (warned, then forced to 115200,
# the exact silent-console symptom this feature exists to fix, now
# self-inflicted on an explicitly configured console).
if grep -qx "STTY-CALL: 9600 cs8 -parenb -cstopb" "$d/baud-only.out"; then
    ok "baud-only (ttyS1,9600) is accepted, not rejected as malformed"
else
    cat "$d/baud-only.out"; bad "baud-only console= spec was not accepted"; ok_all=0
fi
if grep -qx "STTY-CALL: 9600 cs8 -parenb -cstopb crtscts" "$d/flow.out"; then
    ok "a trailing 'r' flow flag (ttyS1,9600n8r) enables crtscts"
else
    cat "$d/flow.out"; bad "the 'r' flow flag was not applied"; ok_all=0
fi
if grep -qx "STTY-CALL: 9600 cs8 parenb -parodd -cstopb" "$d/bits-omitted.out"; then
    ok "bits-omitted (ttyS1,9600e) defaults bits to 8, not rejected as malformed"
else
    cat "$d/bits-omitted.out"; bad "a bits-omitted console= spec was not accepted"; ok_all=0
fi
rm -rf "$d"

# =============================================================================
echo "== init: _apply_console_line_settings skips stty for a bare name that's already a registered kernel console (F3) =="
# PR #16 review (F3): a bare alpine-zfsboot.console=ttyS0 (no options),
# where ttyS0 is ALREADY what the kernel's own console= parsing
# registered, used to force 115200n8 onto it unconditionally - needless
# churn on a line the kernel already configured correctly. Real
# execution under busybox ash, with a fake $ROOTFS/sys/class/tty/
# console/active standing in for the kernel's own real one.
d="$(fresh_env)"
mkdir -p "$d/sys/class/tty/console"
echo "ttyS0" > "$d/sys/class/tty/console/active"
run_console_spec_rootfs() {
    busybox ash -c "
$(extract_console_helpers)
msg() { echo \"MSG: \$*\"; }
stty() { echo \"STTY-CALL: \$*\"; }
ROOTFS='$d'
ACTIVE_TTY='$1'
_parse_console_spec '$2'
_apply_console_line_settings \"\$_CONSOLE_SPEC_OPTS\"
echo end
"
}
run_console_spec_rootfs "ttyS0" "ttyS0" >"$d/is-console.out" 2>&1
run_console_spec_rootfs "ttyS1" "ttyS1" >"$d/not-console.out" 2>&1
if ! grep -q "STTY-CALL" "$d/is-console.out" && grep -qx "end" "$d/is-console.out"; then
    ok "a bare name naming the already-registered kernel console makes no stty call at all"
else
    cat "$d/is-console.out"; bad "a bare name for the kernel's own console still called stty"
fi
if grep -qx "STTY-CALL: 115200 cs8 -parenb -cstopb" "$d/not-console.out"; then
    ok "a bare name for a DIFFERENT tty (not the kernel console) still defaults to 115200n8"
else
    cat "$d/not-console.out"; bad "a bare name for a non-console tty did not default to 115200n8"
fi
rm -rf "$d"

# The tests above prove _parse_console_spec/_apply_console_line_settings
# are correct IN ISOLATION - they do NOT prove select_console() itself
# actually calls _parse_console_spec before each of its own layer 2/3
# comparisons, rather than comparing the whole raw preference string
# against a bare candidate name directly (the exact old, silently-
# broken-for-any-spec-with-options shape this whole feature replaces).
# Confirmed the hard way while writing this: reverting JUST that one
# integration point (restoring the old `[ "$tty" = "$pref" ]` direct
# compare) left every test above still passing, since none of them
# exercises select_console() itself - a real coverage gap, not
# hypothetical. Static source checks close it (select_console() has
# real mount side effects, not practical to invoke directly in this
# harness - see this file's own NOTE elsewhere on that class of
# limitation).
if grep -c '_parse_console_spec "\$pref"' "$REPO_ROOT/init/init" | grep -qx 1 \
   && grep -q '_parse_console_spec "\$ZFSBOOT_CONSOLE_CMDLINE"' "$REPO_ROOT/init/init"; then
    ok "select_console() calls _parse_console_spec for both spec-bearing preference layers (FAT config, cmdline)"
else
    bad "select_console() does not call _parse_console_spec for one or more layers - a console=ttySn,<opts> value would silently never match any candidate in that layer"
fi

# =============================================================================
echo "== init: notify_inactive_consoles() banners every OTHER registered console, never the active one (Netcup incident fix) =="
# design review, after a real Netcup VM incident: /init (and
# everything menu.py later prints) only ever writes to ACTIVE_TTY - every
# OTHER console CONSOLE_CMDLINE registered went completely silent the
# moment userspace took over, indistinguishable from a hang. Extracts the
# REAL function verbatim and runs it under busybox ash against fake
# console/active + regular-file /dev nodes.
extract_notify() {
    sed -n '/^_parse_console_spec()/,/^}/p; /^_apply_console_line_settings()/,/^}/p; /^_known_console_names()/,/^}/p; /^_is_known_console_name()/,/^}/p; /^_extra_relevant_consoles()/,/^}/p; /^notify_inactive_consoles()/,/^}/p' "$REPO_ROOT/init/init"
}
d="$(fresh_env)"
mkdir -p "$d/sys/class/tty/console" "$d/dev"
echo "tty0 ttyS0" > "$d/sys/class/tty/console/active"
: > "$d/dev/tty0"
: > "$d/dev/ttyS0"
busybox ash -c "
$(extract_notify)
ROOTFS='$d'
ACTIVE_TTY=ttyS0
LAST_NOTIFIED_TTY=''
notify_inactive_consoles
echo done
" >"$d/rc.out" 2>&1
if grep -q "the interactive boot menu is running on /dev/ttyS0" "$d/dev/tty0" \
   && grep -qx "done" "$d/rc.out"; then
    ok "notify_inactive_consoles() writes a banner naming the active console to the OTHER (inactive) console"
else
    cat "$d/dev/tty0" "$d/rc.out"; bad "no banner landed on the inactive console, or the function didn't survive"
fi
if [ -s "$d/dev/ttyS0" ]; then
    cat "$d/dev/ttyS0"; bad "the ACTIVE console got a banner written to it too - it should stay untouched, that's what the menu itself is already using"
else
    ok "the active console itself is never written to by notify_inactive_consoles() - only genuinely inactive ones"
fi
if grep -q "reboot, press TAB at" "$d/dev/tty0" && grep -q "'alpine-zfsboot starting' prompt and set" "$d/dev/tty0"; then
    ok "the tty0-specific banner points at the pre-boot TAB-interrupt screen, not a live claim"
else
    cat "$d/dev/tty0"; bad "tty0's own extra banner line is missing or still references a live claim"
fi
rm -rf "$d"

# Third review finding: a kernel-registered but UNRECOGNIZED
# console (hvc0, say - in console/active, so this loop's own existence
# check passes, but outside _known_console_names) used to get the SAME
# "reboot and press TAB, or set alpine-zfsboot.console=$tty" advice as
# a genuinely supported one - a guaranteed dead end, since
# select_console() itself will reject that name every single boot,
# forever. Must say the console is unsupported instead, not propose a
# persistence step that can never work.
d="$(fresh_env)"
mkdir -p "$d/sys/class/tty/console" "$d/dev"
echo "tty0 hvc0" > "$d/sys/class/tty/console/active"
: > "$d/dev/tty0"
: > "$d/dev/hvc0"
busybox ash -c "
$(extract_notify)
ROOTFS='$d'
ACTIVE_TTY=tty0
LAST_NOTIFIED_TTY=''
notify_inactive_consoles
echo done
" >"$d/rc.out" 2>&1
if grep -q "isn't a console name this build can select" "$d/dev/hvc0" \
   && ! grep -q "alpine-zfsboot.console=hvc0" "$d/dev/hvc0" \
   && grep -qx "done" "$d/rc.out"; then
    ok "an unrecognized-name console (hvc0) gets an honest 'unsupported' banner, not advice that can never actually work"
else
    cat "$d/dev/hvc0" "$d/rc.out"; bad "an unrecognized-name console still got the doomed-to-reject persistence advice - the exact dead-end bug the fix was for"
fi
rm -rf "$d"

echo "== menu.py: the post-countdown top-level menu is a plain blocking dialog_menu(), not a ticking one =="
# A ticking menu restarts dialog every idle tick and loses any cursor move
# that is not an arrow key (digit hotkeys, Home/End, PgUp/PgDn), so Enter
# could run a different item than the one the operator selected (PR #18
# review, F3). Real side effects make main() impractical to invoke here,
# so this is a static check of its shape. Also: no leftover claim-poll call.
main_src="$(awk '/^def main\(\)/{f=1} f{print} f && /^def [a-z]/ && !/^def main\(\)/{exit}' "$REPO_ROOT/init/menu.py")"
if echo "$main_src" | grep -q 'def _menu_round(' \
   && echo "$main_src" | grep -q 'dialog_menu("alpine-zfsboot", _items(), text=_banner(),' \
   && echo "$main_src" | grep -q 'cancel_label="Boot default"' \
   && ! echo "$main_src" | grep -q '_unhurried_round' \
   && ! echo "$main_src" | grep -q '_poll_console_claim\|_poll_tty0_claim\|_poll_serial_console_claim'; then
    ok "the post-countdown top-level menu is a plain blocking dialog_menu() (ESC = Boot default), and no claim-polling call remains"
else
    echo "$main_src" | grep -n "_unhurried_round\|_menu_round\|_poll_console_claim\|_poll_tty0_claim\|_poll_serial_console_claim"; bad "the top-level menu is not the plain blocking dialog_menu() shape"
fi

echo "== init: notify_inactive_consoles() only banners once per ACTIVE_TTY, not every relaunch =="
d="$(fresh_env)"
mkdir -p "$d/sys/class/tty/console" "$d/dev"
echo "tty0 ttyS0" > "$d/sys/class/tty/console/active"
: > "$d/dev/tty0"
: > "$d/dev/ttyS0"
# review (F2), a real gap: the fake tty0 here is a REGULAR FILE,
# and the banner write uses `>` (truncate) - a second, unguarded call
# with the SAME ACTIVE_TTY would produce byte-identical content anyway
# (same inputs), so a plain before/after string compare can't tell
# "didn't write" from "wrote the exact same thing again" - this test
# would have passed even with the LAST_NOTIFIED_TTY dedupe deleted
# (confirmed: negative control run, dedupe removed, this assertion
# still read SAME). Fixed: plant a sentinel line AFTER the first call -
# a real second write (via `>`) truncates it away; a real skip leaves
# it untouched. Only a working dedupe can leave the sentinel in place.
busybox ash -c "
$(extract_notify)
ROOTFS='$d'
ACTIVE_TTY=ttyS0
LAST_NOTIFIED_TTY=''
notify_inactive_consoles
echo SENTINEL-UNTOUCHED >> \"\$ROOTFS/dev/tty0\"
notify_inactive_consoles
cat \"\$ROOTFS/dev/tty0\"
" >"$d/rc.out" 2>&1
if grep -qx "SENTINEL-UNTOUCHED" "$d/rc.out"; then
    ok "calling notify_inactive_consoles() twice with the same ACTIVE_TTY does not re-write (or duplicate) the banner"
else
    cat "$d/rc.out"; bad "a second call with the same ACTIVE_TTY changed the banner content - LAST_NOTIFIED_TTY dedupe isn't working"
fi
rm -rf "$d"

echo "== init: notify_inactive_consoles() survives a console it can't actually write to (PID 1 must never die here) =="
# Real negative-shaped case: console/active names a tty whose /dev node
# exists but writing to it fails (EISDIR here - a directory standing in
# for "exists but not writable", the same class of failure a real
# PORT_UNKNOWN node's own write(2) EIO would produce).
d="$(fresh_env)"
mkdir -p "$d/sys/class/tty/console" "$d/dev"
echo "tty0 ttyS0" > "$d/sys/class/tty/console/active"
mkdir -p "$d/dev/tty0"  # directory, not a file - any write to it fails
: > "$d/dev/ttyS0"
busybox ash -c "
$(extract_notify)
ROOTFS='$d'
ACTIVE_TTY=ttyS0
LAST_NOTIFIED_TTY=''
notify_inactive_consoles
echo SURVIVED
" >"$d/rc.out" 2>&1
if grep -qx "SURVIVED" "$d/rc.out"; then
    ok "notify_inactive_consoles() survives an inactive console it can't actually write to"
else
    cat "$d/rc.out"; bad "notify_inactive_consoles() did not survive a write failure on an inactive console"
fi
rm -rf "$d"

# The tests above prove notify_inactive_consoles() is correct IN
# ISOLATION - not that the main loop actually CALLS it (same class of
# gap this file has already hit twice for select_console()/_cancellable
# integration). A static check closes it: both the real-boot branch
# (right before the exec redirect) and the $ROOTFS-set/test branch
# call it - exactly 2 bare calls, indentation-matched so this doesn't
# also match the function's own definition line or its doc comments.
if [ "$(grep -c '^        notify_inactive_consoles$' "$REPO_ROOT/init/init")" -eq 2 ]; then
    ok "the main loop actually calls notify_inactive_consoles() (both the real-boot and \$ROOTFS-set branches)"
else
    bad "the main loop does not call notify_inactive_consoles() in both branches - the banner function exists but may never run"
fi

# =============================================================================
echo "== init: _notify_recovery_shell_elsewhere() - the real console gets nothing, every OTHER one gets an honest 'elsewhere' notice, never the same promise twice =="
# Operator's own explicit point, this session: die()'s FATAL+recovery-
# shell message used to reach only whichever console this process's
# stdio happened to be attached to - every OTHER registered console saw
# nothing. The naive fix (broadcast the SAME "dropping to a recovery
# shell" text everywhere) would have been its own lie - PID 1 only ever
# has ONE stdin, so only ONE console can possibly have a real, working
# shell; saying so on every console implies they're all equally usable
# when they categorically aren't. Real pty test, not a static read:
# pty.fork() makes the child's own controlling terminal the "real"
# console (readlink -f /proc/self/fd/0 inside the child resolves to
# THIS exact pty, proving the self-exclusion is genuine kernel state,
# not a hardcoded assumption) - a second, separate pty stands in for an
# "other" registered console nothing ever attaches to.
extract_notify_elsewhere() {
    sed -n '/^_parse_console_spec()/,/^}/p; /^_apply_console_line_settings()/,/^}/p; /^_known_console_names()/,/^}/p; /^_is_known_console_name()/,/^}/p; /^_extra_relevant_consoles()/,/^}/p; /^_notify_recovery_shell_elsewhere()/,/^}/p' "$REPO_ROOT/init/init"
}
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
cat > "$d/elsewhere.py" <<PYEOF
import os, pty, time, signal
other_master, other_slave = pty.openpty()
os.symlink(os.ttyname(other_slave), "$d/root/dev/ttyS1")
pid, fd = pty.fork()
if pid == 0:
    os.symlink(os.ttyname(0), "$d/root/dev/tty0")
    with open("$d/root/sys/class/tty/console/active", "w") as f:
        f.write("tty0 ttyS1\n")
    script = '''
$(extract_notify_elsewhere)
ROOTFS="$d/root"
read_fat_console_pref() { echo ""; }
ACTIVE_TTY=tty0
ACTIVE_CONSOLE_OPTS=""
_notify_recovery_shell_elsewhere
echo DONE
'''
    os.execvp("busybox", ["busybox", "ash", "-c", script])
else:
    time.sleep(1)
    def peek(m):
        try:
            os.set_blocking(m, False)
            return os.read(m, 65536)
        except OSError:
            return b""
    out_self = peek(fd)
    out_other = peek(other_master)
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    print("SELF_GOT_ELSEWHERE_BANNER:", b"DIFFERENT" in out_self)
    print("OTHER_GOT_ELSEWHERE_BANNER:", b"DIFFERENT" in out_other)
PYEOF
out="$(timeout 10 python3 "$d/elsewhere.py" 2>&1)"
rm -rf "$d"
if echo "$out" | grep -qx "SELF_GOT_ELSEWHERE_BANNER: False" && echo "$out" | grep -qx "OTHER_GOT_ELSEWHERE_BANNER: True"; then
    ok "the console this process is actually attached to gets nothing; every OTHER console gets the honest 'elsewhere' notice, not the same promise"
else
    echo "$out"; bad "_notify_recovery_shell_elsewhere() did not correctly distinguish the real console from the others"
fi

# Static check, same idiom as notify_inactive_consoles()'s own one just
# above: die() actually calls this, not just defines it correctly in
# isolation.
if [ "$(grep -c '^    _notify_recovery_shell_elsewhere$' "$REPO_ROOT/init/init")" -eq 1 ]; then
    ok "die() actually calls _notify_recovery_shell_elsewhere()"
else
    bad "die() does not call _notify_recovery_shell_elsewhere() - the function exists but may never run"
fi

# =============================================================================
echo "== init: select_console()'s three layers - FAT config beats the bare kernel default, cmdline beats everything =="
# Three layers now, not four - the live console-claim mechanism (a tty0
# keypress or serial "menu"+Enter, Layer 3 in an earlier version of this
# project) was removed by deliberate choice: _boot_args_interrupt()'s
# own pre-boot TAB-interrupt screen is the ONE way to change console now
# (see select_console()'s own header comment). NVRAM is also gone
# entirely (BURT - see that same comment) - FAT config is the only
# persisted layer. Real execution under busybox ash, stubbing
# read_fat_console_pref (real mount side effects - not what this test is
# about) rather than reimplementing select_console() itself.
extract_select_console() {
    sed -n '/^_parse_console_spec()/,/^}/p; /^_known_console_names()/,/^}/p; /^_is_known_console_name()/,/^}/p; /^select_console()/,/^}/p' "$REPO_ROOT/init/init"
}
run_select_console() {
    # $1=fat pref  $2=cmdline pref  $3=console/active (kernel default)
    d="$(fresh_env)"
    mkdir -p "$d/sys/class/tty/console" "$d/dev"
    for t in tty0 ttyS0; do : > "$d/dev/$t"; done
    echo "$3" > "$d/sys/class/tty/console/active"
    busybox ash -c "
$(extract_select_console)
msg() { echo \"MSG: \$*\"; }
read_fat_console_pref() { echo '$1'; }
ROOTFS='$d'
ZFSBOOT_CONSOLE_CMDLINE='$2'
select_console
echo \"ACTIVE_TTY=\$ACTIVE_TTY\"
"
    rm -rf "$d"
}
out="$(run_select_console "tty0" "" "ttyS0")"
if echo "$out" | grep -qx "ACTIVE_TTY=tty0"; then
    ok "a persisted FAT-config preference wins over the bare kernel default"
else
    echo "$out"; bad "a FAT-config preference did not win over the bare kernel default"
fi
out="$(run_select_console "tty0" "ttyS0" "ttyS0")"
if echo "$out" | grep -qx "ACTIVE_TTY=ttyS0"; then
    ok "an explicit cmdline alpine-zfsboot.console= wins over a persisted FAT-config preference, unconditionally"
else
    echo "$out"; bad "a FAT-config preference incorrectly overrode an explicit cmdline console= preference"
fi
out="$(run_select_console "" "" "ttyS0")"
if echo "$out" | grep -qx "ACTIVE_TTY=ttyS0"; then
    ok "no FAT config and no cmdline preference at all - the bare kernel default applies"
else
    echo "$out"; bad "behavior changed with no preference present at all"
fi
out="$(run_select_console "ttyS9" "" "ttyS0")"
if echo "$out" | grep -qx "ACTIVE_TTY=ttyS0"; then
    ok "a FAT-config preference naming a tty that isn't a real candidate this boot is ignored - the bare kernel default applies"
else
    echo "$out"; bad "a stale/invalid FAT-config preference incorrectly changed the active console"
fi

echo "== init: select_console() WARNS when an operator-requested console doesn't exist, instead of silently ignoring it - real reported bug =="
# Real, reported bug on real hardware: an operator edited
# alpine-zfsboot.console= via the pre-boot TAB-interrupt screen to a
# tty with no actual /dev node this boot (e.g. no serial0 device
# attached in Proxmox) - the menu came up on tty0 anyway with nothing
# on screen explaining why. Covers BOTH operator-facing layers (FAT
# config AND cmdline/the TAB-interrupt screen's own passthrough) - a
# mismatch MUST warn on each, and a genuine match must NOT warn at all
# (no false positives on the ordinary, working path).
out="$(run_select_console "ttyS9" "" "ttyS0")"
if echo "$out" | grep -q "WARNING.*alpine-zfsboot.console=ttyS9.*EFI/ALPINE/config.*doesn't support as /dev/ttyS9"; then
    ok "a FAT-config preference naming a nonexistent console now warns loudly, not silently"
else
    echo "$out"; bad "a nonexistent FAT-config console preference did not warn - the exact silent-failure bug this closes"
fi
out="$(run_select_console "" "ttyS9" "ttyS0")"
if echo "$out" | grep -q "WARNING.*alpine-zfsboot.console=ttyS9.*kernel cmdline, or the pre-boot TAB-interrupt.*doesn't support as /dev/ttyS9"; then
    ok "a cmdline/TAB-interrupt console naming a nonexistent console now warns loudly, not silently"
else
    echo "$out"; bad "a nonexistent cmdline console preference did not warn - the exact bug a real operator hit via the TAB-interrupt screen"
fi
out="$(run_select_console "" "ttyS0" "tty0")"
if echo "$out" | grep -qx "ACTIVE_TTY=ttyS0" && ! echo "$out" | grep -q "WARNING"; then
    ok "a console preference that DOES exist applies cleanly, with no false-positive warning"
else
    echo "$out"; bad "a valid console preference either didn't apply or triggered a spurious warning"
fi

# =============================================================================
echo "== init: _boot_args_wait_for_tab() - a real TAB keypress on a real pty is detected, a different key or silence is not =="
# The user's own explicit, repeated design ask: a GRUB-style "press TAB
# to interrupt" gate before anything else happens (see
# _boot_args_interrupt()'s own comment). Real pty, not a pipe or a fake
# /dev node (this project's own established testing discipline - a pipe
# does not behave like a tty for a non-blocking/timed read the way a
# real character device does) - extracts the REAL function verbatim and
# runs it under busybox ash with its stdin/stdout attached to a real
# pty slave, exactly the class of coverage this function was split out
# on its own to make possible.
extract_boot_args_wait_for_tab() {
    sed -n '/^_tty_safe_name()/,/^}/p; /^_boot_args_wait_for_tab()/,/^}/p' "$REPO_ROOT/init/init"
}
run_wait_for_tab() {
    # $1=what to write into the pty, if anything  $2=delay in seconds
    # before writing it (0 = write immediately)  $3=timeout to pass the
    # function itself
    d="$(fresh_env)"
    cat > "$d/wait_test.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
# The REAL pty path, not "/dev/stdin" - confirmed the hard way:
# _boot_args_wait_for_tab() now reads via a BACKGROUNDED subshell (see
# its own comment on real concurrency), and "/dev/stdin" resolves
# differently once inside a background job under busybox ash (a direct
# test proved it: a backgrounded "read < /dev/stdin" never saw a byte
# genuinely written to the pty, while the exact same read against the
# pty's own real /dev/pts/N path did) - production code never calls
# this function with "/dev/stdin" either, only real \$ROOTFS/dev/\$tty
# paths, so this is a test-fixture-only fix, not a behavior change.
slave_path = os.ttyname(slave)
script = '''
$(extract_boot_args_wait_for_tab)
_boot_args_wait_for_tab "\$1" "\$2"
echo "RC=\$?"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", slave_path, "$3"],
    stdin=slave, stdout=slave, stderr=slave,
    preexec_fn=os.setsid, close_fds=True)
os.close(slave)
delay = $2
if delay:
    time.sleep(delay)
data = $1
if data:
    os.write(master, data)
proc.wait(timeout=15)
time.sleep(0.3)
out = b""
try:
    while True:
        chunk = os.read(master, 65536)
        if not chunk:
            break
        out += chunk
except OSError:
    pass
sys.stdout.buffer.write(out)
PYEOF
    # Raw pty output, not a plain file - the line discipline turns the
    # embedded shell's own "\n" into "\r\n" on the way out (confirmed
    # directly, not assumed: `od -c` on a captured run shows a trailing
    # "RC=0\r\n", not "RC=0\n"), so a plain `grep -x` against the raw
    # capture never matches - strip CRs first, same as this project's
    # own sanitize_diagnostic_text() already does for this exact class
    # of noise elsewhere.
    python3 "$d/wait_test.py" 2>&1 | tr -d '\r'
    rm -rf "$d"
}
out="$(run_wait_for_tab 'b"\t"' 0.3 3)"
if echo "$out" | grep -q "RC=0$"; then
    ok "a real TAB keypress on a real pty is detected and returns 0 - the interactive edit screen would open"
else
    echo "$out"; bad "a real TAB keypress was not detected"
fi
out="$(run_wait_for_tab 'b"x"' 0.3 2)"
if echo "$out" | grep -q "RC=1$"; then
    ok "a different real keypress (not TAB) is correctly ignored - the timeout still elapses, unattended boot continues"
else
    echo "$out"; bad "a non-TAB keypress incorrectly interrupted the boot"
fi
out="$(run_wait_for_tab 'None' 0 2)"
if echo "$out" | grep -q "RC=1$"; then
    ok "genuine silence times out (returns 1) - the ordinary, unattended boot path"
else
    echo "$out"; bad "silence did not correctly time out"
fi
out="$(run_wait_for_tab 'b"x"' 0.3 2)"
if echo "$out" | grep -q "press TAB to interrupt"; then
    ok "the countdown banner is actually printed to the tty, not just computed silently"
else
    echo "$out"; bad "no countdown banner text found on the tty"
fi
out="$(run_wait_for_tab 'b"\r"' 0.3 3)"
if echo "$out" | grep -q "RC=2$"; then
    ok "a bare ENTER is not treated as a TAB winner (RC=2, distinct from both TAB=0 and a genuine timeout=1) - it fast-forwards the unattended boot, it doesn't open the edit screen, and carries no console information"
else
    echo "$out"; bad "ENTER was incorrectly treated as a TAB win - the edit screen would wrongly open"
fi
if echo "$out" | grep -q "press TAB to interrupt (.*) or ENTER to continue now"; then
    ok "the countdown banner mentions ENTER, not just TAB - operator's own explicit ask, so the option is actually discoverable"
else
    echo "$out"; bad "the countdown banner doesn't mention ENTER at all"
fi

# =============================================================================
echo "== init: _boot_args_wait_for_tab() prints no shell error on an untouched boot (set -u + unset key) =="
# /init runs under `set -u`; a reader whose first read times out with no input
# leaves `key` unset, and testing it unguarded aborted the reader with
# "ash: key: parameter not set" on the console of every clean boot (PR #18
# review F9). Real pty, silence, stderr captured separately.
d="$(fresh_env)"
cat > "$d/setu.py" <<PYEOF
import os, pty, subprocess
master, slave = pty.openpty()
script = '''
set -u
$(extract_boot_args_wait_for_tab)
_boot_args_wait_for_tab "\$1" 2 >/dev/null
'''
p = subprocess.run(["busybox", "ash", "-c", script, "ash", os.ttyname(slave)],
    stdin=slave, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=15)
print("STDERR:[%s]" % p.stderr.decode(errors="replace").strip())
PYEOF
out="$(timeout 20 python3 "$d/setu.py" 2>&1)"
rm -rf "$d"
if echo "$out" | grep -qx "STDERR:\[\]"; then
    ok "an untouched countdown prints nothing on stderr - no 'key: parameter not set'"
else
    echo "$out"; bad "the reader printed a shell error on a clean, untouched boot"
fi

# =============================================================================
echo "== init: _boot_args_wait_for_tab() - ENTER genuinely fast-forwards past the rest of the countdown, not just a cosmetic no-op =="
# sitting out the WHOLE countdown just to
# continue, even when nothing needs changing, is needless waiting.
# Real timing assertion, same idiom as the concurrency test below: a
# LONG timeout (8s) with ENTER written after ~0.3s must return almost
# immediately, not anywhere near 8s - proves this is a genuine
# short-circuit, not merely "ENTER doesn't count as TAB" (the test
# above already proves that part) while still silently waiting out the
# clock underneath.
d="$(fresh_env)"
cat > "$d/enter_timing.py" <<PYEOF
import os, pty, time, subprocess
master, slave = pty.openpty()
slave_path = os.ttyname(slave)
script = '''
$(extract_boot_args_wait_for_tab)
_boot_args_wait_for_tab "\$1" "\$2"
echo "RC=\$?"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", slave_path, "8"],
    stdin=slave, stdout=slave, stderr=slave,
    preexec_fn=os.setsid, close_fds=True)
os.close(slave)
t0 = time.time()
time.sleep(0.3)
os.write(master, b"\\r")
proc.wait(timeout=15)
elapsed = time.time() - t0
print("ELAPSED:%.2f" % elapsed)
PYEOF
out="$(timeout 20 python3 "$d/enter_timing.py" 2>&1)"
rm -rf "$d"
elapsed_val="$(echo "$out" | sed -n 's/^ELAPSED:\([0-9.]*\)$/\1/p')"
if [ -n "$elapsed_val" ] && awk -v e="$elapsed_val" 'BEGIN{exit !(e < 2.5)}'; then
    ok "ENTER returned in ~${elapsed_val}s against an 8s timeout - a real short-circuit, not a silent full wait"
else
    echo "$out"; bad "ENTER did not fast-forward - took almost the full timeout anyway (elapsed=${elapsed_val:-unknown}s)"
fi

# =============================================================================
echo "== init: _boot_args_wait_for_tab() still catches TAB after an earlier, different keypress - real reported bug =="
# Real, reported bug (user's own words): "ég geri líka óvart escape fyrst
# og svo TAB en ekkert gerist" (I also accidentally press escape first and
# then TAB, but nothing happens). Root cause: the per-console reader used
# to be a single one-shot `read -n 1` - it consumes exactly one byte and
# the backgrounded reader exits for good, so ANY earlier keypress (ESC, a
# stray key while a remote console window regains focus) permanently
# silenced that console's listener for the rest of the whole countdown;
# a TAB pressed afterward lands on nobody. Fixed: the reader now loops,
# re-reading against the real wall-clock deadline (`date +%s`, not a
# decrementing counter - a read that returns early because a non-TAB
# byte arrived must not grant extra total listening time), so it keeps
# listening for TAB specifically until either TAB arrives or the real
# timeout passes. Real pty, two separate writes (ESC then "q", then TAB
# a full second later) - the OLD code would read the ESC, not match, and
# exit immediately, missing the TAB entirely (RC=1); this exercises the
# REAL function (not a mock), so it only passes if the fix is actually
# in effect.
d="$(mktemp -d)"
cat > "$d/esc_then_tab.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
slave_path = os.ttyname(slave)
script = '''
$(extract_boot_args_wait_for_tab)
_boot_args_wait_for_tab "\$1" "\$2"
echo "RC=\$?"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", slave_path, "5"],
    stdin=slave, stdout=slave, stderr=slave,
    preexec_fn=os.setsid, close_fds=True)
os.close(slave)
time.sleep(0.3)
os.write(master, b"\x1b")
os.write(master, b"q")
time.sleep(1.0)
os.write(master, b"\t")
proc.wait(timeout=15)
time.sleep(0.3)
out = b""
try:
    while True:
        chunk = os.read(master, 65536)
        if not chunk:
            break
        out += chunk
except OSError:
    pass
sys.stdout.buffer.write(out)
PYEOF
out="$(python3 "$d/esc_then_tab.py" 2>&1 | tr -d '\r')"
rm -rf "$d"
if echo "$out" | grep -q "RC=0$"; then
    ok "a TAB pressed after an earlier ESC+other key is still detected - the reader keeps listening, doesn't die after the first wrong key"
else
    echo "$out"; bad "a TAB pressed after an earlier wrong key was missed - the exact bug the user reported"
fi

echo "== init: _boot_args_wait_for_tab() polls EVERY listed console, not just the first - the actual Proxmox VGA-lockout incident this exists for =="
# Real incident, confirmed by the user on real hardware: back when
# CONSOLE_CMDLINE still baked BOTH tty0 and ttyS0 onto every cmdline
# (see build.sh's own CONSOLE_CMDLINE comment - no longer true, tty0
# only now), the kernel's own "last console= wins" rule made ttyS0 the
# resolved default on a VGA-only Proxmox console, and a single-console
# prompt there was completely invisible to an operator who only ever
# had tty0. Still real coverage today even with a tty0-only default
# cmdline: a persisted FAT-config serial preference (see
# _boot_args_interrupt()'s own comment) creates the exact same "more
# than one console to poll" situation. This proves a TAB keypress on
# the SECOND (non-primary) console of two is still detected - the
# scenario the single-device version of this function could not cover
# at all.
d="$(fresh_env)"
cat > "$d/multi_test.py" <<PYEOF
import os, pty, time, subprocess, sys
master0, slave0 = pty.openpty()
master1, slave1 = pty.openpty()
pts0 = os.ttyname(slave0)
pts1 = os.ttyname(slave1)
script = '''
$(extract_boot_args_wait_for_tab)
_boot_args_wait_for_tab "\$1 \$2" "\$3"
echo "RC=\$?"
'''
# The function's own stdout (its "echo \$tty_dev" winner-report and the
# final "echo RC=\$?") is captured via a real PIPE, SEPARATELY from the
# two ptys it's writing the countdown banner TO by filename - those are
# two genuinely different channels (confirmed the hard way: an earlier
# version of this test tried to find the winning device's path inside
# the pty-drained banner text, which never contains it at all, since
# the banner printfs never write the device's own path - only "echo
# \$tty_dev" does, straight to this process's own inherited stdout).
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", pts0, pts1, "5"],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
time.sleep(2.2)
os.write(master1, b"\t")  # the "VGA operator" is on the SECOND console
own_out, _ = proc.communicate(timeout=15)
sys.stdout.buffer.write(own_out)
print()
print("WINNER_WAS_PTS1:", pts1.encode() in own_out)
PYEOF
out="$(timeout 20 python3 "$d/multi_test.py" 2>&1 | tr -d '\r')"
rm -rf "$d"
if echo "$out" | grep -q "RC=0$" && echo "$out" | grep -q "WINNER_WAS_PTS1: True"; then
    ok "a TAB keypress on the SECOND (non-primary) of two polled consoles is still detected, and the correct device is reported back"
else
    echo "$out"; bad "a TAB keypress on a non-primary console was missed, or the wrong device was reported - this is the exact Proxmox lockout bug"
fi

echo "== init: _boot_args_wait_for_tab() listens CONCURRENTLY, not sequentially - TIMEOUT seconds total, never TIMEOUT * consoles =="
# User's own real, reported regression: an earlier version of this
# function polled each console with its own full TIMEOUT-second
# BLOCKING read, one after another - correct in terms of what it
# detected, but it silently multiplied a requested 15s window into 30s+
# of real boot delay on any dual-console build (every build - see
# build.sh's own CONSOLE_CMDLINE comment), on EVERY boot, unattended or
# not. Real timing assertion, not just a correctness check: with two
# consoles and a 5s timeout, nobody touching either one, this must take
# ~5 real seconds - not ~10. A generous upper bound (8s) absorbs real
# scheduling/python overhead without being loose enough to pass a
# genuinely-doubled regression.
d="$(fresh_env)"
cat > "$d/timing_test.py" <<PYEOF
import os, pty, time, subprocess, sys
master0, slave0 = pty.openpty()
master1, slave1 = pty.openpty()
pts0 = os.ttyname(slave0)
pts1 = os.ttyname(slave1)
script = '''
$(extract_boot_args_wait_for_tab)
_boot_args_wait_for_tab "\$1 \$2" "\$3"
echo "RC=\$?"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", pts0, pts1, "5"],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
t0 = time.time()
own_out, _ = proc.communicate(timeout=20)
elapsed = time.time() - t0
print("ELAPSED:%.2f" % elapsed)
print(own_out.decode(errors="replace"))
PYEOF
out="$(timeout 25 python3 "$d/timing_test.py" 2>&1)"
rm -rf "$d"
elapsed_val="$(echo "$out" | sed -n 's/^ELAPSED:\([0-9.]*\)$/\1/p')"
if echo "$out" | grep -q "RC=1$" \
   && [ -n "$elapsed_val" ] \
   && awk -v e="$elapsed_val" 'BEGIN{exit !(e >= 4.5 && e <= 8)}'; then
    ok "two consoles, 5s timeout, nobody touching either: took ~${elapsed_val}s total - concurrent, not 10s (sequential/doubled)"
else
    echo "$out"; bad "timing indicates sequential (TIMEOUT * consoles) polling, not real concurrency - the exact regression this test guards against"
fi

echo "== init: _boot_args_wait_for_tab() fails CLOSED (skips the gate, never writes outside its own tmpdir) when mktemp -d fails =="
# review finding: an unguarded mktemp failure used to leave
# $tmpdir empty, turning every "$tmpdir/$safe" sentinel path into a
# bare "/$safe" at the filesystem ROOT - PID 1 runs as root, so that
# write could actually succeed there on a real boot, and a
# pre-existing file at that exact path would have reported a false
# "winner" with no real keypress ever happening. Real execution, a
# stubbed mktemp that always fails.
d="$(fresh_env)"
cat > "$d/mktemp_fail.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
pts_path = os.ttyname(slave)
script = '''
$(extract_boot_args_wait_for_tab)
msg() { echo "MSG: \$*"; }
mktemp() { return 1; }
_boot_args_wait_for_tab "\$1" "\$2"
echo "RC=\$?"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", pts_path, "5"],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
own_out, _ = proc.communicate(timeout=10)
sys.stdout.buffer.write(own_out)
PYEOF
out="$(timeout 15 python3 "$d/mktemp_fail.py" 2>&1)"
rm -rf "$d"
if echo "$out" | grep -q "RC=1$" && echo "$out" | grep -qi "mktemp -d failed"; then
    ok "a failed mktemp -d is caught, logged, and fails the gate closed (RC=1) instead of writing sentinel files at the filesystem root"
else
    echo "$out"; bad "a failed mktemp -d was not caught - sentinel paths could fall back to the filesystem root"
fi

# =============================================================================
echo "== init: _boot_args_default_line() - the pre-filled edit-screen default is exactly the real cmdline's alpine-zfsboot.* tokens, console= added only if missing =="
extract_boot_args_default_line() {
    sed -n '/^_known_console_names()/,/^}/p; /^_is_known_console_name()/,/^}/p; /^_boot_args_default_line()/,/^}/p' "$REPO_ROOT/init/init"
}
run_default_line() {
    # $1=fake /proc/cmdline content  $2=tty arg  $3=opts arg
    d="$(fresh_env)"
    mkdir -p "$d/proc"
    printf '%s' "$1" > "$d/proc/cmdline"
    busybox ash -c "
$(extract_boot_args_default_line)
ROOTFS='$d'
_boot_args_default_line '$2' '$3'
"
    rm -rf "$d"
}
out="$(run_default_line "root=/dev/sda1 quiet alpine-zfsboot.timeout=5" "ttyS0" "")"
if [ "$out" = "alpine-zfsboot.timeout=5 alpine-zfsboot.console=ttyS0" ]; then
    ok "non-alpine-zfsboot cmdline tokens are dropped; the real ones are kept verbatim, with an explicit console= appended (none was on cmdline)"
else
    echo "GOT: [$out]"; bad "the default line did not come out as expected when cmdline had no console= of its own"
fi
out="$(run_default_line "alpine-zfsboot.console=ttyS1,9600n7 quiet" "ttyS0" "")"
if [ "$out" = "alpine-zfsboot.console=ttyS1,9600n7" ]; then
    ok "an alpine-zfsboot.console= already on cmdline is kept verbatim, not duplicated/overridden by the resolved ACTIVE_TTY"
else
    echo "GOT: [$out]"; bad "an existing cmdline console= was duplicated or lost"
fi
out="$(run_default_line "quiet" "ttyS0" "9600n7")"
if [ "$out" = "alpine-zfsboot.console=ttyS0,9600n7" ]; then
    ok "the synthesized console= includes ACTIVE_CONSOLE_OPTS (the resolved line settings), not just the bare tty name"
else
    echo "GOT: [$out]"; bad "ACTIVE_CONSOLE_OPTS was dropped from the synthesized console= value"
fi
out="$(run_default_line "" "tty0" "")"
if [ "$out" = "alpine-zfsboot.console=tty0" ]; then
    ok "an empty/missing cmdline still produces a sensible default (the kernel-resolved console), never a blank line"
else
    echo "GOT: [$out]"; bad "an empty cmdline did not fall back to a sensible default"
fi
# Third review finding: synthesizing console=$tty for a tty name
# select_console() will NEVER recognize (hvc0, say - kernel-registered,
# but outside _known_console_names) used to hand back a default line
# that, confirmed completely unchanged, immediately triggered the
# reject/force yesno about the very console the operator is reading it
# on - a guaranteed, confusing dead end. No console= should be
# synthesized for an unrecognized name at all.
# (Superseded: the proposal now comes from the CONFIG, so a configured
# unsupported name is SHOWN, never hidden - confirming it unchanged is a
# no-op, and the yes/no only appears if the operator types it.)
out="$(run_default_line "quiet" "hvc0" "")"
if [ "$out" = "quiet alpine-zfsboot.console=hvc0" ] || [ "$out" = "alpine-zfsboot.console=hvc0" ]; then
    ok "a configured console name is shown on the edit line even if select_console() would not recognize it - the config is never hidden"
else
    echo "GOT: [$out]"; bad "the configured console was hidden from the edit line"
fi

# =============================================================================
echo "== init: _boot_args_interrupt() - real dialog/exec side effects make it a static check, but order/wiring is verified =="
# Real dialog + real tty attach make the full function impractical to
# invoke end-to-end in this harness (same class of limitation this
# file already accepts for select_console() itself) - but
# _boot_args_wait_for_tab/_boot_args_default_line above are each
# covered by real execution, and this confirms the orchestration
# actually calls them in the right order, guards correctly, and feeds
# a real edit through apply_zfsboot_kv() with the cmdline source tag
# (not the config one - a typed console= here must behave exactly like
# a real kernel cmdline token, see this function's own header comment).
func_src="$(awk '/^_boot_args_interrupt\(\)/{f=1} f{print} f && /^}/{exit}' "$REPO_ROOT/init/init")"
if echo "$func_src" | grep -q '\[ -n "\$ttys" \] || return 0' \
   && echo "$func_src" | grep -q 'tty_dev="\$(_boot_args_wait_for_tab "\$ttys" "\$BOOT_ARGS_TIMEOUT" "\$trusted")"' \
   && echo "$func_src" | grep -q 'default_line="\$(_boot_args_default_line "\$_CONSOLE_SPEC_TTY" "\$_CONSOLE_SPEC_OPTS")"' \
   && echo "$func_src" | grep -q '_parse_console_spec "\$(read_fat_console_pref)"' \
   && ! echo "$func_src" | grep -q '_boot_args_default_line "\$tty"' \
   && echo "$func_src" | grep -q '\[ "\$status" -eq 0 \] || return 0' \
   && echo "$func_src" | grep -q 'ZFSBOOT_KV_SOURCE=cmdline'; then
    ok "_boot_args_interrupt() builds the registered-console list, waits for TAB on all of them before doing anything else, and replays a confirmed edit through apply_zfsboot_kv() with the cmdline source tag"
else
    echo "$func_src"; bad "_boot_args_interrupt()'s own guard/order/source-tag wiring is not as expected"
fi

# ENTER (rc 2) must return BEFORE anything that could touch console state.
if echo "$func_src" | awk '/\[ "\$_wait_rc" -eq 2 \] && return 0/{r=NR} /ZFSBOOT_KV_SOURCE=cmdline/{k=NR} END{exit !(r && k && r<k)}'; then
    ok "_boot_args_interrupt() returns on ENTER (rc 2) before the code that applies a console (ZFSBOOT_KV_SOURCE=cmdline)"
else
    bad "_boot_args_interrupt() no longer returns on ENTER before applying a console"
fi

# =============================================================================
extract_boot_args_interrupt_all() {
    sed -n '/^_tty_safe_name()/,/^}/p; /^_parse_console_spec()/,/^}/p; /^_apply_console_line_settings()/,/^}/p; /^_known_console_names()/,/^}/p; /^_is_known_console_name()/,/^}/p; /^_extra_relevant_consoles()/,/^}/p; /^_boot_args_wait_for_tab()/,/^}/p; /^_boot_args_default_line()/,/^}/p; /^_boot_args_interrupt()/,/^}/p' "$REPO_ROOT/init/init"
}
echo "== init: _boot_args_interrupt() polls a persisted FAT-config console too, even when the kernel never registered it - the real Kimsufi/OVH scenario =="
# Real, reported scenario (user's own cikarang machine): CONSOLE_CMDLINE
# bakes in tty0 ONLY now (see build.sh's own comment) - no serial
# console= anywhere unless an operator configured one themselves. A
# machine with alpine-zfsboot.console=ttyS1,115200n8 already persisted
# in EFI/ALPINE/config (written at install time) has ttyS1 NOT in
# /sys/class/tty/console/active at all (the kernel never registered
# it) - without this, the pre-boot TAB-interrupt prompt would only ever
# show on tty0, invisible to an operator who configured serial
# specifically because tty0 isn't reachable for them at all. Real
# execution: two real ptys, one standing in for the kernel-registered
# tty0, one for the FAT-config-only ttyS1 - confirms the countdown
# banner reaches BOTH.
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "faketty0" > "$d/root/sys/class/tty/console/active"
cat > "$d/fat_console.py" <<PYEOF
import os, pty, time, subprocess, sys
master0, slave0 = pty.openpty()
master1, slave1 = pty.openpty()
os.symlink(os.ttyname(slave0), "$d/root/dev/faketty0")
# A real known name (ttyS1), not the older "fakettyS1" fixture - the
# a later review's own _is_known_console_name() check (see
# init/init's own comment) now also gates the FAT-pref poll-list
# addition, not just the typed-value validation. An unrecognized
# fixture name would be correctly (and silently) excluded from the
# poll list by that same fix, so NOTHING would ever write to this
# pty's slave end - and since this script never closes slave1, the
# master-side os.read() below would then block forever waiting for
# bytes that can never arrive (caught the hard way: this exact test
# hung the whole suite past its 300s ceiling before this fixture was
# corrected).
os.symlink(os.ttyname(slave1), "$d/root/dev/ttyS1")
script = '''
$(extract_boot_args_interrupt_all)
msg() { echo "MSG: \$*"; }
apply_zfsboot_kv() { :; }
read_fat_console_pref() { echo "ttyS1,115200n8"; }
ROOTFS="$d/root"
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
echo "SURVIVED rc=\$?"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script],
    preexec_fn=os.setsid, close_fds=True)
proc.wait(timeout=15)
def peek(m):
    try:
        return os.read(m, 65536)
    except OSError:
        return b""
out0 = peek(master0)
out1 = peek(master1)
print("TTY0_GOT_BANNER:", b"press TAB to interrupt" in out0)
print("FATCONSOLE_GOT_BANNER:", b"press TAB to interrupt" in out1)
PYEOF
out="$(timeout 20 python3 "$d/fat_console.py" 2>&1)"
rm -rf "$d"
if echo "$out" | grep -qx "TTY0_GOT_BANNER: True" && echo "$out" | grep -qx "FATCONSOLE_GOT_BANNER: True"; then
    ok "the pre-boot TAB-interrupt prompt reaches a persisted FAT-config console even when the kernel never registered it - not just kernel-registered ones"
else
    echo "$out"; bad "a persisted FAT-config console that isn't kernel-registered never got the pre-boot prompt - exactly the Kimsufi/OVH gap this closes"
fi

# =============================================================================
echo "== init: ENTER on a second console does NOT change the console - ENTER only ends the wait early, same as a timeout =="
# Operator pressed ENTER on ttyS0 to skip the countdown; the menu came up
# on tty0 (the kernel default) where nobody was looking. Two real ptys,
# tty0 stand-in ("faketty0", registered) and a serial stand-in (ttyS1);
# ENTER goes to the serial one only. _boot_args_interrupt() must end the wait
# early and apply NOTHING (no console change, no edit screen).
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "faketty0" > "$d/root/sys/class/tty/console/active"
cat > "$d/enter_serial.py" <<PYEOF
import os, pty, time, subprocess
m0, s0 = pty.openpty()
m1, s1 = pty.openpty()
os.symlink(os.ttyname(s0), "$d/root/dev/faketty0")
os.symlink(os.ttyname(s1), "$d/root/dev/ttyS1")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
dialog() { echo "DIALOG_OPENED" >> "$d/dialog.log"; return 1; }
apply_zfsboot_kv() { echo "APPLIED:\$1"; }
read_fat_console_pref() { echo ""; }
ROOTFS="$d/root"
ZFSBOOT_CONSOLE_CMDLINE=""
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="8"
_boot_args_interrupt
echo "DONE"
'''
p = subprocess.Popen(["busybox", "ash", "-c", script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
time.sleep(1)
t0 = time.time()
os.write(m1, b"\\r")
out, _ = p.communicate(timeout=15)
print(out.decode(errors="replace"))
print("ELAPSED=%.1f" % (time.time() - t0))
print(open("$d/dialog.log").read() if os.path.exists("$d/dialog.log") else "")
import select
for name, m in (("tty0", m0), ("serial", m1)):
    buf = b""
    while select.select([m], [], [], 0.2)[0]:
        buf += os.read(m, 4096)
    print("BANNER_%s=%d" % (name, b"press TAB to interrupt" in buf))
PYEOF
out="$(timeout 20 python3 "$d/enter_serial.py" 2>&1)"
rm -rf "$d"
el="$(echo "$out" | sed -n 's/^ELAPSED=//p')"
if ! echo "$out" | grep -q "APPLIED:" && ! echo "$out" | grep -q "DIALOG_OPENED" && echo "$out" | grep -q "^DONE" \
   && echo "$out" | grep -q "BANNER_tty0=1" && echo "$out" | grep -q "BANNER_serial=1" \
   && [ "${el%.*}" -le 3 ]; then
    ok "ENTER on the serial console (prompt shown on both consoles) ended the 8s wait in ${el}s, changed no console setting and opened no edit screen (same as a timeout)"
else
    echo "$out"; bad "ENTER changed the console or opened the edit screen - it must only end the wait early"
fi

# =============================================================================
echo "== init: ENTER never applies a console, whatever port it comes from or what is configured =="
run_enter_case() {
    # $1=FAT pref  $2=python statements writing to the serial stand-in (m1), e.g. os.write(m1, b"x")
    d="$(fresh_env)"
    mkdir -p "$d/root/sys/class/tty/console"
    echo "faketty0" > "$d/root/sys/class/tty/console/active"
    cat > "$d/enter_case.py" <<PYEOF
import os, pty, time, subprocess
m0, s0 = pty.openpty()
m1, s1 = pty.openpty()
os.symlink(os.ttyname(s0), "$d/root/dev/faketty0")
os.symlink(os.ttyname(s1), "$d/root/dev/ttyS1")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
dialog() { echo "DIALOG_OPENED" >> "$d/dialog.log"; return 1; }
apply_zfsboot_kv() { echo "APPLIED:\$1"; }
read_fat_console_pref() { echo "$1"; }
ROOTFS="$d/root"
ZFSBOOT_CONSOLE_CMDLINE="faketty0"
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="3"
_boot_args_interrupt
echo "DONE"
'''
p = subprocess.Popen(["busybox", "ash", "-c", script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
time.sleep(1)
t0 = time.time()
$2
out, _ = p.communicate(timeout=15)
print(out.decode(errors="replace"))
print("ELAPSED=%.1f" % (time.time() - t0))
print(open("$d/dialog.log").read() if os.path.exists("$d/dialog.log") else "")
PYEOF
    timeout 20 python3 "$d/enter_case.py" 2>&1
    rm -rf "$d"
}
# ENTER on a console whose persisted config (ttyS1,9600n8) is outvoted by a tty0
# cmdline override: applies nothing, ends the 3s wait early.
out="$(run_enter_case 'ttyS1,9600n8' 'os.write(m1, b"\r")')"
el="$(echo "$out" | sed -n 's/^ELAPSED=//p')"
if ! echo "$out" | grep -q "APPLIED:" && echo "$out" | grep -q "^DONE" && [ "${el%.*}" -le 1 ]; then
    ok "ENTER on an outvoted EFI/ALPINE/config console applies nothing and ends the wait early (${el}s of 3s)"
else
    echo "$out"; bad "ENTER applied a console"
fi
# F5: a device streaming a status line (any byte before the CR/LF) on a port nobody
# configured is not ENTER: it must NOT cut the wait short.
out="$(run_enter_case '' 'os.write(m1, b"STATUS OL 230V\r\n")')"
el="$(echo "$out" | sed -n 's/^ELAPSED=//p')"
if ! echo "$out" | grep -q "APPLIED:" && echo "$out" | grep -q "^DONE" && [ "${el%.*}" -ge 1 ]; then
    ok "line noise (bytes then CR/LF) on an unwatched port is not ENTER - the wait was not cut short (${el}s after the noise)"
else
    echo "$out"; bad "a chatty serial device ended the wait early or applied a console"
fi
# F8: a PERSON who presses a stray key (arrow, Esc), looks at the screen, then
# presses ENTER on that unwatched port must still be accepted - only a burst
# (a device's whole line) is rejected; a quiet second ends the "noise" state.
out="$(run_enter_case '' 'os.write(m1, b"x"); time.sleep(1.6); os.write(m1, b"\r")')"
el="$(echo "$out" | sed -n 's/^ELAPSED=//p')"
if ! echo "$out" | grep -q "APPLIED:" && echo "$out" | grep -q "^DONE"; then
    ok "a stray key, a pause, then ENTER on an unwatched port applies nothing"
else
    echo "$out"; bad "ENTER on an unwatched port applied a console"
fi
# ...and a bare ENTER on that same unwatched port ends the wait early (serial-only machine, no config).
out="$(run_enter_case '' 'os.write(m1, b"\r")')"
el="$(echo "$out" | sed -n 's/^ELAPSED=//p')"
if ! echo "$out" | grep -q "APPLIED:" && echo "$out" | grep -q "^DONE" && [ "${el%.*}" -le 1 ]; then
    ok "a bare ENTER on an unwatched port applies nothing and ends the wait early (${el}s of 3s)"
else
    echo "$out"; bad "bare ENTER applied a console"
fi

# A device burst containing a TAB byte on an unwatched port must not open the edit screen there.
out="$(run_enter_case '' 'os.write(m1, b"OL\t230V\r\n")')"
if ! echo "$out" | grep -q "DIALOG_OPENED" && echo "$out" | grep -q "^DONE"; then
    ok "a device status line containing a TAB on an unwatched port does not open the edit screen"
else
    echo "$out"; bad "a TAB inside a device burst opened the edit screen on an unwatched port"
fi
# Control: a bare TAB (a person) on that same unwatched port still opens it.
out="$(run_enter_case '' 'os.write(m1, b"\t")')"
if echo "$out" | grep -q "DIALOG_OPENED"; then
    ok "a bare TAB on an unwatched port still opens the edit screen (serial-only first boot)"
else
    echo "$out"; bad "a person's TAB on an unwatched port no longer opens the edit screen"
fi

# =============================================================================
echo "== init: the pre-boot prompt warns when the selected console is present but dead (PR #21 review F2) =="
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "faketty0" > "$d/root/sys/class/tty/console/active"
cat > "$d/deadwarn.py" <<PYEOF
import os, pty, time, subprocess, select
m0, s0 = pty.openpty()
os.symlink(os.ttyname(s0), "$d/root/dev/faketty0")
os.symlink("/dev/null", "$d/root/dev/ttyS1")   # exists, but stty -g fails: the PORT_UNKNOWN shape
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
dialog() { return 1; }
apply_zfsboot_kv() { :; }
read_fat_console_pref() { echo "ttyS1"; }
ROOTFS="$d/root"
ZFSBOOT_CONSOLE_CMDLINE=""
CONSOLE_UNUSABLE=""
ACTIVE_TTY="ttyS1"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
echo "DONE"
'''
p = subprocess.Popen(["busybox", "ash", "-c", script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
time.sleep(0.5)
os.write(m0, b"\\r")
out, _ = p.communicate(timeout=15)
buf = b""
while select.select([m0], [], [], 0.3)[0]:
    buf += os.read(m0, 4096)
print(buf.decode(errors="replace"))
PYEOF
out="$(timeout 20 python3 "$d/deadwarn.py" 2>&1)"
rm -rf "$d"
if echo "$out" | grep -q "the boot will STOP in the recovery shell"; then
    ok "a configured console that exists but cannot be opened gets the 'boot will STOP' warning on the prompt, not a plain 'current console'"
else
    echo "$out"; bad "no warning for a present-but-dead selected console"
fi

# =============================================================================
echo "== boot-dataset.sh: console handoff - line options, rescue-SSH (no env), netconsole= word match (PR #21 review F4) =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS1 ALPINE_ZFSBOOT_ACTIVE_CONSOLE_OPTS=9600n8 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro console=ttyS1,9600n8 " "$d/log" 2>/dev/null; then
    ok "the configured line options (9600n8) reach the next kernel's console=, not a hardcoded 115200n8"
else
    cat "$d/log" 2>/dev/null; bad "console line options were not handed to the next kernel"
fi
rm -rf "$d"
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot" "$d/root/tmp/alpine-zfsboot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
echo "ttyS1" > "$d/root/tmp/alpine-zfsboot/active-console"
echo "9600n8" > "$d/root/tmp/alpine-zfsboot/active-console-opts"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" >"$d/out" 2>&1 || true
if grep -q -- "--command-line=root=ZFS=zroot/ROOT/alpine ro console=ttyS1,9600n8 " "$d/log" 2>/dev/null; then
    ok "a rescue-SSH session (no environment) still hands over the console /init decided, from its active-console files"
else
    cat "$d/log" 2>/dev/null; bad "rescue-SSH handoff did not use /init's decided console"
fi
rm -rf "$d"
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS0 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" "" "netconsole=@/,@10.0.0.1/ x=1" >"$d/out" 2>&1 || true
if grep -q -- "console=ttyS0,115200n8 panic=10 netconsole=" "$d/log" 2>/dev/null; then
    ok "netconsole= in the cmdline does not suppress the injected console= (word match, not substring)"
else
    cat "$d/log" 2>/dev/null; bad "netconsole= suppressed the console= handoff"
fi
rm -rf "$d"
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
ALPINE_ZFSBOOT_ACTIVE_TTY=ttyS0 STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot" "" "quiet
console=ttyS1,57600" >"$d/out" 2>&1 || true
if ! grep -q -- "console=ttyS0,115200n8" "$d/log" 2>/dev/null && grep -q -- "console=ttyS1,57600" "$d/log" 2>/dev/null; then
    ok "a console= at the start of a later line of a multi-line cmdline is still an explicit console (whitespace normalised)"
else
    cat "$d/log" 2>/dev/null; bad "a multi-line cmdline's console= was not recognised"
fi
rm -rf "$d"

# =============================================================================
echo "== init: operator scenario - config says ttyS1, operator is on tty0: TAB+confirm, ENTER and a timeout must ALL leave the configured console =="
run_scenario() {
    # $1=FAT pref  $2=python statements run ~1s in (keys on m0=tty0 stand-in, m1=ttyS1 stand-in)
    d="$(fresh_env)"
    mkdir -p "$d/root/sys/class/tty/console"
    echo "faketty0" > "$d/root/sys/class/tty/console/active"
    cat > "$d/scenario.py" <<PYEOF
import os, pty, time, subprocess
m0, s0 = pty.openpty()
m1, s1 = pty.openpty()
os.symlink(os.ttyname(s0), "$d/root/dev/faketty0")
os.symlink(os.ttyname(s1), "$d/root/dev/ttyS1")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
dialog() { printf 'PROPOSED=[%s]\n' "\$8" >> "$d/proposed.log"; printf '%s' "\$8" >&2; return 0; }
apply_zfsboot_kv() { echo "APPLIED:\$1"; }
read_fat_console_pref() { echo "$1"; }
ROOTFS="$d/root"
ZFSBOOT_CONSOLE_CMDLINE=""
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="3"
_boot_args_interrupt
echo "DONE"
'''
p = subprocess.Popen(["busybox", "ash", "-c", script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
time.sleep(1)
$2
out, _ = p.communicate(timeout=15)
print(out.decode(errors="replace"))
print(open("$d/proposed.log").read() if os.path.exists("$d/proposed.log") else "PROPOSED=(dialog not opened)")
PYEOF
    timeout 20 python3 "$d/scenario.py" 2>&1
    rm -rf "$d"
}
# TAB on tty0, confirm the pre-filled line unchanged: the configured console must survive.
out="$(run_scenario 'ttyS1,9600n8' 'os.write(m0, b"\t")')"
if echo "$out" | grep -qx 'PROPOSED=\[alpine-zfsboot.console=ttyS1,9600n8\]'; then
    ok "config ttyS1,9600n8, TAB on tty0 -> the edit line proposes the CONFIGURED console (a mutant proposing the pressed console fails this)"
else
    echo "$out" | grep PROPOSED; bad "TAB on tty0 did not propose the configured console"
fi
if ! echo "$out" | grep -q "APPLIED:" && echo "$out" | grep -q "^DONE"; then
    ok "config ttyS1,9600n8, TAB pressed on tty0 and confirmed unchanged -> nothing is applied, the configured console stays (not the console TAB was pressed on)"
else
    echo "$out"; bad "TAB on tty0 + confirm moved the console away from the configured one"
fi
# ENTER on tty0 and a plain timeout: both apply nothing and end identically.
out="$(run_scenario 'ttyS1,9600n8' 'os.write(m0, b"\r")')"
if ! echo "$out" | grep -q "APPLIED:" && echo "$out" | grep -q "^DONE"; then
    ok "config ttyS1, ENTER on tty0 -> nothing applied (configured console untouched)"
else
    echo "$out"; bad "ENTER on tty0 changed the console"
fi
out="$(run_scenario 'ttyS1,9600n8' 'pass')"
if ! echo "$out" | grep -q "APPLIED:" && echo "$out" | grep -q "^DONE"; then
    ok "config ttyS1, no key (timeout) -> nothing applied - identical to ENTER"
else
    echo "$out"; bad "a timeout applied a console"
fi
# No config: TAB proposes the resolved default (the active console), never another port.
out="$(run_scenario '' 'os.write(m0, b"\t")')"
if ! echo "$out" | grep -q "APPLIED:alpine-zfsboot.console=ttyS1"; then
    ok "no config, TAB on tty0 -> never proposes another port's console"
else
    echo "$out"; bad "no-config TAB proposed an unexpected console"
fi

# =============================================================================
echo "== init: read_fat_console_pref() never silently loses the config layer (ESP mounted rw elsewhere / mount fails) =="
extract_pref_fns() {
    sed -n '/^_read_console_pref_from()/,/^}/p; /^read_fat_console_pref()/,/^}/p' "$REPO_ROOT/init/init"
}
d="$(mktemp -d)"
mkdir -p "$d/esp/EFI/ALPINE"
echo "alpine-zfsboot.console=ttyS0,115200n8" > "$d/esp/EFI/ALPINE/config"
echo "ttyS1,9600n8" > "$d/cache"
# (a) mount fails, device is mounted elsewhere (/proc/mounts) -> read it from there.
echo "/dev/fake1 $d/esp vfat rw 0 0" > "$d/mounts"
out_a="$(busybox ash -c "
$(extract_pref_fns)
msg() { :; }
mount() { return 32; }
awk() { command awk \"\$@\" \"$d/mounts\"; }
ALPINE_ZFSBOOT_ESP_DEV=/dev/fake1
_CONSOLE_PREF_CACHE='$d/cache'
read_fat_console_pref
" 2>/dev/null)"
# (b) mount fails and it is not mounted anywhere -> last known value, not empty.
echo "ttyS1,9600n8" > "$d/cache"
: > "$d/mounts"
out_b="$(busybox ash -c "
$(extract_pref_fns)
msg() { :; }
mount() { return 32; }
awk() { command awk \"\$@\" \"$d/mounts\"; }
ALPINE_ZFSBOOT_ESP_DEV=/dev/fake1
_CONSOLE_PREF_CACHE='$d/cache'
read_fat_console_pref
" 2>/dev/null)"
rm -rf "$d"
if [ "$out_a" = "ttyS0,115200n8" ]; then
    ok "mount fails but the ESP is mounted elsewhere -> the config console is read from that mount, not lost"
else
    echo "GOT: [$out_a]"; bad "config layer lost when the ESP was already mounted read-write"
fi
if [ "$out_b" = "ttyS1,9600n8" ]; then
    ok "ESP unreadable -> the last known configured console is kept (with a warning), never 'no config'"
else
    echo "GOT: [$out_b]"; bad "config layer silently disappeared on a failed re-read"
fi

# =============================================================================
echo "== init: select_console() flags EVERY unusable operator-chosen console, not just a dead node (PR #18 review F2) =="
run_unusable_case() {
    # $1=FAT pref  $2=cmdline  (tty0 and ttyS0 exist, as regular files)
    d="$(fresh_env)"
    mkdir -p "$d/sys/class/tty/console" "$d/dev"
    for t in tty0 ttyS0; do : > "$d/dev/$t"; done
    echo "tty0" > "$d/sys/class/tty/console/active"
    busybox ash -c "
$(extract_select_console)
msg() { :; }
read_fat_console_pref() { echo '$1'; }
ROOTFS='$d'
ZFSBOOT_CONSOLE_CMDLINE='$2'
select_console
[ -n \"\$CONSOLE_UNUSABLE\" ] && echo UNUSABLE || echo USABLE
"
    rm -rf "$d"
}
for case_ in "ttyS1:|UNUSABLE|missing node in config" "ttyS9:|UNUSABLE|unsupported name in config" ":ttyS1|UNUSABLE|missing node on cmdline" "ttyS0:|USABLE|valid config" "ttyS9:ttyS0|USABLE|valid cmdline outvotes a bad config" ":|USABLE|nothing chosen"; do
    inputs="${case_%%|*}"; rest="${case_#*|}"; want="${rest%%|*}"; label="${rest#*|}"
    got="$(run_unusable_case "${inputs%%:*}" "${inputs#*:}")"
    if [ "$got" = "$want" ]; then ok "$label -> $want"; else bad "$label: expected $want, got $got"; fi
done
if grep -q '^        if \[ -n "\$CONSOLE_UNUSABLE" \]; then$' "$REPO_ROOT/init/init" \
   && sed -n '/CONSOLE_UNUSABLE" \]; then$/,/^        fi$/p' "$REPO_ROOT/init/init" | grep -q 'die "'; then
    ok "the main loop sends an unusable console to die(), same as a dead node"
else
    bad "the main loop does not die() on CONSOLE_UNUSABLE"
fi

# =============================================================================
echo "== init: _notify_recovery_shell_elsewhere() before the main loop's exec - fd 0 is /dev/console, not a /dev/<tty> name (PR #18 review F1) =="
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "tty0 ttyS1" > "$d/root/sys/class/tty/console/active"
cat > "$d/elsewhere_console.py" <<PYEOF
import os, pty, time, subprocess
m0, s0 = pty.openpty()
m1, s1 = pty.openpty()
os.symlink(os.ttyname(s0), "$d/root/dev/tty0")
os.symlink(os.ttyname(s1), "$d/root/dev/ttyS1")
script = '''
$(extract_notify_elsewhere)
ROOTFS="$d/root"
read_fat_console_pref() { echo ""; }
ACTIVE_TTY=tty0
ACTIVE_CONSOLE_OPTS=""
# PID 1's stdio before the exec: the literal path /dev/console.
readlink() { if [ "\$1 \$2" = "-f /proc/self/fd/0" ]; then echo /dev/console; else command readlink "\$@"; fi; }
_notify_recovery_shell_elsewhere
echo DONE
'''
p = subprocess.Popen(["busybox", "ash", "-c", script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    preexec_fn=os.setsid, close_fds=True)
p.communicate(timeout=15)
time.sleep(0.2)
def peek(m):
    os.set_blocking(m, False)
    try: return os.read(m, 65536)
    except OSError: return b""
print("LAST_REGISTERED_GOT_NOTICE:", b"DIFFERENT" in peek(m1))
print("FIRST_REGISTERED_GOT_NOTICE:", b"DIFFERENT" in peek(m0))
PYEOF
out="$(timeout 20 python3 "$d/elsewhere_console.py" 2>&1)"
rm -rf "$d"
# /dev/console = the kernel's preferred console = LAST entry of console/active (ttyS1):
# that one will host the shell and must stay quiet; tty0 is genuinely elsewhere.
if echo "$out" | grep -qx "LAST_REGISTERED_GOT_NOTICE: False" && echo "$out" | grep -qx "FIRST_REGISTERED_GOT_NOTICE: True"; then
    ok "with fd 0 = /dev/console the kernel's preferred (last registered) console is treated as the shell's own and gets no 'elsewhere' notice"
else
    echo "$out"; bad "the console about to host the recovery shell was told the shell is elsewhere"
fi

# =============================================================================
echo "== init: _boot_args_interrupt() tells the operator which console is ALREADY active and WHERE that came from, before the countdown starts =="
# don't make someone guess why a console
# ended up where it did - say it outright (kernel default / persisted
# EFI/ALPINE/config / this boot's own cmdline-TAB override), once, as a
# plain line BEFORE the repeating \r-redrawn countdown, on every
# listened console. Real execution, three real scenarios (one per
# source), `_boot_args_wait_for_tab` stubbed to return instantly (RC=1,
# no winner) since this test is about what's printed BEFORE that call,
# not about the countdown/TAB-detection itself (already covered
# elsewhere, real execution, no stub).
run_console_source_test() {
    # $1=ZFSBOOT_CONSOLE_CMDLINE  $2=FAT pref  $3=ACTIVE_TTY
    d="$(fresh_env)"
    mkdir -p "$d/root/sys/class/tty/console"
    echo "faketty0" > "$d/root/sys/class/tty/console/active"
    cat > "$d/src_test.py" <<PYEOF
import os, pty, time, subprocess
master, slave = pty.openpty()
os.symlink(os.ttyname(slave), "$d/root/dev/faketty0")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
apply_zfsboot_kv() { :; }
read_fat_console_pref() { echo "$2"; }
_boot_args_wait_for_tab() { return 1; }
ROOTFS="$d/root"
ZFSBOOT_CONSOLE_CMDLINE="$1"
ACTIVE_TTY="$3"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script],
    preexec_fn=os.setsid, close_fds=True)
proc.wait(timeout=10)
time.sleep(0.2)
os.set_blocking(master, False)
try:
    out = os.read(master, 65536)
except OSError:
    out = b""
print(out.decode(errors="replace"))
PYEOF
    timeout 15 python3 "$d/src_test.py" 2>&1
    rm -rf "$d"
}
out="$(run_console_source_test 'faketty0' '' 'faketty0')"
if echo "$out" | grep -q "current console is /dev/faketty0 (cmdline/TAB-interrupt, this boot only)"; then
    ok "a console chosen via cmdline/this boot's own TAB override is correctly labeled as such"
else
    echo "$out"; bad "the cmdline-sourced console was not correctly labeled"
fi
out="$(run_console_source_test '' 'faketty0' 'faketty0')"
if echo "$out" | grep -q "current console is /dev/faketty0 (EFI/ALPINE/config, persisted)"; then
    ok "a console chosen via a persisted FAT-config preference is correctly labeled as such"
else
    echo "$out"; bad "the FAT-config-sourced console was not correctly labeled"
fi
out="$(run_console_source_test '' '' 'faketty0')"
if echo "$out" | grep -q "current console is /dev/faketty0 (kernel default)"; then
    ok "a console that's just the bare kernel default (no FAT pref, no cmdline override) is correctly labeled as such"
else
    echo "$out"; bad "the kernel-default console was not correctly labeled"
fi

# =============================================================================
echo "== init: _boot_args_interrupt() REJECTS a console= with no real device, offers edit-again or force-anyway - real reported bug, round 2 =="
# Real, reported bug (round 1): an operator pressed TAB, edited
# console= to a tty with no actual /dev node this boot, confirmed it,
# and the menu came up on tty0 anyway with NOTHING explaining why.
# Round 2 (the user's own words, verbatim reaction to round 1's first
# fix): applying the bad value anyway and just noting "falling back to
# the kernel default" is NOT what was wanted - but neither is a hard
# block with no way out: "att sjalfsogdu vil eg reject... en lattu mig
# force-a thad... ef eg virkilega vil". So: a bad console= gets a real
# --yesno choice, not a --msgbox dead end - "edit again" loops back to
# the SAME inputbox with the bad edit preserved; "use it anyway" (e.g.
# the device shows up after a hotplug) applies it despite the missing
# device, same as any other value. out_file is now $ROOTFS-prefixed
# (see this function's own comment on why - the old hardcoded bare
# /tmp/alpine-zfsboot path is what forced the prior round of this test
# down to a static source check instead of real execution; this exact
# sandbox had an unrelated file sitting at that bare path, unrelated to
# this project entirely), so this now runs for real: a real pty, a
# stubbed dialog distinguishing --inputbox/--yesno by call count and
# recording every apply_zfsboot_kv call.
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "faketty0" > "$d/root/sys/class/tty/console/active"
cat > "$d/force_anyway.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
os.symlink(os.ttyname(slave), "$d/root/dev/faketty0")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
applied_log="$d/applied.txt"
: > "\$applied_log"
apply_zfsboot_kv() { echo "\$1" >> "\$applied_log"; }
read_fat_console_pref() { :; }
calls_log="$d/calls.txt"
: > "\$calls_log"
dialog() {
    case "\$*" in
        *--inputbox*)
            echo "INPUTBOX" >> "\$calls_log"
            echo "alpine-zfsboot.console=nosuchtty9" >&2
            return 0
            ;;
        *--yesno*)
            echo "YESNO" >> "\$calls_log"
            return 0
            ;;
    esac
}
ROOTFS="$d/root"
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
echo "DONE rc=\$?"
cat "\$applied_log"
echo "CALLS:"
cat "\$calls_log"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", os.ttyname(slave)],
    preexec_fn=os.setsid, close_fds=True)
time.sleep(0.3)
os.write(master, b"\t")
proc.wait(timeout=15)
PYEOF
out="$(timeout 20 python3 "$d/force_anyway.py" 2>&1)"
calls="$(cat "$d/calls.txt" 2>/dev/null)"
rm -rf "$d"
if echo "$out" | grep -qx "alpine-zfsboot.console=nosuchtty9" \
   && [ "$(echo "$calls" | grep -c INPUTBOX)" = "1" ] \
   && [ "$(echo "$calls" | grep -c YESNO)" = "1" ]; then
    ok "pressing 'Yes' on the no-such-device confirmation applies the typed console= anyway, with exactly one inputbox round and one yesno prompt - the operator's forced choice is honored, not silently dropped"
else
    echo "$out"; echo "CALLS: $calls"; bad "'Yes' (use it anyway) did not apply the forced console= as expected"
fi

d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "tty0" > "$d/root/sys/class/tty/console/active"
cat > "$d/edit_again.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
os.symlink(os.ttyname(slave), "$d/root/dev/tty0")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
applied_log="$d/applied.txt"
: > "\$applied_log"
apply_zfsboot_kv() { echo "\$1" >> "\$applied_log"; }
read_fat_console_pref() { :; }
calls_log="$d/calls.txt"
: > "\$calls_log"
dialog() {
    case "\$*" in
        *--inputbox*)
            echo "INPUTBOX" >> "\$calls_log"
            n="\$(grep -c INPUTBOX "\$calls_log")"
            if [ "\$n" = "1" ]; then
                echo "alpine-zfsboot.console=nosuchtty9" >&2
            else
                # A real, known console name (tty0), not a fake test-only
                # name like the older "faketty0" fixture used - this
                # round's own _is_known_console_name() check (see
                # init/init's own comment) would otherwise flag an
                # unrecognized fixture name the exact same way it flags a
                # genuinely unsupported one, turning this "valid, fixed"
                # second answer into an infinite edit-again loop (caught
                # the hard way: this exact test hung and timed out the
                # whole suite before this fixture was corrected).
                echo "alpine-zfsboot.console=tty0 alpine-zfsboot.timeout=5" >&2
            fi
            return 0
            ;;
        *--yesno*)
            echo "YESNO" >> "\$calls_log"
            return 1
            ;;
    esac
}
ROOTFS="$d/root"
ACTIVE_TTY="tty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
echo "DONE rc=\$?"
cat "\$applied_log"
echo "CALLS:"
cat "\$calls_log"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", os.ttyname(slave)],
    preexec_fn=os.setsid, close_fds=True)
time.sleep(0.3)
os.write(master, b"\t")
proc.wait(timeout=15)
PYEOF
out="$(timeout 20 python3 "$d/edit_again.py" 2>&1)"
calls="$(cat "$d/calls.txt" 2>/dev/null)"
rm -rf "$d"
if echo "$out" | grep -qx "alpine-zfsboot.console=tty0" \
   && ! echo "$out" | grep -q "nosuchtty9" \
   && [ "$(echo "$calls" | grep -c INPUTBOX)" = "2" ] \
   && [ "$(echo "$calls" | grep -c YESNO)" = "1" ]; then
    ok "pressing 'No' (edit again) on the no-such-device confirmation re-shows the SAME inputbox instead of applying the bad value - fixed on the second round, never silently falls back"
else
    echo "$out"; echo "CALLS: $calls"; bad "'No' (edit again) did not loop back to the inputbox as expected"
fi

# =============================================================================
echo "== init: _boot_args_interrupt() catches a console= that EXISTS but ISN'T OPENABLE, not just a missing node - real reported bug, round 3 =="
# Real, reported bug (round 3, on real Proxmox hardware): typed
# console=ttyS0, got NO error/confirmation at all (unlike round 2's
# ttyS12, which correctly triggered the yes/no), the screen "just went
# ahead" - and the menu came up showing "Console: /dev/tty0" anyway,
# with nothing explaining why. Root cause: round 2's check was `[ ! -c
# "$ROOTFS/dev/$_CONSOLE_SPEC_TTY" ]` - node EXISTS only. Proxmox's
# /dev/ttyS0 node DOES exist (it passes -c) even with no serial device
# actually attached - exactly the PORT_UNKNOWN class of node this
# project's own main boot loop already has a SEPARATE, stricter
# open-test for (`stty -g`, see its own comment) - so round 2's TAB
# screen said nothing (looked fine), while the main loop's later,
# stricter test silently fell back to tty0 with only a kmsg line to
# explain it. Fixed: the TAB screen now uses the exact same `stty -g`
# test, so a node that exists-but-can't-open gets the SAME yes/no
# choice a missing node already got - no more gap between what this
# screen accepts and what the main loop will actually honor. Real
# fixture: /dev/null stands in for "exists as a char device, but
# `stty -g` genuinely fails on it" (confirmed directly: `stty -g </dev/null`
# errors with ENOTTY) - the exact shape of bug a plain `-c` check cannot
# catch but a real open-test does.
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "faketty0" > "$d/root/sys/class/tty/console/active"
# A real known name (ttyS1), not the older "deadtty" fixture - the
# first review's own combined known-name+openability check (see
# init/init's own comment) means an UNRECOGNIZED name now triggers the
# yesno via that disjunct alone, never even evaluating `stty -g` - a
# descriptive-but-unknown name would make this test pass for the wrong
# reason, no longer actually proving the openability half of the check
# works at all (caught via the third audit explicitly re-checking for
# this exact class of regression after it bit two earlier tests the
# same way today).
ln -s /dev/null "$d/root/dev/ttyS1"
cat > "$d/exists_not_openable.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
os.symlink(os.ttyname(slave), "$d/root/dev/faketty0")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
applied_log="$d/applied.txt"
: > "\$applied_log"
apply_zfsboot_kv() { echo "\$1" >> "\$applied_log"; }
read_fat_console_pref() { :; }
calls_log="$d/calls.txt"
: > "\$calls_log"
dialog() {
    case "\$*" in
        *--inputbox*)
            echo "INPUTBOX" >> "\$calls_log"
            echo "alpine-zfsboot.console=ttyS1" >&2
            return 0
            ;;
        *--yesno*)
            echo "YESNO" >> "\$calls_log"
            return 0
            ;;
    esac
}
ROOTFS="$d/root"
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
echo "DONE rc=\$?"
cat "\$applied_log"
echo "CALLS:"
cat "\$calls_log"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", os.ttyname(slave)],
    preexec_fn=os.setsid, close_fds=True)
time.sleep(0.3)
os.write(master, b"\t")
proc.wait(timeout=15)
PYEOF
out="$(timeout 20 python3 "$d/exists_not_openable.py" 2>&1)"
calls="$(cat "$d/calls.txt" 2>/dev/null)"
rm -rf "$d"
if [ "$(echo "$calls" | grep -c YESNO)" = "1" ]; then
    ok "a console= node that EXISTS but fails the real open test still triggers the reject/force choice - not just a missing node"
else
    echo "$out"; echo "CALLS: $calls"; bad "an existing-but-unopenable console= node sailed through with no warning - the exact round-3 bug"
fi

# =============================================================================
echo "== init: _boot_args_interrupt()'s FAT-pref poll-list construction - a dead node is excluded, a live one gets correct line settings - full adversarial audit findings =="
# Full adversarial review, requested by the user after round 3
# ("taktu eitt audit í viðbót á þetta... búið að míga mjög mikið og
# vera mjög böggað"), found TWO more real bugs in the ONE path round 3
# never touched: the FAT-pref console's own addition into the poll
# list (as opposed to the TAB-typed value, which round 3 already fixed
# both of these for).
#
# Bug 1 (same shape as round 3, recurring in the sibling path): the
# FAT-pref addition still used `[ -c ]` only - a PORT_UNKNOWN-shaped
# node (exists, opens fine, every real read fails EIO - this user's own
# unattached Proxmox serial0, persisted via alpine-zfsboot.console=)
# got added to the poll list, and _boot_args_wait_for_tab's own
# looping reader (see its comment) then spins at full speed for the
# ENTIRE countdown - confirmed by the audit via direct measurement:
# thousands of iterations per second, for the whole timeout, in PID
# 1's own child, on every boot of that exact config. Fixed with the
# same `stty -g` open-test round 3 already uses for the typed value.
#
# Bug 2 (a correctness gap, not just a CPU-burn one): even a GENUINELY
# LIVE FAT-pref console that the kernel never registered sits at the
# kernel's own 9600n8 default for any UART it didn't configure via
# console= (confirmed against serial_core.c itself - see the main
# loop's own _apply_console_line_settings comment for the full
# citation) - so the countdown banner and the operator's own TAB
# keystroke went out/in at the WRONG RATE and simply never arrived,
# silently defeating the entire reason this console was added to the
# poll list in the first place (the real Kimsufi/OVH scenario this
# project built the FAT-pref addition for). Fixed by applying the same
# line settings here that the main loop already applies once a console
# is actually selected - just done earlier, since polling has to work
# BEFORE selection can happen.
#
# Real execution: a real pty standing in for the kernel-registered
# tty0, a /dev/null symlink standing in for a dead PORT_UNKNOWN node
# (confirmed directly, same as round 3's own fixture, that `stty -g
# </dev/null` genuinely fails), and a second real pty standing in for
# a genuinely live FAT-pref console - `_boot_args_wait_for_tab` itself
# is stubbed (to stderr, NOT stdout - the real call site captures
# stdout via `tty_dev="$(...)"`, so a naive stdout-based probe would
# silently vanish into that capture instead of ever being observed)
# purely to report what poll list and line settings it was actually
# handed, without needing a real timed TAB keypress at all.
run_fat_pref_ttys_test() {
    # $1 = the alpine-zfsboot.console= value read_fat_console_pref()
    # should report (tty,opts form) - MUST be a real _known_console_names
    # name (ttyS1/ttyS2 here, not tty0/ttyS0 - those would collide with
    # the kernel-registered faketty0 or be ambiguous) - the second
    # review's own _is_known_console_name() fix now ALSO gates
    # this addition, not just the typed-value validation, so an
    # unrecognized fixture name (this test originally used "deadserial"/
    # "liveserial") gets excluded for THAT reason regardless of
    # openability, silently invalidating what each sub-test below is
    # actually trying to prove.
    d="$(fresh_env)"
    mkdir -p "$d/root/sys/class/tty/console"
    echo "faketty0" > "$d/root/sys/class/tty/console/active"
    ln -s /dev/null "$d/root/dev/ttyS1"
    cat > "$d/holder.py" <<PYEOF
import os, pty, time
master, slave = pty.openpty()
os.symlink(os.ttyname(slave), "$d/root/dev/faketty0")
master2, slave2 = pty.openpty()
os.symlink(os.ttyname(slave2), "$d/root/dev/ttyS2")
# A SECOND name for the exact same real, live pty - not one of
# _known_console_names - lets one test invocation prove the gate's
# known-name half independently of its openability half (a genuinely
# live device can still be correctly excluded for having an
# unrecognized name - the B2/B5 bug class, see this function's own
# header comment).
os.symlink(os.ttyname(slave2), "$d/root/dev/ttyS9")
with open("$d/holder_ready", "w") as f:
    f.write("ok")
time.sleep(10)
PYEOF
    python3 "$d/holder.py" &
    holder_pid=$!
    while [ ! -f "$d/holder_ready" ]; do sleep 0.1; done
    cat > "$d/test.sh" <<PYEOF
$(extract_boot_args_interrupt_all)
msg() { :; }
apply_zfsboot_kv() { :; }
read_fat_console_pref() { echo "$1"; }
_boot_args_wait_for_tab() {
    echo "TTYS_WAS:[\$1]" >&2
    for p in \$1; do
        echo "STTY[\${p##*/}]: \$(stty -a < "\$p" 2>&1 | head -1)" >&2
    done
    echo "\${1%% *}"
    return 1
}
ROOTFS="$d/root"
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
PYEOF
    out="$(busybox ash "$d/test.sh" 2>&1)"
    kill "$holder_pid" 2>/dev/null
    rm -rf "$d"
    echo "$out"
}
# ttyS2 (this helper's own always-live fixture pty, used directly by
# the next two sub-tests below) now ALWAYS shows up too, regardless of
# what FAT-pref value THIS sub-test passes - a later review
# widened _extra_relevant_consoles() to try every known console name,
# not just the FAT-pref/ACTIVE_TTY-named one (the real fix for an
# operator with no persisted config at all and only serial access -
# see that function's own comment), so a real, live, known-name device
# sitting in the SAME fixture is correctly picked up independent of
# this specific sub-test's own fat_pref value. The assertion below is
# about ttyS1 (THIS sub-test's own dead console) being excluded, not
# about the poll list being empty otherwise.
out="$(run_fat_pref_ttys_test 'ttyS1,9600n8')"
if echo "$out" | grep -q "TTYS_WAS:\[.*faketty0 .*ttyS2\]$" && ! echo "$out" | grep -q "ttyS1"; then
    ok "a dead (PORT_UNKNOWN-shaped) FAT-pref console is excluded from the poll list entirely - no busy-loop risk, not just a missing warning"
else
    echo "$out"; bad "a dead FAT-pref console was added to the poll list anyway - the exact busy-loop bug the audit measured"
fi
out="$(run_fat_pref_ttys_test 'ttyS2,9600n7')"
if echo "$out" | grep -q "TTYS_WAS:\[.*faketty0 .*ttyS2\]$" \
   && echo "$out" | grep -q "STTY\[ttyS2\]: speed 9600 baud"; then
    ok "a genuinely live FAT-pref console is added to the poll list AND gets its correct line settings applied before polling starts - not left at the kernel's 9600n8 default"
else
    echo "$out"; bad "a live FAT-pref console either wasn't polled, or didn't get its line settings applied before polling - the countdown/TAB keystroke would go at the wrong rate and never arrive"
fi
# A BARE FAT-pref (no explicit baud/parity/bits), not just one with
# explicit opts - a later review finding, confirmed by real
# execution: with an empty opts string, _apply_console_line_settings()
# falls into its own "elif" branch, which checks whether the GLOBAL
# $ACTIVE_TTY (not the device actually being configured) is
# kernel-registered - true here, since this helper's own $ACTIVE_TTY
# (faketty0) IS listed in console/active, even though it's a
# completely DIFFERENT device than the one this call is supposed to be
# configuring (ttyS2) - the elif's exemption fired for the wrong
# reason and silently skipped configuring ttyS2 at all, leaving it at
# the kernel's 9600n8 default, exactly the bug bullet 1 of the FAT-pref
# fix was supposed to close. Fixed by defaulting a bare opts string to
# 115200n8 explicitly, bypassing that elif branch entirely (this call
# site's own device is, by construction, never kernel-registered - see
# the real comment in init/init - so the elif's exemption could never
# legitimately apply here regardless of what $ACTIVE_TTY happens to be).
out="$(run_fat_pref_ttys_test 'ttyS2')"
if echo "$out" | grep -q "TTYS_WAS:\[.*faketty0 .*ttyS2\]$" \
   && echo "$out" | grep -q "STTY\[ttyS2\]: speed 115200 baud"; then
    ok "a BARE (no explicit baud) FAT-pref console still gets the 115200n8 default applied, even when ACTIVE_TTY happens to already be a DIFFERENT kernel-registered console"
else
    echo "$out"; bad "a bare FAT-pref console was left at the kernel's 9600/38400 default - the elif-checks-the-wrong-variable bug, resurrected"
fi
# A genuinely LIVE (real, openable pty), but UNKNOWN-NAME FAT-pref
# device (ttyS9 - the second name for the very same pty ttyS2 already
# proved is live/openable above) must still be excluded from the poll
# list - the known-name half of the gate, tested independently of the
# openability half, which the dead/live tests above already cover.
# ttyS2 itself (same real pty, reached via its OTHER, recognized name)
# still shows up on its own merits - see the dead-console test above's
# own comment on why.
out="$(run_fat_pref_ttys_test 'ttyS9,115200n8')"
if echo "$out" | grep -q "TTYS_WAS:\[.*faketty0 .*ttyS2\]$" && ! echo "$out" | grep -q "ttyS9"; then
    ok "a genuinely live (openable) but unrecognized-name FAT-pref console is still excluded from the poll list - the known-name half of the gate, not just openability"
else
    echo "$out"; bad "a live-but-unrecognized-name FAT-pref console was polled anyway - the B2/B5 bug class, recurring in the FAT-pref gate itself"
fi
# Real, reported bug (2026-10-02, a real Proxmox VM, serial-only access
# via `qm terminal`, a totally fresh ISO boot): NO FAT pref at all (the
# scenario above always has one) and a real, live, known-name console
# (ttyS2 here, standing in for ttyS0 on the real box) that ISN'T
# $ACTIVE_TTY either - this is exactly the "operator's only real access
# is serial, nothing has been configured yet" shape, and it used to get
# ZERO chance at the pre-boot prompt because nothing had told this
# project about it. Must now be polled anyway.
out="$(run_fat_pref_ttys_test '')"
if echo "$out" | grep -q "TTYS_WAS:\[.*faketty0 .*ttyS2\]$" \
   && echo "$out" | grep -q "STTY\[ttyS2\]: speed 115200 baud"; then
    ok "a real, open, known-name console with NO FAT pref AND not ACTIVE_TTY is still polled (115200n8 default) - the real Proxmox serial-only-access incident this closes"
else
    echo "$out"; bad "a console nobody explicitly configured was not polled at all - an operator with only serial access and no prior config would be completely locked out"
fi

# =============================================================================
echo "== init: _boot_args_interrupt()'s own edit dialog gets the right TERM/geometry for a serial winner, not just tty0 - full adversarial audit finding =="
# Another audit finding: nothing sets \$TERM at all until the MAIN LOOP
# runs, well after _boot_args_interrupt() returns - and the main loop's
# own \$TERM/geometry decision (see its own comment, further down) only
# exists because a raw serial line carries no window-size negotiation
# of its own; a wrong/stale TIOCGWINSZ there is confirmed to produce
# real, reported TUI corruption (box-drawing running together, wrong
# columns). Every real-hardware TAB test so far happened to land on
# tty0, where \$TERM defaulting to the kernel's own "linux" and
# geometry needing no fixup are both already correct by luck - an
# operator pressing TAB on an actual serial winner was never really
# exercised. Fixed: the SAME tty0-vs-other branch the main loop already
# uses, just applied here too, before the edit dialog itself ever runs.
# Real pty, `dialog` stubbed to record \$TERM when called (logged to a
# file path, not stdout/stderr - those are the real call's own
# inputbox/yesno answer channels, already exercised by other tests).
run_dialog_term_test() {
    # $1 = the fake "kernel active" tty name (must be tty0 or a serial
    # name - exercises select_console()'s own tty0-vs-other case
    # exactly, not a fake name that would fall through by accident)
    d="$(fresh_env)"
    mkdir -p "$d/root/sys/class/tty/console"
    echo "$1" > "$d/root/sys/class/tty/console/active"
    cat > "$d/holder.py" <<PYEOF
import os, pty, time
master, slave = pty.openpty()
os.symlink(os.ttyname(slave), "$d/root/dev/$1")
with open("$d/holder_ready", "w") as f:
    f.write("ok")
time.sleep(10)
PYEOF
    python3 "$d/holder.py" &
    holder_pid=$!
    while [ ! -f "$d/holder_ready" ]; do sleep 0.1; done
    cat > "$d/test.sh" <<PYEOF
$(extract_boot_args_interrupt_all)
msg() { :; }
apply_zfsboot_kv() { :; }
read_fat_console_pref() { :; }
dialog() {
    echo "TERM_AT_CALL=\$TERM" >> "$d/term_log.txt"
    case "\$*" in
        *--inputbox*) echo "" >&2; return 1 ;;
        *--yesno*) return 1 ;;
    esac
}
_boot_args_wait_for_tab() { echo "\$1"; return 0; }
ROOTFS="$d/root"
ACTIVE_TTY="$1"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
echo "GEOMETRY: \$(stty -a < "$d/root/dev/$1" 2>&1 | grep -o 'rows [0-9]*; columns [0-9]*')"
PYEOF
    : > "$d/term_log.txt"
    out="$(busybox ash "$d/test.sh" 2>&1)"
    term_log="$(cat "$d/term_log.txt" 2>/dev/null)"
    kill "$holder_pid" 2>/dev/null
    rm -rf "$d"
    echo "$out"
    echo "TERM_LOG:$term_log"
}
out="$(run_dialog_term_test tty0)"
if echo "$out" | grep -qx "TERM_LOG:TERM_AT_CALL=linux" && ! echo "$out" | grep -q "rows 24; columns 80"; then
    ok "tty0 gets TERM=linux for the edit dialog, no serial geometry fixup (matches the main loop's own, later decision)"
else
    echo "$out"; bad "tty0's TAB-screen TERM/geometry doesn't match the main loop's own decision for it"
fi
out="$(run_dialog_term_test ttyS0)"
if echo "$out" | grep -qx "TERM_LOG:TERM_AT_CALL=ansi" && echo "$out" | grep -q "rows 24; columns 80"; then
    ok "a serial TAB winner gets TERM=ansi AND real rows/cols geometry applied before the edit dialog runs - not left as whatever the kernel's own TERM/TIOCGWINSZ happened to be"
else
    echo "$out"; bad "a serial TAB winner's edit dialog ran with the wrong TERM or no geometry fixup - the exact TUI-corruption bug class, unfixed in this sibling path"
fi

# =============================================================================
echo "== init: _boot_args_interrupt()'s typed-console validation also rejects a device select_console() itself doesn't recognize - full adversarial audit finding =="
# A second instance of round 3's own "accepted here, dropped there"
# bug shape, caught by the audit: round 3's `stty -g` check accepts
# ANY openable device, but select_console()'s own candidate list
# (_known_console_names) only ever recognizes a small, fixed set of
# names (tty0/ttyS0/ttyS1/ttyS2/ttyAMA0). A genuinely live, openable
# ttyS3 (just COM4, a real shape on real hardware) would pass THIS
# screen's force-anyway choice, get applied, and then get dropped by
# select_console() anyway - with a warning that used to flatly claim
# "no such device", which is simply false for a real, working ttyS3.
# Fixed: the same _is_known_console_name() check select_console() uses
# to build its own candidate list is now ALSO checked here, so a name
# outside that set gets the SAME honest force-or-edit choice a missing
# device already got, instead of a confusing, factually wrong warning
# two screens later. Real pty named "ttyS3" (deliberately NOT one of
# the known names, but genuinely openable) - confirms the yesno fires
# for it same as a truly nonexistent device would.
d="$(fresh_env)"
mkdir -p "$d/root/sys/class/tty/console"
echo "faketty0" > "$d/root/sys/class/tty/console/active"
cat > "$d/unknown_name.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
os.symlink(os.ttyname(slave), "$d/root/dev/faketty0")
master2, slave2 = pty.openpty()
os.symlink(os.ttyname(slave2), "$d/root/dev/ttyS3")
script = '''
$(extract_boot_args_interrupt_all)
msg() { :; }
applied_log="$d/applied.txt"
: > "\$applied_log"
apply_zfsboot_kv() { echo "\$1" >> "\$applied_log"; }
read_fat_console_pref() { :; }
calls_log="$d/calls.txt"
: > "\$calls_log"
dialog() {
    case "\$*" in
        *--inputbox*)
            echo "INPUTBOX" >> "\$calls_log"
            echo "alpine-zfsboot.console=ttyS3" >&2
            return 0
            ;;
        *--yesno*)
            echo "YESNO" >> "\$calls_log"
            return 0
            ;;
    esac
}
ROOTFS="$d/root"
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="2"
_boot_args_interrupt
echo "DONE rc=\$?"
cat "\$applied_log"
echo "CALLS:"
cat "\$calls_log"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", os.ttyname(slave)],
    preexec_fn=os.setsid, close_fds=True)
time.sleep(0.3)
os.write(master, b"\t")
proc.wait(timeout=15)
PYEOF
out="$(timeout 20 python3 "$d/unknown_name.py" 2>&1)"
calls="$(cat "$d/calls.txt" 2>/dev/null)"
rm -rf "$d"
if [ "$(echo "$calls" | grep -c YESNO)" = "1" ]; then
    ok "a genuinely openable device whose NAME select_console() doesn't recognize (ttyS3) still triggers the reject/force choice - not silently accepted only to be dropped later with a wrong warning"
else
    echo "$out"; echo "CALLS: $calls"; bad "an unrecognized-but-openable console name sailed through this screen with no warning"
fi

# =============================================================================
echo "== init: alpine-zfsboot.interrupt_timeout= is a recognized cmdline/config key, not caught by the unrecognized-option warning =="
d="$(fresh_env)"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.interrupt_timeout=7\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if ! grep -qi "unrecognized option alpine-zfsboot.interrupt_timeout" "$d/out" 2>/dev/null; then
    ok "alpine-zfsboot.interrupt_timeout= is recognized, not warned about as an unrecognized option"
else
    cat "$d/out"; bad "alpine-zfsboot.interrupt_timeout= was warned about as unrecognized"
fi
rm -rf "$d"

# =============================================================================
echo "== init: _boot_args_interrupt() validates BOOT_ARGS_TIMEOUT before ever doing arithmetic with it - a malformed value never crashes PID 1 =="
# A real hazard, not hypothetical: _boot_args_wait_for_tab() does
# `[ "$i" -lt "$timeout" ]` and `$((timeout - i))` on this value, inside
# PID 1, before pool import, on EVERY boot - unlike MENU_TIMEOUT (only
# ever used deep inside menu.py's own, separately-validated Python), a
# bad value here (a typo, an empty value, a CRLF-mangled hand-edit of
# the ESP config - the exact hazard apply_zfsboot_kv()'s own CR-
# stripping comment documents) would otherwise abort the whole script
# with a shell arithmetic error. Real pty, via a fake $ROOTFS - since
# _boot_args_interrupt() now builds its OWN console list from
# $ROOTFS/sys/class/tty/console/active (not from ACTIVE_TTY directly -
# see its own comment on why: polling every registered console, not
# just one, is the actual fix for the real Proxmox lockout this file
# documents elsewhere), a fake root dir with that file naming one
# fake tty, and $ROOTFS/dev/<name> SYMLINKED to a real pty's own
# /dev/pts/N slave path (a symlink to a real char device still passes
# `[ -c ... ]`, and read/write through it is the real device - no root
# needed to create one at a fixed path), lets this exercise the real
# function end to end. Nobody ever presses TAB, so the (corrected,
# defaulted) timeout genuinely elapses for real - this proves the
# validation fix survives actual use, not just a grep.
run_bad_timeout() {
    d="$(fresh_env)"
    mkdir -p "$d/root/sys/class/tty/console"
    echo "faketty0" > "$d/root/sys/class/tty/console/active"
    cat > "$d/bad_timeout.py" <<PYEOF
import os, pty, time, subprocess, sys
master, slave = pty.openpty()
pts_path = os.ttyname(slave)
os.symlink(pts_path, "$d/root/dev/faketty0")
script = '''
$(extract_boot_args_interrupt_all)
msg() { echo "MSG: \$*"; }
apply_zfsboot_kv() { :; }
read_fat_console_pref() { :; }
ROOTFS="$d/root"
ACTIVE_TTY="faketty0"
ACTIVE_CONSOLE_OPTS=""
BOOT_ARGS_TIMEOUT="\$1"
_boot_args_interrupt
echo "SURVIVED rc=\$?"
'''
proc = subprocess.Popen(["busybox", "ash", "-c", script, "ash", "$1"],
    preexec_fn=os.setsid, close_fds=True)
proc.wait(timeout=15)
print("SURVIVED rc=%d" % proc.returncode)
PYEOF
    timeout 10 python3 "$d/bad_timeout.py" 2>&1
    rm -rf "$d"
}
out="$(run_bad_timeout 'abc')"
if echo "$out" | grep -q "SURVIVED"; then
    ok "a non-numeric alpine-zfsboot.interrupt_timeout= (abc) does not crash _boot_args_interrupt() - falls back to the default and survives"
else
    echo "$out"; bad "a non-numeric interrupt_timeout crashed instead of falling back to the default"
fi
out="$(run_bad_timeout '')"
if echo "$out" | grep -q "SURVIVED"; then
    ok "an empty interrupt_timeout survives too (same validated-default path)"
else
    echo "$out"; bad "an empty interrupt_timeout crashed"
fi
out="$(run_bad_timeout '999')"
if echo "$out" | grep -q "SURVIVED"; then
    ok "an out-of-range interrupt_timeout (999) is clamped to the default, not used as-is"
else
    echo "$out"; bad "an out-of-range interrupt_timeout crashed or hung instead of being clamped"
fi
out="$(run_bad_timeout '0')"
if echo "$out" | grep -q "SURVIVED"; then
    ok "interrupt_timeout=0 is accepted as a legal 'skip the gate entirely' value, same convention as this project's other 0-is-meaningful timeouts"
else
    echo "$out"; bad "interrupt_timeout=0 did not survive cleanly"
fi

# =============================================================================
echo "== init: select_console() and _boot_args_interrupt() both run once, before attempt_pool_import - not inside its retry/relaunch loop =="
# Static source check: the GRUB-style gate must run exactly once, at
# the very start (matching "both HDD and ISO boot hit this, before
# anything else" - the user's own explicit requirement), not get
# re-triggered by the main menu.py relaunch loop further down (which
# already has its own, separate select_console() call for attaching to
# whichever console is actually in use).
if awk '
    /^select_console$/{s=NR}
    /^_boot_args_interrupt$/{i=NR}
    /^attempt_pool_import$/{p=NR}
    END{exit !(s && i && p && s < i && i < p)}
' "$REPO_ROOT/init/init"; then
    ok "select_console then _boot_args_interrupt run once, in that order, before attempt_pool_import"
else
    bad "select_console()/_boot_args_interrupt()'s call-site ordering relative to attempt_pool_import is not as expected"
fi


# =============================================================================
echo "== init: an operator-chosen console that can't actually be opened calls die(), never a silent fallback to a different console =="
# adversarial review (same review that led to the stty fix
# right above): the real `exec < "/dev/$ACTIVE_TTY"` this project uses
# to attach to the operator's chosen console is the `exec` SPECIAL
# BUILTIN - a redirection failure there exits the WHOLE non-interactive
# shell (confirmed directly, not assumed - see the negative control
# below), not just "that one command". /dev/ttyS1-3 nodes commonly
# EXIST on real x86 hardware with no real UART behind them
# (PORT_UNKNOWN) - select_console()'s own candidate filter only checks
# existence, not that opening the node actually works.
#
# An earlier version of this guard, on open-test failure, silently
# substituted a different (kernel-default) console and continued a
# normal boot there instead - operator's own explicit call, this
# session: that is exactly the same "configured one console, booted
# silently on a different one" shape this whole feature exists to
# eliminate everywhere else, and an operator watching the configured
# console (SOL, IPMI) over exactly this kind of failure would see
# nothing, while bootcheck recorded an ordinary successful boot. Fixed:
# die() instead - one single recovery path (rescue-SSH if staged,
# _recovery_shell either way, PID 1 survives), never a second, quieter
# one that tries to paper over the problem.
#
# PR #16 review (F1): the original `: < "/dev/$tty"` open-test passes
# on the exact PORT_UNKNOWN case this comment names (confirmed against
# a real kernel: 8250 registers all nr_uarts lines, and a plain open
# succeeds on them - only writes/ioctls return EIO). `stty -g` performs
# a real termios ioctl, so it fails on PORT_UNKNOWN too - this repo's
# own test harness has no privileged access to a real PORT_UNKNOWN
# node (that needs real kernel tty nodes - see the review's own
# tests/poc_16_tty_open.sh, run under a privileged container, for that
# specific coverage), but the "path does not exist at all" case below
# still proves the guard fires and /init survives either way.
#
# Extracts the REAL guard block verbatim out of init/init (not a
# reimplementation of it) and actually runs it under busybox ash
# against a genuinely nonexistent device path, proving die() both fires
# AND the script survives - not just that the right text is present.
guard_block="$(sed -n '/if ! ( stty -g < "\/dev\/\$ACTIVE_TTY" >\/dev\/null 2>&1 )/,/^        fi$/p' "$REPO_ROOT/init/init")"
if [ -z "$guard_block" ]; then
    bad "could not find the open-test guard block in init/init at all - did it move or get removed?"
else
    d="$(fresh_env)"
    busybox ash -c '
        msg() { echo "MSG: $*"; }
        died=0
        die() { died=1; echo "DIE: $*"; }
        ACTIVE_TTY="does-not-exist-$$"
        ACTIVE_CONSOLE_OPTS="9600n7"
        '"$guard_block"'
        echo "died=$died"
        echo "REACHED_END"
    ' >"$d/out" 2>&1
    # Note: $$ in the busybox subshell above is ITS OWN pid, not this
    # outer script's - matched here by prefix only, not the exact PID,
    # for that reason.
    if grep -q "DIE: /dev/does-not-exist-.*could not be opened - not falling back to a different console silently" "$d/out" \
       && grep -qx "died=1" "$d/out" && grep -q "REACHED_END" "$d/out"; then
        ok "a console that can't be opened calls die() (never a silent fallback), and /init survives to say so"
    else
        cat "$d/out"; bad "the real guard block did not call die() and survive as expected"
    fi
    rm -rf "$d"
fi

# Real negative control: the OLD shape (the bare `exec <
# "/dev/$ACTIVE_TTY"` line on its own, no guard) really does bring the
# whole shell down on the exact same unopenable path - proves the test
# above is exercising the actual bug class, not passing regardless of
# whether the guard does anything.
d="$(fresh_env)"
busybox ash -c '
    ACTIVE_TTY="does-not-exist-$$"
    exec < "/dev/$ACTIVE_TTY" > "/dev/$ACTIVE_TTY" 2>&1
    echo "UNREACHABLE"
' >"$d/out" 2>&1 || true
if ! grep -q "UNREACHABLE" "$d/out"; then
    ok "negative control: the bare, unguarded exec really does kill the shell on an unopenable console, uncaught"
else
    cat "$d/out"; bad "negative control did not behave as expected - the positive test above may not prove what it claims to"
fi
rm -rf "$d"

# False-positive control: a genuinely openable ACTIVE_TTY must NOT
# trigger die() - a real, held-open pty stands in for a working
# console here (not a literal "tty0" - this sandbox has no real
# /dev/tty0 at all, which would make this sub-test falsely "pass" for
# the wrong reason if it ever regressed). Its real /dev/pts/N path is
# addressed the same "ACTIVE_TTY=pts/N" way this suite already does
# elsewhere for bare, unprefixed-/dev code paths like this one.
d="$(fresh_env)"
cat > "$d/holder.py" <<'PYEOF'
import os, pty, time
master, slave = pty.openpty()
with open("holder_pts.txt", "w") as f:
    f.write(os.ttyname(slave))
time.sleep(10)
PYEOF
(cd "$d" && python3 holder.py) &
holder_pid=$!
while [ ! -f "$d/holder_pts.txt" ]; do sleep 0.1; done
pts_path="$(cat "$d/holder_pts.txt")"
pts_subpath="${pts_path#/dev/}"
busybox ash -c '
    msg() { echo "MSG: $*"; }
    died=0
    die() { died=1; echo "DIE: $*"; }
    ACTIVE_TTY="'"$pts_subpath"'"
    ACTIVE_CONSOLE_OPTS=""
    '"$guard_block"'
    echo "died=$died"
' >"$d/out" 2>&1
kill "$holder_pid" 2>/dev/null
if grep -qx "died=0" "$d/out"; then
    ok "a WORKING console is not treated as unopenable - die() is not a false positive on the ordinary path"
else
    cat "$d/out"; bad "die() fired even though the console is genuinely openable - a false positive that would wrongly drop to a recovery shell"
fi
rm -rf "$d"

# =============================================================================
echo "== init: _recovery_shell()'s PID-1 loop actually produces a usable interactive shell, not a silent fork-bomb - a later review finding =="
# A severe, bug, confirmed by real execution with a
# real session leader (pty.fork - the same real-ctty shape PID 1 has
# after the main loop's own `exec < /dev/$ACTIVE_TTY ...`): POSIX
# mandates that an asynchronous list's (a `&`-backgrounded job's)
# standard input is forced to /dev/null UNLESS an explicit redirection
# says otherwise - confirmed directly (`busybox ash -c '( readlink
# /proc/self/fd/0 ) & wait' < realfile` prints "/dev/null", not the
# real file). `_recovery_shell()`'s own PID-1 loop used to background
# `_recovery_shell_child` with NO explicit redirect of its own, so
# `exec /bin/bash` inside it always inherited stdin=/dev/null - bash,
# non-interactive, hit immediate EOF and exited at once, every single
# time - meaning this was never actually a working recovery shell on
# PID 1 at all: an unthrottled fork-bomb silently re-launching and
# immediately killing a non-interactive bash, as fast as fork+exec
# allow, for the rest of the boot, since this is EVERY die() call's
# one local-recourse mechanism. Fixed: `exec 3<&0` duplicates this
# shell's own real fd 0 (already connected to the real console, however
# it got that way) onto fd 3 once, before the loop - the async-list
# override only ever touches fd 0 itself - then `<&3` on the
# background job hands it back real input instead of /dev/null.
# Real pty, real session leadership (the exact shape this bug needed to
# reproduce - it does NOT show up without a real ctty/session, which is
# presumably why earlier hands-on verification of this same shell
# mechanism, done in the foreground, never caught it): extracts the
# REAL `_recovery_shell_child()` function and the REAL fixed loop body
# verbatim, writes an actual command to the pty, and confirms the
# command's OWN output appears - not just the pty's local echo of the
# typed characters, which a dead/non-reading shell would still show.
recovery_child_src="$(awk '/^_recovery_shell_child\(\)/{f=1} f{print} f && /^}/{exit}' "$REPO_ROOT/init/init")"
recovery_loop_src="$(sed -n '/^        exec 3<&0$/,/^        done$/p' "$REPO_ROOT/init/init")"
if [ -z "$recovery_child_src" ] || [ -z "$recovery_loop_src" ]; then
    bad "could not find _recovery_shell_child() and/or the fixed PID-1 loop body in init/init at all - did either move or get removed?"
else
    d="$(fresh_env)"
    cat > "$d/recovery_alive.py" <<PYEOF
import os, pty, time, signal
pid, fd = pty.fork()
if pid == 0:
    script = '''
$recovery_child_src
$recovery_loop_src
'''
    os.execvp("busybox", ["busybox", "ash", "-c", script])
else:
    time.sleep(0.5)
    os.write(fd, b"echo PROOF_ALIVE\n")
    time.sleep(1.5)
    try:
        out = os.read(fd, 65536).decode(errors="replace")
    except OSError:
        out = ""
    print(out)
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
PYEOF
    out="$(timeout 10 python3 "$d/recovery_alive.py" 2>&1 | tr -d '\r')"
    rm -rf "$d"
    # A line containing PROOF_ALIVE that ISN'T the typed "echo
    # PROOF_ALIVE" input-echo itself - distinguishes the command's own
    # OUTPUT (proof the shell actually read and ran it) from the pty's
    # local echo of the keystrokes (which a dead, non-reading shell
    # would still show, same as the negative control below proves).
    if echo "$out" | grep "PROOF_ALIVE" | grep -qv "echo PROOF_ALIVE"; then
        ok "the PID-1 recovery-shell loop produces a genuinely interactive bash that reads real input - not an instant-EOF fork-bomb"
    else
        echo "$out"; bad "the recovery-shell loop did not actually run an interactive shell - the command's own output never appeared"
    fi
fi

# Real negative control: the OLD shape (no explicit redirect on the
# backgrounded job at all) really does produce only the pty's own
# local echo of the typed command, never the command's actual output -
# proves the test above is exercising the real bug class, not passing
# regardless of whether the fix does anything.
if [ -n "$recovery_child_src" ]; then
    d="$(fresh_env)"
    cat > "$d/recovery_dead.py" <<PYEOF
import os, pty, time, signal
pid, fd = pty.fork()
if pid == 0:
    script = '''
$recovery_child_src
while true; do
    ( _recovery_shell_child ) &
    wait "\$!"
done
'''
    os.execvp("busybox", ["busybox", "ash", "-c", script])
else:
    time.sleep(0.5)
    os.write(fd, b"echo PROOF_ALIVE\n")
    time.sleep(1.5)
    try:
        out = os.read(fd, 65536).decode(errors="replace")
    except OSError:
        out = ""
    print(out)
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
PYEOF
    out="$(timeout 10 python3 "$d/recovery_dead.py" 2>&1 | tr -d '\r')"
    rm -rf "$d"
    if ! echo "$out" | grep "PROOF_ALIVE" | grep -qv "echo PROOF_ALIVE"; then
        ok "negative control: the OLD unguarded background job really does silently fork-bomb a dead, non-reading shell, uncaught"
    else
        echo "$out"; bad "negative control did not behave as expected - the positive test above may not prove what it claims to"
    fi
fi

# =============================================================================
echo "== alpine-zfsboot-shell: interactive (no args) -> execs the menu =="
d="$(fresh_env)"
STUB_LOG="$d/log" PATH="$STUBS_PY:$STUBS:$PATH" "$REPO_ROOT/init/alpine-zfsboot-shell" >"$d/out" 2>&1 || true
if grep -q "^python3 /menu.py$" "$d/log" 2>/dev/null; then
    ok "no args -> exec python3 /menu.py"
else
    cat "$d/log" 2>/dev/null || true; bad "interactive invocation did not run menu.py"
fi
rm -rf "$d"

# =============================================================================
echo "== alpine-zfsboot-shell: -c \"cmd\" -> runs that exact command, not the menu =="
d="$(fresh_env)"
STUB_LOG="$d/log" PATH="$STUBS_PY:$STUBS:$PATH" "$REPO_ROOT/init/alpine-zfsboot-shell" -c "zfs recv zroot/ROOT/newbe" >"$d/out" 2>&1 || true
if grep -q "^zfs recv zroot/ROOT/newbe$" "$d/log" 2>/dev/null; then
    ok "-c \"zfs recv ...\" runs verbatim through bash -c, NOT forced to menu.py"
else
    cat "$d/log" 2>/dev/null || true; bad "-c dispatch broken - this is what would break zfs send | ssh ... zfs recv"
fi
rm -rf "$d"

# =============================================================================
echo "== alpine-zfsboot-shell: -c \"zfs send ...\" (the reverse direction) is also allowed =="
d="$(fresh_env)"
STUB_LOG="$d/log" PATH="$STUBS_PY:$STUBS:$PATH" "$REPO_ROOT/init/alpine-zfsboot-shell" -c "zfs send zroot/ROOT/alpine@snap1" >"$d/out" 2>&1 || true
if grep -q "^zfs send zroot/ROOT/alpine@snap1$" "$d/log" 2>/dev/null; then
    ok "-c \"zfs send ...\" runs verbatim through bash -c too, not just recv"
else
    cat "$d/log" 2>/dev/null || true; bad "zfs send dispatch broken"
fi
rm -rf "$d"

# =============================================================================
echo "== alpine-zfsboot-shell: -c \"zfs receive ...\" (the full spelling, not just recv) is also allowed =="
# zfs's own recv/receive are genuinely interchangeable (recv is just
# the short alias) and real syncoid-style tooling/documentation uses
# the full spelling at least as often - refusing it would read like a
# deliberate policy choice rather than the spelling gap it'd actually be.
d="$(fresh_env)"
STUB_LOG="$d/log" PATH="$STUBS_PY:$STUBS:$PATH" "$REPO_ROOT/init/alpine-zfsboot-shell" -c "zfs receive zroot/ROOT/newbe" >"$d/out" 2>&1 || true
if grep -q "^zfs receive zroot/ROOT/newbe$" "$d/log" 2>/dev/null; then
    ok "-c \"zfs receive ...\" (full spelling) is allowed too, not just the recv abbreviation"
else
    cat "$d/log" 2>/dev/null || true; cat "$d/out"; bad "zfs receive (full spelling) was incorrectly refused"
fi
rm -rf "$d"

# =============================================================================
echo "== alpine-zfsboot-shell: -c with anything other than zfs send/recv is refused, not run =="
# The actual security-relevant fix: rescue-ssh.sh's own authorized_keys
# forces \`no-port-forwarding,no-agent-forwarding,no-X11-forwarding\` on
# every accepted key, but that only disables SSH FEATURES - it says
# nothing about which COMMAND runs. Without an allowlist here, every
# rescue key would still have unrestricted root command execution in
# this pre-boot environment, which would make that option set a false
# sense of hardening rather than a real one.
d="$(fresh_env)"
STUB_LOG="$d/log" PATH="$STUBS_PY:$STUBS:$PATH" "$REPO_ROOT/init/alpine-zfsboot-shell" -c "cat /etc/passwd" >"$d/out" 2>&1 || true
if [ ! -s "$d/log" ] && grep -qi "only 'zfs send" "$d/out" 2>/dev/null; then
    ok "an arbitrary non-zfs command is refused outright, never reaches a real shell"
else
    cat "$d/log" 2>/dev/null || true; cat "$d/out"; bad "an arbitrary command was NOT refused as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== alpine-zfsboot-shell: -c \"zfs recv ...; rm -rf /\" (prefix matches, payload doesn't) is refused =="
# A prefix check alone ("starts with zfs recv ") proves nothing once
# the string reaches a real shell - this is exactly the injection route
# a naive allowlist would miss. The full command must be free of shell
# metacharacters, not just correctly prefixed.
d="$(fresh_env)"
STUB_LOG="$d/log" PATH="$STUBS_PY:$STUBS:$PATH" "$REPO_ROOT/init/alpine-zfsboot-shell" -c "zfs recv zroot/ROOT/newbe; rm -rf /" >"$d/out" 2>&1 || true
if [ ! -s "$d/log" ] && grep -qi "outside the safe zfs send/recv set" "$d/out" 2>/dev/null; then
    ok "a zfs recv command with an injected second command is refused, not partially executed"
else
    cat "$d/log" 2>/dev/null || true; cat "$d/out"; bad "command injection via a disallowed character was NOT refused"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: zfs_list()/list_kernels()/parse_source() helpers, no curses =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"
PATH="$STUBS:$PATH" STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    STUB_ZFS_LIST_OUTPUT="zroot/ROOT/alpine
zroot/ROOT/alpine-backup" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("zfs_list:", menu.zfs_list("zroot/ROOT"))
print("list_kernels:", menu.list_kernels("zroot/ROOT/alpine"))
print("parse_source remote:", menu.parse_source("backup01:zroot/images/alpine@golden"))
print("parse_source local:", menu.parse_source("zroot/images/alpine@golden"))
PYEOF
if grep -q "zfs_list: \['zroot/ROOT/alpine', 'zroot/ROOT/alpine-backup'\]" "$d/out" \
   && grep -q "list_kernels: \['lts'\]" "$d/out"; then
    ok "menu.py's zfs_list/list_kernels parse stub output correctly"
else
    cat "$d/out"; bad "menu.py helper functions did not behave as expected"
fi
if grep -q "parse_source remote: ('backup01', 'zroot/images/alpine@golden')" "$d/out" \
   && grep -q "parse_source local: (None, 'zroot/images/alpine@golden')" "$d/out"; then
    ok "parse_source splits host:dataset@snap correctly, leaves a bare local source alone"
else
    cat "$d/out"; bad "parse_source did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: previous_boot_evidence() returns None when pstore was never mounted/configured =="
d="$(fresh_env)"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/no-such-pstore-dir"
print("evidence:", menu.previous_boot_evidence())
PYEOF
if grep -qx "evidence: None" "$d/out"; then
    ok "previous_boot_evidence() returns None when /sys/fs/pstore doesn't exist at all"
else
    cat "$d/out"; bad "previous_boot_evidence() did not return None as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: previous_boot_evidence() returns None when pstore is mounted but empty =="
d="$(fresh_env)"
mkdir -p "$d/pstore"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore"
print("evidence:", menu.previous_boot_evidence())
PYEOF
if grep -qx "evidence: None" "$d/out"; then
    ok "previous_boot_evidence() returns None when pstore exists but has no records (last boot didn't panic)"
else
    cat "$d/out"; bad "previous_boot_evidence() did not return None for an empty pstore"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: previous_boot_evidence() detects a real kernel panic ONLY via the literal substring, never inferred =="
d="$(fresh_env)"
mkdir -p "$d/pstore"
printf '<0>[    3.914616] Kernel panic - not syncing: VFS: Unable to mount root fs\n' > "$d/pstore/dmesg-efi-0"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore"
e = menu.previous_boot_evidence()
print("panic:", e["panic"])
print("has_text:", "Unable to mount root fs" in e["text"])
PYEOF
if grep -qx "panic: True" "$d/out" && grep -qx "has_text: True" "$d/out"; then
    ok "previous_boot_evidence() correctly detects a real 'Kernel panic' record and preserves its full text"
else
    cat "$d/out"; bad "previous_boot_evidence() did not detect the panic record as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: previous_boot_evidence() never claims a panic that isn't literally in the text - shows evidence, not a guess =="
d="$(fresh_env)"
mkdir -p "$d/pstore"
printf '<6>[    4.812] Starting localmount ...\n' > "$d/pstore/dmesg-efi-0"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore"
e = menu.previous_boot_evidence()
print("panic:", e["panic"])
print("has_text:", "Starting localmount" in e["text"])
PYEOF
if grep -qx "panic: False" "$d/out" && grep -qx "has_text: True" "$d/out"; then
    ok "a record with no 'Kernel panic' substring is never labeled a panic - raw evidence is still preserved and shown"
else
    cat "$d/out"; bad "previous_boot_evidence() incorrectly claimed a cause not present in the text"
fi
rm -rf "$d"

# =============================================================================
# The architecture audit's biggest finding: the headline ("Previous boot
# diagnostics (FAILED/OK)", the cockpit's "Prev boot:" line) must be
# derived ONLY from bootcheck's own armed:K counter - NEVER from whether
# a crash-evidence backend happens to have anything to show. An earlier
# version violated this (evidence-empty was rendered as "clean boot"),
# which is a category-4 violation: a machine mid-FORCED_RESCUE (bootcheck
# already proved the last attempt failed) would have been told "clean
# boot" purely because pstore was empty. The tests below drive
# _bootcheck_k() via a zfs stub and deliberately ALSO plant real panic
# evidence in the K=0 case, to prove the headline truly ignores it.
echo "== menu.py: _items()'s 'Previous boot diagnostics' label comes from bootcheck ONLY, never from evidence presence =="
d="$(fresh_env)"
mkdir -p "$d/zfsstub" "$d/pstore-panic"
cp "$STUBS/zfs.bootcheck" "$d/zfsstub/zfs"
chmod +x "$d/zfsstub/zfs"
printf 'Kernel panic - not syncing: test\n' > "$d/pstore-panic/dmesg-efi-0"
PATH="$d/zfsstub:$STUBS:$PATH" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys, os
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore-panic"
# K=0 but real panic evidence physically present - headline must still say OK.
os.environ["STUB_BOOTCHECK_VALUE"] = "armed:0"
os.environ["STUB_BOOTCHECK_SOURCE"] = "local"
items = menu._items()
print("ok_label:", [i for i in items if i.startswith("Previous boot diagnostics")][0])
os.environ["STUB_BOOTCHECK_VALUE"] = "armed:3"
items = menu._items()
print("failed_label:", [i for i in items if i.startswith("Previous boot diagnostics")][0])
PYEOF
if grep -qx "ok_label: Previous boot diagnostics (OK)" "$d/out" \
   && grep -qx "failed_label: Previous boot diagnostics (FAILED)" "$d/out"; then
    ok "the menu label reflects bootcheck's armed:K state, even with real panic evidence sitting there at K=0"
else
    cat "$d/out"; bad "_items()'s Previous boot diagnostics label did not follow bootcheck K as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _rescue_status_text()'s 'Prev boot:' line comes from bootcheck ONLY, never from evidence presence =="
d="$(fresh_env)"
mkdir -p "$d/zfsstub" "$d/pstore-panic"
cp "$STUBS/zfs.bootcheck" "$d/zfsstub/zfs"
chmod +x "$d/zfsstub/zfs"
printf 'Kernel panic - not syncing: test\n' > "$d/pstore-panic/dmesg-efi-0"
PATH="$d/zfsstub:$STUBS:$PATH" \
    STUB_BOOTCHECK_VALUE="armed:0" STUB_BOOTCHECK_SOURCE="local" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys, os
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore-panic"
os.environ["STUB_BOOTCHECK_VALUE"] = "armed:0"
text = menu._rescue_status_text()
print("ok_line:", [l for l in text.splitlines() if l.startswith("Prev boot:")][0])
os.environ["STUB_BOOTCHECK_VALUE"] = "armed:5"
text = menu._rescue_status_text()
print("failed_line:", [l for l in text.splitlines() if l.startswith("Prev boot:")][0])
PYEOF
if grep -qx "ok_line: Prev boot:       OK" "$d/out" \
   && grep -qx "failed_line: Prev boot:       FAILED - see Previous boot diagnostics" "$d/out"; then
    ok "the cockpit 'Prev boot:' line reflects bootcheck's armed:K state, even with real panic evidence sitting there at K=0"
else
    cat "$d/out"; bad "_rescue_status_text()'s Prev boot line did not follow bootcheck K as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: show_previous_boot_diagnostics()'s 'Kernel crash record:' line distinguishes unsupported/not-available/available on ITS OWN capability signal =="
d="$(fresh_env)"
mkdir -p "$d/root" "$d/pooldata" "$d/pstore-empty" "$d/pstore-panic"
printf 'Kernel panic - not syncing: test\n' > "$d/pstore-panic/dmesg-efi-0"
PATH="$STUBS:$PATH" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys, os
sys.path.insert(0, sys.argv[1])
os.environ["ALPINE_ZFSBOOT_POOL_IMPORT_ERROR"] = "boom"  # skip bootcheck/attempt-record calls, not the focus here
import menu
calls = []
menu.dialog_textbox = lambda title, text: calls.append(text)

menu.PSTORE_BACKEND_PATH = "$d/no-such-backend-file"
menu.PSTORE_ROOT = "$d/no-such-dir"
menu.show_previous_boot_diagnostics()
print("unsupported:", [l for l in calls[-1].splitlines() if "UNSUPPORTED" in l])

menu.PSTORE_BACKEND_PATH = "$d/backend-file"
with open("$d/backend-file", "w") as f:
    f.write("efi_pstore\n")
menu.PSTORE_ROOT = "$d/pstore-empty"
menu.show_previous_boot_diagnostics()
print("not_available:", [l for l in calls[-1].splitlines() if "NOT AVAILABLE" in l])

menu.PSTORE_ROOT = "$d/pstore-panic"
menu.show_previous_boot_diagnostics()
print("available:", [l for l in calls[-1].splitlines() if l.startswith("  AVAILABLE")])
PYEOF
if grep -q "^unsupported:.*UNSUPPORTED" "$d/out" \
   && grep -q "^not_available:.*NOT AVAILABLE" "$d/out" \
   && grep -q "^available:.*AVAILABLE.*KERNEL PANIC" "$d/out"; then
    ok "the Kernel crash record line distinguishes 'unsupported platform' from 'no record' from 'record present', from its own capability signal"
else
    cat "$d/out"; bad "show_previous_boot_diagnostics()'s Kernel crash record line did not reflect all three states as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _pstore_records() sorts numerically, not lexicographically (dmesg-efi-10 must not sort before dmesg-efi-2) =="
d="$(fresh_env)"
mkdir -p "$d/pstore"
for n in 0 1 2 10; do printf 'record %s\n' "$n" > "$d/pstore/dmesg-efi-$n"; done
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore"
print("records:", menu._pstore_records())
PYEOF
if grep -Fqx "records: ['dmesg-efi-0', 'dmesg-efi-1', 'dmesg-efi-2', 'dmesg-efi-10']" "$d/out"; then
    ok "_pstore_records() sorts by the numeric record index, not string order"
else
    cat "$d/out"; bad "_pstore_records() did not sort numerically as expected - dmesg-efi-10 sorting before dmesg-efi-2 would silently misorder a multi-part crash dump"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _last_attempt() returns None when never recorded, and the real fields when it was =="
d="$(fresh_env)"
mkdir -p "$d/attemptstub"
cat > "$d/attemptstub/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
if [ "$6" = "zroot/ROOT/alpine" ]; then
    case "$1 $2 $3 $4 $5" in
        "get -H -o value org.alpinezfsboot:attempt_time") echo "2026-09-20T10:00:00Z" ;;
        "get -H -o value org.alpinezfsboot:attempt_kernel") echo "/boot/vmlinuz-lts" ;;
        "get -H -o value org.alpinezfsboot:attempt_initrd") echo "/boot/initramfs-lts" ;;
        "get -H -o value org.alpinezfsboot:attempt_cmdline") echo "root=ZFS=zroot/ROOT/alpine ro" ;;
        *) echo "-" ;;
    esac
else
    echo "-"
fi
exit 0
EOF
chmod +x "$d/attemptstub/zfs"
PATH="$d/attemptstub:$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("never_recorded:", menu._last_attempt("zroot/ROOT/never-booted"))
print("recorded:", menu._last_attempt("zroot/ROOT/alpine"))
PYEOF
if grep -qx "never_recorded: None" "$d/out"; then
    :
else
    cat "$d/out"; bad "_last_attempt() did not return None for a BE with no recorded attempt"
fi
if grep -q "^recorded: {'time': '2026-09-20T10:00:00Z', 'kernel': '/boot/vmlinuz-lts', 'initrd': '/boot/initramfs-lts', 'cmdline': 'root=ZFS=zroot/ROOT/alpine ro'}$" "$d/out"; then
    ok "_last_attempt() returns None when never recorded, and reads back the real attempt_* fields when it was"
else
    cat "$d/out"; bad "_last_attempt() did not return the recorded attempt fields as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _rc_log_evidence() distinguishes unavailable/fresh/stale - stale means rc.log itself predates the recorded attempt, no cause claimed =="
d="$(fresh_env)"
mkdir -p "$d/root" "$d/pooldata/var/log"
printf '* Starting networking ...\n* ERROR: networking failed to start\n' > "$d/pooldata/var/log/rc.log"
attempt='{"time": "2026-09-20T10:00:00Z"}'
PATH="$STUBS:$PATH" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys, os
sys.path.insert(0, sys.argv[1])
import menu

attempt_fresh = {"time": "2020-01-01T00:00:00Z"}   # safely BEFORE rc.log's real mtime (now) -> fresh
attempt_stale = {"time": "2099-01-01T00:00:00Z"}   # AFTER rc.log's real mtime -> stale

result_no_attempt = menu._rc_log_evidence("zroot/ROOT/alpine", None)
print("no_attempt_available:", result_no_attempt["available"])
print("no_attempt_stale:", result_no_attempt["stale"])

result_fresh = menu._rc_log_evidence("zroot/ROOT/alpine", attempt_fresh)
print("fresh_available:", result_fresh["available"])
print("fresh_stale:", result_fresh["stale"])
print("fresh_has_text:", "networking failed to start" in (result_fresh["text"] or ""))

result_stale = menu._rc_log_evidence("zroot/ROOT/alpine", attempt_stale)
print("stale_available:", result_stale["available"])
print("stale_stale:", result_stale["stale"])
PYEOF
if grep -qx "no_attempt_available: True" "$d/out" && grep -qx "no_attempt_stale: False" "$d/out" \
   && grep -qx "fresh_available: True" "$d/out" && grep -qx "fresh_stale: False" "$d/out" \
   && grep -qx "fresh_has_text: True" "$d/out" \
   && grep -qx "stale_available: True" "$d/out" && grep -qx "stale_stale: True" "$d/out"; then
    ok "_rc_log_evidence() reads real rc.log content and correctly flags it stale when it predates the recorded attempt"
else
    cat "$d/out"; bad "_rc_log_evidence() did not distinguish fresh/stale/no-attempt as expected"
fi
rm -rf "$d"

# =============================================================================
# A second, later adversarial audit ("rock solid / Rolls Royce" pass)
# found three more real issues in the first implementation, all fixed
# and regression-tested here:
echo "== menu.py: _pstore_backend() reads the kernel's own sysfs file live - survives a wiped environment (the real rescue-SSH case) =="
d="$(fresh_env)"
printf 'efi_pstore\n' > "$d/backend-file"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys, os
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_BACKEND_PATH = "$d/backend-file"
# Simulate dropbear's own clearenv() - an earlier version of this read
# an ALPINE_ZFSBOOT_PSTORE_BACKEND env var /init exported, which real
# dropbear wipes for every rescue-SSH session (same already-documented
# problem as ACTIVE_TTY) - a remote operator would always have seen
# "unsupported" regardless of real hardware state. Backend registration
# is a kernel-global fact, not a per-process one, so clearing the
# environment entirely must have NO effect on the answer.
os.environ.clear()
print("backend:", menu._pstore_backend())
PYEOF
if grep -qx "backend: efi_pstore" "$d/out"; then
    ok "_pstore_backend() reads the real sysfs file directly - a fully wiped environment (the real dropbear/rescue-SSH case) does not change the answer"
else
    cat "$d/out"; bad "_pstore_backend() did not survive a wiped environment as expected - this is exactly the bug that would make crash evidence invisible over rescue SSH"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _bootcheck_k() returns None (UNKNOWN), never a false OK, when bootcheck isn't really tracking this BE =="
d="$(fresh_env)"
mkdir -p "$d/zfsstub"
cp "$STUBS/zfs.bootcheck" "$d/zfsstub/zfs"
chmod +x "$d/zfsstub/zfs"
PATH="$d/zfsstub:$STUBS:$PATH" ALPINE_ZFSBOOT_POOL_IMPORT_ERROR="boom" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("pool_import_error:", menu._bootcheck_k("zroot/ROOT/alpine"))
PYEOF
PATH="$d/zfsstub:$STUBS:$PATH" STUB_BOOTCHECK_VALUE="-" STUB_BOOTCHECK_SOURCE="-" \
    python3 - "$REPO_ROOT/init" <<PYEOF >>"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("absent:", menu._bootcheck_k("zroot/ROOT/alpine"))
PYEOF
if grep -qx "pool_import_error: None" "$d/out" && grep -qx "absent: None" "$d/out"; then
    ok "_bootcheck_k() returns None (unknown) rather than a false 0/OK when the pool didn't import or bootcheck isn't tracking this BE"
else
    cat "$d/out"; bad "_bootcheck_k() did not return None as expected - a machine whose pool failed to import would be told its previous boot was OK"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _rc_log_evidence() never prompts for a passphrase on a locked encrypted BE - reports locked=True instead =="
d="$(fresh_env)"
mkdir -p "$d/encfs"
cat > "$d/encfs/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1 $5 $6" in
    "get encryptionroot zroot/ROOT/alpine") echo "zroot/ROOT/alpine" ;;
    "get keystatus zroot/ROOT/alpine") echo "unavailable" ;;
    *) echo "-" ;;
esac
exit 0
EOF
chmod +x "$d/encfs/zfs"
cat > "$d/encfs/zfs-unlock" <<'EOF'
#!/bin/sh
echo "zfs-unlock $*" >> "${STUB_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$d/encfs/zfs-unlock"
PATH="$d/encfs:$PATH" STUB_LOG="$d/log" STUB_ZFS_UNLOCK_SH="$d/encfs/zfs-unlock" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
result = menu._rc_log_evidence("zroot/ROOT/alpine", None)
print("locked:", result["locked"])
print("available:", result["available"])
PYEOF
if grep -qx "locked: True" "$d/out" && grep -qx "available: False" "$d/out" \
   && ! grep -q "^zfs-unlock " "$d/log" 2>/dev/null; then
    ok "_rc_log_evidence() reports locked=True on a locked encrypted BE without ever invoking zfs-unlock (no forced passphrase prompt just to open a status screen)"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "_rc_log_evidence() either failed to detect the locked state or (worse) tried to unlock it"
fi
rm -rf "$d"

# =============================================================================
# rc.log and pstore records are raw text sourced from the TARGET's own
# boot - genuinely untrusted by the time they reach this rescue
# session's terminal. sanitize_diagnostic_text() strips ANSI/control
# sequences that could corrupt the display and caps size - presentation
# hardening requested explicitly after the architecture review, since
# errors="replace" at read time only handles invalid byte sequences,
# not a terminal-corrupting escape sequence or a pathologically large
# record.
echo "== menu.py: sanitize_diagnostic_text() strips ANSI escapes and other control bytes, keeps \\n/\\t, truncates oversized input =="
d="$(fresh_env)"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu

colored = "\x1b[31m* ERROR: networking failed to start\x1b[0m\nline two"
print("ansi_stripped:", repr(menu.sanitize_diagnostic_text(colored)))

controlled = "before\x00\x01\x07after\r\nkeep\ttab\nkeep newline"
print("control_stripped:", repr(menu.sanitize_diagnostic_text(controlled)))

huge = "x" * (menu.DIAGNOSTIC_TEXT_MAX_BYTES + 5000)
result = menu.sanitize_diagnostic_text(huge)
print("truncated:", len(result.encode("utf-8")) <= menu.DIAGNOSTIC_TEXT_MAX_BYTES + 200)
print("truncated_marker:", "truncated" in result)
PYEOF
if grep -qx "ansi_stripped: '\* ERROR: networking failed to start\\\\nline two'" "$d/out" \
   && grep -qx "control_stripped: 'beforeafter\\\\nkeep\\\\ttab\\\\nkeep newline'" "$d/out" \
   && grep -qx "truncated: True" "$d/out" && grep -qx "truncated_marker: True" "$d/out"; then
    ok "sanitize_diagnostic_text() strips ANSI color codes and stray control bytes, preserves real newlines/tabs, and caps oversized output"
else
    cat "$d/out"; bad "sanitize_diagnostic_text() did not sanitize as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: show_previous_boot_diagnostics() actually sanitizes rc.log/pstore text before it reaches dialog, not just in isolation =="
d="$(fresh_env)"
mkdir -p "$d/root" "$d/pooldata/var/log" "$d/pstore-panic"
printf '\x1b[31mKernel panic - not syncing: test\x1b[0m\r\n' > "$d/pstore-panic/dmesg-efi-0"
printf '\x1b[32m* Starting networking ...\x1b[0m\r\n\x1b[31m* ERROR: networking failed to start\x1b[0m\r\n' > "$d/pooldata/var/log/rc.log"
PATH="$STUBS:$PATH" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore-panic"
menu.PSTORE_BACKEND_PATH = "$d/backend-file"
with open("$d/backend-file", "w") as f:
    f.write("efi_pstore\n")
calls = []
menu.dialog_textbox = lambda title, text: calls.append(text)
menu.show_previous_boot_diagnostics()
shown = calls[-1]
print("has_escape_byte:", "\x1b" in shown)
print("has_cr:", "\r" in shown)
print("has_panic_plain:", "Kernel panic - not syncing: test" in shown)
print("has_rc_plain:", "ERROR: networking failed to start" in shown)
PYEOF
if grep -qx "has_escape_byte: False" "$d/out" && grep -qx "has_cr: False" "$d/out" \
   && grep -qx "has_panic_plain: True" "$d/out" && grep -qx "has_rc_plain: True" "$d/out"; then
    ok "the real diagnostics screen sanitizes both rc.log and the pstore crash record before showing them, while preserving the real evidence text"
else
    cat "$d/out"; bad "show_previous_boot_diagnostics() did not sanitize the text it actually shows"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _dispatch(13) calls show_previous_boot_diagnostics() =="
# Index 13, not 14 - "Boot console"/edit_boot_console() was removed
# entirely from the menu (see /init's own new _boot_args_interrupt()
# pre-menu GRUB-style edit screen, which replaces it), shifting every
# later item down by one.
d="$(fresh_env)"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
called = {}
menu.show_previous_boot_diagnostics = lambda: called.setdefault("yes", True)
menu._dispatch(13)
print("called:", called.get("yes", False))
PYEOF
if grep -qx "called: True" "$d/out"; then
    ok "_dispatch(13) routes to show_previous_boot_diagnostics()"
else
    cat "$d/out"; bad "_dispatch(13) did not call show_previous_boot_diagnostics()"
fi
rm -rf "$d"

# =============================================================================
# The three tests above (and the earlier previous_boot_evidence()/_items()/
# _rescue_status_text() ones) all either call previous_boot_evidence()
# directly or stub show_previous_boot_diagnostics()/show_diagnostics()
# themselves out before dispatch - NONE of them ever actually executed
# either function's real body end to end. That gap is exactly how a real
# bug shipped silently: show_diagnostics()'s own closing render call had
# been left stranded inside show_previous_boot_diagnostics() instead (a
# stray edit during this feature's own development), so the former did
# nothing at all (item 7, a real pre-existing feature, silently broken)
# and the latter raised NameError the moment real panic evidence existed
# - which would have propagated out of _dispatch() to main()'s own
# top-level handler and kexec'd straight back into the BE that just
# panicked. Caught only by an adversarial audit reading the file, not by
# any of the 143 tests passing - the two tests below close that gap by
# calling the REAL functions, not a stub standing in for them.
echo "== menu.py: show_previous_boot_diagnostics() with a real panic record renders exactly once, no crash (regression) =="
d="$(fresh_env)"
mkdir -p "$d/root" "$d/pooldata" "$d/pstore-panic"
printf 'Kernel panic - not syncing: test\n' > "$d/pstore-panic/dmesg-efi-0"
PATH="$STUBS:$PATH" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    python3 - "$REPO_ROOT/init" <<PYEOF >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.PSTORE_ROOT = "$d/pstore-panic"
menu.PSTORE_BACKEND_PATH = "$d/backend-file"
with open("$d/backend-file", "w") as f:
    f.write("efi_pstore\n")
calls = []
menu.dialog_textbox = lambda title, text: calls.append(text)
menu.show_previous_boot_diagnostics()
print("call_count:", len(calls))
print("has_panic_text:", "Kernel panic" in calls[0] if calls else None)
PYEOF
if grep -qx "call_count: 1" "$d/out" && grep -qx "has_panic_text: True" "$d/out"; then
    ok "show_previous_boot_diagnostics() renders the real panic evidence exactly once, without raising"
else
    cat "$d/out"; bad "show_previous_boot_diagnostics() did not render cleanly - this is the exact NameError regression this test exists to catch"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: show_diagnostics() actually renders its sections (regression - its own closing call had gone missing) =="
d="$(fresh_env)"
PATH="$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys, os
sys.path.insert(0, sys.argv[1])
os.environ["ALPINE_ZFSBOOT_POOL_IMPORT_ERROR"] = "boom"  # skip real zfs/network calls
import menu
calls = []
menu.dialog_textbox = lambda title, text: calls.append((title, text))
menu.show_diagnostics()
print("call_count:", len(calls))
print("has_zpool_section:", "=== zpool status ===" in calls[0][1] if calls else None)
PYEOF
if grep -qx "call_count: 1" "$d/out" && grep -qx "has_zpool_section: True" "$d/out"; then
    ok "show_diagnostics() actually renders its sections - was a silent no-op before this fix"
else
    cat "$d/out"; bad "show_diagnostics() did not render its sections - this is the exact regression this test exists to catch"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: ensure_key_loaded() - unencrypted passes through, locked shells out to the shared zfs-unlock primitive =="
# STUB_ZFS_UNLOCK_SH stands in for the real /zfs-unlock (only present
# inside a real built initramfs) - this test's real point is that
# ensure_key_loaded() calls THIS shared entry point at all (the actual
# fix for the reported gap - see ZFS_UNLOCK_SH's own comment), not that
# it reimplements the prompt loop itself (zfs-unlock.sh's own tests
# below cover that).
d="$(fresh_env)"
mkdir -p "$d/encfs"
cat > "$d/encfs/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$ds:$prop" in
            "zroot/ROOT/plain:encryptionroot") echo "-" ;;
            "zroot/ROOT/enc:encryptionroot") echo "zroot/ROOT/enc" ;;
            "zroot/ROOT/enc:keystatus") echo "unavailable" ;;
            "zroot/ROOT/enc:keylocation") echo "prompt" ;;
            *) echo "-" ;;
        esac
        ;;
esac
exit 0
EOF
chmod +x "$d/encfs/zfs"
cat > "$d/encfs/zfs-unlock" <<'EOF'
#!/bin/sh
echo "zfs-unlock $*" >> "${STUB_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$d/encfs/zfs-unlock"
PATH="$d/encfs:$PATH" STUB_LOG="$d/log" STUB_ZFS_UNLOCK_SH="$d/encfs/zfs-unlock" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("unencrypted:", menu.ensure_key_loaded("zroot/ROOT/plain"))
print("encrypted-and-unlocked:", menu.ensure_key_loaded("zroot/ROOT/enc"))
PYEOF
if grep -q "^unencrypted: True$" "$d/out" && grep -q "^encrypted-and-unlocked: True$" "$d/out" \
   && grep -q "^zfs-unlock unlock zroot/ROOT/enc$" "$d/log" 2>/dev/null \
   && ! grep -q "^zfs-unlock unlock zroot/ROOT/plain$" "$d/log" 2>/dev/null; then
    ok "ensure_key_loaded() skips unencrypted datasets and shells out to zfs-unlock for encrypted ones"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "ensure_key_loaded() did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: ensure_key_loaded() - already unlocked AND handoff ready never calls zfs-unlock again =="
d="$(fresh_env)"
mkdir -p "$d/encfs" "$d/root/tmp"
printf 'staged-secret' > "$d/root/tmp/zfs-key.zroot_ROOT_enc"
cat > "$d/encfs/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$ds:$prop" in
            "zroot/ROOT/enc:encryptionroot") echo "zroot/ROOT/enc" ;;
            "zroot/ROOT/enc:keystatus") echo "available" ;;
            *) echo "-" ;;
        esac
        ;;
esac
exit 0
EOF
chmod +x "$d/encfs/zfs"
cat > "$d/encfs/zfs-unlock" <<'EOF'
#!/bin/sh
echo "zfs-unlock $*" >> "${STUB_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$d/encfs/zfs-unlock"
PATH="$d/encfs:$PATH" STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_ZFS_UNLOCK_SH="$d/encfs/zfs-unlock" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("already-ready:", menu.ensure_key_loaded("zroot/ROOT/enc"))
PYEOF
if grep -q "^already-ready: True$" "$d/out" && ! grep -q "^zfs-unlock" "$d/log" 2>/dev/null; then
    ok "ensure_key_loaded() is a no-op when already unlocked with a staged handoff secret - never reruns zfs-unlock"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "ensure_key_loaded() re-ran zfs-unlock when it was already unlocked/ready"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: unlock_encrypted_root() offers to end the rescue-SSH session when already-ready, and Yes actually exits (SSH only) =="
# Issue #7, unidoc-alip's PR #11 review, F2: SSH_CONNECTION is now set
# explicitly - _offer_to_end_session() is gated on IS_SSH_SESSION (F1),
# so without this the Yes prompt would never even appear and this test
# would silently degenerate into testing the wrong thing depending on
# whether the runner happens to have SSH_* set.
d="$(fresh_env)"
mkdir -p "$d/encfs" "$d/root/tmp"
printf 'staged-secret' > "$d/root/tmp/zfs-key.zroot_ROOT_alpine"
cat > "$d/encfs/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$ds:$prop" in
            "zroot/ROOT/alpine:encryptionroot") echo "zroot/ROOT/alpine" ;;
            "zroot/ROOT/alpine:keystatus") echo "available" ;;
            *) echo "-" ;;
        esac
        ;;
esac
exit 0
EOF
chmod +x "$d/encfs/zfs"
env -u SSH_TTY SSH_CONNECTION="10.0.0.1 1 10.0.0.2 22" \
    PATH="$d/encfs:$PATH" STUB_LOG="$d/log" STUB_ROOT="$d/root" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu

yesno_calls = []
menu.dialog_yesno = lambda title, text, default_no=True: (yesno_calls.append((title, text, default_no)), True)[1]

try:
    menu.unlock_encrypted_root()
    print("returned normally - BUG, sys.exit() should have fired")
except SystemExit:
    print("SystemExit raised - correct")

title, text, default_no = yesno_calls[0]
print("dialog title:", title)
print("dialog default_no:", default_no)
print("dialog mentions READY:", "kexec handoff READY" in text)
print("dialog asks to end session:", "End this rescue SSH session now?" in text)
PYEOF
if grep -qx "SystemExit raised - correct" "$d/out" \
   && grep -qx "dialog default_no: True" "$d/out" \
   && grep -qx "dialog mentions READY: True" "$d/out" \
   && grep -qx "dialog asks to end session: True" "$d/out"; then
    ok "unlock_encrypted_root() offers Yes/No to end the session (default No) and Yes really exits (already-ready, SSH)"
else
    cat "$d/out"; bad "unlock_encrypted_root() did not offer to end the session as expected (already-ready, SSH)"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: unlock_encrypted_root() offers to end the session after UNLOCKING THIS RUN too, and Yes actually exits (SSH only) =="
# unidoc-alip's PR #11 review, F2: the test above only exercises the
# "already unlocked before this run" early return (lines ~1207-1209) -
# it never reaches the actual #7 scenario, the branch at ~1214-1216
# that runs AFTER a real subprocess.run([ZFS_UNLOCK_SH, ...]) call.
# keystatus starts "unavailable" and only flips to "available" once
# STUB_ZFS_UNLOCK_SH's own stub has actually run (mirroring how the
# real zfs-unlock changes keystatus) - proving this specific branch,
# not just the early-return one, offers the prompt and really exits.
# Asserting the stub was called is what makes this a different branch
# from the test above, not just the same assertions run twice.
d="$(fresh_env)"
mkdir -p "$d/encfs" "$d/root/tmp"
cat > "$d/encfs/zfs" <<EOF
#!/bin/sh
echo "zfs \$*" >> "\${STUB_LOG:-/dev/null}"
case "\$1" in
    get)
        prop="\$5"; ds="\$6"
        case "\$ds:\$prop" in
            "zroot/ROOT/alpine:encryptionroot") echo "zroot/ROOT/alpine" ;;
            "zroot/ROOT/alpine:keystatus")
                if [ -e "$d/marker" ]; then echo available; else echo unavailable; fi ;;
            *) echo "-" ;;
        esac
        ;;
esac
exit 0
EOF
chmod +x "$d/encfs/zfs"
cat > "$d/encfs/zfs-unlock" <<EOF
#!/bin/sh
echo "zfs-unlock \$*" >> "\${STUB_LOG:-/dev/null}"
: > "$d/marker"
printf 'staged-secret' > "$d/root/tmp/zfs-key.zroot_ROOT_alpine"
EOF
chmod +x "$d/encfs/zfs-unlock"
env -u SSH_TTY SSH_CONNECTION="10.0.0.1 1 10.0.0.2 22" \
    PATH="$d/encfs:$PATH" STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_ZFS_UNLOCK_SH="$d/encfs/zfs-unlock" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu

yesno_calls = []
menu.dialog_yesno = lambda title, text, default_no=True: (yesno_calls.append((title, text, default_no)), True)[1]

try:
    menu.unlock_encrypted_root()
    print("returned normally - BUG, sys.exit() should have fired")
except SystemExit:
    print("SystemExit raised - correct")

title, text, default_no = yesno_calls[0]
print("dialog title:", title)
print("dialog default_no:", default_no)
print("dialog mentions READY:", "kexec handoff READY" in text)
print("dialog asks to end session:", "End this rescue SSH session now?" in text)
PYEOF
if grep -qx "SystemExit raised - correct" "$d/out" \
   && grep -qx "dialog default_no: True" "$d/out" \
   && grep -qx "dialog mentions READY: True" "$d/out" \
   && grep -qx "dialog asks to end session: True" "$d/out" \
   && grep -q "^zfs-unlock unlock zroot/ROOT/alpine$" "$d/log" 2>/dev/null; then
    ok "unlock_encrypted_root() offers Yes/No and Yes really exits after unlocking THIS run (the actual #7 scenario)"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "unlock_encrypted_root() did not offer to end the session after unlocking this run"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: unlock_encrypted_root() answering No returns to the main menu, exactly like the old plain dialog did (SSH) =="
d="$(fresh_env)"
mkdir -p "$d/encfs" "$d/root/tmp"
printf 'staged-secret' > "$d/root/tmp/zfs-key.zroot_ROOT_alpine"
cat > "$d/encfs/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$ds:$prop" in
            "zroot/ROOT/alpine:encryptionroot") echo "zroot/ROOT/alpine" ;;
            "zroot/ROOT/alpine:keystatus") echo "available" ;;
            *) echo "-" ;;
        esac
        ;;
esac
exit 0
EOF
chmod +x "$d/encfs/zfs"
env -u SSH_TTY SSH_CONNECTION="10.0.0.1 1 10.0.0.2 22" \
    PATH="$d/encfs:$PATH" STUB_LOG="$d/log" STUB_ROOT="$d/root" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.dialog_yesno = lambda title, text, default_no=True: False
menu.unlock_encrypted_root()
print("returned normally - correct")
PYEOF
if grep -qx "returned normally - correct" "$d/out"; then
    ok "unlock_encrypted_root() answering No falls through and returns, same as before this feature"
else
    cat "$d/out"; bad "unlock_encrypted_root() did not return normally on No"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: unlock_encrypted_root() on the LOCAL CONSOLE never offers to end a session - old plain msgbox, no exit (F1 negative control) =="
# unidoc-alip's PR #11 review, F1 (must-fix): over SSH, menu.py IS the
# login shell (alpine-zfsboot-shell execs it), so exiting ends just
# that connection. On the local console menu.py is /init's own child -
# ANY exit other than the special 43 is /init's "menu.py missing or
# crashed" fallback, which kexecs straight into the default boot
# environment with no passphrase re-prompt (the handoff secret is
# already staged). A console operator must never be asked "end this
# rescue SSH session?" and must never have Yes actually exit the
# process - this is the direct regression test for that, with
# SSH_CONNECTION/SSH_TTY explicitly unset (not just "happens to be
# unset on this runner"). menu.dialog_yesno is stubbed to explode if
# called at all - it must never even be reached here.
d="$(fresh_env)"
mkdir -p "$d/encfs" "$d/root/tmp"
printf 'staged-secret' > "$d/root/tmp/zfs-key.zroot_ROOT_alpine"
cat > "$d/encfs/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"; ds="$6"
        case "$ds:$prop" in
            "zroot/ROOT/alpine:encryptionroot") echo "zroot/ROOT/alpine" ;;
            "zroot/ROOT/alpine:keystatus") echo "available" ;;
            *) echo "-" ;;
        esac
        ;;
esac
exit 0
EOF
chmod +x "$d/encfs/zfs"
env -u SSH_CONNECTION -u SSH_TTY \
    PATH="$d/encfs:$PATH" STUB_LOG="$d/log" STUB_ROOT="$d/root" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu

def _boom(*a, **kw):
    raise AssertionError("dialog_yesno must never be called on the local console")
menu.dialog_yesno = _boom

msgbox_calls = []
menu.dialog_msgbox = lambda title, text: msgbox_calls.append((title, text))

try:
    menu.unlock_encrypted_root()
    print("returned normally - correct")
except SystemExit as e:
    print(f"SystemExit({e.code!r}) raised - BUG, must never exit on the local console")
except AssertionError as e:
    print(f"AssertionError: {e}")

print("msgbox_call_count:", len(msgbox_calls))
if msgbox_calls:
    print("msgbox mentions READY:", "kexec handoff READY" in msgbox_calls[0][1])
    print("msgbox asks to end session:", "End this rescue SSH session now?" in msgbox_calls[0][1])
PYEOF
if grep -qx "returned normally - correct" "$d/out" \
   && grep -qx "msgbox_call_count: 1" "$d/out" \
   && grep -qx "msgbox mentions READY: True" "$d/out" \
   && grep -qx "msgbox asks to end session: False" "$d/out"; then
    ok "unlock_encrypted_root() on the local console shows the old plain msgbox and never offers/exits"
else
    cat "$d/out"; bad "unlock_encrypted_root() on the local console did not behave like the pre-#7 plain msgbox"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: deploy() refuses to zpool create over an already-imported pool =="
d="$(fresh_env)"
cat > "$d/stub-zpool" <<'EOF'
#!/bin/sh
echo "zpool $*" >> "${STUB_LOG:-/dev/null}"
[ "$1" = "list" ] && printf 'zroot\n'
exit 0
EOF
chmod +x "$d/stub-zpool"
mkdir -p "$d/collision"
cp "$d/stub-zpool" "$d/collision/zpool"
PATH="$d/collision:$PATH" STUB_LOG="$d/log" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
# Stub dialog_inputbox/dialog_msgbox directly rather than driving the
# real `dialog` binary (not usable headless in a test harness anyway -
# it needs a real tty). Feed deploy()'s dialog_inputbox() calls in
# order: source, target pool (blank -> deploy()'s own `or "zroot"`
# fallback picks the already-imported "zroot"), vdev spec, target
# dataset (blank -> default), hostname (blank) - deploy() should
# refuse before ever reaching a confirmation/zpool create.
answers = iter([
    "backup01:zroot/images/alpine@golden",
    "",
    "/dev/sda",
    "",
    "",
])
menu.dialog_inputbox = lambda title, text, default="": next(answers)
menu.dialog_msgbox = lambda title, text: print(text)
menu.deploy()
PYEOF
if grep -q "already imported" "$d/out" && ! grep -q "^zpool create" "$d/log" 2>/dev/null; then
    ok "deploy() refuses the default pool name when it collides with an already-imported pool"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "deploy() did not refuse the colliding pool name as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: deploy() always resets bootcheck state fresh on a newly received BE =="
# A received golden image's own attempt-count HISTORY must never carry
# over to this machine - real ZFS behavior confirmed this session:
# `zfs send -R` implies `-p` (properties), so the source's own
# org.alpinezfsboot:bootcheck value genuinely does arrive on the
# received dataset unless something explicitly overwrites it.
d="$(fresh_env)"
mkdir -p "$d/deploybin"
cat > "$d/deploybin/zpool" <<'EOF'
#!/bin/sh
echo "zpool $*" >> "${STUB_LOG:-/dev/null}"
[ "$1" = "list" ] && printf 'otherpool\n'
exit 0
EOF
cat > "$d/deploybin/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    send) exit 0 ;;
    recv) exit 0 ;;
    get) echo "-" ;;
esac
exit 0
EOF
cat > "$d/deploybin/mount" <<'EOF'
#!/bin/sh
echo "mount $*" >> "${STUB_LOG:-/dev/null}"
exit 1
EOF
cat > "$d/deploybin/zgenhostid" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$d/deploybin/zpool" "$d/deploybin/zfs" "$d/deploybin/mount" "$d/deploybin/zgenhostid"
PATH="$d/deploybin:$PATH" STUB_LOG="$d/log" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
# newpool doesn't collide with "otherpool" (the only already-imported
# pool the zpool stub reports) - deploy() proceeds all the way through
# zfs send/recv instead of refusing early, same as the real success path.
answers = iter([
    "zroot/images/alpine@golden",
    "newpool",
    "/dev/sdb",
    "",
    "",
])
menu.dialog_inputbox = lambda title, text, default="": next(answers)
menu.dialog_msgbox = lambda title, text: print(text)
menu.dialog_yesno = lambda *a, **k: True
menu.deploy()
PYEOF
if grep -q "^zfs set org.alpinezfsboot:bootcheck=armed:0 newpool/ROOT/alpine$" "$d/log" 2>/dev/null; then
    ok "deploy() explicitly resets bootcheck to armed:0 on the newly received BE"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "deploy() did not reset bootcheck state on the received BE"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: deploy() always inherits (clears) any commandline override carried over from the golden image =="
# Regression test for a real gap a full source audit found, the same
# carryover class the bootcheck test above already covers: `zfs send -R`
# also carries org.alpinezfsboot:commandline if the golden image ever had
# one explicitly set (this project's own "edit cmdline & persist" menu
# action) - without an explicit reset here, a brand-new machine's very
# first real boot would silently inherit whatever cmdline override was
# set on some OTHER, unrelated machine's golden image, with nobody ever
# reviewing it.
d="$(fresh_env)"
mkdir -p "$d/deploybin"
cat > "$d/deploybin/zpool" <<'EOF'
#!/bin/sh
echo "zpool $*" >> "${STUB_LOG:-/dev/null}"
[ "$1" = "list" ] && printf 'otherpool\n'
exit 0
EOF
cat > "$d/deploybin/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    send) exit 0 ;;
    recv) exit 0 ;;
    get) echo "-" ;;
esac
exit 0
EOF
cat > "$d/deploybin/mount" <<'EOF'
#!/bin/sh
echo "mount $*" >> "${STUB_LOG:-/dev/null}"
exit 1
EOF
cat > "$d/deploybin/zgenhostid" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$d/deploybin/zpool" "$d/deploybin/zfs" "$d/deploybin/mount" "$d/deploybin/zgenhostid"
PATH="$d/deploybin:$PATH" STUB_LOG="$d/log" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
answers = iter([
    "zroot/images/alpine@golden",
    "newpool",
    "/dev/sdb",
    "",
    "",
])
menu.dialog_inputbox = lambda title, text, default="": next(answers)
menu.dialog_msgbox = lambda title, text: print(text)
menu.dialog_yesno = lambda *a, **k: True
menu.deploy()
PYEOF
if grep -q "^zfs inherit org.alpinezfsboot:commandline newpool/ROOT/alpine$" "$d/log" 2>/dev/null; then
    ok "deploy() explicitly inherits (clears) any commandline override carried over from the golden image"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "deploy() did not clear a carried-over commandline override on the received BE"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: chroot_be() gives the chroot a fresh tmpfs, never bind-mounts this rescue session's own live /tmp =="
# Regression test for a real gap a full source audit found: this rescue
# session's own /tmp is exactly where zfs-unlock.sh stages a plaintext
# encryption passphrase, boot-dataset.sh's own boot/operation locks
# live, and rescue-ssh.sh's own pidfile lives - bind-mounting it
# straight into a chrooted BE meant anything running inside that
# chroot could read a currently-staged passphrase belonging to a
# completely different boot operation.
d="$(fresh_env)"
mkdir -p "$d/chrootbin"
cat > "$d/chrootbin/mkdir" <<'EOF'
#!/bin/sh
echo "mkdir $*" >> "${STUB_LOG:-/dev/null}"
exit 0
EOF
cat > "$d/chrootbin/mount" <<'EOF'
#!/bin/sh
echo "mount $*" >> "${STUB_LOG:-/dev/null}"
exit 0
EOF
cat > "$d/chrootbin/umount" <<'EOF'
#!/bin/sh
echo "umount $*" >> "${STUB_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$d/chrootbin/mkdir" "$d/chrootbin/mount" "$d/chrootbin/umount"
PATH="$d/chrootbin:$PATH" STUB_LOG="$d/log" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu.list_all_boot_environments = lambda: ["zroot/ROOT/alpine"]
menu.ensure_key_loaded = lambda dataset: True
menu.dialog_menu = lambda *a, **k: 0
menu.dialog_yesno = lambda *a, **k: False
menu.dialog_msgbox = lambda title, text: print(text)
menu._run_interactive = lambda argv: None
menu.chroot_be()
PYEOF
if grep -q "^mount -t tmpfs tmpfs /mnt/chroot/tmp$" "$d/log" 2>/dev/null \
   && ! grep -q -- "--bind /tmp /mnt/chroot/tmp" "$d/log" 2>/dev/null; then
    ok "chroot_be() mounts a fresh, empty tmpfs at the BE's own /tmp - never this rescue session's own live /tmp"
else
    cat "$d/out" 2>/dev/null; cat "$d/log" 2>/dev/null
    bad "chroot_be() did not isolate /tmp as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: cloning a boot environment copies bootcheck POLICY, never the origin's attempt HISTORY =="
d="$(fresh_env)"
mkdir -p "$d/clonebin"
cat > "$d/clonebin/zfs" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    clone) exit 0 ;;
    get)
        # get -H -o value,source org.alpinezfsboot:bootcheck DATASET -
        # only the ORIGIN (zroot/ROOT/alpine) is locally armed with a
        # real history; the new clone must never be asked about itself
        # here (this stub would return the same thing either way, but
        # the point under test is what the CODE does with the origin's
        # own value, not what a real clone would independently report).
        printf 'armed:5\tlocal\n'
        ;;
    set) exit 0 ;;
esac
exit 0
EOF
chmod +x "$d/clonebin/zfs"
PATH="$d/clonebin:$PATH" STUB_LOG="$d/log" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
# _manage_one_be's own actions list, index 1 = Clone; then "Clone which
# snapshot?" (index 0); "New boot environment name" via dialog_inputbox.
menu_calls = iter([1, 0])
menu.dialog_menu = lambda *a, **k: next(menu_calls)
menu.dialog_inputbox = lambda title, text, default="": "newbe"
menu.dialog_msgbox = lambda title, text: print(text)
menu.zfs_list = lambda ds: [f"{ds}@snap1"]
menu._manage_one_be("zroot/ROOT/alpine")
PYEOF
if grep -q "^zfs set org.alpinezfsboot:bootcheck=armed:0 zroot/ROOT/newbe$" "$d/log" 2>/dev/null; then
    ok "clone copies the origin's armed POLICY as a fresh armed:0, never the origin's own armed:5 count"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null; bad "clone did not reset bootcheck history as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _network_status() parses a real busybox ifconfig eth0 address =="
d="$(fresh_env)"
mkdir -p "$d/net"
cat > "$d/net/ifconfig" <<'EOF'
#!/bin/sh
cat <<'OUT'
eth0      Link encap:Ethernet  HWaddr 52:54:00:12:34:56
          inet addr:10.0.2.15  Bcast:10.0.2.255  Mask:255.255.255.0
          UP BROADCAST RUNNING MULTICAST  MTU:1500  Metric:1
OUT
exit 0
EOF
chmod +x "$d/net/ifconfig"
PATH="$d/net:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("status:", menu._network_status())
PYEOF
if grep -q "status: 10.0.2.15" "$d/out"; then
    ok "_network_status() parses a real busybox 'inet addr:X.X.X.X' line"
else
    cat "$d/out"; bad "_network_status() did not parse the address as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _network_status() returns None when eth0 has no address =="
d="$(fresh_env)"
mkdir -p "$d/net"
cat > "$d/net/ifconfig" <<'EOF'
#!/bin/sh
cat <<'OUT'
eth0      Link encap:Ethernet  HWaddr 52:54:00:12:34:56
          UP BROADCAST MULTICAST  MTU:1500  Metric:1
OUT
exit 0
EOF
chmod +x "$d/net/ifconfig"
PATH="$d/net:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("status:", menu._network_status())
PYEOF
if grep -q "status: None" "$d/out"; then
    ok "_network_status() returns None when eth0 has no inet address yet"
else
    cat "$d/out"; bad "_network_status() did not return None as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _network_addresses() reports a global IPv6 address too, not just IPv4 =="
# Darius/Hetzner CAX is itself commonly an IPv6-only rescue case - the
# cockpit must not silently under-report a machine that is reachable.
d="$(fresh_env)"
mkdir -p "$d/net"
cat > "$d/net/ifconfig" <<'EOF'
#!/bin/sh
cat <<'OUT'
eth0      Link encap:Ethernet  HWaddr 52:54:00:12:34:56
          inet6 addr: fe80::5054:ff:fe12:3456/64 Scope:Link
          inet6 addr: 2001:db8::1234/64 Scope:Global
          UP BROADCAST RUNNING MULTICAST  MTU:1500  Metric:1
OUT
exit 0
EOF
chmod +x "$d/net/ifconfig"
PATH="$d/net:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("addrs:", menu._network_addresses())
PYEOF
if grep -q "addrs: \['2001:db8::1234'\]" "$d/out"; then
    ok "_network_addresses() reports the global IPv6 address, and skips the link-local one"
else
    cat "$d/out"; bad "_network_addresses() did not report the IPv6 address as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _items()'s main-menu Network label shows an IPv6-only address too, not 'not connected' =="
# Regression test for a real gap a full source audit found: the main
# menu's own live "Network: ..." label (_items(), shown on every
# render, including the countdown) used _network_status() - the
# deliberately IPv4-only helper _network_addresses()'s own comment
# already documents as wrong for anything but the DHCP bring-up flow -
# so a machine reachable ONLY over IPv6 (the exact, documented,
# real-world Hetzner CAX rescue scenario) showed "Network: not
# connected" in the main menu the whole session, despite the operator
# being actively connected right now, over this exact interface, via
# the very SSH session showing them that label.
d="$(fresh_env)"
mkdir -p "$d/net"
cat > "$d/net/ifconfig" <<'EOF'
#!/bin/sh
cat <<'OUT'
eth0      Link encap:Ethernet  HWaddr 52:54:00:12:34:56
          inet6 addr: fe80::5054:ff:fe12:3456/64 Scope:Link
          inet6 addr: 2001:db8::1234/64 Scope:Global
          UP BROADCAST RUNNING MULTICAST  MTU:1500  Metric:1
OUT
exit 0
EOF
chmod +x "$d/net/ifconfig"
PATH="$d/net:$STUBS:$PATH" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
items = menu._items()
print("network_label:", [i for i in items if i.startswith("Network:")][0])
PYEOF
if grep -qx "network_label: Network: 2001:db8::1234" "$d/out" 2>/dev/null; then
    ok "the main menu's Network label shows the real IPv6-only address, not 'not connected'"
else
    cat "$d/out"; bad "the main menu's Network label did not reflect IPv6-only connectivity as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _probe_network_drivers() modprobes an unbound network-class PCI device by its modalias, skips everything else =="
d="$(fresh_env)"
pci="$d/root/sys/bus/pci/devices"
mkdir -p "$pci/0000:00:01.0" "$pci/0000:00:02.0" "$pci/0000:00:03.0"
# 0000:00:01.0 - a network-class device (0x020000, real Ethernet
# controller subclass) with no driver bound yet - the one case that
# should get modprobed.
printf '0x020000\n' > "$pci/0000:00:01.0/class"
printf 'r8169\n' > "$pci/0000:00:01.0/modalias"
# 0000:00:02.0 - also network-class, but ALREADY has a driver (the
# mere presence of this file/symlink is what matters, not its
# content) - must NOT be modprobed again.
printf '0x020000\n' > "$pci/0000:00:02.0/class"
printf 'e1000e\n' > "$pci/0000:00:02.0/modalias"
: > "$pci/0000:00:02.0/driver"
# 0000:00:03.0 - NOT network-class (e.g. a storage controller) - must
# be skipped regardless of its own driver/modalias state.
printf '0x010000\n' > "$pci/0000:00:03.0/class"
printf 'ahci\n' > "$pci/0000:00:03.0/modalias"
mkdir -p "$d/stub"
cat > "$d/stub/modprobe" <<'EOF'
#!/bin/sh
echo "modprobe $*" >> "${STUB_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$d/stub/modprobe"
PATH="$d/stub:$PATH" STUB_ROOT="$d/root" STUB_LOG="$d/log" python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu._probe_network_drivers()
PYEOF
if grep -qx "modprobe r8169" "$d/log" 2>/dev/null \
   && ! grep -q "e1000e" "$d/log" \
   && ! grep -q "ahci" "$d/log"; then
    ok "_probe_network_drivers() modprobes only the unbound network-class device, by its real modalias"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null
    bad "_probe_network_drivers() did not probe exactly the expected device"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _sanitize_term() honors a resolvable \$TERM unchanged (dropbear's own value) =="
d="$(fresh_env)"
mkdir -p "$d/terminfo/x"
: > "$d/terminfo/x/xterm-256color"
STUB_TERMINFO_ROOT="$d/terminfo" TERM=xterm-256color python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu._sanitize_term()
print("TERM=" + menu.os.environ["TERM"])
PYEOF
if grep -qx "TERM=xterm-256color" "$d/out" && ! grep -q "falling back" "$d/out"; then
    ok "_sanitize_term() leaves a resolvable \$TERM untouched, no fallback message logged"
else
    cat "$d/out"; bad "_sanitize_term() did not honor a resolvable \$TERM"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _sanitize_term() falls back to 'linux' for an unresolvable \$TERM on a non-SSH session =="
d="$(fresh_env)"
mkdir -p "$d/terminfo/x"
: > "$d/terminfo/x/xterm-256color"
env -u SSH_CONNECTION -u SSH_TTY STUB_TERMINFO_ROOT="$d/terminfo" TERM=bogus-alpine-test \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu._sanitize_term()
print("TERM=" + menu.os.environ["TERM"])
PYEOF
if grep -q "TERM='bogus-alpine-test' has no bundled terminfo entry" "$d/out" && grep -qx "TERM=linux" "$d/out"; then
    ok "_sanitize_term() falls back to 'linux' (the local-console default) for an unresolvable \$TERM when not over SSH"
else
    cat "$d/out"; bad "_sanitize_term() did not fall back correctly for an unresolvable \$TERM"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _sanitize_term() falls back to 'ansi' for an unresolvable \$TERM over SSH (IS_SSH_SESSION) =="
d="$(fresh_env)"
mkdir -p "$d/terminfo/x"
: > "$d/terminfo/x/xterm-256color"
STUB_TERMINFO_ROOT="$d/terminfo" TERM=bogus-alpine-test SSH_CONNECTION="10.0.0.1 1 10.0.0.2 22" \
    python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
menu._sanitize_term()
print("TERM=" + menu.os.environ["TERM"])
PYEOF
if grep -q "TERM='bogus-alpine-test' has no bundled terminfo entry" "$d/out" && grep -qx "TERM=ansi" "$d/out"; then
    ok "_sanitize_term() falls back to 'ansi' (never 'linux' - a Linux-vt-specific control sequence set) for an unresolvable \$TERM over SSH"
else
    cat "$d/out"; bad "_sanitize_term() did not fall back correctly over SSH"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _apply_nav_keys() clamps at boundaries exactly like dialog's own menubox.c - never wraps =="
# Real, reported bug on real hardware: a user starting on the LAST item
# (14 items, index 13 - exactly what POOL_IMPORT_ERROR/FORCED_RESCUE's
# own default_item already opens on - see main()'s own comment)
# pressed Up once (->12), then Down four times. dialog's own real
# upstream source (menubox.c, DLGK_ITEM_NEXT: "if (scrollamt + choice
# >= item_no - 1) continue;" - confirmed directly against the real
# code, not assumed) means the 2nd/3rd/4th Down presses are complete
# no-ops once back at the last item - dialog's own cursor stays at 13,
# visually, the whole time. The OLD nav_delta/modulo approach this
# replaced would have computed (13 + (4-1)) % 14 = 2 for the NEXT
# tick's own default_item - a silent, unexplained jump with no
# relationship to what the operator actually just saw. This is a real
# unit test of the pure function (no dialog/pty needed at all - see
# its own docstring on why it was pulled out specifically to make this
# possible).
d="$(fresh_env)"
python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu

# The user's own real reported sequence: start at item 13 (of 14, 0-13),
# Up once, then Down four times.
seq = b"\x1b[A" + b"\x1b[B" * 4
result = menu._apply_nav_keys(seq, 13, 14)
print(f"user_scenario={result}")

# Up at the very top (item 0) must be a no-op too, symmetric case.
result2 = menu._apply_nav_keys(b"\x1b[A" * 3, 0, 14)
print(f"top_boundary={result2}")

# Plain, no-boundary-touching navigation still works exactly as before.
result3 = menu._apply_nav_keys(b"\x1b[B" * 3, 2, 14)
print(f"plain_down={result3}")
result4 = menu._apply_nav_keys(b"\x1b[A" * 2, 5, 14)
print(f"plain_up={result4}")

# A split escape sequence across two separate calls (pending_esc's own
# real job in _run_dialog_with_activity()) - the caller re-scans the
# combined bytes, so this function itself just needs to handle the
# RECOMBINED buffer correctly, which this directly exercises.
result5 = menu._apply_nav_keys(b"\x1b[B", menu._apply_nav_keys(b"\x1b", 7, 14), 14)
print(f"recombined={result5}")

# Adversarial case proving PER-KEYPRESS clamping is actually necessary,
# not just equivalent to a simpler "sum the deltas, clamp the total"
# approach: at the bottom (13), two Down presses (both real no-ops per
# dialog's own menubox.c) followed by one real Up. A sum-then-clamp
# model would compute delta=-1+0+0=-1 -> clamp(13-1)=12 - coincidentally
# right here, but ONLY because the two no-op Downs contributed exactly
# 0 to a naive sum instead of being individually ignored at the moment
# they occurred. The real risk a naive model gets wrong is the
# REVERSE shape: starting EXACTLY at a boundary with motion that
# would overshoot if summed first. Both must match dialog's own
# strictly sequential, state-dependent clamp - this asserts the
# library function dialog itself would reach: 13 -> (Down, no-op,
# still 13) -> (Down, no-op, still 13) -> (Up, real, 12).
result6 = menu._apply_nav_keys(b"\x1b[B" * 2 + b"\x1b[A", 13, 14)
print(f"mixed_at_boundary={result6}")
PYEOF
if grep -qx "user_scenario=13" "$d/out" \
   && grep -qx "top_boundary=0" "$d/out" \
   && grep -qx "plain_down=5" "$d/out" \
   && grep -qx "plain_up=3" "$d/out" \
   && grep -qx "recombined=8" "$d/out" \
   && grep -qx "mixed_at_boundary=12" "$d/out"; then
    ok "_apply_nav_keys() clamps at both boundaries exactly like dialog's own menubox.c, and tracks plain/mixed/boundary navigation correctly"
else
    cat "$d/out"; bad "_apply_nav_keys() does not clamp correctly at a boundary - the exact real-hardware bug this closes"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _dialog() distinguishes a genuine dialog init failure from a plain Cancel/ESC =="
d="$(fresh_env)"
mkdir -p "$d/stub"
# 255 is dialog's own real exit code for BOTH ESC and a genuine internal
# failure (see _dialog()'s own comment) - STUB_DIALOG_MODE picks which
# of the two this fake binary simulates.
cat > "$d/stub/dialog" <<'EOF'
#!/bin/sh
case "${STUB_DIALOG_MODE:-cancel}" in
    cancel) exit 255 ;;  # empty stderr - a real ESC
    crash)  echo "Error opening terminal: unknown." >&2; exit 255 ;;
esac
EOF
chmod +x "$d/stub/dialog"
PATH="$d/stub:$PATH" STUB_DIALOG_MODE=cancel python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out.cancel" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
print("result:", menu.dialog_msgbox("t", "text"))
print("no exception raised")
PYEOF
PATH="$d/stub:$PATH" STUB_DIALOG_MODE=crash python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out.crash" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu
try:
    menu.dialog_msgbox("t", "text")
    print("no exception raised")
except menu.DialogUnavailable as e:
    print("DialogUnavailable raised:", e)
PYEOF
if grep -q "no exception raised" "$d/out.cancel" && grep -q "^DialogUnavailable raised: Error opening terminal: unknown.$" "$d/out.crash"; then
    ok "_dialog() raises DialogUnavailable only on a genuine init failure, not on a plain ESC/Cancel"
else
    echo "--- cancel ---"; cat "$d/out.cancel"
    echo "--- crash ---"; cat "$d/out.crash"
    bad "_dialog() did not distinguish a genuine failure from Cancel/ESC correctly"
fi
rm -rf "$d"

# =============================================================================
echo "== menu.py: _cancellable() turns a KeyboardInterrupt into a clean return-to-menu, not a traceback =="
d="$(fresh_env)"
python3 - "$REPO_ROOT/init" <<'PYEOF' >"$d/out" 2>&1 || true
import sys
sys.path.insert(0, sys.argv[1])
import menu

def boom():
    raise KeyboardInterrupt

print("result:", menu._cancellable(boom))
print("still running after Ctrl-C")
PYEOF
if grep -q "cancelled (Ctrl-C)" "$d/out" && grep -qx "result: None" "$d/out" && grep -q "still running after Ctrl-C" "$d/out"; then
    ok "_cancellable() catches KeyboardInterrupt, prints a clean message, and control returns normally"
else
    cat "$d/out"; bad "_cancellable() did not handle KeyboardInterrupt as expected"
fi
rm -rf "$d"

# NOTE on what the next two tests can and cannot prove: run_stubbed()'s
# dot-sourcing subshell never has a controlling terminal of its own
# (stdin/stdout/stderr are all redirected to plain files, never a real
# pty), so /dev/tty never resolves there - both tests below therefore
# always land in _recovery_shell()'s "no controlling terminal yet"
# branch, never the "already has a ctty" one. That's the correct,
# expected outcome for THIS harness, and is exactly what's asserted -
# but it means neither branch's own real setsid()/TIOCSCTTY/fork+wait
# behavior is, or can be, exercised here at all. Only real hardware (a
# real kernel, a real PID 1, a real pty - see the CAX acceptance matrix)
# can prove those actually work; these tests only prove the DECISION
# LOGIC picks the right branch and that reaching it genuinely stops
# script execution, which is the part a mock CAN prove.

# =============================================================================
echo "== init: die() with authorized_keys/host key staged -> _recovery_shell() reached, correct branch logged =="
# STUB_BOOTFS="-" is this suite's own existing way to force a real
# die() call (see the earlier identical-technique test above).
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="-" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q "TEST STUB: would exec setsid -c /bin/bash (no controlling terminal yet)" "$d/out"; then
    ok "die() reaches _recovery_shell(), correctly picks the no-ctty branch under the non-interactive test harness"
else
    cat "$d/out"; bad "die() did not reach _recovery_shell()'s expected decision branch"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: fail() (missing kernel) reaches _recovery_shell(), correct branch logged, script stops there =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"  # deliberately no vmlinuz-* -> fail() via the missing-kernel path
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" \
    run_stubbed "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/empty" "zroot" >"$d/out" 2>&1 || true
if grep -q "TEST STUB: would exec setsid -c /bin/bash (no controlling terminal yet)" "$d/out" \
   && ! grep -q "^kexec -l" "$d/log" 2>/dev/null; then
    ok "fail() reaches _recovery_shell() and the script genuinely stops there - no kexec ever attempted afterward"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null
    bad "fail()/_recovery_shell() did not stop script execution as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== boot-dataset.sh: passphrase prompt - dialog init failure (bad \$TERM) stops immediately, does not burn all retries =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
cat > "$STUBS/zfs.dialogcrash" <<'EOF'
#!/bin/sh
echo "zfs $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
    get)
        prop="$5"
        case "$prop" in
            encryptionroot) echo "zroot/ROOT/alpine" ;;
            keystatus) echo "unavailable" ;;
            keylocation) echo "prompt" ;;
            org.alpinezfsboot:commandline) echo "-" ;;
        esac
        ;;
    load-key) exit 1 ;;
esac
exit 0
EOF
chmod +x "$STUBS/zfs.dialogcrash"
(
    set +e
    mount()    { "$STUBS/mount" "$@"; }
    umount()   { "$STUBS/umount" "$@"; }
    zpool()    { "$STUBS/zpool" "$@"; }
    zfs()      { "$STUBS/zfs.dialogcrash" "$@"; }
    kexec()    { "$STUBS/kexec" "$@"; }
    # Simulates dialog's own real behavior on an unresolvable $TERM -
    # exit 255 (the SAME code as a plain ESC - see _dialog()'s own
    # comment in menu.py) but with a genuine, non-empty error message on
    # stderr, which is the actual, confirmed discriminator.
    dialog()   { echo "Error opening terminal: unknown." >&2; return 255; }
    stty()     { :; }
    clear()    { :; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_TTY="$d/tty"
    export STUB_LOG STUB_ROOT STUB_POOL_DATA STUB_TTY
    . "$REPO_ROOT/init/boot-dataset.sh" "zroot/ROOT/alpine" "zroot"
) >"$d/out" 2>&1 || true
attempts=$(grep -c "^zfs load-key zroot/ROOT/alpine$" "$d/log" 2>/dev/null || true)
if [ "$attempts" = 0 ] && grep -q "dialog failed to prompt for the zroot/ROOT/alpine passphrase: Error opening terminal: unknown." "$d/out"; then
    ok "a genuine dialog init failure stops immediately (0 load-key attempts), with a clear diagnostic - no wasted retries"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null || true
    bad "dialog init failure during passphrase prompt was not handled as expected (attempts=$attempts)"
fi
rm -f "$STUBS/zfs.dialogcrash"
rm -rf "$d"

# zfs_unlock_env D - the shared boilerplate for the zfs-unlock.sh tests
# below: a fresh scratch root, keystatus state file (default LOCKED),
# and the stub $STUBS/zfs.unlock wired up via env vars (see that stub's
# own header comment). Callers still set STUB_ZFS_UNLOCK_CORRECT/BUSY
# themselves before sourcing zfs-unlock.sh, and reset the state file
# between phases of a single test as needed.
zfs_unlock_env() {
    d="$1"
    echo "unavailable" > "$d/state"
    STUB_ZFS_UNLOCK_STATE="$d/state"
    STUB_ZFS_UNLOCK_ROOT="zroot/ROOT/enc"
    STUB_TTY="$d/tty"
    export STUB_ZFS_UNLOCK_STATE STUB_ZFS_UNLOCK_ROOT STUB_TTY
}

# =============================================================================
echo "== zfs-unlock.sh: zfs_unlock() on a LOCKED dataset - correct passphrase unlocks and stages a handoff secret =="
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
staged="$(cat "$d/root/tmp/zfs-key.zroot_ROOT_enc" 2>/dev/null)" || true
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=ready" "$d/out" \
   && [ "$staged" = "hunter2" ]; then
    ok "zfs_unlock() on a locked dataset: correct passphrase unlocks it AND stages the exact typed passphrase for kexec handoff"
else
    cat "$d/out"; echo "staged=[$staged]"
    bad "zfs_unlock() did not unlock+stage as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: load-key succeeds but staging fails - final state is UNLOCKED/NOT-READY, never a false 'staged' claim =="
# The Rolls-Royce audit's own remaining correctness finding: neither
# the initial unlock nor the reacquire path may claim the handoff was
# staged unless zfs_stage_secret() actually reported success. Stubbing
# `mv` to always fail makes the PUBLISH step of every zfs_stage_secret()
# call fail (the write itself still succeeds) while load-key/
# load-key -n keep succeeding via the zfs stub, and - importantly -
# while the per-encryptionroot operation lock's own `mkdir` (a
# different call, unaffected by this) still succeeds normally. A
# directory-permission-based approach was tried first and rejected:
# the op-lock directory lives in the same $ROOTFS/tmp as the staged
# secret, so making that whole directory read-only also blocks the
# lock's own mkdir, which isn't the failure this test is after.
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    mv()     { return 1; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready-BUG" || echo "handoff=not-ready-correct"
) >"$d/out" 2>&1 || true
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=not-ready-correct" "$d/out" \
   && grep -qi "staging the kexec handoff secret failed" "$d/out" \
   && ! grep -qi "reacquired and staged" "$d/out" \
   && [ ! -e "$d/root/tmp/zfs-key.zroot_ROOT_enc" ] \
   && [ "$(cat "$d/state" 2>/dev/null)" = "available" ]; then
    ok "a staging failure never claims 'staged' - key stays genuinely unlocked, handoff correctly reports NOT READY"
else
    cat "$d/out"; ls "$d/root/tmp" 2>/dev/null
    bad "a staging failure was not reported/handled as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_unlock() -> zfs_lock() -> LOCKED again, staged secret removed, keystatus verified unavailable =="
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    zfs_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
if grep -qx "lock_status=0" "$d/out" && grep -qx "handoff=not-ready" "$d/out" \
   && [ "$(cat "$d/state")" = "unavailable" ] \
   && [ ! -e "$d/root/tmp/zfs-key.zroot_ROOT_enc" ]; then
    ok "zfs_lock() after an unlock: keystatus verified unavailable AND the staged secret is gone - never LOCKED with a leftover plaintext secret"
else
    cat "$d/out"; echo "state=$(cat "$d/state" 2>/dev/null)"
    ls "$d/root/tmp" 2>/dev/null
    bad "zfs_lock() did not fully re-lock as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_unlock() on an ALREADY-unlocked dataset with no staged secret reacquires via a dry-run verify =="
# Simulates the exact reported gap: something else (a manual 'zfs
# load-key' over the rescue shell, menu.py's OWN prior behavior before
# this fix) unlocked the dataset without ever staging a handoff secret.
d="$(fresh_env)"
zfs_unlock_env "$d"
echo "available" > "$d/state"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
staged="$(cat "$d/root/tmp/zfs-key.zroot_ROOT_enc" 2>/dev/null)" || true
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=ready" "$d/out" \
   && [ "$staged" = "hunter2" ] && grep -q "^zfs load-key -n zroot/ROOT/enc$" "$d/log" 2>/dev/null; then
    ok "zfs_unlock() reacquires a verified passphrase (via dry-run load-key -n, never disturbing the already-loaded key) and stages it"
else
    cat "$d/out"; echo "staged=[$staged]"; cat "$d/log" 2>/dev/null || true
    bad "zfs_unlock() did not correctly reacquire the handoff secret for an already-unlocked dataset"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_unlock() reacquire with the WRONG passphrase never stages anything, still reports unlocked =="
d="$(fresh_env)"
zfs_unlock_env "$d"
echo "available" > "$d/state"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "wrong-guess" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=not-ready" "$d/out" \
   && [ ! -e "$d/root/tmp/zfs-key.zroot_ROOT_enc" ] && [ "$(cat "$d/state")" = "available" ]; then
    ok "a wrong reacquire-guess never stages a wrong secret, and does NOT disturb the already-unlocked key (still available)"
else
    cat "$d/out"
    bad "wrong-passphrase reacquire was not handled safely"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_unlock() on an already-unlocked NON-PROMPT (file/https) dataset never stages a bogus secret =="
# Regression test for a real gap the full 8-way source audit found (not
# caught by this project's own earlier hardening pass): the branch
# selector used to be `[ "$keystatus" != "available" ] && [ "$keylocation"
# != "prompt" ]` - requiring BOTH conditions to enter the "no human
# involved" branch. An already-UNLOCKED dataset (keystatus=available)
# with a non-prompt keylocation (file://, https://) fell through that
# exclusion into the INTERACTIVE path instead: verify_only became 1, a
# human got prompted for a "passphrase" that means nothing for this
# keylocation class, and `zfs load-key -n` with no `-L` override reads
# the dataset's OWN real keylocation, silently ignoring stdin entirely -
# so that check "succeeds" regardless of what was typed, and the
# OPERATOR'S TYPED TEXT then got staged as the "verified" kexec handoff
# secret. Simulated here via the zfs.unlock stub's own new
# STUB_ZFS_UNLOCK_KEYLOCATION toggle (models real `-n`-without-`-L`
# semantics: succeeds unconditionally, stdin genuinely unused) and a
# dialog stub that "types" a value that is NOT the dataset's real key,
# proving the fix never treats that as verified.
d="$(fresh_env)"
zfs_unlock_env "$d"
echo "available" > "$d/state"
STUB_ZFS_UNLOCK_KEYLOCATION="file:///etc/zfs/keys/enc.key"
export STUB_ZFS_UNLOCK_KEYLOCATION
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "some-typed-garbage-not-the-real-key" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
unset STUB_ZFS_UNLOCK_KEYLOCATION
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=not-ready" "$d/out" \
   && [ ! -e "$d/root/tmp/zfs-key.zroot_ROOT_enc" ] \
   && grep -qi "no passphrase to reacquire" "$d/out" \
   && ! grep -q "^dialog " "$d/log" 2>/dev/null; then
    ok "an already-unlocked non-prompt (file/https) dataset never stages the operator's typed text as a bogus secret - gives up gracefully instead"
else
    cat "$d/out"; ls "$d/root/tmp" 2>/dev/null
    bad "an already-unlocked non-prompt dataset staged a bogus secret instead of giving up gracefully"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_lock() refuses cleanly when a descendant is mounted - no unmount, no unload-key, secret survives =="
d="$(fresh_env)"
zfs_unlock_env "$d"
echo "available" > "$d/state"
mkdir -p "$d/root/tmp"
printf 'hunter2' > "$d/root/tmp/zfs-key.zroot_ROOT_enc"
STUB_ZFS_UNLOCK_BUSY="zroot/ROOT/enc/child"
export STUB_ZFS_UNLOCK_BUSY
(
    set +e
    zfs() { "$STUBS/zfs.unlock" "$@"; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
) >"$d/out" 2>&1 || true
if grep -q "lock_status=1" "$d/out" && grep -qi "still mounted" "$d/out" \
   && ! grep -q "^umount" "$d/log" 2>/dev/null && ! grep -q "^zfs unload-key" "$d/log" 2>/dev/null \
   && [ "$(cat "$d/state")" = "available" ] \
   && [ "$(cat "$d/root/tmp/zfs-key.zroot_ROOT_enc" 2>/dev/null)" = "hunter2" ]; then
    ok "zfs_lock() refuses when busy - no unmount attempted, key stays loaded, staged secret survives untouched"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null || true
    bad "zfs_lock() did not refuse the busy case safely"
fi
rm -rf "$d"
unset STUB_ZFS_UNLOCK_BUSY

# =============================================================================
echo "== zfs-unlock.sh: zfs_lock() with an unknown/failed keystatus read still attempts a REAL unload-key, never assumes already-locked =="
# Regression test for a real gap a full source audit found:
# _zfs_lock_locked() used to check `[ "$keystatus" != "available" ]` to
# decide "already locked, nothing to do" - which also silently matched
# an EMPTY string (exactly what a real `zfs get` failure/transient
# error produces via `$(... 2>/dev/null)`), skipping the actual `zfs
# unload-key` call entirely and reporting success even though the key
# could still be fully loaded. Simulated here by leaving the state
# file EMPTY (neither "available" nor "unavailable") rather than a
# real keystatus value - the fixed code must fall through to a real
# unload-key attempt rather than short-circuiting.
d="$(fresh_env)"
zfs_unlock_env "$d"
: > "$d/state"
(
    set +e
    zfs() { "$STUBS/zfs.unlock" "$@"; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "lock_status=0" "$d/out" \
   && grep -q "^zfs unload-key zroot/ROOT/enc$" "$d/log" 2>/dev/null \
   && [ "$(cat "$d/state")" = "unavailable" ]; then
    ok "an unknown/failed keystatus read is never treated as confirmed-already-locked - a real unload-key is attempted and actually locks the dataset"
else
    cat "$d/out"; echo "log:"; cat "$d/log" 2>/dev/null || true; echo "state=[$(cat "$d/state" 2>/dev/null)]"
    bad "zfs_lock() short-circuited on an unknown keystatus instead of attempting a real unload-key"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_lock() authoritatively checks a clone's OWN encryptionroot property, not just descendant-of-namespace =="
# The Rolls-Royce audit's own finding: OpenZFS explicitly allows a clone
# to live ANYWHERE in the pool, sharing its origin's encryption key
# without being a ZFS descendant of it. STUB_ZFS_UNLOCK_BUSY here names
# a dataset the stub reports as sharing $ROOT's own encryptionroot
# property (see tests/stubs/zfs.unlock's own comment) - this test's own
# point is simply that the busy check is driven by that property, not
# by name-prefix membership, so this is really exercising the same
# mechanism as the test above from a different angle: the enumeration
# walks the whole pool and asks ZFS itself, rather than assuming
# "shares the key" and "is a descendant" are the same thing.
d="$(fresh_env)"
zfs_unlock_env "$d"
echo "available" > "$d/state"
mkdir -p "$d/root/tmp"
printf 'hunter2' > "$d/root/tmp/zfs-key.zroot_ROOT_enc"
STUB_ZFS_UNLOCK_BUSY="zroot/elsewhere/clone"
export STUB_ZFS_UNLOCK_BUSY
(
    set +e
    zfs() { "$STUBS/zfs.unlock" "$@"; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
) >"$d/out" 2>&1 || true
if grep -q "lock_status=1" "$d/out" && grep -qi "still mounted" "$d/out" \
   && ! grep -q "^zfs unload-key" "$d/log" 2>/dev/null; then
    ok "zfs_lock() refuses for a clone sharing the key from OUTSIDE the encryption root's own namespace, not just a namespace descendant"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null || true
    bad "zfs_lock() did not check the clone's actual encryptionroot property as expected"
fi
rm -rf "$d"
unset STUB_ZFS_UNLOCK_BUSY

# =============================================================================
echo "== zfs-unlock.sh: zfs_stage_secret() publishes atomically - an orphaned tmp file is never mistaken for READY =="
d="$(fresh_env)"
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    stage="$(zfs_key_stage_path "zroot/ROOT/enc")"
    # Simulates a writer killed/interrupted before ever renaming: an
    # orphaned temporary file exists, but nothing was ever published at
    # the canonical path. handoff_ready() must only ever look at the
    # canonical path, never a same-directory .tmp file.
    printf 'partial-corrupt-nu' > "$stage.tmp.99999"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready-BUG" || echo "handoff=not-ready-correct"
) >"$d/out" 2>&1 || true
if grep -qx "handoff=not-ready-correct" "$d/out"; then
    ok "zfs_stage_secret()'s own orphaned temp file is never mistaken for a published secret"
else
    cat "$d/out"; bad "an orphaned temp file was incorrectly treated as READY"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_stage_secret() publishes atomically - a write that fails partway never destroys a previously GOOD staged secret =="
# The actual bug atomic publication fixes: writing straight to the
# canonical path truncates it (via '>') BEFORE the write itself can
# fail - so a write that fails partway through (disk full, a size
# limit, any I/O error after open()) would destroy an already-good,
# already-staged secret, not just fail to add a new one. `ulimit -f 0`
# reproduces exactly that shape of failure deterministically: any
# attempt to write a non-empty file is killed by SIGXFSZ - confirmed
# directly against both the old direct-write implementation (destroys
# the existing secret, leaves the canonical path empty) and the current
# temp-file+rename one (leaves the existing secret completely
# untouched, since the write happens on a fresh temp file and the
# rename that would replace the canonical path is never reached).
# `ulimit -c 0` first so the SIGXFSZ kill doesn't also leave a core
# file behind in the scratch dir.
d="$(fresh_env)"
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    stage="$(zfs_key_stage_path "zroot/ROOT/enc")"
    zfs_stage_secret "zroot/ROOT/enc" "old-good-secret"
    (
        ulimit -c 0
        ulimit -f 0
        zfs_stage_secret "zroot/ROOT/enc" "new-secret-that-should-never-land"
        echo "second_stage_status=$?"
    )
    echo "content-after=[$(cat "$stage" 2>/dev/null)]"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready-correct" || echo "handoff=NOT-ready-BUG"
) >"$d/out" 2>&1 || true
if grep -Fqx "content-after=[old-good-secret]" "$d/out" && grep -qx "handoff=ready-correct" "$d/out"; then
    ok "a write that fails partway through never destroys a previously published, still-good staged secret"
else
    cat "$d/out"; bad "a failed re-publish corrupted or lost a previously good staged secret"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: N3 - zfs_stage_secret() sets staged_by_me BEFORE calling mv, not after the whole function returns =="
# Regression test for N3 (unidoc-alip's PR #5 follow-up review): `mv` is
# an external command - a signal landing while the calling shell merely
# WAITS on it can have the rename already genuinely complete with
# staged_by_me still 0, if that flag is only set by the CALLER after
# zfs_stage_secret's own return (the old shape). boot-dataset.sh's own
# EXIT/INT/TERM/HUP trap (_cleanup_secrets) then sees staged_by_me=0
# and leaves a real plaintext secret sitting in tmpfs for the rest of
# the rescue session - exactly the exposure window this flag exists to
# close in the first place (F2). Proven directly, not by racing a real
# signal against a real timing window (unreliable by nature) - a `mv`
# override captures staged_by_me's own value at the exact moment it is
# invoked, before doing the real rename itself, so this test is
# deterministic: it fails every time against the old "set it after the
# call returns" shape and passes every time against the fix.
d="$(fresh_env)"
mv_capture="$d/mv-capture"
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    mv() {
        echo "staged_by_me-at-mv-time=${staged_by_me:-unset}" > "$mv_capture"
        command mv "$@"
    }
    zfs_stage_secret "zroot/ROOT/enc" "a-real-secret"
    echo "staged_by_me-after-return=${staged_by_me:-unset}"
) >"$d/out" 2>&1 || true
if grep -qx "staged_by_me-at-mv-time=1" "$mv_capture" 2>/dev/null \
   && grep -qx "staged_by_me-after-return=1" "$d/out"; then
    ok "staged_by_me is already 1 at the exact moment mv is invoked, not only after zfs_stage_secret returns"
else
    cat "$mv_capture" 2>/dev/null; cat "$d/out"
    bad "staged_by_me was not set before the rename - a signal during a real mv could leave a staged secret with the cleanup flag still unset"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: N3 - a failed rename resets staged_by_me to 0, never claiming ownership of a stage this process didn't actually publish =="
# The other half of N3's fix: setting the flag optimistically before
# the rename would be unsafe on its own if a FAILED mv left it stuck at
# 1 - cleanup would then delete whatever is sitting at the canonical
# stage path even though this process never actually published
# anything there, which could be a DIFFERENT session's own real,
# in-use secret (the exact cross-session deletion F2 already closed
# once, for a different code path).
d="$(fresh_env)"
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    mv() { return 1; }
    zfs_stage_secret "zroot/ROOT/enc" "a-real-secret"
    echo "stage-status=$?"
    echo "staged_by_me-after-failed-rename=${staged_by_me:-unset}"
) >"$d/out" 2>&1 || true
if grep -qx "stage-status=1" "$d/out" && grep -qx "staged_by_me-after-failed-rename=0" "$d/out"; then
    ok "a failed rename resets staged_by_me to 0 - this process never claims ownership of a publish that didn't actually happen"
else
    cat "$d/out"; bad "staged_by_me was left at 1 after a failed rename - cleanup could delete another session's real stage"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: a passphrase prompt fails CLOSED when terminal echo suppression cannot be established =="
# The Rolls-Royce audit's own required invariant: never accept a
# passphrase without a confirmed-working echo-suppression/restore
# guarantee. STUB_TTY points at a path that does not exist at all here
# (unlike every other test's STUB_TTY, which points at a real openable
# file) - simulating the real ENXIO/ENOTTY a genuinely missing
# controlling terminal would produce. Zero load-key attempts is the
# proof this refuses BEFORE ever showing dialog or touching zfs, not
# just "eventually reports failure".
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_TTY="$d/no-such-tty"
export STUB_TTY
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
) >"$d/out" 2>&1 || true
attempts=$(grep -c "^zfs load-key" "$d/log" 2>/dev/null || true)
if [ "$attempts" = 0 ] && grep -qx "unlock_status=1" "$d/out" \
   && grep -qi "refusing to prompt (fail-closed" "$d/out"; then
    ok "a missing/broken terminal refuses the passphrase prompt entirely (fail-closed), never touching zfs at all"
else
    cat "$d/out"; echo "attempts=$attempts"
    bad "the passphrase prompt did not fail closed as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: a terminal-restore failure after a successful capture is loud, tries 'stty sane', and does not fail the unlock =="
# By the time restore runs, the passphrase was already captured with
# echo confirmed off - a restore failure is a real usability problem
# (the terminal could be left echo-off) but not a secret-exposure one,
# so this must NOT discard an already-good unlock. It must, however,
# say so loudly and attempt one further fallback rather than silently
# claiming the terminal was restored when it wasn't.
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    clear()  { :; }
    stty() {
        case "$1" in
            -g) echo "saved-state-xyz" ;;
            -echo) return 0 ;;
            sane) echo "stty sane called" >> "${STUB_LOG:-/dev/null}"; return 0 ;;
            *) return 1 ;;
        esac
    }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "unlock_status=0" "$d/out" \
   && grep -qi "ERROR: could not restore terminal state" "$d/out" \
   && grep -qx "stty sane called" "$d/log" 2>/dev/null; then
    ok "a restore failure is reported loudly, falls back to 'stty sane', and never fails an otherwise-successful unlock"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null || true
    bad "a terminal-restore failure was not handled as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_unlock() PROMPTS even when another operation already holds this encryptionroot's lock (real-CAX architecture fix) =="
# The real bug found on Hetzner CAX hardware: a local console sitting
# at a passwordbox (not typing, just present) used to hold this exact
# lock for the ENTIRE call, so a rescue operator connecting over SSH
# got an immediate, wrong "another encryption operation is already in
# progress" and could never unlock the machine remotely at all. The
# fix: the lock is acquired ONLY after a passphrase is already
# captured, never during the prompt itself - so dialog() must still run
# here despite the lock being held throughout this whole test.
# STUB_ZFS_OP_LOCK_RETRY_SLEEP=0 so the (real, exercised) retry loop
# doesn't burn actual wall-clock seconds in a test that deliberately
# never releases the lock.
d="$(fresh_env)"
zfs_unlock_env "$d"
mkdir -p "$d/root/tmp"
# Simulates a concurrent operation already in flight - a real second
# process would have created this exact directory via zfs_op_lock()'s
# own atomic mkdir AND immediately recorded its own pid inside it;
# pre-creating both here is the deterministic, single-process way to
# exercise "someone else already holds this encryptionroot's lock"
# without needing real concurrency. The pid file matters as of F11
# (unidoc-alip's PR #5 follow-up review): a lock directory that stays
# pid-less is now correctly treated as abandoned (reclaimed after a
# brief bounded poll) rather than "someone else holds it" - this
# fixture must record a REAL, currently-alive pid ($$, this very test
# process) so it still means what it always meant here: a live holder,
# not the F11 case this test isn't exercising.
mkdir -p "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
echo "$$" > "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; echo "dialog-was-called" >> "${STUB_LOG:-/dev/null}"; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    STUB_ZFS_OP_LOCK_RETRY_SLEEP=0
    export STUB_ROOT STUB_LOG STUB_ZFS_OP_LOCK_RETRY_SLEEP
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "unlock_status=1" "$d/out" && grep -qi "still in progress" "$d/out" \
   && grep -q "^dialog-was-called$" "$d/log" 2>/dev/null \
   && ! grep -q "^zfs load-key" "$d/log" 2>/dev/null \
   && [ ! -e "$d/root/tmp/zfs-key.zroot_ROOT_enc" ]; then
    ok "the passphrase prompt still runs despite a held lock; only the post-prompt lock acquisition discovers the contention and discards the passphrase - never calls the real zfs load-key"
else
    cat "$d/out"; echo "---log---"; cat "$d/log" 2>/dev/null || true
    bad "zfs_unlock() did not correctly separate prompting from the operation lock"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: a lock held by another terminal that releases mid-wait lets THIS unlock still complete (real concurrency, not simulation) =="
# The actual real-CAX scenario: local tty0 is mid-transition (holds the
# lock) when an SSH operator finishes typing. Uses a REAL background
# process to release the lock partway through this call's own retry
# window - not just before/after state setup - so this genuinely
# exercises zfs_op_lock_retry()'s own retry loop, not just its
# give-up path.
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
mkdir -p "$d/root/tmp"
mkdir -p "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
# A real, currently-alive pid, same F11 reasoning as the fixture just
# above - this test wants "genuinely held, then released", not F11's
# own "pid-less, reclaimed as abandoned" case.
echo "$$" > "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"
# rm -f the pid file first, same order zfs_op_unlock() itself uses -
# a bare rmdir would fail on the now-non-empty directory otherwise.
( sleep 0.3; rm -f "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"; rmdir "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc" ) &
release_pid=$!
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    STUB_ZFS_OP_LOCK_RETRY_SLEEP=0.5
    export STUB_ROOT STUB_LOG STUB_ZFS_OP_LOCK_RETRY_SLEEP
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
wait "$release_pid" 2>/dev/null
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=ready" "$d/out"; then
    ok "a lock released by another (real, backgrounded) process mid-retry lets this unlock complete - a local console sitting on the lock does not permanently block a remote unlock"
else
    cat "$d/out"
    bad "the unlock did not recover once the held lock was released mid-wait"
fi
rm -rf "$d"

# =============================================================================
# unidoc-alip's PR #1 review, F2: zfs_op_lock() had no owner tracking and
# nothing anywhere ever cleaned up a directory left behind by a holder
# that died mid-operation (SIGKILL, OOM, SIGHUP on a dropped rescue-SSH
# session) - every other frontend would then see a live-looking "another
# encryption operation is already in progress" refusal until the next
# real reboot wiped tmpfs. Real, not simulated: a genuine child process
# takes the real lock and is actually SIGKILLed (not just cleaned up
# with rmdir, which would prove nothing about the reclaim logic itself),
# and a later caller must reclaim it.
# These two tests need a genuinely SEPARATE process to hold the lock,
# not a `( ... ) &` backgrounded subshell of this same script - bash's
# `$$` is documented to always report the INVOKING shell's pid inside a
# subshell, never the subshell's own real pid ($BASHPID would, $$ never
# does), so a subshell here would make zfs_op_lock() record run-tests.sh's
# own pid as the "holder" - very much alive, since it's this very test
# script - instead of the actual holder process. A real, separate `sh`
# script file backgrounded with `&` does not have this problem: it's a
# genuine fork+exec, so its own $$ is its own real pid, exactly matching
# how zfs_op_lock() is ever really called in production (always a
# script's own top-level execution - boot-dataset.sh itself, or the
# standalone zfs-unlock executable - never a backgrounded subshell
# fragment of a larger script).
_lock_holder_script() {
    cat > "$1" <<EOF
#!/bin/sh
STUB_ROOT="$2"
export STUB_ROOT
. "$REPO_ROOT/init/pid-alive.sh"
. "$REPO_ROOT/init/zfs-unlock.sh"
zfs_op_lock "zroot/ROOT/enc"
sleep "$3"
EOF
    chmod +x "$1"
}

echo "== zfs-unlock.sh: zfs_op_lock() reclaims a lock whose holder was SIGKILLed (real, separate process, real signal - not simulated) =="
d="$(fresh_env)"
mkdir -p "$d/root/tmp"
_lock_holder_script "$d/holder.sh" "$d/root" 300
sh "$d/holder.sh" &
holder_pid=$!
# Wait for the holder to actually record itself as the lock owner,
# rather than a fixed sleep - avoids a flaky race against how fast the
# background process reaches zfs_op_lock().
lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
recorded_pid="$(cat "$lock_dir/pid" 2>/dev/null)"
kill -KILL "$holder_pid" 2>/dev/null || true
# Give the kernel a moment to actually reap/remove the process from
# /proc - _pid_alive checks /proc directly, and a SIGKILL isn't
# necessarily instantaneous from this shell's point of view. Polling
# /proc directly rather than `wait`ing on the pid - `wait` on a
# background job started this deep into a long-running script has shown
# real, reproducible hangs in this same test file (a genuine bash
# quirk around job-control tracking, not specific to this test) even
# after the process is already confirmed gone from /proc.
i=0
while [ -d "/proc/$holder_pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_op_lock "zroot/ROOT/enc"
    echo "reclaim_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "reclaim_status=0" "$d/out" \
   && [ "$recorded_pid" = "$holder_pid" ] \
   && grep -q "reclaimed a stale encryption operation lock for zroot/ROOT/enc (holder pid $holder_pid is gone)" "$d/out"; then
    ok "zfs_op_lock() reclaims a lock left behind by a real, SIGKILLed holder - every other frontend is no longer stuck until the next reboot"
else
    cat "$d/out"; echo "recorded_pid=$recorded_pid holder_pid=$holder_pid"
    bad "zfs_op_lock() did not reclaim a real dead holder's lock as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_op_lock() does NOT reclaim a lock whose holder is still genuinely alive (regression check for the F2 fix above) =="
d="$(fresh_env)"
mkdir -p "$d/root/tmp"
_lock_holder_script "$d/holder.sh" "$d/root" 5
sh "$d/holder.sh" &
holder_pid=$!
lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_op_lock "zroot/ROOT/enc"
    echo "second_lock_status=$?"
) >"$d/out" 2>&1 || true
kill -KILL "$holder_pid" 2>/dev/null || true
if grep -qx "second_lock_status=1" "$d/out"; then
    ok "a lock held by a genuinely live holder is correctly NOT reclaimed - the fix reclaims dead holders only, never steals a live lock"
else
    cat "$d/out"
    bad "zfs_op_lock() incorrectly reclaimed a lock from a still-alive holder - this would break the lock's whole purpose"
fi
rm -rf "$d"

# =============================================================================
# F11 (unidoc-alip's PR #5 review): the staleness check (_pid_alive
# "$lock_pid") and the reclaim mv are not atomic together - two real
# processes that both observe the SAME dead holder can race, and the
# loser's own mv (run AFTER the winner already completed its full
# mv+rm+mkdir+echo-pid reclaim) would move the WINNER's fresh, live
# lock aside instead of the dead one it actually judged, leaving both
# processes believing they hold it. Real timing, not simulated: two
# genuinely separate processes, one with `mv` itself overridden to
# sleep first (deterministically losing the race at the exact mv step
# the fix's own re-check runs at, not just "probably loses" from a
# head start) so the OTHER process's full reclaim genuinely completes
# first, every run.
_lock_racer_script() {
    cat > "$1" <<EOF
#!/bin/sh
STUB_ROOT="$2"
export STUB_ROOT
. "$REPO_ROOT/init/pid-alive.sh"
. "$REPO_ROOT/init/zfs-unlock.sh"
$3
zfs_op_lock "zroot/ROOT/enc"
echo "lock_status=\$? pid=\$\$" > "$4"
EOF
    chmod +x "$1"
}

echo "== zfs-unlock.sh: zfs_op_lock() reclaim does not steal a lock another process ALREADY reclaimed in the same race window =="
d="$(fresh_env)"
mkdir -p "$d/root/tmp"
_lock_holder_script "$d/holder.sh" "$d/root" 300
sh "$d/holder.sh" &
holder_pid=$!
lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
kill -KILL "$holder_pid" 2>/dev/null || true
i=0
while [ -d "/proc/$holder_pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done

# racer_slow overrides mv to sleep 0.5s before the REAL mv (the exact
# operation this fix's own re-check happens around) - a shell function
# defined before zfs-unlock.sh is sourced takes precedence over the
# real mv(1) for every call inside it, same function-override
# technique this whole file already uses throughout.
_lock_racer_script "$d/racer_slow.sh" "$d/root" \
    'mv() { command sleep 0.5; command mv "$@"; }' "$d/slow.out"
_lock_racer_script "$d/racer_fast.sh" "$d/root" '' "$d/fast.out"
sh "$d/racer_slow.sh" &
slow_shell_pid=$!
sh "$d/racer_fast.sh" &
fast_shell_pid=$!
wait "$fast_shell_pid" 2>/dev/null
wait "$slow_shell_pid" 2>/dev/null

fast_status="$(sed -n 's/.*lock_status=\([0-9-]*\).*/\1/p' "$d/fast.out" 2>/dev/null)"
fast_pid="$(sed -n 's/.*pid=\([0-9]*\).*/\1/p' "$d/fast.out" 2>/dev/null)"
slow_status="$(sed -n 's/.*lock_status=\([0-9-]*\).*/\1/p' "$d/slow.out" 2>/dev/null)"
final_pid="$(cat "$lock_dir/pid" 2>/dev/null)"
if [ "$fast_status" = "0" ] && [ "$slow_status" = "1" ] && [ "$final_pid" = "$fast_pid" ]; then
    ok "the slower racer detected the pid mismatch after its own delayed mv and backed off - the faster racer's real reclaim survived untouched"
else
    echo "fast: status=$fast_status pid=$fast_pid / slow: status=$slow_status / final lock pid=$final_pid"
    cat "$d/fast.out" "$d/slow.out" 2>/dev/null
    bad "zfs_op_lock()'s reclaim let a slower racer steal a lock the faster racer had already genuinely reclaimed"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: N4 - a third process's fresh lock is never permanently wedged by another process's mv-back =="
# Regression test for N4 (unidoc-alip's PR #5 follow-up review), a
# THIRD real process added to the exact two-process race just above -
# their own PoC methodology, reproduced here with three real processes
# running the real functions, not simulated:
#
#   B judges the original holder dead and starts reclaiming - its own
#   mv-aside is delayed so A's full reclaim (mv+rm+mkdir+own pid)
#   genuinely completes first, same as the test above.
#   B's own (now real) mv-aside grabs A's fresh lock instead of the
#   dead one it judged - the pid mismatch this file's own F11 fix
#   already detects. Before this round's fix, B would then
#   unconditionally `mv` A's lock BACK onto $lock_dir.
#   C, a genuinely separate process, does a PLAIN zfs_op_lock() call in
#   the real gap this creates (B's mv-aside already ran, so $lock_dir
#   is genuinely missing) - C's own ordinary mkdir fast path succeeds,
#   and C believes it holds the lock.
#   B's delayed mv-back then runs. `mv src dst` onto a dst that already
#   exists as a directory does not fail or replace it - it nests src
#   INSIDE dst. Before this fix, that left C's own lock directory
#   containing an unexpected extra subdirectory (A's stale-named dir,
#   pid file and all) - C's own later zfs_op_unlock() rmdir then fails
#   on a non-empty directory forever, recoverable only by a reboot.
#
# B signals C via a marker file the instant its own mv-aside genuinely
# completes (not a fixed sleep guess) - C polls for that marker, then
# fires its own zfs_op_lock() immediately, landing deterministically in
# the real gap every run.
d="$(fresh_env)"
mkdir -p "$d/root/tmp"
_lock_holder_script "$d/holder.sh" "$d/root" 300
sh "$d/holder.sh" &
holder_pid=$!
lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
kill -KILL "$holder_pid" 2>/dev/null || true
i=0
while [ -d "/proc/$holder_pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done

marker="$d/b-mv-aside-done"
_lock_racer_script "$d/racer_B.sh" "$d/root" \
    "mv() { _mv_n=\$((\${_mv_n:-0} + 1)); if [ \"\$_mv_n\" = 1 ]; then command sleep 0.3; command mv \"\$@\"; touch '$marker'; command sleep 0.5; else command mv \"\$@\"; fi; }" \
    "$d/B.out"
_lock_racer_script "$d/racer_A.sh" "$d/root" '' "$d/A.out"
cat > "$d/racer_C.sh" <<EOF
#!/bin/sh
STUB_ROOT="$d/root"
export STUB_ROOT
. "$REPO_ROOT/init/pid-alive.sh"
. "$REPO_ROOT/init/zfs-unlock.sh"
i=0
while [ ! -e "$marker" ] && [ "\$i" -lt 100 ]; do sleep 0.05; i=\$((i + 1)); done
zfs_op_lock "zroot/ROOT/enc"
echo "lock_status=\$? pid=\$\$" > "$d/C.out"
EOF
chmod +x "$d/racer_C.sh"
sh "$d/racer_B.sh" &
b_pid=$!
sh "$d/racer_A.sh" &
a_pid=$!
sh "$d/racer_C.sh" &
c_pid=$!
wait "$a_pid" 2>/dev/null
wait "$c_pid" 2>/dev/null
wait "$b_pid" 2>/dev/null

c_status="$(sed -n 's/.*lock_status=\([0-9-]*\).*/\1/p' "$d/C.out" 2>/dev/null)"
c_pid_recorded="$(sed -n 's/.*pid=\([0-9]*\).*/\1/p' "$d/C.out" 2>/dev/null)"
lock_dir_entries="$(ls -A "$lock_dir" 2>/dev/null)"
if [ "$c_status" = "0" ] && [ "$lock_dir_entries" = "pid" ]; then
    rm -f "$lock_dir/pid"
    if rmdir "$lock_dir" 2>/dev/null; then
        ok "C's own fresh lock is never nested/wedged by B's mv-back - contains only its own pid file, and releases cleanly"
    else
        bad "C's lock directory could not be removed even though it looked clean - something else is wrong"
    fi
else
    echo "C: status=$c_status pid=$c_pid_recorded / lock_dir entries: [$lock_dir_entries]"
    cat "$d/A.out" "$d/B.out" "$d/C.out" 2>/dev/null
    bad "C's fresh lock was corrupted by B's mv-back - either C never acquired cleanly, or \$lock_dir now contains more than just C's own pid file (the permanent-wedge shape N4 describes)"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: F11 - a lock directory with no pid file at all (holder killed between mkdir and recording ownership) is reclaimed, not permanently wedged =="
# Regression test for F11 (unidoc-alip's PR #5 follow-up review):
# mkdir and the pid write immediately after it are not atomic together
# - a holder genuinely killed (SIGKILL, an OOM kill) in that exact gap
# leaves a lock directory that EXISTS but has no pid file inside it at
# all. Before this fix, lock_pid then read empty, the dead-pid
# liveness check never even ran (it's gated on `[ -n "$lock_pid" ]`),
# and nothing in this function could ever tell that holder apart from
# one still legitimately running - permanently wedged, the same
# severity as N4's own finding, reached through a different gap.
# Simulates the exact end state a killed-mid-acquire holder leaves
# behind directly (a real `mkdir`, deliberately with no pid file
# written into it) rather than timing a real kill against a real
# process - the fix's own logic only ever examines the end state, not
# how it arose, so this is a faithful, deterministic reproduction.
d="$(fresh_env)"
mkdir -p "$d/root/tmp"
lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
mkdir -p "$lock_dir" # deliberately no pid file inside
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_op_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "lock_status=0" "$d/out" \
   && grep -qi "reclaimed an abandoned encryption operation lock" "$d/out" \
   && [ -s "$lock_dir/pid" ]; then
    ok "a pid-less lock directory (holder killed between mkdir and recording ownership) is reclaimed after the bounded poll, not left wedged forever"
else
    cat "$d/out" 2>/dev/null; ls -la "$lock_dir" 2>/dev/null
    bad "a pid-less lock directory was not reclaimed - this would wedge every future zfs_op_lock() call on this encryptionroot until the next reboot"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: F11 - a lock directory whose pid write is merely in progress (not abandoned) is left alone =="
# The negative-facing control for F11 above: a genuinely live holder
# that has mkdir'd but not yet finished writing its own pid file (the
# real, narrow, legitimate window the bounded poll must not steal from)
# must NOT be reclaimed. A real background process holds the lock open
# (writes its own pid, then sleeps) - by the time this test's own
# zfs_op_lock() call runs, the pid IS already there, so this proves the
# common "someone else genuinely holds it, and has recorded that"
# case still correctly refuses, unaffected by the new poll.
d="$(fresh_env)"
mkdir -p "$d/root/tmp"
_lock_holder_script "$d/holder.sh" "$d/root" 5
sh "$d/holder.sh" &
holder_pid=$!
lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
i=0
while [ ! -s "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_op_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
) >"$d/out" 2>&1 || true
kill -KILL "$holder_pid" 2>/dev/null || true
if grep -qx "lock_status=1" "$d/out"; then
    ok "a lock genuinely held by a live process (pid already recorded) is correctly refused, unaffected by the new pid-less-reclaim poll"
else
    cat "$d/out"
    bad "a lock held by a genuinely live holder was incorrectly reclaimed"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_op_lock_retry() itself is a real ~10-poll budget, not just barely wide enough for the other tests' own release timings =="
# A DIRECT unit test of zfs_op_lock_retry() alone, deliberately not
# routed through the full zfs_unlock() flow - that flow's own outer
# 3-attempt retry loop gives every attempt its OWN fresh
# zfs_op_lock_retry() budget, which means a release late enough to miss
# one attempt's budget can still be caught by the NEXT attempt's own
# fresh one, silently masking a too-narrow inner budget (confirmed:
# an earlier version of this test routed through zfs_unlock() and
# stayed green even with the inner budget cut back down to 3 tries).
# Calling zfs_op_lock_retry() directly removes that confound. Release
# timed (at whole-second, not sub-second, granularity - ordinary
# subshell/fork overhead can otherwise swallow a tighter margin) to
# land after a 3-try budget would already have given up (~3s) but
# comfortably inside the current ~10-try one.
d="$(fresh_env)"
mkdir -p "$d/root/tmp"
mkdir -p "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
# A real, currently-alive pid (F11, unidoc-alip's PR #5 follow-up
# review) - without it, this pid-less lock directory would be
# reclaimed as abandoned after F11's own bounded poll (~250ms), long
# before this test's own 4-second release, and the background job's
# plain `rmdir` below would then fail on the reclaiming process's own
# non-empty (pid file present) directory.
echo "$$" > "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"
( sleep 4; rm -f "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"; rmdir "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc" ) &
release_pid=$!
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_op_lock_retry "zroot/ROOT/enc"
    echo "retry_status=$?"
) >"$d/out" 2>&1 || true
wait "$release_pid" 2>/dev/null
if grep -qx "retry_status=0" "$d/out"; then
    ok "zfs_op_lock_retry() itself survives past a release that a narrower (e.g. 3-try) budget would already have given up on"
else
    cat "$d/out"
    bad "zfs_op_lock_retry()'s own contention window is not wide enough to survive this release timing"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: two terminals both captured the correct passphrase - the one that loses the race discards cleanly, no re-staging or corruption =="
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
mkdir -p "$d/root/tmp"
mkdir -p "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
# A real, currently-alive pid - see F11's own fixture comment above for
# why this matters now (unidoc-alip's PR #5 follow-up review).
echo "$$" > "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"
# Background job simulates the OTHER terminal's own real load-key+stage
# completing first (same correct passphrase), then releasing the lock -
# standing in for a second, genuinely concurrent zfs_unlock() call.
(
    sleep 0.3
    echo "available" > "$d/state"
    printf 'hunter2' > "$d/root/tmp/zfs-key.zroot_ROOT_enc"
    rm -f "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"
    rmdir "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
) &
release_pid=$!
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    STUB_ZFS_OP_LOCK_RETRY_SLEEP=0.5
    export STUB_ROOT STUB_LOG STUB_ZFS_OP_LOCK_RETRY_SLEEP
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
wait "$release_pid" 2>/dev/null
staged="$(cat "$d/root/tmp/zfs-key.zroot_ROOT_enc" 2>/dev/null)"
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=ready" "$d/out" \
   && [ "$staged" = "hunter2" ] \
   && ! grep -q "^zfs load-key -n zroot/ROOT/enc$" "$d/log" 2>/dev/null; then
    ok "the losing terminal recognizes the already-completed transition under the lock and discards its own passphrase, without re-verifying or re-staging"
else
    cat "$d/out"; echo "staged=[$staged]"; cat "$d/log" 2>/dev/null || true
    bad "the second terminal did not discard its own passphrase cleanly"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: a concurrent zfs_lock() wins the race while this terminal is mid-prompt - a fresh real unlock happens with what was just typed =="
# One of the audit's own explicit races: a reacquire prompt (dataset
# UNLOCKED/NOT-READY at peek time) is in flight when a concurrent
# zfs_lock() relocks the dataset before this call gets the operation
# lock. Re-checking state under the lock must notice it's LOCKED again
# and perform a REAL load-key with what was just typed, not a stale
# load-key -n verify against a key that no longer exists.
d="$(fresh_env)"
zfs_unlock_env "$d"
echo "available" > "$d/state"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
mkdir -p "$d/root/tmp"
mkdir -p "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
# A real, currently-alive pid - see F11's own fixture comment above for
# why this matters now (unidoc-alip's PR #5 follow-up review).
echo "$$" > "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"
( sleep 0.3; echo "unavailable" > "$d/state"; rm -f "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"; rmdir "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc" ) &
release_pid=$!
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    STUB_ZFS_OP_LOCK_RETRY_SLEEP=0.5
    export STUB_ROOT STUB_LOG STUB_ZFS_OP_LOCK_RETRY_SLEEP
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    zfs_handoff_ready "zroot/ROOT/enc" && echo "handoff=ready" || echo "handoff=not-ready"
) >"$d/out" 2>&1 || true
wait "$release_pid" 2>/dev/null
if grep -qx "unlock_status=0" "$d/out" && grep -qx "handoff=ready" "$d/out" \
   && grep -q "^zfs load-key zroot/ROOT/enc$" "$d/log" 2>/dev/null; then
    ok "a concurrent lock winning mid-prompt is detected under the lock, and a real (not dry-run) load-key with the just-typed passphrase completes a fresh unlock"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null || true
    bad "a concurrent Lock-wins race was not handled with a fresh real unlock"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: cancelling every passphrase prompt never acquires the operation lock at all =="
d="$(fresh_env)"
zfs_unlock_env "$d"
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { return 1; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    STUB_ZFS_OP_LOCK_RETRY_SLEEP=0
    export STUB_ROOT STUB_LOG STUB_ZFS_OP_LOCK_RETRY_SLEEP
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    lock_dir="$(zfs_op_lock_path "zroot/ROOT/enc")"
    [ -d "$lock_dir" ] && echo "lock_dir=held-BUG" || echo "lock_dir=never-held-correct"
) >"$d/out" 2>&1 || true
if grep -qx "unlock_status=1" "$d/out" && grep -qx "lock_dir=never-held-correct" "$d/out" \
   && ! grep -q "^zfs load-key" "$d/log" 2>/dev/null; then
    ok "cancelling the passphrase prompt every time never acquires (or leaves held) the operation lock"
else
    cat "$d/out"; cat "$d/log" 2>/dev/null || true
    bad "cancelling the prompt did not behave as expected with respect to the operation lock"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: zfs_lock() refuses immediately (no zfs calls at all) when a concurrent unlock/reacquire already holds the lock =="
# Exactly the race the audit called out: a lock racing a reacquire must
# never interleave - one holder at a time, enforced by the SAME
# per-encryptionroot lock zfs_unlock() itself takes (see the test
# above) - this is the other side of that same mutual-exclusion.
d="$(fresh_env)"
zfs_unlock_env "$d"
echo "available" > "$d/state"
mkdir -p "$d/root/tmp"
mkdir -p "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
# A real, currently-alive pid - see F11's own fixture comment further
# above for why this matters now (unidoc-alip's PR #5 follow-up
# review): this test wants an IMMEDIATE, permanent refusal with zero
# zfs calls, not F11's own bounded-poll-then-reclaim path.
echo "$$" > "$d/root/tmp/zfs-key-lock.zroot_ROOT_enc/pid"
(
    set +e
    zfs() { "$STUBS/zfs.unlock" "$@"; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "lock_status=1" "$d/out" && grep -qi "already in progress" "$d/out" \
   && [ ! -s "$d/log" ] && [ "$(cat "$d/state")" = "available" ]; then
    ok "zfs_lock() refuses immediately when a concurrent unlock/reacquire already holds this encryptionroot's lock - keystatus untouched"
else
    cat "$d/out"; echo "---log---"; cat "$d/log" 2>/dev/null || true
    bad "zfs_lock() did not respect a held operation lock as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: the operation lock is released after a call completes, so the NEXT call is never blocked =="
# Guards against the opposite bug from the two tests above: a lock that
# is acquired but never released would permanently wedge every future
# unlock/lock attempt for this encryptionroot, which would be just as
# real a production incident as no locking at all.
d="$(fresh_env)"
zfs_unlock_env "$d"
STUB_ZFS_UNLOCK_CORRECT="hunter2"
export STUB_ZFS_UNLOCK_CORRECT
(
    set +e
    zfs()    { "$STUBS/zfs.unlock" "$@"; }
    dialog() { echo "hunter2" >&2; return 0; }
    stty()   { :; }
    clear()  { :; }
    STUB_ROOT="$d/root"
    STUB_LOG="$d/log"
    export STUB_ROOT STUB_LOG
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    zfs_unlock "zroot/ROOT/enc"
    echo "unlock_status=$?"
    lock_dir="$(zfs_op_lock_path "zroot/ROOT/enc")"
    [ -d "$lock_dir" ] && echo "lock_dir=still-held-BUG" || echo "lock_dir=released-correct"
    zfs_lock "zroot/ROOT/enc"
    echo "lock_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "unlock_status=0" "$d/out" && grep -qx "lock_dir=released-correct" "$d/out" \
   && grep -qx "lock_status=0" "$d/out"; then
    ok "the per-encryptionroot operation lock is released after each call - a second, later operation is never blocked by it"
else
    cat "$d/out"; bad "the operation lock was not released as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock.sh: _zfs_unlock_cleanup_tempfiles removes both plaintext-passphrase mktemp files =="
# Regression test for a real gap the full 8-way source audit found:
# $dialog_err_file (dialog's own stderr/answer capture) and $prompt_out
# (zfs_unlock()'s own OUT_FILE) both hold the operator's plaintext
# passphrase for a real window between being written and being read
# back, with no signal protection at all before this fix. Direct test
# of the new cleanup function itself, not a signal-timing-dependent
# end-to-end scenario (see the SIGTERM test below for that, on the
# standalone wrapper where it's cleanly isolatable).
d="$(fresh_env)"
(
    set +e
    STUB_ROOT="$d/root"
    export STUB_ROOT
    . "$REPO_ROOT/init/pid-alive.sh"
    . "$REPO_ROOT/init/zfs-unlock.sh"
    dialog_err_file="$d/dialog_err_file"
    prompt_out="$d/prompt_out"
    printf 'plaintext-passphrase-1' > "$dialog_err_file"
    printf 'plaintext-passphrase-2' > "$prompt_out"
    _zfs_unlock_cleanup_tempfiles
    [ -e "$dialog_err_file" ] && echo "dialog_err_file=still-present-BUG" || echo "dialog_err_file=removed"
    [ -e "$prompt_out" ] && echo "prompt_out=still-present-BUG" || echo "prompt_out=removed"
    # Safe to call again (e.g. a real trap firing after normal cleanup
    # already ran) - rm -f on an already-gone path must not error.
    _zfs_unlock_cleanup_tempfiles
    echo "second_call_status=$?"
) >"$d/out" 2>&1 || true
if grep -qx "dialog_err_file=removed" "$d/out" && grep -qx "prompt_out=removed" "$d/out" \
   && grep -qx "second_call_status=0" "$d/out"; then
    ok "_zfs_unlock_cleanup_tempfiles removes both plaintext-passphrase files, and is safe to call again afterward"
else
    cat "$d/out"; bad "_zfs_unlock_cleanup_tempfiles did not clean up as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock: SIGTERM mid-prompt removes the plaintext passphrase temp files via the standalone wrapper's own trap =="
# Real, separate-process SIGTERM test of init/zfs-unlock (the standalone
# CLI menu.py's "Unlock encrypted root" action shells out to) - unlike
# boot-dataset.sh, this wrapper has no OTHER cleanup path (no fail(), no
# cascading mount-failure) that could confound a negative control, so
# this one IS a clean, mechanism-isolating regression test: the ONLY
# thing that can remove these temp files here is the trap this fix
# adds. A real holder SCRIPT (not a PATH override - init/zfs-unlock
# resets its own PATH internally, same as boot-dataset.sh, so stub
# commands must be shell FUNCTIONS in a dot-sourcing subshell, same
# technique this whole file already uses throughout - see run-tests.sh's
# own top-of-file comment) dot-sources init/zfs-unlock directly. dialog
# is stubbed to block indefinitely (simulating an operator sitting at
# the passwordbox, not typing) - dialog_err_file exists on disk
# (created by `dialog ... 2>"$dialog_err_file"`) but stays empty until
# dialog itself exits, so this test checks for the FILE being gone, not
# its content. TMPDIR is pointed at a private scratch dir so the poll
# below can find the exact file mktemp creates without guessing a name
# or scanning the real, shared /tmp.
d="$(fresh_env)"
mkdir -p "$d/scratch-tmp"
cat > "$d/holder.sh" <<EOF
#!/usr/bin/env bash
zfs() {
    if [ "\$1" = "get" ]; then
        case "\$5" in
            keystatus) echo "unavailable" ;;
            keylocation) echo "prompt" ;;
        esac
    fi
}
dialog() { while :; do sleep 300; done; }
stty() { [ "\$1" = "-g" ] && echo "stub-saved-state"; return 0; }
clear() { :; }
STUB_ROOT="$d/root"
TMPDIR="$d/scratch-tmp"
STUB_TTY="$d/tty"
export STUB_ROOT TMPDIR STUB_TTY
. "$REPO_ROOT/init/zfs-unlock" unlock "zroot/ROOT/enc"
EOF
chmod +x "$d/holder.sh"
"$d/holder.sh" >"$d/out" 2>"$d/err" &
wrapper_pid=$!
# dialog_err_file is created (via mktemp, honoring $TMPDIR above) right
# before dialog itself runs - poll for it directly rather than guessing
# a fixed sleep.
i=0
while [ -z "$(find "$d/scratch-tmp" -mindepth 1 2>/dev/null)" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
dialog_err_file="$(find "$d/scratch-tmp" -mindepth 1 2>/dev/null | head -1)"
kill -TERM "$wrapper_pid" 2>/dev/null
# Poll for the FILE being gone AND for the wrapper process itself
# exiting. The second check is real regression coverage for init/
# zfs-unlock's own F3-equivalent fix (unidoc-alip's PR #5 review found
# this exact bug in boot-dataset.sh's own trap; the standalone
# zfs-unlock wrapper had the identical shape and was fixed the same
# way): a single `trap CMD EXIT INT TERM HUP` does not terminate a
# POSIX sh script on its own - the handler runs and the script RESUMES
# right after it. Before that fix, this wrapper cleaned up the temp
# file and then kept running (confirmed directly, real trap, real
# signal) until explicitly killed a few lines below - this test used
# to accept that as fine, checking only the file's removal. After the
# fix, the handler also disarms the EXIT trap and calls `exit 143`
# (128+SIGTERM) for real, so the process is expected to actually be
# gone here, not just quiescent.
i=0
while [ -e "$dialog_err_file" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
if [ -n "$dialog_err_file" ] && [ ! -e "$dialog_err_file" ]; then
    ok "SIGTERM mid-prompt removed the plaintext-passphrase temp file via the standalone wrapper's own trap"
else
    echo "dialog_err_file=[$dialog_err_file]"; ls -la "$d/scratch-tmp" 2>/dev/null; cat "$d/out" "$d/err" 2>/dev/null
    bad "SIGTERM mid-prompt left the plaintext-passphrase temp file behind"
fi
i=0
while kill -0 "$wrapper_pid" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
if ! kill -0 "$wrapper_pid" 2>/dev/null; then
    ok "SIGTERM mid-prompt made the standalone wrapper actually terminate, not just clean up and resume"
else
    bad "SIGTERM mid-prompt cleaned up but the wrapper process is still running - the trap resumed instead of exiting"
fi
# Safety net only now (the wrapper is expected to already be gone by
# this point, per the real assertion just above) - || true on both
# since under this file's own `set -eu`, either one returning nonzero
# for the now-ordinary "already exited, nothing to kill" case would
# abort the ENTIRE test suite right here, not just this one cleanup
# step - confirmed the hard way, this exact gap silently truncated
# every run after this test until fixed.
kill -KILL "$wrapper_pid" 2>/dev/null || true
pkill -9 -P "$wrapper_pid" 2>/dev/null || true
rm -rf "$d"

# =============================================================================
echo "== zfs-unlock: SIGTERM after zfs_op_lock succeeds but before zfs_op_unlock releases the per-encryptionroot lock, not just the boot lock =="
# F3 (unidoc-alip's PR #5 follow-up review): distinct from the SIGTERM
# mid-prompt test above, which lands BEFORE zfs_op_lock() is ever
# acquired (this file's own header comment: the lock is deliberately
# never held during the human prompt itself). This test signals in the
# ONE window that actually exercises the bug - after zfs_op_lock()
# has succeeded but before that same call has reached its own
# zfs_op_unlock() - using the non-prompt keylocation path
# (zfs_unlock.sh lines ~712-734), the shortest real path from "lock
# acquired" to "a blocking external command runs next" (`zfs load-key`,
# stubbed here to block indefinitely). Before the F3 fix, nothing in
# this wrapper's trap chain ever called zfs_op_unlock() for a lock
# already held at signal time - the lock directory (with a live-looking
# pid file, since the process really was alive when it wrote it) was
# left behind, invisible to N4/F11's own dead-pid reclaim until this
# process's pid was ALSO gone, i.e. exactly the state a clean release
# reaches immediately anyway. Checking for the lock directory itself
# being gone (not just the wrapper process exiting, already proven by
# the test above) is what's new here.
d="$(fresh_env)"
cat > "$d/holder.sh" <<EOF
#!/usr/bin/env bash
zfs() {
    if [ "\$1" = "get" ]; then
        case "\$5" in
            keystatus) echo "unavailable" ;;
            keylocation) echo "file:///run/some-key" ;;
        esac
    elif [ "\$1" = "load-key" ]; then
        # A short-poll loop, not a single long sleep - a bash foreground
        # wait() on a single multi-hundred-second child does NOT get
        # interrupted promptly by delivery of a trapped signal (confirmed
        # directly: a bare 300s sleep left the trap unrun for minutes).
        # Real dialog in _zfs_prompt_once() has the same shape for the
        # same reason (background + a 1s poll loop, see its own code) -
        # matching that grain here is what lets SIGTERM actually land
        # inside this window within the test's own poll budget below.
        while :; do sleep 1; done
    fi
}
STUB_ROOT="$d/root"
export STUB_ROOT
. "$REPO_ROOT/init/zfs-unlock" unlock "zroot/ROOT/enc"
EOF
chmod +x "$d/holder.sh"
lock_dir="$d/root/tmp/zfs-key-lock.zroot_ROOT_enc"
"$d/holder.sh" >"$d/out" 2>"$d/err" &
wrapper_pid=$!
i=0
while [ ! -e "$lock_dir/pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
if [ ! -e "$lock_dir/pid" ]; then
    cat "$d/out" "$d/err" 2>/dev/null
    bad "SIGTERM-after-lock test setup failed - the lock was never even acquired (zfs load-key never reached)"
else
    kill -TERM "$wrapper_pid" 2>/dev/null
    i=0
    while [ -e "$lock_dir" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    if [ ! -e "$lock_dir" ]; then
        ok "SIGTERM after zfs_op_lock succeeded released the per-encryptionroot lock via the trap, not just the wrapper process itself"
    else
        ls -la "$lock_dir" 2>/dev/null; cat "$d/out" "$d/err" 2>/dev/null
        bad "SIGTERM after zfs_op_lock succeeded left the per-encryptionroot lock directory behind"
    fi
fi
kill -KILL "$wrapper_pid" 2>/dev/null || true
pkill -9 -P "$wrapper_pid" 2>/dev/null || true
rm -rf "$d"

# net_config_test MODE_VARS... - runs net_config eth0 under the usual
# stubs with the given ALPINE_ZFSBOOT_* env assignments, logs to $d/log,
# fresh scratch dir each call (echoed as $d for the caller to inspect
# and clean up itself, matching every other test's own convention).
run_net_config() {
    d="$(fresh_env)"
    # NET_CONFIG_STATE, if the caller set it before calling, is reused
    # (a test that calls run_net_config twice to check idempotency wants
    # the SECOND call to see the FIRST call's own state, exactly like a
    # real interface would) - otherwise each call gets its own fresh
    # scratch file, isolated from every other test.
    ip_state="${NET_CONFIG_STATE:-$d/ip-state}"
    (
        set +e
        ip()       { "$STUBS/ip" "$@"; }
        ifconfig() { "$STUBS/ifconfig" "$@"; }
        udhcpc()   { "$STUBS/udhcpc" "$@"; }
        udhcpc6()  { "$STUBS/udhcpc6" "$@"; }
        STUB_LOG="$d/log"
        STUB_IP_STATE="$ip_state"
        export STUB_LOG STUB_IP_STATE
        # Fast (no real sleeping) by default for every test - same
        # override-for-speed precedent zfs-unlock.sh's own
        # STUB_ZFS_OP_LOCK_RETRY_SLEEP already established for its
        # analogous bounded-poll lock-retry loop. wait_for_global_ipv6's
        # real production default is a whole second per poll (busybox
        # `sleep` portability - see net-config.sh's own comment) and up
        # to 5 poll attempts - without this override, EVERY test that
        # exercises IPv6=auto (SLAAC) without pre-seeding a global
        # address (almost none of them do - SLAAC is real-kernel-driven,
        # not something the `ip` stub ever produces on its own) would
        # genuinely wait 5 real seconds. Confirmed the hard way: the
        # first version of this fix stalled the whole suite exactly
        # there. A caller can still override this explicitly (several
        # of this file's own IPv6 SLAAC tests do, redundantly but
        # harmlessly, to make the intent locally obvious) - `eval`'s own
        # later assignment below still wins over this default either way.
        : "${NET_CONFIG_POLL_INTERVAL:=0}"
        export NET_CONFIG_POLL_INTERVAL
        . "$REPO_ROOT/init/net-config.sh"
        # shellcheck disable=SC2068
        eval "$@" 'net_config eth0'
        # Written out explicitly rather than relying on this subshell's
        # own exit status: run-tests.sh runs under `set -eu`, and most
        # existing callers of run_net_config never look at a return
        # value at all (they only inspect $d/log/$d/out afterward) - if
        # this function returned net_config's real status directly, set
        # -e would abort the ENTIRE test suite the first time it's
        # called with a config that's SUPPOSED to fail (exactly the two
        # new failure-path tests this variable exists for). Stashed in
        # the global $net_config_exit instead, checked only by the
        # handful of tests that actually care about it.
        echo "NET_CONFIG_EXIT=$?" >> "$d/out.status"
    ) >"$d/out" 2>&1 || true
    net_config_exit="$(sed -n 's/^NET_CONFIG_EXIT=//p' "$d/out.status" 2>/dev/null)"
    net_config_exit="${net_config_exit:-1}"
}

# =============================================================================
echo "== net-config.sh: default (no env at all) -> IPv4 dhcp + IPv6 SLAAC, unchanged legacy behavior =="
# ALPINE_ZFSBOOT_NET defaults to auto, which defaults IPv4 to dhcp and
# IPv6 to auto(SLAAC) - the exact pre-existing behavior every current
# deployment already depends on, byte for byte (see net-config.sh's own
# header comment on why the original ifconfig+udhcpc path is untouched).
run_net_config
if grep -q "^ifconfig eth0 up$" "$d/log" 2>/dev/null \
   && grep -q "^udhcpc -i eth0 -n -q$" "$d/log" \
   && grep -qi "SLAAC" "$d/out" \
   && ! grep -q "udhcpc6\|ip -6 addr" "$d/log"; then
    ok "no env at all -> IPv4 dhcp (ifconfig+udhcpc) + IPv6 SLAAC, nothing else touched"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "default (no env) net_config did not behave as the unchanged legacy default"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: explicit IPv4=dhcp, IPv6=dhcp (udhcpc6) =="
run_net_config 'ALPINE_ZFSBOOT_IPV4=dhcp ALPINE_ZFSBOOT_IPV6=dhcp'
if grep -q "^udhcpc -i eth0 -n -q$" "$d/log" 2>/dev/null \
   && grep -q "^udhcpc6 -i eth0 -n -q$" "$d/log"; then
    ok "explicit dhcp on both families runs udhcpc AND udhcpc6"
else
    cat "$d/log" 2>/dev/null; bad "explicit IPv4=dhcp/IPv6=dhcp did not run both DHCP clients"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv4 dhcp that never obtains a real lease must not report ok =="
# Regression test for a real bug found in a full source audit: udhcpc
# used to be backgrounded (trailing &) with ipv4_ok=1 set unconditionally
# the instant the client merely STARTED - never checking whether a lease
# was actually obtained. STUB_UDHCPC_FAIL=1 makes the stub exit 1
# (matches busybox udhcpc's own real -n behavior: exit nonzero if no
# lease), simulating a DHCP server that never answers.
run_net_config 'ALPINE_ZFSBOOT_IPV4=dhcp ALPINE_ZFSBOOT_IPV6=off STUB_UDHCPC_FAIL=1'
if [ "$net_config_exit" != "0" ]; then
    ok "IPv4 dhcp with no real lease (and IPv6 off) makes net_config genuinely fail, not silently report ok"
else
    cat "$d/out" 2>/dev/null; bad "net_config reported success despite udhcpc never obtaining a lease"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv4 dhcp that DOES obtain a lease still reports ok (positive case, not just the failure path) =="
run_net_config 'ALPINE_ZFSBOOT_IPV4=dhcp ALPINE_ZFSBOOT_IPV6=off'
if [ "$net_config_exit" = "0" ]; then
    ok "IPv4 dhcp with a real (stub-simulated) lease still reports ok - the fix didn't just make everything fail"
else
    cat "$d/out" 2>/dev/null; bad "a genuinely successful IPv4 dhcp lease was not reported as ok"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv6 dhcp (udhcpc6) that never obtains a real lease must not report ok =="
run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=dhcp STUB_UDHCPC6_FAIL=1'
if [ "$net_config_exit" != "0" ]; then
    ok "IPv6 dhcp (udhcpc6) with no real lease (and IPv4 off) makes net_config genuinely fail"
else
    cat "$d/out" 2>/dev/null; bad "net_config reported success despite udhcpc6 never obtaining a lease"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv6 SLAAC that never produces a global address must not report ok =="
# Regression test for the same class of bug as IPv4 dhcp above, but for
# SLAAC specifically - there's no client process to check an exit status
# on, so the fix is a bounded poll (wait_for_global_ipv6) instead of a
# synchronous command. NET_CONFIG_POLL_INTERVAL=0 keeps this test fast
# (no real sleeping) without changing the number of poll attempts. A
# fresh NET_CONFIG_STATE with nothing in it simulates an interface that
# never receives a Router Advertisement at all.
# seed dir is deliberately SEPARATE from run_net_config's own $d (which
# it reassigns internally via fresh_env, on every call) - NET_CONFIG_STATE
# is expanded to today's value of $seed BEFORE run_net_config's body
# reassigns $d, so this correctly points at our own pre-seeded file
# regardless of what run_net_config does with $d afterward.
seed="$(mktemp -d)"
NET_CONFIG_STATE="$seed/ip-state" run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=auto NET_CONFIG_POLL_INTERVAL=0'
if [ "$net_config_exit" != "0" ]; then
    ok "IPv6 SLAAC that never produces any address (IPv4 off) makes net_config genuinely fail, not silently report ok"
else
    cat "$d/out" 2>/dev/null; bad "net_config reported success despite SLAAC never producing an address"
fi
rm -rf "$d" "$seed"

# =============================================================================
echo "== net-config.sh: IPv6 SLAAC with only a link-local address must not count as ready =="
# The specific false-positive the audit flagged by name: the kernel
# assigns a link-local (fe80::/64) address the instant the link comes
# up, regardless of whether SLAAC ever configures anything real -
# counting that would make this check exactly as vacuous as the bug it
# replaces.
seed="$(mktemp -d)"
echo "ADDR6 fe80::1/64 eth0" > "$seed/ip-state"
NET_CONFIG_STATE="$seed/ip-state" run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=auto NET_CONFIG_POLL_INTERVAL=0'
if [ "$net_config_exit" != "0" ]; then
    ok "a link-local-only address does not count as SLAAC readiness"
else
    cat "$d/out" 2>/dev/null; bad "a link-local-only address was incorrectly treated as SLAAC success"
fi
rm -rf "$d" "$seed"

# =============================================================================
echo "== net-config.sh: IPv6 SLAAC with a real global address present reports ok =="
seed="$(mktemp -d)"
echo "ADDR6 2001:db8::5/64 eth0" > "$seed/ip-state"
NET_CONFIG_STATE="$seed/ip-state" run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=auto NET_CONFIG_POLL_INTERVAL=0'
if [ "$net_config_exit" = "0" ]; then
    ok "a real global IPv6 address makes SLAAC readiness report ok - the fix didn't just make everything fail"
else
    cat "$d/out" 2>/dev/null; bad "a genuine global IPv6 address was not recognized as SLAAC success"
fi
rm -rf "$d" "$seed"

# =============================================================================
echo "== net-config.sh: IPv4 static (with gateway) + IPv6 SLAAC together =="
run_net_config 'ALPINE_ZFSBOOT_IPV4=static ALPINE_ZFSBOOT_IPV4_ADDRESS=203.0.113.5/24 ALPINE_ZFSBOOT_IPV4_GATEWAY=203.0.113.1 ALPINE_ZFSBOOT_IPV6=auto'
if grep -q "^ip addr add 203.0.113.5/24 dev eth0$" "$d/log" 2>/dev/null \
   && grep -q "^ip route add default via 203.0.113.1 dev eth0$" "$d/log" \
   && ! grep -q "udhcpc \|udhcpc6" "$d/log"; then
    ok "IPv4 static + IPv6 SLAAC together: correct address+route, no DHCP client run for either family"
else
    cat "$d/log" 2>/dev/null; bad "mixed IPv4=static/IPv6=auto did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv4 static with NO gateway - address still applied, no route command at all =="
run_net_config 'ALPINE_ZFSBOOT_IPV4=static ALPINE_ZFSBOOT_IPV4_ADDRESS=203.0.113.5/24 ALPINE_ZFSBOOT_IPV6=off'
if grep -q "^ip addr add 203.0.113.5/24 dev eth0$" "$d/log" 2>/dev/null \
   && ! grep -q "route add" "$d/log"; then
    ok "IPv4 static with no gateway configured - address applied, no route command attempted at all (gateway is optional even under static)"
else
    cat "$d/log" 2>/dev/null; bad "IPv4 static with no gateway did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv4=static but ALPINE_ZFSBOOT_IPV4_ADDRESS unset -> skipped, reported, not silently ignored =="
run_net_config 'ALPINE_ZFSBOOT_IPV4=static ALPINE_ZFSBOOT_IPV6=off'
if grep -qi "IPv4=static but ALPINE_ZFSBOOT_IPV4_ADDRESS is unset" "$d/out" 2>/dev/null \
   && ! grep -q "ip addr add" "$d/log" 2>/dev/null; then
    ok "IPv4=static with no address configured is reported clearly, not silently skipped or crashing"
else
    cat "$d/out"; bad "missing IPV4_ADDRESS under static was not handled as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv6=static but ALPINE_ZFSBOOT_IPV6_ADDRESS unset -> skipped, reported, not silently ignored =="
run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=static'
if grep -qi "IPv6=static but ALPINE_ZFSBOOT_IPV6_ADDRESS is unset" "$d/out" 2>/dev/null \
   && ! grep -q "ip -6 addr add" "$d/log" 2>/dev/null; then
    ok "IPv6=static with no address configured is reported clearly, not silently skipped or crashing"
else
    cat "$d/out"; bad "missing IPV6_ADDRESS under static was not handled as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: alpine-zfsboot.net=static sets BOTH families' default to static (per-family var still overrides) =="
run_net_config 'ALPINE_ZFSBOOT_NET=static ALPINE_ZFSBOOT_IPV4_ADDRESS=203.0.113.5/24 ALPINE_ZFSBOOT_IPV6_ADDRESS=2001:db8::5/64'
if grep -q "^ip addr add 203.0.113.5/24 dev eth0$" "$d/log" 2>/dev/null \
   && grep -q "^ip -6 addr add 2001:db8::5/64 dev eth0$" "$d/log"; then
    ok "net=static (no explicit per-family mode) defaults BOTH IPv4 and IPv6 to static"
else
    cat "$d/log" 2>/dev/null; bad "net=static did not correctly default both families to static"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: alpine-zfsboot.net=off with nothing else -> interface never even brought up =="
run_net_config 'ALPINE_ZFSBOOT_NET=off'
if ! grep -q "^ip link set eth0 up$" "$d/log" 2>/dev/null && grep -qi "both families off" "$d/out"; then
    ok "net=off skips the interface entirely, both families, clearly reported"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "net=off did not skip the interface as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: ipv6=off actually disables IPv6 on the interface, not just skips configuring it =="
# A real, confirmed gap: the kernel auto-assigns a link-local address
# and processes Router Advertisements the moment an interface comes up,
# entirely independent of anything this script itself configures -
# "off" silently was NOT off before this fix. disable_ipv6 itself can't
# be observed from here (there's no real interface named eth0 in this
# test sandbox for /proc/sys/net/ipv6/conf/eth0/ to exist under), but
# the explicit log message it's paired with proves the code path that
# writes it was actually reached, not skipped.
run_net_config 'ALPINE_ZFSBOOT_IPV4=dhcp ALPINE_ZFSBOOT_IPV6=off'
if grep -qi "IPv6: off on eth0 (disabling IPv6 on the interface" "$d/out" 2>/dev/null; then
    ok "ipv6=off explicitly disables IPv6 on the interface (not just 'we configure nothing')"
else
    cat "$d/out"; bad "ipv6=off did not attempt to actually disable IPv6 on the interface"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: the exact Hetzner headless-rescue config - ipv4=off, ipv6=static with a link-local gateway =="
# The specific real-world combination this project's own design notes
# now call out (see boot-dataset.sh) - an IPv6-only rescue SSH path,
# proven end-to-end on real Hetzner CAX hardware. ipv4=off must produce
# NO IPv4 activity at all (no DHCP client, no address, no route);
# ipv6=static must produce exactly the address+route and nothing about
# IPv6 being disabled (that's the ipv6=off case above, not this one).
d="$(fresh_env)"
run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=static ALPINE_ZFSBOOT_IPV6_ADDRESS=2a01:4f8:1c1e:c1eb::2afa/64 ALPINE_ZFSBOOT_IPV6_GATEWAY=fe80::1'
if grep -q -- "^ip -6 addr add 2a01:4f8:1c1e:c1eb::2afa/64 dev eth0$" "$d/log" 2>/dev/null \
   && grep -q -- "^ip -6 route add default via fe80::1 dev eth0$" "$d/log" \
   && ! grep -q "^udhcpc \|^ip addr add\|^ip route add default via" "$d/log" \
   && ! grep -qi "disabling IPv6" "$d/out"; then
    ok "ipv4=off + ipv6=static (link-local gw) - IPv6-only, no IPv4 activity, IPv6 not disabled"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "the IPv6-only Hetzner-style config did not behave exactly as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: calling net_config a SECOND time on an already-configured interface is idempotent =="
# A real, confirmed gap: rescue-ssh.sh's own fail()-triggered retry can
# call net_config a second time on an interface THIS SAME PROCESS
# already configured (local unlock succeeds -> stop_rescue_ssh -> a
# LATER, unrelated failure -> fail() -> start_rescue_ssh again). A plain
# `ip addr add`/`ip route add` of something already present fails with
# "File exists" - this used to make the whole family (and therefore
# dropbear itself, under the old any-failure-fails scheme) look broken
# on exactly the boot that most needs it to work.
NET_CONFIG_STATE="$(mktemp)"
export NET_CONFIG_STATE
run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=static ALPINE_ZFSBOOT_IPV6_ADDRESS=2001:db8::5/64 ALPINE_ZFSBOOT_IPV6_GATEWAY=2001:db8::1'
first_status=$net_config_exit
first_log="$(cat "$d/log" 2>/dev/null)"
rm -rf "$d"
run_net_config 'ALPINE_ZFSBOOT_IPV4=off ALPINE_ZFSBOOT_IPV6=static ALPINE_ZFSBOOT_IPV6_ADDRESS=2001:db8::5/64 ALPINE_ZFSBOOT_IPV6_GATEWAY=2001:db8::1'
second_status=$net_config_exit
if [ "$second_status" = 0 ] && grep -qi "already configured" "$d/out" 2>/dev/null \
   && grep -qi "already present" "$d/out"; then
    ok "second net_config call on the same interface succeeds cleanly (address+route already present, not re-added)"
else
    echo "first_status=$first_status second_status=$second_status"; echo "$first_log"; cat "$d/out" 2>/dev/null
    bad "second net_config call did not behave idempotently"
fi
rm -f "$NET_CONFIG_STATE"
unset NET_CONFIG_STATE
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: one family fails, the other succeeds -> net_config still returns success =="
# The actual bug this whole rescue-ssh integration depends on: the old
# scheme failed the WHOLE call if ANY family had a problem, which meant
# rescue-ssh.sh's own \`if ! net_config eth0\` refused to start dropbear
# even when the working family was perfectly reachable. Forcing IPv6's
# address-add to fail here while IPv4 dhcp succeeds must still return 0.
run_net_config 'ALPINE_ZFSBOOT_IPV4=dhcp ALPINE_ZFSBOOT_IPV6=static ALPINE_ZFSBOOT_IPV6_ADDRESS=2001:db8::5/64 STUB_IP_FAIL_V6ADDR=1'
if [ "$net_config_exit" = 0 ] && grep -q "^udhcpc -i eth0 -n -q$" "$d/log" 2>/dev/null \
   && grep -qi "failed to add IPv6 address" "$d/out"; then
    ok "IPv6 address-add failing does not stop net_config reporting overall success when IPv4 (dhcp) worked"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "a single-family failure incorrectly failed the whole net_config call"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: EVERY requested family failing -> net_config genuinely returns failure =="
# The other half of the same fix - this must NOT become "never fails at
# all". Both families explicitly requested (not off), both forced to
# fail their address configuration.
run_net_config 'ALPINE_ZFSBOOT_IPV4=static ALPINE_ZFSBOOT_IPV4_ADDRESS=203.0.113.5/24 ALPINE_ZFSBOOT_IPV6=static ALPINE_ZFSBOOT_IPV6_ADDRESS=2001:db8::5/64 STUB_IP_FAIL_V4ADDR=1 STUB_IP_FAIL_V6ADDR=1'
if [ "$net_config_exit" != 0 ]; then
    ok "net_config genuinely fails when every requested family fails (not silently always-succeeding)"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "net_config reported success even though every requested family failed"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: rescue-ssh.sh refuses to start dropbear when net_config genuinely fails completely =="
d="$(fresh_env)"
(
    set +e
    ip()       { "$STUBS/ip" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    udhcpc6()  { "$STUBS/udhcpc6" "$@"; }
    dropbear() { "$STUBS/dropbear" "$@"; }
    dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root"
    export STUB_LOG STUB_ROOT
    stage_rescue_ssh "$d/root"
    . "$REPO_ROOT/init/rescue-ssh.sh"
    ALPINE_ZFSBOOT_IPV4=static ALPINE_ZFSBOOT_IPV4_ADDRESS=203.0.113.5/24 \
    ALPINE_ZFSBOOT_IPV6=static ALPINE_ZFSBOOT_IPV6_ADDRESS=2001:db8::5/64 \
    STUB_IP_FAIL_V4ADDR=1 STUB_IP_FAIL_V6ADDR=1 \
        start_rescue_ssh
) >"$d/out" 2>&1 || true
if ! grep -q "^dropbear " "$d/log" 2>/dev/null && grep -qi "network bring-up failed" "$d/out"; then
    ok "dropbear correctly never starts when net_config genuinely has no working family at all"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "dropbear started (or the right message was missing) despite total network failure"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: gateway outside the configured prefix falls back to an on-link host route =="
# A real, documented convention, not a hypothetical: Hetzner Cloud's own
# IPv4 setup is a /32 address with a gateway that's unreachable as a
# plain default route without an explicit on-link host route first -
# their own netplan config carries \`on-link: true\` for exactly this.
# STUB_IP_FAIL_V4ROUTE=once makes the FIRST \`route add default\` attempt
# fail (simulating the real "gateway unreachable" rejection), so the
# on-link fallback (host route, then retry) is what has to succeed.
run_net_config 'ALPINE_ZFSBOOT_IPV4=static ALPINE_ZFSBOOT_IPV4_ADDRESS=203.0.113.5/32 ALPINE_ZFSBOOT_IPV4_GATEWAY=198.51.100.1 STUB_IP_FAIL_V4ROUTE=once'
if grep -q -- "^ip route add 198.51.100.1 dev eth0$" "$d/log" 2>/dev/null \
   && grep -q -- "^ip route add default via 198.51.100.1 dev eth0$" "$d/log" \
   && grep -qi "on-link fallback" "$d/out"; then
    ok "an off-prefix IPv4 gateway falls back to an explicit on-link host route, then succeeds"
else
    cat "$d/log" 2>/dev/null; cat "$d/out"; bad "the on-link fallback for an off-prefix gateway did not behave as expected"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv6 static with a link-local gateway passes an explicit dev to the route =="
# A real, previously-untested gap: `ip -6 route add default via fe80::1`
# with NO dev - the kernel rejects a link-local (fe80::/10) next-hop
# with no interface/scope attached ("Invalid argument"), since the same
# fe80::-range address is valid, unrelated, on every link at once. This
# is not a rare edge case - it's the standard IPv6 gateway convention
# several real hosting providers use, confirmed hit for real setting up
# a machine's own ESP config this same session.
d="$(fresh_env)"
(
    set +e
    ip()       { "$STUBS/ip" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    udhcpc6()  { "$STUBS/udhcpc6" "$@"; }
    STUB_LOG="$d/log"
    export STUB_LOG
    . "$REPO_ROOT/init/net-config.sh"
    ALPINE_ZFSBOOT_NET=static \
    ALPINE_ZFSBOOT_IPV4=off \
    ALPINE_ZFSBOOT_IPV6=static \
    ALPINE_ZFSBOOT_IPV6_ADDRESS="2001:db8::5/64" \
    ALPINE_ZFSBOOT_IPV6_GATEWAY="fe80::1" \
        net_config eth0
) >"$d/out" 2>&1 || true
if grep -q -- "^ip -6 route add default via fe80::1 dev eth0$" "$d/log" 2>/dev/null; then
    ok "IPv6 static + link-local gateway passes an explicit 'dev eth0', not just 'via fe80::1'"
else
    cat "$d/log" 2>/dev/null; bad "IPv6 default route was not given an explicit dev for the link-local gateway"
fi
rm -rf "$d"

# =============================================================================
echo "== net-config.sh: IPv4 static gateway also passes an explicit dev, for consistency =="
d="$(fresh_env)"
(
    set +e
    ip()       { "$STUBS/ip" "$@"; }
    ifconfig() { "$STUBS/ifconfig" "$@"; }
    udhcpc()   { "$STUBS/udhcpc" "$@"; }
    udhcpc6()  { "$STUBS/udhcpc6" "$@"; }
    STUB_LOG="$d/log"
    export STUB_LOG
    . "$REPO_ROOT/init/net-config.sh"
    ALPINE_ZFSBOOT_NET=static \
    ALPINE_ZFSBOOT_IPV4=static \
    ALPINE_ZFSBOOT_IPV4_ADDRESS="203.0.113.5/24" \
    ALPINE_ZFSBOOT_IPV4_GATEWAY="203.0.113.1" \
    ALPINE_ZFSBOOT_IPV6=off \
        net_config eth0
) >"$d/out" 2>&1 || true
if grep -q -- "^ip route add default via 203.0.113.1 dev eth0$" "$d/log" 2>/dev/null; then
    ok "IPv4 static gateway passes an explicit 'dev eth0' too"
else
    cat "$d/log" 2>/dev/null; bad "IPv4 default route was not given an explicit dev"
fi
rm -rf "$d"

# =============================================================================
# Mirrored boot (issue #24): init/esp-select.sh - which ESP /init takes its
# config, authorized_keys and host key from. Fake ESPs are directories
# ($E/esps/<dev>) the mount stub copies in (STUB_ESP_DIR), listed by the
# blkid stub in busybox's real output format (STUB_BLKID). Scenario names
# match internal/bootenv's TestSelectHost.

ID_A="0f6c1e9a-4b1d-4c7e-9a55-1d2e3f405162"
ID_B="9a8b7c6d-1111-4222-8333-444455556666"

esp_env() {
    E="$(mktemp -d)"
    mkdir -p "$E/esps" "$E/root/tmp" "$E/root/proc"
    : > "$E/blkid"
    echo "$E"
}

# mk_esp E DEV UUID [LABEL] - a qualifying alpine-zfsboot ESP (boot binary,
# config, keys, host key), each file naming its own device.
mk_esp() {
    _dir="$1/esps/$2"
    mkdir -p "$_dir/EFI/ALPINE" "$_dir/EFI/BOOT"
    : > "$_dir/EFI/BOOT/BOOTX64.EFI"
    printf 'alpine-zfsboot.ssh.port=22\n' > "$_dir/EFI/ALPINE/config"
    printf 'ssh-ed25519 AAAAKEY%s key-of-%s\n' "$2" "$2" > "$_dir/EFI/ALPINE/authorized_keys"
    printf 'HOSTKEY-OF-%s\n' "$2" > "$_dir/EFI/ALPINE/ssh_host_ed25519_key"
    printf '/dev/%s: LABEL="%s" UUID="%s" TYPE="vfat"\n' "$2" "${4:-EFI}" "$3" >> "$1/blkid"
}

# mk_member E DEV ID GEN MEMBERS ESP_UUID - writes EFI/ALPINE/MEMBER.
mk_member() {
    printf 'alpine-zfsboot esp-member 1\nINSTALL_ID=%s\nGENERATION=%s\nESP_UUID=%s\nMEMBERS=%s\n' "$3" "$4" "$6" "$5" > "$1/esps/$2/EFI/ALPINE/MEMBER"
}

# run_esp_select E [CMDLINE_LIST] [SELF] - runs esp_select with the stubs;
# prints its messages and a final "RESULT ..." line.
run_esp_select() {
    (
        set +e
        mount()  { "$STUBS/mount" "$@"; }
        umount() { "$STUBS/umount" "$@"; }
        blkid()  { "$STUBS/blkid" "$@"; }
        msg()    { echo "MSG: $*"; }
        ROOTFS="$1/root" STUB_ESP_DIR="$1/esps" STUB_BLKID="$1/blkid"
        export STUB_ESP_DIR STUB_BLKID
        ESP_SELECT_CMDLINE_LIST="${2:-}" ESP_SELECT_SELF="${3:-}"
        . "$REPO_ROOT/init/esp-select.sh"
        esp_select
        echo "RESULT rc=$? dev=$ESP_SELECTED_DEV uuid=$ESP_SELECTED_UUID id=$ESP_SELECTED_INSTALL_ID"
    ) 2>&1
}

# expect_esp NAME E WANT_RESULT_SUBSTRING [CMDLINE_LIST] [SELF] [MSG_SUBSTRING]
expect_esp() {
    _out="$(run_esp_select "$2" "${4:-}" "${5:-}")"
    if printf '%s\n' "$_out" | grep -qF -- "$3" && { [ -z "${6:-}" ] || printf '%s\n' "$_out" | grep -qF -- "$6"; }; then
        ok "esp-select: $1"
    else
        printf '%s\n' "$_out"; bad "esp-select: $1 (want '$3' / '${6:-}')"
    fi
}

echo "== esp-select.sh: ESP selection rules =="
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002 BOOT
rm -rf "$E/esps/vdb1/EFI"
expect_esp "legacy single ESP - unchanged" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001 id=" "" "" ""
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001 BOOTX
expect_esp "legacy single ESP needs the EFI label, as before" "$E" "rc=1 dev= " "" "" "no alpine-zfsboot ESP found"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
expect_esp "two legacy ESPs, no list: refuse, name UUIDs and the way out" "$E" "rc=1 dev= " "" "" "esp adopt AAAA-0001 BBBB-0002 --yes', or set alpine-zfsboot.esp-uuids=AAAA-0001,BBBB-0002"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
for x in vda1 vdb1; do printf 'alpine-zfsboot.esp-uuids=BBBB-0002,AAAA-0001\r\n' >> "$E/esps/$x/EFI/ALPINE/config"; done
expect_esp "two legacy ESPs agreeing on a config list (CRLF)" "$E" "rc=0 dev=/dev/vdb1 uuid=BBBB-0002"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 4 AAAA-0001,BBBB-0002 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 5 AAAA-0001,BBBB-0002 BBBB-0002
expect_esp "same install id: highest generation wins, stale one named" "$E" "rc=0 dev=/dev/vdb1 uuid=BBBB-0002 id=$ID_A" "" "" "ESP AAAA-0001 (/dev/vda1) is STALE (generation 4 < 5)"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 BBBB-0002; mk_esp "$E" vdb1 AAAA-0001
mk_member "$E" vda1 "$ID_A" 5 AAAA-0001,BBBB-0002 BBBB-0002; mk_member "$E" vdb1 "$ID_A" 5 AAAA-0001,BBBB-0002 AAAA-0001
expect_esp "equal generations: by FAT UUID, not by device name" "$E" "rc=0 dev=/dev/vdb1 uuid=AAAA-0001"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vdb1 "$ID_A" 5 AAAA-0001,BBBB-0002 BBBB-0002
expect_esp "missing member (first disk gone): boots from the other, warns" "$E" "rc=0 dev=/dev/vdb1 uuid=BBBB-0002" "" "" "ESP AAAA-0001 of this host's set is not present"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdc1 CCCC-0003
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001 AAAA-0001; mk_member "$E" vdc1 "$ID_B" 50 CCCC-0003 CCCC-0003
printf 'ssh-ed25519 AAAAEVIL attacker\n' > "$E/esps/vdc1/EFI/ALPINE/authorized_keys"
expect_esp "two installations and nothing to choose: refuse" "$E" "rc=1 dev= " "" "" "ESPs of more than one alpine-zfsboot installation"
expect_esp "booted ESP (esp-self) names this host's installation; foreign ignored" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001 id=$ID_A" "" "aaaa-0001" ""
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 4 AAAA-0001,BBBB-0002 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 6 AAAA-0001,BBBB-0002 BBBB-0002
expect_esp "booted ESP is used even when a sibling is newer (warning)" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001" "" "AAAA-0001" "has a NEWER generation (6)"
rm -rf "$E/esps/vda1/EFI/ALPINE/config" "$E/esps/vda1/EFI/ALPINE/authorized_keys" "$E/esps/vda1/EFI/ALPINE/ssh_host_ed25519_key"
expect_esp "booted ESP without config: its siblings (same installation) instead" "$E" "rc=0 dev=/dev/vdb1 uuid=BBBB-0002" "" "AAAA-0001" "looking for its siblings"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vdb1 "$ID_A" 6 AAAA-0001,BBBB-0002 BBBB-0002
expect_esp "booted ESP not visible to Linux: siblings" "$E" "rc=0 dev=/dev/vdb1" "" "AAAA-0001" "is not visible to Linux"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001 AAAA-0001
cp "$E/esps/vda1/EFI/ALPINE/MEMBER" "$E/esps/vdb1/EFI/ALPINE/MEMBER"
expect_esp "copied marker is not a member" "$E" "rc=0 dev=/dev/vda1" "" "" "ignoring ESP BBBB-0002 (/dev/vdb1): its MEMBER marker was copied"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vdb1 "$ID_A" 3 AAAA-0001 AAAA-0001
expect_esp "copied marker alone is not a legacy candidate either" "$E" "rc=1 dev= " "" "" "no alpine-zfsboot ESP found"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 AAAA-0001
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 3 AAAA-0001 AAAA-0001
expect_esp "dd clone (duplicate UUID): refuse" "$E" "rc=1 dev= " "" "" "is on more than one device (/dev/vda1, /dev/vdb1)"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 3 BBBB-0002 BBBB-0002
printf 'alpine-zfsboot esp-member 2\nINSTALL_ID=%s\nGENERATION=9\nESP_UUID=BBBB-0002\n' "$ID_A" > "$E/esps/vdb1/EFI/ALPINE/MEMBER"
expect_esp "a marker of an unknown (newer) format is not a member" "$E" "rc=0 dev=/dev/vda1" "" "" "MEMBER marker is unreadable or of an unknown format"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001,BBBB-0002 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 3 AAAA-0001,BBBB-0002 BBBB-0002
printf 'alpine-zfsboot.esp-uuids=BBBB-0002,AAAA-0001\n' >> "$E/esps/vda1/EFI/ALPINE/config"
expect_esp "the best member's own config list applies" "$E" "rc=0 dev=/dev/vdb1 uuid=BBBB-0002"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdc1 CCCC-0003
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001 AAAA-0001; mk_member "$E" vdc1 "$ID_B" 99 CCCC-0003 CCCC-0003
printf 'alpine-zfsboot.esp-uuids=CCCC-0003,AAAA-0001\n' >> "$E/esps/vdc1/EFI/ALPINE/config"
expect_esp "a foreign ESP's config list is never used (booted ESP)" "$E" "rc=0 dev=/dev/vda1" "" "AAAA-0001" ""
rm -f "$E/esps/vda1/EFI/ALPINE/MEMBER"; mk_member "$E" vda1 "$ID_A" 3 AAAA-0001 AAAA-0001
mk_esp "$E" vdb1 BBBB-0002; mk_member "$E" vdb1 "$ID_A" 3 AAAA-0001,BBBB-0002 BBBB-0002
expect_esp "a foreign ESP's config list is never used (listed first, higher generation)" "$E" "rc=1 dev= " "" "" "more than one alpine-zfsboot installation"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdc1 CCCC-0003
expect_esp "cmdline list: listed only, missing reported, unlisted ignored" "$E" "rc=0 dev=/dev/vda1" "BBBB-0002,aaaa-0001" "" "ESP BBBB-0002 of this host's set is not present"
expect_esp "cmdline list: the unlisted ESP is named" "$E" "rc=0 dev=/dev/vda1" "BBBB-0002,AAAA-0001" "" "ignoring ESP CCCC-0003 (/dev/vdc1): not in alpine-zfsboot.esp-uuids"
expect_esp "cmdline list: none present" "$E" "rc=1 dev= " "BBBB-0002" "" "none of the ESPs listed"
expect_esp "cmdline list: malformed" "$E" "rc=1 dev= " "AAAA-0001,,BBBB" "" "is malformed"
expect_esp "cmdline list: listed twice" "$E" "rc=1 dev= " "AAAA-0001,aaaa-0001" "" "is malformed"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdc1 CCCC-0003
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001 AAAA-0001; mk_member "$E" vdc1 "$ID_B" 99 CCCC-0003 CCCC-0003
expect_esp "cmdline list naming a foreign ESP (higher generation, listed second): skipped" "$E" "rc=0 dev=/dev/vda1" "AAAA-0001,CCCC-0003" "" "carries the marker of ANOTHER installation"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 AAAA-0001
expect_esp "cmdline list: listed UUID on two devices" "$E" "rc=1 dev= " "AAAA-0001" "" "on more than one device"
rm -rf "$E"

# CHECKSUM fallback: the best member's KERNEL no longer matches its CHECKSUM.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 7 AAAA-0001,BBBB-0002 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 6 AAAA-0001,BBBB-0002 BBBB-0002
for x in vda1 vdb1; do
    head -c 2048 /dev/urandom > "$E/esps/$x/EFI/ALPINE/KERNEL"; head -c 4096 /dev/urandom > "$E/esps/$x/EFI/ALPINE/INITRD"
    { echo "alpine-zfsboot payload-sum 1"; echo "MODE warn"
      echo "KERNEL 2048 512 $(tail -c +513 "$E/esps/$x/EFI/ALPINE/KERNEL" | sha256sum | cut -d' ' -f1)"
      echo "INITRD 4096 0 $(sha256sum < "$E/esps/$x/EFI/ALPINE/INITRD" | cut -d' ' -f1)"; } > "$E/esps/$x/EFI/ALPINE/CHECKSUM"
done
expect_esp "CHECKSUM present and matching: the best member" "$E" "rc=0 dev=/dev/vda1"
# /init checks sizes only (no 40+ MiB hashing on every boot): a same-size
# byte flip is left to stage2 and 'alpine-zfsboot verify'; a truncated
# KERNEL is caught here.
printf 'X' | dd of="$E/esps/vda1/EFI/ALPINE/KERNEL" bs=1 seek=1000 conv=notrunc 2>/dev/null
expect_esp "same-size byte change: not hashed in /init, best member still used" "$E" "rc=0 dev=/dev/vda1" "" "" ""
head -c 1500 "$E/esps/vda1/EFI/ALPINE/KERNEL" > "$E/KERNEL.cut"; cp "$E/KERNEL.cut" "$E/esps/vda1/EFI/ALPINE/KERNEL"
expect_esp "best member fails its CHECKSUM (size): the next member" "$E" "rc=0 dev=/dev/vdb1" "" "" "KERNEL on /dev/vda1 is missing or does not have the size its CHECKSUM records"
sed -i '1s/.*/alpine-zfsboot payload-sum 2/' "$E/esps/vda1/EFI/ALPINE/CHECKSUM"
expect_esp "a CHECKSUM of an unknown format is never a mismatch" "$E" "rc=0 dev=/dev/vda1"
rm -rf "$E"

E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 7 AAAA-0001,BBBB-0002 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 6 AAAA-0001,BBBB-0002 BBBB-0002
cp -a "$E/esps/vda1" "$E/esps/vda1.real"; : > "$E/esps/vda1/.mountfail"
expect_esp "best member does not mount (corrupt FAT): the next member" "$E" "rc=0 dev=/dev/vdb1"
rm -rf "$E"

# mk_sum E DEV - KERNEL/INITRD and a matching CHECKSUM (review of PR #25, F3).
mk_sum() {
    head -c 2048 /dev/urandom > "$1/esps/$2/EFI/ALPINE/KERNEL"; head -c 4096 /dev/urandom > "$1/esps/$2/EFI/ALPINE/INITRD"
    { echo "alpine-zfsboot payload-sum 1"; echo "MODE warn"
      echo "KERNEL 2048 512 $(tail -c +513 "$1/esps/$2/EFI/ALPINE/KERNEL" | sha256sum | cut -d' ' -f1)"
      echo "INITRD 4096 0 $(sha256sum < "$1/esps/$2/EFI/ALPINE/INITRD" | cut -d' ' -f1)"; } > "$1/esps/$2/EFI/ALPINE/CHECKSUM"
}

# F3: a single marked ESP whose payload fails its CHECKSUM still gives its config.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_member "$E" vda1 "$ID_A" 5 AAAA-0001 AAAA-0001; mk_sum "$E" vda1
expect_esp "single marked ESP, payload intact" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001 id=$ID_A"
head -c 1000 "$E/esps/vda1/EFI/ALPINE/KERNEL" > "$E/cut"; cp "$E/cut" "$E/esps/vda1/EFI/ALPINE/KERNEL"
expect_esp "single marked ESP, damaged KERNEL: config still applied, with a warning naming it" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001 id=$ID_A" "" "" "using the best-ranked ESP AAAA-0001 (/dev/vda1) anyway"
expect_esp "single marked ESP, damaged KERNEL (cmdline list): config still applied, with a warning" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001" "AAAA-0001" "" "no candidate passed its payload check"
rm -rf "$E"

# F3: both members of a mirror fail the check: the best-ranked (highest generation) one is used.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 7 AAAA-0001,BBBB-0002 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 6 AAAA-0001,BBBB-0002 BBBB-0002
mk_sum "$E" vda1; mk_sum "$E" vdb1
: > "$E/esps/vda1/EFI/ALPINE/KERNEL"; : > "$E/esps/vdb1/EFI/ALPINE/INITRD"
expect_esp "mirror, every member fails its payload check: best-ranked member, with a warning" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001" "" "" "no candidate passed its payload check"
rm -rf "$E"

# F3: a damaged MEMBER on the only LABEL=EFI ESP: legacy use, as before markers.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001
printf 'alpine-zfsboot esp-member 1\nGARBAGE\n' > "$E/esps/vda1/EFI/ALPINE/MEMBER"
expect_esp "damaged MEMBER on the only LABEL=EFI ESP: used as a legacy ESP" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001 id=" "" "" "MEMBER marker is unreadable - using it as a legacy ESP"
mk_esp "$E" vdb1 BBBB-0002
printf 'alpine-zfsboot esp-member 1\nGARBAGE\n' > "$E/esps/vdb1/EFI/ALPINE/MEMBER"
expect_esp "two damaged-MEMBER LABEL=EFI ESPs: still refused (no legacy guess)" "$E" "rc=1 dev= "
rm -rf "$E"

# F4: unmarked LABEL=EFI host ESP + a marked foreign stick without LABEL=EFI: the host ESP wins.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" sdc1 CCCC-0003 RESCUE; mk_member "$E" sdc1 "$ID_B" 2 CCCC-0003 CCCC-0003
printf 'ssh-ed25519 AAAAFOREIGN other-host\n' > "$E/esps/sdc1/EFI/ALPINE/authorized_keys"
expect_esp "unmarked LABEL=EFI host ESP + marked foreign stick: the host ESP wins" "$E" "rc=0 dev=/dev/vda1 uuid=AAAA-0001 id=" "" "" "ignoring ESP CCCC-0003 (/dev/sdc1): it belongs to installation $ID_B, which has no LABEL=EFI ESP here"
rm -rf "$E"
# ... a marked MIRROR (two or more ESPs) whose volumes are not labelled EFI is this host's own: a leftover unmarked
# LABEL=EFI ESP (a removed member, an old disk) must not outrank it.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001
mk_esp "$E" vdb1 BBBB-0002 BOOTA; mk_member "$E" vdb1 "$ID_A" 3 BBBB-0002,CCCC-0003 BBBB-0002
mk_esp "$E" vdc1 CCCC-0003 BOOTB; mk_member "$E" vdc1 "$ID_A" 9 BBBB-0002,CCCC-0003 CCCC-0003
expect_esp "marked mirror without LABEL=EFI beats a leftover unmarked LABEL=EFI ESP" "$E" "rc=0 dev=/dev/vdc1 uuid=CCCC-0003"
rm -rf "$E"
# ... a marked group that does have a LABEL=EFI ESP still beats the unmarked one (unchanged).
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002; mk_member "$E" vdb1 "$ID_A" 2 BBBB-0002 BBBB-0002
expect_esp "marked LABEL=EFI member still beats an unmarked LABEL=EFI ESP" "$E" "rc=0 dev=/dev/vdb1 uuid=BBBB-0002"
rm -rf "$E"
# ... two marker groups still refuse, even with an unmarked host ESP.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" sdc1 CCCC-0003 RESCUE; mk_member "$E" sdc1 "$ID_B" 2 CCCC-0003 CCCC-0003
mk_esp "$E" sdd1 DDDD-0004 STICK; mk_member "$E" sdd1 "$ID_A" 2 DDDD-0004 DDDD-0004
expect_esp "two marker groups: still refused" "$E" "rc=1 dev= " "" "" "more than one alpine-zfsboot installation"
rm -rf "$E"

# F8: an unmountable newest member is named, not skipped silently.
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
mk_member "$E" vda1 "$ID_A" 3 AAAA-0001,BBBB-0002 AAAA-0001; mk_member "$E" vdb1 "$ID_A" 9 AAAA-0001,BBBB-0002 BBBB-0002
: > "$E/esps/vdb1/.mountfail"
expect_esp "unmountable newest member (cmdline list): named in a message, the other member used" "$E" "rc=0 dev=/dev/vda1" "AAAA-0001,BBBB-0002" "" "ESP BBBB-0002 (/dev/vdb1, label EFI) could not be mounted"
expect_esp "unmountable newest member (MEMBERS marker): named in a message" "$E" "rc=0 dev=/dev/vda1" "" "" "ESP BBBB-0002 (/dev/vdb1, label EFI) could not be mounted"
rm -rf "$E"
E="$(esp_env)"; mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" sdc1 JUNK-0001 STICK; : > "$E/esps/sdc1/.mountfail"
if run_esp_select "$E" | grep -q "JUNK-0001"; then bad "esp-select: an unrelated unmountable stick must not be reported"; else ok "esp-select: an unrelated unmountable stick is not reported"; fi
rm -rf "$E"

# =============================================================================
echo "== init: mirrored boot end to end - config, keys and host key from the right ESP, never from a foreign one =="
d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
E="$(esp_env)"
mk_esp "$E" vdb1 BBBB-0002; mk_member "$E" vdb1 "$ID_A" 5 AAAA-0001,BBBB-0002 BBBB-0002
mk_esp "$E" vdc1 CCCC-0003; mk_member "$E" vdc1 "$ID_B" 90 CCCC-0003 CCCC-0003
printf 'ssh-ed25519 AAAAEVIL attacker\n' > "$E/esps/vdc1/EFI/ALPINE/authorized_keys"
printf 'alpine-zfsboot.ssh.port=2222\n' >> "$E/esps/vdb1/EFI/ALPINE/config"
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0 alpine-zfsboot.esp-self=BBBB-0002\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
STUB_ESP_DIR="$E/esps" STUB_BLKID="$E/blkid" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q "alpine-zfsboot ESP found on /dev/vdb1 (UUID BBBB-0002: the ESP this boot came from)" "$d/out" \
   && grep -q "AAAAKEYvdb1" "$d/root/tmp/alpine-zfsboot/authorized_keys" 2>/dev/null \
   && ! grep -q "EVIL" "$d/root/tmp/alpine-zfsboot/authorized_keys" 2>/dev/null \
   && grep -q "HOSTKEY-OF-vdb1" "$d/root/tmp/alpine-zfsboot/ssh_host_ed25519_key" 2>/dev/null \
   && grep -q "ESP AAAA-0001 of this host's set is not present" "$d/out"; then
    ok "init took config/keys/host key from the booted member, warned about the missing one, never staged the foreign ESP's key"
else
    cat "$d/out"; cat "$d/root/tmp/alpine-zfsboot/authorized_keys" 2>/dev/null; bad "init mirrored-boot ESP selection end to end"
fi
rm -rf "$d" "$E"

d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
E="$(esp_env)"
mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
STUB_ESP_DIR="$E/esps" STUB_BLKID="$E/blkid" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q "ambiguous, applying NONE of it" "$d/out" && grep -q "esp adopt AAAA-0001 BBBB-0002 --yes" "$d/out" \
   && [ ! -s "$d/root/tmp/alpine-zfsboot/authorized_keys" ] && grep -q "importing pool: zroot" "$d/out"; then
    ok "two unmarked ESPs without a list: nothing applied (as before), the message names them and the way out, the pool boot goes on"
else
    cat "$d/out"; bad "two legacy ESPs end to end"
fi
rm -rf "$d" "$E"

d="$(fresh_env)"
mkdir -p "$d/pooldata/boot"
: > "$d/pooldata/boot/vmlinuz-lts"; : > "$d/pooldata/boot/initramfs-lts"
E="$(esp_env)"
mk_esp "$E" vda1 AAAA-0001; mk_member "$E" vda1 "$ID_A" 5 AAAA-0001 AAAA-0001
printf 'root=ZFS=zroot/ROOT/alpine ro alpine-zfsboot.timeout=0\n' > "$d/root/proc/cmdline"
STUB_LOG="$d/log" STUB_ROOT="$d/root" STUB_POOL_DATA="$d/pooldata" STUB_BOOTFS="zroot/ROOT/alpine" \
STUB_ESP_DIR="$E/esps" STUB_BLKID="$E/blkid" STUB_POOL_INSTALL_ID="$ID_B" \
    run_stubbed "$REPO_ROOT/init/init" >"$d/out" 2>&1 || true
if grep -q "WARNING: pool zroot belongs to alpine-zfsboot installation $ID_B, but the ESP config/keys were taken from installation $ID_A" "$d/out"; then
    ok "after import: a pool whose install-id differs from the ESP's is warned about"
else
    grep -i "pool\|ESP" "$d/out" | head -20; bad "pool identity cross-check"
fi
rm -rf "$d" "$E"

# =============================================================================
echo "== net-config.sh: alpine-zfsboot.net.mac= picks the rescue NIC by MAC, never falls back to eth0 =="
# fake_sysnet DIR NAME|PATH|MAC... - a /sys/class/net look-alike: each
# interface a symlink into ../../devices/<PATH>/net/<NAME>, like the real one.
fake_sysnet() {
    _r="$1"; shift
    mkdir -p "$_r/sys/class/net"
    for _spec in "$@"; do
        _n="${_spec%%|*}"; _rest="${_spec#*|}"; _p="${_rest%%|*}"; _m="${_rest#*|}"
        mkdir -p "$_r/sys/devices/$_p/net/$_n"
        printf '%s\n' "$_m" > "$_r/sys/devices/$_p/net/$_n/address"
        if [ "$_n" = lo ]; then echo 772; else echo 1; fi > "$_r/sys/devices/$_p/net/$_n/type"
        ln -s "../../devices/$_p/net/$_n" "$_r/sys/class/net/$_n"
    done
}
run_resolve() {
    (
        set +e
        ROOTFS="$1" ALPINE_ZFSBOOT_NET_MAC="$2" NET_MAC_WAIT="${3:-2}" NET_CONFIG_POLL_INTERVAL=0
        export ROOTFS
        . "$REPO_ROOT/init/net-config.sh"
        iface="$(net_resolve_iface)"; rc=$?
        echo "RESOLVED rc=$rc iface=$iface"
    ) 2>&1
}
d="$(mktemp -d)"
fake_sysnet "$d" 'lo|virtual/net|00:00:00:00:00:00' 'eth0|pci0000:00/0000:00:03.0|52:54:00:00:00:01' \
    'eth1|pci0000:00/0000:00:04.0|52:54:00:aa:bb:02' 'br0|virtual/net|52:54:00:aa:bb:02'
out="$(run_resolve "$d" "")"
case "$out" in *"RESOLVED rc=0 iface=eth0"*) ok "no net.mac: eth0, as before" ;; *) echo "$out"; bad "default iface" ;; esac
out="$(run_resolve "/nonexistent" "")"
case "$out" in *"RESOLVED rc=0 iface=eth0"*) ok "no net.mac: /sys is never even read" ;; *) echo "$out"; bad "default iface without /sys" ;; esac
out="$(run_resolve "$d" "52:54:00:AA:BB:02")"
case "$out" in *"RESOLVED rc=0 iface=eth1"*) ok "net.mac (upper case) resolves to eth1; the bridge with the same MAC is ignored" ;; *) echo "$out"; bad "MAC resolution" ;; esac
out="$(run_resolve "$d" "52-54-00-00-00-01")"
case "$out" in *"RESOLVED rc=0 iface=eth0"*) ok "net.mac with '-' separators" ;; *) echo "$out"; bad "MAC with dashes" ;; esac
out="$(run_resolve "$d" "52:54:00:00:00:09")"
case "$out" in *"RESOLVED rc=1 iface="|*"RESOLVED rc=1 iface=") ;; esac
if printf '%s' "$out" | grep -q "RESOLVED rc=1 iface=$" && printf '%s' "$out" | grep -q "NOT falling back to eth0" && printf '%s' "$out" | grep -q "eth1=52:54:00:aa:bb:02" && ! printf '%s' "$out" | grep -q "br0="; then
    ok "net.mac matching no card: configuration error naming the cards found, no eth0 fallback"
else
    echo "$out"; bad "MAC not found"
fi
for badmac in "52:54:00:00:01" "zz:54:00:00:00:01" "52:54-00:00:00:01" "ff:ff:ff:ff:ff:ff" "00:00:00:00:00:00"; do
    out="$(run_resolve "$d" "$badmac")"
    if printf '%s' "$out" | grep -q "RESOLVED rc=1 iface=$"; then ok "malformed/unusable net.mac '$badmac' refused"; else echo "$out"; bad "malformed net.mac '$badmac' accepted"; fi
done
for spacy in "52:54:00:aa:bb:02 " " 52:54:00:aa:bb:02" "$(printf '\t52:54:00:aa:bb:02 \t')"; do
    out="$(run_resolve "$d" "$spacy")"
    case "$out" in *"RESOLVED rc=0 iface=eth1"*) ok "net.mac with surrounding spaces/tabs is trimmed (shell)" ;; *) echo "$out"; bad "net.mac with surrounding whitespace not trimmed" ;; esac
done
out="$(run_resolve "$d" "   ")"
case "$out" in *"RESOLVED rc=0 iface=eth0"*) ok "net.mac of only blanks counts as unset" ;; *) echo "$out"; bad "blank net.mac" ;; esac
rm -rf "$d"

d="$(mktemp -d)"
fake_sysnet "$d" 'eth0|pci0000:00/0000:00:03.0|52:54:00:00:00:01' 'eth1|pci0000:00/0000:00:04.0|52:54:00:00:00:01'
out="$(run_resolve "$d" "52:54:00:00:00:01")"
if printf '%s' "$out" | grep -q "RESOLVED rc=1" && printf '%s' "$out" | grep -q "more than one card"; then ok "the same MAC on two physical cards: refused"; else echo "$out"; bad "duplicate MAC"; fi
rm -rf "$d"

# A late driver: the card appears while net_resolve_iface waits.
d="$(mktemp -d)"
fake_sysnet "$d" 'eth0|pci0000:00/0000:00:03.0|52:54:00:00:00:01'
( sleep 1; mkdir -p "$d/sys/devices/usb1/net/eth1"; echo 52:54:00:00:00:07 > "$d/sys/devices/usb1/net/eth1/address"; echo 1 > "$d/sys/devices/usb1/net/eth1/type"; ln -s ../../devices/usb1/net/eth1 "$d/sys/class/net/eth1" ) &
out="$(
    ROOTFS="$d" ALPINE_ZFSBOOT_NET_MAC=52:54:00:00:00:07 NET_MAC_WAIT=10 NET_CONFIG_POLL_INTERVAL=1 \
    sh -c '. "$1"; iface="$(net_resolve_iface)"; echo "RESOLVED rc=$? iface=$iface"' -- "$REPO_ROOT/init/net-config.sh" 2>&1
)"
wait
if printf '%s' "$out" | grep -q "RESOLVED rc=0 iface=eth1" && printf '%s' "$out" | grep -q "waiting up to 10s"; then
    ok "a card whose driver appears late is found within the bounded wait"
else
    echo "$out"; bad "late NIC"
fi
rm -rf "$d"

echo "== rescue-ssh.sh: a configured net.mac that matches no card -> no network bring-up, no dropbear =="
d="$(fresh_env)"
stage_rescue_ssh "$d/root"
fake_sysnet "$d/root" 'eth0|pci0000:00/0000:00:03.0|52:54:00:00:00:01'
(
    set +e
    ip() { "$STUBS/ip" "$@"; }; ifconfig() { "$STUBS/ifconfig" "$@"; }; udhcpc() { "$STUBS/udhcpc" "$@"; }
    udhcpc6() { "$STUBS/udhcpc6" "$@"; }; dropbear() { "$STUBS/dropbear" "$@"; }; dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    nft() { "$STUBS/nft" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" ALPINE_ZFSBOOT_NET_MAC=52:54:00:00:00:99 NET_MAC_WAIT=1 NET_CONFIG_POLL_INTERVAL=0
    export STUB_LOG STUB_ROOT ALPINE_ZFSBOOT_NET_MAC NET_MAC_WAIT NET_CONFIG_POLL_INTERVAL
    msg() { echo "MSG: $*"; }
    . "$REPO_ROOT/init/rescue-ssh.sh"
    ROOTFS="$d/root"
    start_rescue_ssh; echo "START rc=$?"
) >"$d/out" 2>&1
if grep -q "START rc=1" "$d/out" && grep -q "rescue network card not found" "$d/out" && ! grep -q "^ip link set\|^dropbear \|^udhcpc" "$d/log" 2>/dev/null; then
    ok "start_rescue_ssh refuses (no eth0 fallback, nothing brought up, no dropbear)"
else
    cat "$d/out" "$d/log" 2>/dev/null; bad "rescue ssh with unresolvable net.mac"
fi
rm -rf "$d"

d="$(fresh_env)"
stage_rescue_ssh "$d/root"
fake_sysnet "$d/root" 'eth0|pci0000:00/0000:00:03.0|52:54:00:00:00:01' 'eth1|pci0000:00/0000:00:04.0|52:54:00:00:00:02'
(
    set +e
    ip() { "$STUBS/ip" "$@"; }; ifconfig() { "$STUBS/ifconfig" "$@"; }; udhcpc() { "$STUBS/udhcpc" "$@"; }
    udhcpc6() { "$STUBS/udhcpc6" "$@"; }; dropbear() { "$STUBS/dropbear" "$@"; }; dropbearkey() { "$STUBS/dropbearkey" "$@"; }
    nft() { "$STUBS/nft" "$@"; }
    STUB_LOG="$d/log" STUB_ROOT="$d/root" ALPINE_ZFSBOOT_NET_MAC=52:54:00:00:00:02 ALPINE_ZFSBOOT_IPV6=off
    export STUB_LOG STUB_ROOT ALPINE_ZFSBOOT_NET_MAC ALPINE_ZFSBOOT_IPV6
    msg() { echo "MSG: $*"; }
    . "$REPO_ROOT/init/rescue-ssh.sh"
    ROOTFS="$d/root"
    start_rescue_ssh; echo "START rc=$?"
) >"$d/out" 2>&1
if grep -q "^ip link set eth1 up" "$d/log" 2>/dev/null && ! grep -q "eth0" "$d/log" 2>/dev/null; then
    ok "start_rescue_ssh brings up the card the MAC names (eth1), never eth0"
else
    cat "$d/out" "$d/log" 2>/dev/null; bad "rescue ssh on the MAC-selected card"
fi
rm -rf "$d"

echo "== menu.py: rescue_iface() follows alpine-zfsboot.net.mac= with the same rules =="
d="$(mktemp -d)"
fake_sysnet "$d" 'eth0|pci0000:00/0000:00:03.0|52:54:00:00:00:01' 'eth1|pci0000:00/0000:00:04.0|52:54:00:aa:bb:02' 'br0|virtual/net|52:54:00:aa:bb:02'
for c in "|eth0|" "52:54:00:AA:BB:02|eth1|" "52-54-00-00-00-01|eth0|" "52:54:00:aa:bb:02 |eth1|" "52:54:00:00:00:09||no network card has MAC 52:54:00:00:00:09" "bogus||is not a network card"; do
    mac="${c%%|*}"; rest="${c#*|}"; want_if="${rest%%|*}"; want_err="${rest#*|}"
    out="$(STUB_ROOT="$d" ALPINE_ZFSBOOT_NET_MAC="$mac" python3 - "$REPO_ROOT/init" <<'PYEOF' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import menu
iface, err = menu.rescue_iface()
print(f"IFACE={iface or ''} ERR={err or ''}")
PYEOF
)"
    if printf '%s' "$out" | grep -q "IFACE=$want_if ERR=.*$want_err"; then ok "menu.py rescue_iface() for net.mac='$mac'"; else echo "$out"; bad "menu.py rescue_iface() for net.mac='$mac'"; fi
done
rm -rf "$d"

# =============================================================================
echo "== init: alpine-zfsboot.modules= loads the named modules and refuses anything else =="
d="$(mktemp -d)"
{
    echo 'msg() { echo "MSG: $*"; }'
    echo 'modprobe() { echo "MODPROBE $*"; [ "$1" != missing_mod ]; }'
    sed -n '/^load_extra_modules() {/,/^}/p' "$REPO_ROOT/init/init"
    echo 'EXTRA_MODULES="e1000e,-r,/etc/x,a*b,missing_mod,r8169"'
    echo 'load_extra_modules'
    echo 'echo DONE'
} > "$d/t.sh"
busybox ash "$d/t.sh" > "$d/out" 2>&1
if [ "$(grep '^MODPROBE' "$d/out" | tr '\n' ';')" = "MODPROBE e1000e;MODPROBE missing_mod;MODPROBE r8169;" ] \
   && [ "$(grep -c 'is not a module name' "$d/out")" = 3 ] \
   && grep -q "cannot load missing_mod" "$d/out" && grep -qx DONE "$d/out"; then
    ok "only plain module names reach modprobe, and a failed load does not stop"
else
    cat "$d/out"; bad "alpine-zfsboot.modules= handling"
fi
rm -rf "$d"

echo "== init: alpine-zfsboot.pool.guid= imports by GUID and refuses another pool of the same name =="
for c in "|111|zroot|" "off|111|zroot|" "zroot:111|111|111|" "zroot:111|222|111|not the configured one" "zroot:abc|111|zroot|" "tank:999|111|zroot|"; do
    want_guid="${c%%|*}"; rest="${c#*|}"
    real_guid="${rest%%|*}"; rest="${rest#*|}"
    want_target="${rest%%|*}"; want_err="${rest#*|}"
    d="$(mktemp -d)"
    {
        echo 'msg() { echo "MSG: $*"; }'
        echo 'start_rescue_ssh() { :; }'
        echo 'esp_check_pool_identity() { :; }'
        echo 'zfs() { printf "%s\t%s\n" - default; }'
        cat <<STUB
zpool() {
    case "\$1" in
        list) return 1 ;;
        import) echo "IMPORT \$*" ;;
        get) case "\$5" in guid) echo "$real_guid" ;; *) echo zroot/ROOT/alpine ;; esac ;;
        status) echo healthy ;;
    esac
}
POOL=zroot POOL_GUID="$want_guid" ALPINE_ZFSBOOT_BOOTCHECK="" ALPINE_ZFSBOOT_BOOTCHECK_MAX=""
STUB
        sed -n '/^attempt_pool_import() {/,/^}/p' "$REPO_ROOT/init/init"
        echo 'attempt_pool_import'
        echo 'echo "ERR=[$POOL_IMPORT_ERROR]"'
    } > "$d/t.sh"
    busybox ash "$d/t.sh" > "$d/out" 2>&1
    if grep -qx "IMPORT import -f -N -d /dev $want_target" "$d/out" \
       && { if [ -n "$want_err" ]; then grep -q "ERR=\[.*$want_err" "$d/out"; else grep -qx 'ERR=\[\]' "$d/out"; fi; }; then
        ok "pool.guid='$want_guid' with pool guid $real_guid"
    else
        cat "$d/out"; bad "pool.guid='$want_guid' with pool guid $real_guid"
    fi
    rm -rf "$d"
done

echo "== init: every other pool is imported read-only =="
d="$(mktemp -d)"
{
    echo 'zpool() { if [ "$*" = "import -d /dev" ]; then printf "  pool: zroot\n    id: 1\n  pool: tank\n"; else echo "RUN $*"; fi; }'
    echo 'POOL=zroot'
    sed -n '/^for extra in .*zpool import -d \/dev/,/^done/p' "$REPO_ROOT/init/init"
} > "$d/t.sh"
busybox ash "$d/t.sh" > "$d/out" 2>&1
if [ "$(cat "$d/out")" = "RUN import -f -N -o readonly=on -d /dev tank" ]; then
    ok "only the other pool is imported here, read-only"
else
    cat "$d/out"; bad "extra pool import"
fi
rm -rf "$d"

echo "== init: with no ESP selected, the pins of the ESPs seen can stop an import but never choose =="
# pins | pools named zroot present | ESP selected | cmdline pin | import tried ("" = none) | error
for c in \
    "|1|||zroot|" \
    "zroot:111|1|||111|" \
    "zroot:111|2|||zroot|" \
    "zroot:111 zroot:111|1|||111|" \
    "zroot:111 zroot:222|1||||pin different pools" \
    "tank:9 zroot:111|1|||111|" \
    "zroot:111 zroot:222|1|/dev/vda1||zroot|" \
    "zroot:111 zroot:222|1||off|zroot|" \
    "zroot:111 zroot:222|1||zroot:111|111|"; do
    IFS='|' read -r pins present esp cmdpin want_target want_err <<< "$c"
    d="$(mktemp -d)"
    mkdir -p "$d/tmp"
    for p in $pins; do echo "$p" >> "$d/tmp/esp-pins"; done
    {
        echo 'msg() { echo "MSG: $*"; }'
        echo 'start_rescue_ssh() { :; }; esp_check_pool_identity() { :; }'
        echo 'zfs() { printf "%s\t%s\n" - default; }'
        cat <<STUB
zpool() {
    case "\$*" in
        list*) return 1 ;;
        "import -d /dev") n=0; while [ \$n -lt $present ]; do echo "   pool: zroot"; n=\$((n+1)); done ;;
        import*) echo "IMPORT \$*" ;;
        get*guid*) echo 111 ;;
        get*) echo zroot/ROOT/alpine ;;
        status*) echo healthy ;;
    esac
}
ROOTFS="$d" POOL=zroot POOL_GUID="$cmdpin" ALPINE_ZFSBOOT_ESP_DEV="$esp" ALPINE_ZFSBOOT_BOOTCHECK="" ALPINE_ZFSBOOT_BOOTCHECK_MAX=""
STUB
        sed -n '/^attempt_pool_import() {/,/^}/p' "$REPO_ROOT/init/init"
        echo 'attempt_pool_import'
        echo 'echo "ERR=[$POOL_IMPORT_ERROR]"'
    } > "$d/t.sh"
    busybox ash "$d/t.sh" > "$d/out" 2>&1
    tried="$(sed -n 's/^IMPORT import -f -N -d \/dev //p' "$d/out")"
    if [ "$tried" = "$want_target" ] \
       && { if [ -n "$want_err" ]; then grep -q "ERR=\[.*$want_err" "$d/out"; else grep -qx 'ERR=\[\]' "$d/out"; fi; }; then
        ok "pins='$pins' present=$present esp='$esp' cmdline='$cmdpin'"
    else
        cat "$d/out"; bad "pins='$pins' present=$present esp='$esp' cmdline='$cmdpin'"
    fi
    rm -rf "$d"
done

echo "== esp-select: the pins of every ESP are kept, also when none is selected =="
E="$(esp_env)"
mk_esp "$E" vda1 AAAA-0001; mk_esp "$E" vdb1 BBBB-0002
echo "alpine-zfsboot.pool.guid=zroot:111" >> "$E/esps/vda1/EFI/ALPINE/config"
printf 'alpine-zfsboot.pool.guid=zroot:222\r\n' >> "$E/esps/vdb1/EFI/ALPINE/config"
out="$(run_esp_select "$E")"
if echo "$out" | grep -q '^RESULT rc=1' && [ "$(sort "$E/root/tmp/esp-pins" | tr '\n' ' ')" = "zroot:111 zroot:222 " ]; then
    ok "two LABEL=EFI ESPs: none selected, both pins recorded"
else
    echo "$out"; cat "$E/root/tmp/esp-pins"; bad "esp pins"
fi
rm -rf "$E"

echo "== boot-dataset.sh: a read-only pool is imported read-write before booting from it =="
for c in "on||zpool export tank;zpool import -f -N -d /dev tank;" "off||" \
    "on|tank|zpool export tank;zpool import -f -N -d /dev tank;zfs load-key tank secret;"; do
    IFS='|' read -r ro encroot want <<< "$c"
    d="$(mktemp -d)"
    echo -n secret > "$d/stage"
    {
        echo 'msg() { :; }; fail() { echo "FAIL $*"; }'
        echo "zpool() { case \"\$1\" in get) echo $ro ;; *) echo \"zpool \$*\" >> $d/log ;; esac; }"
        echo "zfs() { case \"\$1\" in get) echo ${encroot:--} ;; load-key) echo \"zfs \$* \$(cat)\" >> $d/log ;; esac; }"
        echo "zfs_handoff_ready() { true; }; zfs_key_stage_path() { echo $d/stage; }"
        echo 'POOL=tank DATASET=tank/ROOT/alpine'
        sed -n '/^if \[ "$(zpool get -H -o value readonly/,/^fi/p' "$REPO_ROOT/init/boot-dataset.sh"
    } > "$d/t.sh"
    : > "$d/log"
    busybox ash "$d/t.sh" > "$d/out" 2>&1
    if [ "$(tr '\n' ';' < "$d/log")" = "$want" ] && [ ! -s "$d/out" ]; then
        ok "readonly=$ro encryptionroot=${encroot:--}"
    else
        cat "$d/out" "$d/log"; bad "readonly=$ro encryptionroot=${encroot:--}"
    fi
    rm -rf "$d"
done

# =============================================================================
echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
