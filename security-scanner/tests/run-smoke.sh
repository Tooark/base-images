#!/usr/bin/env bash
# run-smoke.sh - Teste do ark-tools com os binários reais da imagem
#
# O run-tests.sh usa mocks e não percebe quando uma ferramenta muda de contrato.
# Este script roda dentro da imagem montada, com Trivy, Hadolint e Betterleaks de
# verdade, e confere o que mais importa: com segredo tem de bloquear, sem segredo
# tem de passar e, quando a ferramenta falha, tem de sair com erro.
#
# Não usa rede. Os segredos são falsos e gerados a cada execução.
#
# Uso (a partir de security-scanner/):
# docker run --rm --network none --user app --entrypoint bash \
#   -v "$PWD/tests:/tests:ro" security-scanner:local /tests/run-smoke.sh
#
# Sem argumentos roda todos os grupos; para dividir em execuções paralelas, informe
# os grupos desejados: secrets, tools, full.
#
# SMOKE_KEEP_DIR=/dir guarda os envelopes gerados (para validar com o JSON Schema).

set -u

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
LOG="$WORK/output.log"
export REPORT_DIR="$WORK/reports"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
git config --global user.name smoke
git config --global user.email smoke@example.invalid
git config --global init.defaultBranch main

## Variáveis do CI que executa o teste não podem interferir no resultado.
while IFS= read -r name; do
  unset "$name"
done < <(compgen -e | grep -E '^(ARK_EXIT_CODE$|TRIVY_(SEVERITY|FORMAT|OUTPUT|EXIT|SCAN|IGNORE|SERVER|TOKEN|TIMEOUT)|BETTERLEAKS_|HADOLINT_|FULL_SCAN_|REPORT_(URL|SBOM)|SBOM_|CI_|GITHUB_|GITLAB_|BUILD_|WORKSPACE$)')

## Sem rede não há banco de vulnerabilidades: só o scanner de segredos do Trivy.
export TRIVY_SCANNERS=secret

PASS=0
FAIL=0
CASE=0
GROUP=""

ok() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() {
  FAIL=$((FAIL + 1)); printf '  ✗ %s\n' "$1"
  [[ -s "$LOG" ]] && sed 's/^/      | /' "$LOG" | tail -n 25
}
section() { printf '\n▶ %s\n' "$1"; }

## Executa um comando e confere o código de saída.
## Argumentos: $1 código esperado | $2 nome | $3...$n comando
expect() {
  local want="$1" name="$2" got=0
  shift 2
  "$@" > "$LOG" 2>&1 || got=$?
  if [[ $got -eq $want ]]; then ok "$name (exit $got)"; else fail "$name: expected exit $want, got $got"; fi

  if [[ -n "${SMOKE_KEEP_DIR:-}" ]]; then
    CASE=$((CASE + 1))
    local f
    for f in "$REPORT_DIR"/ark-report-*.json "$REPORT_DIR"/full-scan-report.json; do
      [[ -f "$f" ]] && cp "$f" "$SMOKE_KEEP_DIR/$GROUP-$(printf '%02d' "$CASE")-$(basename "$f")"
    done
  fi
}

## Confere uma expressão jq em um relatório.
## Argumentos: $1 nome | $2 arquivo (em REPORT_DIR) | $3 expressão
check() {
  if jq -e "$3" "$REPORT_DIR/$2" >/dev/null 2>&1; then ok "$1"; else fail "$1: $2 does not match $3"; fi
}
logged() { if grep -q -- "$2" "$LOG"; then ok "$1"; else fail "$1: '$2' not in the log"; fi; }
absent() { if [[ ! -e "$2" ]]; then ok "$1"; else fail "$1: $2 exists"; fi; }

rand() { LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c "$1"; }
fresh() { rm -rf "$REPORT_DIR"; mkdir -p "$REPORT_DIR"; }

## --- Alvos -------------------------------------------------------------------
TOKEN_A="ghp_$(rand 36)"
TOKEN_B="glpat-$(rand 20)"

## Diretório com segredo, sem git
mkdir -p "$WORK/dirty"
printf 'export GH_TOKEN=%s\n' "$TOKEN_A" > "$WORK/dirty/env.sh"

## Repositório com o segredo só no histórico
git init -q "$WORK/history"
printf 'token: %s\n' "$TOKEN_B" > "$WORK/history/ci.yml"
git -C "$WORK/history" add . && git -C "$WORK/history" commit -q -m one
echo 'token: none' > "$WORK/history/ci.yml"
git -C "$WORK/history" commit -q -a -m two

## Repositório limpo, com a credencial que o checkout do CI grava em .git/config
git init -q "$WORK/clean"
printf 'FROM debian:13-slim\nUSER nobody\n' > "$WORK/clean/Dockerfile"
git -C "$WORK/clean" add . && git -C "$WORK/clean" commit -q -m one
git -C "$WORK/clean" config "remote.origin.url" "https://oauth2:$TOKEN_B@git.example.invalid/x.git"

mkdir -p "$WORK/lint" "$WORK/empty"
printf 'FROM debian:13-slim\nWORKDIR app\n' > "$WORK/lint/Dockerfile"

smoke_secrets() {
  ## --- Betterleaks -------------------------------------------------------------
  section "secret-scan: verdict"
  fresh
  expect 1 "secret in files blocks" ark-tools secret-scan "$WORK/dirty"
  check "envelope 1.4 records the block" ark-report-secret-scan.json \
    '.version == "1.4" and .exit_code == 1 and .scan_status == "success" and .steps[0].gate == "failed" and .steps[0].findings >= 1'
  check "tool version is recorded" ark-report-secret-scan.json '.steps[0].tool_version | test("^[0-9]+\\.")'
  if grep -rqF -e "$TOKEN_A" -e "${TOKEN_A:4:12}" "$REPORT_DIR" "$LOG"; then fail "secret value leaked"; else ok "secret value is not in the log or in the reports"; fi

  expect 1 "secret in history blocks" ark-tools secret-scan "$WORK/history"
  logged "commit is itemized" 'commit [0-9a-f]\{7\}'
  expect 0 "--no-git only sees the files" ark-tools secret-scan "$WORK/history" --no-git
  expect 0 "clean repository passes" ark-tools secret-scan "$WORK/clean"
  check "envelope records the pass" ark-report-secret-scan.json '.exit_code == 0 and .steps[0].gate == "passed" and .steps[0].findings == 0'
  expect 0 "credential in .git/config is not a finding" env BETTERLEAKS_NO_GIT=false ark-tools secret-scan "$WORK/clean" --no-git
  expect 0 "BETTERLEAKS_FAIL_ON_FINDINGS=false reports only" env BETTERLEAKS_FAIL_ON_FINDINGS=false ark-tools secret-scan "$WORK/dirty"
  check "gate is recorded as disabled" ark-report-secret-scan.json '.steps[0].gate == "disabled" and .steps[0].findings >= 1'
  expect 7 "BETTERLEAKS_EXIT_CODE is honoured" env BETTERLEAKS_EXIT_CODE=7 ark-tools secret-scan "$WORK/dirty"
  expect 0 "BETTERLEAKS_EXIT_CODE=0 does not stop the pipeline" env BETTERLEAKS_EXIT_CODE=0 ark-tools secret-scan "$WORK/dirty"
  logged "the finding is still in the log" 'env.sh:1'
  check "and in the report" ark-report-secret-scan.json '.exit_code == 0 and .steps[0].gate == "failed" and .steps[0].findings >= 1 and (.report.findings | length) >= 1'
  expect 1 "a typo in the variable does not approve secrets" env BETTERLEAKS_EXIT_CODE=nao ark-tools secret-scan "$WORK/dirty"
  expect 1 "BETTERLEAKS_FORMAT=sarif still scans" env BETTERLEAKS_FORMAT=sarif ark-tools secret-scan "$WORK/dirty"

  section "secret-scan: a tool that fails never looks clean"
  fresh
  echo '{"schema_version":"1","findings":[],"scan":{"state":"complete"}}' > "$REPORT_DIR/betterleaks.json"
  expect 2 "missing config" env BETTERLEAKS_CONFIG="$WORK/nope.toml" ark-tools secret-scan "$WORK/dirty"
  absent "report of a previous run is gone" "$REPORT_DIR/betterleaks.json"
  check "envelope records the failure" ark-report-secret-scan.json '.scan_status == "failed" and .exit_code == 2 and .report == null'
  printf '[allowlist]\npaths = ["x"]\n' > "$WORK/v1.toml"
  expect 0 "ARK_EXIT_CODE=0 covers a tool error" env ARK_EXIT_CODE=0 BETTERLEAKS_CONFIG="$WORK/nope.toml" ark-tools secret-scan "$WORK/dirty"
  check "but the envelope says the scan failed" ark-report-secret-scan.json '.scan_status == "failed" and .exit_code == 0 and .report == null'
  expect 2 "ARK_EXIT_CODE=0 does not cover invalid usage" env ARK_EXIT_CODE=0 ark-tools secret-scan "$WORK/nope"
  expect 2 "v1 config" env BETTERLEAKS_CONFIG="$WORK/v1.toml" ark-tools secret-scan "$WORK/dirty"
  logged "the reason reaches the log" 'allowlist'
  expect 2 "missing ignore file" ark-tools secret-scan "$WORK/dirty" --ignore-file "$WORK/nope"
  expect 2 "missing target" ark-tools secret-scan "$WORK/nope"
  expect 2 "unknown Betterleaks flag" ark-tools secret-scan "$WORK/dirty" -- --not-a-flag

  section "secret-scan: config, ignore file and baseline"
  fresh
  cat > "$WORK/custom.toml" <<'TOML'
[extend]
useDefault = true

[[rules]]
id = "smoke-rule"
description = "smoke"
regex = '''SMOKE-[0-9]{6}'''
TOML
  mkdir -p "$WORK/custom" && echo 'id = SMOKE-123456' > "$WORK/custom/a.txt"
  expect 0 "default rules do not match" ark-tools secret-scan "$WORK/custom"
  expect 1 "BETTERLEAKS_CONFIG adds a rule" env BETTERLEAKS_CONFIG="$WORK/custom.toml" ark-tools secret-scan "$WORK/custom"
  expect 1 "BETTERLEAKS_CONFIG_TOML adds a rule" env BETTERLEAKS_CONFIG_TOML="$(cat "$WORK/custom.toml")" ark-tools secret-scan "$WORK/custom"
  expect 0 ".git is skipped with a custom config" env BETTERLEAKS_CONFIG="$WORK/custom.toml" ark-tools secret-scan "$WORK/clean" --no-git
  expect 1 "report to use as a baseline" ark-tools secret-scan "$WORK/dirty"
  cp "$REPORT_DIR/betterleaks.json" "$WORK/baseline.json"
  jq -r '.findings[].match.fingerprint' "$WORK/baseline.json" > "$WORK/ignore.txt"
  expect 0 "accepted by --baseline" ark-tools secret-scan "$WORK/dirty" --baseline "$WORK/baseline.json"
  expect 0 "accepted by --ignore-file" ark-tools secret-scan "$WORK/dirty" --ignore-file "$WORK/ignore.txt"
  expect 1 "baseline does not hide other secrets" ark-tools secret-scan "$WORK/history" --baseline "$WORK/baseline.json"
  expect 2 "a plain baseline is refused when there is a fingerprint key" \
    env BETTERLEAKS_FINGERPRINT_HMAC_KEY=smoke ark-tools secret-scan "$WORK/dirty" --baseline "$WORK/baseline.json"
  expect 1 "report with keyed fingerprints" env BETTERLEAKS_FINGERPRINT_HMAC_KEY=smoke ark-tools secret-scan "$WORK/dirty"
  cp "$REPORT_DIR/betterleaks.json" "$WORK/baseline-hmac.json"
  expect 0 "a baseline generated with the same key is accepted" \
    env BETTERLEAKS_FINGERPRINT_HMAC_KEY=smoke ark-tools secret-scan "$WORK/dirty" --baseline "$WORK/baseline-hmac.json"
  echo '[]' > "$WORK/baseline-v1.json"
  expect 2 "v1 baseline is refused" ark-tools secret-scan "$WORK/dirty" --baseline "$WORK/baseline-v1.json"

  if [[ "$(id -u)" != "0" ]]; then
    mkdir -p "$WORK/locked" && echo x > "$WORK/locked/a.txt" && echo y > "$WORK/locked/b.txt" && chmod 000 "$WORK/locked/b.txt"
    expect 0 "unreadable file does not stop the scan" ark-tools secret-scan "$WORK/locked"
    logged "unreadable file is reported" 'b.txt'
  fi
}

smoke_tools() {
  ## --- Hadolint ----------------------------------------------------------------
  section "dockerfile-lint"
  fresh
  expect 0 "clean Dockerfile passes" ark-tools dockerfile-lint "$WORK/clean/Dockerfile"
  expect 1 "error level blocks" ark-tools dockerfile-lint "$WORK/lint/Dockerfile"
  expect 0 "level none only reports" env HADOLINT_FAILURE_LEVEL=none ark-tools dockerfile-lint "$WORK/lint/Dockerfile"
  expect 0 "HADOLINT_EXIT_CODE=0 does not stop the pipeline" env HADOLINT_EXIT_CODE=0 ark-tools dockerfile-lint "$WORK/lint/Dockerfile"
  check "the gate result is still recorded" ark-report-dockerfile-lint.json '.exit_code == 0 and .steps[0].gate == "failed"'
  expect 1 "same gate with HADOLINT_FORMAT=sarif" env HADOLINT_FORMAT=sarif ark-tools dockerfile-lint "$WORK/lint/Dockerfile"
  check "sarif file is written" hadolint.sarif '.runs | length > 0'
  check "envelope keeps the JSON report" ark-report-dockerfile-lint.json '.report | type == "array" and length > 0'
  expect 2 "missing Hadolint config" env HADOLINT_CONFIG="$WORK/nope.yaml" ark-tools dockerfile-lint "$WORK/clean/Dockerfile"

  ## --- Trivy -------------------------------------------------------------------
  section "Trivy commands"
  fresh
  expect 1 "filesystem-scan blocks" ark-tools filesystem-scan "$WORK/dirty"
  check "envelope carries the Trivy report" ark-report-filesystem-scan.json '.report.Results | length > 0'
  expect 0 "TRIVY_EXIT_CODE=0 only reports" env TRIVY_EXIT_CODE=0 ark-tools filesystem-scan "$WORK/dirty"
  logged "the severity summary is still in the log" 'CRITICAL: 1'
  check "the gate result is still recorded" ark-report-filesystem-scan.json '.steps[0].gate == "failed" and .steps[0].exit_code == 0 and .exit_code == 0'
  expect 1 "TRIVY_FORMAT=sarif keeps the gate" env TRIVY_EXIT_CODE=1 TRIVY_FORMAT=sarif TRIVY_OUTPUT="$REPORT_DIR/custom.sarif" ark-tools filesystem-scan "$WORK/dirty"
  check "TRIVY_OUTPUT names the converted report" custom.sarif '.runs | length > 0'
  expect 0 "clean target passes, with SBOM" ark-tools filesystem-scan --sbom "$WORK/clean"
  check "SBOM is generated" trivy-filesystem.sbom.json '.bomFormat == "CycloneDX"'
  if [[ "$(grep -c 'Secret scanning is enabled' "$LOG")" == "1" ]]; then ok "SBOM does not search for secrets again"; else fail "SBOM searched for secrets again"; fi
  expect 2 "Trivy that fails to run" ark-tools filesystem-scan "$WORK/dirty" -- --not-a-flag
  absent "report of a previous run is gone" "$REPORT_DIR/trivy-filesystem.json"
  expect 2 "missing TRIVY_IGNOREFILE" env TRIVY_IGNOREFILE="$WORK/nope" ark-tools filesystem-scan "$WORK/dirty"
  expect 2 "invalid severity in the gate" env TRIVY_SEVERITY_FAIL=HIHG ark-tools filesystem-scan "$WORK/dirty"
  expect 1 "config-scan accepts the shared variables" env TRIVY_IGNORE_UNFIXED=true ark-tools config-scan "$WORK/lint" --
  expect 1 "repo-scan blocks" ark-tools repo-scan "$WORK/dirty"
  expect 0 "CI project path is detected" env CI_PROJECT_DIR="$WORK/clean" ark-tools filesystem-scan
  check "detected target is recorded" ark-report-filesystem-scan.json '.target | endswith("/clean")'
}

smoke_full() {
  ## --- full-scan ---------------------------------------------------------------
  section "full-scan"
  fresh
  expect 0 "clean project passes" ark-tools full-scan --skip-image --path "$WORK/clean"
  check "steps and results agree" full-scan-report.json '
    .exit_code == 0 and .report == null and .results.image_scan == null
    and ([.steps[] | "\(.name)=\(.scan_status)"] == ["image_scan=skipped","source_scan=success","secret_scan=success","dockerfile_lints=success"])'
  ## `docker run -e VAR` repassa a variável vazia quando ela não tem valor no host.
  expect 0 "variables passed on empty are ignored" env \
    TRIVY_SERVER= TRIVY_TOKEN= TRIVY_IGNOREFILE= TRIVY_OUTPUT= TRIVY_FORMAT= TRIVY_TIMEOUT= TRIVY_SEVERITY= TRIVY_SEVERITY_FAIL= TRIVY_EXIT_CODE= ARK_EXIT_CODE= \
    HADOLINT_CONFIG= HADOLINT_FORMAT= HADOLINT_FAILURE_LEVEL= HADOLINT_OUTPUT= HADOLINT_EXIT_CODE= BETTERLEAKS_EXIT_CODE= \
    BETTERLEAKS_CONFIG= BETTERLEAKS_CONFIG_TOML= BETTERLEAKS_IGNORE_FILE= BETTERLEAKS_BASELINE= BETTERLEAKS_OUTPUT= BETTERLEAKS_NO_GIT= \
    BETTERLEAKS_REDACT= BETTERLEAKS_VALIDATE= BETTERLEAKS_ANALYZE= BETTERLEAKS_FINGERPRINT_HMAC_KEY= \
    ark-tools full-scan --skip-image --path "$WORK/clean"
  ## Projeto com um problema para cada ferramenta
  mkdir -p "$WORK/all" && cp "$WORK/dirty/env.sh" "$WORK/lint/Dockerfile" "$WORK/all/"
  local all_failed='[.steps[] | select(.gate == "failed") | .name] == ["source_scan","secret_scan","dockerfile_lints"]'
  expect 1 "every tool runs before the command fails" ark-tools full-scan --skip-image --path "$WORK/all"
  check "the three failures are in the report" full-scan-report.json ".exit_code == 1 and ($all_failed)"
  expect 0 "ARK_EXIT_CODE=0 does not stop the pipeline" env ARK_EXIT_CODE=0 ark-tools full-scan --skip-image --path "$WORK/all"
  check "the three failures are still in the report" full-scan-report.json ".exit_code == 0 and ($all_failed)"
  logged "and in the log" 'does not stop the pipeline'
  expect 4 "a tool variable overrides ARK_EXIT_CODE" env ARK_EXIT_CODE=0 HADOLINT_EXIT_CODE=4 ark-tools full-scan --skip-image --path "$WORK/all"
  expect 0 "ARK_EXIT_CODE=0 covers a tool error" env ARK_EXIT_CODE=0 BETTERLEAKS_CONFIG="$WORK/nope.toml" ark-tools full-scan --skip-image --path "$WORK/clean"
  check "but the envelope says the scan failed" full-scan-report.json '.scan_status == "failed" and .exit_code == 0'
  logged "and the log highlights it" 'EXECUTION FAILED, SCAN INCOMPLETE: SECRET_SCAN (BETTERLEAKS)'
  expect 2 "same failure with colors on, as in a CI" env CI=true FORCE_COLOR=1 BETTERLEAKS_CONFIG="$WORK/nope.toml" ark-tools full-scan --skip-image --path "$WORK/clean"
  logged "the highlight is red" $'\033\\[1;31m\\[ark-tools\\] EXECUTION FAILED'
  check "colors do not reach the report" full-scan-report.json '.exit_code == 2 and (tostring | contains("\u001b") | not)'
  expect 1 "secrets block even with TRIVY_EXIT_CODE=0" env TRIVY_EXIT_CODE=0 ark-tools full-scan --skip-image --path "$WORK/dirty"
  check "the blocking step is identified" full-scan-report.json '.exit_code == 1 and ([.steps[] | select(.exit_code > 0) | .name] == ["secret_scan"])'
  expect 1 "Dockerfile lint blocks" ark-tools full-scan --skip-image --path "$WORK/lint"
  expect 0 "skipped step ignores the report of a previous run" \
    env TRIVY_EXIT_CODE=0 ark-tools full-scan --skip-image --skip-secrets --path "$WORK/dirty"
  check "skipped step has no results" full-scan-report.json '.results.secret_scan == null'
  expect 2 "a failed step fails the scan" env BETTERLEAKS_CONFIG="$WORK/nope.toml" ark-tools full-scan --skip-image --path "$WORK/clean"
  check "the other steps still ran" full-scan-report.json '.scan_status == "failed" and .results.source_scan != null and .results.secret_scan == null'
  expect 1 "TRIVY_OUTPUT with --skip-image" env TRIVY_FORMAT=sarif TRIVY_OUTPUT="$REPORT_DIR/full.sarif" ark-tools full-scan --skip-image --path "$WORK/dirty"
  check "converted report is written" full.sarif '.runs | length > 0'
  expect 2 "unknown option" ark-tools full-scan --skip-imagem --path "$WORK/clean"

  ## --- Ambiente ----------------------------------------------------------------
  section "environment"
  expect 0 "a CI can run a shell through the entrypoint" /usr/local/bin/docker-entrypoint.sh sh -c 'ark-tools version'
  logged "all tools answer" 'Haskell Dockerfile Linter'
  if [[ "$(id -u)" != "0" ]]; then
    mkdir -p "$WORK/readonly" && chmod 555 "$WORK/readonly"
    expect 0 "read-only REPORT_DIR falls back" env REPORT_DIR="$WORK/readonly" ark-tools secret-scan "$WORK/clean"
    logged "the fallback is announced" 'is not writable'
  fi
  if compgen -G "$REPORT_DIR/.ark-tmp.*" > /dev/null; then fail "temporary files left behind"; else ok "no temporary files left behind"; fi
}

[[ $# -eq 0 ]] && set -- secrets tools full
for GROUP in "$@"; do
  declare -F "smoke_$GROUP" >/dev/null || { echo "Unknown group: $GROUP (use secrets, tools, full)" >&2; exit 2; }
  "smoke_$GROUP"
done

echo ""
echo "Smoke: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
