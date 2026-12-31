#!/usr/bin/env bash
# On a Mac with Xcode 26 and XcodeGen: bash ios/build.sh
set -euo pipefail
cd -- "$(dirname -- "$0")"
export COPYFILE_DISABLE=1

number="${GITHUB_RUN_NUMBER:-1}"
tag="${GITHUB_REF_NAME:-}"
artifact="DotChat-unsigned.ipa"
versions=("CURRENT_PROJECT_VERSION=$number")
if [[ "${GITHUB_REF_TYPE:-}" == tag ]]; then
  if ! [[ "$tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)(-[a-zA-Z0-9.-]+)?$ ]]; then
    echo 'Use a release tag such as v1.0.0 or v1.0.0-beta.1' >&2
    exit 2
  fi
  versions+=("MARKETING_VERSION=${BASH_REMATCH[1]}")
  artifact="DotChat-$tag-unsigned.ipa"
fi

xcodebuild -version
xcodegen generate --spec project.yml
plutil -lint Info.plist

out="$PWD/build"
mkdir -p "$out"
stage="$(mktemp -d "$out/stage.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
xcodebuild -project DotChat.xcodeproj -scheme DotChat \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$out/DerivedData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO "${versions[@]}" build

app="$out/DerivedData/Build/Products/Release-iphoneos/DotChat.app"
test -f "$app/Assets.car"
test -x "$app/DotChat"
test ! -e "$app/embedded.mobileprovision"
test ! -e "$app/_CodeSignature"
plutil -lint "$app/Info.plist"
test "$(plutil -extract DTPlatformName raw "$app/Info.plist")" = iphoneos
test "$(plutil -extract CFBundleExecutable raw "$app/Info.plist")" = DotChat
xcrun lipo "$app/DotChat" -verify_arch arm64

mkdir "$stage/Payload"
ditto --norsrc --noextattr "$app" "$stage/Payload/DotChat.app"
(
  cd "$stage"
  zip -qry "$artifact" Payload
  unzip -tq "$artifact"
  shasum -a 256 "$artifact" > SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
)
mkdir -p "$out/Unsigned"
mv "$stage/$artifact" "$stage/SHA256SUMS.txt" "$out/Unsigned/"
echo "Created $out/Unsigned/$artifact"
