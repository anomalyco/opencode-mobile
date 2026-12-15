#!/usr/bin/env bash
# notes.sh <platform> <previous tag or empty> <release commit>
set -euo pipefail

platform=$1
previous=$2
sha=$3

echo "## What's Changed"
if [ -n "$previous" ]; then
  echo
  echo "Since [$previous](https://github.com/$GITHUB_REPOSITORY/releases/tag/$previous):"
fi
echo

changes=$(git log --reverse --format='%h%x09%an%x09%s' "${previous:+$previous..}$sha" -- "$platform/")
if [ -z "$changes" ]; then
  echo "Build-only release. No changes under \`$platform/\`."
  exit 0
fi

# Squash merges end in the PR number. Keep GitHub's title, attribution and link.
while IFS=$'\t' read -r commit author subject; do
  if [[ "$subject" =~ \ \(#([0-9]+)\)$ ]]; then
    gh api "repos/$GITHUB_REPOSITORY/pulls/${BASH_REMATCH[1]}" \
      --jq '"* \(.title) by @\(.user.login) in \(.html_url)"'
  else
    echo "* $subject by $author ($commit)"
  fi
done <<< "$changes"
