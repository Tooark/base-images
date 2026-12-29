# security-scanner

Imagem base de segurança da família **ark-\***, integrando **Trivy**, **Hadolint**
e **Betterleaks** em um único wrapper CLI (`ark-tools`).

Foco: scan de **vulnerabilidades** (Trivy), **Dockerfile linting** (Hadolint)
e **detecção de secrets** (Betterleaks) — ideal para a fase de "build/test" de
qualquer repositório.

🌍 **Idiomas:** [![USA Flag](https://flagcdn.com/w20/us.png) English](https://github.com/Tooark/base-images/blob/main/security-scanner/README.md) · ![Brazil Flag](https://flagcdn.com/w20/br.png) **Português (este arquivo)**

---

## Sumário

- [Recursos](#recursos)
- [Tags da imagem](#tags-da-imagem)
- [Conteúdo da imagem](#conteúdo-da-imagem)
- [Início rápido](#início-rápido)
- [Comandos disponíveis](#comandos-disponíveis)
- [Aliases](#aliases)
- [Variáveis de ambiente](#variáveis-de-ambiente)
- [Metadados SCM / CI](#metadados-scm--ci)
- [Flags de metadata](#flags-de-metadata-cli)
- [`.trivyignore`](#trivyignore)
- [SBOM](#sbom)
- [Failure gates](#failure-gates)
- [Códigos de saída](#códigos-de-saída)
- [Webhook](#webhook-de-envio-de-relatórios)
- [Mounts recomendados](#mounts-recomendados)
- [Exemplos](#exemplos-práticos)
- [Pipelines](#pipelines)
- [Exemplos Em Samples](#exemplos-em-samples)
- [JSON Schema](#json-schema-ark-report-tools)
- [Testes](#testes)
- [Build local](#build-local)
- [Licença](#licença)

---

## Recursos

- **Trivy** (image, filesystem, config, repository, secrets via scanner)
- **Hadolint** (Dockerfile lint)
- **Betterleaks** v2 (detecção de secrets no histórico git ou nos arquivos)
- Base Debian minimalista com usuário não-root
- Compatível com linux/amd64 e linux/arm64
- Comando consolidado `full-scan` (Trivy + Hadolint + Betterleaks)
- Geração de SBOM (CycloneDX/SPDX) opcional
- Inventário completo de pacotes (`--list-all-pkgs`)
- Auto-detect de CI/SCM (GitLab/GitHub/Azure/Bitbucket/Jenkins)
- Webhook envelope padronizado (`ark-report-tools v1.4`)
- Trivy Server + fallback local
- Failure gates configuráveis por severidade
- Código de saída decidido uma vez, depois que todas as ferramentas rodam, e configurável no geral ou por ferramenta
- Ferramenta que falha aparece como falha, nunca como resultado limpo

---

## Tags da imagem

| Tag                                                   | Descrição       |
| ----------------------------------------------------- | --------------- |
| `ghcr.io/tooark/security-scanner:<MAJOR.MINOR.PATCH>` | Versão completa |
| `ghcr.io/tooark/security-scanner:<MAJOR.MINOR>`       | Versão curta    |
| `ghcr.io/tooark/security-scanner:<MAJOR>`             | Major track     |
| `ghcr.io/tooark/security-scanner:latest`              | Última estável  |

---

## Conteúdo da imagem

| Item                  | Descrição                                                      |
| --------------------- | -------------------------------------------------------------- |
| Base                  | `debian:13-slim`                                               |
| Trivy                 | `/usr/local/bin/trivy`                                         |
| Hadolint              | `/usr/local/bin/hadolint`                                      |
| Betterleaks           | `/usr/local/bin/betterleaks`                                   |
| Wrapper CLI           | `/usr/local/bin/ark-tools`                                     |
| JSON Schema           | `/usr/local/share/ark-tools/ark-report-tools.schema.v1.4.json` |
| Runtime deps          | `bash`, `curl`, `jq`, `git`, `ca-certificates`, `gosu`         |
| Usuário padrão        | `app` (não-root)                                               |
| `WORKDIR`             | `/workspace`                                                   |
| Cache Trivy           | `TRIVY_CACHE_DIR=/home/app/.cache/trivy`                       |
| Diretório de reports  | `REPORT_DIR=/reports`                                          |
| Identificador família | `ARK_IMAGE_FAMILY=security-scanner`                            |
| Locale                | `LANG=C.UTF-8`, `LC_ALL=C.UTF-8`                               |

---

## Início rápido

Executar `help` e `version`:

```bash
docker run --rm ghcr.io/tooark/security-scanner:latest help
docker run --rm ghcr.io/tooark/security-scanner:latest version
```

Scan completo (image + source + secrets + Dockerfile):

```bash
mkdir -p scan-reports && chmod 777 scan-reports
docker run --rm \
  -v "$PWD":/workspace:ro \
  -v "$PWD/scan-reports":/reports \
  ghcr.io/tooark/security-scanner:latest \
  full-scan myapp:latest --path /workspace
```

> O container roda com o uid 1000. Se `scan-reports` não existir, o Docker cria a pasta como root e o container não
> consegue gravar nela: o log avisa que os relatórios foram para `/tmp/ark-reports`, dentro do container.

---

## Comandos disponíveis

```text
ark-tools help                                                                          # Ajuda
ark-tools version                                                                       # Versões

ark-tools image-scan [--sbom[=fmt]] <image> [-- <extras>]                               # Trivy image
ark-tools filesystem-scan [--sbom[=fmt]] [path] [-- <extras>]                           # Trivy fs
ark-tools config-scan [path] [-- <extras>]                                              # Trivy IaC config
ark-tools repo-scan [path|url] [-- <extras>]                                            # Trivy repo
ark-tools dockerfile-lint [file] [-- <extras>]                                          # Hadolint
ark-tools secret-scan [--no-git] [--ignore-file|--baseline <file>] [path] [-- <extras>] # Betterleaks
ark-tools full-scan [opts] <image> [-- <extras>]                                        # Combo
ark-tools send-report <file>                                                            # Webhook manual
```

Flags de metadata aplicáveis a **todos** os comandos de scan:
`--branch`, `--commit`, `--user`, `--repository|--repo`, `--tag`.

---

## Aliases

| Comando           | Aliases           |
| ----------------- | ----------------- |
| `help`            | `-h`, `--help`    |
| `version`         | `-v`, `--version` |
| `image-scan`      | `img-scan`, `is`  |
| `filesystem-scan` | `fs-scan`, `fs`   |
| `config-scan`     | `cfg-scan`, `cs`  |
| `repo-scan`       | `rp-scan`, `rs`   |
| `dockerfile-lint` | `hadolint`, `dl`  |
| `secret-scan`     | `sec-scan`, `ss`  |
| `full-scan`       | `all`             |
| `send-report`     | `send`            |

---

## Variáveis de ambiente

### Código de saída

| Variável                | Default         | Descrição                                                                     |
| ----------------------- | --------------- | ----------------------------------------------------------------------------- |
| `ARK_EXIT_CODE`         | `1`             | Código de saída quando uma ferramenta acha algo que bloqueia; `0` = só relata |
| `TRIVY_EXIT_CODE`       | `ARK_EXIT_CODE` | Sobrescreve para o Trivy                                                      |
| `HADOLINT_EXIT_CODE`    | `ARK_EXIT_CODE` | Sobrescreve para o Hadolint                                                   |
| `BETTERLEAKS_EXIT_CODE` | `ARK_EXIT_CODE` | Sobrescreve para o Betterleaks                                                |

Valores de `0` a `255`; vazio conta como não definido, e valor inválido gera um aviso e vira `1`. Veja
[Códigos de saída](#códigos-de-saída).

### Trivy (gerais)

| Variável                    | Default                            | Descrição                                                                                    |
| --------------------------- | ---------------------------------- | -------------------------------------------------------------------------------------------- |
| `TRIVY_SEVERITY`            | `UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL` | Severidades incluídas no relatório                                                           |
| `TRIVY_IGNORE_UNFIXED`      | `false`                            | Remove vulnerabilidades sem fix do **relatório**                                             |
| `TRIVY_SEVERITY_FAIL`       | `HIGH,CRITICAL`                    | Severidades que disparam o gate                                                              |
| `TRIVY_IGNORE_UNFIXED_FAIL` | `true`                             | Gate bloqueia apenas em vulnerabilidades que possuem fix                                     |
| `TRIVY_FORMAT`              | `json`                             | `json`, `sarif`, `table`, `cyclonedx`, `spdx-json`; o relatório JSON é sempre gravado também |
| `TRIVY_OUTPUT`              | por comando                        | Caminho de saída. O `full-scan` só o usa com formato não-JSON e `--skip-image`               |
| `TRIVY_TIMEOUT`             | `10m`                              | Timeout                                                                                      |
| `TRIVY_SCANNERS`            | padrão do Trivy                    | Ex.: `vuln,secret,misconfig,license`                                                         |
| `TRIVY_ALL_PACKAGES`        | `true`                             | Inclui `--list-all-pkgs` (auto-disable em `config-scan` e não-JSON)                          |
| `TRIVY_IGNOREFILE`          | auto-detect                        | Path do `.trivyignore`; arquivo ausente é erro                                               |

### Trivy Server (opcional)

| Variável                | Default | Descrição                        |
| ----------------------- | ------- | -------------------------------- |
| `TRIVY_SERVER`          | vazio   | Endpoint do Trivy Server         |
| `TRIVY_TOKEN`           | vazio   | Token (lido nativamente)         |
| `TRIVY_SERVER_REQUIRED` | `false` | Sem fallback local quando `true` |
| `TRIVY_TOKEN_AS_FLAG`   | `false` | Envia token via `--token`        |

### Hadolint

| Variável                    | Default     | Descrição                                                        |
| --------------------------- | ----------- | ---------------------------------------------------------------- |
| `HADOLINT_CONFIG`           | vazio       | `.hadolint.yaml`                                                 |
| `HADOLINT_FORMAT`           | `json`      | `json`, `tty`, `sarif`; o relatório JSON é sempre gravado também |
| `HADOLINT_FAILURE_LEVEL`    | `error`     | Nível do gate: `error`, `warning`, `info`, `style`, `none`       |
| `HADOLINT_OUTPUT`           | por comando | Saída, no formato de `HADOLINT_FORMAT`                           |
| `HADOLINT_LOG_MAX_FINDINGS` | `20`        | Máximo de findings itemizados no log                             |

> **Split relatório/gate (como no Trivy):** o relatório JSON sempre contém **todos** os níveis (`error`, `warning`, `info`, `style`);  
> `HADOLINT_FAILURE_LEVEL` controla apenas quais níveis bloqueiam o pipeline (default: só `error`). O log sempre imprime um summary  
> por nível (`error: N, warning: N, ...`) e uma lista itemizada (`código [nível] arquivo:linha mensagem`). Outro `HADOLINT_FORMAT` sai em um  
> arquivo a mais e não muda o gate.

### Betterleaks

| Variável                       | Default     | Descrição                                                             |
| ------------------------------ | ----------- | --------------------------------------------------------------------- |
| `BETTERLEAKS_CONFIG`           | vazio       | Path de um arquivo de config no formato v2                            |
| `BETTERLEAKS_CONFIG_TOML`      | vazio       | Conteúdo da config, quando não há arquivo                             |
| `BETTERLEAKS_IGNORE_FILE`      | vazio       | Arquivo com os fingerprints dos secrets aceitos, um por linha         |
| `BETTERLEAKS_BASELINE`         | vazio       | `betterleaks.json` anterior (v2) cujos secrets são aceitos            |
| `BETTERLEAKS_OUTPUT`           | por comando | Saída, sempre JSON                                                    |
| `BETTERLEAKS_NO_GIT`           | `false`     | Escaneia os arquivos em vez do histórico git                          |
| `BETTERLEAKS_FAIL_ON_FINDINGS` | `true`      | `false` desliga o gate: secrets são relatados e nunca bloqueiam       |
| `BETTERLEAKS_REDACT`           | `100`       | Percentual do secret mascarado no relatório (`0-100`); `0` = em claro |
| `BETTERLEAKS_LOG_MAX_FINDINGS` | `20`        | Máximo de findings itemizados no log                                  |
| `BETTERLEAKS_VALIDATE`         | `false`     | Opção do Betterleaks: `true` consulta o provedor de cada secret       |
| `BETTERLEAKS_ANALYZE`          | `false`     | Opção do Betterleaks: `true` consulta também os acessos dele          |

> **Betterleaks v2:** nada é carregado sozinho do repositório escaneado. `.betterleaks.toml`, `.gitleaks.toml` e
> `.betterleaksignore` só valem quando informados nas variáveis acima; o log avisa quando encontra um que não foi usado.
> Arquivo ausente ou config da v1 é erro (exit 2), e não um scan com as regras padrão.

> **Summary seguro no log:** quando secrets são encontrados, o log imprime uma linha por finding com regra, arquivo, linha e commit curto  
> — nunca o conteúdo do secret:
>
> ```text
> [ark-tools] Betterleaks: 2 potential secret(s) detected (see /reports/betterleaks.json)
>   - aws-access-key-id  deploy/config.sh:14  commit a1b2c3d
>   - generic-api-key    src/settings.py:88   commit 9f8e7d6
> ```
>
> O relatório traz o secret totalmente redigido por default (`BETTERLEAKS_REDACT=100`). Use p.ex. `BETTERLEAKS_REDACT=80` para manter  
> 20% visível para triagem, ou `BETTERLEAKS_REDACT=0` para gravar em claro (não recomendado). Valores inválidos caem no fail-safe `100`.
>
> `match.fingerprint` é o SHA-256 puro do secret, mesmo com redação total: uma senha curta ou comum pode ser descoberta a partir dele,  
> então restrinja o acesso ao relatório. `BETTERLEAKS_FINGERPRINT_HMAC_KEY` troca por um hash com chave; ignore file e baseline passam a  
> valer só quando gerados com a mesma chave.

### SBOM (opcional)

| Variável      | Default     | Descrição                |
| ------------- | ----------- | ------------------------ |
| `SBOM_FORMAT` | `cyclonedx` | `cyclonedx`, `spdx-json` |
| `SBOM_OUTPUT` | por comando | Arquivo de saída         |

### Cores no log

As cores ficam ligadas em terminal e em CI (`CI` ou `TF_BUILD` definidas). Com `docker run` dentro de um job, o container
não enxerga essas variáveis: passe `-e FORCE_COLOR=1`. `NO_COLOR=1` desliga as cores.

### Full-scan (combinado)

| Variável                 | Default      | Descrição                  |
| ------------------------ | ------------ | -------------------------- |
| `FULL_SCAN_PATH`         | auto-detect  | Diretório do projeto       |
| `FULL_SCAN_DOCKERFILES`  | `Dockerfile` | Lista separada por vírgula |
| `FULL_SCAN_MODE`         | `fs`         | `fs` ou `repo` (Trivy)     |
| `FULL_SCAN_SKIP_IMAGE`   | `false`      | Pula image scan            |
| `FULL_SCAN_SKIP_LINT`    | `false`      | Pula Dockerfile lint       |
| `FULL_SCAN_SKIP_SECRETS` | `false`      | Pula Betterleaks           |

### Identificação da imagem do scanner

Preenchem o objeto `image` do envelope — **a imagem que executa o scan**, não o
alvo escaneado (o alvo continua em `target`). `ARK_IMAGE_NAME` e
`ARK_IMAGE_VERSION` são gravadas no build; tag e digest só o chamador conhece,
então passe via `-e` quando quiser registrar a referência exata.

| Variável            | Default                           | Descrição                                                 |
| ------------------- | --------------------------------- | --------------------------------------------------------- |
| `ARK_IMAGE_NAME`    | `ghcr.io/tooark/security-scanner` | Nome/repositório da imagem (cai para `ARK_IMAGE_FAMILY`)  |
| `ARK_IMAGE_VERSION` | versão gravada no build           | Versão semântica da imagem (ex.: `1.9.0`)                 |
| `ARK_IMAGE_TAG`     | valor de `ARK_IMAGE_VERSION`      | Tag efetivamente usada na execução (ex.: `1.9`, `latest`) |
| `ARK_IMAGE_DIGEST`  | vazio                             | Digest resolvido (`sha256:...`), quando conhecido         |

```bash
docker run --rm \
  -e ARK_IMAGE_TAG=1.9 \
  -e ARK_IMAGE_DIGEST=sha256:25a0f9cb7c8fdc7e1dcfc302eb2d20d488711e1216f674d6f275497a9dc6961d \
  ghcr.io/tooark/security-scanner:1.9 image-scan myapp:latest
```

### Webhook

| Variável                | Default    | Descrição                                                                          |
| ----------------------- | ---------- | ---------------------------------------------------------------------------------- |
| `REPORT_URL`            | vazio      | URLs separadas por vírgula; sem ela nenhum relatório é enviado                     |
| `REPORT_TOKEN`          | vazio      | Bearer                                                                             |
| `REPORT_HEADERS`        | vazio      | Headers extras (linha por linha)                                                   |
| `REPORT_METHOD`         | `POST`     | HTTP method                                                                        |
| `REPORT_FAIL_ON_ERROR`  | `false`    | Falha pipeline se upload falhar                                                    |
| `REPORT_TIMEOUT`        | `120`      | Segundos permitidos por envio                                                      |
| `REPORT_SEND_EACH_SCAN` | `true`     | `false` impede os comandos de scan individuais de enviar (não afeta o `full-scan`) |
| `REPORT_DIR`            | `/reports` | Diretório de relatórios                                                            |

### Webhook SBOM (destino e credenciais)

`REPORT_SBOM_URL` é o que separa o envio do SBOM do envio do relatório. As credenciais
acompanham o destino — veja [Destino e credenciais do SBOM](#destino-e-credenciais-do-sbom).

| Variável                    | Sem `REPORT_SBOM_URL`           | Com `REPORT_SBOM_URL`                      |
| --------------------------- | ------------------------------- | ------------------------------------------ |
| `REPORT_SBOM_URL`           | SBOM vai para `REPORT_URL`      | SBOM vai para este destino                 |
| `REPORT_SBOM_TOKEN`         | cai para `REPORT_TOKEN`         | usado sozinho; vazio = sem `Authorization` |
| `REPORT_SBOM_HEADERS`       | cai para `REPORT_HEADERS`       | usado sozinho; vazio = sem headers extras  |
| `REPORT_SBOM_METHOD`        | cai para `REPORT_METHOD`        | cai para `REPORT_METHOD`                   |
| `REPORT_SBOM_FAIL_ON_ERROR` | cai para `REPORT_FAIL_ON_ERROR` | cai para `REPORT_FAIL_ON_ERROR`            |

---

## Metadados SCM / CI

Todos os relatórios incluem um objeto `metadata` com:

```json
{
  "metadata": {
    "scm": { "branch", "commit", "commit_short", "repository", "tag" },
    "ci":  { "platform", "user", "pipeline_id", "job_id", "url" }
  }
}
```

### Precedência

```plaintext
CLI flag > env explícita (CI_BRANCH, ...) > env nativa do CI > git fallback > null
```

### Auto-detect

| Plataforma          | Detecção                 |
| ------------------- | ------------------------ |
| GitLab CI           | `GITLAB_CI`              |
| GitHub Actions      | `GITHUB_ACTIONS`         |
| Azure DevOps        | `TF_BUILD`               |
| Bitbucket Pipelines | `BITBUCKET_BUILD_NUMBER` |
| Jenkins             | `JENKINS_URL`            |

---

## Flags de metadata (CLI)

```text
--branch <name>
--commit <sha>
--user <name>
--repository <name>   (alias: --repo)
--tag <name>
```

---

## `.trivyignore`

Auto-resolvido em:

1. `TRIVY_IGNOREFILE` (env)
2. `/.trivyignore` (mount em container)
3. `$PWD/.trivyignore`

```bash
docker run --rm \
  -v "$PWD":/workspace:ro \
  -v "$PWD/.trivyignore":/.trivyignore:ro \
  ghcr.io/tooark/security-scanner:latest \
  filesystem-scan
```

---

## SBOM

```bash
# CycloneDX
ark-tools image-scan --sbom nginx:latest

# SPDX-JSON
ark-tools image-scan --sbom-format spdx-json nginx:latest

# Full-scan + SBOM da imagem
ark-tools full-scan --sbom myapp:latest --path /workspace

# Full-scan sem imagem: o SBOM é gerado a partir do código-fonte
ark-tools full-scan --skip-image --sbom --path /workspace
```

O que o SBOM descreve depende do comando:

| Comando                                          | SBOM de      | Arquivo (default)            |
| ------------------------------------------------ | ------------ | ---------------------------- |
| `image-scan --sbom <image>`                      | imagem       | `trivy-image.sbom.json`      |
| `filesystem-scan --sbom [path]`                  | código-fonte | `trivy-filesystem.sbom.json` |
| `full-scan --sbom <image>`                       | imagem       | `trivy-image.sbom.json`      |
| `full-scan --sbom --skip-image`                  | código-fonte | `trivy-filesystem.sbom.json` |
| `full-scan --sbom --skip-image --scan-mode repo` | código-fonte | `trivy-repo.sbom.json`       |

Quando o `full-scan` roda sem o scan de imagem (`--skip-image` ou `FULL_SCAN_SKIP_IMAGE=true`),
não há imagem para inventariar, então o SBOM solicitado é gerado a partir do código-fonte, no
mesmo modo (`fs` ou `repo`) do source scan. `SBOM_OUTPUT` sobrescreve o arquivo em qualquer caso.

O campo `sbom_enabled` do envelope indica que o SBOM foi **solicitado** (`--sbom`); o SBOM em si
não vai dentro do envelope — é um arquivo separado, enviado em uma requisição própria (veja
[Webhook](#webhook-de-envio-de-relatórios)).

> Para inventário completo sem SBOM extra, prefira `TRIVY_ALL_PACKAGES=true`
> (default). É mais barato.

---

## Failure gates

| Gate        | Bloqueia com                                        | Ajustar com                                                           |
| ----------- | --------------------------------------------------- | --------------------------------------------------------------------- |
| Trivy       | Severidade em `TRIVY_SEVERITY_FAIL` com fix         | `TRIVY_SEVERITY_FAIL=HIGH,CRITICAL`, `TRIVY_IGNORE_UNFIXED_FAIL=true` |
| Hadolint    | Findings no nível `HADOLINT_FAILURE_LEVEL` ou acima | `HADOLINT_FAILURE_LEVEL=error`                                        |
| Betterleaks | Qualquer secret detectado                           | `BETTERLEAKS_FAIL_ON_FINDINGS=true`                                   |

Por padrão o gate do Trivy bloqueia apenas em vulnerabilidades que possuem fix (`TRIVY_IGNORE_UNFIXED_FAIL=true`);  
defina como `false` para bloquear também nas sem fix. O relatório em si mantém tudo (`TRIVY_IGNORE_UNFIXED=false`).

O gate do Hadolint segue o mesmo split relatório/gate: warnings e níveis menores sempre aparecem no relatório e no  
summary do log, mas apenas findings no nível `HADOLINT_FAILURE_LEVEL` ou acima (default: `error`) falham o pipeline.  
Use `warning` para bloquear também em warnings, ou `none` para desativar o gate. O mesmo gate é aplicado de forma  
consistente pelo `dockerfile-lint` e pelo `full-scan`.

Quando um gate dispara, o log sempre imprime um summary do que foi encontrado — por severidade/nível no Trivy e  
Hadolint, e por finding (regra, arquivo, linha, commit — nunca o conteúdo do secret) no Betterleaks.

### Códigos de saída

Todas as ferramentas rodam até o fim, mesmo quando uma anterior achou algo ou falhou. Só então o `ark-tools` decide o
código de saída:

| Código | Significado                                                                     |
| ------ | ------------------------------------------------------------------------------- |
| `0`    | Nada bloqueou, ou o que falhou está definido para não derrubar o pipeline       |
| `1`    | Um gate bloqueou: há findings                                                   |
| `2`    | Erro: uma ferramenta falhou, um relatório não pôde ser lido ou o uso é inválido |

Por padrão qualquer falha derruba o pipeline. Para mudar isso:

| Para                                      | Defina                                        |
| ----------------------------------------- | --------------------------------------------- |
| Só relatar, seja qual for o resultado     | `ARK_EXIT_CODE=0`                             |
| Não derrubar por uma ferramenta           | `HADOLINT_EXIT_CODE=0`                        |
| Derrubar só por uma ferramenta            | `ARK_EXIT_CODE=0` e `BETTERLEAKS_EXIT_CODE=1` |
| Usar outro código quando um gate bloqueia | `ARK_EXIT_CODE=10`                            |

- Com `0` nada fica escondido: o gate continua sendo avaliado, o log mostra a falha e avisa que ela não derruba o
  pipeline, e o relatório traz `gate: "failed"`.
- O `0` vale também para **ferramenta que não conseguiu rodar**. O pipeline segue sem aquele scan, então o log destaca
  `EXECUTION FAILED`, em vermelho e de novo no fim do `full-scan`, e o relatório traz `scan_status: "failed"`. Para aceitar findings mas ainda parar quando a ferramenta falha, não mexa
  no código de saída dela e desligue o gate: `HADOLINT_FAILURE_LEVEL=none` ou `BETTERLEAKS_FAIL_ON_FINDINGS=false`. O
  Trivy não tem essa chave.
- Erro de ferramenta sai com `2` e prevalece sobre qualquer gate, porque o scan ficou incompleto. Entre gates, vale o
  maior código.
- Mesmo com `0`, uso inválido sai com `2`, assim como falha de envio com `REPORT_FAIL_ON_ERROR=true`.

---

## Webhook de envio de relatórios

Quando `REPORT_URL` é definido, **todo comando de scan** envia o seu envelope
automaticamente ao final da execução:

```bash
-e REPORT_URL="https://hook1/api,https://hook2/api"
```

Sem `REPORT_URL` nenhum relatório é enviado (e nenhum aviso é logado).

### O que é enviado

| Comando                                                      | Relatório enviado                                 | SBOM enviado |
| ------------------------------------------------------------ | ------------------------------------------------- | ------------ |
| `full-scan`                                                  | um envelope consolidado (`full-scan-report.json`) | com `--sbom` |
| `image-scan`, `filesystem-scan`                              | envelope do comando (`ark-report-<comando>.json`) | com `--sbom` |
| `config-scan`, `repo-scan`, `secret-scan`, `dockerfile-lint` | envelope do comando (`ark-report-<comando>.json`) | —            |
| `send-report <arquivo>`                                      | o arquivo informado                               | —            |

- O relatório é enviado **mesmo quando o failure gate dispara ou a ferramenta falha** — é justamente quando ele mais
  importa. Use `scan_status` para separar um scan que falhou de um limpo.
- `REPORT_SEND_EACH_SCAN=false` impede os comandos individuais de enviar. Não afeta o `full-scan`,
  que sempre envia só o consolidado (nunca um relatório por etapa).
- Falha de upload só derruba o pipeline com `REPORT_FAIL_ON_ERROR=true`.
- Os envelopes dos comandos individuais trazem o resultado em `report`; o do `full-scan`, em `results`.
  Um coletor que recebe os dois deve rotear pelo campo `command`.

### Header `X-Ark-Payload`

Relatório e SBOM são ambos JSON (`Content-Type: application/json`) e podem chegar no mesmo
endpoint. Toda requisição leva um header que identifica o corpo, para o coletor rotear sem
precisar inspecionar o JSON:

| Header                  | Corpo                                                      |
| ----------------------- | ---------------------------------------------------------- |
| `X-Ark-Payload: report` | envelope `ark-report-tools`                                |
| `X-Ark-Payload: sbom`   | SBOM puro (CycloneDX ou SPDX), **sem** o envelope em volta |

### Destino e credenciais do SBOM

O SBOM é enviado em uma requisição separada da do relatório. **O que decide para onde ele vai,
e com quais credenciais, é a existência de `REPORT_SBOM_URL`:**

- **Sem `REPORT_SBOM_URL`** — o SBOM vai para o **mesmo `REPORT_URL`** do relatório, com as mesmas
  credenciais (`REPORT_TOKEN` e `REPORT_HEADERS`). O endpoint de relatórios passa a receber dois
  tipos de corpo; use o header `X-Ark-Payload` para distingui-los.
- **Com `REPORT_SBOM_URL`** — o SBOM vai só para esse destino, usando **apenas**
  `REPORT_SBOM_TOKEN` e `REPORT_SBOM_HEADERS`. `REPORT_TOKEN` e `REPORT_HEADERS` **nunca são
  repassados** a ele; se as variáveis do SBOM estiverem vazias, a requisição sai sem
  `Authorization` e sem headers extras.

> ⚠️ **As credenciais do relatório não são herdadas por um `REPORT_SBOM_URL`.** Isso evita que o
> token do relatório vaze para um destino diferente daquele para o qual foi emitido. Se os dois
> endpoints aceitam o mesmo token, repita-o explicitamente em `REPORT_SBOM_TOKEN`.

Quando `REPORT_SBOM_URL` está definido e existe `REPORT_TOKEN`/`REPORT_HEADERS` sem o equivalente
do SBOM, o log avisa — citando apenas os nomes das variáveis, nunca os valores:

```text
[ark-tools] REPORT_SBOM_URL is set: SBOM upload does not inherit REPORT_TOKEN (set REPORT_SBOM_TOKEN).
```

```bash
# Um endpoint só: relatório e SBOM chegam em REPORT_URL, com o mesmo token
-e REPORT_URL="https://hub/api/reports" \
-e REPORT_TOKEN="$TOKEN"

# Endpoints separados: o SBOM leva as PRÓPRIAS credenciais (mesmo que o token seja igual)
-e REPORT_URL="https://hub/api/reports" \
-e REPORT_TOKEN="$TOKEN" \
-e REPORT_SBOM_URL="https://hub/api/sboms" \
-e REPORT_SBOM_TOKEN="$TOKEN"
```

`REPORT_SBOM_METHOD` e `REPORT_SBOM_FAIL_ON_ERROR` não são credenciais e continuam caindo para
`REPORT_METHOD` e `REPORT_FAIL_ON_ERROR` nos dois casos.

### Mudanças de comportamento na 2.1.0

| Mudança                                                                                                | Quem é afetado                                                   | O que fazer                                                                    |
| ------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| **Breaking:** o Betterleaks v2 só lê config v2, e só com `BETTERLEAKS_CONFIG` definido                 | Quem tem `.betterleaks.toml`/`.gitleaks.toml`                    | Converter o arquivo e definir `BETTERLEAKS_CONFIG`                             |
| **Breaking:** `BETTERLEAKS_BASELINE` recebe um relatório v2                                            | Quem usa baseline da v1                                          | Gerar de novo (ver [Secret scan com baseline](#secret-scan-com-baseline))      |
| **Breaking:** o Betterleaks só grava JSON                                                              | Quem usa `BETTERLEAKS_FORMAT` (`sarif`, `csv`, `junit`)          | Ler o `betterleaks.json`; a variável só gera um aviso                          |
| **Breaking:** config, baseline ou ignore file ausente (inclusive do Trivy) é erro                      | Quem aponta essas variáveis para um arquivo que pode não existir | Deixar a variável vazia quando não houver arquivo                              |
| **Breaking:** `TRIVY_EXIT_CODE=0` vale só para o Trivy; no `full-scan` valia para todas as ferramentas | Quem usava para o `full-scan` só gerar relatório                 | Usar `ARK_EXIT_CODE=0` e remover os valores por ferramenta, que o sobrescrevem |
| `BETTERLEAKS_EXIT_CODE=0` passa a só relatar, e um código próprio vale também no `full-scan`           | Quem define a variável                                           | Remover para seguir o `ARK_EXIT_CODE`                                          |
| `TRIVY_EXIT_CODE` acima de `1` passa a ser o código usado; antes virava `1`                            | Quem usa um valor diferente de `0` e `1`                         | Conferir o que o pipeline espera                                               |
| Ferramenta que falha sai com `2`                                                                       | Pipelines em que um scan com falha passava despercebido          | Corrigir a causa mostrada no log, ou definir o código da ferramenta como `0`   |
| O Hadolint usa o mesmo gate em qualquer `HADOLINT_FORMAT`                                              | Quem usa `tty` ou `sarif`: antes bloqueava a partir de `info`    | `HADOLINT_FAILURE_LEVEL=info` para manter como era                             |
| Envelope 1.4: `scan_status`, `exit_code` e `steps`; o payload do Betterleaks é um objeto, não um array | Coletores que leem os findings de secrets                        | Ler `findings[]` dentro dele (`rule_id`, `location.path`, `match.fingerprint`) |

### Mudanças de comportamento na 1.14.0

| Mudança                                                                                 | Quem é afetado                                                            | O que fazer                                                      |
| --------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| Comandos individuais passam a enviar por default (`REPORT_SEND_EACH_SCAN` agora `true`) | Quem roda scans individuais com `REPORT_URL` definido                     | Nada, se o envio é desejado; senão `REPORT_SEND_EACH_SCAN=false` |
| **Breaking:** `REPORT_SBOM_URL` não herda mais `REPORT_TOKEN`/`REPORT_HEADERS`          | Quem define `REPORT_SBOM_URL` e contava com as credenciais do relatório   | Definir `REPORT_SBOM_TOKEN` (e `REPORT_SBOM_HEADERS`, se usados) |
| `full-scan --sbom` sem scan de imagem gera (e envia) o SBOM do código-fonte             | Quem usa `--skip-image` junto com `--sbom` (antes nenhum SBOM era gerado) | Nada                                                             |
| Toda requisição leva o header `X-Ark-Payload`                                           | Ninguém — header adicional                                                | Opcional: usar para rotear `report` × `sbom`                     |

---

## Mounts recomendados

| Mount                                            | Propósito                                                  |
| ------------------------------------------------ | ---------------------------------------------------------- |
| `-v "$PWD":/workspace:ro`                        | Repositório no container                                   |
| `-v "$PWD/.git":/workspace/.git:ro`              | (opcional) Fallback git p/ metadata + Betterleaks history  |
| `-v "$PWD/.trivyignore":/.trivyignore:ro`        | `.trivyignore` auto-detectado                              |
| `-v "$HOME/.cache/trivy":/home/app/.cache/trivy` | Cache persistente do Trivy DB                              |
| `-v "$PWD/scan-reports":/reports`                | Persistência local dos relatórios                          |
| `-v /var/run/docker.sock:/var/run/docker.sock`   | Image scan de imagens locais (entrypoint ajusta permissão) |

> O repositório e o `.git` podem ser montados com `:ro`: nenhum scan grava neles.

---

## Exemplos práticos

### Scan de imagem local (via docker.sock)

```bash
docker run --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  ghcr.io/tooark/security-scanner:latest \
  image-scan mylocalimage:tag
```

> O `docker-entrypoint.sh` sincroniza automaticamente o GID do socket e executa
> o processo como usuário não-root (`app`).

### Secret scan sem git history (mais rápido)

```bash
docker run --rm \
  -v "$PWD":/workspace:ro \
  ghcr.io/tooark/security-scanner:latest \
  secret-scan --no-git /workspace
```

### Secret scan com baseline

O baseline é um relatório anterior. Revise os findings antes: todo secret que estiver nele passa a ser aceito, onde quer
que apareça.

```bash
# 1. Gera o relatório e guarda como baseline
docker run --rm \
  -v "$PWD":/workspace:ro -v "$PWD/scan-reports":/reports \
  ghcr.io/tooark/security-scanner:latest \
  secret-scan /workspace
cp scan-reports/betterleaks.json .betterleaks-baseline.json

# 2. Daí em diante só secrets novos bloqueiam
docker run --rm \
  -v "$PWD":/workspace:ro \
  ghcr.io/tooark/security-scanner:latest \
  secret-scan --baseline /workspace/.betterleaks-baseline.json /workspace
```

Para aceitar poucos secrets, um ignore file é mais curto: um `match.fingerprint` por linha, informado com `--ignore-file`.

### Full-scan completo com webhook

```bash
docker run --rm \
  -v "$PWD":/workspace \
  -v "$PWD/scan-reports":/reports \
  -e TRIVY_SERVER=http://trivy-server.internal:4954 \
  -e TRIVY_TOKEN="$TRIVY_TOKEN" \
  -e TRIVY_SEVERITY=CRITICAL,HIGH \
  -e HADOLINT_FAILURE_LEVEL=warning \
  -e BETTERLEAKS_FAIL_ON_FINDINGS=true \
  -e REPORT_URL="https://security-hub/api/reports" \
  -e REPORT_TOKEN="$REPORT_TOKEN" \
  -e REPORT_FAIL_ON_ERROR=true \
  ghcr.io/tooark/security-scanner:latest \
  full-scan myapp:latest --path /workspace
```

### Full-scan pulando Betterleaks

```bash
docker run --rm -v "$PWD":/workspace \
  ghcr.io/tooark/security-scanner:latest \
  full-scan myapp:latest --path /workspace --skip-secrets
```

---

## Pipelines

### GitHub Actions

```yaml
name: Security Scan
on: [push, pull_request]

jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0 # Betterleaks precisa de history completo
      - uses: actions/cache@v4
        with:
          path: ~/.cache/trivy
          key: trivy-cache-${{ runner.os }}
      - name: Full security scan
        env:
          REPORT_URL: ${{ secrets.REPORT_URL }}
          REPORT_TOKEN: ${{ secrets.REPORT_TOKEN }}
        run: |
          mkdir -p scan-reports "$HOME/.cache/trivy"
          chmod -R 777 scan-reports "$HOME/.cache/trivy" # o container roda com o uid 1000
          docker run --rm \
            -v "${{ github.workspace }}:/workspace" \
            -v "$HOME/.cache/trivy:/home/app/.cache/trivy" \
            -v "$PWD/scan-reports:/reports" \
            -e GITHUB_ACTIONS -e GITHUB_REF_NAME -e GITHUB_SHA \
            -e GITHUB_REPOSITORY -e GITHUB_ACTOR \
            -e GITHUB_RUN_ID -e GITHUB_JOB -e GITHUB_SERVER_URL \
            -e REPORT_URL -e REPORT_TOKEN \
            -e REPORT_FAIL_ON_ERROR=true \
            ghcr.io/tooark/security-scanner:latest \
            full-scan myapp:${{ github.sha }} --path /workspace
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: security-reports
          path: scan-reports/
```

### GitLab CI

```yaml
stages: [security]

variables:
  TRIVY_SEVERITY: "CRITICAL,HIGH"
  HADOLINT_FAILURE_LEVEL: "warning"
  BETTERLEAKS_FAIL_ON_FINDINGS: "true"
  REPORT_FAIL_ON_ERROR: "true"
  GIT_DEPTH: "0" # Betterleaks precisa history completo

security_scan:
  stage: security
  image: ghcr.io/tooark/security-scanner:latest
  cache:
    key: trivy-db
    paths:
      - .cache/trivy
  variables:
    TRIVY_CACHE_DIR: "$CI_PROJECT_DIR/.cache/trivy"
    REPORT_DIR: "$CI_PROJECT_DIR/scan-reports"
  script:
    - ark-tools full-scan "$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA" --path "$CI_PROJECT_DIR"
  artifacts:
    when: always
    paths:
      - scan-reports/
    expire_in: 7 days
  allow_failure: true
```

---

## Exemplos Em Samples

Para facilitar reaproveitamento, existem exemplos completos em [samples/README.pt-BR.md](../samples/README.pt-BR.md):

- Local: [samples/security-scanner-local.sh](../samples/security-scanner-local.sh)
- GitHub Actions: [samples/security-scanner-github-actions.yml](../samples/security-scanner-github-actions.yml)
- GitLab CI: [samples/security-scanner-gitlab-ci.yml](../samples/security-scanner-gitlab-ci.yml)

Os três mostram todas as variáveis de ambiente, com o valor default; o local mostra também todos os comandos e flags.

---

## JSON Schema (`ark-report-tools`)

Todos os relatórios seguem o envelope **`ark-report-tools v1.4`**,
formalizado em [`schemas/ark-report-tools.schema.v1.4.json`](schemas/ark-report-tools.schema.v1.4.json).

Dentro da imagem, também disponível em
`/usr/local/share/ark-tools/ark-report-tools.schema.v1.4.json`
(acessível via `ARK_REPORT_SCHEMA`).

### Estrutura

```json
{
  "schema": "ark-report-tools",
  "version": "1.4",
  "image_family": "security-scanner",
  "image": {
    "name": "ghcr.io/tooark/security-scanner",
    "version": "1.9.0",
    "tag": "1.9",
    "digest": "sha256:25a0f9cb...",
    "reference": "ghcr.io/tooark/security-scanner@sha256:25a0f9cb..."
  },
  "timestamp": "2026-05-31T18:00:00Z",
  "command": "full-scan",
  "target": "myapp:latest",
  "tool": "trivy+hadolint+betterleaks",
  "scan_status": "success",
  "exit_code": 1,
  "steps": [
    { "name": "secret_scan", "tool": "betterleaks", "tool_version": "2.0.3", "scan_status": "success", "gate": "failed", "findings": 2, "exit_code": 1 }
  ],
  "sbom_enabled": false,
  "list_all_pkgs": true,
  "metadata": { "scm": {...}, "ci": {...}, "scan_context": {...} },
  "report": null, /* payload bruto nos comandos individuais */
  "results": {
    "image_scan":       { /* trivy */ },
    "source_scan":      { /* trivy */ },
    "secret_scan":      { /* betterleaks: findings[] */ },
    "dockerfile_lints": [ { "file": "Dockerfile", "report": [...] } ]
  }
}
```

### Campos `scan_status`, `exit_code` e `steps`

Separam **"rodou e não achou nada"** de **"não rodou"**, que podem trazer o mesmo payload vazio:

| Campo                 | Valores                                                                                                         |
| --------------------- | --------------------------------------------------------------------------------------------------------------- |
| `scan_status`         | `success` = todas as ferramentas pedidas terminaram (com ou sem findings); `failed` = ao menos uma não          |
| `exit_code`           | O [código de saída](#códigos-de-saída) do comando, decidido antes do envio; `0` não significa limpo             |
| `steps[].scan_status` | `success`, `failed`, `skipped`                                                                                  |
| `steps[].gate`        | `passed`, `failed`, `disabled` (gate desligado, findings não avaliados) ou `null` (não avaliado)                |
| `steps[].findings`    | Total no relatório, de qualquer severidade                                                                      |
| `steps[].exit_code`   | Código que a etapa pede; `0` com `gate` ou `scan_status` em falha = falha definida para não derrubar o pipeline |

No `full-scan`, `steps[].name` é a chave usada em `results`; etapa pulada ou que falhou fica com resultado `null` lá.

### Campo `image_family`

Permite roteamento/analytics entre **trivy-hadolint**, **security-scanner**
e **iac-scanner** num backend de ingestão único.

### Campo `image`

Registra **qual imagem do scanner gerou o relatório** e em que versão/tag —
`target` responde _o que foi escaneado_, `image` responde _quem escaneou_. Serve
para reproduzir um achado com exatamente o mesmo toolchain e para identificar
relatórios ainda vindos de um scanner desatualizado.

| Campo       | Origem                                           |
| ----------- | ------------------------------------------------ |
| `name`      | `ARK_IMAGE_NAME`, caindo para `ARK_IMAGE_FAMILY` |
| `version`   | `ARK_IMAGE_VERSION` (gravada no build)           |
| `tag`       | `ARK_IMAGE_TAG`, caindo para `version`           |
| `digest`    | `ARK_IMAGE_DIGEST` (apenas quando informado)     |
| `reference` | `name@digest` quando há digest, senão `name:tag` |

Campos sem valor saem como `null`. O objeto é opcional no schema, então
relatórios gerados antes deste campo continuam válidos.

### Validação

```bash
# Node.js
npm install ajv ajv-formats
node -e "
  const fs = require('fs');
  const Ajv = require('ajv/dist/2020.js');
  const addFormats = require('ajv-formats');
  const schema = JSON.parse(fs.readFileSync('schemas/ark-report-tools.schema.v1.4.json'));
  const report = JSON.parse(fs.readFileSync('full-scan-report.json'));
  const ajv = new Ajv({ strict: false }); addFormats(ajv);
  const validate = ajv.compile(schema);
  if (!validate(report)) { console.error(validate.errors); process.exit(1); }
  console.log('OK');
"

# Python
pip install jsonschema
python -c "
import json
from jsonschema import Draft202012Validator
s = json.load(open('schemas/ark-report-tools.schema.v1.4.json'))
r = json.load(open('full-scan-report.json'))
Draft202012Validator(s).validate(r)
print('OK')
"
```

---

## Testes

```bash
# Testes unitários, com as ferramentas simuladas (bash, jq e git)
./tests/run-tests.sh

# Smoke test, com as ferramentas reais da imagem (sem rede)
docker run --rm --network none --user app --entrypoint bash \
  -v "$PWD/tests:/tests:ro" security-scanner:latest /tests/run-smoke.sh
```

O CI roda os dois na imagem que acabou de montar, antes de publicar. O smoke test existe porque mocks não percebem quando
uma ferramenta muda de contrato: ele confere, com secrets gerados na hora, que um secret bloqueia, um alvo limpo passa,
uma ferramenta que falha sai com erro e `ARK_EXIT_CODE=0` só relata.

A suite unitária cobre:

- `is_true()`, `detect_ci_platform()`, `_first_nonempty()`
- `collect_metadata()` (auto-detect, precedência, normalização null)
- `parse_metadata_flags()` (incluindo o bugfix do shell pai com `REMAINING_ARGS`)
- `collect_image_info()` (identidade da imagem, fallbacks e `reference`)
- `wrap_ark_report()` (envelope v1.4 + `image_family` + `image` + `steps`), incluindo ferramenta que falhou
- `_report_file_or_null()`
- `should_use_list_all_pkgs()` e `trivy_list_all_pkgs_flag()` (config NÃO recebe)
- `resolve_trivy_ignorefile()`
- `trivy_failure_gate()` (incluindo relatório ausente, vazio e truncado)
- `run_trivy_scan()` (servidor, fallback local e relatório de execução anterior)
- `run_betterleaks()` (modo, redação, config e falha fechada) e `betterleaks_baseline_ignore_file()`
- `betterleaks_failure_gate()` (incluindo summary seguro sem vazar o secret)
- `hadolint_failure_gate()` (split relatório/gate por nível)
- `should_send_each_scan()`, `auto_send_report()` e `_post_scan_artifacts()` (envio por default, opt-out e ausência de destino)
- `send_sbom_report()` (destino do SBOM e não-herança das credenciais do relatório, sem vazar valores no log)
- `_send_to_url()` (header `X-Ark-Payload`)
- `tool_exit_code()` e `command_exit_code()` (override por ferramenta, valores inválidos, erro acima de gate)
- `do_full_scan()` (gates independentes, etapas que falham ou são puladas, SBOM da imagem ou, sem scan de imagem, do código-fonte)

---

## Build local

```bash
version="2.1.0"      # Security Scanner
trivy="0.77.0"       # Trivy
hadolint="2.18.0"    # Hadolint
betterleaks="2.0.3"  # Betterleaks
short="$(echo "$version" | cut -d. -f1,2)"

docker build \
  --build-arg TRIVY_VERSION=$trivy \
  --build-arg HADOLINT_VERSION=$hadolint \
  --build-arg BETTERLEAKS_VERSION=$betterleaks \
  --build-arg SECURITY_SCANNER_VERSION=$version \
  -t "security-scanner:$version" \
  -t "security-scanner:$short" \
  -t security-scanner:latest \
  ./security-scanner
```

---

## Documentação oficial

- [Trivy](https://trivy.dev/docs/latest/guide/)
  - [Notas de lançamento](https://github.com/aquasecurity/trivy/releases)
- [Hadolint](https://github.com/hadolint/hadolint)
  - [Notas de lançamento](https://github.com/hadolint/hadolint/releases)
- [Betterleaks](https://github.com/betterleaks/betterleaks)
  - [Notas de lançamento](https://github.com/betterleaks/betterleaks/releases)

---

## Licença

MIT — ver `LICENSE` na raiz do repositório.
