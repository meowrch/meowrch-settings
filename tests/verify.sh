#!/bin/bash
# Verification harness for meowrch-settings.
#
# Static checks: shell syntax, udevadm verify, systemd-analyze verify.
# Dry runs: the boot-time scripts are executed inside bwrap as fake root against
# a fake /sys, with systemctl and nvidia-smi replaced by logging stubs. Nothing
# on the host is changed.
#
# Usage: tests/verify.sh
# Needs: bash, udev, systemd, python3; bwrap for the dry runs.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
APPLY=meowrch-apply-optimizations
PMCTL=meowrch-audio-pm-ctl
T=$(mktemp -d "${TMPDIR:-/tmp}/meowrch-verify.XXXXXX")
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()   { pass=$((pass+1)); echo "  ok   - $1"; }
bad()  { fail=$((fail+1)); echo "  FAIL - $1"; }
skip() { echo "  skip - $1"; }
check() { local desc=$1 expected=$2 actual=$3; [ "$actual" = "$expected" ] && ok "$desc" || bad "$desc (expected [$expected], got [$actual])"; }
contains() { local desc=$1 needle=$2 hay=$3; [[ $hay == *"$needle"* ]] && ok "$desc" || bad "$desc (missing [$needle] in: $(echo "$hay" | tr '\n' '|'))"; }
lacks() { local desc=$1 needle=$2 hay=$3; [[ $hay != *"$needle"* ]] && ok "$desc" || bad "$desc (unexpected [$needle])"; }

echo "### 1. static checks"
for f in usr/bin/meowrch-apply-optimizations usr/lib/udev/meowrch-audio-pm-ctl; do bash -n "$REPO/$f" && ok "bash -n $f" || bad "bash -n $f"; done
for f in usr/bin/pci-latency usr/lib/iw-set-regdomain meowrch-settings.install; do sh -n "$REPO/$f" && ok "sh -n $f" || bad "sh -n $f"; done
for f in "$REPO"/etc/udev/rules.d/*.rules; do
    if out=$(udevadm verify "$f" 2>&1); then ok "udevadm verify $(basename "$f")"; else bad "udevadm verify $f: $out"; fi
done
for u in "$REPO"/etc/systemd/system/pci-latency.service "$REPO"/usr/lib/systemd/system/*.path "$REPO"/usr/lib/systemd/system/*.service; do
    b=$(basename "$u")
    out=$(systemd-analyze verify "$u" 2>&1 | grep -F "$b" | grep -v 'is marked executable')
    [ -z "$out" ] && ok "systemd-analyze verify $b" || bad "systemd-analyze verify $b: $out"
done
keys=$(grep -oE '^[a-z0-9_.-]+[[:space:]]*=' "$REPO/etc/sysctl.d/70-meowrch-settings.conf" | tr -d ' =' | sort | uniq -d)
[ -z "$keys" ] && ok "sysctl: no duplicate keys" || bad "sysctl duplicates: $keys"
python3 -I -c "import json,sys;json.load(open(sys.argv[1]))" "$REPO/etc/nvidia/nvidia-application-profiles-rc.d/50-limit-free-buffer-pool.json" && ok "nvidia profile json parses" || bad "nvidia profile json"

echo "### 2. all_cpus_mask() against the kernel cpumask format (%*pb: top chunk unpadded, lower chunks 8 digits)"
mask_fn=$(sed -n '/^all_cpus_mask() {/,/^}/p' "$REPO/usr/bin/$APPLY")
eval "$mask_fn"
ref() { python3 -I -c "
import sys
n=int(sys.argv[1]); v=(1<<n)-1
chunks=[(v>>(32*k))&0xffffffff for k in range((n+31)//32)]
parts=[format(c,'08x') for c in chunks[:-1]]+[format(chunks[-1],'x')]
print(','.join(parts[::-1]))" "$1"; }
badmask=""
for n in $(seq 1 160) 192 255 256 257 320 512 1024; do
    m=$(all_cpus_mask "$n"); r=$(ref "$n")
    [ "$m" = "$r" ] || badmask="$badmask n=$n:$m!=$r"
done
[ -z "$badmask" ] && ok "all_cpus_mask matches the reference for 169 CPU counts (1..160, 192..1024)" || bad "all_cpus_mask:$badmask"
check "mask for 4 CPUs"    "f"                  "$(all_cpus_mask 4)"
check "mask for 6 CPUs"    "3f"                 "$(all_cpus_mask 6)"
check "mask for 12 CPUs"   "fff"                "$(all_cpus_mask 12)"
check "mask for 33 CPUs"   "1,ffffffff"         "$(all_cpus_mask 33)"
check "mask for 48 CPUs"   "ffff,ffffffff"      "$(all_cpus_mask 48)"
check "mask for 64 CPUs"   "ffffffff,ffffffff"  "$(all_cpus_mask 64)"

if ! command -v bwrap &> /dev/null; then
    echo "### 3-6. dry runs"
    skip "bwrap is not installed"
    echo
    echo "### RESULT: $pass passed, $fail failed (dry runs skipped)"
    exit $((fail > 0))
fi

echo "### 3. stubs and sandbox helpers"
mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$LOG"
if [ "$1 $2 $3" = "-q is-active power-profiles-daemon.service" ]; then
    [ "$PPD_ACTIVE" = 1 ] && exit 0 || exit 3
fi
exit 0
EOF
cat > "$T/bin/nvidia-smi" <<'EOF'
#!/bin/sh
echo "nvidia-smi $*" >> "$LOG"
case "$1" in
    --query-gpu=*) printf '%s\n' "$NVIDIA_QUERY" ;;
    *) exit 0 ;;
esac
EOF
for b in udevadm sysctl cmp; do printf '#!/bin/sh\necho "%s $*" >> "$LOG"\nexit 0\n' "$b" > "$T/bin/$b"; done
# getconf stub: reports $NCPUS when set, otherwise hands over to the real binary
REAL_GETCONF=$(command -v getconf)
printf '#!/bin/sh\n[ "$1" = _NPROCESSORS_CONF ] && [ -n "${NCPUS:-}" ] && { echo "$NCPUS"; exit 0; }\nexec %s "$@"\n' "$REAL_GETCONF" > "$T/bin/getconf"
cp "$REPO/usr/bin/$APPLY" "$REPO/usr/lib/udev/$PMCTL" "$REPO/meowrch-settings.install" "$T/bin/"
chmod +x "$T/bin"/*

# sandbox [bwrap options...] -- command: fake root, fake /sys and /run, stubs first in PATH
sandbox() {
    bwrap --unshare-user --uid 0 --gid 0 --die-with-parent --new-session \
        --ro-bind / / --dev /dev --proc /proc \
        --bind "$T/sys" /sys --bind "$T/run" /run --ro-bind "$T/bin" /usr/local/bin \
        --bind "$T" /srv --chdir / --setenv PATH "/usr/local/bin:/usr/bin" --setenv LOG /srv/log.txt \
        "$@"
}

build_sys() { # build_sys <cpus> <nics name:physical:rxq ...> <amd_cards> [available governors]
    local cpus=$1 amd=$3 governors=${4:-"performance powersave"} spec name phys rxq i q
    rm -rf "$T/sys" "$T/run"
    mkdir -p "$T/sys/kernel/mm/transparent_hugepage" "$T/sys/class/net" "$T/sys/class/drm" "$T/run/udev"
    echo "always [madvise] never" > "$T/sys/kernel/mm/transparent_hugepage/enabled"
    for ((i = 0; i < cpus; i++)); do
        d="$T/sys/devices/system/cpu/cpu$i/cpufreq"; mkdir -p "$d"
        echo "$governors" > "$d/scaling_available_governors"; echo "powersave" > "$d/scaling_governor"
    done
    for spec in $2; do
        IFS=: read -r name phys rxq <<< "$spec"
        mkdir -p "$T/sys/class/net/$name"
        [ "$phys" = 1 ] && mkdir -p "$T/sys/class/net/$name/device"
        for ((q = 0; q < rxq; q++)); do
            mkdir -p "$T/sys/class/net/$name/queues/rx-$q"; echo 0 > "$T/sys/class/net/$name/queues/rx-$q/rps_cpus"
        done
    done
    # card0 is an iGPU without the AMD knob, the AMD cards follow
    mkdir -p "$T/sys/class/drm/card0/device"
    for ((i = 1; i <= amd; i++)); do
        mkdir -p "$T/sys/class/drm/card$i/device"
        echo auto > "$T/sys/class/drm/card$i/device/power_dpm_force_performance_level"
    done
}
rps() { local f; for f in "$T"/sys/class/net/*/queues/rx-*/rps_cpus; do printf '%s=%s ' "$(echo "$f" | sed 's#.*/net/##; s#/queues/#:#; s#/rps_cpus##')" "$(cat "$f")"; done; }
govs() { cat "$T"/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor | sort | uniq -c | tr -s ' \n' ' ' | sed 's/^ *//'; }
amdlevel() { cat "$T"/sys/class/drm/card*/device/power_dpm_force_performance_level 2>/dev/null | tr '\n' ' '; }

apply() { # apply [env VAR=value ...] -- ; needs PPD_ACTIVE, NVIDIA_QUERY, NCPUS ; sets RC, LOGC, RAWLOG
    : > "$T/log.txt"
    sandbox --setenv PPD_ACTIVE "${PPD_ACTIVE:-0}" --setenv NVIDIA_QUERY "${NVIDIA_QUERY:-}" --setenv NCPUS "${NCPUS:-}" \
        -- bash "/usr/local/bin/$APPLY" > "$T/out.txt" 2>&1
    RC=$?; LOGC=$(sed 's/\x1b\[[0-9;]*m//g' "$T/out.txt"); RAWLOG=$(cat "$T/log.txt")
}

echo "### 4. $APPLY: dry runs"
NCPUS_REAL=$("$REAL_GETCONF" _NPROCESSORS_CONF)
echo "[case A] power-profiles-daemon active, $NCPUS_REAL CPUs (real count), physical + virtual NICs, AMD iGPU"
PPD_ACTIVE=0; NVIDIA_QUERY=; NCPUS=; build_sys "$NCPUS_REAL" "enp1s0:1:2 wlan0:1:1 lo:0:1 docker0:0:1 veth1234:0:1" 1; PPD_ACTIVE=1
apply
MASK=$(ref "$NCPUS_REAL")
check "exit code" 0 "$RC"
contains "governor delegated to power-profiles-daemon" "leaving the CPU governor to it" "$LOGC"
contains "THP set to madvise" "Set transparent hugepages to madvise" "$LOGC"
check "THP sysfs value" "madvise" "$(cat "$T/sys/kernel/mm/transparent_hugepage/enabled")"
check "RPS on physical NICs only, every CPU" "docker0:rx-0=0 enp1s0:rx-0=$MASK enp1s0:rx-1=$MASK lo:rx-0=0 veth1234:rx-0=0 wlan0:rx-0=$MASK " "$(rps)"
check "governors untouched" "$NCPUS_REAL powersave " "$(govs)"
contains "AMD delegated to power-profiles-daemon" "leaving the AMD GPU power level to it" "$LOGC"
check "AMD level untouched" "auto " "$(amdlevel)"
lacks "no I/O scheduler section anymore" "scheduler" "$LOGC"
lacks "no defrag write anymore" "defrag" "$LOGC"
lacks "no warnings" "[31m" "$T/out.txt"

echo "[case B] no power-profiles-daemon, 4 CPUs, AMD dGPU"
PPD_ACTIVE=1; build_sys 4 "eth0:1:1" 1; PPD_ACTIVE=0; NCPUS=4
apply
check "exit code" 0 "$RC"
check "governor forced to performance on 4 CPUs" "4 performance " "$(govs)"
check "RPS mask covers 4 CPUs" "eth0:rx-0=f " "$(rps)"
check "AMD manual" "manual " "$(amdlevel)"

echo "[case C] no power-profiles-daemon, 6 CPUs, GeForce without application clocks"
PPD_ACTIVE=0; build_sys 6 "wlan0:1:1" 0; NVIDIA_QUERY=$'0, [N/A], [N/A]'; NCPUS=6
apply
check "exit code" 0 "$RC"
check "RPS mask covers 6 CPUs" "wlan0:rx-0=3f " "$(rps)"
contains "persistence mode still requested" "nvidia-smi -pm 1" "$RAWLOG"
lacks "no -ac on a card that rejects it" " -ac " "$RAWLOG"
lacks "no 'Failed to set NVIDIA max clocks' warning" "Failed to set NVIDIA" "$LOGC"

echo "[case D] two cards that do have application clocks"
NVIDIA_QUERY=$'0, 2505, 151\n1, 2505, 131'
apply
check "exit code" 0 "$RC"
contains "locks clocks of GPU 0" "nvidia-smi -i 0 -ac 2505 151" "$RAWLOG"
contains "locks clocks of GPU 1" "nvidia-smi -i 1 -ac 2505 131" "$RAWLOG"

echo "[case E] no 'performance' governor, no THP sysfs, 2 CPUs"
build_sys 2 "eth0:1:1" 0 "powersave schedutil"
rm "$T/sys/kernel/mm/transparent_hugepage/enabled"
NCPUS=2
apply
check "exit code" 0 "$RC"
contains "warns and continues" "Performance governor not available" "$LOGC"
check "RPS mask covers 2 CPUs" "eth0:rx-0=3 " "$(rps)"

echo "### 5. $PMCTL: dry runs"
PS=1
psy() { # psy [name:Type:Online ...] ; resets state, sets power_save to $PS
    local spec n t o
    rm -rf "$T/sys" "$T/run"
    mkdir -p "$T/sys/module/snd_hda_intel/parameters" "$T/sys/class/power_supply" "$T/run/udev"
    echo "$PS" > "$T/sys/module/snd_hda_intel/parameters/power_save"
    for spec in "$@"; do
        IFS=: read -r n t o <<< "$spec"
        mkdir -p "$T/sys/class/power_supply/$n"; echo "$t" > "$T/sys/class/power_supply/$n/type"; echo "$o" > "$T/sys/class/power_supply/$n/online"
    done
}
pm() { # pm <argument> -> "rc=.. pm=<power_save> state=[<saved>]"
    local rc pmv st
    sandbox -- bash "/usr/local/bin/$PMCTL" "$1"; rc=$?
    pmv=$(cat "$T/sys/module/snd_hda_intel/parameters/power_save")
    st=$(cat "$T/run/udev/snd-hda-intel-powersave" 2>/dev/null)
    echo "rc=$rc pm=$pmv state=[$st]"
}
PS=1; psy AC:Mains:1
check "desktop on AC: init disables power saving, remembers 1" "rc=0 pm=0 state=[1]" "$(pm init)"
PS=1; psy BAT0:Battery:1 AC:Mains:0
check "laptop booting on battery: init leaves power saving on" "rc=0 pm=1 state=[]" "$(pm init)"
check "...plugging in: ac disables it" "rc=0 pm=0 state=[1]" "$(pm ac)"
check "...unplugging: battery restores it" "rc=0 pm=1 state=[1]" "$(pm battery)"
PS=0; psy BAT0:Battery:1 AC:Mains:0
check "battery with nothing saved falls back to 10" "rc=0 pm=10 state=[]" "$(pm battery)"
PS=1; psy AC:Mains:1 ADP1:Mains:0
check "a second mains supply being offline does not count as battery" "rc=0 pm=0 state=[1]" "$(pm init)"
PS=1; psy
check "no power supplies at all counts as AC" "rc=0 pm=0 state=[1]" "$(pm init)"
PS=0; psy AC:Mains:1
check "already disabled: 0 is never saved as the restore value" "rc=0 pm=0 state=[]" "$(pm init)"
PS=1; psy AC:Mains:1
check "unknown argument is rejected" "rc=1 pm=1 state=[]" "$(pm bogus)"

echo "### 6. install script: control flow with stubs"
mkdir -p "$T/etc"
: > "$T/log.txt"
sandbox --bind "$T/etc" /etc/default -- bash -c '
    set +e
    . /usr/local/bin/meowrch-settings.install
    post_install;  echo "post_install rc=$?"
    pre_remove;    echo "pre_remove rc=$?"
' > "$T/out.txt" 2>&1
RC=$?
CHECKLOG=$(cat "$T/log.txt")
check "install functions run to the end under sh" 0 "$RC"
contains "regdomain path enabled" "systemctl enable meowrch-iw-set-regdomain.path" "$CHECKLOG"
lacks "zram unit is no longer enabled (it has no Install section)" "enable systemd-zram-setup@zram0.service" "$CHECKLOG"
contains "zram still started" "systemctl start systemd-zram-setup@zram0.service" "$CHECKLOG"
contains "sysctl applied" "sysctl --system" "$CHECKLOG"
contains "removal disables the regdomain path" "systemctl disable meowrch-iw-set-regdomain.path" "$CHECKLOG"
contains "removal disables ananicy-cpp" "systemctl disable ananicy-cpp.service" "$CHECKLOG"
check "post_install reports success" "post_install rc=0" "$(grep -o 'post_install rc=[0-9]*' "$T/out.txt")"
check "pre_remove reports success" "pre_remove rc=0" "$(grep -o 'pre_remove rc=[0-9]*' "$T/out.txt")"

echo
echo "### RESULT: $pass passed, $fail failed"
exit $((fail > 0))
