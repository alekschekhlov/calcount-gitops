#!/usr/bin/env bash
# Tests bump-image.sh against a throwaway bare repository: no network, nothing in this checkout is touched.
#   scripts/test-bump-image.sh          needs git and kustomize
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"
bump="$here/bump-image.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
overlay=overlays/local/apps
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "ok:   $*"; }

# The "remote": a bare copy of the committed state of this repository, plus fresh checkouts of it.
git clone --quiet --bare "$repo_root" "$work/origin.git"
git --git-dir="$work/origin.git" symbolic-ref HEAD refs/heads/main 2>/dev/null || true
clone() { git clone --quiet "$work/origin.git" "$work/$1" && git -C "$work/$1" checkout --quiet main; }
tag_of() { # tag_of <checkout> <image>: the tag of that image in the built overlay
  (cd "$work/$1/$overlay" && kustomize build . | grep -o "image: .*/$2:[0-9a-f]*" | head -1 | sed 's/.*://')
}

# 1. one bump changes that image, commits, pushes
clone a
(cd "$work/a" && "$bump" food-service abc1234 >/dev/null)
git --git-dir="$work/origin.git" log -1 --format=%s main | grep -qx "Deploy food-service abc1234" || fail "commit message"
clone check1; [ "$(tag_of check1 food-service)" = abc1234 ] || fail "food-service tag after one bump: $(tag_of check1 food-service)"
ok "one bump is committed and pushed"

# 2. the same bump again does nothing
before="$(git --git-dir="$work/origin.git" rev-parse main)"
(cd "$work/a" && "$bump" food-service abc1234 | grep -q "nothing to do") || fail "repeat should say nothing to do"
[ "$before" = "$(git --git-dir="$work/origin.git" rev-parse main)" ] || fail "repeat created a commit"
ok "repeating a bump creates no commit"

# 3. a bump changes exactly one file
clone check2
[ "$(git -C "$work/check2" diff --name-only HEAD~1 HEAD | tr -d ' ')" = "$overlay/kustomization.yaml" ] || fail "a bump must change only the overlay's kustomization.yaml"
ok "a bump changes exactly one file"

# 4. three pipelines finish at the same moment
for s in a b c; do clone p$s; done
( cd "$work/pa" && "$bump" food-service 1111111 >"$work/pa.log" 2>&1 ) &
( cd "$work/pb" && "$bump" nutrition-worker 2222222 >"$work/pb.log" 2>&1 ) &
( cd "$work/pc" && "$bump" bot-gateway 3333333 >"$work/pc.log" 2>&1 ) &
wait
clone final
[ "$(tag_of final food-service)" = 1111111 ]     || fail "food-service lost in the race: $(tag_of final food-service)"
[ "$(tag_of final nutrition-worker)" = 2222222 ] || fail "nutrition-worker lost in the race: $(tag_of final nutrition-worker)"
[ "$(tag_of final bot-gateway)" = 3333333 ]      || fail "bot-gateway lost in the race: $(tag_of final bot-gateway)"
retries="$(cat "$work"/p?.log | grep -c 'push rejected' || true)"
ok "three simultaneous bumps all arrived ($retries retried after a rejected push)"

# 5. bad input and a dirty working copy are refused, with exit code 2
for args in "unknown-service abc1234" "food-service not-a-sha" "food-service ABC1234"; do
  set +e; (cd "$work/a" && "$bump" $args >/dev/null 2>&1); code=$?; set -e
  [ "$code" = 2 ] || fail "'$args' should exit 2, got $code"
done
echo "# edited by hand" >> "$work/a/$overlay/kustomization.yaml"
set +e; (cd "$work/a" && "$bump" food-service 4444444 >/dev/null 2>&1); code=$?; set -e
[ "$code" = 2 ] || fail "a dirty working copy should exit 2, got $code"
ok "bad input and a dirty working copy are refused"

echo "all bump-image tests passed"
