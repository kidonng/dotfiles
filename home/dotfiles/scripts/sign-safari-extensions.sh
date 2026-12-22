#!/usr/bin/env bash
# Rebuild and sign the Surfingkeys and Refined GitHub Safari extensions
# with a free Apple Personal Team, then install them to ~/Applications.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TEAM_ID="${TEAM_ID:-6A8TA8CD5V}"
BUNDLE_PREFIX="${BUNDLE_PREFIX:-com.kidonng}"
APPS_DIR="${APPS_DIR:-$HOME/Applications}"
REPO_ROOT="${REPO_ROOT:-$HOME/dev/github.com}"

SK_REPO="$REPO_ROOT/brookhong/Surfingkeys"
RG_REPO="$REPO_ROOT/refined-github/refined-github"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

if command -v mise >/dev/null 2>&1; then
	tool() { mise exec -- "$@"; }
else
	tool() { "$@"; }
fi

if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "Apple Development"; then
	echo "No Apple Development signing identity found." >&2
	echo "Sign in to Xcode > Settings > Accounts and run this script again." >&2
	exit 1
fi

echo "==> Building Surfingkeys"
cd "$SK_REPO"
# The Safari content-script entry is gitignored and missing from the repo.
if [[ ! -f src/content_scripts/safari.js ]]; then
	printf "import { start } from './content.js';\n\nstart();\n" > src/content_scripts/safari.js
fi
if [[ ! -d node_modules ]]; then
	PUPPETEER_SKIP_DOWNLOAD=1 tool bun install
fi
browser=safari tool bun run build:prod

rm -rf build/Surfingkeys
xcrun safari-web-extension-converter dist/production/safari \
	--project-location build \
	--app-name Surfingkeys \
	--bundle-identifier "$BUNDLE_PREFIX.Surfingkeys" \
	--swift --macos-only --copy-resources --no-open --no-prompt
# The converter template doesn't implement Surfingkeys' native commands
# (clipboard, settings); keep the real handler in sync with it.
cp "$SCRIPT_DIR/SafariWebExtensionHandler.swift" \
	"build/Surfingkeys/Surfingkeys Extension/SafariWebExtensionHandler.swift"

SK_VERSION="$(jq -r .version package.json)"
rm -rf build/DerivedData
xcodebuild \
	-project build/Surfingkeys/Surfingkeys.xcodeproj \
	-scheme Surfingkeys \
	-configuration Release \
	-destination 'platform=macOS' \
	-derivedDataPath build/DerivedData \
	-allowProvisioningUpdates \
	CODE_SIGN_STYLE=Automatic \
	CODE_SIGN_IDENTITY="Apple Development" \
	DEVELOPMENT_TEAM="$TEAM_ID" \
	MARKETING_VERSION="$SK_VERSION" \
	build

echo "==> Building Refined GitHub"
cd "$RG_REPO"
if [[ ! -d node_modules ]]; then
	tool npm ci
fi
rm -rf distribution
tool npm run build:bundle

RG_VERSION="$(git describe --tags --abbrev=0)"
tmp="$(mktemp)"
jq --arg v "$RG_VERSION" '.version = $v' distribution/manifest.json > "$tmp"
mv "$tmp" distribution/manifest.json

# Personal Team Bundle IDs must not collide with upstream's.
sed -i '' -E \
	"s/(\"PRODUCT_BUNDLE_IDENTIFIER\": \")[^\"]*Refined-?GitHub(\\.Extension)?\"/\\1${BUNDLE_PREFIX}.RefinedGitHub\\2\"/g" \
	"safari/Refined GitHub.xcodeproj/project.xcproj"

rm -rf build/safari-build
xcodebuild \
	-project 'safari/Refined GitHub.xcodeproj' \
	-scheme 'Refined GitHub' \
	-configuration Release \
	-destination 'platform=macOS' \
	-derivedDataPath build/safari-build \
	-allowProvisioningUpdates \
	CODE_SIGN_STYLE=Automatic \
	CODE_SIGN_IDENTITY="Apple Development" \
	DEVELOPMENT_TEAM="$TEAM_ID" \
	MARKETING_VERSION="$RG_VERSION" \
	build

echo "==> Installing to $APPS_DIR"
mkdir -p "$APPS_DIR"
for src in \
	"$SK_REPO/build/DerivedData/Build/Products/Release/Surfingkeys.app" \
	"$RG_REPO/build/safari-build/Build/Products/Release/Refined GitHub.app"; do
	name="$(basename "$src")"
	dst="$APPS_DIR/$name"
	rm -rf "$dst"
	ditto "$src" "$dst"
	codesign --verify --deep --strict "$dst"
	# Register only the installed copy so Safari doesn't list the build product twice.
	for appex in "$src"/Contents/PlugIns/*.appex; do
		pluginkit -r "$appex" >/dev/null 2>&1 || true
	done
	"$LSREGISTER" -u "$src" >/dev/null 2>&1 || true
	"$LSREGISTER" -f "$dst"
	for appex in "$dst"/Contents/PlugIns/*.appex; do
		pluginkit -a "$appex"
	done
	printf '%s: ' "$name"
	codesign -dv --verbose=2 "$dst" 2>&1 |
		grep -E '^(Identifier|TeamIdentifier)=|^Authority=Apple Development' |
		tr '\n' ' '
	echo
done

echo "==> Done"
