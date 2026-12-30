#!/bin/bash
# Commit and push a run log to the remote repo.
# Called by run_workflow.py after every scheduled or manual run.
set -euo pipefail

REPO_DIR="${1:?repo dir required}"
LOG_FILE="${2:?log file required}"
EXIT_CODE="${3:-0}"
PYTHON_BIN="${4:-python3}"

setup_git_ssh() {
  local key="${HOME}/.ssh/id_ed25519"
  if [ -z "${GIT_SSH_COMMAND:-}" ] && [ -f "$key" ]; then
    export GIT_SSH_COMMAND="ssh -i ${key} -o IdentitiesOnly=yes -o UserKnownHostsFile=${HOME}/.ssh/known_hosts"
  fi
}

setup_git_ssh

if [ "${REFRESH_GIT_PUSH:-1}" = "0" ]; then
  echo "REFRESH_GIT_PUSH=0 — skipping git push"
  exit 0
fi

if ! command -v git >/dev/null 2>&1; then
  echo "git not found — skipping log push"
  exit 0
fi

if ! git -C "$REPO_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "not a git repo — skipping log push"
  exit 0
fi

if [ ! -f "$LOG_FILE" ]; then
  echo "log file missing — skipping git push: $LOG_FILE"
  exit 0
fi

TOKEN_COUNT="$(
  "$PYTHON_BIN" -c "
import sys
sys.path.insert(0, '${REPO_DIR}')
from lib.tokenids import count_token_ids
print(count_token_ids())
" 2>/dev/null || echo 0
)"

LOG_BASENAME="$(basename "$LOG_FILE" .log)"
RUN_DATE=""
if [[ "$LOG_BASENAME" =~ ^daily-([0-9]{8})- ]]; then
  RUN_DATE="${BASH_REMATCH[1]}"
elif [[ "$LOG_BASENAME" =~ ^([0-9]{8})- ]]; then
  RUN_DATE="${BASH_REMATCH[1]}"
fi
if [ -z "$RUN_DATE" ]; then
  RUN_DATE="$(date +%Y%m%d)"
fi

if [ "$EXIT_CODE" -eq 0 ] || [ "$TOKEN_COUNT" -eq 0 ]; then
  RUN_STATUS="success"
else
  RUN_STATUS="failed"
fi

BASE_TITLE="${RUN_DATE}-${TOKEN_COUNT}rows-${RUN_STATUS}"
COMMIT_TITLE="$BASE_TITLE"
FINAL_LOG="$REPO_DIR/logs/${COMMIT_TITLE}.log"

if [ "$LOG_FILE" != "$FINAL_LOG" ]; then
  if [ -e "$FINAL_LOG" ]; then
    suffix=2
    while [ -e "$REPO_DIR/logs/${BASE_TITLE}-${suffix}.log" ]; do
      suffix=$((suffix + 1))
    done
    COMMIT_TITLE="${BASE_TITLE}-${suffix}"
    FINAL_LOG="$REPO_DIR/logs/${COMMIT_TITLE}.log"
  fi
  mv "$LOG_FILE" "$FINAL_LOG"
  LOG_FILE="$FINAL_LOG"
fi

rel_log="${LOG_FILE#"$REPO_DIR"/}"
git -C "$REPO_DIR" add -- "$rel_log"

if git -C "$REPO_DIR" diff --staged --quiet; then
  echo "no staged log changes — skipping commit"
  exit 0
fi

if ! git -C "$REPO_DIR" commit -m "$(cat <<EOF
${COMMIT_TITLE}
EOF
)"; then
  echo "git commit failed — skipping push"
  exit 0
fi

branch="$(git -C "$REPO_DIR" branch --show-current 2>/dev/null || echo main)"

ensure_github_known_hosts() {
  local known_hosts="${HOME}/.ssh/known_hosts"
  mkdir -p "${HOME}/.ssh"
  if [ ! -f "$known_hosts" ]; then
    touch "$known_hosts"
    chmod 600 "$known_hosts" 2>/dev/null || true
  fi
  if ! grep -qE '^github\.com ' "$known_hosts" 2>/dev/null; then
    ssh-keyscan -t ed25519 github.com >>"$known_hosts" 2>/dev/null || true
  fi
  if ! grep -qE '^(\[ssh\.github\.com\]:443 |ssh\.github\.com )' "$known_hosts" 2>/dev/null; then
    ssh-keyscan -t ed25519 -p 443 ssh.github.com >>"$known_hosts" 2>/dev/null || true
  fi
}

sync_with_remote() {
  if ! git -C "$REPO_DIR" fetch origin "$branch"; then
    echo "git fetch failed — skipping push"
    return 1
  fi
  # --autostash: tokens.csv is tracked and rewritten by step 1 of every run, so
  # the tree is always dirty and a plain rebase refuses to start.
  if ! git -C "$REPO_DIR" rebase --autostash "origin/$branch"; then
    echo "git rebase onto origin/$branch failed — aborting, log committed locally only"
    git -C "$REPO_DIR" rebase --abort >/dev/null 2>&1 || true
    return 1
  fi
  return 0
}

push_log() {
  git -C "$REPO_DIR" push origin "HEAD:refs/heads/$branch"
}

ensure_github_known_hosts

if sync_with_remote && push_log; then
  echo "pushed log to origin/$branch (${COMMIT_TITLE})"
elif [ -n "${GIT_SSH_COMMAND:-}" ]; then
  echo "git push failed on port 22 — retrying via ssh.github.com:443"
  export GIT_SSH_COMMAND="${GIT_SSH_COMMAND} -p 443 -o Hostname=ssh.github.com"
  if sync_with_remote && push_log; then
    echo "pushed log to origin/$branch (${COMMIT_TITLE}, via port 443)"
  else
    echo "git push failed — log committed locally only"
  fi
else
  echo "git push failed — log committed locally only"
fi
