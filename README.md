# devops-task: build, ship, deploy and observe a small web service

A small Go HTTP service taken from source to a production-ready, observable deployment:

| Area | What is in this repo |
|---|---|
| **App** | Go 1.26 service: `GET /`, `GET /health`, `GET /metrics`, JSON logs, env-only config, graceful `SIGTERM` ([app/](app/)) |
| **Container** | Multi-stage, digest-pinned, distroless, non-root, `HEALTHCHECK`, OCI labels, **~18 MB** image ([Dockerfile](Dockerfile)) |
| **CI/CD** | PR gates (golangci-lint, tests + coverage, hadolint, shellcheck, terraform validate, kubeconform, Trivy) and release pipeline (multi-arch build, cache, SHA + semver tags, GHCR, cosign, SBOM, SSM deploy, smoke test, auto-rollback) ([.github/workflows/](.github/workflows/)) |
| **IaC** | Terraform: EC2 in default VPC, least-privilege instance profile, SSM-only access, CloudWatch Logs with retention, S3 remote state with native locking, staging/production via tfvars ([terraform/](terraform/)) |
| **Kubernetes** | Kustomize manifests: 2+ replicas, zero-downtime rolling update, probes, requests/limits, restricted security context, ConfigMap/Secret, Service + Ingress, HPA, PDB, NetworkPolicy ([k8s/](k8s/)) |
| **Observability** | Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor; dashboards and data sources provisioned as code, 8 alert rules ([monitoring/](monitoring/), [docker-compose.monitoring.yml](docker-compose.monitoring.yml)) |
| **Automation** | `system_health.sh` (shellcheck-clean, JSON output, thresholds, exit codes, log rotation, webhook alerts) with cron and systemd timer ([scripts/](scripts/)) |

---

## Table of contents

1. [Quick start (local)](#1-quick-start-local)
2. [Running tests, the health script, Terraform and Kubernetes](#2-running-everything-else)
3. [Architecture](#3-architecture)
4. [CI/CD pipeline](#4-cicd-pipeline)
5. [Infrastructure as Code](#5-infrastructure-as-code-terraform)
6. [Kubernetes](#6-kubernetes)
7. [Observability](#7-observability)
8. [Linux automation script](#8-linux-automation-script)
9. [Design decisions](#9-design-decisions)
10. [Deployment & rollback strategy](#10-deployment--rollback-strategy)
11. [Security considerations](#11-security-considerations)
12. [AWS cost estimate](#12-rough-monthly-aws-cost-estimate)
13. [What I would improve with more time](#13-what-i-would-improve-with-more-time)
14. [Use of AI tools](#14-use-of-ai-tools)

---

## 1. Quick start (local)

### Prerequisites

| Tool | Version used | Needed for |
|---|---|---|
| Docker Engine / Desktop with Compose v2 | 27.x / 2.29 | app + monitoring stack |
| Go | 1.26 | running tests outside Docker (optional) |
| kind + kubectl | kind 0.30+, kubectl 1.30+ | Kubernetes section |
| Terraform | ≥ 1.10 | AWS section |
| AWS CLI v2 | | AWS section |

### Run the app only

```bash
docker compose up -d --build
curl -s localhost:8080/        # {"message":"Hello from DevOps Task!","status":"running","version":"0.1.0-local"}
curl -s localhost:8080/health  # {"status":"ok","version":"0.1.0-local"}
curl -s localhost:8080/metrics | grep http_requests_total
docker compose ps              # STATUS shows (healthy)
```

### Run the app plus the full observability stack

```bash
cp .env.example .env
# set GF_ADMIN_PASSWORD (and optionally ADMIN_TOKEN) in .env; for example:
sed -i.bak "s/^GF_ADMIN_PASSWORD=.*/GF_ADMIN_PASSWORD=$(openssl rand -hex 12)/; s/^ADMIN_TOKEN=.*/ADMIN_TOKEN=$(openssl rand -hex 16)/" .env && rm .env.bak

docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d --build
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml ps
```

* **Grafana:** <http://localhost:3000>. Log in with `GF_ADMIN_USER` / `GF_ADMIN_PASSWORD` from `.env`.
  Dashboards are under **Dashboards → DevOps Task**: *Application*, *Host*, *Containers*. *Application* is the home dashboard.
* Prometheus, Loki, Alloy, Node Exporter and cAdvisor are **not** published to the host by design. To look at them directly:
  `docker compose -f docker-compose.yml -f docker-compose.monitoring.yml exec grafana wget -qO- http://prometheus:9090/api/v1/targets | head`
  (or temporarily add a `ports:` entry).

Generate traffic and an error spike to see the dashboards and alerts move:

```bash
# normal traffic
for i in $(seq 1 300); do curl -s -o /dev/null localhost:8080/; sleep 0.1; done &
# 5xx errors (needs ADMIN_TOKEN in .env)
source .env; for i in $(seq 1 100); do curl -s -o /dev/null -X POST -H "X-Admin-Token: $ADMIN_TOKEN" localhost:8080/admin/simulate-error; sleep 0.2; done
```

Tear down: `docker compose -f docker-compose.yml -f docker-compose.monitoring.yml down -v`

### Configuration (environment variables)

| Variable | Default | Description |
|---|---|---|
| `PORT` | `8080` | Listen port |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |
| `APP_ENV` | `development` | Environment name (in logs and the `app_build_info` metric) |
| `APP_VERSION` | build-time `-X main.version` | Normally baked into the image by CI. The env var only overrides it |
| `SHUTDOWN_TIMEOUT` | `15s` | Max time to drain in-flight requests after SIGTERM |
| `ADMIN_TOKEN` | *(empty)* | **Secret.** Enables `POST /admin/simulate-error` (used to demo alerting). Disabled when empty |

---

## 2. Running everything else

### Unit tests

```bash
cd app
go test -race -cover ./...        # ok  devops-task  coverage: 64.1% of statements
go vet ./...
```

The tests cover all endpoints, the 404 path, draining `/health`, metric names and labels (including a check that raw paths never become labels), the auth on the admin endpoint, JSON log shape, and config parsing and validation.

### Health script

```bash
./scripts/system_health.sh --help
./scripts/system_health.sh --disk 80 --cpu 90 --mem 85         # human-readable, exit 0/1/2
./scripts/system_health.sh --json --log-file /tmp/health_log.txt
echo $?                                                        # 0 OK, 1 WARNING, 2 CRITICAL, 3 UNKNOWN
```

On macOS run it in a Linux container, because it reads `/proc`:
`docker run --rm -v "$PWD/scripts:/s:ro" debian:stable-slim bash -c 'apt-get update -qq && apt-get install -yqq procps >/dev/null && /s/system_health.sh'`

Install on a server: see [§8](#8-linux-automation-script).

### Terraform (AWS)

See [§5](#5-infrastructure-as-code-terraform) for the full walkthrough. Short version:

```bash
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply -var state_bucket_name=<unique-bucket>
# edit terraform/environments/staging.{tfvars,s3.tfbackend}
cd terraform
terraform init -backend-config=environments/staging.s3.tfbackend
terraform plan  -var-file=environments/staging.tfvars -out staging.tfplan
terraform apply staging.tfplan
terraform destroy -var-file=environments/staging.tfvars   # when done
```

### Kubernetes (kind)

One command runs the whole demo: cluster creation, deploy, rolling update under load, rollback. It also records the output:

```bash
./scripts/k8s_demo.sh --keep     # output saved to docs/evidence/k8s-rollout.txt
```

Or step by step: see [§6](#6-kubernetes).

---

## 3. Architecture

```mermaid
flowchart LR
  subgraph Dev["Developer"]
    C[git commit / PR]
  end

  subgraph CI["GitHub Actions"]
    direction TB
    PR["PR workflow<br/>golangci-lint · go test -race + coverage<br/>hadolint · shellcheck · terraform validate<br/>kubeconform · promtool/loki/alloy checks<br/>docker build → Trivy (fail on CRITICAL)"]
    REL["Release workflow (push to main)<br/>buildx linux/amd64+arm64 · GHA layer cache<br/>tags: 0.1.N + sha-abc1234 · SBOM + provenance<br/>Trivy gate · cosign keyless sign"]
    DEP["Deploy workflow (reusable)<br/>OIDC → AWS role · SSM Run Command<br/>smoke test /health + version · auto-rollback"]
  end

  REG[(GHCR<br/>ghcr.io/owner/repo)]

  subgraph AWS["AWS (ap-south-1) · Terraform"]
    direction TB
    OIDC[IAM OIDC provider +<br/>per-env deploy role]
    SSM[SSM Run Command]
    subgraph EC2["EC2 (AL2023, IMDSv2, no SSH)"]
      D[deploy.sh<br/>pull → swap → health → revert]
      APP1[app container :80→8080]
    end
    CW[(CloudWatch Logs<br/>retention 14/30d)]
    PS[(SSM Parameter Store<br/>ADMIN_TOKEN SecureString)]
    S3[(S3 tfstate<br/>versioned + lockfile)]
  end

  C --> PR
  C -->|merge| REL --> REG
  REL --> DEP --> OIDC --> SSM --> D
  D -->|docker pull| REG
  D --> APP1
  APP1 -->|awslogs driver| CW
  D -->|GetParameter| PS
  DEP -->|curl /health| APP1

  subgraph K8S["kind cluster (local)"]
    direction TB
    ING[ingress-nginx] --> SVC[Service] --> P1[Pod] & P2[Pod]
    HPA[HPA cpu 70%] -.-> DEPL[Deployment<br/>maxSurge 1 / maxUnavailable 0]
    DEPL -.-> P1 & P2
  end
  REG -.->|kind load / pull| K8S
```

### Observability data flow (local compose stack)

```mermaid
flowchart LR
  subgraph host["Docker host"]
    APP["app<br/>/metrics + JSON logs on stdout"]
    OTHERS["all other containers<br/>stdout/stderr"]
    NE["node-exporter<br/>host /proc /sys / (ro)"]
    CA["cAdvisor<br/>cgroups, /var/lib/docker (ro)"]
    DS[/"docker.sock"/]
  end

  subgraph mon["internal network: devops-task-monitoring (no host ports)"]
    PROM[(Prometheus<br/>retention 15d / 2GB<br/>alert rules)]
    ALLOY["Grafana Alloy<br/>docker discovery → JSON parse<br/>labels: service, container, level<br/>structured metadata: path, status, request_id"]
    LOKI[(Loki<br/>retention 7d)]
  end

  GRAF["Grafana :3000 (127.0.0.1 only)<br/>datasources + dashboards from files"]

  APP -- scrape 15s --> PROM
  NE -- scrape 15s --> PROM
  CA -- scrape 30s --> PROM
  DS --> ALLOY
  APP -. logs .-> DS
  OTHERS -. logs .-> DS
  ALLOY -- push --> LOKI
  PROM --> GRAF
  LOKI --> GRAF
  USER((Engineer)) --> GRAF
```

---

## 4. CI/CD pipeline

| Workflow | Trigger | Jobs |
|---|---|---|
| [`pr.yml`](.github/workflows/pr.yml) | pull request to `main` | **go**: golangci-lint, `go test -race` with coverage (job summary + artifact, 60% floor) · **static**: hadolint, shellcheck, `terraform fmt/validate`, kubeconform · **monitoring**: compose config, `promtool check config` (also checks the rules), `loki -verify-config`, `alloy fmt`, dashboard JSON · **image**: build, Trivy SARIF to the Security tab, **Trivy gate fails on CRITICAL** |
| [`main.yml`](.github/workflows/main.yml) | push to `main` | **build**: QEMU + buildx `linux/amd64,linux/arm64`, `type=gha` layer cache, tags `0.1.<run>` + `sha-<short>` (+ `latest` as a pointer only), SBOM + provenance attestations, Trivy CRITICAL gate on the pushed digest, cosign keyless signature · **deploy-staging** → **deploy-production** (opt-in, gated by environment reviewers) |
| [`deploy.yml`](.github/workflows/deploy.yml) | reusable / manual | OIDC AWS credentials → SSM `deploy.sh deploy <image>` → external smoke test (`/health` returns 200 and `/` reports the expected version) → on failure SSM `deploy.sh rollback`. Manual dispatch redeploys any older tag |

All third-party actions are **pinned to commit SHAs** (with the version in a comment), so a moved tag cannot inject code into the pipeline.

### Required secrets and variables

No AWS keys and no registry passwords are stored anywhere.

| Name | Kind | Where | Value / how |
|---|---|---|---|
| `GITHUB_TOKEN` | automatic secret | — | Pushes to GHCR (`packages: write`) and requests the OIDC token for cosign. Nothing to configure |
| `AWS_REGION` | Environment variable | `staging`, `production` | e.g. `ap-south-1` |
| `AWS_ROLE_ARN` | Environment variable | `staging`, `production` | `terraform output github_deploy_role_arn` |
| `EC2_INSTANCE_ID` | Environment variable | `staging`, `production` | `terraform output instance_id` |
| `APP_URL` | Environment variable | `staging`, `production` | `terraform output app_url` |
| `PRODUCTION_ENABLED` | Repository variable | repo | `true` once a production instance exists |
| `ADMIN_TOKEN` | app secret | **AWS SSM Parameter Store** (not GitHub) | `aws ssm put-parameter --name /devops-task-staging/admin-token --type SecureString --overwrite --value "$(openssl rand -hex 16)"` |

Setup: **Settings → Environments → New environment** `staging` and `production` → add the variables above. For `production` also add **Required reviewers** and restrict deployment branches to `main`. Then **Settings → Packages** (or the package page) → set the GHCR package visibility to **public** so the EC2 host can pull anonymously. For a private image, see the ECR note in §9.

### Evidence

**PR checks:** all four jobs green on [PR #1](https://github.com/prova116/devops-assessment/pull/1) ([run](https://github.com/prova116/devops-assessment/actions/runs/48143921748)). The first push failed before any job started: `pr.yml` was invalid YAML (a plain scalar containing `: `). This was caught on GitHub, fixed in the same PR, and `actionlint` now passes on all workflows.

![PR checks](docs/screenshots/ci-pr.png)

**Release:** the [first release run](https://github.com/prova116/devops-assessment/actions/runs/48144819693) built the multi-arch image, passed the Trivy CRITICAL gate on the pushed digest, signed it with cosign, and pushed `ghcr.io/prova116/devops-assessment:0.1.1` (plus `sha-…` and `latest`). The image is public; `docker pull ghcr.io/prova116/devops-assessment:0.1.1` works without credentials.

**Deploy (not executed):** I did not have an AWS account for this assignment, so the staging deploy job stops at its first step with `Input required and not supplied: aws-region`. That is the expected result when the GitHub Environment variables are missing, and it shows the job does not fall back to any stored credentials. The deploy path (OIDC role → SSM → `deploy.sh` → smoke test → rollback) is therefore **implemented but not demonstrated** in this submission. What has been verified about it: `actionlint` and the workflow syntax, shellcheck on `deploy.sh`, and `terraform validate` of the IAM trust and permissions. See §5 for exactly what is and isn't proven.

---

## 5. Infrastructure as Code (Terraform)

```
terraform/
├── bootstrap/                   # one-time per account, LOCAL state: S3 state bucket + GitHub OIDC provider
├── modules/
│   ├── app_server/              # SG, IAM instance profile, EC2 + user data, EIP, log group, SSM parameter
│   │   ├── user_data.sh.tftpl   # installs Docker, writes config + deploy.sh, starts the container
│   │   └── files/deploy.sh      # pull → swap → health check → revert (also used by CI via SSM)
│   └── github_deploy_role/      # OIDC-trusted role, scoped to one repo + one GitHub Environment
├── environments/
│   ├── staging.tfvars / staging.s3.tfbackend
│   └── production.tfvars / production.s3.tfbackend
├── main.tf  variables.tf  outputs.tf  versions.tf
```

What each requirement maps to:

| Requirement | Implementation |
|---|---|
| EC2 in a VPC, minimal ports | Default VPC; SG ingress **only TCP 80** from `allowed_http_cidrs`; **no port 22** (SSM Session Manager instead). Egress limited to 80/443 |
| Least-privilege instance profile | `AmazonSSMManagedInstanceCore` (needed for SSM) + inline policy: `logs:CreateLogStream/PutLogEvents` on **this** log group, `ssm:GetParameter` on **this** parameter. No ECR permissions, because the image comes from public GHCR |
| No static keys | Instance role for the host; GitHub OIDC for CI. No `aws_access_key_id` anywhere |
| Bootstrap | `user_data.sh.tftpl`: `dnf install docker`, writes `/etc/devops-task/deploy.env` (0600) and `/opt/devops-task/deploy.sh`, runs the first deploy |
| Logs → CloudWatch with retention | Docker `awslogs` log driver → `/<name>/app`, `retention_in_days` = 14 (staging) / 30 (prod) |
| Remote state + locking | S3 backend, `encrypt = true`, **`use_lockfile = true`** (S3-native locking, Terraform ≥ 1.10). The DynamoDB lock table is deprecated. Bucket is versioned, encrypted, public-access-blocked, TLS-only, with `prevent_destroy` |
| staging + production from the same code | One root module; environment-specific values live only in `environments/<env>.tfvars` and the state key in `<env>.s3.tfbackend` |
| Hardening extras | IMDSv2 required with hop limit 1 (containers cannot steal instance credentials), encrypted gp3 root volume, AL2023 AMI from the SSM public parameter, Graviton auto-detection (`t4g.*` → arm64 AMI; the image is multi-arch) |

### Walkthrough

```bash
aws sts get-caller-identity                     # confirm the account
# 1) one-time bootstrap (skip the OIDC provider if the account already has it)
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply -var state_bucket_name=devops-task-tfstate-<acct-id>
#    add -var create_github_oidc_provider=false if it already exists

# 2) fill in OWNER/REPO, the image, and the bucket name
$EDITOR terraform/environments/staging.tfvars terraform/environments/staging.s3.tfbackend

# 3) plan / apply staging
cd terraform
terraform init -backend-config=environments/staging.s3.tfbackend
terraform plan -var-file=environments/staging.tfvars -out staging.tfplan
terraform apply staging.tfplan
terraform output                                 # copy into the GitHub Environment variables

# 4) set the app secret out-of-band, then verify
aws ssm put-parameter --name "$(terraform output -raw admin_token_parameter)" \
  --type SecureString --overwrite --value "$(openssl rand -hex 16)"
curl -s "$(terraform output -raw app_url)/health"
aws logs tail "$(terraform output -raw log_group)" --since 10m

# production: same code, other state and vars
terraform init -reconfigure -backend-config=environments/production.s3.tfbackend
terraform plan -var-file=environments/production.tfvars

# 5) clean up
terraform destroy -var-file=environments/staging.tfvars
```

### Status: written and validated, not applied

I did not have an AWS account during this assignment, so there is **no `terraform plan`/`apply` output and no live EC2 deploy** in this submission. I chose to say so plainly rather than present simulated output as real.

| | Status |
|---|---|
| `terraform fmt -check` and `terraform validate` (root module + bootstrap, AWS provider 6.x) | ✅ passes in CI on every PR ([run](https://github.com/prova116/devops-assessment/actions/runs/48143921748)) |
| `shellcheck` on `deploy.sh` (on-host deploy and rollback) | ✅ passes in CI |
| Image the user data pulls (`ghcr.io/prova116/devops-assessment`) | ✅ published, public, multi-arch, so it also runs on `t4g` Graviton |
| `terraform plan` / `apply` against a real account | ❌ not run (no account) |
| End-to-end deploy via OIDC → SSM, smoke test, automatic rollback | ❌ not run (depends on the above) |

`validate` proves the configuration is internally consistent: types, references, required arguments, the IAM policy documents. It cannot prove things only an API call reveals, such as AMI parameter availability in the region, account limits, or IAM propagation timing. Those are the first things I would check on a real apply. The walkthrough above is the exact sequence I would run, and `terraform destroy` is the last step.

---

## 6. Kubernetes

Manifests in [`k8s/`](k8s/) (Kustomize): `namespace` (Pod Security **restricted** enforced), `configmap`, `deployment`, `service`, `ingress`, `hpa`, `pdb`, `networkpolicy`, plus `kind-config.yaml` and `secret.example.yaml`.

| Requirement | How |
|---|---|
| ≥ 2 replicas, rolling update | `replicas: 2`, `maxSurge: 1`, `maxUnavailable: 0`, `minReadySeconds: 5` |
| Probes on `/health` | `startupProbe` (slow starts don't trigger liveness), `readinessProbe` (5s), `livenessProbe` (10s × 3) |
| Zero-downtime termination | App fails `/health` on SIGTERM then drains. `preStop: sleep 5` gives kube-proxy and ingress time to drop the endpoint first. `terminationGracePeriodSeconds: 30` > `SHUTDOWN_TIMEOUT` 15s + 5s |
| Requests and limits | `cpu 50m / 250m`, `memory 32Mi / 128Mi` (the app idles at about 10 MiB) |
| Service + Ingress | ClusterIP Service; Ingress `devops-task.localtest.me` (ingress-nginx). Alternative: `kubectl -n devops-task port-forward svc/devops-task 8080:80` |
| ConfigMap + Secret | Non-secret config in the ConfigMap. The Secret is **not committed**: it is created at deploy time with `kubectl create secret … --from-literal=ADMIN_TOKEN=$(openssl rand -hex 16)` (see `secret.example.yaml`) |
| securityContext | `runAsNonRoot`, UID/GID 65532, `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, drop `ALL` capabilities, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false` |
| HPA | CPU 70% of request, 2 to 6 replicas, fast scale-up, 5-minute scale-down stabilization |
| Extras | PodDisruptionBudget (`minAvailable: 1`), topology spread across nodes, NetworkPolicy allowing only TCP 8080 |

### Step by step

```bash
kind create cluster --name devops-task --config k8s/kind-config.yaml
docker build --build-arg VERSION=0.1.0 -t devops-task:0.1.0 .
docker build --build-arg VERSION=0.2.0 -t devops-task:0.2.0 .
kind load docker-image devops-task:0.1.0 devops-task:0.2.0 --name devops-task

# metrics-server (needed by HPA; kind needs --kubelet-insecure-tls) and ingress-nginx
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.9.1/components.yaml
kubectl -n kube-system patch deploy metrics-server --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.15.1/deploy/static/provider/kind/deploy.yaml

kubectl apply -k k8s/
kubectl -n devops-task create secret generic devops-task-secrets --from-literal=ADMIN_TOKEN="$(openssl rand -hex 16)"
kubectl -n devops-task rollout status deploy/devops-task
curl http://devops-task.localtest.me/

# zero-downtime rolling update
kubectl -n devops-task set image deploy/devops-task app=devops-task:0.2.0
kubectl -n devops-task rollout status deploy/devops-task
kubectl -n devops-task rollout history deploy/devops-task

# rollback
kubectl -n devops-task rollout undo deploy/devops-task
kubectl -n devops-task rollout status deploy/devops-task
```

### Rolling update and rollback output

`scripts/k8s_demo.sh` runs all of the above while an in-cluster load generator sends about 5 req/s to the Service. At the end it reports how many requests failed during the update and the rollback.

Result of the last run on a 3-node kind cluster (full log: [`docs/evidence/k8s-rollout.txt`](docs/evidence/k8s-rollout.txt); repeated `Waiting for…` lines trimmed):

```text
### Rolling update v0.1.0 -> v0.2.0
$ kubectl -n devops-task set image deployment/devops-task app=devops-task:0.2.0
deployment.apps/devops-task image updated
$ kubectl -n devops-task rollout status deployment/devops-task --timeout=180s
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out
$ kubectl -n devops-task rollout history deployment/devops-task
REVISION  CHANGE-CAUSE
1         <none>
2         upgrade to 0.2.0

### Rollback with kubectl rollout undo
$ kubectl -n devops-task rollout undo deployment/devops-task
deployment.apps/devops-task rolled back
$ kubectl -n devops-task rollout status deployment/devops-task --timeout=180s
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out
$ kubectl -n devops-task rollout history deployment/devops-task
REVISION  CHANGE-CAUSE
2         upgrade to 0.2.0
3         <none>
$ kubectl -n devops-task get deploy devops-task -o jsonpath={.spec.template.spec.containers[0].image}
devops-task:0.1.0

### Downtime report from load generator
requests sent during update + rollback: 149, non-200 responses: 0
```

**Zero failed requests** across the update and the rollback. This comes from `maxUnavailable: 0` plus readiness gating on `/health`, the `preStop` sleep, and the app failing `/health` and draining on SIGTERM.

Notes from testing, kept here on purpose:

* **An earlier run had 10 failures out of 210 requests.** It ran while the monitoring stack, another project's ~20 containers, and the 3 kind nodes were all sharing a 4 GB Docker VM (load average above 100). The kubelet restarted one pod, and the Kubernetes API server itself timed out. Rerunning with the monitoring stack stopped gave 0 failures. The script now prints the time and HTTP code of every failed request, plus probe and kill events, so a failure is diagnosable instead of being just a count.
* **The ingress admission webhook can refuse connections for a few seconds** after its controller reports Ready. `kubectl apply` is therefore retried.
* In this run the HPA showed `cpu: <unknown>/70%` because metrics-server had not produced its first sample yet. An earlier run on the same manifests showed `cpu: 24%/70%`. Also, `curl http://devops-task.localtest.me/` from the host was reset 22 seconds after the Ingress was created; I did not dig further. The in-cluster load test goes through the Service, and `kubectl port-forward svc/devops-task 8080:80` is the documented alternative.

### How this changes for production on EKS

* **Ingress:** AWS Load Balancer Controller (ALB Ingress or Gateway API) with ACM TLS certificates and WAF, instead of ingress-nginx (now retired upstream). Route 53 records via ExternalDNS.
* **Secrets:** External Secrets Operator syncing from AWS Secrets Manager / SSM, or the Secrets Store CSI driver. EKS envelope encryption of Secrets with a KMS key. No hand-made `kubectl create secret`.
* **Identity:** IRSA or **EKS Pod Identity** so pods get scoped AWS credentials, plus a dedicated ServiceAccount per app.
* **Node autoscaling:** Karpenter (or Cluster Autoscaler with managed node groups) across 3 AZs, a mix of Spot and On-Demand, Graviton nodes (the image is already multi-arch).
* **Delivery:** GitOps (Argo CD or Flux) watching a Helm chart / Kustomize overlay per environment. CI only bumps the image tag. Progressive delivery with Argo Rollouts (canary analysed against Prometheus error rate).
* **Policy and supply chain:** Kyverno or Gatekeeper to enforce non-root, resource limits and **signed images** (verify the cosign signatures this pipeline already produces). Image pulls from ECR with a pull-through cache.
* **Observability:** kube-prometheus-stack (or Amazon Managed Prometheus + Grafana), Loki on S3, ServiceMonitor for the app. HPA could scale on request rate via KEDA or the Prometheus adapter.
* **Resilience:** PDBs (present), topology spread across zones, `priorityClassName`, VPA recommendations to right-size requests.

---

## 7. Observability

### Metrics (Prometheus)

* Scrapes `app:8080/metrics` (15s), `node-exporter:9100` (15s), `cadvisor:8080` (30s; heavier, and capacity views don't need 15s), and self-monitoring of Prometheus, Loki, Alloy and Grafana.
* **Retention:** `--storage.tsdb.retention.time=15d` **and** `--storage.tsdb.retention.size=2GB`, whichever is hit first. 15 days covers two weekly cycles for comparison. The size cap stops a cardinality bug from filling the disk.
* App metrics: `http_requests_total{method,route,code}`, `http_request_errors_total{method,route}`, `http_request_duration_seconds` histogram (buckets 1ms to 5s), `http_requests_in_flight`, `app_build_info{version,environment}`, plus Go runtime and process metrics.
* **Cardinality:** `route` is the *matched route pattern* (`GET /{$}`, `GET /health`, `unmatched`), never the raw URL, so scanners hitting random paths cannot create new series. A unit test enforces this.

### Logs (Alloy → Loki)

* Alloy discovers **all** containers through the Docker API (`discovery.docker`) and tails them with `loki.source.docker`.
* For the app (`service="app"`) it parses the JSON (`stage.json`), uses the app's own timestamp, and splits fields as follows:

| Field | Stored as | Why |
|---|---|---|
| `service`, `container`, `compose_project` | **label** | Bounded by the number of containers; every query starts with one of them |
| `level` | **label** | Only 4 values. Almost every investigation filters on it (`level="ERROR"`) |
| `path`, `route`, `status`, `method`, `request_id`, `duration_ms` | **structured metadata** | `path` and `request_id` are unbounded. As labels they would create a stream per value and degrade Loki. As structured metadata they are still filterable: `{service="app"} \| status="500"` or `\| path="/admin/simulate-error"` |

* **Retention:** `limits_config.retention_period: 168h` (7 days), enforced by the compactor (`retention_enabled: true`). Logs are for recent debugging; long-term trends live in metrics. In AWS, CloudWatch keeps 14 or 30 days.
* Probe and scrape requests (`/health`, `/metrics`) are logged at DEBUG, so the default INFO level isn't flooded every few seconds.

### Dashboards (provisioned as code)

Data sources: [`monitoring/grafana/provisioning/datasources/datasources.yml`](monitoring/grafana/provisioning/datasources/datasources.yml), with fixed UIDs so dashboards reference them reliably. Dashboards: [`monitoring/grafana/dashboards/`](monitoring/grafana/dashboards/), loaded by a file provider with `allowUiUpdates: false`. Git is the source of truth.

| Dashboard | Contents |
|---|---|
| **Application** (`app.json`) | Stats (instances up, req/s, 5xx %, p95, in-flight, version). Request rate by route and status. **p50/p95/p99 latency**. **Error-rate % panel next to a Loki logs panel** (filtered by a `$level` variable, default ERROR+WARN) on the same time axis. Log volume by level. 4xx/5xx by route. Process memory and CPU |
| **Host** (`host.json`) | CPU busy and CPU by mode, memory used / cache / total, disk usage per mountpoint, disk I/O, load average (and load per core), network rx/tx and errors/drops |
| **Containers** (`containers.json`) | Per-container CPU (cores and **% of CPU limit**), memory working set, **memory % of configured limit** (time series + bar gauge, 80/90% thresholds), network per container, count of containers above 80% of their limit |

Screenshots:

Captured from the local stack (Docker Desktop on an 8-core / 4 GB VM) while a load script sent normal traffic, some 404s, and a ~6-minute burst of 5xx via `POST /admin/simulate-error`. A Kubernetes demo ran on the same machine at the same time, which explains the latency and load peaks.

**Application.** The 5xx rate peaks at 10.8%, above the red 5% alert threshold, and the logs panel on the same time axis sits right beside it:

![Application dashboard](docs/screenshots/dashboard-app.png)

**Host** (Node Exporter, describing the Docker Desktop VM):

![Host dashboard](docs/screenshots/dashboard-host.png)

**Containers** (cAdvisor; 30 containers on this machine, including another project's). The "% of limit" panels exposed a real sizing problem, described below:

![Containers dashboard](docs/screenshots/dashboard-containers.png)

What the stack caught during this test run (from `max_over_time(ALERTS[2h])` in Prometheus):

| Alert | Reached | Meaning |
|---|---|---|
| AppHighErrorRate | **firing** | The error burst stayed above 5% for more than 5 minutes, so the alert fired as designed |
| AppInstanceDown, AppHighLatencyP95, HostHighCpu | pending only | Short scrape failures and latency peaks while the machine was overloaded. The `for` durations kept them from paging, which is the intended behavior |
| ContainerMemoryNearLimit (cadvisor) | pending | cAdvisor reached 95% of its original 256 MiB limit while tracking 30 containers. The limit was raised to 512 MiB (and Grafana's to 768 MiB). This was found through the dashboard itself, which is what the dashboard is for |

### Alerting rules ([`monitoring/prometheus/alerts.yml`](monitoring/prometheus/alerts.yml))

| Alert | Condition | `for` | Reasoning |
|---|---|---|---|
| **AppInstanceDown** (critical) | `up{job="app"} == 0` | 1m | 4 consecutive failed 15s scrapes. A restart (under 5s) or one slow scrape won't fire it, but a real outage pages within about a minute |
| **AppHighErrorRate** (critical) | 5xx / all > **5%** over 5m, **and** > 0.2 req/s | 5m | 5% is far above the healthy baseline (≈0%) yet tolerates rare errors. The traffic guard stops "1 of 2 requests failed" at 3 a.m. from paging. 5 minutes filters a single bad deploy blip that auto-rollback already handles |
| **AppHighLatencyP95** (warning) | p95 > 500ms, with traffic | 10m | The service normally answers in about 1ms, so 500ms means real degradation. Latency is noisier than errors, hence the longer window and warning severity |
| **HostDiskUsageHigh** (warning) | filesystem > **80%** | 10m | 80% leaves time to act before Docker, Prometheus or Loki fail at 100%. Disks fill slowly, so 10m ignores temporary spikes (image pulls, log rotation) |
| **HostDiskWillFillIn24h** (warning) | `predict_linear(6h)` < 0 within 24h and < 40% free | 30m | Catches fast growth before the 80% alert would, and gives a day of lead time |
| **HostHighCpu** (warning) | CPU > 90% | 15m | Short bursts are normal (builds, GC). Sustained saturation for 15m means capacity trouble |
| **HostMemoryHigh** (warning) | memory > 90% | 10m | Uses `MemAvailable` (counts reclaimable cache), so 90% is genuinely tight |
| **ContainerMemoryNearLimit** (warning) | working set > **90% of its limit** | 5m | At 100% the kernel OOM-kills the container. 90% for 5m means it is not a transient GC peak and there is still time to raise the limit or find a leak |

Alerts are visible in Grafana (**Alerting → Alert rules**, data-source managed) and in Prometheus. Routing them to Slack via Alertmanager is listed in §13.

### Host access granted to Node Exporter and cAdvisor

| Component | Access | Why |
|---|---|---|
| node-exporter | `/:/host:ro` with `--path.rootfs/procfs/sysfs` | Reads host `/proc` (CPU, memory, load), `/sys` (disk, network) and filesystem sizes. **Read-only** |
| | `pid: host` | Sees host processes for process and load metrics |
| | runs as `65534` (nobody), `cap_drop: ALL`, read-only rootfs, internal network only | Least privilege. Needs nothing else |
| cAdvisor | `privileged: true` + `/dev/kmsg` | Needs to read every container's cgroup stats and kernel OOM events. Upstream documents privileged mode as required. Tradeoff accepted for a local stack, mitigated by internal network, pinned digest and no published port |
| | `/:/rootfs:ro`, `/var/run/docker.sock:ro`, `/run/containerd/containerd.sock:ro`, `/sys:ro`, `/var/lib/docker:ro`, `/dev/disk:ro` | Container filesystem usage, Docker and containerd metadata (container names, labels, limits), cgroups, disk device stats. All **read-only**. The two sockets are mounted individually: with a plain `/var/run` directory mount, Docker Desktop does not expose `docker.sock`, and cAdvisor then reports only the root cgroup (found and fixed during testing) |
| Alloy | `/var/run/docker.sock:ro` | Container discovery and log tailing. **Note:** the Docker socket is root-equivalent, and `:ro` only protects the socket file, not the API. In production put a socket proxy in front (GET `/containers` only) or read `/var/lib/docker/containers/*/*.log` files instead |

> On Docker Desktop (macOS/Windows), "host" means the Docker Desktop Linux VM, so host metrics describe that VM. Node Exporter also runs in its own network namespace, so the network panel shows that namespace's interfaces. On a real Linux host you would run node-exporter with `network_mode: host` behind a firewall to see physical NICs.

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Confirm and scope it** (Application dashboard, top row). Is the *Error rate* stat red? Did *Instances up* drop? Did the *Version* stat change (a fresh deploy is the most likely cause)? The *Error rate % by route* panel shows **which route** is failing, and *4xx / 5xx by route & status* shows **which status code**.
2. **Read the logs in the same view.** The logs panel next to it covers the same time range, already filtered to `level=~"ERROR|WARN"`. Drag-select the spike on the error graph to zoom both panels. Expand a log line to see `path`, `status`, `request_id`, `duration_ms` and the error message.
3. **Pivot in Explore (Loki)** for detail, for example:
   `{service="app", level="ERROR"} | status="500" | json | line_format "{{.path}} {{.msg}}"`
   and `sum by (route) (count_over_time({service="app"} | status=~"5.." [1m]))` to see when it started and which route dominates. Follow one `request_id` end to end: `{service="app"} | request_id="<id>"`.
4. **Check whether it is the platform, not the code.** Open the *Containers* dashboard: is the app near its **memory limit** (OOM kills give 502s and restarts) or throttled at its CPU limit? Open the *Host* dashboard: disk full, CPU saturated, network errors? Check the logs of the dependencies (`{service=~".+", level="ERROR"}`).
5. **Correlate with change.** Compare the spike's start time with deploys (CI run times, `app_build_info` version change, `kubectl rollout history`). If it started with a release, **roll back first** (re-run the deploy workflow with the previous tag, or `kubectl rollout undo`) and investigate afterwards.
6. **Close the loop.** The `AppHighErrorRate` alert should have fired after 5 minutes. If it didn't, tune it. Write a short post-incident note and add a test or alert for the root cause.

Try it locally: run the error loop from §1 and watch the error panel and the logs panel next to each other.

---

## 8. Linux automation script

[`scripts/system_health.sh`](scripts/system_health.sh) collects CPU (from two `/proc/stat` samples), memory (`MemAvailable`), disk usage of **every real mounted filesystem** (pseudo filesystems like tmpfs, overlay and squashfs are excluded), load average (absolute and per core), and the top 5 processes by memory.

* Appends a timestamped entry to `health_log.txt` (`--log-file` / `HEALTH_LOG_FILE`). `--json` prints a JSON document and logs it as one JSON line.
* Thresholds: `--cpu 90 --mem 85 --disk 80 --load 2.0 --crit 95` (these are the defaults). Breaches print `[WARNING] …` or `[CRITICAL] …` (to stderr in JSON mode so stdout stays valid JSON).
* **Exit codes:** `0` OK, `1` WARNING, `2` CRITICAL, `3` UNKNOWN (bad flags, missing `/proc`, unexpected failure via an `ERR` trap). These are Nagios/Icinga compatible.
* **Log rotation:** rotates at `--max-size` (1 MiB default) and keeps `--keep` files (5), as `health_log.txt.1` … `.5`.
* `set -euo pipefail`, input validation, `flock` against overlapping runs, `--help`, `--version`, `--quiet`. **shellcheck clean** (enforced in CI).
* Bonus: if `HEALTH_WEBHOOK_URL` is set, it posts to a Slack or Discord webhook on WARNING/CRITICAL.

Install (systemd timer, preferred: journald logs, `Persistent=true` catch-up, sandboxing):

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin healthcheck
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -m 0644 scripts/systemd/system-health.{service,timer} /etc/systemd/system/
# optional webhook: echo 'HEALTH_WEBHOOK_URL=https://hooks.slack.com/...' | sudo tee /etc/default/system-health && sudo chmod 600 /etc/default/system-health
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

Or cron: `sudo install -m 0644 scripts/system_health.cron /etc/cron.d/system-health` (runs `*/5 * * * *`).

Example output (from a test run in a Debian container on the development machine; the bind-mounted Mac disk really was full):

```text
===== 2026-12-07T18:23:24Z  0b926a0c2cc5  status=CRITICAL =====
CPU:     2.5% (8 cores)
Memory:  64.2% (2517 / 3920 MiB)
Load:    5.25 5.35 4.07 (0.66 per core)
Disks:
  /s                             100%
  /etc/hosts                      12%
Top 5 processes by memory:
  PID      USER           %MEM     RSS_KB  COMMAND
  129      root            0.0       3748  bash
  ...
[CRITICAL] Disk /s usage 100% >= critical 95%
exit=2
```

---

## 9. Design decisions

| Decision | Choice | Tradeoffs |
|---|---|---|
| **Language** | Go + `log/slog` + `prometheus/client_golang` | A static binary means a tiny distroless image, fast startup, low memory. Graceful shutdown is in the standard library. No runtime to patch |
| **Base image** | `distroless/static-debian12:nonroot`, pinned by digest | No shell or package manager, so a much smaller attack surface, and Trivy usually reports 0 CVEs. The cost is that debugging needs `kubectl debug` / ephemeral containers, and the healthcheck is built into the binary (`/app healthcheck`). Alpine would add a shell and musl for convenience I don't need |
| **Image size** | **18.4 MB** on disk (`docker images`), about 4 MB compressed | BuildKit cache mounts plus a separate `go mod download` layer keep rebuilds fast. `-trimpath -s -w` strips the binary. Cross-compiling on `$BUILDPLATFORM` avoids slow QEMU builds for arm64 |
| **Compute: EC2 vs ECS vs EKS** | **EC2 + Docker + SSM** for this task | Cheapest (Free Tier), and the assignment asks for EC2. SSM removes SSH keys and inbound ports. **ECS Fargate** is what I'd pick for a real single service (rolling deploys, ALB health checks, no hosts to patch). **EKS** pays off with many services and a platform team, but costs about $73/month for the control plane alone |
| **Registry** | GHCR (public) | No extra AWS resources, `GITHUB_TOKEN` auth, reviewers can pull it. With a private image I'd use **ECR** via OIDC push and add `ecr:GetAuthorizationToken` / `BatchGetImage` scoped to the repo in the instance role |
| **Tagging** | `MAJOR.MINOR.<run_number>` + `sha-<short>` (+ `latest` pointer) | Every image is traceable to a commit and orders correctly. Deploys always use the **immutable semver tag**, never `latest`, so a rollback is "deploy the previous tag". MAJOR.MINOR is bumped by a PR changing `VERSION` |
| **Secrets** | GitHub OIDC (no AWS keys), SSM Parameter Store SecureString on EC2, K8s Secret created out-of-band, Grafana password from `.env` (gitignored) | Nothing secret in git or Terraform variables. Terraform creates the parameter with a placeholder and ignores value changes, so the real value never enters tfvars |
| **Deploy mechanism** | SSM Run Command → `deploy.sh` on the host | No SSH and no inbound port. Every command is audited in CloudTrail and SSM history. The host checks itself locally (catches a crash-looping container) and CI checks externally (catches network or SG issues) |
| **State locking** | S3 `use_lockfile` | Native in Terraform ≥ 1.10. One less resource than the deprecated DynamoDB table |
| **Environments** | One root module + per-env tfvars/backend files | Same code for both, separate state, so a staging apply can never touch production. Workspaces were avoided because they make it too easy to apply in the wrong one |
| **Log labels** | `service`, `container`, `compose_project`, `level`; everything else is structured metadata | See §7. Loki performance depends on a low stream count |
| **Compose layout** | Separate `docker-compose.monitoring.yml` overlay | `docker compose up` stays light for app development. The overlay adds the 6 components and connects the app to the internal network |

---

## 10. Deployment & rollback strategy

**How a release reaches production**

1. A feature branch opens a PR. `pr.yml` must pass (lint, tests, coverage floor, Dockerfile/shell/Terraform/K8s/monitoring validation, Trivy CRITICAL gate). Branch protection on `main` requires these checks plus one review.
2. Merge to `main`. `main.yml` builds **one** multi-arch image, scans it again, signs it, and pushes it with immutable tags. The same digest is promoted through every environment. Nothing is rebuilt per environment.
3. **Staging** deploys automatically: SSM runs `deploy.sh deploy <image:0.1.N>`, which pulls the new image, replaces the container, and checks `/health` locally for up to 60s.
4. An external **smoke test** from the runner hits `APP_URL/health` and checks that `/` reports the expected version.
5. **Production** uses the same reusable workflow, gated by the GitHub `production` Environment (**required reviewers**, `main` only). A human approves after looking at staging dashboards.
6. Releases are serialized (`concurrency`) and never cancelled mid-deploy.

**Rollback**

| Situation | Mechanism | Time |
|---|---|---|
| New container never becomes healthy on the host | `deploy.sh` restarts the **last known good** image automatically. The workflow fails | ~60s, automatic |
| Container healthy locally but external smoke test fails | Workflow runs `deploy.sh rollback` via SSM (swaps `current` ↔ `previous`) | ~30s, automatic |
| Problem found later (error rate alert, bug report) | Re-run **Deploy** workflow (`workflow_dispatch`) with the previous tag, e.g. `ghcr.io/owner/repo:0.1.41`, or `deploy.sh rollback` via SSM | minutes, one click |
| Kubernetes | `kubectl rollout undo deploy/devops-task` (kept: `revisionHistoryLimit: 5`). In GitOps: revert the tag commit | seconds |
| Bad infrastructure change | `terraform plan` is reviewed in the PR. Revert the commit and apply. State is versioned in S3 if it was corrupted | minutes |

The deploy keeps the old image on the host (prune only removes images older than 7 days), so a rollback doesn't depend on the registry being reachable. Schema or data migrations, if any were added, would have to be backward-compatible (expand/contract) so that rolling back the code stays safe.

---

## 11. Security considerations

* **Secrets:** none in git, images or Terraform variables. CI uses short-lived **OIDC** credentials. The deploy role trusts only `repo:<owner>/<repo>:environment:<env>`, so another repo, a fork, or a feature branch cannot assume it. App secrets come from **SSM SecureString** (KMS-encrypted) and are fetched at deploy time with the instance role. They're passed through a 0600 env file, not on the command line. K8s Secrets are created out-of-band (production: External Secrets + KMS). The Grafana password comes from `.env` and compose refuses to start without it. `.gitignore` and `.dockerignore` (allow-list) keep `.env` and state files out.
* **Image scanning and supply chain:** Trivy on every PR (fail on CRITICAL, HIGH/CRITICAL SARIF in the Security tab) and again on the pushed digest before deploy. Accepted risks must be listed in `.trivyignore` with a justification and expiry. **SBOM + SLSA provenance** attestations, **cosign keyless signatures**. Base images and all compose images are pinned by digest. GitHub Actions are pinned by commit SHA. Workflows default to `permissions: contents: read` and elevate per job.
* **Container runtime:** distroless, non-root UID 65532, read-only root filesystem, all capabilities dropped, `no-new-privileges`, memory/CPU/PID limits, seccomp `RuntimeDefault` in K8s, Pod Security **restricted** enforced on the namespace, service account token not mounted.
* **IAM (least privilege):** the instance role can write only to its own log group and read only its own parameter, plus SSM core for management. The deploy role can only `ssm:SendCommand` with `AWS-RunShellScript` on **its own** instance ARN. No static access keys exist anywhere.
* **Network exposure:** EC2 security group allows only HTTP 80. **No SSH / port 22** (Session Manager is audited in CloudTrail). Egress is limited to 80/443. IMDSv2 required with hop limit 1. The monitoring stack runs on an `internal: true` Docker network, and **only Grafana** is published, bound to `127.0.0.1`. K8s NetworkPolicy allows only 8080 to the pods. The admin endpoint is disabled unless a token is configured and compares tokens in constant time.
* **Known gaps:** HTTP without TLS on EC2 (production: ALB + ACM certificate, or CloudFront). The Docker socket in Alloy and privileged cAdvisor (documented above). `AmazonSSMManagedInstanceCore` is broader than strictly needed. Single instance, no WAF.

---

## 12. Rough monthly AWS cost estimate

Approximate **on-demand prices in ap-south-1 (Mumbai)**, ≈730 h/month, before Free Tier or Savings Plans. Verify with the [AWS Pricing Calculator](https://calculator.aws/).

**A. As built (single host per environment)**

| Item | Staging | Production |
|---|---|---|
| EC2 (t3.micro ≈ $0.011/h · t3.small ≈ $0.022/h) | ~$8 | ~$16 |
| EBS gp3 (8 GB · 16 GB @ ≈ $0.09/GB) | ~$0.7 | ~$1.5 |
| Public IPv4 / Elastic IP ($0.005/h) | ~$3.7 | ~$3.7 |
| CloudWatch Logs (≈ 2 GB · 10 GB ingested @ ≈ $0.6/GB, plus storage) | ~$1.5 | ~$6 |
| Data transfer out (first 100 GB/month free) | ~$0 | ~$0 to 2 |
| SSM, IAM, S3 state | ~$0 | ~$0.1 |
| **Total** | **≈ $14/month** (≈ $0 on Free Tier) | **≈ $28/month** |

**B. Recommended production (highly available)**

2 × t3.small across two AZs behind an **ALB** (~$20 + LCUs ~$6) with an ACM certificate (free), CloudWatch (~$10), Route 53 (~$1), small observability host or Amazon Managed Grafana/Prometheus (~$20 to 40): **≈ $90 to 110/month**. Private subnets with a NAT gateway add about $35 to 45 per AZ, which is why VPC endpoints or IPv6 egress are worth considering. A 1-year Compute Savings Plan cuts the EC2 portion by about 30%. **ECS Fargate** at 2 × 0.25 vCPU / 0.5 GB is about $18 for compute. **EKS** adds about $73 for the control plane.

---

## 13. What I would improve with more time

* **Alertmanager** with routing (critical → PagerDuty/Slack, warning → Slack), inhibition (no ErrorRate alert while InstanceDown fires), and runbook links. SLO-based burn-rate alerts instead of fixed thresholds.
* **TLS and HA on AWS:** ALB + ACM + 2 instances in an Auto Scaling group (or ECS Fargate), private subnets with VPC endpoints, WAF. Blue/green or canary instead of in-place swap.
* **ECR** with OIDC push, immutable tags and pull-through cache. **Verify cosign signatures** before deploy (on the host and with Kyverno in K8s).
* **Helm chart** with `values-staging.yaml` / `values-production.yaml`, and Argo CD for GitOps. Run the monitoring stack in-cluster with kube-prometheus-stack.
* **OpenTelemetry tracing** → Tempo, with trace IDs in logs (Loki ↔ Tempo links in Grafana).
* Replace Alloy's Docker socket access with a **socket proxy**, and try running cAdvisor with specific capabilities instead of `privileged`.
* Terraform: `tflint`, `checkov`/`trivy config` in CI, `terraform plan` posted as a PR comment, Infracost, CloudWatch alarms on instance status checks, and splitting the instance role from `AmazonSSMManagedInstanceCore` into a custom minimal policy.
* Integration tests: `docker compose up` in CI and assert that Prometheus targets are `up` and Loki receives app logs. A k6 load test in the pipeline.
* Ansible playbook for host hardening (CIS basics, auditd, unattended upgrades) and installing the health script.
* Renovate/Dependabot to keep digests, Go modules and Action SHAs current.

---

## 14. Use of AI tools

Yes, heavily. I used an AI coding agent (Claude Code) for most of the implementation, and I want to be precise about the split.

**What the AI did:** proposed the stack and structure (Go + distroless, GHCR, EC2 + SSM + GitHub OIDC, S3-native state locking, the Loki label strategy, the alert thresholds). I accepted that plan. The AI then wrote the code, configuration, dashboards (generated from a small script) and this README. It also ran the verification on my machine: unit tests with the race detector, building and running the image, graceful-shutdown checks, shellcheck, hadolint, running the monitoring stack and capturing the dashboard screenshots, and the kind rolling-update/rollback demo. It looked up current tool versions and pinned images and Actions to digests and SHAs.

**Problems found by testing, not by writing:** the "Notes from testing" in §6 and the fixes in the git history came from running things. Examples: cAdvisor seeing no containers on Docker Desktop, Alloy replaying logs older than Loki's retention, cAdvisor near its memory limit, an invalid-YAML `pr.yml` caught only when GitHub ran it, and an overloaded first Kubernetes run with 10 failed requests.

**What I did:** chose to proceed with the proposed design, set up the GitHub repository and account access, reviewed and merged the pull requests, and decided to report the AWS part as "not applied" rather than simulate it.

I have read through the repository and am responsible for its contents. Every claim in this README is backed by a test, a CI run, a log in `docs/evidence/`, or is explicitly marked as not demonstrated.
