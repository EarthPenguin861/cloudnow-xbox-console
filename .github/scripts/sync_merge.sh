#!/usr/bin/env bash
# Merges an upstream release into the current commit and prints the new commit.
#
#   sync_merge.sh <merged-upstream-sha> <new-upstream-sha> <new-upstream-tag>
#
# The result has one parent, the current commit, so no upstream history (and
# none of its workflow changes, which the Actions token may not push) is added
# to this repository. The .github folder always stays as it is here. Exits 3
# on a conflict and changes nothing.
set -euo pipefail
shopt -s inherit_errexit

base="$1"
new="$2"
tag="$3"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

export GIT_AUTHOR_NAME="CloudNow sync" GIT_AUTHOR_EMAIL="local@localhost"
export GIT_COMMITTER_NAME="CloudNow sync" GIT_COMMITTER_EMAIL="local@localhost"

# The tree of commit $1 with this repository's .github folder.
with_our_github() {
    export GIT_INDEX_FILE="$work/index"
    rm -f "$GIT_INDEX_FILE"
    git read-tree "$1"
    git rm -r -q -f --cached --ignore-unmatch .github >/dev/null
    git read-tree --prefix=.github/ HEAD:.github
    git write-tree
    unset GIT_INDEX_FILE
}

base_tree="$(with_our_github "$base")"
base_commit="$(git commit-tree "$base_tree" -m base)"
new_tree="$(with_our_github "$new")"
new_commit="$(git commit-tree "$new_tree" -p "$base_commit" -m new)"

if ! git merge-tree --write-tree --name-only --merge-base="$base_commit" \
    HEAD "$new_commit" >"$work/merge"; then
    echo "Merge conflict with upstream; nothing was changed:" >&2
    sed 's/^/- /' "$work/merge" >&2
    exit 3
fi
merged="$(head -n 1 "$work/merge")"

export GIT_INDEX_FILE="$work/index"
rm -f "$GIT_INDEX_FILE"
git read-tree "$merged"
record="$(printf '%s %s\n' "$tag" "$new" | git hash-object -w --stdin)"
git update-index --add --cacheinfo "100644,$record,.github/upstream-release"
tree="$(git write-tree)"
unset GIT_INDEX_FILE

git commit-tree "$tree" -p HEAD -m "Merge upstream CloudNow $tag"
