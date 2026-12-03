# devops-task

[![CI](https://github.com/johirulalam/devops-task/actions/workflows/ci.yml/badge.svg)](https://github.com/johirulalam/devops-task/actions/workflows/ci.yml)
[![Release](https://github.com/johirulalam/devops-task/actions/workflows/release.yml/badge.svg)](https://github.com/johirulalam/devops-task/actions/workflows/release.yml)

A small Go web service with everything around it that it needs to run in production. That means a hardened
container, a CI/CD pipeline with security gates, Terraform for AWS, Kubernetes manifests, a full
metrics/logs/alerts stack and a host health check script.

The app itself is deliberately boring. The interesting part is the platform around it.

```console
$ curl -s localhost:8080/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.12"}
```

## Contents

- [Quick start](#quick-start)
- [Repository layout](#repository-layout)
- [Architecture](#architecture)
- [The application](#the-application)
- [Container image](#container-image)
- [CI/CD](#cicd)
- [Infrastructure (Terraform)](#infrastructure-terraform)
- [Deployment and rollback](#deployment-and-rollback)
- [Kubernetes](#kubernetes)
- [Observability](#observability)
- [System health script](#system-health-script)
- [Security](#security)
- [Cost estimate](#cost-estimate)
- [Design decisions and trade-offs](#design-decisions-and-trade-offs)
- [What I would improve next](#what-i-would-improve-next)
- [AI usage](#ai-usage)

## Quick start

**Prerequisites:** Docker 25+ with Compose v2.24+ and GNU make. That's all you need to run things locally. Go, Terraform,
kind and kubectl are only needed if you want to work on those parts directly. Every linter and scanner in the
Makefile runs from a pinned container image, so you don't need to install those.

```bash
git clone https://github.com/johirulalam/devops-task.git && cd devops-task

# App only
make up                      # docker compose up -d --build
curl -s localhost:8080/      # {"message":"Hello from DevOps Task!",...}
curl -s localhost:8080/health
curl -s localhost:8080/metrics | head

# App + Prometheus, Grafana, Loki, Alloy, node-exporter, cAdvisor, Alertmanager
make monitoring-up           # creates .env and secrets/ on first run
open http://localhost:3000   # user: admin, password: cat secrets/grafana_admin_password

make monitoring-down
```

If port 8080 or 3000 is already taken on your machine, set `APP_HOST_PORT` / `GRAFANA_HOST_PORT` in `.env`.

Other useful targets (`make help` lists them all):

| Target | What it does |
|---|---|
| `make test` | Go unit tests with the race detector and coverage (currently 89.8%) |
| `make lint` | golangci-lint |
| `make image` / `make scan` | Build the image / Trivy scan (fails on CRITICAL) |
| `make hadolint` / `make shellcheck` | Dockerfile and shell linting |
| `make tf-check` / `make tf-test` / `make tflint` | Terraform fmt+validate, offline module tests, tflint. No AWS account needed |
| `make promtool` | Validate Prometheus config and run the alert unit tests |

## Repository layout

```text
app/                    Go service (cmd/server, internal/{config,server,buildinfo})
Dockerfile              multi-stage build -> distroless, non-root, 12.3 MB
docker-compose.yml      app + observability stack (profile "monitoring")
monitoring/             Prometheus (+ rules, rule tests), Alertmanager, Loki, Alloy, Grafana (provisioning + dashboards)
.github/workflows/      ci.yml (PR gates), release.yml (build/sign/push), deploy.yml (SSM deploy + rollback)
terraform/
  bootstrap/            S3 state bucket (KMS, versioning, TLS-only), local state
  global/               ECR repository, GitHub OIDC provider, image publish role
  app/                  per-environment EC2 host (env/staging.tfvars, env/production.tfvars)
  modules/app_server/   EC2 + SG + IAM + CloudWatch logs + cloud-init + deploy script, with tests
charts/devops-task/     Helm chart of the same workload, values-staging.yaml / values-production.yaml
k8s/
  base/                 Deployment, Service, Ingress, HPA, PDB, NetworkPolicy, ServiceAccount
  overlays/local/       namespace (PSA restricted), image tag, secretGenerator, Traefik RBAC
  kind/                 kind cluster config, Traefik ingress controller
scripts/
  system_health.sh      host health check (+ tests/, systemd/ timer, cron/)
  k8s/                  kind-up.sh (Kustomize or Helm), rollout-demo.sh, helm-demo.sh
docs/                   screenshots and recorded demo output
```

## Architecture

### AWS delivery path

```mermaid
flowchart LR
  dev([Developer]) -->|PR| gh[GitHub]
  gh -->|pull_request| ci["CI: lint, test, coverage,<br/>hadolint, shellcheck, actionlint,<br/>terraform, kubeconform, Trivy"]
  gh -->|push to main| rel["Release: multi-arch build,<br/>SBOM + provenance, cosign sign"]
  rel -->|GITHUB_TOKEN| ghcr[(GHCR)]
  rel -->|OIDC publish role,<br/>no static keys| ecr[("Amazon ECR<br/>immutable tags")]
  rel --> dstg["Deploy staging<br/>(OIDC deploy role)"] --> dprd["Deploy production<br/>(environment approval)"]
  dstg & dprd -->|SSM SendCommand| ec2

  subgraph aws [AWS account, default VPC]
    ec2["EC2 (AL2023, IMDSv2, no SSH)<br/>docker run devops-task"]
    ec2 -->|pull| ecr
    ec2 -->|awslogs driver| cw[("CloudWatch Logs<br/>14 / 90 day retention")]
    sg{{"Security group<br/>in: 80 from allowed CIDRs<br/>out: 443 only"}} --- ec2
  end
  user([Users]) -->|HTTP :80| sg

  tf["Terraform<br/>bootstrap → global → app"] -.->|state| s3[("S3 state bucket<br/>KMS, versioned,<br/>native lockfile")]
```

### Local observability stack

```mermaid
flowchart LR
  subgraph internal ["monitoring network (internal: no route out)"]
    app["app :8080"]
    prom[Prometheus] -->|scrape /metrics| app
    prom --> cad[cAdvisor]
    prom --> node["node-exporter<br/>(host netns, binds 10.250.250.1 only)"]
    prom -->|alerts| am[Alertmanager]
    alloy[Alloy] -->|container logs via| proxy["docker-socket-proxy<br/>(GET-only allow-list)"]
    cad --> proxy
    alloy -->|push| loki[Loki]
    graf[Grafana] --> prom & loki & am
  end
  proxy -->|read-only| sock[("/var/run/docker.sock")]
  am -->|egress network| discord([Discord webhook])
  you([You]) -->|:3000 only| graf
  you -->|:8080| app
```

## The application

Go 1.27 with the standard library `net/http` router, `log/slog` and `prometheus/client_golang`.

| Endpoint | Purpose |
|---|---|
| `GET /` | `{"message":"Hello from DevOps Task!","status":"running","version":"<semver>"}` |
| `GET /health` | `200 {"status":"ok","version":"…","uptime_seconds":…}`. Returns `503` while the server is draining on shutdown, so load balancers stop sending traffic before the process exits |
| `GET /metrics` | Prometheus metrics. Optional bearer-token protection via `METRICS_TOKEN` |
| `GET /fault?status=500&delay=300ms` | Only when `ENABLE_FAULT_INJECTION=true` (local demo): produces errors and latency for the dashboards |

Configuration comes only from environment variables. Bad values fail startup with every error listed at once,
not just the first one.

| Variable | Default | |
|---|---|---|
| `PORT` | `8080` | |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |
| `APP_ENV` | `development` | added to every log line and to `app_build_info` |
| `SHUTDOWN_TIMEOUT` | `15s` | how long in-flight requests get on SIGTERM |
| `METRICS_TOKEN` | empty | if set, `/metrics` requires `Authorization: Bearer <token>` |
| `ENABLE_FAULT_INJECTION` | `false` | enables `/fault` |

Things that matter in production:

- **Structured JSON logs**, one line per request with `request_id` (taken from `X-Request-ID` if valid, otherwise
  generated), `method`, `path`, `route`, `status`, `duration_ms`, `bytes` and `remote_ip`. 5xx responses log at `error` and 4xx at `warn`.
  `/health` and `/metrics` log at `debug`, so the probes don't flood the logs.
- **Metrics with bounded labels**: `http_requests_total{method,route,status}`, `http_request_errors_total`,
  `http_request_duration_seconds` (histogram), `http_requests_in_flight`, and `app_build_info{version,commit}`. The `route` label is the
  *registered pattern* (`/`, `/health`, ...), never the raw URL, and anything unmatched becomes `unmatched`. A scanner hitting
  10,000 random paths therefore can't blow up Prometheus.
- **Graceful shutdown**: on SIGTERM, `/health` starts returning 503, new connections are refused, and in-flight
  requests get up to `SHUTDOWN_TIMEOUT` to finish. A unit test covers this with a slow request in flight.
- **Panic recovery** returns a 500 instead of killing the connection, and the panic is logged with the request ID.
- A `healthcheck` subcommand (`/app/server healthcheck`) is used by Docker's `HEALTHCHECK`, because the
  distroless image has no shell, curl or wget.

## Container image

`Dockerfile` is a two-stage build:

- **Builder**: `golang:1.27.4-alpine3.24`, pinned by digest. It runs on the *build* platform and cross-compiles with
  `GOOS/GOARCH`, so the arm64 image builds natively in seconds instead of under QEMU emulation. BuildKit cache mounts keep
  module and build caches between builds. The binary is static (`CGO_ENABLED=0`), built with `-trimpath -ldflags="-s -w"`, and
  the version, commit and date are injected via `-X`.
- **Runtime**: `gcr.io/distroless/static-debian13:nonroot`, pinned by digest. It has no shell or package manager, runs as UID
  65532, and includes OCI labels and a `HEALTHCHECK`.
- `.dockerignore` is an allow-list: only `app/` goes into the build context, and tests and coverage files are excluded.

**Final image size: 12.3 MB** (`docker image ls devops-task`). Trivy reports 0 HIGH/CRITICAL vulnerabilities.

`docker-compose.yml` runs it on port 8080 with a healthcheck, `restart: unless-stopped`, CPU/memory/PID limits,
a read-only root filesystem, all capabilities dropped, `no-new-privileges`, and a stop grace period longer than
the app's shutdown timeout.

## CI/CD

Three workflows in `.github/workflows/`. Every third-party action is pinned to a commit SHA, and every tool image to
a digest. Dependabot keeps them (and Go modules and base images) up to date.

### On every pull request: `ci.yml`

| Job | Gates |
|---|---|
| Go | golangci-lint, `go mod tidy` diff, `go test -race`, **coverage ≥ 80%** (coverage report uploaded as artifact) |
| Lint config | hadolint, actionlint, shellcheck, health-script tests, `docker compose config`, kustomize build + kubeconform (strict) |
| Image | build with GHA cache, smoke test of the real container, **Trivy: fail on CRITICAL**, SARIF to the Security tab |
| Monitoring | `promtool check config`, alert rule unit tests, `amtool check-config`, Alloy config syntax, dashboard JSON |
| Terraform | fmt, validate (all stacks), `terraform test` (offline), tflint with the AWS ruleset |
| IaC scan | `trivy config` over Terraform, Kubernetes and Dockerfile, failing on HIGH/CRITICAL |

### On push to `main`: `release.yml`

1. **CI gates**: the same `ci.yml` is called again, so a merge can't skip a check.
2. **Version**: `MAJOR.MINOR` comes from the `VERSION` file, `PATCH` is the run number, e.g. `1.0.12`. To bump the minor or major,
   edit `VERSION` in a PR.
3. **Build and push**: `linux/amd64` + `linux/arm64`, with BuildKit cache in GitHub Actions cache (`mode=max`).
   - Tags: `1.0.12`, `1.0`, `sha-abc1234` and `latest` on GHCR. ECR gets only the immutable tags (`1.0.12`, `sha-abc1234`).
   - SLSA provenance and an SBOM are attached by BuildKit. The image is **signed with cosign (keyless)** and the SPDX SBOM is attested.
   - Git tag `v1.0.12` is created.
4. **Deploy staging**, then **deploy production** through `deploy.yml`. Production is a GitHub *environment*, so it can
   require a manual approval (recommended).

The AWS steps only run when `AWS_ROLE_ARN` is configured, so the pipeline also works (build, sign and push to GHCR) on a fork
with no AWS account.

### `deploy.yml`: deploy or roll back any version

It's called by the release workflow, and can also be run by hand from the Actions tab (`workflow_dispatch`) to redeploy or roll back to any
published tag. The details are in [Deployment and rollback](#deployment-and-rollback).

### Required GitHub configuration

**No long-lived AWS keys are stored in GitHub.** Every AWS call uses GitHub OIDC to assume a narrowly-scoped role.

| Where | Name | Value |
|---|---|---|
| Repository variable | `AWS_REGION` | e.g. `us-east-1` |
| Repository variable | `AWS_ROLE_ARN` | `publish_role_arn` output of `terraform/global`. Can push to this one ECR repo, only from `main` |
| Repository variable | `ECR_REPOSITORY` | optional, defaults to `devops-task` |
| Repository variable | `PROJECT_NAME` | optional, defaults to `devops-task` (used to find instances by tag) |
| Environment `staging` → variable | `AWS_ROLE_ARN` | `deploy_role_arn` output of `terraform/app` (staging) |
| Environment `production` → variable | `AWS_ROLE_ARN` | `deploy_role_arn` output of `terraform/app` (production). Add required reviewers here |
| Secrets | none | `GITHUB_TOKEN` is provided automatically and is used for GHCR, cosign and tagging |

The environment-level `AWS_ROLE_ARN` overrides the repository one inside deploy jobs. Each deploy role trusts only
`repo:johirulalam/devops-task:environment:<env>`, and it can only run SSM commands on instances tagged with that
same environment. A staging job therefore cannot touch production, even if someone edits the workflow.

## Infrastructure (Terraform)

Terraform ≥ 1.10 (tested with 1.17) and AWS provider 6.x. There are three stacks, applied in order:

| Stack | State | Creates |
|---|---|---|
| `terraform/bootstrap` | local | S3 state bucket: versioned, SSE-KMS with a rotating customer key, public access blocked, TLS-only policy, old versions expire |
| `terraform/global` | S3 | ECR repository (immutable tags, scan on push, lifecycle policy), GitHub OIDC provider, image publish role |
| `terraform/app` | S3, one key per env | EC2 host per environment and everything it needs |

State locking uses S3's native lockfile (`use_lockfile = true`), so there is no DynamoDB table to pay for or manage.
The backend config is partial (`*.s3.tfbackend`), so the same code serves both environments.

```bash
export AWS_PROFILE=...            # an admin-ish profile for the first apply

cd terraform/bootstrap && terraform init && terraform apply
BUCKET=$(terraform output -raw state_bucket)

cd ../global
terraform init -backend-config=global.s3.tfbackend -backend-config="bucket=$BUCKET"
terraform apply                                        # outputs publish_role_arn, ecr_repository_url

cd ../app
terraform init -backend-config=env/staging.s3.tfbackend -backend-config="bucket=$BUCKET"
terraform apply -var-file=env/staging.tfvars          # outputs app_url, deploy_role_arn, ...

terraform init -reconfigure -backend-config=env/production.s3.tfbackend -backend-config="bucket=$BUCKET"
terraform apply -var-file=env/production.tfvars
```

What the `app_server` module builds:

- **EC2 on Amazon Linux 2023** in the default VPC, with the AMI resolved from AWS's SSM parameter. IMDSv2 is required with hop limit 1,
  so containers can't reach instance credentials. The root volume is encrypted gp3.
- **Security group**: inbound port 80 from `allowed_http_cidrs` only, and **no port 22: there is no SSH at all**. Access is via SSM
  Session Manager. Outbound is 443 only (ECR, SSM, CloudWatch, package repos).
- **Instance role** with the minimum it needs:
  - pull from this one ECR repository;
  - write to its own log group;
  - the SSM agent's own actions (not the broad `AmazonSSMManagedInstanceCore`).
- **CloudWatch log group** `/devops-task/<env>/app` with retention (14 days staging, 90 days production). Docker ships the container's
  stdout there with the `awslogs` driver in non-blocking mode, so a CloudWatch hiccup can't stall the app.
- **cloud-init user data** installs Docker and writes the deploy script and its config. If `initial_image_tag` is set,
  it also starts the app.
- **Per-environment deploy role** for GitHub Actions (see above).

Staging vs production (`env/*.tfvars`):

| | staging | production |
|---|---|---|
| Instance type | t3.micro | t3.small |
| Root volume | 10 GB | 20 GB |
| Log retention | 14 days | 90 days |
| Log level | debug | info |

`terraform test` runs the module offline against mocked data sources (no credentials needed). It checks the
IMDSv2 settings, volume encryption, security group ports, log retention and what ends up in the user data. CI runs it on every PR.

## Deployment and rollback

The EC2 host runs `/usr/local/bin/deploy-app.sh`, which cloud-init installs from
`terraform/modules/app_server/files/deploy-app.sh`. The pipeline calls it through SSM Run Command, which means no SSH and
no open management port.

```text
deploy-app.sh deploy <image>
  1. take a lock (no two deploys at once)
  2. log in to ECR and docker pull the new image   <- old container keeps serving during the pull
  3. stop the old container, start the new one
  4. wait for /health to pass (default 30 x 2 s)
  5a. healthy    -> record it as the "current" image; the previous one becomes the rollback target
  5b. unhealthy  -> stop it, start the previous image again, exit non-zero (pipeline goes red)
deploy-app.sh rollback   -> redeploy the previous image
deploy-app.sh status     -> what is running, what is the rollback target
```

`deploy.yml` adds a second safety net from the outside:

1. Resolve the instance by tags (`Project`, `Environment`).
2. Run `deploy` via SSM and wait for it to finish (up to 5 minutes).
3. **Smoke test** from the runner: `GET /health` must return 200 and `GET /` must report the *new* version.
4. If the smoke test fails, it **rolls back automatically** (`deploy-app.sh rollback` via SSM) and fails the job.

Staging must pass before production starts. Production can additionally wait for a human approval.

**Manual rollback** to any earlier version: Actions → *Deploy* → *Run workflow* → pick the environment and an image tag
(e.g. `1.0.11`). ECR tags are immutable, so `1.0.11` is exactly the image that ran before.

**Why this strategy:** with a single instance per environment there is a few seconds' gap while the container
swaps. That is acceptable at this scale and keeps the setup simple. The next step for zero downtime would be two instances behind an
ALB, or ECS/EKS rolling updates. The Kubernetes setup below shows that.

All three paths (successful upgrade, automatic rollback on a broken image, manual rollback) were tested locally
against a private registry.

## Kubernetes

Plain manifests with Kustomize (`k8s/base` + `k8s/overlays/local`), run on [kind](https://kind.sigs.k8s.io/).

```bash
scripts/k8s/kind-up.sh        # cluster, Traefik ingress, metrics-server, the app (image loaded into kind)
curl -H 'Host: devops-task.localtest.me' http://127.0.0.1:8081/
scripts/k8s/rollout-demo.sh   # rolling update 1.0.0 -> 1.1.0 and rollback, with live traffic
kind delete cluster --name devops-task
```

What's in the manifests:

- **Deployment**:
  - 2 replicas; rolling update with `maxSurge: 1, maxUnavailable: 0` and `minReadySeconds: 5`.
  - Readiness and liveness probes on `/health`.
  - Requests and limits, and `GOMEMLIMIT` derived from the memory limit.
  - A `preStop` sleep so the endpoint is removed before SIGTERM arrives.
- **securityContext**: non-root, read-only root filesystem, all capabilities dropped, `seccompProfile: RuntimeDefault`, no
  service account token mounted. The namespace enforces the **restricted** Pod Security Standard.
- **Service** (ClusterIP) and **Ingress** (Traefik). ingress-nginx is retired, so I didn't build on it.
- **ConfigMap and Secret** come from Kustomize generators, so a config change produces a new hash name and triggers a rollout.
  The secret's values live in `k8s/overlays/local/secrets.env`, which is git-ignored, so nothing sensitive is committed. Only
  `secrets.env.example` is in git.
- **HPA**: 2–6 replicas at 70% CPU, with scale-up/down policies so it doesn't flap. A **PodDisruptionBudget** keeps at least 1 replica available.
- **NetworkPolicy**: ingress only from the ingress controller's namespace and from monitoring, and no egress at all
  (the app doesn't call anything).

Recorded results (full output in [`docs/k8s-rollout-demo.txt`](docs/k8s-rollout-demo.txt)), with a request every 100 ms through the Ingress during each step:

| Step | Requests | Failed |
|---|---|---|
| Rolling update 1.0.0 → 1.1.0 | 131 | **0** |
| `kubectl rollout undo` back to 1.0.0 | 122 | **0** |
| HPA under load (16 parallel clients) | scaled 2 → 4 → 6 replicas within ~90 s | |

Useful commands:

```bash
kubectl -n devops-task rollout history deployment/devops-task
kubectl -n devops-task rollout undo deployment/devops-task            # previous revision
kubectl -n devops-task rollout undo deployment/devops-task --to-revision=1
kubectl -n devops-task get hpa,pdb,pods
```

**What changes on EKS:**

- **Ingress**: the AWS Load Balancer Controller with `ingressClassName: alb`, an ACM certificate and HTTPS redirect,
  instead of a NodePort to Traefik.
- **Images** come from ECR. Nodes pull with their node role, so no imagePullSecrets are needed.
- **Secrets**: AWS Secrets Manager via the External Secrets Operator (or the Secrets Store CSI driver), not a
  generated Kubernetes Secret. Turn on EKS envelope encryption with KMS.
- **IAM for pods**: EKS Pod Identity (or IRSA), if the app ever needs AWS APIs.
- **Scaling**: Karpenter or Cluster Autoscaler for nodes. Keep the HPA, and add `topologySpreadConstraints` across AZs.
- **NetworkPolicy** needs the VPC CNI's network policy agent (or Calico) enabled.
- **Delivery**: Argo CD or Flux syncing the Helm chart below with the environment's values file, instead of
  `kubectl apply` from CI.
- **Observability**: the same dashboards, with the Prometheus Operator / Grafana Alloy Helm chart, or Amazon Managed Prometheus/Grafana.

### Helm chart

`charts/devops-task` packages the same workload, with a values file per environment. The defaults match `k8s/base`;
the environment files only hold what differs.

| | staging | production |
|---|---|---|
| Replicas (HPA) | 1–3 | 3–10 |
| Resources (request / limit) | 25m, 32Mi / 250m, 96Mi | 100m, 64Mi / 1 CPU, 256Mi |
| `LOG_LEVEL` | debug | info |
| Spread | nodes | zones, then nodes |
| Ingress | ALB, `staging.devops-task.example.com` | ALB, `devops-task.example.com` |
| ServiceMonitor | no | yes (Prometheus Operator) |

```bash
make helm-lint                 # lint with default, staging and production values
make kind-helm                 # kind cluster with the app installed from the chart
scripts/k8s/helm-demo.sh       # upgrade, failed upgrade + auto-rollback, manual rollback, with live traffic
helm upgrade --install devops-task charts/devops-task -n devops-task \
  -f charts/devops-task/values-production.yaml --set image.digest=sha256:... \
  --rollback-on-failure --timeout 5m
helm -n devops-task rollback devops-task      # previous revision
```

Recorded on kind ([`docs/helm-kind-demo.txt`](docs/helm-kind-demo.txt)), with a request every 100 ms through the Ingress:

| Step | Requests | Failed |
|---|---|---|
| `helm upgrade` 1.0.0 → 1.1.0 | 148 | **0** |
| Upgrade to a tag that doesn't exist: pods never get ready, Helm rolls back after 60 s | 582 | **0** |
| `helm rollback` to revision 1 | 190 | **0** |

On the same cluster the NetworkPolicy was checked from two namespaces: a pod in `default` couldn't reach the
Service, while one in `monitoring` could.

- **Deploy by digest.** `image.digest` wins over `image.tag`, so a release can't change under a re-pushed tag.
- **`--rollback-on-failure`** (Helm 4's `--atomic`) waits for the new pods to become ready and puts the previous
  revision back if they don't.
- **Config changes roll the pods.** ConfigMap and Secret checksums are pod annotations, the Helm equivalent of
  Kustomize's hash suffixes.
- **Secrets.** Staging and production point `metricsToken.existingSecret` at a Secret synced by External Secrets.
  The chart creates one only from `metricsToken.value`, for local clusters, and refuses to render if neither is set.
- **values.schema.json** rejects unknown keys and bad values (a typo like `autoscalling`, a malformed digest), so a
  mistake fails at `helm lint` instead of being silently ignored.
- **NetworkPolicy.** On EKS the ALB targets pods directly (IP mode), so production allows the VPC CIDR instead of an
  ingress controller namespace. If both lists are empty, the chart renders deny-all, not an empty `from` (which
  would allow everyone).
- CI lints the chart, renders staging and production, and validates the output with kubeconform, including the
  ServiceMonitor CRD. Trivy scans the rendered chart too.

## Observability

Everything is in `monitoring/` and starts with `make monitoring-up`. **Prometheus, Grafana, Loki, Alloy, Node
Exporter and cAdvisor** run as required, plus Alertmanager for notifications and a small Docker API proxy.

| Component | Version | Job |
|---|---|---|
| Prometheus | v3.16.0 | scrapes app, node-exporter, cAdvisor and the stack itself every 15 s; evaluates alert rules |
| Alertmanager | v0.35.1 | groups, de-duplicates and routes alerts to Discord |
| Loki | 3.7.11 | log storage (TSDB, filesystem) |
| Grafana Alloy | v1.22.0 | discovers containers, tails their logs, parses the app's JSON, ships to Loki |
| node-exporter | v1.13.1 | host CPU, memory, disk, network |
| cAdvisor | v0.61.1 | per-container CPU, memory and network, and OOM kills |
| Grafana | 13.3.2 | dashboards. Datasources and dashboards are provisioned from files and read-only in the UI |
| socket-proxy | 1.14.0 | read-only, allow-listed Docker API so nothing else mounts `docker.sock` |

All images are pinned to exact versions.

### Exposure, credentials and retention

- **Only Grafana (3000) and the app (8080) publish ports.** Every other component lives on the `monitoring` network,
  which is `internal: true`: it has no route in from the host and none out to the internet. Alertmanager additionally joins an
  `egress` network so it can reach the Discord webhook.
- **Credentials are not in the repo or in environment variables.** `make env` generates a random Grafana admin password into
  `secrets/grafana_admin_password` (git-ignored). Compose mounts it as a secret file and Grafana reads it via
  `GF_SECURITY_ADMIN_PASSWORD__FILE`, so it doesn't show up in `docker inspect`. The Discord webhook URL works the same way
  (`secrets/alert_webhook_url`). Sign-up and anonymous access are off.
- **Retention:**
  - Prometheus keeps 15 days *or* 2 GB, whichever comes first.
  - Loki keeps 7 days; the compactor deletes older chunks.
  - Docker's json-file logs are capped at 3 × 10 MB per container.
- Every service has CPU/memory limits, a read-only root filesystem, `cap_drop: ALL` and `no-new-privileges`.

### Mounts and privileges (and why)

| Service | Host access | Why it's needed and how it's limited |
|---|---|---|
| node-exporter | `network_mode: host`, `pid: host`; `/proc`, `/sys`, `/` read-only | Host metrics must come from the host's namespaces, otherwise it reports the container's own network interfaces. It **listens only on 10.250.250.1**, the gateway IP of the internal network, so it's not reachable from localhost, the LAN or the internet. |
| cAdvisor | read-only: `/sys`, `/proc` and `/var/lib/docker` (the last two under `/rootfs`), `/dev/disk`; `/dev/kmsg` + `CAP_SYSLOG` | Reads cgroup stats from `/sys`, per-container network from `/proc/<pid>/net/dev`, and container metadata from Docker's layer DB. `CAP_SYSLOG` lets it read OOM-kill events from the kernel log. **Not privileged**, and I didn't use the usual `/:/rootfs` mount of the whole host. Every metric the dashboards use was checked without them. |
| docker-socket-proxy | `/var/run/docker.sock` read-only, host `docker` group | The only container that touches the socket. It runs as `nobody`, and accepts only requests from `alloy` and `cadvisor`, and only `GET` on a regex allow-list (containers, logs, stats, events, networks). `POST`/`DELETE`, exec and everything else get a 403. |
| Alloy | none | Gets logs over HTTP from the proxy. It runs as its own non-root user (the image defaults to root only for direct socket access). |
| Grafana, Prometheus, Loki, Alertmanager | config files read-only + a named volume | Nothing from the host. |

### Logs and label cardinality

Alloy parses the app's JSON log lines and promotes **only `level`** to a Loki label (4 possible values). The
other labels are `service`, `container` and `compose_project`, which grow only with the number of containers.
Per-request fields (`method`, `route`, `status`, `path`, `request_id`) are attached as **structured metadata**.
You can still filter on them (`{service="app"} | status="500"`), but they don't create a new stream per value. Making
`request_id` or `path` a label would create a stream per request, which is the classic way to take Loki down. The log
line timestamp is taken from the app's own `time` field.

I learned this the practical way while building the dashboards. A first version of the "top error paths" panel grouped
log lines by `path`. The test traffic includes 404s on random URLs, and within minutes the query hit Loki's series limit and
failed. Grouping by `route` (bounded) fixed it.

The same rule applies to metrics. The app labels by route pattern, not raw path. cAdvisor only exports the
metric groups the dashboards use, and only the compose service/project container labels.

### Dashboards

Three dashboards are provisioned as code into the **DevOps Task** folder (`monitoring/grafana/dashboards/*.json`).
The screenshots below come from the running stack with test traffic and an injected error spike.

**Application:** request rate, 5xx ratio, p50/p95/p99 latency, status codes, per-route latency, Go runtime, and
a **Loki panel** of error/warning logs next to the metrics, plus log-derived errors by route and status.

![Application dashboard](docs/images/grafana-application.png)

**Host (node-exporter):** CPU by mode, memory, load, pressure stall info, filesystem usage, disk I/O, network
throughput and errors.

![Host dashboard](docs/images/grafana-host.png)

**Containers (cAdvisor):** CPU and memory per container, **memory as a percentage of each container's limit**,
OOM kills, network and container logs.

![Containers dashboard](docs/images/grafana-containers.png)

### Alerts

Rules live in `monitoring/prometheus/rules/alerts.yml`. They have unit tests (`monitoring/prometheus/tests/`,
run by `make promtool` and in CI) that check each alert fires *and* doesn't fire at the edges, e.g. a single error on
almost no traffic.

| Alert | Condition | Severity | Why this threshold |
|---|---|---|---|
| `AppInstanceDown` | `up{job="app"} == 0` for 1m | critical | The service is unreachable. 1m rides out a single failed scrape or a restart but still pages fast. |
| `AppHighErrorRate` | 5xx > 5% of user requests for 5m, and > 0.1 req/s | critical | 5% is well above normal (≈0%) but tolerates a stray error. The traffic floor stops 1 error out of 3 requests at 3 am from paging anyone. `/health` and `/metrics` are excluded so probes don't dilute the ratio. |
| `AppHighLatencyP95` | p95 > 500 ms for 10m | warning | The handler normally answers in about a millisecond, so 500 ms means something is wrong (CPU throttling, GC pressure, a slow dependency) but users still get answers. |
| `HostDiskUsageHigh` / `Critical` | > 80% for 10m / > 90% for 5m | warning / critical | 80% leaves time to clean up or grow the volume. At 90%, Docker image pulls and log writes start failing soon. The critical alert inhibits the warning. |
| `HostHighCpuUsage` | > 90% for 15m | warning | Short CPU spikes are normal (builds, pulls). Sustained saturation means the instance is undersized. |
| `HostMemoryLow` | < 10% available for 10m | warning | Below this the kernel starts reclaiming hard, and the OOM killer is next. |
| `ContainerMemoryNearLimit` | working set > 90% of limit for 5m | warning | Catches a leak *before* the container is OOM-killed and restarted. |
| `ScrapeTargetDown` | any other target down for 5m | warning | A silent monitoring gap is a problem too. |

Critical alerts go to Discord within ~10 s and repeat hourly. Warnings are batched and repeat every 4 h. If
`AppInstanceDown` is firing, the app's error and latency alerts are suppressed, because they're symptoms of the same thing.

Alerts go to a `#devops-alerts` channel through a Discord webhook (channel settings → Integrations → Webhooks). To
wire up your own channel:

```bash
ALERT_DISCORD_WEBHOOK_URL='https://discord.com/api/webhooks/...' make env   # writes secrets/alert_webhook_url
docker compose --profile monitoring restart alertmanager
make alert-test                                                            # test alert, resolves after 3 min
```

Each message carries the summary, the description and, where there is one, a runbook link. Resolved alerts get a
message too. This is the error-spike alert from the walkthrough below, as it arrived:

![Discord: AppHighErrorRate firing and resolved](docs/images/discord-alerts.png)

For Slack, swap the receiver to `slack_configs` with the same file. While the file is empty, alerts still show up in
Prometheus and Alertmanager; they just aren't delivered anywhere.

#### Runbook: app down

1. `docker compose ps app` and `docker compose logs --tail=100 app` (on EC2: `deploy-app.sh status`, or open the
   CloudWatch log group, whose name is a Terraform output).
2. If the container is restarting, look at the last log lines before exit, and at **Containers → OOM kills**.
3. If it started right after a deploy, roll back: `deploy-app.sh rollback` or the *Deploy* workflow with the previous tag.

### Walkthrough: investigating an error spike

This is what the screenshots above show. Traffic was ~10 req/s, and then the `/fault` endpoint was used to return
500s and slow 503s for four minutes.

1. **Alert.** `AppHighErrorRate` goes *pending* as soon as the 5xx ratio crosses 5%, and *fires* after 5 minutes.
   The Discord message says which alert and links here.
2. **Is it real, and how big?** On the *Application* dashboard, the **Error rate** stat turns red. **Responses by status
   code** shows 500 and 503 appearing next to the normal 200s and 404s. The 404s are expected noise and
   don't count towards the alert.
3. **Where?** **5xx by route (logs)** and **Errors & warnings by route and status** both point at a single route, `/fault`. The other routes
   are clean, so it isn't the whole service. **p95 latency by route** shows the same route got slow too, which
   suggests a slow dependency rather than a crash loop.
4. **Which requests?** The **Error & warning logs** panel shows the matching lines over the same time range. Each line has
   status, method, path, duration and `request_id`. Expand one, copy the `request_id`, and in *Explore* run
   `{service="app"} | request_id="<id>"` to see everything about that one request.
5. **Is it resources?** The *Containers* dashboard shows the app's CPU and memory far below its limits, with no OOM kills. The
   *Host* dashboard is flat. So it isn't capacity.
6. **Did we just deploy?** The **Version** stat on the Application dashboard (and `app_build_info`) shows whether
   the version changed around the start of the spike. If it did, roll back first and investigate after. In the screenshot
   the version did change (`0.0.0-local` → `1.0.0`), but before the traffic started, minutes ahead of the spike. So a deploy
   wasn't the cause, and the errors matched the injected fault exactly.

## System health script

`scripts/system_health.sh` checks CPU, memory, disk (every real filesystem), load per core and the top processes. It appends a
timestamped entry to a log file and exits with a Nagios-style code, so it works with cron, systemd or any monitoring agent.

```bash
scripts/system_health.sh                      # human-readable report, log to ./health_log.txt
scripts/system_health.sh --json --quiet       # JSON Lines only, for log shippers
scripts/system_health.sh --disk 70 --cpu 80   # custom thresholds (see --help)
HEALTH_WEBHOOK_URL=https://discord.com/api/webhooks/... scripts/system_health.sh
```

- **Exit codes:** `0` OK, `1` WARNING, `2` CRITICAL, `3` UNKNOWN (the script itself failed).
- **Logging:** the log rotates at 1 MiB, keeping 5 files, with `flock` so overlapping runs can't corrupt it.
- **Notifications:** with `HEALTH_WEBHOOK_URL` set, it posts to Slack/Discord only when the overall status **changes**
  (OK → WARNING, CRITICAL → OK). It doesn't post on every run. The URL is handed to curl on stdin, so the webhook
  token never shows up in `ps`.
- **Robustness:** `df` is wrapped in a timeout so a hung NFS mount can't hang the script. It is shellcheck-clean,
  and `scripts/tests/test_system_health.sh` has 20 tests, including the webhook behaviour (with a fake curl).

Run it every 5 minutes with the **systemd timer** (preferred):

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -m 0644 scripts/systemd/system-health.{service,timer} /etc/systemd/system/
sudo install -m 0600 scripts/systemd/system-health.env.example /etc/default/system-health   # optional webhook
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
journalctl -u system-health.service -n 20
```

The service is a hardened oneshot: `DynamicUser`, `ProtectSystem=strict`, private `/tmp` and devices, and restricted
address families. It scores 3.4 ("OK") in `systemd-analyze security`, and the log goes to `/var/log/system-health/`.

Or use **cron**: `sudo install -m 0644 scripts/cron/system-health /etc/cron.d/system-health`. This runs every 5 minutes as an
unprivileged `healthcheck` user. The comments in that file show how to create the user and the log directory.

## Security

A summary of the controls described above:

- **Supply chain:**
  - Actions are pinned by SHA, base and tool images by digest, and Dependabot is on.
  - Images are signed with cosign (keyless) and carry an SBOM attestation and SLSA provenance.
  - ECR tags are immutable and images are scanned on push.
- **Pipeline gates:**
  - Trivy fails the build on CRITICAL image vulnerabilities, and on HIGH/CRITICAL IaC misconfigurations.
  - Lint, test and coverage gates apply to every PR, and `main` re-runs all of them before releasing.
- **Credentials:**
  - No static cloud keys anywhere: GitHub OIDC with per-purpose roles (publish vs. deploy-per-environment), each
    trusting only one branch or environment.
  - Grafana and webhook secrets are git-ignored files mounted as secrets. Kubernetes secrets come from a git-ignored env file.
- **Runtime:**
  - Distroless non-root image, read-only filesystem, no capabilities, `no-new-privileges`, resource limits.
  - Restricted Pod Security Standard and default-deny-style NetworkPolicy in Kubernetes.
- **Host:**
  - No SSH (SSM only) and IMDSv2 with hop limit 1.
  - Minimal security group (in: 80 from allowed CIDRs, out: 443) and encrypted volumes.
  - Least-privilege instance role.
- **State:** a private, versioned, KMS-encrypted, TLS-only S3 bucket with locking.

Not done here and worth doing before real traffic: HTTPS (ALB + ACM, or Caddy with Let's Encrypt on the instance),
a WAF/rate limiting, and `cosign verify` in the deploy step.

## Cost estimate

On-demand list prices in us-east-1, 730 h/month, rounded up. Check them with the
[AWS Pricing Calculator](https://calculator.aws/) before relying on them.

| Item | Staging | Production |
|---|---|---|
| EC2 (t3.micro / t3.small) | $7.60 | $15.20 |
| EBS gp3 (10 / 20 GB) | $0.80 | $1.60 |
| Public IPv4 address | $3.65 | $3.65 |
| CloudWatch Logs (≈1 GB ingest + storage) | $0.55 | $0.60 |
| **Per environment** | **≈ $13** | **≈ $21** |
| Shared: KMS key for state ($1), S3 state, ECR storage (~12 MB per image) | ≈ $1.20 | |
| **Total** | **≈ $35 / month** | |

SSM, OIDC, IAM and the first 100 GB of outbound data are free. GitHub Actions minutes are free for public repos.

To make it cheaper:

- Graviton `t4g` instances are ~20% cheaper; the image is already multi-arch, so just set `architecture = "arm64"`.
- A 1-year Savings Plan saves ~30–40%.
- Staging could be stopped outside working hours.

At higher scale, the first real cost is an ALB (~$18/month), which you'd add together with a second instance for zero-downtime deploys.

## Design decisions and trade-offs

- **Go and the standard library.** It produces a single static binary, so the image can be distroless and 12 MB, starts in
  milliseconds, and has few dependencies to patch. Go's built-in router has supported method-and-pattern routes since 1.22, which is
  also what gives the bounded `route` label.
- **Plain EC2 + Docker instead of ECS/EKS for the AWS target.** The task asked for EC2, and for a single small service it's the
  cheapest and easiest option to reason about. The deploy script and the pipeline's smoke test plus rollback make it safe
  enough. The Kubernetes manifests show the orchestrated version.
- **SSM Run Command instead of SSH for deploys.** No inbound management port and no SSH keys to rotate. Every
  command is logged in CloudTrail, and the deploy role is limited to instances with matching tags.
- **Version = `VERSION` file + run number.** Every merge to `main` gets a unique, monotonically increasing semver
  tag without needing a human or commit-message conventions. Bumping minor/major is still an explicit, reviewed change.
- **GHCR and ECR.** GHCR works for anyone who forks the repo. ECR is what the EC2 instance pulls from (IAM auth, no
  registry credentials on the box).
- **Terraform split into bootstrap / global / app.** The state bucket can't store its own state. Shared things (ECR,
  OIDC) shouldn't be destroyed along with an environment. Per-environment state means a mistake in staging can't touch
  production state.
- **Compose profile for monitoring.** `docker compose up` stays fast for working on the app, and one flag brings up the
  whole stack.
- **Traefik for kind.** ingress-nginx is retired, and Traefik is small. I scoped its RBAC to the app namespace,
  because the stock ClusterRole can read every Secret in the cluster.
- **Alloy + socket proxy instead of mounting `docker.sock`.** Anything with the Docker socket is effectively root on
  the host. A GET-only proxy keeps log collection and container metrics without handing that out.

## What I would improve next

- HTTPS everywhere: an ALB with ACM in front of EC2 (and two instances for zero-downtime deploys), or Caddy on the instance.
- Verify the cosign signature in `deploy-app.sh` before running an image.
- Run the monitoring stack on AWS too (or use Amazon Managed Prometheus + Grafana), with Alloy on the instance shipping to it.
  Right now EC2 sends logs to CloudWatch and the full stack runs locally.
- SLO-based, multi-window burn-rate alerts instead of fixed thresholds once there's real traffic history.
- Renovate to also bump image versions in `docker-compose.yml` and the Kubernetes manifests.
- Integration tests in CI that run `terraform plan` against a sandbox account and the kind rollout demo on every PR.
- Remote cache and a merge queue if the team grows.

## AI usage

I used an AI assistant (Claude) throughout this task as a pair programmer: to draft code and configs, look up flags and API changes
for current tool versions, and write first drafts of this README. I reviewed every file it produced, and I verified
the claims in this README by running them:

- tests and linters;
- `terraform test`;
- the kind rollout demo;
- deploy/rollback against a local registry;
- the full observability stack with real traffic for the screenshots.

The AI got several things wrong that only running them exposed, for example:

- a Trivy ignore comment that never matched;
- cAdvisor OOM detection silently disabled without `CAP_SYSLOG`;
- Traefik breaking once its cluster-wide Secret access was removed;
- node-exporter reporting the container's network instead of the host's.

The design choices and trade-offs above are mine.
