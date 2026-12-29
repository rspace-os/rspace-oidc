#!/usr/bin/env bash
set -euo pipefail

IMAGE=${1:?usage: check-updates.sh image platform...}
shift
(($#)) || { printf 'at least one platform is required\n' >&2; exit 1; }
version=$(git tag -l | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1 || true)

if [[ -z $version ]]; then
  printf 'no release yet\n' >&2
  printf 'update=false\n'
  exit 0
fi

packages=
for platform in "$@"; do
  upgrades=$(docker run --rm --pull always --platform "$platform" --entrypoint sh "$IMAGE" -c \
    'apt-get update -qq -o APT::Update::Error-Mode=any >&2 && apt-get -s -q dist-upgrade')
  packages+=$(grep '^Inst ' <<<"$upgrades" || true)
done

version=${version#v}
printf '%s\n' "${packages:-no package updates}" >&2
printf 'update=%s\n' "$([[ -n $packages ]] && echo true || echo false)"
printf 'version=%s\n' "$version"
printf 'minor=%s\n' "${version%.*}"
printf 'date=%s\n' "$(date -u +%F)"
