# Kubernetes walkthrough: what we built and why

For someone new to Kubernetes. It follows the order in which the local cluster was built, explains each tool and
file in plain words, and gives the exact commands so you can repeat or undo every step.

Contents: 1 Big picture · 2 Tools · 3 The cluster (kind) · 4 Talking to it (kubectl) · 5 Namespaces ·
6 Operators and Helm · 7 Postgres and Kafka · 8 Where names come from · 9 Kustomize · 10 food-service ·
11 Who reads the files · 12 Repeat, inspect, stop, undo · 13 Glossary · 14 What is not built yet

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

## 9. Kustomize

`base/infra/kustomization.yaml` lists the three files and sets `namespace: calcount`, so the files do not repeat it.
`kubectl apply -k base/infra` builds the combined YAML and sends it to the API; `--dry-run=server` asks the API to
validate without saving. Later, overlays (for example `overlays/local`) will reuse a base and change small
things, such as replica counts or image tags, without copying files. `kustomize edit set image` (used by CI) edits
the `images:` list of such a file.

## 10. food-service (base/apps/food-service/ and overlays/local/)

The first of our own programs. Four files in the base, one overlay for the local cluster.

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
of restarting it. A finished Job cannot be changed or re-applied; Argo CD will later create a fresh one before each deploy.

**`overlays/local/kustomization.yaml`** takes the base and changes only what differs on this machine:
`namespace: calcount`, `images:` (swap the GHCR name for `calcount-food-service:dev`, the image built locally and copied
into the node with `kind load docker-image`, because a kind node cannot see the images on your Mac and the GHCR images
are private), and a patch that sets `replicas` to 1.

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

## 11. Who reads the files

Nobody reads the YAML files directly. They are text on your Mac. This is the path:

```
files on your Mac --kubectl apply -k--> API server --> stored in etcd (the cluster's database)
                                              |
                  controllers inside the cluster watch the stored objects and act
```

`kubectl apply -k overlays/local`, run from the `calcount-gitops` folder:
1. `kubectl` reads `overlays/local/kustomization.yaml` and follows its `resources:` entries downward. A folder entry must
   contain its own `kustomization.yaml`; a file entry is read as is.
2. It builds the combined YAML (overlay changes applied on top) and sends each object to the API server.
3. The API server validates and stores each object. **The stored object is the truth**; your files are only the way you
   wrote it. Editing the cluster by hand does not change the files.
4. Controllers watch the stored objects and make reality match.

```
overlays/local/kustomization.yaml
|-- ../../base/infra       -> postgres.yaml, kafka.yaml, topics.yaml
`-- ../../base/apps        -> food-service/ -> configmap.yaml, deployment.yaml, service.yaml, migrate-job.yaml
```

Adding nutrition-worker and bot-gateway means adding their folder names to `base/apps/kustomization.yaml`.
`kubectl kustomize overlays/local` prints the combined YAML without sending anything.

| Object | Who reads it | What they do |
| --- | --- | --- |
| ConfigMap, Secret | The *kubelet* (the agent on the node that starts containers) | Copies the values into the container's environment when it starts. Running pods do not see later edits: restart them (`kubectl rollout restart deploy/food-service`) |
| Deployment | The *Deployment controller* | Creates a *ReplicaSet* ("keep exactly N pods of this template"), which creates the Pods. Pod names show the chain: `food-service-5578f7f69f-294px` is the Deployment, the ReplicaSet's hash, a random suffix. A template change creates a new ReplicaSet and shrinks the old one: a rolling update |
| Pod | The *scheduler*, then the kubelet | The scheduler picks a node (we have one); the kubelet starts the containers and runs the probes |
| Service | The *endpoints controller*, CoreDNS, *kube-proxy* | The controller keeps the list of ready pods' addresses; DNS resolves the name; kube-proxy forwards the connection |
| Job | The *Job controller* | Creates a pod, retries on failure, marks the Job complete |

Seen live: deleting the food-service pod made the ReplicaSet create a new one within seconds. Right after, the Service's
endpoint list was empty, because the new pod was not ready yet; it joined the list once its readiness probe passed.

Why files in git at all: history, review, repeatability, a rebuild from scratch. Argo CD (planned) will run inside the
cluster, watch this repository, and do the `apply` for you. Everything after the API server stays the same.

## 12. Repeat, inspect, stop, undo

```
kind create cluster --config kind/cluster.yaml          # the cluster
# operators: the helm commands in section 6
kubectl apply -k base/infra                             # Postgres, Kafka, topics only
kubectl wait kafka/calcount-kafka -n calcount --for=condition=Ready --timeout=420s
kubectl wait cluster/calories-db -n calcount --for=condition=Ready --timeout=300s
docker compose --profile apps build food-service        # build the image locally ...
kind load docker-image calcount-food-service:dev --name calcount   # ... and copy it into the node
# create the secret calcount-secrets (see section 10), then:
kubectl apply -k overlays/local                         # infra + food-service (the overlay includes the base)

kubectl get pods,svc,pvc,kafkatopic,cluster -n calcount # what exists
kubectl describe pod calories-db-1 -n calcount          # details and recent events (first stop when stuck)
kubectl logs calcount-kafka-main-0 -n calcount          # a pod's log
kubectl get events -n calcount --sort-by=.lastTimestamp

docker stop calcount-control-plane                      # STOP the cluster: frees memory, keeps all data
docker start calcount-control-plane                     # start it again; pods come back by themselves (~30 s)
kubectl delete -k overlays/local                        # remove what the overlay created (disks may stay; check pvc)
kind delete cluster --name calcount                     # DELETE everything; the files let you rebuild it
```

## 13. Glossary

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

## 14. What is not built yet

nutrition-worker and bot-gateway (Deployment and ConfigMap each; the worker has no Service), the Anthropic and
Telegram secrets, Argo CD with the migration Job as a PreSync hook, Sealed Secrets, the ingress and cert-manager, the
CI step that commits new image tags, KEDA, NetworkPolicies, observability, a `prod` overlay on a real server.
