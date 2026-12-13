#!/bin/sh
#
# Changelog generator.
#
# Usage:
#   sh .github/scripts/changelog.sh > CHANGELOG.md

set -eu

repo="https://github.com/Snehil-Shah/ex_fuzz"

# Prints a section titled $1 with the list items $2.
section() {
  if [ -n "$2" ]; then
    printf '\n### %s\n\n%s' "$1" "$2"
  fi
}

# `vX.Y.Z` tags, newest first.
tags=$(git tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true)

echo "# Changelog"

for tag in $tags; do
  previous=$(printf '%s\n' "$tags" | awk -v tag="$tag" 'found { print; exit } $0 == tag { found = 1 }')
  date=$(git for-each-ref --format='%(creatordate:short)' "refs/tags/$tag")
  printf '\n## %s (%s)\n' "$tag" "$date"

  # An annotated tag's message.
  if [ "$(git cat-file -t "$tag")" = tag ]; then
    printf '\n%s\n' "$(git tag --list --format='%(contents:subject)%0a%0a%(contents:body)' "$tag")"
  fi

  breaking="" enhancements="" fixes="" performance=""

  for commit in $(git rev-list --reverse "${previous:+$previous..}$tag"); do
    subject=$(git log -1 --format=%s "$commit")
    type=$(printf '%s' "$subject" | sed -nE 's/^([a-z]+)(\([^)]*\))?!?: .+/\1/p')
    [ -n "$type" ] || continue

    description=$(printf '%s' "$subject" | sed -E -e 's/^[a-z]+(\([^)]*\))?!?: //' -e 's/ \(#[0-9]+\)$//')
    item="  * $(printf '%s' "$description" | awk '{ print toupper(substr($0, 1, 1)) substr($0, 2) }')
"

    if printf '%s' "$subject" | grep -qE '^[a-z]+(\([^)]*\))?!: '; then
      breaking="$breaking$item"
    else
      case $type in
        feat) enhancements="$enhancements$item" ;;
        fix) fixes="$fixes$item" ;;
        perf) performance="$performance$item" ;;
      esac
    fi
  done

  section "Breaking changes" "$breaking"
  section "Enhancements" "$enhancements"
  section "Bug fixes" "$fixes"
  section "Performance" "$performance"

  # The first release has no previous tag to compare against.
  if [ -n "$previous" ]; then
    printf '\n**Full Changelog**: %s/compare/%s...%s\n' "$repo" "$previous" "$tag"
  else
    printf '\n**Full Changelog**: %s/commits/%s\n' "$repo" "$tag"
  fi
done
