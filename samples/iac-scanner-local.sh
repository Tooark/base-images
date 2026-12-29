#!/usr/bin/env bash
set -euo pipefail

# IaC Scanner: local sample with every command, flag and parameter of the image.
#
# Usage (from the root of the OpenTofu/Terraform project to scan):
#   bash iac-scanner-local.sh                           runs every example
#   bash iac-scanner-local.sh tflint-scan full-scan     runs only the examples of these commands
#
# Any parameter can be changed from outside:
#   ARK_EXIT_CODE=0 TFLINT_FAILURE_LEVEL=warning bash iac-scanner-local.sh full-scan

SCANNER_IMAGE="${SCANNER_IMAGE:-ghcr.io/tooark/iac-scanner:latest}" # in production, pin a version
WORKSPACE_DIR="${WORKSPACE_DIR:-$PWD}"
REPORTS_DIR="${REPORTS_DIR:-$PWD/scan-reports}"
POLICY_DIR="${POLICY_DIR:-policy}" # Rego policies for Conftest, relative to the project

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
# The other four override it per tool; empty = same as ARK_EXIT_CODE.
param ARK_EXIT_CODE "1"
param TRIVY_EXIT_CODE ""
param TFLINT_EXIT_CODE ""
param CHECKOV_EXIT_CODE ""
param CONFTEST_EXIT_CODE ""

# Trivy: what goes into the report, and what blocks
param TRIVY_SEVERITY "UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL"
param TRIVY_SEVERITY_FAIL "HIGH,CRITICAL"
param TRIVY_TIMEOUT "10m"
# Another format (sarif, table, ...) writes an extra report; the JSON one is always written
param TRIVY_FORMAT "json"
param TRIVY_OUTPUT "" # path of that extra report
# Empty = uses /workspace/.trivyignore when it exists; a missing file set here is an error
param TRIVY_IGNOREFILE ""
param TRIVY_SKIP_CHECK_UPDATE "false" # "true" = uses the checks built into Trivy, without downloading

# TFLint: empty = the .tflint.hcl of the project or, without one, the config of the image
param TFLINT_CONFIG ""
# Gate level (the report always keeps all levels): error|warning|notice|none
param TFLINT_FAILURE_LEVEL "error"
param TFLINT_INIT "false" # "true" = downloads the plugins that the config asks for and the image does not have

# Checkov: any failed check blocks. "false" = findings are reported and never block
param CHECKOV_FAIL_ON_FINDINGS "true"
param CKV_CHECK "" # only these checks, e.g. "CKV_AWS_24,CKV_AWS_260"
param CKV_SKIP_CHECK "" # all but these checks
param CKV_FRAMEWORK "terraform,terraform_json,terraform_plan,cloudformation,kubernetes,ansible,arm,bicep,serverless"
param DOWNLOAD_EXTERNAL_MODULES "false" # "true" = downloads the remote modules and checks their code
param CHECKOV_SKIP_DOWNLOAD "true" # "false" = asks the Prisma Cloud API for the documentation links

# Conftest: comma-separated paths. Without policies it does not run in full-scan
param CONFTEST_POLICY ""
param CONFTEST_DATA ""
param CONFTEST_NAMESPACE "" # Rego packages, comma-separated; empty = all
param CONFTEST_FILES "*.tf,*.tf.json,*.tofu,*.tofu.json" # files that the policies receive
param CONFTEST_COMBINE "false" # "true" = gives all files to the policy at once
param CONFTEST_FAIL_ON_WARN "false" # "true" = warn rules block too

# Full scan: same as [path] and --tools
param FULL_SCAN_PATH "/workspace"
param FULL_SCAN_TOOLS "trivy,tflint,checkov,conftest"
param IAC_LOG_MAX_FINDINGS "20" # findings of each tool itemized in the log

# Webhook: comma-separated URLs; without REPORT_URL nothing is sent
param REPORT_URL ""
param REPORT_TOKEN ""
param REPORT_HEADERS $'X-Org: tooark\nX-Environment: local' # example, one header per line; default: none
param REPORT_METHOD "POST"
param REPORT_TIMEOUT "120" # seconds allowed for each upload
param REPORT_FAIL_ON_ERROR "false" # "true" = a failed upload fails the command
param REPORT_SEND_EACH_SCAN "true" # single commands only; full-scan and conftest-scan always send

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

# The project is never changed, not even to read .tofu files, so it can be mounted read-only.
# The volume keeps the Trivy checks between runs ("docker volume rm ark-trivy-cache" deletes it).
MOUNTS=(
-v "$WORKSPACE_DIR:/workspace:ro"
-v "$REPORTS_DIR:/reports"
-v ark-trivy-cache:/home/app/.cache/trivy
)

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
  docker run --rm "${MOUNTS[@]}" "${DOCKER_ENV[@]}" -e REPORT_DIR="/reports/$name" \
    "$SCANNER_IMAGE" "$@" || rc=$?
  SUMMARY+=( "$(printf 'exit %-3s %s' "$rc" "$name")" )
  (( rc == 0 )) || FAILED=1
}

# --- Examples -------------------------------------------------------------------
# "help" lists every command and variable; "<command> --help" shows the flags of one command.
example help help
example version version

# Metadata flags work with every scan command and win over the CI_* variables.
# Another report format, with its own path; trivy-config.json is written too.
TRIVY_FORMAT=sarif TRIVY_OUTPUT=/reports/config-scan/iac.sarif \
  example config-scan \
  config-scan \
  --branch "feature/my-branch" --commit "1111111111111111111111111111111111111111" \
  --user "my-user" --repository "my-org/my-infra" --tag "v1.0.0" \
  /workspace

# What comes after "--" goes to the tool: here, to TFLint. --repo is short for --repository.
example tflint-scan \
  tflint-scan --repo "my-org/my-infra" /workspace -- --disable-rule terraform_unused_declarations

# Only two checks. To skip some instead, use CKV_SKIP_CHECK.
CKV_CHECK=CKV_AWS_24,CKV_AWS_260 \
  example checkov-scan-two-checks \
  checkov-scan /workspace

example checkov-scan \
  checkov-scan /workspace -- --skip-path examples

# Your own rules, in Rego. Without policies this command is an error, so it only runs when they exist.
policies=()
if [[ -d "$WORKSPACE_DIR/$POLICY_DIR" ]]; then
  policies+=( --policy "$POLICY_DIR" )
  example conftest-scan \
    conftest-scan "${policies[@]}" /workspace -- --trace
fi

# Every tool in one report.
example full-scan \
  full-scan ${policies[@]+"${policies[@]}"} /workspace

# Only some of the tools.
example full-scan-two-tools \
  full-scan --tools trivy,tflint /workspace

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
echo "0 = passed, 1 = there are findings that block, 2 = a tool failed, a file could not be read or the usage is invalid"
printf '%s\n' "${SUMMARY[@]}"
exit "$FAILED"
