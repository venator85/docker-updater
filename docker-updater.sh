#!/bin/bash
set -e

VERSION="4"

VERBOSE=false
while getopts ":v" OPTION; do
    case "$OPTION" in
        v) VERBOSE=true ;;
        *) echo "Usage: $0 [-v]" >&2; exit 2 ;;
    esac
done
shift "$((OPTIND - 1))"
if [ "$#" -ne 0 ]; then
    echo "Usage: $0 [-v]" >&2
    exit 2
fi

CONFIG_DIR="$HOME/.config/docker-updater"

MAIL_CONF="$CONFIG_DIR/mail.conf"
COMPOSE_LIST="$CONFIG_DIR/projects.conf"
ALWAYS_SEND_REPORT="$CONFIG_DIR/always_send_report"

if [[ ! -f "$MAIL_CONF" ]]; then
    echo "Error: Configuration file $MAIL_CONF not found."
    exit 1
fi
EMAIL=$(grep -vE '^\s*#|^\s*$' "$MAIL_CONF" | head -n 1)
if [[ -z "$EMAIL" ]]; then
    echo "Error: No valid email found in $MAIL_CONF."
    exit 1
fi

if [[ ! -f "$COMPOSE_LIST" ]]; then
    echo "Error: Configuration file $COMPOSE_LIST not found."
    exit 1
fi

LOGFILE="/tmp/docker-updater.log"

# Redirect once so command errors and project exit statuses stay intact.
exec 3>&1 4>&2
if [ "$VERBOSE" = true ]; then
    exec > >(tee "$LOGFILE" >&3) 2>&1
    LOG_PID=$!
else
    exec > "$LOGFILE" 2>&1
fi

echo "===== docker-updater version $VERSION @ $(hostname) ====="
echo -e "$(date)\n"

GLOBALLY_UPDATED=false
ERRORS=false

prepare_project() {
    cd "$(dirname "$COMPOSE_FILE")" || return
    COMPOSE_CONFIG=$(docker compose -f "$COMPOSE_FILE" config) || return
    IMAGES=$(printf '%s\n' "$COMPOSE_CONFIG" | awk '/image:/ && !seen[$2]++ {print $2}')

    RUNNING_CONTAINERS=$(docker compose -f "$COMPOSE_FILE" ps -q) || return
    STACK_RUNNING=false
    [ -z "$RUNNING_CONTAINERS" ] || STACK_RUNNING=true
    return 0
}

# Retry-After may be expressed in seconds or as a Go duration (e.g. 1m30s).
retry_after_seconds() {
    awk '
        match(tolower($0), /retry-after:[[:space:]]*[^,[:space:]]+/) {
            value = substr(tolower($0), RSTART, RLENGTH)
            sub(/^retry-after:[[:space:]]*/, "", value)
            seconds = 0
            if (value ~ /^[0-9]+(\.[0-9]+)?$/) {
                seconds = value + 0
            } else {
                while (match(value, /^[0-9]+(\.[0-9]+)?(h|m|s|ms|us|µs|ns)/)) {
                    part = substr(value, 1, RLENGTH)
                    value = substr(value, RLENGTH + 1)
                    if (part ~ /h$/) seconds += part * 3600
                    else if (part ~ /ms$/) seconds += part / 1000
                    else if (part ~ /(us|µs|ns)$/) seconds += 0
                    else if (part ~ /m$/) seconds += part * 60
                    else seconds += part
                }
            }
            if (seconds > longest) longest = seconds
        }
        END { print int(longest) + (longest > int(longest)) }
    '
}

pull_image() {
    local image="$1" output status attempt delay retry_after max_attempts
    echo -e "\n~~ Checking updates for $image"

    for attempt in 1 2 3 4 5; do
        if output=$(docker pull "$image" 2>&1); then
            if [[ "$output" == *"Status: Downloaded newer image for "* ]]; then
                echo "!! Image $image updated"
                UPDATED=true
                GLOBALLY_UPDATED=true
            elif [[ "$output" != *"Status: Image is up to date for "* ]]; then
                printf '%s\n' "$output"
            fi
            return 0
        else
            status=$?
        fi

        printf '%s\n' "$output"
        if printf '%s\n' "$output" | grep -qiE 'toomanyrequests|too many requests|(^|[^[:alnum:]])429([^[:alnum:]]|$)|pull rate limit'; then
            max_attempts=5
            # Wait at least a minute, then double the delay with jitter.
            delay=$((60 * (2 ** (attempt - 1)) + RANDOM % 16))
            retry_after=$(printf '%s\n' "$output" | retry_after_seconds)
            if [ "$retry_after" -gt "$delay" ]; then
                delay=$((retry_after + RANDOM % 16))
            fi
        else
            max_attempts=3
            delay=$((attempt * 30))
        fi

        if [ "$attempt" -ge "$max_attempts" ]; then
            echo "!! Giving up on $image after $attempt attempts (exit $status)"
            return "$status"
        fi

        echo "   Retrying $image in $delay seconds (attempt $((attempt + 1))/$max_attempts)..."
        sleep "$delay"
    done
}

restart_project() {
    local output status
    echo "   Restarting docker-compose in $COMPOSE_FILE..."
    if output=$(docker compose -f "$COMPOSE_FILE" down 2>&1 && docker compose -f "$COMPOSE_FILE" up -d 2>&1); then
        echo "   Docker Compose restarted in $COMPOSE_FILE."
    else
        status=$?
        printf '%s\n' "$output"
        return "$status"
    fi
}

retry_project_step() {
    local attempt status delay
    for attempt in 1 2 3; do
        if "$@"; then
            return 0
        else
            status=$?
        fi
        echo "!! Project $COMPOSE_FILE failed (exit $status), attempt $attempt/3"
        if [ "$attempt" -eq 3 ]; then
            return "$status"
        fi
        delay=$((attempt * 30))
        echo "   Retrying in $delay seconds..."
        sleep "$delay"
    done
}

update_project() {
    UPDATED=false
    retry_project_step prepare_project || return

    for IMAGE in $IMAGES; do
        pull_image "$IMAGE" || return
    done

    if [ "$UPDATED" = true ]; then
        echo
        if [ "$STACK_RUNNING" = true ]; then
            retry_project_step restart_project || return
        else
            echo "   Stack in $COMPOSE_FILE not running, so not restarted"
        fi
    fi
    return 0
}

while IFS= read -r COMPOSE_PATH || [ -n "$COMPOSE_PATH" ]; do
    # Ignore empty lines and comments
    [[ -z "$COMPOSE_PATH" || "$COMPOSE_PATH" =~ ^# ]] && continue

    if [ -d "$COMPOSE_PATH" ]; then
        COMPOSE_FILE="$COMPOSE_PATH/docker-compose.yml"
        if [ ! -f "$COMPOSE_FILE" ]; then
            echo "!! docker-compose.yml not found in directory $COMPOSE_PATH, skipping"
            ERRORS=true
            continue
        fi
    elif [ -f "$COMPOSE_PATH" ]; then
        COMPOSE_FILE="$COMPOSE_PATH"
    else
        echo "!! $COMPOSE_PATH not found, skipping"
        ERRORS=true
        continue
    fi

    if ! update_project; then
        echo "!! Giving up on $COMPOSE_FILE; continuing with next project"
        ERRORS=true
    fi

done < "$COMPOSE_LIST"

echo -e "\n~~ Pruning obsolete images..."
if PRUNE_OUTPUT=$(docker image prune -a -f 2>&1); then
    printf '%s\n' "$PRUNE_OUTPUT" | awk '/^Total reclaimed space:/ {print}'
else
    printf '%s\n' "$PRUNE_OUTPUT" | awk '!/^(Deleted Images:|untagged:|deleted:|[[:space:]]*$)/'
    echo "!! Failed to prune obsolete images"
    ERRORS=true
fi

echo -e "\n-> Completed! <-"
echo -e "$(date)\n"

# Finish writing the log before mail reads it.
exec 1>&3 2>&4
if [ "$VERBOSE" = true ]; then
    wait "$LOG_PID"
fi
exec 3>&- 4>&-

if [ "$ERRORS" = true ]; then
    mail -s "‼️ [docker-updater @ $(hostname)] Docker update report - Errors" "$EMAIL" < "$LOGFILE"
elif [ "$GLOBALLY_UPDATED" = true ]; then
    mail -s "✅ [docker-updater @ $(hostname)] Docker update report - Updates applied" "$EMAIL" < "$LOGFILE"
elif [ -f "$ALWAYS_SEND_REPORT" ]; then
    mail -s "✅ [docker-updater @ $(hostname)] Docker update report" "$EMAIL" < "$LOGFILE"
fi
