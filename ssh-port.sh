#!/bin/bash

#==================
# SSH PORT MANAGER
#==================

readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly PURPLE='\033[0;35m'
readonly CYAN='\033[0;36m'
readonly WHITE='\033[1;37m'
readonly GRAY='\033[0;90m'
readonly NC='\033[0m'

readonly CHECK="✓"
readonly CROSS="✗"
readonly WARNING="!"
readonly INFO="*"
readonly ARROW="→"

SSH_CONFIG="/etc/ssh/sshd_config"
FIREWALL_CMD="ufw"
BACKUP_CONFIG=""
SOCKET_ACTIVE=false
SOCKET_OVERRIDE="/etc/systemd/system/ssh.socket.d/listen.conf"
SOCKET_BACKUP=""
CONFIG_CHANGED=false
SOCKET_CHANGED=false
SOCKET_RELOAD_ATTEMPTED=false
SSH_RESTARTED=false
CONNECTION_FAILED=false
FIREWALL_ADDED=()
FIREWALL_COMMENT=""

#=======================
# SSH UTILITY FUNCTIONS
#=======================

get_socket_addresses() {
    local listen addresses

    listen=$(systemctl show ssh.socket --property=Listen 2>/dev/null) || return 1
    addresses=$(printf '%s\n' "$listen" | awk '
        { sub(/^Listen=/, "") }
        NF == 0 || NF % 2 != 0 { exit 1 }
        {
            for (i = 1; i <= NF; i += 2) {
                if ($i !~ /^([0-9.]+|\[[^]]+\]):[0-9]+$/ ||
                    ($(i+1) != "(Stream)" && $(i+1) != "type=Stream")) exit 1
                print $i
            }
        }
    ') || return 1
    [ -n "$addresses" ] || return 1
    printf '%s\n' "$addresses" | LC_ALL=C sort -u
}

get_ssh_listeners() {
    local port="$1"
    local listeners addresses main_pid

    if [ "$SOCKET_ACTIVE" = true ]; then
        systemctl is-active --quiet ssh.socket || return 1
        listeners=$(ss -H -ltnp "sport = :$port" 2>/dev/null) || return 1
        addresses=$(printf '%s\n' "$listeners" | awk '/"(sshd|systemd)"/ {print $4}')
    else
        systemctl is-active --quiet ssh || return 1
        main_pid=$(systemctl show ssh.service --property=MainPID --value 2>/dev/null) || return 1
        [[ "$main_pid" =~ ^[1-9][0-9]*$ ]] || return 1
        listeners=$(ss -H -ltnp 2>/dev/null) || return 1
        addresses=$(printf '%s\n' "$listeners" | awk -v pid="$main_pid" 'index($0, ",pid=" pid ",") {print $4}')
    fi

    [ -n "$addresses" ] || return 1
    [ "$(printf '%s\n' "$addresses" | sed -E 's/.*://' | sort -u)" = "$port" ] || return 1
    printf '%s\n' "$addresses" | LC_ALL=C sort -u
}

validate_current_listeners() {
    local addresses="$1"

    python3 - "$addresses" "$CURRENT_LISTENERS" "$SOCKET_ACTIVE" <<'PY'
from ipaddress import ip_address
from pathlib import Path
import sys

def parse_addresses(value):
    addresses = set()
    for endpoint in value.splitlines():
        host, port = endpoint.rsplit(":", 1)
        host = host.replace("[", "").replace("]", "")
        host, _, scope = host.partition("%")
        addresses.add((ip_address("::" if host == "*" else host), scope, int(port)))
    return addresses

try:
    configured = parse_addresses(sys.argv[1])
    live = parse_addresses(sys.argv[2])
    missing = configured - live
    if live - configured:
        sys.exit(1)
    if missing:
        if sys.argv[3] == "true" or any(address != ip_address("::") or scope for address, scope, _ in missing):
            sys.exit(1)
        interfaces = Path("/proc/net/if_inet6")
        if interfaces.exists() and interfaces.read_text().strip():
            sys.exit(1)
except (ValueError, OSError):
    sys.exit(1)
PY
}

reload_socket_config() {
    local expected_port="$1"
    local socket_addresses expected_addresses

    SOCKET_RELOAD_ATTEMPTED=true
    systemctl daemon-reload > /dev/null 2>&1 || return 1
    expected_addresses=$(printf '%s\n' "$CURRENT_SOCKET_ADDRESSES" | sed -E "s/:[0-9]+$/:${expected_port}/")
    if ! socket_addresses=$(get_socket_addresses) || [ "$socket_addresses" != "$expected_addresses" ]; then
        echo -e "${RED}${CROSS}${NC} SSH socket port does not match ${expected_port}. Check socket overrides."
        return 1
    fi
}

restart_ssh() {
    local expected_port="${1:-$NEW_SSH_PORT}"
    local expected_addresses listeners

    if [ "$SOCKET_ACTIVE" = true ]; then
        reload_socket_config "$expected_port" || return 1
        SSH_RESTARTED=true
        systemctl restart ssh.socket ssh.service > /dev/null 2>&1 || return 1
    else
        SSH_RESTARTED=true
        systemctl restart ssh > /dev/null 2>&1 || return 1
    fi

    expected_addresses=$(printf '%s\n' "$CURRENT_LISTENERS" | sed -E "s/:[0-9]+$/:${expected_port}/")
    if ! listeners=$(get_ssh_listeners "$expected_port") || [ "$listeners" != "$expected_addresses" ]; then
        echo -e "${RED}${CROSS}${NC} SSH is not listening on the expected addresses and port ${expected_port}."
        return 1
    fi
}

revert_socket() {
    if [ "$SOCKET_CHANGED" = true ]; then
        if [ -n "$SOCKET_BACKUP" ]; then
            cmp -s "$SOCKET_BACKUP" "$SOCKET_OVERRIDE" || cp "$SOCKET_BACKUP" "$SOCKET_OVERRIDE"
        else
            rm -f "${SOCKET_OVERRIDE}"
        fi
    fi
}

#============================
# FIREWALL UTILITY FUNCTIONS
#============================

get_firewall_status() {
    local status

    status=$(LC_ALL=C "$FIREWALL_CMD" status "$@") || return 1
    grep -qx 'Status: active' <<< "$status" || return 1
    printf '%s\n' "$status"
}

get_firewall_rule() {
    local status="$1" target="$2" address="$3"
    local action="${4:-ALLOW|DENY|REJECT|LIMIT}"
    local suffix=""

    if [ "$address" = "::/0" ]; then
        suffix='[[:space:]]+\(v6\)'
    fi
    grep -E "^${target}${suffix}[[:space:]]+(${action})([[:space:]]+IN)?[[:space:]]+Anywhere${suffix}([[:space:]]+\((log|log-all)\))?([[:space:]]+#.*)?[[:space:]]*$" <<< "$status"
}

is_owned_firewall_rule() {
    local rule="$1"

    [ -n "$FIREWALL_COMMENT" ] && [[ "${rule%%#*}" != *"(log"* ]] && \
        [[ "${rule#*#}" =~ ^[[:space:]]+"$FIREWALL_COMMENT"[[:space:]]*$ ]]
}

revert_firewall() {
    local address status rule failed=0

    if [ "${#FIREWALL_ADDED[@]}" -gt 0 ]; then
        echo -e "${GRAY}  ${ARROW}${NC} Removing new firewall rule"
    fi
    for address in "${FIREWALL_ADDED[@]}"; do
        if ! status=$(get_firewall_status); then
            failed=1
            continue
        fi
        rule=$(get_firewall_rule "$status" "${NEW_SSH_PORT}/tcp" "$address" ALLOW)
        [ -z "$rule" ] && continue
        if ! is_owned_firewall_rule "$rule"; then
            failed=1
            continue
        fi
        if ! "$FIREWALL_CMD" --force delete allow proto tcp from any to "$address" port "${NEW_SSH_PORT}" comment "$FIREWALL_COMMENT" > /dev/null 2>&1; then
            failed=1
            continue
        fi
        if ! status=$(get_firewall_status); then
            failed=1
        else
            rule=$(get_firewall_rule "$status" "${NEW_SSH_PORT}/tcp" "$address" ALLOW)
            if is_owned_firewall_rule "$rule"; then
                failed=1
                continue
            fi
        fi
    done

    FIREWALL_ADDED=()
    if [ "$failed" -ne 0 ]; then
        echo -e "${RED}${CROSS}${NC} Failed to verify removal of new firewall rules. Check manually!"
    fi
    return "$failed"
}

firewall_rule_active() {
    local table="$1"
    local rules chain=ufw-user-input

    if [ "$table" = "ip6tables" ]; then
        chain=ufw6-user-input
    fi
    rules=$("$table" -S "$chain" 2>/dev/null) || return 3
    echo "$rules" | \
        sed -E 's/ -m comment --comment ("[^"]*"|[^ ]+)//' | \
        awk -v port="$NEW_SSH_PORT" -v chain="$chain" '
            function contains_port(spec, parts, bounds, n, i) {
                n = split(spec, parts, ",")
                for (i = 1; i <= n; i++) {
                    if (parts[i] == port) return 1
                    if (index(parts[i], ":")) {
                        split(parts[i], bounds, ":")
                        if (port >= (bounds[1] == "" ? 0 : bounds[1]) &&
                            port <= (bounds[2] == "" ? 65535 : bounds[2])) return 1
                    }
                }
                return 0
            }
            $0 == "-A " chain " -p tcp -m tcp --dport " port " -j ACCEPT" { found = 1; exit }
            $1 == "-A" {
                protocol = ""; target = ""; ports = ""; negated = 0; scoped = 0
                for (i = 3; i <= NF; i++) {
                    if ($i == "-p") protocol = $(i+1)
                    if ($i == "-j") target = $(i+1)
                    if ($i == "--dport" || $i == "--dports") ports = $(i+1)
                    if ($i == "!") negated = 1
                    if ((($i == "-s" || $i == "-d") && $(i+1) !~ /^(0\.0\.0\.0\/0|::\/0)$/) ||
                        (($i == "-i" || $i == "-o") && $(i+1) != "+")) scoped = 1
                }
                if (!scoped && (target == "DROP" || target == "REJECT" || target == "ufw-user-limit" || target == "ufw6-user-limit") &&
                    (negated || protocol == "" || protocol == "all" || protocol == "tcp") &&
                    (negated || ports == "" || contains_port(ports))) { conflict = 1; exit }
            }
            END { exit (conflict ? 2 : !found) }
        '
}

#====================
# ROLLBACK FUNCTIONS
#====================

revert_changes() {
    local failed=0 listeners

    if [ "$CONFIG_CHANGED" = true ]; then
        echo -e "${GRAY}  ${ARROW}${NC} Restoring original configuration"
        if { cmp -s "$BACKUP_CONFIG" "$SSH_CONFIG" || cp "$BACKUP_CONFIG" "$SSH_CONFIG"; } && revert_socket; then
            if [ "$SSH_RESTARTED" = true ]; then
                if ! restart_ssh "$CURRENT_PORT"; then
                    echo -e "${RED}${CROSS}${NC} Failed to restart SSH after reverting. Check manually!"
                    failed=1
                fi
            else
                if [ "$SOCKET_RELOAD_ATTEMPTED" = true ] && ! reload_socket_config "$CURRENT_PORT"; then
                    echo -e "${RED}${CROSS}${NC} Failed to reload original SSH socket configuration. Check manually!"
                    failed=1
                fi
                if ! listeners=$(get_ssh_listeners "$CURRENT_PORT") || [ "$listeners" != "$CURRENT_LISTENERS" ]; then
                    echo -e "${RED}${CROSS}${NC} Failed to verify original SSH listener. Check manually!"
                    failed=1
                fi
            fi
        else
            echo -e "${RED}${CROSS}${NC} Failed to restore SSH configuration. Check manually!"
            failed=1
        fi
    fi

    if [ "$failed" -ne 0 ]; then
        echo
        echo -e "${YELLOW}${WARNING}${NC} Firewall rules retained. Restore SSH manually before removing them!"
        return 1
    fi
    revert_firewall || failed=1
    return "$failed"
}

rollback_on_exit() {
    local status=$?

    trap - EXIT
    trap '' HUP INT TERM

    if [ "$status" -ne 0 ]; then
        echo
        if [ "$CONFIG_CHANGED" = true ] || [ "${#FIREWALL_ADDED[@]}" -gt 0 ]; then
            echo -e "${CYAN}${INFO}${NC} Reverting changes..."
            if revert_changes; then
                if [ "$CONFIG_CHANGED" = true ]; then
                    echo -e "${GREEN}${CHECK}${NC} Reverted to original SSH config"
                else
                    echo -e "${GREEN}${CHECK}${NC} Firewall rollback completed"
                fi
            fi
            if [ "$CONNECTION_FAILED" = true ]; then
                echo
                echo -e "${YELLOW}${WARNING}${NC} Check your settings."
            fi
            echo
        fi
    fi

    exit "$status"
}

#======================
# VALIDATION FUNCTIONS
#======================

validate_port() {
    local port="$1"

    [[ "$port" =~ ^[0-9]+$ ]] && [ "${#port}" -le 5 ] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

validate_ssh_config() {
    local effective

    echo -e "${GRAY}  ${ARROW}${NC} Validating SSH configuration"
    if sshd -t -f "${SSH_CONFIG}" && effective=$(sshd -T -f "${SSH_CONFIG}") && \
       [ "$(echo "$effective" | awk '$1 == "port" {print $2}' | sort -u)" = "$NEW_SSH_PORT" ] && \
       { [ "$SOCKET_ACTIVE" = true ] || [ "$(echo "$effective" | awk '$1 == "listenaddress" {sub(/^.*:/, "", $2); print $2}' | sort -u)" = "$NEW_SSH_PORT" ]; }; then
        return 0
    fi
    echo -e "${RED}${CROSS}${NC} Invalid or conflicting SSH configuration."
    return 1
}

#=================
# INPUT FUNCTIONS
#=================

get_port_input() {
    echo
    echo -e "${GREEN}Port Input${NC}"
    echo -e "${GREEN}==========${NC}"
    echo

    while true; do
        echo -ne "${CYAN}Enter new SSH port (default 40000, press Enter to use it): ${NC}"
        if ! read -r NEW_SSH_PORT; then
            echo
            echo
            echo -e "${RED}${CROSS}${NC} Failed to read SSH port."
            echo
            exit 1
        fi
        NEW_SSH_PORT=${NEW_SSH_PORT:-40000}
        NEW_SSH_PORT=${NEW_SSH_PORT#"${NEW_SSH_PORT%%[!0]*}"}

        if validate_port "$NEW_SSH_PORT"; then
            return 0
        fi

        echo
        echo -e "${RED}${CROSS}${NC} Invalid port number. Please enter a number between 1 and 65535."
        echo
    done
}

#========================
# SYSTEM CHECK FUNCTIONS
#========================

verify_system() {
    local effective listeners configured_addresses

    echo
    echo -e "${GREEN}System Verification${NC}"
    echo -e "${GREEN}===================${NC}"
    echo

    echo -e "${CYAN}${INFO}${NC} Checking current configuration..."

    if systemctl is-active ssh.socket > /dev/null 2>&1; then
        SOCKET_ACTIVE=true
        if ! CURRENT_SOCKET_ADDRESSES=$(get_socket_addresses); then
            echo -e "${RED}${CROSS}${NC} Failed to read SSH socket configuration."
            echo
            exit 1
        fi
        configured_addresses="$CURRENT_SOCKET_ADDRESSES"
    else
        if ! effective=$(sshd -T -f "${SSH_CONFIG}"); then
            echo -e "${RED}${CROSS}${NC} Failed to read effective SSH configuration."
            echo
            exit 1
        fi
        configured_addresses=$(printf '%s\n' "$effective" | awk '$1 == "listenaddress" {print $2}')
    fi
    CURRENT_PORT=$(printf '%s\n' "$configured_addresses" | sed -E 's/.*://' | sort -u)

    if ! [[ "$CURRENT_PORT" =~ ^[0-9]+$ ]]; then
        echo -e "${RED}${CROSS}${NC} Cannot determine a single current SSH port. Check Include, ListenAddress and ssh.socket settings."
        echo
        exit 1
    fi

    if ! CURRENT_LISTENERS=$(get_ssh_listeners "$CURRENT_PORT"); then
        echo -e "${RED}${CROSS}${NC} SSH is not listening on the configured port ${CURRENT_PORT}. Check the running service."
        echo
        exit 1
    fi

    if [ "$CURRENT_PORT" = "$NEW_SSH_PORT" ]; then
        echo -e "${GREEN}${CHECK}${NC} SSH port ${NEW_SSH_PORT} is already configured. No changes needed."
        echo
        exit 0
    fi

    if ! validate_current_listeners "$configured_addresses"; then
        echo -e "${RED}${CROSS}${NC} SSH listening addresses do not match the current configuration. Check the running service."
        echo
        exit 1
    fi

    echo -e "${GRAY}  ${ARROW}${NC} Current SSH port: ${CURRENT_PORT}"
    echo -e "${GRAY}  ${ARROW}${NC} New SSH port: ${NEW_SSH_PORT}"

    if ! listeners=$(ss -H -ltn "sport = :$NEW_SSH_PORT" 2>/dev/null); then
        echo -e "${RED}${CROSS}${NC} Failed to check if port ${NEW_SSH_PORT} is available."
        echo
        exit 1
    fi
    if [ -n "$listeners" ]; then
        echo -e "${RED}${CROSS}${NC} Port ${NEW_SSH_PORT} is already in use by another service. Choose a different port."
        echo
        exit 1
    fi

    if [ "$SOCKET_ACTIVE" = true ]; then
        if [ ! -d /run/sshd ] && ! mkdir -m 0755 /run/sshd; then
            echo -e "${RED}${CROSS}${NC} Failed to create SSH runtime directory."
            echo
            exit 1
        fi
        if ! sshd -T -f "${SSH_CONFIG}" > /dev/null; then
            echo -e "${RED}${CROSS}${NC} Failed to read effective SSH configuration."
            echo
            exit 1
        fi
    fi

    if ! command -v "$FIREWALL_CMD" > /dev/null 2>&1 || ! get_firewall_status > /dev/null; then
        echo -e "${RED}${CROSS}${NC} UFW is not installed or not active. Please install and enable it first."
        echo
        exit 1
    fi

    echo -e "${GREEN}${CHECK}${NC} Configuration analysis completed!"
}

#=========================
# CONFIGURATION FUNCTIONS
#=========================

create_backup() {
    echo
    echo -e "${GREEN}Configuration Backup${NC}"
    echo -e "${GREEN}====================${NC}"
    echo

    echo -e "${CYAN}${INFO}${NC} Creating configuration backup..."
    if [ "$SOCKET_ACTIVE" = true ] && { [ -L "$SOCKET_OVERRIDE" ] || { [ -e "$SOCKET_OVERRIDE" ] && [ ! -f "$SOCKET_OVERRIDE" ]; }; }; then
        echo -e "${RED}${CROSS}${NC} Socket configuration override is not a regular file. Check ${SOCKET_OVERRIDE} manually!"
        echo
        exit 1
    fi
    if ! BACKUP_CONFIG=$(mktemp "${SSH_CONFIG}.bak.$(date +%F_%T).XXXXXXXX"); then
        echo -e "${RED}${CROSS}${NC} Failed to create configuration backup."
        echo
        exit 1
    fi
    FIREWALL_COMMENT="SSH ${BACKUP_CONFIG##*.}"
    echo -e "${GRAY}  ${ARROW}${NC} Creating backup copy"
    if ! cp "${SSH_CONFIG}" "${BACKUP_CONFIG}" > /dev/null 2>&1; then
        rm -f "$BACKUP_CONFIG"
        echo -e "${RED}${CROSS}${NC} Failed to create configuration backup."
        echo
        exit 1
    fi
    echo -e "${GREEN}${CHECK}${NC} Configuration backup created successfully"

    if [ "$SOCKET_ACTIVE" = true ] && [ -f "${SOCKET_OVERRIDE}" ]; then
        echo
        echo -e "${CYAN}${INFO}${NC} Creating socket configuration backup..."
        if ! SOCKET_BACKUP=$(mktemp "${SOCKET_OVERRIDE}.bak.$(date +%F_%T).XXXXXXXX"); then
            echo -e "${RED}${CROSS}${NC} Failed to create socket configuration backup."
            echo
            exit 1
        fi
        echo -e "${GRAY}  ${ARROW}${NC} Creating backup copy"
        if ! cp "${SOCKET_OVERRIDE}" "${SOCKET_BACKUP}" > /dev/null 2>&1; then
            rm -f "$SOCKET_BACKUP"
            echo -e "${RED}${CROSS}${NC} Failed to create socket configuration backup."
            echo
            exit 1
        fi
        echo -e "${GREEN}${CHECK}${NC} Socket configuration backup created successfully"
    fi
}

update_ssh_config() {
    local socket_addresses

    echo
    echo -e "${GREEN}SSH Configuration Update${NC}"
    echo -e "${GREEN}========================${NC}"
    echo

    echo -e "${CYAN}${INFO}${NC} Updating SSH configuration..."
    CONFIG_CHANGED=true
    if grep -qiE '^[[:space:]]*Port[[:space:]=]' "${SSH_CONFIG}"; then
        echo -e "${GRAY}  ${ARROW}${NC} Modifying existing Port directive"
        if ! sed -i --follow-symlinks "s/^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]=].*/Port ${NEW_SSH_PORT}/" "${SSH_CONFIG}" > /dev/null 2>&1; then
            echo -e "${RED}${CROSS}${NC} Failed to modify SSH configuration."
            exit 1
        fi
    else
        echo -e "${GRAY}  ${ARROW}${NC} Adding new Port directive"
        if [ -s "$SSH_CONFIG" ]; then
            sed -i --follow-symlinks "1iPort ${NEW_SSH_PORT}" "${SSH_CONFIG}" > /dev/null 2>&1
        else
            printf 'Port %s\n' "$NEW_SSH_PORT" > "$SSH_CONFIG"
        fi
        if [ "$?" -ne 0 ]; then
            echo -e "${RED}${CROSS}${NC} Failed to modify SSH configuration."
            exit 1
        fi
    fi

    if [ "$SOCKET_ACTIVE" = true ]; then
        echo -e "${GRAY}  ${ARROW}${NC} Updating socket activation config"
        if ! mkdir -p "$(dirname "${SOCKET_OVERRIDE}")"; then
            echo -e "${RED}${CROSS}${NC} Failed to update socket activation config."
            exit 1
        fi
        SOCKET_CHANGED=true
        if [ -f "$SOCKET_OVERRIDE" ] && ! sed -i --follow-symlinks '/^[[:space:]]*ListenStream[[:space:]]*=/ { :next; /\\$/ { N; b next; }; d; }' "$SOCKET_OVERRIDE"; then
            echo -e "${RED}${CROSS}${NC} Failed to update socket activation config."
            exit 1
        fi
        if ! socket_addresses=$(printf '%s\n' "$CURRENT_SOCKET_ADDRESSES" | sed -E "s/^(.*):[0-9]+$/ListenStream=\1:${NEW_SSH_PORT}/") || \
           ! printf '\n[Socket]\nListenStream=\n%s\n' "$socket_addresses" >> "$SOCKET_OVERRIDE"; then
            echo -e "${RED}${CROSS}${NC} Failed to update socket activation config."
            exit 1
        fi
    fi

    validate_ssh_config || exit 1

    echo -e "${GRAY}  ${ARROW}${NC} Restarting SSH service"
    if ! restart_ssh; then
        echo -e "${RED}${CROSS}${NC} Failed to restart SSH service."
        exit 1
    fi

    echo -e "${GREEN}${CHECK}${NC} SSH configuration applied successfully"
}

#===============================
# FIREWALL MANAGEMENT FUNCTIONS
#===============================

configure_firewall() {
    local status ipv6 address table rule_status existing_rule result
    local addresses=("0.0.0.0/0")

    echo
    echo -e "${GREEN}Firewall Configuration${NC}"
    echo -e "${GREEN}======================${NC}"
    echo

    echo -e "${CYAN}${INFO}${NC} Adding firewall rule..."
    echo -e "${GRAY}  ${ARROW}${NC} Allowing port ${NEW_SSH_PORT}/tcp"
    if ! status=$(get_firewall_status) || ! ipv6=$(LC_ALL=C awk -F= '
        /^[[:alnum:]_]+="?[[:alnum:]_]/ && tolower($1) == "ipv6" {
            value = tolower($2)
            sub(/[[:space:]]+$/, "", value)
            gsub(/^["\047]+|["\047]+$/, "", value)
        }
        END { print value }
    ' /etc/default/ufw /etc/ufw/ufw.conf); then
        echo -e "${RED}${CROSS}${NC} Failed to read firewall configuration."
        exit 1
    fi
    if [ -d /proc/sys/net/ipv6 ] && [ "$ipv6" = "yes" ]; then
        addresses+=("::/0")
    fi

    for address in "${addresses[@]}"; do
        table=iptables
        if [ "$address" = "::/0" ]; then
            table=ip6tables
        fi

        firewall_rule_active "$table"
        rule_status=$?
        if ! status=$(get_firewall_status); then
            echo -e "${RED}${CROSS}${NC} Failed to read firewall configuration."
            exit 1
        fi
        existing_rule=$(get_firewall_rule "$status" "${NEW_SSH_PORT}/tcp" "$address")
        if [ "$rule_status" -eq 2 ] || get_firewall_rule "$status" "${NEW_SSH_PORT}/tcp" "$address" 'DENY|REJECT|LIMIT' >/dev/null; then
            echo -e "${RED}${CROSS}${NC} Conflicting firewall rule for port ${NEW_SSH_PORT}."
            exit 1
        fi
        if [ "$rule_status" -ne 0 ] && [ "$rule_status" -ne 1 ]; then
            echo -e "${RED}${CROSS}${NC} Failed to check firewall rules for port ${NEW_SSH_PORT}"
            exit 1
        fi

        if [ -z "$existing_rule" ]; then
            FIREWALL_ADDED+=("$address")
            if ! result=$(LC_ALL=C "$FIREWALL_CMD" allow proto tcp from any to "$address" port "${NEW_SSH_PORT}" comment "$FIREWALL_COMMENT" 2>&1); then
                echo -e "${RED}${CROSS}${NC} Failed to add firewall rule for port ${NEW_SSH_PORT}"
                exit 1
            fi
            if [[ "$result" = *"Skipping adding existing rule"* ]]; then
                unset 'FIREWALL_ADDED[-1]'
            fi
            if ! status=$(get_firewall_status) || ! existing_rule=$(get_firewall_rule "$status" "${NEW_SSH_PORT}/tcp" "$address" ALLOW) || \
               { [[ "$result" != *"Skipping adding existing rule"* ]] && ! is_owned_firewall_rule "$existing_rule"; }; then
                echo -e "${RED}${CROSS}${NC} Failed to verify firewall rule for port ${NEW_SSH_PORT}"
                exit 1
            fi
        fi

        firewall_rule_active "$table"
        rule_status=$?
        if [ "$rule_status" -eq 2 ]; then
            echo -e "${RED}${CROSS}${NC} Conflicting firewall rule for port ${NEW_SSH_PORT}."
            exit 1
        fi
        if [ "$rule_status" -ne 0 ]; then
            echo -e "${GRAY}  ${ARROW}${NC} Rule not in iptables, reloading UFW"
            if ! "$FIREWALL_CMD" reload > /dev/null 2>&1 || \
               ! firewall_rule_active "$table"; then
                echo -e "${RED}${CROSS}${NC} Failed to add firewall rule for port ${NEW_SSH_PORT}"
                exit 1
            fi
        fi
    done

    if [ "${#FIREWALL_ADDED[@]}" -gt 0 ]; then
        echo -e "${GREEN}${CHECK}${NC} Firewall rule added for port ${NEW_SSH_PORT}"
    else
        echo -e "${GREEN}${CHECK}${NC} Firewall rule already configured for port ${NEW_SSH_PORT}"
    fi
}

remove_old_firewall_rules() {
    local status address target rule verbose_status profile_pattern profile_rules log_type failed=0 found=false
    local targets=("${CURRENT_PORT}/tcp")
    local addresses=("0.0.0.0/0" "::/0")
    local args=()

    if [ "$CURRENT_PORT" = "22" ]; then
        targets+=("OpenSSH")
    fi

    if ! status=$(get_firewall_status); then
        echo -e "${RED}${CROSS}${NC} Failed to read firewall configuration."
        return 1
    fi

    for target in "${targets[@]}"; do
        for address in "${addresses[@]}"; do
            if ! rule=$(get_firewall_rule "$status" "$target" "$address" ALLOW); then
                continue
            fi
            if [ "$found" = false ]; then
                echo -e "${GRAY}  ${ARROW}${NC} Removing old firewall rule for port ${CURRENT_PORT}"
                found=true
            fi

            args=(--force delete allow)
            log_type=${rule%%#*}
            if [[ "$log_type" = *"(log-all)"* ]]; then
                args+=(log-all)
            elif [[ "$log_type" = *"(log)"* ]]; then
                args+=(log)
            fi
            if [ "$target" = "OpenSSH" ]; then
                profile_pattern='\(OpenSSH\)[[:space:]]+ALLOW IN[[:space:]]+Anywhere'
                if [ "$address" = "::/0" ]; then
                    profile_pattern='\(OpenSSH \(v6\)\)[[:space:]]+ALLOW IN[[:space:]]+Anywhere[[:space:]]+\(v6\)'
                fi
                if ! verbose_status=$(get_firewall_status verbose) || \
                   ! profile_rules=$(grep -E "^[^[:space:]]+[[:space:]]+${profile_pattern}([[:space:]]+\((log|log-all)\))?([[:space:]]+#.*)?[[:space:]]*$" <<< "$verbose_status") || \
                   grep -qvE '^22/tcp[[:space:]]' <<< "$profile_rules"; then
                    echo -e "${RED}${CROSS}${NC} OpenSSH profile could not be verified as port 22/tcp. Check manually!"
                    failed=1
                    continue
                fi
                args+=(from any to "$address" app OpenSSH)
            else
                args+=(proto tcp from any to "$address" port "$CURRENT_PORT")
            fi
            if ! "$FIREWALL_CMD" "${args[@]}" > /dev/null 2>&1; then
                failed=1
            fi
            if ! status=$(get_firewall_status); then
                echo -e "${RED}${CROSS}${NC} Failed to verify old firewall rule removal. Check manually!"
                return 1
            fi
            if get_firewall_rule "$status" "$target" "$address" ALLOW >/dev/null; then
                failed=1
            fi
        done
    done

    if [ "$failed" -ne 0 ]; then
        echo -e "${RED}${CROSS}${NC} Failed to remove matching old SSH allow rules. Check manually!"
        return 1
    fi
    if [ "$found" = true ]; then
        echo -e "${GREEN}${CHECK}${NC} Matching unrestricted TCP allow rules removed for old SSH port ${CURRENT_PORT}"
    else
        echo -e "${GRAY}  ${ARROW}${NC} No matching unrestricted TCP allow rule for port ${CURRENT_PORT} found, skipping removal"
        echo -e "${GREEN}${CHECK}${NC} No matching old SSH allow rule to remove"
    fi
}

#======================
# COMPLETION FUNCTIONS
#======================

test_connection() {
    local success

    echo
    echo -e "${GREEN}Connection Testing${NC}"
    echo -e "${GREEN}==================${NC}"
    echo

    echo -e "${YELLOW}${WARNING}${NC} Action required"
    echo
    echo -e "${CYAN}Please test SSH connection to this server using the new port!${NC}"
    echo -e "${CYAN}Do not close this session until you confirm connectivity!${NC}"
    echo
    echo -e "${WHITE}ssh -p ${NEW_SSH_PORT} user@<server-ip>${NC}"
    echo

    echo -ne "${YELLOW}Connection successful? (y/n): ${NC}"
    if ! read -r success; then
        echo
        success=""
    fi

    if [[ "$success" =~ ^[Yy]$ ]]; then
        trap - EXIT HUP INT TERM
        echo
        echo -e "${CYAN}${INFO}${NC} Finalizing configuration..."
        if ! remove_old_firewall_rules; then
            echo
            echo -e "${YELLOW}${WARNING}${NC} Confirmed SSH port ${NEW_SSH_PORT} remains configured. Check old firewall rules manually!"
            echo
            exit 1
        fi
    else
        echo
        echo -e "${YELLOW}${WARNING}${NC} Connection failed."
        CONNECTION_FAILED=true
        exit 1
    fi
}

show_completion_summary() {
    echo
    echo -e "${PURPLE}=========================${NC}"
    echo -e "${GREEN}${CHECK}${NC} Configuration complete!"
    echo -e "${PURPLE}=========================${NC}"
    echo
    echo -e "${CYAN}Configuration Summary:${NC}"
    echo -e "${WHITE}• SSH port changed from ${CURRENT_PORT} to ${NEW_SSH_PORT}${NC}"
    echo -e "${WHITE}• Firewall configuration verified${NC}"
    echo -e "${WHITE}• Original config backed up to: ${BACKUP_CONFIG}${NC}"
}

#====================
# SCENARIO FUNCTIONS
#====================

configure_ssh_port() {
    if ! { exec 9< "${SSH_CONFIG%/*}"; } || ! flock -n 9; then
        echo
        echo -e "${RED}${CROSS}${NC} Failed to lock SSH configuration. Another operation may be in progress."
        echo
        exit 1
    fi
    verify_system
    create_backup

    trap rollback_on_exit EXIT
    trap 'echo; echo -e "${YELLOW}${WARNING}${NC} Interrupted."; exit 1' HUP INT TERM

    configure_firewall
    update_ssh_config
    test_connection
    show_completion_summary
    echo
}

change_ssh_port() {
    echo
    echo -e "${PURPLE}======================${NC}"
    echo -e "${WHITE}SSH Port Configuration${NC}"
    echo -e "${PURPLE}======================${NC}"

    get_port_input
    configure_ssh_port
}

restore_default_ssh_port() {
    local confirm

    echo
    echo -ne "${YELLOW}Restore default SSH port (22)? (y/n): ${NC}"
    if ! read -r confirm; then
        echo
        confirm=""
    fi

    if ! [[ "$confirm" =~ ^[Yy]$ ]]; then
        echo
        echo -e "${YELLOW}${WARNING}${NC} Restoration cancelled"
        echo
        return 0
    fi

    echo
    echo -e "${PURPLE}====================${NC}"
    echo -e "${WHITE}SSH Port Restoration${NC}"
    echo -e "${PURPLE}====================${NC}"

    NEW_SSH_PORT=22
    configure_ssh_port
}

#================
# MENU FUNCTIONS
#================

show_main_menu() {
    echo -e "${CYAN}Please select an option:${NC}"
    echo

    echo -e "${GREEN}1.${NC} Change SSH port"
    echo -e "${RED}2.${NC} Restore default SSH port (22)"
    echo -e "${YELLOW}3.${NC} Exit"
    echo
}

handle_user_choice() {
    local choice

    while true; do
        echo -ne "${CYAN}Enter your choice: ${NC}"
        if ! read -r choice; then
            echo
            echo
            echo -e "${RED}${CROSS}${NC} Failed to read menu option."
            echo
            exit 1
        fi

        case "$choice" in
            1)
                change_ssh_port
                return $?
                ;;
            2)
                restore_default_ssh_port
                return $?
                ;;
            3)
                echo
                echo -e "${YELLOW}${WARNING}${NC} Exiting..."
                echo
                return 0
                ;;
            *)
                echo
                echo -e "${RED}${CROSS}${NC} Invalid option. Please select an option from the menu."
                echo
                ;;
        esac
    done
}

#==================
# MAIN ENTRY POINT
#==================

main() {
    if [ "$EUID" -ne 0 ]; then
        echo
        echo -e "${RED}${CROSS}${NC} This script must be run as root."
        echo
        exit 1
    fi

    echo
    echo -e "${PURPLE}=================${NC}"
    echo -e "${WHITE}SSH PORT MANAGER${NC}"
    echo -e "${PURPLE}=================${NC}"
    echo

    show_main_menu
    handle_user_choice
}

main
