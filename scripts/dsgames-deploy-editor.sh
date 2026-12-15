#!/usr/bin/env bash
# DSGAMES fork: deploys the editor built for dsgames-fork to the DSGAMES
# server, so that merging a pull request is enough to publish it.
#
# Run every 15 minutes on the DSGAMES server by a systemd user timer (see
# scripts/systemd/). It never builds anything:
#   1. finds the last run of .github/workflows/test-engine.yml for a push to
#      dsgames-fork (a merged pull request), and stops unless every job of it
#      passed and its commit isn't the deployed one yet;
#   2. downloads its "dsgames-editor" artifact and checks it again here: it
#      was built from that commit and has no analytics
#      (newIDE/app/scripts/check-dsgames-privacy.js of that commit);
#   3. keeps a copy of the deployed editor (the last $KEPT_BACKUPS), copies
#      the new one over it and checks that nginx serves it;
#   4. if anything goes wrong once the editor was touched, puts the copy back.
#      A failure opens an issue (once per commit); a deploy is reported on the
#      pull request.
#
# Like the deploys by hand before it, files of the previous builds are kept
# (no --delete): editors already open still load their own chunks.
#
# Needs gh (logged in to an account that can read the repository and write
# issues and comments), node, rsync and curl, and write access to
# $EDITOR_DIR (nginx only reads it).
set -euo pipefail

REPOSITORY=2minutos-hardware/dsgames-gdevelop
BRANCH=dsgames-fork
WORKFLOW=test-engine.yml
ARTIFACT=dsgames-editor
EDITOR_DIR=${DSGAMES_EDITOR_DIR:-/var/www/games.dosminutos.es/editor}
EDITOR_URL=${DSGAMES_EDITOR_URL:-http://127.0.0.1/editor/}
EDITOR_HOST=${DSGAMES_EDITOR_HOST:-games.dosminutos.es}
WORK_DIR=${DSGAMES_DEPLOY_DIR:-$HOME/dsgames-editor-deploy}
KEPT_BACKUPS=2

log() { echo "[dsgames-deploy-editor] $*"; }

# The commit of the editor served by nginx, read from its main bundle.
served_commit() {
  local index main
  index=$(curl --silent --fail --header "Host: $EDITOR_HOST" "$EDITOR_URL") ||
    return 1
  main=$(grep -o 'static/js/main\.[0-9a-f]*\.js' <<<"$index" | head -n 1)
  [ -n "$main" ] || return 1
  curl --silent --fail --header "Host: $EDITOR_HOST" "$EDITOR_URL$main" |
    grep -o 'gitHash:"[0-9a-f]\{40\}"' | head -n 1 | cut -d'"' -f2
}

mkdir -p "$WORK_DIR/backups"
cd "$WORK_DIR"

read -r run_id commit status conclusion < <(gh run list --repo "$REPOSITORY" \
  --workflow "$WORKFLOW" --branch "$BRANCH" --event push --limit 1 \
  --json databaseId,headSha,status,conclusion \
  --jq '.[0] | "\(.databaseId) \(.headSha) \(.status) \(.conclusion)"') ||
  true
short=${commit:0:9}

if [ -z "$commit" ]; then
  log "❌ No build of $BRANCH found."
  exit 1
fi
if [ "$status" != completed ]; then
  log "The build of $short is still running."
  exit 0
fi
if [ "$conclusion" != success ]; then
  log "The build of $short didn't pass ($conclusion), not deploying it."
  exit 0
fi
deployed=$(served_commit || true)
if [ "$deployed" = "$commit" ]; then
  log "$short is already deployed."
  exit 0
fi
if [ -e "failed-$commit" ]; then
  log "Deploying $short already failed, see its issue."
  exit 0
fi

build="$WORK_DIR/build-$commit"
backup="$WORK_DIR/backups/$(date +%Y%m%d-%H%M%S)-${deployed:0:9}"
editor_touched=false

fail() {
  local reason=$1
  log "❌ $reason"
  if $editor_touched; then
    log "Putting back the previous editor from $backup"
    if rsync -a --delete "$backup/" "$EDITOR_DIR/"; then
      reason="$reason The previous editor (${deployed:0:9}) was put back."
    else
      reason="$reason Putting back the previous editor from \`$backup\` failed too: do it by hand."
    fi
  fi
  rm -rf "$build"
  touch "failed-$commit"
  gh issue create --repo "$REPOSITORY" \
    --title "Deploying the editor of $short failed" --body "\
The editor built for $commit ([run](https://github.com/$REPOSITORY/actions/runs/$run_id)) wasn't deployed to \`$EDITOR_DIR\`:

> $reason

The next merge into \`$BRANCH\` is deployed as usual. To try this commit again, delete \`$WORK_DIR/failed-$commit\` on the server.

*Opened by \`scripts/dsgames-deploy-editor.sh\`.*" >/dev/null
  exit 1
}
trap 'fail "Unexpected error (line $LINENO), see journalctl --user -u dsgames-editor-deploy."' ERR

log "Deploying $short (run $run_id), replacing ${deployed:0:9}"
rm -rf "$build"
gh run download "$run_id" --repo "$REPOSITORY" --name "$ARTIFACT" \
  --dir "$build" ||
  fail "Couldn't download the $ARTIFACT artifact (kept 7 days)."

grep -rqs --include='main.*.js' "gitHash:\"$commit\"" "$build/static/js" ||
  fail "The artifact wasn't built from $commit."
gh api "repos/$REPOSITORY/contents/newIDE/app/scripts/check-dsgames-privacy.js?ref=$commit" \
  --header 'Accept: application/vnd.github.raw' >"$WORK_DIR/check-dsgames-privacy.js"
node "$WORK_DIR/check-dsgames-privacy.js" "$build" ||
  fail "The built editor has analytics or trackers (check-dsgames-privacy.js)."

cp -a "$EDITOR_DIR" "$backup"
editor_touched=true
# Readable by nginx whatever the artifact's modes are.
rsync -a --chmod=Du=rwx,Dgo=rx,Fu=rw,Fgo=r "$build/" "$EDITOR_DIR/"

[ "$(served_commit || true)" = "$commit" ] ||
  fail "nginx doesn't serve the new editor at $EDITOR_URL."
for file in libGD.wasm service-worker.js; do
  curl --silent --fail --output /dev/null --header "Host: $EDITOR_HOST" \
    "$EDITOR_URL$file" || fail "nginx doesn't serve $file."
done
trap - ERR

rm -rf "$build"
ls -1d "$WORK_DIR"/backups/* | head -n "-$KEPT_BACKUPS" | xargs -r rm -rf
log "✅ Deployed $short."

pull_request=$(gh api "repos/$REPOSITORY/commits/$commit/pulls" \
  --jq '.[0].number // empty' || true)
if [ -n "$pull_request" ]; then
  gh pr comment "$pull_request" --repo "$REPOSITORY" --body "\
Deployed to https://$EDITOR_HOST/editor/ ($commit).

*By \`scripts/dsgames-deploy-editor.sh\`.*" >/dev/null || true
fi
