#!/usr/bin/env bash

set -euo pipefail

usage() {
    printf 'Usage: %s [prefix]\n' "${0##*/}"
}

if (($# > 1)); then
    usage >&2
    exit 2
fi

if (($# == 1)) && [[ $1 == "-h" || $1 == "--help" ]]; then
    usage
    exit 0
fi

prefix="$HOME/local/llmfun"
if (($# == 1)); then
    prefix=$1
fi
if [[ -z $prefix ]]; then
    printf 'error: installation prefix must not be empty\n' >&2
    usage >&2
    exit 2
fi

source_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

if ! command -v rsync >/dev/null 2>&1; then
    printf 'error: rsync is required to install llmfun\n' >&2
    exit 1
fi
if [[ ! -x $source_root/build/llmfun ]]; then
    printf 'error: %s/build/llmfun is missing or not executable\n' "$source_root" >&2
    printf 'build it first with: dub build --config=application\n' >&2
    exit 1
fi
for resource_dir in "$source_root/llmfun/config" "$source_root/llmfun/skills"; do
    if [[ ! -d $resource_dir ]]; then
        printf 'error: required resource directory is missing: %s\n' "$resource_dir" >&2
        exit 1
    fi
done

mkdir -p -- "$prefix"
prefix="$(cd -- "$prefix" && pwd -P)"
if [[ $prefix == "$source_root" ]]; then
    printf 'error: installation prefix must differ from the source checkout\n' >&2
    exit 1
fi
mkdir -p -- "$prefix/bin" "$prefix/llmfun/config" "$prefix/llmfun/data/skills"

rsync -a -- "$source_root/build/llmfun" "$prefix/bin/"

shopt -s nullglob
shared_libraries=("$source_root"/build/*.so*)
shopt -u nullglob
if ((${#shared_libraries[@]} > 0)); then
    rsync -a -- "${shared_libraries[@]}" "$prefix/bin/"
fi

rsync -a --delete -- "$source_root/llmfun/config/" "$prefix/llmfun/config/"
rsync -a --delete -- "$source_root/llmfun/skills/" "$prefix/llmfun/data/skills/"

printf 'Installed llmfun under %s\n' "$prefix"
printf 'Add %s/bin to your PATH to run llmfun outside the source checkout.\n' "$prefix"
printf 'For packaged skills, set skillPathsSystem in your configuration to:\n'
printf '  ["@{llmfun}/../llmfun/data/skills"]\n'
