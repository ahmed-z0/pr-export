#!/usr/bin/env bash
set -euo pipefail

# pr_export.sh
# Create a single Markdown file with:
#  - the full diff of a PR
#  - all unresolved review comments (review threads) for that PR,
#    each with a code snippet showing the commented region ±5 lines.
#
# Usage:
#   ./pr_export.sh <PR number | PR URL> [-R owner/repo]
#
# Examples:
#   ./pr_export.sh 123
#   ./pr_export.sh 123 -R owner/repo
#   ./pr_export.sh https://github.com/owner/repo/pull/123

if ! command -v gh >/dev/null 2>&1; then
  echo "error: gh CLI not found. Install from https://cli.github.com/." >&2
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "error: jq not found. Install jq." >&2
  exit 1
fi
if ! command -v base64 >/dev/null 2>&1; then
  echo "error: base64 not found." >&2
  exit 1
fi
if ! command -v awk >/dev/null 2>&1; then
  echo "error: awk not found." >&2
  exit 1
fi

PR_REF=""
REPO_FLAG=()

# Parse args (supports -R/--repo)
while [[ $# -gt 0 ]]; do
  case "$1" in
    -R|--repo)
      [[ $# -ge 2 ]] || { echo "error: -R/--repo requires owner/repo"; exit 1; }
      REPO_FLAG=(-R "$2")
      shift 2
      ;;
    -*)
      echo "error: unknown flag: $1" >&2
      exit 1
      ;;
    *)
      if [[ -z "${PR_REF:-}" ]]; then
        PR_REF="$1"; shift
      else
        echo "error: unexpected arg: $1" >&2
        exit 1
      fi
      ;;
  esac
done

if [[ -z "${PR_REF:-}" ]]; then
  echo "usage: $0 <PR number | PR URL> [-R owner/repo]" >&2
  exit 1
fi

# Normalize to PR number and repo
PR_NUM="$(gh pr view "${REPO_FLAG[@]}" "$PR_REF" --json number -q .number)"
OWNER="$(gh repo view "${REPO_FLAG[@]}" --json owner -q .owner.login)"
REPO_NAME="$(gh repo view "${REPO_FLAG[@]}" --json name -q .name)"

# Read PR metadata with tab-separated fields to preserve spaces in title
IFS=$'\t' read -r PR_TITLE PR_URL PR_AUTHOR PR_CREATED PR_HEAD PR_BASE < <(
  gh pr view "${REPO_FLAG[@]}" "$PR_NUM" \
    --json title,url,author,createdAt,headRefName,baseRefName \
    -q '[.title,.url,.author.login,.createdAt,.headRefName,.baseRefName] | @tsv' || true
)

OUT_FILE="pr-${PR_NUM}.md"
: > "$OUT_FILE"

# Header
  {
    echo "# PR #$PR_NUM — ${PR_TITLE:-"(title unavailable)"}"
    [[ -n "${PR_URL:-}" ]]    && echo "- URL: ${PR_URL}"
    [[ -n "${PR_AUTHOR:-}" ]] && echo "- Author: @${PR_AUTHOR}"
    [[ -n "${PR_CREATED:-}" ]]&& echo "- Created: ${PR_CREATED}"
    if [[ -n "${PR_HEAD:-}" || -n "${PR_BASE:-}" ]]; then
      if [[ -n "${PR_HEAD:-}" && -n "${PR_BASE:-}" ]]; then
        echo "- Branch: ${PR_HEAD} -> ${PR_BASE}"
      elif [[ -n "${PR_HEAD:-}" ]]; then
        echo "- Branch: ${PR_HEAD}"
      else
        echo "- Base: ${PR_BASE}"
      fi
    fi
    echo
  } >> "$OUT_FILE"

# Full diff
{
  echo "## Full Diff"
  echo
  echo '```diff'
  gh pr diff "${REPO_FLAG[@]}" "$PR_NUM" --color never
  echo '```'
  echo
} >> "$OUT_FILE"

# ---------- Unresolved review threads (+-5 lines of context per comment) ----------

echo "## Unresolved Review Comments" >> "$OUT_FILE"
echo >> "$OUT_FILE"

# Cache fetched file contents by (sha:path)
declare -A CACHE_PATHS
CACHE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pr_export_cache.XXXXXX")"
cleanup() { rm -rf "$CACHE_DIR"; }
trap cleanup EXIT

fetch_file_at_ref() {
  # args: <sha> <path>
  local sha="$1" path="$2"
  local key="${sha}:${path}"
  if [[ -n "${CACHE_PATHS[$key]+x}" ]]; then
    printf '%s' "${CACHE_PATHS[$key]}"
    return 0
  fi

  local out="$CACHE_DIR/$(echo -n "$sha-$path" | tr '/ ' '__')"
  # Resolve blob sha for this path at the commit
  local meta
  meta="$(gh api "repos/$OWNER/$REPO_NAME/contents/$path" -f ref="$sha" 2>/dev/null || true)"
  if [[ -z "$meta" ]]; then
    echo ""
    return 1
  fi

  local blob_sha encoding content
  blob_sha="$(jq -r '.sha // empty' <<< "$meta")"
  encoding="$(jq -r '.encoding // empty' <<< "$meta")"
  content="$(jq -r '.content // empty' <<< "$meta" | tr -d '\n')"

  if [[ -n "$content" && "$encoding" == "base64" ]]; then
    printf '%s' "$content" | base64 -d > "$out" 2>/dev/null || true
  elif [[ -n "$blob_sha" ]]; then
    # Fallback for large files: git blobs
    local blob
    blob="$(gh api "repos/$OWNER/$REPO_NAME/git/blobs/$blob_sha" 2>/dev/null || true)"
    local bcontent
    bcontent="$(jq -r '.content // empty' <<< "$blob" | tr -d '\n')"
    if [[ -n "$bcontent" ]]; then
      printf '%s' "$bcontent" | base64 -d > "$out" 2>/dev/null || true
    fi
  fi

  if [[ -s "$out" ]]; then
    CACHE_PATHS[$key]="$out"
    printf '%s' "$out"
    return 0
  fi

  echo ""
  return 1
}

# Get all review threads for the PR via GraphQL and filter unresolved
# Normalize the shape to match REST-like fields used below
THREADS_JSON="$(
  gh api graphql \
    -f query='query($owner:String!, $name:String!, $number:Int!){
      repository(owner:$owner,name:$name){
        pullRequest(number:$number){
          reviewThreads(first:100){
            nodes{
              isResolved
              isOutdated
              path
              comments(first:100){
                nodes{
                  author{ login }
                  createdAt
                  url
                  bodyText
                  diffHunk
                  line
                  startLine
                  originalLine
                  originalStartLine
                  commit{ oid }
                  originalCommit{ oid }
                }
              }
            }
          }
        }
      }
    }' \
    -f owner="$OWNER" -f name="$REPO_NAME" -F number="$PR_NUM" 2>/dev/null \
    | jq -r '.data.repository.pullRequest.reviewThreads.nodes
      | map(select(.isResolved == false))
      | map({
          path: .path,
          is_outdated: .isOutdated,
          comments: (.comments.nodes | map({
            user: { login: (.author.login // "ghost") },
            created_at: .createdAt,
            html_url: .url,
            body: .bodyText,
            side: null,
            start_side: null,
            commit_id: (.commit.oid // ""),
            original_commit_id: (.originalCommit.oid // ""),
            line: .line,
            start_line: .startLine,
            original_line: .originalLine,
            original_start_line: .originalStartLine,
            diff_hunk: .diffHunk
          }))
        })'
    )"

THREAD_COUNT="$(jq 'length' <<< "$THREADS_JSON")"

if [[ "$THREAD_COUNT" -eq 0 ]]; then
  echo "_No unresolved review threads found._" >> "$OUT_FILE"
  echo >> "$OUT_FILE"
  echo "✅ Wrote ${OUT_FILE}"
  exit 0
fi

# Iterate threads
for i in $(seq 0 $((THREAD_COUNT - 1))); do
  THREAD="$(jq ".[$i]" <<< "$THREADS_JSON")"
  T_PATH="$(jq -r '.path // "(no file)"' <<< "$THREAD")"
  T_OUTDATED="$(jq -r '.is_outdated' <<< "$THREAD")"

  {
    echo "### ${T_PATH}"
    [[ "$T_OUTDATED" == "true" ]] && echo "_(thread contains outdated context)_"
    echo
  } >> "$OUT_FILE"

  # Iterate comments in thread
  jq -c '.comments[]' <<< "$THREAD" | while read -r C; do
    AUTHOR="$(jq -r '.user.login // "ghost"' <<< "$C")"
    CREATED="$(jq -r '.created_at // ""' <<< "$C")"
    URL="$(jq -r '.html_url // ""' <<< "$C")"
    BODY="$(jq -r '.body // ""' <<< "$C")"

    SIDE="$(jq -r '.side // empty' <<< "$C")"
    START_SIDE="$(jq -r '.start_side // empty' <<< "$C")"
    COMMIT_ID="$(jq -r '.commit_id // empty' <<< "$C")"
    ORIGINAL_COMMIT_ID="$(jq -r '.original_commit_id // empty' <<< "$C")"

    LINE="$(jq -r '.line // empty' <<< "$C")"
    START_LINE="$(jq -r '.start_line // empty' <<< "$C")"
    ORIG_LINE="$(jq -r '.original_line // empty' <<< "$C")"
    ORIG_START_LINE="$(jq -r '.original_start_line // empty' <<< "$C")"

    DIFF_HUNK="$(jq -r '.diff_hunk // ""' <<< "$C")"

    # Decide side/commit + effective range
    EFF_SIDE="${SIDE:-$START_SIDE}"
    [[ -z "$EFF_SIDE" ]] && EFF_SIDE="RIGHT"

    # Prefer explicit range (start_line..line). If absent, fall back to original_*.
    if [[ -n "$START_LINE" && -n "$LINE" ]]; then
      S="$START_LINE"; E="$LINE"
    elif [[ -n "$LINE" ]]; then
      S="$LINE"; E="$LINE"
    elif [[ -n "$ORIG_START_LINE" && -n "$ORIG_LINE" ]]; then
      S="$ORIG_START_LINE"; E="$ORIG_LINE"
    elif [[ -n "$ORIG_LINE" ]]; then
      S="$ORIG_LINE"; E="$ORIG_LINE"
    else
      S=""; E=""
    fi

    if [[ "$EFF_SIDE" == "LEFT" ]]; then
      REF_SHA="${ORIGINAL_COMMIT_ID:-$COMMIT_ID}"
    else
      REF_SHA="${COMMIT_ID:-$ORIGINAL_COMMIT_ID}"
    fi

    # Comment header
    {
      echo "- **@${AUTHOR}** — ${CREATED} — [Permalink](${URL})"
      [[ -n "$BODY" ]] && { echo; echo "$BODY"; echo; }
      echo
    } >> "$OUT_FILE"

    # Always show the diff hunk for the comment (no file content)
    {
      echo '```diff'
      echo "$DIFF_HUNK"
      echo '```'
      echo
    } >> "$OUT_FILE"
  done

  echo '---' >> "$OUT_FILE"
  echo >> "$OUT_FILE"
done

echo "✅ Wrote ${OUT_FILE}"
