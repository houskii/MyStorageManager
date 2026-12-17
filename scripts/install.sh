#!/bin/bash
# curl -fsSL https://github.com/houskii/MyStorageManager/releases/latest/download/install.sh | bash
# The release copy pins the exact DMG. The repository copy reads the latest checksums.
set -euo pipefail

install_msm() (
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    fail() { echo "安装失败：$*" >&2; exit 1; }
    download() { curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 3 -o "$2" "$1"; }
    [[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "需要 Apple Silicon Mac"
    os=$(sw_vers -productVersion)
    [[ ${os%%.*} -ge 14 ]] || fail "需要 macOS 14 或更高版本"
    [[ $EUID -ne 0 ]] || fail "请使用普通用户运行，无需 sudo"
    repo=https://github.com/houskii/MyStorageManager/releases
    version='@VERSION@'
    digest='@SHA256@'
    dir=${MSM_APP_DIR:-/Applications}
    if [[ -z ${MSM_APP_DIR:-} && ! -e "$dir/MyStorageManager.app" ]] &&
       [[ ! -w "$dir" || -e "$HOME/Applications/MyStorageManager.app" ]]; then
        dir="$HOME/Applications"
    fi
    [[ "$dir" == /* ]] || fail "安装目录需要绝对路径"
    app="$dir/MyStorageManager.app"
    resources="$app/Contents/Resources"
    cli="$HOME/.local/bin/msm"
    skill="$HOME/.agents/skills/msm/SKILL.md"
    check_link() {
        if [[ -e "$1" || -L "$1" ]]; then
            [[ -L "$1" && $(readlink "$1") == "$2" ]] || fail "已有其他文件，请先移走 $1"
        fi
    }
    check_link "$cli" "$resources/bin/msm"
    check_link "$skill" "$resources/SKILL.md"
    mkdir -p "$dir"
    [[ -w "$dir" ]] || fail "无权写入 $dir"
    work=$(mktemp -d "$dir/.msm-install.XXXXXXXX")
    mounted=0
    committed=0
    cleanup() {
        if [[ $mounted == 1 ]]; then
            hdiutil detach "$work/volume" -quiet || { echo "请卸载 $work/volume 后手动清理 $work" >&2; return; }
        fi
        if [[ $committed == 0 ]]; then
            if [[ -e "$work/new-cli" ]]; then rm -f "$cli"; fi
            if [[ -e "$work/new-skill" ]]; then rm -f "$skill"; fi
            if [[ -e "$work/replacing" && ! -e "$work/MyStorageManager.app" && -d "$app" ]]; then
                mv "$app" "$work/MyStorageManager.app" || return
            fi
            if [[ -d "$work/old.app" ]]; then
                [[ ! -e "$app" ]] && mv "$work/old.app" "$app" || { echo "旧版保存在 $work/old.app" >&2; return; }
            fi
        fi
        rm -rf "$work"
    }
    trap cleanup EXIT
    trap 'exit 1' INT HUP TERM
    if [[ "$version" == @* ]]; then
        download "$repo/latest/download/SHA256SUMS" "$work/checksums"
        read -r digest filename < "$work/checksums"
        [[ "$filename" =~ ^MyStorageManager-([0-9]+\.[0-9]+\.[0-9]+)-arm64\.dmg$ ]] || fail "安装包名无效"
        version=${BASH_REMATCH[1]}
    fi
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || fail "校验值无效"
    dmg="$work/update.dmg"
    if [[ $# == 2 && "$1" == --dmg ]]; then
        cp "$2" "$dmg"
    elif [[ $# == 0 ]]; then
        download "$repo/download/v$version/MyStorageManager-$version-arm64.dmg" "$dmg"
    else
        fail "用法：bash install.sh [--dmg 本地安装包]"
    fi
    actual=$(shasum -a 256 "$dmg")
    [[ ${actual%% *} == "$digest" ]] || fail "安装包 SHA-256 不匹配"
    mkdir "$work/volume"
    hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$work/volume" -quiet
    mounted=1
    new="$work/MyStorageManager.app"
    ditto "$work/volume/MyStorageManager.app" "$new"
    hdiutil detach "$work/volume" -quiet
    mounted=0
    info() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist"; }
    codesign --verify --strict --deep "$new"
    codesign --verify --strict "$new/Contents/Resources/bin/msm"
    [[ $(info "$new" CFBundleIdentifier) == app.mystoragemanager.MyStorageManager &&
       $(info "$new" CFBundleShortVersionString) == "$version" &&
       -x "$new/Contents/Resources/bin/msm" && -s "$new/Contents/Resources/SKILL.md" ]] || fail "应用内容不完整"
    if [[ -e "$app" || -L "$app" ]]; then
        [[ ! -L "$app" && -d "$app" ]] || fail "目标路径已被占用"
        if lsof -t "$app/Contents/MacOS/MyStorageManager" >/dev/null 2>&1; then fail "请先退出 MyStorageManager"; fi
        codesign --verify --strict --deep "$app"
        requirement=$(codesign -dr - "$app" 2>&1 | sed -nE 's/^(# )?designated => //p')
        [[ -n "$requirement" ]] || fail "无法核对原应用签名"
        codesign --verify -R="$requirement" "$new" || fail "应用签名已变更"
        old_build=$(info "$app" CFBundleVersion)
        new_build=$(info "$new" CFBundleVersion)
        [[ "$old_build" =~ ^[0-9]+$ && "$new_build" =~ ^[0-9]+$ && "$old_build" -le "$new_build" ]] || fail "无法降级"
        mv "$app" "$work/old.app"
    fi
    touch "$work/replacing"
    mv "$new" "$app"
    mkdir -p "$(dirname "$cli")" "$(dirname "$skill")"
    if [[ ! -L "$cli" ]]; then ln -s "$resources/bin/msm" "$cli"; touch "$work/new-cli"; fi
    if [[ ! -L "$skill" ]]; then ln -s "$resources/SKILL.md" "$skill"; touch "$work/new-skill"; fi
    committed=1
    printf '已安装 MyStorageManager %s\n%s\n%s\n%s\n' "$version" "$app" "$cli" "$skill"
    echo '终端找不到 msm 时，可运行 export PATH="$HOME/.local/bin:$PATH"'
)

install_msm "$@"
