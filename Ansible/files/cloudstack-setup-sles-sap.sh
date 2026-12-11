#!/usr/bin/env bash
#
# cloudstack-setup.sh — configuration & health checks for CloudStack on SUSE
#
# Targets: CloudStack 4.19 / 4.20 on SLES/openSUSE (zypper + systemd + firewalld + AppArmor)
#
# Usage:
#   ./cloudstack-setup.sh <mgmt|kvm-host> <check|configure> [options]
#
# Examples:
#   ./cloudstack-setup.sh mgmt check
#   ./cloudstack-setup.sh mgmt configure
#   ./cloudstack-setup.sh kvm-host check
#   ./cloudstack-setup.sh kvm-host configure
#   ./cloudstack-setup.sh guest-vm check <libvirt-domain> [root@hypervisor:22]
#   ./cloudstack-setup.sh guest-os check [root@guest:22]
#
# "check" never changes system state — it only reports PASS/WARN/FAIL.
# "configure" is idempotent: safe to re-run, only changes what's not
# already correct, and always checks-then-fixes.
#
# Edit the CONFIGURATION section below for your environment before
# running in "configure" mode.

set -uo pipefail

# ---------------------------------------------------------------------------
# CONFIGURATION — edit for your environment
# ---------------------------------------------------------------------------

CLOUDSTACK_VERSION="4.19"                 # 4.19 or 4.20
MGMT_SERVER_FQDN="cs-mgmt.example.local"  # FQDN of the management server
DB_HOST="127.0.0.1"                       # MySQL/MariaDB host (mgmt role only)
DB_PORT="3306"

NTP_SERVERS=("0.pool.ntp.org" "1.pool.ntp.org")

# KVM host networking — only used in "configure" mode on kvm-host, and only
# if BRIDGE_NAME does not already exist. Leave PHYSICAL_NIC empty to skip
# bridge creation entirely (recommended unless you have verified the NIC
# name for this specific host).
BRIDGE_NAME="cloudbr0"
PHYSICAL_NIC=""                           # e.g. "eth0" — leave blank to skip

# Ports that must be reachable on the management server
MGMT_TCP_PORTS=(8080 8250 8443 9090 8096)

# SUSE Best Practices — SAP HANA on KVM (SLES15 SP7), section 2.3
# "Configuring the KVM hypervisor version"
# https://documentation.suse.com/sbp/sap-15/html/SBP-SLES4SAP-HANAonKVM-SLES15SP7/index.html
SBP_HANA_OS_ID="sles"
SBP_HANA_OS_VERSION_ID="15.7"
SBP_HANA_KERNEL_PKG="kernel-default"
SBP_HANA_KERNEL_MAJOR="6.4"
SBP_HANA_KERNEL_MIN="6.4.0-150700.53.31"
SBP_HANA_LIBVIRT_PKG="libvirt"
SBP_HANA_LIBVIRT_MAJOR="11.0"
SBP_HANA_LIBVIRT_MIN="11.0.0-150700.4.13.1"
SBP_HANA_QEMU_PKG="qemu"
SBP_HANA_QEMU_MAJOR="9.2"
SBP_HANA_QEMU_MIN="9.2.4-150700.3.17.1"

# SUSE Best Practices — SAP HANA on KVM (SLES15 SP7), section 3:
# "Setting up and configuring the hypervisor"

# 3.2.2 Using virtual functions (SR-IOV). Off by default — this is
# optional, hardware/NIC-specific, and requires a reboot (IOMMU boot
# param). Set SBP_HANA_SRIOV_ENABLE=true and the PCI address below to
# actually create VFs in "configure" mode.
SBP_HANA_SRIOV_ENABLE=false
SBP_HANA_SRIOV_NIC_PCI_ADDR=""    # e.g. "17:00.0" — leave blank to skip VF creation
SBP_HANA_SRIOV_NUM_VFS=4

# 3.4.2 Tuning the generic host with tuned
SBP_HANA_TUNED_PROFILE="virtual-host"

# 3.4.5 Customizing the Linux kernel boot options. Leave blank to
# auto-calculate per section 3.4.6's worked example (~92% of total RAM in
# GiB, i.e. total minus ~8% reserved for the hypervisor OS).
SBP_HANA_HUGEPAGES=""

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"
PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
CHANGE_COUNT=0
GRUB_NEEDS_UPDATE=0

C_RESET="\033[0m"; C_RED="\033[31m"; C_GREEN="\033[32m"; C_YELLOW="\033[33m"; C_BLUE="\033[34m"

log_info()   { printf "%b[INFO]%b  %s\n" "$C_BLUE" "$C_RESET" "$1"; }
sbp_headline() {
    # $1 = SBP section number (e.g. "3.4.5"), $2 = the document's exact
    # section title. Printed at the top of every SBP check/configure
    # function so it's always clear which part of the SUSE Best Practices
    # guide a given block of output corresponds to.
    log_info "--- SUSE Best Practices SAP HANA on KVM, section $1: $2 ---"
}
log_pass()   { printf "%b[ OK ]%b  %s\n" "$C_GREEN" "$C_RESET" "$1"; PASS_COUNT=$((PASS_COUNT+1)); }
log_warn()   { printf "%b[WARN]%b  %s\n" "$C_YELLOW" "$C_RESET" "$1"; WARN_COUNT=$((WARN_COUNT+1)); }
log_fail()   { printf "%b[FAIL]%b  %s\n" "$C_RED" "$C_RESET" "$1"; FAIL_COUNT=$((FAIL_COUNT+1)); }
log_fix()    { printf "%b[FIX ]%b  %s\n" "$C_YELLOW" "$C_RESET" "$1"; CHANGE_COUNT=$((CHANGE_COUNT+1)); }

usage() {
    cat <<EOF
Usage:
  ${SCRIPT_NAME} <mgmt|kvm-host> <check|configure> [local|root@ipaddress[:port]]
  ${SCRIPT_NAME} guest-vm check <libvirt-domain> [local|root@hypervisor[:port]]
  ${SCRIPT_NAME} guest-os check [local|root@guest[:port]]

  mgmt|kvm-host      role to run checks/configuration for
  guest-vm           check a guest VM's libvirt definition on its hypervisor (SBP section 4)
  guest-os           check the guest OS inside a VM (SBP section 5)
  check              report-only, makes no changes
  configure          idempotent apply of fixes, then re-checks (mgmt and kvm-host only)
  local              run on this machine (default if omitted)
  root@ipaddress     run over SSH against a remote host instead (typically
                     used with kvm-host, to configure a hypervisor from the
                     management server or an admin workstation); a port may be
                     given as root@ipaddress:port
EOF
    exit 1
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "This script must be run as root." >&2
        exit 1
    fi
}

is_remote_target() {
    [[ "$1" != "local" ]]
}

validate_remote_target() {
    if [[ ! "$1" =~ ^[A-Za-z0-9_.-]+@[A-Za-z0-9_.:-]+$ ]]; then
        echo "Invalid target '$1' — expected 'local' or 'user@ipaddress' (e.g. root@192.0.2.20)" >&2
        exit 1
    fi
}

# NOTE: no BatchMode here — password auth is common for KVM hosts, and we
# want ssh/scp to prompt for a password when no key is set up. A control
# socket (multiplexing) is used so that password is only entered once, on
# the very first connection, and reused by scp and the final ssh exec.
SSH_CONTROL_PATH="/tmp/.cs-setup-ctl-$$"
SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
          -o ControlMaster=auto -o ControlPersist=60 -o "ControlPath=${SSH_CONTROL_PATH}")

# Optional: set SSH_PASSWORD in the environment to log in with a password without a prompt
# (needs sshpass). The password is passed with sshpass -e, so it is not on the command line.
ssh_run() {
    if [[ -n "${SSH_PASSWORD:-}" ]]; then
        SSHPASS="$SSH_PASSWORD" sshpass -e ssh "$@"
    else
        ssh "$@"
    fi
}

scp_run() {
    if [[ -n "${SSH_PASSWORD:-}" ]]; then
        SSHPASS="$SSH_PASSWORD" sshpass -e scp "$@"
    else
        scp "$@"
    fi
}

close_remote_control() {
    ssh -o "ControlPath=${SSH_CONTROL_PATH}" -O exit "$1" >/dev/null 2>&1
    rm -f "${SSH_CONTROL_PATH}" 2>/dev/null
}

run_remote() {
    local target="$1"; shift
    local remote_args="$*"
    local host="${target%%:*}" port="22"
    if [[ "$target" == *:* ]]; then port="${target##*:}"; fi
    local remote_path="/tmp/cloudstack-setup.$$.sh"

    log_info "Connecting to ${host} port ${port} (you may be prompted for a password)..."
    if ! ssh_run "${SSH_OPTS[@]}" -p "$port" "$host" true; then
        echo "Could not establish SSH connection to ${host}:${port} (check credentials/key-based auth, connectivity, and that the user has root privileges)." >&2
        close_remote_control "$host"
        exit 1
    fi

    log_info "Copying script to ${host}:${remote_path}"
    if ! scp_run -q -P "$port" "${SSH_OPTS[@]}" "$0" "${host}:${remote_path}"; then
        echo "Failed to copy script to ${host}" >&2
        close_remote_control "$host"
        exit 1
    fi

    log_info "Running '${remote_args}' on ${host}"
    ssh_run "${SSH_OPTS[@]}" -p "$port" -t "$host" \
        "chmod +x '${remote_path}' && '${remote_path}' ${remote_args} local; rc=\$?; rm -f '${remote_path}'; exit \$rc"
    local rc=$?
    close_remote_control "$host"
    exit $rc
}

require_suse() {
    if [[ ! -f /etc/os-release ]] || ! grep -qiE 'suse' /etc/os-release; then
        log_warn "This does not look like a SUSE system (/etc/os-release did not match). Continuing anyway."
    fi
}

port_open_locally() {
    # $1 = port (single, or "start-end" range not supported here — use ss grep)
    ss -ltnu 2>/dev/null | grep -q ":$1[[:space:]]"
}

tcp_reachable() {
    # $1 = host, $2 = port, $3 = timeout seconds (default 3)
    timeout "${3:-3}" bash -c "cat < /dev/null > /dev/tcp/$1/$2" 2>/dev/null
}

pkg_installed() {
    rpm -q "$1" >/dev/null 2>&1
}

pkg_version() {
    # prints "<version>-<release>" for an installed rpm, returns 1 if not
    # installed. Note: rpm prints "package X is not installed" to STDOUT
    # (not stderr) on some systems, so we must check its exit code rather
    # than relying on output redirection or emptiness.
    local out rc
    out="$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' "$1" 2>/dev/null)"
    rc=$?
    [[ $rc -eq 0 ]] || return 1
    printf '%s\n' "$out"
}

version_ge() {
    # $1 = installed "version-release", $2 = minimum "version-release"
    [[ "$1" == "$2" ]] && return 0
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

version_major_minor() {
    # extracts "X.Y" from a "version-release" string like "6.4.0-150700.53.31"
    local ver="${1%%-*}"
    echo "${ver}" | cut -d. -f1,2
}

install_pkg() {
    local pkg="$1"
    if pkg_installed "$pkg"; then
        return 0
    fi
    log_fix "Installing missing package: $pkg"
    zypper --non-interactive install "$pkg" >/dev/null 2>&1
}

ensure_pkg_min_version() {
    # Installs $1 if missing, or upgrades it via zypper if its installed
    # version is below the required minimum $2 ("version-release" form).
    local pkg="$1" required_min="$2"
    local installed
    if ! installed="$(pkg_version "$pkg")"; then
        log_fix "Installing missing package: $pkg"
        zypper --non-interactive install "$pkg" >/dev/null 2>&1
        installed="$(pkg_version "$pkg")"
    fi
    if [[ -n "$installed" ]] && ! version_ge "$installed" "$required_min"; then
        log_fix "Updating $pkg (${installed} -> latest available, minimum required ${required_min})"
        zypper --non-interactive update "$pkg" >/dev/null 2>&1
        if [[ "$pkg" == *kernel* ]]; then
            log_warn "Kernel package was updated — a reboot is required for it to take effect"
        fi
    fi
}

pattern_installed() {
    zypper --non-interactive search --installed-only -t pattern 2>/dev/null | grep -qw "$1"
}

calculate_hana_kvm_hugepages() {
    if [[ -n "$SBP_HANA_HUGEPAGES" ]]; then
        printf '%s\n' "$SBP_HANA_HUGEPAGES"
        return
    fi
    local total_kb total_gib
    total_kb="$(awk '/MemTotal/{print $2}' /proc/meminfo)"
    total_gib=$(( total_kb / 1024 / 1024 ))
    # SBP section 3.4.6's worked example: total RAM in GiB minus ~8% left
    # for the hypervisor OS (e.g. 6144 GiB -> ~5650 hugepages).
    printf '%s\n' $(( total_gib * 92 / 100 ))
}

grub_cmdline_current() {
    local grub="/etc/default/grub"
    [[ -f "$grub" ]] || return 1
    sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"$/\1/p' "$grub"
}

grub_cmdline_has_param() {
    # $1 = the exact "key=value" (or bare flag) token to look for
    local full="$1" current
    current="$(grub_cmdline_current)" || return 1
    [[ -n "$current" ]] || return 1
    printf '%s\n' "$current" | grep -qE "(^| )${full//./\\.}( |$)"
}

ensure_grub_cmdline_param() {
    # $1 = param key to match on (word before "="), $2 = full "key=value"
    # (or bare flag) to ensure is present with that exact value. Replaces
    # an existing differently-valued occurrence of the same key, appends
    # otherwise. Sets GRUB_NEEDS_UPDATE=1 and requires a reboot + a grub
    # config regen (update-bootloader) to actually take effect.
    local key="$1" full="$2"
    local grub="/etc/default/grub"
    if [[ ! -f "$grub" ]]; then
        log_warn "${grub} not found — cannot set kernel boot parameter '${full}'"
        return
    fi

    local current
    current="$(grub_cmdline_current)"

    if grub_cmdline_has_param "$full"; then
        return 0
    fi

    local escaped_key new
    escaped_key="$(printf '%s' "$key" | sed 's/[.[*^$/]/\\&/g')"
    if printf '%s\n' "$current" | grep -qE "(^| )${escaped_key}(=[^ ]*)?( |$)"; then
        new="$(printf '%s\n' "$current" | sed -E "s/(^| )${escaped_key}(=[^ ]*)?( |$)/\1${full}\3/")"
    else
        new="${current} ${full}"
    fi
    new="$(printf '%s\n' "$new" | sed -E 's/^ +| +$//g; s/ +/ /g')"

    cp -n "$grub" "${grub}.bak.$(date +%s)" 2>/dev/null || true
    sed -i "s#^GRUB_CMDLINE_LINUX_DEFAULT=\".*\"#GRUB_CMDLINE_LINUX_DEFAULT=\"${new}\"#" "$grub"
    log_fix "Set kernel boot parameter '${full}' in ${grub}"
    GRUB_NEEDS_UPDATE=1
}

finalize_grub_updates() {
    if [[ "$GRUB_NEEDS_UPDATE" -eq 1 ]]; then
        log_fix "Regenerating GRUB configuration (update-bootloader)"
        update-bootloader >/dev/null 2>&1
        log_warn "Kernel boot parameters changed — a reboot is required for them to take effect"
    fi
}

service_enabled_active() {
    systemctl is-enabled "$1" >/dev/null 2>&1 && systemctl is-active "$1" >/dev/null 2>&1
}

unit_is_masked() {
    # `systemctl is-enabled` exits non-zero for a masked unit (it only
    # exits 0 for "enabled"), and this script runs with `set -o pipefail`,
    # so piping its output into `grep` would have pipefail clobber grep's
    # exit status with systemctl's — always evaluating false even when
    # masked. Capture the output instead of piping it.
    local state
    state="$(systemctl is-enabled "$1" 2>/dev/null)"
    [[ "$state" == "masked" ]]
}

ensure_service_enabled_started() {
    local svc="$1"
    if service_enabled_active "$svc"; then
        return 0
    fi
    # Clears any stuck "start request repeated too quickly" rate-limit state
    # left over from a prior crash loop (harmless no-op otherwise).
    systemctl reset-failed "$svc" 2>/dev/null
    log_fix "Enabling and starting $svc"
    systemctl enable --now "$svc" >/dev/null 2>&1
}

firewalld_active() {
    systemctl is-active firewalld >/dev/null 2>&1
}

firewalld_port_open() {
    # $1 = port or range like 5900-6100, $2 = protocol (tcp/udp)
    firewall-cmd --list-ports 2>/dev/null | grep -qw "$1/$2"
}

ensure_firewalld_port() {
    local portspec="$1" proto="$2"
    if ! firewalld_active; then
        log_warn "firewalld is not active — cannot verify/open port ${portspec}/${proto}"
        return
    fi
    if firewalld_port_open "$portspec" "$proto"; then
        return 0
    fi
    log_fix "Opening firewalld port ${portspec}/${proto}"
    firewall-cmd --permanent --add-port="${portspec}/${proto}" >/dev/null 2>&1
    firewall-cmd --reload >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Common checks (both roles)
# ---------------------------------------------------------------------------

check_hostname_fqdn() {
    local fqdn
    fqdn="$(hostname -f 2>/dev/null || true)"
    if [[ -z "$fqdn" || "$fqdn" != *.* ]]; then
        log_fail "hostname -f does not return a fully-qualified domain name (got: '${fqdn}')"
    else
        log_pass "hostname -f returns FQDN: ${fqdn}"
    fi

    if getent hosts "$(hostname)" >/dev/null 2>&1 || grep -qE "^\s*[0-9]" /etc/hosts && grep -q "$(hostname)" /etc/hosts; then
        log_pass "hostname resolves via /etc/hosts or DNS"
    else
        log_warn "hostname does not appear to resolve — CloudStack is sensitive to this"
    fi
}

fix_hostname_fqdn() {
    if ! grep -q "$(hostname)" /etc/hosts 2>/dev/null; then
        local ip
        ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
        if [[ -n "$ip" ]]; then
            log_fix "Adding $(hostname) to /etc/hosts"
            echo "${ip} $(hostname -f 2>/dev/null || hostname) $(hostname)" >> /etc/hosts
        fi
    fi
}

check_time_sync() {
    if ! pkg_installed chrony; then
        log_warn "chrony not installed — time sync required for CloudStack, especially on KVM hosts vs mgmt server"
        return
    fi
    if service_enabled_active chronyd; then
        log_pass "chronyd is enabled and running"
    else
        log_fail "chronyd is not enabled/running"
    fi
    if command -v chronyc >/dev/null 2>&1; then
        if chronyc tracking 2>/dev/null | grep -q "Leap status.*Normal"; then
            log_pass "chrony reports normal leap status (synced)"
        else
            log_warn "chrony leap status not confirmed 'Normal' — check 'chronyc tracking'"
        fi
    fi
}

configure_time_sync() {
    install_pkg chrony
    if [[ ${#NTP_SERVERS[@]} -gt 0 ]] && [[ -f /etc/chrony.conf ]]; then
        for server in "${NTP_SERVERS[@]}"; do
            if ! grep -q "^server ${server}" /etc/chrony.conf; then
                log_fix "Adding NTP server ${server} to /etc/chrony.conf"
                echo "server ${server} iburst" >> /etc/chrony.conf
            fi
        done
    fi
    ensure_service_enabled_started chronyd
}

check_selinux_apparmor() {
    if command -v aa-status >/dev/null 2>&1; then
        if aa-status --enabled >/dev/null 2>&1; then
            log_info "AppArmor is enabled — see role-specific checks for libvirtd/qemu profile status"
        else
            log_pass "AppArmor is not enforcing (disabled)"
        fi
    else
        log_info "AppArmor tooling not found — skipping"
    fi
}

check_disk_space() {
    local path="$1" min_gb="$2"
    local avail_kb avail_gb
    avail_kb="$(df --output=avail -k "$path" 2>/dev/null | tail -1 | tr -d ' ')"
    if [[ -z "$avail_kb" ]]; then
        log_warn "Could not determine free space on ${path}"
        return
    fi
    avail_gb=$((avail_kb / 1024 / 1024))
    if [[ $avail_gb -ge $min_gb ]]; then
        log_pass "${path} has ${avail_gb}GB free (>= ${min_gb}GB required)"
    else
        log_fail "${path} has only ${avail_gb}GB free (< ${min_gb}GB required)"
    fi
}

# ---------------------------------------------------------------------------
# Management server checks/config
# ---------------------------------------------------------------------------

check_mgmt_java() {
    if ! command -v java >/dev/null 2>&1; then
        log_fail "java not found — CloudStack ${CLOUDSTACK_VERSION} requires OpenJDK 11 or 17"
        return
    fi
    local ver
    ver="$(java -version 2>&1 | head -1)"
    if echo "$ver" | grep -qE '"(11|17)\.'; then
        log_pass "Java version OK: ${ver}"
    else
        log_warn "Unexpected Java version: ${ver} (expected 11 or 17)"
    fi
}

configure_mgmt_java() {
    if ! command -v java >/dev/null 2>&1; then
        install_pkg java-17-openjdk
    fi
}

check_mgmt_package_service() {
    if pkg_installed cloudstack-management; then
        log_pass "cloudstack-management package is installed"
    else
        log_fail "cloudstack-management package is NOT installed"
        return
    fi
    if service_enabled_active cloudstack-management; then
        log_pass "cloudstack-management service is enabled and running"
    else
        log_fail "cloudstack-management service is not enabled/running"
    fi
}

configure_mgmt_package_service() {
    if ! pkg_installed cloudstack-management; then
        log_warn "cloudstack-management is not installed — add the CloudStack zypper repo and install it manually before re-running configure (package source is environment-specific, not automated here)"
        return
    fi
    ensure_service_enabled_started cloudstack-management
}

check_mgmt_db() {
    if tcp_reachable "$DB_HOST" "$DB_PORT" 3; then
        log_pass "Database reachable at ${DB_HOST}:${DB_PORT}"
    else
        log_fail "Cannot reach database at ${DB_HOST}:${DB_PORT}"
    fi
    if [[ "$DB_HOST" =~ ^(127\.0\.0\.1|localhost)$ ]]; then
        if pkg_installed mariadb || pkg_installed mariadb-server; then
            log_pass "mariadb package present locally"
            if service_enabled_active mariadb; then
                log_pass "mariadb service is enabled and running"
            else
                log_fail "mariadb service is not enabled/running"
            fi
        else
            log_warn "DB_HOST is local but no mariadb package detected — check DB_HOST setting if DB is remote"
        fi
    fi
}

configure_mgmt_db() {
    if [[ "$DB_HOST" =~ ^(127\.0\.0\.1|localhost)$ ]] && (pkg_installed mariadb || pkg_installed mariadb-server); then
        ensure_service_enabled_started mariadb
    fi
}

check_mgmt_firewall_ports() {
    for port in "${MGMT_TCP_PORTS[@]}"; do
        if firewalld_active; then
            if firewalld_port_open "$port" tcp; then
                log_pass "firewalld allows tcp/${port}"
            else
                log_fail "firewalld does NOT allow tcp/${port}"
            fi
        else
            log_warn "firewalld inactive — cannot verify tcp/${port} is permitted"
        fi
    done
}

configure_mgmt_firewall_ports() {
    ensure_service_enabled_started firewalld
    for port in "${MGMT_TCP_PORTS[@]}"; do
        ensure_firewalld_port "$port" tcp
    done
}

run_mgmt_checks() {
    log_info "=== Management server checks ==="
    check_hostname_fqdn
    check_time_sync
    check_selinux_apparmor
    check_disk_space /var 20
    check_disk_space /usr 5
    check_mgmt_java
    check_mgmt_package_service
    check_mgmt_db
    check_mgmt_firewall_ports
}

run_mgmt_configure() {
    log_info "=== Management server configuration ==="
    fix_hostname_fqdn
    configure_time_sync
    configure_mgmt_java
    configure_mgmt_package_service
    configure_mgmt_db
    configure_mgmt_firewall_ports
    log_info "--- Re-checking after configuration ---"
    run_mgmt_checks
}

# ---------------------------------------------------------------------------
# KVM host checks/config
# ---------------------------------------------------------------------------

# SUSE Best Practices — SAP HANA on KVM (SLES15 SP7), section 2.3:
# "Configuring the KVM hypervisor version". Checks OS/subscription and the
# minimum kernel/libvirt/qemu package versions. This is check-only: bumping
# the kernel/hypervisor stack on a host that may carry running VMs is not
# something this script will do unattended — see the WARN/FAIL messages for
# what to fix manually.
check_kvm_sbp_hana_hypervisor_version() {
    sbp_headline "2.3" "Configuring the KVM hypervisor version"

    local os_id="" os_version_id=""
    if [[ -f /etc/os-release ]]; then
        os_id="$(source /etc/os-release; echo "$ID")"
        os_version_id="$(source /etc/os-release; echo "$VERSION_ID")"
    fi
    if [[ "$os_id" == "$SBP_HANA_OS_ID" && "$os_version_id" == "$SBP_HANA_OS_VERSION_ID" ]]; then
        log_pass "OS is ${os_id} ${os_version_id} (matches required SLES for SAP Applications 15 SP7)"
    else
        log_fail "OS is '${os_id} ${os_version_id}', expected '${SBP_HANA_OS_ID} ${SBP_HANA_OS_VERSION_ID}' (SLES for SAP Applications 15 SP7)"
    fi

    if command -v SUSEConnect >/dev/null 2>&1; then
        if SUSEConnect -s 2>/dev/null | grep -qi "Virtual Machines"; then
            log_pass "'Unlimited Virtual Machines' subscription/extension appears registered"
        else
            log_warn "Could not confirm the 'Unlimited Virtual Machines' subscription is registered (SUSEConnect -s) — required by the SAP HANA on KVM best practices guide"
        fi
    else
        log_warn "SUSEConnect not found — cannot verify 'Unlimited Virtual Machines' subscription status"
    fi

    _check_sbp_component() {
        local label="$1" pkg="$2" required_major="$3" required_min="$4"
        local installed
        if ! installed="$(pkg_version "$pkg")"; then
            log_fail "${label} package '${pkg}' is not installed"
            return
        fi
        local major
        major="$(version_major_minor "$installed")"
        if [[ "$major" != "$required_major" ]]; then
            log_fail "${label} ${installed} is major version ${major}, required major version is ${required_major}"
            return
        fi
        if version_ge "$installed" "$required_min"; then
            log_pass "${label} ${installed} meets minimum required version ${required_min}"
        else
            log_fail "${label} ${installed} is below minimum required version ${required_min}"
        fi
    }

    _check_sbp_component "kernel" "$SBP_HANA_KERNEL_PKG" "$SBP_HANA_KERNEL_MAJOR" "$SBP_HANA_KERNEL_MIN"
    _check_sbp_component "libvirt" "$SBP_HANA_LIBVIRT_PKG" "$SBP_HANA_LIBVIRT_MAJOR" "$SBP_HANA_LIBVIRT_MIN"
    _check_sbp_component "qemu" "$SBP_HANA_QEMU_PKG" "$SBP_HANA_QEMU_MAJOR" "$SBP_HANA_QEMU_MIN"

    unset -f _check_sbp_component
}

# Brings kernel/libvirt/qemu up to the minimum versions required by section
# 2.3. Installs if missing, upgrades via zypper if below minimum. A kernel
# update requires a reboot to take effect — this script will not reboot the
# host, it only warns.
configure_kvm_sbp_hana_hypervisor_version() {
    sbp_headline "2.3" "Configuring the KVM hypervisor version"
    ensure_pkg_min_version "$SBP_HANA_KERNEL_PKG" "$SBP_HANA_KERNEL_MIN"
    ensure_pkg_min_version "$SBP_HANA_LIBVIRT_PKG" "$SBP_HANA_LIBVIRT_MIN"
    ensure_pkg_min_version "$SBP_HANA_QEMU_PKG" "$SBP_HANA_QEMU_MIN"
}

# --- SBP section 3.1: Installing the KVM hypervisor -------------------------

check_kvm_sbp_hypervisor_install() {
    sbp_headline "3.1" "Installing the KVM hypervisor"
    if pattern_installed kvm_server; then
        log_pass "zypper pattern kvm_server is installed"
    else
        log_fail "zypper pattern kvm_server is not installed (SBP 3.1)"
    fi
    if pattern_installed kvm_tools; then
        log_pass "zypper pattern kvm_tools is installed"
    else
        log_fail "zypper pattern kvm_tools is not installed (SBP 3.1)"
    fi
    if pkg_installed hwloc; then
        log_pass "hwloc (lstopo) is installed"
    else
        log_warn "hwloc (lstopo) is not installed — optional per SBP 3.1, useful for NUMA topology inspection"
    fi
}

configure_kvm_sbp_hypervisor_install() {
    sbp_headline "3.1" "Installing the KVM hypervisor"
    if ! pattern_installed kvm_server || ! pattern_installed kvm_tools; then
        log_fix "Installing zypper patterns kvm_server and kvm_tools"
        zypper --non-interactive install -t pattern kvm_server kvm_tools >/dev/null 2>&1
    fi
    install_pkg hwloc
}

# --- SBP section 3.2.2 (+3.2.2.1): Using virtual functions (SR-IOV) --------
# Off by default (SBP_HANA_SRIOV_ENABLE=false) — optional, hardware/NIC
# specific, and requires a reboot for the IOMMU boot parameters to take
# effect. VF creation additionally requires the exact PCI address of the
# SR-IOV-capable NIC, which cannot be guessed generically.

check_kvm_sbp_sriov() {
    sbp_headline "3.2.2" "Using virtual functions"
    if [[ "$SBP_HANA_SRIOV_ENABLE" != "true" ]]; then
        log_info "SR-IOV not enabled in config (SBP_HANA_SRIOV_ENABLE=false) — skipping SBP 3.2.2 checks"
        return
    fi

    if grub_cmdline_has_param "intel_iommu=on" && grub_cmdline_has_param "iommu=pt"; then
        log_pass "GRUB_CMDLINE_LINUX_DEFAULT has intel_iommu=on iommu=pt"
    else
        log_fail "GRUB_CMDLINE_LINUX_DEFAULT is missing intel_iommu=on iommu=pt (SBP 3.2.2.1) — required for PCI passthrough/SR-IOV"
    fi

    if grep -qw "intel_iommu=on" /proc/cmdline 2>/dev/null; then
        log_pass "running kernel has intel_iommu=on active"
    else
        log_warn "running kernel does not have intel_iommu=on active — a reboot is needed after the grub change takes effect"
    fi

    if [[ -z "$SBP_HANA_SRIOV_NIC_PCI_ADDR" ]]; then
        log_warn "SBP_HANA_SRIOV_NIC_PCI_ADDR is not set — skipping NIC-specific SR-IOV checks"
        return
    fi

    if lspci -vs "$SBP_HANA_SRIOV_NIC_PCI_ADDR" 2>/dev/null | grep -q "Single Root I/O Virtualization"; then
        log_pass "NIC at ${SBP_HANA_SRIOV_NIC_PCI_ADDR} supports SR-IOV"
    else
        log_fail "NIC at ${SBP_HANA_SRIOV_NIC_PCI_ADDR} does not report SR-IOV support — check BIOS/firmware settings"
    fi

    local vf_path="/sys/bus/pci/devices/0000:${SBP_HANA_SRIOV_NIC_PCI_ADDR}/sriov_numvfs"
    if [[ -f "$vf_path" ]]; then
        local current_vfs
        current_vfs="$(cat "$vf_path" 2>/dev/null)"
        if [[ "$current_vfs" == "$SBP_HANA_SRIOV_NUM_VFS" ]]; then
            log_pass "sriov_numvfs is ${current_vfs} (matches configured ${SBP_HANA_SRIOV_NUM_VFS})"
        else
            log_fail "sriov_numvfs is '${current_vfs}', expected ${SBP_HANA_SRIOV_NUM_VFS}"
        fi
    else
        log_fail "${vf_path} not found — driver may not be SR-IOV capable or loaded"
    fi

    if [[ -x /etc/init.d/after.local ]] && grep -q "sriov_numvfs" /etc/init.d/after.local 2>/dev/null; then
        log_pass "/etc/init.d/after.local persists the SR-IOV VF count across reboots"
    else
        log_fail "/etc/init.d/after.local does not persist sriov_numvfs — VFs would be lost on reboot"
    fi
}

configure_kvm_sbp_sriov() {
    sbp_headline "3.2.2" "Using virtual functions"
    if [[ "$SBP_HANA_SRIOV_ENABLE" != "true" ]]; then
        log_info "SR-IOV not enabled in config (SBP_HANA_SRIOV_ENABLE=false) — nothing to configure"
        return
    fi

    ensure_grub_cmdline_param "intel_iommu" "intel_iommu=on"
    ensure_grub_cmdline_param "iommu" "iommu=pt"

    if [[ -z "$SBP_HANA_SRIOV_NIC_PCI_ADDR" ]]; then
        log_warn "SBP_HANA_SRIOV_ENABLE=true but SBP_HANA_SRIOV_NIC_PCI_ADDR is not set — skipping VF creation. Set it to the NIC's PCI address (e.g. 17:00.0) and re-run."
        return
    fi

    local vf_path="/sys/bus/pci/devices/0000:${SBP_HANA_SRIOV_NIC_PCI_ADDR}/sriov_numvfs"
    if [[ -f "$vf_path" ]]; then
        local current_vfs
        current_vfs="$(cat "$vf_path" 2>/dev/null)"
        if [[ "$current_vfs" != "$SBP_HANA_SRIOV_NUM_VFS" ]]; then
            log_fix "Setting sriov_numvfs to ${SBP_HANA_SRIOV_NUM_VFS} on ${SBP_HANA_SRIOV_NIC_PCI_ADDR}"
            echo "$SBP_HANA_SRIOV_NUM_VFS" > "$vf_path" 2>/dev/null
        fi
    else
        log_warn "${vf_path} not found — cannot create virtual functions (check the PCI address and that the driver is loaded)"
    fi

    local after_local="/etc/init.d/after.local"
    if [[ ! -f "$after_local" ]] || ! grep -q "sriov_numvfs" "$after_local" 2>/dev/null; then
        log_fix "Writing ${after_local} to persist sriov_numvfs across reboots"
        [[ -f "$after_local" ]] || printf '#!/bin/sh\n' > "$after_local"
        {
            echo "# cloudstack-setup: SR-IOV VF persistence for ${SBP_HANA_SRIOV_NIC_PCI_ADDR}"
            echo "echo ${SBP_HANA_SRIOV_NUM_VFS} > /sys/bus/pci/devices/0000:${SBP_HANA_SRIOV_NIC_PCI_ADDR}/sriov_numvfs"
        } >> "$after_local"
        chmod +x "$after_local"
    fi
}

# --- SBP section 3.4.1: Installing vhostmd ----------------------------------

check_kvm_sbp_vhostmd() {
    sbp_headline "3.4.1" "Installing vhostmd"
    if pkg_installed vhostmd; then
        log_pass "vhostmd package is installed"
    else
        log_fail "vhostmd package is not installed (SBP 3.4.1)"
    fi
    if service_enabled_active vhostmd; then
        log_pass "vhostmd service is enabled and running"
    else
        log_fail "vhostmd service is not enabled/running (SBP 3.4.1)"
    fi
}

configure_kvm_sbp_vhostmd() {
    sbp_headline "3.4.1" "Installing vhostmd"
    install_pkg vhostmd
    if pkg_installed vhostmd; then
        ensure_service_enabled_started vhostmd
    fi
}

# --- SBP section 3.4.2 (+3.4.2.1): Tuning the host with tuned --------------

check_kvm_sbp_tuned() {
    sbp_headline "3.4.2" "Tuning the generic host with tuned"
    if pkg_installed tuned; then
        log_pass "tuned package is installed"
    else
        log_fail "tuned package is not installed (SBP 3.4.2)"
    fi
    if service_enabled_active tuned; then
        log_pass "tuned service is enabled and running"
    else
        log_fail "tuned service is not enabled/running (SBP 3.4.2)"
    fi
    if command -v tuned-adm >/dev/null 2>&1; then
        local active_profile
        active_profile="$(tuned-adm active 2>/dev/null | sed -n 's/^Current active profile: //p')"
        if [[ "$active_profile" == "$SBP_HANA_TUNED_PROFILE" ]]; then
            log_pass "tuned active profile is '${active_profile}'"
        elif [[ "$active_profile" == "sap-hana" ]]; then
            log_fail "tuned active profile is 'sap-hana' — SBP 3.4.2 explicitly says not to use this profile on the hypervisor, use '${SBP_HANA_TUNED_PROFILE}' instead"
        else
            log_fail "tuned active profile is '${active_profile:-unknown}', expected '${SBP_HANA_TUNED_PROFILE}' (SBP 3.4.2)"
        fi
    fi
    if command -v cpupower >/dev/null 2>&1; then
        local governor
        governor="$(cpupower -c 0 frequency-info -p 2>/dev/null | sed -n 's/.*governor "\(.*\)".*/\1/p')"
        if [[ "$governor" == "performance" ]]; then
            log_pass "CPU frequency governor is 'performance'"
        else
            log_warn "CPU frequency governor is '${governor:-unknown}', expected 'performance' (SBP 3.4.2.1) — the '${SBP_HANA_TUNED_PROFILE}' tuned profile should set this automatically"
        fi
    fi
}

configure_kvm_sbp_tuned() {
    sbp_headline "3.4.2" "Tuning the generic host with tuned"
    install_pkg tuned
    ensure_service_enabled_started tuned
    if command -v tuned-adm >/dev/null 2>&1; then
        local active_profile
        active_profile="$(tuned-adm active 2>/dev/null | sed -n 's/^Current active profile: //p')"
        if [[ "$active_profile" != "$SBP_HANA_TUNED_PROFILE" ]]; then
            log_fix "Setting tuned profile to ${SBP_HANA_TUNED_PROFILE} (was '${active_profile:-none}')"
            tuned-adm profile "$SBP_HANA_TUNED_PROFILE" >/dev/null 2>&1
        fi
    fi
}

# --- SBP section 3.4.3: irqbalance ------------------------------------------
# Inverted from the usual "ensure enabled" pattern: SBP says disable it.

check_kvm_sbp_irqbalance() {
    sbp_headline "3.4.3" "irqbalance"
    if service_enabled_active irqbalance; then
        log_fail "irqbalance is enabled/running — SBP 3.4.3 says to disable it on the hypervisor (latency reading /proc/irq/*)"
    else
        log_pass "irqbalance is disabled (as required by SBP 3.4.3)"
    fi
}

configure_kvm_sbp_irqbalance() {
    sbp_headline "3.4.3" "irqbalance"
    if service_enabled_active irqbalance; then
        log_fix "Stopping and disabling irqbalance"
        systemctl stop irqbalance.service 2>/dev/null
        systemctl disable irqbalance.service 2>/dev/null
    fi
}

# --- SBP section 3.4.4: Kernel Samepage Merging (KSM) -----------------------

check_kvm_sbp_ksm() {
    sbp_headline "3.4.4" "Kernel Samepage Merging (ksm)"
    local ksm_path="/sys/kernel/mm/ksm/run"
    if [[ ! -f "$ksm_path" ]]; then
        log_info "${ksm_path} not present — KSM not available on this kernel, nothing to check"
        return
    fi
    local val
    val="$(cat "$ksm_path" 2>/dev/null)"
    if [[ "$val" == "2" ]]; then
        log_pass "KSM is disabled (run=2, unmerged) per SBP 3.4.4"
    else
        log_fail "KSM run=${val}, expected 2 (disabled and unmerged) per SBP 3.4.4"
    fi
}

configure_kvm_sbp_ksm() {
    sbp_headline "3.4.4" "Kernel Samepage Merging (ksm)"
    local ksm_path="/sys/kernel/mm/ksm/run"
    if [[ -f "$ksm_path" ]]; then
        local val
        val="$(cat "$ksm_path" 2>/dev/null)"
        if [[ "$val" != "2" ]]; then
            log_fix "Setting ${ksm_path} to 2 (disable KSM and unmerge pages)"
            echo 2 > "$ksm_path" 2>/dev/null
        fi
    fi
    for svc in ksm ksmtuned; do
        if service_enabled_active "$svc" 2>/dev/null; then
            log_fix "Stopping and disabling ${svc} (would re-enable KSM on boot)"
            systemctl stop "${svc}.service" 2>/dev/null
            systemctl disable "${svc}.service" 2>/dev/null
        fi
    done
}

# --- SBP section 3.4.5 (+3.4.6): Kernel boot options ------------------------

SBP_HANA_BOOT_PARAMS=(
    "intremap:intremap=no_x2apic_optout"
    "intel_idle.max_cstate:intel_idle.max_cstate=0"
    "processor.max_cstate:processor.max_cstate=0"
    "intel_iommu:intel_iommu=on"
    "iommu:iommu=pt"
    "transparent_hugepage:transparent_hugepage=never"
    "default_hugepagesz:default_hugepagesz=1GB"
    "hugepagesz:hugepagesz=1GB"
    "numa_balancing:numa_balancing=disable"
    "kvm_intel.ple_gap:kvm_intel.ple_gap=0"
    "kvm_intel.ple_window:kvm_intel.ple_window=0"
    "mitigations:mitigations=auto"
    "kvm.nx_huge_pages:kvm.nx_huge_pages=off"
    "security:security=apparmor"
)

check_kvm_sbp_boot_options() {
    sbp_headline "3.4.5" "Customizing the Linux kernel boot options"
    if [[ ! -f /etc/default/grub ]]; then
        log_fail "/etc/default/grub not found"
        return
    fi
    for entry in "${SBP_HANA_BOOT_PARAMS[@]}"; do
        local full="${entry#*:}"
        if grub_cmdline_has_param "$full"; then
            log_pass "boot option '${full}' is set"
        else
            log_fail "boot option '${full}' is missing from GRUB_CMDLINE_LINUX_DEFAULT (SBP 3.4.5)"
        fi
    done

    local hugepages_target
    hugepages_target="$(calculate_hana_kvm_hugepages)"
    if grub_cmdline_has_param "hugepages=${hugepages_target}"; then
        log_pass "boot option 'hugepages=${hugepages_target}' is set"
    elif printf '%s\n' "$(grub_cmdline_current)" | grep -qE '(^| )hugepages=[0-9]+( |$)'; then
        log_warn "boot option 'hugepages=' is set but doesn't match the calculated value of ${hugepages_target} — verify SBP_HANA_HUGEPAGES / current RAM sizing"
    else
        log_fail "boot option 'hugepages=${hugepages_target}' is missing from GRUB_CMDLINE_LINUX_DEFAULT (SBP 3.4.5)"
    fi

    if grep -qw "hugepages=${hugepages_target}" /proc/cmdline 2>/dev/null; then
        log_pass "running kernel has hugepages=${hugepages_target} active"
    else
        log_warn "running kernel does not have the target hugepages value active — a reboot is required after grub changes"
    fi
}

configure_kvm_sbp_boot_options() {
    sbp_headline "3.4.5" "Customizing the Linux kernel boot options"
    for entry in "${SBP_HANA_BOOT_PARAMS[@]}"; do
        local key="${entry%%:*}" full="${entry#*:}"
        ensure_grub_cmdline_param "$key" "$full"
    done

    local hugepages_target
    hugepages_target="$(calculate_hana_kvm_hugepages)"
    ensure_grub_cmdline_param "hugepages" "hugepages=${hugepages_target}"
    log_info "Using hugepages=${hugepages_target} (override with SBP_HANA_HUGEPAGES; see section 3.4.6 for the calculation)"
}

check_kvm_virt_extensions() {
    if grep -qE 'vmx|svm' /proc/cpuinfo; then
        log_pass "CPU virtualization extensions present (vmx/svm)"
    else
        log_fail "No vmx/svm flag found in /proc/cpuinfo — hardware virtualization not available/enabled"
    fi
    if lsmod | grep -E '^kvm_(intel|amd)' >/dev/null; then
        log_pass "KVM kernel module loaded"
    else
        log_fail "kvm_intel/kvm_amd module not loaded"
    fi
    if [[ -e /dev/kvm ]]; then
        log_pass "/dev/kvm is present"
    else
        log_fail "/dev/kvm does not exist"
    fi
}

configure_kvm_virt_extensions() {
    if ! lsmod | grep -E '^kvm_(intel|amd)' >/dev/null; then
        local vendor
        vendor="$(grep -m1 vendor_id /proc/cpuinfo | awk '{print $3}')"
        if [[ "$vendor" == "GenuineIntel" ]]; then
            log_fix "Loading kvm_intel module"
            modprobe kvm_intel 2>/dev/null
        elif [[ "$vendor" == "AuthenticAMD" ]]; then
            log_fix "Loading kvm_amd module"
            modprobe kvm_amd 2>/dev/null
        fi
    fi
}

KVM_MODULAR_LIBVIRT_DAEMONS=(virtqemud virtnetworkd virtnodedevd virtsecretd virtstoraged virtinterfaced virtnwfilterd)

# libvirt 8+/11.x ships both the legacy monolithic libvirtd and a set of
# modular per-driver daemons. cloudstack-agent.service hard-declares
# Requires=libvirtd.service, so if the modular daemons are also active they
# fight libvirtd for the qemu driver/socket and destabilize it — confirmed
# on acs-kvm1, where this caused a repeating cloudstack-agent SIGTERM loop.
check_kvm_libvirt_modular_daemons() {
    local found_active=0
    for d in "${KVM_MODULAR_LIBVIRT_DAEMONS[@]}"; do
        if systemctl is-active --quiet "${d}.service" 2>/dev/null || systemctl is-active --quiet "${d}.socket" 2>/dev/null; then
            log_fail "modular libvirt daemon ${d} is active — conflicts with the legacy libvirtd that cloudstack-agent.service requires"
            found_active=1
        fi
    done
    if [[ $found_active -eq 0 ]]; then
        log_pass "no conflicting modular libvirt daemons (virtqemud/virtnetworkd/...) are active"
    fi
}

configure_kvm_libvirt_modular_daemons() {
    for d in "${KVM_MODULAR_LIBVIRT_DAEMONS[@]}"; do
        if systemctl is-active --quiet "${d}.service" 2>/dev/null || systemctl is-active --quiet "${d}.socket" 2>/dev/null \
           || systemctl is-enabled --quiet "${d}.service" 2>/dev/null || systemctl is-enabled --quiet "${d}.socket" 2>/dev/null; then
            log_fix "Stopping and disabling modular libvirt daemon ${d} (conflicts with legacy libvirtd)"
            systemctl stop "${d}.socket" "${d}-ro.socket" "${d}-admin.socket" "${d}.service" 2>/dev/null
            systemctl disable "${d}.socket" "${d}-ro.socket" "${d}-admin.socket" "${d}.service" 2>/dev/null
        fi
    done
}

check_kvm_packages_services() {
    for pkg in cloudstack-agent qemu libvirt bridge-utils; do
        if pkg_installed "$pkg"; then
            log_pass "package ${pkg} is installed"
        else
            log_fail "package ${pkg} is NOT installed"
        fi
    done
    for svc in libvirtd cloudstack-agent; do
        if service_enabled_active "$svc"; then
            log_pass "${svc} is enabled and running"
        else
            log_fail "${svc} is not enabled/running"
        fi
    done
    if pkg_installed cloudstack-agent; then
        if [[ -f /etc/default/cloudstack-agent ]] && grep -q '^JAVA_DEBUG=' /etc/default/cloudstack-agent; then
            log_pass "JAVA_DEBUG is defined in /etc/default/cloudstack-agent"
        else
            log_warn "JAVA_DEBUG is not defined in /etc/default/cloudstack-agent — cosmetic only, systemd logs an 'unset environment variable' warning on every agent start"
        fi
    fi
}

configure_kvm_packages_services() {
    for pkg in qemu libvirt bridge-utils; do
        install_pkg "$pkg"
    done
    if ! pkg_installed cloudstack-agent; then
        log_warn "cloudstack-agent is not installed — add the CloudStack zypper repo and install it manually before re-running configure"
    fi
    ensure_service_enabled_started libvirtd
    if pkg_installed cloudstack-agent; then
        ensure_service_enabled_started cloudstack-agent
        if [[ -f /etc/default/cloudstack-agent ]] && ! grep -q '^JAVA_DEBUG=' /etc/default/cloudstack-agent; then
            log_fix "Defining JAVA_DEBUG=\"\" in /etc/default/cloudstack-agent to silence systemd's unset-variable warning"
            echo 'JAVA_DEBUG=""' >> /etc/default/cloudstack-agent
        fi
    fi
}

check_kvm_libvirtd_config() {
    local conf="/etc/libvirt/libvirtd.conf"
    if [[ ! -f "$conf" ]]; then
        log_fail "${conf} not found"
        return
    fi
    if grep -qE '^\s*listen_tcp\s*=\s*1' "$conf"; then
        log_pass "libvirtd listen_tcp = 1"
    elif grep -qE '^\s*listen_tls\s*=\s*1' "$conf"; then
        log_pass "libvirtd listen_tls = 1 (listen_tcp not required)"
    else
        log_fail "libvirtd listen_tcp is not set to 1 in ${conf}"
    fi
    if grep -qE '^\s*auth_tcp\s*=\s*"none"' "$conf"; then
        log_pass "libvirtd auth_tcp = \"none\""
    else
        log_warn "libvirtd auth_tcp is not \"none\" — CloudStack agent typically expects this on a trusted management network"
    fi
    local using_listen_arg=0
    # libvirtd accepts the long (--listen) and short (-l) form of the flag
    if grep -Eq '^(LIBVIRTD_ARGS|libvirtd_opts)=(.*[[:space:]"])?(-l|--listen)([[:space:]"]|$)' /etc/sysconfig/libvirtd 2>/dev/null; then
        log_pass "libvirtd started with --listen"
        using_listen_arg=1
    else
        log_warn "libvirtd is not configured to start with --listen (/etc/sysconfig/libvirtd)"
    fi

    # libvirtd.service "Wants=" (not "Requires=") libvirtd.socket so that
    # --listen-based (non-activation) deployments remain possible, but
    # "Wants=" still tries to start libvirtd.socket on every libvirtd start
    # unless it's masked — and modern libvirtd refuses to start at all with
    # --listen while systemd activation sockets are in play. Confirmed the
    # hard way on acs-kvm1: this caused a cloudstack-agent restart loop.
    if [[ $using_listen_arg -eq 1 ]]; then
        if unit_is_masked libvirtd.socket; then
            log_pass "libvirtd.socket is masked (required alongside --listen)"
        else
            log_fail "libvirtd.socket is NOT masked while --listen is configured — libvirtd will fail to start ('--listen parameter not permitted with systemd activation sockets'), and since cloudstack-agent.service has Requires=libvirtd.service, that takes the agent down too"
        fi
    fi
}

configure_kvm_libvirtd_config() {
    local conf="/etc/libvirt/libvirtd.conf"
    [[ -f "$conf" ]] || return
    cp -n "$conf" "${conf}.bak.$(date +%s)" 2>/dev/null || true

    if grep -qE '^\s*#?\s*listen_tcp\s*=' "$conf"; then
        sed -i -E 's/^\s*#?\s*listen_tcp\s*=.*/listen_tcp = 1/' "$conf"
    else
        echo 'listen_tcp = 1' >> "$conf"
    fi
    log_fix "Set listen_tcp = 1 in ${conf}"

    if grep -qE '^\s*#?\s*auth_tcp\s*=' "$conf"; then
        sed -i -E 's/^\s*#?\s*auth_tcp\s*=.*/auth_tcp = "none"/' "$conf"
    else
        echo 'auth_tcp = "none"' >> "$conf"
    fi
    log_fix "Set auth_tcp = \"none\" in ${conf}"

    local sysconfig="/etc/sysconfig/libvirtd"
    if [[ -f "$sysconfig" ]] && ! grep -Eq '^(LIBVIRTD_ARGS|libvirtd_opts)=(.*[[:space:]"])?(-l|--listen)([[:space:]"]|$)' "$sysconfig"; then
        sed -i -E 's/^(LIBVIRTD_ARGS=)".*"/\1"--listen"/' "$sysconfig" 2>/dev/null
        if ! grep -q -- '--listen' "$sysconfig"; then
            echo 'LIBVIRTD_ARGS="--listen"' >> "$sysconfig"
        fi
        log_fix "Configured libvirtd to start with --listen"
    fi

    # libvirtd.service only "Wants=" (not "Requires=") libvirtd.socket, but
    # that's still enough for systemd to try starting it on every libvirtd
    # start, and libvirtd refuses to run with --listen while that socket is
    # startable ("--listen parameter not permitted with systemd activation
    # sockets"). Masking is the vendor-documented way to fully prevent it
    # from being pulled in (plain disable only removes the boot-time
    # enablement symlink, it does not stop a Wants= pull at runtime).
    if ! unit_is_masked libvirtd.socket; then
        log_fix "Masking libvirtd.socket (required for --listen to work — see libvirtd.service's own comment on Wants= vs Requires=)"
        systemctl stop libvirtd.socket 2>/dev/null
        systemctl mask libvirtd.socket >/dev/null 2>&1
    fi

    log_fix "Restarting libvirtd to apply configuration"
    systemctl restart libvirtd 2>/dev/null
}

check_kvm_bridge_sysctl() {
    local val
    val="$(sysctl -n net.bridge.bridge-nf-call-iptables 2>/dev/null || echo "")"
    if [[ "$val" == "0" ]]; then
        log_pass "net.bridge.bridge-nf-call-iptables = 0"
    else
        log_warn "net.bridge.bridge-nf-call-iptables is '${val}', expected 0 (bridged traffic being filtered by iptables can break guest networking)"
    fi
}

configure_kvm_bridge_sysctl() {
    modprobe br_netfilter 2>/dev/null || true
    local conf="/etc/sysctl.d/99-cloudstack-bridge.conf"
    cat > "$conf" <<EOF
net.bridge.bridge-nf-call-iptables = 0
net.bridge.bridge-nf-call-ip6tables = 0
net.bridge.bridge-nf-call-arptables = 0
EOF
    log_fix "Wrote ${conf} and applying with sysctl --system"
    sysctl --system >/dev/null 2>&1
}

check_kvm_bridge_iface() {
    if ip link show "$BRIDGE_NAME" >/dev/null 2>&1; then
        log_pass "Bridge ${BRIDGE_NAME} exists"
    else
        log_fail "Bridge ${BRIDGE_NAME} does not exist — required for guest networking"
    fi
}

configure_kvm_bridge_iface() {
    if ip link show "$BRIDGE_NAME" >/dev/null 2>&1; then
        return 0
    fi
    if [[ -z "$PHYSICAL_NIC" ]]; then
        log_warn "Bridge ${BRIDGE_NAME} missing and PHYSICAL_NIC is not set — skipping bridge creation. Set PHYSICAL_NIC at the top of this script and re-run to create it automatically, or create it manually."
        return
    fi
    if ! ip link show "$PHYSICAL_NIC" >/dev/null 2>&1; then
        log_warn "PHYSICAL_NIC=${PHYSICAL_NIC} does not exist on this host — skipping bridge creation"
        return
    fi
    log_fix "Creating bridge ${BRIDGE_NAME} over ${PHYSICAL_NIC} via wicked ifcfg files"
    cat > "/etc/sysconfig/network/ifcfg-${BRIDGE_NAME}" <<EOF
BOOTPROTO='dhcp'
STARTMODE='auto'
BRIDGE='yes'
BRIDGE_PORTS='${PHYSICAL_NIC}'
BRIDGE_STP='off'
EOF
    cat > "/etc/sysconfig/network/ifcfg-${PHYSICAL_NIC}" <<EOF
BOOTPROTO='none'
STARTMODE='auto'
EOF
    log_warn "Bridge config written but NOT applied automatically (risk of losing remote connectivity). Apply with: wicked ifreload ${PHYSICAL_NIC} ${BRIDGE_NAME}  — do this from local/console access."
}

check_kvm_apparmor_libvirt() {
    if ! command -v aa-status >/dev/null 2>&1; then
        log_info "AppArmor tooling not present — skipping libvirt/qemu profile check"
        return
    fi
    for profile in usr.sbin.libvirtd usr.lib.libvirt.virt-aa-helper; do
        if aa-status 2>/dev/null | grep "$profile" >/dev/null; then
            # aa-status lists profiles by program name (e.g. libvirtd) under the enforce header only
            local_name="${profile##*.}"
            if aa-status 2>/dev/null | sed -n '/profiles are in enforce mode/,/profiles are in complain mode/p' | grep -x "[[:space:]]*${local_name}" >/dev/null; then
                log_warn "AppArmor profile ${profile} is in enforce mode — CloudStack agent operations (snapshot/disk scripts) can be blocked; consider complain mode"
            else
                log_pass "AppArmor profile ${profile} is not enforcing"
            fi
        fi
    done
}

configure_kvm_apparmor_libvirt() {
    if ! command -v aa-complain >/dev/null 2>&1; then
        return
    fi
    for profile in /etc/apparmor.d/usr.sbin.libvirtd /etc/apparmor.d/usr.lib.libvirt.virt-aa-helper; do
        if [[ -f "$profile" ]]; then
            log_fix "Setting $(basename "$profile") to complain mode"
            aa-complain "$profile" >/dev/null 2>&1
        fi
    done
}

check_kvm_storage_clients() {
    for pkg in nfs-client open-iscsi; do
        if pkg_installed "$pkg"; then
            log_pass "package ${pkg} is installed"
        else
            log_warn "package ${pkg} is not installed — required if using that storage type"
        fi
    done
}

configure_kvm_storage_clients() {
    install_pkg nfs-client
    install_pkg open-iscsi
    ensure_service_enabled_started iscsid
}

run_kvm_checks() {
    log_info "=== KVM host checks ==="
    check_hostname_fqdn
    check_time_sync
    check_selinux_apparmor
    check_disk_space /var 10
    check_kvm_sbp_hana_hypervisor_version
    check_kvm_sbp_hypervisor_install
    check_kvm_sbp_sriov
    check_kvm_sbp_vhostmd
    check_kvm_sbp_tuned
    check_kvm_sbp_irqbalance
    check_kvm_sbp_ksm
    check_kvm_sbp_boot_options
    check_kvm_virt_extensions
    check_kvm_libvirt_modular_daemons
    check_kvm_packages_services
    check_kvm_libvirtd_config
    check_kvm_bridge_sysctl
    check_kvm_bridge_iface
    check_kvm_apparmor_libvirt
    check_kvm_storage_clients
}

run_kvm_configure() {
    log_info "=== KVM host configuration ==="
    GRUB_NEEDS_UPDATE=0
    fix_hostname_fqdn
    configure_time_sync
    configure_kvm_sbp_hana_hypervisor_version
    configure_kvm_sbp_hypervisor_install
    configure_kvm_sbp_sriov
    configure_kvm_sbp_vhostmd
    configure_kvm_sbp_tuned
    configure_kvm_sbp_irqbalance
    configure_kvm_sbp_ksm
    configure_kvm_sbp_boot_options
    finalize_grub_updates
    configure_kvm_virt_extensions
    configure_kvm_libvirt_modular_daemons
    configure_kvm_packages_services
    configure_kvm_libvirtd_config
    configure_kvm_bridge_sysctl
    configure_kvm_bridge_iface
    configure_kvm_apparmor_libvirt
    configure_kvm_storage_clients
    log_info "--- Re-checking after configuration ---"
    run_kvm_checks
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Guest VM checks: SUSE Best Practices for SAP HANA on KVM (SLES 15 SP7)
#   guest-vm check <domain>  runs on the hypervisor and checks the libvirt domain XML (section 4)
#   guest-os check           runs inside the guest and checks the OS settings (section 5)
# "must" settings in the guide are reported as FAIL, recommendations as WARN.
# ---------------------------------------------------------------------------

guest_vm_xml_checks() {
    # $1 = path to a libvirt domain XML. Prints one "STATUS|message" line per check.
    python3 - "$1" <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
PAGE_KIB = 1048576
UNITS = {'KiB': 1, 'MiB': 1024, 'GiB': 1024 * 1024}
results = []


def ok(m):
    results.append(('OK', m))


def warn(m):
    results.append(('WARN', m))


def fail(m):
    results.append(('FAIL', m))


def to_kib(value, unit):
    return int(value) * UNITS.get(unit or 'KiB', 1)


def parse_cpus(spec):
    cpus = set()
    for part in spec.split(','):
        part = part.strip()
        if '-' in part:
            a, b = part.split('-')
            cpus.update(range(int(a), int(b) + 1))
        elif part:
            cpus.add(int(part))
    return cpus


# SBP 4.2: virtual CPU model
cpu = root.find('cpu')
if cpu is None:
    fail('no <cpu> element in the domain XML')
else:
    if cpu.get('mode') == 'host-passthrough':
        ok('cpu mode is host-passthrough')
    else:
        fail("cpu mode is '%s', SBP 4.2 requires host-passthrough" % cpu.get('mode'))
    if cpu.get('check') == 'none':
        ok("cpu check is 'none'")
    else:
        warn("cpu check is '%s', SBP 4.2 requires check='none'" % cpu.get('check'))
    features = set(f.get('name') for f in cpu.findall('feature'))
    for name in ('rdtscp', 'invtsc', 'x2apic'):
        if name in features:
            ok('cpu feature %s is present' % name)
        else:
            fail('cpu feature %s is missing (SBP 4.2)' % name)

# SBP 4.3: memory and 1 GiB huge pages
total = None
mem_elem = root.find('memory')
cur_elem = root.find('currentMemory')
if mem_elem is None:
    fail('no <memory> element in the domain XML')
else:
    total = to_kib(mem_elem.text, mem_elem.get('unit'))
    if cur_elem is not None and to_kib(cur_elem.text, cur_elem.get('unit')) == total:
        ok('currentMemory equals memory (no ballooning)')
    else:
        fail('currentMemory differs from memory; SBP 4.3 requires them to be equal')
    if total % PAGE_KIB == 0:
        ok('total guest memory is a whole number of 1 GiB pages')
    else:
        fail('total guest memory is not a whole number of 1 GiB pages (SBP 4.3)')

page = root.find('memoryBacking/hugepages/page')
if page is None:
    fail('no memoryBacking/hugepages; SBP 4.3 requires 1 GiB huge pages for all guest memory')
elif page.get('unit', 'KiB') == 'KiB' and int(page.get('size', '0')) == PAGE_KIB:
    ok('guest memory is backed by 1 GiB huge pages')
else:
    fail('huge page size is %s %s, SBP 4.3 requires 1 GiB (1048576 KiB)' % (page.get('size'), page.get('unit')))

if root.find('memoryBacking/nosharepages') is not None:
    ok('nosharepages is set')
else:
    warn('nosharepages is not set (used in the SBP 4.3 example)')

# SBP 4.4: vCPU count, vNUMA topology and strict NUMA memory binding
vcpu_elem = root.find('vcpu')
vcpus = int(vcpu_elem.text) if vcpu_elem is not None and vcpu_elem.text else 0
if vcpu_elem is not None and vcpu_elem.get('placement') == 'static':
    ok('vcpu placement is static')
else:
    warn('vcpu placement is not static (SBP 4.4 expects static, pinned vCPUs)')

cells = root.findall('cpu/numa/cell')
if not cells:
    warn('no vNUMA cells in the cpu element; SBP 4.4 maps the host NUMA topology into the guest')
else:
    sizes = []
    covered = set()
    aligned = True
    for cell in cells:
        size = to_kib(cell.get('memory', '0'), cell.get('unit'))
        sizes.append(size)
        if size % PAGE_KIB != 0:
            aligned = False
        covered |= parse_cpus(cell.get('cpus', ''))
    if aligned:
        ok('each vNUMA cell has a whole number of 1 GiB pages')
    else:
        fail('a vNUMA cell does not have a whole number of 1 GiB pages (SBP 4.3)')
    if len(set(sizes)) == 1:
        ok('vNUMA cells are balanced')
    else:
        fail('vNUMA cells have different memory sizes; SBP 4.3 requires balanced cells')
    if total is not None and sum(sizes) == total:
        ok('vNUMA cells add up to the guest memory')
    elif total is not None:
        warn('vNUMA cells add up to %d KiB, guest memory is %d KiB' % (sum(sizes), total))
    if vcpus and covered == set(range(vcpus)):
        ok('vNUMA cells cover all %d vCPUs' % vcpus)
    elif vcpus:
        fail('vNUMA cells do not cover vCPUs 0-%d (SBP 4.4)' % (vcpus - 1))

numatune = root.find('numatune/memory')
if numatune is None:
    fail('no <numatune> memory element; SBP 4.4 requires strict NUMA memory binding')
elif numatune.get('mode') == 'strict':
    ok('numatune memory mode is strict')
else:
    fail("numatune memory mode is '%s', SBP 4.4 requires strict" % numatune.get('mode'))

pins = root.findall('cputune/vcpupin')
if pins and vcpus and len(pins) == vcpus:
    ok('all vCPUs are pinned to host CPUs')
elif pins:
    warn('%d of %d vCPUs are pinned (SBP 4.4)' % (len(pins), vcpus))
else:
    warn('no vCPU pinning (cputune/vcpupin); SBP 4.4 pins the vCPUs to host CPUs')

# SBP 4.8: clocks and timers
clock = root.find('clock')
if clock is not None and clock.get('offset') == 'utc':
    ok('clock offset is utc')
else:
    warn("clock offset is not 'utc' (SBP 4.8)")
timers = {}
if clock is not None:
    timers = dict((t.get('name'), t) for t in clock.findall('timer'))
expected = [('rtc', 'tickpolicy', 'catchup'), ('pit', 'tickpolicy', 'delay'), ('hpet', 'present', 'no')]
for name, attr, value in expected:
    timer = timers.get(name)
    if timer is not None and timer.get(attr) == value:
        ok('timer %s has %s=%s' % (name, attr, value))
    else:
        warn('timer %s should have %s=%s (SBP 4.8)' % (name, attr, value))

# SBP 4.9: dedicated hint for pinned vCPUs
hint = root.find('features/kvm/hint-dedicated')
if hint is not None and hint.get('state') == 'on':
    ok('kvm hint-dedicated is on')
else:
    warn('kvm hint-dedicated is not on (SBP 4.9)')

for status, msg in results:
    print('%s|%s' % (status, msg))
PY
}

guest_vm_checks() {
    local domain="$1"
    if ! command -v virsh >/dev/null 2>&1; then
        log_fail "virsh is not installed; run guest-vm checks on the hypervisor"
        return
    fi
    if ! virsh dominfo "$domain" >/dev/null 2>&1; then
        log_fail "libvirt domain '${domain}' not found on this host"
        return
    fi
    local state
    state="$(virsh domstate "$domain" 2>/dev/null)"
    if [[ "$state" == "running" ]]; then
        log_pass "domain ${domain} is running"
    else
        log_warn "domain ${domain} is '${state}'"
    fi

    local xml status msg
    xml="$(mktemp)"
    virsh dumpxml "$domain" > "$xml"
    while IFS='|' read -r status msg; do
        case "$status" in
            OK)   log_pass "$msg" ;;
            WARN) log_warn "$msg" ;;
            FAIL) log_fail "$msg" ;;
        esac
    done < <(guest_vm_xml_checks "$xml")
    rm -f "$xml"
}

guest_os_checks() {
    local cmdline opt
    cmdline=" $(cat /proc/cmdline) "

    # SBP 5.2.1: kernel boot options
    for opt in intremap=no_x2apic_optout intel_idle.max_cstate=0 processor.max_cstate=0 \
               numa_balancing=disable mitigations=auto skew_tick=1; do
        if [[ "$cmdline" == *" ${opt} "* ]]; then
            log_pass "kernel boot option ${opt} is set"
        else
            log_fail "kernel boot option ${opt} is missing (SBP 5.2.1)"
        fi
    done

    # SBP 5.2.2: host metrics
    if pkg_installed vm-dump-metrics; then
        log_pass "package vm-dump-metrics is installed"
    else
        log_warn "package vm-dump-metrics is not installed (SBP 5.2.2)"
    fi

    # SBP 5.2.3.1: irqbalance
    if systemctl is-active --quiet irqbalance 2>/dev/null; then
        log_warn "irqbalance is running; SBP 5.2.3.1 requires it disabled"
    else
        log_pass "irqbalance is not running (SBP 5.2.3.1)"
    fi

    # SBP 5.2.3.2: saptune
    if pkg_installed saptune; then
        log_pass "saptune is installed (SBP 5.2.3.2)"
    else
        log_warn "saptune is not installed (SBP 5.2.3.2)"
    fi

    # SBP 5.2.3.3: cpuidle-haltpoll
    # test the sysfs entry, not lsmod | grep -q: under pipefail grep -q exiting early can SIGPIPE lsmod
    if [[ -d /sys/module/cpuidle_haltpoll ]]; then
        local poll grow
        poll="$(cat /sys/module/haltpoll/parameters/guest_halt_poll_ns 2>/dev/null)"
        grow="$(cat /sys/module/haltpoll/parameters/guest_halt_poll_grow_start 2>/dev/null)"
        if [[ "$poll" == "2400000" && "$grow" == "24000000" ]]; then
            log_pass "cpuidle-haltpoll is loaded and configured (SBP 5.2.3.3)"
        else
            log_warn "cpuidle-haltpoll values are ${poll}/${grow}, SBP 5.2.3.3 expects 2400000/24000000"
        fi
    else
        log_warn "cpuidle-haltpoll module is not loaded (SBP 5.2.3.3)"
    fi

    # SBP 5.2.3.4: clock source
    local clk
    clk="$(cat /sys/devices/system/clocksource/clocksource0/current_clocksource 2>/dev/null)"
    if [[ "$clk" == "kvm-clock" ]]; then
        log_pass "clock source is kvm-clock (SBP 5.2.3.4)"
    else
        log_warn "clock source is '${clk}', SBP 5.2.3.4 requires kvm-clock"
    fi

    # SBP 5.2.3.5: KSM
    if [[ -f /sys/kernel/mm/ksm/run ]]; then
        if [[ "$(cat /sys/kernel/mm/ksm/run)" == "2" ]]; then
            log_pass "KSM is disabled and unmerged (SBP 5.2.3.5)"
        else
            log_warn "KSM is enabled in the guest; SBP 5.2.3.5 requires it disabled"
        fi
    fi

    # SBP 4.7 / 5.2.2: vhostmd device (256 blocks) must be readable by the guest
    local vdev
    vdev="$(awk '$3 == 256 {print $4; exit}' /proc/partitions)"
    if [[ -z "$vdev" ]]; then
        log_warn "no 256-block vhostmd device found in the guest (SBP 4.7)"
    elif [[ -r "/dev/${vdev}" && "$(stat -c %A "/dev/${vdev}")" == *r ]]; then
        log_pass "vhostmd device /dev/${vdev} is readable (SBP 4.7)"
    else
        log_warn "vhostmd device /dev/${vdev} is not world-readable (SBP 5.2.2)"
    fi
}

run_guest_vm_checks() {
    log_info "=== Guest VM checks for domain '$1' (SBP section 4) ==="
    guest_vm_checks "$1"
}

run_guest_os_checks() {
    log_info "=== Guest OS checks (SBP section 5) ==="
    guest_os_checks
}

main() {
    [[ $# -ge 2 ]] || usage
    local role="$1" mode="$2"
    local target="local" domain="" remote_args=""

    case "$role" in
        mgmt|kvm-host)
            [[ $# -eq 2 || $# -eq 3 ]] || usage
            [[ "$mode" == "check" || "$mode" == "configure" ]] || usage
            target="${3:-local}"
            remote_args="${role} ${mode}"
            ;;
        guest-vm)
            [[ "$mode" == "check" ]] || usage
            [[ $# -eq 3 || $# -eq 4 ]] || usage
            domain="$3"
            [[ "$domain" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "Invalid libvirt domain name '${domain}'" >&2; exit 1; }
            target="${4:-local}"
            remote_args="${role} ${mode} ${domain}"
            ;;
        guest-os)
            [[ "$mode" == "check" ]] || usage
            [[ $# -eq 2 || $# -eq 3 ]] || usage
            target="${3:-local}"
            remote_args="${role} ${mode}"
            ;;
        *) usage ;;
    esac

    if is_remote_target "$target"; then
        validate_remote_target "$target"
        run_remote "$target" "$remote_args"
    fi

    require_root
    require_suse

    case "$role" in
        mgmt)
            case "$mode" in
                check)     run_mgmt_checks ;;
                configure) run_mgmt_configure ;;
                *) usage ;;
            esac
            ;;
        kvm-host)
            case "$mode" in
                check)     run_kvm_checks ;;
                configure) run_kvm_configure ;;
                *) usage ;;
            esac
            ;;
        guest-vm) run_guest_vm_checks "$domain" ;;
        guest-os) run_guest_os_checks ;;
        *) usage ;;
    esac

    echo
    log_info "Summary: ${PASS_COUNT} passed, ${WARN_COUNT} warnings, ${FAIL_COUNT} failed, ${CHANGE_COUNT} changes applied"

    if [[ $FAIL_COUNT -gt 0 ]]; then
        exit 2
    elif [[ $WARN_COUNT -gt 0 ]]; then
        exit 1
    fi
    exit 0
}

main "$@"
