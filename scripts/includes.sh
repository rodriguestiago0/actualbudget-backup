#!/bin/bash
# Variables like RCLONE_REMOTE_NAME_0 are read indirectly via ${!VAR}, and
# RCLONE_GLOBAL_FLAG is intentionally word-split into multiple flags.
# shellcheck disable=SC2034,SC2086,SC2153

ENV_FILE="${ENV_FILE:-"/.env"}"
CRON_CONFIG_FILE="${HOME}/crontabs"
# result of the last backup, for the Docker health check. In /config when it
# is mounted, so it outlives the container; init_env names it after the
# configuration there, see init_last_backup_file
if [[ -d /config ]]; then
    LAST_BACKUP_FILE="/config/last-backup"
else
    LAST_BACKUP_FILE="${HOME}/last-backup"
fi
# when the health check expects a backup by, written at startup
HEALTH_FILE="${HOME}/health"

# Outside the image (e.g. run by systemd), use the Actual CLI installed
# with `npm ci` next to the scripts
SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
if [[ -d "${SCRIPT_DIR}/../node_modules/.bin" ]]; then
    PATH="$(readlink -f "${SCRIPT_DIR}/../node_modules/.bin"):${PATH}"
fi

#################### Function ####################
########################################
# Print colorful message.
# Arguments:
#     color
#     message
# Outputs:
#     colorful message
# Globals:
#     LAST_ERROR   the last red message
########################################
function color() {
    case $1 in
        # the last error, for the startup failure notification
        red)     LAST_ERROR="$2"; echo -e "\033[31m$2\033[0m" ;;
        green)   echo -e "\033[32m$2\033[0m" ;;
        yellow)  echo -e "\033[33m$2\033[0m" ;;
        blue)    echo -e "\033[34m$2\033[0m" ;;
        none)    echo "$2" ;;
    esac
}

########################################
# Check storage system connection success.
# Arguments:
#     None
########################################
function check_rclone_connection() {
    # check flags validity
    if ! rclone ${RCLONE_GLOBAL_FLAG} version > /dev/null 2>&1; then
        color red "illegal rclone global flags"
        color blue "Please check https://rclone.org/flags/"
        exit 1
    fi

    # check configuration exist for every remote
    # (listremotes honours --config, RCLONE_CONFIG and remotes defined via env)
    local REMOTES
    local REMOTE_NAME
    REMOTES="$(rclone ${RCLONE_GLOBAL_FLAG} listremotes 2> /dev/null)"

    for RCLONE_REMOTE_X in "${RCLONE_REMOTE_LIST[@]}"
    do
        REMOTE_NAME="${RCLONE_REMOTE_X%%:*}"
        if ! grep -qxF "${REMOTE_NAME}:" <<< "${REMOTES}"; then
            color red "rclone configuration information not found $(color yellow "[${REMOTE_NAME}]")"
            color blue "Please configure rclone first, check https://github.com/rodriguestiago0/actualbudget-backup/blob/main/docs/getting-started.md#1-set-up-rclone"
            exit 1
        fi
    done

    # check connection
    local ERROR_COUNT=0

    for RCLONE_REMOTE_X in "${RCLONE_REMOTE_LIST[@]}"
    do
        if ! rclone ${RCLONE_GLOBAL_FLAG} lsd "${RCLONE_REMOTE_X}" > /dev/null; then
            color red "storage system connection may not be initialized, try initializing $(color yellow "[${RCLONE_REMOTE_X}]")"

            if ! rclone ${RCLONE_GLOBAL_FLAG} mkdir "${RCLONE_REMOTE_X}"; then
                color red "storage system connection failure $(color yellow "[${RCLONE_REMOTE_X}]")"

                ((ERROR_COUNT++))
            fi
        fi
    done

    if [[ "${ERROR_COUNT}" -gt 0 ]]; then
        if [[ "$1" == "all" ]]; then
            color red "storage system connection failure exists"
            exit 1
        elif [[ "$1" == "warn" ]]; then
            color yellow "storage system connection failure exists, the scheduled backup will try again"
        elif [[ "$1" == "any" ]]; then
            if [[ "${ERROR_COUNT}" -eq "${#RCLONE_REMOTE_LIST[@]}" ]]; then
                color red "all storage system connections failed"
                exit 1
            else
                color yellow "some storage system connections failed, but the backup will continue"
            fi
        fi
    fi
}

########################################
# Warn when end-to-end encrypted budgets would be uploaded decrypted: no
# ZIP_PASSWORD, and a destination that is not an rclone crypt remote.
# Arguments:
#     "notify" to also send a warning notification
########################################
function warn_unencrypted_e2e_backups() {
    local PASSWORD
    local ENCRYPTED=FALSE
    for PASSWORD in "${ACTUAL_BUDGET_E2E_PASSWORD_LIST[@]}"
    do
        if [[ -n "${PASSWORD}" ]]; then
            ENCRYPTED=TRUE
        fi
    done
    if [[ "${ENCRYPTED}" != "TRUE" || ( "${ZIP_ENABLE}" == "TRUE" && -n "${ZIP_PASSWORD}" ) ]]; then
        return
    fi

    local REMOTES
    local PLAIN=()
    REMOTES="$(rclone ${RCLONE_GLOBAL_FLAG} listremotes --long 2> /dev/null)"
    for RCLONE_REMOTE_X in "${RCLONE_REMOTE_LIST[@]}"
    do
        if [[ "$(awk -v NAME="${RCLONE_REMOTE_X%%:*}:" '$1 == NAME { print $2 }' <<< "${REMOTES}")" != "crypt" ]]; then
            PLAIN+=("${RCLONE_REMOTE_X}")
        fi
    done
    if [[ ${#PLAIN[@]} -eq 0 ]]; then
        return
    fi

    color yellow "WARNING: the end-to-end encrypted budgets are backed up decrypted, like Actual's own export, and uploaded without encryption to: ${PLAIN[*]}"
    color yellow "WARNING: set ZIP_PASSWORD, or use an rclone crypt remote, to keep them encrypted"
    if [[ "$1" == "notify" ]]; then
        send_notification warning "End-to-end encrypted budgets are uploaded decrypted to ${PLAIN[*]}. Set ZIP_PASSWORD or use an rclone crypt remote to keep them encrypted."
    fi
}

########################################
# Check whether a cron expression runs at least once a day: its day of
# month, month and day of week fields, and year if any, are all "*", or a
# range over all values such as 1-31, JAN-DEC or SUN-SAT.
# Arguments:
#     cron expression
#     "hourly" to check that it runs every hour instead: the hour field is
#     "*" or 0-23 too
# Returns:
#     0 if it runs every day (or hour), 1 otherwise or if unsure
########################################
function cron_runs_daily() {
    local FIELDS
    local START=2
    local YEAR=FALSE
    read -ra FIELDS <<< "${1^^}"

    case "${#FIELDS[@]}" in
        1)
            if [[ "$2" == "hourly" ]]; then
                [[ "${FIELDS[0]}" == "@HOURLY" ]]
            else
                [[ "${FIELDS[0]}" =~ ^@(HOURLY|DAILY|MIDNIGHT)$ ]]
            fi
            return
            ;;
        5) ;;
        6) YEAR=TRUE ;;              # with a year
        7) START=3; YEAR=TRUE ;;     # with seconds and a year
        *) return 1 ;;
    esac

    local ANY='^(\*|\?|\*/1)$'
    [[ "${FIELDS[START]}" =~ ${ANY} || "${FIELDS[START]}" == "1-31" ]] || return 1
    [[ "${FIELDS[START + 1]}" =~ ${ANY} || "${FIELDS[START + 1]}" =~ ^(1-12|JAN-DEC)$ ]] || return 1
    [[ "${FIELDS[START + 2]}" =~ ${ANY} || "${FIELDS[START + 2]}" =~ ^(0-6|0-7|SUN-SAT)$ ]] || return 1
    if [[ "${YEAR}" == "TRUE" ]]; then
        [[ "${FIELDS[START + 3]}" =~ ${ANY} ]] || return 1
    fi
    if [[ "$2" == "hourly" ]]; then
        [[ "${FIELDS[START - 1]}" =~ ${ANY} || "${FIELDS[START - 1]}" == "0-23" ]] || return 1
    fi
}

########################################
# Check whether a version is lower than another (e.g. 26.3.0 < 26.10.0).
# A leading "v" and pre-release suffixes such as "-nightly.20261021" are
# ignored.
# Arguments:
#     version
#     other version
# Returns:
#     0 if version < other version, 1 otherwise or if either is not numeric
########################################
function version_lt() {
    local A B i
    local V1="${1#v}" V2="${2#v}"
    IFS=. read -ra A <<< "${V1%%-*}"
    IFS=. read -ra B <<< "${V2%%-*}"

    for i in 0 1 2; do
        [[ "${A[i]:-0}" =~ ^[0-9]+$ && "${B[i]:-0}" =~ ^[0-9]+$ ]] || return 1
        (( 10#${A[i]:-0} < 10#${B[i]:-0} )) && return 0
        (( 10#${A[i]:-0} > 10#${B[i]:-0} )) && return 1
    done

    return 1
}

########################################
# Check file is exist.
# Arguments:
#     file
########################################
function check_file_exist() {
    if [[ ! -f "$1" ]]; then
        color red "cannot access $1: No such file"
        exit 1
    fi
}

########################################
# Check directory is exist.
# Arguments:
#     directory
########################################
function check_dir_exist() {
    if [[ ! -d "$1" ]]; then
        color red "cannot access $1: No such directory"
        exit 1
    fi
}

########################################
# Send a health check or notification ping. Ping failures are only logged,
# they never fail the backup.
# Arguments:
#     ping type (completion / start / success / failure)
#     subject
#     content
########################################
function send_ping() {
    local URL_VAR

    case "$1" in
        completion) URL_VAR="PING_URL" ;;
        start)      URL_VAR="PING_URL_WHEN_START" ;;
        success)    URL_VAR="PING_URL_WHEN_SUCCESS" ;;
        failure)    URL_VAR="PING_URL_WHEN_FAILURE" ;;
        *)          color red "illegal ping type \"$1\", only supports completion, start, success, failure"; return ;;
    esac

    local OPTIONS_VAR="${URL_VAR}_CURL_OPTIONS"
    local CURL_URL="${!URL_VAR}"
    local SUBJECT_PLACEHOLDER='%{subject}'
    local CONTENT_PLACEHOLDER='%{content}'
    local CURL_ARGS=()
    local i

    if [[ -z "${CURL_URL}" ]]; then
        return
    fi

    # Split the options from the user's own settings into words first, so
    # quoted options such as -H "Title: x" stay one argument, and only then
    # put the text in, so the text is never read by the shell
    eval "CURL_ARGS=(${!OPTIONS_VAR})"
    for i in "${!CURL_ARGS[@]}"
    do
        CURL_ARGS[i]="${CURL_ARGS[i]//"${SUBJECT_PLACEHOLDER}"/"$2"}"
        CURL_ARGS[i]="${CURL_ARGS[i]//"${CONTENT_PLACEHOLDER}"/"$3"}"
    done
    CURL_URL="${CURL_URL//"${SUBJECT_PLACEHOLDER}"/"$(urlencode "$2")"}"
    CURL_URL="${CURL_URL//"${CONTENT_PLACEHOLDER}"/"$(urlencode "$3")"}"

    if [[ "${PING_DEBUG}" == "TRUE" ]]; then
        local SHOWN=""
        if [[ ${#CURL_ARGS[@]} -gt 0 ]]; then
            SHOWN="$(printf ' %q' "${CURL_ARGS[@]}")"
        fi
        color yellow "curl command: curl -m 15 --retry 10 --retry-delay 1 -fsS -o /dev/null${SHOWN} $(printf '%q' "${CURL_URL}")"
    fi

    # the URL often holds a token, so it goes to curl on stdin, as a config
    # file, rather than on the command line, which `ps` shows
    CURL_URL="${CURL_URL//\\/\\\\}"
    CURL_URL="${CURL_URL//\"/\\\"}"
    if printf 'url = "%s"\n' "${CURL_URL}" |
        curl -m 15 --retry 10 --retry-delay 1 -fsS -o /dev/null "${CURL_ARGS[@]}" -K -; then
        color blue "$1 ping has been sent successfully"
    else
        color red "$1 ping sending has failed"
    fi
}

########################################
# Percent-encode text for a URL.
# Arguments:
#     text
# Outputs:
#     encoded text
########################################
function urlencode() {
    local LC_ALL=C
    local TEXT="$1"
    local OUT=""
    local CHAR
    local CODE
    local i

    for (( i = 0; i < ${#TEXT}; i++ ))
    do
        CHAR="${TEXT:i:1}"
        if [[ "${CHAR}" =~ [A-Za-z0-9._~-] ]]; then
            OUT+="${CHAR}"
        else
            # one byte at a time; musl's C locale maps bytes above 0x7F to
            # 0xDF80 and up, so keep only the byte
            printf -v CODE '%d' "'${CHAR}"
            printf -v OUT '%s%%%02X' "${OUT}" $(( CODE & 0xFF ))
        fi
    done
    printf '%s' "${OUT}"
}

########################################
# Send a notification through Shoutrrr (https://shoutrrr.nickfedor.com),
# the notification library used by Watchtower. Failures are only logged,
# they never fail the backup.
# Arguments:
#     event (start / success / failure / warning)
#     subject
#     content
########################################
function send_shoutrrr() {
    if [[ "${#NOTIFICATION_URL_LIST[@]}" -eq 0 ]]; then
        return
    fi

    # warnings also go to whoever gets the failure notifications
    if [[ ",${NOTIFICATION_ON}," != *",$1,"* ]] &&
        [[ "$1" != "warning" || ",${NOTIFICATION_ON}," != *",failure,"* ]]; then
        return
    fi

    local ICON
    case "$1" in
        start)   ICON="▶️" ;;
        success) ICON="✅" ;;
        failure) ICON="❌" ;;
        warning) ICON="⚠️" ;;
    esac

    # one call per URL, so a failing service does not stop the others
    local URL
    local OUTPUT
    local SECRET
    for URL in "${NOTIFICATION_URL_LIST[@]}"
    do
        if OUTPUT="$(shoutrrr send -u "${URL}" -t "${ICON} $2" -m "$3" 2>&1)"; then
            color blue "${URL%%:*} $1 notification has been sent successfully"
        else
            # never print the credentials (user:token@) of the URL
            if [[ "${URL}" =~ ^[^:]+://([^@/]+)@ ]]; then
                for SECRET in "${BASH_REMATCH[1]}" ${BASH_REMATCH[1]//:/ }
                do
                    OUTPUT="${OUTPUT//"${SECRET}"/***}"
                done
            fi
            color red "${URL%%:*} $1 notification sending has failed: ${OUTPUT}"
        fi
    done
}

########################################
# Send the pings and notifications configured for a backup event.
# Arguments:
#     event (start / success / failure / warning)
#     content
########################################
function send_notification() {
    case "$1" in
        start)
            send_ping start "Actual Budget Backup Start" "$2"
            send_shoutrrr start "Actual Budget Backup Start" "$2"
            ;;
        success)
            send_ping success "Actual Budget Backup Success" "$2"
            send_ping completion "Actual Budget Backup Success" "$2"
            send_shoutrrr success "Actual Budget Backup Success" "$2"
            ;;
        failure)
            send_ping failure "Actual Budget Backup Failed" "$2"
            send_ping completion "Actual Budget Backup Failed" "$2"
            send_shoutrrr failure "Actual Budget Backup Failed" "$2"
            ;;
        warning)
            send_shoutrrr warning "Actual Budget Backup Warning" "$2"
            ;;
    esac
}

function init_env_notification() {
    local VAR

    for VAR in PING_URL PING_URL_WHEN_START PING_URL_WHEN_SUCCESS PING_URL_WHEN_FAILURE
    do
        get_env "${VAR}"
        get_env "${VAR}_CURL_OPTIONS"
    done

    get_env PING_DEBUG
    PING_DEBUG="${PING_DEBUG^^}"

    # SHOUTRRR
    # whitespace separated, like Watchtower's WATCHTOWER_NOTIFICATION_URL
    get_env NOTIFICATION_URLS
    local URL
    local URLS
    read -ra URLS -d '' <<< "${NOTIFICATION_URLS}" || true
    NOTIFICATION_URL_LIST=()
    for URL in "${URLS[@]}"
    do
        # only the service name is printed, the URL contains credentials
        if shoutrrr verify -u "${URL}" > /dev/null 2>&1; then
            NOTIFICATION_URL_LIST+=("${URL}")
        else
            color red "NOTIFICATION_URLS: ignoring invalid ${URL%%:*} URL, check it with: shoutrrr verify -u '<url>'"
        fi
    done

    get_env NOTIFICATION_ON
    NOTIFICATION_ON="$(echo "${NOTIFICATION_ON:-"success,failure"}" | tr -d ' ' | tr '[:upper:]' '[:lower:]')"

    local EVENT
    local EVENTS
    IFS=, read -ra EVENTS <<< "${NOTIFICATION_ON}"
    for EVENT in "${EVENTS[@]}"
    do
        if [[ ! "${EVENT}" =~ ^(start|success|failure|warning)$ ]]; then
            color yellow "NOTIFICATION_ON: ignoring unknown event \"${EVENT}\", supported: start, success, failure, warning"
        fi
    done
}

########################################
# Export variables from .env file. The file is parsed, never run, so values
# are taken literally: 'single' and "double" quotes are removed, and in an
# unquoted value a ' #' starts a comment. In double quotes, \" \\ \$ and \`
# are unescaped, as the shell did before.
# Arguments:
#     None
# Outputs:
#     variables with prefix 'DOTENV_'
########################################
function export_env_file() {
    if [[ ! -f "${ENV_FILE}" ]]; then
        return
    fi

    color blue "find \"${ENV_FILE}\" file and export variables"

    local LINE
    local KEY
    local VALUE
    local LINE_REGEX='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$'
    local SINGLE_QUOTED_REGEX="^'(.*)'[[:space:]]*(#.*)?$"
    # up to the first unescaped quote, so a comment may contain quotes too
    local DOUBLE_QUOTED_REGEX='^"(([^"\\]|\\.)*)"[[:space:]]*(#.*)?$'

    while IFS= read -r LINE || [[ -n "${LINE}" ]]; do
        LINE="${LINE%$'\r'}"
        if [[ ! "${LINE}" =~ ${LINE_REGEX} ]]; then
            continue
        fi
        KEY="${BASH_REMATCH[2]}"
        VALUE="${BASH_REMATCH[3]}"

        if [[ "${VALUE}" =~ ${SINGLE_QUOTED_REGEX} ]]; then
            VALUE="${BASH_REMATCH[1]}"
        elif [[ "${VALUE}" =~ ${DOUBLE_QUOTED_REGEX} ]]; then
            VALUE="${BASH_REMATCH[1]}"
            VALUE="${VALUE//\\\\/$'\x01'}"
            VALUE="${VALUE//\\\"/\"}"
            VALUE="${VALUE//\\\$/\$}"
            VALUE="${VALUE//\\\`/\`}"
            VALUE="${VALUE//$'\x01'/\\}"
        else
            VALUE="${VALUE%%[[:space:]]#*}"
            VALUE="${VALUE%"${VALUE##*[![:space:]]}"}"
        fi

        export "DOTENV_${KEY}=${VALUE}"
    done < "${ENV_FILE}"
}

########################################
# Get variables from
#     environment variables,
#     secret file in environment variables,
#     secret file in .env file,
#     environment variables in .env file.
# Arguments:
#     variable name
# Outputs:
#     variable value
########################################
function get_env() {
    local VAR="$1"
    local VAR_FILE="${VAR}_FILE"
    local VAR_DOTENV="DOTENV_${VAR}"
    local VAR_DOTENV_FILE="DOTENV_${VAR_FILE}"
    local VALUE=""
    local SECRET_FILE=""

    if [[ -n "${!VAR:-}" ]]; then
        VALUE="${!VAR}"
    elif [[ -n "${!VAR_FILE:-}" ]]; then
        SECRET_FILE="${!VAR_FILE}"
    elif [[ -n "${!VAR_DOTENV_FILE:-}" ]]; then
        SECRET_FILE="${!VAR_DOTENV_FILE}"
    elif [[ -n "${!VAR_DOTENV:-}" ]]; then
        VALUE="${!VAR_DOTENV}"
    fi

    if [[ -n "${SECRET_FILE}" ]]; then
        if [[ ! -f "${SECRET_FILE}" || ! -r "${SECRET_FILE}" ]]; then
            color red "${VAR_FILE}: cannot read \"${SECRET_FILE}\", check that it exists and that user $(id -u):$(id -g) can read it"
            exit 1
        fi
        VALUE="$(cat "${SECRET_FILE}")"
    fi

    export "${VAR}=${VALUE}"
}

########################################
# Stop passing the passwords and the .env values on to every command the
# backup runs, such as rclone and curl. The Actual CLI gets its passwords
# explicitly.
# Arguments:
#     None
########################################
function unexport_secrets() {
    local VAR

    for VAR in $(compgen -e)
    do
        if [[ "${VAR}" =~ ^(DOTENV_.*|ACTUAL_BUDGET_PASSWORD|ACTUAL_BUDGET_API_KEY|ACTUAL_BUDGET_SESSION_TOKEN|ACTUAL_SESSION_TOKEN|ACTUAL_BUDGET_E2E_PASSWORD.*|ZIP_PASSWORD|NOTIFICATION_URLS|PING_URL.*)$ ]]; then
            # shellcheck disable=SC2163 # un-exports the variable named in VAR
            export -n "${VAR}"
        fi
    done
}

########################################
# Get RCLONE_REMOTE_LIST variables.
# Arguments:
#     None
# Outputs:
#     variable value
########################################
function get_rclone_remote_list() {
    # RCLONE_REMOTE_LIST
    RCLONE_REMOTE_LIST=()

    local i=0
    local RCLONE_REMOTE_NAME_X_REFER
    local RCLONE_REMOTE_DIR_X_REFER
    local RCLONE_REMOTE_X

    # for multiple
    while true; do
        RCLONE_REMOTE_NAME_X_REFER="RCLONE_REMOTE_NAME_${i}"
        RCLONE_REMOTE_DIR_X_REFER="RCLONE_REMOTE_DIR_${i}"
        get_env "${RCLONE_REMOTE_NAME_X_REFER}"
        get_env "${RCLONE_REMOTE_DIR_X_REFER}"

        if [[ -z "${!RCLONE_REMOTE_NAME_X_REFER}" || -z "${!RCLONE_REMOTE_DIR_X_REFER}" ]]; then
            break
        fi

        RCLONE_REMOTE_X=$(echo "${!RCLONE_REMOTE_NAME_X_REFER}:${!RCLONE_REMOTE_DIR_X_REFER}" | sed 's@\(/*\)$@@')
        RCLONE_REMOTE_LIST+=("${RCLONE_REMOTE_X}")

        ((i++))
    done
}

function init_actual_sync_list() {
    ACTUAL_BUDGET_SYNC_ID_LIST=()

    local i=0
    local ACTUAL_BUDGET_SYNC_ID_X_REFER

    # for multiple
    while true; do
        ACTUAL_BUDGET_SYNC_ID_X_REFER="ACTUAL_BUDGET_SYNC_ID_${i}"
        get_env "${ACTUAL_BUDGET_SYNC_ID_X_REFER}"

        if [[ -z "${!ACTUAL_BUDGET_SYNC_ID_X_REFER}" ]]; then
            break
        fi

        ACTUAL_BUDGET_SYNC_ID_LIST+=("${!ACTUAL_BUDGET_SYNC_ID_X_REFER}")

        ((i++))
    done

    for ACTUAL_BUDGET_SYNC_ID_X in "${ACTUAL_BUDGET_SYNC_ID_LIST[@]}"
    do
        color yellow "ACTUAL_BUDGET_SYNC_ID: ${ACTUAL_BUDGET_SYNC_ID_X}"
    done
}

function init_actual_e2e_list(){
    ACTUAL_BUDGET_E2E_PASSWORD_LIST=()

    local i
    local SET_COUNT=0
    local ACTUAL_BUDGET_E2E_PASSWORD_X_REFER

    # one password per sync id, empty when that budget is not encrypted
    for i in "${!ACTUAL_BUDGET_SYNC_ID_LIST[@]}"
    do
        ACTUAL_BUDGET_E2E_PASSWORD_X_REFER="ACTUAL_BUDGET_E2E_PASSWORD_${i}"
        get_env "${ACTUAL_BUDGET_E2E_PASSWORD_X_REFER}"

        ACTUAL_BUDGET_E2E_PASSWORD_LIST+=("${!ACTUAL_BUDGET_E2E_PASSWORD_X_REFER}")

        if [[ -n "${!ACTUAL_BUDGET_E2E_PASSWORD_X_REFER}" ]]; then
            SET_COUNT=$((SET_COUNT + 1))
        fi
    done

    if [[ ${SET_COUNT} -gt 0 ]]; then
        color yellow "ACTUAL_BUDGET_E2E_PASSWORD: ${SET_COUNT} set"
    fi
}

function init_actual_env(){
    # ACTUAL BUDGET
    get_env ACTUAL_BUDGET_URL

    if [[ -z "${ACTUAL_BUDGET_URL}" ]]; then
        color red "ACTUAL_BUDGET_URL is not set, e.g. https://actual.example.com"
        exit 1
    fi

    ACTUAL_BUDGET_URL="${ACTUAL_BUDGET_URL%/}"
    color yellow "ACTUAL_BUDGET_URL: ${ACTUAL_BUDGET_URL}"

    get_env ACTUAL_BUDGET_PASSWORD
    ACTUAL_BUDGET_PASSWORD="${ACTUAL_BUDGET_PASSWORD:-""}"
    if [[ -n "${ACTUAL_BUDGET_PASSWORD}" ]]; then
        color yellow "ACTUAL_BUDGET_PASSWORD: *****"
    fi

    # instead of the password, for servers with OpenID login; falls back to
    # the Actual CLI's own variable, which older releases passed on as is
    get_env ACTUAL_BUDGET_SESSION_TOKEN
    ACTUAL_BUDGET_SESSION_TOKEN="${ACTUAL_BUDGET_SESSION_TOKEN:-"${ACTUAL_SESSION_TOKEN:-}"}"
    if [[ -n "${ACTUAL_BUDGET_SESSION_TOKEN}" ]]; then
        color yellow "ACTUAL_BUDGET_SESSION_TOKEN: *****"
    fi

    # the Actual CLI takes an API key where a session token goes
    get_env ACTUAL_BUDGET_API_KEY
    if [[ -n "${ACTUAL_BUDGET_API_KEY}" ]]; then
        ACTUAL_BUDGET_SESSION_TOKEN="${ACTUAL_BUDGET_API_KEY}"
        color yellow "ACTUAL_BUDGET_API_KEY: *****"
    fi

    # holds the API key too, when there is one
    if [[ -z "${ACTUAL_BUDGET_PASSWORD}" && -z "${ACTUAL_BUDGET_SESSION_TOKEN}" ]]; then
        color red "Set ACTUAL_BUDGET_API_KEY or ACTUAL_BUDGET_PASSWORD (or ACTUAL_BUDGET_SESSION_TOKEN, for OpenID login)"
        exit 1
    fi

    get_env ACTUAL_BUDGET_SYNC_ID

    if [[ -z "${ACTUAL_BUDGET_SYNC_ID}" ]]; then
        color red "Invalid sync id"
        exit 1
    fi

    ACTUAL_BUDGET_SYNC_ID_0="${ACTUAL_BUDGET_SYNC_ID}"

    init_actual_sync_list

    get_env ACTUAL_BUDGET_E2E_PASSWORD
    ACTUAL_BUDGET_E2E_PASSWORD_0="${ACTUAL_BUDGET_E2E_PASSWORD}"

    init_actual_e2e_list

    get_env ACTUAL_API_VERSION
    if [[ -n "${ACTUAL_API_VERSION}" ]]; then
        color yellow "ACTUAL_API_VERSION is no longer used, the Actual CLI version is pinned in the image ($(actual --version 2> /dev/null))"
    fi
}

########################################
# Name the status file in /config after the Actual server and budgets, so
# containers that share the rclone volume, e.g. one per server, don't
# overwrite each other's health state. The entrypoint passes the name on to
# the health check.
# Arguments:
#     None
########################################
function init_last_backup_file() {
    if [[ "${LAST_BACKUP_FILE}" != "/config/last-backup" ]]; then
        return
    fi

    local KEY
    KEY="$(printf '%s ' "${ACTUAL_BUDGET_URL}" "${ACTUAL_BUDGET_SYNC_ID_LIST[@]}" | sha256sum | cut -c1-12)"
    LAST_BACKUP_FILE="/config/last-backup.${KEY}"
}

########################################
# Initialization environment variables.
# Arguments:
#     None
# Outputs:
#     environment variables
########################################
function init_env() {
    # export
    export_env_file

    # PING (first, so a failure later in init_env can still be reported)
    init_env_notification

    # CRON
    get_env CRON
    CRON="${CRON:-"0 0 * * *"}"

    # HEALTHCHECK_MAX_HOURS, by default an hour or a day plus some slack when
    # CRON runs every hour or day, and off otherwise
    get_env HEALTHCHECK_MAX_HOURS
    if [[ -z "${HEALTHCHECK_MAX_HOURS}" ]]; then
        HEALTHCHECK_MAX_HOURS=0
        if cron_runs_daily "${CRON}" hourly; then
            HEALTHCHECK_MAX_HOURS=3
        elif cron_runs_daily "${CRON}"; then
            HEALTHCHECK_MAX_HOURS=26
        fi
    elif [[ ! "${HEALTHCHECK_MAX_HOURS}" =~ ^[0-9]+$ ]]; then
        color red "HEALTHCHECK_MAX_HOURS must be a number of hours, e.g. 26, or 0 to turn it off"
        exit 1
    fi

    # RCLONE_REMOTE_NAME
    get_env RCLONE_REMOTE_NAME
    RCLONE_REMOTE_NAME="${RCLONE_REMOTE_NAME:-"ActualBudgetBackup"}"
    RCLONE_REMOTE_NAME_0="${RCLONE_REMOTE_NAME}"

    # RCLONE_REMOTE_DIR
    get_env RCLONE_REMOTE_DIR
    RCLONE_REMOTE_DIR="${RCLONE_REMOTE_DIR:-"/ActualBudgetBackup/"}"
    RCLONE_REMOTE_DIR_0="${RCLONE_REMOTE_DIR}"

    # get RCLONE_REMOTE_LIST
    get_rclone_remote_list

    # RCLONE_GLOBAL_FLAG
    get_env RCLONE_GLOBAL_FLAG
    RCLONE_GLOBAL_FLAG="${RCLONE_GLOBAL_FLAG:-""}"

    # BACKUP_KEEP_DAYS
    get_env BACKUP_KEEP_DAYS
    BACKUP_KEEP_DAYS="${BACKUP_KEEP_DAYS:-"0"}"
    if [[ ! "${BACKUP_KEEP_DAYS}" =~ ^[0-9]+$ ]]; then
        color red "BACKUP_KEEP_DAYS must be a number of days, e.g. 30, or 0 to keep all backups"
        exit 1
    fi

    # ZIP_ENABLE
    get_env ZIP_ENABLE
    if [[ "${ZIP_ENABLE^^}" == "FALSE" ]]; then
        ZIP_ENABLE="FALSE"
    else
        ZIP_ENABLE="TRUE"
    fi

    # ZIP_PASSWORD
    get_env ZIP_PASSWORD
    ZIP_PASSWORD="${ZIP_PASSWORD:-""}"

    # ZIP_TYPE
    get_env ZIP_TYPE
    if [[ "${ZIP_TYPE,,}" == "7z" ]]; then
        ZIP_TYPE="7z"
    else
        ZIP_TYPE="zip"
    fi

    # BACKUP_FILE_DATE_FORMAT
    # with the time by default, so a second backup the same day doesn't
    # replace the first; the old variables keep their date-only default
    get_env BACKUP_FILE_SUFFIX
    get_env BACKUP_FILE_DATE
    get_env BACKUP_FILE_DATE_SUFFIX
    if [[ -z "${BACKUP_FILE_SUFFIX}" && ( -n "${BACKUP_FILE_DATE}" || -n "${BACKUP_FILE_DATE_SUFFIX}" ) ]]; then
        BACKUP_FILE_SUFFIX="$(echo "${BACKUP_FILE_DATE:-"%Y%m%d"}${BACKUP_FILE_DATE_SUFFIX}" | sed 's/[^0-9a-zA-Z%_-]//g')"
    fi
    BACKUP_FILE_DATE_FORMAT="$(echo "${BACKUP_FILE_SUFFIX:-"%Y%m%d_%H%M%S"}" | sed 's/\///g')"

    # TIMEZONE (falls back to TZ, the usual container variable)
    get_env TIMEZONE
    get_env TZ
    TIMEZONE="${TIMEZONE:-"${TZ}"}"
    if [[ -n "${TIMEZONE}" && ! -f "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
        color red "TIMEZONE: unknown timezone \"${TIMEZONE}\", using UTC"
        TIMEZONE=""
    fi
    # TZ takes precedence over /etc/localtime, so keep both in step
    export TIMEZONE="${TIMEZONE:-"UTC"}"
    export TZ="${TIMEZONE}"

    init_actual_env
    init_last_backup_file

    color yellow "========================================"
    color yellow "CRON: ${CRON}"
    color yellow "HEALTHCHECK_MAX_HOURS: ${HEALTHCHECK_MAX_HOURS} (0 = off)"

    for RCLONE_REMOTE_X in "${RCLONE_REMOTE_LIST[@]}"
    do
        color yellow "RCLONE_REMOTE: ${RCLONE_REMOTE_X}"
    done

    # hide the values of flags such as --s3-secret-access-key
    color yellow "RCLONE_GLOBAL_FLAG: $(sed -E 's/(--[a-z0-9-]*(key|secret|pass|token)[a-z0-9-]*)(=|[[:space:]]+)[^[:space:]-][^[:space:]]*/\1\3***/g' <<< "${RCLONE_GLOBAL_FLAG}")"
    color yellow "ZIP_ENABLE: ${ZIP_ENABLE}"
    color yellow "ZIP_PASSWORD: ${#ZIP_PASSWORD} Chars"
    color yellow "ZIP_TYPE: ${ZIP_TYPE}"
    color yellow "BACKUP_FILE_DATE_FORMAT: ${BACKUP_FILE_DATE_FORMAT} (example \"[filename].$(date +"${BACKUP_FILE_DATE_FORMAT}").zip\")"
    color yellow "BACKUP_KEEP_DAYS: ${BACKUP_KEEP_DAYS}"

    color yellow "TIMEZONE: ${TIMEZONE}"

    # only say which pings are set, the URLs may contain tokens
    local PING_VAR
    for PING_VAR in PING_URL PING_URL_WHEN_START PING_URL_WHEN_SUCCESS PING_URL_WHEN_FAILURE
    do
        if [[ -n "${!PING_VAR}" ]]; then
            color yellow "${PING_VAR}: set"
        fi
    done

    if [[ "${#NOTIFICATION_URL_LIST[@]}" -gt 0 ]]; then
        local SERVICES=("${NOTIFICATION_URL_LIST[@]%%:*}")
        color yellow "NOTIFICATION_URLS: ${SERVICES[*]}, on ${NOTIFICATION_ON}"
    fi
    color yellow "========================================"
}
