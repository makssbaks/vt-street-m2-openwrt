#!/usr/bin/env bash
# Populate a fresh OpenWrt tree from the immutable, unmodified upstream package.
set -euo pipefail
ow="$(cd "$1" && pwd)"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
commit=a32c4616f1575662e1713f70019f7b56e78e5a35
tree=b5af53d13e62458188414bd913e1aa7bc570c53c
pkg=luci-app-5gmodem
dest="$ow/package/$pkg"
[[ "$(git -C "$ow" rev-parse HEAD)" = 6c40bc0bb0e78c67a1f7d8e6d4b048e78951b932 ]] || {
    echo 'Wrong OpenWrt checkout' >&2; exit 1;
}
python3 "$repo/scripts/build-identity.py" --feeds-only "$ow"
for path in "$ow/package/vtmodem" "$ow/files" "$dest" "$ow/feeds/packages/net/vnstat2/patches/910-vt-flush-exit-status.patch"; do
    if [[ -e "$path" || -L "$path" ]]; then
        echo "Expected a fresh build tree, found $path" >&2
        exit 1
    fi
done
src="$(mktemp -d)"
trap 'rm -rf "$src"' EXIT
git -C "$src" init -q
git -C "$src" fetch --no-tags --depth=1 https://github.com/fildunsky/luci-app-5gmodem.git "$commit"
[[ "$(git -C "$src" rev-parse 'FETCH_HEAD^{commit}')" = "$commit" ]]
[[ "$(git -C "$src" rev-parse "FETCH_HEAD:$pkg")" = "$tree" ]]
mkdir "$dest"
git -C "$src" archive "FETCH_HEAD:$pkg" | tar -xf - -C "$dest"
# Verify the extracted content including executable bits against the release tree.
(
    cd "$dest"
    export GIT_DIR="$src/.git" GIT_WORK_TREE="$dest" GIT_INDEX_FILE="$src/check.index"
    git -c core.fileMode=true add -f -- .
    [[ "$(git write-tree)" = "$tree" ]]
)
echo "Upstream $pkg 4.3.4-r1, commit $commit, tree $tree"
