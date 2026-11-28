#!/usr/bin/env bash
# Cut a SemVer release tag and GitHub Release from the default branch (triggers production deploy).
# Usage: scripts/cut-release.sh [--version vX.Y.Z] [--dry-run] [--yes] [--notes-file PATH]
set -euo pipefail

VERSION_OVERRIDE=""
DRY_RUN=false
AUTO_YES=false
NOTES_FILE=""

usage() {
    cat <<'EOF'
Usage: scripts/cut-release.sh [--version vX.Y.Z] [--dry-run] [--yes] [--notes-file PATH]

Options:
  --version vX.Y.Z   Explicit SemVer tag instead of calculating from Conventional Commits
  --dry-run          Print commits and calculated version without creating the release
  --yes              Create the GitHub Release without interactive confirmation
  --notes-file PATH  Use custom release notes file instead of --generate-notes
  -h, --help         Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            if [[ $# -lt 2 ]]; then
                printf '--version requires a value\n' >&2
                exit 1
            fi
            VERSION_OVERRIDE="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --yes)
            AUTO_YES=true
            shift
            ;;
        --notes-file)
            if [[ $# -lt 2 ]]; then
                printf '--notes-file requires a value\n' >&2
                exit 1
            fi
            NOTES_FILE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            exit 1
            ;;
    esac
done

if ! command -v gh >/dev/null 2>&1; then
    printf 'gh CLI is required\n' >&2
    exit 1
fi

if [[ -n "$(git status --porcelain)" ]]; then
    printf 'error: working tree is not clean; commit or stash changes first\n' >&2
    exit 1
fi

default_branch="$(gh repo view --json defaultBranchRef --jq '.defaultBranchRef.name')"
current_branch="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
if [[ "$current_branch" != "$default_branch" ]]; then
    printf 'error: releases must be cut from %s (current: %s)\n' "$default_branch" "${current_branch:-detached}" >&2
    exit 1
fi

git fetch origin "$default_branch" --tags >/dev/null
local_sha="$(git rev-parse HEAD)"
remote_sha="$(git rev-parse "origin/$default_branch")"
if [[ "$local_sha" != "$remote_sha" ]]; then
    printf 'error: local %s (%s) differs from origin/%s (%s)\n' \
        "$default_branch" "${local_sha:0:8}" "$default_branch" "${remote_sha:0:8}" >&2
    exit 1
fi

latest_tag="$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -n 1 || true)"
if [[ -n "$latest_tag" ]]; then
    range="${latest_tag}..HEAD"
    commit_count="$(git rev-list --count "$range")"
    if [[ "$commit_count" -eq 0 ]]; then
        printf 'No new commits since %s\n' "$latest_tag"
        exit 0
    fi
else
    latest_tag="v0.0.0"
    range="HEAD"
fi

compute_next_version() {
    local base_tag="$1"
    local log_range="$2"
    local clean="${base_tag#v}"
    local major minor patch bump="patch"
    local breaking_re='^[a-z]+(\([^)]+\))?!:'
    local feat_re='^feat(\([^)]+\))?:'
    IFS='.' read -r major minor patch <<< "$clean"

    while IFS= read -r subject; do
        [[ -z "$subject" ]] && continue
        if [[ "$subject" =~ $breaking_re ]]; then
            bump="major"
            break
        elif [[ "$subject" =~ $feat_re ]]; then
            bump="minor"
        fi
    done < <(git log --no-merges --format=%s "$log_range")

    if [[ "$bump" != "major" ]] && git log --no-merges --format=%b "$log_range" | grep -q '^BREAKING CHANGE:'; then
        bump="major"
    fi

    case "$bump" in
        major)
            major=$((major + 1))
            minor=0
            patch=0
            ;;
        minor)
            minor=$((minor + 1))
            patch=0
            ;;
        patch)
            patch=$((patch + 1))
            ;;
    esac
    printf 'v%d.%d.%d' "$major" "$minor" "$patch"
}

if [[ -n "$VERSION_OVERRIDE" ]]; then
    if ! [[ "$VERSION_OVERRIDE" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'error: version "%s" must match vX.Y.Z\n' "$VERSION_OVERRIDE" >&2
        exit 1
    fi
    next_version="$VERSION_OVERRIDE"
else
    next_version="$(compute_next_version "$latest_tag" "$range")"
fi

printf 'Previous tag: %s\n' "$latest_tag"
printf 'Next version: %s (target: %s @ %s)\n' "$next_version" "$default_branch" "${remote_sha:0:8}"
printf 'Changes:\n'
git log --oneline "$range"

if [[ "$DRY_RUN" == "true" ]]; then
    printf '[dry-run] gh release create %s --target %s --title %s\n' "$next_version" "$default_branch" "$next_version"
    exit 0
fi

if [[ "$AUTO_YES" != "true" ]]; then
    printf 'Publish GitHub Release %s and trigger production deploy? [y/N] ' "$next_version"
    read -r answer
    case "$answer" in
        y|Y|yes|YES) ;;
        *)
            printf 'Aborted.\n'
            exit 0
            ;;
    esac
fi

if [[ -n "$NOTES_FILE" ]]; then
    gh release create "$next_version" --target "$default_branch" --title "$next_version" --notes-file "$NOTES_FILE"
else
    gh release create "$next_version" --target "$default_branch" --title "$next_version" --generate-notes
fi
