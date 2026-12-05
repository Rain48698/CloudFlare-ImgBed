#!/usr/bin/env bash
# Sync a fork branch with its upstream repository.
#
# Primary path: the GitHub "merge upstream" API (POST /repos/{owner}/{repo}/merge-upstream).
# It runs server-side, so the fork branch is updated by GitHub itself and is not subject to the
# `refusing to allow a GitHub App to create or update workflow ... without workflows permission`
# rejection that a GITHUB_TOKEN git push hits when upstream touched .github/workflows/*.
#
# Fallback path: a local git merge + push, used when the API refuses (merge conflict, divergence,
# missing branch, ...). It uses SYNC_TOKEN when available. Without SYNC_TOKEN the merge cannot
# legally push workflow changes, so the workflow files are restored to the fork's own copies and
# the rest of the upstream changes are still synced.

set -Eeuo pipefail

UPSTREAM_REPO="${UPSTREAM_REPO:-MarSeventh/CloudFlare-ImgBed}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
TARGET_BRANCH="${TARGET_BRANCH:-main}"
API_URL="${GITHUB_API_URL:-https://api.github.com}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/${UPSTREAM_REPO}.git}"
TARGET_REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
WORKFLOW_DIR=".github/workflows"
WORKFLOW_GLOBS=(".github/workflows/*.yml" ".github/workflows/*.yaml")

MERGE_TYPE="none"
SYNCED="false"
DROPPED_FILE="$(mktemp)"

set_output() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
  fi
}

is_workflow_definition() {
  [[ "$1" =~ ^\.github/workflows/[^/]+\.ya?ml$ ]]
}

summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

finish() {
  set_output synced "$SYNCED"
  set_output merge_type "$MERGE_TYPE"
  summary "- 同步方式 / Sync method: \`$1\`"
  summary "- 合并类型 / Merge type: \`${MERGE_TYPE}\`"
  if [[ "$MERGE_TYPE" == "none" ]]; then
    summary "- 结果 / Result: 目标分支已是最新 / target branch is already up to date"
  else
    summary "- 结果 / Result: 已同步上游变更 / upstream changes were applied"
  fi
  exit 0
}

# --- 1. API path ---------------------------------------------------------------------------
try_api_sync() {
  local body code
  [[ -n "${GH_TOKEN:-}" ]] || return 1

  body="$(mktemp)"
  code="$(curl -sS -X POST -o "$body" -w '%{http_code}' \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${API_URL}/repos/${TARGET_REPO}/merge-upstream" \
    -d "{\"branch\":\"${TARGET_BRANCH}\"}" 2>/dev/null)" || code="000"

  echo "[info] merge-upstream HTTP ${code}: $(tr -d '\n' < "$body")"

  if [[ "$code" == "200" ]]; then
    MERGE_TYPE="$(jq -r '.merge_type // "none"' < "$body" 2>/dev/null || echo "none")"
    rm -f "$body"
    [[ "$MERGE_TYPE" != "none" ]] && SYNCED="true"
    finish "merge-upstream API"
  fi

  rm -f "$body"
  return 1
}

# --- 2. Git fallback -----------------------------------------------------------------------
resolve_workflow_conflicts_as_ours() {
  local conflicts file
  conflicts="$(git diff --name-only --diff-filter=U || true)"
  [[ -n "$conflicts" ]] || return 0

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if is_workflow_definition "$file"; then
      if git cat-file -e "HEAD:$file" 2>/dev/null; then
        git checkout --ours -- "$file"
      else
        git rm -q -f -- "$file"
      fi
      git add -- "$file"
      printf '%s\n' "$file" >> "${DROPPED_FILE:?}"
      echo "[info] kept fork copy of workflow file: $file"
    else
      echo "::error::Unresolved merge conflict outside workflow definitions: $file" >&2
      git merge --abort >/dev/null 2>&1 || true
      return 1
    fi
  done <<< "$conflicts"
}

restore_fork_workflow_files() {
  local base="$1" file
  git diff --name-only "$base" HEAD -- "${WORKFLOW_GLOBS[@]}" | sort -u | while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if git cat-file -e "${base}:${file}" 2>/dev/null; then
      git checkout "$base" -- "$file"
    else
      git rm -q -f -- "$file" 2>/dev/null || true
    fi
    printf '%s\n' "$file" >> "${DROPPED_FILE:?}"
    echo "[info] dropped upstream change to workflow file (no SYNC_TOKEN): $file"
  done
}

report_dropped_workflow_files() {
  local count
  [[ -s "${DROPPED_FILE:-}" ]] || return 0
  sort -u "$DROPPED_FILE" -o "$DROPPED_FILE"
  count="$(wc -l < "$DROPPED_FILE" | tr -d ' ')"
  append_summary_warning
  summary "- 保留了本仓库版本 / kept fork versions: ${count} 个文件"
  while IFS= read -r file; do summary "  - \`${file}\`"; done < "$DROPPED_FILE"
  echo "::warning::${count} upstream workflow file change(s) were not applied (kept the fork's copy). Configure a PAT with the 'workflow' scope as SYNC_TOKEN to allow syncing upstream workflow files."
}

append_summary_warning() {
  summary ""
  summary "### ⚠️ 有 workflow 文件保留了本仓库版本 / Some upstream workflow files were not applied"
  summary "\`GITHUB_TOKEN\` 无权更新 \`.github/workflows/*.yml\` 工作流定义。未配置 \`SYNC_TOKEN\` 时这些文件保留本仓库版本（脚本、测试等其余文件正常同步）；配置后仅在内容冲突时保留本仓库版本。"
  summary "\`GITHUB_TOKEN\` cannot update \`.github/workflows/*.yml\` workflow definitions. Without the \`SYNC_TOKEN\` secret those files keep this fork's versions (scripts, tests and everything else still sync); with it, only conflicting files keep the fork copy."
}

git_fallback_sync() {
  local premerge push_token remote_url push_log
  push_token="${SYNC_TOKEN:-${GH_TOKEN:-}}"
  [[ -n "$push_token" ]] || { echo "::error::No token available for git fallback push" >&2; exit 1; }

  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

  git remote remove sync-upstream >/dev/null 2>&1 || true
  git remote add sync-upstream "$UPSTREAM_URL"
  git fetch --no-tags sync-upstream \
    "+refs/heads/${UPSTREAM_BRANCH}:refs/remotes/sync-upstream/${UPSTREAM_BRANCH}"

  premerge="$(git rev-parse HEAD)"
  if git merge-base --is-ancestor "refs/remotes/sync-upstream/${UPSTREAM_BRANCH}" HEAD; then
    echo "[info] target branch already contains all upstream commits"
    MERGE_TYPE="none"
    finish "git (up to date)"
  fi

  if ! git merge --no-edit --no-ff "refs/remotes/sync-upstream/${UPSTREAM_BRANCH}"; then
    resolve_workflow_conflicts_as_ours || exit 1
    git commit -q --no-verify -m "Merge upstream ${UPSTREAM_REPO}@${UPSTREAM_BRANCH} (workflow conflicts kept local)" || true
  fi

  if [[ -z "${SYNC_TOKEN:-}" ]]; then
    restore_fork_workflow_files "$premerge"
    if ! git diff --cached --quiet; then
      git commit -q --no-verify --amend --no-edit
    fi
    report_dropped_workflow_files
  fi

  if [[ "$(git rev-parse HEAD)" == "$premerge" ]]; then
    echo "[info] nothing to apply"
    MERGE_TYPE="none"
    finish "git (nothing to apply)"
  fi

  MERGE_TYPE="merge"

  remote_url="${SYNC_PUSH_URL:-https://x-access-token:${push_token}@github.com/${TARGET_REPO}.git}"
  push_log="$(mktemp)"
  if ! git push --no-verify "$remote_url" "HEAD:refs/heads/${TARGET_BRANCH}" >"$push_log" 2>&1; then
    cat "$push_log" >&2
    if grep -q "workflow" "$push_log" && [[ -z "${SYNC_TOKEN:-}" ]]; then
      echo "::error::Push rejected because of workflow file changes. Add a repository secret SYNC_TOKEN (PAT with 'workflow' scope) to allow syncing upstream workflow changes." >&2
    fi
    rm -f "$push_log"
    exit 1
  fi
  rm -f "$push_log"

  SYNCED="true"
  finish "git merge + push"
}

try_api_sync || git_fallback_sync
