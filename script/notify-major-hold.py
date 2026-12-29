"""
Avisa sobre as majors em espera (major_hold.json, gerado por
fetch-latest-stable-versions.py): anotação na execução, resumo do job e uma issue
por ferramenta. A issue é atualizada enquanto houver major em espera e fechada
quando a major entra. Se o mantenedor a fechar antes, ela só volta com outra major.

Sem GITHUB_TOKEN e GITHUB_REPOSITORY, apenas imprime os avisos.
"""

import json
import os
import re
import urllib.error
import urllib.request

from major_hold import HOLD_DAYS, TOOLS, read_versions_env

LABEL = "major-hold"


def describe(item):
  """Descreve o prazo de uma major em espera."""
  if item["allowed_on"]:
    return f"lançada em {item['released']}, liberada a partir de {item['allowed_on']}"

  return "sem data de lançamento conhecida, só entra manualmente"


def build_issue(key, waiting, current):
  """
  Monta título e corpo da issue de uma ferramenta. O marcador no início do corpo
  identifica a ferramenta e as majors já avisadas.
  """

  name, notes_url = TOOLS.get(key, (key, ""))
  majors = [item["major"] for item in waiting]
  rows = "\n".join(
      f"| {item['major']} | {item['latest']} | {item['released'] or 'desconhecida'} | {item['allowed_on'] or 'só manualmente'} |"
      for item in waiting
  )
  title = f"Major em espera: {name} {', '.join(str(major) for major in majors)}"
  body = f"""<!-- {LABEL} {key} {','.join(str(major) for major in majors)} -->
Saiu uma major de **{name}**. As imagens continuam em `{current}`, recebendo só minor e patch, até a data de liberação.

| Major | Última versão | Lançamento | Liberada a partir de |
| ----- | ------------- | ---------- | -------------------- |
{rows}

O prazo padrão é de {HOLD_DAYS} dias desde a primeira versão da major. Depois da data, ela entra na próxima execução do workflow `Update Tool Versions` e esta issue é fechada.

**Avaliar:** [notas de versão]({notes_url})

- **Adotar antes:** coloque a versão nova em `{key}` no `versions.env`.
- **Segurar por mais tempo:** defina um prazo maior para `{key}` em `HOLD_DAYS_BY_TOOL`, em `script/major_hold.py`.
- **Sem ação:** entra sozinha na data acima.
"""

  return title, body


def ensure_label(api):
  """Cria o label das issues. Sem ele a busca não as encontra, e cada execução abriria outra."""
  try:
    api("POST", "/labels", {"name": LABEL, "color": "fbca04", "description": "Major nova em espera (script/major_hold.py)"})
  except urllib.error.HTTPError as err:
    # 422: o label já existe.
    if err.code != 422:
      raise


def sync_issues(held, in_use, api, assignee=None):
  """
  Cria, atualiza e fecha as issues de acordo com as majors em espera.

  Args:
    held (dict): Chave -> majors em espera.
    in_use (dict): Versões em versions.env, já atualizado.
    api (callable): api(método, caminho, dados=None), relativo ao repositório.
    assignee (str, opcional): Responsável pelas issues novas.
  """

  open_issues, announced = {}, {}

  for issue in api("GET", f"/issues?labels={LABEL}&state=all&per_page=100"):
    m = re.match(rf"<!-- {LABEL} (\w+) ([\d,]+) -->", issue.get("body") or "")

    if not m or "pull_request" in issue:
      continue

    announced.setdefault(m.group(1), set()).update(int(major) for major in m.group(2).split(","))

    if issue["state"] == "open":
      open_issues[m.group(1)] = issue

  for key, waiting in sorted(held.items()):
    title, body = build_issue(key, waiting, in_use.get(key, "?"))
    issue = open_issues.pop(key, None)

    if issue:
      if (issue["title"], issue["body"].replace("\r\n", "\n").strip()) != (title, body.strip()):
        api("PATCH", f"/issues/{issue['number']}", {"title": title, "body": body})
        print(f"Issue #{issue['number']} updated: {title}")
    elif {item["major"] for item in waiting} - announced.get(key, set()):
      ensure_label(api)
      created = api("POST", "/issues", {
          "title": title,
          "body": body,
          "labels": [LABEL],
          "assignees": [assignee] if assignee else [],
      })
      print(f"Issue #{created['number']} opened: {title}")
    else:
      print(f"{key}: issue already closed by the maintainer, not reopening.")

  for key, issue in sorted(open_issues.items()):
    api("POST", f"/issues/{issue['number']}/comments", {"body": f"Nenhuma major em espera: `versions.env` está com `{key}={in_use.get(key, '?')}`."})
    api("PATCH", f"/issues/{issue['number']}", {"state": "closed", "state_reason": "completed"})
    print(f"Issue #{issue['number']} closed: {key} has no major on hold.")


def github_api(token, repository):
  """Retorna a função de acesso à API do repositório."""

  def call(method, path, payload=None):
    req = urllib.request.Request(
        f"https://api.github.com/repos/{repository}{path}",
        data=json.dumps(payload).encode() if payload is not None else None,
        method=method,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "tooark-version-bot",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )

    with urllib.request.urlopen(req, timeout=30) as resp:
      return json.loads(resp.read() or b"null")

  return call


def main():
  with open("major_hold.json", "r", encoding="utf-8") as f:
    held = json.load(f)

  in_use = read_versions_env()
  lines = [
      f"{TOOLS.get(key, (key, ''))[0]} {item['latest']}: {describe(item)} (em uso: {in_use.get(key, '?')})"
      for key, waiting in sorted(held.items())
      for item in waiting
  ]

  for line in lines:
    print(f"::warning title=Major em espera::{line}")

  if not lines:
    print("No major on hold.")

  summary = os.environ.get("GITHUB_STEP_SUMMARY")

  if summary and lines:
    with open(summary, "a", encoding="utf-8") as out:
      out.write("### Majors em espera\n\n" + "".join(f"- {line}\n" for line in lines))

  token, repository = os.environ.get("GITHUB_TOKEN"), os.environ.get("GITHUB_REPOSITORY")

  if token and repository:
    sync_issues(held, in_use, github_api(token, repository), os.environ.get("MAJOR_HOLD_ASSIGNEE"))
  else:
    print("GITHUB_TOKEN or GITHUB_REPOSITORY is not set; skipping issues.")


if __name__ == "__main__":
  main()
