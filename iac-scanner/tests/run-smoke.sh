#!/usr/bin/env bash
# run-smoke.sh - Teste do ark-tools com os binários reais da imagem
#
# O run-tests.sh usa mocks e não percebe quando uma ferramenta muda de contrato. Este
# script roda dentro da imagem montada, com Trivy, TFLint, Checkov e Conftest de
# verdade, e confere o que mais importa: com problema tem de bloquear, sem problema tem
# de passar e, quando algo não pôde ser lido, tem de sair com erro. Cada relatório
# gerado é validado com o JSON Schema que ele declara.
#
# Não usa rede. Precisa rodar sem ser root: um teste depende de um arquivo ilegível.
#
# Uso (a partir de iac-scanner/):
# docker run --rm --network none --user app --entrypoint bash \
#   -v "$PWD/tests:/tests:ro" iac-scanner:local /tests/run-smoke.sh
#
# Sem argumentos roda todos os grupos, em paralelo. Para rodar só alguns, informe os
# nomes: verdict, tofu, errors, config, policies, cli.

set -u

GROUPS_ALL=(verdict tofu errors config policies cli)

if [[ "$(id -u)" == "0" ]]; then
  echo "ERROR: run as a non-root user (docker run --user app)" >&2
  exit 2
fi

## Cada grupo roda em um processo; a saída aparece inteira, um grupo por vez.
if [[ "${SMOKE_GROUP:-}" == "" ]]; then
  [[ $# -gt 0 ]] && GROUPS_ALL=("$@")
  LOGS="$(mktemp -d)"
  trap 'rm -rf "${LOGS:?}"' EXIT
  for name in "${GROUPS_ALL[@]}"; do
    SMOKE_GROUP="$name" bash "${BASH_SOURCE[0]}" > "$LOGS/$name" 2>&1 &
    pids+=("$!")
  done
  status=0
  for i in "${!GROUPS_ALL[@]}"; do
    wait "${pids[$i]}" || status=1
    cat "$LOGS/${GROUPS_ALL[$i]}"
  done
  [[ $status -eq 0 ]] && printf '\nAll groups passed.\n' || printf '\nThere are failures.\n'
  exit $status
fi

WORK="$(mktemp -d)"
trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "${WORK:?}"' EXIT
LOG="$WORK/output.log"
export REPORT_DIR="$WORK/reports"
## Pasta temporária própria: os grupos rodam ao mesmo tempo.
export TMPDIR="$WORK/tmp"
mkdir "$TMPDIR"

## Variáveis do CI que executa o teste não podem interferir no resultado.
while IFS= read -r name; do
  unset "$name"
done < <(compgen -e | grep -E '^((ARK|TRIVY|TFLINT|CHECKOV|CONFTEST)_EXIT_CODE$|TRIVY_(SEVERITY|FORMAT|OUTPUT|IGNORE)|TFLINT_(CONFIG|FAILURE|INIT)|CHECKOV_|CKV_|CONFTEST_|FULL_SCAN_|REPORT_(URL|TOKEN|FAIL|SEND)|CI_|GITHUB_|GITLAB_|BUILD_|WORKSPACE$)')

## Sem rede, evita a espera pela falha do download das regras do Trivy.
export TRIVY_SKIP_CHECK_UPDATE=true

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() {
  FAIL=$((FAIL + 1)); printf '  ✗ %s\n' "$1"
  [[ -s "$LOG" ]] && sed 's/^/      | /' "$LOG" | tail -n 40
}
section() { printf '\n▶ %s\n' "$1"; }

## Confere todos os relatórios da pasta com o schema e a versão que cada um declara.
validate_reports() {
  /opt/checkov/bin/python - "$REPORT_DIR" /usr/local/share/ark-tools <<'PY'
import json, pathlib, sys
from jsonschema import Draft202012Validator

reports, schemas = map(pathlib.Path, sys.argv[1:])
failures = 0


def check(document, name):
  global failures
  schema = json.loads((schemas / f"{document['schema']}.schema.v{document['version']}.json").read_text("utf-8"))
  for error in Draft202012Validator(schema).iter_errors(document):
    failures += 1
    print(f"{name}: {error.json_path}: {error.message[:300]}")


paths = sorted([*reports.glob("ark-*.json"), *reports.glob("full-scan-report.json")])
for path in paths:
  document = json.loads(path.read_text("utf-8"))
  check(document, path.name)
  if "iac_report" in document:
    check(document["iac_report"], f"{path.name} (iac_report)")
if not paths:
  print("no report was written")
sys.exit(1 if failures or not paths else 0)
PY
}

## Executa um comando de scan, confere o código de saída e valida os relatórios.
## Argumentos: $1 código esperado | $2 nome | $3...$n comando
scan() {
  local want="$1" name="$2" got=0
  shift 2
  rm -rf "${REPORT_DIR:?}"
  "$@" > "$LOG" 2>&1 || got=$?
  if [[ $got -ne $want ]]; then
    fail "$name: expected exit $want, got $got"
  elif ! validate_reports >> "$LOG" 2>&1; then
    fail "$name: a report does not follow its schema"
  else
    ok "$name (exit $got)"
  fi
}

## Uso inválido: sai com 2 e não grava relatório.
usage_error() {
  local name="$1" got=0
  shift
  rm -rf "${REPORT_DIR:?}"
  "$@" > "$LOG" 2>&1 || got=$?
  if [[ $got -eq 2 ]] && ! compgen -G "$REPORT_DIR/*.json" >/dev/null; then ok "$name (exit 2, no report)"; else fail "$name: exit $got"; fi
}

## Confere uma expressão jq em um relatório (default: ark-iac-report.json).
check() {
  if jq -e "$2" "$REPORT_DIR/${3:-ark-iac-report.json}" >/dev/null 2>&1; then ok "$1"; else
    fail "$1: ${3:-ark-iac-report.json} does not match $2"
    jq -c '{steps: [.steps[] | [.name, .scan_status, .gate, .findings, .exit_code]], opentofu, errors, warnings}' "$REPORT_DIR/${3:-ark-iac-report.json}" 2>/dev/null | sed 's/^/      > /'
  fi
}
logged() { if grep -qE -- "$2" "$LOG"; then ok "$1"; else fail "$1: '$2' not in the log"; fi; }
not_logged() { if grep -qE -- "$2" "$LOG"; then fail "$1: '$2' in the log"; else ok "$1"; fi; }

## --- Projetos ----------------------------------------------------------------
settings() {
  cat <<'EOF'
terraform {
  required_version = ">= 1.8"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}
EOF
}
## Porta 22 aberta para o mundo: Trivy (HIGH) e Checkov (CKV_AWS_24) acusam.
open_group() {
  cat <<'EOF'
resource "aws_security_group" "open" {
  name        = "open"
  description = "test"
  ingress {
    description = "ssh"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}
EOF
}
## Tipo de instância que não existe: só o TFLint, com as regras da AWS, acusa.
bad_instance() { printf 'resource "aws_instance" "i" {\n  ami           = "ami-12345678"\n  instance_type = "t2.mega"\n}\n'; }
harmless() { printf 'resource "terraform_data" "x" {}\n'; }

project() { mkdir -p "$WORK/$1"; echo "$WORK/$1"; }

BAD="$(project bad)"
{ settings; open_group; bad_instance; } > "$BAD/main.tf"
CLEAN="$(project clean)"
{ settings; harmless; } > "$CLEAN/main.tf"

mkdir -p "$WORK/policy" "$WORK/policy-other"
cat > "$WORK/policy/groups.rego" <<'EOF'
package main

deny contains msg if {
  some name
  input.resource.aws_security_group[name]
  msg := sprintf("security group %s is not allowed", [name])
}

warn contains msg if {
  not input.terraform
  msg := "no terraform block"
}
EOF
sed 's/^package main/package company.network/' "$WORK/policy/groups.rego" > "$WORK/policy-other/groups.rego"

## --- Grupos ------------------------------------------------------------------
smoke_verdict() {
  section "verdict of each tool"
  scan 1 "a project with problems blocks" ark-tools full-scan "$BAD"
  check "Trivy blocks on the open port" '.findings | any(.tool == "trivy" and .rule_id == "AWS-0107" and .blocking and .file == "main.tf" and .start_line == 18)'
  check "TFLint blocks on the invalid type" '.findings | any(.tool == "tflint" and .rule_id == "aws_instance_invalid_type" and .blocking and .file == "main.tf" and .start_line == 23)'
  check "Checkov blocks on the open port" '.findings | any(.tool == "checkov" and .rule_id == "CKV_AWS_24" and .blocking and .file == "main.tf" and .resource == "aws_security_group.open")'
  check "Conftest is skipped without policies" '.steps[3] | .name == "conftest_scan" and .scan_status == "skipped" and .exit_code == 0'
  check "tool versions are recorded" '[.steps[:3][].tool_version | test("^[0-9]+\\.")] == [true, true, true]'
  check "summary matches the findings" '.summary.findings == (.findings | length) and .summary.blocking == ([.findings[] | select(.blocking)] | length) and .summary.by_tool.tflint.by_severity.error == 1'
  check "envelope has the output of each tool" '.version == "1.4" and .image_family == "iac-scanner" and (.results.config_scan.Results | length) > 0 and (.results.tflint_scan.issues | length) > 0 and (.results.checkov_scan.summary.failed) > 0 and .results.conftest_scan == null' full-scan-report.json
  check "envelope carries the findings report" '.iac_report.schema == "ark-iac-report" and .iac_report.exit_code == 1' full-scan-report.json

  scan 0 "a clean project passes" ark-tools full-scan "$CLEAN"
  check "every gate passed" '[.steps[:3][].gate] == ["passed", "passed", "passed"] and .summary.findings == 0 and .errors == []'

  section "exit codes and gates"
  scan 0 "ARK_EXIT_CODE=0 only reports" env ARK_EXIT_CODE=0 ark-tools full-scan "$BAD"
  check "the gates stay as failed in the report" '[.steps[:3][].gate] == ["failed", "failed", "failed"] and .exit_code == 0'
  scan 7 "the code of one tool overrides the general one" env ARK_EXIT_CODE=0 TFLINT_EXIT_CODE=7 ark-tools full-scan --tools trivy,tflint "$BAD"
  scan 0 "TFLINT_FAILURE_LEVEL=none turns the gate off" env TFLINT_FAILURE_LEVEL=none ark-tools tflint-scan "$BAD"
  check "the gate is recorded as disabled" '.steps[0].gate == "disabled" and .steps[0].findings >= 1 and (.findings | all(.blocking | not))' ark-iac-report-tflint-scan.json
  scan 0 "TRIVY_SEVERITY_FAIL narrows the gate" env TRIVY_SEVERITY_FAIL=critical ark-tools config-scan "$BAD"
  scan 0 "CHECKOV_FAIL_ON_FINDINGS=false turns the gate off" env CHECKOV_FAIL_ON_FINDINGS=false ark-tools checkov-scan "$BAD"
  scan 1 "a typo does not turn it off" env CHECKOV_FAIL_ON_FINDINGS=flase ark-tools checkov-scan "$BAD"
  check "envelope of a single command" '.command == "checkov-scan" and .tool == "checkov" and (.report.results | has("passed_checks") | not) and (.report.summary.passed > 0)' ark-report-checkov-scan.json
}

smoke_tofu() {
  section "OpenTofu files"
  local dir
  dir="$(project "tofu/with space é")"
  mkdir -p "$dir/modules/sg" "$dir/.terraform/providers/x" "$WORK/shared"
  { settings; printf 'module "sg" {\n  source = "./modules/sg"\n}\n'; } > "$dir/main.tofu"
  open_group > "$dir/modules/sg/main.tofu"
  { settings; bad_instance; } > "$dir/same.tf"
  harmless > "$dir/same.tofu"
  echo '{"resource":{"aws_s3_bucket":{"b":{"bucket":"x","acl":"public-read"}}}}' > "$dir/bucket.tofu.json"
  bad_instance > "$WORK/shared/linked.tofu"
  ln -s ../../shared/linked.tofu "$dir/linked.tofu"
  dd if=/dev/zero of="$dir/.terraform/providers/x/provider" bs=1024 count=64 2>/dev/null
  local before after
  before="$(cd "$dir" && find . -type f -exec sha256sum {} + | sort; find "$dir" | sort)"

  scan 1 "problems in .tofu files block" ark-tools full-scan --policy "$WORK/policy" "$dir"
  after="$(cd "$dir" && find . -type f -exec sha256sum {} + | sort; find "$dir" | sort)"
  if [[ "$before" == "$after" ]]; then ok "the project is not changed"; else fail "the project was changed"; fi
  check "Trivy, Checkov and Conftest see the module" '[.findings[] | select(.file == "modules/sg/main.tofu") | .tool] | unique == ["checkov", "conftest", "tflint", "trivy"]'
  check ".tofu.json is read" '.findings | any(.file == "bucket.tofu.json")'
  check "a link to outside the project is read" '.findings | any(.file == "linked.tofu" and .rule_id == "aws_instance_invalid_type")'
  check "converted and ignored files are listed" '.opentofu == {converted_files: ["bucket.tofu.json", "linked.tofu", "main.tofu", "modules/sg/main.tofu", "same.tofu"], ignored_files: ["same.tf"]}'
  check "the .tf that OpenTofu ignores is not checked" '[.findings[] | select(.rule_id == "aws_instance_invalid_type") | .file] == ["linked.tofu"]'
  if grep -rqE 'ark-src|main\.tf"|main\.tf:' "$REPORT_DIR" "$LOG"; then fail "the temporary copy leaks into the reports or the log"; else ok "reports and log only have the original names"; fi
  if compgen -G "$TMPDIR/ark-src.*" >/dev/null || compgen -G "$REPORT_DIR/.ark-tmp.*" >/dev/null; then fail "temporary files were left behind"; else ok "temporary files are removed"; fi

  section "local modules outside the target"
  dir="$(project outside)"
  mkdir -p "$dir/modules/sg" "$dir/envs/dev/sub"
  open_group > "$dir/modules/sg/main.tofu"
  { settings; printf 'module "sg" {\n  source = "../../modules/sg"\n}\n'; } > "$dir/envs/dev/main.tofu"
  printf '# module "old" { source = "../../old" }\nresource "terraform_data" "f" {\n  provisioner "file" {\n    source = "../../../../x.zip"\n  }\n}\nmodule "in" {\n  source = "../sub"\n}\n' > "$dir/envs/dev/sub/main.tofu"
  scan 2 "a module that is not in the copy is an error" ark-tools checkov-scan "$dir/envs/dev"
  check "that says which one" '[.errors[] | [.tool, .file]] == [["ark-tools", "main.tofu"]] and (.errors[0].message | contains("../../modules/sg"))' ark-iac-report-checkov-scan.json
  rm "$dir/envs/dev/sub/main.tofu"
  scan 1 "from the root of the project it is checked" ark-tools checkov-scan "$dir"
  mv "$dir/envs/dev/main.tofu" "$dir/envs/dev/main.tf"
  mv "$dir/modules/sg/main.tofu" "$dir/modules/sg/main.tf"
  scan 1 "with .tf there is no copy, and the module is followed" ark-tools checkov-scan "$dir/envs/dev"

  section "reports inside the project"
  dir="$(project inside)"
  { settings; open_group; } > "$dir/main.tofu"
  local first
  REPORT_DIR="$dir/scan-reports" scan 1 "first run" env REPORT_DIR="$dir/scan-reports" ark-tools full-scan "$dir"
  first="$(jq -c '[.findings[] | [.tool, .rule_id, .file]]' "$dir/scan-reports/ark-iac-report.json")"
  cp "$dir/scan-reports/full-scan-report.json" "$dir/scan-reports/old.json"
  env REPORT_DIR="$dir/scan-reports" ark-tools full-scan "$dir" > "$LOG" 2>&1
  if [[ -n "$first" && "$first" == "$(jq -c '[.findings[] | [.tool, .rule_id, .file]]' "$dir/scan-reports/ark-iac-report.json")" ]]; then
    ok "old reports are not scanned"
  else
    fail "old reports change the result"
  fi
}

smoke_errors() {
  section "files that cannot be read"
  local dir
  dir="$(project broken)"
  mkdir -p "$dir/modules/net"
  { settings; open_group; } > "$dir/main.tf"
  printf 'resource "x" {{{\n' > "$dir/modules/net/other.tofu"
  scan 2 "a file with a syntax error fails the scan" ark-tools full-scan --policy "$WORK/policy" "$dir"
  check "the four steps failed" '[.steps[] | .scan_status] | unique == ["failed"]'
  check "the four tools are in the errors, with the original name" '([.errors[].tool] | unique) == ["checkov", "conftest", "tflint", "trivy"] and ([.errors[] | (.file // "") + .message | contains("modules/net/other.tofu") or contains("other.tofu")] | all)'
  check "what was found is still reported" '.findings | any(.rule_id == "AWS-0107")'
  logged "the failure stands out in the log" 'EXECUTION FAILED, SCAN INCOMPLETE'
  scan 0 "ARK_EXIT_CODE=0 also covers it" env ARK_EXIT_CODE=0 ark-tools full-scan --tools trivy,tflint "$dir"
  check "but the report says that it failed" '.scan_status == "failed" and .exit_code == 0'

  dir="$(project unreadable)"
  { settings; harmless; } > "$dir/main.tf"
  open_group > "$dir/secret.tofu"
  chmod 000 "$dir/secret.tofu"
  scan 2 "a file without read permission fails the scan" ark-tools full-scan --tools trivy,checkov "$dir"
  check "the file is named" '.errors | any(.tool == "ark-tools" and .file == "secret.tofu")'

  dir="$(project closed)"
  { settings; harmless; } > "$dir/main.tf"
  mkdir "$dir/modules"
  open_group > "$dir/modules/main.tf"
  chmod 000 "$dir/modules"
  scan 2 "a closed directory fails the scan" ark-tools checkov-scan "$dir"
  chmod 755 "$dir/modules"

  section "files that are not OpenTofu/Terraform"
  dir="$(project templates)"
  { settings; harmless; } > "$dir/main.tf"
  printf '{ "Statement": [ ${jsonencode(statement)} ] }\n' > "$dir/policy.json"
  : > "$dir/empty.json"
  scan 0 "a JSON template does not fail the scan" ark-tools full-scan "$dir"
  check "but it is in the warnings" '.errors == [] and ([.warnings[].file] | sort) == ["empty.json", "policy.json"]'
  printf '{ "resource": ' > "$dir/broken.tf.json"
  scan 2 "a broken .tf.json does" ark-tools checkov-scan "$dir"

  ## Como no GitLab, que só guarda artefatos e cache de dentro do projeto. Sem .tofu não há
  ## cópia temporária: as ferramentas leem a pasta em que o ark-tools grava.
  section "reports inside the project"
  dir="$(project inside)"
  { settings; open_group; } > "$dir/main.tf"
  REPORT_DIR="$dir/scan-reports" scan 1 "the scan does not read its own reports" ark-tools full-scan "$dir"
  cp "$dir/scan-reports/ark-iac-report.json" "$WORK/first.json"
  REPORT_DIR="$dir/scan-reports" ark-tools full-scan "$dir" >/dev/null 2>&1 || true
  if jq -e -s '(.[0] | .errors == [] and .warnings == [] and (.findings | length > 1)) and .[0].findings == .[1].findings' \
    "$WORK/first.json" "$dir/scan-reports/ark-iac-report.json" >/dev/null; then ok "nor the ones of the previous run"; else fail "the second run differs"; fi

  section "remote modules"
  dir="$(project remote)"
  { settings; printf 'module "g" {\n  source = "git::https://example.invalid/x.git?ref=0123456789abcdef0123456789abcdef01234567"\n}\n'; } > "$dir/main.tofu"
  scan 0 "a module that cannot be downloaded does not fail the scan" ark-tools full-scan "$dir"
  check "but it is in the warnings" '([.warnings[].tool] | unique) == ["checkov", "trivy"] and (.warnings | any(.file == "main.tofu"))'
}

smoke_config() {
  section "configuration of the tools"
  local dir version
  dir="$(project tflint-own)"
  { settings; bad_instance; } > "$dir/main.tf"
  printf 'plugin "terraform" {\n  enabled = false\n}\n' > "$dir/.tflint.hcl"
  scan 0 "the .tflint.hcl of the project is used" ark-tools tflint-scan "$dir"
  logged "and the log says so" 'using the .tflint.hcl of the project'
  scan 1 "TFLINT_CONFIG wins over it" env TFLINT_CONFIG=/usr/local/share/ark-tools/tflint.hcl ark-tools tflint-scan "$dir"

  ## Se o Dockerfile e o tflint.hcl se desencontrarem, a regra fica na imagem sem rodar.
  ## As regras terraform são as embutidas no TFLint, que as mostra com "-bundled".
  TFLINT_PLUGIN_DIR=/opt/tflint/plugins tflint --version --config /usr/local/share/ark-tools/tflint.hcl > "$LOG" 2>&1
  if diff <(sed -n 's/^tflint-ruleset-\(.*\): /\1 /p' /etc/ark-tools-versions | sort) \
    <(sed -n 's/^+ ruleset\.\(.*\) (\(.*\))$/\1 \2/p' "$LOG" | grep -v -- '-bundled$' | sort) >> "$LOG"; then
    ok "the image config loads every ruleset of the image"
  else
    fail "the image config does not load the rulesets of the image"
  fi
  logged "and the terraform rules built into TFLint" '^\+ ruleset\.terraform \(.*-bundled\)$'

  dir="$(project azure)"
  printf 'resource "azurerm_linux_virtual_machine" "vm" {\n  size = "Standard_NOPE"\n}\n' > "$dir/main.tf"
  scan 1 "the Azure rules run by default" ark-tools tflint-scan "$dir"
  check "and block on the invalid size" '.findings | any(.rule_id == "azurerm_linux_virtual_machine_invalid_size" and .blocking and .start_line == 2)' ark-iac-report-tflint-scan.json

  dir="$(project tflint-own)"
  version="$(sed -n 's/^tflint-ruleset-aws: //p' /etc/ark-tools-versions)"
  printf 'plugin "aws" {\n  enabled = true\n  version = "%s"\n  source  = "github.com/terraform-linters/tflint-ruleset-aws"\n}\n' "$version" > "$dir/.tflint.hcl"
  scan 1 "a plugin pinned to the version of the image works" ark-tools tflint-scan "$dir"
  sed -i 's/version = .*/version = "0.1.0"/' "$dir/.tflint.hcl"
  scan 2 "another version is an error" ark-tools tflint-scan "$dir"
  logged "with the way out" 'TFLINT_INIT=true'
  printf 'config {\n  nope = \n' > "$dir/.tflint.hcl"
  scan 2 "an invalid config is an error" ark-tools tflint-scan "$dir"
  scan 2 "a missing TFLINT_CONFIG is an error" env TFLINT_CONFIG=nope.hcl ark-tools tflint-scan "$dir"
  scan 2 "an invalid TFLINT_FAILURE_LEVEL is an error" env TFLINT_FAILURE_LEVEL=eror ark-tools tflint-scan "$BAD"
  scan 2 "an invalid TRIVY_SEVERITY_FAIL is an error" env TRIVY_SEVERITY_FAIL=HIHG ark-tools config-scan "$BAD"

  dir="$(project ignore)"
  cp "$BAD/main.tf" "$dir/"
  printf 'AWS-0107\nAWS-0028\nAWS-0131\n' > "$dir/.trivyignore"
  scan 0 "the .trivyignore of the project is used" ark-tools config-scan "$dir"
  scan 2 "a missing TRIVY_IGNOREFILE is an error" env TRIVY_IGNOREFILE=nope ark-tools config-scan "$BAD"
  scan 1 "TRIVY_FORMAT writes an extra report" env TRIVY_FORMAT=sarif ark-tools config-scan "$BAD"
  if jq -e '.runs[0].results | length > 0' "$REPORT_DIR/trivy-config.sarif" >/dev/null 2>&1; then ok "the SARIF report is there"; else fail "no SARIF report"; fi

  scan 0 "CKV_CHECK selects the checks" env CKV_CHECK=CKV_AWS_260 ark-tools checkov-scan "$BAD"
  scan 1 "empty variables count as not set" env CKV_CHECK= CKV_SKIP_CHECK= CKV_FRAMEWORK= CHECKOV_FAIL_ON_FINDINGS= DOWNLOAD_EXTERNAL_MODULES= ark-tools checkov-scan "$BAD"
  check "all checks ran" '.findings | length > 1' ark-iac-report-checkov-scan.json
  scan 0 "an id that does not exist in CKV_CHECK" env CKV_CHECK=CKV_AWS_999999 ark-tools checkov-scan "$BAD"
  check "is a warning in the report" '.warnings | length == 1 and .[0].tool == "checkov"' ark-iac-report-checkov-scan.json
  scan 1 "flags after -- reach the tool" ark-tools checkov-scan "$BAD" -- --check CKV_AWS_24
  check "only that check ran" '[.findings[].rule_id] == ["CKV_AWS_24"]' ark-iac-report-checkov-scan.json
  scan 2 "an invalid framework is an error" env CKV_FRAMEWORK=nope ark-tools checkov-scan "$BAD"
  printf 'skip-check:\n  - CKV_AWS_24\n' > "$dir/.checkov.yaml"
  scan 1 "the .checkov.yaml of the project is used" ark-tools checkov-scan "$dir"
  check "and the check is skipped" '.findings | length > 0 and all(.rule_id != "CKV_AWS_24")' ark-iac-report-checkov-scan.json
}

smoke_policies() {
  section "Conftest"
  local dir
  scan 1 "a deny rule blocks" ark-tools conftest-scan --policy "$WORK/policy" "$BAD"
  check "the finding is normalized" '.findings == [{tool: "conftest", rule_id: "main.deny", severity: "failure", blocking: true, title: null, message: "security group open is not allowed", resolution: null, file: "main.tf", start_line: null, end_line: null, resource: null, url: null}]' ark-iac-report-conftest-scan.json
  check "the other tools are recorded as skipped" '[.steps[].scan_status] == ["skipped", "skipped", "skipped", "success"] and .command == "full-scan" and .iac_report.command == "conftest-scan"' ark-report-conftest-scan.json
  scan 0 "a project that follows the policy passes" ark-tools conftest-scan --policy "$WORK/policy" "$CLEAN"
  scan 1 "policies outside package main are evaluated" env CONFTEST_POLICY="$WORK/policy-other" ark-tools conftest-scan "$BAD"
  scan 1 "CONFTEST_NAMESPACE selects the package" env CONFTEST_NAMESPACE=company.network ark-tools conftest-scan --policy "$WORK/policy-other" "$BAD"
  scan 2 "a namespace without rules is an error" env CONFTEST_NAMESPACE=nope ark-tools conftest-scan --policy "$WORK/policy" "$BAD"
  logged "and the log says why" 'no rule was evaluated'
  scan 1 "CONFTEST_* of the tool itself does not leak" env CONFTEST_OUTPUT=table CONFTEST_NO_FAIL=true ark-tools conftest-scan --policy "$WORK/policy" "$BAD"

  scan 2 "a policy that does not exist is an error" ark-tools conftest-scan --policy "$WORK/nope" "$BAD"
  scan 2 "a directory without .rego is an error" ark-tools conftest-scan --policy "$CLEAN" "$BAD"
  mkdir -p "$WORK/policy-broken"; echo 'package main deny {' > "$WORK/policy-broken/x.rego"
  scan 2 "a policy with a syntax error is an error" ark-tools conftest-scan --policy "$WORK/policy-broken" "$BAD"
  usage_error "conftest-scan without policies" ark-tools conftest-scan "$BAD"

  dir="$(project with-policy)"
  { open_group; } > "$dir/main.tofu"
  cp -r "$WORK/policy" "$dir/policy"
  scan 1 "a policy path relative to the project works" ark-tools conftest-scan --policy policy "$dir"
  check "the name of the .tofu file is kept" '[.findings[].file] | unique == ["main.tofu"]' ark-iac-report-conftest-scan.json
  scan 0 "a policy directory is not used unless asked" ark-tools full-scan --tools conftest "$dir"
  logged "but the log mentions it" 'policy/ has .rego files but was not used'

  dir="$(project manifests)"
  mkdir -p "$dir/k8s" "$dir/chart"
  printf 'kind: Pod\nresource:\n  aws_security_group:\n    x: {}\n' > "$dir/k8s/pod.yaml"
  printf '{{- if .Values.x }}\nkind: [\n' > "$dir/chart/template.yaml"
  scan 0 "without Terraform files there is nothing to evaluate" ark-tools full-scan --tools conftest --policy "$WORK/policy" "$dir"
  check "and the step is skipped" '.steps[3].scan_status == "skipped"'
  scan 1 "CONFTEST_FILES selects other files" env CONFTEST_FILES='k8s/*.yaml' ark-tools conftest-scan --policy "$WORK/policy" "$dir"
  scan 0 "warn rules do not block" env CONFTEST_FILES='*.tf' ark-tools conftest-scan --policy "$WORK/policy" "$CLEAN"
  harmless > "$dir/main.tf"
  scan 0 "a warning is only reported" ark-tools conftest-scan --policy "$WORK/policy" "$dir"
  scan 1 "CONFTEST_FAIL_ON_WARN=true makes it block" env CONFTEST_FAIL_ON_WARN=true ark-tools conftest-scan --policy "$WORK/policy" "$dir"

  mkdir -p "$WORK/policy-data"
  printf 'package main\n\ndeny contains msg if {\n  count(input) > 1\n  data.settings.block\n  msg := "combined"\n}\n' > "$WORK/policy-data/x.rego"
  mkdir -p "$WORK/data"; echo '{"settings":{"block":true}}' > "$WORK/data/settings.json"
  cp "$BAD/main.tf" "$dir/other.tf"
  scan 1 "CONFTEST_COMBINE and CONFTEST_DATA reach the policy" env CONFTEST_COMBINE=true CONFTEST_DATA="$WORK/data" ark-tools conftest-scan --policy "$WORK/policy-data" "$dir"
  check "a combined finding has no file" '.findings | length == 1 and .[0].file == null' ark-iac-report-conftest-scan.json
}

smoke_cli() {
  section "usage"
  usage_error "unknown option" ark-tools full-scan --nope "$BAD"
  usage_error "unknown tool" ark-tools full-scan --tools trivy,tflnt "$BAD"
  usage_error "target that does not exist" ark-tools full-scan "$WORK/nope"
  usage_error "target that is a file" ark-tools config-scan "$BAD/main.tf"
  usage_error "two targets" ark-tools config-scan "$BAD" "$CLEAN"
  usage_error "--tools in a single command" ark-tools tflint-scan --tools trivy "$BAD"
  usage_error "flags after -- in the full-scan" ark-tools full-scan "$BAD" -- --x
  usage_error "unknown command" ark-tools nope
  if ark-tools full-scan --help 2>&1 | grep -q -- '--policy' && ark-tools help | grep -q 'CONFTEST_POLICY' && ark-tools version | grep -q '^checkov: [0-9]'; then
    ok "help and version"
  else
    fail "help or version"
  fi
  if [[ "$(echo 'echo from-shell' | ark-tools sh)" == "from-shell" ]]; then ok "sh passes through (GitLab CI)"; else fail "sh does not pass through"; fi

  section "metadata and target"
  scan 0 "the CI directory is the default target" env GITLAB_CI=true CI_PROJECT_DIR="$CLEAN" CI_COMMIT_REF_NAME=main CI_COMMIT_SHA=0123456789abcdef0123456789abcdef01234567 ark-tools config-scan --user someone
  check "CI metadata is in both reports" '.metadata.ci.platform == "gitlab" and .metadata.scm.branch == "main" and .metadata.ci.user == "someone" and .iac_report.metadata == .metadata' ark-report-config-scan.json
  mkdir -p "$WORK/empty"
  scan 0 "no Terraform file: TFLint is skipped" ark-tools tflint-scan "$WORK/empty"
  check "and the report says so, with a warning" '.steps[0].scan_status == "skipped" and (.warnings | length == 1 and .[0].tool == "ark-tools")' ark-iac-report-tflint-scan.json

  section "webhook"
  python3 - "$WORK/received" <<'PY' &
import http.server, sys

class Handler(http.server.BaseHTTPRequestHandler):
  def do_POST(self):
    body = self.rfile.read(int(self.headers["Content-Length"]))
    open(sys.argv[1], "wb").write(body)
    open(sys.argv[1] + ".headers", "w").write(str(self.headers))
    self.send_response(204)
    self.end_headers()

  def log_message(self, *args):
    pass

http.server.HTTPServer(("127.0.0.1", 18080), Handler).serve_forever()
PY
  local server=$!
  for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/18080) 2>/dev/null && break; sleep 0.1; done
  scan 1 "the report is sent when a gate blocks" env REPORT_URL=http://127.0.0.1:18080/x REPORT_TOKEN=abc ark-tools full-scan --tools tflint "$BAD"
  if jq -e '.schema == "ark-report-tools" and .version == "1.4" and .iac_report.schema == "ark-iac-report"' "$WORK/received" >/dev/null 2>&1 \
    && grep -qi '^x-ark-payload: report' "$WORK/received.headers" && grep -qi '^authorization: bearer abc' "$WORK/received.headers"; then
    ok "the destination gets the envelope with the findings"
  else
    fail "wrong payload"
  fi
  kill "$server"; wait "$server" 2>/dev/null
  scan 0 "a failed upload does not fail the scan by default" env REPORT_URL=http://127.0.0.1:18080/x ark-tools tflint-scan "$CLEAN"
  scan 2 "REPORT_FAIL_ON_ERROR=true makes it fail" env REPORT_URL=http://127.0.0.1:18080/x REPORT_FAIL_ON_ERROR=true ark-tools tflint-scan "$CLEAN"
}

declare -F "smoke_$SMOKE_GROUP" >/dev/null || { echo "Unknown group: $SMOKE_GROUP" >&2; exit 2; }
"smoke_$SMOKE_GROUP"

printf '\n[%s] passed: %d, failed: %d\n' "$SMOKE_GROUP" "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
