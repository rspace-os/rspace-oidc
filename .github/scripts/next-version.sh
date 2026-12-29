#!/usr/bin/env bash
set -euo pipefail

release='^v[0-9]+\.[0-9]+\.[0-9]+$'
version=$(git tag --points-at HEAD | grep -E "$release" | sort -V | tail -1 || true)
last=$(git tag -l | grep -E "$release" | sort -V | tail -1 || true)

if [[ -n $last && $last != "$version" ]] && git merge-base --is-ancestor HEAD "$last"; then
  printf 'this commit is already part of %s\n' "$last" >&2
  exit 1
fi

if [[ -z $version ]]; then
  if [[ -z $last ]]; then
    version=v1.0.0
  else
    IFS=. read -r major minor patch <<<"${last#v}"
    messages=$(git log --format=%B "$last..HEAD")
    if [[ $messages == *'[major]'* ]]; then
      version="v$((major + 1)).0.0"
    elif [[ $messages == *'[minor]'* ]]; then
      version="v$major.$((minor + 1)).0"
    else
      version="v$major.$minor.$((patch + 1))"
    fi
  fi
fi

version=${version#v}
printf 'version=%s\n' "$version"
printf 'minor=%s\n' "${version%.*}"
