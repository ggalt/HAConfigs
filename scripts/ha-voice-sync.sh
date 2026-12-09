#!/usr/bin/env bash
# Sync custom_templates/, packages/, voice_commands/ and custom_sentences/ (git = source
# of truth) with Home Assistant.
#
#   scripts/ha-voice-sync.sh status          what's deployed vs. HEAD, and any drift
#   scripts/ha-voice-sync.sh pull            show how the server differs from local files
#   scripts/ha-voice-sync.sh pull --apply    copy the server's files into the local folders
#   scripts/ha-voice-sync.sh push [--force]  deploy the committed folders to HA
#
# push deploys the *committed* HEAD version (never uncommitted edits), refuses if the
# server was edited since the last push (unless --force), backs up the server copy,
# runs `ha core check` (rolling back on failure), then reloads custom templates, all
# YAML config (packages), automations or conversation sentences. Each folder is synced
# on its own, with its own marker; custom_templates/ and packages/ go first because the
# automations import macros and call services they define.
#
# Requirements: `Host ha` in ~/.ssh/config with key access to the Terminal & SSH add-on.
# Optional: a long-lived HA access token in ~/.config/ha-voice-sync/token (chmod 600)
# so push can reload; without it you're told to reload by hand.
set -euo pipefail

SSH_HOST="${HA_SSH_HOST:-ha}"
HA_URL="${HA_URL:-http://homeassistant.local:8123}"
TOKEN_FILE="${HA_TOKEN_FILE:-$HOME/.config/ha-voice-sync/token}"
KEEP_BACKUPS=10
MARKER=".deployed-commit"     # inside REMOTE_DIR; HA only loads *.yaml
SETS=(custom_templates packages voice_commands custom_sentences)

REPO="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

use_set() {        # select the folder the functions below work on
  LOCAL_SUBDIR="$1"
  LOCAL_DIR="$REPO/$LOCAL_SUBDIR"
  TMP="$TMP_ROOT/$1"; mkdir -p "$TMP"
  case "$1" in
    custom_templates)      # Jinja macros shared by the automations ({% from 'x.jinja' import ... %})
      REMOTE_DIR="/root/config/custom_templates"
      REMOTE_BACKUPS="/root/config/custom_templates_backups"
      KIND=templates; RELOAD=homeassistant/reload_custom_templates; RELOAD_HINT="Actions > homeassistant.reload_custom_templates" ;;
    packages)              # HA packages (homeassistant: packages: !include_dir_named packages)
      REMOTE_DIR="/root/config/packages"
      REMOTE_BACKUPS="/root/config/packages_backups"
      # A package can hold any integration's YAML, so reload all of it.
      KIND=packages; RELOAD=homeassistant/reload_all; RELOAD_HINT="YAML > All YAML configuration" ;;
    voice_commands)        # HA automations (conversation triggers)
      REMOTE_DIR="/root/config/automations/voice_commands"
      # Backups must live OUTSIDE automations/: !include_dir_merge_list is recursive
      # and would load backed-up files as duplicate automations.
      REMOTE_BACKUPS="/root/config/voice_commands_backups"
      KIND=automations; RELOAD=automation/reload; RELOAD_HINT="YAML > Automations" ;;
    custom_sentences)      # Assist custom sentences for built-in intents (<lang>/*.yaml)
      REMOTE_DIR="/root/config/custom_sentences"
      REMOTE_BACKUPS="/root/config/custom_sentences_backups"
      KIND=sentences; RELOAD=conversation/reload; RELOAD_HINT="Actions > conversation.reload" ;;
    *) die "unknown folder $1" ;;
  esac
}

ssh_ok() {
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$SSH_HOST" true 2>/dev/null && return
  die "cannot SSH to '$SSH_HOST'. Is the add-on running, and is your key loaded (ssh-add)?"
}

fetch_remote() {   # $1 = destination dir (left empty if the server has no such folder)
  mkdir -p "$1"
  ssh "$SSH_HOST" "test -d '$REMOTE_DIR'" || return 0
  rsync -a --delete "$SSH_HOST:$REMOTE_DIR/" "$1/"
}

remote_marker() { ssh "$SSH_HOST" "cat '$REMOTE_DIR/$MARKER' 2>/dev/null" || true; }

export_commit() {  # $1 = commit, $2 = destination dir (gets the files of $LOCAL_SUBDIR/)
  mkdir -p "$2"
  git -C "$REPO" cat-file -e "$1:$LOCAL_SUBDIR" 2>/dev/null || return 0   # not in that commit
  git -C "$REPO" archive "$1" "$LOCAL_SUBDIR" | tar -x -C "$2" --strip-components=1
}

same_tree() { diff -rq -x "$MARKER" "$1" "$2" >/dev/null; }

validate() {       # $1 = dir of files; each must parse and have the shape of $KIND
  python3 - "$1" "$KIND" <<'PY'
import sys, pathlib, yaml
class L(yaml.SafeLoader): pass   # safe: still refuses !!python/* tags
L.add_multi_constructor("!", lambda l, s, n: None)   # tolerate HA tags (!input, !secret...)
bad = 0
root, kind = pathlib.Path(sys.argv[1]), sys.argv[2]
if kind == "templates":   # syntax only: HA's own filters/functions aren't known here
    import jinja2
    for f in sorted(root.rglob("*")):
        if not f.is_file(): continue
        if f.suffix != ".jinja":
            print(f"  {f.relative_to(root)}: HA only loads *.jinja from custom_templates/"); bad += 1; continue
        try:
            jinja2.Environment(extensions=["jinja2.ext.loopcontrols"]).parse(f.read_text())
        except jinja2.TemplateSyntaxError as e:
            print(f"  {f.relative_to(root)}:{e.lineno}: {e.message}"); bad += 1
    sys.exit(1 if bad else 0)
for f in sorted(root.rglob("*.yaml")):
    name = f.relative_to(root)
    try:
        data = yaml.load(f.read_text(), Loader=L)
    except yaml.YAMLError as e:
        print(f"  {name}: YAML error: {e}"); bad += 1; continue
    if kind == "packages":
        if not isinstance(data, dict) or not all(isinstance(k, str) for k in data):
            print(f"  {name}: a package must be a mapping of integration: config"); bad += 1
        continue
    if kind == "sentences":
        if not isinstance(data, dict) or "language" not in data:
            print(f"  {name}: must be a mapping with 'language:'"); bad += 1
        elif f.parent.name != data["language"]:
            print(f"  {name}: says language '{data['language']}' but is in '{f.parent.name}/'"); bad += 1
        continue
    if not isinstance(data, list):
        print(f"  {name}: top level must be a list of automations"); bad += 1; continue
    for a in data:
        if not isinstance(a, dict):
            print(f"  {name}: an entry is not a mapping"); bad += 1
        elif "id" not in a:
            print(f"  {name}: WARNING: '{a.get('alias', '?')}' has no 'id' "
                  "(it runs, but can't be traced or edited in the HA UI)")
sys.exit(1 if bad else 0)
PY
}

cmd_status() {
  local head deployed
  head="$(git -C "$REPO" rev-parse --short HEAD)"
  deployed="$(remote_marker)"
  echo "[$LOCAL_SUBDIR]"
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
    || echo "uncommitted:       $LOCAL_SUBDIR/ has uncommitted changes (push ignores them)"
  echo
}

cmd_pull() {
  fetch_remote "$TMP/remote"
  mkdir -p "$LOCAL_DIR"
  if same_tree "$LOCAL_DIR" "$TMP/remote"; then
    info "Server and local $LOCAL_SUBDIR/ are identical."; return
  fi
  info "Differences in $LOCAL_SUBDIR/ (- local, + server):"
  diff -ru -x "$MARKER" "$LOCAL_DIR" "$TMP/remote" || true
  if [[ "${1:-}" == "--apply" ]]; then
    rsync -a --delete --exclude "$MARKER" "$TMP/remote/" "$LOCAL_DIR/"
    info "Copied server files into $LOCAL_SUBDIR/. Review with 'git diff' and commit."
  else
    echo; info "Nothing changed locally. Use 'pull --apply' to copy the server's files in."
  fi
}

push_check() {     # refuse before touching the server if any folder has uncommitted edits
  local s
  for s in "${SETS[@]}"; do
    [[ -z "$(git -C "$REPO" status --porcelain -- "$s")" ]] \
      || die "$s/ has uncommitted changes. Commit them first (push deploys HEAD)."
  done
}

cmd_push() {
  local force="${1:-}"
  local head deployed
  head="$(git -C "$REPO" rev-parse --short HEAD)"
  export_commit HEAD "$TMP/head"

  info "[$LOCAL_SUBDIR] Validating YAML..."
  validate "$TMP/head" || die "validation failed. Nothing was pushed."

  fetch_remote "$TMP/remote"
  deployed="$(remote_marker)"

  # Drift check: the server should still hold what we last pushed.
  if [[ -n "$deployed" ]]; then
    git -C "$REPO" cat-file -e "$deployed^{commit}" 2>/dev/null \
      || die "server says it has commit $deployed, which isn't in this repo. Did you fetch?"
    export_commit "$deployed" "$TMP/base"
  else
    # First push: safe if every file already on the server is in HEAD, unchanged.
    # base = HEAD's copies of just the files the server has.
    mkdir -p "$TMP/base"
    (cd "$TMP/remote" && find . -type f ! -name "$MARKER") | while read -r f; do
      [[ -f "$TMP/head/$f" ]] || continue
      mkdir -p "$TMP/base/$(dirname "$f")"; cp -a "$TMP/head/$f" "$TMP/base/$f"
    done
  fi
  if ! same_tree "$TMP/base" "$TMP/remote" && [[ "$force" != "--force" ]]; then
    echo "The server's $LOCAL_SUBDIR files changed since the last push (${deployed:-never pushed}):" >&2
    diff -ru -x "$MARKER" "$TMP/base" "$TMP/remote" >&2 || true
    die "refusing to overwrite. Run 'pull --apply' and commit, or 'push --force' to discard them."
  fi

  if same_tree "$TMP/head" "$TMP/remote"; then
    [[ "$deployed" == "$head" ]] || ssh "$SSH_HOST" "echo '$head' > '$REMOTE_DIR/$MARKER'"
    info "[$LOCAL_SUBDIR] Server already has these files ($head). Nothing to deploy."; return
  fi

  info "[$LOCAL_SUBDIR] Changes being deployed (- server, + HEAD $head):"
  diff -ru -x "$MARKER" "$TMP/remote" "$TMP/head" || true

  local ts backup
  ts="$(date +%Y%m%d-%H%M%S)"
  backup="$REMOTE_BACKUPS/$ts"
  info "Backing up server copy to $backup"
  ssh "$SSH_HOST" "mkdir -p '$REMOTE_DIR' '$REMOTE_BACKUPS' && cp -a '$REMOTE_DIR' '$backup' &&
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
  info "[$LOCAL_SUBDIR] Deployed $head."

  if [[ -r "$TOKEN_FILE" ]]; then
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $(<"$TOKEN_FILE")" -H "Content-Type: application/json" \
      -d '{}' "$HA_URL/api/services/$RELOAD")"
    [[ "$code" == "200" ]] && info "Reloaded ($RELOAD)." \
      || echo "WARNING: $RELOAD returned HTTP $code. Reload by hand (Developer Tools > $RELOAD_HINT)." >&2
  else
    echo "NOTE: no token at $TOKEN_FILE. Reload by hand: Developer Tools > $RELOAD_HINT."
  fi
}

each_set() { local s; for s in "${SETS[@]}"; do use_set "$s"; "$@"; done; }

case "${1:-}" in
  status) ssh_ok; each_set cmd_status ;;
  pull)   ssh_ok; each_set cmd_pull "${2:-}" ;;
  push)   push_check; ssh_ok; each_set cmd_push "${2:-}" ;;
  *)      sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
