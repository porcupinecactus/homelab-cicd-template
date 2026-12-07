# ADR-0001: Multi-Image (Multi-Service) Support in the Reusable Pipeline

- **Status:** Accepted
- **Date:** 2026-12-06
- **Architecture Gate:** Gate 5 (Operations & Change Mgmt)
- **Deciders:** Executive Sponsor (PM) & Lead Architect

## Context
`reusable-container-cicd.yml` builds, scans, publishes and deploys exactly **one** image. A single `dockerfile` / `context`
pair feeds the build, the job emits one `image_ref`, the compose file carries one `${IMAGE_REF}` placeholder, the DAST scan
boots one container with `docker run`, and `deploy/deploy.sh` records and rolls back one digest.

Real homelab apps are often several images deployed together: an API, a web front end, a static SPA, plus stock services
(PostgreSQL, an nginx edge) and one-shot tool jobs behind compose `profiles`. Today such an app can only use the pipeline by
forking it. The motivating consumer is a workspace monorepo that builds three images (api, web, mobile-web) from one context,
fronted by a stock nginx edge whose config file is bind-mounted, with a web image whose API URL is a **build arg** (baked at
build time, so a runtime env var cannot replace it).

Constraints:
- Every existing caller pins `@v1`. Single-image callers must keep working with **no change** to their `ci-cd.yml`,
  `compose.yml` or `deploy/deploy.sh`.
- `deploy/deploy.sh` lives in each **caller's** repo (copied from the template at creation), not in this repo. Old copies stay
  in the field indefinitely.
- Build Once, Promote Digest and "nothing is pushed until the security gates pass" are existing guarantees and must hold.

## Options Considered

### 1. Input shape
1. **A JSON `images` input driving a build matrix (Recommended).** One call per app; images built in parallel; each image
   carries its own Dockerfile, context, test target, build args and platforms. Cons: matrix job outputs do not aggregate per
   leg (the last leg to finish wins), so digests must be gathered through artifacts by a collect job.
2. **Several build-only calls plus one deploy-only call.** No matrix plumbing. Cons: the caller wires digests between calls by
   hand, promotion flags are computed several times, and an atomic multi-service deploy needs a new deploy-only entry point
   anyway.

### 2. One code path or two
1. **One path: single-image is a list of one (Recommended).** When `images` is empty, the legacy inputs are normalised into a
   one-entry list with placeholder `IMAGE_REF`. Every fix lands once. Cons: the old single job `Build, Scan & Publish Image`
   splits into matrix jobs with new names (`Build & Scan Image (app)`, `Publish Image (app)`). Mitigated: a final aggregate
   job keeps the exact old name, so branch protection that requires it keeps working (see Decision, "Check names").
2. **Parallel single and multi jobs gated on `images`.** Check names unchanged. Cons: duplicates ~400 lines of security-gate
   logic that will drift.

### 3. DAST ordering
1. **Build and scan each image → DAST the assembled stack → publish (Recommended).** Preserves "nothing is pushed until DAST
   passes". Publishing rebuilds from the per-image build cache. Cons: two build passes per image (the second mostly cached);
   scan images travel between jobs as `docker save` artifacts.
2. **Publish, then DAST the pushed digests before deploy.** Simpler. Cons: images that fail DAST still sit in the registry
   (they never deploy, but they are published).

### 4. Deploy job duplication
The three deploy jobs are near-identical. **Leave the duplication (Recommended)** and apply the same change to each, keeping
this change reviewable; consolidation is a separate change.

## Decision

**Inputs.** A new optional `images` input: a JSON array, one object per built image.

| Key | Required | Default | Meaning |
|---|---|---|---|
| `name` | yes | — | `^[a-z0-9]([a-z0-9-]*[a-z0-9])?$`, unique. Drives the placeholder, cache scope and artifact names. |
| `dockerfile` | no | `./Dockerfile` | |
| `context` | no | `.` | |
| `target` | no | `""` (last stage) | Build stage to publish. |
| `test_target` | no | `""` (skip) | Stage run as the containerized test, like `dockerfile_test_target`. |
| `build_args` | no | `""` | Newline-separated `KEY=VALUE`, passed to both scan and publish builds. |
| `platforms` | no | the `platforms` input | |
| `image` | no | `<owner>/<repo>-<name>` lowercased | Repository path without registry (a registry prefix is rejected). Resolved images must be unique. |

When `images` is empty the legacy inputs become one entry: `name: app`, placeholder `IMAGE_REF`, image `image_name` or
`<owner>/<repo>`, `test_target: dockerfile_test_target`. Single-image behaviour is otherwise unchanged.

**Placeholders.** Each image's compose placeholder is `IMAGE_REF_<NAME>` (name upper-cased, `-` → `_`), e.g. `IMAGE_REF_API`.
The single-image placeholder stays `IMAGE_REF`. Images that are not built (postgres, nginx) and `profiles` services need
nothing: compose pulls stock images and does not start profile services on `up`. A profile job that reuses a built image
references that image's placeholder.

**Jobs.** `plan` (normalise and validate `images`, compute version and promotion flags, emit the matrix) →
`build-and-scan` (matrix: Hadolint, test target, local amd64 build, Trivy gate, save the scan image as an artifact) →
`dast` (one job: single image is `docker run` as today; multi-image is `docker compose up --wait` of the whole stack, then
ZAP against one front-door URL) → `publish` (matrix: multi-arch push with SBOM, provenance and attestation, digest written to
an artifact) → `collect` (merge digests into `IMAGE_REFS`) → deploy jobs.

**Check names.** A final job named exactly `Build, Scan & Publish Image` (the pre-split name) succeeds only when every
build-and-scan leg succeeded, DAST succeeded (or was disabled by `enable_dast: false`), and, on non-PR events, `collect`
succeeded. It runs on PRs too, so a required check keeps reporting. Jobs use `!cancelled()`, never `always()`, so a cancelled
run cannot slip past a gate.

**DAST target.** One URL: the front door (edge proxy or web). New inputs `dast_compose_file` (optional override merged over
`compose_file` for CI-only settings) and `dast_url` (default `http://127.0.0.1:<dast_port>`). Scanning every container is out
of scope.

**Deploy.** The deploy jobs copy an `.image-refs` file (`KEY=ref` lines) to the host and run `deploy.sh` with
`IMAGE_REFS_FILE`; every deploy also passes `IMAGE_REF` (the first ref of the set), which an old caller `deploy.sh` reads while
ignoring `IMAGE_REFS_FILE`, so single-image apps keep working. `IMAGE_REFS_FILE` wins when both are set. A multi-image
deploy **fails before touching the host** if the caller's `deploy/deploy.sh` does not support `IMAGE_REFS_FILE`. A new
`deploy_files` input (newline-separated repo paths) ships extra files such as an edge config, placed under the deploy path at
their path relative to the compose file's directory.

**Deploy files are applied through a hash label.** Compose recreates a service when its configuration or image changes, but
it does not hash the content of a bind-mounted or `configs:` file, so a changed `edge/nginx.conf` would be shipped and never
applied. The workflow therefore hashes the `deploy_files` (sha256 over sorted `<relpath>\0<sha256(content)>\n` records) and
passes `DEPLOY_FILES_SHA` to `deploy.sh` (which also writes it to `.env`, so a manual `compose up` agrees) and to the compose
commands of the no-`deploy.sh` fallback. Services that mount a deploy file declare
`labels: { deploy.files.sha: "${DEPLOY_FILES_SHA:-}" }`; a changed hash recreates exactly those services. It is not rolled back.
`deploy_files` may not target `.env`, `.deployed-image`, `.image-refs`, `.deploy.lock`, `deploy.sh`, `compose.yml` or the compose
file's own name, an entry may not contain an empty or `.` segment (so one file has one spelling), and the entries (and, when `enable_deploy` is true, the `deploy.sh` capability) are validated in the quality job, on pull
requests too, instead of first failing after publish.

**CI inputs.** `ci_env_file` (repo-relative) is passed as `--env-file` to every compose call in the quality validation and in
multi-image DAST: compose interpolates each file before merging, so an override cannot satisfy `${VAR:?}` in the base file.
`deploy_wait_timeout` (default 60) is forwarded to `deploy.sh` as `WAIT_TIMEOUT` and used by the fallback; `dast_wait_timeout`
(default 180) is the multi-image `--wait-timeout` and the readiness poll (1 s per attempt) in both modes, so slow starters
(JVM, .NET, dependency chains) need no edit to a copied `deploy.sh`. The single-image poll was 30 attempts before this change.

**Compose project name.** Compose derives the project name from the deploy directory's basename, so dev and prod hosts using
`/opt/homelab/<env>/<app>` would share one project. On a first deploy `deploy.sh` writes `COMPOSE_PROJECT_NAME=<dir>-<env>` to
`.env` unless `.env` or `compose.yml` already names the project. A first deploy means no state file **and** no container
labelled with this directory as `com.docker.compose.project.working_dir`, compose's own record, so a stack started by hand or
by the no-`deploy.sh` fallback counts as existing. The basename is sanitised and stripped of leading characters outside
`[a-z0-9]`; when nothing is left no key is written and a `NOTICE` asks for one. An existing deployment is never renamed (that
orphans its containers and collides on published ports); it only gets a `NOTICE` naming its current project. **Renaming a
project also starts it with new, empty named volumes**, because volumes are prefixed with the project name, so the README
gives three options: keep the current name in `COMPOSE_PROJECT_NAME`, copy the volume data first, or give the volume an explicit
`name:`. `docker compose down` plus a rename is not a migration: the data stays in the old volume.

**Deploys are serialised.** Each deploy job has the concurrency group `deploy-<repository>-<environment name>` with
`cancel-in-progress: false`, so two runs never deploy to one environment at once; GitHub keeps only the newest pending run, so
the newest wins, and tag and branch deploys to one environment queue behind each other. On the host `deploy.sh` also takes an
`flock` on `${DEPLOY_PATH}/.deploy.lock` (wait `LOCK_TIMEOUT`, default 300 s; timeout exits 1; no `flock` means a `WARNING` and
no lock). The lock serialises the `.env` edits and the `compose up`, not the files the pipeline copies to the host
beforehand: a pipeline run can still replace `compose.yml` or a deploy file while a manual run holds the lock. The lock file is never deleted, since deleting it races with
the next locker.

**Input allow-lists.** `APP_ENV` and the `*_environment` inputs match `^[A-Za-z0-9._-]+$`, `APP_VERSION` matches
`^[A-Za-z0-9._+-]+$`, and `DEPLOY_PATH` must be absolute without a `'`, because these values reach `sed` and a single-quoted ssh
command line. A tag that does not fit fails the run; a branch name is derived, so its other characters become `-`.

**Build-time secrets: the `BUILD_SECRETS` secret.** `build_args` land in the image history and the provenance attestation, both
pushed with the image, so credentials never go there. An optional `workflow_call` secret `BUILD_SECRETS` (one `id=value` per
line) is forwarded to the `secrets:` of all three `build-push-action` steps (test target, scan build, publish build) and read
in the Dockerfile with `RUN --mount=type=secret`; it reaches neither the image history nor the provenance. One set is shared by
every image, which keeps the surface small; a per-image set is not offered. `secrets: inherit` callers get it with no change.
BuildKit `ssh:` is still not exposed. (This reverses the earlier "not in v1.1.0" scope note.)

**Registry login for build and DAST.** `build-and-scan` and `dast` log in when `registry` is `ghcr.io` or `REGISTRY_PASSWORD`
is set (both jobs request `packages: read`), so private base images and private images in the DAST stack pull. The condition
avoids a failing docker.io login with a fallback token and keeps a fork pull request without secrets building as before.

**Atomic rollback.** `.deployed-image` holds the deployed set. A set that is exactly `{IMAGE_REF}` is written as the bare
ref (the pre-existing format), so an older `deploy.sh` can still read it after a downgrade; any other set is written as
`KEY=ref` lines. A bare-ref file is read as `IMAGE_REF=<ref>`. A failed `up --wait` rolls back **every** service to the
previous set, never just one. **`deploy.sh` unsets every `IMAGE_REF*` variable from its own environment before calling
compose**: compose gives the shell environment precedence over `.env`, and the workflow passes `IMAGE_REF` on the command
line, so without the unset a rollback re-applies the failing ref. (This bug predates multi-image support: rollback was a no-op.)
Refs must match `^[A-Za-z0-9._/:@-]+$` (they reach `sed` and `.env`); anything else is rejected before any change (exit 2). A state
file that fails the same validation prints a `WARNING` and disables rollback for that deploy; the deploy itself continues.
A rollback restores `APP_VERSION` in `.env` as well as the image set, so a manual `compose up` after a rollback reports the
version that is running; `DEPLOY_FILES_SHA` is not restored. A failed deploy that does not roll back (no valid previous set,
or an unchanged set) leaves the new `APP_VERSION` in `.env`. A previous `APP_VERSION` outside the allow-list is not restored.

**Versioning.** Backward compatible: released as `v1.1.0`, moving `v1`.

## Consequences
- New check names appear (`Build & Scan Image (<name>)`, `DAST (OWASP ZAP Baseline)`, `Publish Image (<name>)`,
  `Collect Image Digests`); the old `Build, Scan & Publish Image` check is kept by the aggregate job.
- Matrix legs keep GitHub's default fail-fast. If one publish leg fails, mutable tags (`latest`, branch) may already have moved
  for the other images; digests are unaffected and nothing deploys, because `collect` requires every image.
- Single-image code scanning: the Trivy SARIF category is now `trivy-<name>`, so alerts from the old category go stale once.
- Per-image Buildx cache scopes (`scope=<name>`): single-image callers lose their cache once on upgrade. Without per-image
  scopes, parallel legs evict each other's cache.
- Multi-image apps must take the new `deploy/deploy.sh` from the template; the pipeline refuses to deploy with an old one (the
  check is a plain `grep` for `IMAGE_REFS_FILE`, so a comment containing it passes).
- **Single-image callers must re-copy `deploy/deploy.sh` to get a working rollback.** `deploy.sh` lives in each caller's repo and the
  workflow cannot fix an old copy, which still lets the shell's `IMAGE_REF` override `.env` on rollback. Their `ci-cd.yml` and
  `compose.yml` need no change.
- Multi-image DAST boots the real compose stack in CI, so the compose file must start on a runner with no host `.env`:
  required variables need a `${VAR:-default}`, a plain `${VAR}` that a `dast_compose_file` override sets, or a `ci_env_file`
  (`${VAR:?}` cannot be satisfied by an override, because compose interpolates each file before merging).
- The on-demand full active pen test needs a deployed test URL (`SMOKE_TEST_BASE_URL` / `APP_URL`) for multi-image apps; the
  ephemeral single-container fallback applies to single-image apps only.
- **Known limits.** The no-`deploy.sh` fallback does not persist `DEPLOY_FILES_SHA`, so a manual `docker compose up` on such a
  host recreates labelled services once. Scan images are workflow artifacts (1-day retention, counted against the artifact
  quota), so "Re-run failed jobs" after a day fails at the download; each image's size is written to the step summary.
- Rollback restores image digests, not the compose file: `compose.yml` and `deploy_files` are overwritten before deploy (an
  existing limitation, unchanged). A service added in the failed release keeps its new ref.
- **Two calls of this reusable workflow inside one caller run collide on artifact names** (`upload-artifact@v4` names are
  unique per run). The self-test workflows are therefore separate files, one call each.
- Self-test workflows call the workflow by local path, so changes to the template are tested on the branch itself rather than
  against the published `@v1`.
