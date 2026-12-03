#!/bin/bash

# Install and configure the CrowdStrike Falcon sensor from an Intune PKG
# installer script. Intune runs scripts as root.
#
# Before packaging, set CLIENT_ID and CLIENT_SECRET below.

# CrowdStrike API configuration.
CLIENT_ID="REPLACE_WITH_CROWDSTRIKE_CLIENT_ID"
CLIENT_SECRET="REPLACE_WITH_CROWDSTRIKE_CLIENT_SECRET"
BASE_URL="https://api.us-2.crowdstrike.com"

# Set to "true" to uninstall Falcon instead of installing it.
UNINSTALL_MODE="false"

# Optional CrowdStrike sensor installation token. Leave empty when not required.
CS_INSTALL_TOKEN=""

# Optional. In uninstall mode, a blank value causes the script to request a
# device-specific token through the Falcon API. Never log or output this value.
CS_MAINTENANCE_TOKEN=""

# Persistent diagnostics are kept locally for Intune support investigations.
# The script also writes a short error message to stdout/stderr and exits
# non-zero so Intune can mark a failed installation.
LOG_DIR="/Library/Logs/Intune/FalconSensor"
LOG_FILE="${LOG_DIR}/install.log"
ERROR_CACHE="${LOG_DIR}/last-error.txt"

# Use a restrictive umask for temporary files containing credentials or API
# responses. Log files are explicitly made readable by all users below.
umask 077
WORK_DIR=""

cleanup() {
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        /bin/rm -rf "${WORK_DIR}"
    fi
}
trap cleanup EXIT

log_message() {
    local level="$1"
    local message="$2"
    local timestamp

    timestamp="$(/bin/date '+%Y-%m-%d %H:%M:%S%z')"
    /usr/bin/printf '%s [%s] %s\n' "${timestamp}" "${level}" "${message}" >> "${LOG_FILE}"
}

cache_error() {
    local message="$1"
    local temporary_error="${ERROR_CACHE}.tmp"

    # Replace the cached message atomically so it is never left partially
    # written if the process is interrupted.
    if /usr/bin/printf '%s\n' "${message}" > "${temporary_error}"; then
        if /bin/chmod 644 "${temporary_error}" 2>/dev/null &&
            /bin/mv -f "${temporary_error}" "${ERROR_CACHE}" 2>/dev/null; then
            return
        fi
        log_message "WARN" "Could not update the cached error report."
    fi
}

fail() {
    local message="$1"
    local exit_code="$2"

    log_message "ERROR" "${message}"
    cache_error "${message}"
    /usr/bin/printf 'ERROR: %s\n' "${message}" >&2
    exit "${exit_code}"
}

# Intune's PKG installer must run as root to install and configure the sensor.
if [[ "${EUID}" -ne 0 ]]; then
    /usr/bin/printf 'ERROR: Run this installer as root (Intune PKG installs do this automatically).\n' >&2
    exit 1
fi

# Create the log directory and its parent. These contain no credentials or API
# responses, so make them traversable/readable by all users for support access.
if ! /bin/mkdir -p "${LOG_DIR}" ||
    ! /bin/chmod 755 "/Library/Logs/Intune" ||
    ! /bin/chmod 755 "${LOG_DIR}"; then
    /usr/bin/printf 'ERROR: Could not create the Falcon installer log directory.\n' >&2
    exit 1
fi
/usr/bin/touch "${LOG_FILE}" || {
    /usr/bin/printf 'ERROR: Could not create the Falcon installer log file.\n' >&2
    exit 1
}
/bin/chmod 644 "${LOG_FILE}" || {
    /usr/bin/printf 'ERROR: Could not secure the Falcon installer log file.\n' >&2
    exit 1
}

# Keep the Falcon executable path available for either installation mode.
FALCONCTL="/Applications/Falcon.app/Contents/Resources/falconctl"
CURL="/usr/bin/curl"
PLUTIL="/usr/bin/plutil"

# Make an API request and classify common authorization failures separately.
# Response bodies are written only to private temporary files.
api_request() {
    local description="$1"
    local response_file="$2"
    shift 2
    local http_status

    if ! http_status="$("${CURL}" --silent --show-error \
        --connect-timeout 20 --max-time 180 \
        --output "${response_file}" --write-out '%{http_code}' \
        "$@" 2>/dev/null)"; then
        fail "${description}: network or TLS request failed." 10
    fi

    case "${http_status}" in
        2[0-9][0-9])
            ;;
        401)
            fail "${description}: CrowdStrike rejected API authentication (HTTP 401); verify the API credentials." 10
            ;;
        403)
            fail "${description}: permission denied by CrowdStrike (HTTP 403); grant the API client the required permission for this operation." 10
            ;;
        *)
            fail "${description}: CrowdStrike API returned HTTP ${http_status}." 10
            ;;
    esac
}

# Extract a required scalar from JSON. The extractor also rejects malformed
# JSON without converting it to a plist, which may reject valid null fields.
json_value() {
    local response_file="$1"
    local json_path="$2"
    local description="$3"

    if ! JSON_VALUE="$("${PLUTIL}" -extract "${json_path}" raw -o - "${response_file}" 2>/dev/null)" || [[ -z "${JSON_VALUE}" ]]; then
        fail "${description}: response was invalid or required data was missing." 10
    fi
}

# Accept only explicit boolean values so a typo cannot unexpectedly select
# installation when the operator intended to uninstall (or vice versa).
case "${UNINSTALL_MODE}" in
    true|false) ;;
    *) fail "UNINSTALL_MODE must be set to either true or false." 1 ;;
esac

# In uninstall mode, use Falcon's own uninstaller and remove only this script's
# known log files and directories. Never recursively delete unrelated paths.
if [[ "${UNINSTALL_MODE}" == "true" ]]; then
    if [[ -x "${FALCONCTL}" ]]; then
        log_message "INFO" "Starting CrowdStrike Falcon sensor uninstall."

        UNINSTALL_TOKEN="${CS_MAINTENANCE_TOKEN}"
        if [[ -z "${UNINSTALL_TOKEN}" ]]; then
            # A device-specific token can be revealed through the Falcon API.
            # The AID comes from local sensor metadata and is never logged.
            if [[ -z "${CLIENT_ID}" || "${CLIENT_ID}" == REPLACE_* ||
                -z "${CLIENT_SECRET}" || "${CLIENT_SECRET}" == REPLACE_* ]]; then
                fail "Cannot retrieve the Falcon uninstall token: API credentials are not configured." 1
            fi
            if [[ ! "${BASE_URL}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]]; then
                fail "Cannot retrieve the Falcon uninstall token: API base URL is invalid." 1
            fi
            for required_tool in "${CURL}" "${PLUTIL}"; do
                if [[ ! -x "${required_tool}" ]]; then
                    fail "Cannot retrieve the Falcon uninstall token: required tool is unavailable (${required_tool})." 1
                fi
            done

            DEVICE_AID="$("${FALCONCTL}" stats agent_info 2>/dev/null | /usr/bin/awk -F: '
                tolower($1) ~ /^[[:space:]]*(aid|agent[_ ]?id)[[:space:]]*$/ {
                    sub(/^[[:space:]]*/, "", $2)
                    sub(/[[:space:]]*$/, "", $2)
                    print $2
                    exit
                }')"
            if [[ ! "${DEVICE_AID}" =~ ^[A-Fa-f0-9-]{32,36}$ ]]; then
                fail "Cannot retrieve the Falcon uninstall token: the sensor AID could not be read from local sensor metadata." 30
            fi

            WORK_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/falcon-intune.XXXXXX")" || \
                fail "Cannot retrieve the Falcon uninstall token: could not create a secure temporary directory." 1
            /bin/chmod 700 "${WORK_DIR}" || fail "Could not secure the temporary directory." 1
            CLIENT_ID_FILE="${WORK_DIR}/client_id"
            CLIENT_SECRET_FILE="${WORK_DIR}/client_secret"
            TOKEN_RESPONSE="${WORK_DIR}/token.json"
            AUTH_HEADER_FILE="${WORK_DIR}/authorization-header"
            UNINSTALL_REQUEST="${WORK_DIR}/uninstall-request.json"
            UNINSTALL_RESPONSE="${WORK_DIR}/uninstall-token.json"
            /usr/bin/printf '%s' "${CLIENT_ID}" > "${CLIENT_ID_FILE}" || fail "Could not prepare API authentication." 1
            /usr/bin/printf '%s' "${CLIENT_SECRET}" > "${CLIENT_SECRET_FILE}" || fail "Could not prepare API authentication." 1
            /usr/bin/printf '{"device_id":"%s","audit_message":"Intune Falcon sensor uninstall"}' "${DEVICE_AID}" > "${UNINSTALL_REQUEST}" || \
                fail "Could not prepare the Falcon uninstall-token request." 1

            log_message "INFO" "Requesting a device-specific uninstall token from CrowdStrike."
            api_request "CrowdStrike authentication" "${TOKEN_RESPONSE}" \
                --request POST \
                --data-urlencode "client_id@${CLIENT_ID_FILE}" \
                --data-urlencode "client_secret@${CLIENT_SECRET_FILE}" \
                "${BASE_URL}/oauth2/token"
            json_value "${TOKEN_RESPONSE}" "access_token" "CrowdStrike authentication"
            /usr/bin/printf 'Authorization: Bearer %s\n' "${JSON_VALUE}" > "${AUTH_HEADER_FILE}" || \
                fail "Could not securely prepare CrowdStrike API authorization." 1
            /bin/chmod 600 "${AUTH_HEADER_FILE}" || fail "Could not secure CrowdStrike API authorization." 1
            unset JSON_VALUE

            api_request "CrowdStrike uninstall-token request" "${UNINSTALL_RESPONSE}" \
                --request POST \
                --header "@${AUTH_HEADER_FILE}" \
                --header "Content-Type: application/json" \
                --data-binary "@${UNINSTALL_REQUEST}" \
                "${BASE_URL}/policy/combined/reveal-uninstall-token/v1"
            json_value "${UNINSTALL_RESPONSE}" "resources.0.uninstall_token" "CrowdStrike uninstall-token request"
            UNINSTALL_TOKEN="${JSON_VALUE}"
            unset JSON_VALUE
            log_message "INFO" "CrowdStrike returned a device-specific uninstall token."
        else
            log_message "INFO" "Using the configured Falcon maintenance token."
        fi

        # A non-zero falconctl result is a local uninstall/token/policy failure;
        # API permission failures are reported separately during token retrieval.
        "${FALCONCTL}" uninstall --maintenance-token "${UNINSTALL_TOKEN}" >/dev/null 2>&1
        uninstall_status="$?"
        unset UNINSTALL_TOKEN
        if [[ "${uninstall_status}" -ne 0 ]]; then
            fail "Falcon API token retrieval succeeded or a token was configured, but falconctl uninstall failed (exit code ${uninstall_status}); check token validity and the device uninstall policy." 30
        fi

        # Allow the vendor uninstaller a short period to remove its application
        # bundle before reporting success.
        uninstall_attempt=0
        while [[ -x "${FALCONCTL}" && "${uninstall_attempt}" -lt 15 ]]; do
            /bin/sleep 2
            uninstall_attempt=$((uninstall_attempt + 1))
        done
        if [[ -x "${FALCONCTL}" ]]; then
            fail "Falcon uninstall command returned, but the sensor executable is still present." 30
        fi
        log_message "INFO" "CrowdStrike Falcon sensor uninstall completed."
    else
        log_message "INFO" "Falcon sensor executable was not present; no sensor uninstall was needed."
    fi

    # Remove this script's known persistent diagnostics. Keep any unexpected
    # files untouched and report if they prevent removal of the app log folder.
    if ! /bin/rm -f "${LOG_FILE}" "${ERROR_CACHE}" "${ERROR_CACHE}.tmp"; then
        /usr/bin/printf 'ERROR: Falcon was uninstalled, but its script log files could not be removed.\n' >&2
        exit 31
    fi
    if ! /bin/rmdir "${LOG_DIR}" 2>/dev/null; then
        /usr/bin/printf 'ERROR: Falcon was uninstalled, but the script log directory is not empty and was retained.\n' >&2
        exit 31
    fi
    # The parent is shared; remove it only if empty, and never remove its
    # contents or any unrelated log data.
    /bin/rmdir "/Library/Logs/Intune" 2>/dev/null || true
    /usr/bin/printf 'SUCCESS: CrowdStrike Falcon was uninstalled and script-generated logs were purged.\n'
    exit 0
fi

# Validate all configuration before making network requests. Do not include
# either credential value in validation messages or logs.
if [[ -z "${CLIENT_ID}" || "${CLIENT_ID}" == REPLACE_* ]]; then
    fail "CrowdStrike client ID is not configured in the installer script." 1
fi
if [[ -z "${CLIENT_SECRET}" || "${CLIENT_SECRET}" == REPLACE_* ]]; then
    fail "CrowdStrike client secret is not configured in the installer script." 1
fi
if [[ ! "${BASE_URL}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]]; then
    fail "CrowdStrike API base URL must be a valid HTTPS URL without a trailing slash." 1
fi

# Resolve remaining tool paths explicitly because Intune's launch environment is minimal.
for required_tool in "${CURL}" "${PLUTIL}" "/usr/sbin/installer" "/usr/sbin/pkgutil" "/usr/bin/shasum"; do
    if [[ ! -x "${required_tool}" ]]; then
        fail "Required macOS tool is unavailable: ${required_tool}." 1
    fi
done

# If Falcon is already healthy, do not download or reinstall the sensor.
if [[ -x "${FALCONCTL}" ]] && "${FALCONCTL}" stats 2>/dev/null | /usr/bin/grep -Fq "Sensor operational: true"; then
    /bin/rm -f "${ERROR_CACHE}"
    log_message "INFO" "CrowdStrike Falcon is already installed and operational."
    /usr/bin/printf 'SUCCESS: CrowdStrike Falcon is already installed and operational.\n'
    exit 0
fi

# Create a private temporary directory. Credential files are used so secret
# values are not placed in curl's command-line arguments.
WORK_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/falcon-intune.XXXXXX")" || \
    fail "Could not create a secure temporary directory." 1
/bin/chmod 700 "${WORK_DIR}" || fail "Could not secure the temporary directory." 1

CLIENT_ID_FILE="${WORK_DIR}/client_id"
CLIENT_SECRET_FILE="${WORK_DIR}/client_secret"
TOKEN_RESPONSE="${WORK_DIR}/token.json"
AUTH_HEADER_FILE="${WORK_DIR}/authorization-header"
INSTALLER_RESPONSE="${WORK_DIR}/installer.json"
CCID_RESPONSE="${WORK_DIR}/ccid.json"
INSTALLER_PKG="${WORK_DIR}/FalconSensorMacOS.pkg"

/usr/bin/printf '%s' "${CLIENT_ID}" > "${CLIENT_ID_FILE}" || fail "Could not prepare API authentication." 1
/usr/bin/printf '%s' "${CLIENT_SECRET}" > "${CLIENT_SECRET_FILE}" || fail "Could not prepare API authentication." 1

# Request a short-lived OAuth access token. The form values are URL-encoded
# directly from private files; neither the request body nor the token is logged.
api_request "CrowdStrike authentication" "${TOKEN_RESPONSE}" \
    --request POST \
    --data-urlencode "client_id@${CLIENT_ID_FILE}" \
    --data-urlencode "client_secret@${CLIENT_SECRET_FILE}" \
    "${BASE_URL}/oauth2/token"
json_value "${TOKEN_RESPONSE}" "access_token" "CrowdStrike authentication"
/usr/bin/printf 'Authorization: Bearer %s\n' "${JSON_VALUE}" > "${AUTH_HEADER_FILE}" || \
    fail "Could not securely prepare CrowdStrike API authorization." 1
/bin/chmod 600 "${AUTH_HEADER_FILE}" || fail "Could not secure CrowdStrike API authorization." 1
unset JSON_VALUE

# Use the API to find the current macOS sensor installer and its expected hash.
api_request "CrowdStrike installer lookup" "${INSTALLER_RESPONSE}" \
    --header "@${AUTH_HEADER_FILE}" \
    "${BASE_URL}/sensors/combined/installers/v1?filter=platform%3A%22mac%22"
json_value "${INSTALLER_RESPONSE}" "resources.0.sha256" "CrowdStrike installer lookup"
INSTALLER_SHA256="${JSON_VALUE}"

if [[ ! "${INSTALLER_SHA256}" =~ ^[A-Fa-f0-9]{64}$ ]]; then
    fail "CrowdStrike installer lookup returned an invalid SHA-256 value." 10
fi

# Retrieve the customer ID required to register this sensor with CrowdStrike.
api_request "CrowdStrike customer ID lookup" "${CCID_RESPONSE}" \
    --header "@${AUTH_HEADER_FILE}" \
    "${BASE_URL}/sensors/queries/installers/ccid/v1"
json_value "${CCID_RESPONSE}" "resources.0" "CrowdStrike customer ID lookup"
CCID="${JSON_VALUE}"

# Download the package to the protected temporary directory. The API response
# is binary package data and is not emitted to the Intune installer output.
api_request "CrowdStrike sensor download" "${INSTALLER_PKG}" \
    --header "@${AUTH_HEADER_FILE}" \
    --get --data-urlencode "id=${INSTALLER_SHA256}" \
    "${BASE_URL}/sensors/entities/download-installer/v1"

# Check that the download is a non-empty, correctly hashed, signed macOS
# package before allowing the system installer to run it.
if [[ ! -s "${INSTALLER_PKG}" ]]; then
    fail "CrowdStrike sensor download was empty." 20
fi
LOCAL_SHA256="$(/usr/bin/shasum -a 256 "${INSTALLER_PKG}" | /usr/bin/awk '{print $1}')"
if [[ "${LOCAL_SHA256}" != "${INSTALLER_SHA256}" ]]; then
    fail "CrowdStrike sensor package failed SHA-256 verification." 20
fi
if ! /usr/sbin/pkgutil --check-signature "${INSTALLER_PKG}" >/dev/null 2>&1; then
    fail "CrowdStrike sensor package signature validation failed." 20
fi

# Install the validated package. Installer details are retained in the local
# log for support, while the Intune-facing error remains concise and actionable.
log_message "INFO" "Installing the validated CrowdStrike Falcon sensor package."
if ! /usr/sbin/installer -verboseR -package "${INSTALLER_PKG}" -target / >> "${LOG_FILE}" 2>&1; then
    fail "CrowdStrike sensor package installation failed; review the local installer log." 30
fi

# Register the installed sensor with the customer ID and optional install token.
# A licensing failure is reported rather than silently treating installation as
# successful, so Intune can retry or surface the configuration issue.
if [[ -n "${CS_INSTALL_TOKEN}" ]]; then
    if ! "${FALCONCTL}" license "${CCID}" "${CS_INSTALL_TOKEN}" >/dev/null 2>&1; then
        fail "CrowdStrike sensor installation completed, but sensor licensing failed; verify its customer ID and install token." 30
    fi
else
    if ! "${FALCONCTL}" license "${CCID}" >/dev/null 2>&1; then
        fail "CrowdStrike sensor installation completed, but sensor licensing failed; verify its customer ID and install token configuration." 30
    fi
fi

# Confirm the service came up successfully. A package installer exit code alone
# does not guarantee that the Falcon sensor is operational.
if [[ ! -x "${FALCONCTL}" ]] || ! "${FALCONCTL}" stats 2>/dev/null | /usr/bin/grep -Fq "Sensor operational: true"; then
    fail "CrowdStrike sensor was installed but is not operational; review the device and local installer log." 30
fi

# Successful completion clears a stale cached error and records a concise
# success message for local diagnostics and Intune's installer output.
/bin/rm -f "${ERROR_CACHE}"
log_message "INFO" "CrowdStrike Falcon installation and operational checks completed successfully."
/usr/bin/printf 'SUCCESS: CrowdStrike Falcon was installed and is operational.\n'
exit 0
