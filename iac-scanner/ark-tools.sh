#!/usr/bin/env bash
# ark-tools - IaC Scanner (Trivy + TFLint + Checkov + Conftest)
# Família: iac-scanner
# Schemas: ark-report-tools v1.4 (envelope) e ark-iac-report v1.0 (achados)
# Licença: MIT

set -euo pipefail

## Boa parte deste arquivo é igual ao ark-tools.sh do security-scanner. Cada imagem é
## montada só com a própria pasta, então o código comum é copiado; o teste
## script/tests/test_ark_tools_shared.py acusa quando uma das cópias muda sozinha.

## --- Constantes --------------------------------------------------------------
## Versões dos relatórios gerados (schemas/*.json).
ARK_REPORT_SCHEMA_VERSION="1.4"
ARK_IAC_SCHEMA_VERSION="1.0"

## Resultado de cada etapa e código de saída default dos comandos de scan:
## 0 = a ferramenta rodou e o gate não bloqueou
## 1 = o gate bloqueou (há findings)
## 2 = erro: ferramenta falhou, arquivo ou relatório ilegível, ou uso inválido
## Regra geral: "não consegui verificar" nunca pode aparecer como "está limpo".
## Quem decide se a falha derruba o pipeline é command_exit_code, no fim, com as
## variáveis *_EXIT_CODE.
EXIT_GATE=1
EXIT_ERROR=2

## Ferramentas, na ordem em que o full-scan roda, com a etapa (chave de `results` no
## envelope) e o relatório de cada uma.
ALL_TOOLS=(trivy tflint checkov conftest)
declare -A STEP_NAMES=(
  [trivy]=config_scan [tflint]=tflint_scan [checkov]=checkov_scan [conftest]=conftest_scan
)
declare -A RAW_REPORTS=(
  [trivy]=trivy-config.json [tflint]=tflint.json [checkov]=checkov.json [conftest]=conftest.json
)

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

## Remove a área temporária e a cópia do projeto (chamada na saída).
cleanup_tmp_dir() {
  local dir
  for dir in "$ARK_TMP_DIR" "$ARK_SRC_DIR"; do
    if [[ -n "$dir" && -d "$dir" ]]; then
      rm -rf "${dir:?}"
    fi
  done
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

## --- Preparo do código -------------------------------------------------------
## O TFLint e o Checkov ignoram arquivos .tofu sem avisar, e o Trivy lê o .tf que o
## OpenTofu descarta quando existe um .tofu de mesmo nome. Para as quatro ferramentas
## verem o que o OpenTofu veria, um projeto com .tofu é copiado para uma área
## temporária, onde cada .tofu vira .tf. As linhas não mudam: basta devolver o nome
## original nos relatórios. O projeto nunca é alterado.

## Alvo (absoluto), pasta onde as ferramentas rodam e a cópia, se houver.
TARGET_DIR=""
SCAN_ROOT=""
ARK_SRC_DIR=""

## nome usado no scan (relativo) -> nome original
declare -A TOFU_NAMES=()
## .tf que o OpenTofu ignora, por existir um .tofu de mesmo nome
TOFU_SHADOWED=()

## Erros (a verificação ficou incompleta) e avisos (algo ficou de fora, sem derrubar o
## scan), uma linha JSON { tool, file, message } cada.
SCAN_ERRORS=()
SCAN_WARNINGS=()

## Fica "true" quando algum arquivo não pôde ser lido ou copiado: nenhuma etapa pode
## passar, porque o que falta ler pode estar errado.
SOURCES_INCOMPLETE="false"

## Registra um erro no log e no relatório.
## Argumentos:
## $1 tool (ferramenta, ou ark-tools)
## $2 file (relativo ao alvo; vazio quando não se aplica)
## $3 message
add_error() {
  local file
  file="$(original_name "$2")"
  log_err "$1: ${file:+$file: }$3"
  SCAN_ERRORS+=( "$(message_json "$1" "$file" "$3")" )
}

## Registra um aviso no log e no relatório. Mesmos argumentos de add_error.
add_warning() {
  local file
  file="$(original_name "$2")"
  log_warn "$1: ${file:+$file: }$3"
  SCAN_WARNINGS+=( "$(message_json "$1" "$file" "$3")" )
}

## Registra um arquivo que a ferramenta não conseguiu interpretar. Em código
## OpenTofu/Terraform é erro: ficou sem verificar o que foi pedido. Em outro formato é
## aviso, porque muitas vezes nem é IaC (ex.: um modelo de política lido por templatefile).
## Retorna 1 quando é erro. Mesmos argumentos de add_error.
add_unparsed() {
  case "$2" in
    ""|*.tf|*.tfvars|*.tf.json|*.tfvars.json)
      add_error "$@"
      return 1
    ;;
    *) add_warning "$1" "$2" "$3, so it was not checked" ;;
  esac
}

message_json() {
  jq -n -c --arg tool "$1" --arg file "$2" --arg message "$3" \
    '{ tool: $tool, file: (if $file == "" then null else $file end), message: $message }'
}

## Nome original de um arquivo visto pelas ferramentas.
## Argumentos:
## $1 file (relativo ao alvo; pode ser vazio)
original_name() {
  local file="${1#./}"
  [[ -n "$file" ]] && file="${TOFU_NAMES[$file]:-$file}"
  echo "$file"
}

## Lista arquivos do diretório atual, separados por NUL e sem o "./" inicial. Pula o
## .git, a pasta de relatórios e os providers baixados pelo `tofu init` (binários).
## Argumentos:
## $@ (testes do find; ex.: -name '*.tf')
find_sources() {
  find . \( -path ./.git -o -path '*/.terraform/providers' -o -path "./${REPORT_DIR#"$TARGET_DIR"/}" \) -prune \
    -o \( "$@" \) -printf '%P\0' 2>/dev/null | sort -z
}

## Diz se find_sources acha alguma coisa.
## Argumentos:
## $@ (testes do find)
any_source() {
  [[ "$(find_sources "$@" | tr '\0' '\n' | wc -l)" -gt 0 ]]
}

## Procura módulos locais de fora do alvo (`source = "../modules/x"`): eles não estão na
## cópia, e o Checkov os pularia sem avisar. Sem .tofu não há cópia, e as ferramentas
## seguem o caminho no próprio projeto.
check_outside_modules() {
  local file module path
  while IFS= read -r -d '' file; do
    while IFS= read -r module; do
      path="$(realpath -ms "$ARK_SRC_DIR/$(dirname "$file")/$module")"
      [[ "$path" == "$ARK_SRC_DIR" || "$path" == "$ARK_SRC_DIR"/* ]] && continue
      SOURCES_INCOMPLETE="true"
      add_error "ark-tools" "$file" "the module $module is outside the target: scan a directory that also has it, such as the root of the project"
    done < <(
      if [[ "$file" == *.json ]]; then
        jq -r '.module? | .. | .source? // empty | strings' "$ARK_SRC_DIR/$file" 2>/dev/null | grep -E '^\.\.?/'
      else
        awk '/^[[:space:]]*(#|\/\/)/ { next }
          /^[[:space:]]*module[[:space:]]+"/ { inside = 1 }
          inside && match($0, /(^|[[:space:]{])source[[:space:]]*=[[:space:]]*"\.\.?\/[^"]*"/) {
            value = substr($0, RSTART, RLENGTH); sub(/^[^"]*"/, "", value); sub(/"$/, "", value); print value; inside = 0
          }
          /^}/ { inside = 0 }' "$ARK_SRC_DIR/$file"
      fi | sort -u
    )
  done < <(cd "$ARK_SRC_DIR" && find_sources -not -path '*/.terraform/*' -type f \( -name '*.tf' -o -name '*.tf.json' \))
}

## Diz se há código OpenTofu/Terraform no alvo (os .tofu já convertidos).
has_terraform() {
  (cd "$SCAN_ROOT" && any_source \( -type f -o -type l \) \( -name '*.tf' -o -name '*.tf.json' \))
}

## Procura o que não pode ser lido. Cada ferramenta reage de um jeito a um arquivo sem
## permissão, e uma pasta fechada passa despercebida em quase todas.
check_unreadable() {
  local path
  while IFS= read -r -d '' path; do
    SOURCES_INCOMPLETE="true"
    add_error "ark-tools" "$path" "cannot be read by uid $(id -u): check the permissions"
  done < <(cd "$TARGET_DIR" && find_sources \
    -type d ! \( -readable -executable \) -o \
    -type f ! -readable \( -name '*.tf' -o -name '*.tofu' -o -name '*.tfvars' -o -name '*.json' -o -name '*.yaml' -o -name '*.yml' \))
}

## Copia o projeto para ARK_SRC_DIR e troca .tofu por .tf na cópia.
convert_tofu_sources() {
  ARK_SRC_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ark-src.XXXXXX")" || return 1

  ## A pasta de relatórios e a própria cópia podem estar dentro do projeto.
  local excludes=( --exclude=./.git )
  local dir
  for dir in "$REPORT_DIR" "$ARK_SRC_DIR"; do
    [[ "$dir" == "$TARGET_DIR"/* ]] && excludes+=( "--exclude=./${dir#"$TARGET_DIR"/}" )
  done

  ## --ignore-failed-read: o que não pôde ser lido já foi registrado antes da cópia.
  tar -C "$TARGET_DIR" --no-wildcards --anchored "${excludes[@]}" --no-anchored --exclude=.terraform/providers \
    --ignore-failed-read -cf - . 2> "$ARK_TMP_DIR/copy.log" \
    | tar -C "$ARK_SRC_DIR" -xf - 2>> "$ARK_TMP_DIR/copy.log" || return 1

  ## Links relativos para fora do projeto deixam de funcionar na cópia: entra o
  ## conteúdo apontado no lugar do link.
  local path
  while IFS= read -r -d '' path; do
    [[ -e "$TARGET_DIR/$path" ]] || continue
    rm -f "${ARK_SRC_DIR:?}/${path:?}"
    cp -rL "$TARGET_DIR/$path" "$ARK_SRC_DIR/$path" 2>> "$ARK_TMP_DIR/copy.log" || return 1
  done < <(find "$ARK_SRC_DIR" -xtype l -printf '%P\0')

  local renamed
  while IFS= read -r -d '' path; do
    case "$path" in
      *.tofu.json) renamed="${path%.tofu.json}.tf.json" ;;
      *) renamed="${path%.tofu}.tf" ;;
    esac
    [[ -e "$ARK_SRC_DIR/$renamed" ]] && TOFU_SHADOWED+=( "$renamed" )
    mv -f "$ARK_SRC_DIR/$path" "$ARK_SRC_DIR/$renamed" || return 1
    TOFU_NAMES["$renamed"]="$path"
  done < <(cd "$ARK_SRC_DIR" && find_sources \( -type f -o -type l \) \( -name '*.tofu' -o -name '*.tofu.json' \))
}

## Prepara o alvo para as quatro ferramentas. Roda uma vez por comando, no shell pai
## (preenche variáveis globais).
## Argumentos:
## $1 target (diretório)
prepare_sources() {
  TARGET_DIR="$(cd "$1" 2>/dev/null && pwd -P)" || { log_err "Target cannot be opened: $1"; return "$EXIT_ERROR"; }
  SCAN_ROOT="$TARGET_DIR"

  ## As ferramentas rodam em outra pasta: os caminhos precisam ser absolutos.
  REPORT_DIR="$(cd "$REPORT_DIR" && pwd -P)"
  ARK_TMP_DIR="$(cd "$ARK_TMP_DIR" && pwd -P)"

  check_unreadable

  if (cd "$TARGET_DIR" && any_source \( -type f -o -type l \) \( -name '*.tofu' -o -name '*.tofu.json' \)); then
    if ! convert_tofu_sources; then
      SOURCES_INCOMPLETE="true"
      add_error "ark-tools" "" "could not make the temporary copy used to read .tofu files"
      log_tool_output "$ARK_TMP_DIR/copy.log" 5
    else
      check_outside_modules
    fi
    [[ -n "$ARK_SRC_DIR" ]] && SCAN_ROOT="$ARK_SRC_DIR"
    log "OpenTofu: ${#TOFU_NAMES[@]} .tofu file(s) read as .tf in a temporary copy; the project is not changed."
    if (( ${#TOFU_SHADOWED[@]} > 0 )); then
      log "OpenTofu: left out, as OpenTofu does, because a .tofu file has the same name: ${TOFU_SHADOWED[*]}"
    fi
  fi

  ## Mapa dos nomes em JSON (para os relatórios) e em sed (para as mensagens).
  local name
  local pairs=()
  : > "$ARK_TMP_DIR/names.sed"
  for name in "${!TOFU_NAMES[@]}"; do
    pairs+=( "$name" "${TOFU_NAMES[$name]}" )
    printf 's#(^|[^[:alnum:]_./-])(\./|/)?%s($|[^[:alnum:]_.-])#\\1\\2%s\\3#g\n' \
      "$(sed_pattern "$name")" "$(printf '%s' "${TOFU_NAMES[$name]}" | sed 's/[\\&#]/\\&/g')" >> "$ARK_TMP_DIR/names.sed"
  done
  jq -n '$ARGS.positional as $p | [range(0; $p | length; 2) | { key: $p[.], value: $p[. + 1] }] | from_entries' \
    --args "${pairs[@]}" > "$ARK_TMP_DIR/names.json"
}

## Escapa um texto para uso como padrão em `sed -E` com o delimitador #.
## Argumentos:
## $1 text
sed_pattern() {
  printf '%s' "$1" | sed 's/[][\\.*^$+?(){}|#]/\\&/g'
}

## Filtro (stdin -> stdout): devolve os nomes originais às mensagens das ferramentas e
## tira as cores.
restore_names() {
  sed -E -e 's/\x1b\[[0-9;]*m//g' -e "s#$(sed_pattern "$SCAN_ROOT")/##g" -f "$ARK_TMP_DIR/names.sed"
}

## Devolve os nomes originais a um relatório JSON, no próprio arquivo.
## Argumentos:
## $1 report
restore_report_names() {
  [[ "$SCAN_ROOT" == "$TARGET_DIR" ]] && return 0
  local restored="$ARK_TMP_DIR/restored.json"

  jq --arg scanned "$SCAN_ROOT" --arg target "$TARGET_DIR" --slurpfile names "$ARK_TMP_DIR/names.json" '
    def restore:
      (split($scanned) | join($target)) as $s
      | (if ($s | startswith($target + "/")) then $target + "/"
         elif ($s | startswith("./")) then "./"
         elif ($s | startswith("/")) then "/"
         else "" end) as $prefix
      | $s[($prefix | length):] as $name
      | if $names[0] | has($name) then $prefix + $names[0][$name] else $s end;
    walk(if type == "string" and . != "" then restore else . end)
  ' "$1" > "$restored" 2>/dev/null && mv -f "$restored" "$1"
}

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

## Descobre a versão de uma ferramenta (vazio se não conseguir). O build grava as
## versões em um arquivo: perguntar ao Checkov a cada scan custaria segundos.
## Argumentos:
## $1 tool (trivy|tflint|checkov|conftest)
_tool_version() {
  sed -n "s/^${1:-}: //p" "${ARK_TOOLS_VERSIONS_FILE:-/etc/ark-tools-versions}" 2>/dev/null || true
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

## --- Execução das ferramentas ------------------------------------------------
## Contrato das funções run_*:
## - $1 é o relatório JSON a gravar; o resto são flags extras da ferramenta.
## - Rodam em SCAN_ROOT, para os caminhos saírem relativos ao projeto.
## - A ferramenta é chamada de modo a não falhar por achar problemas. Assim, qualquer
##   código diferente de zero é erro de execução.
## - Retornam 0 só se tudo foi verificado. Um relatório parcial pode ficar em $1.

## Resolve um caminho recebido por variável ou flag: absoluto, relativo ao diretório
## atual ou relativo ao projeto.
## Argumentos:
## $1 path
resolve_path() {
  if [[ "$1" == /* ]]; then
    echo "$1"
  elif [[ -e "$1" ]]; then
    echo "$PWD/$1"
  else
    echo "$TARGET_DIR/$1"
  fi
}

## Última linha útil da saída de uma ferramenta, para o registro do erro.
## Argumentos:
## $1 file
last_message() {
  restore_names < "$1" | grep -v '^[[:space:]]*$' | tail -n 1 | cut -c1-500 || true
}

## --- Trivy -------------------------------------------------------------------
run_trivy() {
  local output="$1"
  shift

  require_command trivy || return 127

  local tool_log="$ARK_TMP_DIR/trivy.log"
  local args=( --exit-code 0 --timeout "${TRIVY_TIMEOUT:-10m}" --severity "${TRIVY_SEVERITY:-UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL}" )

  ## Sem TRIVY_IGNOREFILE, o próprio Trivy usa o .trivyignore do projeto, se houver.
  [[ -n "${TRIVY_IGNOREFILE:-}" ]] && args+=( --ignorefile "$(resolve_path "$TRIVY_IGNOREFILE")" )

  local rc=0
  ( cd "$SCAN_ROOT" && trivy config "${args[@]}" --format json --output "$output" "$@" . ) 2> "$tool_log" || rc=$?

  ## Os erros tratados abaixo saem do log aqui, para não aparecerem duas vezes. A barra de
  ## progresso do download dos checks não tem como ser desligada, e fica na mesma linha da
  ## mensagem seguinte.
  local progress='^[0-9.]+ [KMG]?i?B / .* p/s [0-9a-z.]*s(20[0-9]{2}-)'
  local parse_errors='ERROR.*(Error parsing|Failed to parse)'
  local module_errors='ERROR.*Failed to load module'
  grep -vE "$parse_errors|$module_errors" "$tool_log" | sed -E "s#$progress#\\1#" | restore_names >&2 || true

  if [[ $rc -ne 0 ]]; then
    add_error "trivy" "" "failed (exit $rc): $(last_message "$tool_log")"
    rm -f "$output"
    return "$EXIT_ERROR"
  fi

  ## Um arquivo que não pôde ser interpretado só aparece no log: o Trivy segue sem ele e
  ## sai com 0. O log repete a mensagem, daí o `sort -u`.
  local line file
  while IFS= read -r line; do
    file=""
    [[ "$line" =~ file_path=\"([^\"]*)\" ]] && file="${BASH_REMATCH[1]}"
    [[ "$line" =~ err=\"(.*)\"$ ]] && line="${BASH_REMATCH[1]}"
    add_unparsed "trivy" "$file" "$(restore_names <<< "$line")" || rc=$EXIT_ERROR
  done < <(grep -E "$parse_errors" "$tool_log" | cut -f3- | sort -u)

  ## Módulo remoto que não pôde ser baixado: o Trivy também segue sem ele.
  while IFS= read -r line; do
    add_warning "trivy" "${line%:*}" "the module at line ${line##*:} could not be downloaded, so its code was not checked: run \`tofu init -backend=false\` before the scan"
  done < <(grep -E "$module_errors" "$tool_log" | sed -n 's/.*loc="\([^"]*\)".*/\1/p' | sort -u)

  return $rc
}

## --- TFLint ------------------------------------------------------------------
## Config, em ordem: TFLINT_CONFIG, .tflint.hcl na raiz do projeto, a da imagem. O
## TFLint também leria TFLINT_CONFIG_FILE; --config sempre vence.
run_tflint() {
  local output="$1"
  shift

  require_command tflint || return 127

  local config="${ARK_TFLINT_DEFAULT_CONFIG:-/usr/local/share/ark-tools/tflint.hcl}"
  if [[ -n "${TFLINT_CONFIG:-}" ]]; then
    config="$(resolve_path "$TFLINT_CONFIG")"
    [[ -f "$config" ]] || { add_error "tflint" "" "TFLINT_CONFIG not found: $TFLINT_CONFIG"; return "$EXIT_ERROR"; }
  elif [[ -f "$SCAN_ROOT/.tflint.hcl" ]]; then
    config="$SCAN_ROOT/.tflint.hcl"
    log "TFLint: using the .tflint.hcl of the project."
  fi

  local tool_log="$ARK_TMP_DIR/tflint.log"
  local plugin_dir="${TFLINT_PLUGIN_DIR:-/opt/tflint/plugins}"
  local rc=0

  ## Baixa os plugins que a config pede e a imagem não tem. Só a pedido: usa a rede e
  ## executa o que foi baixado.
  if is_true "${TFLINT_INIT:-false}"; then
    local init_dir="$ARK_TMP_DIR/tflint-plugins"
    mkdir -p "$init_dir"
    cp -rs "$plugin_dir/." "$init_dir/"
    plugin_dir="$init_dir"
    ( cd "$SCAN_ROOT" && TFLINT_PLUGIN_DIR="$plugin_dir" tflint --init --config "$config" ) > "$tool_log" 2>&1 || rc=$?
    if [[ $rc -ne 0 ]]; then
      add_error "tflint" "" "tflint --init failed (exit $rc): $(last_message "$tool_log")"
      return "$EXIT_ERROR"
    fi
  fi

  ( cd "$SCAN_ROOT" && TFLINT_PLUGIN_DIR="$plugin_dir" tflint --force --recursive --config "$config" --format json "$@" ) \
    > "$output" 2> "$tool_log" || rc=$?

  if ! jq -e 'type == "object" and has("issues")' "$output" >/dev/null 2>&1; then
    add_error "tflint" "" "failed (exit $rc): $(last_message "$tool_log")"
    rm -f "$output"
    return "$EXIT_ERROR"
  fi

  ## O TFLint desiste da pasta inteira quando um arquivo dela não pode ser lido.
  local message
  while IFS= read -r message; do
    [[ "$message" == *"--init"* ]] && message+=" The image only has its own terraform, aws, azurerm and google rulesets: drop version and source from the plugin block, or set TFLINT_INIT=true to download."
    add_error "tflint" "" "$message"
    rc=$EXIT_ERROR
  done < <(jq -r '.errors[]?.message | split("\n\n")
    | "\(.[1] // "" | rtrimstr("\n") | rtrimstr(":") | gsub("\n"; " ")) (\(.[0] | split(";")[0]))" | ltrimstr(" ")' "$output" | restore_names)

  [[ $rc -eq 0 ]] || return "$EXIT_ERROR"
}

## --- Checkov -----------------------------------------------------------------
## Frameworks de IaC. Ficam de fora os que não são IaC (segredos, dependências, código e
## arquivos de CI), que o Checkov ligaria por padrão.
CHECKOV_DEFAULT_FRAMEWORKS="terraform,terraform_json,terraform_plan,cloudformation,kubernetes,ansible,arm,bicep,serverless"

run_checkov() {
  local output="$1"
  shift

  require_command checkov || return 127

  local tool_log="$ARK_TMP_DIR/checkov.log"
  local args=( --soft-fail --compact --framework "${CKV_FRAMEWORK:-$CHECKOV_DEFAULT_FRAMEWORKS}" )

  ## Sem --skip-download o Checkov consulta a API da Prisma Cloud a cada scan, só para
  ## buscar os links da documentação. O envio de resultados fica sempre desligado.
  args+=( --skip-results-upload )
  is_false "${CHECKOV_SKIP_DOWNLOAD:-true}" || args+=( --skip-download )

  ## A saída passa pela pasta temporária, que é oculta e por isso o Checkov não lê: com os
  ## relatórios dentro do projeto, ele tentaria interpretar o que ele mesmo está gravando.
  ## Com DOWNLOAD_EXTERNAL_MODULES=true ele baixaria os módulos no próprio projeto.
  local raw="$ARK_TMP_DIR/checkov-raw.json"
  local rc=0
  (
    cd "$SCAN_ROOT" || exit "$EXIT_ERROR"
    ## Para o Checkov, vazia não é o mesmo que ausente: com CKV_CHECK="" ele não roda
    ## check nenhum e passa.
    for name in "${!CKV_@}" "${!BC_@}" "${!DOWNLOAD_EXTERNAL_@}"; do
      [[ -n "${!name}" ]] || unset "$name"
    done
    export EXTERNAL_MODULES_DIR="${EXTERNAL_MODULES_DIR:-$ARK_TMP_DIR/modules}"
    checkov -d . "${args[@]}" --output json "$@"
  ) > "$raw" 2> "$tool_log" || rc=$?

  if [[ $rc -ne 0 ]] || ! jq -e -s 'length == 1 and (.[0] | type == "array" or type == "object")' "$raw" >/dev/null 2>&1; then
    add_error "checkov" "" "failed (exit $rc): $(last_message "$tool_log")"
    return "$EXIT_ERROR"
  fi

  ## O relatório traz também tudo o que passou; só o que falhou interessa, e `summary`
  ## guarda as contagens.
  jq 'def trim: if (.results | type) == "object" then del(.results.passed_checks) else . end;
    if type == "array" then map(trim) else trim end' "$raw" > "$output"

  ## Arquivo que não pôde ser interpretado: o Checkov segue sem ele e sai com 0.
  local file
  while IFS= read -r file; do
    add_unparsed "checkov" "${file#"$SCAN_ROOT"/}" "could not be parsed" || rc=$EXIT_ERROR
  done < <(jq -r '(if type == "array" then .[] else . end) | .results.parsing_errors[]?' "$output" | sort -u)

  ## Rede de segurança: a contagem acusa um erro que não veio na lista.
  if [[ $rc -eq 0 ]] && ! jq -e '[(if type == "array" then .[] else . end) | ((.summary // .).parsing_errors // 0) - (.results.parsing_errors // [] | length)] | all(. <= 0)' "$output" >/dev/null; then
    add_error "checkov" "" "some files could not be parsed"
    rc=$EXIT_ERROR
  fi

  ## Um id errado em CKV_CHECK dá o mesmo resultado que um projeto sem o recurso do check.
  if [[ $rc -eq 0 && -n "${CKV_CHECK:-}" ]] \
    && jq -e '[(if type == "array" then .[] else . end) | (.summary // .) | .passed + .failed + .skipped] | add == 0' "$output" >/dev/null; then
    add_warning "checkov" "" "no check was evaluated: confirm the ids in CKV_CHECK ($CKV_CHECK)"
  fi

  local module
  while IFS= read -r module; do
    add_warning "checkov" "" "the code of the module $module was not checked: set DOWNLOAD_EXTERNAL_MODULES=true to download it"
  done < <(sed -n 's/.*Failed to download module \([^ ]*\).*/\1/p' "$tool_log" | sort -u)

  return $rc
}

## --- Conftest ----------------------------------------------------------------
## Só roda quando recebe políticas (--policy ou CONFTEST_POLICY): ele não traz nenhuma
## regra própria.

## Políticas recebidas (lista separada por vírgula) e arquivos que elas avaliam.
POLICY_PATHS=""
POLICY_INPUTS=()

## Avisa quando o projeto tem políticas na pasta padrão do Conftest, mas ninguém pediu
## para usá-las.
hint_unused_policies() {
  if [[ -d "$TARGET_DIR/policy" && -n "$(find "$TARGET_DIR/policy" -name '*.rego' -print -quit 2>/dev/null)" ]]; then
    log_warn "policy/ has .rego files but was not used: Conftest needs --policy policy or CONFTEST_POLICY=policy."
  fi
}

## Preenche POLICY_INPUTS. O default é o código Terraform/OpenTofu: dado o projeto
## inteiro, o Conftest tentaria ler todo YAML e JSON e pararia no primeiro template que
## não é YAML válido.
collect_policy_inputs() {
  local pattern
  local patterns=() tests=()
  IFS=',' read -r -a patterns <<< "${CONFTEST_FILES:-*.tf,*.tf.json}"
  for pattern in "${patterns[@]}"; do
    pattern="${pattern//[[:space:]]/}"
    [[ -z "$pattern" ]] && continue
    pattern="${pattern/%.tofu/.tf}"
    pattern="${pattern/%.tofu.json/.tf.json}"
    (( ${#tests[@]} > 0 )) && tests+=( -o )
    if [[ "$pattern" == */* ]]; then
      tests+=( -path "./${pattern#./}" )
    else
      tests+=( -name "$pattern" )
    fi
  done

  POLICY_INPUTS=()
  (( ${#tests[@]} == 0 )) && return 0
  mapfile -d '' -t POLICY_INPUTS < <(cd "$SCAN_ROOT" && find_sources -not -path '*/.terraform/*' \( -type f -o -type l \) \( "${tests[@]}" \))
}

run_conftest() {
  local output="$1"
  shift

  require_command conftest || return 127

  ## Políticas e dados extras: listas separadas por vírgula.
  local args=( --no-fail )
  local flag list path
  for flag in policy data; do
    list="$POLICY_PATHS"
    [[ "$flag" == "data" ]] && list="${CONFTEST_DATA:-}"
    while IFS= read -r path; do
      [[ -z "$path" ]] && continue
      path="$(resolve_path "$path")"
      [[ -e "$path" ]] || { add_error "conftest" "" "$flag not found: $path"; return "$EXIT_ERROR"; }
      args+=( "--$flag" "$path" )
    done <<< "${list//,/$'\n'}"
  done

  ## O default do Conftest é avaliar só `package main` e sair com 0 quando a política usa
  ## outro nome, sem ter verificado nada.
  if [[ -n "${CONFTEST_NAMESPACE:-}" ]]; then
    args+=( --namespace "$CONFTEST_NAMESPACE" )
  else
    args+=( --all-namespaces )
  fi
  is_true "${CONFTEST_COMBINE:-false}" && args+=( --combine )

  ## O Conftest lê qualquer flag de variáveis CONFTEST_*; aqui valem só as do ark-tools.
  local tool_log="$ARK_TMP_DIR/conftest.log"
  local rc=0
  (
    cd "$SCAN_ROOT" || exit "$EXIT_ERROR"
    for name in "${!CONFTEST_@}"; do unset "$name"; done
    conftest test "${args[@]}" --output json "$@" -- "${POLICY_INPUTS[@]}"
  ) > "$output" 2> "$tool_log" || rc=$?

  if [[ $rc -ne 0 ]] || ! jq -e 'type == "array"' "$output" >/dev/null 2>&1; then
    local message file=""
    message="$(restore_names < "$tool_log" | tr '\n' ' ' | sed 's/^Error: //; s/ *$//' | cut -c1-500)"
    [[ "$message" =~ ^(.*),\ path:\ (.*)$ ]] && { message="${BASH_REMATCH[1]}"; file="${BASH_REMATCH[2]}"; }
    add_error "conftest" "$file" "failed (exit $rc): $message"
    rm -f "$output"
    return "$EXIT_ERROR"
  fi

  if ! jq -e '[.[] | (.successes // 0) + ([.failures, .warnings, .exceptions, .skipped] | map(length) | add)] | add > 0' "$output" >/dev/null; then
    add_error "conftest" "" "no rule was evaluated: the policies need deny, violation or warn rules${CONFTEST_NAMESPACE:+ in the namespace $CONFTEST_NAMESPACE}"
    return "$EXIT_ERROR"
  fi
}

## --- Achados e gates ---------------------------------------------------------
## Cada ferramenta tem um formato. Aqui todos viram a mesma lista (ark-iac-report), e é
## dela que saem o log e o gate: `blocking` marca o que bloqueia.

## Só um "não" explícito desliga: um erro de digitação não pode desativar um gate.
## Argumentos:
## $1 value
is_false() {
  case "${1,,}" in
    0|false|no|off) return 0 ;;
    *) return 1 ;;
  esac
}

## Níveis que bloqueiam, em um array JSON ([] = gate desligado). Com um valor
## desconhecido, retorna 1 e a mensagem de erro no lugar do array.
## Argumentos:
## $1 tool
gate_levels() {
  local value
  case "$1" in
    trivy)
      value="$(printf '%s' "${TRIVY_SEVERITY_FAIL:-HIGH,CRITICAL}" | tr -d '[:space:]')"
      value="${value^^}"
      if [[ ! "$value" =~ ^(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL)(,(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL))*$ ]]; then
        echo "invalid TRIVY_SEVERITY_FAIL '$value' (use UNKNOWN, LOW, MEDIUM, HIGH, CRITICAL)"
        return 1
      fi
      echo "[\"${value//,/\",\"}\"]"
    ;;
    tflint)
      value="${TFLINT_FAILURE_LEVEL:-error}"
      case "${value,,}" in
        error) echo '["error"]' ;;
        warning) echo '["error","warning"]' ;;
        notice) echo '["error","warning","notice"]' ;;
        none) echo '[]' ;;
        *) echo "invalid TFLINT_FAILURE_LEVEL '$value' (use error, warning, notice or none)"; return 1 ;;
      esac
    ;;
    ## Sem conta na Prisma Cloud o Checkov não informa severidade: ou tudo bloqueia, ou
    ## nada.
    checkov)
      if is_false "${CHECKOV_FAIL_ON_FINDINGS:-true}"; then echo '[]'; else echo '["FAILED"]'; fi
    ;;
    conftest)
      if is_true "${CONFTEST_FAIL_ON_WARN:-false}"; then echo '["failure","warning"]'; else echo '["failure"]'; fi
    ;;
  esac
}

## Converte o relatório de uma ferramenta na lista de achados (stdout).
## Argumentos:
## $1 tool | $2 report | $3 levels (saída de gate_levels)
normalize_findings() {
  local filter
  case "$1" in
    trivy)
      filter='.Results[]? | .Target as $file | .Misconfigurations[]? | select((.Status // "FAIL") == "FAIL") | {
        level: (.Severity // "UNKNOWN"), rule_id: .ID, severity: .Severity, title: .Title, message: .Message,
        resolution: .Resolution, file: $file, start_line: .CauseMetadata.StartLine, end_line: .CauseMetadata.EndLine,
        resource: .CauseMetadata.Resource, url: .PrimaryURL }'
    ;;
    tflint)
      filter='.issues[] | {
        level: .rule.severity, rule_id: .rule.name, severity: .rule.severity, title: null, message: .message,
        resolution: null, file: .range.filename, start_line: .range.start.line, end_line: .range.end.line,
        resource: null, url: .rule.link }'
    ;;
    ## Um módulo baixado fica na pasta temporária: o caminho começa no próprio módulo.
    checkov)
      filter='(if type == "array" then .[] else . end) | .results.failed_checks[]? | {
        level: "FAILED", rule_id: .check_id, severity: .severity, title: .check_name, message: .check_name,
        resolution: null, file: (.file_path | sub("^.*/\\.ark-tmp\\.[^/]+/modules/"; "") | ltrimstr("/")), start_line: .file_line_range[0], end_line: .file_line_range[1],
        resource: .resource, url: .guideline }'
    ;;
    conftest)
      filter='.[] | (if .filename == "Combined" then null else .filename end) as $file
        | ((.failures[]? | { level: "failure", finding: . }), (.warnings[]? | { level: "warning", finding: . })) | {
        level, rule_id: ((.finding.metadata.query // "policy") | ltrimstr("data.")), severity: .level, title: null,
        message: .finding.msg, resolution: null, file: $file, start_line: null, end_line: null, resource: null, url: null }'
    ;;
  esac

  jq --arg tool "$1" --argjson levels "$3" '
    def text: if . == "" then null else . end;
    def line: if (. // 0) > 0 then . else null end;
    if type == "object" or type == "array" then . else error("not a report") end
    | [ '"$filter"' ]
    | map(.level as $level | {
        tool: $tool,
        rule_id,
        severity: (.severity | text),
        blocking: ($levels | index($level) != null),
        title: (.title | text),
        message: (.message | text),
        resolution: (.resolution | text),
        file: (.file | text),
        start_line: (.start_line | line),
        end_line: (.end_line | line),
        resource: (.resource | text),
        url: (.url | text)
      })
    | sort_by((.blocking | not), .file, .start_line, .rule_id)
  ' "$2" 2>/dev/null
}

## Mostra os achados no log: os que bloqueiam vêm primeiro, marcados com x.
## Argumentos:
## $1 findings (arquivo com a saída de normalize_findings)
log_findings() {
  local max="${IAC_LOG_MAX_FINDINGS:-20}"
  [[ "$max" =~ ^[0-9]+$ ]] || max=20

  ## Os textos vêm do projeto escaneado: caracteres de controle são trocados.
  jq -r --argjson max "$max" '
    .[:$max][]
    | "  \(if .blocking then "x" else "-" end) \(.rule_id)\(if .severity then " [\(.severity)]" else "" end) "
      + "\(.file // "?")\(if .start_line then ":\(.start_line)" else "" end)"
      + "\(if .resource then " \(.resource)" else "" end) - \(.message // .title // "")"
    | gsub("[[:cntrl:]]"; " ") | .[:300]
  ' "$1" >&2 || true

  local total
  total="$(jq 'length' "$1")"
  if (( total > max )); then
    log "  ... and $((total - max)) more finding(s) in the report."
  fi
}

## Motivo para não rodar uma ferramenta (vazio = rodar).
## Argumentos:
## $1 tool
skip_reason() {
  case "$1" in
    tflint)
      has_terraform || echo "no .tf or .tofu file in the target"
    ;;
    conftest)
      if [[ -z "$POLICY_PATHS" ]]; then
        echo "no policies given (--policy or CONFTEST_POLICY)"
      elif (( ${#POLICY_INPUTS[@]} == 0 )); then
        echo "no file matches ${CONFTEST_FILES:-*.tf, *.tofu}"
      fi
    ;;
  esac
}

## Etapa completa de uma ferramenta: scan, achados e gate. Registra o resultado em STEPS
## e deixa os achados em $ARK_TMP_DIR/findings-<ferramenta>.json.
## Argumentos:
## $1 tool
## $2...$n extra_flags (flags adicionais da ferramenta)
scan_step() {
  local tool="$1"
  shift
  local step="${STEP_NAMES[$tool]}"
  local report="${REPORT_DIR:?}/${RAW_REPORTS[$tool]:?}"
  local findings="${ARK_TMP_DIR:?}/findings-$tool.json"

  ## Um relatório de execução anterior no mesmo path não pode passar por atual.
  rm -f "$report" "$findings"

  [[ "$tool" == "conftest" && -n "$POLICY_PATHS" ]] && collect_policy_inputs

  local reason
  reason="$(skip_reason "$tool")"
  if [[ -n "$reason" ]]; then
    log_warn "$tool skipped: $reason."
    [[ "$tool" == "conftest" && -z "$POLICY_PATHS" ]] && hint_unused_policies
    add_step "$step" "$tool" "skipped"
    return 0
  fi

  local levels
  if ! levels="$(gate_levels "$tool")"; then
    add_error "$tool" "" "$levels"
    add_step "$step" "$tool" "failed"
    return "$EXIT_ERROR"
  fi

  local rc=0
  "run_$tool" "$report" "$@" || rc=$?
  [[ "$SOURCES_INCOMPLETE" == "true" ]] && rc=$EXIT_ERROR

  ## Um relatório parcial ainda vale: a etapa falha, mas o que foi achado aparece.
  local total=""
  if [[ -s "$report" ]]; then
    if restore_report_names "$report" && normalize_findings "$tool" "$report" "$levels" > "$findings"; then
      total="$(jq 'length' "$findings")"
    else
      add_error "$tool" "" "the report is not readable: $report"
      rm -f "$findings"
      rc=$EXIT_ERROR
    fi
  elif [[ $rc -eq 0 ]]; then
    add_error "$tool" "" "the report is empty: $report"
    rc=$EXIT_ERROR
  fi

  local blocking=0
  if [[ -n "$total" ]] && (( total > 0 )); then
    blocking="$(jq 'map(select(.blocking)) | length' "$findings")"
    log_warn "$tool: $total finding(s), $blocking blocking (marked with x)"
    log_findings "$findings"
  fi

  if [[ $rc -ne 0 ]]; then
    add_step "$step" "$tool" "failed" "" "$total"
    return "$EXIT_ERROR"
  fi

  if [[ "$levels" == "[]" ]]; then
    log "$tool: the gate is off, findings do not block."
    add_step "$step" "$tool" "success" "disabled" "$total"
  elif (( blocking > 0 )); then
    log_err "$tool: gate failed, $blocking blocking finding(s)."
    add_step "$step" "$tool" "success" "failed" "$total"
    return "$EXIT_GATE"
  else
    log_ok "$tool: gate passed."
    add_step "$step" "$tool" "success" "passed" "$total"
  fi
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

## Grava também o relatório do Trivy em TRIVY_FORMAT (ex.: sarif), quando não for json.
convert_trivy_report() {
  local json="$REPORT_DIR/${RAW_REPORTS[trivy]}"
  local format="${TRIVY_FORMAT:-json}"
  [[ "$format" == "json" || ! -s "$json" ]] && return 0
  convert_report_if_needed "$json" "${TRIVY_OUTPUT:-$REPORT_DIR/trivy-config.$format}" || true
}

## --- Relatórios --------------------------------------------------------------
## Dois relatórios por comando:
## - ark-iac-report: os achados das quatro ferramentas no mesmo formato.
## - ark-report-tools: o envelope das imagens ark-*, com a saída de cada ferramenta e, em
##   `iac_report`, o anterior completo. É o que vai para REPORT_URL.

## Grava os dois relatórios e envia o envelope.
## Retorna 2 se algum não pôde ser gravado ou se um envio falhou com
## REPORT_FAIL_ON_ERROR=true.
## Argumentos:
## $1 command (o executado; vai no ark-iac-report)
## $2 envelope_command (o do envelope, que não tem conftest-scan)
## $3 exit_code (código com que o comando vai sair)
## $4 envelope_file | $5 iac_file
## $6...$n tools (ferramentas pedidas)
write_reports() {
  local command="$1" envelope_command="$2" exit_code="$3" envelope="$4" iac_report="$5"
  shift 5

  local metadata_json
  metadata_json="$(collect_metadata "$TARGET_DIR" \
    | jq -c --arg path "$RESOLVED_TARGET" '. + { scan_context: { scan_path: $path, scan_mode: "fs" } }')"

  local tools="$*"
  local header
  header="$(envelope_header "$envelope_command" "$RESOLVED_TARGET" "${tools// /+}" "false" "false" "$metadata_json" "$exit_code")"

  local tool
  local found=()
  for tool in "$@"; do
    [[ -s "$ARK_TMP_DIR/findings-$tool.json" ]] && found+=( "$ARK_TMP_DIR/findings-$tool.json" )
  done
  jq -s 'add // []' "${found[@]:-/dev/null}" > "$ARK_TMP_DIR/findings.json"
  printf '%s\n' "${SCAN_ERRORS[@]}" | jq -s 'unique' > "$ARK_TMP_DIR/errors.json"
  printf '%s\n' "${SCAN_WARNINGS[@]}" | jq -s 'unique' > "$ARK_TMP_DIR/warnings.json"

  if ! jq -n \
    --argjson header "$header" \
    --arg command "$command" \
    --arg version "$ARK_IAC_SCHEMA_VERSION" \
    --slurpfile findings "$ARK_TMP_DIR/findings.json" \
    --slurpfile errors "$ARK_TMP_DIR/errors.json" \
    --slurpfile warnings "$ARK_TMP_DIR/warnings.json" \
    --slurpfile names "$ARK_TMP_DIR/names.json" \
    '$findings[0] as $f | {
      schema: "ark-iac-report",
      version: $version,
      image: $header.image,
      timestamp: $header.timestamp,
      command: $command,
      target: $header.target,
      scan_status: $header.scan_status,
      exit_code: $header.exit_code,
      steps: $header.steps,
      metadata: $header.metadata,
      opentofu: {
        converted_files: ($names[0] | [.[]] | sort),
        ignored_files: ($ARGS.positional | sort)
      },
      summary: {
        findings: ($f | length),
        blocking: ($f | map(select(.blocking)) | length),
        by_tool: ($f | group_by(.tool) | map({
          key: .[0].tool,
          value: {
            findings: length,
            blocking: (map(select(.blocking)) | length),
            by_severity: (group_by(.severity) | map({ key: (.[0].severity // "none"), value: length }) | from_entries)
          }
        }) | from_entries)
      },
      errors: $errors[0],
      warnings: $warnings[0],
      findings: $f
    }' --args "${TOFU_SHADOWED[@]}" > "$iac_report"; then
    log_err "Could not write the report: $iac_report"
    rm -f "$iac_report"
    return "$EXIT_ERROR"
  fi

  ## --slurpfile lê do arquivo sem passar pelo ARG_MAX do OS
  local args=( --argjson header "$header" --slurpfile iac "$iac_report" )
  local filter
  if [[ "$envelope_command" == "full-scan" ]]; then
    for tool in "${ALL_TOOLS[@]}"; do
      args+=( --slurpfile "$tool" "$(_report_file_or_null "$REPORT_DIR/${RAW_REPORTS[$tool]}")" )
    done
    filter='$header + {
      report: null,
      results: { config_scan: $trivy[0], tflint_scan: $tflint[0], checkov_scan: $checkov[0], conftest_scan: $conftest[0] },
      iac_report: $iac[0]
    }'
  else
    args+=( --slurpfile report "$(_report_file_or_null "$REPORT_DIR/${RAW_REPORTS[$1]}")" )
    filter='$header + { report: $report[0], iac_report: $iac[0] }'
  fi

  if ! jq -n "${args[@]}" "$filter" > "$envelope"; then
    log_err "Could not write the report envelope: $envelope"
    rm -f "$envelope"
    return "$EXIT_ERROR"
  fi

  log "Findings report saved to: $iac_report"
  log "Envelope saved to: $envelope"

  ## O full-scan sempre envia; os comandos avulsos, só se REPORT_SEND_EACH_SCAN deixar.
  if [[ "$envelope_command" != "full-scan" ]] && ! should_send_each_scan; then
    return 0
  fi
  auto_send_report "$envelope" || return "$EXIT_ERROR"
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

## --- Ajuda -------------------------------------------------------------------
## Exibe a ajuda geral
usage() {
  cat <<'EOF'
ark-tools - IaC Scanner (Trivy + TFLint + Checkov + Conftest)

Commands:
  full-scan [opts] [path]   All tools, one report                          [all]
  config-scan [path]        Trivy: insecure configuration                  [cs, cfg-scan]
  tflint-scan [path]        TFLint: errors and bad practices in Terraform  [tl, tflint]
  checkov-scan [path]       Checkov: security and compliance policies      [ck, checkov]
  conftest-scan [path]      Conftest: your own Rego policies               [ct, conftest]
  send-report <file>        Send report via webhook                        [send]
  version                   Show versions                                  [-v, --version]
  help                      Show this help                                 [-h, --help]

  Without [path], uses the project directory of the CI, /workspace or the current
  directory, in this order. Flags of the tool go after "--" (single tools only):
    checkov-scan infra -- --skip-check CKV_AWS_24

OpenTofu:
  .tofu and .tofu.json files are read as .tf in a temporary copy, because the tools
  do not know them. When main.tf and main.tofu exist, only main.tofu counts, like in
  OpenTofu. Reports show the original names. The project is never changed.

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

Full-scan environment variables:
  FULL_SCAN_PATH            project path (same as [path])
  FULL_SCAN_TOOLS           (default: "trivy,tflint,checkov,conftest") same as --tools
  IAC_LOG_MAX_FINDINGS      (default: "20") max findings per tool itemized in the log

Trivy environment variables:
  TRIVY_SEVERITY            (default: "UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL") report scope
  TRIVY_SEVERITY_FAIL       (default: "HIGH,CRITICAL") severities that block
  TRIVY_EXIT_CODE           (default: ARK_EXIT_CODE) see "Exit codes" below
  TRIVY_IGNOREFILE          path to .trivyignore (default: the one in the project root)
  TRIVY_TIMEOUT             (default: "10m")
  TRIVY_FORMAT              e.g. "sarif", "table": writes an extra report
  TRIVY_OUTPUT              path of that extra report
  TRIVY_SKIP_CHECK_UPDATE   "true" uses the checks built into Trivy (no download)

TFLint environment variables:
  TFLINT_CONFIG             path to a .tflint.hcl (default: the one in the project root,
                            or the config of the image: terraform, aws, azurerm and
                            google rules)
  TFLINT_FAILURE_LEVEL      (default: "error") gate level: error|warning|notice|none
  TFLINT_EXIT_CODE          (default: ARK_EXIT_CODE) see "Exit codes" below
  TFLINT_INIT               (default: "false") "true" downloads the plugins that the
                            config asks for and the image does not have

Checkov environment variables:
  CHECKOV_FAIL_ON_FINDINGS  (default: "true") "false" turns the gate off
  CHECKOV_EXIT_CODE         (default: ARK_EXIT_CODE) see "Exit codes" below
  CHECKOV_SKIP_DOWNLOAD     (default: "true") "false" asks the Prisma Cloud API for the
                            documentation links of each check
  CKV_FRAMEWORK             frameworks to check (default: terraform, terraform_json,
                            terraform_plan, cloudformation, kubernetes, ansible, arm,
                            bicep, serverless)
  CKV_CHECK, CKV_SKIP_CHECK checks to run or to skip (e.g. "CKV_AWS_24,CKV_AWS_260")
  DOWNLOAD_EXTERNAL_MODULES (default: "false") "true" downloads remote modules and
                            checks their code too

  Checkov also reads .checkov.yaml in the project root. It gives no severity without a
  Prisma Cloud account, so any failed check blocks.

Conftest environment variables:
  CONFTEST_POLICY           policy files or directories, comma-separated (same as
                            --policy). Without it, Conftest does not run
  CONFTEST_DATA             data files or directories for the policies, comma-separated
  CONFTEST_NAMESPACE        namespaces to evaluate, comma-separated (default: all)
  CONFTEST_FILES            (default: "*.tf,*.tofu" and their .json forms) files the
                            policies receive, e.g. "*.tf,k8s/*.yaml"
  CONFTEST_COMBINE          (default: "false") "true" gives all files to the policy at once
  CONFTEST_FAIL_ON_WARN     (default: "false") "true" makes warn rules block too
  CONFTEST_EXIT_CODE        (default: ARK_EXIT_CODE) see "Exit codes" below

Reports ($REPORT_DIR, default "/reports"; fallback "/tmp/ark-reports"):
  full-scan-report.json     envelope ark-report-tools 1.4: output of every tool in
                            "results", findings in "iac_report"
  ark-iac-report.json       ark-iac-report 1.0: findings of all tools in one format
  trivy-config.json, tflint.json, checkov.json, conftest.json   output of each tool

  Single commands write ark-report-<command>.json and ark-iac-report-<command>.json.

Webhook (report send):
  REPORT_URL             comma-separated URLs (required for send-report)
  REPORT_TOKEN           Bearer token
  REPORT_HEADERS         extra headers (one per line)
  REPORT_METHOD          (default: "POST")
  REPORT_FAIL_ON_ERROR   (default: "false")
  REPORT_TIMEOUT         (default: "120") seconds allowed for each upload
  REPORT_SEND_EACH_SCAN  (default: "true") "false" stops single commands from sending;
                         full-scan and conftest-scan are not affected

Exit codes (scan commands):
  0  every tool ran and no gate blocked
  1  a gate blocked (there are findings)
  2  error: a tool failed, a file could not be read or the usage is invalid

  The code is decided by ark-tools at the end, after every tool has run:
    ARK_EXIT_CODE        (default: "1") applies to every tool
    TRIVY_EXIT_CODE, TFLINT_EXIT_CODE, CHECKOV_EXIT_CODE, CONFTEST_EXIT_CODE
                         (default: ARK_EXIT_CODE) override it for one tool

  "0" lets the pipeline go on whatever happens to the tool, findings or error: the
  failure stays in the log and in the report ("scan_status", "steps"). A tool that
  failed to run is highlighted as "EXECUTION FAILED", in red when the log has colors
  (terminal, CI or FORCE_COLOR=1; NO_COLOR=1 turns them off).
  1-255 is the code used when its gate blocks. Tool errors use 2, and win over gates;
  between gates, the highest code wins.
EOF
}

## Ajuda de um comando de scan
## Argumentos:
## $1 command
usage_scan() {
  case "$1" in
    full-scan)
      cat <<'EOF'
Usage:
  full-scan [--tools <list>] [--policy <paths>] [path]

Examples:
  full-scan
  full-scan infra --policy policy
  full-scan --tools trivy,checkov infra
EOF
    ;;
    conftest-scan)
      cat <<'EOF'
Usage:
  conftest-scan --policy <paths> [path] [-- <extra-flags>]

Examples:
  conftest-scan --policy policy infra
  CONFTEST_FILES="k8s/*.yaml" conftest-scan --policy policy/k8s
EOF
    ;;
    *)
      cat <<EOF
Usage:
  $1 [path] [-- <extra-flags>]

Examples:
  $1
  $1 infra
EOF
    ;;
  esac
  printf '\nMetadata flags: --branch --commit --user --repository --tag\nSee "help" for the environment variables.\n'
}

## --- Comandos ----------------------------------------------------------------
## Mostra as versões gravadas no build
do_version() {
  echo "ark-tools: ${ARK_IMAGE_FAMILY:-iac-scanner} ${ARK_IMAGE_VERSION:-dev}"
  cat "${ARK_TOOLS_VERSIONS_FILE:-/etc/ark-tools-versions}" 2>/dev/null || true
}

## Lê os argumentos dos comandos de scan. O resultado fica em ARG_* e POLICY_PATHS (não
## use em subshell). Retorna 3 quando só a ajuda foi pedida.
## Argumentos:
## $1 command | $2...$n argumentos recebidos
ARG_PATH=""
ARG_TOOLS=""
ARG_EXTRA=()
parse_scan_args() {
  local command="$1"
  shift
  ARG_PATH=""
  ARG_TOOLS=""
  ARG_EXTRA=()
  POLICY_PATHS="${CONFTEST_POLICY:-}"

  parse_metadata_flags "$@" || return $?
  set -- "${REMAINING_ARGS[@]}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      help|-h|--help)
        usage_scan "$command"
        return 3
      ;;
      ## `--flag valor` vira `--flag=valor`, para um caso só tratar os dois.
      --path|--tools|--policy)
        [[ -z "${2:-}" ]] && { log_err "Missing value for $1"; return "$EXIT_ERROR"; }
        set -- "$1=$2" "${@:3}"
      ;;
      --path=*)
        ARG_PATH="${1#*=}"
        shift
      ;;
      --tools=*)
        [[ "$command" != "full-scan" ]] && { log_err "$command does not accept --tools"; return "$EXIT_ERROR"; }
        ARG_TOOLS="${1#*=}"
        shift
      ;;
      --policy=*)
        [[ "$command" != "full-scan" && "$command" != "conftest-scan" ]] && { log_err "$command does not accept --policy"; return "$EXIT_ERROR"; }
        POLICY_PATHS="${1#*=}"
        shift
      ;;
      --)
        [[ "$command" == "full-scan" ]] && { log_err "full-scan runs several tools: flags after -- only work with the command of one tool"; return "$EXIT_ERROR"; }
        ARG_EXTRA=( "${@:2}" )
        break
      ;;
      -*)
        log_err "Unknown option: $1 (flags of the tool go after --)"
        return "$EXIT_ERROR"
      ;;
      *)
        [[ -n "$ARG_PATH" ]] && { log_err "Unexpected argument: $1"; return "$EXIT_ERROR"; }
        ARG_PATH="$1"
        shift
      ;;
    esac
  done
}

## Resolve o alvo e prepara o código para as ferramentas.
## Argumentos:
## $1 command | $2 target (vazio = auto-detect)
open_target() {
  resolve_scan_target "$1" "$2" || return $?
  [[ -d "$RESOLVED_TARGET" ]] || { log_err "The target must be a directory: $RESOLVED_TARGET"; return "$EXIT_ERROR"; }
  prepare_sources "$RESOLVED_TARGET" || return $?

  ## Um caminho ou um volume errado deixa o alvo vazio, e um scan de nada passa em tudo.
  if [[ "$1" != "conftest-scan" ]] && ! has_terraform; then
    add_warning "ark-tools" "" "no .tf or .tofu file in the target: check the path or the volume of the container"
  fi
}

## Comando de uma ferramenta só.
## Argumentos:
## $1 command (config-scan|tflint-scan|checkov-scan) | $2 tool | $3...$n argumentos recebidos
do_tool_scan() {
  local command="$1" tool="$2"
  shift 2

  local rc=0
  parse_scan_args "$command" "$@" || rc=$?
  [[ $rc -eq 3 ]] && return 0
  [[ $rc -ne 0 ]] && return $rc
  open_target "$command" "$ARG_PATH" || return $?

  scan_step "$tool" "${ARG_EXTRA[@]}" || true
  [[ "$tool" == "trivy" ]] && convert_trivy_report

  finish_scan "$command" "$command" "$REPORT_DIR/ark-report-$command.json" "$REPORT_DIR/ark-iac-report-$command.json" "$tool"
}

do_config_scan() { do_tool_scan config-scan trivy "$@"; }
do_tflint_scan() { do_tool_scan tflint-scan tflint "$@"; }
do_checkov_scan() { do_tool_scan checkov-scan checkov "$@"; }

## Várias ferramentas, um relatório só. Todas rodam, mesmo que uma anterior bloqueie ou
## falhe; as que não foram pedidas entram como etapa pulada.
do_full_scan() {
  local rc=0
  parse_scan_args "full-scan" "$@" || rc=$?
  [[ $rc -eq 3 ]] && return 0
  [[ $rc -ne 0 ]] && return $rc

  ## Um nome digitado errado deixaria uma ferramenta de fora sem ninguém notar.
  local tool
  local wanted=()
  while IFS= read -r tool; do
    tool="${tool//[[:space:]]/}"
    [[ -z "$tool" ]] && continue
    [[ -n "${STEP_NAMES[$tool]:-}" ]] || { log_err "Unknown tool '$tool' (use ${ALL_TOOLS[*]})"; return "$EXIT_ERROR"; }
    wanted+=( "$tool" )
  done <<< "$(tr ',' '\n' <<< "${ARG_TOOLS:-${FULL_SCAN_TOOLS:-trivy,tflint,checkov,conftest}}")"
  (( ${#wanted[@]} > 0 )) || { log_err "No tool to run"; return "$EXIT_ERROR"; }

  open_target "full-scan" "${ARG_PATH:-${FULL_SCAN_PATH:-}}" || return $?
  run_tools "full-scan" "$REPORT_DIR/full-scan-report.json" "$REPORT_DIR/ark-iac-report.json" "${wanted[@]}"
}

## Conftest avulso. O schema 1.4 do envelope não tem um comando para ele: o envelope é o
## de um full-scan com as outras três etapas puladas.
do_conftest_scan() {
  local rc=0
  parse_scan_args "conftest-scan" "$@" || rc=$?
  [[ $rc -eq 3 ]] && return 0
  [[ $rc -ne 0 ]] && return $rc

  ## No full-scan a etapa é pulada; aqui, pedir o Conftest sem políticas é engano.
  if [[ -z "$POLICY_PATHS" ]]; then
    log_err "conftest-scan needs policies: use --policy <paths> or CONFTEST_POLICY."
    return "$EXIT_ERROR"
  fi

  open_target "conftest-scan" "$ARG_PATH" || return $?
  run_tools "conftest-scan" "$REPORT_DIR/ark-report-conftest-scan.json" "$REPORT_DIR/ark-iac-report-conftest-scan.json" conftest
}

## Roda as ferramentas pedidas, na ordem de ALL_TOOLS, e consolida.
## Argumentos:
## $1 command (para o log) | $2 envelope_file | $3 iac_file | $4...$n tools
run_tools() {
  local command="$1" envelope="$2" iac_report="$3"
  shift 3

  local tool
  local index=0
  for tool in "${ALL_TOOLS[@]}"; do
    if [[ " $* " != *" $tool "* ]]; then
      rm -f "${REPORT_DIR:?}/${RAW_REPORTS[$tool]:?}"
      add_step "${STEP_NAMES[$tool]}" "$tool" "skipped"
      continue
    fi
    index=$((index + 1))
    log ""
    log "-- [$index/$#] $tool --"
    scan_step "$tool" "${ARG_EXTRA[@]}" || true
    [[ "$tool" == "trivy" ]] && convert_trivy_report
  done

  log ""
  finish_scan "$command" "full-scan" "$envelope" "$iac_report" "$@"
}

## Fim de um comando de scan: decide o código de saída, grava os relatórios e resume as
## etapas no log. Imprime no stdout o caminho do ark-iac-report.
## Argumentos:
## $1 command (para o log) | $2 envelope_command | $3 envelope_file | $4 iac_file
## $5...$n tools
finish_scan() {
  local command="$1" envelope_command="$2" envelope="$3" iac_report="$4"
  shift 4

  ## Só aqui, com todas as ferramentas concluídas, o resultado é decidido.
  local exit_code
  exit_code="$(command_exit_code)" || exit_code=$EXIT_ERROR

  local reports_failed="false"
  write_reports "$command" "$envelope_command" "$exit_code" "$envelope" "$iac_report" "$@" || reports_failed="true"

  ## Resumo por etapa: com várias ferramentas no mesmo log, é o que mostra de onde veio o
  ## bloqueio.
  log ""
  log "=== $command finished ==="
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
    log_err "$command failed (exit $exit_code). Steps with failures: ${failures:-none}."
  elif [[ "$reports_failed" == "true" ]]; then
    exit_code=$EXIT_ERROR
    log_err "$command failed (exit $exit_code): a report could not be written or sent. Steps with failures: ${failures:-none}."
  elif [[ -n "$failures" ]]; then
    log_warn "$command has failures that do not stop the pipeline (exit 0): $failures."
  else
    log_ok "$command passed."
  fi

  [[ -s "$iac_report" ]] && echo "$iac_report"
  return $exit_code
}

## --- Dispatch ----------------------------------------------------------------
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
  full-scan|all)
    run_scan_command do_full_scan "$@"
  ;;
  config-scan|cfg-scan|cs)
    run_scan_command do_config_scan "$@"
  ;;
  tflint-scan|tflint|tl)
    run_scan_command do_tflint_scan "$@"
  ;;
  checkov-scan|checkov|ck)
    run_scan_command do_checkov_scan "$@"
  ;;
  conftest-scan|conftest|ct)
    run_scan_command do_conftest_scan "$@"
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
