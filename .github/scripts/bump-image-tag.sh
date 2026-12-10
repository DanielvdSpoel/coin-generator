#!/usr/bin/env bash
# Deploy = commit the new image tag to deploy/prod/values.yaml on main; Argo CD
# (upcloud-cluster apps/coin-generator, DAN-126) syncs it. Run by prod.yml after both
# images are pushed. Copied from budgetbunny's bump-image-tag.sh (DAN-339); here one
# file carries two tags (backend and frontend), both set to the same sha-<commit>.
#
#   bump-image-tag.sh <values-file>
#
# - Forward-only: a run that finishes late never rolls back a newer deploy.
# - A push that loses a race is re-applied on top of the new main and retried.
# - Pushed with GITHUB_TOKEN, so the commit doesn't start another workflow run; the
#   [skip ci] in the message keeps it that way should the push ever use another token.
#   Argo CD reads git, not CI, so it still picks the commit up.
set -euo pipefail

file=$1
tag="sha-${GITHUB_SHA}"
line='^    tag: sha-[0-9a-f]\{40\}$'

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# The forward-only check needs main's history (an unknown deployed commit is treated as
# rewritten history and overwritten).
if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
  git fetch --quiet --unshallow origin main
fi

for attempt in 1 2 3 4 5; do
  git fetch --quiet origin main
  git reset --quiet --hard origin/main

  count=$(grep -c "$line" "$file" || true)
  if [ "$count" != 2 ]; then
    echo "::error::Expected two '    tag: sha-<40 hex>' lines (backend, frontend) in $file, found $count"
    exit 1
  fi
  current=$(sed -n 's/^    tag: sha-\([0-9a-f]\{40\}\)$/\1/p' "$file" | head -n1)
  # Only skip when the deployed commit is known and not an ancestor of ours. An unknown
  # commit (history rewritten) must not block deploys forever.
  if git cat-file -e "${current}^{commit}" 2>/dev/null \
    && ! git merge-base --is-ancestor "$current" "$GITHUB_SHA"; then
    echo "Deployed tag sha-$current is newer than $GITHUB_SHA; leaving it."
    exit 0
  fi

  sed -i "s/^    tag: sha-[0-9a-f]\{40\}$/    tag: $tag/" "$file"
  if git diff --quiet; then
    echo "Already at $tag."
    exit 0
  fi

  git commit --quiet -am "deploy: prod $tag [skip ci]"
  if git push --quiet origin HEAD:main; then
    echo "Deployed $tag (Argo CD syncs it within a few minutes)."
    exit 0
  fi
  echo "Push lost a race (attempt $attempt), retrying on the new main."
  sleep $((attempt * 3))
done

echo "::error::Could not push the tag bump after 5 attempts"
exit 1
