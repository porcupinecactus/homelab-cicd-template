# Native Homelabs CI/CD Pipeline Template

A reusable, security-first **GitHub Actions CI/CD template** and **GitHub Template Repository** for containerized homelab applications.

Each app lives in its own GitHub repository, inherits a hardened Docker + Compose baseline and an integrated **Best-Practice Architecture Lifecycle** (`.agents/skills/architecture-lifecycle/` + `docs/architecture/`), and calls the central reusable workflow (`reusable-container-cicd.yml`) with per-app settings for registry, image name, CPU architectures, tests, SAST/DAST security gates, and **`dev` → `test` → `prod`** promotion.

> See [docs/pipeline-architecture.md](./docs/pipeline-architecture.md) for full architecture, sequence, and governance diagrams, and [docs/brand-guidelines.md](./docs/brand-guidelines.md) for Native Homelabs branding standards.

## Pipeline Architecture

```mermaid
flowchart LR
    A["1. Quality & Lint\nTrivy FS Secret/Misconfig\nHadolint + Compose Check\nUnit Tests"] --> B["2. Build & Security Gate\nBuild Once\nTrivy Image Scan + SARIF\nMulti-Arch Push + SBOM + Attestation"]
    B -->|"develop / main / v*"| C["3. Deploy Dev\nImmutable @sha256\nHealthcheck + Rollback"]
    C -->|"main / v*"| D["4. Promote Test\nSame @sha256 Digest\nSmoke Test"]
    D -->|"v*.*.* tag or Manual Approval"| E["5. Release Prod\nSame @sha256 Digest\nGitHub Release"]
```

### Promotion Rules
| Trigger | Lint & Tests | Build & Trivy Gate | Push Image | Dev | Test | Prod |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| Pull Request (`develop`/`main`) | ✅ | ✅ | ❌ | ❌ | ❌ | ❌ |
| Push to `develop` | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ |
| Push to `main` | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| Tag `v*.*.*` (e.g., `v1.0.0`) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ (+ Release) |
| Manual (`workflow_dispatch`) | ✅ | ✅ | ✅ | Selectable (`dev`, `test`, or `prod`) | | |

---

## Creating a New App Repo From This Template

Once this template repo is published on GitHub (and marked as a Template Repository), spin up a new app repo, bootstrap its `dev`/`test`/`prod` environments, and clone it in **one command**:

```powershell
.\scripts\new-app.ps1 -AppName "my-new-app"
```

Or manually via `gh`:

```powershell
gh repo create my-new-app --template porcupinecactus/homelab-cicd-template --private --clone
cd my-new-app
```

Then open the cloned folder in **Antigravity IDE**—Antigravity automatically discovers `AGENTS.md` and the 4 reusable skills in `.agents/skills/`:

| Skill | What You Ask Antigravity | What It Handles For You |
| :--- | :--- | :--- |
| **`new-homelab-app`** | *"Start a new homelab app called X"* | Creates GitHub repo from template, sets up `dev`/`test`/`prod` (`prod` Required Reviewer on by default), clones locally, kicks off architecture review |
| **`architecture-lifecycle`** | *"Let's design this app / advance to the next gate"* | Leads with recommendations + clarifying questions across Principles → Design Brief → Roadmap & Seed Plan → Implementation & Evaluation → Operations & Change Mgmt |
| **`security-and-secrets`** | *"Audit security / onboard a deploy host / triage Trivy"* | Hardening audit, secret hygiene, dedicated ED25519 deploy keys via `gh secret set`, registry creds, and governed CVE waivers |
| **`evaluate-and-release`** | *"Let me test this locally / promote to dev, test, or prod"* | Boots locally with seed data (`test-local.ps1 -KeepRunning`) + PM test checklist, then drives Git/GitHub promotion & tracks `@sha256` digests |

> **Note:** Keep `homelab-cicd-template` **public** on a personal GitHub account so private app repos can call its reusable workflow (`workflow_call`). Never put secrets in this template repo.

### Customize Your App Pipeline
Edit `.github/workflows/ci-cd.yml` in the new app repo:
- **`registry`**: Defaults to `ghcr.io` (zero extra secrets needed). Override per app to `docker.io` or a self-hosted registry (and set `REGISTRY_USERNAME` / `REGISTRY_PASSWORD` secrets).
- **`image_name`**: Defaults to `<owner>/<repo>` in lowercase. Set explicitly if you want a custom image path.
- **`platforms`**: Defaults to `linux/amd64,linux/arm64` (x86 servers + Raspberry Pi/ARM). Set `linux/amd64` for faster single-arch builds.
- **`dockerfile_test_target` / `test_command`**: Runs your `Dockerfile`'s `test` stage and/or any custom shell test command.
- **`images`, `deploy_files`, `dast_compose_file`, `dast_url`**: For apps that ship several images, see [Multi-image apps](#multi-image-apps).
- **`ci_env_file`, `deploy_wait_timeout`, `dast_wait_timeout`**: For any app: CI-only compose values and slow-starting services, see the Other inputs table in [Multi-image apps](#multi-image-apps).

---

## Setting Up `dev`, `test`, and `prod` Environments

Bootstrap the three GitHub Environments on any new app repo:

```powershell
.\scripts\setup-environments.ps1 -Repo "porcupinecactus/my-new-app" -RequireProdApproval
```

Each environment (`dev`, `test`, `prod`) stays safely **skipped** during CI until you configure its target Docker host:

| Scope | Key | Kind | Example |
| :--- | :--- | :--- | :--- |
| Environment (`dev`/`test`/`prod`) | `DEPLOY_HOST` | Variable or Secret | `192.168.1.50` or `dev.homelab.local` |
| Environment (`dev`/`test`/`prod`) | `DEPLOY_USER` | Variable or Secret | `deploy` |
| Environment (`dev`/`test`/`prod`) | `DEPLOY_PATH` | Variable or Secret | `/opt/homelab/dev/my-new-app` |
| Environment (`dev`/`test`/`prod`) | `DEPLOY_PORT` | Variable (optional) | `22` |
| Environment (`dev`/`test`/`prod`) | `SSH_PRIVATE_KEY` | Secret | Dedicated deploy ED25519 private key |
| Environment (`dev`/`test`/`prod`) | `SSH_KNOWN_HOSTS` | Variable (optional) | Output of `ssh-keyscan <host>` |
| Environment (`dev`/`test`/`prod`) | `APP_URL` / `SMOKE_TEST_BASE_URL` | Variable (optional) | `https://dev.myapp.homelab.local` |
| Repo (only if not `ghcr.io`) | `REGISTRY_USERNAME` / `REGISTRY_PASSWORD` | Secret | Docker Hub or self-hosted registry creds |

During deployment, `deploy/deploy.sh` pulls the exact immutable `image@sha256:...` digests, runs `docker compose up -d --remove-orphans --wait`, and **automatically rolls back** if a container fails its healthcheck: all services roll back to the previous digest set.

> **Single-image callers: re-copy `deploy/deploy.sh` from this template.** Before the multi-image change, rollback was a no-op: the pipeline passed `IMAGE_REF` in the script's environment, and `docker compose` gives the environment precedence over `.env`, so the rollback re-applied the failing ref. The fixed script unsets every `IMAGE_REF*` variable before calling compose. The workflow cannot repair an old copy of the script, and your `ci-cd.yml` and `compose.yml` need no change. See [ADR-0001](./docs/architecture/adr/0001-multi-image-pipeline.md#decision).

**Compose project name.** On a **first** deploy (no `.deployed-image` yet **and** no container carrying this directory's `com.docker.compose.project.working_dir` label, so a stack started by hand counts as existing) `deploy.sh` writes `COMPOSE_PROJECT_NAME=<dir>-<env>` to the host `.env`, where `<dir>` is the last segment of `DEPLOY_PATH` and `<env>` is the environment (`dev`/`test`/`prod`), lowercased with characters outside `[a-z0-9_-]` turned into `-` and leading characters outside `[a-z0-9]` removed from `<dir>` (a directory name that leaves nothing gets no key and a `NOTICE` asking you to set `COMPOSE_PROJECT_NAME` yourself). This keeps `/opt/homelab/dev/my-new-app` and `/opt/homelab/prod/my-new-app` from sharing one project. It does nothing if `.env` already has a `COMPOSE_PROJECT_NAME` or `compose.yml` has a top-level `name:`. An **existing deployment is never renamed** (renaming orphans its containers and collides on published ports); it gets a `NOTICE` line in the deploy log instead, which names the project's current name. **Renaming a project starts it with new, empty named volumes** (volumes are prefixed with the project name), so a database would come up empty while its data stays in the old `<old-name>_<volume>`. Pick one of three options for an existing deployment:
- **Keep the current name** (recommended): add `COMPOSE_PROJECT_NAME=<current name>` to the host `.env`. Nothing is recreated and the `NOTICE` stops.
- **Rename and copy the volume data first**: copy each named volume's contents into the new `<new-name>_<volume>` volume before the first deploy under the new name, then set `COMPOSE_PROJECT_NAME=<dir>-<env>`.
- **Give the volume an explicit `name:`** in `compose.yml` (`volumes: { dbdata: { name: my-app-dbdata } }`), which no longer depends on the project name; do this while the project still has its current name, copying the data into the new volume once.

Do not use `docker compose down` followed by a rename as a shortcut: it leaves the data behind in the old volumes.

`deploy.sh` details worth knowing:
- Refs are limited to `[A-Za-z0-9._/:@-]` (they reach `sed` and `.env`); anything else exits 2 before any change is made.
- `.deployed-image` records the deployed set. A single-image app keeps the bare ref it always had; multi-image apps get `KEY=ref` lines. An invalid state file prints a `WARNING` and **disables rollback for that deploy**; the deploy itself continues.
- **Deploy lock.** `deploy.sh` takes an exclusive `flock` on `${DEPLOY_PATH}/.deploy.lock` before it reads any state and waits up to `LOCK_TIMEOUT` seconds (optional, positive integer, default `300`); on a timeout it exits 1. Without `flock` on the host it logs a `WARNING` and deploys without a lock. The lock file is never deleted. The workflow also serialises deploys per environment: each deploy job uses the concurrency group `deploy-<repository>-<environment name>` with `cancel-in-progress: false`, so two runs never deploy to one environment at once, only the newest pending run is kept, and tag and branch deploys to the same environment queue behind each other.
- **Allowed characters.** `APP_ENV` (the environment name) must match `^[A-Za-z0-9._-]+$`, `APP_VERSION` must match `^[A-Za-z0-9._+-]+$`, and a mismatch exits 2 before any change. In the workflow, `dev_environment`, `test_environment` and `prod_environment` must match `^[A-Za-z0-9._-]+$`; a release **tag** that does not match the `APP_VERSION` pattern fails the run (`Tag '<tag>' cannot be used as APP_VERSION`); a **branch** name has each character outside `[A-Za-z0-9._-]` replaced with `-` in the derived version; and `DEPLOY_PATH` must be an absolute path without a single quote.
- **Rollback.** When a failed `--wait` triggers a rollback (a valid previous set exists and differs from the new one), `deploy.sh` restores every previous image ref and also the previous `APP_VERSION` in `.env`. A failed deploy with no rollback (first deploy, unchanged set, invalid state file) leaves the new values in `.env`. `DEPLOY_FILES_SHA` is never rolled back.
- Tested by the `Deploy Script Tests` workflow (`.github/workflows/deploy-script-tests.yml`, runs `scripts/test-deploy.sh` with GNU and busybox `sed`).

---

## Multi-image apps

An app that ships several images (API, web front end, ...) passes a JSON array in the `images` input. The pipeline builds and scans each image in parallel, runs DAST against the assembled stack, publishes every image, and deploys all digests together with one atomic rollback. Design and rationale: [ADR-0001](./docs/architecture/adr/0001-multi-image-pipeline.md). A runnable app: [`examples/multi-image/`](./examples/multi-image/README.md).

When `images` is empty (the default) the pipeline runs in single-image mode, driven by `dockerfile`, `context`, `platforms`, `image_name` and `dockerfile_test_target`, with the compose placeholder `IMAGE_REF`.

**`images` entry keys** (all values are strings):

| Key | Required | Default | Meaning |
| :--- | :---: | :--- | :--- |
| `name` | yes | | `^[a-z0-9]([a-z0-9-]*[a-z0-9])?$` (no leading or trailing hyphen), unique. Drives the compose placeholder, cache scope and artifact names |
| `dockerfile` | | `./Dockerfile` | |
| `context` | | `.` | |
| `target` | | last stage | Build stage to publish |
| `test_target` | | skip | Stage run as the containerized test |
| `build_args` | | none | Newline-separated `KEY=VALUE`, used for both the scan and publish builds. **Never put credentials here**: values are recorded in the image history and in the provenance attestation, both pushed with the image (see Known limits below) |
| `platforms` | | the `platforms` input | |
| `image` | | `<owner>/<repo>-<name>` lowercased | Repository path without registry. A registry prefix (first segment containing `.` or `:`, or `localhost`) is rejected, and two entries resolving to the same image are rejected |

**Other inputs**

| Input | Meaning |
| :--- | :--- |
| `deploy_files` | Newline-separated repo paths (for example an edge proxy config) shipped to the host at their path relative to the `compose_file` directory. Must exist, be relative, inside that directory, contain no `..` and no empty or `.` segments (`a//b`, `a/./b`), and not target `.env`, `.deployed-image`, `.image-refs`, `.deploy.lock`, `deploy.sh`, `compose.yml` or the compose file's own name. The pipeline hashes the files into `DEPLOY_FILES_SHA`; compose does not notice a changed bind-mounted file, so **a changed file only recreates services that carry the label** `labels: { deploy.files.sha: "${DEPLOY_FILES_SHA:-}" }`. Add it to every service that mounts a deploy file ([example](./examples/multi-image/compose.yml)). Checked on pull requests too |
| `dast_compose_file` | Compose override merged over `compose_file` when the whole stack boots for DAST (CI-only settings such as dummy values). Multi-image only. It cannot satisfy a `${VAR:?}` in `compose_file`; use `ci_env_file` for that |
| `dast_url` | URL ZAP scans, the front door of the stack. Default `http://127.0.0.1:<dast_port>`. Multi-image only |
| `ci_env_file` | Repo-relative env file (no `..`) passed as `--env-file` to every `docker compose` call in the quality validation and in multi-image DAST. Use it for non-secret dummy values that `compose.yml` requires, such as `${DB_PASSWORD:?}`, since a runner has no host `.env` and compose interpolates each file before merging. Default none. The self-test uses [`examples/multi-image/ci.env`](./examples/multi-image/ci.env) |
| `deploy_wait_timeout` | Seconds the deploy waits for services to become healthy: forwarded to `deploy.sh` as `WAIT_TIMEOUT` and used as `--wait-timeout` by the no-`deploy.sh` fallback. Positive integer, default `60`. Raise it for slow starters (JVM, .NET) and for long dependency chains |
| `dast_wait_timeout` | Seconds to wait for the DAST target: the compose `--wait-timeout` (multi-image) and the readiness poll, one attempt per second, in **both** modes. Positive integer, default `180`. **Behaviour change for v1 callers:** the single-image readiness poll was 30 attempts and is now 180 by default; a container that never becomes ready now fails after 3 minutes instead of 30 seconds |
| `compose_file` | In multi-image mode with `enable_dast: true`, the file must exist: DAST without a compose file fails with an error. Set `enable_dast: false` for an app with no compose file |

**Build-time secrets (`BUILD_SECRETS`).** An optional `workflow_call` secret. Format: one `id=value` per line. The pipeline passes it to BuildKit for every build (the containerized test target, the scan build and the publish build), so a Dockerfile can read a secret without it entering the image:

```dockerfile
RUN --mount=type=secret,id=npm_token \
    NPM_TOKEN="$(cat /run/secrets/npm_token)" npm ci
```

```
npm_token=<value>
```

Set it as a repository or environment secret named `BUILD_SECRETS`; a caller with `secrets: inherit` gets it with no change to `ci-cd.yml`, otherwise forward it (`secrets: { BUILD_SECRETS: ${{ secrets.BUILD_SECRETS }} }`). **Every image receives the same set** (there is no per-image secret). The values are mounted only for the `RUN` that asks for them and are never recorded in the image history or the provenance attestation. This is the only safe route for credentials: `build_args` are recorded, so keep credentials out of them. **Pull requests from branches of the same repository build with the secrets too**, so anyone who can push a branch can read them by editing a Dockerfile; pull requests from forks get an empty value. Use a read-only, narrowly scoped token.

**Registry login for build and DAST.** `build-and-scan` and `dast` log in to the registry when credentials are available: `registry` is `ghcr.io` (the job token is used; both jobs request `packages: read`), or the `REGISTRY_PASSWORD` secret is set. That lets a build pull a private base image and the DAST stack pull a private image. With no credentials (for example a pull request from a fork on `docker.io`) the login is skipped and the build runs as before.

**Compose placeholders.** Each image is referenced from `compose.yml` as `IMAGE_REF_<NAME>`: the name upper-cased with `-` replaced by `_` (`api` becomes `${IMAGE_REF_API}`). Stock images (PostgreSQL, nginx) and `profiles` services need no placeholder. The quality job warns (`::warning::`, not an error, since build-only images are legitimate) when the compose file never reads a placeholder, which catches a misspelt `IMAGE_REF_MOBILE_WEB`.

**Requirements and behaviour**
- **Take the new `deploy/deploy.sh`.** A multi-image deploy with `enable_deploy: true` fails before touching the host if the repo's `deploy/deploy.sh` has no `IMAGE_REFS_FILE` support. The check runs in the quality job (pull requests too) and only when `enable_deploy` is true, so build-only repos need no `deploy.sh`.
- **DAST boots the real stack in CI**, so `compose_file` must start on a runner with no host `.env`: use `${VAR:-default}`, a plain `${VAR}` that `dast_compose_file` sets, or a `ci_env_file` for `${VAR:?}`. The on-demand full pen test needs a deployed test URL (`SMOKE_TEST_BASE_URL` / `APP_URL`).
- **Check names.** Per-image jobs are new: `Build & Scan Image (<name>)`, `Publish Image (<name>)`, `DAST (OWASP ZAP Baseline)`, `Collect Image Digests`. The aggregate job `Build, Scan & Publish Image` keeps the v1 name and runs on PRs too. **Only that aggregate check is safe to mark as required** in branch protection: the per-image `Publish Image (<name>)` legs are skipped on pull requests, so a required check with that name never reports and blocks the merge.
- **Run-level limits.** Two calls of the reusable workflow in one caller run collide on artifact names, so use one call per workflow file. Buildx cache scopes are per image, so single-image callers lose their cache once on upgrade, and the Trivy SARIF category is now `trivy-<name>`.

**Known limits**
- Matrix legs fail fast: if one publish leg fails, mutable tags (`latest`, branch) may already have moved for other images. Digests are unaffected and nothing deploys.
- The `IMAGE_REFS_FILE` support check on the caller's `deploy.sh` is a plain `grep`, so a comment mentioning it satisfies it.
- Bracketed IPv6 registry hosts are rejected.
- Rollback restores image digests, not `compose.yml` or `deploy_files`, and a service added in the failed release keeps its new ref.
- In the example app, the edge proxy's own errors on `/api/` carry no security headers.
- **Build-time secrets cover `secrets:` only.** Use the `BUILD_SECRETS` secret above. `build_args` are still recorded in the image history and in the provenance attestation that is pushed with the image, so never put credentials there (not even through `${{ vars.* }}`). BuildKit `ssh:` forwarding is not exposed. All images share one `BUILD_SECRETS` set. Decision: [ADR-0001](./docs/architecture/adr/0001-multi-image-pipeline.md#decision).
- DAST is the ZAP baseline spider against one front-door URL, so API-only backends get little coverage and there is no OpenAPI scan mode.
- Fully non-HTTP apps (workers, queues) set `enable_dast: false`; mixed apps are scanned through the front door only.
- `.trivyignore`, `.zap/rules.tsv` and `.hadolint.yaml` are repo-global: a waiver applies to every image.
- Trivy, Hadolint and the build scan cover the built images only. Stock images in the compose file (PostgreSQL, nginx) are not scanned, are not part of the digest set (so neither pinned nor rolled back; pin them by digest in `compose.yml`), and scan and DAST run on the `linux/amd64` variant even when `platforms` excludes it.
- Rollback does not undo a migration, and deploys are not blue/green (services are recreated in dependency order, so old and new versions overlap briefly), so use expand/contract migrations; rolling back from multi-image to a single-image release has nothing meaningful to restore, because the old compose file is already overwritten and `--remove-orphans` removed the old service.
- Registries must use TLS with a certificate the runner trusts; plain-HTTP and custom-CA registries need Buildx configuration the workflow cannot take.
- In multi-image mode `image_name`, `dockerfile`, `context` and `dockerfile_test_target` are ignored (use the per-image keys), `dast_port` is the host port of the front door, and the containerized test build receives no `build_args`.
- The host needs a Docker Compose v2 that supports `up --wait --wait-timeout` and `service_completed_successfully` under `--wait`; this was verified on Compose v5.5.1 only.
- Scan images and digest files travel as workflow artifacts with a one-day retention, so "Re-run failed jobs" after a day fails at the artifact download; push again instead. Scan-image artifacts also count against the Actions artifact quota; each image's size in MiB is written to the `build-and-scan` step summary (`Scan image <name>: <n> MiB`).
- The no-`deploy.sh` fallback (a repo without `deploy/deploy.sh`) does not persist `DEPLOY_FILES_SHA` to the host `.env`, so a manual `docker compose up` on such a host sees an empty hash and recreates the labelled services once.
- **Version.** These changes are proposed as `v1.1.0` (moving `v1`); that tag does not exist until it is released, although the `deploy.sh` error message already says "v1.1.0 or later".

Self-tests: `.github/workflows/self-test-single.yml` and `.github/workflows/self-test-multi.yml` call the workflow by local path, one call per file.

---

## Testing Locally With Docker Desktop

Run the one-command PM/Executive verification script (checks architecture governance docs, validates Compose, runs containerized unit tests, boots the hardened app, and probes `/healthz`):

```powershell
# Windows — Automated pass/fail check (cleans up automatically)
.\scripts\test-local.ps1

# Windows — Keep container running at http://localhost:8080 for hands-on testing
.\scripts\test-local.ps1 -KeepRunning
```

On macOS, Linux, or WSL:

```bash
./scripts/test-local.sh
./scripts/test-local.sh --keep-running
```

Or run Docker Compose commands directly:

```powershell
# Run unit tests inside the Docker test stage
docker build --target test .

# Build and run the app locally on http://localhost:8080
docker compose -f compose.yml -f compose.dev.yml up --build

# Check health endpoint (in another terminal)
Invoke-RestMethod http://localhost:8080/healthz

# Stop and clean up
docker compose -f compose.yml -f compose.dev.yml down
```
