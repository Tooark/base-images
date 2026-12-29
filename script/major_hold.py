"""
Trava de major: uma major nova só entra em versions.env HOLD_DAYS dias depois de
lançada. Enquanto isso, a ferramenta continua recebendo minor e patch da major
em uso.

A comparação é sempre contra a major que está em versions.env, e o prazo conta do
lançamento da PRIMEIRA versão da major: uma 3.0.1 no dia seguinte à 3.0.0 não
passa como patch nem reinicia a contagem.
"""

import re
from datetime import date, timedelta

HOLD_DAYS = 21

# Prazo próprio por ferramenta, em dias. 0 libera a major na hora; um valor alto
# segura uma major que a avaliação mostrou que quebra as imagens.
# Ex.: "BETTERLEAKS_VERSION": 60
HOLD_DAYS_BY_TOOL = {
    # Sobe a major quase toda semana, sem relação com quebra. Com a trava, as imagens
    # ficariam sempre atrasadas, inclusive em correções de segurança.
    "GCLOUD_VERSION": 0,
}

# Nome e página de versões de cada ferramenta, para os avisos.
TOOLS = {
    "AWSCLI_VERSION": ("AWS CLI", "https://raw.githubusercontent.com/aws/aws-cli/v2/CHANGELOG.rst"),
    "BETTERLEAKS_VERSION": ("Betterleaks", "https://github.com/betterleaks/betterleaks/releases"),
    "CHECKOV_VERSION": ("Checkov", "https://pypi.org/project/checkov/#history"),
    "CONFTEST_VERSION": ("Conftest", "https://github.com/open-policy-agent/conftest/releases"),
    "DOCKER_BUILDX_VERSION": ("Docker Buildx", "https://github.com/docker/buildx/releases"),
    "DOCKER_VERSION": ("Docker CLI", "https://docs.docker.com/engine/release-notes/"),
    "GCLOUD_VERSION": ("Google Cloud SDK", "https://cloud.google.com/sdk/docs/release-notes"),
    "HADOLINT_VERSION": ("Hadolint", "https://github.com/hadolint/hadolint/releases"),
    "KUBECTL_VERSION": ("kubectl", "https://kubernetes.io/releases/"),
    "OPENTOFU_VERSION": ("OpenTofu", "https://github.com/opentofu/opentofu/releases"),
    "SONAR_CLI_VERSION": ("Sonar Scanner CLI", "https://github.com/SonarSource/sonar-scanner-cli/releases"),
    "TFLINT_RULESET_AWS_VERSION": ("TFLint ruleset AWS", "https://github.com/terraform-linters/tflint-ruleset-aws/releases"),
    "TFLINT_RULESET_AZURE_VERSION": ("TFLint ruleset Azure", "https://github.com/terraform-linters/tflint-ruleset-azurerm/releases"),
    "TFLINT_RULESET_GOOGLE_VERSION": ("TFLint ruleset Google", "https://github.com/terraform-linters/tflint-ruleset-google/releases"),
    "TFLINT_VERSION": ("TFLint", "https://github.com/terraform-linters/tflint/releases"),
    "TRIVY_VERSION": ("Trivy", "https://github.com/aquasecurity/trivy/releases"),
}


def version_key(version):
  """
  Converte uma versão estável em tupla comparável. Aceita três ou mais números
  (o Sonar Scanner usa quatro).

  Args:
    version (str): A versão, sem o prefixo "v".

  Returns:
    tuple: Os números da versão, ou None se não for uma versão estável.
  """

  if not re.fullmatch(r"\d+(?:\.\d+){2,}", version or ""):
    return None

  return tuple(int(part) for part in version.split("."))


def is_new_major(current, latest):
  """Indica se latest é de uma major acima da que está em versions.env."""
  current_key, latest_key = version_key(current), version_key(latest)

  return bool(current_key and latest_key and latest_key[0] > current_key[0])


def read_versions_env(path="versions.env"):
  """Lê versions.env e retorna um dicionário chave -> versão."""
  with open(path, "r", encoding="utf-8") as f:
    return dict(re.findall(r"(?m)^([A-Z0-9_]+)=(.*?)\s*$", f.read()))


def apply_hold(key, current, latest, history, today=None):
  """
  Escolhe a versão que pode entrar agora e lista as majors em espera.

  Args:
    key (str): A chave em versions.env (define o prazo).
    current (str): A versão em versions.env.
    latest (str): A versão estável mais recente, de uma major acima da atual.
    history (dict): Versões publicadas -> data de lançamento (date), ou None quando desconhecida.
    today (date, opcional): A data de referência.

  Returns:
    tuple: (versão a usar, lista de majors em espera). Major sem data de lançamento conhecida fica em
      espera: não dá para afirmar que o prazo passou.
  """

  today = today or date.today()
  hold = timedelta(days=HOLD_DAYS_BY_TOOL.get(key, HOLD_DAYS))
  current_key, latest_key = version_key(current), version_key(latest)

  # Ignora versões acima da que o projeto anuncia como estável (ex.: release retirada).
  versions = {version_key(v): v for v in [*history, latest] if version_key(v) and version_key(v) <= latest_key}
  allowed_major = current_key[0]
  waiting = []

  for major in sorted({k[0] for k in versions if k[0] > current_key[0]}):
    in_major = [k for k in versions if k[0] == major]
    dates = [history[versions[k]] for k in in_major if history.get(versions[k])]
    released = min(dates) if dates else None

    if hold <= timedelta(0) or (released and today - released >= hold):
      allowed_major = major
      continue

    waiting.append({
        "major": major,
        "latest": versions[max(in_major)],
        "released": released.isoformat() if released else None,
        "allowed_on": (released + hold).isoformat() if released else None,
    })

  # Uma major mais nova já liberada torna irrelevante a espera das anteriores.
  waiting = [item for item in waiting if item["major"] > allowed_major]
  candidates = [k for k in versions if k[0] == allowed_major and k > current_key]

  return (versions[max(candidates)] if candidates else current), waiting
