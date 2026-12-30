# Kubernetes walkthrough: what we built and why

For someone new to Kubernetes. It follows the order in which the local cluster was built, explains each tool and
file in plain words, and gives the exact commands so you can repeat or undo every step.

Contents: 1 Big picture · 2 Tools · 3 The cluster (kind) · 4 Talking to it (kubectl) · 5 Namespaces ·
6 Operators and Helm · 7 Postgres and Kafka · 8 Where names come from · 9 Kustomize and Helm ·
10 The three services · 11 How the apps find Postgres and Kafka, and where secrets come from ·
12 Who reads the files · 13 Argo CD · 14 Where the data lives on your laptop ·
15 Repeat, inspect, stop, undo · 16 Glossary · 17 What is not built yet

## 1. Big picture

Our application is three Java programs (bot-gateway, nutrition-worker, food-service), a message queue (Kafka) and
a database (PostgreSQL). Kubernetes (k8s) is software that runs such programs on one or more computers. You do
not start programs yourself. You describe what you want in YAML files ("run this image, keep 2 copies, give it
this config"), and Kubernetes makes it true and keeps it true: a crashed program is restarted, a copy is moved
if its machine dies.

```
Your Mac
├── terminal: kubectl, helm, git        (programs you run; they only send requests)
└── Docker
    └── container "calcount-control-plane"      = the Kubernetes NODE (one "computer" of the cluster)
        └── containerd (a container engine inside it)
            ├── Kubernetes' own pods (api server, etcd, DNS, ...)
            ├── operator pods (Strimzi, CloudNativePG)
            └── our pods (Postgres, Kafka, and later the three services)
```

## 2. The tools

| Tool | What it is | Where it runs |
| --- | --- | --- |
| Docker | Runs containers on your Mac. Here it also hosts the whole cluster. | Mac |
| `kind` | "Kubernetes IN Docker": starts a real, small Kubernetes cluster inside Docker containers. Free, disposable, ideal for learning. | Mac (only to create or delete the cluster) |
| `kubectl` | The command-line client for any Kubernetes cluster. Turns a command into an HTTPS request to the cluster's API. | Mac |
| `helm` | A package manager for Kubernetes, like `brew`. A package is a *chart*; installing one creates many resources. | Mac |
| Kustomize | Builds one stream of YAML from several files and small patches. Built into `kubectl` (`kubectl apply -k`). | Mac |

## 3. The cluster (kind)

File: `kind/cluster.yaml`. Command:

```
kind create cluster --config kind/cluster.yaml
```

| Part of the file | Meaning |
| --- | --- |
| `kind: Cluster`, `name: calcount` | This describes a kind cluster called `calcount` |
| `nodes: - role: control-plane` | One node. *Control plane* is the role that runs Kubernetes' brain (API, scheduler, database). In a one-node cluster the same node also runs our programs. |
| `node-labels: "ingress-ready=true"` | A label on the node. A web-traffic entry point (ingress controller) will look for it later. No effect yet. |
| `extraPortMappings` 80 and 443 | Forward ports 80/443 of your Mac into the node container, so a browser or Telegram can reach the cluster later. |

What the command did: pulled a node image, started it as one Docker container, started the Kubernetes parts in it,
installed pod networking and a storage class, and wrote an entry `kind-calcount` into `~/.kube/config`.

Inspect: `kubectl get nodes` (one node, `Ready`), `docker ps` (the node as an ordinary container),
`docker exec calcount-control-plane crictl ps` (the containers *inside* the node, invisible to `docker ps`).

Pods are containers inside the node container, run by the node's own engine. A real cluster has the same layout
with real machines; with one node you cannot test what happens when a whole machine dies.

## 4. Talking to the cluster (kubectl)

`kubectl` runs on your Mac. It reads `~/.kube/config`, which lists clusters (address and certificate), users
(credentials) and *contexts* (a cluster plus a user, with a name). Ours: `kind-calcount`, address
`https://127.0.0.1:<random port>`, which Docker forwards to port 6443 inside the node, where the API server
listens. Every command (`kubectl`, `helm`) is an HTTPS request to that API; the API server stores the wanted state
in etcd, and controllers work to make reality match.

Always check the active context before changing things: `kubectl config current-context`
(other contexts: `kubectl config get-contexts`; switch: `kubectl config use-context <name>`).

## 5. Namespaces

A namespace is a named folder inside the cluster. If a command does not say which one, kubectl uses `default`
(which is empty for us). Ours:

| Namespace | Contents |
| --- | --- |
| `kube-system` | Kubernetes' own parts |
| `strimzi-system` | The Kafka operator |
| `cnpg-system` | The Postgres operator |
| `calcount` | Our application: Postgres, Kafka, and later the services |

`kubectl get pods -n calcount` (one namespace) · `kubectl get pods -A` (all) ·
`kubectl config set-context --current --namespace=calcount` (make it the default for your context).

## 6. Operators and Helm

Kubernetes can run pods, but does not know how to run a *Kafka cluster* or a *PostgreSQL database* properly
(brokers, disks, passwords, upgrades, failover). An **operator** is a program inside the cluster that has that
knowledge. You declare what you want in a few lines, and the operator creates and maintains everything needed.

| Operator | For | Chart version installed |
| --- | --- | --- |
| Strimzi | Kafka | 1.3.0 (supports Kafka 4.2.x and 4.3.x) |
| CloudNativePG (CNPG) | PostgreSQL | chart 0.29.1 (operator 1.30.1) |

Install commands (values files in `operators/`):

```
kubectl create namespace calcount
helm install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator --version 1.3.0 \
  --namespace strimzi-system --create-namespace -f operators/strimzi-values.yaml
helm repo add cnpg https://cloudnative-pg.github.io/charts
helm install cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --create-namespace -f operators/cnpg-values.yaml
```

- `helm install <release-name> <chart>`: a *release* is one installation of a chart. `--version` pins it.
- A *values file* overrides the chart's defaults. `watchNamespaces: [calcount]` makes Strimzi look for Kafka
  requests in `calcount` (by default only its own namespace). `resources` caps memory because Docker has about 8 GB.
  `requests` is what Kubernetes reserves for the pod; `limits.memory` is a ceiling above which the container is killed.
- A chart installs a pod for the operator and **CRDs** (Custom Resource Definitions): new words for the API.
  After the install Kubernetes understands `Kafka`, `KafkaTopic`, `KafkaNodePool` and `Cluster` (group
  `postgresql.cnpg.io`). Check: `kubectl get crd | grep -E "strimzi|cnpg"`.

## 7. Postgres and Kafka (base/infra/)

You write a resource; the operator builds the pods, disks, Services and Secrets, and keeps watching them.

**`postgres.yaml`**, a `Cluster` named `calories-db`:

| Field | Meaning |
| --- | --- |
| `instances: 1` | One Postgres pod. Production: 3 (a primary and two copies that take over). |
| `imageName: ghcr.io/cloudnative-pg/postgresql:17` | The Postgres image, major version 17 (as in docker compose). |
| `bootstrap.initdb.database / owner` | Create database `calories` owned by user `calories` on first start. The password is generated into a Secret. |
| `storage.size: 1Gi` | A 1 GB disk. A *PersistentVolumeClaim (PVC)* is a request for storage; kind's storage class supplies a folder on the node. The data outlives pod restarts. |
| `resources` | Reserved and maximum memory and CPU. |

The migrations need the extensions `pg_trgm` and `unaccent`; both are "trusted" in Postgres 13+, so the database
owner may create them without a superuser.

**`kafka.yaml`**, two resources:

| Resource and field | Meaning |
| --- | --- |
| `KafkaNodePool main`: `replicas: 1`, `roles: [controller, broker]` | One Kafka node that both manages the cluster (controller) and stores messages (broker): KRaft mode, no ZooKeeper. |
| label `strimzi.io/cluster: calcount-kafka` | Ties the pool to the Kafka resource below. |
| `storage` (jbod, one persistent-claim 2Gi, `deleteClaim: false`) | A 2 GB disk, kept if the resource is deleted. |
| `jvmOptions -Xms/-Xmx 384m` | Fixes the Java heap. Without it the JVM could use more memory than the container limit and be killed. |
| `Kafka calcount-kafka`, `version: 4.2.2` | The Kafka version (must be one Strimzi 1.3.0 supports). |
| `listeners: plain, port 9092, internal, tls: false` | Reachable only from inside the cluster, no TLS. |
| `config` replication settings = 1 | Kafka's defaults want 3 copies; with one broker everything must be 1 or it will not start. |
| `entityOperator.topicOperator` | A helper pod that turns `KafkaTopic` resources into real topics. |

**`topics.yaml`**, three `KafkaTopic` resources (they replace the `kafka-topics` job in docker compose):

| Topic | Partitions | Retention |
| --- | --- | --- |
| `meals.requests.v1` | 3 | 7 days |
| `meals.results.v1` | 3 | 7 days |
| `meals.requests.dlq.v1` | 1 (the dead-letter publisher always writes to partition 0) | 30 days |

Three partitions because the worker may scale to 3 pods and a topic cannot be consumed by more pods than it has
partitions. The spec does not state the partition count; this choice follows from the worker scaling range.

## 8. Where the names come from

Nothing is typed twice: operators build names from the `name` we chose plus a fixed suffix. Each created object
records its creator (`metadata.ownerReferences`), so deleting the `Cluster` also deletes its Services and Secret.

| Created | Rule | Used for |
| --- | --- | --- |
| Service `calories-db-rw` | `<cluster name>-rw`: read-write, always the primary | food-service: `jdbc:postgresql://calories-db-rw:5432/calories` |
| Services `calories-db-ro`, `calories-db-r` | read-only replicas; any instance | not used yet |
| Secret `calories-db-app` | `<cluster name>-app`: login of the app user (keys `username`, `password`, `jdbc-uri`, ...) | read by food-service's Deployment |
| Pod `calories-db-1` | `<cluster name>-<instance number>` | |
| Service `calcount-kafka-kafka-bootstrap` | `<Kafka name>-kafka-bootstrap`: the address to start with, port 9092 | worker and gateway: `SPRING_KAFKA_BOOTSTRAP_SERVERS` |
| Service `calcount-kafka-kafka-brokers` | headless Service listing the brokers | Kafka clients, internally |
| Pod `calcount-kafka-main-0` | `<Kafka name>-<node pool>-<number>` | |

A **Service** is a stable internal name and address in front of pods, because pod addresses change when pods are
recreated. Inside the cluster its name is a hostname, resolved by CoreDNS. In the same namespace the short name is
enough; the full form is `<service>.<namespace>.svc.cluster.local`.

Never guess a name: `kubectl get svc,secret -n calcount`.

## 9. Kustomize and Helm

`base/infra/kustomization.yaml` lists the three files and sets `namespace: calcount`, so the files do not repeat it.
`kubectl apply -k base/infra` builds the combined YAML and sends it to the API; `--dry-run=server` asks the API to
validate without saving. Later, overlays (for example `overlays/local`) will reuse a base and change small
things, such as replica counts or image tags, without copying files. `kustomize edit set image` (used by CI) edits
the `images:` list of such a file.

**Base and overlay.** A *base* is the shared default; an *overlay* lists the base under `resources:` and changes what
differs (`namespace`, `images:`, `patches:`). Kustomize does the combining, not Argo CD or `kubectl apply`:
`kubectl kustomize <folder>` prints the final YAML, which is exactly what gets applied.

**Why Kustomize for our own files and Helm for the operators.** The spec chose Kustomize for this repository. It suits
us because little varies between environments (replicas, image names, a profile, the namespace) and the files stay
plain, readable Kubernetes YAML; it is built into `kubectl`; and it fits the CI step `kustomize edit set image`.
Helm is better for software we install from others (Strimzi, CloudNativePG, Argo CD): the authors maintain complex
manifests, and we only write values and pin a version. Helm templates (`{{ .Values.x }}`) give logic and
packaging, at the price of files that are not valid YAML until rendered. If we ever ship the app to other people
or run many different environments, a Helm chart for our services becomes worth it; Argo CD runs either without changes.

## 10. The three services (base/apps/ and overlays/local/apps/)

Our own programs. Each has a folder in `base/apps/`; one overlay adapts them to the local cluster.
food-service comes first because the others call it.

**`configmap.yaml`: a ConfigMap** is a named bag of plain key/value settings. Ours holds the database address
`jdbc:postgresql://calories-db-rw:5432/calories` (the Service from section 8) and the User-Agent that Open Food Facts
asks for. It does nothing by itself.

**`deployment.yaml`: a Deployment** says "keep N copies of this pod running; replace them one by one when the
template changes".

| Part | Meaning |
| --- | --- |
| `replicas: 2` | Two copies (the spec's production value; the local overlay lowers it to 1) |
| `selector.matchLabels` and the pod `labels` | A *label* is a tag. The Deployment finds its pods by the label `app.kubernetes.io/name: food-service` |
| `image: ...:latest-placeholder` | Deliberately not a real image. An overlay must replace it, so a missing overlay fails loudly |
| `envFrom: configMapRef` | Every key of the ConfigMap becomes an environment variable of the container |
| `env: valueFrom: secretKeyRef` | One value taken from a Secret: the database user and password come from `calories-db-app`, created by CloudNativePG. No password is written in our files. `USDA_API_KEY` is `optional`: the pod starts without it |
| `JAVA_TOOL_OPTIONS=-XX:MaxRAMPercentage=60` | Java may use 60% of the container's memory limit for its heap |
| `resources` | `requests` are reserved (the scheduler uses them to place the pod); `limits.memory` is a ceiling above which the container is killed |
| `startupProbe` | Gives a slow JVM start up to 150 s before the other probes begin |
| `livenessProbe` | "Is it alive?" Failing restarts the container. Never checks the database: a database outage must not restart every pod |
| `readinessProbe` | "Can it take traffic?" Failing removes the pod from the Service. Includes the database |
| `securityContext` | Non-root user 10001, no privilege escalation, all Linux capabilities dropped, read-only filesystem |
| `volumes: tmp (emptyDir)` | An empty folder that lives as long as the pod, mounted at `/tmp`, the one place the app may write |
| `terminationGracePeriodSeconds: 40` | Time to finish requests after the "please stop" signal before the container is killed |

**`service.yaml`: a Service** is a stable name and address in front of pods. `food-service:8080` goes to the *ready*
pods that carry the label. Other pods will call `http://food-service:8080`, as they did in docker compose.

**`migrate-job.yaml`: a Job** is a pod that runs until it finishes successfully, then stops. Ours runs the same image
with `SPRING_PROFILES_ACTIVE=migrate`, which applies the Flyway migrations and exits. `backoffLimit: 4` retries a
failed pod (for example while the database is still starting); `restartPolicy: Never` replaces a failed pod instead
of restarting it. A finished Job cannot be changed or re-applied, so Argo CD runs it as a hook that is deleted
and created afresh on every sync (section 13).

**`overlays/local/apps/kustomization.yaml`** takes the base and changes only what differs on this machine:
`namespace: calcount`, `images:` (the tag of each GHCR image; the images are private, so the pods carry `imagePullSecrets: ghcr-pull`,
a sealed `read:packages` token, and the images are built for both amd64 and arm64 because the kind node on an Apple-silicon
Mac is arm64), a patch that sets food-service `replicas` to 1 (the base says 2, the spec's production value; the
Argo CD UI shows 1 because Argo CD builds from the overlay folder), and the gateway patches described below.
The infrastructure has its own part, `overlays/local/infra/`. `overlays/local/kustomization.yaml` lists both, for
`kubectl apply -k overlays/local` without Argo CD.

**The Secret `calcount-secrets`** (key `usda-api-key`) was created by hand from `.env`:
`kubectl create secret generic ... --dry-run=client -o yaml | kubectl apply -f -`. A Secret is a ConfigMap for sensitive
values, but only base64-encoded, not encrypted: anyone who may read Secrets in the namespace can read it. That is why
Sealed Secrets come later. Our `.env` has no USDA key yet, so the value is empty and USDA lookups will not work.

Result: the migration Job completed in 9 s (13 tables, Flyway version 1), the pod is `1/1` ready, `/actuator/health/readiness`
answers `UP`, and the API lists its paths. Command to try it yourself:

```
kubectl port-forward -n calcount svc/food-service 18080:8080     # a temporary tunnel from your Mac into the Service
curl localhost:18080/actuator/health/readiness                   # in a second terminal
```

### nutrition-worker (`base/apps/nutrition-worker/`)

Reads `meals.requests.v1`, asks Claude, calls food-service, writes `meals.results.v1`. Nothing calls it, so it has a
ConfigMap and a Deployment but **no Service**. The ConfigMap holds `SPRING_KAFKA_BOOTSTRAP_SERVERS` and `FOOD_SERVICE_URL`;
the Anthropic key and the Telegram token (it downloads photos) come from the Secret `calcount-secrets`.
`terminationGracePeriodSeconds: 60` follows the spec: it must exceed the 30 s Claude timeout, so a message in progress can
finish. One replica for now; KEDA will scale it to at most 3 (one per partition).

### bot-gateway (`base/apps/bot-gateway/`)

Receives Telegram updates, publishes `meals.requests.v1`, sends the replies from `meals.results.v1`. ConfigMap,
Deployment (2 replicas in the base) and a Service (the ingress will send the webhook there later). Two patches in the local
overlay: `SPRING_PROFILES_ACTIVE=local` (long polling, because the cluster has no public address) and, since a bot token
allows only **one** poller, `replicas: 1` with `strategy: Recreate`. A normal rolling update starts the new pod before
stopping the old one, and for a moment two pollers would fight (Telegram answers 409). `Recreate` stops the old pod first.
This is a good example of a difference that belongs to the overlay, not the base.

Verified: sending `banana 200g` to the real bot saved the meal through the whole chain (gateway, Kafka, worker, Claude,
food-service, Postgres).

## 11. How the apps find Postgres and Kafka, and where secrets come from

The operators tell the apps nothing. We wrote the addresses into the ConfigMaps ourselves, which works because the
operators build names by fixed rules from the `name` we chose (section 8):

| Need | Where it is written | How the app gets it |
| --- | --- | --- |
| Postgres address | `food-service/configmap.yaml`: `SPRING_DATASOURCE_URL: jdbc:postgresql://calories-db-rw:5432/calories` | Environment variable, copied from the ConfigMap by the kubelet; CoreDNS resolves `calories-db-rw` to the Service, which forwards to the primary pod |
| Database login | `food-service/deployment.yaml`: `secretKeyRef` to Secret `calories-db-app`, keys `username` and `password` | CloudNativePG generated the password and stored it in that Secret; the kubelet puts it into the container's environment. No password in our files |
| Kafka address | worker and gateway ConfigMaps: `SPRING_KAFKA_BOOTSTRAP_SERVERS: calcount-kafka-kafka-bootstrap:9092` | Same way. "Bootstrap" is the address to start with: the client asks which brokers exist and then talks to them directly. The listener is internal and has no TLS or login |

Catch: if you rename `calories-db` or `calcount-kafka` in `base/infra/`, the ConfigMaps must change too; nothing checks it.

**The three Secrets of this cluster**

| Secret | Created by | Holds |
| --- | --- | --- |
| `calories-db-app` (namespace `calcount`) | CloudNativePG | The generated database user and password (and URIs) |
| `calcount-secrets` (`calcount`) | The Sealed Secrets controller, from the encrypted file `overlays/local/apps/calcount-secrets.sealed.yaml` in git | `anthropic-api-key`, `telegram-bot-token` (the empty `usda-api-key` was dropped: the Deployment marks it optional and the app default is empty) |
| `repo-calcount-gitops` (`argocd`) | Us, by hand | The private half of the read-only deploy key (section 13) |

A Secret is stored base64-encoded, not encrypted. Read one with
`kubectl get secret calories-db-app -n calcount -o jsonpath='{.data.password}' | base64 -d`. Anyone who may read Secrets in
the namespace can do the same. `repo-calcount-gitops` is the one Secret that stays by hand: Argo CD needs it to read the repository that would contain it.

**Keeping the password in an external secret manager** (Vault, AWS or Google Secret Manager, Azure Key Vault, 1Password):
- *The manager owns it* (the usual way): the External Secrets Operator (ESO) copies the value into a Kubernetes Secret
  named `calories-db-app`; in `postgres.yaml` set `bootstrap.initdb.secret.name` so CloudNativePG uses that Secret instead of
  generating one. Our Deployment needs no change. After a rotation the app pods must restart (environment variables are
  read at start).
- *Kubernetes owns it, a copy is pushed out* (ESO `PushSecret`): visibility only, weaker.
- *The pod reads the manager directly* (Secrets Store CSI driver, Vault Agent): fewer copies, more moving parts.
- We use Sealed Secrets for the keys we type in (next subsection); ESO later if we want the manager pattern.

**Sealed Secrets** (the controller from the `bitnami/sealed-secrets` project; the chart repository is `https://bitnami.github.io/sealed-secrets`).
A normal Secret cannot go into git (base64 is not encryption). The controller creates a key pair inside the cluster. The `kubeseal`
tool encrypts a Secret with the public half; the result, a `SealedSecret`, is safe to commit; only the controller holds the
private half and turns it back into a normal Secret in the cluster.

```
plain Secret --kubeseal (public certificate from the cluster)--> SealedSecret (ciphertext) --git--> Argo CD applies it
                                                                       |
                                       controller (private key) decrypts --> Secret calcount-secrets --> pods
```

- Install: `helm install sealed-secrets sealed-secrets/sealed-secrets --version 2.22.0 -n kube-system -f operators/sealed-secrets-values.yaml`
  (`fullnameOverride: sealed-secrets-controller` is the name `kubeseal` expects). Chart 2.22.0 = controller v0.41.2; `brew install kubeseal` for the tool.
- Seal (the plaintext goes through a pipe and never touches the disk; the values below come from the running Secret, from `.env` it works the same):
  `kubectl create secret generic calcount-secrets -n calcount --from-literal=... --dry-run=client -o yaml | kubeseal --controller-name sealed-secrets-controller --controller-namespace kube-system --format yaml > overlays/local/apps/calcount-secrets.sealed.yaml`,
  then list the file under `resources:` in `overlays/local/apps/kustomization.yaml`.
- By default a sealed value is bound to its name and namespace ("strict" scope): copied to another name or namespace it will not decrypt.
  It is also bound to this cluster's key, so every cluster (the prod one later) gets its own sealed file.
- **Taking over an existing Secret.** The controller refuses to overwrite a Secret it does not own (`already exists and is not managed by SealedSecret`).
  The permission is an annotation on the **existing Secret**, not on the SealedSecret: `kubectl annotate secret calcount-secrets -n calcount sealedsecrets.bitnami.com/managed=true`.
  After that the controller adopted it; the Secret now has an owner reference to the SealedSecret, and the fingerprints (SHA-256) of the values were identical before and after.
- **Back up the sealing key.** If the cluster is deleted, the private key is lost, and so is every SealedSecret in git. Export it and keep it
  outside git and outside this laptop (a password manager):
  `kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.yaml`.
  On a new cluster, apply that file before installing the controller (or after, then restart the controller) so the old SealedSecrets decrypt.
- Changing a secret: seal the new value again and commit. Deleting the SealedSecret from git deletes the Secret (Argo CD prunes it).

## 12. Who reads the files

Nobody reads the YAML files directly. They are text on your Mac. This is the path:

```
files on your Mac --kubectl apply -k--> API server --> stored in etcd (the cluster's database)
                                              |
                  controllers inside the cluster watch the stored objects and act
```

`kubectl apply -k overlays/local`, run from the `calcount-gitops` folder:
1. `kubectl` reads `overlays/local/kustomization.yaml` and follows its `resources:` entries downward (Argo CD does the
   same with the folder of its Application, for example `overlays/local/apps`). A folder entry must
   contain its own `kustomization.yaml`; a file entry is read as is.
2. It builds the combined YAML (overlay changes applied on top) and sends each object to the API server.
3. The API server validates and stores each object. **The stored object is the truth**; your files are only the way you
   wrote it. Editing the cluster by hand does not change the files.
4. Controllers watch the stored objects and make reality match.

```
overlays/local/kustomization.yaml
|-- infra/  -> ../../../base/infra -> postgres.yaml, kafka.yaml, topics.yaml
`-- apps/   -> ../../../base/apps  -> food-service/, nutrition-worker/, bot-gateway/ (configmap, deployment, service, job)
```

A new service is added by creating its folder in `base/apps/` and listing it in `base/apps/kustomization.yaml`.
`kubectl kustomize overlays/local/apps` prints the combined YAML without sending anything.

| Object | Who reads it | What they do |
| --- | --- | --- |
| ConfigMap, Secret | The *kubelet* (the agent on the node that starts containers) | Copies the values into the container's environment when it starts. Running pods do not see later edits: restart them (`kubectl rollout restart deploy/food-service`) |
| Deployment | The *Deployment controller* | Creates a *ReplicaSet* ("keep exactly N pods of this template"), which creates the Pods. Pod names show the chain: `food-service-5578f7f69f-294px` is the Deployment, the ReplicaSet's hash, a random suffix. A template change creates a new ReplicaSet and shrinks the old one: a rolling update |
| Pod | The *scheduler*, then the kubelet | The scheduler picks a node (we have one); the kubelet starts the containers and runs the probes |
| Service | The *endpoints controller*, CoreDNS, *kube-proxy* | The controller keeps the list of ready pods' addresses; DNS resolves the name; kube-proxy forwards the connection |
| Job | The *Job controller* | Creates a pod, retries on failure, marks the Job complete |

Seen live: deleting the food-service pod made the ReplicaSet create a new one within seconds. Right after, the Service's
endpoint list was empty, because the new pod was not ready yet; it joined the list once its readiness probe passed.

Why files in git at all: history, review, repeatability, a rebuild from scratch. Argo CD (section 13) runs inside the
cluster, watches this repository, and does the `apply` for you. Everything after the API server stays the same.

## 13. Argo CD

**What it is.** A program inside the cluster that watches a git repository and applies it, so a `git push` is the
deployment (GitOps). Without it you run `kubectl apply -k` by hand.

```
before:  you --kubectl apply--> cluster
now:     you --git push--> GitHub <--watches-- Argo CD (inside the cluster) --applies--> cluster
```

**Install** (Helm, values in `argocd/values.yaml`, chart 10.18.0 = Argo CD v3.6.1, namespace `argocd`):

```
helm repo add argo https://argoproj.github.io/argo-helm
helm install argocd argo/argo-cd --version 10.18.0 -n argocd --create-namespace -f argocd/values.yaml
```

| Pod | Job |
| --- | --- |
| `argocd-repo-server` | Clones the repo and runs Kustomize on the folder |
| `argocd-application-controller` (a StatefulSet: pods with stable names) | Compares git with the cluster and applies the difference |
| `argocd-server` | The web UI and API |
| `argocd-redis` | A cache; `argocd-redis-secret-init` is a one-time Job that creates its password |

Switched off to save memory: Dex (login providers), notifications, and the ApplicationSet controller (`replicas: 0`; the chart
has no `enabled` switch for it). `server.insecure: true` makes the UI speak plain HTTP inside the cluster; we reach it
through a tunnel.

**UI:** `kubectl port-forward svc/argocd-server -n argocd 8088:80`, then http://localhost:8088, user `admin`, password
`kubectl get secret argocd-initial-admin-secret -n argocd -o jsonpath='{.data.password}' | base64 -d`.

**Access to the private repository: a deploy key.** A deploy key is an SSH key tied to one repository. Ours is read-only.
1. Create a key pair (`ssh-keygen -t ed25519 -N "" -f <file>`, outside the repo).
2. Register the public half: `gh repo deploy-key add <file>.pub --repo alekschekhlov/calcount-gitops --title "argocd (read-only)"`
   (read-only is the default).
3. Test it: `git ls-remote` with only this key works, a push is refused.
4. Store the private half as a Secret in `argocd` with the label `argocd.argoproj.io/secret-type=repository` and the keys
   `type: git`, `url: git@github.com:alekschekhlov/calcount-gitops.git`, `sshPrivateKey`. Argo CD finds repository credentials by that label.
5. Delete the local private key. It exists only in the cluster, so after `kind delete cluster` repeat these steps.

**Applications** (`argocd/applications/`): an Application says "keep this namespace equal to this folder of this repo".

| Field | Meaning |
| --- | --- |
| `source.repoURL`, `targetRevision: main`, `path` | Which repo, branch and folder (`overlays/local/infra` or `overlays/local/apps`) |
| `destination.server: https://kubernetes.default.svc`, `namespace: calcount` | Apply to the cluster Argo CD runs in |
| `syncPolicy.automated` | Sync by itself when git changes (Argo CD polls every 3 minutes; the UI has a Refresh button) |
| `selfHeal: true` | Undo changes made by hand |
| `prune` | Delete what disappears from git. `false` for infra (it holds the database), `true` for apps |

**Why two Applications.** The migration needs a running database, and a service deploy must never prune the database. So `calcount-infra-local` (Postgres,
Kafka, topics) comes first, and `calcount-apps-local` (the services) second. On a new cluster create them in that order and wait for Healthy.

**The migration hook and sync waves.** Argo CD applies an Application in waves (`argocd.argoproj.io/sync-wave`, default 0, lower first)
and waits until a wave is healthy before the next one:

| Wave | What | Why |
| --- | --- | --- |
| -1 | SealedSecrets `ghcr-pull`, `calcount-secrets` (patch in the overlay) and the three ConfigMaps | The migration Job needs the pull secret for its image and `food-service-config` |
| 0 | `food-service-migrate` (`argocd.argoproj.io/hook: Sync`) and the Services | Wait for success; a failed migration stops the sync, and the old pods keep serving |
| 1 | The three Deployments | Rolled out only after the migration succeeded |

It used to be a `PreSync` hook. PreSync runs before **any** resource of the sync, so on a new cluster (lesson 5, AWS) the Job waited
forever for `ghcr-pull` and `food-service-config`, which only the Sync phase creates. On kind this never showed, because those
objects existed before Argo CD. The Job also has `hook-delete-policy: BeforeHookCreation` (delete the old Job first, because a
finished Job cannot be changed). Plain `kubectl apply` ignores the annotations.

**What was verified.** Both Applications `Synced` and `Healthy`; the first sync adopted the running pods without restarting them;
the hook created a fresh migration pod; after `kubectl scale deploy/nutrition-worker --replicas=3` Argo CD set it back to 1 within about 5 s.

**Habits and limits.**
- Change git, not the cluster: manual changes are reverted. To change a value, find where it comes from with `kubectl kustomize overlays/local/apps`.
- `calcount-secrets` and `repo-calcount-gitops` are not in git, so Argo CD ignores them (Sealed Secrets will bring secrets into git, encrypted).
- The cluster runs the GHCR images, pulled with the sealed token `ghcr-pull`. The CI `bump` job that writes new tags into the overlay exists but is off until the GitHub App exists (`docs/ci-pipelines.md`, "Enabling the bump job").
- Applications are created once with `kubectl apply -f`; later they could be managed by an "app of apps".

## 14. Where the data lives on your laptop

```
~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw   one big (sparse) file: the Docker Desktop VM's disk
 `- Docker's storage inside the VM
    `- Docker volume mounted as /var in the node container "calcount-control-plane"
       |- /var/local-path-provisioner/<pvc>_calcount_<claim>   Postgres and Kafka disks (PVCs)
       `- /var/lib/etcd                                        the cluster's database: every object and Secret
```

- Docker Desktop runs a small Linux VM, so there is no normal folder on your Mac; everything is inside `Docker.raw`.
- On our cluster: Postgres `calories-db-1` about 336 MB, Kafka about 60 MB, etcd about 376 MB (mostly its write-ahead log).
- Secrets are in etcd, base64-encoded, not encrypted. Your `.env` (git-ignored) holds the same keys in plain text.
- Look: `docker exec calcount-control-plane ls /var/local-path-provisioner`; `kubectl get pv,pvc -A`. Look only: writing into those folders can corrupt the database.

| Action | Data kept? |
| --- | --- |
| Restart the Mac, `docker stop` and `docker start calcount-control-plane`, delete a pod | Yes |
| `kubectl delete -k ...` | The disks may stay; check `kubectl get pvc` |
| `kind delete cluster --name calcount` | No: the volume goes, so the database, Kafka and Secrets are gone |
| Docker Desktop "Reset to factory" or "Clean / Purge data" | No: `Docker.raw` is deleted |

Nothing is backed up. Production needs CloudNativePG scheduled backups to object storage.

## 15. Repeat, inspect, stop, undo

```
kind create cluster --config kind/cluster.yaml          # the cluster
# operators: the helm commands in section 6
# without Argo CD:
kubectl apply -k overlays/local/infra                   # Postgres, Kafka, topics
kubectl wait kafka/calcount-kafka -n calcount --for=condition=Ready --timeout=420s
kubectl wait cluster/calories-db -n calcount --for=condition=Ready --timeout=300s
# the images are pulled from GHCR with the sealed token in overlays/local/apps/ghcr-pull.sealed.yaml (restore the sealing key first, section 11)
# create the secret calcount-secrets (section 11; with Sealed Secrets: kubectl apply the sealed file after installing the controller), then:
kubectl apply -k overlays/local/apps

# with Argo CD (section 13): install it, add the deploy key, then
kubectl apply -f argocd/applications/infra-local.yaml   # wait until Healthy
kubectl apply -f argocd/applications/apps-local.yaml
kubectl get applications -n argocd                      # Synced / Healthy
kubectl port-forward svc/argocd-server -n argocd 8088:80   # the UI at http://localhost:8088

kubectl get pods,svc,pvc,kafkatopic,cluster -n calcount # what exists
kubectl describe pod calories-db-1 -n calcount          # details and recent events (first stop when stuck)
kubectl logs calcount-kafka-main-0 -n calcount          # a pod's log
kubectl get events -n calcount --sort-by=.lastTimestamp

docker stop calcount-control-plane                      # STOP the cluster: frees memory, keeps all data
docker start calcount-control-plane                     # start it again; pods come back by themselves (~30 s)
kubectl delete -k overlays/local                        # without Argo CD only: with it, Argo CD would recreate the objects
kind delete cluster --name calcount                     # DELETE everything; the files let you rebuild it
```

## 16. Glossary

| Word | Meaning |
| --- | --- |
| Cluster | The whole Kubernetes installation |
| Node | One machine of the cluster (here a Docker container) |
| Control plane | The node role that runs Kubernetes' brain |
| Pod | The smallest running unit: one or more containers sharing a network address and storage |
| Deployment | "Keep N copies of this pod running" (next to write) |
| Service | Stable internal name and address in front of pods |
| Namespace | A folder-like grouping of resources |
| Manifest | A YAML file describing a resource |
| Secret / ConfigMap | Sensitive / plain settings handed to pods |
| PVC | A request for disk space |
| CRD | A definition that teaches Kubernetes a new resource type |
| Operator | A program in the cluster that runs a complex system for you |
| Helm chart / release | A package of manifests / one installation of it |
| Context | A named (cluster, user) pair in `~/.kube/config` |
| Label | A key=value tag on a resource, used to select or link things |
| Base / overlay | Kustomize: the shared default files / the folder that lists a base and patches what differs |
| Sealed Secret | An encrypted Secret that is safe to commit; only the controller in the cluster can decrypt it |
| Argo CD, Application | A program that applies a git repository to the cluster / its resource "keep this namespace equal to this folder of this repo" |
| Sync, self-heal, prune | Applying git to the cluster / undoing manual changes / deleting what was removed from git |
| Hook, sync wave | A resource Argo CD runs as a step of the sync and waits for (here the migration Job) / the order in which a sync applies resources, lower first |
| Deploy key | An SSH key tied to one repository, here read-only for Argo CD |
| etcd | The cluster's own database; every object, Secrets included, is stored there |
| StatefulSet | Like a Deployment, for pods that need stable names and disks |

## 17. What is not built yet

The sealing key backup (the key exists only in the cluster until you export it), sealing the deploy key secret (a bootstrapping puzzle), the GitHub App that the CI `bump` job (built, switched off) needs, the ingress and cert-manager, a `prod`
overlay on a real server with the Telegram webhook, KEDA, NetworkPolicies, PodDisruptionBudgets, observability, backups.
