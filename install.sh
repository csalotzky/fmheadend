#!/usr/bin/env bash
# Interactive source installer for Raspberry Pi OS Lite (64-bit).
set -Eeuo pipefail
# Software must be service-readable; credentials and backups use explicit modes.
umask 022

SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# Deliberate release dependency; never replace with a moving branch/tag.
GST_PLUGINS_REVISION=30bd239b33b31885615d7b92a7bf664d3d1ad851
GST_PLUGINS_URL=https://github.com/csalotzky/fmheadend-gst-plugins.git
VENV=/opt/fmheadend/venv
DATA_DIR=/var/lib/fmheadend
CONFIG_DIR=/etc/fmheadend
SHARE_DIR=/usr/share/fmheadend
UNIT_DIR=/etc/systemd/system
MUX_BINARY=/usr/local/bin/fmheadend-muxd
MODEL_FILE=/proc/device-tree/model
BACKUP_DIR=/var/backups/fmheadend
DATABASE=$DATA_DIR/fmheadend.db
PASSWD_FILE=$DATA_DIR/htpasswd
WORK= MODE= REGION=1 DEFAULT_PROFILE= AUTH=no HARDWARE=no
REBOOT_REQUIRED=no MANUAL_PENDING=no ARCHIVE= TTY=
LOG_FILE= CURRENT_STEP= STEP=0 TOTAL_STEPS=11
UI=1 ERROR_UI=2 COLOR= RESET=
HTTP_HOST=0.0.0.0 HTTP_PORT=8080
CONTROLLER_TRANSPORT=uart
SPI_DEVICE=/dev/spidev0.0 SPI_CLOCK_HZ=25000000
USB_RULE=/etc/udev/rules.d/90-fmheadend-usb-automount.rules
USB_AUTOMOUNT=no
HEARTBEAT_PID= HEARTBEAT_INPUT= HEARTBEAT_OUTPUT=

die() {
    stop_heartbeat
    printf 'Error: %s\n' "$*" >&"$ERROR_UI"
    if [[ -n $LOG_FILE ]]; then
        printf 'Error: %s\n' "$*" >>"$LOG_FILE"
        printf 'Installation log: %s\n' "$LOG_FILE" >&"$ERROR_UI"
    fi
    exit 1
}
say() {
    printf '%s\n' "$*" >&"$UI"
    if [[ -n $LOG_FILE ]]; then printf '%s\n' "$*" >>"$LOG_FILE"; fi
}
support() { (cd -- "$SOURCE_DIR"; python3 -B -m tools.install_support "$@"); }

heartbeat_loop() {
    local started=$SECONDS status elapsed
    while true; do
        # The coprocess owns a private input pipe. A timed Bash read needs no
        # sleep child and never consumes terminal input. Closing the pipe stops it.
        if IFS= read -r -t 60; then continue; else status=$?; fi
        ((status > 128)) || return 0
        elapsed=$(((SECONDS - started) / 60))
        say "      Still working ($elapsed min elapsed)..."
    done
}

start_heartbeat() {
    coproc INSTALL_HEARTBEAT {
        # The timer must never report installer errors or clean up its workspace.
        trap - ERR EXIT INT TERM
        heartbeat_loop
    } >&"$UI"
    HEARTBEAT_PID=$INSTALL_HEARTBEAT_PID
    HEARTBEAT_INPUT=${INSTALL_HEARTBEAT[1]}
    HEARTBEAT_OUTPUT=${INSTALL_HEARTBEAT[0]}
}

stop_heartbeat() {
    local pid=$HEARTBEAT_PID
    HEARTBEAT_PID=
    if [[ -n $HEARTBEAT_INPUT ]]; then
        exec {HEARTBEAT_INPUT}>&-
        HEARTBEAT_INPUT=
    fi
    if [[ -n $HEARTBEAT_OUTPUT ]]; then
        exec {HEARTBEAT_OUTPUT}<&-
        HEARTBEAT_OUTPUT=
    fi
    # Closing the only writer wakes the timed read immediately, even if fewer
    # than 60 seconds have passed. Reap the timer without changing command status.
    if [[ -n $pid ]]; then wait "$pid" 2>/dev/null || :; fi
}

init_ui() {
    exec {UI}>&1 {ERROR_UI}>&2
    COLOR= RESET=
    if [[ -t 1 && -z ${NO_COLOR+x} && ${TERM:-dumb} != dumb ]]; then
        COLOR=$'\033[1;36m'; RESET=$'\033[0m'
    fi
}

section() {
    printf '\n%s----------------------------------------\n%s\n----------------------------------------%s\n\n' \
        "$COLOR" "$1" "$RESET" >&"$UI"
}

init_log() {
    # mktemp creates an exclusive 0600 file, including under a hostile /var/tmp.
    LOG_FILE=$(mktemp /var/tmp/fmheadend-install.XXXXXXXX.log)
    chmod 0600 "$LOG_FILE"
    say "Installation log: $LOG_FILE"
    printf 'FMheadend installation: %s\nPlugin revision: %s\n' "$(date -u)" "$GST_PLUGINS_REVISION" >>"$LOG_FILE"
}

failure() {
    local status=$1 line=$2
    trap - ERR
    # ERR is inherited by support() subshells and command substitutions. Let
    # their failures propagate; only the parent installer reports the error.
    if ((BASH_SUBSHELL > 0)); then exit "$status"; fi
    stop_heartbeat
    printf '\nInstallation failed%s (line %s, exit %s).\n' \
        "${CURRENT_STEP:+ during $CURRENT_STEP}" "$line" "$status" >&"$ERROR_UI"
    if [[ -n $LOG_FILE ]]; then
        printf '\nInstallation failed: step=%s line=%s exit=%s\n' \
            "${CURRENT_STEP:-configuration}" "$line" "$status" >>"$LOG_FILE"
        printf 'Recent command output:\n' >&"$ERROR_UI"
        tail -n 12 -- "$LOG_FILE" >&"$ERROR_UI"
        printf 'Full installation log: %s\n' "$LOG_FILE" >&"$ERROR_UI"
    fi
    printf 'Services may remain stopped. No automatic rollback was performed.\n' >&"$ERROR_UI"
    printf 'Service diagnostics: journalctl -u fmheadendd -u fmheadend-muxd -n 50\n' >&"$ERROR_UI"
    exit "$status"
}

run_step() {
    local label=$1
    shift
    CURRENT_STEP=$label
    ((STEP+=1))
    printf '[%s/%s] %s...\n' "$STEP" "$TOTAL_STEPS" "$label" >&"$UI"
    printf '\n[%s/%s] %s\n' "$STEP" "$TOTAL_STEPS" "$label" >>"$LOG_FILE"
    # Hardware conflict approval can wait for user input; keep that prompt quiet.
    if [[ $1 != configure_application ]]; then start_heartbeat; fi
    # Do not put this invocation in an if/||: that disables errexit inside
    # functions and could allow a failed command to be followed by mutations.
    "$@" >>"$LOG_FILE" 2>&1
    stop_heartbeat
    say '      OK'
    CURRENT_STEP=
}

confirm() {
    local prompt=$1 default=${2:-no} answer
    while true; do
        printf '%s [%s]: ' "$prompt" "$([[ $default == yes ]] && printf Y/n || printf y/N)" >&"$TTY"
        IFS= read -r -u "$TTY" answer || die 'Terminal input ended; installation cancelled.'
        case ${answer:-$default} in
            y|Y|yes|YES) return 0 ;;
            n|N|no|NO) return 1 ;;
            *) printf 'Enter y or n.\n' >&"$TTY" ;;
        esac
    done
}

choose_number() {
    local prompt=$1 default=$2 low=$3 high=$4 name=$5
    while true; do
        printf '%s (default: %s - %s): ' "$prompt" "$default" "$name" >&"$TTY"
        IFS= read -r -u "$TTY" REPLY || die 'Terminal input ended; installation cancelled.'
        REPLY=${REPLY:-$default}
        if [[ $REPLY =~ ^[0-9]+$ && ${#REPLY} -le 3 ]] && ((10#$REPLY >= low && 10#$REPLY <= high)); then
            REPLY=$((10#$REPLY))
            return
        fi
        printf 'Choose %s to %s.\n' "$low" "$high" >&"$TTY"
    done
}

collect_network_configuration() {
    local answer address status
    while true; do
        printf 'WebUI port (default: 8080): ' >&"$TTY"
        IFS= read -r -u "$TTY" answer || die 'Terminal input ended; installation cancelled.'
        answer=${answer:-8080}
        if [[ $answer =~ ^[0-9]+$ && ${#answer} -le 5 ]] && ((10#$answer >= 1 && 10#$answer <= 65535)); then
            HTTP_PORT=$((10#$answer))
            break
        fi
        printf 'Enter a port from 1 to 65535.\n' >&"$TTY"
    done
    while true; do
        printf 'HTTP bind address (default: 0.0.0.0 - all interfaces): ' >&"$TTY"
        IFS= read -r -u "$TTY" answer || die 'Terminal input ended; installation cancelled.'
        if address=$(support validate-bind "${answer:-0.0.0.0}" 2>/dev/null); then
            HTTP_HOST=$address
            break
        else
            status=$?
            [[ $status == 2 ]] || die 'Could not validate the HTTP bind address.'
        fi
        printf 'Enter a valid IPv4 or IPv6 bind address.\n' >&"$TTY"
    done
}

parse_arguments() {
    while (($#)); do
        case $1 in
            --controller-transport)
                [[ ${2:-} == uart || ${2:-} == i2c ]] || die 'Choose uart or i2c.'
                CONTROLLER_TRANSPORT=$2
                shift 2 ;;
            --webui-archive) (($# >= 2)) || die '--webui-archive requires a path'; ARCHIVE=$2; shift 2 ;;
            -h|--help) say 'Usage: sudo ./install.sh --webui-archive /path/to/fmheadend-webui.tar.gz [--controller-transport uart|i2c]'; exit 0 ;;
            *) die "Unknown option: $1" ;;
        esac
    done
    [[ -n $ARCHIVE && -f $ARCHIVE ]] || die 'Supply an existing --webui-archive .tar.gz file.'
    ARCHIVE=$(cd -- "$(dirname -- "$ARCHIVE")" && printf '%s/%s' "$PWD" "$(basename -- "$ARCHIVE")")
}

preflight() {
    ((EUID == 0)) || die 'Run this installer with sudo.'
    [[ $(uname -s) == Linux && $(uname -m) == aarch64 ]] || die 'Require Raspberry Pi OS Lite, 64-bit (aarch64).'
    # This root-owned OS file is trusted; service environment files are never sourced.
    . /etc/os-release
    [[ ${ID:-} == debian || ${ID:-} == raspbian ]] || die 'Require Raspberry Pi OS Lite (Debian-based).'
    for command in python3 apt-get systemctl systemd-analyze runuser getent install; do
        command -v "$command" >/dev/null || die "Missing prerequisite: $command"
    done
    python3 -c 'import struct, sys; assert sys.version_info >= (3, 11) and struct.calcsize("P") == 8, "64-bit Python 3.11+ required"'
    for path in daemon/pyproject.toml muxd/CMakeLists.txt tools/setup_pi.py tools/create_passwd.py systemd/fmheadendd.service systemd/fmheadend-muxd.service; do
        [[ -f $SOURCE_DIR/$path ]] || die "Incomplete source checkout: $path"
    done
    exec {TTY}<>/dev/tty || die 'Interactive installation requires a controlling terminal.'
    # Headings and prompts stay together even when stdout/stderr are redirected.
    # Color eligibility was decided from the original stdout in init_ui.
    UI=$TTY ERROR_UI=$TTY
    init_log
    WORK=$(mktemp -d /tmp/fmheadend-install.XXXXXX)
    local plan
    plan=$(support hardware "$MODEL_FILE" "$SPI_DEVICE" "$SPI_CLOCK_HZ" "$CONTROLLER_TRANSPORT")
    mapfile -t HARDWARE_PLAN <<< "$plan"
    MODEL=${HARDWARE_PLAN[0]}
    CONTROLLER_DEVICE=${HARDWARE_PLAN[1]}
    RECOMMENDED_PROFILE=${HARDWARE_PLAN[2]}
    support webui "$ARCHIVE" "$WORK/webui"
}

detect_installation() {
    local settings
    HAVE_ENV=no
    if [[ -e $CONFIG_DIR/fmheadendd.env ]]; then
        HAVE_ENV=yes
        settings=$(support runtime "$CONFIG_DIR/fmheadendd.env" "$DATABASE")
        mapfile -t RUNTIME <<< "$settings"
        DATABASE=${RUNTIME[0]}; REGION=${RUNTIME[1]}; CONTROLLER_DEVICE=${RUNTIME[2]}
        CONTROLLER_TRANSPORT=${RUNTIME[6]}
        if [[ ${HARDWARE_PLAN[1]:-} != "$CONTROLLER_DEVICE" && -f $MODEL_FILE ]]; then
            local plan
            plan=$(support hardware "$MODEL_FILE" "$SPI_DEVICE" "$SPI_CLOCK_HZ" "$CONTROLLER_TRANSPORT")
            mapfile -t HARDWARE_PLAN <<< "$plan"
        fi
        EXISTING_PASSWD=${RUNTIME[3]}
        HTTP_HOST=${RUNTIME[4]}; HTTP_PORT=${RUNTIME[5]}
        if [[ -n $EXISTING_PASSWD && ! -f $EXISTING_PASSWD ]]; then
            die "Configured password file is missing: $EXISTING_PASSWD; restore it before installation."
        fi
    fi
    if [[ -e $DATABASE || -L $DATABASE ]]; then
        support check-db "$DATABASE"
        [[ $HAVE_ENV == yes ]] || die 'Database exists but backend environment is missing; restore it before upgrading.'
        MODE=upgrade
        [[ -f $CONFIG_DIR/muxd.env ]] || die 'Existing installation has no muxd.env; restore it before upgrading.'
    elif [[ $HAVE_ENV == yes || -e $VENV || -e $DATA_DIR || -e $MUX_BINARY || -e $CONFIG_DIR/muxd.env || -e $UNIT_DIR/fmheadendd.service ]]; then
        MODE=partial
    else
        MODE=fresh
    fi
    local unit
    for unit in fmheadendd.service fmheadend-muxd.service; do
        if [[ -f $UNIT_DIR/$unit ]]; then support service-contract "$UNIT_DIR/$unit" "$SOURCE_DIR/systemd/$unit"; fi
    done
}

usb_rule() {
    printf '%s\n' 'ACTION=="add", SUBSYSTEMS=="usb", SUBSYSTEM=="block", ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_UUID}!="", RUN{program}+="/usr/bin/systemd-mount --no-block --discover --automount=yes --collect $devnode /media/usb-%E{ID_FS_UUID}"'
}

usb_rule_state() {
    local contents legacy
    [[ ! -L $USB_RULE ]] || die "USB automount rule is a symlink; review $USB_RULE manually."
    if [[ ! -e $USB_RULE ]]; then USB_RULE_STATE=absent; return; fi
    [[ -f $USB_RULE ]] || die "USB automount rule is not a regular file: $USB_RULE"
    contents=$(cat -- "$USB_RULE")
    legacy='ACTION=="add", SUBSYSTEMS=="usb", SUBSYSTEM=="block", ENV{ID_FS_USAGE}=="filesystem", RUN{program}+="/usr/bin/systemd-mount --no-block --automount=yes --collect $devnode"'
    if [[ $contents == "$(usb_rule)" ]]; then USB_RULE_STATE=current
    elif [[ $contents == "$legacy" ]]; then USB_RULE_STATE=legacy
    else die "Unexpected USB automount rule contents; review $USB_RULE manually. No rule was overwritten."
    fi
}

collect_usb_configuration() {
    section 'USB Storage'
    say 'Automatically mount USB storage devices when connected.'
    say 'Mounted drives will be available in the Local Media browser.'
    say ''
    usb_rule_state
    if [[ $USB_RULE_STATE != absent ]]; then
        USB_AUTOMOUNT=yes
        say 'Preserving existing USB automount support.'
    elif [[ -f $CONFIG_DIR/usb-automount.disabled ]]; then
        USB_AUTOMOUNT=no
        say 'Preserving disabled USB automount setting.'
    elif confirm 'Enable USB automount?' yes; then
        USB_AUTOMOUNT=yes
    else
        USB_AUTOMOUNT=no
    fi
}

configure_usb_storage() {
    local help option device properties uuid
    usb_rule_state
    if [[ $USB_AUTOMOUNT != yes ]]; then
        [[ $USB_RULE_STATE == absent ]] || die 'USB rule changed during installation; refusing to disable it.'
        install -d -m 0755 "$CONFIG_DIR"
        printf '%s\n' 'USB automount disabled by the installer.' > "$CONFIG_DIR/usb-automount.disabled"
        return
    fi
    for option in systemd-mount udevadm lsblk findmnt; do
        command -v "$option" >/dev/null || die "USB automount requires $option."
    done
    help=$(systemd-mount --help)
    for option in --discover --automount --collect --no-block; do
        [[ $help == *"$option"* ]] || die "systemd-mount lacks required option $option."
    done
    udevadm control --ping
    lsblk --json --paths --output NAME,TYPE,TRAN,FSTYPE,UUID,MOUNTPOINTS > "$WORK/usb-blocks.json"
    python3 -B "$SOURCE_DIR/tools/usb_storage.py" "$WORK/usb-blocks.json" --check-system
    install -d -m 0755 /media "$(dirname "$USB_RULE")"
    if [[ $USB_RULE_STATE != current ]]; then
        usb_rule > "$WORK/usb-automount.rules"
        install -m 0644 "$WORK/usb-automount.rules" "$USB_RULE"
    fi
    udevadm control --reload-rules
    # Never replay add events globally: they also invoke unrelated udev rules.
    # Skip an entire disk if any of its filesystems is already mounted.
    python3 -B "$SOURCE_DIR/tools/usb_storage.py" "$WORK/usb-blocks.json" > "$WORK/usb-candidates"
    while IFS= read -r device; do
        [[ -n $device ]] || continue
        if findmnt --noheadings --source "$device" >/dev/null; then continue; fi
        if findmnt --fstab --noheadings --evaluate --source "$device" >/dev/null; then continue; fi
        properties=$(udevadm info --query=property --name="$device") || continue
        [[ $'\n'$properties$'\n' == *$'\nID_FS_USAGE=filesystem\n'* ]] || continue
        uuid=$(sed -n 's/^ID_FS_UUID=//p' <<< "$properties")
        [[ $uuid =~ ^[A-Za-z0-9-]+$ ]] || continue
        if findmnt --noheadings --mountpoint "/media/usb-$uuid" >/dev/null; then continue; fi
        if ! systemd-mount --no-block --discover --automount=yes --collect "$device" "/media/usb-$uuid"; then
            say "WARNING: Could not schedule $device; reconnect it after installation."
        fi
    done < "$WORK/usb-candidates"
    runuser -u fmheadend -- test -r /media
    runuser -u fmheadend -- test -x /media
    say 'USB automount enabled; media must grant fmheadend read and directory traversal access.'
}

collect_configuration() {
    section 'System Detection'
    say "Detected platform: $MODEL"
    case $MODE in
        fresh) INSTALLATION_LABEL='Fresh installation' ;;
        upgrade) INSTALLATION_LABEL='Upgrade' ;;
        partial) INSTALLATION_LABEL='Partial installation (existing files detected)' ;;
    esac
    say "Installation: $INSTALLATION_LABEL"
    if [[ $MODE == partial ]]; then
        say 'Existing installation files were detected, but no database was found.'
        say "Expected database: $DATABASE"
        say 'Existing files will be preserved; a new database needs your approval.'
        confirm 'Initialize a NEW database for this incomplete first installation?' no || die 'Stopped; restore the database if this was an upgrade.'
    fi
    if [[ $MODE != upgrade ]]; then
        if [[ $HAVE_ENV == no ]]; then
            section 'FM Region'
            say 'Select the FM frequency plan for your region.'
            say ''
            support regions >&"$UI"
            choose_number Region 1 0 3 Europe
            REGION=$REPLY
        else
            say "Preserving existing region $REGION and backend arguments."
        fi
        section 'Default Audio Profile'
        say 'Basic presets use lightweight or partial audio processing.'
        say 'They are suitable for lower-performance Raspberry Pi models.'
        say ''
        say 'Light and Moderate presets provide a more complete FM audio'
        say 'processing chain, but require more CPU power, especially when'
        say 'running multiple transmitters.'
        say ''
        say 'Not sure what to choose? You can change the default Audio Profile'
        say 'anytime in the FMheadend WebUI.'
        say ''
        local catalog identifier name annotation index=0 default=0 default_name=
        catalog=$(support profiles "$SOURCE_DIR/audio-profiles/default")
        PROFILE_IDS=()
        PROFILE_NAMES=()
        while IFS=$'\t' read -r identifier name; do
            PROFILE_IDS+=("$identifier"); ((index+=1))
            PROFILE_NAMES+=("$name")
            if [[ $identifier == "$RECOMMENDED_PROFILE" ]]; then
                default=$index; default_name=$name
            fi
            annotation=
            case $identifier in
                default/basic_limiter.json) annotation=' (Default for Pi Zero 2)' ;;
                default/basic_wideband.json) annotation=' (Default for Pi 2-3)' ;;
                default/moderate_loud.json) annotation=' (Default for Pi 4-5)' ;;
            esac
            printf '  %s) %s%s\n' "$index" "$name" "$annotation" >&"$UI"
        done <<< "$catalog"
        ((default > 0)) || die 'Platform default Audio Profile is missing from the menu.'
        say ''
        choose_number 'Default Audio Profile' "$default" 1 "$index" "$default_name"
        DEFAULT_PROFILE=${PROFILE_IDS[REPLY-1]}
        DEFAULT_PROFILE_NAME=${PROFILE_NAMES[REPLY-1]}
        section 'WebUI Authentication'
        say 'HTTP Basic Authentication protects access to the FMheadend WebUI.'
        say ''
        if [[ $HAVE_ENV == no ]]; then
            if confirm 'Enable authentication?' no; then
                AUTH=yes
                if [[ -e $PASSWD_FILE ]]; then
                    say 'Existing WebUI credentials will be preserved.'
                fi
            fi
        else
            AUTH=preserve
            say 'Existing authentication settings and credentials will be preserved.'
        fi
        section 'Raspberry Pi Hardware'
        if [[ $HAVE_ENV == no ]]; then
            say 'Detected platform:'
            say "  $MODEL"
            say ''
            say 'Proposed configuration:'
            say ''
            printf '%s\n' "${HARDWARE_PLAN[@]:5}" >&"$UI"
            say ''
            say 'These settings may require a reboot.'
            say ''
            if confirm 'Configure Raspberry Pi hardware automatically?' yes; then
                HARDWARE=yes
            else
                MANUAL_PENDING=yes
            fi
        else
            say 'Existing startup configuration preserved; hardware setup is left unchanged.'
        fi
    fi
    if [[ $MODE != upgrade && $HAVE_ENV == no ]]; then
        section 'WebUI Network'
        collect_network_configuration
    fi
    collect_usb_configuration
    section 'Installation Summary'
    local region_name authentication hardware_label
    local -a region_names=(Expert Europe 'United States' Japan)
    region_name=${region_names[REGION]}
    authentication=Disabled
    [[ $AUTH != yes && -z ${EXISTING_PASSWD:-} ]] || authentication=Enabled
    hardware_label='Preserved'
    if [[ $MODE != upgrade && $HAVE_ENV == no ]]; then
        hardware_label=Manual
        [[ $HARDWARE != yes ]] || hardware_label=Automatic
    fi
    printf '%-19s %s\n' 'Platform:' "$MODEL" 'Installation:' "$INSTALLATION_LABEL" \
        'Region:' "$region_name" 'Default profile:' "${DEFAULT_PROFILE_NAME:-Preserved}" \
        'Authentication:' "$authentication" 'Hardware setup:' "$hardware_label" \
        'WebUI port:' "$HTTP_PORT" 'HTTP bind:' "$HTTP_HOST" >&"$UI"
    if [[ $USB_AUTOMOUNT == yes ]]; then say 'USB automount: Enabled'; else say 'USB automount: Disabled'; fi
    say ''
    if [[ $MODE == upgrade ]]; then
        say 'Preserving database, environment files, credentials, custom profiles'
        say 'and boot settings.'
    fi
    if [[ $MODE == partial ]]; then
        say 'A new database will be initialized. Existing configuration, credentials,'
        say 'and custom profiles are preserved. Boot changes follow your hardware choice.'
    fi
    if [[ -n $LOG_FILE ]]; then
        printf '\nConfiguration: mode=%s model=%s region=%s profile=%s auth=%s hardware=%s\nDatabase: %s\nWebUI: %s/webui\nController: %s\nHTTP: %s:%s\n' \
            "$MODE" "$MODEL" "$REGION" "${DEFAULT_PROFILE:-preserved}" "$AUTH" "$HARDWARE" \
            "$DATABASE" "$SHARE_DIR" "$CONTROLLER_DEVICE" "$HTTP_HOST" "$HTTP_PORT" >>"$LOG_FILE"
    fi
    confirm 'Proceed with installation?' no || die 'Installation cancelled.'
}

backup_existing() {
    [[ $MODE != fresh ]] || return 0
    install -d -m 0700 "$BACKUP_DIR"
    local backup file
    backup=$(mktemp -d "$BACKUP_DIR/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
    if [[ -f $DATABASE ]]; then support backup-db "$DATABASE" "$backup/fmheadend.db"; fi
    install -d -m 0700 "$backup/environment" "$backup/units"
    for file in "$CONFIG_DIR"/*.env; do [[ ! -e $file ]] || cp -p -- "$file" "$backup/environment/"; done
    for file in "$UNIT_DIR"/fmheadend*.service; do [[ ! -e $file ]] || cp -p -- "$file" "$backup/units/"; done
    for file in "$UNIT_DIR"/fmheadend*.service.d; do [[ ! -e $file ]] || cp -a -- "$file" "$backup/units/"; done
    if [[ -f $PASSWD_FILE ]]; then cp -p -- "$PASSWD_FILE" "$backup/htpasswd"; fi
    if [[ -n ${EXISTING_PASSWD:-} && $EXISTING_PASSWD != "$PASSWD_FILE" ]]; then
        cp -p -- "$EXISTING_PASSWD" "$backup/configured-htpasswd"
    fi
    say "Pre-installation backup: $backup"
}

stop_services() {
    local unit
    for unit in fmheadendd.service fmheadend-muxd.service; do
        if systemctl cat "$unit" >/dev/null 2>&1; then systemctl stop "$unit"; fi
    done
}

install_dependencies() {
    say '      Updating package lists...'
    apt-get update
    say '      OK'
    say '      Installing required packages...'
    local -a controller_packages=()
    if [[ $CONTROLLER_TRANSPORT == i2c ]]; then controller_packages=(i2c-tools); fi
    apt-get install -y git ca-certificates build-essential cmake pkg-config python3-dev python3-venv python3-bcrypt \
        libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
        python3-gi python3-gst-1.0 gir1.2-gstreamer-1.0 gir1.2-gst-plugins-base-1.0 \
        gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
        gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly gstreamer1.0-libav \
        gstreamer1.0-alsa alsa-utils "${controller_packages[@]}" lsp-plugins-lv2
}

install_account() {
    groupadd --system --force fmheadend
    if ! id fmheadend >/dev/null 2>&1; then
        useradd --system --gid fmheadend --home-dir "$DATA_DIR" --no-create-home --shell /usr/sbin/nologin fmheadend
    fi
    local group
    local controller_group=dialout
    if [[ $CONTROLLER_TRANSPORT == i2c ]]; then controller_group=i2c; fi
    for group in "$controller_group" spi audio; do getent group "$group" >/dev/null || die "Missing device group: $group"; done
    usermod -aG "$controller_group,spi,audio" fmheadend
    install -d -o fmheadend -g fmheadend -m 0750 "$DATA_DIR" "$DATA_DIR/audio-profiles/custom"
    install -d -m 0755 "$(dirname "$VENV")" "$CONFIG_DIR" "$SHARE_DIR" "$SHARE_DIR/audio-profiles/default"
}

install_backend() {
    python3 -m venv --system-site-packages "$VENV"
    # pip/setuptools build in place; keep root-owned artifacts out of the
    # ordinary user's bootstrap source tree so it can be cleaned up afterward.
    cp -a -- "$SOURCE_DIR/daemon" "$WORK/backend"
    "$VENV/bin/python" -m pip install --upgrade "$WORK/backend"
}

install_mux() {
    cmake -S "$SOURCE_DIR/muxd" -B "$WORK/mux-build" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF
    cmake --build "$WORK/mux-build" --parallel 1
    cmake --install "$WORK/mux-build"
}

install_plugins() {
    git init -q "$WORK/plugins"
    git -C "$WORK/plugins" remote add origin "$GST_PLUGINS_URL"
    git -C "$WORK/plugins" fetch --depth 1 origin "$GST_PLUGINS_REVISION"
    git -C "$WORK/plugins" checkout --detach FETCH_HEAD
    [[ $(git -C "$WORK/plugins" rev-parse HEAD) == "$GST_PLUGINS_REVISION" ]] || die 'Plugin revision mismatch.'
    make -C "$WORK/plugins" -j1 plugin
    make -C "$WORK/plugins" install
    install -m 0644 "$SOURCE_DIR"/audio-profiles/default/*.json "$SHARE_DIR/audio-profiles/default/"
    "$VENV/bin/python" -c 'import gi; gi.require_version("Gst", "1.0"); from gi.repository import Gst; Gst.init(None)'
    runuser -u fmheadend -- gst-inspect-1.0 fmheadendlimiter >/dev/null
    runuser -u fmheadend -- gst-inspect-1.0 fmheadendclipper >/dev/null
}

install_webui() {
    local staged previous
    [[ ! -L $SHARE_DIR/webui ]] || die 'WebUI destination is a symlink; review it manually.'
    staged=$(mktemp -d "$SHARE_DIR/.webui-new.XXXXXX")
    cp -a -- "$WORK/webui/." "$staged/"
    chmod 0755 "$staged"
    if [[ -e $SHARE_DIR/webui ]]; then
        previous=$(mktemp -d "$SHARE_DIR/.webui-old.XXXXXX")
        mv -- "$SHARE_DIR/webui" "$previous/webui"
    fi
    mv -- "$staged" "$SHARE_DIR/webui"
    # Only the old static tree, after complete replacement; never application data.
    if [[ -n ${previous:-} ]]; then
        [[ $previous == "$SHARE_DIR"/.webui-old.* && ! -L $previous ]] || die 'Unsafe old WebUI cleanup path.'
        rm -rf -- "$previous"
    fi
}

configure_password() {
    [[ $AUTH == yes && $MODE != upgrade ]] || return 0
    if [[ ! -e $PASSWD_FILE ]]; then
        section 'WebUI Authentication - Credentials'
        say 'Please enter a username and password for the FMheadend WebUI.'
        say ''
        # System bcrypt was installed with the prerequisites. Neither prompts
        # nor credential utility output pass through the installation log.
        python3 "$SOURCE_DIR/tools/create_passwd.py" --file "$PASSWD_FILE" --quiet >&"$UI"
        chown root:fmheadend "$PASSWD_FILE"
        chmod 0640 "$PASSWD_FILE"
        say ''
        say 'WebUI credentials configured successfully.'
    else
        say "Preserving existing password file: $PASSWD_FILE"
    fi
}

write_environment() {
    # Noclobber also protects files created between preflight and this step.
    if [[ ! -e $CONFIG_DIR/fmheadendd.env ]]; then
        local authentication=
        if [[ $AUTH == yes ]]; then authentication=" --passwd-file $PASSWD_FILE"; fi
        (set -o noclobber; printf 'FMHEADEND_ARGS="--host %s --port %s --controller-transport %s --%s-device %s --region %s --webui-dir %s/webui%s"\n' \
            "$HTTP_HOST" "$HTTP_PORT" "$CONTROLLER_TRANSPORT" "$CONTROLLER_TRANSPORT" "$CONTROLLER_DEVICE" "$REGION" "$SHARE_DIR" "$authentication" > "$CONFIG_DIR/fmheadendd.env")
        chmod 0644 "$CONFIG_DIR/fmheadendd.env"
    fi
    if [[ ! -e $CONFIG_DIR/muxd.env ]]; then
        (set -o noclobber; printf 'MUXD_ARGS="--transport spidev --spi-device %s --spi-clock-hz %s --runtime-dir /run/fmheadend"\n' "$SPI_DEVICE" "$SPI_CLOCK_HZ" > "$CONFIG_DIR/muxd.env")
        chmod 0644 "$CONFIG_DIR/muxd.env"
    fi
}

initialize_database() {
    if [[ $MODE == upgrade ]]; then
        [[ -f $DATABASE ]] || die 'Existing database disappeared; refusing to create another.'
    else
        runuser -u fmheadend -- "$VENV/bin/fmheadend-init-db" --database "$DATABASE" --region "$REGION" \
            --default-audio-profile "$DEFAULT_PROFILE" --audio-profiles-default-dir "$SHARE_DIR/audio-profiles/default"
    fi
}

configure_hardware() {
    [[ $MODE != upgrade && $HARDWARE == yes ]] || return 0
    local output
    if output=$(python3 "$SOURCE_DIR/tools/setup_pi.py" --controller-transport "$CONTROLLER_TRANSPORT" 2>&1); then
        say "$output"
    else
        say "$output"
        if [[ $output == *'--overwrite-existing'* ]]; then
            section 'Raspberry Pi Hardware - Existing Settings'
            say 'setup_pi.py found existing relevant settings; no files were changed.'
            if confirm 'Permit setup_pi.py to replace those settings (with backups)?' no; then
                output=$(python3 "$SOURCE_DIR/tools/setup_pi.py" --controller-transport "$CONTROLLER_TRANSPORT" --overwrite-existing)
                say "$output"
            else
                say 'Hardware configuration skipped; configure it manually before starting services.'
                MANUAL_PENDING=yes
                return
            fi
        else
            die 'Hardware configuration failed; review the setup_pi.py diagnostic above.'
        fi
    fi
    [[ $output == *'Reboot required: yes'* ]] && REBOOT_REQUIRED=yes
    return 0
}

install_services() {
    install -m 0644 "$SOURCE_DIR/systemd/fmheadend-muxd.service" "$SOURCE_DIR/systemd/fmheadendd.service" "$UNIT_DIR/"
    systemd-analyze verify "$UNIT_DIR/fmheadend-muxd.service" "$UNIT_DIR/fmheadendd.service"
    systemctl daemon-reload
    systemctl enable fmheadend-muxd.service fmheadendd.service
    if [[ $MODE != upgrade && ( ! -e $CONTROLLER_DEVICE || ! -e /dev/spidev0.0 ) ]]; then MANUAL_PENDING=yes; fi
    if [[ $REBOOT_REQUIRED == yes || $MANUAL_PENDING == yes ]]; then
        say 'Software installed; services enabled but left stopped pending reboot/hardware preparation.'
        return
    fi
    systemctl restart fmheadend-muxd.service fmheadendd.service
}

verify_installation() {
    [[ -s $SHARE_DIR/webui/index.html && -x $VENV/bin/fmheadendd && -x $MUX_BINARY ]] || die 'Required installed files are missing.'
    if [[ $REBOOT_REQUIRED != yes && $MANUAL_PENDING != yes ]]; then
        systemctl is-active --quiet fmheadend-muxd.service
        systemctl is-active --quiet fmheadendd.service
        local settings attempt ready=no
        settings=$(support runtime "$CONFIG_DIR/fmheadendd.env" "$DATABASE")
        mapfile -t RUNTIME <<< "$settings"
        for ((attempt=0; attempt<20; attempt++)); do
            if support health "${RUNTIME[4]}" "${RUNTIME[5]}" 2>/dev/null; then ready=yes; break; fi
            sleep 1
        done
        [[ $ready == yes ]] || die 'Backend HTTP did not become ready; inspect journalctl -u fmheadendd.service.'
        local pid diagnostic
        pid=$(systemctl show --property MainPID --value fmheadend-muxd.service)
        if diagnostic=$(support realtime "$pid" 2>&1); then
            say "$diagnostic"
        else
            say "WARNING: Could not verify mux realtime scheduling: $diagnostic"
            say 'Expected SCHED_FIFO / 50. Inspect systemctl status fmheadend-muxd.'
        fi
    fi
}

complete_installation() {
    section 'FMheadend installation completed!'
    say 'Installed systemd services:'
    say ''
    say '  fmheadendd.service'
    say '    Backend, API and WebUI'
    say ''
    say '  fmheadend-muxd.service'
    say '    SPI audio transport'
    say ''
    if [[ $REBOOT_REQUIRED == yes ]]; then
        say 'Services: Enabled (will start after reboot)'
        say ''
        say 'WebUI access (available after reboot):'
    elif [[ $MANUAL_PENDING == yes ]]; then
        say 'Services: Enabled, stopped pending manual hardware preparation'
        say 'Prepare Controller and SPI, then start both services. Reboot if necessary.'
        say ''
        say 'WebUI access (available after hardware preparation and service startup):'
    else
        say 'Services: Enabled and running; backend HTTP is ready'
        say ''
        say 'WebUI access (services running; subject to your network/firewall rules):'
    fi
    local settings urls
    settings=$(support runtime "$CONFIG_DIR/fmheadendd.env" "$DATABASE")
    mapfile -t RUNTIME <<< "$settings"
    if urls=$(support urls "${RUNTIME[4]}" "${RUNTIME[5]}" 2>&1); then
        say "$urls"
    else
        printf '%s\n' "$urls" >>"$LOG_FILE"
        say '  Network addresses could not be inspected. Check your HTTP bind and IPs.'
    fi
    say ''
    say 'Useful commands:'
    say ''
    say '  systemctl status fmheadendd fmheadend-muxd'
    say ''
    say '  journalctl -fu fmheadendd -u fmheadend-muxd'
    say ''
    say '  sudo systemctl restart fmheadendd fmheadend-muxd'
    say ''
    say 'Check the WebUI System page for Controller availability.'
    if [[ -n ${RUNTIME[3]} ]]; then
        say 'WebUI uses HTTP. Direct exposure to the internet is not recommended.'
    fi
    say "Installation log: $LOG_FILE"
}

offer_reboot() {
    [[ $REBOOT_REQUIRED == yes ]] || return 0
    say ''
    say 'A reboot is required to activate the new Controller and SPI configuration.'
    say ''
    if confirm 'Reboot now?' no; then
        say 'Rebooting now...'
        if ! systemctl reboot; then
            say 'WARNING: Installation succeeded, but the reboot request failed.'
            say 'Reboot when ready: sudo systemctl reboot'
        fi
    else
        say 'Reboot when ready: sudo systemctl reboot'
    fi
}

configure_application() {
    write_environment
    initialize_database
    configure_hardware
    configure_usb_storage
}

cleanup() {
    stop_heartbeat
    if [[ $WORK =~ ^/tmp/fmheadend-install\.[A-Za-z0-9]+$ && -d $WORK && ! -L $WORK ]]; then rm -rf -- "$WORK"; fi
}

main() {
    init_ui
    parse_arguments "$@"
    trap cleanup EXIT
    trap 'failure "$?" "$LINENO"' ERR
    trap 'printf "\nInstallation cancelled. No reboot was requested.\n" >&"$ERROR_UI"; exit 130' INT
    trap 'exit 143' TERM
    preflight
    detect_installation
    collect_configuration
    section 'Installing FMheadend'
    say 'Builds can take several minutes. Command output is saved to the log.'
    run_step 'Backing up existing installation' backup_existing
    run_step 'Installing system dependencies' install_dependencies
    run_step 'Preparing system account' install_account
    CURRENT_STEP='Configuring WebUI credentials'
    configure_password
    CURRENT_STEP=
    # Credentials are collected before downtime and all native builds.
    run_step 'Stopping services for update' stop_services
    run_step 'Installing Python backend' install_backend
    run_step 'Building SPI multiplexer' install_mux
    run_step 'Installing FMheadend DSP plugins' install_plugins
    run_step 'Installing WebUI' install_webui
    run_step 'Applying configuration' configure_application
    run_step 'Configuring services' install_services
    run_step 'Verifying installation' verify_installation
    complete_installation
    offer_reboot
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
