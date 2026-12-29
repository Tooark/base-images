#!/usr/bin/env bash
# ark-tools - Security Scanner (Trivy + Hadolint + Betterleaks)
# Família: security-scanner
# Schema: ark-report-tools v1.4
# Licença: MIT

set -euo pipefail

## --- Constantes --------------------------------------------------------------
## Versão do envelope gerado (schemas/ark-report-tools.schema.v1.4.json).
ARK_REPORT_SCHEMA_VERSION="1.4"

## Resultado de cada etapa e código de saída default dos comandos de scan:
## 0 = a ferramenta rodou e o gate não bloqueou
## 1 = o gate bloqueou (há findings)
## 2 = erro: ferramenta falhou, relatório ilegível ou uso inválido
## Regra geral: "não consegui verificar" nunca pode aparecer como "está limpo".
## Quem decide se a falha derruba o pipeline é command_exit_code, no fim, com as
## variáveis *_EXIT_CODE.
EXIT_GATE=1
EXIT_ERROR=2

## --- Cores -------------------------------------------------------------------
## CI não tem terminal, mas mostra cores no log. FORCE_COLOR liga à mão (com
## `docker run`, a variável CI não chega ao container) e NO_COLOR desliga.
use_color() {
  [[ -n "${NO_COLOR:-}" ]] && return 1
  [[ -n "${FORCE_COLOR:-}" ]] && { [[ "$FORCE_COLOR" != "0" ]]; return; }
  [[ -t 2 || "${CI:-false}" != "false" || -n "${TF_BUILD:-}" ]]
}

if use_color; then
  RED='\033[0;31m'; RED_BOLD='\033[1;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
else
  RED=''; RED_BOLD=''; GREEN=''; YELLOW=''; NC=''
fi

## --- Helpers de log ----------------------------------------------------------
## Timestamp ISO 8601
now_iso() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

## Prefixo [ark-tools] e cor para avisos/erros nos logs e direciona para stderr.
log() { echo "[ark-tools] $*" >&2; }
log_ok() { echo -e "${GREEN}[ark-tools] $*${NC}" >&2; }
log_warn() { echo -e "${YELLOW}[ark-tools] $*${NC}" >&2; }
log_err() { echo -e "${RED}[ark-tools] $*${NC}" >&2; }

## Destaque em caixa alta para scan que não terminou: com *_EXIT_CODE=0 o comando
## sai com 0, e o log é onde a falha precisa saltar aos olhos.
## Argumentos:
## $1...$n linhas do destaque
log_failure_banner() {
  local bar="##############################################################################"
  local text
  for text in "$bar" "$@" "$bar"; do
    printf '%b[ark-tools] %s%b\n' "$RED_BOLD" "${text^^}" "$NC" >&2
  done
}

## Converte valores para booleano.
## Argumentos:
## $1 value
is_true() {
  case "${1:-}" in
    1|true|True|TRUE|yes|Yes|YES|on|On|ON)
      return 0
    ;;
    *)
      return 1
    ;;
  esac
}

## Verifica disponibilidade de comando.
## Argumentos:
## $1 cmd (nome do comando a verificar)
require_command() {
  local cmd="${1:-}"
  [[ -z "$cmd" ]] && { log_err "require_command: no command specified"; return 2; }

  ## Verifica se o comando existe no PATH.
  if ! command -v "$cmd" >/dev/null 2>&1; then
    log_err "Command '$cmd' not found in PATH."
    return 127
  fi
}

## --- Diretório de relatórios -------------------------------------------------
REPORT_DIR="${REPORT_DIR:-/reports}"
ARK_TMP_DIR=""

## Garante um diretório de relatórios gravável e cria a área temporária do scan.
## O teste com -w é necessário porque `mkdir -p` tem sucesso em um diretório que
## já existe, mesmo sem permissão de escrita (ex.: volume criado pelo Docker como
## root).
init_report_dir() {
  if ! mkdir -p "$REPORT_DIR" 2>/dev/null || [[ ! -w "$REPORT_DIR" ]]; then
    log_warn "REPORT_DIR '$REPORT_DIR' is not writable by uid $(id -u)."
    log_warn "Using /tmp/ark-reports instead: reports will NOT reach the mounted volume."
    REPORT_DIR="/tmp/ark-reports"
    mkdir -p "$REPORT_DIR"
  fi

  ARK_TMP_DIR="$(mktemp -d "$REPORT_DIR/.ark-tmp.XXXXXX")"
}

## Remove a área temporária do scan (chamada na saída).
cleanup_tmp_dir() {
  if [[ -n "$ARK_TMP_DIR" && -d "$ARK_TMP_DIR" ]]; then
    rm -rf "$ARK_TMP_DIR"
  fi
}

## Repassa ao log as últimas linhas da saída de uma ferramenta, para que a causa
## de uma falha apareça no console do CI.
## Argumentos:
## $1 file (arquivo com a saída capturada)
## $2 max (número máximo de linhas, default: 15)
log_tool_output() {
  local file="${1:-}"
  local max="${2:-15}"

  [[ -s "$file" ]] || return 0
  tail -n "$max" "$file" | sed 's/^/    /' >&2
}

## --- URLs em logs e relatórios -----------------------------------------------
## Remove usuário, senha ou token embutidos na URL (tudo entre :// e @).
## Argumentos:
## $1 value (URL ou qualquer outro texto, que passa inalterado)
strip_url_credentials() {
  printf '%s\n' "${1:-}" | sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1#'
}

## Reduz a URL a esquema e host: o caminho de um webhook pode ser o próprio segredo.
## Argumentos:
## $1 url
url_origin() {
  strip_url_credentials "${1:-}" | sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://[^/?\#]*).*$#\1#'
}

## --- CLI metadata ------------------------------------------------------------
CLI_BRANCH=""
CLI_COMMIT=""
CLI_USER=""
CLI_REPOSITORY=""
CLI_TAG=""

## --- Auto-detect de path do projeto ------------------------------------------
## Detecta o path do projeto via variáveis comuns de CI, com fallback para
## /workspace ou $PWD. Só vale um diretório que exista: em `docker run -e
## GITHUB_WORKSPACE`, por exemplo, a variável aponta para um caminho do host.
auto_detect_path() {
  local dir
  for dir in \
    "${CI_PROJECT_DIR:-}" \
    "${GITHUB_WORKSPACE:-}" \
    "${BUILD_SOURCESDIRECTORY:-}" \
    "${BITBUCKET_CLONE_DIR:-}" \
    "${WORKSPACE:-}" \
    "/workspace"; do
    if [[ -n "$dir" && -d "$dir" ]]; then
      echo "$dir"
      return
    fi
  done
  echo "$PWD"
}

## Resolve e valida o alvo dos comandos que recebem um path opcional.
## O resultado fica em RESOLVED_TARGET (não use em subshell).
## Argumentos:
## $1 label (comando, para o log)
## $2 target (path informado; vazio = auto-detect)
## $3 allow_url (true aceita URL de repositório; default: false)
RESOLVED_TARGET=""
resolve_scan_target() {
  local label="$1"
  local target="${2:-}"
  local allow_url="${3:-false}"
  RESOLVED_TARGET=""

  if [[ -z "$target" ]]; then
    target="$(auto_detect_path)"
    log "$label: no target given, using: $target"
  fi

  if [[ "$allow_url" == "true" && "$target" =~ ^(https?|git|ssh)://|^git@ ]]; then
    RESOLVED_TARGET="$target"
    return 0
  fi

  [[ ! -e "$target" ]] && { log_err "Target not found: $target"; return "$EXIT_ERROR"; }

  ## Um diretório vazio passa em qualquer gate; quase sempre é path errado.
  if [[ -d "$target" && -z "$(ls -A "$target" 2>/dev/null)" ]]; then
    log_warn "$label: '$target' is empty, so nothing will be scanned. Check the path or the volume mount."
  fi

  RESOLVED_TARGET="$target"
}

## --- Arquivos auxiliares JSON para --slurpfile -------------------------------
## Cria arquivo temporário com conteúdo "null" se não existir o original.
_null_json_file() {
  local null_file="$ARK_TMP_DIR/.null.json"
  [[ -f "$null_file" ]] || echo "null" > "$null_file"
  echo "$null_file"
}

## Retorna o path do arquivo se existir e não estiver vazio, senão retorna o null file.
## Argumentos:
## $1 file (path do arquivo a verificar)
_report_file_or_null() {
  local file="${1:-}"

  ## Verifica se o arquivo existe e não está vazio
  if [[ -n "$file" && -f "$file" && -s "$file" ]]; then
    echo "$file"
  else
    _null_json_file
  fi
}

## --- .trivyignore auto-detect ------------------------------------------------
## Resolve o arquivo de exceções do Trivy (vazio = nenhum).
resolve_trivy_ignorefile() {
  ## TRIVY_IGNOREFILE tem prioridade (absoluto ou relativo ao PWD) e não é
  ## conferido aqui: se o arquivo não existir, o Trivy falha dizendo isso, em vez
  ## de o scan usar outro arquivo sem ninguém perceber.
  if [[ -n "${TRIVY_IGNOREFILE:-}" ]]; then
    echo "${TRIVY_IGNOREFILE}"
    return
  fi

  ## Verifica arquivos comuns (ordem de precedência: raiz do FS, PWD)
  [[ -f "/.trivyignore" ]] && { echo "/.trivyignore"; return; }
  [[ -f "$PWD/.trivyignore" ]] && { echo "$PWD/.trivyignore"; return; }
  echo ""
}

## --- Detecção de --list-all-pkgs ---------------------------------------------
## Regras:
## - TRIVY_ALL_PACKAGES=true (default) e TRIVY_FORMAT=json -> ATIVA
## - TRIVY_ALL_PACKAGES=false -> DESATIVA
## - TRIVY_FORMAT != json -> DESATIVA
## - Apenas comandos image|filesystem|repo usam essa flag (config NÃO suporta)
should_use_list_all_pkgs() {
  local list_all="${TRIVY_ALL_PACKAGES:-true}"
  local format="${TRIVY_FORMAT:-json}"

  ## Verifica se o valor de list_all é verdadeiro
  if ! is_true "$list_all"; then
    return 1
  fi

  ## Verifica se o formato é json
  if [[ "$format" != "json" ]]; then
    return 1
  fi

  return 0
}

## Retorna a flag (ou string vazia) para um comando específico.
## Argumentos:
## $1 trivy_cmd (image|filesystem|repo|config)
trivy_list_all_pkgs_flag() {
  local cmd="${1:-}"

  ## Aplica regras apenas para comandos que suportam --list-all-pkgs
  case "$cmd" in
    image|filesystem|repo)
      should_use_list_all_pkgs && echo "--list-all-pkgs"
    ;;
    *) ;;
  esac
}

## --- Server flags do Trivy ---------------------------------------------------
## Preenche um array de flags para integração com Trivy Server, se aplicável.
## Argumentos:
## $1 out_var (nome da variável de array para output, passado por referência)
## $2 include_server (se deve incluir flags de servidor, default: true)
trivy_server_flags() {
  local out_var="${1:-}"
  local include_server="${2:-true}"

  [[ -z "$out_var" ]] && { log_err "trivy_server_flags: no output array"; return 2; }

  local -n flags_ref="$out_var"
  flags_ref=()

  ## Valida se deve incluir flags de servidor e se TRIVY_SERVER está definido
  if [[ "$include_server" == "true" && -n "${TRIVY_SERVER:-}" ]]; then
    flags_ref+=( --server "$TRIVY_SERVER" )

    ## Valida se o token deve ser passado como flag (se TRIVY_TOKEN_AS_FLAG=true) e se TRIVY_TOKEN está definido
    if is_true "${TRIVY_TOKEN_AS_FLAG:-false}" && [[ -n "${TRIVY_TOKEN:-}" ]]; then
      flags_ref+=( --token "$TRIVY_TOKEN" )
    fi
  fi
}

## --- Flags comuns do Trivy ---------------------------------------------------
## Preenche um array de flags comuns para comandos Trivy, incluindo severidade, exit-code, timeout e opções de servidor.
## Argumentos:
## $1 out_var (nome da variável de array para output, passado por referência)
## $2 include_server (se deve incluir flags de servidor, default: true)
## $3 severity (severidade, default: ${TRIVY_SEVERITY:-UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL})
## $4 exit_code (código de saída, default: ${TRIVY_EXIT_CODE:-1})
## $5 trivy_cmd (image|filesystem|repo|config; default: vazio)
trivy_common_flags() {
  local output_var="${1:-}"
  local include_server="${2:-true}"
  local severity="${3:-${TRIVY_SEVERITY:-UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL}}"
  local exit_code="${4:-${TRIVY_EXIT_CODE:-1}}"
  local trivy_cmd="${5:-}"
  local timeout="${TRIVY_TIMEOUT:-10m}"
  local server_flags=()
  local ignorefile

  [[ -z "$output_var" ]] && { log_err "trivy_common_flags: no output array"; return 2; }
  local -n flags_ref="$output_var"
  flags_ref=()

  flags_ref+=( --severity "$severity" --exit-code "$exit_code" --timeout "$timeout" )

  ## `trivy config` só verifica misconfig, sempre local: não aceita
  ## --ignore-unfixed, --scanners nem --server e falha se receber uma delas.
  if [[ "$trivy_cmd" == "config" ]]; then
    include_server="false"
  else
    ## Default false: o relatório é sempre completo. O filtro de unfixed
    ## aplica-se apenas ao gate, via TRIVY_IGNORE_UNFIXED_FAIL.
    is_true "${TRIVY_IGNORE_UNFIXED:-false}" && flags_ref+=( --ignore-unfixed )
    [[ -n "${TRIVY_SCANNERS:-}" ]] && flags_ref+=( --scanners "$TRIVY_SCANNERS" )
  fi

  ignorefile="$(resolve_trivy_ignorefile)"
  [[ -n "$ignorefile" ]] && flags_ref+=( --ignorefile "$ignorefile" )

  ## Inclui flags de servidor se aplicável
  trivy_server_flags server_flags "$include_server" || return $?
  flags_ref+=( "${server_flags[@]}" )
}

## --- Failure gate Trivy ------------------------------------------------------
## Função jq compartilhada: todos os findings de um relatório do Trivy.
## Misconfigurations com Status PASS só aparecem com --include-non-failures e não
## são findings.
TRIVY_FINDINGS_JQ='
  def findings: [ .Results[]? | (
      .Vulnerabilities[]?,
      (.Misconfigurations[]? | select((.Status // "FAIL") == "FAIL")),
      .Secrets[]?,
      .Licenses[]?
    ) ];
'

## Conta os findings de um relatório JSON do Trivy.
## Falha se o arquivo não existir ou não for um relatório legível.
## Argumentos:
## $1 output (path do relatório JSON)
trivy_count_findings() {
  jq -e "$TRIVY_FINDINGS_JQ"'
    if type == "object" then (findings | length) else error("not a Trivy report") end
  ' "${1:-}" 2>/dev/null
}

## Avalia gate de falha por severidade a partir de um relatório JSON do Trivy.
## Retorna 0 (passou), 1 (bloqueou) ou 2 (relatório ilegível ou severidade inválida).
## Argumentos:
## $1 output (path do arquivo de relatório JSON)
## $2 fail_severity (severidades que disparam falha, default: TRIVY_SEVERITY_FAIL ou "HIGH,CRITICAL")
## $3 ignore_unfixed_fail (ignora vulnerabilidades sem fix no gate, default: TRIVY_IGNORE_UNFIXED_FAIL ou "true")
trivy_failure_gate() {
  local output="${1:-}"
  local fail_severity="${2:-${TRIVY_SEVERITY_FAIL:-HIGH,CRITICAL}}"
  local ignore_unfixed_fail="${3:-${TRIVY_IGNORE_UNFIXED_FAIL:-true}}"

  ## Verifica se 'jq' está disponível para processar o JSON
  require_command jq || return 127

  ## Uma severidade digitada errado nunca casaria com nada e o gate aprovaria tudo.
  local normalized
  normalized="$(printf '%s' "$fail_severity" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  if [[ ! "$normalized" =~ ^(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL)(,(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL))*$ ]]; then
    log_err "Invalid TRIVY_SEVERITY_FAIL '$fail_severity' (use UNKNOWN, LOW, MEDIUM, HIGH, CRITICAL)."
    return "$EXIT_ERROR"
  fi

  ## Converte o filtro de unfixed para booleano JSON (consumido via --argjson)
  local skip_unfixed="false"
  is_true "$ignore_unfixed_fail" && skip_unfixed="true"

  ## Executa uma única chamada jq que produz linhas por severidade e no final o total
  ## Findings sem VulnerabilityID (misconfig/secret/license) nunca têm fix e sempre contam.
  local jq_out=""
  if ! jq_out=$(jq -r --arg sevs "$normalized" --argjson skip_unfixed "$skip_unfixed" "$TRIVY_FINDINGS_JQ"'
    def count_sev($list; $sev): $list | map(select((.Severity // "") | ascii_upcase == $sev)) | length;
    if type != "object" then error("not a Trivy report") else . end
    | ($sevs | split(",")) as $slist
    | findings as $all
    | ( if $skip_unfixed
        then [ $all[] | select(((.VulnerabilityID // "") == "") or ((.FixedVersion // "") != "")) ]
        else $all
        end ) as $gated
    | ($slist | map(. as $sev
        | count_sev($gated; $sev) as $g
        | count_sev($all; $sev) as $a
        | if $g == $a then "\($sev): \($g)" else "\($sev): \($g) (report: \($a))" end))[],
      ($slist | map(. as $sev | count_sev($gated; $sev)) | add)
  ' "$output" 2>/dev/null) || [[ -z "$jq_out" ]]; then
    log_err "Trivy gate: cannot read the report '$output'. Failing, since it cannot be assumed clean."
    return "$EXIT_ERROR"
  fi

  ## A última linha é o total; as anteriores são o resumo por severidade.
  local blocking_count
  blocking_count=$(printf "%s" "$jq_out" | tail -n1)

  ## Informa o escopo do gate quando difere do relatório.
  local gate_scope="all findings in report"
  if [[ "$skip_unfixed" == "true" ]]; then
    gate_scope="fixable vulnerabilities only (TRIVY_IGNORE_UNFIXED_FAIL=true)"
  fi

  log "Failure gate summary by severity — scope: $gate_scope"
  printf "%s\n" "$jq_out" | sed '$d' >&2

  ## Verifica se encontrou findings que correspondem ao critério de falha
  if (( blocking_count > 0 )); then
    log_err "Failure gate: $blocking_count finding(s) at $normalized."
    return "$EXIT_GATE"
  fi

  log_ok "No findings at $normalized. Gate passed ($gate_scope)."
  return 0
}

## --- Metadata (SCM + CI) -----------------------------------------------------
## Precedência:
## - CLI flag > env explícita (CI_BRANCH/CI_COMMIT/CI_USER/...) > env nativa do CI > git > vazio
## Plataformas auto-detectadas:
## - GitLab CI, GitHub Actions, Azure DevOps, Bitbucket Pipelines, Jenkins.

## Detecta metadata plataforma CI
detect_ci_platform() {
  if [[ -n "${GITLAB_CI:-}" ]]; then
    echo "gitlab"
    return
  fi
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    echo "github"
    return
  fi
  if [[ -n "${TF_BUILD:-}" ]]; then
    echo "azure"
    return
  fi
  if [[ -n "${BITBUCKET_BUILD_NUMBER:-}" ]]; then
    echo "bitbucket"
    return
  fi
  if [[ -n "${JENKINS_URL:-}" ]]; then
    echo "jenkins"
    return
  fi
  echo ""
}

## Pega o primeiro valor não-vazio dos argumentos passados
## Argumentos:
## $@ values (valores a serem avaliados, na ordem de precedência)
_first_nonempty() {
  local v

  ## Itera sobre os argumentos e retorna o primeiro que não for vazio.
  for v in "$@"; do
    [[ -n "$v" ]] && { echo "$v"; return; }
  done

  echo ""
}

## Tenta extrair valor do git no diretório (best-effort)
## Argumentos:
## $1 repo_dir (diretório do repositório)
## $2 what (o que extrair: branch, commit, user, tag)
_git_value() {
  local repo_dir="$1"
  local what="$2"
  [[ ! -d "$repo_dir/.git" && ! -f "$repo_dir/.git" ]] && { echo ""; return; }
  command -v git >/dev/null 2>&1 || { echo ""; return; }

  ## O repositório montado costuma pertencer a outro uid; sem safe.directory o
  ## git recusa a leitura e o metadata sai vazio.
  local git_cmd=( git -c "safe.directory=*" -C "$repo_dir" )

  ## Tenta extrair a informação solicitada usando git, redirecionando erros para /dev/null e retornando string vazia em caso de falha.
  case "$what" in
    branch)
      local branch
      branch="$("${git_cmd[@]}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
      ## Em checkout destacado (padrão em CI) o git devolve "HEAD", que não é branch.
      [[ "$branch" == "HEAD" ]] && branch=""
      echo "$branch"
    ;;
    commit)
      "${git_cmd[@]}" rev-parse HEAD 2>/dev/null || echo ""
    ;;
    user)
      "${git_cmd[@]}" config user.email 2>/dev/null || echo ""
    ;;
    tag)
      "${git_cmd[@]}" describe --tags --exact-match 2>/dev/null || echo ""
    ;;
  esac
}

## Monta um JSON com metadata SCM + CI.
## Argumentos:
## $1 scan_path (diretório para tentar detectar informações de SCM, default: auto_detect_path)
collect_metadata() {
  local scan_path="${1:-$PWD}"
  local platform
  platform="$(detect_ci_platform)"

  # SCM (branch, commit, repository, tag)
  local branch=""
  local commit=""
  local repository=""
  local tag=""

  ## Preenche as variáveis de SCM com base na plataforma CI
  case "$platform" in
    gitlab)
      branch="$(_first_nonempty "$CLI_BRANCH" "${CI_BRANCH:-}" "${CI_COMMIT_REF_NAME:-}")"
      commit="$(_first_nonempty "$CLI_COMMIT" "${CI_COMMIT:-}" "${CI_COMMIT_SHA:-}")"
      repository="$(_first_nonempty "$CLI_REPOSITORY" "${CI_REPOSITORY:-}" "${CI_PROJECT_PATH:-}")"
      tag="$(_first_nonempty "$CLI_TAG" "${CI_TAG:-}" "${CI_COMMIT_TAG:-}")"
    ;;
    github)
      branch="$(_first_nonempty "$CLI_BRANCH" "${CI_BRANCH:-}" "${GITHUB_REF_NAME:-}" "${GITHUB_HEAD_REF:-}")"
      commit="$(_first_nonempty "$CLI_COMMIT" "${CI_COMMIT:-}" "${GITHUB_SHA:-}")"
      repository="$(_first_nonempty "$CLI_REPOSITORY" "${CI_REPOSITORY:-}" "${GITHUB_REPOSITORY:-}")"
      tag="$(_first_nonempty "$CLI_TAG" "${CI_TAG:-}")"
    ;;
    azure)
      branch="$(_first_nonempty "$CLI_BRANCH" "${CI_BRANCH:-}" "${BUILD_SOURCEBRANCHNAME:-}")"
      commit="$(_first_nonempty "$CLI_COMMIT" "${CI_COMMIT:-}" "${BUILD_SOURCEVERSION:-}")"
      repository="$(_first_nonempty "$CLI_REPOSITORY" "${CI_REPOSITORY:-}" "${BUILD_REPOSITORY_NAME:-}")"
      tag="$(_first_nonempty "$CLI_TAG" "${CI_TAG:-}")"
    ;;
    bitbucket)
      branch="$(_first_nonempty "$CLI_BRANCH" "${CI_BRANCH:-}" "${BITBUCKET_BRANCH:-}")"
      commit="$(_first_nonempty "$CLI_COMMIT" "${CI_COMMIT:-}" "${BITBUCKET_COMMIT:-}")"
      repository="$(_first_nonempty "$CLI_REPOSITORY" "${CI_REPOSITORY:-}" "${BITBUCKET_REPO_FULL_NAME:-}")"
      tag="$(_first_nonempty "$CLI_TAG" "${CI_TAG:-}" "${BITBUCKET_TAG:-}")"
    ;;
    jenkins)
      branch="$(_first_nonempty "$CLI_BRANCH" "${CI_BRANCH:-}" "${BRANCH_NAME:-}" "${GIT_BRANCH:-}")"
      commit="$(_first_nonempty "$CLI_COMMIT" "${CI_COMMIT:-}" "${GIT_COMMIT:-}")"
      repository="$(_first_nonempty "$CLI_REPOSITORY" "${CI_REPOSITORY:-}" "${JOB_NAME:-}")"
      tag="$(_first_nonempty "$CLI_TAG" "${CI_TAG:-}")"
    ;;
    *)
      branch="$(_first_nonempty "$CLI_BRANCH" "${CI_BRANCH:-}")"
      commit="$(_first_nonempty "$CLI_COMMIT" "${CI_COMMIT:-}")"
      repository="$(_first_nonempty "$CLI_REPOSITORY" "${CI_REPOSITORY:-}")"
      tag="$(_first_nonempty "$CLI_TAG" "${CI_TAG:-}")"
    ;;
  esac

  # Fallback final via git
  [[ -z "$branch" ]] && branch="$(_git_value "$scan_path" branch)"
  [[ -z "$commit" ]] && commit="$(_git_value "$scan_path" commit)"
  [[ -z "$tag"    ]] && tag="$(_git_value "$scan_path" tag)"

  local commit_short=""
  [[ -n "$commit" ]] && commit_short="${commit:0:7}"

  # CI (user, pipeline_id, job_id, url)
  local user=""
  local pipeline_id=""
  local job_id=""
  local url=""

  ## Preenche as variáveis de CI com base na plataforma
  case "$platform" in
    gitlab)
      user="$(_first_nonempty "$CLI_USER" "${CI_USER:-}" "${GITLAB_USER_LOGIN:-}" "${GITLAB_USER_EMAIL:-}")"
      pipeline_id="${CI_PIPELINE_ID:-}"
      job_id="${CI_JOB_ID:-}"
      url="${CI_PIPELINE_URL:-${CI_JOB_URL:-}}"
    ;;
    github)
      user="$(_first_nonempty "$CLI_USER" "${CI_USER:-}" "${GITHUB_ACTOR:-}")"
      pipeline_id="${GITHUB_RUN_ID:-}"
      job_id="${GITHUB_JOB:-}"
      url="${GITHUB_SERVER_URL:-}${GITHUB_REPOSITORY:+/$GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID:-}"
      [[ "$url" == "/actions/runs/" ]] && url=""
    ;;
    azure)
      user="$(_first_nonempty "$CLI_USER" "${CI_USER:-}" "${BUILD_REQUESTEDFOR:-}" "${BUILD_REQUESTEDFOREMAIL:-}")"
      pipeline_id="${BUILD_BUILDID:-}"
      job_id="${SYSTEM_JOBID:-}"
      url="${BUILD_BUILDURI:-}"
    ;;
    bitbucket)
      user="$(_first_nonempty "$CLI_USER" "${CI_USER:-}" "${BITBUCKET_STEP_TRIGGERER_UUID:-}")"
      pipeline_id="${BITBUCKET_BUILD_NUMBER:-}"
      job_id="${BITBUCKET_STEP_UUID:-}"
      url=""
    ;;
    jenkins)
      user="$(_first_nonempty "$CLI_USER" "${CI_USER:-}" "${BUILD_USER_ID:-}" "${BUILD_USER:-}")"
      pipeline_id="${BUILD_NUMBER:-}"
      job_id="${JOB_NAME:-}"
      url="${BUILD_URL:-}"
    ;;
    *)
      user="$(_first_nonempty "$CLI_USER" "${CI_USER:-}")"
      pipeline_id="${CI_PIPELINE_ID:-}"
      job_id="${CI_JOB_ID:-}"
    ;;
  esac

  ## Gera o JSON de metadata usando jq, convertendo strings vazias para null.
  jq -n \
    --arg branch       "$branch" \
    --arg commit       "$commit" \
    --arg commit_short "$commit_short" \
    --arg repository   "$repository" \
    --arg tag          "$tag" \
    --arg user         "$user" \
    --arg pipeline_id  "$pipeline_id" \
    --arg job_id       "$job_id" \
    --arg platform     "$platform" \
    --arg url          "$url" \
    '
    def nz(v): if (v|length) > 0 then v else null end;
    {
      scm: {
        branch:       nz($branch),
        commit:       nz($commit),
        commit_short: nz($commit_short),
        repository:   nz($repository),
        tag:          nz($tag)
      },
      ci: {
        platform:     nz($platform),
        user:         nz($user),
        pipeline_id:  nz($pipeline_id),
        job_id:       nz($job_id),
        url:          nz($url)
      }
    }'
}

## --- Identificação da imagem executora ---------------------------------------
## Monta o objeto `image` do envelope: descreve a imagem ark-* que está
## EXECUTANDO o scan (o scanner), não o alvo — o alvo continua em `target`.
## Fontes (todas opcionais; as duas primeiras são gravadas no build da imagem):
## ARK_IMAGE_NAME    nome/repositório (ex.: ghcr.io/tooark/security-scanner)
## ARK_IMAGE_VERSION versão da imagem gravada no build (ex.: 1.9.0)
## ARK_IMAGE_TAG     tag usada na execução (ex.: 1.9, latest) — informada via -e
## ARK_IMAGE_DIGEST  digest resolvido (ex.: sha256:...) — informado via -e
## Campos sem valor viram null; `reference` prioriza digest sobre tag.
collect_image_info() {
  local name="${ARK_IMAGE_NAME:-}"
  local version="${ARK_IMAGE_VERSION:-}"
  local tag="${ARK_IMAGE_TAG:-}"
  local digest="${ARK_IMAGE_DIGEST:-}"

  ## Sem nome explícito, a família é o identificador mínimo disponível
  [[ -z "$name" ]] && name="${ARK_IMAGE_FAMILY:-}"

  ## Sem tag explícita, assume a versão gravada no build
  [[ -z "$tag" ]] && tag="$version"

  ## Referência completa: digest é imutável, então tem precedência sobre a tag
  local reference=""
  if [[ -n "$name" && -n "$digest" ]]; then
    reference="${name}@${digest}"
  elif [[ -n "$name" && -n "$tag" ]]; then
    reference="${name}:${tag}"
  else
    reference="$name"
  fi

  ## Gera o JSON da imagem usando jq, convertendo strings vazias para null.
  jq -n \
    --arg name      "$name" \
    --arg version   "$version" \
    --arg tag       "$tag" \
    --arg digest    "$digest" \
    --arg reference "$reference" \
    '
    def nz(v): if (v|length) > 0 then v else null end;
    {
      name:      nz($name),
      version:   nz($version),
      tag:       nz($tag),
      digest:    nz($digest),
      reference: nz($reference)
    }'
}

## --- Parse das flags de metadata ---------------------------------------------
## Esta função PRECISA ser executada no shell pai (não em subshell),
## pois ela seta CLI_BRANCH/CLI_COMMIT/CLI_USER/CLI_REPOSITORY/CLI_TAG.
## Consome as flags reconhecidas (--branch/--commit/--user/--repository/--tag)
## até o separador "--"; o que vem depois é da ferramenta e passa intacto.
## Args restantes (não consumidos) ficam disponíveis no array global REMAINING_ARGS.
## Uso típico:
## parse_metadata_flags "$@"
## set -- "${REMAINING_ARGS[@]}"
REMAINING_ARGS=()
parse_metadata_flags() {
  REMAINING_ARGS=()

  ## Itera sobre os argumentos e processa as flags reconhecidas
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      --branch)
        [[ -z "${2:-}" ]] && { log_err "Missing value for --branch"; return 2; }
        CLI_BRANCH="${2}"
        shift 2
      ;;
      --branch=*)
        CLI_BRANCH="${1#--branch=}"
        shift
      ;;
      --commit)
        [[ -z "${2:-}" ]] && { log_err "Missing value for --commit"; return 2; }
        CLI_COMMIT="${2}"
        shift 2
      ;;
      --commit=*)
        CLI_COMMIT="${1#--commit=}"
        shift
      ;;
      --user)
        [[ -z "${2:-}" ]] && { log_err "Missing value for --user"; return 2; }
        CLI_USER="${2}"
        shift 2
      ;;
      --user=*)
        CLI_USER="${1#--user=}"
        shift
      ;;
      --repository|--repo)
        [[ -z "${2:-}" ]] && { log_err "Missing value for --repository"; return 2; }
        CLI_REPOSITORY="${2}"
        shift 2
      ;;
      --repository=*|--repo=*)
        CLI_REPOSITORY="${1#--*=}"
        shift
      ;;
      --tag)
        [[ -z "${2:-}" ]] && { log_err "Missing value for --tag"; return 2; }
        CLI_TAG="${2}"
        shift 2
      ;;
      --tag=*)
        CLI_TAG="${1#--tag=}"
        shift
      ;;
      --)
        REMAINING_ARGS+=("$@")
        break
      ;;
      *)
        REMAINING_ARGS+=("$1")
        shift
      ;;
    esac
  done
}

## --- Etapas do scan ----------------------------------------------------------
## Cada ferramenta executada vira uma etapa em `steps` no envelope. É o que
## permite a quem consome o relatório separar "rodou e não achou nada" de "não
## rodou" — os dois casos podem ter o mesmo payload vazio.
STEPS=()

## Descobre a versão de uma ferramenta (vazio se não conseguir).
## Argumentos:
## $1 tool (trivy|hadolint|betterleaks)
_tool_version() {
  local out=""
  case "${1:-}" in
    betterleaks) out="$(betterleaks version 2>/dev/null || true)" ;;
    *) out="$("$1" --version 2>/dev/null || true)" ;;
  esac
  [[ "$out" =~ [0-9]+\.[0-9]+\.[0-9]+ ]] && echo "${BASH_REMATCH[0]}"
  return 0
}

## Código com que uma falha da ferramenta derruba o comando (0 = não derruba).
## Precedência: <FERRAMENTA>_EXIT_CODE > ARK_EXIT_CODE > 1.
## Argumentos:
## $1 tool (trivy|hadolint|betterleaks)
tool_exit_code() {
  local name value
  for name in "${1^^}_EXIT_CODE" ARK_EXIT_CODE; do
    value="${!name:-}"
    [[ -z "$value" ]] && continue

    if [[ "$value" =~ ^[0-9]{1,3}$ ]] && (( 10#$value <= 255 )); then
      echo "$((10#$value))"
    else
      ## Um erro de digitação não pode desligar a falha.
      log_warn "Invalid $name '$value' (expected 0-255); using 1."
      echo 1
    fi
    return 0
  done
  echo 1
}

## Decide o código de saída do comando a partir das etapas em STEPS, depois que
## todas rodaram. Erro de execução prevalece sobre gate (o scan ficou
## incompleto); entre gates, vale o maior código.
command_exit_code() {
  printf '%s\n' "${STEPS[@]}" | jq -s --argjson error "$EXIT_ERROR" '
    if length == 0 or any(.[]; .scan_status == "failed" and .exit_code > 0) then $error
    else map(.exit_code) | max end'
}

## Registra o resultado de uma etapa, com o código de saída que ela provoca.
## Argumentos:
## $1 name (image_scan|source_scan|config_scan|secret_scan|dockerfile_lints; mesma chave de `results`)
## $2 tool (ferramenta executada)
## $3 scan_status (success|failed|skipped)
## $4 gate (passed|failed|disabled; vazio quando não foi avaliado)
## $5 findings (total no relatório; vazio quando desconhecido)
add_step() {
  local version=""
  [[ "$3" != "skipped" ]] && version="$(_tool_version "$2")"

  ## Com código 0 a falha continua no log e no relatório; só não derruba o comando.
  local exit_code=0
  if [[ "$3" == "failed" || "${4:-}" == "failed" ]]; then
    exit_code="$(tool_exit_code "$2")"
    [[ "$3" == "failed" && "$exit_code" != "0" ]] && exit_code=$EXIT_ERROR

    local reason="${2^^}_EXIT_CODE or ARK_EXIT_CODE is 0"
    if [[ "$3" == "failed" && "$exit_code" == "0" ]]; then
      log_failure_banner "$2 execution failed: $1 did not complete" "This does not stop the pipeline ($reason)"
    elif [[ "$3" == "failed" ]]; then
      log_failure_banner "$2 execution failed: $1 did not complete"
    elif [[ "$exit_code" == "0" ]]; then
      log_warn "$1: the failure above does not stop the pipeline ($reason)."
    fi
  fi

  STEPS+=( "$(jq -n -c \
    --arg name        "$1" \
    --arg tool        "$2" \
    --arg version     "$version" \
    --arg scan_status "$3" \
    --arg gate        "${4:-}" \
    --arg findings    "${5:-}" \
    --argjson exit_code "$exit_code" \
    '
    def nz(v): if (v|length) > 0 then v else null end;
    {
      name:         $name,
      tool:         $tool,
      tool_version: nz($version),
      scan_status:  $scan_status,
      gate:         nz($gate),
      findings:     (nz($findings) | if . == null then null else tonumber end),
      exit_code:    $exit_code
    }')" )
}

## --- Relatório padronizado ark-report-tools v1.4 -----------------------------
## Monta os campos comuns do envelope. Quem chama acrescenta `report` e, no
## full-scan, `results`.
## Argumentos:
## $1 command (image-scan|secret-scan|full-scan|...)
## $2 target (image:tag, path ou URL)
## $3 tool (ferramenta ou combo "a+b+c")
## $4 sbom_enabled (true|false)
## $5 list_all_pkgs (true|false)
## $6 metadata_json (objeto JSON; vazio = {})
## $7 exit_code (código com que o comando vai sair)
envelope_header() {
  local metadata_json="${6:-}"
  [[ -z "$metadata_json" ]] && metadata_json='{}'

  local steps_json="[]"
  if (( ${#STEPS[@]} > 0 )); then
    steps_json="$(printf '%s\n' "${STEPS[@]}" | jq -s -c '.')"
  fi

  ## Identifica a imagem ark-* que está executando o scan
  local image_json
  image_json="$(collect_image_info)"

  jq -n \
    --arg version "$ARK_REPORT_SCHEMA_VERSION" \
    --arg image_family "${ARK_IMAGE_FAMILY:-unknown}" \
    --argjson image "$image_json" \
    --arg ts "$(now_iso)" \
    --arg cmd "$1" \
    --arg target "$2" \
    --arg tool "$3" \
    --argjson sbom_enabled  "${4:-false}" \
    --argjson list_all_pkgs "${5:-false}" \
    --argjson metadata      "$metadata_json" \
    --argjson exit_code     "${7:-0}" \
    --argjson steps         "$steps_json" \
    '{
      schema: "ark-report-tools",
      version: $version,
      image_family: $image_family,
      image: $image,
      timestamp: $ts,
      command: $cmd,
      target: $target,
      tool: $tool,
      scan_status: (if any($steps[]; .scan_status == "failed") then "failed" else "success" end),
      exit_code: $exit_code,
      steps: $steps,
      sbom_enabled: $sbom_enabled,
      list_all_pkgs: $list_all_pkgs,
      metadata: $metadata
    }'
}

## Envolve a saída bruta de uma ferramenta no schema ark-report-tools.
## Relatório ausente (a ferramenta falhou) entra como null.
## Argumentos:
## $1 command | $2 target | $3 tool
## $4 report_file (relatório bruto)
## $5 output_file
## $6 sbom_enabled | $7 list_all_pkgs | $8 metadata_json | $9 exit_code
## Retorna 2 se o envelope não pôde ser gravado.
wrap_ark_report() {
  local report_file="$4"
  local output_file="$5"

  local header
  header="$(envelope_header "$1" "$2" "$3" "${6:-false}" "${7:-false}" "${8:-}" "${9:-0}")"

  local safe_report_file
  safe_report_file=$(_report_file_or_null "$report_file")

  ## --slurpfile lê do arquivo sem passar pelo ARG_MAX do OS
  jq -n \
    --argjson header "$header" \
    --slurpfile report "$safe_report_file" \
    '$header + { report: $report[0] }' > "$output_file" \
    || { log_err "Could not write the report envelope: $output_file"; rm -f "$output_file"; return "$EXIT_ERROR"; }

  log "Wrapped report saved to: $output_file"
}

## --- Pós-scan ----------------------------------------------------------------
## Pós-processamento comum dos comandos individuais: SBOM opcional, metadata,
## envelope ark-report-tools e envio. Roda também quando o scan falhou, para que
## o destino receba a falha (scan_status "failed") em vez de não receber nada.
## Retorna 1 se o envelope não pôde ser gravado ou se um envio falhou com
## *_FAIL_ON_ERROR=true.
## Argumentos:
## $1 label (label para o relatório, ex: "image-scan", "filesystem-scan", etc)
## $2 tool (ferramenta ou combo "a+b+c")
## $3 target (image:tag ou path)
## $4 json_output (path do relatório JSON da ferramenta)
## $5 sbom_enabled (true|false)
## $6 sbom_format (formato do SBOM, ex: spdx-json, cyclonedx-json)
## $7 scan_path (diretório para coletar metadata SCM)
## $8 trivy_cmd (comando do Trivy, ex: "image", "fs"; vazio para outras ferramentas)
## $9 exit_code (código com que o comando vai sair)
## $10...$n extra_flags (flags adicionais do Trivy, repassadas ao SBOM)
_post_scan_artifacts() {
  local label="$1"
  local tool="$2"
  local target="$3"
  local json_output="$4"
  local sbom_enabled="$5"
  local sbom_format="$6"
  local scan_path="$7"
  local trivy_cmd="${8:-}"
  local exit_code="${9:-0}"
  shift 9

  ## Geração de SBOM opcional (tenta via servidor, com fallback local se falhar e não for obrigatório)
  local sbom_output=""
  if [[ "$sbom_enabled" == "true" && -n "$trivy_cmd" && -s "$json_output" ]]; then
    sbom_output="${SBOM_OUTPUT:-$REPORT_DIR/trivy-${trivy_cmd}.sbom.json}"
    generate_sbom "$trivy_cmd" "$target" "$sbom_format" "$sbom_output" "$@" || true
  fi

  ## Define list_all baseado no comando específico
  local list_all="false"
  [[ -n "$trivy_cmd" ]] && [[ -n "$(trivy_list_all_pkgs_flag "$trivy_cmd")" ]] && list_all="true"

  local metadata_json
  metadata_json="$(collect_metadata "$scan_path")"

  ## Wrapping do relatório bruto no formato ark-report-tools
  local wrapped_report="$REPORT_DIR/ark-report-${label}.json"
  wrap_ark_report "$label" "$(strip_url_credentials "$target")" "$tool" "$json_output" "$wrapped_report" \
    "$sbom_enabled" "$list_all" "$metadata_json" "$exit_code" || return 1

  ## Envio do relatório para o destino configurado (default: envia sempre que
  ## houver REPORT_URL; REPORT_SEND_EACH_SCAN=false desliga)
  local send_rc=0
  if should_send_each_scan; then
    auto_send_report "$wrapped_report" || send_rc=1

    ## Envio do SBOM se a geração foi habilitada e o arquivo foi criado com conteúdo
    if [[ -n "$sbom_output" && -s "$sbom_output" ]]; then
      auto_send_sbom_report "$sbom_output" || send_rc=1
    fi
  fi

  return $send_rc
}

## --- SBOM generation ---------------------------------------------------------
## Executa um scan Trivy adicional apenas para gerar o SBOM.
## Uso: generate_sbom <trivy_command> <target> <sbom_format> <sbom_output> [extra_flags...]
## Argumentos:
## $1 trivy_command (image, fs, repo, etc)
## $2 target (image:tag ou path)
## $3 sbom_format (formato do SBOM, ex: spdx-json, cyclonedx-json)
## $4 sbom_output (path do arquivo de saída do SBOM)
## $5...$n extra_flags (flags adicionais a serem passadas para o comando Trivy, ex: --ignorefile, --scanners, etc)
generate_sbom() {
  local trivy_cmd="$1"
  local target="$2"
  local sbom_format="$3"
  local sbom_output="$4"
  shift 4

  local sbom_flags=()
  local common_flags=( --exit-code 0 )
  [[ -n "${TRIVY_TIMEOUT:-}" ]] && common_flags+=( --timeout "${TRIVY_TIMEOUT}" )

  ## Sem isto, um SBOM de execução anterior seria enviado como se fosse deste scan.
  rm -f "$sbom_output"

  ## --exit-code 0: o Trivy também lê TRIVY_EXIT_CODE do ambiente, e o gate não
  ## se aplica ao SBOM.
  trivy_server_flags sbom_flags true || true
  sbom_flags+=( "${common_flags[@]}" )

  ## O SBOM só aproveita vulnerabilidades e licenças. O Trivy lê TRIVY_SCANNERS do
  ## ambiente e, com `secret` ou `misconfig` nela, varreria o alvo de novo à toa.
  ## Vazia vale como não definida.
  local -x TRIVY_SCANNERS="$(printf '%s' "${TRIVY_SCANNERS:-}" | tr -d '[:space:]' | tr ',' '\n' | grep -xE 'vuln|license' | paste -sd, -)"

  log "Generating SBOM ($sbom_format) for: $target"

  local sbom_rc=0
  trivy "$trivy_cmd" \
    "${sbom_flags[@]}" \
    --format "$sbom_format" \
    --output "$sbom_output" \
    "$@" \
    "$target" || sbom_rc=$?

  ## Fallback para scan local se servidor falhar
  if [[ $sbom_rc -ne 0 && -n "${TRIVY_SERVER:-}" ]] \
    && ! is_true "${TRIVY_SERVER_REQUIRED:-false}" \
    && [[ ! -s "$sbom_output" ]]; then
    log_warn "SBOM via server failed (exit $sbom_rc); trying local fallback."

    sbom_rc=0
    _trivy_local "$trivy_cmd" \
      "${common_flags[@]}" \
      --format "$sbom_format" \
      --output "$sbom_output" \
      "$@" \
      "$target" || sbom_rc=$?
  fi

  ## Verifica se o comando de geração de SBOM falhou.
  [[ $sbom_rc -ne 0 ]] && { log_warn "SBOM failed (exit $sbom_rc)."; return $sbom_rc; }

  ## Verifica se o arquivo de SBOM foi gerado e não está vazio.
  [[ ! -s "$sbom_output" ]] && { log_warn "SBOM empty: $sbom_output"; return 1; }

  log_ok "SBOM saved in: $sbom_output"
}

## --- Execução genérica de scan Trivy -----------------------------------------
## Executa o Trivy sem servidor. Omitir --server não basta: o Trivy lê
## TRIVY_SERVER direto do ambiente e continuaria em modo cliente.
_trivy_local() {
  (
    unset TRIVY_SERVER TRIVY_TOKEN
    trivy "$@"
  )
}

## Função para executar um scan Trivy com as flags apropriadas, incluindo fallback para scan local se o servidor falhar e não for obrigatório.
## Retorna 0 só quando o Trivy terminou bem e gravou um relatório novo.
## Argumentos:
## $1 trivy_command (image, fs, repo, etc)
## $2 target (image:tag ou path)
## $3 json_output (path do arquivo de saída JSON)
## $4...$n extra_flags (flags adicionais a serem passadas para o comando Trivy, ex: --ignorefile, --scanners, etc)
run_trivy_scan() {
  local trivy_cmd="$1"
  local target="$2"
  local json_output="$3"
  shift 3

  require_command trivy || return 127

  ## Um relatório de execução anterior no mesmo path não pode passar por atual.
  rm -f "$json_output"

  local trivy_flags=()
  local report_severity="${TRIVY_SEVERITY:-UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL}"
  trivy_common_flags trivy_flags true "$report_severity" "0" "$trivy_cmd" || return $?

  ## Aplica --list-all-pkgs APENAS para comandos que suportam
  local lap_flag
  lap_flag="$(trivy_list_all_pkgs_flag "$trivy_cmd")"
  [[ -n "$lap_flag" ]] && trivy_flags+=( "$lap_flag" )

  local rc=0
  trivy "$trivy_cmd" \
    "${trivy_flags[@]}" \
    --format json \
    --output "$json_output" \
    "$@" \
    "$target" || rc=$?

  ## Verifica se o scan falhou e se deve tentar fallback local
  if [[ $rc -ne 0 && "$trivy_cmd" != "config" && -n "${TRIVY_SERVER:-}" ]] \
    && ! is_true "${TRIVY_SERVER_REQUIRED:-false}"; then
    log_warn "Trivy server scan failed (exit $rc); trying local fallback."

    local local_flags=()
    trivy_common_flags local_flags false "$report_severity" "0" "$trivy_cmd" || return $?

    [[ -n "$lap_flag" ]] && local_flags+=( "$lap_flag" )

    rc=0
    _trivy_local "$trivy_cmd" \
      "${local_flags[@]}" \
      --format json \
      --output "$json_output" \
      "$@" \
      "$target" || rc=$?
  fi

  ## O scan roda com --exit-code 0, então qualquer código diferente de zero é
  ## falha de execução, nunca "achou findings".
  if [[ $rc -ne 0 ]]; then
    log_err "Trivy $trivy_cmd failed (exit $rc)."
    rm -f "$json_output"
    return "$EXIT_ERROR"
  fi

  ## Verifica se o arquivo de saída JSON foi gerado e não está vazio.
  [[ ! -s "$json_output" ]] && { log_err "Report empty: $json_output"; return "$EXIT_ERROR"; }

  return 0
}

## Etapa completa do Trivy: scan, conversão de formato e gate. Registra o
## resultado em STEPS e retorna 0 (passou), 1 (gate bloqueou) ou 2 (erro).
## Argumentos:
## $1 step_name (chave da etapa no envelope, ex: "image_scan")
## $2 trivy_cmd (image, filesystem, repo, config)
## $3 target (image:tag ou path)
## $4 json_output (path do relatório JSON)
## $5 converted_output (path do relatório convertido; usado só com TRIVY_FORMAT != json)
## $6...$n extra_flags (flags adicionais do Trivy)
trivy_step() {
  local step_name="$1"
  local trivy_cmd="$2"
  local target="$3"
  local json_output="$4"
  local converted_output="$5"
  shift 5

  if ! run_trivy_scan "$trivy_cmd" "$target" "$json_output" "$@"; then
    add_step "$step_name" "trivy" "failed"
    return "$EXIT_ERROR"
  fi

  local findings
  if ! findings="$(trivy_count_findings "$json_output")"; then
    log_err "Trivy report is not readable: $json_output"
    add_step "$step_name" "trivy" "failed"
    return "$EXIT_ERROR"
  fi

  convert_report_if_needed "$json_output" "$converted_output" || true

  ## Gate de falha por severidade. É sempre avaliado: TRIVY_EXIT_CODE=0 só impede
  ## que o resultado derrube o comando.
  local gate="passed"
  local rc=0
  trivy_failure_gate "$json_output" || rc=$?
  if [[ $rc -eq $EXIT_GATE ]]; then
    gate="failed"
  elif [[ $rc -ne 0 ]]; then
    add_step "$step_name" "trivy" "failed" "" "$findings"
    return "$EXIT_ERROR"
  fi

  add_step "$step_name" "trivy" "success" "$gate" "$findings"
  return $rc
}

## Função genérica para os comandos individuais do Trivy: executa a etapa e gera artefatos pós-scan.
## Argumentos:
## $1 trivy_cmd (comando do Trivy, ex: "image", "fs", "repo", etc)
## $2 label (label para o relatório, ex: "image-scan", "filesystem-scan", etc)
## $3 default_json_name (nome padrão para o arquivo JSON de saída, ex: "trivy-image-scan.json")
## $4 target (image:tag ou path)
## $5 sbom_enabled (true|false)
## $6 sbom_format (formato do SBOM, ex: spdx-json, cyclonedx-json)
## $7 scan_path (diretório para coletar metadata SCM, default: auto_detect_path)
## $8...$n extra_flags (flags adicionais a serem passadas para o comando Trivy, ex: --ignorefile, --scanners, etc)
_do_trivy_scan() {
  local trivy_cmd="$1"
  local label="$2"
  local default_json_name="$3"
  local target="$4"
  local sbom_enabled="$5"
  local sbom_format="$6"
  local scan_path="$7"
  shift 7

  ## O JSON é sempre gerado (é dele que o gate depende). TRIVY_OUTPUT define o
  ## path do relatório no formato pedido, seja ele o próprio JSON ou o convertido.
  local format="${TRIVY_FORMAT:-json}"
  local json_output="$REPORT_DIR/$default_json_name"
  local converted_output=""
  if [[ "$format" == "json" ]]; then
    json_output="${TRIVY_OUTPUT:-$json_output}"
  else
    converted_output="${TRIVY_OUTPUT:-$REPORT_DIR/${default_json_name%.json}.$format}"
  fi

  local step_name
  case "$trivy_cmd" in
    image) step_name="image_scan" ;;
    config) step_name="config_scan" ;;
    *) step_name="source_scan" ;;
  esac

  trivy_step "$step_name" "$trivy_cmd" "$target" "$json_output" "$converted_output" "$@" || true

  local rc
  rc="$(command_exit_code)" || rc=$EXIT_ERROR

  local post_rc=0
  _post_scan_artifacts "$label" "trivy" "$target" "$json_output" "$sbom_enabled" "$sbom_format" "$scan_path" "$trivy_cmd" "$rc" "$@" || post_rc=$?
  [[ $rc -eq 0 && $post_rc -ne 0 ]] && rc=$EXIT_ERROR

  if [[ -s "$json_output" ]]; then
    log "$label report saved in: $json_output"
    echo "$json_output"
  fi

  return $rc
}

## --- Betterleaks (v2) --------------------------------------------------------
## Contrato usado aqui (https://github.com/betterleaks/betterleaks/blob/main/docs/v2_migration.md):
## - `git` lê o histórico e `fs` lê os arquivos; o `dir` da v1 não existe mais.
## - A saída é só JSON: { schema_version, findings[], scan{ state } }.
## - Nada é carregado sozinho do repositório escaneado (config ou ignore file).
## - Não há baseline: findings aceitos entram por fingerprint, via --ignore-file.

## Avisa quando o alvo tem arquivos que a v1 carregava sozinha e a v2 ignora.
## Argumentos:
## $1 target (diretório escaneado)
betterleaks_warn_unloaded_files() {
  local target="$1"
  local name

  if [[ -z "${BETTERLEAKS_CONFIG:-}" && -z "${BETTERLEAKS_CONFIG_TOML:-}" ]]; then
    for name in .betterleaks.toml .gitleaks.toml; do
      [[ -f "$target/$name" ]] && log_warn "$name found but not loaded: Betterleaks v2 needs BETTERLEAKS_CONFIG=<path>."
    done
  fi

  if [[ -z "${BETTERLEAKS_IGNORE_FILE:-}" ]]; then
    for name in .betterleaksignore .gitleaksignore; do
      [[ -f "$target/$name" ]] && log_warn "$name found but not loaded: Betterleaks v2 needs BETTERLEAKS_IGNORE_FILE=<path>, with v2 fingerprints."
    done
  fi

  return 0
}

## Monta a config do modo `fs`, que ignora os diretórios .git, e imprime o path.
## A v2 deixou de ignorá-los por default: sem isto os objetos do git e a
## credencial que o checkout do CI grava em .git/config viram findings.
## Argumentos:
## $1 config (config do usuário; vazio = regras padrão)
betterleaks_fs_config() {
  local config="${1:-}"
  local fs_config="$ARK_TMP_DIR/betterleaks-fs.toml"

  {
    cat <<'EOF'
prefilter = '''
matchesAny(attributes["path"], [`(?:^|/)\.git/`])
'''

[extend]
EOF
    if [[ -n "$config" ]]; then
      jq -n -r --arg path "$config" '"path = \($path | @json)"'
    else
      echo "useDefault = true"
    fi
  } > "$fs_config" || { log_err "Could not write: $fs_config"; return "$EXIT_ERROR"; }

  ## O Betterleaks aceita até 2 níveis de `extend`. Se a config do usuário já usa
  ## os dois, ela roda sozinha. Config inválida também cai aqui, e o scan mostra
  ## o erro original.
  if [[ -n "$config" ]] && ! betterleaks config check --config "$fs_config" >/dev/null 2>&1; then
    log_warn "Could not extend '$config' to skip .git directories; using it as is."
    fs_config="$config"
  fi

  echo "$fs_config"
}

## Junta o ignore file e o baseline em um único ignore file e imprime o path.
## A v2 não tem baseline, então os fingerprints do relatório anterior fazem esse
## papel. O fingerprint é do valor do segredo: um segredo aceito continua aceito
## se mudar de arquivo.
## Argumentos:
## $1 baseline (relatório JSON do Betterleaks v2 com os findings aceitos)
## $2 ignore_file (ignore file do usuário; pode ser vazio)
betterleaks_baseline_ignore_file() {
  local baseline="$1"
  local ignore_file="${2:-}"
  local merged="$ARK_TMP_DIR/betterleaks-ignore.txt"

  if [[ ! -r "$baseline" ]]; then
    log_err "Baseline not found or not readable: $baseline"
    return "$EXIT_ERROR"
  fi
  if ! jq -e 'type == "object" and (.findings | type) == "array"' "$baseline" >/dev/null 2>&1; then
    log_err "Baseline '$baseline' is not a Betterleaks v2 report (v1 baselines cannot be converted)."
    log_err "Run secret-scan, review the findings and use the new betterleaks.json as the baseline."
    return "$EXIT_ERROR"
  fi
  if [[ -n "$ignore_file" && ! -r "$ignore_file" ]]; then
    log_err "Ignore file not found or not readable: $ignore_file"
    return "$EXIT_ERROR"
  fi

  {
    if [[ -n "$ignore_file" ]]; then
      cat "$ignore_file"
      echo
    fi
    jq -r '.findings[].match.fingerprint // empty' "$baseline" | sort -u
  } > "$merged"

  echo "$merged"
}

## Função para executar o scan do Betterleaks.
## Retorna 0 só quando o scan terminou completo e o relatório foi gravado, com ou
## sem findings; quem bloqueia é o gate. Qualquer outro caso é erro.
## Argumentos:
## $1 target (diretório ou repositório a ser escaneado)
## $2 output (path do arquivo de saída do relatório JSON)
## $3 no_git (true|false, força scan dos arquivos, sem histórico; default: false)
## $4...$n extra_flags (flags adicionais a serem passadas para o comando Betterleaks, ex: --confidence high)
run_betterleaks() {
  local target="$1"
  local output="$2"
  local no_git="${3:-false}"
  shift 2
  shift || true
  local format="${BETTERLEAKS_FORMAT:-json}"
  local config="${BETTERLEAKS_CONFIG:-}"
  local ignore_file="${BETTERLEAKS_IGNORE_FILE:-}"
  local redact="${BETTERLEAKS_REDACT:-100}"

  ## Verifica se o comando Betterleaks está disponível antes de tentar executar o scan.
  require_command betterleaks || return 127

  ## Um relatório de execução anterior no mesmo path não pode passar por atual.
  rm -f "$output"

  if [[ "$format" != "json" ]]; then
    log_warn "BETTERLEAKS_FORMAT='$format' is not available (Betterleaks v2 only writes JSON). Using json."
  fi

  ## Variável repassada vazia (`-e BETTERLEAKS_VALIDATE`) é erro para o Betterleaks.
  [[ -z "${BETTERLEAKS_VALIDATE:-}" ]] && unset BETTERLEAKS_VALIDATE
  [[ -z "${BETTERLEAKS_ANALYZE:-}" ]] && unset BETTERLEAKS_ANALYZE
  [[ -z "${BETTERLEAKS_FINGERPRINT_HMAC_KEY:-}" ]] && unset BETTERLEAKS_FINGERPRINT_HMAC_KEY

  ## Seleciona o modo do Betterleaks com base no alvo e nos envs.
  local mode="git"
  if is_true "$no_git" || is_true "${BETTERLEAKS_NO_GIT:-false}" || [[ ! -e "$target/.git" ]]; then
    mode="fs"
  fi
  if [[ "$mode" == "git" && -f "$target/.git/shallow" ]]; then
    log "Shallow clone: only the fetched commits are scanned (fetch-depth: 0 / GIT_DEPTH: \"0\" covers the full history)."
  fi

  ## Config: arquivo, conteúdo inline (BETTERLEAKS_CONFIG_TOML) ou regras padrão.
  if [[ -n "$config" && ! -r "$config" ]]; then
    log_err "BETTERLEAKS_CONFIG not found or not readable: $config"
    return "$EXIT_ERROR"
  fi
  if [[ -z "$config" && -n "${BETTERLEAKS_CONFIG_TOML:-}" ]]; then
    config="$ARK_TMP_DIR/betterleaks-inline.toml"
    printf '%s\n' "$BETTERLEAKS_CONFIG_TOML" > "$config"
  fi
  betterleaks_warn_unloaded_files "$target"
  if [[ "$mode" == "fs" ]]; then
    config="$(betterleaks_fs_config "$config")" || return "$EXIT_ERROR"
  fi

  if [[ -n "${BETTERLEAKS_BASELINE:-}" ]]; then
    ignore_file="$(betterleaks_baseline_ignore_file "$BETTERLEAKS_BASELINE" "$ignore_file")" || return "$EXIT_ERROR"
  fi

  ## Redação do segredo no relatório: percentual mascarado 0-100
  ## (default: 100). Ex.: 80 mantém 20% visível para identificação; 0 desativa
  ## e grava em claro. Valor inválido cai no fail-safe (100% mascarado).
  if [[ ! "$redact" =~ ^[0-9]+$ ]] || (( redact > 100 )); then
    log_warn "Invalid BETTERLEAKS_REDACT '$redact' (expected 0-100); using 100."
    redact=100
  fi

  ## --exit-code 0 separa findings de erro. Sem ele os dois saem com 1 na 2.0.3
  ## (a documentação diz 2 para erro), e uma config inválida pareceria um scan.
  local tmp_report="$ARK_TMP_DIR/betterleaks.json"
  local tool_log="$ARK_TMP_DIR/betterleaks.log"
  local betterleaks_args=( "$mode" "$target" --output "$tmp_report" --exit-code 0 --silent --no-banner --no-color )
  [[ -n "$config" ]] && betterleaks_args+=( --config "$config" )
  [[ -n "$ignore_file" ]] && betterleaks_args+=( --ignore-file "$ignore_file" )
  (( redact > 0 )) && betterleaks_args+=( "--redact=$redact" )

  ## Executa o comando Betterleaks e captura o código de saída.
  local rc=0
  rm -f "$tmp_report"
  betterleaks "${betterleaks_args[@]}" "$@" >/dev/null 2>"$tool_log" || rc=$?

  if [[ $rc -ne 0 ]]; then
    log_err "Betterleaks failed (exit $rc):"
    log_tool_output "$tool_log"
    return "$EXIT_ERROR"
  fi

  ## Só aceita um relatório completo e no formato conhecido. É a trava para a
  ## próxima mudança incompatível do Betterleaks.
  if ! jq -e '
    (.schema_version | tostring) == "1"
    and (.findings | type) == "array"
    and .scan.state == "complete"
  ' "$tmp_report" >/dev/null 2>&1; then
    log_err "Betterleaks did not write a complete report in the expected format (schema_version 1)."
    log_tool_output "$tool_log"
    return "$EXIT_ERROR"
  fi

  ## Arquivo pulado (ex.: sem permissão de leitura) não derruba o scan, mas também
  ## não foi verificado: precisa aparecer no log.
  local skipped
  skipped="$(grep ' WRN ' "$tool_log" | grep -v 'leaks found' || true)"
  if [[ -n "$skipped" ]]; then
    log_warn "Betterleaks warnings ($(printf '%s\n' "$skipped" | wc -l)):"
    printf '%s\n' "$skipped" | head -n 10 | sed 's/^/    /' >&2
  fi

  mkdir -p "$(dirname "$output")" && mv -f "$tmp_report" "$output" \
    || { log_err "Cannot write the report to: $output"; return "$EXIT_ERROR"; }
}

## Conta os findings de um relatório do Betterleaks v2. Falha se não for legível.
## Argumentos:
## $1 output (path do relatório JSON)
betterleaks_count_findings() {
  jq -e '.findings | if type == "array" then length else error("not a Betterleaks v2 report") end' "${1:-}" 2>/dev/null
}

## Indica se segredos encontrados bloqueiam. Só um valor explícito desliga: um erro
## de digitação em BETTERLEAKS_FAIL_ON_FINDINGS não pode aprovar segredos.
betterleaks_gate_enabled() {
  case "${BETTERLEAKS_FAIL_ON_FINDINGS:-true}" in
    0|false|False|FALSE|no|No|NO|off|Off|OFF) return 1 ;;
    *) return 0 ;;
  esac
}

## Função para aplicar gate de falha com base no relatório do Betterleaks.
## Retorna 0 (passou ou desligado), 1 (bloqueou) ou 2 (relatório ilegível).
## Argumentos:
## $1 output (path do arquivo de saída do relatório JSON)
betterleaks_failure_gate() {
  local output="$1"

  ## Relatório ausente ou ilegível é erro, nunca "nenhum segredo".
  local count
  if ! count="$(betterleaks_count_findings "$output")"; then
    log_err "Betterleaks gate: cannot read the report '$output'. Failing, since it cannot be assumed clean."
    return "$EXIT_ERROR"
  fi

  ## Verifica se o count é 0.
  if (( count == 0 )); then
    log_ok "No secrets found."
    return 0
  fi

  ## Se encontrou findings, loga o número e decide se deve falhar com base na configuração.
  log_err "Betterleaks: $count potential secret(s) detected (see $output)"

  ## Summary seguro por finding: apenas regra, arquivo, linha e commit — nunca
  ## os campos de `match`, que podem conter o conteúdo do segredo. Caracteres de
  ## controle são trocados: o nome do arquivo vem do repositório escaneado.
  local max_log="${BETTERLEAKS_LOG_MAX_FINDINGS:-20}"
  [[ "$max_log" =~ ^[0-9]+$ ]] || max_log=20
  jq -r --argjson max "$max_log" '
    .findings[:$max][] |
    "  - \(.rule_id // "unknown-rule")  \(.location.path // "?"):\(.location.start_line // "?")"
    + ((.attributes["git.sha"] // "") as $sha | if $sha != "" then "  commit \($sha[0:7])" else "" end)
    | gsub("[[:cntrl:]]"; "?")
  ' "$output" >&2 2>/dev/null || true

  ## Indica quando o log foi truncado em relação ao relatório completo.
  if (( count > max_log )); then
    log_err "  ... and $((count - max_log)) more finding(s) in the report."
  fi

  betterleaks_gate_enabled && return "$EXIT_GATE"

  return 0
}

## Etapa completa do Betterleaks: scan e gate. Registra o resultado em STEPS e
## retorna 0 (passou), 1 (gate bloqueou) ou 2 (erro).
## Argumentos:
## $1 target | $2 output | $3 no_git (true|false)
## $4...$n extra_flags (flags adicionais do Betterleaks)
secret_step() {
  local output="$2"
  local rc=0
  local findings

  if ! run_betterleaks "$@" || ! findings="$(betterleaks_count_findings "$output")"; then
    add_step "secret_scan" "betterleaks" "failed"
    return "$EXIT_ERROR"
  fi

  betterleaks_failure_gate "$output" || rc=$?

  local gate="passed"
  if ! betterleaks_gate_enabled; then
    gate="disabled"
  elif [[ $rc -ne 0 ]]; then
    gate="failed"
  fi

  add_step "secret_scan" "betterleaks" "success" "$gate" "$findings"
  return $rc
}

## --- Hadolint ----------------------------------------------------------------
## Executa o Hadolint em um arquivo. O JSON é sempre gerado e completo
## (--no-fail), porque é dele que o gate depende; outro formato em
## HADOLINT_FORMAT sai em um arquivo à parte.
## Retorna 0 quando o lint rodou (com ou sem findings) e 2 em caso de erro.
## Argumentos:
## $1 file (Dockerfile)
## $2 json_output (path do relatório JSON)
## $3 converted_output (path do relatório no formato HADOLINT_FORMAT; vazio = não gera)
## $4...$n extra_flags (flags adicionais do Hadolint)
run_hadolint() {
  local file="$1"
  local json_output="$2"
  local converted_output="$3"
  shift 3

  require_command hadolint || return 127

  local tool_log="$ARK_TMP_DIR/hadolint.log"
  local hadolint_args=( --no-fail )
  [[ -n "${HADOLINT_CONFIG:-}" ]] && hadolint_args+=( --config "$HADOLINT_CONFIG" )

  ## Com --no-fail, qualquer exit code != 0 é erro real de execução.
  ## O Hadolint também lê HADOLINT_FORMAT do ambiente e gravaria os dois formatos
  ## no mesmo arquivo; por isso o unset, só nesta chamada.
  local rc=0
  (
    unset HADOLINT_FORMAT
    hadolint "${hadolint_args[@]}" --format json "$@" "$file"
  ) > "$json_output" 2> "$tool_log" || rc=$?
  if [[ $rc -ne 0 ]] || ! jq -e -s 'length == 1 and (.[0] | type) == "array"' "$json_output" >/dev/null 2>&1; then
    log_err "Hadolint failed on '$file' (exit $rc):"
    log_tool_output "$tool_log"
    rm -f "$json_output"
    return "$EXIT_ERROR"
  fi

  if [[ -n "$converted_output" ]]; then
    hadolint "${hadolint_args[@]}" --format "$HADOLINT_FORMAT" "$@" "$file" > "$converted_output" 2> "$tool_log" \
      || { log_warn "Hadolint could not write the '$HADOLINT_FORMAT' report:"; log_tool_output "$tool_log"; }
  fi

  return 0
}

## --- Failure gate Hadolint ---------------------------------------------------
## Avalia gate de falha por nível a partir de um relatório JSON do Hadolint.
## Retorna 0 (passou), 1 (bloqueou) ou 2 (relatório ilegível).
## O relatório sempre contém todos os níveis (error/warning/info/style); o gate
## apenas decide o que bloqueia — mesmo conceito report/gate do Trivy
## (TRIVY_SEVERITY vs TRIVY_SEVERITY_FAIL).
## Argumentos:
## $1 output (path do relatório JSON do Hadolint — array de findings)
## $2 fail_level (nível mínimo que dispara falha, default: HADOLINT_FAILURE_LEVEL ou "error")
hadolint_failure_gate() {
  local output="${1:-}"
  local fail_level="${2:-${HADOLINT_FAILURE_LEVEL:-error}}"

  ## Verifica se 'jq' está disponível para processar o JSON.
  require_command jq || return 127

  ## Relatório ausente ou que não é um array JSON é erro, nunca "sem findings".
  local total
  if ! total=$(jq -e 'if type == "array" then length else error("not a Hadolint report") end' "$output" 2>/dev/null); then
    log_err "Hadolint gate: cannot read the report '$output'. Failing, since it cannot be assumed clean."
    return "$EXIT_ERROR"
  fi

  ## Verifica se há findings no relatório.
  if (( total == 0 )); then
    log_ok "Hadolint: no findings."
    return 0
  fi

  ## Summary por nível (sempre logado quando há findings).
  local level_summary
  level_summary=$(jq -r '
    group_by(.level // "unknown")
    | map("\(.[0].level // "unknown"): \(length)")
    | join(", ")
  ' "$output" 2>/dev/null || echo "")
  log_warn "Hadolint: $total finding(s) — $level_summary"

  ## Itemização: código [nível] arquivo:linha mensagem (limitado no log).
  local max_log="${HADOLINT_LOG_MAX_FINDINGS:-20}"
  [[ "$max_log" =~ ^[0-9]+$ ]] || max_log=20
  jq -r --argjson max "$max_log" '
    .[:$max][] |
    "  - \(.code // "?") [\(.level // "?")] \(.file // "?"):\(.line // "?") \(.message // "")"
    | gsub("[[:cntrl:]]"; "?")
  ' "$output" >&2 2>/dev/null || true

  ## Indica quando o log foi truncado em relação ao relatório completo.
  if (( total > max_log )); then
    log_warn "  ... and $((total - max_log)) more finding(s) in the report."
  fi

  ## Normaliza o nível de falha e resolve os níveis que bloqueiam.
  fail_level=$(echo "$fail_level" | tr '[:upper:]' '[:lower:]')
  local gate_levels=""
  case "$fail_level" in
    error) gate_levels='["error"]' ;;
    warning) gate_levels='["error","warning"]' ;;
    info) gate_levels='["error","warning","info"]' ;;
    style) gate_levels='["error","warning","info","style"]' ;;
    none|ignore)
      log "Hadolint gate disabled (failure level: $fail_level)."
      return 0
    ;;
    *)
      log_warn "Unknown Hadolint failure level '$fail_level'; using 'error'."
      gate_levels='["error"]'
    ;;
  esac

  ## Conta os findings no nível de falha ou acima.
  local gate_count
  gate_count=$(jq --argjson lvls "$gate_levels" '
    [ .[] | select(.level as $l | $lvls | index($l)) ] | length
  ' "$output")

  ## Verifica se encontrou findings que correspondem ao critério de falha.
  if (( gate_count > 0 )); then
    log_err "Hadolint failure gate: $gate_count finding(s) at level '$fail_level' or above."
    return "$EXIT_GATE"
  fi

  log_ok "Hadolint gate passed: no findings at level '$fail_level' or above."
  return 0
}

## Aplica o gate do Hadolint e registra a etapa em STEPS.
## Argumentos:
## $1 output (relatório JSON; no full-scan, a união de todos os Dockerfiles)
hadolint_gate_step() {
  local output="$1"
  local rc=0
  hadolint_failure_gate "$output" || rc=$?

  if [[ $rc -ne 0 && $rc -ne $EXIT_GATE ]]; then
    add_step "dockerfile_lints" "hadolint" "failed"
    return "$EXIT_ERROR"
  fi

  local gate="passed"
  if [[ $rc -eq $EXIT_GATE ]]; then
    gate="failed"
  elif [[ "${HADOLINT_FAILURE_LEVEL:-error}" =~ ^([Nn][Oo][Nn][Ee]|[Ii][Gg][Nn][Oo][Rr][Ee])$ ]]; then
    gate="disabled"
  fi

  add_step "dockerfile_lints" "hadolint" "success" "$gate" "$(jq 'length' "$output")"
  return $rc
}

## --- Conversão de relatório para outros formatos (se necessário) -------------
## Converte o relatório JSON do Trivy para TRIVY_FORMAT, quando não for json.
## Argumentos:
## $1 json_output (path do arquivo de entrada JSON)
## $2 out_path (path do arquivo de saída no formato convertido)
convert_report_if_needed() {
  local json_output="$1"
  local out_path="$2"
  local format="${TRIVY_FORMAT:-json}"

  ## Verifica se o formato desejado é JSON
  [[ "$format" == "json" ]] && return 0

  log "Converting report to '$format' -> $out_path"
  rm -f "$out_path"

  ## --exit-code 0: o Trivy lê TRIVY_EXIT_CODE do ambiente e sairia com erro por
  ## ter achado findings, mesmo com a conversão feita.
  local tool_log="$ARK_TMP_DIR/trivy-convert.log"
  trivy convert --exit-code 0 --format "$format" --output "$out_path" "$json_output" 2> "$tool_log" \
    || { log_warn "Convert failed to '$format' format:"; log_tool_output "$tool_log" 5; return 1; }

  ## Quando o formato for table, imprime o conteúdo em stdout para facilitar a identificação das CVEs no console.
  if [[ "$format" == "table" ]]; then
    if [[ -s "$out_path" ]]; then
      echo
      echo "=== Trivy report (table) ==="
      cat "$out_path"
      echo
    else
      log_warn "Table report is empty: $out_path"
    fi
  fi
}

## --- HTTP send helpers -------------------------------------------------------
## Função para montar argumentos para curl (headers, token, body), executa curl e verifica retornado.
## Argumentos:
## $1 file (path do arquivo a ser enviado)
## $2 url (endpoint para envio)
## $3 token (token de autenticação, se necessário)
## $4 headers (headers adicionais, uma linha por header: "Key: Value")
## $5 method (HTTP method, default: POST)
## $6 payload (tipo do corpo enviado: report|sbom, default: report)
_send_to_url() {
  local file="${1:-}"
  local url="${2:-}"
  local token="${3:-}"
  local headers="${4:-}"
  local method="${5:-POST}"
  local payload="${6:-report}"

  local curl_args=( -s -S -w "\n%{http_code}" -X "$method" -H "Content-Type: application/json" )

  ## Sem limite de tempo, um destino que não responde prende o job até o timeout do CI.
  curl_args+=( --connect-timeout 10 --max-time "${REPORT_TIMEOUT:-120}" )

  ## Identifica o tipo do corpo: relatório e SBOM podem chegar no mesmo
  ## endpoint (fallback de REPORT_SBOM_URL para REPORT_URL) e ambos são JSON.
  curl_args+=( -H "X-Ark-Payload: $payload" )

  ## Token de autenticação
  [[ -n "$token" ]] && curl_args+=( -H "Authorization: Bearer $token" )
  ## Headers extras (uma linha por header: "Key: Value")
  if [[ -n "$headers" ]]; then
    ## Itera sobre as linhas de headers e adiciona cada uma como um argumento -H
    while IFS= read -r header; do
      [[ -n "$header" ]] && curl_args+=( -H "$header" )
    done <<< "$headers"
  fi

  curl_args+=( --data-binary @"$file" )

  log "Sending $payload to $(url_origin "$url") ..."
  local response
  local http_code
  local body

  response=$(curl "${curl_args[@]}" "$url" 2>&1) || true
  http_code=$(echo "$response" | tail -1)
  body=$(echo "$response" | sed '$d')

  ## Verifica código HTTP
  if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
    log_ok "Upload of $payload succeeded (HTTP $http_code)"
    return 0
  fi

  log_err "Failed upload of $payload (HTTP $http_code): $body"

  return 1
}

## Função genérica de envio de relatório (aceita todos os parâmetros explicitamente)
## Argumentos:
## $1 file (path do arquivo a ser enviado)
## $2 urls (endpoints para envio, separados por vírgula)
## $3 token (token de autenticação, se necessário)
## $4 headers (headers adicionais, uma linha por header: "Key: Value")
## $5 method (HTTP method, default: POST)
## $6 fail_on_error (se deve falhar em caso de erro, default: false)
## $7 payload (tipo do corpo enviado: report|sbom, default: report)
_send_report_generic() {
  local file="${1:-}"
  local urls="${2:-}"
  local token="${3:-}"
  local headers="${4:-}"
  local method="${5:-POST}"
  local fail_on_error="${6:-false}"
  local payload="${7:-report}"

  ## Verifica se url está definida
  if [[ -z "$urls" ]]; then
    log_warn "No URL configured. Skipping report upload."
    return 0
  fi

  ## Verifica se o arquivo existe
  if [[ -z "$file" || ! -f "$file" ]]; then
    log_warn "Report file not found: $file"
    is_true "$fail_on_error" && return 1 || return 0
  fi

  local has_failure=0
  local url

  ## Itera sobre as URLs separadas por vírgula
  while IFS= read -r url; do
    # Trim de espaços
    url="${url#"${url%%[![:space:]]*}"}"
    url="${url%"${url##*[![:space:]]}"}"
    [[ -z "$url" ]] && continue
    _send_to_url "$file" "$url" "$token" "$headers" "$method" "$payload" || has_failure=1
  done <<< "${urls//,/$'\n'}"

  ## Verifica se houve falha em algum envio
  if [[ $has_failure -ne 0 ]]; then
    is_true "$fail_on_error" && return 1
  fi

  return 0
}

## Envia o relatório padrão para todas as URLs configuradas em REPORT_URL
## Argumentos:
## $1 file (path do arquivo a ser enviado)
send_report() {
  _send_report_generic "${1:-}" \
    "${REPORT_URL:-}" \
    "${REPORT_TOKEN:-}" \
    "${REPORT_HEADERS:-}" \
    "${REPORT_METHOD:-POST}" \
    "${REPORT_FAIL_ON_ERROR:-false}" \
    "report"
}

## Envia o SBOM. O destino decide de onde vêm as credenciais:
## - Sem REPORT_SBOM_URL: vai para REPORT_URL, com as credenciais do relatório
##   (REPORT_TOKEN/REPORT_HEADERS; REPORT_SBOM_TOKEN/REPORT_SBOM_HEADERS, se
##   definidos, têm precedência).
## - Com REPORT_SBOM_URL: usa apenas REPORT_SBOM_TOKEN/REPORT_SBOM_HEADERS. As
##   credenciais do relatório NÃO são herdadas, para nunca seguirem para um
##   destino diferente daquele para o qual foram emitidas.
## REPORT_SBOM_METHOD e REPORT_SBOM_FAIL_ON_ERROR não são credenciais e sempre
## herdam de REPORT_METHOD/REPORT_FAIL_ON_ERROR.
## Argumentos:
## $1 file (path do arquivo a ser enviado)
send_sbom_report() {
  local url
  local token
  local headers

  if [[ -n "${REPORT_SBOM_URL:-}" ]]; then
    url="$REPORT_SBOM_URL"
    token="${REPORT_SBOM_TOKEN:-}"
    headers="${REPORT_SBOM_HEADERS:-}"

    ## Avisa (só os nomes das variáveis, nunca os valores) quando o envio fica
    ## sem uma credencial que existe apenas para o relatório.
    local not_inherited=()
    if [[ -z "$token" && -n "${REPORT_TOKEN:-}" ]]; then
      not_inherited+=( "REPORT_TOKEN (set REPORT_SBOM_TOKEN)" )
    fi
    if [[ -z "$headers" && -n "${REPORT_HEADERS:-}" ]]; then
      not_inherited+=( "REPORT_HEADERS (set REPORT_SBOM_HEADERS)" )
    fi
    if (( ${#not_inherited[@]} > 0 )); then
      local joined
      joined="$(printf '%s, ' "${not_inherited[@]}")"
      log_warn "REPORT_SBOM_URL is set: SBOM upload does not inherit ${joined%, }."
    fi
  else
    url="${REPORT_URL:-}"
    token="${REPORT_SBOM_TOKEN:-${REPORT_TOKEN:-}}"
    headers="${REPORT_SBOM_HEADERS:-${REPORT_HEADERS:-}}"
    if [[ -n "$url" ]]; then
      log "REPORT_SBOM_URL not set: SBOM goes to REPORT_URL (header X-Ark-Payload: sbom)."
    fi
  fi

  _send_report_generic "${1:-}" \
    "$url" \
    "$token" \
    "$headers" \
    "${REPORT_SBOM_METHOD:-${REPORT_METHOD:-POST}}" \
    "${REPORT_SBOM_FAIL_ON_ERROR:-${REPORT_FAIL_ON_ERROR:-false}}" \
    "sbom"
}

## --- Envio automático --------------------------------------------------------
## Verifica se os comandos de scan individuais devem enviar o relatório.
## Ativo por default; REPORT_SEND_EACH_SCAN=false (ou 0/no/off) desliga.
## Não afeta o full-scan, que envia apenas o relatório consolidado.
should_send_each_scan() {
  is_true "${REPORT_SEND_EACH_SCAN:-true}"
}

## Envia o relatório ao final de um scan, apenas quando há REPORT_URL.
## Sem destino configurado não faz nada (e não loga aviso).
## Argumentos:
## $1 file (path do arquivo a ser enviado)
auto_send_report() {
  [[ -z "${REPORT_URL:-}" ]] && return 0
  send_report "${1:-}"
}

## Envia o SBOM ao final de um scan, apenas quando há destino configurado
## (REPORT_SBOM_URL ou, na falta dele, REPORT_URL).
## Argumentos:
## $1 file (path do arquivo a ser enviado)
auto_send_sbom_report() {
  [[ -z "${REPORT_SBOM_URL:-}" && -z "${REPORT_URL:-}" ]] && return 0
  send_sbom_report "${1:-}"
}

## --- Ajuda -------------------------------------------------------------------
## Exibe a ajuda geral
usage() {
  cat <<'EOF'
ark-tools - Security Scanner (Trivy + Hadolint + Betterleaks)

Commands:
  image-scan <image>            Trivy image scan                              [is, img-scan]
  filesystem-scan [path]        Trivy filesystem scan                         [fs, fs-scan]
  config-scan [path]            Trivy IaC config scan                         [cs, cfg-scan]
  repo-scan <path|url>          Trivy repository scan                         [rs, rp-scan]
  dockerfile-lint [file]        Hadolint Dockerfile lint                      [dl, hadolint]
  secret-scan [path]            Betterleaks secret scan                       [ss, sec-scan]
  full-scan [opts] <image>      All-in-one scan (Trivy+Hadolint+Betterleaks)  [all]
  send-report <file>            Send report via webhook                       [send]
  version                       Show versions                                 [-v, --version]
  help                          Show this help                                [-h, --help]

Metadata flags (all scan commands):
  --branch <name>      SCM branch
  --commit <sha>       SCM commit SHA
  --user <name>        CI user
  --repository <name>  SCM repository (alias: --repo)
  --tag <name>         SCM tag

  Precedence: CLI flag > env (CI_BRANCH, CI_COMMIT, CI_USER, CI_REPOSITORY, CI_TAG)
              > native CI env (auto-detected) > git (best effort) > empty

  Auto-detected platforms: GitLab CI, GitHub Actions, Azure DevOps,
                           Bitbucket Pipelines, Jenkins.

Trivy environment variables:
  Report scope (what goes into the report):
    TRIVY_SEVERITY             (default: "UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL")
    TRIVY_IGNORE_UNFIXED       (default: "false") drops unfixed vulns from the report
  Gate scope (what blocks the pipeline):
    TRIVY_SEVERITY_FAIL        (default: "HIGH,CRITICAL")
    TRIVY_IGNORE_UNFIXED_FAIL  (default: "true") blocks only on vulns with a fix
    TRIVY_EXIT_CODE            (default: ARK_EXIT_CODE) see "Exit codes" below

  The gate evaluates the report, so *_FAIL only narrows what was collected:
  a finding excluded by TRIVY_SEVERITY/TRIVY_IGNORE_UNFIXED can never block.

  TRIVY_FORMAT           (e.g. "json", "sarif", "table")
  TRIVY_OUTPUT           (e.g. "trivy.sarif"; full-scan uses it only for a
                         non-JSON format together with --skip-image)
  TRIVY_TIMEOUT          (default: "10m")
  TRIVY_SCANNERS         (default: Trivy's own, "vuln,secret"; add "misconfig" to
                         check IaC in filesystem-scan/repo-scan/full-scan)
  TRIVY_ALL_PACKAGES     (default: "true") includes all packages in report (only JSON)
  TRIVY_IGNOREFILE       path to .trivyignore; a missing file is an error
                         (auto-detect when not set: /.trivyignore or ./.trivyignore)
  TRIVY_SERVER           Trivy server endpoint (optional)
  TRIVY_TOKEN            auth token (env-only by default)
  TRIVY_TOKEN_AS_FLAG    (default: "false")
  TRIVY_SERVER_REQUIRED  (default: "false")  No fallback when true
  SBOM_FORMAT            (default: "cyclonedx" | "spdx-json")
  SBOM_OUTPUT            (default: output file when --sbom is enabled)

Betterleaks environment variables:
  BETTERLEAKS_OUTPUT           (default: "$REPORT_DIR/betterleaks.json", always JSON)
  BETTERLEAKS_NO_GIT           (default: "false") "true" scans the files only
  BETTERLEAKS_CONFIG           path to a Betterleaks v2 config file
  BETTERLEAKS_CONFIG_TOML      config content, when there is no file
  BETTERLEAKS_IGNORE_FILE      file with the fingerprints of accepted secrets
  BETTERLEAKS_BASELINE         previous betterleaks.json (v2) with accepted findings
  BETTERLEAKS_EXIT_CODE        (default: ARK_EXIT_CODE) see "Exit codes" below
  BETTERLEAKS_FAIL_ON_FINDINGS (default: "true") "false" turns the gate off
  BETTERLEAKS_REDACT           (default: "100") percent of the secret masked in
                               the report, 0-100 (e.g. "80" masks 80% and keeps
                               20% visible); "0" disables and writes in clear
  BETTERLEAKS_LOG_MAX_FINDINGS (default: "20") max findings itemized in the log

  Betterleaks v2 loads nothing from the scanned repository on its own: config and
  ignore files only count when set above. A missing or invalid one is an error.

  On findings the log prints a safe summary (rule, file:line, commit) — never
  the secret content itself.

Hadolint environment variables:
  HADOLINT_CONFIG           path to .hadolint.yaml
  HADOLINT_FORMAT           (default: "json") any other format is written to an
                            extra file; the JSON report is always there
  HADOLINT_EXIT_CODE        (default: ARK_EXIT_CODE) see "Exit codes" below
  HADOLINT_FAILURE_LEVEL    (default: "error") gate level: error|warning|info|style|none
  HADOLINT_OUTPUT           hadolint output file path
  HADOLINT_LOG_MAX_FINDINGS (default: "20") max findings itemized in the log

  Report/gate split (like Trivy): the JSON report always contains all levels;
  HADOLINT_FAILURE_LEVEL only controls which levels block the pipeline. The log
  always prints a per-level summary and an itemized list.

Full-scan environment variables:
  FULL_SCAN_PATH          project path (default: auto-detect path)
  FULL_SCAN_DOCKERFILES   comma-separated list (default: "Dockerfile")
  FULL_SCAN_MODE          "fs" or "repo" (default: "fs")
  FULL_SCAN_SKIP_IMAGE    "true" to skip image scan (default: "false")
  FULL_SCAN_SKIP_LINT     "true" to skip Dockerfile lint (default: "false")
  FULL_SCAN_SKIP_SECRETS  "true" to skip betterleaks secret scan (default: "false")

Webhook (report send):
  REPORT_URL             comma-separated URLs (required for send-report)
  REPORT_TOKEN           Bearer token
  REPORT_HEADERS         extra headers (one per line)
  REPORT_METHOD          (default: "POST")
  REPORT_FAIL_ON_ERROR   (default: "false")
  REPORT_TIMEOUT         (default: "120") seconds allowed for each upload
  REPORT_SEND_EACH_SCAN  (default: "true") "false" stops individual scan
                         commands from sending; full-scan is not affected
  REPORT_DIR             (default: "/reports"; fallback: "/tmp/ark-reports")

  Every scan command sends its report when REPORT_URL is set. Each request
  carries the header "X-Ark-Payload: report" or "X-Ark-Payload: sbom".

Webhook (SBOM destination):
  REPORT_SBOM_URL           (optional) if not defined, the SBOM goes to REPORT_URL
  REPORT_SBOM_TOKEN         (optional) Bearer token for the SBOM upload
  REPORT_SBOM_HEADERS       (optional) extra headers for the SBOM upload
  REPORT_SBOM_METHOD        (optional) if not defined, uses REPORT_METHOD
  REPORT_SBOM_FAIL_ON_ERROR (optional) if not defined, uses REPORT_FAIL_ON_ERROR

  Credentials follow the destination:
    - without REPORT_SBOM_URL the SBOM goes to REPORT_URL with REPORT_TOKEN and
      REPORT_HEADERS (REPORT_SBOM_TOKEN/REPORT_SBOM_HEADERS win when set);
    - with REPORT_SBOM_URL only REPORT_SBOM_TOKEN and REPORT_SBOM_HEADERS are
      sent. REPORT_TOKEN and REPORT_HEADERS are never forwarded to it.

Pass-through flags:
  Use "--" to pass extra flags to Trivy/Hadolint/Betterleaks.
  Ex.: image-scan myimage:tag -- --ignore-unfixed

Exit codes (scan commands):
  0  every tool ran and no gate blocked
  1  a gate blocked (there are findings)
  2  error: a tool failed, a report is unreadable or the usage is invalid

  The code is decided by ark-tools at the end, after every tool has run:
    ARK_EXIT_CODE          (default: "1") applies to every tool
    TRIVY_EXIT_CODE        (default: ARK_EXIT_CODE) overrides it for Trivy
    HADOLINT_EXIT_CODE     (default: ARK_EXIT_CODE) overrides it for Hadolint
    BETTERLEAKS_EXIT_CODE  (default: ARK_EXIT_CODE) overrides it for Betterleaks

  "0" lets the pipeline go on whatever happens to the tool, findings or error:
  the failure stays in the log and in the report ("scan_status", "steps"). A tool
  that failed to run is highlighted as "EXECUTION FAILED", in red when the log
  has colors (terminal, CI or FORCE_COLOR=1; NO_COLOR=1 turns them off).
  1-255 is the code used when its gate blocks. Tool errors use 2, and win over
  gates; between gates, the highest code wins.
EOF
}

## --- Sub-comandos de ajuda específicos ---------------------------------------
## Ajuda para Image Scan
usage_image_scan() {
  cat <<'EOF'
Usage:
  image-scan [--sbom[=format]|--sbom-format <fmt>] <image> [-- <extra-flags>]

Examples:
  image-scan nginx:latest
  image-scan tooark/app:1.2.3 -- --ignore-unfixed --timeout 10m
  image-scan --sbom nginx:latest
  image-scan --sbom-format spdx-json nginx:latest
  img-scan nginx:latest
  is nginx:latest

Notes:
  - Uses Trivy image scan with common flags from environment variables.
  - Default output: $REPORT_DIR/trivy-image.json (or TRIVY_OUTPUT when set).
  - With --sbom: generates an additional SBOM report alongside the normal scan.
    SBOM output defaults to $REPORT_DIR/trivy-image.sbom.json (or SBOM_OUTPUT).
  - A ark-report-tools envelope is always generated for standardized sending.
  - Use "--" to pass additional flags directly to Trivy.
EOF
}

## Ajuda para Filesystem Scan
usage_filesystem_scan() {
  cat <<'EOF'
Usage:
  filesystem-scan [--sbom[=format]|--sbom-format <fmt>] [path] [-- <extra-flags>]

Examples:
  filesystem-scan
  filesystem-scan /workspace
  filesystem-scan /workspace -- --ignore-unfixed --timeout 10m
  filesystem-scan --sbom /workspace
  filesystem-scan --sbom-format spdx-json /workspace
  fs-scan /workspace
  fs /workspace

Notes:
  - Uses Trivy filesystem scan with common flags from environment variables.
  - Default output: $REPORT_DIR/trivy-filesystem.json (or TRIVY_OUTPUT when set).
  - With --sbom: generates an additional SBOM report alongside the normal scan.
    SBOM output defaults to $REPORT_DIR/trivy-filesystem.sbom.json (or SBOM_OUTPUT).
  - A ark-report-tools envelope is always generated for standardized sending.
  - Use "--" to pass additional flags directly to Trivy.
EOF
}

## Ajuda para Config Scan
usage_config_scan() {
  cat <<'EOF'
Usage:
  config-scan [path] [-- <extra-flags>]

Examples:
  config-scan
  config-scan /workspace
  config-scan /workspace -- --timeout 10m
  cfg-scan /workspace
  cs /workspace

Notes:
  - Uses Trivy config scan with common flags from environment variables.
    TRIVY_SCANNERS, TRIVY_IGNORE_UNFIXED and TRIVY_SERVER do not apply to it.
  - Output defaults to $REPORT_DIR/trivy-config.json (or TRIVY_OUTPUT when set).
  - A ark-report-tools envelope is always generated for standardized sending.
  - Use "--" to pass additional flags directly to Trivy.
EOF
}

## Ajuda para Repo Scan
usage_repo_scan() {
  cat <<'EOF'
Usage:
  repo-scan [path|url] [-- <extra-flags>]

Examples:
  repo-scan /workspace
  repo-scan https://github.com/aquasecurity/trivy
  repo-scan /workspace -- --ignore-unfixed --timeout 10m
  repo-scan https://github.com/aquasecurity/trivy -- --ignore-unfixed --timeout 10m
  rp-scan /workspace
  rs /workspace

Notes:
  - Uses Trivy repo scan with common flags from environment variables.
  - Output defaults to $REPORT_DIR/trivy-repo.json (or TRIVY_OUTPUT when set).
  - A ark-report-tools envelope is always generated for standardized sending.
  - Use "--" to pass additional flags directly to Trivy.
EOF
}

## Ajuda para Dockerfile Lint
usage_dockerfile_lint() {
  cat <<'EOF'
Usage:
  dockerfile-lint [Dockerfile] [-- <extra-flags>]

Examples:
  dockerfile-lint
  dockerfile-lint /workspace/Dockerfile -- --ignore DL3003
  hadolint /workspace/Dockerfile
  dl /workspace/Dockerfile

Notes:
  - Uses Hadolint with common flags from environment variables.
  - Output defaults to $REPORT_DIR/hadolint.json (or HADOLINT_OUTPUT when set).
    With another HADOLINT_FORMAT, HADOLINT_OUTPUT names that extra report.
  - The JSON report always contains all levels (error/warning/info/style);
    only findings at HADOLINT_FAILURE_LEVEL (default: "error") or above fail
    the command. The log prints a per-level summary and an itemized list.
  - A ark-report-tools envelope is always generated for standardized sending.
  - Use "--" to pass additional flags directly to Hadolint.
EOF
}

## Ajuda para Secret Scan
usage_secret_scan() {
  cat <<'EOF'
Usage:
  secret-scan [path] [--no-git] [--ignore-file <file>] [--baseline <file>] [-- <extra-flags>]

Examples:
  secret-scan
  secret-scan /workspace
  secret-scan /workspace --no-git
  secret-scan /workspace --baseline .betterleaks-baseline.json
  secret-scan /workspace --ignore-file .betterleaksignore
  secret-scan /workspace -- --confidence high
  sec-scan /workspace
  ss /workspace

Notes:
  - A git repository has its commit history scanned; --no-git (or a target
    without .git) scans the files instead. Uncommitted changes are only seen
    with --no-git.
  - Output defaults to $REPORT_DIR/betterleaks.json (or BETTERLEAKS_OUTPUT when set).
  - --ignore-file takes one SHA-256 fingerprint per line ("betterleaks fingerprint"
    generates one). --baseline takes a previous betterleaks.json (v2 format) and
    accepts every secret in it.
  - Secrets are fully redacted in the report by default (BETTERLEAKS_REDACT=100);
    lower the percent (e.g. "80") to keep part visible, or "0" to disable.
  - On findings the log prints a safe summary (rule, file:line, commit)
    without exposing the secret content.
  - A ark-report-tools envelope is always generated for standardized sending.
  - BETTERLEAKS_EXIT_CODE=0 reports the secrets without failing the command.
  - Use "--" to pass additional flags directly to Betterleaks.
EOF
}

## Ajuda para Full Scan (scan combinado)
usage_full_scan() { cat <<'EOF'
Usage:
  full-scan [options] <image> [-- <extra-flags>]

Options:
  --path <dir>          Project path (default: auto-detect or $PWD)
  --dockerfiles <list>  Comma-separated Dockerfiles (default: "Dockerfile")
  --scan-mode fs|repo   Source scan mode (default: "fs")
  --skip-image          Skip the image scan step
  --skip-lint           Skip the Dockerfile lint step
  --skip-secrets        Skip the Betterleaks secret scan step
  --sbom[=format]       Generate SBOM of the image (or of the source code
                        when the image scan is skipped)
  --sbom-format <fmt>   SBOM format (default: "cyclonedx")

Examples:
  full-scan nginx:latest
  full-scan myapp:1.0 --path /workspace
  full-scan myapp:1.0 --dockerfiles "Dockerfile,docker/Dockerfile.worker"
  full-scan myapp:1.0 --scan-mode repo --skip-lint
  full-scan myapp:1.0 --sbom
  full-scan myapp:1.0 -- --timeout 10m
  all myapp:1.0

Environment variables (override defaults):
  FULL_SCAN_PATH          Project path (default: auto-detect path)
  FULL_SCAN_DOCKERFILES   Comma-separated Dockerfiles (default: "Dockerfile")
  FULL_SCAN_MODE          "fs" or "repo" (default: "fs")
  FULL_SCAN_SKIP_IMAGE    "true" to skip image scan (default: "false")
  FULL_SCAN_SKIP_LINT     "true" to skip Dockerfile lint (default: "false")
  FULL_SCAN_SKIP_SECRETS  "true" to skip betterleaks secret scan (default: "false")

Notes:
  - Executes up to 4 steps: image-scan, source-scan (fs or repo), secret-scan, Dockerfile lint.
  - Auto-detects project path from CI environment variables (GitLab CI, GitHub
    Actions, Azure DevOps, Bitbucket Pipelines) when --path is not specified.
  - Multiple Dockerfiles are linted individually; reports are named by file.
  - Extra flags after "--" are passed only to Trivy commands (not Hadolint).
  - Consolidates all results into $REPORT_DIR/full-scan-report.json using the
    ark-report-tools schema.
  - When --sbom is active, an additional SBOM report is generated and can be
    sent to a separate endpoint via REPORT_SBOM_* variables. The SBOM describes
    the image ($REPORT_DIR/trivy-image.sbom.json); when the image scan is
    skipped it describes the source code instead
    ($REPORT_DIR/trivy-filesystem.sbom.json, or trivy-repo.sbom.json with
    --scan-mode repo).
  - Every step runs even if an earlier one fails; the exit code is decided at the
    end. ARK_EXIT_CODE=0 never fails the command, and TRIVY_EXIT_CODE,
    HADOLINT_EXIT_CODE and BETTERLEAKS_EXIT_CODE override it per tool.
EOF
}

## =============================================================================
## COMMANDS
## =============================================================================
## --- Comando de versão -------------------------------------------------------
## Exibe as versões do wrapper e das ferramentas subjacentes (Trivy, Hadolint).
do_version() {
  echo "ark-tools - security-scanner"
  echo "image: ${ARK_IMAGE_NAME:-${ARK_IMAGE_FAMILY:-unknown}}:${ARK_IMAGE_TAG:-${ARK_IMAGE_VERSION:-unknown}}"
  echo "schema: ark-report-tools v$ARK_REPORT_SCHEMA_VERSION"
  echo "---"
  trivy --version 2>/dev/null | head -1 || echo "trivy: not found"
  hadolint --version 2>/dev/null | head -1 || echo "hadolint: not found"
  betterleaks version 2>/dev/null | head -1 || echo "betterleaks: not found"
}

## --- image-scan --------------------------------------------------------------
## Executa o scan de imagem com Trivy, gera relatório, aplica gate de falha e artefatos pós-scan.
## Argumentos:
## $@ (flags e argumentos para o comando, incluindo opções de metadata e flags extras para Trivy após "--")
do_image_scan() {
  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  local image=""
  local sbom_enabled="false"
  local sbom_format="${SBOM_FORMAT:-cyclonedx}"

  ## Processa argumentos posicionais e opções
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      help|-h|--help)
        usage_image_scan
        return 0
      ;;
      --sbom)
        sbom_enabled="true"
        shift
      ;;
      --sbom=*)
        sbom_enabled="true"
        sbom_format="${1#--sbom=}"
        shift
      ;;
      --sbom-format)
        [[ -z "${2:-}" ]] && { log_err "Missing --sbom-format value"; return 2; }
        sbom_enabled="true"
        sbom_format="${2}"
        shift 2
      ;;
      --)
        shift
        break
      ;;
      *)
        ## Valida se a imagem já foi definida para evitar consumir argumentos extras como imagem
        if [[ -z "$image" ]]; then
          image="$1"
          shift
        else
          break
        fi
      ;;
    esac
  done

  ## Verifica se o argumento de imagem foi fornecido
  [[ -z "$image" ]] && { log_err "Image required for image-scan."; usage_image_scan; return 2; }

  _do_trivy_scan "image" \
    "image-scan" \
    "trivy-image.json" \
    "$image" \
    "$sbom_enabled" \
    "$sbom_format" \
    "$(auto_detect_path)" \
    "$@"
}

## --- filesystem-scan ---------------------------------------------------------
## Executa o scan de filesystem com Trivy, gera relatório, aplica gate de falha e artefatos pós-scan.
## Argumentos:
## $@ (flags e argumentos para o comando, incluindo opções de metadata e flags extras para Trivy após "--")
do_filesystem_scan() {
  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  local target=""
  local target_set="false"
  local sbom_enabled="false"
  local sbom_format="${SBOM_FORMAT:-cyclonedx}"

  ## Processa argumentos posicionais e opções
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      help|-h|--help)
        usage_filesystem_scan
        return 0
      ;;
      --sbom)
        sbom_enabled="true"
        shift
      ;;
      --sbom=*)
        sbom_enabled="true"
        sbom_format="${1#--sbom=}"
        shift
      ;;
      --sbom-format)
        [[ -z "${2:-}" ]] && { log_err "Missing --sbom-format value"; return 2; }
        sbom_enabled="true"
        sbom_format="${2}"
        shift 2
      ;;
      --)
        shift
        break
      ;;
      *)
        ## Valida se o target já foi definido para evitar consumir argumentos extras como target
        if [[ "$target_set" == "false" ]]; then
          target="$1"
          target_set="true"
          shift
        else
          break
        fi
      ;;
    esac
  done

  ## Resolve o target (auto-detect quando não informado) e verifica se existe
  resolve_scan_target "filesystem-scan" "$target" || return $?
  target="$RESOLVED_TARGET"

  _do_trivy_scan "filesystem" \
    "filesystem-scan" \
    "trivy-filesystem.json" \
    "$target" \
    "$sbom_enabled" \
    "$sbom_format" \
    "$target" \
    "$@"
}

## --- config-scan -------------------------------------------------------------
## Executa o scan de configuração com Trivy, gera relatório, aplica gate de falha e artefatos pós-scan.
## Argumentos:
## $@ (flags e argumentos para o comando, incluindo opções de metadata e flags extras para Trivy após "--")
do_config_scan() {
  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  local target=""
  local target_set="false"

  ## Processa argumentos posicionais e opções
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      help|-h|--help)
        usage_config_scan
        return 0
      ;;
      --)
        shift
        break
      ;;
      *)
        ## Valida se o target já foi definido para evitar consumir argumentos extras como target
        if [[ "$target_set" == "false" ]]; then
          target="$1"
          target_set="true"
          shift
        else
          break
        fi
      ;;
    esac
  done

  ## Resolve o target (auto-detect quando não informado) e verifica se existe
  resolve_scan_target "config-scan" "$target" || return $?
  target="$RESOLVED_TARGET"

  _do_trivy_scan "config" \
    "config-scan" \
    "trivy-config.json" \
    "$target" \
    "false" \
    "cyclonedx" \
    "$target" \
    "$@"
}

## --- repo-scan ---------------------------------------------------------------
## Executa o scan de repositório com Trivy, gera relatório, aplica gate de falha e artefatos pós-scan.
## Argumentos:
## $@ (flags e argumentos para o comando, incluindo opções de metadata e flags extras para Trivy após "--")
do_repo_scan() {
  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  local target=""
  local target_set="false"

  ## Processa argumentos posicionais e opções
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      help|-h|--help)
        usage_repo_scan
        return 0
      ;;
      --)
        shift
        break
      ;;
      *)
        ## Valida se o target já foi definido para evitar consumir argumentos extras como target
        if [[ "$target_set" == "false" ]]; then
          target="$1"
          target_set="true"
          shift
        else
          break
        fi
      ;;
    esac
  done

  ## Resolve o target (auto-detect quando não informado) e verifica se existe
  resolve_scan_target "repo-scan" "$target" true || return $?
  target="$RESOLVED_TARGET"

  _do_trivy_scan "repo" \
    "repo-scan" \
    "trivy-repo.json" \
    "$target" \
    "false" \
    "cyclonedx" \
    "$target" \
    "$@"
}

## --- secret-scan (Betterleaks) ----------------------------------------------
## Executa o scan de segredos com Betterleaks, gera relatório, aplica gate de falha e artefatos pós-scan.
## Argumentos:
## $@ (flags e argumentos para o comando, incluindo opções de metadata, flags extras para Betterleaks após "--" e opções específicas de Betterleaks como --no-git, --ignore-file e --baseline)
do_secret_scan() {
  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  local target=""
  local target_set="false"
  local no_git="false"

  ## Processa argumentos posicionais e opções
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      help|-h|--help)
        usage_secret_scan
        return 0
      ;;
      --no-git)
        no_git="true"
        shift
      ;;
      --ignore-file)
        [[ -z "${2:-}" ]] && { log_err "Missing --ignore-file value"; return 2; }
        BETTERLEAKS_IGNORE_FILE="${2}"
        shift 2
      ;;
      --ignore-file=*)
        BETTERLEAKS_IGNORE_FILE="${1#--ignore-file=}"
        shift
      ;;
      --baseline)
        [[ -z "${2:-}" ]] && { log_err "Missing --baseline value"; return 2; }
        BETTERLEAKS_BASELINE="${2}"
        shift 2
      ;;
      --baseline=*)
        BETTERLEAKS_BASELINE="${1#--baseline=}"
        shift
      ;;
      --)
        shift
        break
      ;;
      *)
        ## Verifica se o target já foi definido para evitar consumir argumentos extras como target
        if [[ "$target_set" == "false" ]]; then
          target="$1"
          target_set="true"
          shift
        else
          break
        fi
      ;;
    esac
  done

  ## Resolve o target (auto-detect quando não informado) e verifica se existe
  resolve_scan_target "secret-scan" "$target" || return $?
  target="$RESOLVED_TARGET"

  local output="${BETTERLEAKS_OUTPUT:-$REPORT_DIR/betterleaks.json}"
  secret_step "$target" "$output" "$no_git" "$@" || true

  local rc
  rc="$(command_exit_code)" || rc=$EXIT_ERROR

  local post_rc=0
  _post_scan_artifacts "secret-scan" "betterleaks" "$target" "$output" "false" "" "$target" "" "$rc" || post_rc=$?
  [[ $rc -eq 0 && $post_rc -ne 0 ]] && rc=$EXIT_ERROR

  [[ -s "$output" ]] && echo "$output"
  return $rc
}

## --- dockerfile-lint ---------------------------------------------------------
## Executa o lint de Dockerfile com Hadolint, gera relatório, aplica gate de falha e artefatos pós-scan.
## Argumentos:
## $@ (flags e argumentos para o comando, incluindo opções de metadata e flags extras para Hadolint após "--")
do_dockerfile_lint() {
  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  local file=""
  local file_set="false"

  ## Processa argumentos posicionais e opções
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      help|-h|--help)
        usage_dockerfile_lint
        return 0
      ;;
      --)
        shift
        break
      ;;
      *)

        if [[ "$file_set" == "false" ]]; then
          file="$1"
          file_set="true"
          shift
        else
          break
        fi
      ;;
    esac
  done

  ## Verifica se o arquivo foi fornecido, caso contrário tenta detectar o Dockerfile no diretório atual ou em /workspace
  if [[ -z "$file" ]]; then
    if [[ -f "Dockerfile" ]]; then
      file="Dockerfile"
    elif [[ -f "/workspace/Dockerfile" ]]; then
      file="/workspace/Dockerfile"
    else
      log_err "Dockerfile not found."
      usage_dockerfile_lint
      return 2
    fi
  fi

  ## Verifica se o arquivo existe
  [[ ! -f "$file" ]] && { log_err "Dockerfile not found: $file"; usage_dockerfile_lint; return 2; }

  ## O JSON é sempre gerado (é dele que o gate depende). HADOLINT_OUTPUT define o
  ## path do relatório no formato pedido, seja ele o próprio JSON ou o convertido.
  local format="${HADOLINT_FORMAT:-json}"
  local json_output="$REPORT_DIR/hadolint.json"
  local converted_output=""
  if [[ "$format" == "json" ]]; then
    json_output="${HADOLINT_OUTPUT:-$json_output}"
  else
    converted_output="${HADOLINT_OUTPUT:-$REPORT_DIR/hadolint.$format}"
  fi

  if run_hadolint "$file" "$json_output" "$converted_output" "$@"; then
    hadolint_gate_step "$json_output" || true
  else
    add_step "dockerfile_lints" "hadolint" "failed"
  fi

  local rc
  rc="$(command_exit_code)" || rc=$EXIT_ERROR

  local post_rc=0
  _post_scan_artifacts "dockerfile-lint" "hadolint" "$file" "$json_output" "false" "" "$(auto_detect_path)" "" "$rc" || post_rc=$?
  [[ $rc -eq 0 && $post_rc -ne 0 ]] && rc=$EXIT_ERROR

  [[ -s "$json_output" ]] && echo "$json_output"
  return $rc
}

## --- full-scan (Trivy image + Trivy source + Betterleaks + Hadolint) ---------
## Executa um fluxo de scan completo para container, incluindo:
## - Scan de imagem com Trivy (opcional)
## - Scan de código-fonte (filesystem ou repo) com Trivy
## - Lint de Dockerfile com Hadolint (opcional)
## - Consolidação de resultados em um relatório unificado no formato ark-report-tools
## Argumentos:
## $@ (flags e argumentos para o comando, incluindo opções de metadata, flags extras para Trivy após "--", e opções específicas
## de container como --path, --dockerfiles, etc.)
## Todas as etapas rodam, mesmo que uma anterior bloqueie ou falhe. Etapa pulada ou
## que falhou entra como null nos resultados: um relatório de execução anterior no
## mesmo diretório nunca é consolidado nem avaliado.
do_full_scan() {
  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  local image=""
  local scan_path=""
  local dockerfiles=""
  local scan_mode=""
  local skip_image=""
  local skip_lint=""
  local skip_secrets=""
  local sbom_enabled="false"
  local sbom_format="${SBOM_FORMAT:-cyclonedx}"
  local trivy_extras=()

  ## Processa argumentos posicionais e opções
  while [[ $# -gt 0 ]]; do
    case "${1}" in
      help|-h|--help)
        usage_full_scan
        return 0
      ;;
      --path)
        [[ -z "${2:-}" ]] && { log_err "Missing --path value"; return 2; }
        scan_path="${2}"
        shift 2
      ;;
      --path=*)
        scan_path="${1#--path=}"
        shift
      ;;
      --dockerfiles)
        [[ -z "${2:-}" ]] && { log_err "Missing --dockerfiles value"; return 2; }
        dockerfiles="${2}"
        shift 2
      ;;
      --dockerfiles=*)
        dockerfiles="${1#--dockerfiles=}"
        shift
      ;;
      --scan-mode)
        [[ -z "${2:-}" ]] && { log_err "Missing --scan-mode value"; return 2; }
        scan_mode="${2}"
        shift 2
      ;;
      --scan-mode=*)
        scan_mode="${1#--scan-mode=}"
        shift
      ;;
      --skip-image)
        skip_image="true"
        shift
      ;;
      --skip-lint)
        skip_lint="true"
        shift
      ;;
      --skip-secrets)
        skip_secrets="true"
        shift
      ;;
      --sbom)
        sbom_enabled="true"
        shift
      ;;
      --sbom=*)
        sbom_enabled="true"
        sbom_format="${1#--sbom=}"
        shift
      ;;
      --sbom-format)
        [[ -z "${2:-}" ]] && { log_err "Missing --sbom-format value"; return 2; }
        sbom_enabled="true"
        sbom_format="${2}"
        shift 2
      ;;
      --)
        shift
        trivy_extras=("$@")
        break
      ;;
      -*)
        log_err "Unknown option: $1"
        return 2
      ;;
      *)
        ## Valida se a imagem já foi definida para evitar consumir argumentos extras como imagem
        if [[ -z "$image" ]]; then
          image="$1"
          shift
        else
          log_err "Unknown option: $1"
          return 2
        fi
      ;;
    esac
  done

  ## Define valores padrão e validações
  scan_path="${scan_path:-${FULL_SCAN_PATH:-$(auto_detect_path)}}"
  dockerfiles="${dockerfiles:-${FULL_SCAN_DOCKERFILES:-Dockerfile}}"
  scan_mode="${scan_mode:-${FULL_SCAN_MODE:-fs}}"
  skip_image="${skip_image:-${FULL_SCAN_SKIP_IMAGE:-false}}"
  skip_lint="${skip_lint:-${FULL_SCAN_SKIP_LINT:-false}}"
  skip_secrets="${skip_secrets:-${FULL_SCAN_SKIP_SECRETS:-false}}"

  ## Verifica se a imagem foi fornecida, a menos que o usuário tenha optado por pular o scan de imagem
  if ! is_true "$skip_image" && [[ -z "$image" ]]; then
    log_err "<image> required (or --skip-image)."
    usage_full_scan
    return 2
  fi
  ## Verifica se o modo de scan é válido e se o caminho existe
  if [[ "$scan_mode" != "fs" && "$scan_mode" != "repo" ]]; then
    log_err "--scan-mode must be fs or repo (got: '$scan_mode')."
    usage_full_scan
    return 2
  fi

  ## Verifica se o caminho de scan existe
  [[ ! -d "$scan_path" ]] && { log_err "scan path not found: $scan_path"; usage_full_scan; return 2; }

  local format="${TRIVY_FORMAT:-json}"

  ## Um único TRIVY_OUTPUT não serve para dois relatórios (imagem e código-fonte).
  local converted_override=""
  if [[ -n "${TRIVY_OUTPUT:-}" ]]; then
    if [[ "$format" != "json" ]] && is_true "$skip_image"; then
      converted_override="$TRIVY_OUTPUT"
    else
      log_warn "TRIVY_OUTPUT is ignored by full-scan unless TRIVY_FORMAT is not json and --skip-image is used."
    fi
  fi

  ## Calcula o número total de etapas para exibição de progresso
  local step=0
  local total_steps=0
  is_true "$skip_image"   || total_steps=$((total_steps + 1))
  total_steps=$((total_steps + 1)) # source sempre
  is_true "$skip_secrets" || total_steps=$((total_steps + 1))
  is_true "$skip_lint"    || total_steps=$((total_steps + 1))

  log "=== Full scan started ==="
  [[ -n "$image" ]] && log "Image: $image"
  log "Path: $scan_path"
  log "Scan mode: $scan_mode"
  log "Dockerfiles: $dockerfiles"
  if [[ "$sbom_enabled" == "true" ]]; then
    ## Sem scan de imagem, o SBOM é gerado a partir do código-fonte
    if is_true "$skip_image"; then
      log "SBOM: $sbom_format (source: $scan_mode)"
    else
      log "SBOM: $sbom_format (image)"
    fi
  fi
  log ""

  ## Step: Image scan
  local image_report=""
  local sbom_output=""

  ## Verifica se o usuário optou por pular o scan de imagem
  if is_true "$skip_image"; then
    add_step "image_scan" "trivy" "skipped"
  else
    step=$((step + 1))
    log "-- [$step/$total_steps] Image scan (Trivy) --"

    image_report="$REPORT_DIR/trivy-image.json"
    trivy_step "image_scan" "image" "$image" "$image_report" "$REPORT_DIR/trivy-image.$format" "${trivy_extras[@]}" || true

    ## Gera SBOM da imagem se a opção estiver ativa
    if [[ "$sbom_enabled" == "true" ]]; then
      sbom_output="${SBOM_OUTPUT:-$REPORT_DIR/trivy-image.sbom.json}"
      generate_sbom image "$image" "$sbom_format" "$sbom_output" "${trivy_extras[@]}" || sbom_output=""
    fi
  fi

  ## Step: Source scan
  step=$((step + 1))
  log "-- [$step/$total_steps] Source scan ($scan_mode) (Trivy) --"

  local source_cmd="filesystem"
  [[ "$scan_mode" == "repo" ]] && source_cmd="repo"

  local source_report="$REPORT_DIR/trivy-$source_cmd.json"
  trivy_step "source_scan" "$source_cmd" "$scan_path" "$source_report" "${converted_override:-$REPORT_DIR/trivy-$source_cmd.$format}" "${trivy_extras[@]}" || true

  ## Sem scan de imagem não há imagem para inventariar: o SBOM solicitado é
  ## gerado a partir do código-fonte, no mesmo modo (fs|repo) do source scan.
  if [[ "$sbom_enabled" == "true" ]] && is_true "$skip_image"; then
    sbom_output="${SBOM_OUTPUT:-$REPORT_DIR/trivy-${source_cmd}.sbom.json}"
    generate_sbom "$source_cmd" "$scan_path" "$sbom_format" "$sbom_output" "${trivy_extras[@]}" || sbom_output=""
  fi

  ## Step: Secret scan (Betterleaks)
  local secret_report=""

  ## Verifica se o usuário optou por pular o scan de segredos.
  if is_true "$skip_secrets"; then
    add_step "secret_scan" "betterleaks" "skipped"
  else
    step=$((step + 1))
    log "-- [$step/$total_steps] Secret scan (Betterleaks) --"

    secret_report="${BETTERLEAKS_OUTPUT:-$REPORT_DIR/betterleaks.json}"
    secret_step "$scan_path" "$secret_report" "false" || true
  fi

  ## Step: Dockerfile lint
  local lint_reports_file="$ARK_TMP_DIR/lint-results.json"
  echo "[]" > "$lint_reports_file"

  ## Verifica se o usuário optou por pular o lint de Dockerfile.
  if is_true "$skip_lint"; then
    add_step "dockerfile_lints" "hadolint" "skipped"
  else
    step=$((step + 1))
    log "-- [$step/$total_steps] Dockerfile lint (Hadolint) --"
    _full_scan_lint "$scan_path" "$dockerfiles" "$lint_reports_file" || true
  fi

  ## Só aqui, com todas as ferramentas concluídas, o resultado é decidido. Vem antes
  ## da consolidação para o envelope registrar o código com que o comando vai sair.
  local exit_code
  exit_code="$(command_exit_code)" || exit_code=$EXIT_ERROR

  ## Consolidação
  local consolidated="$REPORT_DIR/full-scan-report.json"
  log ""
  log "-- Consolidating --"

  local metadata_json
  metadata_json="$(collect_metadata "$scan_path" | jq -c \
    --arg path "$scan_path" \
    --arg scan_mode "$scan_mode" \
    --arg dfiles "$dockerfiles" \
    '. + { scan_context: { scan_path: $path, scan_mode: $scan_mode, dockerfiles: $dfiles } }')"

  local header
  header="$(envelope_header "full-scan" \
    "${image:-$scan_path}" \
    "trivy+hadolint+betterleaks" \
    "$sbom_enabled" \
    "$(should_use_list_all_pkgs && echo true || echo false)" \
    "$metadata_json" \
    "$exit_code")"

  ## Consolida os resultados em um único envelope usando o schema ark-report-tools
  local send_failed="false"
  if jq -n \
    --argjson header "$header" \
    --slurpfile img "$(_report_file_or_null "$image_report")" \
    --slurpfile source "$(_report_file_or_null "$source_report")" \
    --slurpfile secrets "$(_report_file_or_null "$secret_report")" \
    --slurpfile lints "$lint_reports_file" \
    '$header + {
      report: null,
      results: {
        image_scan:       $img[0],
        source_scan:      $source[0],
        secret_scan:      $secrets[0],
        dockerfile_lints: $lints[0]
      }
    }' > "$consolidated"; then
    log "Consolidated report saved to: $consolidated"
    auto_send_report "$consolidated" || send_failed="true"
  else
    log_err "Could not write the consolidated report: $consolidated"
    rm -f "$consolidated"
    exit_code=$EXIT_ERROR
  fi

  ## Envia o SBOM (da imagem ou do código-fonte) se foi gerado com sucesso.
  if [[ -n "$sbom_output" && -s "$sbom_output" ]]; then
    auto_send_sbom_report "$sbom_output" || send_failed="true"
  fi

  log ""
  log "=== Full scan finished ==="
  log "Reports in: $REPORT_DIR/"
  ls -la "$REPORT_DIR/" >&2 || true

  ## Resumo por etapa: com quatro ferramentas no mesmo log, é o que mostra de onde
  ## veio o bloqueio.
  log ""
  printf '%s\n' "${STEPS[@]}" | jq -r '
    "  \(.name): \(.scan_status)"
    + (if .gate != null then ", gate \(.gate)" else "" end)
    + (if .findings != null then ", \(.findings) finding(s) in report" else "" end)
    + (if .exit_code == 0 and (.scan_status == "failed" or .gate == "failed") then " (does not stop the pipeline)" else "" end)
  ' >&2

  local failures not_run
  failures="$(printf '%s\n' "${STEPS[@]}" | jq -s -r 'map(select(.scan_status == "failed" or .gate == "failed") | .name) | join(", ")')"
  not_run="$(printf '%s\n' "${STEPS[@]}" | jq -s -r 'map(select(.scan_status == "failed") | "\(.name) (\(.tool))") | join(", ")')"

  ## Repetido no fim porque o destaque da etapa fica longe num log de quatro scans.
  if [[ -n "$not_run" ]]; then
    log ""
    log_failure_banner "Execution failed, scan incomplete: $not_run"
  fi

  if (( exit_code != 0 )); then
    log_err "Full scan failed (exit $exit_code). Steps with failures: ${failures:-none}."
  elif [[ "$send_failed" == "true" ]]; then
    exit_code=$EXIT_ERROR
    log_err "An upload failed (exit $exit_code, REPORT_FAIL_ON_ERROR=true). Steps with failures: ${failures:-none}."
  elif [[ -n "$failures" ]]; then
    log_warn "Full scan has failures that do not stop the pipeline (exit 0): $failures."
  else
    log_ok "Full scan passed."
  fi

  return $exit_code
}

## Etapa de lint do full-scan: lista de Dockerfiles, um relatório por arquivo e um
## gate só. Registra o resultado em STEPS e retorna 0, 1 (gate) ou 2 (erro).
## Argumentos:
## $1 scan_path (diretório do projeto)
## $2 dockerfiles (lista separada por vírgula, relativa ao scan_path)
## $3 results_file (saída: array JSON de { file, report })
_full_scan_lint() {
  local scan_path="$1"
  local dockerfiles="$2"
  local results_file="$3"
  local format="${HADOLINT_FORMAT:-json}"
  local lint_results=()
  local lint_errors=0
  local df

  ## Itera sobre a lista de Dockerfiles
  while IFS= read -r df; do
    df="${df#"${df%%[![:space:]]*}"}"
    df="${df%"${df##*[![:space:]]}"}"
    [[ -z "$df" ]] && continue
    local df_path="$scan_path/$df"

    ## Verifica se o Dockerfile existe antes de tentar lintar
    [[ ! -f "$df_path" ]] && { log_warn "Dockerfile not found: $df_path"; continue; }

    local safe_name
    safe_name=$(echo "$df" | tr '/' '-' | tr '.' '-')
    local lint_output="$REPORT_DIR/hadolint-${safe_name}.json"
    local converted_output=""
    [[ "$format" != "json" ]] && converted_output="$REPORT_DIR/hadolint-${safe_name}.$format"

    if ! run_hadolint "$df_path" "$lint_output" "$converted_output"; then
      lint_errors=$((lint_errors + 1))
      continue
    fi

    log "$df: $(jq 'length' "$lint_output") finding(s)."
    lint_results+=( "$(jq -n -c --arg file "$df" --slurpfile report "$lint_output" '{ file: $file, report: $report[0] }')" )
  done <<< "${dockerfiles//,/$'\n'}"

  if (( ${#lint_results[@]} > 0 )); then
    printf '%s\n' "${lint_results[@]}" | jq -s '.' > "$results_file"
  fi

  if (( lint_errors > 0 )); then
    log_err "Hadolint could not check $lint_errors Dockerfile(s)."
    add_step "dockerfile_lints" "hadolint" "failed"
    return "$EXIT_ERROR"
  fi

  if (( ${#lint_results[@]} == 0 )); then
    log_warn "No Dockerfile was checked: none of '$dockerfiles' exists in '$scan_path'."
    add_step "dockerfile_lints" "hadolint" "skipped"
    return 0
  fi

  ## O gate avalia a união dos relatórios, com HADOLINT_FAILURE_LEVEL.
  local merged="$ARK_TMP_DIR/lint-merged.json"
  jq '[ .[].report[] ]' "$results_file" > "$merged"
  hadolint_gate_step "$merged"
}

## --- Dispatch ----------------------------------------------------------------
## Processa o comando principal e despacha para a função correspondente.
## O comando é o primeiro argumento, e os argumentos restantes são passados para a função de comando.
## Se nenhum comando for fornecido, exibe a ajuda geral.

## Prepara o ambiente comum e executa um comando de scan.
## Argumentos:
## $1 fn (função do comando)
## $2...$n (argumentos do comando)
run_scan_command() {
  local fn="$1"
  shift

  ## A ajuda não precisa de diretório de relatórios.
  case "${1:-}" in
    help|-h|--help)
      "$fn" "$@"
      return
    ;;
  esac

  ## O jq monta os envelopes e avalia todos os gates.
  require_command jq || return $?
  trap cleanup_tmp_dir EXIT
  init_report_dir
  "$fn" "$@"
}

## Permite carregar o script como biblioteca (para testes) sem executar dispatch.
if [[ "${ARK_TOOLS_LIBRARY_MODE:-0}" == "1" ]]; then
  return 0 2>/dev/null || true
fi

cmd="${1:-help}"
shift || true

case "$cmd" in
  help|-h|--help)
    usage
  ;;
  version|-v|--version)
    do_version
  ;;
  image-scan|img-scan|is)
    run_scan_command do_image_scan "$@"
  ;;
  filesystem-scan|fs-scan|fs)
    run_scan_command do_filesystem_scan "$@"
  ;;
  config-scan|cfg-scan|cs)
    run_scan_command do_config_scan "$@"
  ;;
  repo-scan|rp-scan|rs)
    run_scan_command do_repo_scan "$@"
  ;;
  dockerfile-lint|hadolint|dl)
    run_scan_command do_dockerfile_lint "$@"
  ;;
  secret-scan|sec-scan|ss)
    run_scan_command do_secret_scan "$@"
  ;;
  full-scan|all)
    run_scan_command do_full_scan "$@"
  ;;
  send-report|send)
    send_report "${1:-}"
  ;;
  ## O GitLab CI (`image:` + `script:`) e jobs em container de outros CIs entregam
  ## um shell ao entrypoint da imagem, com os comandos do job no stdin.
  sh|bash|/bin/sh|/bin/bash|/usr/bin/sh|/usr/bin/bash)
    exec "$cmd" "$@"
  ;;
  *)
    log_err "Unknown command: $cmd"
    usage
    exit 2
  ;;
esac
