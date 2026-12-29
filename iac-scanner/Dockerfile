# syntax=docker/dockerfile:1

# Argumento para definir a imagem base
ARG BASE_IMAGE=debian:13-slim

# Versão da imagem composta (override via --build-arg)
ARG IAC_SCANNER_VERSION=1.0.0

# Versões das ferramentas integradas (override via --build-arg)
ARG TRIVY_VERSION=0.77.0
ARG TFLINT_VERSION=0.66.0
ARG TFLINT_RULESET_AWS_VERSION=0.50.0
ARG TFLINT_RULESET_AZURE_VERSION=0.33.0
ARG TFLINT_RULESET_GOOGLE_VERSION=0.41.0
ARG CHECKOV_VERSION=3.4.20
ARG CONFTEST_VERSION=0.71.1

############################
# Stage 1: trivy           #
############################
FROM ghcr.io/aquasecurity/trivy:${TRIVY_VERSION} AS trivy_src

############################
# Stage 2: tflint          #
############################
FROM ghcr.io/terraform-linters/tflint:v${TFLINT_VERSION} AS tflint_src

############################
# Stage 3: conftest        #
############################
FROM openpolicyagent/conftest:v${CONFTEST_VERSION} AS conftest_src

############################
# Stage 4: build / install #
############################
# Mesma base do runtime: o venv do Checkov só funciona com o Python em que foi criado
FROM ${BASE_IMAGE} AS builder

# Argumentos para multi-arquitetura
ARG TARGETARCH

# Re-declara ARGs necessários neste stage
ARG TRIVY_VERSION
ARG TFLINT_VERSION
ARG TFLINT_RULESET_AWS_VERSION
ARG TFLINT_RULESET_AZURE_VERSION
ARG TFLINT_RULESET_GOOGLE_VERSION
ARG CHECKOV_VERSION
ARG CONFTEST_VERSION

# Garante shell mais estrita
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# Instala dependências mínimas
# hadolint ignore=DL3008
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl unzip python3 python3-venv

# Baixa as regras de AWS, Azure e Google do TFLint e confere o checksum publicado na release.
# O link com o caminho <source>/<versão> atende também a um .tflint.hcl que fixe
# exatamente a versão da imagem. As regras da linguagem Terraform já vêm no TFLint.
WORKDIR /build
RUN for plugin in "aws:${TFLINT_RULESET_AWS_VERSION}" "azurerm:${TFLINT_RULESET_AZURE_VERSION}" "google:${TFLINT_RULESET_GOOGLE_VERSION}"; do \
      name="tflint-ruleset-${plugin%%:*}"; \
      version="${plugin##*:}"; \
      file="${name}_linux_${TARGETARCH}.zip"; \
      url="https://github.com/terraform-linters/${name}/releases/download/v${version}"; \
      mkdir -p "/opt/tflint/plugins/github.com/terraform-linters/${name}/${version}"; \
      curl -fsSL --fail-early --retry 3 -O "${url}/${file}" -o "${name}.sums" "${url}/checksums.txt"; \
      grep " ${file}\$" "${name}.sums" | sha256sum -c -; \
      unzip -q "${file}" -d /opt/tflint/plugins; \
      chmod 0755 "/opt/tflint/plugins/${name}"; \
      ln -s "/opt/tflint/plugins/${name}" "/opt/tflint/plugins/github.com/terraform-linters/${name}/${version}/${name}"; \
    done

# Instala o Checkov em um venv próprio. O pip só serve para instalar e não vai para a imagem
RUN python3 -m venv /opt/checkov \
 && /opt/checkov/bin/pip install --no-cache-dir --only-binary=:all: "checkov==${CHECKOV_VERSION}" \
 && /opt/checkov/bin/pip uninstall -y pip

# Guarda as licenças das ferramentas redistribuídas (as do Checkov e das dependências
# dele já ficam no venv, em *.dist-info)
WORKDIR /licenses
RUN raw="https://raw.githubusercontent.com" \
 && curl -fsSL --fail-early --retry 3 \
      -o trivy-LICENSE "${raw}/aquasecurity/trivy/v${TRIVY_VERSION}/LICENSE" \
      -o tflint-LICENSE "${raw}/terraform-linters/tflint/v${TFLINT_VERSION}/LICENSE" \
      -o tflint-LICENSE-BUSL "${raw}/terraform-linters/tflint/v${TFLINT_VERSION}/LICENSE-BUSL" \
      -o tflint-ruleset-aws-LICENSE "${raw}/terraform-linters/tflint-ruleset-aws/v${TFLINT_RULESET_AWS_VERSION}/LICENSE" \
      -o tflint-ruleset-azurerm-LICENSE "${raw}/terraform-linters/tflint-ruleset-azurerm/v${TFLINT_RULESET_AZURE_VERSION}/LICENSE" \
      -o tflint-ruleset-google-LICENSE "${raw}/terraform-linters/tflint-ruleset-google/v${TFLINT_RULESET_GOOGLE_VERSION}/LICENSE" \
      -o conftest-LICENSE "${raw}/open-policy-agent/conftest/v${CONFTEST_VERSION}/LICENSE" \
      -o checkov-LICENSE "${raw}/bridgecrewio/checkov/${CHECKOV_VERSION}/LICENSE"

############################
# Stage 5: runtime minimal #
############################
# Imagem base de runtime
FROM ${BASE_IMAGE} AS runtime

# Re-declara ARGs necessários no escopo do stage final
ARG IAC_SCANNER_VERSION
ARG TRIVY_VERSION
ARG TFLINT_VERSION
ARG TFLINT_RULESET_AWS_VERSION
ARG TFLINT_RULESET_AZURE_VERSION
ARG TFLINT_RULESET_GOOGLE_VERSION
ARG CHECKOV_VERSION
ARG CONFTEST_VERSION

# Metadados da imagem (OCI)
# licenses cobre o que é deste repositório; as ferramentas têm as próprias licenças, em
# /usr/share/doc/ark-tools/licenses
LABEL org.opencontainers.image.title="iac-scanner" \
  org.opencontainers.image.description="IaC scanner for OpenTofu and Terraform with Trivy, TFLint, Checkov and Conftest for Linux/amd64 and Linux/arm64" \
  org.opencontainers.image.vendor="Tooark" \
  org.opencontainers.image.licenses="MIT" \
  org.opencontainers.image.version="${IAC_SCANNER_VERSION}" \
  org.opencontainers.image.source="https://github.com/Tooark/base-images/tree/main/iac-scanner" \
  io.tooark.trivy.version="${TRIVY_VERSION}" \
  io.tooark.tflint.version="${TFLINT_VERSION}" \
  io.tooark.tflint.ruleset.aws.version="${TFLINT_RULESET_AWS_VERSION}" \
  io.tooark.tflint.ruleset.azurerm.version="${TFLINT_RULESET_AZURE_VERSION}" \
  io.tooark.tflint.ruleset.google.version="${TFLINT_RULESET_GOOGLE_VERSION}" \
  io.tooark.checkov.version="${CHECKOV_VERSION}" \
  io.tooark.conftest.version="${CONFTEST_VERSION}"

# Garante shell mais estrita
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Instala dependências mínimas
# hadolint ignore=DL3008
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates bash jq git curl gosu python3 \
 && update-ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# Copia binários oficiais para o runtime Debian
COPY --from=trivy_src    --chmod=0755 /usr/local/bin/trivy /usr/local/bin/trivy
COPY --from=tflint_src   --chmod=0755 /usr/local/bin/tflint /usr/local/bin/tflint
COPY --from=conftest_src --chmod=0755 /usr/local/bin/conftest /usr/local/bin/conftest
COPY --from=builder /opt/tflint /opt/tflint
COPY --from=builder /opt/checkov /opt/checkov
COPY --from=builder /licenses /usr/share/doc/ark-tools/licenses

# Copia o wrapper CLI, a config default do TFLint e o entrypoint
COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY --chmod=0755 ark-tools.sh /usr/local/bin/ark-tools
COPY tflint.hcl /usr/local/share/ark-tools/tflint.hcl

# Copia os JSON Schemas dos relatórios (referência local)
COPY schemas/ /usr/local/share/ark-tools/

# Remove CR e BOM do wrapper e do entrypoint (proteção contra arquivos vindos de Windows)
RUN sed -i -e '1s/^\xEF\xBB\xBF//' -e 's/\r$//' /usr/local/bin/ark-tools /usr/local/bin/docker-entrypoint.sh

# Cria usuário não-root, prepara diretórios e registra versões. O ark-tools lê deste
# arquivo a versão que vai para o relatório, e o comando confere que cada binário roda
RUN ln -s /opt/checkov/bin/checkov /usr/local/bin/checkov \
 && useradd -m -s /bin/bash app \
 && mkdir -p /home/app/.cache/trivy /workspace /reports \
 && chown -R app:app /home/app /workspace /reports \
 && export TFLINT_DISABLE_VERSION_CHECK=1 \
 && { echo "trivy: $(trivy --version | sed -n 's/^Version: //p')" \
 &&   echo "tflint: $(tflint --version | sed -n 's/^TFLint version //p')" \
 &&   echo "tflint-ruleset-aws: ${TFLINT_RULESET_AWS_VERSION}" \
 &&   echo "tflint-ruleset-azurerm: ${TFLINT_RULESET_AZURE_VERSION}" \
 &&   echo "tflint-ruleset-google: ${TFLINT_RULESET_GOOGLE_VERSION}" \
 &&   echo "checkov: $(checkov --version)" \
 &&   echo "conftest: $(conftest --version | sed -n 's/^Conftest: v\{0,1\}//p')" \
 &&   (. /etc/os-release && echo "base: ${PRETTY_NAME}"); } > /etc/ark-tools-versions \
 && test "$(grep -cE '^(trivy|tflint|checkov|conftest): [0-9]' /etc/ark-tools-versions)" = 4

# Desabilita healthcheck (imagem de CLI, não é serviço)
HEALTHCHECK NONE

# Diretório de trabalho default = /workspace
WORKDIR /workspace

# Variáveis de ambiente padrão
# ARK_IMAGE_NAME/ARK_IMAGE_VERSION identificam a imagem que executa o scan e
# alimentam o campo "image" dos relatórios. ARK_IMAGE_TAG e ARK_IMAGE_DIGEST só o
# chamador conhece: passe via -e para registrar a tag/digest exatos da execução.
# LANG/LC_ALL=C.UTF-8 garante que nomes de arquivo e conteúdo com acento sejam
# tratados como UTF-8 pelo bash/coreutils do wrapper e pelas ferramentas.
# TRIVY_DISABLE_TELEMETRY, TRIVY_SKIP_VERSION_CHECK e TFLINT_DISABLE_VERSION_CHECK
# evitam o envio de dados de uso e a consulta à versão mais nova a cada scan (as
# versões são fixadas na imagem).
ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    ARK_IMAGE_FAMILY=iac-scanner \
    ARK_IMAGE_NAME=ghcr.io/tooark/iac-scanner \
    ARK_IMAGE_VERSION=${IAC_SCANNER_VERSION} \
    ARK_RUNTIME_USER=app \
    ARK_ENTRYPOINT_CMD=/usr/local/bin/ark-tools \
    TRIVY_CACHE_DIR=/home/app/.cache/trivy \
    TRIVY_DISABLE_TELEMETRY=true \
    TRIVY_SKIP_VERSION_CHECK=true \
    TFLINT_PLUGIN_DIR=/opt/tflint/plugins \
    TFLINT_DISABLE_VERSION_CHECK=1 \
    REPORT_DIR=/reports \
    ARK_REPORT_SCHEMA=/usr/local/share/ark-tools/ark-report-tools.schema.v1.4.json \
    ARK_IAC_REPORT_SCHEMA=/usr/local/share/ark-tools/ark-iac-report.schema.v1.0.json

# Entrypoint faz o drop de privilégios para 'app' via gosu em runtime.
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]

# CMD default (mostra help se não passar nada)
CMD ["help"]
