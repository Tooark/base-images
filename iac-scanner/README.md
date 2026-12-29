# iac-scanner

Infrastructure-as-code scanner of the **ark-\*** family for **OpenTofu** and **Terraform**. It runs **Trivy**,
**TFLint**, **Checkov** and **Conftest** through a single CLI wrapper (`ark-tools`), with one report and one exit code.

It reads the code only: no plan, no state, no cloud credentials. To scan images, dependencies, secrets and Dockerfiles,
use [security-scanner](../security-scanner/README.md).

🌍 **Languages:** ![USA Flag](https://flagcdn.com/w20/us.png) **English (this file)** · [![Brazil Flag](https://flagcdn.com/w20/br.png) Português](https://github.com/Tooark/base-images/blob/main/iac-scanner/README.pt-BR.md)

---

## Table of contents

- [What each tool checks](#what-each-tool-checks)
- [Image tags](#image-tags)
- [Image contents](#image-contents)
- [Quick start](#quick-start)
- [Available commands](#available-commands)
- [OpenTofu files (`.tofu`)](#opentofu-files-tofu)
- [Conftest: your own policies](#conftest-your-own-policies)
- [Environment variables](#environment-variables)
- [Failure gates](#failure-gates)
- [Exit codes](#exit-codes)
- [Accepting a finding](#accepting-a-finding)
- [Adopting it in an existing project](#adopting-it-in-an-existing-project)
- [Remote modules](#remote-modules)
- [Reports](#reports)
- [Webhook](#report-delivery-webhook)
- [Network access](#network-access)
- [Known limits](#known-limits)
- [Pipelines](#pipelines)
- [Tests](#tests)
- [Local build](#local-build)
- [License](#license)

---

## What each tool checks

| Tool     | Looks for                                                                                       | Runs                       |
| -------- | ----------------------------------------------------------------------------------------------- | -------------------------- |
| Trivy    | Insecure configuration, with severity (e.g. SSH open to the internet)                           | always                     |
| TFLint   | Errors that only show up on apply (e.g. an instance type that does not exist) and bad practices | always                     |
| Checkov  | Security and compliance policies, including relations between resources                         | always                     |
| Conftest | Your own rules, written in Rego (e.g. every instance must have an owner tag)                    | only when it gets policies |

Trivy and Checkov overlap: the same problem may appear once in each. Choose the tools with `--tools`.

---

## Image tags

| Tag                                              | Description   |
| ------------------------------------------------ | ------------- |
| `ghcr.io/tooark/iac-scanner:<MAJOR.MINOR.PATCH>` | Full version  |
| `ghcr.io/tooark/iac-scanner:<MAJOR.MINOR>`       | Short version |
| `ghcr.io/tooark/iac-scanner:<MAJOR>`             | Major track   |
| `ghcr.io/tooark/iac-scanner:latest`              | Latest stable |

---

## Image contents

| Item              | Description                                                                                  |
| ----------------- | -------------------------------------------------------------------------------------------- |
| Base              | `debian:13-slim`                                                                             |
| Trivy             | `/usr/local/bin/trivy`                                                                       |
| TFLint            | `/usr/local/bin/tflint`, with the AWS, Azure and Google Cloud rules in `/opt/tflint/plugins` |
| Checkov           | `/usr/local/bin/checkov` (Python environment in `/opt/checkov`)                              |
| Conftest          | `/usr/local/bin/conftest`                                                                    |
| CLI wrapper       | `/usr/local/bin/ark-tools`                                                                   |
| JSON Schemas      | `/usr/local/share/ark-tools/` (`ARK_REPORT_SCHEMA` and `ARK_IAC_REPORT_SCHEMA`)              |
| TFLint config     | `/usr/local/share/ark-tools/tflint.hcl`, used when the project has none                      |
| Licenses          | `/usr/share/doc/ark-tools/licenses`                                                          |
| Runtime deps      | `bash`, `curl`, `jq`, `git`, `python3`, `ca-certificates`, `gosu`                            |
| Default user      | `app` (non-root, uid 1000)                                                                   |
| `WORKDIR`         | `/workspace`                                                                                 |
| Reports directory | `REPORT_DIR=/reports`                                                                        |
| Platforms         | linux/amd64 and linux/arm64                                                                  |

OpenTofu and Terraform are **not** in the image: the tools read the files directly.

---

## Quick start

```bash
mkdir -p scan-reports && chmod 777 scan-reports
docker run --rm \
  -v "$PWD":/workspace:ro \
  -v "$PWD/scan-reports":/reports \
  ghcr.io/tooark/iac-scanner:latest \
  full-scan
```

> The container runs as uid 1000. If `scan-reports` does not exist, Docker creates it as root and the container cannot
> write to it: the log then warns that the reports went to `/tmp/ark-reports`, inside the container.

What blocks is marked with `x` in the log:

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

## Available commands

| Command                | Aliases           | What it runs                                    |
| ---------------------- | ----------------- | ----------------------------------------------- |
| `full-scan [path]`     | `all`             | All tools, one report                           |
| `config-scan [path]`   | `cs`, `cfg-scan`  | Trivy                                           |
| `tflint-scan [path]`   | `tl`, `tflint`    | TFLint                                          |
| `checkov-scan [path]`  | `ck`, `checkov`   | Checkov                                         |
| `conftest-scan [path]` | `ct`, `conftest`  | Conftest; needs `--policy` or `CONFTEST_POLICY` |
| `send-report <file>`   | `send`            | Sends a report again                            |
| `version`              | `-v`, `--version` | Versions of the image and of the tools          |
| `help`                 | `-h`, `--help`    | Help, with every variable                       |

- Without `[path]`, the target is the project directory of the CI, `/workspace` or the current directory, in this order.
- `full-scan` takes `--tools trivy,tflint,checkov,conftest` and `--policy <paths>`.
- Every scan command takes `--branch`, `--commit`, `--user`, `--repository|--repo` and `--tag`, which fill the metadata
  of the report. Without them, the values come from `CI_BRANCH`, `CI_COMMIT`, `CI_USER`, `CI_REPOSITORY` and `CI_TAG`,
  then from the CI (GitLab, GitHub, Azure DevOps, Bitbucket, Jenkins), then from git.
- In single-tool commands, what comes after `--` goes to the tool: `checkov-scan infra -- --skip-check CKV_AWS_24`.

---

## OpenTofu files (`.tofu`)

None of the four tools reads `.tofu`: they skip the file and exit with success, as if there was nothing wrong. So, when
the project has `.tofu` or `.tofu.json` files, `ark-tools` makes a temporary copy in which they are named `.tf` and
`.tf.json`, scans the copy and deletes it.

- The project is never changed, and can be mounted `:ro`.
- Logs and reports show the original name (`main.tofu:27`).
- When `main.tf` and `main.tofu` are in the same directory, only `main.tofu` counts, as in OpenTofu.
- Only the target is copied. If it uses modules from outside it (`source = "../../modules/net"`), scan a directory that
  has both, such as the root of the project; the scan stops with an error that says so.
- Only the name changes, not the content. Syntax that only OpenTofu has is up to each tool: what it cannot parse is an
  [execution error](#exit-codes), not a clean result. One case is known, in [Known limits](#known-limits).

The report lists the converted files and the ones left out in `opentofu`.

---

## Conftest: your own policies

[Conftest](https://www.conftest.dev/) checks files against rules that you write in Rego. The image has no rules of its
own, so it only runs when it gets policies:

```bash
docker run --rm -v "$PWD":/workspace:ro ghcr.io/tooark/iac-scanner:latest \
  full-scan --policy policy
```

A policy in `policy/tags.rego`:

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

- `deny` and `violation` rules block; `warn` rules only report, unless `CONFTEST_FAIL_ON_WARN=true`.
- Without policies, `full-scan` skips Conftest, and says so in the log if the project has a `policy/` directory with
  Rego files. `conftest-scan` without policies is invalid usage (exit 2).
- A policy path that does not exist, a policy with an error, or policies in which no rule was evaluated are errors
  (exit 2): the alternative would be a check that never checks anything.
- Policies receive the `.tf` and `.tofu` files. To check others, use `CONFTEST_FILES`, e.g. `*.tf,k8s/*.yaml`.

---

## Environment variables

### Exit code

| Variable             | Default         | Description                                                          |
| -------------------- | --------------- | -------------------------------------------------------------------- |
| `ARK_EXIT_CODE`      | `1`             | Exit code when a tool finds something that blocks; `0` = report only |
| `TRIVY_EXIT_CODE`    | `ARK_EXIT_CODE` | Overrides it for Trivy                                               |
| `TFLINT_EXIT_CODE`   | `ARK_EXIT_CODE` | Overrides it for TFLint                                              |
| `CHECKOV_EXIT_CODE`  | `ARK_EXIT_CODE` | Overrides it for Checkov                                             |
| `CONFTEST_EXIT_CODE` | `ARK_EXIT_CODE` | Overrides it for Conftest                                            |

Values from `0` to `255`; empty counts as not set, and an invalid value logs a warning and becomes `1`.

### Full-scan

| Variable               | Default                         | Description                                   |
| ---------------------- | ------------------------------- | --------------------------------------------- |
| `FULL_SCAN_PATH`       | auto-detect                     | Project directory                             |
| `FULL_SCAN_TOOLS`      | `trivy,tflint,checkov,conftest` | Tools to run; same as `--tools`               |
| `IAC_LOG_MAX_FINDINGS` | `20`                            | Max findings of each tool itemized in the log |

### Trivy

| Variable                  | Default                            | Description                                                             |
| ------------------------- | ---------------------------------- | ----------------------------------------------------------------------- |
| `TRIVY_SEVERITY`          | `UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL` | Severities included in the report                                       |
| `TRIVY_SEVERITY_FAIL`     | `HIGH,CRITICAL`                    | Severities that block                                                   |
| `TRIVY_IGNOREFILE`        | `.trivyignore` of the project      | Path to another ignore file                                             |
| `TRIVY_TIMEOUT`           | `10m`                              | Timeout                                                                 |
| `TRIVY_FORMAT`            | `json`                             | `sarif`, `table` etc. write an extra report; the JSON is always written |
| `TRIVY_OUTPUT`            | per command                        | Path of that extra report                                               |
| `TRIVY_SKIP_CHECK_UPDATE` | `false`                            | `true` uses the checks built into Trivy, without downloading            |

### TFLint

| Variable               | Default                      | Description                                                                                               |
| ---------------------- | ---------------------------- | --------------------------------------------------------------------------------------------------------- |
| `TFLINT_CONFIG`        | `.tflint.hcl` of the project | Path to another config. With neither, the image config is used (terraform, aws, azurerm and google rules) |
| `TFLINT_FAILURE_LEVEL` | `error`                      | Gate level: `error`, `warning`, `notice`, `none`                                                          |
| `TFLINT_INIT`          | `false`                      | `true` downloads the plugins the config asks for and the image does not have                              |

### Checkov

| Variable                    | Default     | Description                                                                                                                                                 |
| --------------------------- | ----------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `CHECKOV_FAIL_ON_FINDINGS`  | `true`      | `false` turns the gate off: findings are reported but never block                                                                                           |
| `CKV_CHECK`                 | empty       | Runs only these checks, comma-separated                                                                                                                     |
| `CKV_SKIP_CHECK`            | empty       | Skips these checks, comma-separated                                                                                                                         |
| `CKV_FRAMEWORK`             | IaC formats | Frameworks to check: `terraform`, `terraform_json`, `terraform_plan`, `cloudformation`, `kubernetes`, `ansible`, `arm`, `bicep` and `serverless` by default |
| `DOWNLOAD_EXTERNAL_MODULES` | `false`     | `true` downloads the remote modules and checks their code                                                                                                   |
| `CHECKOV_SKIP_DOWNLOAD`     | `true`      | `false` asks the Prisma Cloud API for the documentation link of each check                                                                                  |

Checkov also reads `.checkov.yaml` in the project root.

### Conftest

| Variable                | Default                 | Description                                                      |
| ----------------------- | ----------------------- | ---------------------------------------------------------------- |
| `CONFTEST_POLICY`       | empty                   | Policy files or directories, comma-separated; same as `--policy` |
| `CONFTEST_DATA`         | empty                   | Data files or directories for the policies, comma-separated      |
| `CONFTEST_NAMESPACE`    | all                     | Rego packages to evaluate, comma-separated                       |
| `CONFTEST_FILES`        | `.tf` and `.tofu` files | Files the policies receive, as comma-separated patterns          |
| `CONFTEST_COMBINE`      | `false`                 | `true` gives all files to the policy at once                     |
| `CONFTEST_FAIL_ON_WARN` | `false`                 | `true` makes `warn` rules block too                              |

### Webhook and reports

| Variable                | Default    | Description                                                                             |
| ----------------------- | ---------- | --------------------------------------------------------------------------------------- |
| `REPORT_DIR`            | `/reports` | Reports directory                                                                       |
| `REPORT_URL`            | empty      | Comma-separated URLs; without it no report is sent                                      |
| `REPORT_TOKEN`          | empty      | Bearer token                                                                            |
| `REPORT_HEADERS`        | empty      | Extra headers, one per line                                                             |
| `REPORT_METHOD`         | `POST`     | HTTP method                                                                             |
| `REPORT_TIMEOUT`        | `120`      | Seconds allowed for each upload                                                         |
| `REPORT_FAIL_ON_ERROR`  | `false`    | `true` fails the pipeline if the upload fails                                           |
| `REPORT_SEND_EACH_SCAN` | `true`     | `false` stops single commands from sending; `full-scan` and `conftest-scan` always send |

### Image identity and log colors

`ARK_IMAGE_TAG` and `ARK_IMAGE_DIGEST` record in the report the exact tag and digest in use, which only the caller knows.
Colors are on in a terminal and in CI. With `docker run` inside a job, pass `-e FORCE_COLOR=1`; `NO_COLOR=1` turns them off.

---

## Failure gates

| Tool     | Blocks on                    | Adjust with                                  |
| -------- | ---------------------------- | -------------------------------------------- |
| Trivy    | `HIGH` and `CRITICAL`        | `TRIVY_SEVERITY_FAIL`                        |
| TFLint   | `error`                      | `TFLINT_FAILURE_LEVEL`                       |
| Checkov  | any failed check             | `CKV_SKIP_CHECK`, `CHECKOV_FAIL_ON_FINDINGS` |
| Conftest | `deny` and `violation` rules | `CONFTEST_FAIL_ON_WARN`                      |

Checkov only gives severities to Prisma Cloud customers, so its gate cannot be set by severity. Findings that do not
block still go to the log and to the report.

### Exit codes

Every tool runs to the end, even when a previous one found something or failed. Only then does `ark-tools` decide the
exit code:

| Code | Meaning                                                                |
| ---- | ---------------------------------------------------------------------- |
| `0`  | Nothing blocked, or what failed is set not to stop the pipeline        |
| `1`  | A gate blocked: there are findings                                     |
| `2`  | Error: a tool failed, a file could not be read or the usage is invalid |

| To                                   | Set                                       |
| ------------------------------------ | ----------------------------------------- |
| Only report, whatever the tools find | `ARK_EXIT_CODE=0`                         |
| Not stop on one tool                 | `CHECKOV_EXIT_CODE=0`                     |
| Stop on one tool only                | `ARK_EXIT_CODE=0` and `TRIVY_EXIT_CODE=1` |
| Use another code when a gate blocks  | `ARK_EXIT_CODE=10`                        |

- **OpenTofu or Terraform code that cannot be read or parsed is an error (`2`)**, even when the tool itself ignores it and exits with
  success, as Trivy and Checkov do. The report lists each one in `errors`.
- `2` wins over any gate, because the scan is incomplete. Between gates, the highest code wins.
- With `0` nothing is hidden: the log shows the failure and says it does not stop the pipeline. This includes **a tool
  that failed to run**, highlighted as `EXECUTION FAILED`, in red, and with `scan_status: "failed"` in the report.
- Even with `0`, invalid usage exits with `2`, and so does a failed upload with `REPORT_FAIL_ON_ERROR=true`.

---

## Accepting a finding

The best place is a comment next to the code, which also works in `.tofu` files:

```hcl
resource "aws_security_group" "ssh" {
  #checkov:skip=CKV_AWS_24:only reachable from the VPN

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

For the whole project: `.trivyignore` (one ID per line), `.tflint.hcl` (`rule "<name>" { enabled = false }`) and
`.checkov.yaml` or `CKV_SKIP_CHECK`.

---

## Adopting it in an existing project

Checkov blocks on any failed check, so the first run of an existing project will almost certainly fail. A way to start:

1. Run with `ARK_EXIT_CODE=0` and read the report.
2. Let the other tools block and keep Checkov only reporting: remove `ARK_EXIT_CODE` and set `CHECKOV_EXIT_CODE=0`.
3. Fix or accept the Checkov findings, then remove `CHECKOV_EXIT_CODE`.

`CHECKOV_FAIL_ON_FINDINGS=false` also keeps Checkov only reporting, but still exits with `2` if it fails to run.

---

## Remote modules

The code of a module that comes from a registry or from git is not in the project. When it cannot be read, the scan goes
on without it, and the report says so in `warnings`. To check it too:

- run `tofu init -backend=false` before the scan: the tools use the copy in `.terraform/modules`; or
- set `DOWNLOAD_EXTERNAL_MODULES=true` for Checkov. Trivy already tries to download them.

---

## Reports

`full-scan` writes to `REPORT_DIR`:

| File                                                                | Content                                                        |
| ------------------------------------------------------------------- | -------------------------------------------------------------- |
| `ark-iac-report.json`                                               | **Findings of all tools in one format** (`ark-iac-report` 1.0) |
| `full-scan-report.json`                                             | Envelope `ark-report-tools` 1.4, the one sent to `REPORT_URL`  |
| `trivy-config.json`, `tflint.json`, `checkov.json`, `conftest.json` | Output of each tool                                            |

Single commands write `ark-iac-report-<command>.json` and `ark-report-<command>.json`.

### `ark-iac-report`: the findings

Made to be read by a person, a dashboard or a script without knowing the format of each tool. Schema:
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

- `scan_status: "failed"` means the list may be incomplete: see `errors`.
- `warnings` has what was left out without failing the scan, e.g. a module that was not downloaded, or a target without
  any `.tf` or `.tofu` file, which usually means a wrong path.
- `severity` is the one the tool gave, without conversion between scales, and `null` in Checkov. To know what stopped the
  pipeline, use `blocking`.

```bash
# What blocks, one per line
jq -r '.findings[] | select(.blocking) | "\(.file):\(.start_line) \(.rule_id) \(.message)"' scan-reports/ark-iac-report.json
```

### `ark-report-tools`: the envelope

The same envelope of security-scanner, so a backend that already receives it can take this image too: tell them apart by
`image_family` (`iac-scanner`). It has the original output of each tool in `results` and the `ark-iac-report` above in
`iac_report`. Schema:
[`schemas/ark-report-tools.schema.v1.4.json`](schemas/ark-report-tools.schema.v1.4.json).

> The envelope has no command of its own for Conftest: `conftest-scan` appears in it as a `full-scan` with the other three
> steps skipped. `iac_report.command` has the real one.

---

## Report delivery webhook

With `REPORT_URL` set, every scan command sends its envelope when it finishes, including when a gate blocks or a tool
fails. The request has the `X-Ark-Payload: report` header.

```bash
docker run --rm \
  -v "$PWD":/workspace:ro \
  -e REPORT_URL="https://hub.example.com/api/reports" \
  -e REPORT_TOKEN \
  ghcr.io/tooark/iac-scanner:latest full-scan
```

---

## Network access

The image works without network (`docker run --network none`). With it, this is what goes out:

| Who      | What                                                       | Turn off with                                                                  |
| -------- | ---------------------------------------------------------- | ------------------------------------------------------------------------------ |
| Trivy    | Downloads the latest checks; without network, uses its own | `TRIVY_SKIP_CHECK_UPDATE=true`                                                 |
| Trivy    | Tries to download the remote modules                       | run `tofu init -backend=false` before                                          |
| TFLint   | Nothing                                                    | on only with `TFLINT_INIT=true`                                                |
| Checkov  | Nothing. It never sends results to Prisma Cloud            | on only with `CHECKOV_SKIP_DOWNLOAD=false` or `DOWNLOAD_EXTERNAL_MODULES=true` |
| Conftest | Nothing                                                    | —                                                                              |

Usage data and version checks of the tools are off.

---

## Known limits

- **Only OpenTofu and Terraform files that cannot be parsed are errors.** Other formats never fail the scan, because the
  file may not even be IaC, such as an IAM policy template read with `templatefile`: a JSON that Checkov cannot parse goes
  to `warnings`, and Trivy and Checkov silently ignore malformed YAML, such as a Kubernetes manifest.
- In `.tf.json` files, Trivy does not read nested blocks written as a list (`"ingress": [{ ... }]`) and may miss a
  problem there. Checkov does.
- Provider `for_each`, which only OpenTofu has, breaks the TFLint rule `terraform_required_providers`: turn that rule off
  in `.tflint.hcl`.
- `.tflint.hcl` files that ask for a plugin or version that is not in the image need `TFLINT_INIT=true`. `version` prints
  the versions of the AWS, Azure and Google rules that are.
- The versions of the four tools are pinned, but not the ones of the Python dependencies of Checkov: two builds of the same
  image version may differ in them.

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
          mkdir -p scan-reports && chmod 777 scan-reports # the container runs as uid 1000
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

Complete examples, with every variable and its default:

- Local: [samples/iac-scanner-local.sh](../samples/iac-scanner-local.sh)
- GitHub Actions: [samples/iac-scanner-github-actions.yml](../samples/iac-scanner-github-actions.yml)
- GitLab CI: [samples/iac-scanner-gitlab-ci.yml](../samples/iac-scanner-gitlab-ci.yml)

---

## Tests

```bash
# Unit tests, with the tools mocked (bash and jq)
./tests/run-tests.sh

# Smoke test, with the real tools of the image (no network)
docker run --rm --network none --user app --entrypoint bash \
  -v "$PWD/tests:/tests:ro" iac-scanner:latest /tests/run-smoke.sh
```

CI runs both on the image it has just built, before publishing. The smoke test checks, with the real tools, that a
problem blocks, clean code passes, `.tofu` gives the same result as `.tf`, an unreadable file exits with `2`, and the
reports follow the schemas.

The functions shared with security-scanner are copies, because each image is built from its own directory. To change one,
change both: `python3 -m unittest discover -s script/tests` fails when they differ.

---

## Local build

```bash
./script/build-and-run-local.sh build iac-scanner
```

The versions come from [`versions.env`](../versions.env).

---

## Official documentation

- [Trivy](https://trivy.dev/docs/latest/guide/) · [release notes](https://github.com/aquasecurity/trivy/releases)
- [TFLint](https://github.com/terraform-linters/tflint) · [release notes](https://github.com/terraform-linters/tflint/releases)
- [Checkov](https://www.checkov.io/) · [release notes](https://github.com/bridgecrewio/checkov/releases)
- [Conftest](https://www.conftest.dev/) · [release notes](https://github.com/open-policy-agent/conftest/releases)

---

## License

The files of this repository are MIT: see `LICENSE` in the repository root. The tools keep their own licenses, which are
in the image, in `/usr/share/doc/ark-tools/licenses`:

| Tool                     | License                                                     |
| ------------------------ | ----------------------------------------------------------- |
| Trivy, Checkov, Conftest | Apache-2.0                                                  |
| TFLint                   | MPL-2.0, with parts that came from Terraform under BUSL-1.1 |
| TFLint rules             | MPL-2.0                                                     |

BUSL-1.1 allows using TFLint to check your code, commercially included. What it does not allow is offering a paid product
that competes with the ones of the licensor of Terraform (IBM, which owns HashiCorp).
