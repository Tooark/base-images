import json
import re
import urllib.request
from datetime import date
from email.utils import parsedate_to_datetime

from major_hold import apply_hold, is_new_major, read_versions_env, version_key


def fetch_text(url, accept=None, agent=None, headers=None, timeout=30):
  """
  Função para buscar o conteúdo de uma URL como texto.

  Args:
    url (str): A URL a ser buscada.
    headers (dict, opcional): Cabeçalhos HTTP adicionais a serem enviados na requisição.

  Returns:
    str: O conteúdo da resposta como texto.
  """

  head = headers or {"User-Agent": "tooark-version-bot"}

  if accept:
    head["Accept"] = accept
  if agent:
    head["User-Agent"] = agent

  req = urllib.request.Request(url, headers=head)

  with urllib.request.urlopen(req, timeout=timeout) as resp:
    return resp.read().decode("utf-8")


versions = {}

# AWS CLI v2 (changelog oficial)
aws_changelog = fetch_text("https://raw.githubusercontent.com/aws/aws-cli/v2/CHANGELOG.rst")
m = re.search(r"(?m)^(\d+\.\d+\.\d+)\s*$", aws_changelog)

if not m:
  raise RuntimeError("Could not parse AWSCLI_VERSION from changelog")

versions["AWSCLI_VERSION"] = m.group(1)

# Google Cloud SDK (canal rapid em JSON oficial)
gcloud_components = json.loads(fetch_text("https://dl.google.com/dl/cloudsdk/channels/rapid/components-2.json"))
gcloud_version = gcloud_components.get("version")

if not gcloud_version:
  raise RuntimeError("Could not parse GCLOUD_VERSION from components-2.json")

versions["GCLOUD_VERSION"] = gcloud_version

# Kubernetes kubectl (release estável oficial)
stable_k8s = fetch_text("https://dl.k8s.io/release/stable.txt").strip()
versions["KUBECTL_VERSION"] = stable_k8s.lstrip("v")

# OpenTofu (GitHub Releases - latest stable)
response = fetch_text("https://api.github.com/repos/opentofu/opentofu/releases/latest", "application/vnd.github+json")
opentofu_release = json.loads(response)
opentofu_tag = opentofu_release.get("tag_name", "").lstrip("v")

if not opentofu_tag:
  raise RuntimeError("Could not parse OPENTOFU_VERSION from OpenTofu releases")

versions["OPENTOFU_VERSION"] = opentofu_tag

# Sonar Scanner CLI (GitHub Releases - latest stable)
response = fetch_text("https://api.github.com/repos/SonarSource/sonar-scanner-cli/releases/latest", "application/vnd.github+json")
sonar_release = json.loads(response)
sonar_tag = sonar_release.get("tag_name", "").lstrip("v")

if not sonar_tag:
  raise RuntimeError("Could not parse SONAR_CLI_VERSION from Sonar Scanner releases")

versions["SONAR_CLI_VERSION"] = sonar_tag

# Docker CLI (Release notes page - latest stable)
docker_docs = fetch_text("https://docs.docker.com/engine/release-notes/")

# Find the TableOfContents element
toc_match = re.search(r'<div\s+id=TableOfContents[^>]*>.*?</div>\s*</div>', docker_docs, re.DOTALL)

if not toc_match:
  raise RuntimeError("Could not find TableOfContents element in Docker release notes")

toc_content = toc_match.group(0)

# Extract all links text from <a> tags within the TOC
# Pattern: <a ...>VERSION_TEXT</a> where VERSION_TEXT is like 29.4.3
links_pattern = r'<a[^>]*>(\d+\.\d+\.\d+)</a>'
versions_found = re.findall(links_pattern, toc_content)

if not versions_found:
  raise RuntimeError("Could not find version links in TableOfContents")

# Get the first version (latest)
versions["DOCKER_VERSION"] = versions_found[0]

# Docker Buildx plugin (GitHub Releases - latest stable)
response=fetch_text("https://api.github.com/repos/docker/buildx/releases/latest", "application/vnd.github+json")
docker_buildx_release = json.loads(response)
docker_buildx_tag = docker_buildx_release.get("tag_name", "").lstrip("v")

if not docker_buildx_tag:
  raise RuntimeError("Could not parse DOCKER_BUILDX_VERSION from Docker Buildx releases")

versions["DOCKER_BUILDX_VERSION"] = docker_buildx_tag

# Trivy (GitHub Releases - latest stable)
response = fetch_text("https://api.github.com/repos/aquasecurity/trivy/releases/latest", "application/vnd.github+json")
trivy_release = json.loads(response)
versions["TRIVY_VERSION"] = trivy_release["tag_name"].lstrip("v")

# Hadolint (GitHub Releases - latest stable)
response = fetch_text("https://api.github.com/repos/hadolint/hadolint/releases/latest", "application/vnd.github+json")
hadolint_release = json.loads(response)
versions["HADOLINT_VERSION"] = hadolint_release["tag_name"].lstrip("v")

# Betterleaks (GitHub Releases - latest stable)
response = fetch_text("https://api.github.com/repos/betterleaks/betterleaks/releases/latest", "application/vnd.github+json")
betterleaks_release = json.loads(response)
betterleaks_tag = betterleaks_release.get("tag_name", "").lstrip("v")

if not betterleaks_tag:
  raise RuntimeError("Could not parse BETTERLEAKS_VERSION from Betterleaks releases")

versions["BETTERLEAKS_VERSION"] = betterleaks_tag

# TFLint, as regras embutidas e o Conftest (GitHub Releases - latest stable)
IAC_REPOS = {
    "TFLINT_VERSION": "terraform-linters/tflint",
    "TFLINT_RULESET_AWS_VERSION": "terraform-linters/tflint-ruleset-aws",
    "TFLINT_RULESET_AZURE_VERSION": "terraform-linters/tflint-ruleset-azurerm",
    "TFLINT_RULESET_GOOGLE_VERSION": "terraform-linters/tflint-ruleset-google",
    "CONFTEST_VERSION": "open-policy-agent/conftest",
}

for iac_key, iac_repo in IAC_REPOS.items():
  response = fetch_text(f"https://api.github.com/repos/{iac_repo}/releases/latest", "application/vnd.github+json")
  iac_tag = json.loads(response).get("tag_name", "").lstrip("v")

  if not iac_tag:
    raise RuntimeError(f"Could not parse {iac_key} from {iac_repo} releases")

  versions[iac_key] = iac_tag

# Checkov (PyPI, de onde o Dockerfile instala: a release do GitHub sai antes do pacote)
checkov_package = json.loads(fetch_text("https://pypi.org/pypi/checkov/json"))
versions["CHECKOV_VERSION"] = checkov_package["info"]["version"]

# --- Trava de major -----------------------------------------------------------
# O histórico só é consultado quando a versão mais recente é de uma major acima da
# que está em versions.env.


def last_modified(url):
  """Retorna a data de publicação de um arquivo, pelo cabeçalho Last-Modified."""
  req = urllib.request.Request(url, headers={"User-Agent": "tooark-version-bot"}, method="HEAD")

  with urllib.request.urlopen(req, timeout=30) as resp:
    return parsedate_to_datetime(resp.headers["Last-Modified"]).date()


def github_history(repo):
  """Versões estáveis publicadas nas GitHub Releases, com a data de cada uma."""
  releases = json.loads(fetch_text(f"https://api.github.com/repos/{repo}/releases?per_page=100", "application/vnd.github+json"))

  return {
      release["tag_name"].lstrip("v"): date.fromisoformat(release["published_at"][:10])
      for release in releases
      if not release["draft"] and not release["prerelease"]
  }


def majors_between(current, latest):
  """Majors da que está em uso até a mais recente, inclusive."""
  return range(version_key(current)[0], version_key(latest)[0] + 1)


def aws_history(current, latest):
  """O changelog não tem datas: a da major vem do instalador da primeira versão dela."""
  history = dict.fromkeys(re.findall(r"(?m)^(\d+\.\d+\.\d+)\s*$", aws_changelog))

  for major in majors_between(current, latest)[1:]:
    first = min((v for v in history if version_key(v)[0] == major), key=version_key, default=None)

    if first:
      history[first] = last_modified(f"https://awscli.amazonaws.com/awscli-exe-linux-x86_64-{first}.zip")

  return history


def kubectl_history(current, latest):
  """Última versão de cada major pelo canal estável; a data é a da versão X.0.0."""
  history = {}

  for major in majors_between(current, latest):
    history[fetch_text(f"https://dl.k8s.io/release/stable-{major}.txt").strip().lstrip("v")] = None

    if major > version_key(current)[0]:
      history[f"{major}.0.0"] = last_modified(f"https://dl.k8s.io/release/v{major}.0.0/bin/linux/amd64/kubectl")

  return history


def gcloud_history(current, latest):
  """Pacotes do bucket oficial, o mesmo de onde o Dockerfile baixa."""
  history = {}

  for major in majors_between(current, latest):
    listing = json.loads(fetch_text(
        "https://storage.googleapis.com/storage/v1/b/cloud-sdk-release/o"
        f"?prefix=google-cloud-cli-{major}.&fields=items(name,timeCreated)"
    ))

    for item in listing.get("items", []):
      m = re.fullmatch(r"google-cloud-cli-(\d+\.\d+\.\d+)-linux-x86_64\.tar\.gz", item["name"])

      if m:
        history[m.group(1)] = date.fromisoformat(item["timeCreated"][:10])

  return history


def docker_history(current, latest):
  """Pacotes estáticos oficiais, os mesmos que os Dockerfiles baixam."""
  listing = fetch_text("https://download.docker.com/linux/static/stable/x86_64/")

  return {
      version: date.fromisoformat(day)
      for version, day in re.findall(r">docker-(\d+\.\d+\.\d+)\.tgz</a>\s+(\d{4}-\d{2}-\d{2})", listing)
  }


def checkov_history(*_):
  """Versões publicadas no PyPI, com a data do primeiro arquivo de cada uma."""
  return {
      version: date.fromisoformat(min(item["upload_time"] for item in files)[:10])
      for version, files in checkov_package["releases"].items()
      if files and not all(item["yanked"] for item in files)
  }


HISTORY = {
    "AWSCLI_VERSION": aws_history,
    "GCLOUD_VERSION": gcloud_history,
    "KUBECTL_VERSION": kubectl_history,
    "DOCKER_VERSION": docker_history,
    "OPENTOFU_VERSION": lambda *_: github_history("opentofu/opentofu"),
    "SONAR_CLI_VERSION": lambda *_: github_history("SonarSource/sonar-scanner-cli"),
    "DOCKER_BUILDX_VERSION": lambda *_: github_history("docker/buildx"),
    "TRIVY_VERSION": lambda *_: github_history("aquasecurity/trivy"),
    "HADOLINT_VERSION": lambda *_: github_history("hadolint/hadolint"),
    "BETTERLEAKS_VERSION": lambda *_: github_history("betterleaks/betterleaks"),
    "TFLINT_VERSION": lambda *_: github_history(IAC_REPOS["TFLINT_VERSION"]),
    "TFLINT_RULESET_AWS_VERSION": lambda *_: github_history(IAC_REPOS["TFLINT_RULESET_AWS_VERSION"]),
    "TFLINT_RULESET_AZURE_VERSION": lambda *_: github_history(IAC_REPOS["TFLINT_RULESET_AZURE_VERSION"]),
    "TFLINT_RULESET_GOOGLE_VERSION": lambda *_: github_history(IAC_REPOS["TFLINT_RULESET_GOOGLE_VERSION"]),
    "CONFTEST_VERSION": lambda *_: github_history(IAC_REPOS["CONFTEST_VERSION"]),
    "CHECKOV_VERSION": checkov_history,
}

in_use = read_versions_env()
held = {}

for key, latest in versions.items():
  current = in_use.get(key)

  if not is_new_major(current, latest):
    continue

  try:
    history = HISTORY[key](current, latest)
  except (OSError, ValueError, KeyError, TypeError) as err:
    # Sem histórico não há data: a major fica em espera e as outras ferramentas seguem.
    print(f"Could not read the release history of {key}: {err}")
    history = {}

  versions[key], waiting = apply_hold(key, current, latest, history)

  if waiting:
    held[key] = waiting

with open("major_hold.json", "w", encoding="utf-8") as f:
  json.dump(held, f, indent=2, sort_keys=True)

with open("latest_versions.json", "w", encoding="utf-8") as f:
  json.dump(versions, f, indent=2, sort_keys=True)

print("Resolved versions:")

for k in sorted(versions):
  print(f"- {k}={versions[k]}")

for key, waiting in sorted(held.items()):
  for item in waiting:
    print(f"- {key}: major {item['major']} ({item['latest']}) on hold until {item['allowed_on'] or 'reviewed (unknown release date)'}")
