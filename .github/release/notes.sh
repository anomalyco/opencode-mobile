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

changes=$(git log --reverse --format='%h%x09%an%x09%ae%x09%s' "${previous:+$previous..}$sha" -- "$platform/")
if [ -z "$changes" ]; then
  echo "Build-only release. No changes under \`$platform/\`."
  exit 0
fi

# Squash merges end in the PR number and carry the author's GitHub noreply address, which
# gives GitHub's title, attribution and link without calling the API.
while IFS=$'\t' read -r commit name email subject; do
  author=$name
  if [[ "$email" =~ ^([0-9]+\+)?([^@]+)@users\.noreply\.github\.com$ ]]; then
    author="@${BASH_REMATCH[2]}"
  fi
  if [[ "$subject" =~ ^(.*)\ \(#([0-9]+)\)$ ]]; then
    echo "* ${BASH_REMATCH[1]} by $author in https://github.com/$GITHUB_REPOSITORY/pull/${BASH_REMATCH[2]}"
  else
    echo "* $subject by $author ($commit)"
  fi
done <<< "$changes"
