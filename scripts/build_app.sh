#!/bin/zsh
# 构建 dist/MyStorageManager.app，并把 msm 命令行放进 Contents/Resources/bin。
# 签名：MSM_SIGN_IDENTITY > scripts/setup_signing.sh 生成的本机固定证书 > ad-hoc。
# 固定签名身份下，完全磁盘访问授权在重新构建后不会失效；ad-hoc 签名每次构建都会变，授权随之失效。
set -euo pipefail

SCRIPT_DIR=${0:A:h}
PROJECT_DIR=${SCRIPT_DIR:h}
DIST_DIR=${MSM_DIST_DIR:-"$PROJECT_DIR/dist"}
CONFIGURATION=${MSM_BUILD_CONFIGURATION:-release}
VERSION=${MSM_VERSION:-0.3.1}
BUILD_NUMBER=${MSM_BUILD_NUMBER:-11}

cd "$PROJECT_DIR"
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' && "$BUILD_NUMBER" =~ '^[1-9][0-9]*$' ]] || {
  echo "需要三段数字版本号和正整数构建号" >&2
  exit 2
}
mkdir -p "$DIST_DIR"
ICON_WORK=$(mktemp -d "$DIST_DIR/.build.XXXXXXXX")
trap 'rm -rf "$ICON_WORK"' EXIT
APP_DIR="$ICON_WORK/MyStorageManager.app"
arch -arm64 /usr/bin/swift build -c "$CONFIGURATION" --arch arm64 --product MyStorageManager
arch -arm64 /usr/bin/swift build -c "$CONFIGURATION" --arch arm64 --product msm
BIN_DIR=$(arch -arm64 /usr/bin/swift build -c "$CONFIGURATION" --arch arm64 --show-bin-path)

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/bin"
cp "$BIN_DIR/MyStorageManager" "$APP_DIR/Contents/MacOS/MyStorageManager"
cp "$BIN_DIR/msm" "$APP_DIR/Contents/Resources/bin/msm"

SPARKLE="$PROJECT_DIR/.build/artifacts/sparkle/Sparkle"
FRAMEWORK="$APP_DIR/Contents/Frameworks/Sparkle.framework"
mkdir -p "$APP_DIR/Contents/Frameworks"
ditto "$SPARKLE/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$FRAMEWORK"
cp "$SPARKLE/LICENSE" "$APP_DIR/Contents/Resources/Sparkle-LICENSE"
cp "$PROJECT_DIR/skills/msm/SKILL.md" "$APP_DIR/Contents/Resources/SKILL.md"
mkdir -p "$ICON_WORK/AppIcon.iconset"
arch -arm64 /usr/bin/swift "$PROJECT_DIR/scripts/generate_icon.swift" "$ICON_WORK/AppIcon-1024.png"
for entry in "16 icon_16x16.png" "32 icon_16x16@2x.png" "32 icon_32x32.png" "64 icon_32x32@2x.png" "128 icon_128x128.png" "256 icon_128x128@2x.png" "256 icon_256x256.png" "512 icon_256x256@2x.png" "512 icon_512x512.png" "1024 icon_512x512@2x.png"; do
  dimensions=${entry%% *}
  filename=${entry#* }
  sips -z "$dimensions" "$dimensions" "$ICON_WORK/AppIcon-1024.png" --out "$ICON_WORK/AppIcon.iconset/$filename" >/dev/null
done
iconutil -c icns "$ICON_WORK/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleDisplayName</key><string>MyStorageManager</string>
  <key>CFBundleExecutable</key><string>MyStorageManager</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>app.mystoragemanager.MyStorageManager</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>MyStorageManager</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>SUFeedURL</key><string>https://github.com/houskii/MyStorageManager/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>$(cat Config/UpdatePublicKey.txt)</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>SUAutomaticallyUpdate</key><false/>
  <key>SUAllowsAutomaticUpdates</key><false/>
  <key>SUEnableSystemProfiling</key><false/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppDataUsageDescription</key><string>用于统计其他应用缓存目录的大小，所有数据只保存在本机。</string>
</dict>
</plist>
PLIST

plutil -lint "$APP_DIR/Contents/Info.plist"
IDENTITY=${MSM_SIGN_IDENTITY:--}
LABEL=$IDENTITY
# 跑过 scripts/setup_signing.sh 时默认用本机固定证书。证书是自签名的，系统不信任，
# codesign 只认搜索列表里的钥匙串：签名期间临时加入用户搜索列表，签完恢复。
LOCAL_KEYCHAIN="$HOME/Library/Keychains/msm-signing.keychain-db"
LOCAL_PASSWORD="$HOME/Library/Application Support/MyStorageManager-signing/keychain-password"
if [[ -z ${MSM_SIGN_IDENTITY:-} && -f "$LOCAL_KEYCHAIN" && -f "$LOCAL_PASSWORD" ]]; then
  security unlock-keychain -p "$(<"$LOCAL_PASSWORD")" "$LOCAL_KEYCHAIN"
  IDENTITY=$(security find-identity -p codesigning "$LOCAL_KEYCHAIN" | awk '/"MyStorageManager Local Signing"/ { print $2; exit }')
  [[ -n $IDENTITY ]] || { echo "签名钥匙串里没有找到证书：$LOCAL_KEYCHAIN" >&2; exit 1 }
  LABEL="MyStorageManager Local Signing（$IDENTITY）"
  ORIGINAL_KEYCHAINS=("${(@f)$(security list-keychains -d user | sed 's/^ *"//; s/"$//')}")
  trap 'security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}"; rm -rf "$ICON_WORK"' EXIT
  security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}" "$LOCAL_KEYCHAIN"
fi
if [[ "$IDENTITY" == "-" && ${MSM_RELEASE:-0} == 1 ]]; then
  echo "发布需要固定的代码签名证书" >&2
  exit 1
fi
# Developer ID builds need hardened runtime and a secure timestamp. The local
# self-signed certificate has no Apple Team ID for library validation.
typeset -a SIGN HOST_OPTIONS
SIGN=(--force --sign "$IDENTITY")
HOST_OPTIONS=()
if [[ -n ${MSM_SIGN_IDENTITY:-} && "$IDENTITY" != "-" ]]; then
  SIGN+=(--timestamp)
  HOST_OPTIONS+=(--options runtime)
fi
xattr -cr "$APP_DIR"
while IFS= read -r -d '' code; do
  if file -b "$code" | grep -q 'Mach-O'; then
    codesign "${SIGN[@]}" --preserve-metadata=entitlements --options runtime "$code"
  fi
done < <(find "$FRAMEWORK/Versions" -type f -print0)
while IFS= read -r -d '' bundle; do
  codesign "${SIGN[@]}" --preserve-metadata=entitlements --options runtime "$bundle"
done < <(find "$FRAMEWORK/Versions" -depth -type d \( -name '*.xpc' -o -name '*.app' \) -print0)
codesign "${SIGN[@]}" --options runtime "$FRAMEWORK"
CLI="$APP_DIR/Contents/Resources/bin/msm"
codesign "${SIGN[@]}" "${HOST_OPTIONS[@]}" --identifier app.mystoragemanager.MyStorageManager.msm "$CLI"
codesign "${SIGN[@]}" "${HOST_OPTIONS[@]}" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
codesign --verify --strict "$CLI"
MSM_HOME="$ICON_WORK/test-home" "$CLI" help >/dev/null
OUTPUT="$DIST_DIR/MyStorageManager.app"
if [[ -e "$OUTPUT" ]]; then
  mv "$OUTPUT" "$ICON_WORK/previous.app"
fi
if ! mv "$APP_DIR" "$OUTPUT"; then
  [[ ! -d "$ICON_WORK/previous.app" ]] || mv "$ICON_WORK/previous.app" "$OUTPUT"
  exit 1
fi
echo "已生成 $OUTPUT（签名：${LABEL}）"
