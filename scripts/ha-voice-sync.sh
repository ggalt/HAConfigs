#!/usr/bin/env bash
# Sync voice_commands/ (git = source of truth) with Home Assistant.
#
#   scripts/ha-voice-sync.sh status          what's deployed vs. HEAD, and any drift
#   scripts/ha-voice-sync.sh pull            show how the server differs from local files
#   scripts/ha-voice-sync.sh pull --apply    copy the server's files into voice_commands/
#   scripts/ha-voice-sync.sh push [--force]  deploy the committed voice_commands/ to HA
#
# push deploys the *committed* HEAD version (never uncommitted edits), refuses if the
# server was edited since the last push (unless --force), backs up the server copy,
# runs `ha core check` (rolling back on failure), then reloads automations.
#
# Requirements: `Host ha` in ~/.ssh/config with key access to the Terminal & SSH add-on.
# Optional: a long-lived HA access token in ~/.config/ha-voice-sync/token (chmod 600)
# so push can reload automations; without it you're told to reload by hand.
set -euo pipefail

SSH_HOST="${HA_SSH_HOST:-ha}"
HA_URL="${HA_URL:-http://homeassistant.local:8123}"
TOKEN_FILE="${HA_TOKEN_FILE:-$HOME/.config/ha-voice-sync/token}"
REMOTE_DIR="/root/config/automations/voice_commands"
# Backups must live OUTSIDE automations/: !include_dir_merge_list is recursive and
# would load backed-up files as duplicate automations.
REMOTE_BACKUPS="/root/config/voice_commands_backups"
KEEP_BACKUPS=10
MARKER=".deployed-commit"     # inside REMOTE_DIR; HA only loads *.yaml
LOCAL_SUBDIR="voice_commands"

REPO="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
LOCAL_DIR="$REPO/$LOCAL_SUBDIR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

ssh_ok() {
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$SSH_HOST" true 2>/dev/null && return
  die "cannot SSH to '$SSH_HOST'. Is the add-on running, and is your key loaded (ssh-add)?"
}

fetch_remote() {   # $1 = destination dir
  mkdir -p "$1"
  rsync -a --delete "$SSH_HOST:$REMOTE_DIR/" "$1/"
}

remote_marker() { ssh "$SSH_HOST" "cat '$REMOTE_DIR/$MARKER' 2>/dev/null" || true; }

export_commit() {  # $1 = commit, $2 = destination dir (gets the files of voice_commands/)
  mkdir -p "$2"
  git -C "$REPO" archive "$1" "$LOCAL_SUBDIR" | tar -x -C "$2" --strip-components=1
}

same_tree() { diff -rq -x "$MARKER" "$1" "$2" >/dev/null; }

validate() {       # $1 = dir of yaml files; each must parse and be a list of automations
  python3 - "$1" <<'PY'
import sys, pathlib, yaml
class L(yaml.SafeLoader): pass   # safe: still refuses !!python/* tags
L.add_multi_constructor("!", lambda l, s, n: None)   # tolerate HA tags (!input, !secret...)
bad = 0
for f in sorted(pathlib.Path(sys.argv[1]).glob("*.yaml")):
    try:
        data = yaml.load(f.read_text(), Loader=L)
    except yaml.YAMLError as e:
        print(f"  {f.name}: YAML error: {e}"); bad += 1; continue
    if not isinstance(data, list):
        print(f"  {f.name}: top level must be a list of automations"); bad += 1; continue
    for a in data:
        if not isinstance(a, dict):
            print(f"  {f.name}: an entry is not a mapping"); bad += 1
        elif "id" not in a:
            print(f"  {f.name}: WARNING: '{a.get('alias', '?')}' has no 'id' "
                  "(it runs, but can't be traced or edited in the HA UI)")
sys.exit(1 if bad else 0)
PY
}

cmd_status() {
  ssh_ok
  local head deployed
  head="$(git -C "$REPO" rev-parse --short HEAD)"
  deployed="$(remote_marker)"
  echo "local HEAD:        $head"
  echo "deployed commit:   ${deployed:-<none recorded>}"
  fetch_remote "$TMP/remote"
  if [[ -n "$deployed" ]]; then
    export_commit "$deployed" "$TMP/base"
    same_tree "$TMP/base" "$TMP/remote" \
      && echo "server drift:      none" \
      || echo "server drift:      YES. The server was edited after the last push (see: pull)"
  fi
  export_commit HEAD "$TMP/head"
  same_tree "$TMP/head" "$TMP/remote" \
    && echo "pending push:      nothing (server matches HEAD)" \
    || echo "pending push:      yes. Server differs from HEAD (see: pull)"
  [[ -z "$(git -C "$REPO" status --porcelain -- "$LOCAL_SUBDIR")" ]] \
    || echo "uncommitted:       voice_commands/ has uncommitted changes (push ignores them)"
}

cmd_pull() {
  ssh_ok
  fetch_remote "$TMP/remote"
  if same_tree "$LOCAL_DIR" "$TMP/remote"; then
    info "Server and local voice_commands/ are identical."; return
  fi
  info "Differences (- local, + server):"
  diff -ru -x "$MARKER" "$LOCAL_DIR" "$TMP/remote" || true
  if [[ "${1:-}" == "--apply" ]]; then
    rsync -a --delete --exclude "$MARKER" "$TMP/remote/" "$LOCAL_DIR/"
    info "Copied server files into $LOCAL_SUBDIR/. Review with 'git diff' and commit."
  else
    echo; info "Nothing changed locally. Use 'pull --apply' to copy the server's files in."
  fi
}

cmd_push() {
  local force="${1:-}"
  [[ -z "$(git -C "$REPO" status --porcelain -- "$LOCAL_SUBDIR")" ]] \
    || die "voice_commands/ has uncommitted changes. Commit them first (push deploys HEAD)."
  ssh_ok

  local head deployed
  head="$(git -C "$REPO" rev-parse --short HEAD)"
  export_commit HEAD "$TMP/head"

  info "Validating YAML..."
  validate "$TMP/head" || die "validation failed. Nothing was pushed."

  fetch_remote "$TMP/remote"
  deployed="$(remote_marker)"

  # Drift check: the server should still hold what we last pushed.
  if [[ -n "$deployed" ]]; then
    git -C "$REPO" cat-file -e "$deployed^{commit}" 2>/dev/null \
      || die "server says it has commit $deployed, which isn't in this repo. Did you fetch?"
    export_commit "$deployed" "$TMP/base"
  else
    cp -a "$TMP/head" "$TMP/base"   # first push: only safe if server already matches HEAD
  fi
  if ! same_tree "$TMP/base" "$TMP/remote" && [[ "$force" != "--force" ]]; then
    echo "The server's files changed since the last push (${deployed:-never pushed}):" >&2
    diff -ru -x "$MARKER" "$TMP/base" "$TMP/remote" >&2 || true
    die "refusing to overwrite. Run 'pull --apply' and commit, or 'push --force' to discard them."
  fi

  if same_tree "$TMP/head" "$TMP/remote" && [[ "$deployed" == "$head" ]]; then
    info "Server already has $head. Nothing to do."; return
  fi

  info "Changes being deployed (- server, + HEAD $head):"
  diff -ru -x "$MARKER" "$TMP/remote" "$TMP/head" || true

  local ts backup
  ts="$(date +%Y%m%d-%H%M%S)"
  backup="$REMOTE_BACKUPS/$ts"
  info "Backing up server copy to $backup"
  ssh "$SSH_HOST" "mkdir -p '$REMOTE_BACKUPS' && cp -a '$REMOTE_DIR' '$backup' &&
    ls -1d '$REMOTE_BACKUPS'/*/ | head -n -$KEEP_BACKUPS | xargs -r rm -rf"

  info "Uploading..."
  rsync -rt --delete --exclude "$MARKER" "$TMP/head/" "$SSH_HOST:$REMOTE_DIR/"

  info "Running 'ha core check'..."
  if ! ssh "$SSH_HOST" "ha core check"; then
    echo "Config check FAILED. Restoring backup." >&2
    ssh "$SSH_HOST" "rsync -a --delete '$backup/' '$REMOTE_DIR/'"
    die "rolled back to the previous files. Fix the error above and push again."
  fi

  ssh "$SSH_HOST" "echo '$head' > '$REMOTE_DIR/$MARKER'"
  info "Deployed $head."

  if [[ -r "$TOKEN_FILE" ]]; then
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $(<"$TOKEN_FILE")" -H "Content-Type: application/json" \
      -d '{}' "$HA_URL/api/services/automation/reload")"
    [[ "$code" == "200" ]] && info "Automations reloaded." \
      || echo "WARNING: automation reload returned HTTP $code. Reload by hand (Developer Tools > YAML > Automations)." >&2
  else
    echo "NOTE: no token at $TOKEN_FILE. Reload by hand: Developer Tools > YAML > Automations."
  fi
}

case "${1:-}" in
  status) cmd_status ;;
  pull)   cmd_pull "${2:-}" ;;
  push)   cmd_push "${2:-}" ;;
  *)      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
