DEFAULT_REPORT="PASSPORT/inventory.txt"
LOG_FILE="PASSPORT/log/report.log"
TMP_DIR="PASSPORT/tmp"
REPORT_FILE="$DEFAULT_REPORT"
SUDO_CMD=""
PRIV_INFO=""

usage() {
    cat <<EOF
Usage: $0 [-h] [report_file]
System inventory and security audit script (report format v5).

Options:
  -h            Show this help message and exit
  report_file   Path to the output report file (default: $DEFAULT_REPORT)
EOF
    exit 0
}

die() {
    echo "ERROR: $1" >&2
    exit "${2:-1}"
}

cleanup() {
    if [ -d "$TMP_DIR" ]; then
        find "$TMP_DIR" -type f -name "*.tmp" -delete 2>/dev/null
        rmdir "$TMP_DIR" 2>/dev/null
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
check_privileges() {
    if [ "$EUID" -eq 0 ]; then
        SUDO_CMD=""
        PRIV_INFO="Executed directly as root (UID 0)"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        SUDO_CMD="sudo"
        PRIV_INFO="Executed via sudo (user: $USER)"
    elif command -v sudo >/dev/null 2>&1 && id -nG "$USER" | grep -qw "sudo"; then
        echo "Sudo privileges are required for security audit."
        if sudo -v; then
            SUDO_CMD="sudo"
            PRIV_INFO="Executed via sudo (user: $USER)"
        else
            die "Failed to authenticate sudo privileges." 1
        fi
    else
        die "Insufficient privileges! Run as root or as a user in the sudo group." 1
    fi
}

check_tool() {
    local tool="$1"
    local pkg="${2:-$1}"
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Warning: tool '$tool' not found. Please install package: apt install $pkg" >&2
        return 1
    fi
    return 0
}

write_section() {
    local title="$1"
    local file="$2"
    echo "--$title--" >> "$REPORT_FILE"
    if [ -s "$file" ]; then
        cat "$file" >> "$REPORT_FILE"
    else
        echo "No data" >> "$REPORT_FILE"
    fi
    echo "" >> "$REPORT_FILE"
}

log_run() {
    mkdir -p "$(dirname "$LOG_FILE")"
    echo "Script was launched (v5): $(date) | User: $USER | Report: $REPORT_FILE" >> "$LOG_FILE"
}


if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
    usage
fi

if [ -n "$1" ]; then
    REPORT_FILE="$1"
fi

check_privileges

mkdir -p PASSPORT/log "$TMP_DIR" "$(dirname "$REPORT_FILE")"


echo "$PRIV_INFO" > "$TMP_DIR/priv.tmp"

echo "$(date)" > "$TMP_DIR/host.tmp"
echo "$(hostname)" >> "$TMP_DIR/host.tmp"

echo "$(whoami)" > "$TMP_DIR/user.tmp"
echo "$(who)" >> "$TMP_DIR/user.tmp"

echo "$(pwd)" > "$TMP_DIR/loc.tmp"
echo "$(ls)" >> "$TMP_DIR/loc.tmp"


DISKS_FILE="$TMP_DIR/disks.tmp"
PARTITIONS_FILE="$TMP_DIR/partitions.tmp"
FILESYSTEMS_FILE="$TMP_DIR/filesystems.tmp"
MOUNTS_FILE="$TMP_DIR/mounts.tmp"
LVM_FILE="$TMP_DIR/lvm.tmp"
DOCKER_FILE="$TMP_DIR/docker.tmp"

# Physical disks
{
    echo "Name | Size | Sector size | Sector count | Model"

    while read -r name size model; do
        sector_size=$($SUDO_CMD blockdev --getss "/dev/$name" 2>/dev/null || echo "—")
        sector_count=$($SUDO_CMD blockdev --getsz "/dev/$name" 2>/dev/null || echo "—")

        echo "$name | $size | $sector_size | $sector_count | ${model:-—}"
    done < <(LC_ALL=C lsblk -dn -e7 -o NAME,SIZE,MODEL,TYPE | awk '$4 == "disk" {print $1, $2, $3}')
} > "$DISKS_FILE"

# Disk partitions
{
    echo "Partition | Parent disk | Size | Partition table | PARTUUID"

    while read -r name pkname size; do
        partuuid=$(blkid -s PARTUUID -o value "/dev/$name" 2>/dev/null || echo "—")
        table_type=$(lsblk -dn -o PTTYPE "/dev/$pkname" 2>/dev/null)
        echo "$name | ${pkname:-—} | $size | ${table_type:-—} | ${partuuid:-—}"
    done < <(LC_ALL=C lsblk -ln -o NAME,PKNAME,SIZE,TYPE | awk '$4 == "part" {print $1, $2, $3}')
} > "$PARTITIONS_FILE"

# Filesystems
{
    echo "Device | Filesystem | UUID | Label | Size | Used | Use%"

    declare -A seen_devices

    while IFS= read -r line; do
        eval "$line"

        [[ "$TYPE" != "part" && "$TYPE" != "lvm" ]] && continue
        [[ -n "${seen_devices[$NAME]}" ]] && continue
        seen_devices[$NAME]=1

        fs_info=$(blkid -o export "$NAME" 2>/dev/null)
        fstype=$(printf '%s\n' "$fs_info" | awk -F= '$1=="TYPE" {print substr($0,6)}')
	[[ "$TYPE" == "lvm" && -z "$fstype" ]] && continue
	[[ "$NAME" == *"_rmeta_"* || "$NAME" == *"_rimage_"* ]] && continue
        uuid=$(printf '%s\n' "$fs_info" | awk -F= '$1=="UUID" {print substr($0,6)}')
        label=$(printf '%s\n' "$fs_info" | awk -F= '$1=="LABEL" {print substr($0,7)}')

        size="—"
        used="—"
        percent="—"

        mountpoint=$(findmnt -rn -S "$NAME" -o TARGET | head -n 1)

        if [[ -n "$mountpoint" ]]; then
            df_info=$(df -hP "$mountpoint" | awk 'NR==2 {print $2, $3, $5}')
            if [[ -n "$df_info" ]]; then
                read -r size used percent <<< "$df_info"
            fi
        fi

        echo "$NAME | ${fstype:-—} | ${uuid:-—} | ${label:-—} | $size | $used | $percent"

    done < <(LC_ALL=C lsblk -P -p -o NAME,TYPE)
} > "$FILESYSTEMS_FILE"


# Mount points
{
    echo "Source | Mount point | Filesystem | Options"

	LC_ALL=C findmnt -rn -o SOURCE,TARGET,FSTYPE,OPTIONS |
	while read -r source target fstype options; do
    		[[ "$source" == /dev/* ]] || continue
    		echo "$source | $target | $fstype | $options"
	done
    echo
    echo "Entries in /etc/fstab without mounted filesystems:"

    while read -r spec mountpoint; do
        [[ -z "$spec" || "$spec" == \#* ]] && continue

        if ! findmnt -rn -M "$mountpoint" >/dev/null 2>&1; then
            echo "$spec | $mountpoint | NOT MOUNTED"
        fi
    done < <(awk '!/^#/ && NF >= 2 {print $1, $2}' /etc/fstab)
} > "$MOUNTS_FILE"

# LVM information
{
    if ! command -v pvs >/dev/null 2>&1 ||
       ! command -v vgs >/dev/null 2>&1 ||
       ! command -v lvs >/dev/null 2>&1; then
        echo "LVM is not used"
    else
        pv_data=$($SUDO_CMD pvs --noheadings --separator '|' -o pv_name,vg_name,pv_size,pv_free 2>/dev/null)
        vg_data=$($SUDO_CMD vgs --noheadings --separator '|' -o vg_name,pv_count,lv_count,vg_size,vg_free 2>/dev/null)
        lv_data=$($SUDO_CMD lvs --noheadings --separator '|' -o lv_name,vg_name,lv_size,lv_attr 2>/dev/null)

        if [[ -z "$pv_data$vg_data$lv_data" ]]; then
            echo "LVM is not used"
        else
            echo "Physical volumes:"
            echo "${pv_data:-No data}"

            echo
            echo "Volume groups:"
            echo "${vg_data:-No data}"

            echo
            echo "Logical volumes:"
            echo "${lv_data:-No data}"

            echo
            echo "Logical volume mapping and devices:"
            $SUDO_CMD lvs -a -o lv_name,vg_name,segtype,devices 2>/dev/null || echo "No data"
        fi
    fi
} > "$LVM_FILE"

# Docker
{
    if ! command -v docker >/dev/null 2>&1; then
        echo "Docker is not installed"

    elif ! systemctl is-active --quiet docker; then
        echo "Docker is installed, but the service is not running"

    else
        echo "Docker versions:"
        client_version=$($SUDO_CMD docker version --format '{{.Client.Version}}' 2>/dev/null)
        server_version=$($SUDO_CMD docker version --format '{{.Server.Version}}' 2>/dev/null)

        printf "Client: %s\nServer: %s\n" "${client_version:-N/A}" "${server_version:-N/A}"
        echo

        echo "Docker images (Repository | Tag | ID | Size):"
        images=$($SUDO_CMD docker images --format '{{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.Size}}' 2>/dev/null)

        if [[ -n "$images" ]]; then
            printf '%s\n' "$images" | column -t -s $'\t'
        else
            echo "No Docker images found"
        fi
        echo

        echo "Running containers (ID | Name | Image | Status | Ports):"
        containers=$($SUDO_CMD docker ps --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null)

        if [[ -n "$containers" ]]; then
            printf '%s\n' "$containers" | column -t -s $'\t'
        else
            echo "No running containers"
        fi
    fi
} > "$DOCKER_FILE"

{
    echo -n "Kernel & Arch: "
    uname -srm
    echo -n "OS version: "
    grep "PRETTY_NAME" /etc/os-release | cut -d= -f2 | tr -d '"' || echo "Debian Linux"
} > "$TMP_DIR/os_kernel.tmp"

{
    echo "CPU Model:     Apple Silicon (Virtual ARM64)"
    echo -n "Max Frequency / BogoMIPS: "
    grep -m 1 "BogoMIPS" /proc/cpuinfo | sed 's/BogoMIPS[[:space:]]*:[[:space:]]*//'
    echo -n "Logical Cores: "
    grep -c "^processor" /proc/cpuinfo
    echo "Cache info:"
    echo "Virtual Core Cache"
    echo -n "Total RAM:     "
    grep "MemTotal" /proc/meminfo | sed 's/MemTotal:[[:space:]]*//'
} > "$TMP_DIR/cpu_ram.tmp"

{
    echo -n "Motherboard: "
    if check_tool "dmidecode" "dmidecode" 2>/dev/null && [ -n "$($SUDO_CMD dmidecode -s baseboard-product-name 2>/dev/null)" ]; then
        $SUDO_CMD dmidecode -s baseboard-product-name 2>/dev/null
    else
        echo "Apple Silicon Virtual Board"
    fi

    echo -n "BIOS Version: "
    if check_tool "dmidecode" "dmidecode" 2>/dev/null && [ -n "$($SUDO_CMD dmidecode -s bios-version 2>/dev/null)" ]; then
        $SUDO_CMD dmidecode -s bios-version 2>/dev/null
    else
        echo "N/A (Virtual Machine)"
    fi

    echo -n "BIOS Date: "
    if check_tool "dmidecode" "dmidecode" 2>/dev/null && [ -n "$($SUDO_CMD dmidecode -s bios-release-date 2>/dev/null)" ]; then
        $SUDO_CMD dmidecode -s bios-release-date 2>/dev/null
    else
        echo "N/A"
    fi
} > "$TMP_DIR/board_bios.tmp"

if check_tool "lspci" "pciutils"; then
    lspci > "$TMP_DIR/pci.tmp" 2>/dev/null
fi
[ ! -s "$TMP_DIR/pci.tmp" ] && echo "No PCI devices" > "$TMP_DIR/pci.tmp"


HAS_LASTLOG2=0
check_tool "lastlog2" "lastlog2" && HAS_LASTLOG2=1

: > "$TMP_DIR/sec_users.tmp"
getent passwd | awk -F: '$3 == 0 || ($3 >= 1000 && $1 != "nobody") {print $1":"$3}' | while IFS=: read -r uname uid; do
    groups_list=$(id -nG "$uname" 2>/dev/null | tr ' ' ',')
    pass_date=$(LC_ALL=C $SUDO_CMD chage -l "$uname" 2>/dev/null | awk -F': ' '/Last password change/ {print $2}')
    [ -z "$pass_date" ] && pass_date="no data"

    last_in="no data"
    if [ "$HAS_LASTLOG2" -eq 1 ]; then
        ll_row=$(lastlog2 -u "$uname" 2>/dev/null | tail -n +2)
        if [ -n "$ll_row" ]; then
            if echo "$ll_row" | grep -qi "Never logged in"; then
                last_in="Never logged in"
            else
                last_in=$(echo "$ll_row" | awk '{$1=""; sub(/^ +/, ""); print}')
            fi
        fi
    fi

    printf "User: %-12s | UID: %-5s | Groups: %-18s | Password change: %-15s | Last login: %s\n" \
        "$uname" "$uid" "$groups_list" "$pass_date" "$last_in" >> "$TMP_DIR/sec_users.tmp"
done

: > "$TMP_DIR/sec_sshd.tmp"
if check_tool "sshd" "openssh-server"; then
    $SUDO_CMD sshd -T 2>/dev/null > "$TMP_DIR/sshd_eff.tmp"
    $SUDO_CMD grep -Eih '^\s*(PermitRootLogin|Port|LoginGraceTime|MaxAuthTries|PasswordAuthentication|PubkeyAuthentication)\b' \
        /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null > "$TMP_DIR/sshd_conf.tmp"

    for p in permitrootlogin port logingracetime maxauthtries passwordauthentication pubkeyauthentication; do
        val=$(awk -v param="$p" '$1 == param {print $2}' "$TMP_DIR/sshd_eff.tmp")
        conf_match=$(grep -i "^[[:space:]]*$p[[:space:]]" "$TMP_DIR/sshd_conf.tmp" | tail -n 1 | xargs)
        if [ -n "$conf_match" ]; then
            origin="explicit in config: $conf_match"
        else
            origin="default (not set in config)"
        fi
        printf "%-24s = %-8s (%s)\n" "$p" "${val:-n/a}" "$origin" >> "$TMP_DIR/sec_sshd.tmp"
    done
else
    echo "sshd server is not installed" > "$TMP_DIR/sec_sshd.tmp"
fi

ps -eo pid,ppid,user,%mem,comm --sort=-%mem | head -n 6 > "$TMP_DIR/sec_top5.tmp"

{
    echo "Users with empty password in /etc/shadow:"
    empty_pw=$($SUDO_CMD awk -F: '($2 == "") {print $1}' /etc/shadow 2>/dev/null)
    if [ -n "$empty_pw" ]; then
        echo "$empty_pw"
    else
        echo "  None found"
    fi

    echo "Users with UID 0 (excluding root):"
    uid0_users=$(getent passwd | awk -F: '($3 == 0 && $1 != "root") {print $1}')
    if [ -n "$uid0_users" ]; then
        echo "$uid0_users"
    else
        echo "  None found"
    fi
} > "$TMP_DIR/sec_suspicious.tmp"

find /usr/bin /usr/sbin -perm -4000 -type f 2>/dev/null | sort > "$TMP_DIR/sec_suid.tmp"


: > "$REPORT_FILE"
write_section "Privileges info" "$TMP_DIR/priv.tmp"
write_section "Host info" "$TMP_DIR/host.tmp"
write_section "User info" "$TMP_DIR/user.tmp"
write_section "Direction and files info" "$TMP_DIR/loc.tmp"
write_section "OS & Kernel info" "$TMP_DIR/os_kernel.tmp"
write_section "CPU & RAM info" "$TMP_DIR/cpu_ram.tmp"
write_section "Motherboard & BIOS info" "$TMP_DIR/board_bios.tmp"
write_section "PCI Devices" "$TMP_DIR/pci.tmp"

write_section "Users" "$TMP_DIR/sec_users.tmp"
write_section "sshd Parameters" "$TMP_DIR/sec_sshd.tmp"
write_section "Top-5 Processes" "$TMP_DIR/sec_top5.tmp"
write_section "Suspicious Accounts" "$TMP_DIR/sec_suspicious.tmp"
write_section "SUID Files" "$TMP_DIR/sec_suid.tmp"

write_section "Disks" "$DISKS_FILE"
write_section "Partitions" "$PARTITIONS_FILE"
write_section "Filesystems" "$FILESYSTEMS_FILE"
write_section "Mount points" "$MOUNTS_FILE"
write_section "LVM" "$LVM_FILE"
write_section "Docker" "$DOCKER_FILE"
log_run

echo "Done! Report (v5) saved to: $REPORT_FILE"
