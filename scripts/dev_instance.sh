#!/usr/bin/env bash

set -euo pipefail
cd "$(dirname "$0")/.."
SELF="${PWD}/scripts/dev_instance.sh"
ORIGINAL_ARGUMENTS=("$@")

usage() {
    cat <<'USAGE'
A long-lived demo instance behind a Cloudflare quick tunnel, on a host with no .NET SDK
(TECHNICAL_SPECIFICATION §14.3a, ADR-0004, ADR-0005). Everything runs in containers; this
script exits and leaves them running.

  scripts/dev_instance.sh              bring it up, prove it answers, print the URL, EXIT
  scripts/dev_instance.sh up           the same thing, said out loud
  scripts/dev_instance.sh url          print the current public URL and nothing else
  scripts/dev_instance.sh status       what is running and whether it answers; exits 1 if it does not
  scripts/dev_instance.sh logs [what]  one container's log: web (default), postgres, or tunnel
  scripts/dev_instance.sh diagnose     why it is not serving: both logs, and how to read them
  scripts/dev_instance.sh down         stop the tunnel and the stack, KEEPING the named volumes
  scripts/dev_instance.sh reset        down, and then DESTROY the named volumes
  scripts/dev_instance.sh schedule     run 'up' after every boot and nightly (systemd user timer)
  scripts/dev_instance.sh unschedule   remove that timer; whatever is running keeps running
  scripts/dev_instance.sh --help       this text

Flags:  --no-build  --no-cache  --no-pull  --new-url  --follow/-f  --tail N  --yes

'up' first asks the registries for newer builds of the images it runs under the same tags: the
two .NET base images the Containerfile names, postgres, and cloudflared. An unchanged image costs
a manifest request and no download. A container whose image changed is replaced, and only that
one. --no-pull skips the question; an unreachable registry is a warning, not a failure. A web
container that is running and does not answer on this host is replaced with postgres.

Under Podman every container this script starts is started in a systemd scope of its own, so
the end of a timer run, or of an SSH session, cannot take its helper processes with it.

A quick tunnel's hostname rotates whenever the tunnel container is replaced: on --new-url, when
it is not running (after a reboot, always), when cloudflared has a newer image, and when
Cloudflare reports the tunnel gone or cloudflared reports no connection to Cloudflare. Passkeys
registered on one URL do not carry to the next. Never bootstrap a real instance through one
(§3.6, §14.3).
USAGE
}

log()  { printf '[dev-instance] %s\n' "$*" >&2; }
warn() { printf '[dev-instance] warning: %s\n' "$*" >&2; }
die()  { printf '[dev-instance] error: %s\n' "$*" >&2; exit 1; }

COMMAND="up"
COMMAND_GIVEN=0
NO_BUILD=0
NO_CACHE=0
NO_PULL=0
NEW_URL=0
FOLLOW=0
ASSUME_YES=0
LOG_TARGET=""
TAIL_LINES=""

while (( $# > 0 )); do
    case "$1" in
        up | url | status | logs | diagnose | down | reset | schedule | unschedule)
            if (( COMMAND_GIVEN )); then
                die "'$COMMAND' and '$1' are both commands; give one (try --help)."
            fi
            COMMAND="$1"
            COMMAND_GIVEN=1
            ;;
        web | postgres | database | tunnel)
            if [[ -n "$LOG_TARGET" ]]; then
                die "'$LOG_TARGET' and '$1' are both log targets; give one (try --help)."
            fi
            if [[ "$1" == "database" ]]; then
                LOG_TARGET="postgres"
            else
                LOG_TARGET="$1"
            fi
            ;;
        --no-build)      NO_BUILD=1 ;;
        --no-cache)      NO_CACHE=1 ;;
        --no-pull)       NO_PULL=1 ;;
        --new-url)       NEW_URL=1 ;;
        --follow | -f)   FOLLOW=1 ;;
        --yes | -y)      ASSUME_YES=1 ;;
        --tail)
            if (( $# < 2 )); then
                die "--tail needs a number of lines."
            fi
            TAIL_LINES="$2"
            shift
            ;;
        --tail=*)
            TAIL_LINES="${1#--tail=}"
            ;;
        --help | -h)
            usage
            exit 0
            ;;
        *)
            die "unknown argument '$1' (try --help)."
            ;;
    esac
    shift
done

if [[ -n "$TAIL_LINES" && ! "$TAIL_LINES" =~ ^[0-9]+$ ]]; then
    die "--tail takes a number of lines (got '${TAIL_LINES}')."
fi

if [[ -n "$LOG_TARGET" && "$COMMAND" != "logs" ]]; then
    die "'${LOG_TARGET}' only means something to 'logs' (try: $0 logs ${LOG_TARGET})."
fi

TUNNEL_TARGET="${TUNNEL_TARGET:-http://127.0.0.1:8080}"
URL_WAIT="${TUNNEL_URL_WAIT:-120}"
COMPOSE_WAIT="${DEV_INSTANCE_COMPOSE_WAIT:-240}"
BUILD_WAIT="${DEV_INSTANCE_BUILD_WAIT:-5400}"
DATABASE_WAIT="${DEV_INSTANCE_DATABASE_WAIT:-180}"
READY_WAIT="${DEV_INSTANCE_READY_WAIT:-300}"
SETTLE_SECONDS="${DEV_INSTANCE_SETTLE_SECONDS:-20}"
LOG_TAIL="${DEV_INSTANCE_LOG_TAIL:-40}"
START_ATTEMPTS="${DEV_INSTANCE_START_ATTEMPTS:-3}"
CRASH_LOOP_RESTARTS="${DEV_INSTANCE_CRASH_LOOP_RESTARTS:-3}"
STUCK_WAIT="${DEV_INSTANCE_STUCK_WAIT:-60}"
TUNNEL_CONTAINER="${DEV_INSTANCE_TUNNEL_CONTAINER:-myrestaurant_quicktunnel}"
TUNNEL_METRICS="${DEV_INSTANCE_TUNNEL_METRICS:-127.0.0.1:20291}"
CLOUDFLARED_IMAGE="${CLOUDFLARED_IMAGE:-docker.io/cloudflare/cloudflared:latest}"
STATE_DIRECTORY="${DEV_INSTANCE_STATE_DIRECTORY:-${XDG_STATE_HOME:-${HOME}/.local/state}/myrestaurant}"
STATE_FILE="${STATE_DIRECTORY}/dev-instance.env"
LOCK_FILE="${STATE_DIRECTORY}/dev-instance.lock"
LOCK_WAIT="${DEV_INSTANCE_LOCK_WAIT:-7200}"
SCHEDULE_UNIT="myrestaurant-dev-instance"
SCHEDULE_DIRECTORY="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
SCHEDULE_BOOT_DELAY="${DEV_INSTANCE_SCHEDULE_BOOT_DELAY:-4min}"
SCHEDULE_CALENDAR="${DEV_INSTANCE_SCHEDULE_CALENDAR:-*-*-* 05:15:00}"

PUBLIC_URL=""

case "$COMMAND" in
    up | down | reset)
        if [[ -z "${DEV_INSTANCE_LOCKED:-}" ]] && command -v flock >/dev/null 2>&1; then
            mkdir -p "$STATE_DIRECTORY"
            export DEV_INSTANCE_LOCKED=1
            if ! flock --nonblock "$LOCK_FILE" true; then
                log "another run of up, down or reset holds ${LOCK_FILE}; waiting up to ${LOCK_WAIT}s for it."
            fi
            lock_result=0
            flock --close --timeout "$LOCK_WAIT" --conflict-exit-code 75 "$LOCK_FILE" \
                bash "$SELF" "${ORIGINAL_ARGUMENTS[@]}" || lock_result=$?
            if (( lock_result == 75 )); then
                die "${LOCK_FILE} was still held after ${LOCK_WAIT}s. Nothing was done."
            fi
            exit "$lock_result"
        fi
        ;;
esac

if [[ -n "${CONTAINER_ENGINE:-}" ]]; then
    command -v "$CONTAINER_ENGINE" >/dev/null 2>&1 \
        || die "CONTAINER_ENGINE is '${CONTAINER_ENGINE}' and that is not on PATH."
    ENGINE="$CONTAINER_ENGINE"
elif command -v podman >/dev/null 2>&1; then
    ENGINE="podman"
elif command -v docker >/dev/null 2>&1; then
    ENGINE="docker"
else
    die "need podman (preferred) or docker on PATH."
fi

if [[ "$ENGINE" == "podman" ]]; then
    if command -v podman-compose >/dev/null 2>&1; then
        COMPOSE=(podman-compose)
    elif podman compose version >/dev/null 2>&1; then
        COMPOSE=(podman compose)
    else
        die "podman is on PATH but no compose is: install podman-compose (Debian: 'sudo apt install podman-compose')."
    fi
elif docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
else
    die "docker is on PATH but 'docker compose' is not available."
fi

PROJECT_NAME="${COMPOSE_PROJECT_NAME:-}"
if [[ -z "$PROJECT_NAME" ]]; then
    PROJECT_NAME="$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | tr --complement --delete 'a-z0-9_-')"
fi

HAVE_TIMEOUT=0
if command -v timeout >/dev/null 2>&1; then
    HAVE_TIMEOUT=1
fi

SCOPE=()
if [[ "$ENGINE" == "podman" ]] && command -v systemd-run >/dev/null 2>&1 \
    && systemctl --user show-environment >/dev/null 2>&1; then
    SCOPE=(systemd-run --user --scope --quiet --collect --)
fi

detached() {
    "${SCOPE[@]}" "$@"
}

compose_guarded() {
    local seconds="$1"
    shift

    local prefix=()
    if [[ "${1:-}" == "--detached" ]]; then
        prefix=("${SCOPE[@]}")
        shift
    fi

    local status=0
    if (( HAVE_TIMEOUT )); then
        timeout --kill-after=15s "${seconds}s" "${prefix[@]}" "${COMPOSE[@]}" "$@" || status=$?
        if (( status == 124 || status == 137 )); then
            return 124
        fi
    else
        "${prefix[@]}" "${COMPOSE[@]}" "$@" || status=$?
    fi

    return "$status"
}

report_deadline() {
    local seconds="$1"
    shift
    warn "'${COMPOSE[*]} $*' did not return within ${seconds}s and was stopped."
    warn "  That is F-53's shape: podman-compose 1.3.0 starts every container and THEN waits on"
    warn "  each depends_on condition in an unbounded loop, printing nothing while it waits. The"
    warn "  containers are normally already running by then, so this is not fatal by itself."
}

compose_container() {
    local service="$1" found=""

    if [[ -n "$PROJECT_NAME" ]]; then
        found="$("$ENGINE" ps --all \
            --filter "label=com.docker.compose.project=${PROJECT_NAME}" \
            --filter "label=com.docker.compose.service=${service}" \
            --format '{{.Names}}' 2>/dev/null | head -n 1 || true)"
    fi

    if [[ -z "$found" ]]; then
        found="$("$ENGINE" ps --all \
            --filter "label=com.docker.compose.service=${service}" \
            --format '{{.Names}}' 2>/dev/null | head -n 1 || true)"
    fi

    printf '%s\n' "$found"
}

container_state() {
    "$ENGINE" inspect --format '{{.State.Status}}' "$1" 2>/dev/null || true
}

container_exit_code() {
    "$ENGINE" inspect --format '{{.State.ExitCode}}' "$1" 2>/dev/null || true
}

container_restarts() {
    local value
    value="$("$ENGINE" inspect --format '{{.RestartCount}}' "$1" 2>/dev/null || true)"
    if [[ ! "$value" =~ ^[0-9]+$ ]]; then
        value=0
    fi
    printf '%s\n' "$value"
}

container_health() {
    "$ENGINE" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null || true
}

describe_service() {
    local service="$1" name state health code restarts detail

    name="$(compose_container "$service")"
    if [[ -z "$name" ]]; then
        printf '  %-10s not created\n' "${service}:"
        return 0
    fi

    state="$(container_state "$name")"
    restarts="$(container_restarts "$name")"

    if [[ "$state" == "running" ]]; then
        health="$(container_health "$name")"
        detail="running"
        if [[ -n "$health" ]]; then
            detail="running, health: ${health}"
        fi
    else
        code="$(container_exit_code "$name")"
        detail="${state:-unknown}"
        if [[ -n "$code" ]]; then
            detail="${detail}, exit code ${code}"
        fi
    fi

    if (( restarts > 0 )); then
        detail="${detail}, restarted ${restarts}x"
    fi

    printf '  %-10s %s (%s)\n' "${service}:" "$name" "$detail"
}

start_if_stopped() {
    local service="$1" name state
    name="$(compose_container "$service")"
    [[ -n "$name" ]] || return 1

    state="$(container_state "$name")"
    if [[ "$state" == "running" ]]; then
        return 0
    fi

    log "starting ${name} (it is ${state:-absent})…"
    detached "$ENGINE" start "$name" >/dev/null 2>&1 || return 1
    [[ "$(container_state "$name")" == "running" ]]
}

tunnel_is_running() { [[ "$(container_state "$TUNNEL_CONTAINER")" == "running" ]]; }
tunnel_exists()     { [[ -n "$(container_state "$TUNNEL_CONTAINER")" ]]; }

tunnel_url() {
    "$ENGINE" logs "$TUNNEL_CONTAINER" 2>&1 \
        | grep --only-matching --extended-regexp 'https://[A-Za-z0-9][A-Za-z0-9.-]*\.trycloudflare\.com' \
        | head -n 1 || true
}

print_container_log() {
    local service="$1" lines="$2" name output

    if [[ "$service" == "tunnel" ]]; then
        name="$TUNNEL_CONTAINER"
        if ! tunnel_exists; then
            name=""
        fi
    else
        name="$(compose_container "$service")"
    fi

    printf '\n' >&2
    if [[ -z "$name" ]]; then
        printf '  ── %s: no container exists, so there is no log ──\n' "$service" >&2
        return 0
    fi

    printf '  ── %s (%s), last %s line(s) ──\n' "$service" "$name" "$lines" >&2
    output="$("$ENGINE" logs --tail "$lines" "$name" 2>&1 || true)"
    if [[ -z "$output" ]]; then
        printf '  (empty — the container was created and never wrote anything, which usually means\n' >&2
        printf '   it never ran. Its exit code above is the thing to read.)\n' >&2
        return 0
    fi

    printf '%s\n' "$output" | sed 's/^/  | /' >&2
}

print_reading_key() {
    cat >&2 <<'KEY'

  HOW TO READ THOSE TWO LOGS

  web says 'Configuration error: <VARIABLE> …'
      The application refused its own environment and exited 1 before opening a socket. That line
      names the variable and the value it got. Nothing retries this — fix the value (in .env, or in
      the environment you ran this from) and run 'up' again.

  web says 'Database not ready (attempt n/30)' and then stops
      postgres never accepted a connection within sixty seconds, which is where ADR-0012's bounded
      boot retry gives up. The cause is in the POSTGRES log above, not in this one.

  web names a variable whose value is '${NAME:-something}' — braces and all
      The compose engine did not apply that default, so the placeholder text itself was handed to
      the container (F-57). This is not a bad value you chose; it is substitution that did not
      happen. 'cp .env.example .env', then 'up' again, and read
      scripts/check_compose_substitution.sh for the whole account.

  postgres says 'invalid character in extension owner' and then 'initdb: removing contents of
  data directory'
      The same thing, one container over: POSTGRES_USER arrived as placeholder text, so initdb's
      bootstrap statement failed on the punctuation in it. initdb then wipes the directory and the
      engine restarts the container, forever. Nothing is wrong with your volume — fix the
      substitution and the next 'up' initialises cleanly.

  postgres says 'database files are incompatible', 'directory … exists but is not empty',
  'could not locate a valid checkpoint record', or PANIC
      The named volume holds a data directory this image cannot start — an interrupted first initdb,
      a hard reboot mid-write, or a directory from another major version. Restarting cannot fix it,
      and neither 'down' nor 'podman system prune -a' removes it: both keep volumes on purpose.
      'scripts/dev_instance.sh reset' destroys them. That takes the database AND the Data Protection
      key ring with it — every account, passkey and enrolled TOTP secret on this instance. Back up
      first (OPERATIONS §6) if the data mattered.

  either log says 'address already in use' or 'rootlessport'
      Something else on this host already holds 127.0.0.1:8080 or 127.0.0.1:5432 — very often a
      container from an earlier run of this stack under a different project name, or a system
      PostgreSQL. 'podman ps --all' and 'ss -ltnp' name it.

  postgres is healthy, web is running, and /healthz/ready still does not answer
      Then the application is up and the probe is not reaching it. Check that the published port is
      the one being dialled: this script dials TUNNEL_TARGET, and compose publishes 127.0.0.1:8080.

KEY
}

print_diagnosis() {
    local lines="${1:-$LOG_TAIL}"

    printf '\n' >&2
    printf '%s\n' '──────────────────────────── WHY IT IS NOT SERVING ────────────────────────────' >&2
    printf '\n' >&2
    printf '  engine:   %s\n' "$ENGINE" >&2
    printf '  compose:  %s\n' "${COMPOSE[*]}" >&2
    printf '  project:  %s\n' "${PROJECT_NAME:-<unknown>}" >&2
    printf '  probing:  %s\n' "${TUNNEL_TARGET%/}/healthz/ready" >&2
    printf '\n' >&2
    printf '  containers (read from the engine, not from compose):\n' >&2
    describe_service postgres >&2
    describe_service web >&2
    if tunnel_exists; then
        printf '  %-10s %s (%s)\n' "tunnel:" "$TUNNEL_CONTAINER" "$(container_state "$TUNNEL_CONTAINER")" >&2
    else
        printf '  %-10s not created\n' "tunnel:" >&2
    fi

    print_container_log postgres "$lines"
    print_container_log web "$lines"
    print_reading_key
    printf '%s\n' '──────────────────────────────────────────────────────────────────────────────' >&2
}

PROBE=""
if command -v curl >/dev/null 2>&1; then
    PROBE="curl"
elif command -v wget >/dev/null 2>&1; then
    PROBE="wget"
fi

http_ok() {
    local url="$1" web
    case "$PROBE" in
        curl) curl --fail --silent --show-error --output /dev/null --max-time 10 "$url" >/dev/null 2>&1 && return 0 ;;
        wget) wget --quiet --timeout=10 --tries=1 --output-document=/dev/null "$url" >/dev/null 2>&1 && return 0 ;;
    esac

    [[ -n "$PROBE" ]] && return 1

    web="$(compose_container web)"
    [[ -n "$web" ]] || return 2
    [[ "$(container_state "$web")" == "running" ]] || return 2
    "$ENGINE" exec "$web" curl --fail --silent --output /dev/null --max-time 10 "$url" >/dev/null 2>&1
}

http_status() {
    local url="$1" web code=""
    case "$PROBE" in
        curl)
            code="$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)"
            ;;
        wget)
            code="$({ wget --server-response --output-document=/dev/null --timeout=10 --tries=1 "$url" 2>&1 || true; } \
                | awk '$1 ~ /^HTTP\// { code = $2 } END { print code }')"
            ;;
        *)
            web="$(compose_container web)"
            if [[ -n "$web" && "$(container_state "$web")" == "running" ]]; then
                code="$("$ENGINE" exec "$web" curl --silent --output /dev/null --write-out '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)"
            fi
            ;;
    esac
    [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
    printf '%s\n' "$code"
}

web_is_stuck() {
    local name deadline
    name="$(compose_container web)"
    [[ -n "$name" && "$(container_state "$name")" == "running" ]] || return 1
    deadline=$(( $(date +%s) + STUCK_WAIT ))
    while (( $(date +%s) < deadline )); do
        http_ok "${TUNNEL_TARGET%/}/healthz/ready" && return 1
        sleep 3
    done
    return 0
}

database_accepts_connections() {
    "$ENGINE" exec "$1" pg_isready --quiet >/dev/null 2>&1
}

wait_for_database() {
    local seconds="$1" name deadline baseline churn state starts=0
    name="$(compose_container postgres)"
    [[ -n "$name" ]] || return 2

    baseline="$(container_restarts "$name")"
    deadline=$(( $(date +%s) + seconds ))

    while (( $(date +%s) < deadline )); do
        state="$(container_state "$name")"

        if [[ "$state" != "running" ]]; then
            if (( starts >= START_ATTEMPTS )); then
                warn "postgres has stopped ${starts} time(s) after being started again; it is not"
                warn "  going to run, so this is not waiting out the rest of the ${seconds}s deadline."
                return 3
            fi
            starts=$(( starts + 1 ))
            log "postgres is ${state:-absent} (exit code $(container_exit_code "$name")); starting it again (${starts}/${START_ATTEMPTS})."
            detached "$ENGINE" start "$name" >/dev/null 2>&1 || true
            sleep 5
            continue
        fi

        if database_accepts_connections "$name"; then
            return 0
        fi

        churn=$(( $(container_restarts "$name") - baseline ))
        if (( churn >= CRASH_LOOP_RESTARTS )); then
            warn "postgres has restarted ${churn} times since this bring-up began: it is crash-looping."
            warn "  Waiting out the remaining deadline cannot help — a container that keeps exiting is"
            warn "  not going to start accepting connections later. Its log is below."
            return 3
        fi

        sleep 3
    done

    return 1
}

wait_for_application() {
    local url="$1" seconds="$2" name deadline starts=0 state outcome
    name="$(compose_container web)"
    [[ -n "$name" ]] || return 2

    deadline=$(( $(date +%s) + seconds ))

    while (( $(date +%s) < deadline )); do
        state="$(container_state "$name")"
        if [[ "$state" != "running" ]]; then
            if (( starts >= START_ATTEMPTS )); then
                warn "web has exited ${starts} time(s) after being started again; it will not come up"
                warn "  on its own, so this is not waiting out the rest of the ${seconds}s deadline."
                return 3
            fi
            starts=$(( starts + 1 ))
            log "web is ${state:-absent} (exit code $(container_exit_code "$name")); starting it again (${starts}/${START_ATTEMPTS})."
            detached "$ENGINE" start "$name" >/dev/null 2>&1 || true
            sleep 5
            continue
        fi

        outcome=0
        http_ok "$url" || outcome=$?
        case "$outcome" in
            0) return 0 ;;
            2) return 2 ;;
        esac

        sleep 3
    done

    return 1
}

read_recorded_url() {
    [[ -f "$STATE_FILE" ]] || return 1
    local line
    while IFS= read -r line; do
        if [[ "$line" == "PUBLIC_URL="* ]]; then
            printf '%s\n' "${line#PUBLIC_URL=}"
            return 0
        fi
    done < "$STATE_FILE"
    return 1
}

project_volumes() {
    [[ -n "$PROJECT_NAME" ]] || return 0
    "$ENGINE" volume ls --format '{{.Name}}' 2>/dev/null \
        | grep "^${PROJECT_NAME}_" || true
}

image_id() {
    local value
    value="$("$ENGINE" image inspect --format '{{.Id}}' "$1" 2>/dev/null || true)"
    printf '%s\n' "${value#sha256:}"
}

container_image_id() {
    local value
    value="$("$ENGINE" inspect --format '{{.Image}}' "$1" 2>/dev/null || true)"
    printf '%s\n' "${value#sha256:}"
}

container_image_reference() {
    "$ENGINE" inspect --format '{{.Config.Image}}' "$1" 2>/dev/null || true
}

base_images() {
    awk 'toupper($1) == "FROM" {
            image = ""
            for (i = 2; i <= NF; i++) if ($i !~ /^--/) { image = $i; break }
            if (image != "" && !(image in stages)) print image
            if (NF >= 4 && toupper($(NF - 1)) == "AS") stages[$NF] = 1
        }' Containerfile
}

pull_images() {
    local image
    log "asking the registries for newer builds of the images this instance runs…"
    log "  an unchanged image costs a manifest request and no download; the build cache stays."
    while IFS= read -r image; do
        [[ -n "$image" ]] || continue
        if "$ENGINE" pull --quiet "$image" >/dev/null; then
            log "  checked ${image}"
        else
            warn "could not check ${image}; the copy already on this host stays in use."
        fi
    done < <(base_images; printf '%s\n' "$CLOUDFLARED_IMAGE")

    local pull_result=0
    compose_guarded "$COMPOSE_WAIT" pull postgres >/dev/null || pull_result=$?
    if (( pull_result == 0 )); then
        log "  checked the postgres image"
    else
        warn "could not check the postgres image; the copy already on this host stays in use."
    fi
}

image_is_newer() {
    local running="$1" current="$2"
    [[ -n "$running" && -n "$current" && "$running" != "$current" ]]
}

outdated_services() {
    local service name reference
    for service in postgres web; do
        name="$(compose_container "$service")"
        [[ -n "$name" ]] || continue
        reference="$(container_image_reference "$name")"
        if [[ -z "$reference" ]]; then
            warn "could not read which image ${name} was created from; it is left as it is."
            continue
        fi
        if image_is_newer "$(container_image_id "$name")" "$(image_id "$reference")"; then
            printf '%s\n' "$service"
        fi
    done
}

replace_services() {
    local reason="$1" service name
    shift
    for service in "$@"; do
        name="$(compose_container "$service")"
        [[ -n "$name" ]] || continue
        log "replacing ${name}: ${reason}. Named volumes are kept."
        "$ENGINE" stop -t 30 "$name" >/dev/null 2>&1 || true
        "$ENGINE" rm --force "$name" >/dev/null 2>&1 || true
        if [[ -n "$(container_state "$name")" ]]; then
            warn "${name} could not be removed; '${ENGINE} rm --force ${name}' will say why."
        fi
    done
}

container_origin() {
    "$ENGINE" inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null \
        | sed -n 's/^RESTAURANT_PUBLIC_ORIGIN=//p' | head -n 1 || true
}

origin_is_stale() {
    local name origin
    name="$(compose_container web)"
    [[ -n "$name" ]] || return 1
    origin="$(container_origin "$name")"
    [[ -n "$origin" && "$origin" != "$PUBLIC_URL" ]]
}

tunnel_is_outdated() {
    image_is_newer "$(container_image_id "$TUNNEL_CONTAINER")" "$(image_id "$CLOUDFLARED_IMAGE")"
}

tunnel_connected() {
    [[ "$(http_status "http://${TUNNEL_METRICS}/ready")" != "503" ]]
}

public_status() {
    local url="$1" code attempt
    for attempt in 1 2 3; do
        code="$(http_status "${url%/}/healthz/ready")"
        [[ "$code" == "530" ]] || break
        if (( attempt < 3 )); then
            sleep 5
        fi
    done
    printf '%s\n' "$code"
}

tunnel_gone_reason() {
    local url code
    url="$(tunnel_url)"
    if [[ -z "$url" ]]; then
        printf '%s\n' "it never announced a URL"
        return 0
    fi
    if ! tunnel_connected; then
        printf '%s\n' "cloudflared reports no connection to Cloudflare"
        return 0
    fi
    code="$(public_status "$url")"
    if [[ "$code" == "530" ]]; then
        printf '%s\n' "Cloudflare answers 530 for ${url}, its page for a tunnel it no longer has"
        return 0
    fi
    if [[ "$code" == "000" ]]; then
        warn "could not reach ${url} from this host; the tunnel is kept."
    fi
    return 1
}

scheduled() {
    [[ -f "${SCHEDULE_DIRECTORY}/${SCHEDULE_UNIT}.timer" ]]
}

warn_if_scheduled() {
    if scheduled; then
        warn "the timer from '$SELF schedule' runs 'up' again after the next boot and at ${SCHEDULE_CALENDAR}."
        warn "  '$SELF unschedule' stops that."
    fi
    return 0
}

service_unit() {
    cat <<UNIT
[Unit]
Description=MyRestaurant dev instance: newer images, a rebuild, and the site kept up

[Service]
Type=oneshot
WorkingDirectory=${PWD}
Environment=CONTAINER_ENGINE=${ENGINE}
ExecStart=/usr/bin/env bash "${SELF}" up
TimeoutStartSec=2h
KillMode=process
UNIT
}

warn_if_unit_stale() {
    scheduled || return 0
    if [[ "$(cat "${SCHEDULE_DIRECTORY}/${SCHEDULE_UNIT}.service" 2>/dev/null || true)" != "$(service_unit)" ]]; then
        warn "the installed ${SCHEDULE_UNIT}.service is not the one this script writes; '$SELF schedule' replaces it."
    fi
    return 0
}

write_schedule() {
    mkdir -p "$SCHEDULE_DIRECTORY"
    service_unit > "${SCHEDULE_DIRECTORY}/${SCHEDULE_UNIT}.service"
    cat > "${SCHEDULE_DIRECTORY}/${SCHEDULE_UNIT}.timer" <<UNIT
[Unit]
Description=Run ${SCHEDULE_UNIT}.service after boot and every night

[Timer]
OnBootSec=${SCHEDULE_BOOT_DELAY}
OnCalendar=${SCHEDULE_CALENDAR}
Persistent=true

[Install]
WantedBy=timers.target
UNIT
}

case "$COMMAND" in
    url)
        if tunnel_is_running; then
            PUBLIC_URL="$(tunnel_url)"
        fi
        [[ -n "$PUBLIC_URL" ]] || PUBLIC_URL="$(read_recorded_url || true)"
        [[ -n "$PUBLIC_URL" ]] || die "no quick tunnel is open (nothing recorded in ${STATE_FILE})."
        printf '%s\n' "$PUBLIC_URL"
        exit 0
        ;;

    status)
        echo "engine:   ${ENGINE}"
        echo "compose:  ${COMPOSE[*]}"
        echo "project:  ${PROJECT_NAME:-<unknown>}"
        echo "state:    ${STATE_FILE}"
        if tunnel_exists; then
            echo "tunnel:   ${TUNNEL_CONTAINER} ($(container_state "$TUNNEL_CONTAINER"))"
        else
            echo "tunnel:   not created"
        fi
        if tunnel_is_running; then
            echo "url:      $(tunnel_url)"
        else
            recorded="$(read_recorded_url || true)"
            if [[ -n "$recorded" ]]; then
                echo "url:      ${recorded} (last recorded; the tunnel is not running, so that URL is dead)"
            fi
        fi

        echo
        echo "containers (engine):"
        describe_service postgres
        describe_service web

        for status_service in postgres web; do
            status_container="$(compose_container "$status_service")"
            [[ -n "$status_container" ]] || continue
            if [[ "$(container_state "$status_container")" != "running" ]]; then
                echo
                echo "'${status_service}' is not running. Read why:"
                echo "  $0 logs ${status_service}      its own log"
                echo "  $0 diagnose                    both logs, with a key for reading them"
                break
            fi
        done

        echo
        echo "serving:"
        serving=1
        local_result=0
        http_ok "${TUNNEL_TARGET%/}/healthz/ready" || local_result=$?
        case "$local_result" in
            0) echo "  local:    ${TUNNEL_TARGET%/}/healthz/ready answers" ;;
            2) echo "  local:    not probed (no curl or wget here, and no running web container to borrow one from)" ;;
            *)
                serving=0
                echo "  local:    ${TUNNEL_TARGET%/}/healthz/ready does NOT answer"
                ;;
        esac
        if ! tunnel_is_running; then
            serving=0
            echo "  public:   no tunnel is running"
        else
            status_url="$(tunnel_url)"
            if [[ -z "$status_url" ]]; then
                serving=0
                echo "  public:   the tunnel never announced a URL"
            elif ! tunnel_connected; then
                serving=0
                echo "  public:   ${status_url} — cloudflared reports no connection to Cloudflare"
            else
                status_code="$(public_status "$status_url")"
                case "$status_code" in
                    2??) echo "  public:   ${status_url} answers" ;;
                    000) echo "  public:   ${status_url} could not be reached from this host" ;;
                    530)
                        serving=0
                        echo "  public:   ${status_url} — Cloudflare answers 530: the tunnel is gone"
                        ;;
                    *)
                        serving=0
                        echo "  public:   ${status_url} — HTTP ${status_code}"
                        ;;
                esac
            fi
        fi

        echo
        status_result=0
        compose_guarded "$COMPOSE_WAIT" ps || status_result=$?
        if (( status_result == 124 )); then
            report_deadline "$COMPOSE_WAIT" ps
        fi

        if scheduled && command -v systemctl >/dev/null 2>&1; then
            echo
            echo "schedule (systemd user timer ${SCHEDULE_UNIT}.timer):"
            systemctl --user list-timers --all "${SCHEDULE_UNIT}.timer" --no-pager || true
            if systemctl --user is-failed --quiet "${SCHEDULE_UNIT}.service" 2>/dev/null; then
                warn "the last timer run failed: journalctl --user -u ${SCHEDULE_UNIT}.service -n 80"
            fi
        fi
        warn_if_unit_stale

        if (( ! serving )); then
            warn "not serving. '$0 up --no-build --no-pull' repairs what it can; '$0 diagnose' says why."
            exit 1
        fi
        exit 0
        ;;

    logs)
        log_target="${LOG_TARGET:-web}"
        case "$log_target" in
            tunnel)
                tunnel_exists || die "no tunnel container named '${TUNNEL_CONTAINER}'."
                log_container="$TUNNEL_CONTAINER"
                ;;
            *)
                log_container="$(compose_container "$log_target")"
                [[ -n "$log_container" ]] \
                    || die "no '${log_target}' container exists (try: $0 status)."
                ;;
        esac

        log "showing the ${log_target} container's log (${log_container})."
        logs_command=("$ENGINE" logs)
        if (( FOLLOW )); then
            logs_command+=(--follow)
        fi
        if [[ -n "$TAIL_LINES" ]]; then
            logs_command+=(--tail "$TAIL_LINES")
        fi
        logs_command+=("$log_container")
        exec "${logs_command[@]}"
        ;;

    diagnose)
        print_diagnosis "${TAIL_LINES:-$LOG_TAIL}"
        exit 0
        ;;

    down)
        if tunnel_exists; then
            log "closing the quick tunnel (${TUNNEL_CONTAINER}) — its URL dies here."
            "$ENGINE" rm --force "$TUNNEL_CONTAINER" >/dev/null 2>&1 || true
        fi

        log "stopping the stack…"
        down_result=0
        compose_guarded "$COMPOSE_WAIT" down || down_result=$?
        if (( down_result == 124 )); then
            report_deadline "$COMPOSE_WAIT" down
            warn "  removing the containers directly instead; the named volumes are untouched."
            for service in web postgres; do
                container="$(compose_container "$service")"
                [[ -n "$container" ]] || continue
                "$ENGINE" rm --force "$container" >/dev/null 2>&1 || true
            done
        fi

        rm -f "$STATE_FILE" 2>/dev/null || true
        log "down. Named volumes are untouched: the database and the Data Protection key ring survive."
        log "  'reset' is what removes them, and it is the only thing that will."
        warn_if_scheduled
        exit 0
        ;;

    reset)
        volumes="$(project_volumes)"

        cat >&2 <<'RESETWARNING'

  RESET DESTROYS DATA. It removes this project's named volumes, which is:

    • the PostgreSQL data directory — every person, table, sitting, order and event;
    • the Data Protection key ring — so every enrolled TOTP secret becomes undecryptable and
      every passkey, session cookie and join grant issued by this instance stops verifying.

  This is the right answer to a postgres data directory that cannot start, and the wrong answer
  to almost anything else. 'down' keeps both. Take a backup first if the data mattered:
  OPERATIONS §6, scripts/backup.sh.

RESETWARNING

        if [[ -n "$volumes" ]]; then
            printf '  Volumes that will be removed:\n' >&2
            printf '%s\n' "$volumes" | sed 's/^/    /' >&2
        else
            printf '  No volumes with the prefix %s_ exist; there may be nothing to remove.\n' "$PROJECT_NAME" >&2
        fi
        printf '\n' >&2

        if (( ! ASSUME_YES )); then
            [[ -t 0 ]] || die "reset needs --yes when stdin is not a terminal. Nothing was removed."
            answer=""
            read -r -p "  Type 'destroy' to confirm: " answer || true
            [[ "$answer" == "destroy" ]] || die "not confirmed. Nothing was removed."
        fi

        if tunnel_exists; then
            log "closing the quick tunnel (${TUNNEL_CONTAINER})."
            "$ENGINE" rm --force "$TUNNEL_CONTAINER" >/dev/null 2>&1 || true
        fi

        log "stopping the stack and removing its volumes…"
        reset_result=0
        compose_guarded "$COMPOSE_WAIT" down --volumes || reset_result=$?
        if (( reset_result != 0 )); then
            if (( reset_result == 124 )); then
                report_deadline "$COMPOSE_WAIT" down --volumes
            else
                warn "'${COMPOSE[*]} down --volumes' exited ${reset_result}; finishing with the engine."
            fi
            for service in web postgres; do
                container="$(compose_container "$service")"
                [[ -n "$container" ]] || continue
                "$ENGINE" rm --force "$container" >/dev/null 2>&1 || true
            done
        fi

        while IFS= read -r volume; do
            [[ -n "$volume" ]] || continue
            if "$ENGINE" volume rm "$volume" >/dev/null 2>&1; then
                log "removed volume ${volume}."
            else
                warn "could not remove volume ${volume} — something may still be using it."
                warn "  '${ENGINE} volume rm ${volume}' will say why."
            fi
        done <<< "$volumes"

        rm -f "$STATE_FILE" 2>/dev/null || true
        log "reset. The next 'up' initialises an empty database and mints a new key ring."
        log "  /setup will be reachable again, because there are no administrators (§3.6)."
        warn_if_scheduled
        exit 0
        ;;

    schedule)
        command -v systemctl >/dev/null 2>&1 \
            || die "'schedule' installs a systemd user timer, and systemctl is not on this host."
        [[ -f "compose.yaml" ]] || die "compose.yaml is not here; run this from a checkout of the repository."
        write_schedule
        systemctl --user daemon-reload
        systemctl --user enable --now "${SCHEDULE_UNIT}.timer" >/dev/null
        systemctl --user reset-failed "${SCHEDULE_UNIT}.service" >/dev/null 2>&1 || true
        log "scheduled: '$SELF up' runs ${SCHEDULE_BOOT_DELAY} after every boot and at ${SCHEDULE_CALENDAR}."
        log "  it deploys this checkout as it stands and never runs 'git pull'."
        log "  each run:  journalctl --user -u ${SCHEDULE_UNIT}.service"
        log "  now:       systemctl --user start ${SCHEDULE_UNIT}.service"
        schedule_linger="unknown"
        if command -v loginctl >/dev/null 2>&1; then
            schedule_linger="$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null || echo "unknown")"
        fi
        if [[ "$schedule_linger" != "yes" ]]; then
            warn "lingering is not enabled for $(id -un), so the timer runs only while you are logged in,"
            warn "  and the run after a reboot waits for your first login. One command fixes both:"
            warn "     sudo loginctl enable-linger $(id -un)"
        fi
        exit 0
        ;;

    unschedule)
        command -v systemctl >/dev/null 2>&1 \
            || die "'unschedule' removes a systemd user timer, and systemctl is not on this host."
        systemctl --user disable --now "${SCHEDULE_UNIT}.timer" >/dev/null 2>&1 || true
        rm -f "${SCHEDULE_DIRECTORY}/${SCHEDULE_UNIT}.timer" "${SCHEDULE_DIRECTORY}/${SCHEDULE_UNIT}.service"
        systemctl --user daemon-reload
        log "the timer is gone. Whatever is running keeps running; 'down' stops it."
        exit 0
        ;;
esac

[[ -f "compose.yaml" ]] || die "compose.yaml is not here; run this from a checkout of the repository."

if [[ ! -f ".env" ]]; then
    warn "no .env in this checkout. Whether that works at all depends on your compose engine (F-57):"
    warn "  every value in compose.yaml is written '\${NAME:-default}', and Debian trixie's"
    warn "  podman-compose does not apply the part after ':-'. Where it does not, the placeholder text"
    warn "  itself reaches the containers — the application refuses to start and the database cannot"
    warn "  initialise. The check below settles it for this host rather than guessing."
    warn "  'cp .env.example .env' assigns every one of them, and is what §2 asks for on any host"
    warn "  reachable by anything you do not control. Nothing here writes it for you (F-54)."
fi

substitution_status=0
bash scripts/check_compose_substitution.sh || substitution_status=$?
case "$substitution_status" in
    0) ;;
    3)
        die "this engine does not apply compose.yaml's defaults, so the stack cannot start. Nothing was built (the report above says what to do)."
        ;;
    *)
        warn "the substitution check could not decide (exit ${substitution_status}); the containers'"
        warn "  own environment is read after 'up -d', which is ground truth."
        ;;
esac

if [[ -f ".env" ]] && grep --quiet --extended-regexp '^[[:space:]]*RESTAURANT_PUBLIC_ORIGIN=' .env; then
    warn ".env pins RESTAURANT_PUBLIC_ORIGIN. The tunnel URL takes precedence for this instance"
    warn "  (the process environment beats .env), so that line will not be what is served."
fi

if grep --quiet --extended-regexp '^[[:space:]]*condition:[[:space:]]*service_healthy' compose.yaml; then
    warn "compose.yaml declares a 'condition: service_healthy' dependency (F-53)."
    warn "  podman-compose 1.3.0 waits on that condition forever, printing nothing, AFTER it has"
    warn "  already started every container — so 'up -d' can simply never return on this host."
    warn "  The deadline below cuts that short, but the file should say 'service_started'."
fi

if [[ -z "$PROBE" ]]; then
    log "no curl or wget on this host; readiness will be probed with the curl inside the web container."
fi

if [[ "$ENGINE" == "podman" && ${#SCOPE[@]} -eq 0 ]]; then
    warn "no systemd user manager answers here, so the containers start in this command's own cgroup (F-134)."
    warn "  From a systemd unit that is fatal unless the unit says KillMode=process; '$SELF schedule' writes one that does."
fi

if (( ! HAVE_TIMEOUT )); then
    warn "no 'timeout' on this host, so compose commands run with no deadline (F-53)."
    warn "  If one stops printing and never returns, Ctrl+C is safe: the containers it already"
    warn "  started belong to the engine and keep running. '$0 status' will show them."
fi

LINGER="unknown"
if command -v loginctl >/dev/null 2>&1; then
    LINGER="$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null || echo "unknown")"
fi

if (( NO_PULL )); then
    log "skipping the registry check (--no-pull); the images already on this host are used."
else
    pull_images
fi

SOURCE_REVISION="${SOURCE_REVISION:-}"
if [[ -z "$SOURCE_REVISION" ]] && command -v git >/dev/null 2>&1; then
    SOURCE_REVISION="$(git rev-parse HEAD 2>/dev/null || true)"
fi
export SOURCE_REVISION

if (( NO_BUILD )); then
    log "skipping the build (--no-build); the existing image will be used."
else
    log "building the web image — the .NET SDK runs INSIDE the builder, so this host needs no dotnet."
    log "  on a cold host with nothing cached this is tens of minutes. Nothing is public yet."

    build_arguments=(build web)
    if (( NO_CACHE )); then
        build_arguments=(build --no-cache web)
    fi

    build_result=0
    compose_guarded "$BUILD_WAIT" "${build_arguments[@]}" || build_result=$?
    if (( build_result == 124 )); then
        report_deadline "$BUILD_WAIT" "${build_arguments[@]}"
        die "the image build did not finish within ${BUILD_WAIT}s. Nothing has been published."
    fi
    (( build_result == 0 )) || die "the image build failed (exit ${build_result}). Nothing has been published."
    log "image built."
fi

if (( ! NEW_URL )) && tunnel_is_running && tunnel_is_outdated; then
    log "cloudflared has a newer image than the running tunnel, so the tunnel is replaced."
    log "  its URL changes with it: passkeys registered against the old one stop matching."
    "$ENGINE" rm --force "$TUNNEL_CONTAINER" >/dev/null 2>&1 || true
fi

if (( ! NEW_URL )) && tunnel_is_running; then
    gone_reason=""
    if gone_reason="$(tunnel_gone_reason)"; then
        warn "the running tunnel is dead (${gone_reason}), so it is replaced."
        warn "  its URL changes with it: passkeys registered against the old one stop matching."
        "$ENGINE" rm --force "$TUNNEL_CONTAINER" >/dev/null 2>&1 || true
    fi
fi

if (( NEW_URL )) && tunnel_exists; then
    log "--new-url: discarding the existing tunnel. Passkeys registered against its URL stop working."
    "$ENGINE" rm --force "$TUNNEL_CONTAINER" >/dev/null 2>&1 || true
fi

if tunnel_is_running; then
    PUBLIC_URL="$(tunnel_url)"
    [[ -n "$PUBLIC_URL" ]] \
        || die "'${TUNNEL_CONTAINER}' is running but never announced a URL. Run '$0 down' and try again."
    log "reusing the tunnel that is already open: ${PUBLIC_URL}"
else
    if tunnel_exists; then
        log "removing a stopped tunnel container from a previous run."
        "$ENGINE" rm --force "$TUNNEL_CONTAINER" >/dev/null 2>&1 || true
    fi

    log "opening a quick tunnel to ${TUNNEL_TARGET} …"
    detached "$ENGINE" run --detach \
        --name "$TUNNEL_CONTAINER" \
        --network host \
        --label "myrestaurant.role=quick-tunnel" \
        "$CLOUDFLARED_IMAGE" \
        tunnel --no-autoupdate --metrics "$TUNNEL_METRICS" --url "$TUNNEL_TARGET" >/dev/null

    log "waiting for the tunnel URL (up to ${URL_WAIT}s)…"
    deadline=$(( $(date +%s) + URL_WAIT ))
    while (( $(date +%s) < deadline )); do
        if ! tunnel_is_running; then
            print_container_log tunnel "$LOG_TAIL"
            die "cloudflared exited before announcing a URL (its log is above)."
        fi
        PUBLIC_URL="$(tunnel_url)"
        [[ -n "$PUBLIC_URL" ]] && break
        sleep 2
    done
    [[ -n "$PUBLIC_URL" ]] \
        || die "timed out waiting for the tunnel URL. See '$0 logs tunnel'."
fi

log "public URL: ${PUBLIC_URL}"

export RESTAURANT_PUBLIC_ORIGIN="$PUBLIC_URL"

mapfile -t outdated < <(outdated_services)
if (( ${#outdated[@]} > 0 )); then
    replace_services "a newer image under the same tag" "${outdated[@]}"
fi

if origin_is_stale; then
    replace_services "it was created for another public URL" web
elif web_is_stuck; then
    warn "web is running and ${TUNNEL_TARGET%/}/healthz/ready has not answered for ${STUCK_WAIT}s (F-134)."
    warn "  that is what a container looks like after its port forwarder was killed with a timer run."
    replace_services "it is running and not answering on this host" web postgres
fi

log "starting postgres and web against that origin (deadline ${COMPOSE_WAIT}s)…"
up_result=0
compose_guarded "$COMPOSE_WAIT" --detached up -d || up_result=$?

if (( up_result == 124 )); then
    report_deadline "$COMPOSE_WAIT" up -d
elif (( up_result != 0 )); then
    warn "'${COMPOSE[*]} up -d' exited ${up_result}. What the containers are doing is below."
fi

log "containers (engine):"
describe_service postgres >&2
describe_service web >&2

for service in postgres web; do
    service_container="$(compose_container "$service")"
    if [[ -z "$service_container" ]]; then
        die "no '${service}' container exists — '${COMPOSE[*]} up -d' never created it (output above)."
    fi
    if [[ "$(container_state "$service_container")" != "running" ]]; then
        start_if_stopped "$service" \
            || warn "'${service_container}' would not start on the first try; the wait below will say why."
    fi
done

unsubstituted() {
    local name="$1"
    "$ENGINE" inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$name" 2>/dev/null \
        | grep --fixed-strings "\${" \
        | cut --delimiter='=' --fields=1 \
        | sort --unique || true
}

placeholders_found=""
for service in postgres web; do
    service_container="$(compose_container "$service")"
    [[ -n "$service_container" ]] || continue
    found="$(unsubstituted "$service_container")"
    if [[ -n "$found" ]]; then
        placeholders_found="${placeholders_found}${found}"$'\n'
    fi
done

if [[ -n "$placeholders_found" ]]; then
    warn ""
    warn "THE CONTAINERS WERE GIVEN PLACEHOLDER TEXT, NOT VALUES (F-57)."
    warn ""
    warn "  These variables reached a container with '\${' still in them:"
    while IFS= read -r placeholder_name; do
        [[ -n "$placeholder_name" ]] || continue
        warn "    ${placeholder_name}"
    done <<< "$(printf '%s\n' "$placeholders_found" | sort --unique)"
    warn ""
    warn "  '${COMPOSE[*]}' did not apply the defaults in compose.yaml. Nothing downstream of this can"
    warn "  work: the application validates five of these and refuses to start, POSTGRES_USER reaches"
    warn "  initdb as punctuation so the database wipes its data directory and retries forever, and the"
    warn "  rest are wrong without saying so. Read the whole account with:"
    warn "     scripts/check_compose_substitution.sh"
    warn ""
    warn "  The usual fix is 'cp .env.example .env' and then '$0 up' again. If that is already done,"
    warn "  this engine is not honouring an empty assignment either, and the second remediation in that"
    warn "  report is the one to take."
    warn ""
    log "the stack is left running so you can read it. Not waiting on a settled question."
    print_diagnosis "$LOG_TAIL"
    exit 1
fi

mkdir -p "$STATE_DIRECTORY"
{
    echo "PUBLIC_URL=${PUBLIC_URL}"
    echo "TUNNEL_CONTAINER=${TUNNEL_CONTAINER}"
    echo "ENGINE=${ENGINE}"
    echo "PROJECT_NAME=${PROJECT_NAME}"
    echo "SOURCE_REVISION=${SOURCE_REVISION:-not recorded}"
    echo "STARTED_AT=$(date --iso-8601=seconds 2>/dev/null || date)"
} > "$STATE_FILE"

log "waiting for postgres to accept connections (up to ${DATABASE_WAIT}s)…"
database=0
wait_for_database "$DATABASE_WAIT" || database=$?
case "$database" in
    0) log "postgres is accepting connections." ;;
    2) warn "no postgres container to ask; readiness will be attempted anyway." ;;
    3) warn "postgres is not going to come up. Everything below is diagnosis." ;;
    *)
        warn "postgres did not accept a connection within ${DATABASE_WAIT}s."
        warn "  The application retries for sixty seconds and then exits (ADR-0012), so it has"
        warn "  very likely already given up. Its log will say so."
        ;;
esac

READY=0
if (( database == 0 || database == 2 )); then
    log "waiting for ${TUNNEL_TARGET%/}/healthz/ready (up to ${READY_WAIT}s; first boot runs the migrations)…"
    wait_for_application "${TUNNEL_TARGET%/}/healthz/ready" "$READY_WAIT" || READY=$?
else
    READY=4
fi

case "$READY" in
    0) log "the app is ready on this host." ;;
    2) warn "no HTTP client and no running web container to borrow one from; readiness was not verified." ;;
esac

if (( READY != 0 && READY != 2 )); then
    cat >&2 <<BANNER

────────────────────────────────────────────────────────────────────────────
  DEV INSTANCE — NOT SERVING

  The tunnel is open at:  ${PUBLIC_URL}
  The application is not answering ${TUNNEL_TARGET%/}/healthz/ready on this host,
  so that URL will not serve anything either.

  Everything is left running, deliberately: the containers and their logs are
  the evidence. Nothing is destroyed by reading them.

  $0 diagnose        both logs, and how to read them
  $0 logs web        the application's own log, in full
  $0 logs postgres   the database's
  $0 down            stop it all (the named volumes survive)
  $0 reset           stop it all and DESTROY the volumes — read the warning
────────────────────────────────────────────────────────────────────────────

BANNER

    print_diagnosis "$LOG_TAIL"

    warn "exiting 1: the stack was started and the application never answered."
    exit 1
fi

cat >&2 <<BANNER

────────────────────────────────────────────────────────────────────────────
  DEV INSTANCE — DETACHED

  PUBLIC URL:  ${PUBLIC_URL}

  • This keeps running after this command exits and after you log out.
    Stop it with:  scripts/dev_instance.sh down
  • Re-running 'up' REUSES this URL while the tunnel is running and its
    image is current. A reboot, a newer cloudflared, or '--new-url' mints a
    new one; every passkey registered on the old URL stops matching.
  • Passkeys work here (per-request RP ID, ADR-0005). Password + TOTP is the
    baseline that survives a URL change.
  • Do NOT bootstrap a real, long-lived instance through a quick tunnel.

  scripts/dev_instance.sh url        the URL again, on stdout, for scripts
  scripts/dev_instance.sh status     what is running, and whether it answers
  scripts/dev_instance.sh logs -f    the application's log, streamed
  scripts/dev_instance.sh diagnose   if it stops serving later
────────────────────────────────────────────────────────────────────────────

BANNER

if (( FOLLOW )); then
    log "--follow: streaming the web log. Ctrl+C stops WATCHING, not the instance."
    web_container="$(compose_container web)"
    if [[ -n "$web_container" ]]; then
        exec "$ENGINE" logs --follow "$web_container"
    fi
    warn "the web container went away; nothing to follow."
fi

if (( SETTLE_SECONDS > 0 )); then
    log "holding ${SETTLE_SECONDS}s to confirm the public URL answers, then releasing this terminal…"
    settle_deadline=$(( $(date +%s) + SETTLE_SECONDS ))
    probes=0
    answered=0
    unprobeable=0
    while (( $(date +%s) < settle_deadline )); do
        if ! tunnel_is_running; then
            die "the tunnel container stopped during the settle window. See '$0 logs tunnel'."
        fi
        probes=$(( probes + 1 ))
        result=0
        http_ok "${PUBLIC_URL%/}/healthz/ready" || result=$?
        case "$result" in
            0) answered=$(( answered + 1 )) ;;
            2) unprobeable=1 ;;
        esac
        sleep 5
    done

    if (( unprobeable )); then
        warn "the public URL could not be probed from here; it is published, unverified."
    elif (( answered == 0 )); then
        warn "the public URL did not answer in ${probes} attempt(s) over ${SETTLE_SECONDS}s, although"
        warn "  the application does answer on this host — so this is the tunnel or the edge, not the"
        warn "  app. Cloudflare sometimes needs a moment on a brand-new hostname. Check it with:"
        warn "     $0 status   and   $0 logs tunnel"
    else
        log "public URL answered ${answered} of ${probes} probe(s). It is live."
    fi
fi

warn_if_unit_stale

case "$LINGER" in
    yes)
        log "lingering is enabled for $(id -un), so these containers survive logout."
        ;;
    no)
        log "lingering is OFF for $(id -un). Debian's logind default does not kill user processes on"
        log "  logout, so this will very probably keep running — but the guarantee is one command:"
        log "     loginctl enable-linger $(id -un)"
        ;;
    *)
        log "could not read the lingering state; if this instance must survive a logout, run:"
        log "     loginctl enable-linger $(id -un)"
        ;;
esac

log "releasing the terminal. The instance keeps running."
exit 0
