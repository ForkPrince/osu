#!/usr/bin/env bash
# Sync the latest stable upstream osu! release into this fork.
#
# For every new upstream release this script:
#   1. resolves the latest stable release from UPSTREAM_REPO;
#   2. skips it when the fork already publishes a complete release (tag + assets);
#   3. applies PATCH_FILE on top of the upstream release commit;
#   4. force-creates the version-named tag in the fork at the patched commit;
#   5. hands the tag/commit to the workflow, which builds Linux, macOS and
#      Windows assets and only then creates the GitHub release.
#
# A release is therefore never published without its downloadable builds.
set -Eeuo pipefail

: "${GH_TOKEN:?GH_TOKEN must be set}"

UPSTREAM_REPO="${UPSTREAM_REPO:-ppy/osu}"
FORK_REPO="${FORK_REPO:-ForkPrince/osu}"
FORK_CLONE_URL="${FORK_CLONE_URL:-https://github.com/${FORK_REPO}.git}"
UPSTREAM_CLONE_URL="${UPSTREAM_CLONE_URL:-https://github.com/${UPSTREAM_REPO}.git}"
PATCH_FILE="${PATCH_FILE:-patches/replay-render.patch}"
MASTER_BRANCH="${MASTER_BRANCH:-master}"
DRY_RUN="${DRY_RUN:-false}"
FORCE_RELEASE="${FORCE_RELEASE:-false}"
DISCORD_WEBHOOK_URL="${DISCORD_WEBHOOK_URL:-}"

# Assets the workflow publishes for every release. Keep this in sync with the
# build matrix in .github/workflows/sync-upstream-release.yml.
EXPECTED_ASSETS=(
  "osu-render-windows-x64.zip"
  "osu-render-linux-x64.tar.gz"
  "osu-render-macos-arm64.zip"
)

# File that only exists after the render patch has been applied successfully.
PATCH_SENTINEL="osu.Desktop/Rendering/ReplayRenderGame.cs"

RELEASE_TAG=""
RESULT_SHA=""
CONFLICT_FILES=""
ERROR_MESSAGE=""
NOTIFIED=0
WORKDIR=""
RUN_URL=""
if [[ -n "${GITHUB_RUN_ID:-}" ]]; then
  RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-${FORK_REPO}}/actions/runs/${GITHUB_RUN_ID}"
fi

# Make it absolute, because the rest of the script runs inside a temporary clone.
if [[ -f "$PATCH_FILE" ]]; then
  PATCH_FILE="$(cd "$(dirname "$PATCH_FILE")" && pwd)/$(basename "$PATCH_FILE")"
fi
PATCH_LABEL="$(basename "$PATCH_FILE" .patch)"

set_output() {
  local key="$1" value="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
  printf '%s=%s\n' "$key" "$value"
}

cleanup() {
  if [[ -n "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
}

notify_discord() {
  [[ -z "$DISCORD_WEBHOOK_URL" || "$NOTIFIED" == "1" ]] && return 0
  NOTIFIED=1

  if ! command -v jq >/dev/null || ! command -v curl >/dev/null; then
    echo "Cannot send Discord notification (jq/curl not available)." >&2
    return 0
  fi

  local title description conflicts payload status
  title="osu! release sync failed${RELEASE_TAG:+ - ${RELEASE_TAG}}"
  if [[ -n "$RELEASE_TAG" ]]; then
    description="Could not build a release for upstream [\`${RELEASE_TAG}\`](https://github.com/${UPSTREAM_REPO}/releases/tag/${RELEASE_TAG}). No release was published from this run."
  else
    description="The upstream release sync failed before it resolved a release. No release was published from this run."
  fi
  if [[ -n "$ERROR_MESSAGE" ]]; then
    description+=$'\n\n'"**Reason:** ${ERROR_MESSAGE}"
  fi
  conflicts="$(printf '%s' "${CONFLICT_FILES:-None reported}" | head -c 900)"

  payload="$(jq -n \
    --arg title "$title" \
    --arg description "$description" \
    --arg conflicts "$conflicts" \
    --arg url "$RUN_URL" \
    --arg repo "$FORK_REPO" \
    '{
      username: "osu! release sync",
      embeds: [
        {
          title: $title,
          description: $description,
          color: 15509728,
          fields: [
            { name: "Conflicting files", value: $conflicts },
            { name: "Repository", value: ("https://github.com/" + $repo) }
          ]
        }
        + (if $url == "" then {} else { url: $url } end)
      ]
    }')"

  status="$(curl -sS -o /dev/null -w '%{http_code}' \
    -H 'Content-Type: application/json' \
    --data "$payload" \
    "$DISCORD_WEBHOOK_URL" 2>/dev/null || true)"
  echo "Discord notification returned HTTP ${status:-unknown}"
}

on_error() {
  local line="$1"
  ERROR_MESSAGE="${ERROR_MESSAGE:-Unexpected failure at line ${line}. See the workflow log for details.}"
  notify_discord
}

# Returns success only when the fork already has a release for RELEASE_TAG with
# every expected downloadable asset.
release_is_complete() {
  [[ "$FORCE_RELEASE" == "true" ]] && return 1

  local assets asset
  if ! assets="$(gh release view "$RELEASE_TAG" --repo "$FORK_REPO" --json assets --jq '.assets[].name' 2>/dev/null)"; then
    return 1
  fi

  for asset in "${EXPECTED_ASSETS[@]}"; do
    if ! grep -Fxq "$asset" <<< "$assets"; then
      echo "Release ${RELEASE_TAG} exists but is missing ${asset}; it will be rebuilt."
      return 1
    fi
  done

  return 0
}

# Keep MASTER_BRANCH as a pristine mirror of the upstream release. This is
# best-effort only; failing to move it must not block a release.
update_master() {
  [[ -n "$MASTER_BRANCH" ]] || return 0

  local master_ref="refs/remotes/origin/${MASTER_BRANCH}" before
  if ! git fetch --quiet origin "refs/heads/${MASTER_BRANCH}:${master_ref}" 2>/dev/null; then
    echo "Branch ${MASTER_BRANCH} was not found in ${FORK_REPO}; skipping mirror update."
    return 0
  fi

  before="$(git rev-parse "$master_ref")"
  if [[ "$before" == "$UPSTREAM_SHA" ]]; then
    echo "${MASTER_BRANCH} already points at the upstream release commit."
    return 0
  fi

  echo "Updating ${MASTER_BRANCH} to the pristine upstream release commit ${UPSTREAM_SHA}..."
  if ! git push --quiet --force-with-lease="refs/heads/${MASTER_BRANCH}:${before}" \
    origin "${UPSTREAM_SHA}:refs/heads/${MASTER_BRANCH}"; then
    echo "Warning: could not update ${MASTER_BRANCH}; continuing with the release." >&2
  fi
}

trap cleanup EXIT
trap 'on_error $LINENO' ERR

command -v gh >/dev/null
command -v git >/dev/null
command -v curl >/dev/null

if [[ ! -f "$PATCH_FILE" ]]; then
  ERROR_MESSAGE="Patch file \`${PATCH_FILE}\` was not found."
  notify_discord
  exit 1
fi

WORKDIR="$(mktemp -d)"
gh auth setup-git

echo "Resolving the latest stable upstream release..."
if ! RELEASE_TAG="$(gh api "repos/${UPSTREAM_REPO}/releases/latest" --jq '.tag_name // empty')"; then
  ERROR_MESSAGE="Could not query the latest release for ${UPSTREAM_REPO}."
  notify_discord
  exit 1
fi

if [[ -z "$RELEASE_TAG" || "$RELEASE_TAG" == "null" ]]; then
  ERROR_MESSAGE="No stable release was found for ${UPSTREAM_REPO}."
  notify_discord
  exit 1
fi

set_output tag "$RELEASE_TAG"
echo "Latest stable upstream release: ${RELEASE_TAG}"

# IMPORTANT: this checks for a *fork release*, not just a tag. Forks inherit
# upstream tags, so a tag with the same name may already exist even though the
# patch was never applied.
if release_is_complete; then
  echo "Release ${RELEASE_TAG} already exists in ${FORK_REPO} with all assets; nothing to do."
  set_output release_needed "false"
  exit 0
fi

git clone --quiet --no-checkout "$FORK_CLONE_URL" "${WORKDIR}/repo"
cd "${WORKDIR}/repo"
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git remote add upstream "$UPSTREAM_CLONE_URL"

# Fetch the upstream tag into its own ref namespace so it cannot be confused
# with the fork's tag of the same name.
UPSTREAM_TAG_REF="refs/upstream-tags/${RELEASE_TAG}"
git fetch --quiet --force upstream "refs/tags/${RELEASE_TAG}:${UPSTREAM_TAG_REF}"
UPSTREAM_SHA="$(git rev-parse "${UPSTREAM_TAG_REF}^{commit}")"
echo "Upstream release commit: ${UPSTREAM_SHA}"

# Find out whether the fork already has a tag for this version, and whether it
# contains the patch. A patched tag can be reused when only the release/assets
# are missing (for example after a failed build).
FORK_TAG_REF="refs/fork-tags/${RELEASE_TAG}"
FORK_TAG_SHA=""
if git fetch --quiet origin "refs/tags/${RELEASE_TAG}:${FORK_TAG_REF}" 2>/dev/null; then
  FORK_TAG_SHA="$(git rev-parse "${FORK_TAG_REF}^{commit}" 2>/dev/null || true)"
fi

TAG_HAS_PATCH=false
if [[ -n "$FORK_TAG_SHA" ]] && git cat-file -e "${FORK_TAG_SHA}:${PATCH_SENTINEL}" 2>/dev/null; then
  TAG_HAS_PATCH=true
fi

if [[ "$TAG_HAS_PATCH" == "true" ]]; then
  echo "Tag ${RELEASE_TAG} already points at a patched commit (${FORK_TAG_SHA}); reusing it."
  RESULT_SHA="$FORK_TAG_SHA"
else
  if [[ -n "$FORK_TAG_SHA" ]]; then
    echo "Tag ${RELEASE_TAG} exists but is not patched (${FORK_TAG_SHA}); it will be replaced."
  fi

  git checkout --quiet --detach "$UPSTREAM_SHA"

  echo "Applying ${PATCH_LABEL} to ${RELEASE_TAG}..."
  if ! APPLY_OUTPUT="$(git apply --3way "$PATCH_FILE" 2>&1)"; then
    echo "$APPLY_OUTPUT"
    CONFLICT_FILES="$(git diff --name-only --diff-filter=U | head -20)"
    git reset --hard --quiet
    git clean -fdq
    ERROR_MESSAGE="Patch ${PATCH_LABEL} could not be applied to ${RELEASE_TAG} because upstream changed overlapping code."
    notify_discord
    exit 1
  fi
  echo "$APPLY_OUTPUT" | grep -v 'Falling back to direct application' || true

  git add -A

  if git diff --cached --quiet; then
    echo "Warning: ${PATCH_LABEL} did not change anything on top of ${RELEASE_TAG}."
    RESULT_SHA="$UPSTREAM_SHA"
  else
    git -c advice.detachedHead=false commit -q -m "Apply ${PATCH_LABEL} patches to ${RELEASE_TAG}"
    RESULT_SHA="$(git rev-parse HEAD)"
  fi
fi

echo "Patched release commit: ${RESULT_SHA}"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "Dry run: would create tag ${RELEASE_TAG} at ${RESULT_SHA}, then build and publish assets."
  set_output release_needed "false"
  set_output sha "$RESULT_SHA"
  exit 0
fi

if [[ "$TAG_HAS_PATCH" != "true" ]]; then
  git tag -a -f "$RELEASE_TAG" -m "${PATCH_LABEL} patches applied to ${RELEASE_TAG}" "$RESULT_SHA"
  # Force is required because forks usually inherit the upstream tag of the
  # same name, which points at the pristine (unpatched) release commit.
  git push --quiet --force origin "refs/tags/${RELEASE_TAG}:refs/tags/${RELEASE_TAG}"
  echo "Pushed tag ${RELEASE_TAG} -> ${RESULT_SHA}."
fi

update_master || true

set_output sha "$RESULT_SHA"
set_output release_needed "true"
echo "Ready to build and publish release ${RELEASE_TAG}."
