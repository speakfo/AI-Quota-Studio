#!/bin/bash
# Builds an ad-hoc signed release, publishes it on GitHub and updates the Homebrew cask.
#
#   scripts/release.sh            # build, zip, tag, GitHub release, update the tap
#   scripts/release.sh --dry-run  # build and zip only, publish nothing
#
# The version is MARKETING_VERSION from the project; bump it in Xcode first.
# Requires: Xcode, gh (signed in), a clean git tree for a real release.
# A release that failed halfway is finished by running the script again on the
# same commit: an existing tag on HEAD is reused and the zip is re-uploaded.

set -euo pipefail

REPO="speakfo/AI-Quota-Studio"
TAP_REPO="speakfo/homebrew-tap"
CASK="ai-quota-studio"
APP_NAME="AI Quota Studio"

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; }

# Anything but these two forms must not fall through to a real release.
DRY_RUN=0
if (( $# > 1 )); then
    echo "error: too many arguments: $*" >&2; usage >&2; exit 2
elif (( $# == 1 )); then
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument: '$1'" >&2; usage >&2; exit 2 ;;
    esac
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build/release"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$ROOT"

SETTINGS="$(xcodebuild -project "$APP_NAME.xcodeproj" -scheme "$APP_NAME" -configuration Release \
    -derivedDataPath "$BUILD/DerivedData.noindex" -showBuildSettings 2>/dev/null)"
setting() { awk -v k="$1" '$1 == k { print $3; exit }' <<< "$SETTINGS"; }

VERSION="$(setting MARKETING_VERSION)"
BUNDLE_ID="$(setting PRODUCT_BUNDLE_IDENTIFIER)"
MIN_MACOS="$(setting MACOSX_DEPLOYMENT_TARGET)"
# xcodebuild may print an error and still exit 0: never build "v" with an empty version.
if [[ -z "$VERSION" || -z "$BUNDLE_ID" || -z "$MIN_MACOS" ]]; then
    echo "error: could not read build settings; run: xcodebuild -showBuildSettings" >&2
    exit 1
fi
TAG="v$VERSION"
ZIP="AI-Quota-Studio-$VERSION.zip"

echo "==> $APP_NAME $VERSION ($BUNDLE_ID)"

if [[ "$BUNDLE_ID" == com.example.* ]]; then
    echo "error: set BUNDLE_ID_PREFIX in Config/Local.xcconfig" >&2
    exit 1
fi

if (( ! DRY_RUN )); then
    [[ -z "$(git status --porcelain)" ]] || { echo "error: working tree is not clean" >&2; exit 1; }
    gh auth status >/dev/null 2>&1 || { echo "error: run 'gh auth login'" >&2; exit 1; }
    if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
        if [[ "$(git rev-list -n 1 "$TAG")" != "$(git rev-parse HEAD)" ]]; then
            echo "error: tag $TAG is on another commit; bump MARKETING_VERSION" >&2
            exit 1
        fi
        echo "==> Tag $TAG is already on HEAD: finishing that release"
    fi
fi

echo "==> Building"
rm -rf "$BUILD"
# Ad-hoc signature whatever Local.xcconfig says; no get-task-allow in a release.
xcodebuild -project "$APP_NAME.xcodeproj" -scheme "$APP_NAME" -configuration Release \
    -derivedDataPath "$BUILD/DerivedData.noindex" -destination "generic/platform=macOS" \
    DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    clean build -quiet

APP="$BUILD/DerivedData.noindex/Build/Products/Release/$APP_NAME.app"
codesign --verify --deep --strict "$APP"
# Captured first: under pipefail, `grep -q` exiting early could make codesign
# fail with SIGPIPE and the check pass by mistake.
ENTITLEMENTS="$(codesign -d --entitlements - "$APP" "$APP/Contents/PlugIns/"*.appex 2>/dev/null)"
if grep -q get-task-allow <<< "$ENTITLEMENTS"; then
    echo "error: get-task-allow in the release build" >&2
    exit 1
fi

echo "==> Packing $ZIP"
ditto -c -k --keepParent "$APP" "$BUILD/$ZIP"
SHA256="$(shasum -a 256 "$BUILD/$ZIP" | awk '{ print $1 }')"
echo "    sha256 $SHA256"

# Not registered with LaunchServices, and .noindex keeps Spotlight out of DerivedData:
# otherwise search shows a second copy next to /Applications.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -u "$APP" 2>/dev/null || true

CASK_FILE="$BUILD/$CASK.rb"
cat > "$CASK_FILE" <<EOF
cask "$CASK" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/$REPO/releases/download/v#{version}/AI-Quota-Studio-#{version}.zip"
  name "$APP_NAME"
  desc "Menu bar app and widgets for Claude Code, Antigravity and Codex quota usage"
  homepage "https://github.com/$REPO"

  # The symbol only names the major release; the app needs 26.5 or later.
  depends_on macos: :tahoe

  app "$APP_NAME.app"

  # The app is signed ad-hoc and not notarized: without this Gatekeeper refuses to open it.
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "$APP_NAME.app"], chdir: "{{appdir}}"
  end

  uninstall quit: "$BUNDLE_ID"

  zap trash: [
    "~/Library/Application Support/AIQuota",
    "~/Library/Containers/$BUNDLE_ID.AIQuotaWidget",
    "~/Library/Preferences/$BUNDLE_ID.plist",
  ]

  caveats "AI Quota Studio requires macOS $MIN_MACOS or later."
end
EOF

if (( DRY_RUN )); then
    echo "==> Dry run: $BUILD/$ZIP and $CASK_FILE are ready, nothing published"
    exit 0
fi

echo "==> Publishing $TAG"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || git tag "$TAG"
git push origin "$TAG"
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    # Left by a failed run: the new build has a different checksum, and the
    # cask below is made for it.
    gh release upload "$TAG" "$BUILD/$ZIP" --repo "$REPO" --clobber
    # An interrupted create may leave a draft, whose download URL the cask cannot use.
    gh release edit "$TAG" --repo "$REPO" --draft=false >/dev/null
else
    gh release create "$TAG" "$BUILD/$ZIP" --repo "$REPO" --title "$APP_NAME $VERSION" \
        --notes "Install: \`brew tap ${TAP_REPO%%/*}/${TAP_REPO#*/homebrew-} && brew install --cask $CASK\`"
fi

echo "==> Updating $TAP_REPO"
TAP="$BUILD/tap"
# HTTPS auth through gh (no SSH needed); same author as this repository.
GIT_AUTH=(-c credential.helper= -c credential.helper='!gh auth git-credential')
git "${GIT_AUTH[@]}" clone --quiet "https://github.com/$TAP_REPO.git" "$TAP"
TAP_GIT=(git -C "$TAP" "${GIT_AUTH[@]}"
         -c user.name="$(git config user.name)" -c user.email="$(git config user.email)")
mkdir -p "$TAP/Casks"
cp "$CASK_FILE" "$TAP/Casks/$CASK.rb"
"${TAP_GIT[@]}" add "Casks/$CASK.rb"
if "${TAP_GIT[@]}" diff --cached --quiet; then
    echo "    the tap already has this cask"
else
    "${TAP_GIT[@]}" commit --quiet -m "$CASK $VERSION"
    "${TAP_GIT[@]}" push --quiet
fi

echo "==> Done: brew tap ${TAP_REPO%%/*}/${TAP_REPO#*/homebrew-} && brew install --cask $CASK"
