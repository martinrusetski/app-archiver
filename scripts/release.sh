#!/bin/bash
# Releases a new version of App Archiver.
#
#   scripts/release.sh 0.6.0               a version number
#   scripts/release.sh patch|minor|major   the next one after VERSION
#   scripts/release.sh minor --notes FILE  notes from a file instead of the editor
#   scripts/release.sh minor --dry-run     run the checks and show the notes, change nothing
#
# Checks that main is clean and matches GitHub, runs the tests, drafts release notes from the
# commits since the last tag and opens them in $VISUAL or $EDITOR (nano if neither is set). Then it
# sets VERSION, commits, tags, pushes both, waits for the release workflow, and checks that the
# release, the appcast and the Homebrew cask all have the new version.
set -euo pipefail
START_DIR="$PWD"
cd "$(dirname "$0")/.."

REPO="martinrusetski/app-archiver"
TAP="martinrusetski/homebrew-tap"

fail() { echo "release: $*" >&2; exit 1; }

# MARK: Arguments

TARGET=""
NOTES_FILE=""
DRY_RUN=false
while [ $# -gt 0 ]; do
    case "$1" in
        --notes)
            NOTES_FILE="${2:?--notes needs a file}"
            case "$NOTES_FILE" in /*) ;; *) NOTES_FILE="$START_DIR/$NOTES_FILE" ;; esac
            [ -f "$NOTES_FILE" ] || fail "no file at $NOTES_FILE"
            shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) fail "unknown option $1" ;;
        *) [ -z "$TARGET" ] || fail "give one version"; TARGET="$1"; shift ;;
    esac
done
[ -n "$TARGET" ] || fail "give a version, such as 0.6.0, or patch, minor or major"

CURRENT="$(tr -d '[:space:]' < VERSION)"
IFS=. read -r MAJOR MINOR PATCH <<< "$CURRENT"
case "$TARGET" in
    patch) NEW="$MAJOR.$MINOR.$((PATCH + 1))" ;;
    minor) NEW="$MAJOR.$((MINOR + 1)).0" ;;
    major) NEW="$((MAJOR + 1)).0.0" ;;
    *) NEW="${TARGET#v}" ;;
esac
TAG="v$NEW"
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$NEW isn't a version such as 0.6.0"
[ "$NEW" != "$CURRENT" ] && [ "$(printf '%s\n%s\n' "$CURRENT" "$NEW" | sort -V | tail -1)" = "$NEW" ] \
    || fail "$NEW isn't newer than $CURRENT"

# MARK: Checks

command -v gh > /dev/null || fail "needs the GitHub CLI (gh)"
gh auth status > /dev/null 2>&1 || fail "gh isn't signed in"
[ "$(git branch --show-current)" = main ] || fail "switch to main first"
[ -z "$(git status --porcelain)" ] || fail "commit or stash your changes first"
git fetch --quiet --tags origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
    || fail "main differs from GitHub's main. Pull or push first"
git rev-parse --quiet --verify "refs/tags/$TAG" > /dev/null && fail "$TAG already exists"

LAST_TAG="$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
RANGE="${LAST_TAG:+$LAST_TAG..}HEAD"
CHANGES="$(git log --no-merges --format='- %s' "$RANGE" | grep -v -e '^- Update appcast for ' -e '^- Release [0-9]' || true)"
[ -n "$CHANGES" ] || fail "nothing has changed since $LAST_TAG"

echo "Releasing $NEW (now $CURRENT), with $(printf '%s\n' "$CHANGES" | wc -l | tr -d ' ') commit(s) since ${LAST_TAG:-the start}."

# MARK: Release notes

DRAFT="$(mktemp -t app-archiver-notes)"
trap 'rm -f "$DRAFT"' EXIT
if [ -n "$NOTES_FILE" ]; then
    cp "$NOTES_FILE" "$DRAFT"
else
    {
        echo "# Release notes for $NEW. They show on GitHub and in the update window."
        echo "# Rewrite the commits below as changes a user would notice. Lines starting"
        echo "# with # are dropped. Save an empty file to stop."
        echo
        printf '%s\n' "$CHANGES"
    } > "$DRAFT"
    if $DRY_RUN; then
        :
    elif [ -t 0 ] && [ -t 1 ]; then
        ${VISUAL:-${EDITOR:-nano}} "$DRAFT"
    else
        fail "no terminal to edit the notes in. Write them to a file and pass --notes FILE"
    fi
fi
NOTES="$(grep -v '^#' "$DRAFT" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' | sed '/./,$!d')"
[ -n "$NOTES" ] || fail "the notes are empty, so nothing was released"

echo
echo "Notes:"
printf '%s\n' "$NOTES" | sed 's/^/  /'
echo

if $DRY_RUN; then
    echo "Dry run: the checks passed. Nothing was changed."
    exit 0
fi

# MARK: Tests, commit, tag, push

echo "Running the tests..."
swift test > "$DRAFT.log" 2>&1 || { tail -30 "$DRAFT.log"; fail "the tests failed, so nothing was released"; }
rm -f "$DRAFT.log"

printf '%s\n' "$NEW" > VERSION
git add VERSION
git commit --quiet -m "Release $NEW"
printf '%s\n\n%s\n' "$NEW" "$NOTES" | git tag -a "$TAG" -F -
# Both or neither, so the tag never points at a commit GitHub's main doesn't have.
git push --quiet --atomic origin main "$TAG" || {
    git tag -d "$TAG" > /dev/null
    git reset --quiet --hard HEAD~1
    fail "the push failed. The release commit and tag were undone"
}
echo "Pushed $TAG."

# MARK: Watch and check

echo "Waiting for the release workflow..."
RUN=""
for _ in $(seq 1 30); do
    RUN="$(gh run list -R "$REPO" --workflow release.yml --branch "$TAG" -L 1 --json databaseId --jq '.[0].databaseId // empty')"
    [ -n "$RUN" ] && break
    sleep 5
done
[ -n "$RUN" ] || fail "the release workflow didn't start. See https://github.com/$REPO/actions"
if ! gh run watch "$RUN" -R "$REPO" --exit-status --interval 20 > /dev/null; then
    echo "The release workflow failed: https://github.com/$REPO/actions/runs/$RUN" >&2
    echo "Fix the cause, then run: gh run rerun $RUN -R $REPO --failed" >&2
    echo "A rerun reuses a DMG that was already published." >&2
    exit 1
fi

DMG="AppArchiver-$TAG.dmg"
gh release view "$TAG" -R "$REPO" --json isDraft,assets \
    --jq "select(.isDraft == false) | .assets[].name" | grep -qx "$DMG" \
    || fail "the release has no $DMG, or is still a draft"
gh api "repos/$REPO/contents/appcast.xml?ref=main" --jq .content | base64 --decode \
    | grep -q "<sparkle:shortVersionString>$NEW</sparkle:shortVersionString>" \
    || fail "the appcast on main doesn't list $NEW"
gh api "repos/$TAP/contents/Casks/app-archiver.rb?ref=main" --jq .content | base64 --decode \
    | grep -q "version \"$NEW\"" \
    || fail "the cask in $TAP isn't at $NEW"
git pull --quiet --ff-only origin main

echo "Released $NEW: https://github.com/$REPO/releases/tag/$TAG"
echo "The appcast and the Homebrew cask list it, so Sparkle and brew upgrade offer it now."
