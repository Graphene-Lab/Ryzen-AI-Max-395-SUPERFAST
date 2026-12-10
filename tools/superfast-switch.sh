#!/usr/bin/env bash
# superfast-switch — activate one model profile on the SUPERFAST machine.
#
# Only one profile runs at a time and serves an OpenAI-compatible API on
# port 8731, so clients (and AgentBridge) never change their configuration
# when you switch model. Switching stops the previous profile first, which
# releases its memory before the next model loads. The profile you activate is
# also the one that starts at boot: `use` enables it and disables the other
# profile units, which the setup script installs disabled.
#
# Every profile is a llama.cpp server, on a Vulkan build or the ROCmFPX one;
# readiness is detected by HTTP 200 on /health.
#
# Usage:
#   superfast-switch status
#   superfast-switch list
#   superfast-switch use gemma|ornith|ornith122|inkling|nemotron
#   superfast-switch mode pinned|auto
#   superfast-switch state
#   superfast-switch profile-for <model-id>
#   superfast-switch stop
#   superfast-switch api-key status|on|off|show|set [key]|clear
#   superfast-switch vision status|on|off
#   superfast-switch image status|on|off|check [standard|2k]
#
# `mode auto` lets the gateway pick the profile from the client's `model`
# field: it maps the id to a profile and switches only when the engine is
# idle, answering 409 otherwise. `mode pinned` (the default) keeps the loaded
# profile whatever the client asks for, which is what a manual `use` implies.
# `state` is the one-line, machine-readable snapshot the gateway gates on.
#
# The API key is enforced by the gateway (superfast-gateway.service) on :8741.
# Every profile binds :8731 to loopback, so the gateway is the ONLY way in from
# the network: `api-key on` means "reachable from the LAN, key required" and
# `api-key off` means "no remote access at all" (loopback on the host still
# works, no key needed there).
#
# `vision on|off` toggles the vision component of the ACTIVE profile (gemma,
# ornith, ornith122, inkling and nemotron; deepseek is text-only). It restarts that profile
# and drops its prompt cache, so use it between conversations. The vision
# files are downloaded at setup whether or not the toggle is used.
set -euo pipefail

XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export XDG_RUNTIME_DIR
PORT="${SUPERFAST_PORT:-8731}"
HEALTH="http://127.0.0.1:${PORT}/health"
GEMMA_DIR="${SUPERFAST_GEMMA_DIR:-$HOME/gemma-models}"
ORNITH_DIR="${SUPERFAST_ORNITH_DIR:-$HOME/ornith-models}"
ORNITH122_DIR="${SUPERFAST_ORNITH122_DIR:-$HOME/ornith122-models}"
INKLING_DIR="${SUPERFAST_INKLING_DIR:-$HOME/inkling-models}"
NEMOTRON_DIR="${SUPERFAST_NEMOTRON_DIR:-$HOME/nemotron-models}"
API_KEY_FILE="${SUPERFAST_KEY_FILE:-$HOME/.config/superfast/api.key}"
GATEWAY_UNIT="${SUPERFAST_GATEWAY_UNIT:-superfast-gateway.service}"
GATEWAY_PORT="${SUPERFAST_GATEWAY_PORT:-8741}"
MODE_FILE="${SUPERFAST_MODE_FILE:-$HOME/.config/superfast/mode}"

declare -A UNIT=(
    [gemma]="${SUPERFAST_GEMMA_UNIT:-gemma.service}"
    [ornith]="${SUPERFAST_ORNITH_UNIT:-ornith.service}"
    [ornith122]="${SUPERFAST_ORNITH122_UNIT:-ornith122.service}"
    [inkling]="${SUPERFAST_INKLING_UNIT:-inkling.service}"
    [nemotron]="${SUPERFAST_NEMOTRON_UNIT:-nemotron.service}"
)
declare -A LABEL=(
    [gemma]="Gemma-4-26B-A4B ROCmFP4 (llama-rocmfpx)"
    [ornith]="Ornith-1.5-35B-A3B ROCmFP4 (llama-rocmfpx)"
    [ornith122]="Ornith-1.5-122B MXFP4 (llama.cpp Vulkan)"
    [inkling]="Inkling-2-Mini IQ4_NL (llama.cpp Vulkan)"
    [nemotron]="Nemotron-3.5-Super-VL-120B-A12B UD-Q3_K_XL (llama.cpp Vulkan)"
)
PROFILES=(gemma ornith ornith122 inkling nemotron)

# Served model id -> profile, for `mode auto`. These are the ids the units
# answer with (`--alias`), never the display labels: a client sends what its
# configuration lists, and a display name is not a contract. A client that
# sends the profile name itself is accepted too.
declare -A ALIAS=(
    [gemma-4-26b-a4b]=gemma
    [ornith-1.5-35b-a3b]=ornith
    [ornith-1.5-122b]=ornith122
    [inkling-2-mini]=inkling
    [nemotron-3.5-super-vl-120b]=nemotron
)

# The orchestrator is a small, fast model that runs ALONGSIDE a profile (it is
# not a profile itself): clients may ask it to decide what to do, and it wakes
# the big model only when needed. Toggle it with `orchestrator on|off`.
ORCH_UNIT="${SUPERFAST_ORCH_UNIT:-orchestrator.service}"
ORCH_DIR="${SUPERFAST_ORCH_DIR:-$HOME/small-models}"
ORCH_PORT="${SUPERFAST_ORCH_PORT:-8732}"
ORCH_HEALTH="http://127.0.0.1:${ORCH_PORT}/health"

# Vision is a per-profile toggle. The projector (gemma, ornith, ornith122) is
# loaded only when a systemd drop-in is active in the unit's .d/ directory.
# The drop-in templates are staged here by setup and moved into .d/ by
# `vision on`, removed by `vision off`. Because the engine reads the flag once
# at startup, toggling restarts the profile and drops its prompt cache.
VISION_DIR="${SUPERFAST_VISION_DIR:-$HOME/.config/superfast/vision}"
# Profiles whose engine can carry a vision component. deepseek is text-only:
# no encoder exists in its repository, so the toggle is not available for it.
# gemma, ornith, ornith122, inkling and nemotron load an --mmproj projector
# through their drop-in, which is why the projector is still an opt-in.
VISION_CAPABLE="gemma ornith ornith122 inkling nemotron"

# Is a word in a space-separated list?
is_in() { # "list" word
    case " $1 " in *" $2 "*) return 0 ;; esac
    return 1
}

http_ok() {
    # A reply is not enough: a llama.cpp profile binds its port immediately and
    # answers 503 "Loading model" until the weights are in memory, so require
    # HTTP 200. Without this the switch announces a profile that is not ready
    # yet (measured: gemma reported "serving" after 10 s and answered 503).
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$HEALTH" 2>/dev/null)" = "200" ]
}

model_name() {
    # Best effort: llama.cpp exposes the served id on /v1/models.
    local m
    m="$(curl -s --max-time 5 "$HEALTH" 2>/dev/null \
        | sed -n 's/.*"model"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
    [ -n "$m" ] && { echo "$m"; return; }
    m="$(curl -s --max-time 5 "http://127.0.0.1:${PORT}/v1/models" 2>/dev/null \
        | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
    echo "$m"
}

unit_state() {
    local s
    s="$(systemctl --user is-active "$1" 2>/dev/null | head -n 1)"
    echo "${s:-inactive}"
}

unit_active() {
    [ "$(unit_state "$1")" = "active" ]
}

# Seconds since the unit entered its active state. The monotonic clock is used
# so no timezone or DST arithmetic can move the answer.
unit_age() { # unit
    local enter now
    enter="$(systemctl --user show -p ActiveEnterTimestampMonotonic --value "$1" 2>/dev/null)"
    case "$enter" in ''|0) echo 0; return ;; esac
    now="$(awk '{printf "%d", $1 * 1000000}' /proc/uptime)"
    [ "$now" -gt "$enter" ] && echo "$(( (now - enter) / 1000000 ))" || echo 0
}

weights_ready() {
    case "$1" in
        gemma)
            [ -f "$GEMMA_DIR/.download-complete" ] ;;
        ornith)
            [ -f "$ORNITH_DIR/.download-complete" ] ;;
        ornith122)
            [ -f "$ORNITH122_DIR/.download-complete" ] ;;
        inkling)
            [ -f "$INKLING_DIR/.download-complete" ] ;;
        nemotron)
            [ -f "$NEMOTRON_DIR/.download-complete" ] ;;
    esac
}

cmd_status() {
    echo "profiles (API on 127.0.0.1:${PORT}, one at a time):"
    for p in "${PROFILES[@]}"; do
        st="$(unit_state "${UNIT[$p]}")"
        mark=""; [ "$st" = "active" ] && mark="   <== ACTIVE"
        printf '  %-9s %-28s %s%s\n' "$p" "${UNIT[$p]}" "$st" "$mark"
    done
    ost="$(unit_state "$ORCH_UNIT")"
    printf '  %-9s %-28s %s (port %s)\n' "orchestr." "$ORCH_UNIT" "$ost" "$ORCH_PORT"
    m="$(model_name)"
    if [ -n "$m" ]; then
        echo "serving now: $m"
    else
        echo "no model responding on :${PORT}"
    fi
    if [ -s "$API_KEY_FILE" ]; then k="set"; else k="not set"; fi
    echo "api key: $k, gateway $(unit_state "$GATEWAY_UNIT") (port ${GATEWAY_PORT}, the only LAN path)"
    echo "mode: $(mode_value)"
    # Vision state of the active profile, on one line so the desktop menu can
    # read it from the same `status` call. supported=no for the text-only
    # profile (deepseek) and when nothing is running.
    local vp vsup ven
    vp="$(active_profile)"
    vsup=no; ven=no
    if [ -n "$vp" ] && is_in "$VISION_CAPABLE" "$vp"; then
        vsup=yes
        [ -f "$(vision_override_path "$vp")" ] && ven=yes
    fi
    echo "vision: supported=$vsup enabled=$ven profile=${vp:-none}"
    # Same idea for the image generator: the panel and the TUI read this line
    # instead of recomputing the memory table themselves.
    image_check 2>/dev/null | head -n 1 || true
}

# Turn the LAN-facing API key on or off, and manage the key itself. `on` keeps
# an existing key and only starts the gateway, so a running client is not
# invalidated; `set` writes a given key (or a fresh one when none is given) and
# turns the gateway on; `clear` removes the key and stops the gateway.
cmd_apikey() {
    local action="${1:-status}"
    case "$action" in
        status)
            if [ -s "$API_KEY_FILE" ]; then
                echo "api key: set ($API_KEY_FILE)"
            else
                echo "api key: not set"
            fi
            echo "gateway: $(unit_state "$GATEWAY_UNIT") on :${GATEWAY_PORT} (the only LAN path)"
            ;;
        show)
            [ -s "$API_KEY_FILE" ] || { echo "no api key set (run: superfast-switch api-key set)" >&2; return 3; }
            cat "$API_KEY_FILE"; echo
            ;;
        on)
            if [ -s "$API_KEY_FILE" ]; then
                systemctl --user enable --now "$GATEWAY_UNIT" 2>/dev/null || {
                    echo "could not start $GATEWAY_UNIT; create it with deploy/setup-fedora.sh" >&2
                    return 1; }
                echo "api key on :${GATEWAY_PORT} (key unchanged: $(cat "$API_KEY_FILE"))"
            else
                cmd_apikey set ""
            fi
            ;;
        set)
            local k="${2:-}"
            if [ -z "$k" ]; then
                # 32 chars drawn from 48 random bytes: a longer source avoids
                # the short key that tr -dc '/+=' alone could leave behind.
                k="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)"
            fi
            mkdir -p "$(dirname "$API_KEY_FILE")"
            printf '%s' "$k" > "$API_KEY_FILE"
            chmod 600 "$API_KEY_FILE"
            systemctl --user enable --now "$GATEWAY_UNIT" 2>/dev/null || {
                echo "key saved to $API_KEY_FILE, but $GATEWAY_UNIT could not be started;" >&2
                echo "create it with deploy/setup-fedora.sh, then: superfast-switch api-key on" >&2
                return 1; }
            echo "$k"
            echo "api key on :${GATEWAY_PORT}; clients send: Authorization: Bearer <key>" >&2
            ;;
        off)
            systemctl --user stop "$GATEWAY_UNIT" 2>/dev/null || true
            echo "api key off: gateway stopped, no access from the LAN (loopback on the host still works)"
            ;;
        clear)
            rm -f "$API_KEY_FILE"
            systemctl --user disable --now "$GATEWAY_UNIT" 2>/dev/null || true
            echo "api key cleared: key removed and gateway stopped"
            ;;
        *)
            echo "usage: $0 api-key status|on|off|show|set [key]|clear" >&2
            exit 2
            ;;
    esac
}

orch_ready() {
    [ -f "$ORCH_DIR/.download-complete" ] && return 0
    # Do not write this as [ -f "$ORCH_DIR"/*.gguf ]: the glob expands into
    # more arguments when the directory holds two files, and the test then
    # fails with "binary operator expected". compgen -G is safe.
    compgen -G "$ORCH_DIR/*.gguf" >/dev/null 2>&1
}

cmd_orchestrator() {
    local action="${1:-status}"
    case "$action" in
        on)
            if systemctl --user list-unit-files "$ORCH_UNIT" >/dev/null 2>&1 && \
               ! systemctl --user cat "$ORCH_UNIT" >/dev/null 2>&1; then
                echo "orchestrator unit '$ORCH_UNIT' not installed yet" >&2
                return 1
            fi
            if ! orch_ready; then
                echo "orchestrator weights not present in $ORCH_DIR yet" >&2
                return 3
            fi
            systemctl --user start "$ORCH_UNIT"
            for i in $(seq 1 60); do
                # Same as http_ok: the small model also serves llama.cpp, which
                # answers 503 while loading.
                if [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$ORCH_HEALTH" 2>/dev/null)" = "200" ]; then
                    echo "orchestrator active on :${ORCH_PORT} (after ~$((i * 5))s)"
                    return 0
                fi
                sleep 5
            done
            echo "orchestrator started but /health not answering on :${ORCH_PORT}" >&2
            return 1
            ;;
        off)
            systemctl --user stop "$ORCH_UNIT" 2>/dev/null || true
            echo "orchestrator off"
            ;;
        status)
            echo "orchestrator: $(unit_state "$ORCH_UNIT") (unit $ORCH_UNIT, port $ORCH_PORT, weights $ORCH_DIR)"
            ;;
        *)
            echo "usage: $0 orchestrator on|off|status" >&2
            exit 2
            ;;
    esac
}

# The profile whose unit is currently active, or empty when none is.
active_profile() {
    for p in "${PROFILES[@]}"; do
        unit_active "${UNIT[$p]}" && { echo "$p"; return; }
    done
    echo ""
}

# A container whose main process is in state D is unkillable: SIGTERM, SIGKILL and
# `podman rm -f` all wait for a kernel call that never returns, and the GPU memory
# it holds comes back only with a reboot. `use` checks this so the failure is named
# instead of hanging on `podman rm -f` at the next start.
wedged() { # unit
    local unit="$1" name pid stat
    # An engine that answers is not wedged, whatever its process is doing.
    http_ok && return 1
    name="${unit%.service}-server"
    pid="$(podman inspect -f '{{.State.Pid}}' "$name" 2>/dev/null)" || return 1
    [ -n "$pid" ] || return 1
    stat="$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ')"
    case "$stat" in D*) return 0 ;; esac
    return 1
}

# --- who decides which profile serves ---------------------------------------
#
# `pinned` (the default) keeps the loaded profile whatever a client asks for:
# the `model` field decorates the request and nothing else, which is what every
# client got until now. `auto` lets the gateway map that field to a profile and
# switch, but only from an idle engine, and 409 while it is serving — an agent
# sends a turn every few seconds, so a switch mid-session costs a full reload
# and drops the prompt cache.
mode_value() {
    local m=""
    [ -s "$MODE_FILE" ] && m="$(head -n 1 "$MODE_FILE" | tr -d '[:space:]')"
    [ "$m" = "auto" ] && echo auto || echo pinned
}

cmd_mode() {
    case "${1:-status}" in
        status)
            echo "mode: $(mode_value)"
            ;;
        pinned|auto)
            mkdir -p "$(dirname "$MODE_FILE")"
            printf '%s\n' "$1" > "$MODE_FILE"
            echo "mode: $1"
            if [ "$1" = "auto" ]; then
                echo "  the gateway reads the client's model field, switches only when the" >&2
                echo "  engine is idle, and answers 409 while a request is running." >&2
            fi
            ;;
        *)
            echo "usage: $0 mode pinned|auto" >&2
            exit 2
            ;;
    esac
}

# Served model id -> profile, for the gateway. Exit 1 when the id is not ours,
# which is not an error: some clients send a placeholder and expect the engine
# to answer.
cmd_profile_for() {
    local m="${1:-}"
    if [ -n "$m" ] && [ -n "${UNIT[$m]:-}" ]; then
        echo "$m"
        return 0
    fi
    if [ -n "$m" ] && [ -n "${ALIAS[$m]:-}" ]; then
        echo "${ALIAS[$m]}"
        return 0
    fi
    return 1
}

# One line of key=value, read by the gateway before it touches anything.
#
# llama.cpp does not report busy/queued on /health, so the signal is the slot
# being processed: /slots says `is_processing` per slot. A request waiting in
# llama.cpp's queue sits behind a processing slot, so `busy` covers it;
# `queued` stays 0 because that count does not exist.
cmd_state() {
    local p h resp=0 busy=0 queued=0
    p="$(active_profile)"
    if http_ok; then
        resp=1
        h="$(curl -s --max-time 3 "$HEALTH" 2>/dev/null || true)"
        case "$h" in
            *'"busy"'*)
                grep -q '"busy"[[:space:]]*:[[:space:]]*true' <<<"$h" && busy=1
                queued="$(sed -n 's/.*"queued"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$h" | head -n1)"
                queued="${queued:-0}"
                ;;
            *)
                if curl -s --max-time 3 "http://127.0.0.1:${PORT}/slots" 2>/dev/null \
                   | grep -q '"is_processing"[[:space:]]*:[[:space:]]*true'; then
                    busy=1
                fi
                ;;
        esac
    fi
    echo "active=${p:-none} responds=$resp busy=$busy queued=$queued"
}

# `loading <profile>` prints 1 while that profile's engine is starting: the unit
# is up but /health does not answer 200 yet. The gateway uses this to tell a load
# in progress (wait for it) from an engine that is down (refuse at once).
# The age cap is what keeps a wedged container — unit active forever, never
# listening — from looking like a load for good.
LOADING_MAX="${SUPERFAST_LOADING_MAX:-900}"
cmd_loading() {
    local p="${1:-}" st
    [ -n "${UNIT[$p]:-}" ] || { echo 0; return 0; }
    st="$(unit_state "${UNIT[$p]}")"
    case "$st" in
        activating) echo 1; return 0 ;;
        active) ;;
        *) echo 0; return 0 ;;
    esac
    http_ok && { echo 0; return 0; }
    if [ "$(unit_age "${UNIT[$p]}")" -lt "$LOADING_MAX" ]; then
        echo 1
    else
        echo 0
    fi
}

# Wait for /health to answer 200, up to `rounds` tries of 5 s each.
wait_healthy() { # rounds
    local n="${1:-60}"
    for _ in $(seq 1 "$n"); do
        http_ok && return 0
        sleep 5
    done
    return 1
}

# The active override file for a profile's vision drop-in, and the staged
# template setup installed for it.
vision_override_path() { # profile
    echo "$HOME/.config/systemd/user/${UNIT[$1]}.d/override.conf"
}
vision_staged() { # profile
    [ -f "$VISION_DIR/${UNIT[$1]}.conf" ]
}

# Toggle the vision component of the ACTIVE profile. The state is per profile:
# the drop-in lives in that profile's unit, so switching profiles keeps each
# one's own vision setting. Turning it on or off restarts the profile and
# drops its prompt cache, so do it between conversations, not mid-chat.
cmd_vision() {
    local action="${1:-status}"
    local p; p="$(active_profile)"
    case "$action" in
        status)
            if [ -z "$p" ]; then
                echo "vision: supported=no enabled=no profile=none"
                return 0
            fi
            local sup=no en=yes
            is_in "$VISION_CAPABLE" "$p" && sup=yes
            [ -f "$(vision_override_path "$p")" ] || en=no
            echo "vision: supported=$sup enabled=$en profile=$p"
            ;;
        on)
            [ -n "$p" ] || { echo "no profile is active; start one first" >&2; return 3; }
            if ! is_in "$VISION_CAPABLE" "$p"; then
                echo "profile '$p' has no vision support (text-only model)" >&2
                return 2
            fi
            if ! vision_staged "$p"; then
                echo "vision drop-in for '$p' is not staged; run deploy/setup-fedora.sh" >&2
                return 1
            fi
            if [ -f "$(vision_override_path "$p")" ]; then
                echo "vision already on for '$p'"
                return 0
            fi
            echo "enabling vision on '$p' (restarts the profile, drops the prompt cache)"
            mkdir -p "$(dirname "$(vision_override_path "$p")")"
            cp "$VISION_DIR/${UNIT[$p]}.conf" "$(vision_override_path "$p")"
            systemctl --user daemon-reload
            systemctl --user restart "${UNIT[$p]}"
            if wait_healthy 60; then
                echo "vision on for '$p'"
                return 0
            fi
            # The engine did not come back with the tower (e.g. the contiguous
            # block allocator could not fit it at this pool size). Put the
            # text-only unit back so the machine keeps serving.
            echo "vision did not come up on '$p'; rolling back to text-only" >&2
            rm -f "$(vision_override_path "$p")"
            systemctl --user daemon-reload
            systemctl --user restart "${UNIT[$p]}"
            return 1
            ;;
        off)
            [ -n "$p" ] || { echo "no profile is active" >&2; return 3; }
            if [ ! -f "$(vision_override_path "$p")" ]; then
                echo "vision already off for '$p'"
                return 0
            fi
            echo "turning vision off for '$p' (restarts the profile)"
            rm -f "$(vision_override_path "$p")"
            systemctl --user daemon-reload
            systemctl --user restart "${UNIT[$p]}"
            wait_healthy 60 || echo "warning: '$p' not healthy after the restart" >&2
            echo "vision off for '$p'"
            ;;
        *)
            echo "usage: $0 vision status|on|off" >&2
            exit 2
            ;;
    esac
}

cmd_use() {
    local p="$1"
    [ -n "${UNIT[$p]:-}" ] || { echo "unknown profile '$p'" >&2; exit 2; }
    if ! weights_ready "$p"; then
        echo "profile '$p': not ready on this machine yet." >&2
        echo "  Its weights are missing or still downloading; see the log in its directory." >&2
        exit 3
    fi
    for q in "${PROFILES[@]}"; do
        if [ "$q" != "$p" ] && unit_active "${UNIT[$q]}"; then
            echo "stopping ${UNIT[$q]} (${LABEL[$q]})"
            systemctl --user stop "${UNIT[$q]}"
        fi
    done
    # The setup script installs every profile unit disabled, so the enabled
    # unit is what starts at boot. Picking a profile here is what has to decide
    # that: enable it and disable its siblings, or a reboot comes up on the
    # previous model — or, with two enabled, on whichever one wins the race for
    # port 8731.
    for q in "${PROFILES[@]}"; do
        [ "$q" = "$p" ] && continue
        systemctl --user disable "${UNIT[$q]}" >/dev/null 2>&1 || true
    done
    systemctl --user enable "${UNIT[$p]}" >/dev/null 2>&1 || true
    if ! unit_active "${UNIT[$p]}"; then
        # A unit left in "failed" by an earlier attempt refuses to start until the
        # failure is cleared; without this a retry answers "start request repeated
        # too quickly" and looks like a profile that cannot load at all.
        systemctl --user reset-failed "${UNIT[$p]}" >/dev/null 2>&1 || true
        echo "starting ${UNIT[$p]} (${LABEL[$p]})"
        systemctl --user start "${UNIT[$p]}"
    fi
    # Cold loads can take minutes for the big checkpoints.
    for i in $(seq 1 120); do
        if http_ok; then
            m="$(model_name)"
            [ -n "$m" ] && m=" ($m)"
            echo "profile '$p' serving on :${PORT}${m} (after ~$((i * 5))s)"
            # A manual pick is a decision: the gateway must stop second-guessing
            # it. `auto` writes this file itself, so it passes SUPERFAST_AUTO=1
            # to keep the mode it set.
            if [ "${SUPERFAST_AUTO:-0}" != "1" ] && [ "$(mode_value)" != "pinned" ]; then
                mkdir -p "$(dirname "$MODE_FILE")"
                printf 'pinned\n' > "$MODE_FILE"
                echo "mode: pinned (a manual pick; 'mode auto' gives control back to the clients)"
            fi
            image_reconcile
            return 0
        fi
        sleep 5
        # A load that died in the GPU allocation is not a slow load: the engine
        # prints vk::DeviceLostError and the port never opens. Waiting the whole
        # ten minutes hides that from the caller (the gateway, a benchmark), so
        # the loop gives up as soon as the device is lost. Two minutes of journal
        # because the restart loop can push the line just outside one.
        if journalctl --user -u "${UNIT[$p]}" --no-pager --since '2 min ago' 2>/dev/null \
           | grep -q 'DeviceLostError'; then
            echo "profile '$p' lost the Vulkan device while loading (after ~$((i * 5))s)" >&2
            not_ready_hint "${UNIT[$p]}"
            return 1
        fi
        if systemctl --user is-failed "${UNIT[$p]}" >/dev/null 2>&1; then
            echo "profile '$p' is in the failed state (after ~$((i * 5))s)" >&2
            not_ready_hint "${UNIT[$p]}"
            return 1
        fi
    done
    echo "profile '$p' did not become healthy in time" >&2
    not_ready_hint "${UNIT[$p]}"
    return 1
}

# A profile that never answers is usually a cold load — but not always. After
# "model ready" the engine can livelock in its own allocator while it reserves
# its serving slots and spin at 80-90% of a core forever without ever listening;
# from outside that looks exactly like a slow load and never ends. Measured
# 2026-09-13 on the reference host: three hangs, no error line. Saying which of
# the two it is, and what to do, is worth three lines here.
not_ready_hint() { # unit
    local unit="$1" pool f
    if wedged "$unit"; then
        echo "  The container's main process is in state D: podman cannot remove it," >&2
        echo "  it keeps whatever GPU memory it took, and every later start hangs on" >&2
        echo "  the corpse. Nothing clears this but a reboot of the host." >&2
        return
    fi
    if journalctl --user -u "$unit" --no-pager --since '20 min ago' 2>/dev/null \
       | tail -n 500 | grep -q 'model ready' \
       && ! journalctl --user -u "$unit" --no-pager --since '20 min ago' 2>/dev/null \
            | tail -n 500 | grep -qE 'prompt cache ON|listening on'; then
        echo "  The engine reached 'model ready' and then stopped making progress:" >&2
        echo "  it is spinning while it reserves its serving slots, so waiting will" >&2
        echo "  not help and the port will not open." >&2
    elif journalctl --user -u "$unit" --no-pager --since '20 min ago' 2>/dev/null \
            | tail -n 500 | grep -q 'wedged engine'; then
        echo "  The engine loaded and then wedged while serving, answering no PING:" >&2
        echo "  its own watchdog kills it at 180 s and systemd restarts it. Seeing" >&2
        echo "  this repeatedly means the host needs a reboot." >&2
    elif journalctl --user -u "$unit" --no-pager --since '20 min ago' 2>/dev/null \
            | tail -n 500 | grep -q 'DeviceLostError'; then        echo "  The engine lost the Vulkan device while loading: vk::DeviceLostError," >&2
        echo "  and the kernel logs amdgpu_gem_va_update_vm: Couldn't update BO_VA" >&2
        echo "  (-12). Measured 2026-12-10 on ornith122: this happens after a few" >&2
        echo "  profile switches even with -fit off, no concat-transpose patch and a" >&2
        echo "  free GTT, and dropping the page cache does not help. Only the reboot" >&2
        echo "  gives the engine a clean pool back." >&2
    elif journalctl --user -u "$unit" --no-pager --since '20 min ago' 2>/dev/null \
            | tail -n 500 | grep -q 'fitting params to device memory' \
       && ! journalctl --user -u "$unit" --no-pager --since '20 min ago' 2>/dev/null \
            | tail -n 500 | grep -q 'model ready'; then
        echo "  The engine is stuck while fitting the weights into device memory:" >&2
        echo "  measured 2026-12-09 on ornith122 — 39 GB resident, 3.7% CPU, ten" >&2
        echo "  minutes without progress and the port never opened. The GTT left" >&2
        echo "  over by the previous profiles is fragmented, so the allocator spins." >&2
    fi
    f="$HOME/.config/systemd/user/$unit"
    [ -f "$f" ] || f="${f}.service"
    echo "  Remedies, in order: reboot the host so the engine starts with" >&2
    echo "  unfragmented memory, then try again." >&2
}

cmd_stop() {
    for q in "${PROFILES[@]}"; do
        if unit_active "${UNIT[$q]}"; then
            systemctl --user stop "${UNIT[$q]}"
            echo "stopped ${UNIT[$q]}"
        fi
    done
    systemctl --user stop "$IMAGE_UNIT" 2>/dev/null || true
    echo "no model running"
}

# --- optional image generator ------------------------------------------------
#
# One more service beside the profile, on its own port, never a profile: it
# does not take :8731 and it does not participate in the model switch. It is
# enabled by default and can only run when the loaded model leaves it enough
# memory, which is a property of the model, not of the moment: the gate below
# subtracts the profile's resident footprint, the orchestrator and a system
# reserve from physical memory, and compares the result with the generator's
# own peak.
#
# The footprint table is measured, not copied from the engine's own table:
# trusting a vendor number would start a 24 GB render on a machine with 17 GB
# free.
IMAGE_UNIT="${SUPERFAST_IMAGE_UNIT:-superfast-image.service}"
IMAGE_RUNTIME="${SUPERFAST_IMAGE_RUNTIME:-localhost/superfast-image:1}"
IMAGE_STATE="${SUPERFAST_IMAGE_STATE:-$HOME/.config/superfast/image-generator}"
IMAGE_PEAK_GB="${SUPERFAST_IMAGE_PEAK_GB:-24}"      # 1024 px, margin for a batch
IMAGE_2K_GB="${SUPERFAST_IMAGE_2K_GB:-32}"          # 2K comfort
SYSTEM_RESERVE_GB="${SUPERFAST_SYSTEM_RESERVE_GB:-10}"
ORCH_RESERVE_GB="${SUPERFAST_ORCH_RESERVE_GB:-2}"

# Resident footprint per profile, measured on the reference host, because
# the image generator's gate is what reads it. inkling's 27 GB is the shipped
# 262,144 window with its projector on a 2.4 GB idle host (26.8 GiB, measured
# 2026-11-28; 36.8 at 512K, 56.4 at 1M), so the number is a property of the
# shipped window, not of the weights. nemotron's 69 was first read from
# mem_info_gtt_used, a host-wide counter that proved unreliable; re-measured on
# 2026-11-28 with free -m against a 2.4 GB idle host it is 68.5 GiB, so the
# number stands.
declare -A PROFILE_GB=(
    [gemma]=23 [ornith]=25 [ornith122]=75 [inkling]=27 [nemotron]=69 [small]=2
)

image_peak_gb() { [ "${1:-standard}" = "2k" ] && echo "$IMAGE_2K_GB" || echo "$IMAGE_PEAK_GB"; }

# The user's own choice, kept across models. Missing file = the shipped default.
image_desired() { [ -s "$IMAGE_STATE" ] && cat "$IMAGE_STATE" || echo on; }

image_runtime_ok() { podman image exists "$IMAGE_RUNTIME" >/dev/null 2>&1; }

free_gb_for() { # profile
    local p="$1" total orch=0
    total="$(awk '/MemTotal/ {printf "%d", $2/1048576}' /proc/meminfo 2>/dev/null)"
    [ -n "$total" ] || total=124
    if [ "$p" != "small" ] && unit_active "$ORCH_UNIT"; then orch="$ORCH_RESERVE_GB"; fi
    echo $(( total - ${PROFILE_GB[$p]:-0} - orch - SYSTEM_RESERVE_GB ))
}

# One line, parsed by the TUI and the GNOME panel. Exit 0 when the generator
# can start now, 1 when it cannot.
image_check() { # standard|2k
    local p peak free can=no rt=missing
    p="$(active_profile)"
    peak="$(image_peak_gb "${1:-standard}")"
    free="$(free_gb_for "${p:-none}")"
    image_runtime_ok && rt=ok
    if [ -n "$p" ] && [ "$rt" = ok ] && [ "$free" -ge "$peak" ]; then can=yes; fi
    echo "image: supported=$can desired=$(image_desired) peak=$peak free=$free runtime=$rt profile=${p:-none}"
    [ "$can" = yes ]
}

cmd_image() {
    local action="${1:-status}" size="${2:-standard}"
    case "$action" in
        status|check)
            image_check "$size"
            ;;
        on)
            mkdir -p "$(dirname "$IMAGE_STATE")"
            echo on > "$IMAGE_STATE"
            if ! image_check "$size" >/dev/null; then
                image_check "$size"
                echo "image generator not started: the loaded model leaves less than ${IMAGE_PEAK_GB} GB free," >&2
                echo "or the runtime image ${IMAGE_RUNTIME} is not built yet. The choice is remembered." >&2
                return 3
            fi
            systemctl --user start "$IMAGE_UNIT" 2>/dev/null || {
                echo "could not start $IMAGE_UNIT; install it with deploy/setup-fedora.sh" >&2
                return 1; }
            for _ in $(seq 1 36); do
                (exec 3<>/dev/tcp/127.0.0.1/8733) 2>/dev/null && { exec 3>&-; echo "image generator on :8733"; return 0; }
                sleep 5
            done
            echo "image generator started but :8733 is not listening" >&2
            return 1
            ;;
        off)
            mkdir -p "$(dirname "$IMAGE_STATE")"
            echo off > "$IMAGE_STATE"
            systemctl --user stop "$IMAGE_UNIT" 2>/dev/null || true
            echo "image generator off (choice remembered)"
            ;;
        *)
            echo "usage: $0 image status|check|on|off [standard|2k]" >&2
            exit 2
            ;;
    esac
}

# Called after a profile switch: honour the saved choice if the new model
# leaves room, stop the generator if it does not.
image_reconcile() {
    if [ "$(image_desired)" != "on" ]; then
        systemctl --user stop "$IMAGE_UNIT" 2>/dev/null || true
        return 0
    fi
    if image_check >/dev/null 2>&1; then
        systemctl --user start "$IMAGE_UNIT" 2>/dev/null || true
    else
        systemctl --user stop "$IMAGE_UNIT" 2>/dev/null || true
    fi
}

# Hand the host's contiguous memory back when the engine has stalled, without
# rebooting. The work lives in tools/superfast-recover.sh, which the installer
# puts in ~/.local/bin; this is the entry point from the switch.
cmd_recover() {
    local tool="$HOME/.local/bin/superfast-recover"
    if [ ! -x "$tool" ]; then
        echo "superfast-recover is not installed; re-run deploy/setup-fedora.sh" >&2
        return 1
    fi
    exec "$tool"
}

case "${1:-}" in
    status) cmd_status ;;
    recover) cmd_recover ;;
    list)   echo "profiles: ${PROFILES[*]}"; echo "auxiliary: orchestrator (on|off|status)" ;;
    use)
        if [ $# -ge 2 ]; then
            cmd_use "$2"
        else
            echo "usage: $0 use <${PROFILES[*]}>" >&2
            exit 2
        fi
        ;;
    orchestrator|orch) cmd_orchestrator "${2:-status}" ;;
    mode)   cmd_mode "${2:-status}" ;;
    state)  cmd_state ;;
    loading) cmd_loading "${2:-}" ;;
    profile-for) cmd_profile_for "${2:-}" || exit 1 ;;
    api-key|apikey) cmd_apikey "${2:-status}" "${3:-}" ;;
    vision) cmd_vision "${2:-status}" ;;
    image)  cmd_image "${2:-status}" "${3:-standard}" ;;
    stop)   cmd_stop ;;
    *) echo "usage: $0 {status|list|use <${PROFILES[*]}>|mode pinned|auto|state|profile-for <model>|orchestrator on|off|status|api-key status|on|off|show|set|clear|vision status|on|off|image status|on|off|check|recover|stop}" >&2; exit 2 ;;
esac
