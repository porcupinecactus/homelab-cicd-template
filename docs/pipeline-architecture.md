# Native Homelabs CI/CD & Best-Practice Architecture

This document illustrates how `homelab-cicd-template` works, how individual application repositories connect to the central reusable pipeline, how security and supply-chain controls operate, and how our **Best-Practice Enterprise Architecture Lifecycle** governs each app from concept to production.

---

## 1. Repository & System Topology (Hybrid Template + Reusable Workflow)

Each application lives in its own independent GitHub repository created from `homelab-cicd-template`. Every app repository configures its own inputs (`app_name`, `registry`, `platforms`, tests, and environment deploy targets) while delegating execution to the versioned reusable workflow (`@v1`).

```mermaid
flowchart TB
    subgraph TemplateRepo["Central Template Repo (Public): porcupinecactus/homelab-cicd-template"]
        RW["Reusable Workflow\nreusable-container-cicd.yml @v1"]
        TPL["Starter Template Files\nDockerfile, compose.yml, deploy.sh\n.agents/skills/architecture-lifecycle, docs/architecture/"]
    end

    subgraph AppA["App Repo A (Private): porcupinecactus/app-a"]
        WF_A[".github/workflows/ci-cd.yml\nregistry: ghcr.io\nplatforms: amd64,arm64"]
        ARCH_A["docs/architecture/ Collateral\nVision -> Tech -> Governance"]
        CODE_A["App Code + Dockerfile + compose.yml"]
    end

    subgraph AppB["App Repo B (Private): porcupinecactus/app-b"]
        WF_B[".github/workflows/ci-cd.yml\nregistry: docker.io\nplatforms: amd64"]
        ARCH_B["docs/architecture/ Collateral"]
        CODE_B["App Code + Dockerfile + compose.yml"]
    end

    subgraph Registries["Container Registries"]
        GHCR["GitHub Container Registry\nghcr.io"]
        DHUB["Docker Hub / Self-Hosted\ndocker.io or LAN Registry"]
    end

    subgraph Homelab["Homelab Docker Hosts (SSH + Compose)"]
        DEV["DEV Environment\nAuto on develop / main"]
        TEST["TEST Environment\nAuto on main / v* tags"]
        PROD["PROD Environment\nv*.*.* tag + Approval Gate"]
    end

    TPL -.->|"gh repo create --template"| AppA
    TPL -.->|"gh repo create --template"| AppB
    WF_A -->|"workflow_call @v1"| RW
    WF_B -->|"workflow_call @v1"| RW
    RW -->|"Push Immutable @sha256 + SBOM"| GHCR
    RW -->|"Push Immutable @sha256"| DHUB
    GHCR --> DEV
    GHCR --> TEST
    GHCR --> PROD
    DHUB --> DEV
```

---

## 2. End-to-End CI/CD Pipeline Stages (`dev` -> `test` -> `prod`)

The pipeline enforces a **Build Once, Scan Before Push, Promote Immutable Digest** model. The exact same `registry/image@sha256:...` artifact validated in `dev` and `test` is promoted to `prod`—never rebuilt per environment.

Jobs run as `plan → quality → build-and-scan (matrix) → dast → publish (matrix) → collect → deploy`. `plan` normalises the `images` input (a single-image app is a list of one), `build-and-scan` and `publish` fan out one leg per image, and `collect` merges the published digests into one set that the deploy jobs ship. A final aggregate job, `Build, Scan & Publish Image`, keeps the v1 required-check name. Inputs are documented in the [README](../README.md#multi-image-apps); the reasoning is in [ADR-0001](./architecture/adr/0001-multi-image-pipeline.md).

```mermaid
flowchart LR
    Trigger["Git Event\nPR / develop / main / v*.*.* / Manual"] --> S1

    subgraph S1["Stage 1: Quality, SAST, Governance & Tests"]
        direction TB
        G1["Architecture Governance Check\ndocs/architecture/STATUS.md -> Summary"]
        G2["Trivy FS + Semgrep SAST\nSecrets, Misconfig & OWASP Top 10 Code Scan"]
        G3["Hadolint + Compose Validation"]
        G4["Unit Tests\nDocker --target test + test_command"]
        G1 --> G2 --> G3 --> G4
    end

    S1 --> S2

    subgraph S2["Stage 2: Plan, Build Once, Trivy & DAST Gate"]
        direction TB
        B0["plan\nNormalise images, version, promotion flags"]
        B1["build-and-scan (matrix, one leg per image)\nBuild Local linux/amd64 + Buildx Cache\nTrivy Image Scan + SARIF\nGate: Fail on HIGH/CRITICAL"]
        B2B["dast\nOWASP ZAP Baseline\nSingle image: docker run. Multi-image: compose stack\nGate: Fail on High/Medium"]
        B3["publish (matrix, one leg per image)\nMulti-Arch Build & Push\nlinux/amd64 + linux/arm64\nOCI SBOM + SLSA Provenance\nSigstore Attestation"]
        B4["collect\nMerge digests into the image-refs set"]
        B0 --> B1 --> B2B
        B2B -->|"PR Only: Stop (Dry Run)"| PRDone["PR Check Passed"]
        B2B -->|"Branch or Release Tag"| B3 --> B4
    end

    S2 -->|"develop / main / v*"| S3

    subgraph S3["Stage 3: Deploy DEV"]
        D1["SSH + deploy.sh\nPull exact @sha256\ndocker compose up --wait"]
        D2["Healthcheck / Smoke Test\nAuto-Rollback on Failure"]
        D1 --> D2
    end

    S3 -->|"main / v*"| S4

    subgraph S4["Stage 4: Promote TEST (+ Optional Active Pen Test)"]
        T1["SSH + deploy.sh\nSame @sha256 Digest\ndocker compose up --wait"]
        T2["On-Demand OWASP ZAP Full Scan\nrun_full_pentest=true (Test Only)"]
        T1 --> T2
    end

    S4 -->|"v*.*.* Tag or Manual Approval"| S5

    subgraph S5["Stage 5: Release PROD"]
        P0["GitHub Environment Gate\nRequired Reviewer Approval"]
        P1["SSH + deploy.sh\nSame @sha256 Digest\ndocker compose up --wait"]
        P2["Smoke Test + Auto-Rollback\nPublish GitHub Release Notes"]
        P0 --> P1 --> P2
    end
```

---

## 3. Deployment & Automatic Rollback Sequence

Every environment (`dev`, `test`, `prod`) uses the same idempotent `deploy/deploy.sh` handshake over SSH so failed deployments recover automatically and block promotion to the next stage. The deployed digests are a **set**: one `KEY=ref` line per image (`IMAGE_REF` for a single-image app, `IMAGE_REF_<NAME>` otherwise), and the whole set deploys or rolls back together. Deploys to one environment are serialised twice: by a workflow concurrency group per environment (newest pending run wins) and by an `flock` on the host.

```mermaid
sequenceDiagram
    participant GHA as GitHub Actions Runner
    participant Reg as Container Registry
    participant Host as Homelab Docker Host (SSH)
    participant App as App Container

    GHA->>Host: Copy compose.yml, deploy_files, .image-refs & deploy/deploy.sh via SCP
    GHA->>Host: docker login (ephemeral token via stdin)
    GHA->>Host: Run deploy.sh (IMAGE_REFS_FILE=.image-refs, APP_ENV)
    Host->>Host: Validate inputs; take the flock on .deploy.lock (waits up to LOCK_TIMEOUT)
    Host->>Host: Validate the new set; read .deployed-image as the previous set
    Host->>Host: Unset every IMAGE_REF* variable (so .env decides, not the shell)
    Host->>Host: Update .env with every key of the new set (preserving app secrets)
    Host->>Reg: docker compose pull (exact immutable @sha256 for every image)
    Host->>App: docker compose up -d --remove-orphans --wait
    alt Every service reaches Healthy within timeout
        App-->>Host: /healthz -> 200 OK
        Host->>Host: Record the new set in .deployed-image
        Host-->>GHA: Exit 0 (Healthy)
        GHA->>App: Optional external HTTP smoke test
        GHA-->>GHA: Write Step Summary & unlock next stage
    else Any service crashes or stays Unhealthy
        App-->>Host: Healthcheck timeout / non-zero
        Host->>Host: Restore every key of the previous set, and APP_VERSION, in .env
        Host->>App: Rollback: docker compose up -d --wait (all services)
        Host-->>GHA: Exit 1 (Failed + Rolled Back)
        GHA-->>GHA: Halt promotion to next environment
    end
```

The header comment of `deploy/deploy.sh` owns the exact rules (ref charset, state-file format, what an invalid state file does); the README summarises them under [Setting Up `dev`, `test`, and `prod` Environments](../README.md#setting-up-dev-test-and-prod-environments).

---

## 4. Streamlined Best-Practice Architecture Operating Model (Executive / PM <-> Architect <-> Engineering)

Every app created from this template follows a streamlined 5-gate **Enterprise Architecture Lifecycle** powered by 4 reusable Antigravity skills (`new-homelab-app`, `architecture-lifecycle`, `security-and-secrets`, and `evaluate-and-release`). You act as **Product Manager / Executive Sponsor** and Antigravity operates as your **Lead Enterprise Architect & Delivery Lead**, leaving traceable collateral in `docs/architecture/` at every gate.

```mermaid
flowchart TD
    RM(("Requirements Management\ndocs/architecture/requirements.md\nUpdated Continuously"))
    SEC(("Security & Secrets Skill\nContinuous Hardening,\nKeys & SAST/DAST Triage"))

    G1["Gate 1: Principles & Setup\n00-principles.md\nPrinciples & Repo Bootstrap\n(new-homelab-app)"] --> G2
    G2["Gate 2: Architecture Design Brief\n01-design-brief.md\nVision, Journeys, Data/APIs, Tech & Brand"] --> G3
    G3["Gate 3: Roadmap & Verification\n02-roadmap-and-test-plan.md\nWork Packages, Seed Data & Test Plan"] --> G4
    G4["Gate 4: Implementation & Eval\n03-implementation-governance.md\nBuild, Seed Fixtures & PM Local Test\n(evaluate-and-release)"] --> G5
    G5["Gate 5: Operations & Change Mgmt\n04-change-management.md\nOps Feedback & Next Cycle"] -.->|"Next Cycle"| G2

    RM -.-> G2
    RM -.-> G3
    RM -.-> G4
    SEC -.-> G2
    SEC -.-> G4

    G4 -->|"Push / Tag"| Pipe["CI/CD Pipeline\ndev -> test -> prod"]
```
