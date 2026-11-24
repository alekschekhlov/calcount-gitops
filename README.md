# calcount-gitops

Everything that runs the Calorie Bot outside the service code: the shared CI workflow, Kubernetes manifests
(Kustomize), operator and Argo CD settings, and a docker compose stack for local development.

New to Kubernetes? Start with `docs/kubernetes-walkthrough.md` (every tool and file explained from zero).
The CI pipelines are described in `docs/ci-pipelines.md`.

## Layout

| Path | What it is |
| --- | --- |
| `.github/workflows/service-ci.yml` | The shared GitHub Actions workflow the three service repositories call (test; on main also image build, Trivy scan, push to GHCR) |
| `kind/cluster.yaml` | Config of the local Kubernetes cluster `calcount` (kind) |
| `operators/` | Helm values for the Strimzi (Kafka), CloudNativePG (Postgres) and Sealed Secrets controllers |
| `argocd/values.yaml` | Helm values for Argo CD |
| `argocd/applications/` | The two Argo CD Applications: `calcount-infra-local`, `calcount-apps-local` |
| `base/infra/` | Postgres `Cluster`, `Kafka` and its topics |
| `base/apps/` | food-service (with the Flyway migration Job), nutrition-worker, bot-gateway |
| `overlays/local/infra`, `overlays/local/apps` | What differs on the local cluster: namespace, local images, replicas, gateway long polling; `apps` also holds the sealed API keys |
| `scripts/` | `bump-image.sh` (writes a new image tag into the overlay; used by the CI `bump` job) and `test-bump-image.sh` |
| `docker-compose.yml` | The local stack without Kubernetes |
| `docs/` | `kubernetes-walkthrough.md`, `ci-pipelines.md` |

## Option 1: docker compose (no Kubernetes)

Needs Docker. Secrets go into `.env`, which git ignores:

```
cp .env.example .env     # then fill in ANTHROPIC_API_KEY and TELEGRAM_BOT_TOKEN
docker compose --profile apps up -d --build
docker compose --profile apps logs -f bot-gateway nutrition-worker food-service
```

Then write to your bot in Telegram. The gateway uses long polling (profile `local`), so no public URL or
webhook is needed.

| What | Where |
| --- | --- |
| food-service | http://localhost:8080 (`/actuator/health`, `/v3/api-docs.yaml`) |
| nutrition-worker | http://localhost:8081/actuator/health |
| bot-gateway | http://localhost:8082/actuator/health |
| Postgres | `localhost:5432`, database, user and password `calories` |
| Kafka | `localhost:9092` |

Without a key the parts that need it fail on their own: without `ANTHROPIC_API_KEY` free-text and photo
meals answer with an error, but `/today`, `/undo` and barcode messages still work.

Infrastructure only, services from the IDE:

```
docker compose up -d                       # Postgres, Kafka and the topics
cd ../calcount-food-service  && SPRING_PROFILES_ACTIVE=local ./gradlew bootRun
cd ../calcount-nutrition-worker && SERVER_PORT=8081 ANTHROPIC_API_KEY=... ./gradlew bootRun
cd ../calcount-bot-gateway   && SPRING_PROFILES_ACTIVE=local SERVER_PORT=8082 TELEGRAM_BOT_TOKEN=... ./gradlew bootRun
```

Use Java 25. The three services all default to port 8080, hence `SERVER_PORT`.

Reset: `docker compose --profile apps down` (keeps the data), `... down -v` (deletes the database).
The images are built from the sibling checkouts, so local changes need no publishing.

## Option 2: local Kubernetes (kind) with Argo CD

Needs Docker, `kind`, `kubectl`, `helm` and `gh`. Full commands with explanations: `docs/kubernetes-walkthrough.md`
(sections 3, 6, 7, 10 and 13). In short, on a new cluster:

```
kind create cluster --config kind/cluster.yaml
kubectl create namespace calcount
helm install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator --version 1.3.0 -n strimzi-system --create-namespace -f operators/strimzi-values.yaml
helm repo add cnpg https://cloudnative-pg.github.io/charts
helm install cnpg cnpg/cloudnative-pg --version 0.29.1 -n cnpg-system --create-namespace -f operators/cnpg-values.yaml
helm repo add argo https://argoproj.github.io/argo-helm
helm install argocd argo/argo-cd --version 10.18.0 -n argocd --create-namespace -f argocd/values.yaml

# images built from the sibling checkouts, loaded into the cluster (the GHCR images are private)
docker compose --profile apps build
for i in food-service nutrition-worker bot-gateway; do kind load docker-image calcount-$i:dev --name calcount; done

# secrets: install the Sealed Secrets controller; the keys are in git, encrypted, in overlays/local/apps/calcount-secrets.sealed.yaml
helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets
helm install sealed-secrets sealed-secrets/sealed-secrets --version 2.22.0 -n kube-system -f operators/sealed-secrets-values.yaml
# a NEW cluster has a new sealing key and cannot decrypt the old sealed file: restore the key you backed up first
# (docs/kubernetes-walkthrough.md, section 11), or seal the keys again with kubeseal.
# a read-only deploy key so Argo CD can read this private repo: see docs/kubernetes-walkthrough.md, section 13

kubectl apply -f argocd/applications/infra-local.yaml     # Postgres, Kafka; wait until Healthy
kubectl apply -f argocd/applications/apps-local.yaml      # the three services; runs the migration first
```

From then on a `git push` is the deployment. The local gateway polls Telegram (one replica): do not run it
together with the docker compose gateway, because a bot token allows one poller.

Stop and start the cluster without losing data: `docker stop calcount-control-plane` / `docker start calcount-control-plane`.
`kind delete cluster --name calcount` deletes everything, including the database.

## Not built yet

A backup routine for the sealing key, enabling the CI `bump` job (the job and `scripts/bump-image.sh` exist; it needs a GitHub App and an image pull secret first, see `docs/ci-pipelines.md`), a `prod` overlay (ingress, cert-manager, image pull
secret), NetworkPolicies, PodDisruptionBudgets, HPA/KEDA, observability. See `PLAN.md` in the workspace.
