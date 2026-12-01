#!/usr/bin/env bash
# scripts/deploy.sh
# Packages and deploys decky-proton-pulse.
# Handles: local packaging, Deck deployment, GitHub releases, and store submissions.
#
# Usage: bash scripts/deploy.sh [options]
#
# Options:
#   -t, --target   stable|beta|autobuild  (default: stable)
#   -i, --deck-ip  IP address of the Steam Deck
#   -u, --deck-user  SSH user on the Deck  (default: deck)
#   --skip-build   Reuse an existing dist/ build instead of rebuilding
#   --release      Create a GitHub release and prep a store submission
#   --github-release      Create or update a GitHub release only
#   --github-prerelease   Create or update a GitHub pre-release only
#   --store-submit          Prep store submission for latest release tag
#   --dry-run      Simulate release actions without making live changes (default: true)
#   --no-dry-run   Disable dry-run and apply live changes
#   -h, --help     Show this help message

set -euo pipefail

PLUGIN_NAME="decky-proton-pulse"
TARGET="stable"
DECK_IP=""
DECK_USER="deck"
DECK_PLUGIN_DIR=""
SKIP_BUILD=0
GH_RELEASE=""
STORE_MODE=""
DRY_RUN="true"
PLUGIN_DIRTY_STATE="clean"
PLUGIN_SOURCE_STATUS=""
PLUGIN_GENERATED_STATUS=""
PLUGIN_VERSION_SYNC_STATUS=""

# ─── Helpers ───────────────────────────────────────────────────────────────────

banner() {
  echo ""
  echo "========================================================================"
  echo "$1"
  echo "========================================================================"
  echo ""
}

# Pop open $EDITOR (vim by default) on the generated release-notes file so
# the user can review or rewrite them before we push. Set SKIP_NOTES_EDIT=1
# to bypass (CI, scripts, automated dev-release loops). Re-reads the file
# after the editor exits in case the user edited in place
edit_release_notes() {
  local notes_file="$1"
  if [[ "${SKIP_NOTES_EDIT:-0}" == "1" ]]; then
    echo "SKIP_NOTES_EDIT=1, using generated notes as-is."
    return 0
  fi
  if [[ ! -t 0 || ! -t 1 ]]; then
    echo "Non-interactive shell, skipping notes editor."
    return 0
  fi
  local editor="${EDITOR:-vim}"
  echo ""
  echo "Opening release notes in ${editor} for review."
  echo "Edit, save, and quit (:wq in vim) to continue. :cq to abort the release."
  echo ""
  if ! "$editor" "$notes_file"; then
    echo "Editor exited non-zero, aborting release."
    exit 1
  fi
  echo "Notes saved. Continuing with release."
}

is_truthy() {
  local val
  val="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$val" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

resolve_release_commit() {
  local tag_name="$1"
  if git rev-parse -q --verify "refs/tags/${tag_name}" >/dev/null 2>&1; then
    git rev-list -n1 "$tag_name"
    return 0
  fi

  if git fetch origin "refs/tags/${tag_name}:refs/tags/${tag_name}" >/dev/null 2>&1; then
    git rev-list -n1 "$tag_name"
    return 0
  fi

  return 1
}

fetch_submodule_release_ref() {
  local submodule_dir="$1"
  local tag_name="$2"
  local commit="$3"

  if git -C "$submodule_dir" cat-file -e "${commit}^{commit}" >/dev/null 2>&1; then
    return 0
  fi

  git -C "$submodule_dir" fetch origin "refs/tags/${tag_name}:refs/tags/${tag_name}" >/dev/null 2>&1 || true
  if git -C "$submodule_dir" cat-file -e "${commit}^{commit}" >/dev/null 2>&1; then
    return 0
  fi

  git -C "$submodule_dir" fetch origin "${commit}" >/dev/null 2>&1 || true
  git -C "$submodule_dir" cat-file -e "${commit}^{commit}" >/dev/null 2>&1
}

classify_plugin_worktree() {
  local plugin_status status_line status_path
  plugin_status=$(git status --short || true)
  PLUGIN_DIRTY_STATE="clean"
  PLUGIN_SOURCE_STATUS=""
  PLUGIN_GENERATED_STATUS=""
  PLUGIN_VERSION_SYNC_STATUS=""

  if [[ -z "$plugin_status" ]]; then
    return
  fi

  while IFS= read -r status_line; do
    [[ -z "$status_line" ]] && continue
    status_path="${status_line:3}"
    case "$status_path" in
      package.json|pyproject.toml)
        PLUGIN_VERSION_SYNC_STATUS+="${status_line}"$'\n'
        PLUGIN_GENERATED_STATUS+="${status_line}"$'\n'
        ;;
      CHANGELOG.md|VERSION|metrics/translation-coverage.json|metrics/translation-coverage.md|package.json|pyproject.toml|uv.lock)
        PLUGIN_GENERATED_STATUS+="${status_line}"$'\n'
        ;;
      *)
        PLUGIN_SOURCE_STATUS+="${status_line}"$'\n'
        ;;
    esac
  done <<< "$plugin_status"

  if [[ -n "$PLUGIN_SOURCE_STATUS" ]]; then
    PLUGIN_DIRTY_STATE="source changes"
  elif [[ -n "$PLUGIN_VERSION_SYNC_STATUS" ]]; then
    PLUGIN_DIRTY_STATE="version-sync"
  elif [[ -n "$PLUGIN_GENERATED_STATUS" ]]; then
    PLUGIN_DIRTY_STATE="generated-only"
  fi
}

print_release_derived_diff() {
  local diff_output
  diff_output="$(git diff --no-ext-diff --unified=3 -- CHANGELOG.md VERSION metrics/translation-coverage.json metrics/translation-coverage.md package.json pyproject.toml uv.lock || true)"
  if [[ -z "$diff_output" ]]; then
    echo "  No diff available for release-derived files."
    return
  fi

  echo "  Unified diff (release-derived files only, capped):"
  printf '%s\n' "$diff_output" | sed -n '1,120p' | sed 's/^/    /'
  if [[ "$(printf '%s\n' "$diff_output" | wc -l | tr -d ' ')" -gt 120 ]]; then
    echo "    ... diff truncated after 120 lines ..."
  fi
}

version_sync_files_only_changed_in_version_fields() {
  local package_diff pyproject_diff
  package_diff="$(git diff --no-ext-diff --unified=0 -- package.json || true)"
  pyproject_diff="$(git diff --no-ext-diff --unified=0 -- pyproject.toml || true)"

  if [[ -z "$package_diff" && -z "$pyproject_diff" ]]; then
    return 1
  fi

  if [[ -n "$package_diff" ]] && printf '%s\n' "$package_diff" \
    | grep -E '^[+-]' \
    | grep -vE '^(---|\+\+\+|@@)' \
    | grep -vE '^[+-]  "version": "' >/dev/null; then
    return 1
  fi

  if [[ -n "$pyproject_diff" ]] && printf '%s\n' "$pyproject_diff" \
    | grep -E '^[+-]' \
    | grep -vE '^(---|\+\+\+|@@)' \
    | grep -vE '^[+-]version = "' >/dev/null; then
    return 1
  fi

  return 0
}

auto_commit_version_sync_changes() {
  classify_plugin_worktree
  if [[ -z "$PLUGIN_VERSION_SYNC_STATUS" ]]; then
    return
  fi
  if ! version_sync_files_only_changed_in_version_fields; then
    return
  fi

  echo ""
  echo "Auto-committing VERSION-derived drift..."
  printf '%s' "$PLUGIN_VERSION_SYNC_STATUS" | sed 's/^/  /'
  git add package.json pyproject.toml
  if git diff --cached --quiet -- package.json pyproject.toml; then
    echo "No staged VERSION-derived changes required."
    return
  fi
  git commit -m "build: sync version metadata" -- package.json pyproject.toml
  echo "Committed VERSION-derived files."
}

auto_commit_release_derived_changes() {
  auto_commit_version_sync_changes
  classify_plugin_worktree
  if [[ "$PLUGIN_DIRTY_STATE" != "generated-only" ]]; then
    return
  fi

  echo ""
  echo "Auto-updating release-derived files in plugin repo..."
  printf '%s' "$PLUGIN_GENERATED_STATUS" | sed 's/^/  /'
  git add CHANGELOG.md VERSION metrics/translation-coverage.json metrics/translation-coverage.md package.json pyproject.toml uv.lock
  if git diff --cached --quiet; then
    echo "No staged release-derived changes required."
    return
  fi
  git commit -m "chore(release): sync release-derived files for ${VERSION}"
  echo "Committed release-derived files as a new commit."
}

update_changelog_for_release() {
  local args=(scripts/sync-changelog.mjs --prepare-release "${RELEASE_TAG}")
  if [[ "$GH_RELEASE" == "prerelease" ]]; then
    args+=(--prerelease)
  fi
  if [[ -n "$STORE_MODE" ]]; then
    args+=(--decky-loader-release)
  fi
  node "${args[@]}"
}

update_changelog_from_release_commits() {
  node scripts/sync-changelog.mjs --sync-unreleased
}

ensure_release_tag() {
  local target_commit existing_commit reply force_flag=""
  target_commit="$(git rev-parse HEAD)"
  if git rev-parse -q --verify "refs/tags/${RELEASE_TAG}" >/dev/null 2>&1; then
    existing_commit="$(git rev-list -n1 "${RELEASE_TAG}")"
    if [[ "$existing_commit" == "$target_commit" ]]; then
      echo "Release tag ${RELEASE_TAG} already points at current HEAD ${target_commit}."
    else
      echo ""
      echo "Release tag ${RELEASE_TAG} already exists."
      echo "  Existing tag commit: ${existing_commit}"
      echo "  Current HEAD commit: ${target_commit}"
      read -r -p "Replace ${RELEASE_TAG} so it points at current HEAD? [y/N] " reply
      case "$reply" in
        y|Y|yes|YES)
          git tag -fa "${RELEASE_TAG}" -m "Proton Pulse ${RELEASE_TAG}"
          force_flag="--force"
          ;;
        *)
          echo "Release cancelled because ${RELEASE_TAG} was not replaced."
          exit 1
          ;;
      esac
    fi
  else
    git tag -a "${RELEASE_TAG}" -m "Proton Pulse ${RELEASE_TAG}"
    echo "Created release tag ${RELEASE_TAG} at ${target_commit}."
  fi

  # Only force-push when the user explicitly confirmed replacing an existing tag.
  # New tags and already-correct tags push normally to avoid rewriting published history.
  git push origin "refs/tags/${RELEASE_TAG}" $force_flag
}

push_release_branch() {
  local current_branch
  current_branch="$(git branch --show-current)"
  if [[ -z "$current_branch" ]]; then
    echo "ERROR: Cannot push release commit because HEAD is detached."
    echo "Checkout a branch before running a release target."
    exit 1
  fi

  echo "Pushing release commit to origin/${current_branch}..."
  git push origin "HEAD:${current_branch}"
}

confirm_release_actions() {
  local plugin_head store_branch_summary
  plugin_head=$(git rev-parse --short HEAD)
  classify_plugin_worktree

  echo ""
  echo "Release confirmation"
  echo "------------------------------------------------------------------------"
  echo "Plugin repo"
  echo "  HEAD: ${plugin_head}"
  echo "  Worktree: ${PLUGIN_DIRTY_STATE}"
  if is_truthy "$DRY_RUN"; then
    echo "  Release mode: DRY RUN"
  else
    echo "  Release mode: LIVE"
  fi
  if [[ -n "$PLUGIN_SOURCE_STATUS" ]]; then
    echo ""
    echo "Source changes"
    printf '%s' "$PLUGIN_SOURCE_STATUS" | sed 's/^/    /'
    echo "  These files will be included in the packaged plugin from the current working tree."
    echo "  This script does not add, commit, or amend plugin repo files for you."
  fi
  if [[ -n "$PLUGIN_GENERATED_STATUS" ]]; then
    echo ""
    echo "Generated/release-derived changes"
    printf '%s' "$PLUGIN_GENERATED_STATUS" | sed 's/^/    /'
    print_release_derived_diff
    if is_truthy "$DRY_RUN"; then
      echo "  These files are release-derived drift and may be safe to regenerate or commit separately."
    else
      echo "  These files will be auto-staged and committed as a new commit after confirmation."
    fi
  fi
  echo ""
  echo "Planned actions"
  if [[ -n "$GH_RELEASE" ]]; then
    if is_truthy "$DRY_RUN"; then
      echo "  - Would refresh ## Unreleased from commits since the latest tag when present"
      echo "  - Would update CHANGELOG.md for ${RELEASE_TAG} if needed"
      echo "  - Would create or refresh git tag ${RELEASE_TAG}"
      echo "  - Would push release commits to the current branch"
      echo "  - Would create or update GitHub ${GH_RELEASE} ${RELEASE_TAG}"
      echo "  - Would upload asset ${ZIP_NAME}"
    else
      echo "  - Refresh ## Unreleased from commits since the latest tag when present"
      echo "  - Update CHANGELOG.md for ${RELEASE_TAG} if needed"
      echo "  - Create or refresh git tag ${RELEASE_TAG}"
      echo "  - Push release commits to the current branch"
      echo "  - Create or update GitHub ${GH_RELEASE} ${RELEASE_TAG}"
      echo "  - Upload asset ${ZIP_NAME}"
    fi
  fi
  if [[ -n "$STORE_MODE" ]]; then
    store_branch_summary="release tag ${RELEASE_TAG}"
    if is_truthy "$DRY_RUN"; then
      echo "  - Would refresh the Decky database checkout from upstream main"
      echo "  - Would reuse the matching Decky database submission branch for this plugin"
      echo "  - Would detect an active Decky database PR on that branch when possible"
      echo "  - Would update submodule plugins/decky-proton-pulse to ${store_branch_summary}"
      echo "  - Would add a new commit to the existing database submission branch when updating an active PR"
      echo "  - Would create a database commit only if the submodule pointer changes"
    else
      echo "  - Refresh the Decky database checkout from upstream main"
      echo "  - Reuse the matching Decky database submission branch for this plugin"
      echo "  - Detect an active Decky database PR on that branch when possible"
      echo "  - Update submodule plugins/decky-proton-pulse to ${store_branch_summary}"
      echo "  - Add a new commit to the existing database submission branch when updating an active PR"
      echo "  - Create a database commit only if the submodule pointer changes"
    fi
    echo "  - No plugin repo commit or amend is performed by this script"
  fi
  echo "------------------------------------------------------------------------"
  read -r -p "Continue with these release actions? [y/N] " reply
  case "$reply" in
    y|Y|yes|YES) ;;
    *)
      echo "Release cancelled."
      exit 0
      ;;
  esac
}

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
  exit 0
}

# ─── Args ──────────────────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
  case $1 in
    -t|--target)    TARGET="$2";    shift 2 ;;
    -i|--deck-ip)   DECK_IP="$2";   shift 2 ;;
    -u|--deck-user) DECK_USER="$2"; shift 2 ;;
    --skip-build)   SKIP_BUILD=1;   shift ;;
    --release)      GH_RELEASE="release"; STORE_MODE="release"; shift ;;
    --github-release) GH_RELEASE="release"; shift ;;
    --github-prerelease) GH_RELEASE="prerelease"; shift ;;
    --github-dev-release) GH_RELEASE="dev"; shift ;;
    --store-submit) STORE_MODE="release"; shift ;;
    --dry-run)      DRY_RUN="true";  shift ;;
    --no-dry-run)   DRY_RUN="false"; shift ;;
    -h|--help)      usage ;;
    *) echo "Unknown arg: $1  (use -h for help)"; exit 1 ;;
  esac
done

DECK_PLUGIN_DIR="${DECK_PLUGIN_DIR:-/home/${DECK_USER}/homebrew/plugins}"

if [[ ! "$TARGET" =~ ^(stable|beta|autobuild)$ ]]; then
  echo "ERROR: --target must be stable, beta, or autobuild"
  exit 1
fi

VERSION=$(tr -d '[:space:]' < VERSION)
RELEASE_TAG="v${VERSION}"
ZIP_NAME="${PLUGIN_NAME}-v${VERSION}.zip"
# Pre-releases get a -pre-release suffix on the tag + asset zip so they
# never collide with the matching stable v1.7.3 tag/zip. Stable, store,
# and dev release flows keep the bare names
if [[ "$GH_RELEASE" == "prerelease" ]]; then
  RELEASE_TAG="v${VERSION}-pre-release"
  PRE_ZIP_NAME="${PLUGIN_NAME}-v${VERSION}-pre-release.zip"
fi

# ─── Build ─────────────────────────────────────────────────────────────────────

if [[ "$SKIP_BUILD" -eq 1 ]]; then
  echo "Skipping build (reusing existing dist/)"
else
  banner "Building"
  pnpm build
fi

# ─── Package ───────────────────────────────────────────────────────────────────

banner "Packaging ${ZIP_NAME}"

STAGING_DIR="${TMPDIR:-/tmp}/${PLUGIN_NAME}"
rm -rf "$STAGING_DIR"
mkdir -p "${STAGING_DIR}/${PLUGIN_NAME}/dist"

cp dist/index.js             "${STAGING_DIR}/${PLUGIN_NAME}/dist/"
cp main.py plugin.json LICENSE package.json README.md \
   "${STAGING_DIR}/${PLUGIN_NAME}/"
# bake build commit SHA so the plugin knows what it's running
cp .build-commit "${STAGING_DIR}/${PLUGIN_NAME}/" 2>/dev/null || true

if [[ -d lib ]]; then
  rsync -a --exclude='__pycache__' lib/ "${STAGING_DIR}/${PLUGIN_NAME}/lib/"
fi

# Normalise permissions so Decky Loader can read all files regardless of
# how restrictive the developer's local umask is.
find "${STAGING_DIR}/${PLUGIN_NAME}" -type f -exec chmod 644 {} +
find "${STAGING_DIR}/${PLUGIN_NAME}" -type d -exec chmod 755 {} +

(cd "$STAGING_DIR" && zip -r "$ZIP_NAME" "$PLUGIN_NAME")
mv "${STAGING_DIR}/${ZIP_NAME}" .

echo "Done: ${ZIP_NAME}"

# ─── Deploy to Deck ───────────────────────────────────────────────────────────

if [[ -n "$DECK_IP" ]]; then
  banner "Deploying to Steam Deck ($DECK_IP)"

  REMOTE_PLUGIN_DIR="${DECK_PLUGIN_DIR}/${PLUGIN_NAME}"
  if ssh "${DECK_USER}@${DECK_IP}" "sudo -n mkdir -p ${REMOTE_PLUGIN_DIR}"; then
    rsync -rlptz --delete --omit-dir-times --chown=root:root \
      --rsync-path="sudo -n rsync" \
      "${STAGING_DIR}/${PLUGIN_NAME}/" \
      "${DECK_USER}@${DECK_IP}:${REMOTE_PLUGIN_DIR}/"
    echo "Done: deployed with root-owned files."
  else
    echo "WARNING: remote sudo mkdir failed, falling back to user-owned deploy."
    echo "For root-owned files, run this once on the Deck:"
    echo "  echo '${DECK_USER} ALL=(root) NOPASSWD: /usr/bin/mkdir -p ${REMOTE_PLUGIN_DIR}, /usr/bin/rsync' | sudo tee /etc/sudoers.d/plugin-deploy"
    ssh "${DECK_USER}@${DECK_IP}" "mkdir -p ${REMOTE_PLUGIN_DIR}"
    rsync -rlptz --delete --omit-dir-times \
      "${STAGING_DIR}/${PLUGIN_NAME}/" \
      "${DECK_USER}@${DECK_IP}:${REMOTE_PLUGIN_DIR}/"
    echo "Done: deployed with user-owned files."
  fi
  echo "Restart Decky Loader on your Deck to reload the plugin."
fi

validate_release_readiness() {
  local remote_version pkg_version pyproject_version
  echo "Validating release readiness..."

  # 2. package.json and pyproject.toml must match VERSION
  pkg_version="$(node -p "require('./package.json').version" 2>/dev/null)" || pkg_version=""
  pyproject_version="$(sed -n 's/^version = "\(.*\)"/\1/p' pyproject.toml 2>/dev/null)" || pyproject_version=""
  if [[ "$pkg_version" != "$VERSION" || "$pyproject_version" != "$VERSION" ]]; then
    echo "ERROR: Version mismatch — VERSION=$VERSION, package.json=$pkg_version, pyproject.toml=$pyproject_version"
    echo "Run a normal build (make build) to sync versions, then commit before releasing."
    exit 1
  fi

  # 3. Source changes must be committed, but package/build can produce
  # release-derived drift immediately before this validation step. That drift is
  # handled by the release confirmation + amend flow below.
  classify_plugin_worktree
  if [[ "$PLUGIN_DIRTY_STATE" == "source changes" ]]; then
    echo -e "\nERROR: Uncommitted source changes detected:"
    printf '%s' "$PLUGIN_SOURCE_STATUS" | sed 's/^/  /'
    echo "Commit or stash source changes before releasing."
    exit 1
  fi

  if [[ "$PLUGIN_DIRTY_STATE" != "clean" ]]; then
    echo "Release readiness: OK with release-derived drift (VERSION=$VERSION, files in sync)"
    printf '%s' "$PLUGIN_GENERATED_STATUS" | sed 's/^/  /'
    return
  fi

  echo "Release readiness: OK (VERSION=$VERSION, clean worktree, files in sync)"
}

# ─── GitHub Release ────────────────────────────────────────────────────────────

# Rolling "developer" tag: delete the existing tag + release and recreate
# both pointing at HEAD with the freshly built zip. Skips the full versioned
# release flow (no changelog refresh, no version bump, no store submission)
# because this is a moving target for testing only
if [[ "$GH_RELEASE" == "dev" ]]; then
  # DEV_TAG / DEV_TARGET / DEV_LABEL let the steam-beta branch publish its own
  # rolling build without replacing the dev branch's developer build.
  DEV_TAG="${DEV_TAG:-developer}"
  DEV_TARGET="${DEV_TARGET:-dev}"
  DEV_LABEL="${DEV_LABEL:-Developer build}"
  banner "GitHub Dev Release (rolling '${DEV_TAG}' tag)"
  COMMIT_SHA=$(git rev-parse --short HEAD)
  # Embed the version the build was cut from so the dev label reads
  # "Developer build (v1.7.5-3d7e659)". The sha stays the last hex run before
  # the close paren so extractDevBuildSha() in the frontend still parses it.
  DEV_TITLE="${DEV_LABEL} (v${VERSION}-${COMMIT_SHA})"

  # Seed the notes with a brief auto-summary, then let the user edit them
  # in $EDITOR. The 1-line commit body gives a fast jump-off when the dev
  # release is for a single change; bullet of recent commits gives context
  # when there are several
  DEV_NOTES_FILE="${TMPDIR:-/tmp}/decky-proton-pulse-dev-notes-${COMMIT_SHA}.md"
  {
    echo "Rolling developer build at commit ${COMMIT_SHA}."
    echo ""
    echo "Always tracks origin/${DEV_TARGET} HEAD. Pulled automatically by the Proton Pulse plugin's Developer update channel."
    echo ""
    echo "## Recent commits"
    echo ""
    git log --pretty='format:- %h %s' -5
    echo ""
  } > "$DEV_NOTES_FILE"
  edit_release_notes "$DEV_NOTES_FILE"

  # Delete the existing release first (gh handles the tag separately).
  # --yes skips the confirm prompt; -y deletes both release and tag locally/remote
  if gh release view "$DEV_TAG" --repo mdeguzis/decky-proton-pulse &>/dev/null; then
    echo "Deleting existing dev release + tag..."
    gh release delete "$DEV_TAG" --repo mdeguzis/decky-proton-pulse --yes --cleanup-tag
  fi

  # Use a consistent zip name so the download URL never goes 404 between
  # a check_for_update call and the actual install. The SHA is in the release
  # title and notes; the zip content is identical either way.
  DEV_ZIP_NAME="decky-proton-pulse-dev.zip"
  cp "./${ZIP_NAME}" "./${DEV_ZIP_NAME}"

  echo "Creating dev release at ${COMMIT_SHA} with ${DEV_ZIP_NAME}..."
  gh release create "$DEV_TAG" "./${DEV_ZIP_NAME}" \
    --repo mdeguzis/decky-proton-pulse \
    --title "$DEV_TITLE" \
    --notes-file "$DEV_NOTES_FILE" \
    --target "$DEV_TARGET" \
    --prerelease

  echo "Done: https://github.com/mdeguzis/decky-proton-pulse/releases/tag/${DEV_TAG}"

  # Persistent per-build tag for the release-notes carousel history. The
  # rolling "developer" Release above is what the plugin's updater
  # mechanism downloads from; this tag is JUST a git ref with the same
  # auto-generated notes stored in its annotation body, so the modal can
  # show every past dev build without polluting the public Releases page.
  # Tag format: dev-<version>-<sha>. Annotated so the message survives
  # for the backend to render
  PLUGIN_VERSION=$(tr -d '[:space:]' < VERSION)
  DEV_HISTORY_TAG="dev-${PLUGIN_VERSION}-${COMMIT_SHA}"
  if git rev-parse -q --verify "refs/tags/${DEV_HISTORY_TAG}" >/dev/null 2>&1; then
    echo "Dev history tag ${DEV_HISTORY_TAG} already exists locally, skipping create."
  else
    echo "Tagging dev history: ${DEV_HISTORY_TAG}"
    git tag -a "$DEV_HISTORY_TAG" -F "$DEV_NOTES_FILE"
    if ! is_truthy "$DRY_RUN"; then
      git push origin "refs/tags/${DEV_HISTORY_TAG}"
    fi
  fi
  exit 0
fi

if [[ -n "$GH_RELEASE" ]]; then
  validate_release_readiness
  if ! is_truthy "$DRY_RUN"; then
    update_changelog_from_release_commits
  fi
  confirm_release_actions

  if ! is_truthy "$DRY_RUN"; then
    update_changelog_for_release

    # Notes are derived from the just-refreshed CHANGELOG, so we can generate
    # them now and pop the editor BEFORE committing / tagging / pushing.
    # That way a user who hits :cq aborts cleanly with zero side effects on
    # the repo state. Reviewing/editing here also means the edited notes get
    # committed via auto_commit_release_derived_changes if release-notes.mjs
    # ends up writing back to CHANGELOG.md in the future
    NOTES_FILE="${TMPDIR:-/tmp}/decky-proton-pulse-release-notes-${VERSION}.md"
    node scripts/release-notes.mjs > "$NOTES_FILE"
    edit_release_notes "$NOTES_FILE"

    auto_commit_release_derived_changes
    ensure_release_tag
    push_release_branch
  fi
  banner "GitHub Release (${GH_RELEASE})"

  if is_truthy "$DRY_RUN"; then
    echo "DRY_RUN=true: skipping GitHub release changes."
    echo "Would prepare notes and create/update ${RELEASE_TAG} with asset ${ZIP_NAME}."
  else

    # Use the suffixed zip name for pre-releases. The zip on disk was built
    # as decky-proton-pulse-v1.7.3.zip; copy to the suffixed name so the
    # release asset is unambiguous when listed alongside the stable release
    UPLOAD_ZIP="$ZIP_NAME"
    if [[ "$GH_RELEASE" == "prerelease" ]]; then
      cp "./${ZIP_NAME}" "./${PRE_ZIP_NAME}"
      UPLOAD_ZIP="$PRE_ZIP_NAME"
    fi

    GH_ARGS=(
      gh release create "$RELEASE_TAG" "./${UPLOAD_ZIP}"
      --repo mdeguzis/decky-proton-pulse
      --title "Proton Pulse ${RELEASE_TAG}"
      --notes-file "$NOTES_FILE"
    )
    [[ "$GH_RELEASE" == "prerelease" ]] && GH_ARGS+=(--prerelease)

    # If the tag already exists, skip creating and just upload the asset
    if gh release view "$RELEASE_TAG" --repo mdeguzis/decky-proton-pulse &>/dev/null; then
      echo "Release $RELEASE_TAG already exists -- uploading asset only."
      gh release upload "$RELEASE_TAG" "./${UPLOAD_ZIP}" --repo mdeguzis/decky-proton-pulse --clobber
    else
      "${GH_ARGS[@]}"
    fi

    echo "Done: https://github.com/mdeguzis/decky-proton-pulse/releases/tag/${RELEASE_TAG}"
  fi
fi

# ─── Store Submission ──────────────────────────────────────────────────────────

if [[ -n "$STORE_MODE" ]]; then
  banner "Decky Plugin Database (${STORE_MODE})"

  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
  PROJECT_PLUGIN_DB_DIR="$(cd "${PROJECT_ROOT}/.." && pwd)/decky-plugin-database"
  PLUGIN_DB_DIR="$HOME/decky-plugin-database-plugin-mdg"
  PLUGIN_DB_ORIGIN="git@github.com:mdeguzis/decky-plugin-database.git"
  PLUGIN_DB_UPSTREAM="https://github.com/SteamDeckHomebrew/decky-plugin-database.git"
  SUBMODULE="plugins/decky-proton-pulse"

  if [[ -d "$PROJECT_PLUGIN_DB_DIR/.git" ]]; then
    PLUGIN_DB_DIR="$PROJECT_PLUGIN_DB_DIR"
  fi

  if [[ ! -d "$PLUGIN_DB_DIR/.git" ]]; then
    if is_truthy "$DRY_RUN"; then
      echo "DRY_RUN=true: would clone plugin database fork into $PLUGIN_DB_DIR"
    else
      echo "Cloning plugin database fork..."
      git clone "$PLUGIN_DB_ORIGIN" "$PLUGIN_DB_DIR"
    fi
  fi

  if [[ -d "$PLUGIN_DB_DIR/.git" ]]; then
    git -C "$PLUGIN_DB_DIR" remote add upstream "$PLUGIN_DB_UPSTREAM" 2>/dev/null || true
  fi

  if ! is_truthy "$DRY_RUN"; then
    echo "Syncing local database checkout with upstream..."
    git -C "$PLUGIN_DB_DIR" fetch upstream
    git -C "$PLUGIN_DB_DIR" fetch origin
    git -C "$PLUGIN_DB_DIR" checkout main
    git -C "$PLUGIN_DB_DIR" reset --hard upstream/main
  fi

  TREE_REF="HEAD"
  if [[ -d "$PLUGIN_DB_DIR/.git" ]] && git -C "$PLUGIN_DB_DIR" show-ref --verify --quiet "refs/remotes/upstream/main"; then
    TREE_REF="upstream/main"
  elif [[ -d "$PLUGIN_DB_DIR/.git" ]] && git -C "$PLUGIN_DB_DIR" show-ref --verify --quiet "refs/remotes/origin/main"; then
    TREE_REF="origin/main"
  fi

  if [[ -d "$PLUGIN_DB_DIR/.git" ]] && git -C "$PLUGIN_DB_DIR" ls-tree -d --name-only "$TREE_REF" "$SUBMODULE" | grep -q .; then
    BRANCH="update/${PLUGIN_NAME}"
  else
    BRANCH="add/${PLUGIN_NAME}"
  fi

  # Determine target commit
  TAG="$RELEASE_TAG"
  if COMMIT="$(resolve_release_commit "$TAG")"; then
    MSG="Update decky-proton-pulse to ${TAG}"
    echo "Target: release tag $TAG ($COMMIT)"
  else
    COMMIT=$(git rev-parse HEAD)
    MSG="Update decky-proton-pulse to ${TAG}"
    echo "WARNING: Could not resolve tag $TAG locally or from origin; falling back to current HEAD ($COMMIT)"
  fi

  ACTIVE_PR_NUMBER=""
  ACTIVE_PR_URL=""
  ACTIVE_PR_TITLE=""
  ACTIVE_PR_AUTHOR=""
  if command -v gh >/dev/null 2>&1 && ! is_truthy "$DRY_RUN"; then
    ACTIVE_PR_NUMBER="$(gh pr list --repo SteamDeckHomebrew/decky-plugin-database --head "${BRANCH}" --state open --json number --jq '.[0].number // ""' 2>/dev/null || true)"
    ACTIVE_PR_URL="$(gh pr list    --repo SteamDeckHomebrew/decky-plugin-database --head "${BRANCH}" --state open --json url    --jq '.[0].url // ""'    2>/dev/null || true)"
    ACTIVE_PR_TITLE="$(gh pr list  --repo SteamDeckHomebrew/decky-plugin-database --head "${BRANCH}" --state open --json title  --jq '.[0].title // ""'  2>/dev/null || true)"
    ACTIVE_PR_AUTHOR="$(gh pr list --repo SteamDeckHomebrew/decky-plugin-database --head "${BRANCH}" --state open --json author --jq '.[0].author.login // ""' 2>/dev/null || true)"
  fi

  echo "Database branch: $BRANCH"
  if [[ -n "$ACTIVE_PR_NUMBER" ]]; then
    echo "Active Decky database PR detected: #${ACTIVE_PR_NUMBER} \"${ACTIVE_PR_TITLE}\" by @${ACTIVE_PR_AUTHOR}"
    echo "  ${ACTIVE_PR_URL}"
  else
    echo "No active Decky database PR detected for branch $BRANCH"
  fi

  CURRENT_DB_PLUGIN_COMMIT=""
  if [[ -d "$PLUGIN_DB_DIR/.git" ]]; then
    CURRENT_DB_PLUGIN_COMMIT="$(
      git -C "$PLUGIN_DB_DIR" ls-tree "${BRANCH}" "$SUBMODULE" 2>/dev/null | awk '{print $3}' || true
    )"
    if [[ -z "$CURRENT_DB_PLUGIN_COMMIT" ]]; then
      CURRENT_DB_PLUGIN_COMMIT="$(
        git -C "$PLUGIN_DB_DIR" ls-tree "origin/${BRANCH}" "$SUBMODULE" 2>/dev/null | awk '{print $3}' || true
      )"
    fi
  fi

  echo "Store submission target commit: $COMMIT"
  if [[ -n "$CURRENT_DB_PLUGIN_COMMIT" ]]; then
    echo "Current database submodule commit: $CURRENT_DB_PLUGIN_COMMIT"
    if [[ "$CURRENT_DB_PLUGIN_COMMIT" == "$COMMIT" ]]; then
      echo "Store submission status: no PR update needed; branch already references the target plugin commit."
    else
      echo "Store submission status: PR branch will advance the submodule pointer."
    fi
  else
    echo "Current database submodule commit: (not present yet)"
    echo "Store submission status: PR branch will add the plugin submodule."
  fi

  if is_truthy "$DRY_RUN"; then
    echo ""
    echo "DRY_RUN=true: skipping Decky database branch changes."
    echo "Would update $SUBMODULE in $PLUGIN_DB_DIR on branch $BRANCH to $COMMIT."
  else
    # If the PR branch already exists on origin, continue from it so we don't
    # force-push and rewrite history (reviewers need to see incremental commits).
    # If it doesn't exist yet, start fresh from upstream/main.
    cd "$PLUGIN_DB_DIR"
    git remote get-url fork >/dev/null 2>&1 || git remote add fork "$PLUGIN_DB_ORIGIN"
    git remote set-url fork "$PLUGIN_DB_ORIGIN"
    git fetch origin "$BRANCH" 2>/dev/null || true
    git fetch fork "$BRANCH" 2>/dev/null || true
    if git ls-remote --exit-code fork "refs/heads/${BRANCH}" >/dev/null 2>&1; then
      echo "Branch $BRANCH already exists on fork -- checking out to add a new commit."
      git checkout -B "$BRANCH" "fork/${BRANCH}"
    elif git ls-remote --exit-code origin "refs/heads/${BRANCH}" >/dev/null 2>&1; then
      echo "Branch $BRANCH exists on upstream origin -- checking out to add a new commit."
      git checkout -B "$BRANCH" "origin/${BRANCH}"
    else
      echo "Branch $BRANCH does not exist -- creating from upstream/main."
      git checkout -B "$BRANCH" upstream/main
    fi
    if ! git config --file .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null | awk '{print $2}' | grep -Fxq "$SUBMODULE"; then
      git submodule add --force git@github.com:mdeguzis/decky-proton-pulse.git "$SUBMODULE"
    fi
    git submodule update --init "$SUBMODULE"
    git -C "$SUBMODULE" fetch origin
    if ! fetch_submodule_release_ref "$SUBMODULE" "$RELEASE_TAG" "$COMMIT"; then
      echo "ERROR: Could not fetch release commit $COMMIT (${RELEASE_TAG}) into $SUBMODULE."
      echo "Push the plugin commit/tag first, then retry the store submission step."
      exit 1
    fi
    git -C "$SUBMODULE" checkout "$COMMIT"
    git add .gitmodules "$SUBMODULE"
    if git diff --cached --quiet; then
      echo "Database PR branch already points at $COMMIT; no new commit needed."
    else
      git commit -m "$MSG"
    fi
  fi

  echo ""
  echo "Done: branch '$BRANCH' ready at $PLUGIN_DB_DIR"
  echo ""

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "DRY_RUN=true: would push branch '$BRANCH' to $PLUGIN_DB_ORIGIN"
  else
    if [[ -n "$ACTIVE_PR_NUMBER" ]]; then
      echo "Existing PR #${ACTIVE_PR_NUMBER}: \"${ACTIVE_PR_TITLE}\" by @${ACTIVE_PR_AUTHOR}"
      echo "  ${ACTIVE_PR_URL}"
      _push_prompt="Push branch '$BRANCH' to fork and update existing PR #${ACTIVE_PR_NUMBER}? [y/N] "
    else
      _push_prompt="Push branch '$BRANCH' to fork and open PR? [y/N] "
    fi
    echo ""
    read -r -p "$_push_prompt" _push_confirm
    if [[ "$_push_confirm" =~ ^[Yy]$ ]]; then
      git -C "$PLUGIN_DB_DIR" push fork "$BRANCH"
      echo ""
      if [[ -n "$ACTIVE_PR_URL" ]]; then
        echo "PR updated: $ACTIVE_PR_URL"
      else
        echo "Open PR at: https://github.com/SteamDeckHomebrew/decky-plugin-database/compare/main...mdeguzis:decky-plugin-database:${BRANCH}?expand=1"
      fi
    else
      echo "Skipped. To push manually:"
      echo "  cd $PLUGIN_DB_DIR && git push \"$PLUGIN_DB_ORIGIN\" $BRANCH"
    fi
  fi
fi

# ─── Cleanup ───────────────────────────────────────────────────────────────────

rm -rf "$STAGING_DIR"
