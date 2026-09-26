#!/bin/bash
set -e

VERSION="3"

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

update_project() {
    cd "$(dirname "$COMPOSE_FILE")" || return
    COMPOSE_CONFIG=$(docker compose -f "$COMPOSE_FILE" config) || return
    IMAGES=$(printf '%s\n' "$COMPOSE_CONFIG" | awk '/image:/ {print $2}')

    # Keep the original running state if a restart fails after compose down.
    if [ "$STACK_RUNNING" = unknown ]; then
        RUNNING_CONTAINERS=$(docker compose -f "$COMPOSE_FILE" ps -q) || return
        STACK_RUNNING=false
        [ -z "$RUNNING_CONTAINERS" ] || STACK_RUNNING=true
    fi

    for IMAGE in $IMAGES; do
        echo -e "\n~~ Checking updates for $IMAGE"
        BEFORE_IMAGES=$(docker images --format '{{.Repository}}:{{.Tag}}@{{.Digest}}') || return
        BEFORE=$(printf '%s\n' "$BEFORE_IMAGES" | grep "^$IMAGE" || true)
        docker pull "$IMAGE" || return
        AFTER_IMAGES=$(docker images --format '{{.Repository}}:{{.Tag}}@{{.Digest}}') || return
        AFTER=$(printf '%s\n' "$AFTER_IMAGES" | grep "^$IMAGE" || true)

        if [[ "$BEFORE" != "$AFTER" ]]; then
            echo "!! Image $IMAGE updated"
            UPDATED=true
            GLOBALLY_UPDATED=true
        fi
    done

    if [ "$UPDATED" = true ]; then
        echo
        if [ "$STACK_RUNNING" = true ]; then
            echo "   Restarting docker-compose in $COMPOSE_FILE..."
            docker compose -f "$COMPOSE_FILE" down || return
            docker compose -f "$COMPOSE_FILE" up -d || return
            echo "   Docker Compose restarted in $COMPOSE_FILE."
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

    # Preserve updates already pulled during an earlier attempt.
    UPDATED=false
    STACK_RUNNING=unknown
    for ATTEMPT in 1 2 3; do
        echo -e "\n~~ Project $COMPOSE_FILE: attempt $ATTEMPT/3"
        if update_project; then
            break
        else
            STATUS=$?
            echo "!! Project $COMPOSE_FILE failed (exit $STATUS), attempt $ATTEMPT/3"
            if [ "$ATTEMPT" -lt 3 ]; then
                DELAY=$((ATTEMPT * 30))
                echo "   Retrying in $DELAY seconds..."
                sleep "$DELAY"
            else
                echo "!! Giving up on $COMPOSE_FILE after 3 attempts; continuing with next project"
                ERRORS=true
            fi
        fi
    done

done < "$COMPOSE_LIST"

echo -e "\n~~ Pruning obsolete images..."
if ! docker image prune -a -f; then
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
    mail -s "[docker-updater @ $(hostname)] Docker update report - Errors" "$EMAIL" < "$LOGFILE"
elif [ "$GLOBALLY_UPDATED" = true ]; then
    cat "$LOGFILE" | mail -s "[docker-updater @ $(hostname)] Docker update report - Updates applied" "$EMAIL"
elif [ -f "$ALWAYS_SEND_REPORT" ]; then
    cat "$LOGFILE" | mail -s "[docker-updater @ $(hostname)] Docker update report" "$EMAIL"
fi
