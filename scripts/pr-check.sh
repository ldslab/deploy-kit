#!/usr/bin/env bash
# Validate branch name, Conventional Commits messages, and optional PR title locally.
# Usage: scripts/pr-check.sh [--title "..."] [--install-hook]
set -euo pipefail

BRANCH_REGEX='^(feat|fix|perf|refactor|test|docs|build|ci|chore|ops)/[a-z0-9][a-z0-9._-]*$'
COMMIT_REGEX='^(feat|fix|perf|refactor|test|docs|build|ci|chore|ops)(\([a-z0-9._-]+\))?!?: .{3,72}$'

PR_TITLE=""
INSTALL_HOOK=false

usage() {
    cat <<'EOF'
Usage: scripts/pr-check.sh [--title "type(scope): summary"] [--install-hook]

Options:
  --title TITLE    Validate a pull request title in addition to branch and commits
  --install-hook   Install a local .git/hooks/pre-push check in the current repository
  -h, --help       Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --title)
            if [[ $# -lt 2 ]]; then
                printf '--title requires a value\n' >&2
                exit 1
            fi
            PR_TITLE="$2"
            shift 2
            ;;
        --install-hook)
            INSTALL_HOOK=true
            shift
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

install_pre_push_hook() {
    local git_dir hook_path
    git_dir="$(git rev-parse --git-dir)"
    hook_path="$git_dir/hooks/pre-push"
    cat > "$hook_path" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail

BRANCH_REGEX='^(feat|fix|perf|refactor|test|docs|build|ci|chore|ops)/[a-z0-9][a-z0-9._-]*$'
COMMIT_REGEX='^(feat|fix|perf|refactor|test|docs|build|ci|chore|ops)(\([a-z0-9._-]+\))?!?: .{3,72}$'
ZERO_SHA='0000000000000000000000000000000000000000'

while read -r local_ref local_sha remote_ref _remote_sha; do
    if [[ "$local_sha" == "$ZERO_SHA" ]]; then
        continue
    fi
    branch="${remote_ref#refs/heads/}"
    if [[ "$remote_ref" == "refs/heads/master" || "$remote_ref" == "refs/heads/main" ]]; then
        printf 'error: direct push to %s is forbidden; open a pull request instead.\n' "$branch" >&2
        exit 1
    fi
    if [[ "$remote_ref" == refs/heads/* ]] && ! [[ "$branch" =~ $BRANCH_REGEX ]]; then
        printf 'error: branch "%s" must match %s\n' "$branch" "$BRANCH_REGEX" >&2
        exit 1
    fi
    base_ref="origin/master"
    if ! git rev-parse --verify "$base_ref" >/dev/null 2>&1; then
        base_ref="origin/main"
    fi
    if git rev-parse --verify "$base_ref" >/dev/null 2>&1; then
        while IFS= read -r subject; do
            if [[ -n "$subject" ]] && ! [[ "$subject" =~ $COMMIT_REGEX ]]; then
                printf 'error: commit subject "%s" does not match Conventional Commits\n' "$subject" >&2
                exit 1
            fi
        done < <(git log --no-merges --format=%s "${base_ref}..${local_sha}")
    fi
done
HOOK
    chmod +x "$hook_path"
    printf 'Installed pre-push hook at %s\n' "$hook_path"
}

if [[ "$INSTALL_HOOK" == "true" ]]; then
    install_pre_push_hook
    exit 0
fi

branch="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
if [[ -z "$branch" ]]; then
    printf 'error: detached HEAD; check out a feature branch first\n' >&2
    exit 1
fi

if [[ "$branch" == "master" || "$branch" == "main" ]]; then
    printf 'error: working directly on %s is disallowed; create a topic branch\n' "$branch" >&2
    exit 1
fi

if ! [[ "$branch" =~ $BRANCH_REGEX ]]; then
    printf 'error: branch "%s" must match %s\n' "$branch" "$BRANCH_REGEX" >&2
    exit 1
fi
printf 'ok  branch: %s\n' "$branch"

if [[ -n "$PR_TITLE" ]]; then
    if ! [[ "$PR_TITLE" =~ $COMMIT_REGEX ]] || [[ "$PR_TITLE" == *. ]]; then
        printf 'error: PR title "%s" must be Conventional Commits without trailing period\n' "$PR_TITLE" >&2
        exit 1
    fi
    printf 'ok  PR title: %s\n' "$PR_TITLE"
fi

base_ref=""
if git rev-parse --verify origin/master >/dev/null 2>&1; then
    base_ref="origin/master"
elif git rev-parse --verify origin/main >/dev/null 2>&1; then
    base_ref="origin/main"
fi

if [[ -n "$base_ref" ]]; then
    commit_count=0
    while IFS= read -r subject; do
        [[ -z "$subject" ]] && continue
        commit_count=$((commit_count + 1))
        if ! [[ "$subject" =~ $COMMIT_REGEX ]] || [[ "$subject" == *. ]]; then
            printf 'error: commit "%s" does not match Conventional Commits\n' "$subject" >&2
            exit 1
        fi
    done < <(git log --no-merges --format=%s "${base_ref}..HEAD")
    printf 'ok  commits checked against %s: %d\n' "$base_ref" "$commit_count"
fi
