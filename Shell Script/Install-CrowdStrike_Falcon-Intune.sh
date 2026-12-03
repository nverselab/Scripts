#!/bin/bash

# Install and configure the CrowdStrike Falcon sensor from an Intune PKG
# installer script. Intune runs scripts as root.
#
# Before packaging, set CLIENT_ID and CLIENT_SECRET below.

# CrowdStrike API configuration.
CLIENT_ID="REPLACE_WITH_CROWDSTRIKE_CLIENT_ID"
CLIENT_SECRET="REPLACE_WITH_CROWDSTRIKE_CLIENT_SECRET"
BASE_URL="https://api.us-2.crowdstrike.com"

# Optional CrowdStrike sensor installation token. Leave empty when not required.
CS_INSTALL_TOKEN=""

# Persistent diagnostics are kept locally for Intune support investigations.
# The script also writes a short error message to stdout/stderr and exits
# non-zero so Intune can mark a failed installation.
LOG_DIR="/Library/Logs/Intune/FalconSensor"
LOG_FILE="${LOG_DIR}/install.log"
ERROR_CACHE="${LOG_DIR}/last-error.txt"

# Use a restrictive umask because temporary files can contain API credentials
# or access tokens. The temporary directory is removed on every exit path.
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
        /bin/chmod 600 "${temporary_error}" 2>/dev/null
        /bin/mv -f "${temporary_error}" "${ERROR_CACHE}" 2>/dev/null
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

# Create a private directory for local logs and ensure stale error state is
# removed only after the current run has established that it can log.
if ! /bin/mkdir -p "${LOG_DIR}" || ! /bin/chmod 700 "${LOG_DIR}"; then
    /usr/bin/printf 'ERROR: Could not create the Falcon installer log directory.\n' >&2
    exit 1
fi
/usr/bin/touch "${LOG_FILE}" || {
    /usr/bin/printf 'ERROR: Could not create the Falcon installer log file.\n' >&2
    exit 1
}
/bin/chmod 600 "${LOG_FILE}" || {
    /usr/bin/printf 'ERROR: Could not secure the Falcon installer log file.\n' >&2
    exit 1
}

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

# Resolve tool paths explicitly because Intune's launch environment is minimal.
CURL="/usr/bin/curl"
PLUTIL="/usr/bin/plutil"
FALCONCTL="/Applications/Falcon.app/Contents/Resources/falconctl"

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
INSTALLER_RESPONSE="${WORK_DIR}/installer.json"
CCID_RESPONSE="${WORK_DIR}/ccid.json"
INSTALLER_PKG="${WORK_DIR}/FalconSensorMacOS.pkg"

/usr/bin/printf '%s' "${CLIENT_ID}" > "${CLIENT_ID_FILE}" || fail "Could not prepare API authentication." 1
/usr/bin/printf '%s' "${CLIENT_SECRET}" > "${CLIENT_SECRET_FILE}" || fail "Could not prepare API authentication." 1

# Make an API request and validate its HTTP status. Response bodies are written
# to private files and are never copied to logs or Intune output.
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

    if [[ ! "${http_status}" =~ ^2[0-9][0-9]$ ]]; then
        fail "${description}: CrowdStrike API returned HTTP ${http_status}." 10
    fi
}

# Parse one scalar value from a JSON response, rejecting invalid or missing
# fields instead of continuing with an empty token, installer ID, or CCID.
json_value() {
    local response_file="$1"
    local json_path="$2"
    local description="$3"

    # `plutil -lint` checks plist formats and rejects ordinary JSON. Convert
    # to XML with output discarded to validate the JSON response instead.
    if ! "${PLUTIL}" -convert xml1 -o /dev/null "${response_file}" >/dev/null 2>&1; then
        fail "${description}: CrowdStrike returned an invalid JSON response." 10
    fi
    if ! JSON_VALUE="$("${PLUTIL}" -extract "${json_path}" raw -o - "${response_file}" 2>/dev/null)" || [[ -z "${JSON_VALUE}" ]]; then
        fail "${description}: required response data was missing." 10
    fi
}

# Request a short-lived OAuth access token. The form values are URL-encoded
# directly from private files; neither the request body nor the token is logged.
api_request "CrowdStrike authentication" "${TOKEN_RESPONSE}" \
    --request POST \
    --data-urlencode "client_id@${CLIENT_ID_FILE}" \
    --data-urlencode "client_secret@${CLIENT_SECRET_FILE}" \
    "${BASE_URL}/oauth2/token"
json_value "${TOKEN_RESPONSE}" "access_token" "CrowdStrike authentication"
ACCESS_TOKEN="${JSON_VALUE}"

# Use the API to find the current macOS sensor installer and its expected hash.
api_request "CrowdStrike installer lookup" "${INSTALLER_RESPONSE}" \
    --header "Authorization: Bearer ${ACCESS_TOKEN}" \
    "${BASE_URL}/sensors/combined/installers/v1?filter=platform%3A%22mac%22"
json_value "${INSTALLER_RESPONSE}" "resources.0.sha256" "CrowdStrike installer lookup"
INSTALLER_SHA256="${JSON_VALUE}"

if [[ ! "${INSTALLER_SHA256}" =~ ^[A-Fa-f0-9]{64}$ ]]; then
    fail "CrowdStrike installer lookup returned an invalid SHA-256 value." 10
fi

# Retrieve the customer ID required to register this sensor with CrowdStrike.
api_request "CrowdStrike customer ID lookup" "${CCID_RESPONSE}" \
    --header "Authorization: Bearer ${ACCESS_TOKEN}" \
    "${BASE_URL}/sensors/queries/installers/ccid/v1"
json_value "${CCID_RESPONSE}" "resources.0" "CrowdStrike customer ID lookup"
CCID="${JSON_VALUE}"

# Download the package to the protected temporary directory. The API response
# is binary package data and is not emitted to the Intune installer output.
api_request "CrowdStrike sensor download" "${INSTALLER_PKG}" \
    --header "Authorization: Bearer ${ACCESS_TOKEN}" \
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
