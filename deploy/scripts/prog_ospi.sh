#!/usr/bin/env bash
#
# Copyright (c) 2026 Advanced Micro Devices, Inc. All rights reserved.
#
# prog_ospi.sh -- program Versal OSPI on V80 and Embedded+ from Vivado Lab.
#
# The positional file is the OSPI image, ospi.bin. It contains the boot image
# and the flash partition table, and it is written to OSPI at address 0.
# The script loads bin/BOOT_<board>_jtaguart.bin over JTAG, copies the OSPI
# image to DRAM, and runs U-Boot "sf update", which erases and programs that
# range. It then reads the range back and compares it. The JTAG U-Boot file
# sits next to this script and is selected by -d. If it is missing, the
# script downloads it.
#
# The host needs xsdb, nc, and python3. hw_server must already be running.
# --url is optional. With no --url, xsdb uses the local hw_server. A host
# name is enough; the port defaults to 3121. V80 and Embedded+ use the same
# JTAG path.
#   --url <hostname>        -> tcp:<hostname>:3121
#   --url <hostname>:<port> -> tcp:<hostname>:<port>
#
# On a host with one board, -s is optional. With several boards it
# is required. List the board serials with -l. A board opened
# by another hw_server is not listed.
#
# The readback compare always runs. --verify-only compares OSPI with the
# image and does not write.
#
# After a successful run the BOOT_MODE_USER alternate-boot field is set back
# to OSPI. The script selects the PMC and resets it so the boot ROM starts
# the OSPI image.
#
# USAGE
#   ./prog_ospi.sh <ospi.bin> -d <board>
#                              [--url host] [-s serial]
#                              [--verify-only] [--verbose]
#   ./prog_ospi.sh -l [--url host]
#   ./prog_ospi.sh --switch-jtag [-s serial] [--url host]
#   ./prog_ospi.sh --boot-ospi   [-s serial] [--url host]
#
#   <ospi.bin>      boot image and flash partition table, written at address 0
#   -d              v80, embplus
#   -s              board serial, without the extra hw_server character.
#                   The serial with that character is also accepted.
#   -l              print board serial and board name, then exit
#   --switch-jtag   set the board to JTAG boot mode and reset, then exit
#   --boot-ospi     set the board to OSPI boot mode and reset, then exit
#   --verify-only   compare OSPI with ospi.bin; do not write
#   --verbose       print UART and xsdb traffic
#
# --switch-jtag and --boot-ospi only flip the PMC boot-mode register and
# reset; they load no image, so -d is not used. The register path is the
# same for V80 and Embedded+.
#
# Examples
#   ./prog_ospi.sh ospi.bin -d v80
#   ./prog_ospi.sh ospi.bin -d v80 -s XFL13T1J3FHH
#   ./prog_ospi.sh ospi.bin -d embplus
#   ./prog_ospi.sh -l
#   ./prog_ospi.sh --switch-jtag -s XFL13T1J3FHH
#   ./prog_ospi.sh --boot-ospi   -s XFL13T1J3FHH

set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Settings

DOWNLOAD_ADDR="0x30000000"
VERIFY_ADDR="0x40000000"
SPI_DMA_BUSY="f1011808"
SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
BOOT_IMAGE_URL="https://github.com/Xilinx/embpf-bootfw-update-tool/releases/download/v7.3/bin.zip"

usage() {
    awk 'NR>=3 && /^set -Eeuo/ {exit} NR>=3 {sub(/^# ?/, ""); print}' "$0"
    exit 2
}

die() {
    printf 'prog_ospi: %s\n' "$*" >&2
    exit 1
}

log() {
    printf 'prog_ospi: %s\n' "$*"
}

vlog() {
    [[ "$VERBOSE" -eq 1 ]] && log "$*" || true
}

# ---------------------------------------------------------------------------
# XSDB

find_xsdb() {
    if [[ -n "${XSDB:-}" && -x "$XSDB" ]]; then
        return 0
    fi
    if command -v xsdb >/dev/null 2>&1; then
        XSDB=$(command -v xsdb)
        return 0
    fi
    local c
    shopt -s nullglob
    for c in /tools/*/Vivado_Lab/bin/xsdb /tools/*/Vivado/bin/xsdb \
             /opt/*/Vivado_Lab/bin/xsdb; do
        if [[ -x "$c" ]]; then
            XSDB=$c
            shopt -u nullglob
            return 0
        fi
    done
    shopt -u nullglob
    die "xsdb not found. Add Vivado Lab xsdb to PATH."
}

normalize_url() {
    local input="${1:-}" host port
    input="${input#tcp:}"
    if [[ -z "$input" || "$input" == "local" ]]; then
        URL_ARG="local"
        return 0
    fi
    host="${input%%:*}"
    if [[ "$input" == *:* ]]; then
        port="${input#*:}"
    else
        port="3121"
    fi
    [[ -n "$host" && -n "$port" ]] || die "invalid --url"
    [[ "$host" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid --url host: $host"
    [[ "$port" =~ ^[0-9]+$ ]] || die "invalid --url port: $port"
    URL_ARG="tcp:${host}:${port}"
}

# Temporary XSDB dispatcher. Arguments after the operation are hw_server, cable,
# then operation-specific values. list_cables prints CABLE rows.
write_helpers() {
    {
        cat <<'EOF'
# --- Shared target selection and cable inventory -------------------------
namespace eval ::jtag_target {
    variable cable_serial ""
}

proc set_cable_serial {serial} {
    if {$serial ne "" && ![regexp {^[A-Za-z0-9._:-]+$} $serial]} {
        error "invalid board serial: $serial"
    }
    set ::jtag_target::cable_serial $serial
}

proc select_target {name_pattern} {
    set serial $::jtag_target::cable_serial
    set filter "name =~ \"$name_pattern\""
    if {$serial ne ""} {
        append filter " && jtag_cable_name =~ \"*$serial*\""
    }
    targets -set -nocase -filter $filter
}

proc ::jtag_target::wait_for {bad command} {
    for {set retry 0} {$retry < 25} {incr retry} {
        set output ""
        catch {set output [uplevel 1 $command]}
        if {[string first $bad $output] < 0} { return }
        after 100
    }
}

proc jtag_ready {hw_server} {
    after 1000
    if {$hw_server eq "" || $hw_server eq "local"} {
        connect
    } else {
        connect -url $hw_server
    }
    ::jtag_target::wait_for closed {jtag targets}
    ::jtag_target::wait_for Cannot {targets}
}

proc open_jtag {hw_server serial} {
    set_cable_serial [expr {$serial eq "none" ? "" : $serial}]
    jtag_ready $hw_server
}

proc quiet_plm {} {
    if {[catch {plm set-log-level 0} message]} {
        puts stderr "WARNING: could not set PLM log level ($message); continuing"
    }
}

# hw_server adds one FT4232H channel letter to the manufacturing serial.
proc ::jtag_target::manufacturing_serial {cable_serial} {
    if {$cable_serial eq "" || $cable_serial eq "-" || [string length $cable_serial] < 2} {
        return $cable_serial
    }
    return [string range $cable_serial 0 end-1]
}

# Returns a list of cable rows {serial name}. A dash is the
# machine-readable empty value.
proc ::jtag_target::inventory {hw_server} {
    jtag_ready $hw_server

    set cables {}
    foreach target [jtag targets -target-properties] {
        if {[dict get $target level] != 0} { continue }
        set name [expr {[dict exists $target jtag_cable_name] ?
            [dict get $target jtag_cable_name] : [dict get $target name]}]
        set serial [expr {[dict exists $target jtag_cable_serial] ?
            [dict get $target jtag_cable_serial] : "-"}]
        lappend cables [list [manufacturing_serial $serial] $name]
    }
    disconnect
    return $cables
}

# Machine-readable rows consumed by the bash side of this script.
proc list_cables {hw_server} {
    foreach row [::jtag_target::inventory $hw_server] {
        puts "CABLE\t[join $row \t]"
    }
}
# --- End shared block ----------------------------------------------------

proc select_application_cpu {} {
    if {[catch {select_target "Cortex-A72* #0*"}]} {
        if {[catch {select_target "Cortex-A78* #0.0*"}]} {
            puts "ERROR: Could not find a suitable Cortex-A72 or A78 core"
            exit 1
        }
    }
}

proc run_uart {url cable} {
    open_jtag $url $cable
    select_application_cpu
    puts [jtagterminal -start -socket]
    flush stdout
    vwait forever
}

proc run_jtag_boot {url cable image} {
    open_jtag $url $cable
    select_target "Versal*"
    puts "Switching to jtag boot mode"
    mwr -force 0xf1120000 0xffbff
    mwr -force 0xf1260200 0x0100
    mwr -force 0xF1110004 0x0
    mwr -force 0xF1260138 0
    mwr -force 0xF1260320 0x77
    rst -system
    after 1000
    puts stderr "programming device with jtag boot files to start u-boot"
    select_target "PMC"
    device program $image
    select_target "Versal*"
    quiet_plm
    con
    disconnect
    puts "Jtag boot finished, u-boot should be started"
}

proc run_download {url cable path address} {
    open_jtag $url $cable
    select_target "Versal*"
    after 2000
    puts stderr "downloading OSPI image to DDR"
    quiet_plm
    dow -force -data $path $address
    puts "content download to DDR finished"
    disconnect
}

proc run_ospi_boot {url cable} {
    open_jtag $url $cable
    puts "Switching to OSPI boot mode"
    select_target "Versal*"
    # Clear isolation that jtag boot set to 0xffbff; leaving it isolates the APU
    # and starves the RPU of LPD after reset. The PLM re-inits it on OSPI boot.
    mwr -force 0xf1120000 0x0
    mwr -force 0xf1260200 0x08100
    mwr -force 0xf1110004 0x0
    mwr -force 0xf1260138 0
    set mode [expr 0x[lindex [regexp -all -inline {[0-9a-fA-F]{8}} \
        [mrd -force 0xf1260200]] end]]
    if { !($mode & 0x100) || (($mode >> 12) & 0xf) != 0x8 } {
        error [format \
            "BOOT_MODE_USER reads 0x%08x, expected use_alt=1 alt_boot_mode=0x8 (OSPI)" \
            $mode]
    }
    select_target "PMC"
    rst
    puts "OSPI boot started"
    disconnect
}

proc run_jtag_switch {url cable} {
    open_jtag $url $cable
    puts "Switching to JTAG boot mode"
    select_target "Versal*"
    # JTAG mode is use_alt=1, alt_boot_mode=0. Isolation is left alone; forcing
    # 0xffbff would leave the APU isolated after reset.
    mwr -force 0xf1260200 0x0100
    mwr -force 0xf1110004 0x0
    set mode [expr 0x[lindex [regexp -all -inline {[0-9a-fA-F]{8}} \
        [mrd -force 0xf1260200]] end]]
    if { !($mode & 0x100) || (($mode >> 12) & 0xf) != 0x0 } {
        error [format \
            "BOOT_MODE_USER reads 0x%08x, expected use_alt=1 alt_boot_mode=0x0 (JTAG)" \
            $mode]
    }
    select_target "PMC"
    rst
    puts "JTAG boot mode set"
    disconnect
}

set op [lindex $argv 0]
set url [lindex $argv 1]
set cable [lindex $argv 2]
switch -- $op {
    list     { list_cables $url }
    uart     { run_uart $url $cable }
    boot     { run_jtag_boot $url $cable [lindex $argv 3] }
    download { run_download $url $cable [lindex $argv 3] [lindex $argv 4] }
    ospi     { run_ospi_boot $url $cable }
    jtagmode { run_jtag_switch $url $cable }
    default {
        puts stderr "unknown flash op: $op"
        exit 1
    }
}
exit 0
EOF
    } >"$TMPDIR/flash.tcl"

    cat >"$TMPDIR/uartline.py" <<'PY'
import os, select, sys, time
op, timeout, path = sys.argv[1:]
flags = os.O_RDONLY | (os.O_NONBLOCK if op == "drain" else 0)
fd = os.open(path, flags)
end = time.monotonic() + float(timeout)
buf = bytearray()
while True:
    remain = end - time.monotonic()
    if remain <= 0:
        sys.exit(0 if op == "drain" else 1)
    wait = min(0.05, remain) if op == "drain" else remain
    if not select.select([fd], [], [], wait)[0]:
        sys.exit(0 if op == "drain" else 1)
    chunk = os.read(fd, 4096 if op == "drain" else 1)
    if not chunk or op == "drain":
        if not chunk:
            sys.exit(0 if op == "drain" else 1)
        continue
    if chunk in (b"\n", b"\r"):
        break
    buf.extend(chunk)
sys.stdout.buffer.write(buf)
PY
}

run_xsdb() {
    local pattern="$1" timeout="$2"
    shift 2
    local -a xsdb=("$XSDB" -interactive "$@") tr=(tr '\r' '\n')
    if command -v stdbuf >/dev/null 2>&1; then
        xsdb=(stdbuf -oL "$XSDB" -interactive "$@")
        tr=(stdbuf -oL tr '\r' '\n')
    fi
    if [[ "$VERBOSE" -eq 1 ]]; then
        printf 'prog_ospi: xsdb' >&2
        printf ' %q' "$@" >&2
        printf '\n' >&2
    fi
    match_stream xsdb "$pattern" "$timeout" < <("${xsdb[@]}" </dev/null | "${tr[@]}")
}

# ---------------------------------------------------------------------------
# Boards

load_cables() {
    local out line serial name
    if ! out=$("$XSDB" "$TMPDIR/flash.tcl" list "$URL_ARG" 2>&1); then
        printf '%s\n' "$out" >&2
        die "could not list boards"
    fi
    CABLE_SERIALS=()
    CABLE_NAMES=()
    while IFS= read -r line; do
        line="${line//$'\r'/}"
        if [[ "$line" == CABLE$'\t'* ]]; then
            line="${line#CABLE$'\t'}"
            serial="${line%%$'\t'*}"
            name="${line#*$'\t'}"
            CABLE_SERIALS+=("$serial")
            CABLE_NAMES+=("$name")
        fi
    done <<<"$out"
}

print_cables() {
    local i serial sw=6
    local -a rows=("$@") s=() n=()
    [[ $# -eq 0 ]] && rows=("${!CABLE_SERIALS[@]}")
    for i in "${rows[@]}"; do
        serial="${CABLE_SERIALS[$i]}"
        [[ "$serial" == "-" ]] && serial=""
        s+=("$serial")
        n+=("${CABLE_NAMES[$i]}")
        if (( ${#serial} > sw )); then sw=${#serial}; fi
    done
    printf '%-*s  %s\n' "$sw" SERIAL BOARD
    for i in "${!s[@]}"; do
        printf '%-*s  %s\n' "$sw" "${s[$i]}" "${n[$i]}"
    done
}

die_no_cables() {
    die "no boards found. Is hw_server running, and is the board connected? A board opened by another hw_server is hidden."
}

log_cable() {
    local name=$1 serial=$2
    if [[ -n "$serial" && "$serial" != "-" ]]; then
        log "board $name (serial $serial)"
    else
        log "board $name"
    fi
}

select_board() {
    local n i idx serial name
    local -a matches=()
    n=${#CABLE_SERIALS[@]}
    if [[ "$n" -eq 0 ]]; then
        die_no_cables
    fi
    if [[ -z "$CABLE" ]]; then
        if [[ "$n" -ne 1 ]]; then
            print_cables >&2
            die "this host has $n boards. Pass -s <board serial> to select one."
        fi
        CABLE_ARG="none"
        log_cable "${CABLE_NAMES[0]}" "${CABLE_SERIALS[0]}"
        return 0
    fi
    local want="${CABLE%?}"
    for i in "${!CABLE_SERIALS[@]}"; do
        serial="${CABLE_SERIALS[$i]}"
        # The printed board serial omits the channel letter. -s may include it.
        if [[ "$serial" == "$CABLE" || "$serial" == "$want" || "$serial" == *"$CABLE"* ||
              "${CABLE_NAMES[$i]}" == *"$CABLE"* ]]; then
            matches+=("$i")
        fi
    done
    if [[ "${#matches[@]}" -eq 0 ]]; then
        print_cables >&2
        die "no board serial matches '$CABLE'"
    fi
    if [[ "${#matches[@]}" -ne 1 ]]; then
        print_cables "${matches[@]}" >&2
        die "'$CABLE' matches ${#matches[@]} boards. Pass a board serial that matches one board."
    fi
    idx="${matches[0]}"
    serial="${CABLE_SERIALS[$idx]}"
    name="${CABLE_NAMES[$idx]}"
    if [[ -n "$serial" && "$serial" != "-" ]]; then
        CABLE_ARG="$serial"
    else
        CABLE_ARG="$name"
    fi
    log_cable "$name" "$serial"
}

# ---------------------------------------------------------------------------
# Boot image

fetch() {
    local dest=$1 url=$2
    if command -v wget >/dev/null 2>&1; then
        wget -O "$dest" "$url"
    elif command -v curl >/dev/null 2>&1; then
        curl -fsSL -o "$dest" "$url"
    else
        return 127
    fi
}

# Board name selects BOOT_<board>_jtaguart.bin.
ensure_jtag_uboot() {
    local candidate zip
    for candidate in \
        "${SCRIPT_DIR}/bin/BOOT_${BOARD}_jtaguart.bin" \
        "${SCRIPT_DIR}/embpf-bootfw-update-tool/bin/BOOT_${BOARD}_jtaguart.bin"
    do
        if [[ -f "$candidate" ]]; then
            BOOT_IMAGE=$candidate
            return 0
        fi
    done
    BOOT_IMAGE="${SCRIPT_DIR}/bin/BOOT_${BOARD}_jtaguart.bin"
    log "JTAG U-Boot for $BOARD is not installed; downloading the v7.3 release"
    command -v unzip >/dev/null 2>&1 || die "unzip is required to install the JTAG U-Boot"
    zip=$(mktemp)
    fetch "$zip" "$BOOT_IMAGE_URL" || { rm -f "$zip"; die "could not download $BOOT_IMAGE_URL"; }
    unzip -o "$zip" -d "$SCRIPT_DIR" >/dev/null || { rm -f "$zip"; die "could not unpack the JTAG U-Boot release"; }
    rm -f "$zip"
    [[ -f "$BOOT_IMAGE" ]] || die "the release zip did not contain bin/BOOT_${BOARD}_jtaguart.bin"
}

payload_size() {
    local raw
    raw=$(stat -c '%s' "$BIN")
    [[ "$raw" =~ ^[0-9]+$ && "$raw" -gt 0 ]] || die "could not determine OSPI image size"
    if [[ "$raw" -gt $((0x10000000)) ]]; then
        die "OSPI image is larger than 256MB and does not fit the DDR windows"
    fi
    PAYLOAD_SIZE=$raw
    printf -v SIZE_HEX '0x%x' "$PAYLOAD_SIZE"
    log "OSPI image size $SIZE_HEX"
}

# ---------------------------------------------------------------------------
# UART
#
# Bash 5.0 read -t misses bytes that arrive on this pipe. Python waits on the
# same pipe and returns one line. The pipe stays open in this shell.

send_uart() {
    printf '%s\n' "$1" >&"$UART_OUT"
    vlog "uart << $1"
}

read_uart_line() {
    local timeout="$1"
    if ! UART_LINE=$(python3 "$TMPDIR/uartline.py" line "$timeout" "/proc/$$/fd/$UART_IN"); then
        printf 'prog_ospi: timed out after %s seconds waiting for the JTAG UART\n' "$timeout" >&2
        return 1
    fi
}

note_flash_size() {
    local line="$1" n
    [[ "$line" == *"SF: Detected"* ]] || return 0
    n=$(printf '%s\n' "$line" | awk '{for (i = 1; i <= NF; i++) if ($i == "total") print $(i + 1)}')
    if [[ "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]]; then
        printf -v FLASH_SIZE_HEX '0x%X' $((n * 1024 * 1024))
    fi
}

# iosource is "term" (JTAG UART) or "xsdb". pattern is a literal substring,
# except "^DONE", which matches a line that is exactly DONE.
match_stream() {
    local iosource="$1" pattern="$2" timeout="$3" line val expected actual
    while true; do
        if [[ "$iosource" == "term" ]]; then
            read_uart_line "$timeout" || return 1
            line=$UART_LINE
        elif ! IFS= read -r -t "$timeout" line; then
            printf 'prog_ospi: no response from xsdb within %s seconds (it may have exited)\n' "$timeout" >&2
            return 1
        fi

        if [[ "$VERBOSE" -eq 1 ]]; then
            printf 'received on %s: %s\n' "$iosource" "$line"
        elif [[ "$line" =~ (^|[[:space:]])([0-9]+)%([[:space:]]|$) ]]; then
            val="${BASH_REMATCH[2]}"
            printf '\rprog_ospi: %3d%%' "$val" >&2
            if [[ "$val" -eq 100 ]]; then
                printf '\n' >&2
            fi
        fi

        if [[ "$line" =~ [Cc][Rr][Cc][Ss]?[[:space:]]*==[[:space:]]*(0x[0-9A-Fa-f]+)[[:space:]]*/[[:space:]]*(0x[0-9A-Fa-f]+) ]]; then
            expected="${BASH_REMATCH[1]}"
            actual="${BASH_REMATCH[2]}"
            if [[ "${expected,,}" != "${actual,,}" ]]; then
                printf 'prog_ospi: CRC mismatch, expected %s actual %s\n' "$expected" "$actual" >&2
                return 1
            fi
        fi

        note_flash_size "$line"

        if [[ "$line" == *"Attempted to modify a protected sector"* ]]; then
            printf 'prog_ospi: flash is locked and cannot be modified\n' >&2
            return 1
        fi
        if [[ "$line" == *"!= byte at"* && "$line" != *"$SPI_DMA_BUSY"* ]]; then
            printf 'prog_ospi: verification mismatch: %s\n' "$line" >&2
            return 1
        fi

        if [[ "$pattern" == "^DONE" ]]; then
            [[ "$line" == "DONE" ]] && return 0
        elif [[ "$line" == *"$pattern"* ]]; then
            return 0
        fi
    done
}

expect_uart() {
    send_uart "$1"
    match_stream term "$2" "$3" || die "$4"
}

start_uart() {
    local rt=0 sock=""
    "$XSDB" "$TMPDIR/flash.tcl" uart "$URL_ARG" "$CABLE_ARG" \
        </dev/null >"$TMPDIR/uart.out" 2>"$TMPDIR/uart.err" &
    UART_PID=$!
    while [[ "$rt" -lt 10 ]]; do
        if [[ -s "$TMPDIR/uart.out" ]]; then
            sock=$(tr -d '\r' <"$TMPDIR/uart.out" | grep -oE '[0-9]+' | tail -n 1) || true
        fi
        if [[ -n "$sock" ]]; then
            UART_SOCK=$sock
            vlog "JTAG UART socket $UART_SOCK"
            return 0
        fi
        if ! kill -0 "$UART_PID" 2>/dev/null; then
            break
        fi
        sleep 1
        rt=$((rt + 1))
    done
    cat "$TMPDIR/uart.out" "$TMPDIR/uart.err" >&2 || true
    die "could not start the JTAG UART"
}

connect_uart() {
    command -v nc >/dev/null 2>&1 || die "nc is required to reach the JTAG UART"
    command -v python3 >/dev/null 2>&1 || die "python3 is required to read the JTAG UART"
    coproc UARTNC { nc localhost "$UART_SOCK"; }
    NC_STARTED=1
    # Duplicate the coproc pipes. Later command substitutions cannot see the
    # original coproc descriptors.
    exec {UART_IN}<&"${UARTNC[0]}" {UART_OUT}>&"${UARTNC[1]}"
    python3 "$TMPDIR/uartline.py" drain 0.2 "/proc/$$/fd/$UART_IN" || true
}

stop_clients() {
    if [[ "$NC_STARTED" -eq 1 ]]; then
        if [[ -n "${UARTNC_PID:-}" ]]; then
            kill "$UARTNC_PID" 2>/dev/null || true
            wait "$UARTNC_PID" 2>/dev/null || true
        fi
        [[ -n "${UART_IN:-}" ]]  && exec {UART_IN}<&-  || true
        [[ -n "${UART_OUT:-}" ]] && exec {UART_OUT}>&- || true
        UART_IN=""
        UART_OUT=""
        NC_STARTED=0
    fi
    if [[ -n "$UART_PID" ]]; then
        kill "$UART_PID" 2>/dev/null || true
        wait "$UART_PID" 2>/dev/null || true
        UART_PID=""
    fi
}

# ---------------------------------------------------------------------------
# Flash and OSPI restore

program_ospi() {
    log "probe"
    expect_uart "sf probe 0x0 0x0 0x0" "SF: Detected" 10 "OSPI probe failed"
    [[ -n "$FLASH_SIZE_HEX" ]] || die "sf probe did not report an OSPI size"
    vlog "flash size $FLASH_SIZE_HEX"
    if [[ "$PAYLOAD_SIZE" -gt $((FLASH_SIZE_HEX)) ]]; then
        die "OSPI image size $SIZE_HEX extends past the detected OSPI ($FLASH_SIZE_HEX)"
    fi

    if [[ "$VERIFY_ONLY" -eq 0 ]]; then
        log "erase and program"
        expect_uart "sf update $DOWNLOAD_ADDR 0x0 $SIZE_HEX" "written" 20 "OSPI program failed"
        log "OSPI written"
    fi

    log "verify"
    expect_uart "sf read $VERIFY_ADDR 0x0 $SIZE_HEX" "OK" 480 "OSPI readback failed"
    send_uart "mw 10000 00 1"
    expect_uart "cmp.b $SPI_DMA_BUSY 10000 1; while itest \$? != 0; do sleep 1; cmp.b $SPI_DMA_BUSY 10000 1; done; echo DONE" \
        "^DONE" 120 "OSPI DMA did not finish"
    expect_uart "cmp.b $VERIFY_ADDR $DOWNLOAD_ADDR $SIZE_HEX" "were the same" 120 "verification failed"
}

restore_ospi() {
    local out rc=0
    if ! out=$("$XSDB" "$TMPDIR/flash.tcl" ospi "$URL_ARG" "$CABLE_ARG" 2>&1); then
        rc=1
    fi
    if [[ "$VERBOSE" -eq 1 || "$rc" -ne 0 || "$out" != *"OSPI boot started"* ]]; then
        printf '%s\n' "$out" >&2
    fi
    [[ "$rc" -eq 0 && "$out" == *"OSPI boot started"* ]]
}

switch_jtag() {
    local out rc=0
    if ! out=$("$XSDB" "$TMPDIR/flash.tcl" jtagmode "$URL_ARG" "$CABLE_ARG" 2>&1); then
        rc=1
    fi
    if [[ "$VERBOSE" -eq 1 || "$rc" -ne 0 || "$out" != *"JTAG boot mode set"* ]]; then
        printf '%s\n' "$out" >&2
    fi
    [[ "$rc" -eq 0 && "$out" == *"JTAG boot mode set"* ]]
}

cleanup() {
    trap - EXIT
    set +e
    stop_clients
    if [[ "$BOOTED" -eq 1 && "$RESTORED" -eq 0 && -n "${TMPDIR:-}" ]]; then
        printf 'prog_ospi: restoring OSPI boot after a failed run\n' >&2
        restore_ospi || printf 'prog_ospi: WARNING: OSPI boot was not restored. The card may remain in JTAG boot mode.\n' >&2
    fi
    if [[ -n "${TMPDIR:-}" && -d "$TMPDIR" ]]; then
        rm -rf "$TMPDIR"
    fi
    if [[ -n "${STTY_SAVED:-}" ]]; then
        stty "$STTY_SAVED" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Main

parse_args() {
    need_value() {
        [[ $# -ge 2 && -n "${2:-}" && "${2}" != -* ]] || die "$1 needs a value"
    }
    BIN=""
    BOARD=""
    URL_INPUT=""
    CABLE=""
    VERIFY_ONLY=0
    VERBOSE=0
    ACTION="flash"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) usage ;;
            -d)              need_value "$@"; BOARD="$2";     shift 2 ;;
            --url)           need_value "$@"; URL_INPUT="$2"; shift 2 ;;
            -s)              need_value "$@"; CABLE="$2";     shift 2 ;;
            -l)              ACTION="list";                   shift   ;;
            --switch-jtag)   ACTION="switch-jtag";            shift   ;;
            --boot-ospi)     ACTION="boot-ospi";              shift   ;;
            --verify-only)   VERIFY_ONLY=1;                   shift   ;;
            --verbose)       VERBOSE=1;                       shift   ;;
            -*) die "unknown option: $1"                              ;;
            *)
                if [[ -z "$BIN" ]]; then
                    BIN="$1"
                    shift
                else
                    die "unexpected argument: $1"
                fi
                ;;
        esac
    done
    [[ -z "$CABLE" || "$CABLE" =~ ^[A-Za-z0-9._:-]+$ ]] || die "invalid -s: $CABLE"
    normalize_url "$URL_INPUT"
    # list and the boot-mode switches take no image and no -d; they only read
    # cables or flip the PMC boot-mode register.
    if [[ "$ACTION" != "flash" ]]; then
       [[ -z "$BIN" ]]   || die "$ACTION takes no image argument"
       [[ -z "$BOARD" ]] || die "$ACTION does not use -d"
        return 0
    fi
    [[ -n "$BIN" && -n "$BOARD" ]] || usage
    [[ "$BOARD" == v80 || "$BOARD" == embplus ]] || die "unknown -d: $BOARD (v80 or embplus)"
    if [[ -L "$BIN" ]]; then
        BIN=$(readlink -f "$BIN")
    fi
    [[ -f "$BIN" ]] || die "OSPI image not found: $BIN"
}

main() {
    parse_args "$@"
    if [[ "$ACTION" == "flash" ]]; then
        ensure_jtag_uboot
    fi
    find_xsdb

    BOOTED=0
    RESTORED=0
    UART_PID=""
    NC_STARTED=0
    UART_IN=""
    UART_OUT=""
    UART_LINE=""
    CABLE_ARG="none"
    FLASH_SIZE_HEX=""
    PAYLOAD_SIZE=0
    SIZE_HEX="0x0"
    UART_SOCK=""
    TMPDIR=""
    STTY_SAVED=""
    if [[ -t 0 ]]; then
        STTY_SAVED=$(stty -g 2>/dev/null || true)
    fi
    trap cleanup EXIT
    TMPDIR=$(mktemp -d)
    write_helpers

    load_cables
    if [[ "$ACTION" == "list" ]]; then
        if [[ ${#CABLE_SERIALS[@]} -eq 0 ]]; then
            die_no_cables
        fi
        print_cables
        exit 0
    fi
    select_board

    case "$ACTION" in
        switch-jtag)
            log "switch to JTAG boot mode"
            switch_jtag || die "could not switch to JTAG boot mode"
            log "JTAG boot mode set."
            exit 0
            ;;
        boot-ospi)
            log "boot from OSPI"
            restore_ospi || die "could not start OSPI boot"
            log "OSPI boot started."
            exit 0
            ;;
    esac

    payload_size

    if [[ "$VERIFY_ONLY" -eq 1 ]]; then
        log "verify only"
    else
        log "program"
    fi
    log "  board      $BOARD"
    log "  ospi       $BIN"
    log "  jtag uboot $BOOT_IMAGE"
    if [[ "$URL_ARG" == "local" ]]; then
        log "  jtag       local hw_server"
    else
        log "  jtag       $URL_ARG"
    fi

    log "jtag uart"
    start_uart
    connect_uart

    BOOTED=1
    log "jtag boot"
    run_xsdb "finished" 120 "$TMPDIR/flash.tcl" boot "$URL_ARG" "$CABLE_ARG" "$BOOT_IMAGE" \
        || die "JTAG boot failed"
    sleep 2
    for _ in 1 2 3; do
        send_uart " "
        sleep 1
    done

    log "download"
    run_xsdb "finished" 120 "$TMPDIR/flash.tcl" download "$URL_ARG" "$CABLE_ARG" "$BIN" "$DOWNLOAD_ADDR" \
        || die "DDR download failed"

    program_ospi

    stop_clients
    log "boot from OSPI"
    if restore_ospi; then
        log "OSPI boot started."
    else
        printf 'prog_ospi: WARNING: could not start OSPI boot. The flash operation finished, but the card may remain in JTAG boot mode.\n' >&2
    fi
    RESTORED=1

    if [[ "$VERIFY_ONLY" -eq 1 ]]; then
        log "verification successful"
    else
        log "write verified"
    fi
}

main "$@"
