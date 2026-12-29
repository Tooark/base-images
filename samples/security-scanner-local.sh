#!/usr/bin/env bash
set -euo pipefail

# Security Scanner: local sample with every command, flag and parameter of the image.
#
# Usage (from the root of the project to scan):
#   bash security-scanner-local.sh                          runs every example
#   bash security-scanner-local.sh secret-scan full-scan    runs only the examples of these commands
#
# Any parameter can be changed from outside:
#   ARK_EXIT_CODE=0 HADOLINT_FAILURE_LEVEL=warning bash security-scanner-local.sh full-scan

SCANNER_IMAGE="${SCANNER_IMAGE:-ghcr.io/tooark/security-scanner:latest}" # in production, pin a version
TARGET_IMAGE="${TARGET_IMAGE:-nginx:latest}"
WORKSPACE_DIR="${WORKSPACE_DIR:-$PWD}"
REPORTS_DIR="${REPORTS_DIR:-$PWD/scan-reports}"

# --- Parameters -----------------------------------------------------------------
# param <NAME> <default>: keeps the value that is already in the environment, or uses the default,
# and passes the variable to the container. Every default is the one of the image, unless the comment
# says otherwise. In your own script keep only the ones you change.
DOCKER_ENV=()
param() {
  export "$1=${!1-$2}"
  DOCKER_ENV+=( -e "$1" )
}

# Exit code, decided after every tool has run: "1" fails the command, "0" only reports.
# The other three override it per tool; empty = same as ARK_EXIT_CODE.
param ARK_EXIT_CODE "1"
param TRIVY_EXIT_CODE ""
param HADOLINT_EXIT_CODE ""
param BETTERLEAKS_EXIT_CODE ""

# Trivy: what goes into the report
param TRIVY_SEVERITY "UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL"
param TRIVY_IGNORE_UNFIXED "false"
# Trivy: what blocks
param TRIVY_SEVERITY_FAIL "HIGH,CRITICAL"
param TRIVY_IGNORE_UNFIXED_FAIL "true"
# Not the default, which is "vuln,secret": misconfig checks IaC files and license checks licenses
param TRIVY_SCANNERS "vuln,secret,misconfig,license"
param TRIVY_ALL_PACKAGES "true"
param TRIVY_TIMEOUT "10m"
# json|sarif|table|cyclonedx|spdx-json; the JSON report is always written too
param TRIVY_FORMAT "json"
# Report path. full-scan only uses it with another format and --skip-image
param TRIVY_OUTPUT ""
# Empty = uses /workspace/.trivyignore when it exists; a missing file set here is an error
param TRIVY_IGNOREFILE ""
# Trivy Server (optional)
param TRIVY_SERVER ""
param TRIVY_TOKEN ""
param TRIVY_TOKEN_AS_FLAG "false"
param TRIVY_SERVER_REQUIRED "false" # "true" = no fallback to a local scan

# Betterleaks: files are only used when set here (or with --ignore-file and --baseline), and a missing
# file is an error. E.g. "/workspace/.betterleaks.toml" (v2 format)
param BETTERLEAKS_CONFIG ""
param BETTERLEAKS_IGNORE_FILE ""
param BETTERLEAKS_BASELINE ""
# Config content, for when there is no file; used in the second secret-scan example
param BETTERLEAKS_CONFIG_TOML ""
param BETTERLEAKS_NO_GIT "false" # "true" = scans the files, not the git history
param BETTERLEAKS_FAIL_ON_FINDINGS "true" # "false" = secrets are reported and never block
# Percent masked in the report (0-100): "80" keeps 20% visible; "0" = clear (not recommended)
param BETTERLEAKS_REDACT "100"
param BETTERLEAKS_LOG_MAX_FINDINGS "20"
param BETTERLEAKS_OUTPUT ""
# Options of Betterleaks itself. "true" sends each secret found to its provider, to tell whether it still works (VALIDATE) and what
# it gives access to (ANALYZE)
param BETTERLEAKS_VALIDATE "false"
param BETTERLEAKS_ANALYZE "false"
# Keyed fingerprints in the report; when empty they are a plain SHA-256
param BETTERLEAKS_FINGERPRINT_HMAC_KEY ""

# Hadolint: e.g. "/workspace/.hadolint.yaml"; a missing file is an error
param HADOLINT_CONFIG ""
# json|tty|sarif; the JSON report is always written too
param HADOLINT_FORMAT "json"
# Gate level (the report always keeps all levels): error|warning|info|style|none
param HADOLINT_FAILURE_LEVEL "error"
param HADOLINT_LOG_MAX_FINDINGS "20"
# Report path of dockerfile-lint; full-scan does not use it, since it has one report per file
param HADOLINT_OUTPUT ""

# SBOM, only generated with --sbom or --sbom-format
param SBOM_FORMAT "cyclonedx" # cyclonedx|spdx-json
param SBOM_OUTPUT ""

# Full scan: same as --path, --dockerfiles, --scan-mode, --skip-image, --skip-lint and --skip-secrets
param FULL_SCAN_PATH "/workspace"
param FULL_SCAN_DOCKERFILES "Dockerfile" # comma-separated: "Dockerfile,docker/Dockerfile.worker"
param FULL_SCAN_MODE "fs" # fs|repo
param FULL_SCAN_SKIP_IMAGE "false"
param FULL_SCAN_SKIP_LINT "false"
param FULL_SCAN_SKIP_SECRETS "false"

# Webhook: comma-separated URLs; without REPORT_URL nothing is sent
param REPORT_URL ""
param REPORT_TOKEN ""
param REPORT_HEADERS $'X-Org: tooark\nX-Environment: local' # example, one header per line; default: none
param REPORT_METHOD "POST"
param REPORT_TIMEOUT "120" # seconds allowed for each upload
param REPORT_FAIL_ON_ERROR "false" # "true" = a failed upload fails the command
param REPORT_SEND_EACH_SCAN "true" # individual commands only; full-scan always sends
# With REPORT_SBOM_URL the SBOM upload uses ONLY REPORT_SBOM_TOKEN/REPORT_SBOM_HEADERS;
# REPORT_TOKEN/REPORT_HEADERS are never forwarded to it. Without it, the SBOM goes
# to REPORT_URL with the report credentials (header X-Ark-Payload: sbom).
param REPORT_SBOM_URL ""
param REPORT_SBOM_TOKEN ""
param REPORT_SBOM_HEADERS ""
param REPORT_SBOM_METHOD "" # empty = REPORT_METHOD
param REPORT_SBOM_FAIL_ON_ERROR "" # empty = REPORT_FAIL_ON_ERROR

# Metadata of the report: when empty, branch, commit and tag come from git
param CI_BRANCH ""
param CI_COMMIT ""
param CI_USER ""
param CI_REPOSITORY ""
param CI_TAG ""

# Scanner image that ran, recorded in the report
param ARK_IMAGE_TAG "${SCANNER_IMAGE##*:}"
param ARK_IMAGE_DIGEST "" # e.g. "sha256:...", when the image is pinned by digest

# Log colors
param FORCE_COLOR "1" # not the default: without a terminal the container turns them off
param NO_COLOR "" # "1" turns the colors off

# --- Runner ---------------------------------------------------------------------
SELECTED=" $* "
SUMMARY=()

# The container runs as uid 1000 and has to write to this folder
mkdir -p "$REPORTS_DIR"
chmod 777 "$REPORTS_DIR"

# The volume keeps the Trivy database between runs ("docker volume rm ark-trivy-cache" deletes it).
MOUNTS=(
  -v "$WORKSPACE_DIR:/workspace:ro"
  -v "$REPORTS_DIR:/reports"
  -v ark-trivy-cache:/home/app/.cache/trivy
)
# Gives access to the images of this machine: the ones you built, or pulled from a private registry
# (docker login + docker pull). A public image does not need it.
if [[ -S /var/run/docker.sock ]]; then
  MOUNTS+=( -v /var/run/docker.sock:/var/run/docker.sock )
fi

# example <name> <command> [args]: runs one command, with the reports in scan-reports/<name>. A command
# that blocks does not stop the next ones: the exit codes are shown at the end.
FAILED=0
example() {
  local name="$1"
  shift
  [[ "$SELECTED" == "  " || "$SELECTED" == *" $1 "* ]] || return 0

  echo
  echo "=== $name: ark-tools $*"
  local rc=0
  docker run --rm "${MOUNTS[@]}" "${DOCKER_ENV[@]}" -e REPORT_DIR="/reports/$name" -e TRIVY_CACHE_DIR=/home/app/.cache/trivy \
    "$SCANNER_IMAGE" "$@" || rc=$?
  SUMMARY+=( "$(printf 'exit %-3s %s' "$rc" "$name")" )
  (( rc == 0 )) || FAILED=1
}

# --- Examples -------------------------------------------------------------------
# "help" lists every command and variable; "<command> --help" shows the flags of one command.
example help help
example version version

# Metadata flags work with every scan command and win over the CI_* variables.
# What comes after "--" goes to the tool: here, to Trivy.
example image-scan \
  image-scan --sbom-format spdx-json \
  --branch "feature/my-branch" --commit "1111111111111111111111111111111111111111" \
  --user "my-user" --repository "my-org/my-app" --tag "v1.0.0" \
  "$TARGET_IMAGE" -- --image-src docker,remote

example filesystem-scan \
  filesystem-scan --sbom /workspace -- --skip-dirs scan-reports

# Another report format, with its own path; trivy-config.json is written too.
TRIVY_FORMAT=sarif TRIVY_OUTPUT=/reports/config-scan/iac.sarif \
  example config-scan \
  config-scan /workspace -- --skip-dirs scan-reports

# Also takes the URL of a repository. --repo is short for --repository.
example repo-scan \
  repo-scan --repo "my-org/my-app" /workspace -- --skip-dirs scan-reports

example dockerfile-lint \
  dockerfile-lint /workspace/Dockerfile -- --ignore DL3008

# Git history. --ignore-file: one accepted fingerprint per line. --baseline: a previous
# betterleaks.json, whose secrets are all accepted. A missing file is an error, so they are only
# used when they exist.
accepted=()
[[ -f "$WORKSPACE_DIR/.betterleaksignore" ]] && accepted+=( --ignore-file /workspace/.betterleaksignore )
[[ -f "$WORKSPACE_DIR/.betterleaks-baseline.json" ]] && accepted+=( --baseline /workspace/.betterleaks-baseline.json )
example secret-scan-history \
  secret-scan ${accepted[@]+"${accepted[@]}"} /workspace -- --confidence high

# Files instead of history, with one more rule on top of the default ones.
BETTERLEAKS_CONFIG_TOML="
[extend]
useDefault = true

[[rules]]
id = 'internal-token'
regex = '''INTERNAL-[0-9]{6}'''
" example secret-scan-files \
  secret-scan --no-git /workspace

# Every tool in one report.
example full-scan \
  full-scan --path /workspace --dockerfiles "$FULL_SCAN_DOCKERFILES" --scan-mode repo --sbom=cyclonedx \
  "$TARGET_IMAGE" -- --skip-dirs scan-reports

# Without the steps that you do not need: here only the source code is scanned by Trivy.
example full-scan-source-only \
  full-scan --skip-image --skip-lint --skip-secrets --path /workspace -- --skip-dirs scan-reports

# Sends a report again, e.g. after a failed upload.
if [[ -n "$REPORT_URL" && -f "$REPORTS_DIR/full-scan/full-scan-report.json" ]]; then
  example send-report send-report /reports/full-scan/full-scan-report.json
fi

if [[ ${#SUMMARY[@]} -eq 0 ]]; then
  echo "No example for: $*" >&2
  exit 2
fi

echo
echo "=== Result (reports in $REPORTS_DIR)"
echo "0 = passed, 1 = there are findings that block, 2 = a tool failed or the usage is invalid"
printf '%s\n' "${SUMMARY[@]}"
exit "$FAILED"
