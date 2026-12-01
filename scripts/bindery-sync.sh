#!/usr/bin/env bash
# One-stop maintenance for the RichardD012/homepage fork.
#   scripts/bindery-sync.sh          sync fork dev with upstream, report whether a release is needed, prompt to cut it
#   scripts/bindery-sync.sh --yes    same, cut the release without prompting
#   scripts/bindery-sync.sh --check  report only, change nothing
set -euo pipefail
export GIT_PAGER=cat

# Release step checks out other commits, which rewrites this file mid-run; execute from a temp copy.
if [ -z "${BINDERY_SYNC_COPY:-}" ]; then
  tmp=$(mktemp)
  cp "$0" "$tmp"
  BINDERY_SYNC_COPY=1 exec bash "$tmp" "$@"
fi

mode=prompt
case "${1:-}" in
  --yes) mode=yes ;;
  --check) mode=check ;;
  "") ;;
  *) echo "Usage: $0 [--yes|--check]"; exit 2 ;;
esac

cd "$(git rev-parse --show-toplevel)"

git remote get-url fork >/dev/null 2>&1 || git remote add fork git@github.com:RichardD012/homepage.git
git fetch -q origin --tags
git fetch -q fork --tags

upstream=$(git ls-remote --tags --refs origin 'v*' | awk -F/ '{print $3}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
current=$(git ls-remote --tags --refs fork 'v*-bindery' | awk -F/ '{print $3}' | sort -V | tail -1)
base=${current%-bindery}

echo "== dev"
echo "fork/dev: $(git rev-list --count fork/dev..origin/dev) behind upstream, fork-only commits:"
git log --oneline origin/dev..fork/dev

echo
echo "== release"
echo "Upstream latest: $upstream"
echo "Fork latest:     $current"
release_needed=0
if [ "$base" = "$upstream" ]; then
  echo "Up to date, no release needed."
else
  release_needed=1
  echo "RELEASE NEEDED -> ${upstream}-bindery. Patches to carry ($base..fork/main):"
  git log --oneline --reverse "$base..fork/main"
fi

[ "$mode" = check ] && exit 0

[ -z "$(git status --porcelain)" ] || { echo "Working tree dirty; commit or stash first."; exit 1; }
start_branch=$(git rev-parse --abbrev-ref HEAD)
trap 'git checkout -q "$start_branch" 2>/dev/null || true' EXIT

# Resolve the conflicts upstream changes predictably cause; return 1 on anything else.
# Runs in a condition context, so set -e is off here: every step needs its own || return 1.
resolve_known_conflicts() {
  local files f
  files=$(git diff --name-only --diff-filter=U)
  [ -n "$files" ] || return 1
  for f in $files; do
    case "$(git status --porcelain -- "$f" | cut -c1-2)" in
      # A fork commit deletes a file upstream changed (e.g. crowdin.yml). Keep the deletion.
      UD) git rm -q -- "$f" || return 1 ;;
      UU)
        case "$f" in
          # Upstream appends a widget block at the end of common.json, same spot as "bindery". Keep both.
          public/locales/en/common.json)
            python3 - <<'EOF' || return 1
import re, json
p = 'public/locales/en/common.json'
s = re.sub(r'<<<<<<< [^\n]*\n(.*?)=======\n(.*?)>>>>>>> [^\n]*\n',
           lambda m: m.group(1) + '    },\n' + m.group(2), open(p).read(), flags=re.S)
json.loads(s)
open(p, 'w').write(s)
EOF
            ;;
          # Upstream bumps the Docker Hub login step that "Publish to ghcr only" deletes. Keep the deletion.
          .github/workflows/docker-publish.yml)
            python3 - "$f" <<'EOF' || return 1
import re, sys
p = sys.argv[1]
def drop(m):
    if m.group(2).strip() or re.findall(r'^\s*- name: (.*)$', m.group(1), flags=re.M) != ['Login to Docker Hub']:
        sys.exit(1)
    return ''
s = re.sub(r'<<<<<<< [^\n]*\n(.*?)=======\n(.*?)>>>>>>> [^\n]*\n', drop, open(p).read(), flags=re.S)
open(p, 'w').write(s)
EOF
            ;;
          *) return 1 ;;
        esac
        git add -- "$f" || return 1
        ;;
      *) return 1 ;;
    esac
  done
}

echo
echo "== syncing fork dev onto upstream dev"
old_dev=$(git rev-parse fork/dev)
git checkout -q dev
if git cherry dev fork/dev | grep -q '^+'; then
  echo "fork/dev has commits missing from local dev:"; git cherry -v dev fork/dev | grep '^+'
  echo "Bring them into local dev first."; exit 1
fi
git branch -q --set-upstream-to=fork/dev dev
if ! git rebase origin/dev; then
  while :; do
    if ! resolve_known_conflicts; then
      trap - EXIT
      echo "Unexpected conflict rebasing dev. Resolve, 'git rebase --continue', then: git push --force-with-lease=dev:$old_dev fork dev && scripts/bindery-sync.sh ${1:-}"
      exit 1
    fi
    GIT_EDITOR=true git rebase --continue && break
  done
fi
git push --force-with-lease="dev:$old_dev" fork dev

[ "$release_needed" = 1 ] || exit 0

if [ "$mode" = prompt ]; then
  read -r -p "Cut ${upstream}-bindery now? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || exit 0
fi

echo
echo "== building ${upstream}-bindery"
old_main=$(git rev-parse fork/main)
git checkout -q -B bindery-release "$upstream"
for c in $(git rev-list --reverse "$base..fork/main"); do
  if ! git cherry-pick "$c"; then
    if resolve_known_conflicts; then
      GIT_EDITOR=true git cherry-pick --continue
    else
      trap - EXIT
      echo "Unexpected conflict in $(git log -1 --format='%h %s' "$c"). Resolve, 'git cherry-pick --continue', finish the remaining picks, then: pnpm test && pnpm lint && git push --force-with-lease=main:$old_main fork HEAD:main && git tag ${upstream}-bindery && git push fork ${upstream}-bindery"
      exit 1
    fi
  fi
done

pnpm install --frozen-lockfile
pnpm test
pnpm lint

git push --force-with-lease="main:$old_main" fork HEAD:main
git tag "${upstream}-bindery"
git push fork "${upstream}-bindery"
git branch -q -D bindery-release 2>/dev/null || true
echo "Released ${upstream}-bindery -> ghcr.io/richardd012/homepage:${upstream}-bindery (built by Docker CI on the fork)."
