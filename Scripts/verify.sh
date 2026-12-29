#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/signing.sh
tag=universal
if [[ "$#" -gt 0 && "$1" == "--native" ]]; then tag="$(uname -m)"; fi
version="$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
name="VoxSail-$version-$tag.zip"
mkdir -p artifacts
testdir="$(mktemp -d "$PWD/artifacts/verified.XXXXXXXX")"
archive="$PWD/dist/$name"
(
    cd dist
    shasum -a 256 -c "$name.sha256"
)
unzip -tq "$archive"
ditto -x -k "$archive" "$testdir"
mv "$testdir/声帆.app" "$testdir/Verified.app"
app="$testdir/Verified.app"
file="$app/Contents/MacOS/VoxSail"
plutil -lint "$app/Contents/Info.plist"
[[ ! -e "$app/Contents/Resources/LocalVoice.py" && ! -e "$app/Contents/Resources/LocalVoice.json" ]]
codesign --verify --deep --strict --verbose=2 "$app"
published="$PWD/dist/声帆.app"
if ! cmp -s "$file" "$published/Contents/MacOS/VoxSail"; then
    published="$PWD/dist/声帆 $version.app"
fi
cmp "$file" "$published/Contents/MacOS/VoxSail"
cmp "$app/Contents/Info.plist" "$published/Contents/Info.plist"
cmp "$app/Contents/Resources/VoxSail.icns" "$published/Contents/Resources/VoxSail.icns"
cmp Resources/Apache-2.0.txt "$app/Contents/Resources/Apache-2.0.txt"
cmp Resources/Apache-2.0.txt "$published/Contents/Resources/Apache-2.0.txt"
codesign --verify --deep --strict --verbose=2 "$published"
if [[ -e "$voxsail_sign_dir" || -L "$voxsail_sign_dir" ]]; then
    voxsail_local_signer
    voxsail_check_app "$app"
    voxsail_check_app "$published"
    echo '✓ 已核对构建产物与压缩包的固定签名'
fi
archs="$(xcrun lipo -archs "$file")"
if [[ "$tag" == universal ]]; then
    [[ "$archs" == "x86_64 arm64" || "$archs" == "arm64 x86_64" ]]
else
    [[ "$archs" == "$tag" ]]
fi
helper="Contents/Helpers/声帆试验窗.app"
plutil -lint "$app/$helper/Contents/Info.plist"
codesign --verify --strict "$app/$helper"
cmp "$app/$helper/Contents/Info.plist" "$published/$helper/Contents/Info.plist"
subprogram="$helper/Contents/MacOS/VoxSailTarget"
cmp "$app/$subprogram" "$published/$subprogram"
[[ "$(xcrun lipo -archs "$app/$subprogram")" == "$archs" ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$app/$helper/Contents/Info.plist")" == "$version" ]]
observed=""
transport=""
for arch in $archs; do
    nm -arch "$arch" -g "$file" > "$testdir/symbols.$arch"
    engine=swift
    if grep -q ' _vs_locate$' "$testdir/symbols.$arch"; then
        for symbol in abi locate changed boxes row_distances; do grep -q " _vs_${symbol}$" "$testdir/symbols.$arch"; done
        engine=rust
    fi
    path=webkit
    if grep -q ' _vs_rtc_create$' "$testdir/symbols.$arch"; then
        [[ "$engine" == rust ]]
        for symbol in create stop destroy answer confirm message begin_audio mute opus needs_idr h264 sent; do
            grep -q " _vs_rtc_${symbol}$" "$testdir/symbols.$arch"
        done
        cmp Resources/WebRTC-Notices.txt "$app/Contents/Resources/WebRTC-Notices.txt"
        cmp Resources/WebRTC-Notices.txt "$published/Contents/Resources/WebRTC-Notices.txt"
        path=native
    fi
    [[ -z "$transport" || "$path" == "$transport" ]]
    if [[ "$engine" == rust && "${VOXSAIL_RTC:-1}" == 1 ]]; then [[ "$path" == native ]]; fi
    transport="$path"
    [[ -z "$observed" || "$engine" == "$observed" ]]
    [[ "${VOXSAIL_ENGINE:-auto}" == auto || "$engine" == "$VOXSAIL_ENGINE" ]]
    observed="$engine"
done
echo "✓ 主程序和试验窗 ${archs}，计算核心 ${observed}，通话通道 ${transport}"
"$file" --check-media | tee "$testdir/media.txt"
"$file" --render-ui "$PWD/artifacts/release-ui" --live-only
mv "$app" "$testdir/verified-bundle"
printf '✓ 发布包自检完成，结果位于 %s\n' "$testdir"
