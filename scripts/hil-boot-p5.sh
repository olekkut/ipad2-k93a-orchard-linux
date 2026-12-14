#!/usr/bin/env bash
# Phase 5 1-command HIL launcher for Apple iPad2,4 (K93aAP / k93a, 32nm S5L8942X).
#
# Designed for Linux HIL hosts (local or over SSH from a workstation) from ~/k93a-out/phase5/.
#
# Phase 5 upgrades over Phase 4:
#   - Wraps `orchard --data ... run --ibss` in `script -q -e -c ...` (PTY) so auto-kDFU
#     from iOS works reliably every single time (even over non-interactive SSH).
#   - Adds `--persist <cowfile>`: starts k93a-nbd-server-c v5.0 in `--mode cow-persist`
#     with `--overlay-file <cowfile>` and boots with `nbdmode=cow-persist`, keeping
#     omarchy-a-armv7h-p5.img strictly O_RDONLY (100% immutable) while persisting all
#     modified 4 KiB blocks in a compact sparse host COW file (ZERO writes to iPad NAND).
#   - Pairs with Phase 5 initramfs DHCP Option 26 (`option mtu <MTU>`) when `--mtu > 1500`
#     so Linux NetworkManager auto-configures host MTU (e.g. 4096) with zero sudo.
#
# Safety invariants:
#   - NEVER kills, signals, or disrupts any already-running k93a-nbd-server /
#     hil-nbd / orchard session. If --port is already bound, exits cleanly with
#     diagnostic guidance unless --boot-only is explicitly requested.
#   - NEVER modifies ~/k93a-out/phase2/, ~/k93a-out/phase3/, or ~/k93a-out/phase4/.
#   - Defaults to READ-ONLY NBD (--read-only + nbdmode=ro-overlay); internal raw
#     MLC NAND on the iPad2,4 remains strictly disabled (zero flash writes).
#   - Keeps the freshly started Phase 5 k93a-nbd-server-c alive after orchard
#     hands off to Linux so the iPad's /dev/nbd0 rootfs stays mounted!
#
# Usage:
#   ./hil-boot-p5.sh [options]
#
# Examples:
#   ./hil-boot-p5.sh                                   # Safe RO overlay boot (mtu=1500, conns=2)
#   ./hil-boot-p5.sh --verify                          # Verify SHA256SUMS first, then launch
#   ./hil-boot-p5.sh --persist ~/k93a-p5.cow           # Persistent host COW overlay (base immutable!)
#   ./hil-boot-p5.sh --mtu 4096                        # Jumbo-frame NCM (DHCP Option 26 auto-MTU)
#   ./hil-boot-p5.sh --persist ~/k93a-p5.cow --mtu 4096
#   ./hil-boot-p5.sh --rw                              # Direct writes to HOST image ONLY (never NAND)
#   ./hil-boot-p5.sh --nbd-only [--persist <cowfile>]  # Start only Phase 5 NBD server
#   ./hil-boot-p5.sh --boot-only                       # Run orchard boot against existing NBD server
#   ./hil-boot-p5.sh --dry-run                         # Print exact commands without starting anything

set -euo pipefail

PHASE5_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Configurable defaults (override via CLI flags or environment variables)
ORCHARD_BIN="${ORCHARD_BIN:-}"
ORCHARD_DATA="${ORCHARD_DATA:-}"
NBD_BIND="${NBD_BIND:-0.0.0.0}"
NBD_HOST_IP="${NBD_HOST_IP:-172.16.42.2}"
NBD_PORT="${NBD_PORT:-10809}"
NBD_EXPORT="${NBD_EXPORT:-omarchy}"
NBD_MODE="${NBD_MODE:-ro-overlay}"   # ro-overlay (default) | cow-persist | rw
OVERLAY_FILE="${OVERLAY_FILE:-}"
NBD_TIMEOUT="${NBD_TIMEOUT:-120}"
NBD_MTU="${NBD_MTU:-1500}"           # 1500 universal safe default; Linux cdc_ncm up to 7986 (4096/7986)
NBD_RA="${NBD_RA:-256}"              # KiB (matches max_sectors_kb=256; prevents 512MB RAM thrash)
NBD_QD="${NBD_QD:-64}"               # nr_requests (prevents deep queue bufferbloat)
NBD_CONNS="${NBD_CONNS:-}"           # auto: 2 for ro-overlay, 1 for cow-persist/rw
NBD_QMULT="${NBD_QMULT:-5}"          # USB gadget request multiplier (2..16)
USB_FUNC="${USB_FUNC:-ncm}"          # ncm (default) | ecm
ORCHARD_WAIT="${ORCHARD_WAIT:-120}"
ORCHARD_TIMEOUT="${ORCHARD_TIMEOUT:-300}"
LOG_DIR="${LOG_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/k93a-hil}"
EXTRA_BOOTARGS="${EXTRA_BOOTARGS:-}"

DO_VERIFY=0
NBD_ONLY=0
BOOT_ONLY=0
DRY_RUN=0
FOREGROUND_NBD=0
MODE_EXPLICIT=""

usage() {
    cat <<'EOF'
Usage: hil-boot-p5.sh [options]

Options:
  --verify                 Verify Phase 5 SHA256SUMS before launching
  --dry-run                Print exact commands and checks without executing
  --nbd-only               Start only k93a-nbd-server-c (do not invoke orchard)
  --boot-only              Skip starting NBD server (use existing server on --port)
  --foreground-nbd         After orchard exits, stay attached until Ctrl-C (then stop NBD)
  --ro                     Read-only RAM overlay mode (default: nbdmode=ro-overlay)
  --persist <COWFILE>      Persistent sparse host COW overlay (nbdmode=cow-persist;
                           base image stays O_RDONLY immutable; zero iPad NAND writes)
  --rw                     Direct host-image-only RW mode (nbdmode=rw; never iPad NAND)
  --port <PORT>            TCP port for NBD server (default: 10809)
  --host-ip <IP>           Host IP on USB-NCM link passed to nbdroot= (default: 172.16.42.2)
  --export <NAME>          NBD export name (default: omarchy)
  --mtu <1500|4096|7986>   usb0 MTU (default: 1500 safe; >1500 advertises DHCP Option 26)
  --ra <KB>                nbd0 read_ahead_kb (default: 256)
  --qd <N>                 nbd0 nr_requests queue depth (default: 64)
  --conns <1..4>           NBD TCP connections (default: 2 for ro-overlay, 1 for cow-persist/rw)
  --qmult <2..16>          USB gadget qmult (default: 5)
  --usb-func <ncm|ecm>     USB gadget network function (default: ncm)
  --orchard-bin <PATH>     Path to orchard CLI binary (auto-detected if omitted)
  --orchard-data <DIR>     Path to orchard device catalog dir (auto-detected if omitted)
  --log-dir <DIR>          Directory for NBD & orchard run logs
  --extra-bootargs <STR>   Additional kernel bootargs to append
  -h, --help               Show this help
EOF
}

set_mode_checked() {
    local target="$1"
    if [[ -n "$MODE_EXPLICIT" && "$MODE_EXPLICIT" != "$target" ]]; then
        echo "ERROR: conflicting mode flags: already selected '${MODE_EXPLICIT}', cannot also select '${target}'." >&2
        exit 2
    fi
    MODE_EXPLICIT="$target"
    NBD_MODE="$target"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --verify)          DO_VERIFY=1; shift ;;
        --dry-run)         DRY_RUN=1; shift ;;
        --nbd-only)        NBD_ONLY=1; shift ;;
        --boot-only)       BOOT_ONLY=1; shift ;;
        --foreground-nbd)  FOREGROUND_NBD=1; shift ;;
        --ro)              set_mode_checked "ro-overlay"; shift ;;
        --rw)              set_mode_checked "rw"; shift ;;
        --persist)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "ERROR: --persist requires a <cowfile> path." >&2
                exit 2
            fi
            set_mode_checked "cow-persist"
            OVERLAY_FILE="$2"
            shift 2
            ;;
        --persist=*)
            OVERLAY_FILE="${1#--persist=}"
            if [[ -z "$OVERLAY_FILE" ]]; then
                echo "ERROR: --persist= requires a non-empty <cowfile> path." >&2
                exit 2
            fi
            set_mode_checked "cow-persist"
            shift
            ;;
        --port)            NBD_PORT="${2:?}"; shift 2 ;;
        --host-ip)         NBD_HOST_IP="${2:?}"; shift 2 ;;
        --export)          NBD_EXPORT="${2:?}"; shift 2 ;;
        --mtu)             NBD_MTU="${2:?}"; shift 2 ;;
        --mtu=*)           NBD_MTU="${1#--mtu=}"; shift ;;
        --ra)              NBD_RA="${2:?}"; shift 2 ;;
        --qd)              NBD_QD="${2:?}"; shift 2 ;;
        --conns)           NBD_CONNS="${2:?}"; shift 2 ;;
        --qmult)           NBD_QMULT="${2:?}"; shift 2 ;;
        --usb-func)        USB_FUNC="${2:?}"; shift 2 ;;
        --orchard-bin)     ORCHARD_BIN="${2:?}"; shift 2 ;;
        --orchard-data)    ORCHARD_DATA="${2:?}"; shift 2 ;;
        --log-dir)         LOG_DIR="${2:?}"; shift 2 ;;
        --extra-bootargs)  EXTRA_BOOTARGS="${2:?}"; shift 2 ;;
        -h|--help)         usage; exit 0 ;;
        *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ "$NBD_ONLY" -eq 1 && "$BOOT_ONLY" -eq 1 ]]; then
    echo "ERROR: --nbd-only and --boot-only are mutually exclusive." >&2
    exit 2
fi

if [[ "$NBD_MODE" == "cow-persist" && -z "$OVERLAY_FILE" && "$BOOT_ONLY" -eq 0 ]]; then
    echo "ERROR: cow-persist mode requires --persist <cowfile>." >&2
    exit 2
fi

if [[ -z "$NBD_CONNS" ]]; then
    if [[ "$NBD_MODE" == "rw" || "$NBD_MODE" == "cow-persist" ]]; then
        NBD_CONNS="1"
    else
        NBD_CONNS="2"
    fi
fi

# Validate MTU bounds before booting (f_ncm.c hard max_segment_size=8000 -> max MTU 7986)
if ! [[ "$NBD_MTU" =~ ^[0-9]+$ ]] || [[ "$NBD_MTU" -lt 576 ]]; then
    echo "ERROR: invalid --mtu '$NBD_MTU' (expected integer >= 576; e.g. 1500, 4096, 7986)" >&2
    exit 2
fi
if [[ "$USB_FUNC" == "ncm" && "$NBD_MTU" -gt 7986 ]]; then
    echo "WARNING: f_ncm max_segment_size is 8000 B (max MTU 7986); clamping --mtu $NBD_MTU -> 7986" >&2
    NBD_MTU="7986"
fi

# Locate Phase 5 artifacts
KERNEL="$PHASE5_DIR/zImage"
DTB="$PHASE5_DIR/s5l8942x-k93a.dtb"
INITRAMFS="$PHASE5_DIR/initramfs-phase5.cpio.gz"
NBD_SERVER="$PHASE5_DIR/k93a-nbd-server-c"
ROOTFS_IMG="$PHASE5_DIR/omarchy-a-armv7h-p5.img"

REQ_FILES=()
if [[ "$BOOT_ONLY" -eq 0 ]]; then
    REQ_FILES+=("$NBD_SERVER" "$ROOTFS_IMG")
fi
if [[ "$NBD_ONLY" -eq 0 ]]; then
    REQ_FILES+=("$KERNEL" "$DTB" "$INITRAMFS")
fi

missing=0
for f in "${REQ_FILES[@]}"; do
    if [[ ! -f "$f" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            echo "[hil-p5] NOTE (dry-run): artifact not yet staged: $f" >&2
        else
            echo "ERROR: required Phase 5 artifact missing: $f" >&2
            missing=1
        fi
    fi
done
if [[ "$missing" -ne 0 ]]; then
    exit 1
fi
if [[ "$BOOT_ONLY" -eq 0 && -f "$NBD_SERVER" && ! -x "$NBD_SERVER" ]]; then
    echo "ERROR: NBD server binary is not executable: $NBD_SERVER" >&2
    exit 1
fi

if [[ "$DO_VERIFY" -eq 1 ]]; then
    if [[ ! -f "$PHASE5_DIR/SHA256SUMS" ]]; then
        echo "ERROR: SHA256SUMS not found in $PHASE5_DIR" >&2
        exit 1
    fi
    echo "[hil-p5] Verifying SHA256SUMS in $PHASE5_DIR ..."
    (cd "$PHASE5_DIR" && sha256sum -c SHA256SUMS)
fi

# Auto-detect orchard CLI, data directory, and PTY wrapper (`script`) when booting
SCRIPT_BIN=""
if [[ "$NBD_ONLY" -eq 0 ]]; then
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    if [[ -z "$ORCHARD_BIN" ]]; then
        ORCHARD_BIN="$(command -v orchard || true)"
    fi
    if [[ -z "$ORCHARD_BIN" || ! -x "$ORCHARD_BIN" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            ORCHARD_BIN="orchard"
        else
            echo "ERROR: 'orchard' CLI not found in PATH or ~/.local/bin. Pass --orchard-bin <path>." >&2
            exit 1
        fi
    fi
    if [[ -z "$ORCHARD_DATA" ]]; then
        for cand in \
            "$HOME/work/orchard-k93a/orchard-k93a" \
            "$HOME/work/orchard-k93a/orchard" \
            "$HOME/orchard-k93a"; do
            if [[ -d "$cand/devices/k93a" ]]; then
                ORCHARD_DATA="$cand"
                break
            fi
        done
    fi
    if [[ -z "$ORCHARD_DATA" || ! -d "$ORCHARD_DATA" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            ORCHARD_DATA="${ORCHARD_DATA:-$HOME/work/orchard-k93a/orchard-k93a}"
        else
            echo "ERROR: orchard data directory not found. Pass --orchard-data <dir>." >&2
            exit 1
        fi
    fi
    SCRIPT_BIN="$(command -v script || true)"
    if [[ -z "$SCRIPT_BIN" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            SCRIPT_BIN="script"
        else
            echo "ERROR: 'script' (util-linux PTY wrapper) not found in PATH." >&2
            exit 1
        fi
    fi
fi

# Check whether TCP port is already in use (NEVER kill an existing running session!)
port_in_use() {
    local p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tlnH "sport = :$p" 2>/dev/null | grep -q .
    elif command -v lsof >/dev/null 2>&1; then
        lsof -iTCP:"$p" -sTCP:LISTEN -t >/dev/null 2>&1
    else
        python3 - "$p" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.settimeout(0.2)
    sys.exit(0 if s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)
finally:
    s.close()
PY
    fi
}

# Build kernel bootargs
BOOTARGS="earlycon=s3c6400,0x32500000 keep_bootcon lpj=5000000 root=/dev/ram0 rw rootwait panic=10 loglevel=7 apple_pmu_charger.armed=1"
BOOTARGS+=" nbdroot=${NBD_HOST_IP}:${NBD_PORT} nbdexport=${NBD_EXPORT} nbdmode=${NBD_MODE} nbdtimeout=${NBD_TIMEOUT}"
BOOTARGS+=" nbdmtu=${NBD_MTU} nbdra=${NBD_RA} nbdqd=${NBD_QD} nbdconns=${NBD_CONNS} nbdqmult=${NBD_QMULT}"
if [[ "$USB_FUNC" != "ncm" ]]; then
    BOOTARGS+=" k93a.usb_func=${USB_FUNC}"
fi
if [[ -n "$EXTRA_BOOTARGS" ]]; then
    BOOTARGS+=" ${EXTRA_BOOTARGS}"
fi

NBD_CMD=("$NBD_SERVER" "serve" "--host" "$NBD_BIND" "--port" "$NBD_PORT" "--export" "$NBD_EXPORT")
if [[ "$NBD_MODE" == "cow-persist" ]]; then
    NBD_CMD+=("--mode" "cow-persist" "--overlay-file" "$OVERLAY_FILE")
elif [[ "$NBD_MODE" == "rw" ]]; then
    NBD_CMD+=("--rw")
else
    NBD_CMD+=("--read-only")
fi
NBD_CMD+=("$ROOTFS_IMG")

# POSIX /bin/sh-safe single-quoting (avoids bash-only $'...' when script invokes /bin/sh -c)
sh_quote() {
    local s="$1"
    printf "'%s'" "${s//\'/\'\\\'\'}"
}

ORCHARD_CMD=()
ORCHARD_CMD_STR=""
if [[ "$NBD_ONLY" -eq 0 ]]; then
    ORCHARD_CMD=(
        "$ORCHARD_BIN" "--data" "$ORCHARD_DATA" "run"
        "--ibss"
        "--kernel" "$KERNEL"
        "--dtb" "$DTB"
        "--initramfs" "$INITRAMFS"
        "--bootargs" "$BOOTARGS"
        "--wait" "$ORCHARD_WAIT"
        "--timeout" "$ORCHARD_TIMEOUT"
    )
    for arg in "${ORCHARD_CMD[@]}"; do
        ORCHARD_CMD_STR+="$(sh_quote "$arg") "
    done
    ORCHARD_CMD_STR="${ORCHARD_CMD_STR% }"
fi

echo "========================================================================"
echo " Apple iPad2,4 (k93a) Phase 5 HIL Boot Launcher"
echo "========================================================================"
echo "  Stage dir : $PHASE5_DIR"
echo "  NBD mode  : $NBD_MODE (export=$NBD_EXPORT, port=$NBD_PORT, conns=$NBD_CONNS)"
if [[ "$NBD_MODE" == "cow-persist" ]]; then
    echo "  COW file  : $OVERLAY_FILE (base image immutable O_RDONLY)"
fi
echo "  NBD tune  : mtu=$NBD_MTU, ra=${NBD_RA}KB, qd=$NBD_QD, qmult=$NBD_QMULT, usb_func=$USB_FUNC"
if [[ "$NBD_MTU" -gt 1500 ]]; then
    echo "  DHCP opt26: initramfs advertises 'option mtu ${NBD_MTU}' (NetworkManager auto-MTU)"
fi
if [[ "$NBD_ONLY" -eq 0 ]]; then
    echo "  PTY wrap  : script -q -e -c ... (reliable auto-kDFU from iOS)"
    echo "  Bootargs  : $BOOTARGS"
fi
echo "  Safety    : ZERO internal iPad NAND writes; existing sessions untouched"
echo "========================================================================"

# Informational USB check (strictly read-only, never pokes sysfs/udev)
if command -v lsusb >/dev/null 2>&1; then
    APPLE_USB="$(lsusb -d 05ac: 2>/dev/null || true)"
    if [[ -n "$APPLE_USB" ]]; then
        echo "[hil-p5] Detected Apple USB device(s):"
        sed 's/^/  /' <<<"$APPLE_USB"
    else
        echo "[hil-p5] Note: no Apple USB device (05ac:*) currently visible on local bus."
    fi
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[hil-p5] DRY RUN — no processes started:"
    if [[ "$BOOT_ONLY" -eq 0 ]]; then
        printf '  NBD    :'; printf ' %q' "${NBD_CMD[@]}"; printf '\n'
    fi
    if [[ "$NBD_ONLY" -eq 0 ]]; then
        printf '  ORCHARD: %q -q -e -c %q /dev/null\n' "$SCRIPT_BIN" "$ORCHARD_CMD_STR"
    fi
    exit 0
fi

mkdir -p "$LOG_DIR"
TS="$(date -u '+%Y%m%d-%H%M%S')"
NBD_LOG="$LOG_DIR/hil-nbd-p5-${TS}.log"
BOOT_LOG="$LOG_DIR/hil-boot-p5-${TS}.log"

STARTED_NBD_PID=""
KEEP_NBD_ON_EXIT=0

cleanup() {
    if [[ -n "$STARTED_NBD_PID" && "$KEEP_NBD_ON_EXIT" -eq 0 ]]; then
        if kill -0 "$STARTED_NBD_PID" 2>/dev/null; then
            echo "[hil-p5] Stopping Phase 5 NBD server (PID $STARTED_NBD_PID) ..."
            kill "$STARTED_NBD_PID" 2>/dev/null || true
            wait "$STARTED_NBD_PID" 2>/dev/null || true
        fi
    fi
}
trap cleanup EXIT INT TERM

if [[ "$BOOT_ONLY" -eq 0 ]]; then
    if port_in_use "$NBD_PORT"; then
        echo "ERROR: TCP port $NBD_PORT is already in use (another NBD session is running)." >&2
        echo "       Refusing to kill or disrupt the existing session." >&2
        echo "       Either stop the previous NBD server once the old iPad session is powered off," >&2
        echo "       or pass --port <OTHER_PORT> (or --boot-only to reuse port $NBD_PORT)." >&2
        exit 1
    fi

    echo "[hil-p5] Starting Phase 5 NBD server (log: $NBD_LOG) ..."
    nohup "${NBD_CMD[@]}" >"$NBD_LOG" 2>&1 </dev/null &
    STARTED_NBD_PID=$!

    # Wait up to 5s for TCP port to listen
    ready=0
    for _ in $(seq 1 50); do
        if ! kill -0 "$STARTED_NBD_PID" 2>/dev/null; then
            echo "ERROR: k93a-nbd-server-c exited prematurely. Log:" >&2
            cat "$NBD_LOG" >&2 || true
            exit 1
        fi
        if port_in_use "$NBD_PORT"; then
            ready=1
            break
        fi
        sleep 0.1
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "ERROR: k93a-nbd-server-c did not listen on port $NBD_PORT in time." >&2
        cat "$NBD_LOG" >&2 || true
        exit 1
    fi
    echo "[hil-p5] NBD server listening on ${NBD_BIND}:${NBD_PORT} (PID ${STARTED_NBD_PID})"
else
    if ! port_in_use "$NBD_PORT"; then
        echo "WARNING: --boot-only requested, but nothing appears to be listening on port $NBD_PORT." >&2
    fi
fi

if [[ "$NBD_ONLY" -eq 1 ]]; then
    KEEP_NBD_ON_EXIT=1
    echo "[hil-p5] --nbd-only active. Server stays running in background:"
    echo "  PID : $STARTED_NBD_PID"
    echo "  Log : $NBD_LOG"
    echo "  Stop: kill $STARTED_NBD_PID"
    exit 0
fi

echo "[hil-p5] Launching orchard run --ibss inside PTY via script -q -e -c (log: $BOOT_LOG) ..."
if [[ "$NBD_MTU" -gt 1500 ]]; then
    echo "[hil-p5] Note: MTU=${NBD_MTU} requested. Phase 5 initramfs sends DHCP Option 26 ('option mtu ${NBD_MTU}')"
    echo "         so Linux NetworkManager auto-configures the CDC NCM link with zero sudo."
    echo "         (Manual fallback if not using NetworkManager: sudo ip link set dev <usb-ncm-iface> mtu ${NBD_MTU})"
fi

# Keep our NBD server running even if orchard returns early (the iPad may already be
# booted into Linux and actively mounting /dev/nbd0!).
KEEP_NBD_ON_EXIT=1

set +e
"$SCRIPT_BIN" -q -e -c "$ORCHARD_CMD_STR" "$BOOT_LOG"
ORCHARD_RC=$?
set -e

echo ""
echo "========================================================================"
if [[ "$ORCHARD_RC" -eq 0 ]]; then
    echo "[hil-p5] orchard run completed cleanly (exit 0)."
else
    echo "[hil-p5] orchard run exited with code ${ORCHARD_RC} (see $BOOT_LOG)."
    echo "         Keeping Phase 5 NBD server alive in case the iPad is already booting Linux."
fi
if [[ -n "$STARTED_NBD_PID" ]]; then
    echo "  NBD server PID : $STARTED_NBD_PID (log: $NBD_LOG)"
    if [[ "$NBD_MODE" == "cow-persist" ]]; then
        echo "  COW overlay    : $OVERLAY_FILE (base image untouched)"
    fi
    echo "  SSH into iPad  : ssh tablet@172.16.42.1"
    echo "  Clean shutdown : ssh tablet@172.16.42.1 'sudo poweroff' && kill $STARTED_NBD_PID"
fi
echo "========================================================================"

if [[ "$FOREGROUND_NBD" -eq 1 && -n "$STARTED_NBD_PID" ]]; then
    KEEP_NBD_ON_EXIT=0
    echo "[hil-p5] --foreground-nbd: press Ctrl-C after iPad poweroff to stop NBD server (PID $STARTED_NBD_PID)..."
    wait "$STARTED_NBD_PID" || true
fi

exit "$ORCHARD_RC"
