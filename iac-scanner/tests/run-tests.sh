#!/usr/bin/env bash
# run-tests.sh - Testes unitários do ark-tools do iac-scanner
#
# Carrega o ark-tools.sh em "library mode" (sem dispatch) e troca as ferramentas por
# mocks, para testar o que é difícil de provocar com as de verdade: ferramenta que
# quebra, relatório corrompido, contagem que não bate. O comportamento com os binários
# reais fica no run-smoke.sh.
#
# As funções comuns (metadata, envio, envelope) são cópias das do security-scanner e
# são testadas lá; script/tests/test_ark_tools_shared.py garante que são iguais.
#
# Uso (precisa de bash 4.4+ e jq):
# ./tests/run-tests.sh

set -u

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

while IFS= read -r name; do
  unset "$name"
done < <(compgen -e | grep -E '^((ARK|TRIVY|TFLINT|CHECKOV|CONFTEST)_|CKV_|FULL_SCAN_|REPORT_|CI_|GITHUB_|GITLAB_|WORKSPACE$)')

export ARK_TOOLS_LIBRARY_MODE=1 NO_COLOR=1
export REPORT_DIR="$WORK/reports"
export ARK_TOOLS_VERSIONS_FILE="$WORK/versions"
printf 'trivy: 0.1.0\ntflint: 0.2.0\ntflint-ruleset-aws: 0.9.0\ncheckov: 3.0.0\nconftest: 0.4.0\n' > "$ARK_TOOLS_VERSIONS_FILE"

# shellcheck disable=SC1091
source "$PROJECT_DIR/ark-tools.sh"

## O wrapper liga `set -e`; aqui um retorno diferente de zero é o que se testa.
set +e

PASS=0
FAIL=0
section() { printf '\n▶ %s\n' "$1"; }
eq() {
  if [[ "$1" == "$2" ]]; then PASS=$((PASS + 1)); printf '  ✓ %s\n' "$3"; else
    FAIL=$((FAIL + 1)); printf '  ✗ %s\n     expected: %s\n     actual:   %s\n' "$3" "$2" "$1"
  fi
}

PROJECT="$WORK/project"
mkdir -p "$PROJECT"
echo 'resource "terraform_data" "x" {}' > "$PROJECT/main.tf"

## Roda um comando do wrapper do zero, com as ferramentas trocadas por mocks. Deixa o
## código em RC, a saída em $WORK/log e os relatórios em REPORT_DIR.
## Argumentos: $1 função com os mocks | $2...$n comando
run() {
  local mocks="$1"
  shift
  (
    "$mocks"
    run_scan_command "$@"
  ) > "$WORK/log" 2>&1
  RC=$?
}
report() { jq -c "$1" "$REPORT_DIR/${2:-ark-iac-report.json}" 2>/dev/null; }

## Mock de ferramenta: grava o JSON de $OUT, escreve $ERR no stderr e sai com $CODE.
## O Trivy grava em --output; as outras, no stdout.
fake_trivy() {
  while [[ $# -gt 0 ]]; do [[ "$1" == "--output" ]] && printf '%s' "$OUT" > "$2"; shift; done
  printf '%b' "${ERR:-}" >&2
  return "${CODE:-0}"
}
fake_stdout() { printf '%s' "$OUT"; printf '%b' "${ERR:-}" >&2; return "${CODE:-0}"; }

section "gate_levels()"
eq "$(gate_levels trivy)" '["HIGH","CRITICAL"]' "Trivy default"
eq "$(TRIVY_SEVERITY_FAIL='low, critical' gate_levels trivy)" '["LOW","CRITICAL"]' "case and spaces"
eq "$(TRIVY_SEVERITY_FAIL='HIGH,' gate_levels trivy >/dev/null; echo $?)" "1" "a dangling comma is an error"
eq "$(TFLINT_FAILURE_LEVEL=Notice gate_levels tflint)" '["error","warning","notice"]' "TFLint notice includes the levels above"
eq "$(gate_levels checkov)" '["FAILED"]' "Checkov blocks by default"
eq "$(CHECKOV_FAIL_ON_FINDINGS=no gate_levels checkov)" '[]' "Checkov off"
eq "$(CHECKOV_FAIL_ON_FINDINGS=falso gate_levels checkov)" '["FAILED"]' "a typo does not turn Checkov off"

section "tool versions"
eq "$(_tool_version tflint)" "0.2.0" "does not mix up tflint and its rulesets"
eq "$(ARK_TOOLS_VERSIONS_FILE=/nope _tool_version tflint)" "" "no versions file"

section "Trivy"
trivy_ok() { trivy() { OUT='{"Results":[]}' fake_trivy "$@"; }; }
run trivy_ok do_config_scan "$PROJECT"
eq "$RC $(report '.steps[0].gate' ark-iac-report-config-scan.json)" '0 "passed"' "clean report"

trivy_pass_status() { trivy() { OUT='{"Results":[{"Target":"main.tf","Misconfigurations":[{"ID":"X-1","Severity":"HIGH","Status":"PASS"},{"ID":"X-2","Severity":"LOW","Status":"FAIL"}]}]}' fake_trivy "$@"; }; }
run trivy_pass_status do_config_scan "$PROJECT"
eq "$RC $(report '[.findings[] | [.rule_id, .blocking]]' ark-iac-report-config-scan.json)" '0 [["X-2",false]]' "checks with status PASS are not findings"

trivy_crash() { trivy() { OUT='{"Results":[]}' ERR='x\tFATAL\tFatal error\tboom\n' CODE=1 fake_trivy "$@"; }; }
run trivy_crash do_config_scan "$PROJECT"
eq "$RC $(report '[.scan_status, (.errors[0].message | contains("boom"))]' ark-iac-report-config-scan.json)" '2 ["failed",true]' "a crash is an error even with a report on disk"

trivy_garbage() { trivy() { OUT='not json' fake_trivy "$@"; }; }
run trivy_garbage do_config_scan "$PROJECT"
eq "$RC" "2" "an unreadable report is an error"

trivy_nothing() { trivy() { return 0; }; }
echo '{"Results":[]}' > "$REPORT_DIR/trivy-config.json"
run trivy_nothing do_config_scan "$PROJECT"
eq "$RC" "2" "the report of a previous run is not used"

trivy_no_bundle() { trivy() { OUT='{"Results":[]}' ERR='x\tERROR\t[misconfig] Falling back to embedded checks\terr="no network"\n' fake_trivy "$@"; }; }
run trivy_no_bundle do_config_scan "$PROJECT"
eq "$RC" "0" "using the built-in checks is not an error"

section "TFLint"
tflint_ansi() { tflint() { OUT='{"issues":[],"errors":[{"message":"Failed to run in modules/a; exit status 1\n\nFailed to load; main.tf:1,1-2: Bad:\n\n\u001b[31mError\u001b[0m: Bad\n"}]}' CODE=1 fake_stdout; }; }
run tflint_ansi do_tflint_scan "$PROJECT"
eq "$RC $(report '.errors[0].message' ark-iac-report-tflint-scan.json)" '2 "Failed to load; main.tf:1,1-2: Bad (Failed to run in modules/a)"' "error message in one line"

tflint_silent() { tflint() { OUT='{"issues":[],"errors":[]}' CODE=1 fake_stdout; }; }
run tflint_silent do_tflint_scan "$PROJECT"
eq "$RC" "2" "a non-zero exit without errors in the report is still an error"

section "Checkov"
checkov_count() { checkov() { OUT='[{"summary":{"failed":0,"parsing_errors":0},"results":{"failed_checks":[]}},{"summary":{"failed":0,"parsing_errors":2},"results":{"failed_checks":[]}}]' fake_stdout; }; }
run checkov_count do_checkov_scan "$PROJECT"
eq "$RC" "2" "parsing errors that only show up in the count are errors"

checkov_two() { checkov() { OUT='[{"results":{"passed_checks":[{}],"failed_checks":[{"check_id":"A","file_path":"/main.tf","file_line_range":[1,2]}]},"summary":{"parsing_errors":0}},{"results":{"failed_checks":[{"check_id":"B","severity":"HIGH","file_path":"/k8s/x.yaml","file_line_range":[0,0]}]},"summary":{"parsing_errors":0}}]' fake_stdout; }; }
run checkov_two do_checkov_scan "$PROJECT"
eq "$RC $(report '[.findings[] | [.rule_id, .severity, .file, .start_line]]' ark-iac-report-checkov-scan.json)" '1 [["B","HIGH","k8s/x.yaml",null],["A",null,"main.tf",1]]' "one report per framework"
eq "$(report '[.report[].results | has("passed_checks")]' ark-report-checkov-scan.json)" '[false,false]' "passed checks are dropped"

checkov_module() { checkov() { OUT='{"results":{"failed_checks":[{"check_id":"A","file_path":"/../../reports/.ark-tmp.x1Y2z3/modules/github.com/org/mod/abc/main.tf","file_line_range":[1,2]}]},"summary":{"parsing_errors":0}}' fake_stdout; }; }
run checkov_module do_checkov_scan "$PROJECT"
eq "$(report '.findings[0].file' ark-iac-report-checkov-scan.json)" '"github.com/org/mod/abc/main.tf"' "a downloaded module has a stable path"

checkov_noise() { checkov() { OUT='{"passed":0}{"x":1}' fake_stdout; }; }
run checkov_noise do_checkov_scan "$PROJECT"
eq "$RC" "2" "two documents in the output are an error"

section "exit code of several tools"
mixed() {
  trivy() { OUT='{"Results":[{"Target":"main.tf","Misconfigurations":[{"ID":"X","Severity":"CRITICAL"}]}]}' fake_trivy "$@"; }
  tflint() { OUT='{"issues":[],"errors":[]}' fake_stdout; }
  checkov() { OUT='' ERR='crash' CODE=1 fake_stdout; }
}
run mixed do_full_scan "$PROJECT"
eq "$RC $(report '[.steps[] | [.scan_status, .gate, .exit_code]]')" '2 [["success","failed",1],["success","passed",0],["failed",null,2],["skipped",null,0]]' "an error wins over a gate, and every tool runs"
CHECKOV_EXIT_CODE=0 TRIVY_EXIT_CODE=5 run mixed do_full_scan "$PROJECT"
eq "$RC $(report '[.scan_status, .exit_code]')" '5 ["failed",5]' "CHECKOV_EXIT_CODE=0 leaves the code to the other gate"
eq "$(grep -c 'CHECKOV EXECUTION FAILED' "$WORK/log")" "1" "and the failure is still highlighted"

section "names of .tofu files"
TARGET="$WORK/names"
mkdir -p "$TARGET/a.b+c [1]"
echo '{}' > "$TARGET/a.b+c [1]/x&y#z.tofu.json"
echo 'x = 1' > "$TARGET/main.tofu"
names() { trivy() { printf 'x\tERROR\t[terraform parser] Error parsing file\tmodule="root" file_path="main.tf" err="main.tf:1: bad, not my-main.tf"\n' >&2; OUT="$(jq -n --arg d "$PWD" '{Results: [{Target: "a.b+c [1]/x&y#z.tf.json"}, {Target: ($d + "/main.tf")}, {Target: "./main.tf"}, {Target: "other/main.tf"}]}')" fake_trivy "$@"; }; }
run names do_config_scan "$TARGET"
eq "$(jq -c '[.Results[].Target]' "$REPORT_DIR/trivy-config.json")" "[\"a.b+c [1]/x&y#z.tofu.json\",\"$(cd "$TARGET" && pwd -P)/main.tofu\",\"./main.tofu\",\"other/main.tf\"]" "only converted files are renamed back"
eq "$(report '.errors[0]' ark-iac-report-config-scan.json)" '{"tool":"trivy","file":"main.tofu","message":"main.tofu:1: bad, not my-main.tf"}' "in messages too"

section "copy that fails"
no_space() { trivy() { OUT='{"Results":[]}' fake_trivy "$@"; }; tar() { return 1; }; }
run no_space do_config_scan "$TARGET"
eq "$RC $(report '.errors[0].tool' ark-iac-report-config-scan.json)" '2 "ark-tools"' "is an error, not a clean scan"
eq "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'ark-src.*' -newer "$ARK_TOOLS_VERSIONS_FILE" | wc -l)" "0" "and the copy is removed"

printf '\nPassed: %d, failed: %d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
