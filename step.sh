#!/bin/bash
set -eo pipefail

red=$'\e[31m'
yellow=$'\e[33m'
green=$'\e[32m'
reset=$'\e[0m'

# Can be overridden for tests or GitHub Enterprise.
api_url="${GITHUB_API_URL:-https://api.github.com}"

fail() {
  echo "${red}Error:${reset} $1"
  exit 1
}

warn() {
  echo "${yellow}Warning:${reset} $1"
}

check_empty() {
  if [[ -z "$1" ]]; then
    fail "$2 is required but not provided."
  fi
}

# Check mandatory inputs
check_empty "$from_branch" "From Branch"
check_empty "$to_branch" "To Branch"
check_empty "$pr_title" "Pull Request Title"
check_empty "$pr_body" "Pull Request Body"
check_empty "$github_token" "GitHub Token"
check_empty "$repo_name" "Repository Name"

is_draft="${is_draft:-false}"
if [[ "$is_draft" != "true" && "$is_draft" != "false" ]]; then
  fail "Draft must be \"true\" or \"false\", got \"$is_draft\"."
fi

response_file=$(mktemp)
trap 'rm -f "$response_file"' EXIT

# Calls the GitHub API and sets $status and $response.
github_api() {
  local method="$1" path="$2" data="${3:-}"
  local args=(-sS -X "$method" -o "$response_file" -w '%{http_code}'
    -H "Authorization: token $github_token"
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n "$data" ]]; then
    args+=(-H "Content-Type: application/json" --data-binary "$data")
  fi
  status=$(curl "${args[@]}" "$api_url$path") || status="000"
  response=$(cat "$response_file")
}

# Adds the requested labels that exist in the repo; never fails the step.
add_labels() {
  local requested repo_labels page count to_add missing

  requested=$(jq -cn --arg s "$labels" \
    '$s | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | unique_by(ascii_downcase)')
  if [[ $(jq 'length' <<<"$requested") -eq 0 ]]; then
    return
  fi

  repo_labels="[]"
  page=1
  while true; do
    github_api GET "/repos/$repo_name/labels?per_page=100&page=$page"
    if [[ "$status" != "200" ]]; then
      warn "Could not read the labels of $repo_name (HTTP $status), so no labels were added: $response"
      return
    fi
    repo_labels=$(jq -c --argjson acc "$repo_labels" '$acc + map(.name)' <<<"$response")
    count=$(jq 'length' <<<"$response")
    if [[ "$count" -lt 100 ]]; then
      break
    fi
    page=$((page + 1))
  done

  # GitHub label names ignore case; use the repo's own spelling.
  to_add=$(jq -cn --argjson want "$requested" --argjson have "$repo_labels" \
    '[$want[] | ascii_downcase as $w | $have[] | select(ascii_downcase == $w)] | unique')
  missing=$(jq -r -n --argjson want "$requested" --argjson have "$repo_labels" \
    '($have | map(ascii_downcase)) as $h | [$want[] | select(ascii_downcase as $w | $h | index([$w]) == null)] | join(", ")')

  if [[ -n "$missing" ]]; then
    warn "These labels don't exist in $repo_name and were skipped: $missing"
  fi
  if [[ $(jq 'length' <<<"$to_add") -eq 0 ]]; then
    warn "None of the requested labels exist in $repo_name, so no labels were added."
    return
  fi

  github_api POST "/repos/$repo_name/issues/$PR_NUMBER/labels" "$(jq -cn --argjson l "$to_add" '{labels: $l}')"
  if [[ "$status" != "200" ]]; then
    warn "Could not add labels to the pull request (HTTP $status): $response"
    return
  fi
  echo "${green}Labels added:${reset} $(jq -r 'join(", ")' <<<"$to_add")"
}

# Construct JSON payload
PAYLOAD=$(cat <<EOF
{
  "title": "$pr_title",
  "body": "$pr_body",
  "head": "$from_branch",
  "base": "$to_branch",
  "draft": $is_draft
}
EOF
)

github_api POST "/repos/$repo_name/pulls" "$PAYLOAD"
if [[ "$status" != "201" ]]; then
  fail "Pull request creation failed (HTTP $status): $response"
fi

PR_HTML_URL=$(jq -r '.html_url' <<<"$response")
PR_NUMBER=$(jq -r '.number' <<<"$response")
if [[ -z "$PR_HTML_URL" || "$PR_HTML_URL" == "null" ]]; then
  fail "Pull request creation failed: $response"
fi

envman add --key PR_HTML_URL --value "$PR_HTML_URL"
if [[ "$is_draft" == "true" ]]; then
  echo "${green}Draft pull request created:${reset} $PR_HTML_URL"
else
  echo "${green}Pull request created:${reset} $PR_HTML_URL"
fi

if [[ -n "$labels" ]]; then
  add_labels
fi
exit 0
