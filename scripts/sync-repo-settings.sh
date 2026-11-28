#!/usr/bin/env bash
# Synchronize merge policy, standard labels, production environments, and rulesets via gh.
# Usage: scripts/sync-repo-settings.sh [--dry-run] [--apply-rulesets-private] [owner/repo ...]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RULESET_TEMPLATE="$SCRIPT_DIR/ruleset-default-branch.json"

SERVICE_REPOS=(
    "grahov/auth-server"
    "ldslab/portal-bff"
    "ldslab/team-backend"
    "ldslab/student-backend"
    "ldslab/ai-backend"
    "ldslab/status-monitor"
    "ldslab/team-ng"
    "ldslab/studcab-ng"
)

LIBRARY_REPOS=(
    "ldslab/platform-contracts"
    "ldslab/platform-messaging"
    "ldslab/studlife-core"
)

PUBLIC_REPOS=(
    "ldslab/deploy-kit"
    "ldslab/.github"
)

LABELS=(
    "breaking|b60205|Изменение, требующее координации или мажорного релиза"
    "db-migration|d93f0b|Содержит миграцию БД, требующую обратной совместимости с резервом"
    "hotfix|e11d48|Срочное исправление для продакшена"
    "prod-verify|0e8a16|Требует проверки поведения на продакшене после переключения"
    "release:minor|1d76db|Повысить minor-версию в следующем релизе"
    "release:patch|5319e7|Повысить patch-версию в следующем релизе"
)

DRY_RUN=false
APPLY_RULESETS_PRIVATE=false
TARGET_REPOS=()

usage() {
    cat <<'EOF'
Usage: scripts/sync-repo-settings.sh [--dry-run] [--apply-rulesets-private] [owner/repo ...]

Options:
  --dry-run                 Print planned changes without calling write endpoints
  --apply-rulesets-private  Also apply default-branch ruleset to private repos (requires Pro/Team)
  -h, --help                Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --apply-rulesets-private)
            APPLY_RULESETS_PRIVATE=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            printf 'Unknown option: %s\n' "$1" >&2
            exit 1
            ;;
        *)
            TARGET_REPOS+=("$1")
            shift
            ;;
    esac
done

if ! command -v gh >/dev/null 2>&1; then
    printf 'gh CLI is required\n' >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    printf 'python3 is required\n' >&2
    exit 1
fi

if [[ ! -f "$RULESET_TEMPLATE" ]]; then
    printf 'Missing ruleset template: %s\n' "$RULESET_TEMPLATE" >&2
    exit 1
fi

if [[ ${#TARGET_REPOS[@]} -eq 0 ]]; then
    TARGET_REPOS=("${SERVICE_REPOS[@]}" "${LIBRARY_REPOS[@]}" "${PUBLIC_REPOS[@]}")
fi

is_service_repo() {
    local candidate="$1"
    local r
    for r in "${SERVICE_REPOS[@]}"; do
        if [[ "$r" == "$candidate" ]]; then
            return 0
        fi
    done
    return 1
}

sync_merge_policy() {
    local repo="$1"
    if [[ "$DRY_RUN" == "true" ]]; then
        printf '  [dry-run] PATCH repos/%s (squash-only, PR_TITLE/PR_BODY, delete_branch_on_merge, allow_update_branch)\n' "$repo"
        return 0
    fi
    gh api --method PATCH "repos/$repo" \
        -F allow_squash_merge=true \
        -F allow_merge_commit=false \
        -F allow_rebase_merge=false \
        -f squash_merge_commit_title=PR_TITLE \
        -f squash_merge_commit_message=PR_BODY \
        -F delete_branch_on_merge=true \
        -F allow_update_branch=true >/dev/null
    printf '  ok  merge policy\n'
}

sync_labels() {
    local repo="$1"
    local entry name color desc
    for entry in "${LABELS[@]}"; do
        IFS='|' read -r name color desc <<< "$entry"
        if [[ "$DRY_RUN" == "true" ]]; then
            printf '  [dry-run] label %s (#%s)\n' "$name" "$color"
        else
            gh label create "$name" --repo "$repo" --color "$color" --description "$desc" --force >/dev/null
        fi
    done
    if [[ "$DRY_RUN" != "true" ]]; then
        printf '  ok  labels (%d)\n' "${#LABELS[@]}"
    fi
}

sync_environment() {
    local repo="$1"
    if [[ "$DRY_RUN" == "true" ]]; then
        printf '  [dry-run] PUT repos/%s/environments/production\n' "$repo"
        return 0
    fi
    gh api --method PUT "repos/$repo/environments/production" >/dev/null
    printf '  ok  environment: production\n'
}

build_ruleset_payload() {
    local repo="$1"
    python3 - "$RULESET_TEMPLATE" "$repo" <<'PY'
import json
import sys

template_path, repo = sys.argv[1:3]
with open(template_path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

if repo == "ldslab/deploy-kit":
    data["rules"].append({
        "type": "required_status_checks",
        "parameters": {
            "strict_required_status_checks_policy": False,
            "do_not_enforce_on_create": False,
            "required_status_checks": [
                {"context": "shellcheck + profile matrix"}
            ],
        },
    })

print(json.dumps(data))
PY
}

sync_ruleset() {
    local repo="$1"
    local visibility="$2"
    if [[ "$visibility" != "public" && "$APPLY_RULESETS_PRIVATE" != "true" ]]; then
        printf '  skip ruleset (private repo on Free plan; pass --apply-rulesets-private to enforce)\n'
        return 0
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        printf '  [dry-run] upsert ruleset "Protect default branch" on %s\n' "$repo"
        return 0
    fi

    local payload existing_id
    payload="$(build_ruleset_payload "$repo")"
    existing_id="$(gh api "repos/$repo/rulesets" --jq '.[] | select(.name == "Protect default branch") | .id' | head -n 1 || true)"

    if [[ -n "$existing_id" ]]; then
        printf '%s\n' "$payload" | gh api --method PUT "repos/$repo/rulesets/$existing_id" --input - >/dev/null
        printf '  ok  ruleset updated (id=%s)\n' "$existing_id"
    else
        printf '%s\n' "$payload" | gh api --method POST "repos/$repo/rulesets" --input - >/dev/null
        printf '  ok  ruleset created\n'
    fi
}

for repo in "${TARGET_REPOS[@]}"; do
    printf '=== %s ===\n' "$repo"
    visibility="$(gh api "repos/$repo" --jq '.visibility')"
    sync_merge_policy "$repo"
    sync_labels "$repo"
    if is_service_repo "$repo"; then
        sync_environment "$repo"
    fi
    sync_ruleset "$repo" "$visibility"
done
