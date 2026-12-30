# CI pipelines

Status of each piece: **built** = the workflow file exists in the repository, **planned** = described in
`spec.md` (Repositories, build and deployment) but not written yet. The `test` and `image` jobs have run successfully on GitHub for all three services; the `bump` job is not built; Argo CD deploys from this repository on the local cluster (section 3).

## Overview

```
messages-schema ── tag v1.2.3 ──▶ JAR in GitHub Packages
                                       │ (services depend on a fixed version)
service repo ── pull request ──▶ build + tests            (red = no merge)
service repo ── merge to main ─▶ build + tests ─▶ image ─▶ Trivy scan ─▶ push to GHCR
                                                                  │
                                         planned: commit new tag to calcount-gitops
                                                                  │
                                              Argo CD syncs the cluster (planned)
```

CI never talks to the cluster. It only produces an image and, later, a commit in this repository.
Argo CD pulls from here.

## 1. Service repositories (bot-gateway, nutrition-worker, food-service)

Each repository has a short `.github/workflows/ci.yml` that calls the shared workflow in this
repository: `alekschekhlov/calcount-gitops/.github/workflows/service-ci.yml@main`, passing the image name.
One pipeline definition, three users: a change to the steps is made once, here.

| Trigger | Job | What it does | Status |
| --- | --- | --- | --- |
| Pull request | `test` | Java 25, `./gradlew build`: unit, integration (Testcontainers for Postgres and Kafka, WireMock for outside APIs) and contract tests. A red build blocks the merge | built |
| Push to `main` | `test` | The same build | built |
| Push to `main` | `image` (after `test`) | Build the Docker image, scan it with Trivy, push to GHCR | built |
| Push to `main` | `bump` (after `image`, only if the repository variable `GITOPS_BUMP` is `true`) | Writes the new tag into `overlays/local/apps/kustomization.yaml` of `calcount-gitops` with `kustomize edit set image` (`scripts/bump-image.sh`); starts over from the newest `main` if another pipeline pushed first | built, switched off until enabled (see "Enabling the bump job") |

### The `image` job in detail

1. **Name and tag.** `ghcr.io/<owner>/calcount/<service>:<short-sha>`, where the tag is the first 7 characters
   of the commit. Never `latest`: a SHA tag names exactly one commit, so what runs is always known and a rollback
   is pointing at an older tag.
2. **Build into the local Docker daemon** (no push yet). The Dockerfile is multi-stage: Gradle build on
   `eclipse-temurin:25-jdk`, runtime on `eclipse-temurin:25-jre`, non-root user, jar split into layers so a code
   change rebuilds only the application layer. `messages-schema` is fetched from GitHub Packages with the build
   secret `github_token`, which is mounted only for the Gradle steps and never stored in an image layer.
3. **Trivy scan** of that local image. CRITICAL vulnerabilities that have a fix fail the job, so nothing
   vulnerable reaches the registry. Unfixed ones are ignored: there is nothing to do about them.
4. **Push.** The same build runs again, now for two CPU types (`linux/amd64` and `linux/arm64`), so the one tag
   is a "multi-arch" image: each machine pulls the variant that fits its CPU. This is needed because the GitHub
   runner is an Intel/AMD machine while the kind node on an Apple-silicon Mac is arm64; with an amd64-only image
   the pull fails with `no match for platform in manifest`. The amd64 layers come from the GitHub Actions cache.
   Only the amd64 image is scanned in step 3 (a local Docker daemon holds one platform at a time); both variants
   share the same jar and base image version. The Gradle stage of each Dockerfile is `FROM --platform=$BUILDPLATFORM`,
   so it always runs natively on the runner; only the few `RUN` lines of the runtime stage run under QEMU
   (CPU emulation, `docker/setup-qemu-action`).
5. The image carries the label `org.opencontainers.image.source`, which links the package to its repository. That
   lets the repository's own `GITHUB_TOKEN` push to it: no personal token is needed.

Permissions are minimal: `test` has `contents: read` and `packages: read`, `image` adds `packages: write`.

## 2. `messages-schema`

| Trigger | Workflow | What it does | Status |
| --- | --- | --- | --- |
| Pull request, push to `main` | `ci.yml` | `./gradlew build`, including a test that reads every JSON example | built |
| Git tag `v*` (for example `v0.1.0`) | `release.yml` | Build, test, and `publish` the JAR to GitHub Packages. The version comes from the tag: `-PreleaseVersion=0.1.0` | built |

Services depend on one fixed version (`org.calcount:messages-schema:0.1.0`). Versioning rules (from the spec):
a new optional field is a minor version, because old consumers ignore unknown fields; a breaking change is a
major version and a new topic `.v2`, with the producer writing to both until every consumer has moved.

Planned: Dependabot (or Renovate) opens a PR in each service when a new version appears. CI runs on that PR; a
green PR is merged and the new version ships through the normal pipeline. The bot needs a token that can read
GitHub Packages, stored as a repository secret.

## 3. Deploy

Built: Argo CD runs in the local kind cluster and watches this repository. Planned: the CI step that writes the new
image tag into it, and the same setup on a real server.

| Step | What happens | Status |
| --- | --- | --- |
| Argo CD watches `main` | Two Applications (`argocd/applications/`): `calcount-infra-local` (Postgres, Kafka; never prunes) and `calcount-apps-local` (the three services; prunes). Automated sync with self-heal; Argo CD polls git every 3 minutes | built (local cluster) |
| Migration | The food-service Flyway Job is a Sync hook in wave 0 (`argocd.argoproj.io/hook: Sync`, `sync-wave: "0"`, `hook-delete-policy: BeforeHookCreation`): the SealedSecrets and ConfigMaps it needs come first (wave -1), the Deployments after it (wave 1), a fresh Job each time. A failed migration stops the rollout and the old pods keep serving. It was a PreSync hook until 2026-12-30: on a new cluster that hung, because PreSync runs before the pull secret and ConfigMap exist | built |
| `bump` job | Runs `scripts/bump-image.sh <image> <short-sha>` in a fresh checkout of this repository. It commits "Deploy <image> <sha>" with `kustomize edit set image` and pushes to `main`. The token is a GitHub App token made for this repository only (contents: write), because the run's own `GITHUB_TOKEN` cannot push to another repository. Three pipelines may finish at once: a rejected push is not merged, the script starts over from the newest `main` (fetch, reset, edit, commit, push), up to 6 times. `scripts/test-bump-image.sh` tests this, including three simultaneous bumps | built, off until enabled |
| Images on the cluster | The local overlay runs the private GHCR images. The cluster has the image pull secret `ghcr-pull` (sealed, a `read:packages` token) and the Deployments name it in `imagePullSecrets`. The images are multi-arch (amd64 and arm64), because the kind node on an Apple-silicon Mac is arm64. The overlay's `images:` entries hold the tags; the bump job only changes `newTag` | done (the bump job itself is still off) |
| Rollback | `git revert` of the tag commit here; Argo CD applies the old tag | works once the bump is enabled |

Why two Applications: the migration Job needs a running database, and the database must never be pruned by a
service deploy. Postgres lives in its own Application with `prune: false`. On a new cluster, create the infra
Application first and wait until it is Healthy.

Argo CD gets read access to the private repository through a deploy key (read-only, one repository), stored as the
Secret `repo-calcount-gitops` in the `argocd` namespace. It exists only in the cluster: after `kind delete cluster`
create a new key pair (see `kubernetes-walkthrough.md`, section 13).

### Enabling the bump job

The job and the script exist and are tested; it stays off (`GITOPS_BUMP` is not set) until these steps are done, **in this order**.
The order matters: the first bump switches the cluster to the private GHCR images, and a gateway that cannot pull its image
is down (its `Recreate` strategy stops the old pod first).

1. **Create the GitHub App** (once): GitHub, Settings, Developer settings, GitHub Apps, New GitHub App. Name for example `calcount-ci`;
   any homepage URL; untick "Webhook: Active"; Repository permissions: **Contents: Read and write** (nothing else); "Only on this account".
   After creating it, copy the **Client ID** from the App page, click **Generate a private key** (a `.pem` file downloads), then **Install App**,
   "Only select repositories", **`calcount-gitops`**.
2. **Store the App credentials as secrets in the three service repositories** (never in git):
   ```
   for r in calcount-bot-gateway calcount-nutrition-worker calcount-food-service; do
     gh secret set GITOPS_APP_CLIENT_ID --repo alekschekhlov/$r          # asks for the Client ID
     gh secret set GITOPS_APP_PRIVATE_KEY --repo alekschekhlov/$r < path/to/the-key.pem
   done
   ```
3. **Let the cluster pull the private images**: a token with `read:packages`, sealed as a docker-registry Secret (`ghcr-pull`) with
   `kubeseal`, listed in `overlays/local/apps`, and `imagePullSecrets` on the three Deployments. Then check by hand that a pod starts
   from a GHCR image (set the `images:` entries to a tag that exists in GHCR, push, watch Argo CD).
4. **Switch the job on**, per service repository: `gh variable set GITOPS_BUMP --body true --repo alekschekhlov/<repo>`.
5. **Try it**: merge any change in a service. Its run should end with a `bump` job, `calcount-gitops` gets a commit "Deploy <image> <sha>",
   and Argo CD rolls the new pod within a few minutes. Switch off again with `gh variable delete GITOPS_BUMP --repo ...`.

What this gives a service pipeline: write access to the contents of `calcount-gitops` (the App is limited to that one repository, and the
token is revoked when the job ends). Whoever controls a service pipeline can therefore change what Argo CD deploys. For the local
cluster that is acceptable; a `prod` overlay should be protected (branch protection and a pull request, or a separate approval).
The script only edits one file, `overlays/local/apps/kustomization.yaml`, and accepts only the three known image names and a
commit-SHA tag.

## 4. Secrets and permissions

| Secret | Where | Used for |
| --- | --- | --- |
| `GITHUB_TOKEN` (automatic) | every workflow run | Pushing the image, publishing the JAR |
| `PACKAGES_TOKEN` (classic token, `read:packages` only) | the three service repositories | Fetching `messages-schema`. The package is private and linked to another private repository, so a service's own `GITHUB_TOKEN` cannot read it; GitHub offers no API to grant that access |
| GitHub App key (planned) | service repositories | Writing the new tag into this repository |
| Package read token (planned) | Dependabot secrets | Letting the bot resolve `messages-schema` |
| GitHub App Client ID and private key (planned) | the three service repositories (`GITOPS_APP_CLIENT_ID`, `GITOPS_APP_PRIVATE_KEY`) | The `bump` job writing the new tag into this repository |
| Deploy key (read-only) | GitHub repo `calcount-gitops` (public half) and the cluster Secret `repo-calcount-gitops` (private half) | Argo CD reading this repository |

Application secrets (Anthropic key, Telegram token, USDA key) are not CI secrets. They reach the cluster as
encrypted Sealed Secrets (or External Secrets) committed to this repository.

## 5. Not covered by CI today

- **Bump script tests** (`scripts/test-bump-image.sh`) run by hand; a workflow in this repository could run them on pull requests. Planned.
- **Parsing-quality suite** (30–50 real phrases against real Claude): a separate Gradle task for manual or nightly
  runs, not on every pull request. Planned.
- **Cluster-side checks** (manifest validation with `kustomize build` and `kubeconform`) on pull requests to this
  repository. Planned.

## 6. Pinning third-party actions

A tag such as `@v4` can be moved to different code, and it has happened to a security action in the past
(`aquasecurity/trivy-action`, tags hijacked in early 2026, as reported to us; not verified here). So every
third-party action is pinned to a full commit SHA, with the version in a comment:

    uses: docker/login-action@c94ce9fb468520275223c153574b00df6fe4bcc9 # v3.7.0

- When choosing a SHA, check that the commit is on the action's default branch and predates any known incident.
  For Trivy we use `v0.36.0` (2026-04-22). `v0.28.0` cannot run any more: it calls `setup-trivy@v0.2.1`, a tag
  that no longer exists. `v0.36.0` pins that inner action by hash. `v0.35.0` (2026-03-04) is avoided because it
  falls in the affected period. Newer releases need the same check against the project advisory before upgrading.
- The service repositories call the shared workflow in this repository with `@main`. That is our own code, so
  a branch reference is accepted for now. Pinning it to a SHA as well is possible once the workflow stabilises.
- Planned: Dependabot's `github-actions` ecosystem opens PRs that move a pinned SHA and its comment together.
