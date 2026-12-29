# iac-scanner

Scanner de infraestrutura como código da família **ark-\*** para **OpenTofu** e **Terraform**. Roda **Trivy**, **TFLint**,
**Checkov** e **Conftest** com um único wrapper CLI (`ark-tools`), um relatório e um código de saída.

Ele lê só o código: não precisa de plan, de state nem de credencial de nuvem. Para escanear imagens, dependências,
secrets e Dockerfiles, use o [security-scanner](../security-scanner/README.pt-BR.md).

🌍 **Idiomas:** [![USA Flag](https://flagcdn.com/w20/us.png) English](https://github.com/Tooark/base-images/blob/main/iac-scanner/README.md) · ![Brazil Flag](https://flagcdn.com/w20/br.png) **Português (este arquivo)**

---

## Sumário

- [O que cada ferramenta verifica](#o-que-cada-ferramenta-verifica)
- [Tags da imagem](#tags-da-imagem)
- [Conteúdo da imagem](#conteúdo-da-imagem)
- [Início rápido](#início-rápido)
- [Comandos disponíveis](#comandos-disponíveis)
- [Arquivos do OpenTofu (`.tofu`)](#arquivos-do-opentofu-tofu)
- [Conftest: as suas políticas](#conftest-as-suas-políticas)
- [Variáveis de ambiente](#variáveis-de-ambiente)
- [Failure gates](#failure-gates)
- [Códigos de saída](#códigos-de-saída)
- [Aceitar um achado](#aceitar-um-achado)
- [Adotar em um projeto existente](#adotar-em-um-projeto-existente)
- [Módulos remotos](#módulos-remotos)
- [Relatórios](#relatórios)
- [Webhook](#webhook-de-envio-de-relatórios)
- [Acesso à rede](#acesso-à-rede)
- [Limites conhecidos](#limites-conhecidos)
- [Pipelines](#pipelines)
- [Testes](#testes)
- [Build local](#build-local)
- [Licença](#licença)

---

## O que cada ferramenta verifica

| Ferramenta | Procura                                                                                    | Roda                       |
| ---------- | ------------------------------------------------------------------------------------------ | -------------------------- |
| Trivy      | Configuração insegura, com severidade (ex.: SSH aberto para a internet)                    | sempre                     |
| TFLint     | Erros que só apareceriam no apply (ex.: tipo de instância que não existe) e más práticas   | sempre                     |
| Checkov    | Políticas de segurança e compliance, inclusive a relação entre recursos                    | sempre                     |
| Conftest   | As suas próprias regras, escritas em Rego (ex.: toda instância precisa de uma tag de dono) | só quando recebe políticas |

Trivy e Checkov têm regras em comum: o mesmo problema pode aparecer uma vez em cada um. Escolha as ferramentas com
`--tools`.

---

## Tags da imagem

| Tag                                              | Descrição       |
| ------------------------------------------------ | --------------- |
| `ghcr.io/tooark/iac-scanner:<MAJOR.MINOR.PATCH>` | Versão completa |
| `ghcr.io/tooark/iac-scanner:<MAJOR.MINOR>`       | Versão curta    |
| `ghcr.io/tooark/iac-scanner:<MAJOR>`             | Major track     |
| `ghcr.io/tooark/iac-scanner:latest`              | Última estável  |

---

## Conteúdo da imagem

| Item                    | Descrição                                                                                    |
| ----------------------- | -------------------------------------------------------------------------------------------- |
| Base                    | `debian:13-slim`                                                                             |
| Trivy                   | `/usr/local/bin/trivy`                                                                       |
| TFLint                  | `/usr/local/bin/tflint`, com as regras de AWS, Azure e Google Cloud em `/opt/tflint/plugins` |
| Checkov                 | `/usr/local/bin/checkov` (ambiente Python em `/opt/checkov`)                                 |
| Conftest                | `/usr/local/bin/conftest`                                                                    |
| Wrapper CLI             | `/usr/local/bin/ark-tools`                                                                   |
| JSON Schemas            | `/usr/local/share/ark-tools/` (`ARK_REPORT_SCHEMA` e `ARK_IAC_REPORT_SCHEMA`)                |
| Config do TFLint        | `/usr/local/share/ark-tools/tflint.hcl`, usada quando o projeto não tem uma                  |
| Licenças                | `/usr/share/doc/ark-tools/licenses`                                                          |
| Runtime deps            | `bash`, `curl`, `jq`, `git`, `python3`, `ca-certificates`, `gosu`                            |
| Usuário padrão          | `app` (não-root, uid 1000)                                                                   |
| `WORKDIR`               | `/workspace`                                                                                 |
| Diretório de relatórios | `REPORT_DIR=/reports`                                                                        |
| Plataformas             | linux/amd64 e linux/arm64                                                                    |

OpenTofu e Terraform **não** estão na imagem: as ferramentas leem os arquivos diretamente.

---

## Início rápido

```bash
mkdir -p scan-reports && chmod 777 scan-reports
docker run --rm \
  -v "$PWD":/workspace:ro \
  -v "$PWD/scan-reports":/reports \
  ghcr.io/tooark/iac-scanner:latest \
  full-scan
```

> O container roda com o uid 1000. Se `scan-reports` não existir, o Docker cria a pasta como root e o container não
> consegue gravar nela: o log avisa que os relatórios foram para `/tmp/ark-reports`, dentro do container.

O que bloqueia aparece com um `x` no log:

```text
[ark-tools] OpenTofu: 1 .tofu file(s) read as .tf in a temporary copy; the project is not changed.
[ark-tools] -- [2/4] tflint --
[ark-tools] tflint: 1 finding(s), 1 blocking (marked with x)
  x aws_instance_invalid_type [error] main.tofu:27 - "t3.gigantic" is an invalid value as instance_type
[ark-tools] tflint: gate failed, 1 blocking finding(s).
...
[ark-tools] === full-scan finished ===
  config_scan: success, gate failed, 3 finding(s) in report
  tflint_scan: success, gate failed, 1 finding(s) in report
  checkov_scan: success, gate failed, 7 finding(s) in report
  conftest_scan: skipped
```

---

## Comandos disponíveis

| Comando                | Aliases           | O que roda                                           |
| ---------------------- | ----------------- | ---------------------------------------------------- |
| `full-scan [path]`     | `all`             | Todas as ferramentas, um relatório                   |
| `config-scan [path]`   | `cs`, `cfg-scan`  | Trivy                                                |
| `tflint-scan [path]`   | `tl`, `tflint`    | TFLint                                               |
| `checkov-scan [path]`  | `ck`, `checkov`   | Checkov                                              |
| `conftest-scan [path]` | `ct`, `conftest`  | Conftest; precisa de `--policy` ou `CONFTEST_POLICY` |
| `send-report <file>`   | `send`            | Envia um relatório de novo                           |
| `version`              | `-v`, `--version` | Versões da imagem e das ferramentas                  |
| `help`                 | `-h`, `--help`    | Ajuda, com todas as variáveis                        |

- Sem `[path]`, o alvo é o diretório do projeto no CI, `/workspace` ou o diretório atual, nessa ordem.
- O `full-scan` aceita `--tools trivy,tflint,checkov,conftest` e `--policy <paths>`.
- Todos os comandos de scan aceitam `--branch`, `--commit`, `--user`, `--repository|--repo` e `--tag`, que preenchem os
  metadados do relatório. Sem eles, os valores vêm de `CI_BRANCH`, `CI_COMMIT`, `CI_USER`, `CI_REPOSITORY` e `CI_TAG`,
  depois do CI (GitLab, GitHub, Azure DevOps, Bitbucket, Jenkins) e, por último, do git.
- Nos comandos de uma ferramenta só, o que vem depois de `--` vai para ela:
  `checkov-scan infra -- --skip-check CKV_AWS_24`.

---

## Arquivos do OpenTofu (`.tofu`)

Nenhuma das quatro ferramentas lê `.tofu`: elas pulam o arquivo e saem com sucesso, como se não houvesse nada de errado.
Por isso, quando o projeto tem arquivos `.tofu` ou `.tofu.json`, o `ark-tools` faz uma cópia temporária em que eles se
chamam `.tf` e `.tf.json`, escaneia a cópia e a apaga.

- O projeto nunca é alterado, e pode ser montado com `:ro`.
- O log e os relatórios mostram o nome original (`main.tofu:27`).
- Quando `main.tf` e `main.tofu` estão no mesmo diretório, só o `main.tofu` vale, como no OpenTofu.
- Só o alvo é copiado. Se ele usa módulos de fora (`source = "../../modules/net"`), escaneie um diretório que tenha os
  dois, como a raiz do projeto; o scan para com um erro que diz isso.
- Só o nome muda, não o conteúdo. A sintaxe que só o OpenTofu tem depende de cada ferramenta: o que ela não consegue
  interpretar é um [erro de execução](#códigos-de-saída), não um resultado limpo. Há um caso conhecido, em
  [Limites conhecidos](#limites-conhecidos).

O relatório lista em `opentofu` os arquivos convertidos e os que ficaram de fora.

---

## Conftest: as suas políticas

O [Conftest](https://www.conftest.dev/) confere arquivos com regras que você escreve em Rego. A imagem não traz regras
próprias, então ele só roda quando recebe políticas:

```bash
docker run --rm -v "$PWD":/workspace:ro ghcr.io/tooark/iac-scanner:latest \
  full-scan --policy policy
```

Uma política em `policy/tags.rego`:

```rego
package main

import rego.v1

deny contains msg if {
  some name, instances in input.resource.aws_instance
  some instance in instances
  not instance.tags.owner
  msg := sprintf("aws_instance.%s has no owner tag", [name])
}
```

- Regras `deny` e `violation` bloqueiam; regras `warn` só relatam, a não ser com `CONFTEST_FAIL_ON_WARN=true`.
- Sem políticas, o `full-scan` pula o Conftest, e avisa no log se o projeto tem um diretório `policy/` com arquivos Rego.
  Já o `conftest-scan` sem políticas é uso inválido (código 2).
- Caminho de política que não existe, política com erro ou políticas em que nenhuma regra foi avaliada são erros
  (código 2): a alternativa seria uma verificação que nunca verifica nada.
- As políticas recebem os arquivos `.tf` e `.tofu`. Para conferir outros, use `CONFTEST_FILES`, ex.: `*.tf,k8s/*.yaml`.

---

## Variáveis de ambiente

### Código de saída

| Variável             | Default         | Descrição                                                                      |
| -------------------- | --------------- | ------------------------------------------------------------------------------ |
| `ARK_EXIT_CODE`      | `1`             | Código de saída quando uma ferramenta acha algo que bloqueia; `0` = só relatar |
| `TRIVY_EXIT_CODE`    | `ARK_EXIT_CODE` | Sobrepõe para o Trivy                                                          |
| `TFLINT_EXIT_CODE`   | `ARK_EXIT_CODE` | Sobrepõe para o TFLint                                                         |
| `CHECKOV_EXIT_CODE`  | `ARK_EXIT_CODE` | Sobrepõe para o Checkov                                                        |
| `CONFTEST_EXIT_CODE` | `ARK_EXIT_CODE` | Sobrepõe para o Conftest                                                       |

Valores de `0` a `255`; vazio conta como não definido, e um valor inválido gera um aviso no log e vira `1`.

### Full-scan

| Variável               | Default                         | Descrição                                          |
| ---------------------- | ------------------------------- | -------------------------------------------------- |
| `FULL_SCAN_PATH`       | auto-detect                     | Diretório do projeto                               |
| `FULL_SCAN_TOOLS`      | `trivy,tflint,checkov,conftest` | Ferramentas a rodar; o mesmo que `--tools`         |
| `IAC_LOG_MAX_FINDINGS` | `20`                            | Máximo de achados por ferramenta detalhados no log |

### Trivy

| Variável                  | Default                            | Descrição                                                           |
| ------------------------- | ---------------------------------- | ------------------------------------------------------------------- |
| `TRIVY_SEVERITY`          | `UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL` | Severidades que entram no relatório                                 |
| `TRIVY_SEVERITY_FAIL`     | `HIGH,CRITICAL`                    | Severidades que bloqueiam                                           |
| `TRIVY_IGNOREFILE`        | `.trivyignore` do projeto          | Caminho de outro arquivo de exceções                                |
| `TRIVY_TIMEOUT`           | `10m`                              | Tempo máximo                                                        |
| `TRIVY_FORMAT`            | `json`                             | `sarif`, `table` etc. gravam um relatório a mais; o JSON sai sempre |
| `TRIVY_OUTPUT`            | por comando                        | Caminho desse relatório a mais                                      |
| `TRIVY_SKIP_CHECK_UPDATE` | `false`                            | `true` usa as regras embutidas no Trivy, sem baixar as mais novas   |

### TFLint

| Variável               | Default                  | Descrição                                                                                        |
| ---------------------- | ------------------------ | ------------------------------------------------------------------------------------------------ |
| `TFLINT_CONFIG`        | `.tflint.hcl` do projeto | Caminho de outra config. Sem nenhuma, vale a da imagem (regras terraform, aws, azurerm e google) |
| `TFLINT_FAILURE_LEVEL` | `error`                  | Nível do gate: `error`, `warning`, `notice`, `none`                                              |
| `TFLINT_INIT`          | `false`                  | `true` baixa os plugins que a config pede e a imagem não tem                                     |

### Checkov

| Variável                    | Default         | Descrição                                                                                                                                                  |
| --------------------------- | --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `CHECKOV_FAIL_ON_FINDINGS`  | `true`          | `false` desliga o gate: os achados são relatados e nunca bloqueiam                                                                                         |
| `CKV_CHECK`                 | vazio           | Roda só estes checks, separados por vírgula                                                                                                                |
| `CKV_SKIP_CHECK`            | vazio           | Pula estes checks, separados por vírgula                                                                                                                   |
| `CKV_FRAMEWORK`             | formatos de IaC | Frameworks a verificar. Default: `terraform`, `terraform_json`, `terraform_plan`, `cloudformation`, `kubernetes`, `ansible`, `arm`, `bicep` e `serverless` |
| `DOWNLOAD_EXTERNAL_MODULES` | `false`         | `true` baixa os módulos remotos e verifica o código deles                                                                                                  |
| `CHECKOV_SKIP_DOWNLOAD`     | `true`          | `false` consulta a API da Prisma Cloud para obter o link da documentação de cada check                                                                     |

O Checkov também lê o `.checkov.yaml` da raiz do projeto.

### Conftest

| Variável                | Default                  | Descrição                                                                      |
| ----------------------- | ------------------------ | ------------------------------------------------------------------------------ |
| `CONFTEST_POLICY`       | vazio                    | Arquivos ou diretórios de políticas, separados por vírgula; igual a `--policy` |
| `CONFTEST_DATA`         | vazio                    | Arquivos ou diretórios de dados para as políticas, separados por vírgula       |
| `CONFTEST_NAMESPACE`    | todos                    | Pacotes Rego a avaliar, separados por vírgula                                  |
| `CONFTEST_FILES`        | arquivos `.tf` e `.tofu` | Arquivos que as políticas recebem, em padrões separados por vírgula            |
| `CONFTEST_COMBINE`      | `false`                  | `true` entrega todos os arquivos de uma vez para a política                    |
| `CONFTEST_FAIL_ON_WARN` | `false`                  | `true` faz as regras `warn` bloquearem também                                  |

### Webhook e relatórios

| Variável                | Default    | Descrição                                                                                            |
| ----------------------- | ---------- | ---------------------------------------------------------------------------------------------------- |
| `REPORT_DIR`            | `/reports` | Diretório dos relatórios                                                                             |
| `REPORT_URL`            | vazio      | URLs separadas por vírgula; sem ela nada é enviado                                                   |
| `REPORT_TOKEN`          | vazio      | Token Bearer                                                                                         |
| `REPORT_HEADERS`        | vazio      | Headers extras, um por linha                                                                         |
| `REPORT_METHOD`         | `POST`     | Método HTTP                                                                                          |
| `REPORT_TIMEOUT`        | `120`      | Segundos permitidos para cada envio                                                                  |
| `REPORT_FAIL_ON_ERROR`  | `false`    | `true` derruba o pipeline se o envio falhar                                                          |
| `REPORT_SEND_EACH_SCAN` | `true`     | `false` impede o envio pelos comandos de uma ferramenta; `full-scan` e `conftest-scan` sempre enviam |

### Identidade da imagem e cores do log

`ARK_IMAGE_TAG` e `ARK_IMAGE_DIGEST` registram no relatório a tag e o digest exatos em uso, que só quem chama conhece.
As cores ficam ligadas em terminal e em CI. Com `docker run` dentro de um job, passe `-e FORCE_COLOR=1`; `NO_COLOR=1`
desliga.

---

## Failure gates

| Ferramenta | Bloqueia com                | Ajuste com                                   |
| ---------- | --------------------------- | -------------------------------------------- |
| Trivy      | `HIGH` e `CRITICAL`         | `TRIVY_SEVERITY_FAIL`                        |
| TFLint     | `error`                     | `TFLINT_FAILURE_LEVEL`                       |
| Checkov    | qualquer check que falhar   | `CKV_SKIP_CHECK`, `CHECKOV_FAIL_ON_FINDINGS` |
| Conftest   | regras `deny` e `violation` | `CONFTEST_FAIL_ON_WARN`                      |

O Checkov só informa severidade para clientes da Prisma Cloud, então o gate dele não pode ser por severidade. O que não
bloqueia continua no log e no relatório.

### Códigos de saída

Todas as ferramentas rodam até o fim, mesmo quando uma anterior achou algo ou falhou. Só então o `ark-tools` decide o
código de saída:

| Código | Significado                                                                   |
| ------ | ----------------------------------------------------------------------------- |
| `0`    | Nada bloqueou, ou o que falhou está definido para não derrubar o pipeline     |
| `1`    | Um gate bloqueou: há achados                                                  |
| `2`    | Erro: uma ferramenta falhou, um arquivo não pôde ser lido ou o uso é inválido |

| Para                                      | Defina                                  |
| ----------------------------------------- | --------------------------------------- |
| Só relatar, seja qual for o resultado     | `ARK_EXIT_CODE=0`                       |
| Não derrubar por uma ferramenta           | `CHECKOV_EXIT_CODE=0`                   |
| Derrubar só por uma ferramenta            | `ARK_EXIT_CODE=0` e `TRIVY_EXIT_CODE=1` |
| Usar outro código quando um gate bloqueia | `ARK_EXIT_CODE=10`                      |

- **Código OpenTofu ou Terraform que não pode ser lido ou interpretado é erro (`2`)**, mesmo quando a própria ferramenta o ignora e sai com
  sucesso, como fazem o Trivy e o Checkov. O relatório lista cada um em `errors`.
- O `2` prevalece sobre qualquer gate, porque o scan ficou incompleto. Entre gates, vale o maior código.
- Com `0` nada fica escondido: o log mostra a falha e avisa que ela não derruba o pipeline. Isso inclui **ferramenta que
  não conseguiu rodar**, destacada como `EXECUTION FAILED`, em vermelho, e com `scan_status: "failed"` no relatório.
- Mesmo com `0`, uso inválido sai com `2`, assim como falha de envio com `REPORT_FAIL_ON_ERROR=true`.

---

## Aceitar um achado

O melhor lugar é um comentário ao lado do código, que funciona também em arquivos `.tofu`:

```hcl
resource "aws_security_group" "ssh" {
  #checkov:skip=CKV_AWS_24:acessível só pela VPN

  ingress {
    from_port = 22
    to_port   = 22
    protocol  = "tcp"
    #trivy:ignore:AWS-0107
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "web" {
  # tflint-ignore: aws_instance_invalid_type
  instance_type = "t3.gigantic"
}
```

Para o projeto inteiro: `.trivyignore` (um ID por linha), `.tflint.hcl` (`rule "<nome>" { enabled = false }`) e
`.checkov.yaml` ou `CKV_SKIP_CHECK`.

---

## Adotar em um projeto existente

O Checkov bloqueia com qualquer check que falhe, então a primeira execução em um projeto existente quase certamente vai
falhar. Um caminho para começar:

1. Rode com `ARK_EXIT_CODE=0` e leia o relatório.
2. Deixe as outras ferramentas bloquearem e o Checkov só relatar: tire `ARK_EXIT_CODE` e defina `CHECKOV_EXIT_CODE=0`.
3. Corrija ou aceite os achados do Checkov e tire `CHECKOV_EXIT_CODE`.

`CHECKOV_FAIL_ON_FINDINGS=false` também deixa o Checkov só relatando, mas ainda sai com `2` se ele não conseguir rodar.

---

## Módulos remotos

O código de um módulo que vem de um registry ou do git não está no projeto. Quando ele não pode ser lido, o scan segue
sem ele, e o relatório diz isso em `warnings`. Para verificá-lo também:

- rode `tofu init -backend=false` antes do scan: as ferramentas usam a cópia em `.terraform/modules`; ou
- defina `DOWNLOAD_EXTERNAL_MODULES=true` para o Checkov. O Trivy já tenta baixá-los.

---

## Relatórios

O `full-scan` grava em `REPORT_DIR`:

| Arquivo                                                             | Conteúdo                                                                    |
| ------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| `ark-iac-report.json`                                               | **Achados de todas as ferramentas no mesmo formato** (`ark-iac-report` 1.0) |
| `full-scan-report.json`                                             | Envelope `ark-report-tools` 1.4, o que é enviado para `REPORT_URL`          |
| `trivy-config.json`, `tflint.json`, `checkov.json`, `conftest.json` | Saída de cada ferramenta                                                    |

Os comandos de uma ferramenta só gravam `ark-iac-report-<comando>.json` e `ark-report-<comando>.json`.

### `ark-iac-report`: os achados

Feito para ser lido por uma pessoa, um painel ou um script sem conhecer o formato de cada ferramenta. Schema:
[`schemas/ark-iac-report.schema.v1.0.json`](schemas/ark-iac-report.schema.v1.0.json).

```json
{
  "schema": "ark-iac-report",
  "version": "1.0",
  "command": "full-scan",
  "target": "/workspace",
  "scan_status": "success",
  "exit_code": 1,
  "steps": [
    {
      "name": "config_scan",
      "tool": "trivy",
      "tool_version": "0.77.0",
      "scan_status": "success",
      "gate": "failed",
      "findings": 3,
      "exit_code": 1
    }
  ],
  "opentofu": { "converted_files": ["main.tofu"], "ignored_files": [] },
  "summary": {
    "findings": 12,
    "blocking": 12,
    "by_tool": { "trivy": { "findings": 3, "blocking": 3, "by_severity": { "HIGH": 3 } } }
  },
  "errors": [],
  "warnings": [],
  "findings": [
    {
      "tool": "trivy",
      "rule_id": "AWS-0107",
      "severity": "HIGH",
      "blocking": true,
      "title": "Security groups should not allow unrestricted ingress to SSH or RDP from any IP address.",
      "message": "Security group rule allows unrestricted ingress from any IP address.",
      "resolution": "Set a more restrictive CIDR range",
      "file": "main.tofu",
      "start_line": 21,
      "end_line": 21,
      "resource": "aws_security_group.ssh",
      "url": "https://avd.aquasec.com/misconfig/aws-0107"
    }
  ]
}
```

- `scan_status: "failed"` significa que a lista pode estar incompleta: veja `errors`.
- `warnings` traz o que ficou de fora sem derrubar o scan, ex.: um módulo que não foi baixado, ou um alvo sem nenhum
  arquivo `.tf` ou `.tofu`, o que costuma ser um caminho errado.
- `severity` é a que a ferramenta deu, sem conversão entre escalas, e `null` no Checkov. Para saber o que parou o
  pipeline, use `blocking`.

```bash
# O que bloqueia, um por linha
jq -r '.findings[] | select(.blocking) | "\(.file):\(.start_line) \(.rule_id) \(.message)"' scan-reports/ark-iac-report.json
```

### `ark-report-tools`: o envelope

É o mesmo envelope do security-scanner, então um backend que já o recebe pode receber esta imagem também: diferencie pelo
`image_family` (`iac-scanner`). Ele traz a saída original de cada ferramenta em `results` e o `ark-iac-report` acima em
`iac_report`. Schema:
[`schemas/ark-report-tools.schema.v1.4.json`](schemas/ark-report-tools.schema.v1.4.json).

> O envelope não tem um comando próprio para o Conftest: nele, o `conftest-scan` aparece como um `full-scan` com as outras
> três etapas puladas. O comando real está em `iac_report.command`.

---

## Webhook de envio de relatórios

Com `REPORT_URL` definida, todo comando de scan envia o envelope quando termina, inclusive quando um gate bloqueia ou uma
ferramenta falha. A requisição leva o header `X-Ark-Payload: report`.

```bash
docker run --rm \
  -v "$PWD":/workspace:ro \
  -e REPORT_URL="https://hub.example.com/api/reports" \
  -e REPORT_TOKEN \
  ghcr.io/tooark/iac-scanner:latest full-scan
```

---

## Acesso à rede

A imagem funciona sem rede (`docker run --network none`). Com rede, isto é o que sai:

| Quem     | O quê                                                    | Desligue com                                                                  |
| -------- | -------------------------------------------------------- | ----------------------------------------------------------------------------- |
| Trivy    | Baixa as regras mais novas; sem rede, usa as que já traz | `TRIVY_SKIP_CHECK_UPDATE=true`                                                |
| Trivy    | Tenta baixar os módulos remotos                          | rode `tofu init -backend=false` antes                                         |
| TFLint   | Nada                                                     | só liga com `TFLINT_INIT=true`                                                |
| Checkov  | Nada. Nunca envia resultados para a Prisma Cloud         | só liga com `CHECKOV_SKIP_DOWNLOAD=false` ou `DOWNLOAD_EXTERNAL_MODULES=true` |
| Conftest | Nada                                                     | —                                                                             |

O envio de dados de uso e a consulta de versão nova das ferramentas ficam desligados.

---

## Limites conhecidos

- **Só arquivo de OpenTofu e Terraform que não pode ser interpretado é erro.** Outros formatos nunca derrubam o scan,
  porque o arquivo pode nem ser IaC, como um modelo de política IAM lido com `templatefile`: um JSON que o Checkov não
  consegue interpretar vai para `warnings`, e Trivy e Checkov ignoram em silêncio YAML malformado, como um manifesto do
  Kubernetes.
- Em arquivos `.tf.json`, o Trivy não lê blocos aninhados escritos como lista (`"ingress": [{ ... }]`) e pode deixar
  passar um problema ali. O Checkov lê.
- O `for_each` em provider, que só o OpenTofu tem, quebra a regra `terraform_required_providers` do TFLint: desligue essa
  regra no `.tflint.hcl`.
- Um `.tflint.hcl` que pede plugin ou versão que não está na imagem precisa de `TFLINT_INIT=true`. O comando `version`
  mostra as versões das regras de AWS, Azure e Google que estão.
- As versões das quatro ferramentas são fixas, mas não as das dependências Python do Checkov: dois builds da mesma versão
  da imagem podem diferir nelas.

---

## Pipelines

### GitHub Actions

```yaml
name: IaC Scan
on: [push, pull_request]

jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: IaC scan
        run: |
          mkdir -p scan-reports && chmod 777 scan-reports # o container roda com o uid 1000
          docker run --rm \
            -v "$PWD:/workspace:ro" \
            -v "$PWD/scan-reports:/reports" \
            -e FORCE_COLOR=1 \
            -e GITHUB_ACTIONS -e GITHUB_REF_NAME -e GITHUB_SHA \
            -e GITHUB_REPOSITORY -e GITHUB_ACTOR \
            -e GITHUB_RUN_ID -e GITHUB_JOB -e GITHUB_SERVER_URL \
            ghcr.io/tooark/iac-scanner:1 full-scan
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: iac-reports
          path: scan-reports/
```

### GitLab CI

```yaml
iac_scan:
  stage: test
  image: ghcr.io/tooark/iac-scanner:1
  variables:
    REPORT_DIR: "$CI_PROJECT_DIR/scan-reports"
  script:
    - ark-tools full-scan
  artifacts:
    when: always
    paths:
      - scan-reports/
```

Exemplos completos, com todas as variáveis e seus defaults:

- Local: [samples/iac-scanner-local.sh](../samples/iac-scanner-local.sh)
- GitHub Actions: [samples/iac-scanner-github-actions.yml](../samples/iac-scanner-github-actions.yml)
- GitLab CI: [samples/iac-scanner-gitlab-ci.yml](../samples/iac-scanner-gitlab-ci.yml)

---

## Testes

```bash
# Testes unitários, com as ferramentas simuladas (bash e jq)
./tests/run-tests.sh

# Smoke test, com as ferramentas reais da imagem (sem rede)
docker run --rm --network none --user app --entrypoint bash \
  -v "$PWD/tests:/tests:ro" iac-scanner:latest /tests/run-smoke.sh
```

O CI roda os dois na imagem que acabou de montar, antes de publicar. O smoke test confere, com as ferramentas reais, que
um problema bloqueia, código limpo passa, `.tofu` dá o mesmo resultado que `.tf`, arquivo ilegível sai com `2` e os
relatórios seguem os schemas.

As funções em comum com o security-scanner são cópias, porque cada imagem é montada a partir do próprio diretório. Para
mudar uma, mude as duas: `python3 -m unittest discover -s script/tests` falha quando elas diferem.

---

## Build local

```bash
./script/build-and-run-local.sh build iac-scanner
```

As versões vêm do [`versions.env`](../versions.env).

---

## Documentação oficial

- [Trivy](https://trivy.dev/docs/latest/guide/) · [notas de lançamento](https://github.com/aquasecurity/trivy/releases)
- [TFLint](https://github.com/terraform-linters/tflint) · [notas de lançamento](https://github.com/terraform-linters/tflint/releases)
- [Checkov](https://www.checkov.io/) · [notas de lançamento](https://github.com/bridgecrewio/checkov/releases)
- [Conftest](https://www.conftest.dev/) · [notas de lançamento](https://github.com/open-policy-agent/conftest/releases)

---

## Licença

Os arquivos deste repositório são MIT: ver `LICENSE` na raiz. As ferramentas mantêm as próprias licenças, que estão na
imagem, em `/usr/share/doc/ark-tools/licenses`:

| Ferramenta               | Licença                                              |
| ------------------------ | ---------------------------------------------------- |
| Trivy, Checkov, Conftest | Apache-2.0                                           |
| TFLint                   | MPL-2.0, com partes vindas do Terraform sob BUSL-1.1 |
| Regras do TFLint         | MPL-2.0                                              |

A BUSL-1.1 permite usar o TFLint para verificar o seu código, inclusive em uso comercial. O que ela não permite é
oferecer um produto pago que concorra com os do licenciante do Terraform (a IBM, dona da HashiCorp).
