#!/usr/bin/env bash

set -euo pipefail
IFS=$'\n\t'

# === Configuration ===
# Replace the values below with those from your Klipper config files

# HOST MCU (mainboard)
# UUID: from printer.cfg -> [mcu]
HOSTUUID=''                  # example: '4bc297a772bc'
HOSTSERIAL='/dev/ttyACM0'    # Fallback serial path, used if no Katapult device is found under /dev/serial/by-id

# TOOLHEAD MCU
# UUID: from printer.cfg -> [mcu extruder_mcu]
TOOLHEADUUID=''              # example: '2455eaeda160'

# CHAMBER MCU (optional)
# UUID: from chamber_hot.cfg -> [mcu hot_mcu]
CHAMBERUUID=''               # example: '2d17deb0ba01'

# Paths
KLIPPER_DIR="$HOME/klipper"
KATAPULT_FLASHTOOL="$HOME/katapult/scripts/flashtool.py"

# Colors
MAGENTA=$'\e[35m'
YELLOW=$'\e[33m'
RED=$'\e[31m'
CYAN=$'\e[36m'
NC=$'\e[0m'

info(){    echo -e "${YELLOW}[INFO]${NC} $*"; }
warn(){    echo -e "${RED}[WARN]${NC} $*"; }
success(){ echo -e "${MAGENTA}[OK]${NC} $*"; }
fatal(){   warn "$*"; sleep 2; exit 1; }

prompt_enter_or_q(){
    local prompt_text="$1"
    local input
    while true; do
        read -r -p "$prompt_text" input
        case "$input" in
            "") return 0 ;;
            q|Q|quit|QUIT) return 1 ;;
            *) warn "Invalid input. Press Enter to continue or type q to cancel." ;;
        esac
    done
}

prompt_yes_or_q(){
    local prompt_text="$1"
    local input
    while true; do
        read -r -p "$prompt_text" input
        case "$input" in
            YES|yes) return 0 ;;
            q|Q|quit|QUIT) return 1 ;;
            *) warn "Invalid input. Type yes/YES to continue or q to cancel." ;;
        esac
    done
}

cleanup(){
    info "Ensuring Klipper is running..."
    sudo service klipper start || true
}
trap cleanup EXIT

validate_uuid(){
    local name="$1"
    local uuid="$2"
    [[ "$uuid" =~ ^[0-9A-Fa-f]{12}$ ]] || {
        warn "Invalid UUID for ${name}: $uuid"
        return 1
    }
}

check_prereqs(){
    command -v make    >/dev/null || fatal "make is required"
    command -v python3 >/dev/null || fatal "python3 is required"
    [ -d "$KLIPPER_DIR" ]       || fatal "$KLIPPER_DIR does not exist"
    [ -f "$KATAPULT_FLASHTOOL" ] || fatal "$KATAPULT_FLASHTOOL not found"

    # HOST UUID + serial are always required
    [ -n "${HOSTUUID:-}"   ] || fatal "HOSTUUID is not set. Exiting."
    [ -n "${HOSTSERIAL:-}" ] || fatal "HOSTSERIAL is not set. Exiting."
    validate_uuid "HOST" "$HOSTUUID" || { sleep 2; exit 1; }

    # TOOLHEAD + CHAMBER UUIDs are required only when can0 is up (checked later)
    if [ -n "${TOOLHEADUUID:-}" ]; then
        validate_uuid "TOOLHEAD" "$TOOLHEADUUID" || { sleep 2; exit 1; }
    fi
    if [ -n "${CHAMBERUUID:-}" ]; then
        validate_uuid "CHAMBER" "$CHAMBERUUID" || { sleep 2; exit 1; }
    fi

    if ip link show can0 >/dev/null 2>&1; then
        CAN0_AVAILABLE=1
        info "can0 is up — full flash mode (HOST + TOOLHEAD + CHAMBER)"
        # When can0 is up, TOOLHEAD UUID is required
        [ -n "${TOOLHEADUUID:-}" ] || fatal "TOOLHEADUUID is not set. Exiting."
    else
        CAN0_AVAILABLE=0
        warn "can0 not found — HOST USB-only mode (TOOLHEAD/CHAMBER unavailable)"
    fi

    info "HOSTSERIAL: $HOSTSERIAL"
}

query_can_nodes(){
    info "Querying CAN nodes..."
    python3 "$KATAPULT_FLASHTOOL" -i can0 -q
}

stop_klipper(){
    info "Stopping Klipper service"
    sudo service klipper stop
}

start_klipper(){
    info "Starting Klipper service"
    sudo service klipper start
}

# Stop if menuconfig was set up for a different board, flash address or bus.
# flashtool.py only compares the chip. A wrong address or bus flashes fine and
# then leaves the board unreachable without an ST-LINK.
check_firmware(){
    local kind="$1"
    local config="$KLIPPER_DIR/$2"
    local bad=0

    need(){
        grep -qE "^$1\$" "$config" && return 0
        warn "Wrong menuconfig setting: $2"
        bad=1
    }

    if [ "$kind" = "host" ]; then
        need 'CONFIG_MCU="stm32h7(43|50)xx"'               'processor should be STM32H743'
        need 'CONFIG_FLASH_APPLICATION_ADDRESS=0x8020000'  'bootloader offset should be 128KiB'
        need 'CONFIG_CLOCK_REF_FREQ=25000000'              'clock should be 25 MHz'
        need 'CONFIG_STM32_USBCANBUS_PA11_PA12=y'          'interface should be USB to CAN bus bridge on PA11/PA12'
        need 'CONFIG_STM32_CMENU_CANBUS_PB8_PB9=y'         'CAN bus should be on PB8/PB9'
        grep -qxF 'CONFIG_INITIAL_PINS="!PE11,!PB0"' "$config" \
            || info "Startup pins are not !PE11,!PB0, so the fans may run at full speed until Klipper connects"
    else
        need 'CONFIG_MCU="stm32f103xe"'                    'processor should be STM32F103'
        need 'CONFIG_FLASH_APPLICATION_ADDRESS=0x8002000'  'bootloader offset should be 8KiB'
        need 'CONFIG_CLOCK_REF_FREQ=8000000'               'clock should be 8 MHz'
        need 'CONFIG_STM32_MMENU_CANBUS_PB8_PB9=y'         'interface should be CAN bus on PB8/PB9'
    fi
    need 'CONFIG_CANBUS_FREQUENCY=1000000'                 'CAN bus speed should be 1000000'

    return "$bad"
}

# Restart a CAN board into its bootloader and print the UUID it uses there.
# Sovol's bootloader can answer on a different UUID than the running firmware.
bootloader_uuid(){
    local uuid="$1"
    local nodes
    local found
    python3 "$KATAPULT_FLASHTOOL" -i can0 -u "$uuid" -r >&2 || return 1
    sleep 2
    nodes=$(python3 "$KATAPULT_FLASHTOOL" -i can0 -q) || return 1
    echo "$nodes" >&2
    found=$(sed -n 's/^Detected UUID: \([0-9a-fA-F]\{12\}\), Application: Katapult.*/\1/p' <<<"$nodes")
    [ "$(grep -c . <<<"$found")" -eq 1 ] || return 1
    echo "$found"
}

# Print the mainboard's serial device once it is in Katapult.
host_serial(){
    local dev
    for dev in /dev/serial/by-id/usb-katapult_stm32h7*; do
        [ -e "$dev" ] && { echo "$dev"; return 0; }
    done
    [ -e "$HOSTSERIAL" ] && { echo "$HOSTSERIAL"; return 0; }
    return 1
}

wait_for_can0(){
    for _ in {1..15}; do
        ip link show can0 2>/dev/null | grep -q 'UP' && return 0
        sleep 1
    done
    return 1
}

build_firmware(){
    local name="$1"
    local kconfig="$2"

    cd "$KLIPPER_DIR"
    info "Building Klipper firmware for ${name}"
    make clean

    if ! prompt_enter_or_q "${CYAN}Press Enter to open menuconfig for ${name} (or q to cancel): ${NC}"; then
        warn "User cancelled ${name} build"
        return 1
    fi

    make menuconfig KCONFIG_CONFIG="${kconfig}"

    local JOBS
    JOBS=$(nproc)
    [ "$JOBS" -gt 4 ] && JOBS=4
    make KCONFIG_CONFIG="${kconfig}" -j"$JOBS"

    [ -f "$KLIPPER_DIR/out/klipper.bin" ] || {
        warn "Build failed: klipper.bin missing"
        return 1
    }

    local out_bin="${name,,}_mcu_klipper.bin"
    cp "$KLIPPER_DIR/out/klipper.bin" "$KLIPPER_DIR/$out_bin"
    info "Firmware ready: $KLIPPER_DIR/$out_bin"
    return 0
}

flash_host(){
    local kconfig="host.mcu"
    build_firmware "HOST" "$kconfig" || return 0

    local out_bin="host_mcu_klipper.bin"
    local serial

    if ! check_firmware host "$kconfig"; then
        warn "HOST not flashed. Nothing was written."
        read -r -p "Press Enter to continue..." _
        return 0
    fi

    # can0 path: request bootloader over CAN first, then flash over serial
    if [ "${CAN0_AVAILABLE}" -eq 1 ]; then
        query_can_nodes
        info "Requesting Katapult bootloader for HOST over CAN (UUID=$HOSTUUID)"
        python3 "$KATAPULT_FLASHTOOL" -i can0 -u "$HOSTUUID" -r || warn "Bootloader request failed"
        info "Waiting for HOST to enumerate as USB serial..."
        sleep 5
    else
        # No can0: board should already be in bootloader mode (manually triggered)
        warn "can0 not available — assuming HOST is already in Katapult bootloader mode on $HOSTSERIAL"
    fi

    # Serial device should exist now (either after CAN bootloader request, or manually)
    if ! serial=$(host_serial); then
        warn "HOST serial device not found — is the board in bootloader mode?"
        read -r -p "Press Enter to continue..." _
        return 0
    fi

    if ! prompt_yes_or_q "${CYAN}Type YES to flash HOST via serial ($serial) (or q to cancel): ${NC}"; then
        warn "User cancelled HOST flash. The board stays in its bootloader until it is flashed or power-cycled."
        read -r -p "Press Enter to continue..." _
        return 0
    fi

    if ! python3 "$KATAPULT_FLASHTOOL" -f "$KLIPPER_DIR/$out_bin" -d "$serial"; then
        warn "HOST flash failed. Leave the power on and run HOST MCU again."
        read -r -p "Press Enter to continue..." _
        return 0
    fi
    success "HOST flashed successfully"

    if wait_for_can0; then
        CAN0_AVAILABLE=1
        query_can_nodes || true
    else
        warn "can0 did not come back after 15 seconds"
    fi
    read -r -p "Press Enter to continue..." _
}

flash_canbus(){
    local name="$1"
    local kconfig="$2"
    local uuid="$3"

    [ -n "$uuid" ] || { warn "No UUID for ${name}, skipping"; return 0; }

    build_firmware "$name" "$kconfig" || return 0

    local out_bin="${name,,}_mcu_klipper.bin"
    local boot_uuid

    if ! check_firmware can "$kconfig"; then
        warn "${name} not flashed. Nothing was written."
        read -r -p "Press Enter to continue..." _
        return 0
    fi

    query_can_nodes || true

    if ! prompt_yes_or_q "${CYAN}Type YES to flash ${name} (UUID=$uuid) over CAN (or q to cancel): ${NC}"; then
        warn "User cancelled ${name} flash"
        return 0
    fi

    if ! boot_uuid=$(bootloader_uuid "$uuid"); then
        warn "Expected exactly one board in Katapult, so ${name} was not flashed. Nothing was written. Power-cycle the printer before trying again."
        read -r -p "Press Enter to continue..." _
        return 0
    fi
    [ "$boot_uuid" = "$uuid" ] || info "${name} uses UUID $boot_uuid in its bootloader"

    if ! python3 "$KATAPULT_FLASHTOOL" -i can0 -f "$KLIPPER_DIR/$out_bin" -u "$boot_uuid"; then
        warn "${name} flash failed. Leave the power on and run ${name} MCU again."
        read -r -p "Press Enter to continue..." _
        return 0
    fi
    success "${name} flashed successfully. If its UUID changed, update printer.cfg and this script."

    query_can_nodes || true
    read -r -p "Press Enter to continue..." _
}

main_menu(){
    while true; do
        [ -t 1 ] && [ -n "${TERM:-}" ] && clear || true
        echo -e "${MAGENTA}SV_ZERO AUTOMATIC MCU UPDATER${NC}"

        local options
        if [ "${CAN0_AVAILABLE}" -eq 1 ]; then
            if [ -n "${CHAMBERUUID:-}" ]; then
                options=("HOST MCU" "TOOLHEAD MCU" "CHAMBER MCU" "Query CAN nodes" "Quit")
            else
                options=("HOST MCU" "TOOLHEAD MCU" "Query CAN nodes" "Quit")
            fi
        else
            echo -e "${RED}[WARN] can0 not available — HOST USB-only mode${NC}"
            options=("HOST MCU" "Quit")
        fi

        PS3='Select device to update: '
        select opt in "${options[@]}"; do
            case $opt in
                "HOST MCU")
                    flash_host
                    break ;;
                "TOOLHEAD MCU")
                    flash_canbus "TOOLHEAD" "toolhead.mcu" "$TOOLHEADUUID"
                    break ;;
                "CHAMBER MCU")
                    flash_canbus "CHAMBER" "chamber.mcu" "$CHAMBERUUID"
                    break ;;
                "Query CAN nodes")
                    query_can_nodes
                    read -r -p "Press Enter to continue..." _
                    break ;;
                "Quit")
                    info "Done"
                    return ;;
                *)
                    warn "Invalid option '$REPLY'"
                    break ;;
            esac
        done
    done
}

# Run
check_prereqs
stop_klipper
main_menu
start_klipper
trap - EXIT
cd "$KLIPPER_DIR"
success "Script complete"