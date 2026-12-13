#!/usr/bin/env bash
# Builds the "my-build" branch: upstream main plus every branch in branches.txt.
# Run inside a clone of the fork with remotes "upstream" (we-promise/sure) and "fork".
# Never changes a PR branch. On a conflict it skips that branch, keeps going to
# list every conflict, then exits 1 so nothing is built.
# Writes the input commits to $OUT/inputs.txt and conflicts to $OUT/conflicts.txt.
set -euo pipefail
UPSTREAM=${UPSTREAM:-upstream}

LIST=${1:?usage: assemble.sh branches.txt [outdir]}
OUT=${2:-.}
mkdir -p "$OUT"
: > "$OUT/conflicts.txt"

git fetch -q "$UPSTREAM" main
git checkout -q -B my-build "$UPSTREAM"/main
echo "upstream/main $(git rev-parse "$UPSTREAM"/main)" > "$OUT/inputs.txt"

while read -r line; do
  b=${line%%#*}; b=$(echo "$b" | xargs)
  [ -z "$b" ] && continue
  git fetch -q fork "$b"
  sha=$(git rev-parse FETCH_HEAD)
  echo "$b $sha" >> "$OUT/inputs.txt"
  if git merge -q --no-ff --no-edit -m "Merge $b into my-build" "$sha" >/dev/null 2>&1; then
    echo "merged $b"
  else
    { echo "## $b ($sha)"; git diff --name-only --diff-filter=U | sed 's/^/- /'; } >> "$OUT/conflicts.txt"
    git merge --abort
    echo "CONFLICT $b"
  fi
done < "$LIST"

if [ -s "$OUT/conflicts.txt" ]; then
  echo "Conflicts found; fix them in the PR branch (merge main into it), then rerun."
  exit 1
fi
