#!/usr/bin/with-contenv bashio
# ESPHome Git Push: pushes the git history of /config/esphome (kept by the
# ESPHome Device Builder, one commit per save) to a private git repository
# (GitHub by default; GitLab, Forgejo, Gitea and others over SSH).
# - Every new Device Builder commit is pushed right away (inotify on .git/logs).
# - Every N minutes, changes made outside the Builder are committed and pushed.
# - secrets.yaml is pushed only as secrets.yaml.gpg (AES256, password in options).
# - Authentication: GitHub App device flow (approve a code once; tokens renew by
#   themselves) or a classic SSH deploy key.
# - Restore: on an empty /config/esphome, clones the repository back and
#   decrypts secrets.yaml.
# - A failed push is retried push_retries times. If every attempt fails: a
#   persistent notification, an esphome_git_push_failed event and, if enabled,
#   the configured message sent to the chosen notify services (once per failure
#   streak; cleared on the next successful push).

set +e
# Bash 5.2: keep '&' in texts literal when filling message templates.
shopt -u patsub_replacement 2>/dev/null

ESP_DIR=/homeassistant/esphome
SSH_DIR=/data/ssh
KEY="${SSH_DIR}/id_ed25519"
KNOWN="${SSH_DIR}/known_hosts"
TOKEN_FILE=/data/github_token.json
LOCK=/tmp/esphome_git_push.lock
NOTIF_ID=esphome_git_push_failure
AUTH_NOTIF_ID=esphome_git_push_auth
FAILING_FLAG=/data/failing

REPO_OPT="$(bashio::config 'repository')"
if [ "${REPO_OPT}" = "null" ]; then REPO_OPT=""; fi
BRANCH="$(bashio::config 'branch')"
INTERVAL="$(bashio::config 'interval_minutes')"
RETRIES="$(bashio::config 'push_retries')"
RETRY_DELAY="$(bashio::config 'retry_delay_seconds')"
PROVIDER="$(bashio::config 'provider' 'github')"
AUTH="$(bashio::config 'auth' 'github_app')"
# Public ESPHome Git Push GitHub App: default client ID and its install page.
DEFAULT_CLIENT_ID=Iv23liKLQWIKK4ZMEqeJ
CLIENT_ID="$(bashio::config 'github_app_client_id' "${DEFAULT_CLIENT_ID}")"
if [ "${CLIENT_ID}" = "${DEFAULT_CLIENT_ID}" ]; then
    INSTALL_URL="https://github.com/apps/esphome-git-push-for-ha/installations/new"
else
    INSTALL_URL="the install page of your GitHub App"
fi
SSH_HOST_KEY="$(bashio::config 'ssh_host_key' '')"
if [ "${SSH_HOST_KEY}" = "null" ]; then SSH_HOST_KEY=""; fi

provider_host() {
    case "$1" in
        github) echo github.com ;;
        gitlab) echo gitlab.com ;;
        codeberg) echo codeberg.org ;;
    esac
}

# Reads 'provider' and 'repository' into SSH_USER, SSH_HOST, SSH_PORT, SLUG, REPO
# and REMOTE. What cannot work is described in CONFIG_ERROR.
# - github, gitlab, codeberg: USER/REPOSITORY, or any clone URL of that service.
# - other: the SSH clone URL, git@host:path(.git) or ssh://git@host[:port]/path(.git).
parse_repository() {
    local expected url_host="" scheme="" name suggestion=other
    SSH_USER=git
    SSH_PORT=22
    CONFIG_ERROR=""
    SLUG="${REPO_OPT//[[:space:]]/}"
    expected="$(provider_host "${PROVIDER}")"

    if [[ "${SLUG}" =~ ^ssh://(([^@/]+)@)?([^@:/]+)(:([0-9]+))?/(.+)$ ]]; then
        scheme=ssh
        SSH_USER="${BASH_REMATCH[2]:-git}"
        url_host="${BASH_REMATCH[3],,}"
        SSH_PORT="${BASH_REMATCH[5]:-22}"
        SLUG="${BASH_REMATCH[6]}"
    elif [[ "${SLUG}" =~ ^https?://([^@/]+@)?([^/]+)/(.+)$ ]]; then
        scheme=https
        url_host="${BASH_REMATCH[2],,}"
        SLUG="${BASH_REMATCH[3]}"
    elif [[ "${SLUG}" =~ ^([^@/:]+)@([^@:/]+):(.+)$ ]]; then
        scheme=ssh
        SSH_USER="${BASH_REMATCH[1]}"
        url_host="${BASH_REMATCH[2],,}"
        SLUG="${BASH_REMATCH[3]}"
    fi
    SLUG="${SLUG#/}"
    SLUG="${SLUG%/}"
    SLUG="${SLUG%.git}"
    SSH_HOST="${expected:-${url_host}}"
    REPO="${SLUG}"
    if [ "${PROVIDER}" != "github" ]; then
        # Only GitHub has the app sign-in; everything else uses the SSH deploy key.
        AUTH=ssh
        REPO="${SSH_HOST}/${SLUG}"
    fi
    if [ "${AUTH}" = "ssh" ]; then
        REMOTE="ssh://${SSH_USER}@${SSH_HOST}:${SSH_PORT}/${SLUG}.git"
    else
        REMOTE="https://github.com/${SLUG}.git"
    fi

    if [ -z "${REPO_OPT}" ]; then
        if [ -n "${expected}" ]; then
            CONFIG_ERROR="'repository' is empty. Enter it as USER/REPOSITORY, for example myname/esphome-configs."
        else
            CONFIG_ERROR="'repository' is empty. Enter the SSH clone URL, for example ssh://git@git.example.com/USER/REPOSITORY.git"
        fi
    elif [ -n "${expected}" ] && [ -n "${url_host}" ] && [ "${url_host}" != "${expected}" ]; then
        for name in github gitlab codeberg; do
            if [ "$(provider_host "${name}")" = "${url_host}" ]; then suggestion="${name}"; fi
        done
        CONFIG_ERROR="'provider' is ${PROVIDER}, but 'repository' is on ${url_host}. Set 'provider' to ${suggestion}, or enter a ${expected} repository."
    elif [ -z "${expected}" ] && [ "${scheme}" != "ssh" ]; then
        CONFIG_ERROR="With 'provider' set to other, 'repository' must be the SSH clone URL, for example ssh://git@git.example.com/USER/REPOSITORY.git (copy it from the SSH clone button of the repository)."
    elif [ "${PROVIDER}" = "github" ] || [ "${PROVIDER}" = "codeberg" ]; then
        if [[ ! "${SLUG}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
            CONFIG_ERROR="'${REPO_OPT}' is not a ${expected} repository. Enter it as USER/REPOSITORY, for example myname/esphome-configs."
        fi
    elif [ "${PROVIDER}" = "gitlab" ]; then
        if [[ ! "${SLUG}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ ]] || [[ "${SLUG}" == */-/* ]]; then
            CONFIG_ERROR="'${REPO_OPT}' is not a ${expected} repository. Enter it as USER/REPOSITORY or GROUP/SUBGROUP/REPOSITORY."
        fi
    fi
}
parse_repository

git_esp() {
    git -c safe.directory='*' -c core.fileMode=false -C "${ESP_DIR}" "$@"
}

# POST to the Home Assistant Core API through the Supervisor proxy.
ha_api() {
    curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST \
        -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" \
        -H "Content-Type: application/json" \
        -d @- "http://supervisor/core/api/$1"
}

# Replace {placeholders} in a user template. Args: text, then name=value pairs.
fill_template() {
    local text="$1" pair
    shift
    text="${text//\{repository\}/${REPO}}"
    for pair in "$@"; do
        text="${text//\{${pair%%=*}\}/${pair#*=}}"
    done
    printf '%s' "${text}"
}

persistent_notification() {
    jq -n --arg t "$2" --arg m "$3" --arg id "$1" \
        '{title: $t, message: $m, notification_id: $id}' \
        | ha_api services/persistent_notification/create > /dev/null
}

dismiss_notification() {
    jq -n --arg id "$1" '{notification_id: $id}' \
        | ha_api services/persistent_notification/dismiss > /dev/null
}

# Send title/message to every service in notify_services (scripts started without waiting).
notify_devices() {
    local title="$1" message="$2" service code
    for service in $(bashio::config 'notify_services'); do
        if [[ "${service}" != *.* ]]; then
            bashio::log.warning "Ignoring notify service '${service}': use domain.service, e.g. notify.mobile_app_my_phone"
            continue
        fi
        if [ "${service%%.*}" = "script" ]; then
            code="$(jq -n --arg e "${service}" --arg t "${title}" --arg m "${message}" \
                '{entity_id: $e, variables: {title: $t, message: $m}}' \
                | ha_api services/script/turn_on)"
        else
            code="$(jq -n --arg t "${title}" --arg m "${message}" '{title: $t, message: $m}' \
                | ha_api "services/${service%%.*}/${service#*.}")"
        fi
        if [ "${code}" = "200" ]; then
            bashio::log.info "Notice sent via ${service}."
        else
            bashio::log.error "Could not call ${service} (HTTP ${code})."
        fi
    done
}

report_failure() {
    local error="$1" attempts="$2" title message
    title="$(fill_template "$(bashio::config 'failure_title')" "error=${error}" "attempts=${attempts}")"
    message="$(fill_template "$(bashio::config 'failure_message')" "error=${error}" "attempts=${attempts}")"
    persistent_notification "${NOTIF_ID}" "${title}" "${message}"
    jq -n --arg e "${error}" --arg r "${REPO}" --argjson a "${attempts}" \
        '{error: $e, repository: $r, attempts: $a}' \
        | ha_api events/esphome_git_push_failed > /dev/null
    # Device notifications: only once per failure streak.
    if [ -f "${FAILING_FLAG}" ]; then return 0; fi
    touch "${FAILING_FLAG}"
    if bashio::config.true 'notify_on_failure'; then notify_devices "${title}" "${message}"; fi
}

# A problem other than a failed push. Each one has its own name ($1), so it stays
# visible until that problem is solved, even if pushes work in the meantime.
report_problem() {
    local name="$1" title="ESPHome Git Push: $2" message="$3"
    bashio::log.error "${message}"
    persistent_notification "esphome_git_push_${name}" "${title}" "${message}"
    # Device notifications: only when the problem is new.
    if [ "$(cat "/data/problem_${name}" 2>/dev/null)" = "${message}" ]; then return 0; fi
    printf '%s' "${message}" > "/data/problem_${name}"
    if bashio::config.true 'notify_on_failure'; then notify_devices "${title}" "${message}"; fi
}

clear_problem() {
    if [ -f "/data/problem_$1" ]; then
        rm -f "/data/problem_$1"
        dismiss_notification "esphome_git_push_$1"
    fi
}

# A setting that cannot work. Do not exit: the watchdog restarts an app after any
# stop, also a clean one. Stay up without doing anything until the user restarts the
# app, and repeat the notice because Home Assistant forgets it when it restarts.
config_failure() {
    trap 'exit 0' TERM INT
    while true; do
        report_problem config "check the configuration" "$1"
        bashio::log.fatal "Nothing is pushed until this is fixed. Correct the setting, save it and restart the app."
        sleep 3600 &
        wait $!
    done
}

# Where to add the deploy key.
deploy_key_page() {
    case "${SSH_HOST}" in
        github.com) echo "https://github.com/${SLUG}/settings/keys/new" ;;
        gitlab.com) echo "https://gitlab.com/${SLUG}/-/settings/repository" ;;
        codeberg.org) echo "https://codeberg.org/${SLUG}/settings/keys" ;;
        *) echo "the deploy keys page in the settings of ${REPO}" ;;
    esac
}

# Says in plain words what an error of git or ssh means. Nothing if unknown.
explain_error() {
    local key_hint
    if [ "${AUTH}" = "ssh" ]; then
        key_hint="Add this public key as a deploy key WITH WRITE ACCESS at $(deploy_key_page) : $(cat "${KEY}.pub")"
    fi
    case "$1" in
        *"Host key verification failed"*)
            echo "${SSH_HOST} did not show the expected host key. If the server's key was changed on purpose, update 'ssh_host_key'. If not, do not trust this connection." ;;
        *"Could not resolve host"*|*"Name or service not known"*|*"Name does not resolve"*)
            echo "The name of the git server could not be found (DNS). Check 'repository' and the DNS server Home Assistant uses." ;;
        *"Connection refused"*|*"Connection timed out"*|*"Operation timed out"*|*"Network is unreachable"*|*"No route to host"*|*"Host is unreachable"*)
            echo "The git server could not be reached. Check that it is running and that a firewall does not block Home Assistant." ;;
        *"Permission denied (publickey"*)
            if [ "${AUTH}" = "ssh" ]; then echo "${SSH_HOST} does not know the key of this app yet. ${key_hint}"; fi ;;
        *"read only"*|*"read-only"*|*"write access"*|*"not authorized to write"*|*"not allowed to push"*)
            if [ "${AUTH}" = "ssh" ]; then echo "The deploy key may not write to ${REPO}. ${key_hint}"; fi ;;
        *"non-fast-forward"*|*"fetch first"*|*"[rejected]"*)
            echo "${REPO} (${BRANCH}) has commits that are not in Home Assistant. The app never overwrites them. Use an empty repository or another 'branch'." ;;
        *"not found"*|*"Cannot find repository"*|*"does not exist"*|*"could not be found"*)
            if [ "${AUTH}" = "ssh" ]; then echo "${REPO} does not exist, or the key of this app has no access to it. Check 'repository'. ${key_hint}"; fi ;;
    esac
}

clear_failure() {
    if [ -f "${FAILING_FLAG}" ]; then
        rm -f "${FAILING_FLAG}"
        dismiss_notification "${NOTIF_ID}"
        bashio::log.info "Push working again."
    fi
}

# ---------- GitHub App device flow ----------

save_token() {
    # $1 = JSON answer from GitHub. Expiry times are stored as epoch seconds (0 = never).
    local now
    now="$(date +%s)"
    echo "$1" | jq --argjson now "${now}" '{
        access_token,
        refresh_token: (.refresh_token // ""),
        expires_at: (if .expires_in then $now + .expires_in else 0 end),
        refresh_expires_at: (if .refresh_token_expires_in then $now + .refresh_token_expires_in else 0 end)
    }' > "${TOKEN_FILE}.tmp" && mv "${TOKEN_FILE}.tmp" "${TOKEN_FILE}"
    chmod 600 "${TOKEN_FILE}"
}

APPROVAL_TITLE="ESPHome Git Push: approve GitHub access"
APPROVAL_MESSAGE="Open {url} and enter the code {code} to let ESPHome Git Push access {repository}. The code is valid for 15 minutes. First time? Install the GitHub App on the repository: {install_url}"

device_flow() {
    local answer device_code user_code uri interval expires_in deadline poll error title message
    while true; do
        answer="$(curl -s -m 30 -X POST -H 'Accept: application/json' \
            -d "client_id=${CLIENT_ID}" https://github.com/login/device/code)"
        device_code="$(echo "${answer}" | jq -r '.device_code // empty')"
        if [ -z "${device_code}" ]; then
            bashio::log.error "GitHub did not start the authorization (check github_app_client_id): ${answer}"
            sleep 300
            continue
        fi
        user_code="$(echo "${answer}" | jq -r .user_code)"
        uri="$(echo "${answer}" | jq -r .verification_uri)"
        interval="$(echo "${answer}" | jq -r '.interval // 5')"
        expires_in="$(echo "${answer}" | jq -r '.expires_in // 900')"
        deadline=$(( $(date +%s) + expires_in ))

        title="$(fill_template "$(bashio::config 'approval_title' "${APPROVAL_TITLE}")" "code=${user_code}" "url=${uri}" "install_url=${INSTALL_URL}")"
        message="$(fill_template "$(bashio::config 'approval_message' "${APPROVAL_MESSAGE}")" "code=${user_code}" "url=${uri}" "install_url=${INSTALL_URL}")"
        bashio::log.info "GitHub authorization needed: open ${uri} and enter the code ${user_code}"
        persistent_notification "${AUTH_NOTIF_ID}" "${title}" "${message}"
        notify_devices "${title}" "${message}"

        while [ "$(date +%s)" -lt "${deadline}" ]; do
            sleep "${interval}"
            poll="$(curl -s -m 30 -X POST -H 'Accept: application/json' \
                -d "client_id=${CLIENT_ID}" -d "device_code=${device_code}" \
                -d "grant_type=urn:ietf:params:oauth:grant-type:device_code" \
                https://github.com/login/oauth/access_token)"
            if echo "${poll}" | jq -e '.access_token' > /dev/null 2>&1; then
                save_token "${poll}"
                dismiss_notification "${AUTH_NOTIF_ID}"
                bashio::log.info "GitHub access approved."
                return 0
            fi
            error="$(echo "${poll}" | jq -r '.error // "unknown"')"
            case "${error}" in
                authorization_pending) ;;
                slow_down) interval=$((interval + 5)) ;;
                expired_token) break ;;
                access_denied)
                    bashio::log.warning "GitHub access was denied; asking again in 10 minutes."
                    sleep 600
                    break ;;
                *)
                    bashio::log.error "GitHub authorization error: ${error}"
                    sleep 60
                    break ;;
            esac
        done
        bashio::log.info "Authorization code expired; requesting a new one."
    done
}

refresh_token() {
    local refresh answer
    refresh="$(jq -r '.refresh_token' "${TOKEN_FILE}")"
    answer="$(curl -s -m 30 -X POST -H 'Accept: application/json' \
        -d "client_id=${CLIENT_ID}" -d "grant_type=refresh_token" -d "refresh_token=${refresh}" \
        https://github.com/login/oauth/access_token)"
    if echo "${answer}" | jq -e '.access_token' > /dev/null 2>&1; then
        save_token "${answer}"
        return 0
    fi
    bashio::log.warning "Could not renew the GitHub access: $(echo "${answer}" | jq -r '.error // "unknown"')"
    return 1
}

# Prints a valid access token, renewing or re-authorizing when needed.
github_token() {
    local now expires refresh_expires
    now="$(date +%s)"
    if [ -f "${TOKEN_FILE}" ]; then
        expires="$(jq -r '.expires_at' "${TOKEN_FILE}")"
        refresh_expires="$(jq -r '.refresh_expires_at' "${TOKEN_FILE}")"
        if [ "${expires}" -eq 0 ] || [ "${now}" -lt $((expires - 300)) ]; then
            jq -r '.access_token' "${TOKEN_FILE}"
            return 0
        fi
        if [ -n "$(jq -r '.refresh_token' "${TOKEN_FILE}")" ] \
            && { [ "${refresh_expires}" -eq 0 ] || [ "${now}" -lt "${refresh_expires}" ]; } \
            && refresh_token >&2; then
            jq -r '.access_token' "${TOKEN_FILE}"
            return 0
        fi
        rm -f "${TOKEN_FILE}"
    fi
    device_flow >&2
    jq -r '.access_token' "${TOKEN_FILE}"
}

# Runs git against the remote with the right credentials. Args: git arguments.
git_remote() {
    if [ "${AUTH}" = "ssh" ]; then
        timeout 120 git -c safe.directory='*' -c core.fileMode=false "$@"
    else
        local token header
        token="$(github_token)"
        header="Authorization: Basic $(printf 'x-access-token:%s' "${token}" | base64 | tr -d '\n')"
        timeout 120 git -c safe.directory='*' -c core.fileMode=false \
            -c credential.helper= -c "http.https://github.com/.extraHeader=${header}" "$@"
    fi
}

# ---------- SSH (alternative) ----------

# Published host keys of the public services, pinned. Any other host needs ssh_host_key.
builtin_host_key() {
    case "$1" in
        # https://api.github.com/meta
        github.com) echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" ;;
        # https://docs.gitlab.com/user/gitlab_com/#ssh-known_hosts-entries
        gitlab.com) echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAfuCHKVTjquxvt6CM6tdG4SLp1Btn/nOeHHE5UOzRdf" ;;
        # https://docs.codeberg.org/security/ssh-fingerprint/
        codeberg.org) echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIVIC02vnjFyL+I4RHfvIGNtOgJMe769VTF1VR4EB3ZB" ;;
    esac
}

setup_ssh() {
    local host_key offered type known_name="${SSH_HOST}"
    mkdir -p "${SSH_DIR}"
    chmod 700 "${SSH_DIR}"
    if [ ! -f "${KEY}" ]; then
        bashio::log.info "Generating the app SSH key (one time only)."
        ssh-keygen -q -t ed25519 -N "" -C "esphome-git-push@homeassistant" -f "${KEY}"
    fi
    # The host is always verified: key from the options (bare, or a whole
    # known_hosts / ssh-keyscan line) or built in. Never trusted on first use.
    host_key="${SSH_HOST_KEY:-$(builtin_host_key "${SSH_HOST}")}"
    if [[ "${host_key}" =~ (ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+)[[:space:]]+([A-Za-z0-9+/=]+) ]]; then
        host_key="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
    else
        host_key=""
    fi
    if [ -z "${host_key}" ] || ! ssh-keygen -lf - <<< "${host_key}" > /dev/null 2>&1; then
        # Show the key the server offers, for the user to compare and paste.
        for type in ed25519 ecdsa rsa; do
            offered="$(ssh-keyscan -T 10 -p "${SSH_PORT}" -t "${type}" "${SSH_HOST}" 2>/dev/null | grep -v '^#' | head -n1 | cut -d' ' -f2,3)"
            if [ -n "${offered}" ]; then break; fi
        done
        if [ -n "${offered}" ]; then
            config_failure "'ssh_host_key' is $([ -n "${SSH_HOST_KEY}" ] && echo "not a valid key" || echo "missing") (turn on 'Show unused optional configuration options' to see it). ${SSH_HOST} offers this key: ${offered} - fingerprint $(ssh-keygen -lf - <<< "${offered}" | cut -d' ' -f2). Compare it with the key on the server, then paste it into 'ssh_host_key'."
        fi
        config_failure "'ssh_host_key' is missing or not valid, and ${SSH_HOST} port ${SSH_PORT} did not answer, so its key cannot be shown here. Check the address in 'repository' and that Home Assistant can reach the server. From another computer, this command shows the key: ssh-keyscan -p ${SSH_PORT} -t ed25519 ${SSH_HOST}"
    fi
    if [ "${SSH_PORT}" != "22" ]; then known_name="[${SSH_HOST}]:${SSH_PORT}"; fi
    echo "${known_name} ${host_key}" > "${KNOWN}"
    export GIT_SSH_COMMAND="ssh -i ${KEY} -o IdentitiesOnly=yes -o UserKnownHostsFile=${KNOWN} -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=2"
    bashio::log.info "App public key (deploy key with write access): $(cat "${KEY}.pub")"
}

# Checks the repository before the first push and waits until it can be written to,
# so adding the deploy key is enough and the app needs no restart.
wait_for_access() {
    local output reason last="" count=0 waited=0
    while true; do
        # A dry run opens the repository for writing but changes nothing.
        if git_esp rev-parse -q --verify HEAD > /dev/null 2>&1; then
            output="$(git_remote -C "${ESP_DIR}" push --dry-run "${REMOTE}" "HEAD:refs/heads/${BRANCH}" 2>&1)" && break
        else
            output="$(git_remote ls-remote "${REMOTE}" 2>&1)" && break
        fi
        reason="$(explain_error "${output}")"
        # Repeat the message when it changes, and now and then while it stays the same.
        if [ "${output}" != "${last}" ] || [ $((count % 20)) -eq 0 ]; then report_problem access "no access to the repository" "${reason:-Could not open ${REPO}: ${output}} (The app checks again by itself, no restart needed.)"; fi
        last="${output}"
        count=$((count + 1))
        if [ "${waited}" -lt 1800 ]; then
            sleep 30
            waited=$((waited + 30))
        else
            sleep 300
        fi
    done
    clear_problem access
    bashio::log.info "Access to ${REPO} confirmed."
}

# ---------- repository content ----------

secrets_password() {
    local password
    password="$(bashio::config 'secrets_password')"
    if [ "${password}" = "null" ]; then password=""; fi
    printf '%s' "${password}"
}

secrets_fingerprint() {
    { cat "${ESP_DIR}/secrets.yaml"; secrets_password; } | sha256sum | cut -d' ' -f1
}

encrypt_secrets() {
    local source="${ESP_DIR}/secrets.yaml" target="${ESP_DIR}/secrets.yaml.gpg" current saved=""
    if [ ! -f "${source}" ]; then return 0; fi
    if [ -z "$(secrets_password)" ]; then
        bashio::log.warning "secrets_password is empty: secrets.yaml will NOT be pushed."
        # Said once: leaving secrets out can be a choice, but not one to discover after a crash.
        if [ ! -f /data/secrets_notice ]; then
            touch /data/secrets_notice
            persistent_notification esphome_git_push_secrets "ESPHome Git Push: secrets.yaml is not backed up" \
                "'secrets_password' is empty, so secrets.yaml is left out of the backup. Set a password to include it encrypted, or dismiss this notice."
        fi
        return 0
    fi
    if [ -f /data/secrets_notice ]; then
        rm -f /data/secrets_notice
        dismiss_notification esphome_git_push_secrets
    fi
    # Fingerprint of content + password: changing either one re-encrypts.
    current="$(secrets_fingerprint)"
    if [ -f /data/secrets.sha256 ]; then saved="$(cat /data/secrets.sha256)"; fi
    if [ "${current}" != "${saved}" ] || [ ! -f "${target}" ]; then
        if secrets_password | gpg --batch --yes --quiet --pinentry-mode loopback \
            --passphrase-fd 0 --symmetric --cipher-algo AES256 -o "${target}" "${source}"; then
            echo "${current}" > /data/secrets.sha256
            bashio::log.info "secrets.yaml encrypted to secrets.yaml.gpg."
            clear_problem encrypt
        else
            report_problem encrypt "secrets.yaml is not backed up" "secrets.yaml could not be encrypted, so the backup does not have its latest version. See the app log."
        fi
    fi
}

# Same never-commit list the Device Builder keeps (machine state, keys, build
# output) plus the plain secrets file. Restored or hand-made repositories don't
# have the Builder's block yet, and the safety commit uses "git add -A".
ensure_excludes() {
    local file="${ESP_DIR}/.git/info/exclude" marker="# >>> ESPHome Git Push (managed) >>>"
    mkdir -p "${ESP_DIR}/.git/info"
    if grep -qF "${marker}" "${file}" 2>/dev/null; then return 0; fi
    printf '\n%s\n.esphome/\n.device-builder*\n.receiver_peers.json\n.offloader_pairings.json\n.DS_Store\nsecrets.yaml\nsecrets.yml\n# <<< ESPHome Git Push (managed) <<<\n' \
        "${marker}" >> "${file}"
}

safety_commit() {
    local output
    if [ -f "${ESP_DIR}/.git/index.lock" ]; then
        if [ -n "$(find "${ESP_DIR}/.git/index.lock" -mmin +10 2>/dev/null)" ]; then
            report_problem commit "changes are not recorded" "A leftover lock file blocks the git repository of ESPHome, so new changes are not recorded. If no ESPHome job is running, delete ${ESP_DIR/homeassistant/config}/.git/index.lock"
        else
            bashio::log.info "Device Builder is using the repository right now; retrying next cycle."
        fi
        return 0
    fi
    encrypt_secrets
    if ! output="$(git_esp add -A -- . 2>&1)"; then
        report_problem commit "changes are not recorded" "Changes made outside the Device Builder could not be recorded: ${output}"
        return 0
    fi
    if ! git_esp diff --cached --quiet; then
        if ! output="$(git_esp -c user.name="ESPHome Git Push" -c user.email="esphome-git-push@homeassistant.local" \
            -c commit.gpgsign=false commit --no-verify -q \
            -m "Automatic backup: changes made outside the Device Builder" 2>&1)"; then
            report_problem commit "changes are not recorded" "Changes made outside the Device Builder could not be recorded: ${output}"
            return 0
        fi
        bashio::log.info "Safety commit recorded."
    fi
    clear_problem commit
}

push() {
    local output attempt total=$((RETRIES + 1)) token="" commit remote_commit reason
    commit="$(git_esp rev-parse HEAD)"
    for attempt in $(seq 1 "${total}"); do
        if output="$(git_remote -C "${ESP_DIR}" push "${REMOTE}" "${commit}:refs/heads/${BRANCH}" 2>&1)"; then
            # Read back: it only counts as pushed if the server really has this commit.
            remote_commit="$(git_remote ls-remote "${REMOTE}" "refs/heads/${BRANCH}" 2>/dev/null | cut -f1)"
            if [ "${remote_commit}" = "${commit}" ]; then
                bashio::log.info "Pushed to ${REPO} (${BRANCH}) and verified: $(git_esp log -1 --format='%h %s' "${commit}")"
                clear_failure
                return 0
            fi
            output="The push reported success, but ${REPO} (${BRANCH}) has commit '${remote_commit:-none}' instead of ${commit}."
        fi
        if [ "${AUTH}" != "ssh" ] && [ -f "${TOKEN_FILE}" ]; then
            token="$(jq -r '.access_token' "${TOKEN_FILE}")"
            output="${output//${token}/***}"
            # A revoked or invalid token: drop it so the next attempt asks for approval again.
            if [[ "${output}" == *"Authentication failed"* || "${output}" == *"Invalid username or token"* ]]; then
                rm -f "${TOKEN_FILE}"
            fi
        fi
        bashio::log.warning "Push attempt ${attempt}/${total} failed: ${output}"
        if [ "${attempt}" -lt "${total}" ]; then sleep "${RETRY_DELAY}"; fi
    done
    bashio::log.error "Push failed after ${total} attempts."
    if [ "${AUTH}" != "ssh" ] && [[ "${output}" == *"Write access to repository not granted"* || "${output}" == *"Repository not found"* ]]; then
        output="The GitHub App has no access to ${REPO}. Install it on this repository: ${INSTALL_URL} (GitHub said: ${output})"
    fi
    reason="$(explain_error "${output}")"
    if [ -n "${reason}" ]; then
        bashio::log.error "${reason}"
        output="${reason} (${output})"
    fi
    report_failure "${output}" "${total}"
}

# Restore only when the folder has no repository and no YAML at all.
restore_if_empty() {
    local tmp=/tmp/esphome_restore count password found
    if ! bashio::config.true 'restore_if_empty'; then return 0; fi
    if [ -z "${REPO}" ] || [ -d "${ESP_DIR}/.git" ]; then return 0; fi
    if compgen -G "${ESP_DIR}/*.yaml" > /dev/null || compgen -G "${ESP_DIR}/*.yml" > /dev/null; then
        return 0
    fi
    if ! found="$(git_remote ls-remote "${REMOTE}" "refs/heads/${BRANCH}" 2>&1)"; then
        report_problem restore "restore failed" "Could not check ${REPO} for a backup to restore: $(explain_error "${found}") ${found}"
        return 1
    fi
    clear_problem restore
    if [[ "${found}" != *refs/heads/* ]]; then
        bashio::log.info "${REPO} has no '${BRANCH}' branch yet: nothing to restore."
        return 0
    fi
    bashio::log.info "${ESP_DIR} is empty: restoring from ${REPO} (${BRANCH})."
    rm -rf "${tmp}"
    if ! git_remote clone -q --branch "${BRANCH}" "${REMOTE}" "${tmp}" > /dev/null 2>&1; then
        bashio::log.error "Restore failed: could not clone ${REPO}."
        persistent_notification "${NOTIF_ID}" "ESPHome Git Push: restore failed" \
            "Could not clone ${REPO} into ${ESP_DIR}. See the app log."
        return 1
    fi
    # The clone authenticated with a header; the remote URL kept in .git/config has no credentials.
    mkdir -p "${ESP_DIR}"
    cp -a "${tmp}/." "${ESP_DIR}/"
    rm -rf "${tmp}"
    count="$(git_esp ls-files | wc -l)"
    password="$(secrets_password)"
    if [ -f "${ESP_DIR}/secrets.yaml.gpg" ] && [ -n "${password}" ]; then
        if printf '%s' "${password}" | gpg --batch --yes --quiet --pinentry-mode loopback \
            --passphrase-fd 0 --decrypt -o "${ESP_DIR}/secrets.yaml" "${ESP_DIR}/secrets.yaml.gpg"; then
            secrets_fingerprint > /data/secrets.sha256
            bashio::log.info "secrets.yaml decrypted."
        else
            bashio::log.error "Could not decrypt secrets.yaml.gpg: wrong secrets_password?"
            persistent_notification "${NOTIF_ID}" "ESPHome Git Push: secrets not restored" \
                "The ESPHome files were restored, but secrets.yaml.gpg could not be decrypted. Check secrets_password."
        fi
    fi
    bashio::log.info "Restored ${count} files from ${REPO}."
    persistent_notification "esphome_git_push_restore" "ESPHome Git Push: configs restored" \
        "${count} files restored from ${REPO} into ${ESP_DIR}, with the full history."
}

cycle() {
    (
        flock 9
        if [ "$1" = "safety" ]; then safety_commit; fi
        push
    ) 9>"${LOCK}"
}

# ---- start ----
if [ -n "${CONFIG_ERROR}" ]; then config_failure "${CONFIG_ERROR}"; fi
if [ "${AUTH}" = "ssh" ]; then
    setup_ssh
    clear_problem config
    wait_for_access
else
    clear_problem config
    github_token > /dev/null
fi

until [ -d "${ESP_DIR}/.git" ]; do
    restore_if_empty
    if [ -d "${ESP_DIR}/.git" ]; then break; fi
    report_problem history "nothing to back up yet" "ESPHome has no version history yet, so there is nothing to push. In the ESPHome Device Builder, check that 'Save version history' is on and save a device. The app checks again by itself."
    sleep 60
done
clear_problem history

ensure_excludes
cycle safety

# Periodic safety net.
(
    while true; do
        sleep $((INTERVAL * 60))
        cycle safety
    done
) &

# Immediate push on every Device Builder commit (logs/HEAD gets one line per commit).
inotifywait -m -q -e close_write,moved_to,modify --format '%f' "${ESP_DIR}/.git/logs" | while read -r file; do
    if [ "${file}" != "HEAD" ]; then continue; fi
    sleep 15
    # One save fires several events (modify + close_write): drop the ones queued
    # during the wait so a burst of events becomes a single push.
    while read -r -t 1 _; do :; done
    cycle push
done

# Only reached if inotifywait ended. Exit with an error so the watchdog starts the app again.
bashio::log.fatal "Stopped watching ${ESP_DIR} for new commits."
exit 1
