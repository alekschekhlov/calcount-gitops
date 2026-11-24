#!/usr/bin/env bash
# Writes the image tag of one service into an overlay of this repository and pushes the change to main.
# Run by the service pipelines (see .github/workflows/service-ci.yml) in a fresh clone of this repository.
#
#   scripts/bump-image.sh <image> <tag> [overlay-dir]
#     image        bot-gateway | nutrition-worker | food-service
#     tag          the short commit SHA the image was pushed with
#     overlay-dir  default overlays/local/apps
#   REGISTRY       default ghcr.io/alekschekhlov/calcount
#   BUMP_REMOTE    default origin;  BUMP_BRANCH default main
#
# Three pipelines can finish at the same moment, so a rejected push is not merged: the script starts over from the
# newest main (fetch, reset, edit, commit, push) and tries again. Each pipeline changes only its own image entry.
set -euo pipefail

image="${1:?usage: bump-image.sh <image> <tag> [overlay-dir]}"
tag="${2:?usage: bump-image.sh <image> <tag> [overlay-dir]}"
overlay="${3:-overlays/local/apps}"
registry="${REGISTRY:-ghcr.io/alekschekhlov/calcount}"
remote="${BUMP_REMOTE:-origin}"
branch="${BUMP_BRANCH:-main}"
attempts=6

case "$image" in bot-gateway|nutrition-worker|food-service) ;; *) echo "unknown image: $image" >&2; exit 2 ;; esac
[[ "$tag" =~ ^[0-9a-f]{7,40}$ ]] || { echo "tag must be a commit SHA (7-40 hex characters): $tag" >&2; exit 2; }
[ -f "$overlay/kustomization.yaml" ] || { echo "no kustomization.yaml in $overlay" >&2; exit 2; }
# The reset below throws local changes away, so refuse to run in a working copy somebody is editing.
git diff --quiet && git diff --cached --quiet || { echo "working tree is not clean" >&2; exit 2; }

export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-calcount-ci}" GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-calcount-ci@users.noreply.github.com}"
export GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-$GIT_AUTHOR_NAME}" GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-$GIT_AUTHOR_EMAIL}"

for attempt in $(seq 1 "$attempts"); do
  git fetch --quiet "$remote" "$branch"
  git reset --quiet --hard FETCH_HEAD

  (cd "$overlay" && kustomize edit set image "$registry/$image=$registry/$image:$tag")

  if git diff --quiet; then
    echo "$image is already at $tag, nothing to do"
    exit 0
  fi
  git add "$overlay/kustomization.yaml"
  git commit --quiet -m "Deploy $image $tag"

  if git push --quiet "$remote" "HEAD:$branch"; then
    echo "$image set to $tag (attempt $attempt)"
    exit 0
  fi
  echo "push rejected (attempt $attempt of $attempts), starting over from the newest $branch" >&2
  sleep $(( attempt + RANDOM % 4 ))
done

echo "could not push after $attempts attempts" >&2
exit 1
