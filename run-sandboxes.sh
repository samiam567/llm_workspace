#!/usr/bin/env bash

# ============================================
# OpenTerminal Multi-Sandbox Manager
# WSL2 / Native Ubuntu
# Detached tmux sessions
# Configurable sandbox port publishing, MCP & GUI
# ============================================

set -uo pipefail

# --------------------------------------------
# Configuration
# --------------------------------------------

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/sandboxes.json"
LOG_DIR="$SCRIPT_DIR/logs"

mkdir -p "$LOG_DIR"

# --------------------------------------------
# Helpers
# --------------------------------------------

info() {
    printf '\033[36m%s\033[0m\n' "$*"
}

success() {
    printf '\033[32m%s\033[0m\n' "$*"
}

warning() {
    printf '\033[33m%s\033[0m\n' "$*"
}

error() {
    printf '\033[31mERROR: %s\033[0m\n' "$*" >&2
}

fail() {
    error "$*"
    exit 1
}

# Validate IPv4 address.
valid_ipv4() {
    local ip="$1"
    local -a octets

    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1

    IFS='.' read -r -a octets <<< "$ip"

    [[ ${#octets[@]} -eq 4 ]] || return 1

    local octet
    for octet in "${octets[@]}"; do
        (( ${#octet} <= 3 )) || return 1
        (( 10#$octet <= 255 )) || return 1
    done

    return 0
}

# Validate port number.
valid_port() {
    local port="$1"

    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    (( ${#port} <= 5 )) || return 1
    (( 10#$port >= 1 && 10#$port <= 65535 ))
}

# Validate mapping: IP:HOST_PORT:SANDBOX_PORT
valid_mapping() {
    local mapping="$1"
    local ip host_port sandbox_port

    IFS=':' read -r ip host_port sandbox_port <<< "$mapping"

    [[ -n "$ip" && -n "$host_port" && -n "$sandbox_port" ]] || return 1

    valid_ipv4 "$ip" || return 1
    valid_port "$host_port" || return 1
    valid_port "$sandbox_port" || return 1

    return 0
}

# Unpublish stale host bindings targeting a managed sandbox port when the
# desired IP:HOST_PORT:SANDBOX_PORT differs from what is currently published.
reconcile_sandbox_ports() {
    local target_name="$1"
    shift
    local -a desired_mappings=("$@")

    local port_list_output
    if ! port_list_output=$(sbx port ls "$target_name" 2>&1); then
        warning "Could not list ports for $target_name before publishing; continuing."
        return 0
    fi

    # Extract IP:HOST_PORT:SANDBOX_PORT triples from sbx port ls output.
    local -a existing_mappings=()
    while IFS= read -r line; do
        local m
        while IFS= read -r m; do
            [[ -n "$m" ]] && existing_mappings+=("$m")
        done < <(
            awk '
                {
                    for (i = 1; i <= NF; i++) {
                        if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+:[0-9]+$/) {
                            print $i
                        }
                    }
                }
            ' <<< "$line"
        )

        # Also handle tabular output like: 0.0.0.0  6080  6080  tcp4
        while IFS= read -r m; do
            [[ -n "$m" ]] && existing_mappings+=("$m")
        done < <(
            awk '
                NF >= 3 && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
                    printf "%s:%s:%s\n", $1, $2, $3
                }
            ' <<< "$line"
        )
    done <<< "$port_list_output"

    local existing desired
    for existing in "${existing_mappings[@]}"; do
        local ex_ip ex_host ex_sbx
        IFS=':' read -r ex_ip ex_host ex_sbx <<< "$existing"

        # Only manage ports targeting 8000 (OpenTerminal), 8001 (MCP), or 6080 (noVNC).
        if [[ "$ex_sbx" != "8000" && "$ex_sbx" != "8001" && "$ex_sbx" != "6080" ]]; then
            continue
        fi

        local matches_desired=false
        for desired in "${desired_mappings[@]}"; do
            if [[ "$existing" == "$desired" ]]; then
                matches_desired=true
                break
            fi
        done

        if [[ "$matches_desired" == false ]]; then
            warning "Unpublishing stale port mapping on $target_name: $existing"
            sbx port unpublish "$target_name" "$existing" >/dev/null 2>&1 || true
        fi
    done
}

# Install TigerVNC (Xvnc) + XFCE + noVNC inside a sandbox using sudo/root.
install_gui_stack() {
    local target_name="$1"
    local setup_cmd='
        set -e
        rm -f /etc/apt/sources.list.d/sbx-gui-trixie.list /etc/apt/preferences.d/99-prefer-dhi-fallback-debian
        cat <<EOF >/etc/apt/sources.list.d/sbx-gui-trixie.list
deb http://deb.debian.org/debian trixie main
deb http://security.debian.org/debian-security trixie-security main
EOF
        cat <<EOF >/etc/apt/preferences.d/99-prefer-dhi-fallback-debian
Package: *
Pin: origin dhi.io
Pin-Priority: 990

Package: *
Pin: origin deb.debian.org
Pin-Priority: 500

Package: *
Pin: origin security.debian.org
Pin-Priority: 500
EOF
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            tigervnc-standalone-server tigervnc-tools xfce4 xfce4-terminal novnc websockify dbus-x11 x11-apps
    '

    sbx exec "$target_name" bash -c "
        if command -v sudo >/dev/null 2>&1; then
            sudo sh -c '$setup_cmd'
        elif [ \"\$(id -u)\" -eq 0 ]; then
            sh -c '$setup_cmd'
        else
            echo 'No sudo or root privileges available inside sandbox' >&2
            exit 1
        fi
    "
}

# --------------------------------------------
# Dependencies
# --------------------------------------------

for dependency in jq docker sbx tmux base64 realpath awk grep sort wc; do
    command -v "$dependency" >/dev/null 2>&1 ||
        fail "Missing dependency: $dependency"
done

docker info >/dev/null 2>&1 ||
    fail "Docker daemon is unavailable."

[[ -f "$CONFIG_FILE" ]] ||
    fail "sandboxes.json not found."

jq empty "$CONFIG_FILE" >/dev/null 2>&1 ||
    fail "Invalid JSON in sandboxes.json."

jq -e '.sandboxes | type == "array"' "$CONFIG_FILE" >/dev/null ||
    fail "Configuration must contain a sandboxes array."

# --------------------------------------------
# Enabled sandbox count
# --------------------------------------------

enabled_count=$(jq '[.sandboxes[] | select(.enabled == true)] | length' "$CONFIG_FILE")

if [[ "$enabled_count" -eq 0 ]]; then
    warning "No enabled sandboxes configured."
    exit 0
fi

# --------------------------------------------
# Validate unique names, OpenTerminal, MCP, and GUI bindings
# --------------------------------------------

names=$(jq -c '[.sandboxes[] | select(.enabled == true) | ."sandbox-name"]' "$CONFIG_FILE")
ports=$(jq -c '[.sandboxes[] | select(.enabled == true) | ."sandbox-port"]' "$CONFIG_FILE")

[[ $(jq 'unique | length' <<< "$names") -eq "$enabled_count" ]] ||
    fail "Duplicate sandbox names detected."

[[ $(jq 'unique | length' <<< "$ports") -eq "$enabled_count" ]] ||
    fail "Duplicate OpenTerminal ports detected."

mcp_bindings=$(jq -c '
    [
      .sandboxes[]
      | select(.enabled == true)
      | select((."mcp-enabled" // ."mcp" // false) == true)
      | ((."mcp-host" // ."mcp-bind" // "0.0.0.0") + ":" + ((."mcp-port" // 8001) | tostring))
    ]
' "$CONFIG_FILE")
mcp_bindings_count=$(jq 'length' <<< "$mcp_bindings")

[[ $(jq 'unique | length' <<< "$mcp_bindings") -eq "$mcp_bindings_count" ]] ||
    fail "Duplicate MCP host:port bindings detected across enabled MCP sandboxes."

gui_bindings=$(jq -c '
    [
      .sandboxes[]
      | select(.enabled == true)
      | select((."gui-enabled" // ."gui" // false) == true)
      | ((."gui-host" // ."gui-bind" // "127.0.0.1") + ":" + ((."gui-port" // 6080) | tostring))
    ]
' "$CONFIG_FILE")
gui_bindings_count=$(jq 'length' <<< "$gui_bindings")

[[ $(jq 'unique | length' <<< "$gui_bindings") -eq "$gui_bindings_count" ]] ||
    fail "Duplicate GUI host:port bindings detected across enabled GUI sandboxes."

# --------------------------------------------
# Start Docker Compose
# --------------------------------------------

# info "Starting Docker Compose..."

cd "$SCRIPT_DIR" || fail "Unable to enter project directory."

# docker compose up -d ||
#     fail "Docker Compose failed."

# success "Docker Compose is running."

# --------------------------------------------
# Start tmux server
# --------------------------------------------

tmux start-server 2>/dev/null || true

tmux set-window-option -g remain-on-exit on

# --------------------------------------------
# Process enabled sandboxes
# --------------------------------------------

mapfile -t sandboxes < <(jq -c '.sandboxes[] | select(.enabled == true)' "$CONFIG_FILE")

for sandbox in "${sandboxes[@]}"; do

    name=$(jq -r '."sandbox-name" // empty' <<< "$sandbox")
    workspace=$(jq -r '."sandbox-workspace-folder" // empty' <<< "$sandbox")
    api_key=$(jq -r '."sandbox-api-key" // empty' <<< "$sandbox")
    port=$(jq -r '."sandbox-port" // empty' <<< "$sandbox")

    mcp_enabled=$(jq -r '(."mcp-enabled" // ."mcp" // false)' <<< "$sandbox")
    mcp_host=$(jq -r '(."mcp-host" // ."mcp-bind" // "0.0.0.0")' <<< "$sandbox")
    mcp_port=$(jq -r '."mcp-port" // empty' <<< "$sandbox")

    gui_enabled=$(jq -r '(."gui-enabled" // ."gui" // false)' <<< "$sandbox")
    gui_host=$(jq -r '(."gui-host" // ."gui-bind" // "127.0.0.1")' <<< "$sandbox")
    gui_port=$(jq -r '."gui-port" // empty' <<< "$sandbox")
    gui_password=$(jq -r '."gui-password" // empty' <<< "$sandbox")

    root_size=$(jq -r '."sandbox-root-size" // empty' <<< "$sandbox")
    docker_size=$(jq -r '."sandbox-docker-size" // empty' <<< "$sandbox")

    if [[ "$mcp_enabled" == "true" && -z "$mcp_port" ]]; then
        mcp_port="8001"
    fi

    if [[ "$gui_enabled" == "true" && -z "$gui_port" ]]; then
        gui_port="6080"
    fi

    echo
    echo "=========================================="
    info "Processing sandbox: $name"
    echo "Workspace: $workspace"
    echo "OpenTerminal host port: $port"
    echo "MCP enabled: $mcp_enabled"
    if [[ "$mcp_enabled" == "true" ]]; then
        echo "MCP bind: $mcp_host:$mcp_port"
    fi
    echo "GUI enabled: $gui_enabled"
    if [[ "$gui_enabled" == "true" ]]; then
        echo "GUI (noVNC) bind: $gui_host:$gui_port"
        if [[ -n "$gui_password" ]]; then
            echo "GUI password: configured"
        else
            echo "GUI password: none"
        fi
    fi
    echo "=========================================="

    # ----------------------------------------
    # Validate configuration
    # ----------------------------------------

    if [[ -z "$name" ||
          -z "$workspace" ||
          -z "$api_key" ||
          "$api_key" == YOUR_SECRET* ]] ||
       ! valid_port "$port"; then

        error "Invalid configuration for $name. Skipping."
        continue
    fi

    if [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        error "Invalid sandbox name: $name"
        continue
    fi

    if [[ "$mcp_enabled" != "true" && "$mcp_enabled" != "false" ]]; then
        error "Invalid mcp flag for $name (must be true or false). Skipping."
        continue
    fi

    if [[ "$mcp_enabled" == "true" ]]; then
        if ! valid_ipv4 "$mcp_host"; then
            error "Invalid mcp-host ($mcp_host) for $name. Skipping."
            continue
        fi
        if ! valid_port "$mcp_port"; then
            error "Invalid mcp-port ($mcp_port) for $name. Skipping."
            continue
        fi
    fi

    if [[ "$gui_enabled" != "true" && "$gui_enabled" != "false" ]]; then
        error "Invalid gui flag for $name (must be true or false). Skipping."
        continue
    fi

    if [[ "$gui_enabled" == "true" ]]; then
        if ! valid_ipv4 "$gui_host"; then
            error "Invalid gui-host ($gui_host) for $name. Skipping."
            continue
        fi
        if ! valid_port "$gui_port"; then
            error "Invalid gui-port ($gui_port) for $name. Skipping."
            continue
        fi
    fi

    # ----------------------------------------
    # Resolve workspace
    # ----------------------------------------

    if [[ "$workspace" != /* ]]; then
        workspace="$SCRIPT_DIR/$workspace"
    fi

    workspace=$(realpath -m "$workspace")

    if [[ ! -d "$workspace" ]]; then
        mkdir -p "$workspace" ||
            { error "Unable to create workspace."; continue; }

        success "Created workspace: $workspace"
    fi

    # ----------------------------------------
    # Check sandbox existence
    # ----------------------------------------

    if ! sandbox_list=$(sbx list 2>&1); then
        error "Unable to retrieve sandbox list: $sandbox_list"
        continue
    fi

    exists=false

    if awk -v name="$name" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i == name) found = 1
            }
        }
        END { exit !found }
    ' <<< "$sandbox_list"; then
        exists=true
    fi

    # ----------------------------------------
    # Create sandbox if necessary
    # ----------------------------------------

    if [[ "$exists" == false ]]; then

        warning "Creating sandbox: $name"

        create_args=()

        if [[ -n "$root_size" ]]; then
            create_args+=("DOCKER_SANDBOXES_ROOT_SIZE=$root_size")
        fi

        if [[ -n "$docker_size" ]]; then
            create_args+=("DOCKER_SANDBOXES_DOCKER_SIZE=$docker_size")
        fi

        if [[ ${#create_args[@]} -gt 0 ]]; then
            if ! env "${create_args[@]}" sbx create \
                --name "$name" shell "$workspace"; then
                error "Sandbox creation failed."
                continue
            fi
        else
            if ! sbx create --name "$name" shell "$workspace"; then
                error "Sandbox creation failed."
                continue
            fi
        fi

        success "Sandbox created: $name"

    else
        success "Sandbox already exists: $name"
    fi

    # ----------------------------------------
    # Configure published ports before exec/run
    # ----------------------------------------

    # Always include the OpenTerminal mapping.
    publish_ports=(
        "0.0.0.0:$port:8000"
    )

    if [[ "$mcp_enabled" == "true" ]]; then
        publish_ports+=(
            "$mcp_host:$mcp_port:8001"
        )
    fi

    if [[ "$gui_enabled" == "true" ]]; then
        publish_ports+=(
            "$gui_host:$gui_port:6080"
        )
    fi

    # Read additional configured mappings.
    if ! jq -e '
        (."sandbox-published-ports" // []) | type == "array"
    ' <<< "$sandbox" >/dev/null; then
        error "sandbox-published-ports must be an array for $name."
        continue
    fi

    while IFS= read -r mapping; do
        [[ -n "$mapping" ]] && publish_ports+=("$mapping")
    done < <(
        jq -r '."sandbox-published-ports"[]? // empty' <<< "$sandbox"
    )

    # Validate all mappings before applying them.
    port_config_valid=true

    for mapping in "${publish_ports[@]}"; do
        if ! valid_mapping "$mapping"; then
            error "Invalid port mapping: $mapping"
            port_config_valid=false
            break
        fi
    done

    if [[ "$port_config_valid" == false ]]; then
        error "Skipping port configuration for $name."
        continue
    fi

    # Reject duplicate mappings.
    unique_mappings=$(printf '%s\n' "${publish_ports[@]}" | sort -u)

    if [[ $(wc -l <<< "$unique_mappings") -ne ${#publish_ports[@]} ]]; then
        error "Duplicate port mappings configured for $name."
        continue
    fi

    # Reject duplicate host IP/host port combinations.
    host_bindings=()

    for mapping in "${publish_ports[@]}"; do
        IFS=':' read -r ip host_port sandbox_port <<< "$mapping"
        host_bindings+=("$ip:$host_port")
    done

    unique_bindings=$(printf '%s\n' "${host_bindings[@]}" | sort -u)

    if [[ $(wc -l <<< "$unique_bindings") -ne ${#host_bindings[@]} ]]; then
        error "Duplicate host IP/port bindings configured for $name."
        continue
    fi

    reconcile_sandbox_ports "$name" "${publish_ports[@]}"

    echo
    info "Applying port configuration to $name..."

    for mapping in "${publish_ports[@]}"; do

        IFS=':' read -r ip host_port sandbox_port <<< "$mapping"

        info "Publishing: $mapping"

        if publish_output=$(sbx port publish "$name" "$mapping" 2>&1); then
            success "Published: $mapping"
            continue
        fi

        # Treat an existing identical mapping as success.
        # Do not silently accept mappings targeting another port.
        if grep -Fq "already published to sandbox port $sandbox_port" \
            <<< "$publish_output"; then

            success "Already published: $mapping"
            continue
        fi

        error "Failed to publish $mapping on $name."
        error "$publish_output"
        port_config_valid=false
        break

    done

    if [[ "$port_config_valid" == false ]]; then
        error "One or more port mappings failed for $name."
        continue
    fi

    success "Port configuration applied."

    # ----------------------------------------
    # Install GUI stack if enabled (new or existing)
    # ----------------------------------------

    if [[ "$gui_enabled" == "true" ]]; then
        if ! sbx exec "$name" bash -c \
            "command -v Xvnc >/dev/null 2>&1 && command -v vncpasswd >/dev/null 2>&1 && command -v websockify >/dev/null 2>&1 && command -v startxfce4 >/dev/null 2>&1"; then
            warning "Installing GUI desktop and noVNC stack for $name..."
            if ! install_gui_stack "$name"; then
                error "GUI stack installation failed for $name."
                continue
            fi
            success "GUI stack installed for $name."
        else
            info "GUI stack already installed for $name."
        fi
    fi

    # ----------------------------------------
    # Ensure OpenTerminal (and MCP extras) are installed
    # ----------------------------------------

    if ! sbx exec "$name" bash -c "command -v open-terminal >/dev/null 2>&1"; then
        warning "Installing OpenTerminal for $name..."
        pkg="open-terminal"
        [[ "$mcp_enabled" == "true" ]] && pkg="open-terminal[mcp]"
        if ! sbx exec "$name" bash -c \
            "python3 -m pip install --upgrade '$pkg' --break-system-packages"; then
            error "OpenTerminal installation failed for $name."
            continue
        fi
        success "OpenTerminal installed for $name."
    elif [[ "$mcp_enabled" == "true" ]]; then
        if ! sbx exec "$name" bash -c "python3 -c 'import fastmcp' >/dev/null 2>&1"; then
            warning "Installing OpenTerminal MCP extras for $name..."
            if ! sbx exec "$name" bash -c \
                "python3 -m pip install --upgrade 'open-terminal[mcp]' --break-system-packages"; then
                error "OpenTerminal MCP installation failed for $name."
                continue
            fi
            success "OpenTerminal MCP extras installed for $name."
        fi
    fi

    # ----------------------------------------
    # Construct OpenTerminal launch command
    # ----------------------------------------

    encoded_key=$(printf '%s' "$api_key" | base64 -w 0)

    terminal_command="KEY=\$(printf '%s' '$encoded_key' | base64 -d); exec open-terminal run --host 0.0.0.0 --port 8000 --api-key \"\$KEY\""

    printf -v launch_command \
        'exec sbx run --name %q -- bash -lc %q' \
        "$name" "$terminal_command"

    # ----------------------------------------
    # OpenTerminal tmux session
    # ----------------------------------------

    session="openterminal-$name"

    if tmux has-session -t "=$session" 2>/dev/null; then

        pane_dead=$(tmux display-message -p \
            -t "=$session:0.0" '#{pane_dead}' 2>/dev/null || echo 1)

        if [[ "$pane_dead" == "1" ]]; then

            warning "Restarting stopped OpenTerminal session: $name"

            if ! tmux respawn-pane -k \
                -t "=$session:0.0" "$launch_command"; then
                error "Unable to restart session: $session"
                continue
            fi

        else
            success "OpenTerminal already running: $name"
            info "Session: $session"
        fi

    else

        info "Creating tmux session: $session"

        if ! tmux new-session -d \
            -s "$session" \
            -n openterminal \
            "$launch_command"; then

            error "Unable to create tmux session: $session"
            continue
        fi

        success "OpenTerminal session started."
        info "Session: $session"

    fi

    info "Endpoint: http://localhost:$port"

    # ----------------------------------------
    # MCP tmux session when mcp-enabled=true
    # ----------------------------------------

    if [[ "$mcp_enabled" == "true" ]]; then

        mcp_command="KEY=\$(printf '%s' '$encoded_key' | base64 -d); export OPEN_TERMINAL_API_KEY=\"\$KEY\"; umask 077; printf 'api_key = \"%s\"\n' \"\$KEY\" > /tmp/open-terminal-mcp.toml; exec open-terminal mcp --transport streamable-http --host 0.0.0.0 --port 8001 --config /tmp/open-terminal-mcp.toml"
        
        printf -v mcp_launch_command \
            'exec sbx run --name %q -- bash -lc %q' \
            "$name" "$mcp_command"

        mcp_session="mcp-$name"

        if tmux has-session -t "=$mcp_session" 2>/dev/null; then

            mcp_pane_dead=$(tmux display-message -p \
                -t "=$mcp_session:0.0" '#{pane_dead}' 2>/dev/null || echo 1)

            if [[ "$mcp_pane_dead" == "1" ]]; then

                warning "Restarting stopped MCP session: $name"

                if ! tmux respawn-pane -k \
                    -t "=$mcp_session:0.0" "$mcp_launch_command"; then
                    error "Unable to restart MCP session: $mcp_session"
                    continue
                fi

            else
                success "MCP server already running: $name"
                info "MCP Session: $mcp_session"
            fi

        else

            info "Creating MCP tmux session: $mcp_session"

            if ! tmux new-session -d \
                -s "$mcp_session" \
                -n mcp \
                "$mcp_launch_command"; then

                error "Unable to create MCP tmux session: $mcp_session"
                continue
            fi

            success "MCP session started."
            info "MCP Session: $mcp_session"

        fi

        if [[ "$mcp_host" == "0.0.0.0" ]]; then
            info "MCP Endpoint: http://localhost:$mcp_port/mcp (listening on all interfaces)"
        else
            info "MCP Endpoint: http://$mcp_host:$mcp_port/mcp"
        fi

    fi

    # ----------------------------------------
    # GUI (noVNC) tmux session when gui=true
    # ----------------------------------------

    if [[ "$gui_enabled" == "true" ]]; then

        encoded_gui_password=$(printf '%s' "$gui_password" | base64 -w 0)

        gui_command_inner="
            unset WAYLAND_DISPLAY
            export DISPLAY=:1 XDG_SESSION_TYPE=x11
            pkill -x Xvnc 2>/dev/null || true
            pkill -x websockify 2>/dev/null || true
            mkdir -p \"\$HOME/.vnc\"
            chmod 700 \"\$HOME/.vnc\"
            rm -f \"\$HOME/.vnc/passwd\"
            GUI_PASS=\$(printf '%s' '$encoded_gui_password' | base64 -d)
            if [ -n \"\$GUI_PASS\" ]; then
                printf '%s\n' \"\$GUI_PASS\" | vncpasswd -f > \"\$HOME/.vnc/passwd\"
                chmod 600 \"\$HOME/.vnc/passwd\"
                Xvnc :1 -geometry 1920x1080 -depth 24 -SecurityTypes VNCAuth -PasswordFile \"\$HOME/.vnc/passwd\" -localhost yes &
            else
                Xvnc :1 -geometry 1920x1080 -depth 24 -SecurityTypes None -localhost yes &
            fi
            XVNC_PID=\$!
            sleep 2
            kill -0 \"\$XVNC_PID\" 2>/dev/null || { echo \"Xvnc failed to start\" >&2; exit 1; }
            dbus-launch --exit-with-session startxfce4 >/tmp/xfce.log 2>&1 &
            exec websockify --web=/usr/share/novnc/ 0.0.0.0:6080 localhost:5901
        "

        printf -v gui_launch_command \
            'exec sbx run --name %q -- bash -lc %q' \
            "$name" "$gui_command_inner"

        gui_session="gui-$name"

        if tmux has-session -t "=$gui_session" 2>/dev/null; then

            gui_pane_dead=$(tmux display-message -p \
                -t "=$gui_session:0.0" '#{pane_dead}' 2>/dev/null || echo 1)

            if [[ "$gui_pane_dead" == "1" ]]; then

                warning "Restarting stopped GUI session: $name"

                if ! tmux respawn-pane -k \
                    -t "=$gui_session:0.0" "$gui_launch_command"; then
                    error "Unable to restart GUI session: $gui_session"
                    continue
                fi

            else
                success "GUI session already running: $name"
                info "GUI Session: $gui_session"
            fi

        else

            info "Creating GUI tmux session: $gui_session"

            if ! tmux new-session -d \
                -s "$gui_session" \
                -n novnc \
                "$gui_launch_command"; then

                error "Unable to create GUI tmux session: $gui_session"
                continue
            fi

            success "GUI session started."
            info "GUI Session: $gui_session"

        fi

        if [[ "$gui_host" == "0.0.0.0" ]]; then
            info "GUI URL: http://localhost:$gui_port/vnc.html (listening on all interfaces)"
        else
            info "GUI URL: http://$gui_host:$gui_port/vnc.html"
        fi

    fi

done

# --------------------------------------------
# Summary
# --------------------------------------------

echo
echo "=========================================="
success "Sandbox manager finished."
echo "Enabled sandboxes: $enabled_count"
echo "=========================================="

echo
info "OpenTerminal tmux sessions:"

tmux list-sessions -F '#{session_name}' 2>/dev/null |
    grep '^openterminal-' || true

echo
info "MCP tmux sessions:"

tmux list-sessions -F '#{session_name}' 2>/dev/null |
    grep '^mcp-' || true

echo
info "GUI tmux sessions:"

tmux list-sessions -F '#{session_name}' 2>/dev/null |
    grep '^gui-' || true

echo
info "Attach to a session:"
echo "tmux attach -t openterminal-SANDBOX_NAME"
echo "tmux attach -t mcp-SANDBOX_NAME"
echo "tmux attach -t gui-SANDBOX_NAME"

echo
info "Detach without stopping it: Ctrl+B, then D"