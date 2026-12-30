#!/usr/bin/env bash
# Sync a fork branch with its upstream repository.
#
# Primary path: the GitHub "merge upstream" API (POST /repos/{owner}/{repo}/merge-upstream).
# It runs server-side, so the fork branch is updated by GitHub itself and is not subject to the
# `refusing to allow a GitHub App to create or update workflow ... without workflows permission`
# rejection that a GITHUB_TOKEN git push hits when upstream touched .github/workflows/*.
#
# Fallback path: a local git merge + push, used when the API refuses (merge conflict, divergence,
# missing branch, ...). It uses SYNC_TOKEN when available. Without SYNC_TOKEN a plain merge commit
# still carries the upstream commits that touched workflow definitions, so GitHub rejects the push
# even if the final tree restores the fork's copies. In that case the upstream changes are applied
# as a single squashed commit (workflow definitions kept local) and the synced upstream commit is
# recorded in .github/upstream-sync-state so the next run only applies newer changes.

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

push_head() {
  local push_token="$1" remote_url push_log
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
}

# Squashed sync for the no-SYNC_TOKEN case: apply upstream changes since the last synced commit
# as one commit whose parent is the fork HEAD, so no upstream commit touching workflow
# definitions is pushed. Workflow definitions keep the fork's copies.
squash_sync() {
  local push_token="$1"
  local upstream_ref="refs/remotes/sync-upstream/${UPSTREAM_BRANCH}"
  local state_file=".github/upstream-sync-state"
  local upstream_head base_state="" parents merge_out merge_status tree tmp_index
  local file entry mode sha state_blob new_commit

  upstream_head="$(git rev-parse "$upstream_ref")"

  if [[ -f "$state_file" ]]; then
    base_state="$(tr -d '[:space:]' < "$state_file")"
  fi
  if ! git cat-file -e "${base_state}^{commit}" 2>/dev/null \
      || ! git merge-base --is-ancestor "$base_state" "$upstream_ref" 2>/dev/null; then
    parents="$(git log --merges -1 --pretty=%P HEAD)"
    base_state="$(awk '{print $2}' <<< "$parents")"
  fi
  if ! git cat-file -e "${base_state}^{commit}" 2>/dev/null \
      || ! git merge-base --is-ancestor "$base_state" "$upstream_ref" 2>/dev/null; then
    base_state="$(git merge-base HEAD "$upstream_ref")"
  fi

  if [[ "$base_state" == "$upstream_head" ]]; then
    echo "[info] upstream already synced at ${upstream_head}"
    MERGE_TYPE="none"
    finish "git squash (up to date)"
  fi

  merge_out="$(mktemp)"
  merge_status=0
  git merge-tree --write-tree --merge-base="$base_state" HEAD "$upstream_ref" \
    > "$merge_out" 2>&1 || merge_status=$?
  tree="$(head -n 1 "$merge_out")"
  if [[ ! "$tree" =~ ^[0-9a-f]{40}$ ]]; then
    cat "$merge_out" >&2
    echo "::error::git merge-tree failed" >&2
    exit 1
  fi
  if [[ "$merge_status" -ne 0 ]]; then
    while IFS= read -r file; do
      [[ -n "$file" ]] || continue
      if is_workflow_definition "$file"; then
        printf '%s\n' "$file" >> "${DROPPED_FILE:?}"
        echo "[info] kept fork copy of conflicting workflow file: $file"
      else
        cat "$merge_out" >&2
        echo "::error::Unresolved merge conflict outside workflow definitions: $file" >&2
        exit 1
      fi
    done < <(sed -n 's/^[0-9]\{6\} [0-9a-f]\{40\} [123]\t//p' "$merge_out" | sort -u)
  fi
  rm -f "$merge_out"

  tmp_index="$(mktemp)"
  rm -f "$tmp_index"
  GIT_INDEX_FILE="$tmp_index" git read-tree "$tree"

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    entry="$(git ls-tree HEAD -- "$file")"
    if [[ -n "$entry" ]]; then
      mode="$(awk '{print $1}' <<< "$entry")"
      sha="$(awk '{print $3}' <<< "$entry")"
      GIT_INDEX_FILE="$tmp_index" git update-index --add --cacheinfo "${mode},${sha},${file}"
    else
      GIT_INDEX_FILE="$tmp_index" git rm -q --cached --ignore-unmatch -- "$file"
    fi
    printf '%s\n' "$file" >> "${DROPPED_FILE:?}"
    echo "[info] dropped upstream change to workflow file (no SYNC_TOKEN): $file"
  done < <(git diff --name-only HEAD "$tree" -- "${WORKFLOW_GLOBS[@]}" | sort -u)

  state_blob="$(printf '%s\n' "$upstream_head" | git hash-object -w --stdin)"
  GIT_INDEX_FILE="$tmp_index" git update-index --add \
    --cacheinfo "100644,${state_blob},${state_file}"
  tree="$(GIT_INDEX_FILE="$tmp_index" git write-tree)"
  rm -f "$tmp_index"

  report_dropped_workflow_files

  if [[ "$tree" == "$(git rev-parse 'HEAD^{tree}')" ]]; then
    echo "[info] nothing to apply"
    MERGE_TYPE="none"
    finish "git squash (nothing to apply)"
  fi

  new_commit="$(git commit-tree "$tree" -p HEAD \
    -m "Sync upstream ${UPSTREAM_REPO}@${UPSTREAM_BRANCH} (squashed; workflow definitions kept local)")"
  if git diff --quiet HEAD "$new_commit" -- . ":(exclude)${state_file}"; then
    SYNCED="false"
  else
    SYNCED="true"
  fi
  git reset -q --hard "$new_commit"
  MERGE_TYPE="merge"
  push_head "$push_token"
  finish "git squash + push"
}

git_fallback_sync() {
  local premerge push_token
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

  if [[ -z "${SYNC_TOKEN:-}" ]]; then
    squash_sync "$push_token"
    return
  fi

  if ! git merge --no-edit --no-ff "refs/remotes/sync-upstream/${UPSTREAM_BRANCH}"; then
    resolve_workflow_conflicts_as_ours || exit 1
    git commit -q --no-verify -m "Merge upstream ${UPSTREAM_REPO}@${UPSTREAM_BRANCH} (workflow conflicts kept local)" || true
  fi

  if [[ "$(git rev-parse HEAD)" == "$premerge" ]]; then
    echo "[info] nothing to apply"
    MERGE_TYPE="none"
    finish "git (nothing to apply)"
  fi

  MERGE_TYPE="merge"
  push_head "$push_token"
  SYNCED="true"
  finish "git merge + push"
}

try_api_sync || git_fallback_sync
