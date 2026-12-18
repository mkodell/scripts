#!/bin/bash

source "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)/.env"

FEATURE_BRANCH="$1"
FIX_VERSION="$2"
MASTER_BRANCH="${MASTER_BRANCH:-master}"

# Extracts ticket and pr number from branch name
TICKET=$(echo "$FEATURE_BRANCH" | grep -oE '^[A-Z]+-[0-9]+')
PR_NUMBER=$(gh pr list --head "$FEATURE_BRANCH" --json number -q '.[0].number')

# Gets token from cli
GITHUB_TOKEN=$(gh auth token)

### === wait for target branch to not be building ===
./scripts/github_pr_checker.sh "$FEATURE_BRANCH"

### === Check master is not building ===
./scripts/github_pr_checker.sh "$MASTER_BRANCH"

### === SYNC STEP: merge master into the feature branch if it's behind ===
echo "Checking if '$FEATURE_BRANCH' is behind '$MASTER_BRANCH'..."

BEHIND_BY=$(gh api \
  -H "Accept: application/vnd.github+json" \
  "/repos/$REPO/compare/$MASTER_BRANCH...$FEATURE_BRANCH" \
  --jq '.behind_by' 2>&1)

if ! [[ "$BEHIND_BY" =~ ^[0-9]+$ ]]; then
    echo "❌ Could not compare branches: $BEHIND_BY"
    exit 1
fi

if [[ "$BEHIND_BY" -gt 0 ]]; then
    echo "'$FEATURE_BRANCH' is $BEHIND_BY commit(s) behind '$MASTER_BRANCH'. Merging '$MASTER_BRANCH' into it..."

    SYNC_RESPONSE=$(gh api \
      -X POST \
      -H "Accept: application/vnd.github+json" \
      "/repos/$REPO/merges" \
      -f base="$FEATURE_BRANCH" \
      -f head="$MASTER_BRANCH" \
      -f commit_message="Merge branch '$MASTER_BRANCH' into $FEATURE_BRANCH" \
      2>&1)

    if echo "$SYNC_RESPONSE" | grep -q '"sha":'; then
        echo "✅ '$MASTER_BRANCH' merged into '$FEATURE_BRANCH'."
    elif echo "$SYNC_RESPONSE" | grep -qi 'conflict'; then
        echo "❌ Merge conflict merging '$MASTER_BRANCH' into '$FEATURE_BRANCH'. Resolve it locally and re-run."
        osascript -e 'display notification "Merge conflict: '"$MASTER_BRANCH"' into '"$FEATURE_BRANCH"'" with title "Github Watcher"' -e 'do shell script "afplay /System/Library/Sounds/Basso.aiff"'
        exit 1
    else
        echo "❌ Failed to merge '$MASTER_BRANCH' into '$FEATURE_BRANCH': $SYNC_RESPONSE"
        exit 1
    fi

    # Give CI a moment to pick up the new commit, then wait for the branch build
    sleep 10
    ./scripts/github_pr_checker.sh "$FEATURE_BRANCH"
    if [[ $? -ne 0 ]]; then
        echo "Checks failed on '$FEATURE_BRANCH' after merging '$MASTER_BRANCH', stopping."
        exit 1
    fi

    # Make sure master is still clear before the final merge
    ./scripts/github_pr_checker.sh "$MASTER_BRANCH"
else
    echo "'$FEATURE_BRANCH' is up to date with '$MASTER_BRANCH'."
fi

echo "Master is clear. Proceeding with merge..."

### === MERGE STEP ===
echo "Merging '$FEATURE_BRANCH' into '$BASE_BRANCH'..."

MERGE_RESPONSE=$(gh api \
  -X POST \
  -H "Accept: application/vnd.github+json" \
  "/repos/$REPO/merges" \
  -f base="$BASE_BRANCH" \
  -f head="$FEATURE_BRANCH" \
  -f commit_message="Merge pull request #$PR_NUMBER from sourcetoad/$FEATURE_BRANCH" \
  2>&1)

# Check for success
if echo "$MERGE_RESPONSE" | grep -q '"sha":'; then
    echo "✅ Merge successful."
else
    echo "❌ Merge failed: $MERGE_RESPONSE"
    exit 1
fi

osascript -e 'display notification "'"$FEATURE_BRANCH"' has been merged into '"$BASE_BRANCH"'!" with title "Github Watcher"' -e 'do shell script "afplay /System/Library/Sounds/Glass.aiff"'

sleep 10

# Run master watcher
./scripts/github_pr_checker.sh "$MASTER_BRANCH"

# Check if master watcher succeeded
if [[ $? -ne 0 ]]; then
  echo "github_pr_checker.sh failed, stopping."
  exit 1
fi

# Run Jira mover
./scripts/jira_move.sh "$TICKET" "In QA" "ReadyForQA" "$FIX_VERSION"

echo "Full process complete."
