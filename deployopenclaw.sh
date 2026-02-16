#!/bin/bash
set -euo pipefail

# ─── Constants ──────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOYED_FILE="${SCRIPT_DIR}/.deployed"
SEEDS_DIR="${SCRIPT_DIR}/.seeds"
TEMPLATES_DIR="${SCRIPT_DIR}/templates"
BASE_IMG="${SCRIPT_DIR}/questing-server-cloudimg-amd64.img"
DEFAULTS_FILE="${SCRIPT_DIR}/defaults.conf"
SSH_CONFIG="${HOME}/.ssh/config"
MARKER_PREFIX="kvm-bootstrap"
MIME_BOUNDARY="==CLOUD-INIT-BOUNDARY=="

# ─── Defaults (overridden by defaults.conf, then by CLI flags) ──────────────
RAM=8192
DISK=80
VCPUS=4
TEMPLATES=()
NO_START=false
NO_WAIT=false

# Source user defaults if present
if [[ -f "${DEFAULTS_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${DEFAULTS_FILE}"
fi

# ─── Colors ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    C_INFO="\033[1;34m"   # bold blue
    C_OK="\033[1;32m"     # bold green
    C_WARN="\033[1;33m"   # bold yellow
    C_ERR="\033[1;31m"    # bold red
    C_BOLD="\033[1m"
    C_RESET="\033[0m"
else
    C_INFO="" C_OK="" C_WARN="" C_ERR="" C_BOLD="" C_RESET=""
fi

info()  { printf "${C_INFO}[INFO]${C_RESET} %s\n" "$*"; }
ok()    { printf "${C_OK}[OK]${C_RESET}   %s\n" "$*"; }
warn()  { printf "${C_WARN}[WARN]${C_RESET} %s\n" "$*"; }
err()   { printf "${C_ERR}[ERR]${C_RESET}  %s\n" "$*" >&2; }

# ─── Helpers ────────────────────────────────────────────────────────────────
check_deps() {
    local missing=()
    for cmd in xorriso virt-install virsh ssh; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        err "Missing dependencies: ${missing[*]}"
        echo "  Install with: sudo apt install ${missing[*]//virt-install/virtinst}" >&2
        exit 1
    fi
}

validate_name() {
    local name="$1"
    if [[ ! "$name" =~ ^[a-zA-Z][a-zA-Z0-9_-]{0,62}$ ]]; then
        err "Invalid VM name '${name}'"
        echo "  Must start with a letter, contain only [a-zA-Z0-9_-], max 63 chars." >&2
        exit 1
    fi
}

validate_int() {
    local label="$1" val="$2" min="$3"
    if [[ ! "$val" =~ ^[0-9]+$ ]] || (( val < min )); then
        err "${label} must be an integer >= ${min} (got '${val}')"
        exit 1
    fi
}

# Check if a template name is in the active TEMPLATES array
has_template() {
    local needle="$1"
    local t
    for t in "${TEMPLATES[@]}"; do
        [[ "$t" == "$needle" ]] && return 0
    done
    return 1
}

# Build multipart MIME user-data from base.yaml + selected templates
build_userdata() {
    local output="$1"
    shift
    local parts=("$@")

    # Single template (just base) — use it directly, no MIME wrapping needed
    if (( ${#parts[@]} == 1 )); then
        cp "${parts[0]}" "$output"
        return
    fi

    # Multiple parts — build multipart MIME
    {
        echo "Content-Type: multipart/mixed; boundary=\"${MIME_BOUNDARY}\""
        echo "MIME-Version: 1.0"
        echo ""
        for part in "${parts[@]}"; do
            echo "--${MIME_BOUNDARY}"
            echo "Content-Type: text/cloud-config; charset=\"us-ascii\""
            echo "MIME-Version: 1.0"
            echo ""
            cat "$part"
            echo ""
        done
        echo "--${MIME_BOUNDARY}--"
    } > "$output"
}

deployed_add() {
    local name="$1"
    echo "$name" >> "${DEPLOYED_FILE}"
}

deployed_remove() {
    local name="$1"
    if [[ -f "${DEPLOYED_FILE}" ]]; then
        local tmp
        tmp=$(grep -vxF "$name" "${DEPLOYED_FILE}" || true)
        printf '%s\n' "$tmp" | sed '/^$/d' > "${DEPLOYED_FILE}"
    fi
}

deployed_list() {
    if [[ -f "${DEPLOYED_FILE}" ]]; then
        grep -v '^$' "${DEPLOYED_FILE}" 2>/dev/null || true
    fi
}

get_vm_ip() {
    local name="$1"
    virsh domifaddr "$name" 2>/dev/null \
        | awk '/ipv4/ { split($4, a, "/"); print a[1] }' \
        | head -1
}

ssh_config_add() {
    local name="$1" ip="$2"
    mkdir -p "$(dirname "${SSH_CONFIG}")"
    # Remove old entry if present
    ssh_config_remove "$name"
    cat >> "${SSH_CONFIG}" <<EOF

# BEGIN ${MARKER_PREFIX}: ${name}
Host ${name}
  HostName ${ip}
  User ubuntu
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
# END ${MARKER_PREFIX}: ${name}
EOF
    chmod 600 "${SSH_CONFIG}"
}

ssh_config_remove() {
    local name="$1"
    if [[ -f "${SSH_CONFIG}" ]]; then
        sed -i "/^# BEGIN ${MARKER_PREFIX}: ${name}$/,/^# END ${MARKER_PREFIX}: ${name}$/d" "${SSH_CONFIG}"
        # Clean up any resulting double blank lines
        sed -i '/^$/N;/^\n$/d' "${SSH_CONFIG}"
    fi
}

list_available_templates() {
    ls -1 "${TEMPLATES_DIR}"/*.yaml 2>/dev/null \
        | xargs -I{} basename {} .yaml \
        | grep -vxF base \
        | sort
}

# ─── Subcommand: create ─────────────────────────────────────────────────────
cmd_create() {
    local vm_name=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ram)      RAM="$2"; shift 2 ;;
            --disk)     DISK="$2"; shift 2 ;;
            --vcpus)    VCPUS="$2"; shift 2 ;;
            --template) TEMPLATES+=("$2"); shift 2 ;;
            --no-start) NO_START=true; shift ;;
            --no-wait)  NO_WAIT=true; shift ;;
            -*)         err "Unknown flag: $1"; usage; exit 1 ;;
            *)
                if [[ -z "$vm_name" ]]; then
                    vm_name="$1"; shift
                else
                    err "Unexpected argument: $1"; usage; exit 1
                fi
                ;;
        esac
    done

    # Default templates if none specified
    if (( ${#TEMPLATES[@]} == 0 )); then
        TEMPLATES=(swap openclaw)
    fi

    # Expand "all" into every available template (except base)
    local t_idx
    for t_idx in "${!TEMPLATES[@]}"; do
        if [[ "${TEMPLATES[$t_idx]}" == "all" ]]; then
            mapfile -t TEMPLATES < <(list_available_templates)
            break
        fi
    done

    if [[ -z "$vm_name" ]]; then
        err "Missing VM name"
        echo "  Usage: $0 create <name> [--ram N] [--disk N] [--vcpus N] [--template NAME ...] [--no-start] [--no-wait]" >&2
        exit 1
    fi

    check_deps
    validate_name "$vm_name"
    validate_int "RAM" "$RAM" 1024
    validate_int "DISK" "$DISK" 10
    validate_int "VCPUS" "$VCPUS" 1

    # Validate base template exists
    if [[ ! -f "${TEMPLATES_DIR}/base.yaml" ]]; then
        err "Base template not found: ${TEMPLATES_DIR}/base.yaml"
        exit 1
    fi

    # Validate all requested templates exist
    local t
    for t in "${TEMPLATES[@]}"; do
        if [[ "$t" == "base" ]]; then
            warn "No need to specify 'base' — it's always included"
            continue
        fi
        if [[ ! -f "${TEMPLATES_DIR}/${t}.yaml" ]]; then
            err "Template not found: ${t}"
            echo "  Available templates:" >&2
            list_available_templates | sed 's/^/    /' >&2
            exit 1
        fi
    done

    if [[ ! -f "${BASE_IMG}" ]]; then
        err "Base image not found: ${BASE_IMG}"
        exit 1
    fi

    if virsh dominfo "${vm_name}" &>/dev/null; then
        err "VM '${vm_name}' already exists"
        echo "  Use: $0 destroy ${vm_name}" >&2
        exit 1
    fi

    mkdir -p "${SEEDS_DIR}"
    local seed_iso="${SEEDS_DIR}/${vm_name}-seed.iso"
    local tmp_seed
    tmp_seed=$(mktemp -d)
    trap "rm -rf '${tmp_seed}'" EXIT

    # Build meta-data
    cat > "${tmp_seed}/meta-data" <<EOF
instance-id: ${vm_name}
local-hostname: ${vm_name}
EOF

    # Collect template files: base first, then layers
    local parts=("${TEMPLATES_DIR}/base.yaml")
    for t in "${TEMPLATES[@]}"; do
        [[ "$t" == "base" ]] && continue
        parts+=("${TEMPLATES_DIR}/${t}.yaml")
    done

    # Build user-data (single file or multipart MIME)
    local template_names
    template_names=$(printf '%s' "base+$(IFS=+; echo "${TEMPLATES[*]}")")
    info "Building cloud-init seed ISO (templates: ${template_names})..."
    build_userdata "${tmp_seed}/user-data" "${parts[@]}"

    xorriso -as genisoimage \
        -output "${seed_iso}" \
        -volid cidata \
        -joliet -rock \
        "${tmp_seed}/" 2>&1 | grep -v "^xorriso" || true

    info "Creating VM '${vm_name}' (RAM: ${RAM}M, disk: ${DISK}G, vCPUs: ${VCPUS})..."
    virt-install \
        --name "${vm_name}" \
        --memory "${RAM}" \
        --vcpus "${VCPUS}" \
        --noreboot \
        --import \
        --os-variant detect=on,name=ubuntu25.10 \
        --disk=size="${DISK}",backing_store="${BASE_IMG}" \
        --disk "${seed_iso}",device=cdrom

    deployed_add "$vm_name"
    ok "VM '${vm_name}' created"

    if [[ "$NO_START" == true ]]; then
        info "Skipping auto-start (--no-start). Start with: virsh start ${vm_name}"
        return
    fi

    info "Starting VM..."
    virsh start "${vm_name}"
    ok "VM started"

    if [[ "$NO_WAIT" == true ]]; then
        info "Skipping wait (--no-wait). Check status with: $0 status ${vm_name}"
        return
    fi

    # Poll for IP (timeout 5 min)
    info "Waiting for IP address (up to 5 min)..."
    local ip="" elapsed=0
    while [[ -z "$ip" ]] && (( elapsed < 300 )); do
        sleep 5
        elapsed=$((elapsed + 5))
        ip=$(get_vm_ip "$vm_name")
    done

    if [[ -z "$ip" ]]; then
        warn "Timed out waiting for IP. Check manually: virsh domifaddr ${vm_name}"
        return
    fi
    ok "IP address: ${ip}"

    # Poll for SSH + cloud-init completion (timeout 10 min from start of SSH poll)
    info "Waiting for cloud-init to finish (up to 10 min)..."
    local ssh_opts="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR"
    local ci_done=false
    elapsed=0
    while (( elapsed < 600 )); do
        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "test -f /var/lib/cloud/instance/boot-finished" &>/dev/null; then
            ci_done=true
            break
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done

    if [[ "$ci_done" == false ]]; then
        warn "Timed out waiting for cloud-init. VM is running but may still be provisioning."
        warn "Check logs: ssh ubuntu@${ip} 'sudo cat /var/log/cloud-init-output.log'"
    else
        ok "Cloud-init finished"
    fi

    # Post-deploy verification — run checks based on which templates are active
    local checks_passed=0 checks_total=0

    if has_template openclaw; then
        info "Verifying openclaw deployment..."
        checks_total=$((checks_total + 3))

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "node --version" 2>/dev/null | grep -q "v22"; then
            ok "  node v22 installed"
            checks_passed=$((checks_passed + 1))
        else
            warn "  node v22 not found — check cloud-init logs"
        fi

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "which openclaw" &>/dev/null; then
            ok "  openclaw binary found"
            checks_passed=$((checks_passed + 1))
        else
            warn "  openclaw not found — check cloud-init logs"
        fi

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "test -d /home/ubuntu/openclaw/.git" &>/dev/null; then
            ok "  openclaw repo cloned"
            checks_passed=$((checks_passed + 1))
        else
            warn "  openclaw repo not found — check cloud-init logs"
        fi
    fi

    if has_template jupyter; then
        info "Verifying jupyter deployment..."
        checks_total=$((checks_total + 1))

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "systemctl is-active jupyter" 2>/dev/null | grep -q "active"; then
            ok "  jupyter notebook running"
            checks_passed=$((checks_passed + 1))
        else
            warn "  jupyter service not active — may still be starting"
            warn "  Check: ssh ubuntu@${ip} 'systemctl status jupyter'"
        fi
    fi

    if has_template aiagent; then
        info "Verifying aiagent tools..."
        checks_total=$((checks_total + 4))

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "rg --version" &>/dev/null; then
            ok "  ripgrep (rg) installed"
            checks_passed=$((checks_passed + 1))
        else
            warn "  ripgrep not found"
        fi

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "gh --version" &>/dev/null; then
            ok "  GitHub CLI (gh) installed"
            checks_passed=$((checks_passed + 1))
        else
            warn "  gh not found — check cloud-init logs"
        fi

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "docker --version" &>/dev/null; then
            ok "  docker installed"
            checks_passed=$((checks_passed + 1))
        else
            warn "  docker not found"
        fi

        # shellcheck disable=SC2086
        if ssh $ssh_opts "ubuntu@${ip}" "yq --version" &>/dev/null; then
            ok "  yq installed"
            checks_passed=$((checks_passed + 1))
        else
            warn "  yq not found"
        fi
    fi

    if (( checks_total > 0 )); then
        if (( checks_passed == checks_total )); then
            ok "All ${checks_total} checks passed"
        else
            warn "${checks_passed}/${checks_total} checks passed"
            warn "Review logs: ssh ubuntu@${ip} 'sudo cat /var/log/cloud-init-output.log'"
        fi
    fi

    # Update SSH config
    ssh_config_add "$vm_name" "$ip"
    ok "SSH config updated"

    echo ""
    printf "${C_BOLD}Ready! Connect with:${C_RESET}\n"
    echo "  ssh ${vm_name}"

    if has_template jupyter; then
        echo ""
        printf "${C_BOLD}Jupyter Notebook:${C_RESET}\n"
        echo "  http://${ip}:8888"
    fi
}

# ─── Subcommand: list ────────────────────────────────────────────────────────
cmd_list() {
    local names
    names=$(deployed_list)
    if [[ -z "$names" ]]; then
        info "No tracked VMs"
        return
    fi

    printf "${C_BOLD}%-30s %-12s %-16s${C_RESET}\n" "NAME" "STATE" "IP"
    printf "%-30s %-12s %-16s\n" "----" "-----" "--"
    while IFS= read -r name; do
        local state="unknown" ip="-"
        if virsh dominfo "$name" &>/dev/null; then
            state=$(virsh domstate "$name" 2>/dev/null | head -1)
            ip=$(get_vm_ip "$name")
            [[ -z "$ip" ]] && ip="-"
        else
            state="undefined"
        fi
        printf "%-30s %-12s %-16s\n" "$name" "$state" "$ip"
    done <<< "$names"
}

# ─── Subcommand: status ─────────────────────────────────────────────────────
cmd_status() {
    local vm_name="${1:-}"
    if [[ -z "$vm_name" ]]; then
        err "Missing VM name"
        echo "  Usage: $0 status <name>" >&2
        exit 1
    fi

    if ! virsh dominfo "$vm_name" &>/dev/null; then
        err "VM '${vm_name}' not found in libvirt"
        exit 1
    fi

    virsh dominfo "$vm_name"
    echo ""
    local ip
    ip=$(get_vm_ip "$vm_name")
    if [[ -n "$ip" ]]; then
        ok "IP address: ${ip}"
    else
        warn "No IP address (VM may be shut off)"
    fi
}

# ─── Subcommand: destroy ────────────────────────────────────────────────────
cmd_destroy() {
    local vm_name="${1:-}"
    if [[ -z "$vm_name" ]]; then
        err "Missing VM name"
        echo "  Usage: $0 destroy <name>" >&2
        exit 1
    fi

    if ! virsh dominfo "$vm_name" &>/dev/null; then
        err "VM '${vm_name}' not found in libvirt"
        exit 1
    fi

    # Stop if running
    local state
    state=$(virsh domstate "$vm_name" 2>/dev/null | head -1)
    if [[ "$state" == "running" ]]; then
        info "Stopping VM..."
        virsh destroy "$vm_name" >/dev/null
    fi

    info "Removing VM and storage..."
    virsh undefine "$vm_name" --remove-all-storage 2>/dev/null || \
        virsh undefine "$vm_name" 2>/dev/null

    # Remove seed ISO
    local seed_iso="${SEEDS_DIR}/${vm_name}-seed.iso"
    if [[ -f "$seed_iso" ]]; then
        rm -f "$seed_iso"
        info "Removed seed ISO"
    fi

    # Remove SSH config entry
    ssh_config_remove "$vm_name"
    info "Removed SSH config entry"

    # Remove from deployed list
    deployed_remove "$vm_name"

    ok "VM '${vm_name}' destroyed"
}

# ─── Subcommand: ssh ─────────────────────────────────────────────────────────
cmd_ssh() {
    local vm_name="${1:-}"
    if [[ -z "$vm_name" ]]; then
        err "Missing VM name"
        echo "  Usage: $0 ssh <name>" >&2
        exit 1
    fi

    local ip
    ip=$(get_vm_ip "$vm_name")
    if [[ -z "$ip" ]]; then
        err "Cannot resolve IP for '${vm_name}' — is the VM running?"
        exit 1
    fi

    exec ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "ubuntu@${ip}"
}

# ─── Subcommand: cleanup ────────────────────────────────────────────────────
cmd_cleanup() {
    local legacy_files=(
        "lbuild.sh"
        "seed/"
        "seed.iso"
        "customIMG/"
        "duskubuntu2410.qcow2"
        "oracular-server-cloudimg-amd64.img"
        "notes.txt"
        "cloudconfig.yaml"
    )

    local found=()
    local total_bytes=0

    printf "${C_BOLD}Legacy files found:${C_RESET}\n\n"
    printf "  %-45s %10s\n" "FILE" "SIZE"
    printf "  %-45s %10s\n" "----" "----"

    for item in "${legacy_files[@]}"; do
        local path="${SCRIPT_DIR}/${item}"
        if [[ -e "$path" ]]; then
            local size_hr size_bytes
            if [[ -d "$path" ]]; then
                size_bytes=$(du -sb "$path" 2>/dev/null | awk '{print $1}')
                size_hr=$(du -sh "$path" 2>/dev/null | awk '{print $1}')
            else
                size_bytes=$(stat -c%s "$path" 2>/dev/null || echo 0)
                size_hr=$(du -h "$path" 2>/dev/null | awk '{print $1}')
            fi
            printf "  %-45s %10s\n" "$item" "$size_hr"
            found+=("$path")
            total_bytes=$((total_bytes + size_bytes))
        fi
    done

    if (( ${#found[@]} == 0 )); then
        info "No legacy files found — already clean!"
        return
    fi

    local total_hr
    total_hr=$(numfmt --to=iec-i --suffix=B "$total_bytes" 2>/dev/null || echo "${total_bytes} bytes")
    echo ""
    printf "  ${C_BOLD}Total: %s${C_RESET}\n" "$total_hr"
    echo ""

    read -rp "Remove all listed files? [y/N] " confirm
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        for path in "${found[@]}"; do
            rm -rf "$path"
        done
        ok "Legacy files removed"
    else
        info "Cleanup cancelled"
    fi
}

# ─── Usage ───────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $0 <command> [args]

Commands:
  create  <name> [flags]   Create a new VM
  list                     List tracked VMs with state and IP
  status  <name>           Show VM info and IP
  destroy <name>           Stop and remove a VM completely
  ssh     <name>           SSH into a running VM
  cleanup                  Remove legacy files from this directory

Create flags:
  --ram N          RAM in MB (default: ${RAM}, min: 1024)
  --disk N         Disk in GB (default: ${DISK}, min: 10)
  --vcpus N        vCPUs (default: ${VCPUS}, min: 1)
  --template NAME  Template layer to include (repeatable, default: swap+openclaw)
  --no-start       Don't auto-start the VM after creation
  --no-wait        Start but don't wait for cloud-init to finish

Templates (base is always included, stack others with multiple --template flags):
$(list_available_templates 2>/dev/null | sed 's/^/  /' || echo "  (none found)")

Examples:
  $0 create my-claw-01
  $0 create my-claw-01 --template swap --template openclaw --template jupyter
  $0 create test-vm --template devtools --ram 2048 --disk 20 --vcpus 2
  $0 ssh my-claw-01
  $0 destroy my-claw-01
  $0 cleanup
EOF
}

# ─── Main ────────────────────────────────────────────────────────────────────
command="${1:-}"
shift || true

case "$command" in
    create)  cmd_create "$@" ;;
    list)    cmd_list ;;
    status)  cmd_status "$@" ;;
    destroy) cmd_destroy "$@" ;;
    ssh)     cmd_ssh "$@" ;;
    cleanup) cmd_cleanup ;;
    help|-h|--help) usage ;;
    "")      usage; exit 1 ;;
    *)       err "Unknown command: ${command}"; usage; exit 1 ;;
esac
