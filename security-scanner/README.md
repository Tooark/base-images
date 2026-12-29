# security-scanner

Security base image of the **ark-\*** family, integrating **Trivy**, **Hadolint**,
and **Betterleaks** into a single CLI wrapper (`ark-tools`).

Focus: **vulnerability** scanning (Trivy), **Dockerfile linting** (Hadolint),
and **secret detection** (Betterleaks) — ideal for the "build/test" phase of
any repository.

🌍 **Languages:** ![USA Flag](https://flagcdn.com/w20/us.png) **English (this file)** · [![Brazil Flag](https://flagcdn.com/w20/br.png) Português](https://github.com/Tooark/base-images/blob/main/security-scanner/README.pt-BR.md)

---

## Table of contents

- [Features](#features)
- [Image tags](#image-tags)
- [Image contents](#image-contents)
- [Quick start](#quick-start)
- [Available commands](#available-commands)
- [Aliases](#aliases)
- [Environment variables](#environment-variables)
- [SCM / CI metadata](#scm--ci-metadata)
- [Metadata flags](#metadata-flags-cli)
- [`.trivyignore`](#trivyignore)
- [SBOM](#sbom)
- [Failure gates](#failure-gates)
- [Exit codes](#exit-codes)
- [Webhook](#report-delivery-webhook)
- [Recommended mounts](#recommended-mounts)
- [Examples](#practical-examples)
- [Pipelines](#pipelines)
- [Examples in Samples](#examples-in-samples)
- [JSON Schema](#json-schema-ark-report-tools)
- [Tests](#tests)
- [Local build](#local-build)
- [License](#license)

---

## Features

- **Trivy** (image, filesystem, config, repository, secrets via scanner)
- **Hadolint** (Dockerfile lint)
- **Betterleaks** v2 (secret detection in the git history or in the files)
- Minimal Debian base with a non-root user
- Compatible with linux/amd64 and linux/arm64
- Consolidated `full-scan` command (Trivy + Hadolint + Betterleaks)
- Optional SBOM generation (CycloneDX/SPDX)
- Full package inventory (`--list-all-pkgs`)
- CI/SCM auto-detection (GitLab/GitHub/Azure/Bitbucket/Jenkins)
- Standardized webhook envelope (`ark-report-tools v1.4`)
- Trivy Server + local fallback
- Failure gates configurable per severity
- Exit code decided once, after every tool has run, and configurable for all of them or per tool
- A tool that fails to run is reported as failed, never as a clean result

---

## Image tags

| Tag                                                   | Description   |
| ----------------------------------------------------- | ------------- |
| `ghcr.io/tooark/security-scanner:<MAJOR.MINOR.PATCH>` | Full version  |
| `ghcr.io/tooark/security-scanner:<MAJOR.MINOR>`       | Short version |
| `ghcr.io/tooark/security-scanner:<MAJOR>`             | Major track   |
| `ghcr.io/tooark/security-scanner:latest`              | Latest stable |

---

## Image contents

| Item              | Description                                                    |
| ----------------- | -------------------------------------------------------------- |
| Base              | `debian:13-slim`                                               |
| Trivy             | `/usr/local/bin/trivy`                                         |
| Hadolint          | `/usr/local/bin/hadolint`                                      |
| Betterleaks       | `/usr/local/bin/betterleaks`                                   |
| CLI wrapper       | `/usr/local/bin/ark-tools`                                     |
| JSON Schema       | `/usr/local/share/ark-tools/ark-report-tools.schema.v1.4.json` |
| Runtime deps      | `bash`, `curl`, `jq`, `git`, `ca-certificates`, `gosu`         |
| Default user      | `app` (non-root)                                               |
| `WORKDIR`         | `/workspace`                                                   |
| Trivy cache       | `TRIVY_CACHE_DIR=/home/app/.cache/trivy`                       |
| Reports directory | `REPORT_DIR=/reports`                                          |
| Family identifier | `ARK_IMAGE_FAMILY=security-scanner`                            |
| Locale            | `LANG=C.UTF-8`, `LC_ALL=C.UTF-8`                               |

---

## Quick start

Run `help` and `version`:

```bash
docker run --rm ghcr.io/tooark/security-scanner:latest help
docker run --rm ghcr.io/tooark/security-scanner:latest version
```

Full scan (image + source + secrets + Dockerfile):

```bash
mkdir -p scan-reports && chmod 777 scan-reports
docker run --rm \
  -v "$PWD":/workspace:ro \
  -v "$PWD/scan-reports":/reports \
  ghcr.io/tooark/security-scanner:latest \
  full-scan myapp:latest --path /workspace
```

> The container runs as uid 1000. If `scan-reports` does not exist, Docker creates it as root and the container cannot
> write to it: the log then warns that the reports went to `/tmp/ark-reports`, inside the container.

---

## Available commands

```text
ark-tools help                                                                          # Help
ark-tools version                                                                       # Versions

ark-tools image-scan [--sbom[=fmt]] <image> [-- <extras>]                               # Trivy image
ark-tools filesystem-scan [--sbom[=fmt]] [path] [-- <extras>]                           # Trivy fs
ark-tools config-scan [path] [-- <extras>]                                              # Trivy IaC config
ark-tools repo-scan [path|url] [-- <extras>]                                            # Trivy repo
ark-tools dockerfile-lint [file] [-- <extras>]                                          # Hadolint
ark-tools secret-scan [--no-git] [--ignore-file|--baseline <file>] [path] [-- <extras>] # Betterleaks
ark-tools full-scan [opts] <image> [-- <extras>]                                        # Combo
ark-tools send-report <file>                                                            # Manual webhook
```

Metadata flags applicable to **all** scan commands:
`--branch`, `--commit`, `--user`, `--repository|--repo`, `--tag`.

---

## Aliases

| Command           | Aliases           |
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

## Environment variables

### Exit code

| Variable                | Default         | Description                                                          |
| ----------------------- | --------------- | -------------------------------------------------------------------- |
| `ARK_EXIT_CODE`         | `1`             | Exit code when a tool finds something that blocks; `0` = report only |
| `TRIVY_EXIT_CODE`       | `ARK_EXIT_CODE` | Overrides it for Trivy                                               |
| `HADOLINT_EXIT_CODE`    | `ARK_EXIT_CODE` | Overrides it for Hadolint                                            |
| `BETTERLEAKS_EXIT_CODE` | `ARK_EXIT_CODE` | Overrides it for Betterleaks                                         |

Values from `0` to `255`; empty counts as not set, and an invalid value logs a warning and becomes `1`. See
[Exit codes](#exit-codes).

### Trivy (general)

| Variable                    | Default                            | Description                                                                               |
| --------------------------- | ---------------------------------- | ----------------------------------------------------------------------------------------- |
| `TRIVY_SEVERITY`            | `UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL` | Severities included in the report                                                         |
| `TRIVY_IGNORE_UNFIXED`      | `false`                            | Drops vulnerabilities without a fix from the **report**                                   |
| `TRIVY_SEVERITY_FAIL`       | `HIGH,CRITICAL`                    | Severities that trigger the gate                                                          |
| `TRIVY_IGNORE_UNFIXED_FAIL` | `true`                             | Gate blocks only on vulnerabilities that have a fix                                       |
| `TRIVY_FORMAT`              | `json`                             | `json`, `sarif`, `table`, `cyclonedx`, `spdx-json`; the JSON report is always written too |
| `TRIVY_OUTPUT`              | per command                        | Output path. `full-scan` uses it only for a non-JSON format with `--skip-image`           |
| `TRIVY_TIMEOUT`             | `10m`                              | Timeout                                                                                   |
| `TRIVY_SCANNERS`            | Trivy default                      | E.g., `vuln,secret,misconfig,license`                                                     |
| `TRIVY_ALL_PACKAGES`        | `true`                             | Adds `--list-all-pkgs` (auto-disabled on `config-scan` and non-JSON)                      |
| `TRIVY_IGNOREFILE`          | auto-detect                        | Path to `.trivyignore`; a missing file is an error                                        |

### Trivy Server (optional)

| Variable                | Default | Description                   |
| ----------------------- | ------- | ----------------------------- |
| `TRIVY_SERVER`          | empty   | Trivy Server endpoint         |
| `TRIVY_TOKEN`           | empty   | Token (read natively)         |
| `TRIVY_SERVER_REQUIRED` | `false` | No local fallback when `true` |
| `TRIVY_TOKEN_AS_FLAG`   | `false` | Sends token via `--token`     |

### Hadolint

| Variable                    | Default     | Description                                                   |
| --------------------------- | ----------- | ------------------------------------------------------------- |
| `HADOLINT_CONFIG`           | empty       | `.hadolint.yaml`                                              |
| `HADOLINT_FORMAT`           | `json`      | `json`, `tty`, `sarif`; the JSON report is always written too |
| `HADOLINT_FAILURE_LEVEL`    | `error`     | Gate level: `error`, `warning`, `info`, `style`, `none`       |
| `HADOLINT_OUTPUT`           | per command | Output, in `HADOLINT_FORMAT`                                  |
| `HADOLINT_LOG_MAX_FINDINGS` | `20`        | Max findings itemized in the log                              |

> **Report/gate split (like Trivy):** the JSON report always contains **all** levels (`error`, `warning`, `info`, `style`);  
> `HADOLINT_FAILURE_LEVEL` only controls which levels block the pipeline (default: only `error`). The log always prints a per-level summary  
> (`error: N, warning: N, ...`) plus an itemized list (`code [level] file:line message`). Any other `HADOLINT_FORMAT` goes to an extra file  
> and does not change the gate.

### Betterleaks

| Variable                       | Default     | Description                                                            |
| ------------------------------ | ----------- | ---------------------------------------------------------------------- |
| `BETTERLEAKS_CONFIG`           | empty       | Path to a config file in the v2 format                                 |
| `BETTERLEAKS_CONFIG_TOML`      | empty       | Config content, when there is no file                                  |
| `BETTERLEAKS_IGNORE_FILE`      | empty       | File with the fingerprints of accepted secrets, one per line           |
| `BETTERLEAKS_BASELINE`         | empty       | Previous `betterleaks.json` (v2) whose secrets are accepted            |
| `BETTERLEAKS_OUTPUT`           | per command | Output, always JSON                                                    |
| `BETTERLEAKS_NO_GIT`           | `false`     | Scans the files instead of the git history                             |
| `BETTERLEAKS_FAIL_ON_FINDINGS` | `true`      | `false` turns the gate off: secrets are reported but never block       |
| `BETTERLEAKS_REDACT`           | `100`       | Percent of the secret masked in the report (`0-100`); `0` = clear text |
| `BETTERLEAKS_LOG_MAX_FINDINGS` | `20`        | Max findings itemized in the log                                       |
| `BETTERLEAKS_VALIDATE`         | `false`     | Betterleaks option: `true` asks the provider if each secret works      |
| `BETTERLEAKS_ANALYZE`          | `false`     | Betterleaks option: `true` also asks what the secret can access        |

> **Betterleaks v2:** nothing is loaded from the scanned repository on its own. `.betterleaks.toml`, `.gitleaks.toml` and
> `.betterleaksignore` only count when set in the variables above; the log warns when it finds one that was not used. A
> missing file or a v1 config is an error (exit 2), not a scan with the default rules.

> **Safe log summary:** when secrets are found, the log prints one line per finding with rule, file, line and short commit  
> — never the secret content:
>
> ```text
> [ark-tools] Betterleaks: 2 potential secret(s) detected (see /reports/betterleaks.json)
>   - aws-access-key-id  deploy/config.sh:14  commit a1b2c3d
>   - generic-api-key    src/settings.py:88   commit 9f8e7d6
> ```
>
> The report has the secret fully redacted by default (`BETTERLEAKS_REDACT=100`). Use e.g. `BETTERLEAKS_REDACT=80` to keep 20% of it  
> visible for triage, or `BETTERLEAKS_REDACT=0` to write it in clear (not recommended). Invalid values fall back to `100` (fail-safe).
>
> `match.fingerprint` is the plain SHA-256 of the secret, even fully redacted: a short or common password can be guessed from it, so  
> keep the report restricted. `BETTERLEAKS_FINGERPRINT_HMAC_KEY` replaces it with a keyed hash; ignore files and baselines then only  
> match when generated with the same key.

### SBOM (optional)

| Variable      | Default     | Description              |
| ------------- | ----------- | ------------------------ |
| `SBOM_FORMAT` | `cyclonedx` | `cyclonedx`, `spdx-json` |
| `SBOM_OUTPUT` | per command | Output file              |

### Log colors

Colors are on in a terminal and in CI (`CI` or `TF_BUILD` set). With `docker run` inside a job, the container does not see
those variables: pass `-e FORCE_COLOR=1`. `NO_COLOR=1` turns colors off.

### Full-scan (combined)

| Variable                 | Default      | Description            |
| ------------------------ | ------------ | ---------------------- |
| `FULL_SCAN_PATH`         | auto-detect  | Project directory      |
| `FULL_SCAN_DOCKERFILES`  | `Dockerfile` | Comma-separated list   |
| `FULL_SCAN_MODE`         | `fs`         | `fs` or `repo` (Trivy) |
| `FULL_SCAN_SKIP_IMAGE`   | `false`      | Skip image scan        |
| `FULL_SCAN_SKIP_LINT`    | `false`      | Skip Dockerfile lint   |
| `FULL_SCAN_SKIP_SECRETS` | `false`      | Skip Betterleaks       |

### Scanner image identity

These variables fill the `image` object of the report envelope — **the image that runs the
scan**, not the scanned target (the target stays in `target`).
`ARK_IMAGE_NAME` and `ARK_IMAGE_VERSION` are baked at build time; the tag and
digest are only known by the caller, so pass them with `-e` when you want the
exact reference recorded.

| Variable            | Default                           | Description                                              |
| ------------------- | --------------------------------- | -------------------------------------------------------- |
| `ARK_IMAGE_NAME`    | `ghcr.io/tooark/security-scanner` | Image name/repository (falls back to `ARK_IMAGE_FAMILY`) |
| `ARK_IMAGE_VERSION` | image version baked at build      | Semantic version of the image (e.g. `1.9.0`)             |
| `ARK_IMAGE_TAG`     | value of `ARK_IMAGE_VERSION`      | Tag actually used at runtime (e.g. `1.9`, `latest`)      |
| `ARK_IMAGE_DIGEST`  | empty                             | Resolved digest (`sha256:...`), when known               |

```bash
docker run --rm \
  -e ARK_IMAGE_TAG=1.9 \
  -e ARK_IMAGE_DIGEST=sha256:25a0f9cb7c8fdc7e1dcfc302eb2d20d488711e1216f674d6f275497a9dc6961d \
  ghcr.io/tooark/security-scanner:1.9 image-scan myapp:latest
```

### Webhook

| Variable                | Default    | Description                                                                       |
| ----------------------- | ---------- | --------------------------------------------------------------------------------- |
| `REPORT_URL`            | empty      | Comma-separated URLs; without it no report is sent                                |
| `REPORT_TOKEN`          | empty      | Bearer                                                                            |
| `REPORT_HEADERS`        | empty      | Extra headers (line by line)                                                      |
| `REPORT_METHOD`         | `POST`     | HTTP method                                                                       |
| `REPORT_FAIL_ON_ERROR`  | `false`    | Fails the pipeline if upload fails                                                |
| `REPORT_TIMEOUT`        | `120`      | Seconds allowed for each upload                                                   |
| `REPORT_SEND_EACH_SCAN` | `true`     | `false` stops individual scan commands from sending (`full-scan` is not affected) |
| `REPORT_DIR`            | `/reports` | Reports directory                                                                 |

### Webhook SBOM (destination and credentials)

`REPORT_SBOM_URL` is what separates the SBOM upload from the report upload. Credentials
follow the destination — see [SBOM destination and credentials](#sbom-destination-and-credentials).

| Variable                    | Without `REPORT_SBOM_URL`            | With `REPORT_SBOM_URL`                 |
| --------------------------- | ------------------------------------ | -------------------------------------- |
| `REPORT_SBOM_URL`           | SBOM goes to `REPORT_URL`            | SBOM goes to this destination          |
| `REPORT_SBOM_TOKEN`         | falls back to `REPORT_TOKEN`         | used alone; empty = no `Authorization` |
| `REPORT_SBOM_HEADERS`       | falls back to `REPORT_HEADERS`       | used alone; empty = no extra headers   |
| `REPORT_SBOM_METHOD`        | falls back to `REPORT_METHOD`        | falls back to `REPORT_METHOD`          |
| `REPORT_SBOM_FAIL_ON_ERROR` | falls back to `REPORT_FAIL_ON_ERROR` | falls back to `REPORT_FAIL_ON_ERROR`   |

---

## SCM / CI metadata

Every report includes a `metadata` object with:

```json
{
  "metadata": {
    "scm": { "branch", "commit", "commit_short", "repository", "tag" },
    "ci":  { "platform", "user", "pipeline_id", "job_id", "url" }
  }
}
```

### Precedence

```plaintext
CLI flag > explicit env (CI_BRANCH, ...) > native CI env > git fallback > null
```

### Auto-detect

| Platform            | Detection                |
| ------------------- | ------------------------ |
| GitLab CI           | `GITLAB_CI`              |
| GitHub Actions      | `GITHUB_ACTIONS`         |
| Azure DevOps        | `TF_BUILD`               |
| Bitbucket Pipelines | `BITBUCKET_BUILD_NUMBER` |
| Jenkins             | `JENKINS_URL`            |

---

## Metadata flags (CLI)

```text
--branch <name>
--commit <sha>
--user <name>
--repository <name>   (alias: --repo)
--tag <name>
```

---

## `.trivyignore`

Auto-resolved in:

1. `TRIVY_IGNOREFILE` (env)
2. `/.trivyignore` (container mount)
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

# Full-scan + image SBOM
ark-tools full-scan --sbom myapp:latest --path /workspace

# Full-scan without an image: the SBOM is generated from the source code
ark-tools full-scan --skip-image --sbom --path /workspace
```

What the SBOM describes depends on the command:

| Command                                          | SBOM of     | File (default)               |
| ------------------------------------------------ | ----------- | ---------------------------- |
| `image-scan --sbom <image>`                      | image       | `trivy-image.sbom.json`      |
| `filesystem-scan --sbom [path]`                  | source code | `trivy-filesystem.sbom.json` |
| `full-scan --sbom <image>`                       | image       | `trivy-image.sbom.json`      |
| `full-scan --sbom --skip-image`                  | source code | `trivy-filesystem.sbom.json` |
| `full-scan --sbom --skip-image --scan-mode repo` | source code | `trivy-repo.sbom.json`       |

When `full-scan` runs without the image scan (`--skip-image` or `FULL_SCAN_SKIP_IMAGE=true`)
there is no image to inventory, so the requested SBOM is generated from the source code, in the
same mode (`fs` or `repo`) as the source scan. `SBOM_OUTPUT` overrides the file in every case.

The envelope field `sbom_enabled` means the SBOM was **requested** (`--sbom`); the SBOM itself is
not embedded in the envelope — it is a separate file, sent in its own request (see
[Webhook](#report-delivery-webhook)).

> For a full inventory without an extra SBOM, prefer `TRIVY_ALL_PACKAGES=true`
> (default). It is cheaper.

---

## Failure gates

| Gate        | Blocks on                                     | Adjust with                                                           |
| ----------- | --------------------------------------------- | --------------------------------------------------------------------- |
| Trivy       | Severity in `TRIVY_SEVERITY_FAIL` with a fix  | `TRIVY_SEVERITY_FAIL=HIGH,CRITICAL`, `TRIVY_IGNORE_UNFIXED_FAIL=true` |
| Hadolint    | Findings at `HADOLINT_FAILURE_LEVEL` or above | `HADOLINT_FAILURE_LEVEL=error`                                        |
| Betterleaks | Any secret detected                           | `BETTERLEAKS_FAIL_ON_FINDINGS=true`                                   |

The Trivy gate blocks only on vulnerabilities that have a fix by default (`TRIVY_IGNORE_UNFIXED_FAIL=true`);  
set it to `false` to also block on unfixed ones. The report itself keeps everything (`TRIVY_IGNORE_UNFIXED=false`).

The Hadolint gate follows the same report/gate split: warnings and lower levels always show up in the report and  
in the log summary, but only findings at `HADOLINT_FAILURE_LEVEL` or above (default: `error`) fail the pipeline.  
Set it to `warning` to also block on warnings, or `none` to disable the gate. The same gate is applied consistently  
by `dockerfile-lint` and `full-scan`.

When a gate is triggered, the log always prints a summary of what was found — per severity/level for Trivy and  
Hadolint, and per finding (rule, file, line, commit — never the secret content) for Betterleaks.

### Exit codes

Every tool runs to the end, even when a previous one found something or failed. Only then does `ark-tools` decide the
exit code:

| Code | Meaning                                                                  |
| ---- | ------------------------------------------------------------------------ |
| `0`  | Nothing blocked, or what failed is set not to stop the pipeline          |
| `1`  | A gate blocked: there are findings                                       |
| `2`  | Error: a tool failed, a report could not be read or the usage is invalid |

By default any failure stops the pipeline. To change that:

| To                                   | Set                                             |
| ------------------------------------ | ----------------------------------------------- |
| Only report, whatever the tools find | `ARK_EXIT_CODE=0`                               |
| Not stop on one tool                 | `HADOLINT_EXIT_CODE=0`                          |
| Stop on one tool only                | `ARK_EXIT_CODE=0` and `BETTERLEAKS_EXIT_CODE=1` |
| Use another code when a gate blocks  | `ARK_EXIT_CODE=10`                              |

- With `0` nothing is hidden: the gate still runs, the log shows the failure and says it does not stop the pipeline, and
  the report has `gate: "failed"`.
- `0` also covers **a tool that failed to run**. The pipeline goes on without that scan, so the log highlights it as
  `EXECUTION FAILED`, in red and again at the end of `full-scan`, and the report has `scan_status: "failed"`. To accept findings but still stop when the tool fails, leave its exit code alone and
  turn the gate off: `HADOLINT_FAILURE_LEVEL=none` or `BETTERLEAKS_FAIL_ON_FINDINGS=false`. Trivy has no such switch.
- A tool error exits with `2` and wins over any gate, because the scan is incomplete. Between gates, the highest code
  wins.
- Even with `0`, invalid usage exits with `2`, and so does a failed upload with `REPORT_FAIL_ON_ERROR=true`.

---

## Report delivery webhook

When `REPORT_URL` is set, **every scan command** sends its envelope automatically
when it finishes:

```bash
-e REPORT_URL="https://hook1/api,https://hook2/api"
```

Without `REPORT_URL` no report is sent (and no warning is logged).

### What is sent

| Command                                                      | Report sent                                         | SBOM sent     |
| ------------------------------------------------------------ | --------------------------------------------------- | ------------- |
| `full-scan`                                                  | one consolidated envelope (`full-scan-report.json`) | with `--sbom` |
| `image-scan`, `filesystem-scan`                              | the command envelope (`ark-report-<command>.json`)  | with `--sbom` |
| `config-scan`, `repo-scan`, `secret-scan`, `dockerfile-lint` | the command envelope (`ark-report-<command>.json`)  | —             |
| `send-report <file>`                                         | the given file                                      | —             |

- The report is sent **even when the failure gate trips or the tool fails** — that is exactly when it matters most. Use
  `scan_status` to tell a failed scan from a clean one.
- `REPORT_SEND_EACH_SCAN=false` stops the individual commands from sending. It does not affect
  `full-scan`, which always sends only the consolidated report (never one report per step).
- An upload failure only fails the pipeline with `REPORT_FAIL_ON_ERROR=true`.
- Envelopes from individual commands carry the result in `report`; the `full-scan` one, in `results`.
  A collector that receives both should route on the `command` field.

### `X-Ark-Payload` header

Report and SBOM are both JSON (`Content-Type: application/json`) and may arrive at the same
endpoint. Every request carries a header that identifies the body, so the collector can route
without inspecting the JSON:

| Header                  | Body                                                              |
| ----------------------- | ----------------------------------------------------------------- |
| `X-Ark-Payload: report` | `ark-report-tools` envelope                                       |
| `X-Ark-Payload: sbom`   | bare SBOM (CycloneDX or SPDX), **without** the envelope around it |

### SBOM destination and credentials

The SBOM is sent in a request separate from the report. **What decides where it goes, and with
which credentials, is whether `REPORT_SBOM_URL` is set:**

- **Without `REPORT_SBOM_URL`** — the SBOM goes to the **same `REPORT_URL`** as the report, with
  the same credentials (`REPORT_TOKEN` and `REPORT_HEADERS`). The reports endpoint then receives
  two kinds of body; use the `X-Ark-Payload` header to tell them apart.
- **With `REPORT_SBOM_URL`** — the SBOM goes only to that destination, using **only**
  `REPORT_SBOM_TOKEN` and `REPORT_SBOM_HEADERS`. `REPORT_TOKEN` and `REPORT_HEADERS` are **never
  forwarded** to it; if the SBOM variables are empty, the request goes out without
  `Authorization` and without extra headers.

> ⚠️ **Report credentials are not inherited by a `REPORT_SBOM_URL`.** This keeps the report token
> from leaking to a destination other than the one it was issued for. If both endpoints accept
> the same token, repeat it explicitly in `REPORT_SBOM_TOKEN`.

When `REPORT_SBOM_URL` is set and there is a `REPORT_TOKEN`/`REPORT_HEADERS` without the SBOM
equivalent, the log warns — naming only the variables, never the values:

```text
[ark-tools] REPORT_SBOM_URL is set: SBOM upload does not inherit REPORT_TOKEN (set REPORT_SBOM_TOKEN).
```

```bash
# Single endpoint: report and SBOM both arrive at REPORT_URL, with the same token
-e REPORT_URL="https://hub/api/reports" \
-e REPORT_TOKEN="$TOKEN"

# Separate endpoints: the SBOM carries its OWN credentials (even if the token is the same)
-e REPORT_URL="https://hub/api/reports" \
-e REPORT_TOKEN="$TOKEN" \
-e REPORT_SBOM_URL="https://hub/api/sboms" \
-e REPORT_SBOM_TOKEN="$TOKEN"
```

`REPORT_SBOM_METHOD` and `REPORT_SBOM_FAIL_ON_ERROR` are not credentials and keep falling back
to `REPORT_METHOD` and `REPORT_FAIL_ON_ERROR` in both cases.

### Behaviour changes in 2.1.0

| Change                                                                                                     | Who is affected                                               | What to do                                                                      |
| ---------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| **Breaking:** Betterleaks v2 only reads v2 configs, and only when `BETTERLEAKS_CONFIG` is set              | Anyone with a `.betterleaks.toml`/`.gitleaks.toml`            | Convert the file and set `BETTERLEAKS_CONFIG`                                   |
| **Breaking:** `BETTERLEAKS_BASELINE` takes a v2 report                                                     | Anyone using a v1 baseline                                    | Generate it again (see [Secret scan with baseline](#secret-scan-with-baseline)) |
| **Breaking:** Betterleaks writes only JSON                                                                 | Anyone using `BETTERLEAKS_FORMAT` (`sarif`, `csv`, `junit`)   | Read `betterleaks.json`; the variable only logs a warning                       |
| **Breaking:** a missing config, baseline or ignore file (Trivy's included) is an error                     | Anyone pointing these variables at a file that may not exist  | Leave the variable empty when there is no file                                  |
| **Breaking:** `TRIVY_EXIT_CODE=0` covers only Trivy; in `full-scan` it used to cover every tool            | Anyone using it to make `full-scan` report-only               | Use `ARK_EXIT_CODE=0` and remove the per-tool values, which override it         |
| `BETTERLEAKS_EXIT_CODE=0` now makes Betterleaks report-only, and a custom code also applies to `full-scan` | Anyone who sets it                                            | Remove it to follow `ARK_EXIT_CODE`                                             |
| `TRIVY_EXIT_CODE` above `1` is now the exit code used; it used to become `1`                               | Anyone with a value other than `0` or `1`                     | Check what the pipeline expects                                                 |
| A tool that fails to run exits with `2`                                                                    | Pipelines where a failed scan went unnoticed                  | Fix the cause shown in the log, or set the tool's exit code to `0`              |
| Hadolint uses the same gate in every `HADOLINT_FORMAT`                                                     | Anyone using `tty` or `sarif`: `info` and above used to block | Set `HADOLINT_FAILURE_LEVEL=info` to keep that                                  |
| Envelope 1.4: `scan_status`, `exit_code` and `steps`; the Betterleaks payload is an object, not an array   | Collectors that read the secret findings                      | Read `findings[]` inside it (`rule_id`, `location.path`, `match.fingerprint`)   |

### Behaviour changes in 1.14.0

| Change                                                                               | Who is affected                                                          | What to do                                                               |
| ------------------------------------------------------------------------------------ | ------------------------------------------------------------------------ | ------------------------------------------------------------------------ |
| Individual commands now send by default (`REPORT_SEND_EACH_SCAN` is now `true`)      | Anyone running individual scans with `REPORT_URL` set                    | Nothing if the upload is wanted; otherwise `REPORT_SEND_EACH_SCAN=false` |
| **Breaking:** `REPORT_SBOM_URL` no longer inherits `REPORT_TOKEN`/`REPORT_HEADERS`   | Anyone setting `REPORT_SBOM_URL` and relying on the report credentials   | Set `REPORT_SBOM_TOKEN` (and `REPORT_SBOM_HEADERS`, if used)             |
| `full-scan --sbom` without the image scan generates (and sends) the source-code SBOM | Anyone using `--skip-image` with `--sbom` (no SBOM was generated before) | Nothing                                                                  |
| Every request carries the `X-Ark-Payload` header                                     | Nobody — additional header                                               | Optional: use it to route `report` vs `sbom`                             |

---

## Recommended mounts

| Mount                                            | Purpose                                                    |
| ------------------------------------------------ | ---------------------------------------------------------- |
| `-v "$PWD":/workspace:ro`                        | Repository in the container                                |
| `-v "$PWD/.git":/workspace/.git:ro`              | (optional) git fallback for metadata + Betterleaks history |
| `-v "$PWD/.trivyignore":/.trivyignore:ro`        | Auto-detected `.trivyignore`                               |
| `-v "$HOME/.cache/trivy":/home/app/.cache/trivy` | Persistent Trivy DB cache                                  |
| `-v "$PWD/scan-reports":/reports`                | Local report persistence                                   |
| `-v /var/run/docker.sock:/var/run/docker.sock`   | Image scan of local images (entrypoint adjusts permission) |

> The repository and `.git` can be mounted `:ro`: no scan writes to them.

---

## Practical examples

### Local image scan (via docker.sock)

```bash
docker run --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  ghcr.io/tooark/security-scanner:latest \
  image-scan mylocalimage:tag
```

> The `docker-entrypoint.sh` automatically syncs the socket GID and runs
> the process as the non-root user (`app`).

### Secret scan without git history (faster)

```bash
docker run --rm \
  -v "$PWD":/workspace:ro \
  ghcr.io/tooark/security-scanner:latest \
  secret-scan --no-git /workspace
```

### Secret scan with baseline

The baseline is a previous report. Review its findings first: every secret in it is accepted, wherever it appears.

```bash
# 1. Generate the report and keep it as the baseline
docker run --rm \
  -v "$PWD":/workspace:ro -v "$PWD/scan-reports":/reports \
  ghcr.io/tooark/security-scanner:latest \
  secret-scan /workspace
cp scan-reports/betterleaks.json .betterleaks-baseline.json

# 2. From then on only new secrets block
docker run --rm \
  -v "$PWD":/workspace:ro \
  ghcr.io/tooark/security-scanner:latest \
  secret-scan --baseline /workspace/.betterleaks-baseline.json /workspace
```

To accept a few secrets, an ignore file is shorter: one `match.fingerprint` per line, passed with `--ignore-file`.

### Full scan with webhook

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

### Full scan skipping Betterleaks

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
          fetch-depth: 0 # Betterleaks needs full history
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
          chmod -R 777 scan-reports "$HOME/.cache/trivy" # the container runs as uid 1000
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
  GIT_DEPTH: "0" # Betterleaks needs full history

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

## Examples in Samples

For easier reuse, there are complete examples in [samples/README.md](../samples/README.md):

- Local: [samples/security-scanner-local.sh](../samples/security-scanner-local.sh)
- GitHub Actions: [samples/security-scanner-github-actions.yml](../samples/security-scanner-github-actions.yml)
- GitLab CI: [samples/security-scanner-gitlab-ci.yml](../samples/security-scanner-gitlab-ci.yml)

The three show every environment variable, with its default; the local one also shows every command and flag.

---

## JSON Schema (`ark-report-tools`)

Every report follows the **`ark-report-tools v1.4`** envelope,
formalized in [`schemas/ark-report-tools.schema.v1.4.json`](schemas/ark-report-tools.schema.v1.4.json).

Inside the image, it is also available at
`/usr/local/share/ark-tools/ark-report-tools.schema.v1.4.json`
(accessible via `ARK_REPORT_SCHEMA`).

### Structure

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
  "report": null, /* raw payload in individual commands */
  "results": {
    "image_scan":       { /* trivy */ },
    "source_scan":      { /* trivy */ },
    "secret_scan":      { /* betterleaks: findings[] */ },
    "dockerfile_lints": [ { "file": "Dockerfile", "report": [...] } ]
  }
}
```

### `scan_status`, `exit_code` and `steps` fields

Tell apart **"ran and found nothing"** from **"did not run"**, which can carry the same empty payload:

| Field                 | Values                                                                                                    |
| --------------------- | --------------------------------------------------------------------------------------------------------- |
| `scan_status`         | `success` = every requested tool finished (with or without findings); `failed` = at least one did not     |
| `exit_code`           | The command's [exit code](#exit-codes), decided before the upload; `0` does not mean clean                |
| `steps[].scan_status` | `success`, `failed`, `skipped`                                                                            |
| `steps[].gate`        | `passed`, `failed`, `disabled` (gate turned off, findings not judged) or `null` (not evaluated)           |
| `steps[].findings`    | Total in the report, any severity                                                                         |
| `steps[].exit_code`   | Code this step asks for; `0` with a failed `gate` or `scan_status` = failure set not to stop the pipeline |

In `full-scan`, `steps[].name` is the key used in `results`; a skipped or failed step has a `null` result there.

### `image_family` field

Enables routing/analytics across **trivy-hadolint**, **security-scanner**,
and **iac-scanner** in a single ingestion backend.

### `image` field

Records **which scanner image produced the report** and at which version/tag —
`target` answers _what was scanned_, `image` answers _what scanned it_. Useful
to reproduce a finding with the exact same toolchain and to spot reports still
coming from an outdated scanner.

| Field       | Source                                                  |
| ----------- | ------------------------------------------------------- |
| `name`      | `ARK_IMAGE_NAME`, falling back to `ARK_IMAGE_FAMILY`    |
| `version`   | `ARK_IMAGE_VERSION` (baked at build time)               |
| `tag`       | `ARK_IMAGE_TAG`, falling back to `version`              |
| `digest`    | `ARK_IMAGE_DIGEST` (only when provided)                 |
| `reference` | `name@digest` when the digest is known, else `name:tag` |

Fields with no value are emitted as `null`. The object is optional in the
schema, so reports generated before this field still validate.

### Validation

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

## Tests

```bash
# Unit tests, with mocked tools (bash, jq and git)
./tests/run-tests.sh

# Smoke test, with the real tools of the image (no network)
docker run --rm --network none --user app --entrypoint bash \
  -v "$PWD/tests:/tests:ro" security-scanner:latest /tests/run-smoke.sh
```

The CI runs both on the image it has just built, before publishing it. The smoke test exists because mocks do not notice
when a tool changes its contract: it checks, with secrets generated on the spot, that a secret blocks, a clean target
passes, a tool that fails exits with an error and `ARK_EXIT_CODE=0` only reports.

The unit suite covers:

- `is_true()`, `detect_ci_platform()`, `_first_nonempty()`
- `collect_metadata()` (auto-detect, precedence, null normalization)
- `parse_metadata_flags()` (including the parent-shell bugfix with `REMAINING_ARGS`)
- `collect_image_info()` (scanner image identity, fallbacks and `reference`)
- `wrap_ark_report()` (v1.4 envelope + `image_family` + `image` + `steps`), including a failed tool
- `_report_file_or_null()`
- `should_use_list_all_pkgs()` and `trivy_list_all_pkgs_flag()` (config does NOT receive it)
- `resolve_trivy_ignorefile()`
- `trivy_failure_gate()` (including missing, empty and truncated reports)
- `run_trivy_scan()` (server, local fallback and report of a previous run)
- `run_betterleaks()` (mode, redaction, config and failing closed) and `betterleaks_baseline_ignore_file()`
- `betterleaks_failure_gate()` (including the safe summary that never leaks the secret)
- `hadolint_failure_gate()` (report/gate split per level)
- `should_send_each_scan()`, `auto_send_report()` and `_post_scan_artifacts()` (send by default, opt-out and missing destination)
- `send_sbom_report()` (SBOM destination and report credentials not inherited, without leaking values in the log)
- `_send_to_url()` (`X-Ark-Payload` header)
- `tool_exit_code()` and `command_exit_code()` (per-tool override, invalid values, errors over gates)
- `do_full_scan()` (independent gates, failed and skipped steps, image SBOM or, without the image scan, source-code SBOM)

---

## Local build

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

## Official documentation

- [Trivy](https://trivy.dev/docs/latest/guide/)
  - [Release notes](https://github.com/aquasecurity/trivy/releases)
- [Hadolint](https://github.com/hadolint/hadolint)
  - [Release notes](https://github.com/hadolint/hadolint/releases)
- [Betterleaks](https://github.com/betterleaks/betterleaks)
  - [Release notes](https://github.com/betterleaks/betterleaks/releases)

---

## License

MIT — see `LICENSE` at the repository root.
