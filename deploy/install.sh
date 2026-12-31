#!/usr/bin/env bash
set -euo pipefail
umask 077

die() { printf '%s\n' "$*" >&2; exit 1; }

case "$#:${1:-}" in
    0:) mode=install ;;
    1:--update) mode=update ;;
    *) die '用法：bash deploy/install.sh 或 bash deploy/update.sh' ;;
esac

[[ $EUID != 0 && $(uname -s) == Linux ]] || die '请以已配置 Codex 的普通 Linux 用户运行。'
deploy=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
src="$deploy/../server"
base="$HOME/.local/share/dotchat"
config="$HOME/.config/dotchat"
unit="$HOME/.config/systemd/user/dotchat.service"
current="$base/server"
previous=

for tool in node npm curl flock systemctl; do
    command -v "$tool" >/dev/null || die "找不到 $tool，请先安装。"
done
node -e 'const [major,minor]=process.versions.node.split(".").map(Number);
    process.exit(major === 24 && minor >= 12 ? 0 : 1)' || die '需要 Node.js 24.12 或更新的 24.x。'
node_bin=$(type -P node)
codex_bin=$(type -P "${CODEX_BIN:-codex}") || die '找不到 Codex。请设置 CODEX_BIN 为可执行文件的绝对路径。'
[[ $node_bin == /* && $codex_bin == /* && -x $codex_bin ]] || die '请使用绝对路径配置 Node 与 Codex。'
systemctl --user show-environment >/dev/null || die '无法连接用户级 systemd，请检查当前登录会话。'

mkdir -p "$base/releases" "$base/data" "$config" "$(dirname -- "$unit")"
exec 9>"$base/install.lock"
flock -n 9 || die '已有安装或更新任务在运行。'
if [[ $mode == update ]]; then
    [[ -L $current && -f $unit && ! -L $unit && -f $config/server.env ]] ||
        die '没有找到完整安装，请检查用户、服务文件和配置。'
    previous=$(readlink -f -- "$current")
    [[ $previous == "$base/releases/"* && -f $previous/dist/src/main.js ]] ||
        die '当前版本路径异常，已停止更新。'
else
    [[ ! -e $current && ! -L $current && ! -e $unit && ! -L $unit ]] ||
        die '已有安装或同名文件，请检查后使用 bash deploy/update.sh。'
    if systemctl --user cat dotchat.service >/dev/null 2>&1; then
        die '已有同名 systemd 服务，请检查其来源。'
    fi
fi

# Build in isolation so a failed install cannot modify the running copy or its data.
release=$(mktemp -d "$base/releases/build.XXXXXXXX")
cleanup() {
    if [[ $(readlink -- "$current" || true) != "$release" ]]; then
        rm -rf -- "${release:?}"
    fi
}
trap cleanup EXIT
cp -R -- "$src"/{package.json,package-lock.json,tsconfig.json,src,test} "$release/"
cp -- "$deploy"/{health.sh,dotchat.service} "$release/"
(
    cd "$release"
    npm ci --include=dev
    npm run build
    test -f dist/src/main.js && test -f dist/src/pair.js || die '缺少服务或配对入口。'
    node --test dist/test/*.test.js
)

# Store only executable locations. Do not copy login-shell secrets to the unit.
path="${node_bin%/*}:${codex_bin%/*}:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
[[ $path != *"'"* && $path != *$'\n'* && $codex_bin != *"'"* && $codex_bin != *$'\n'* ]] ||
    die '可执行文件路径中不能有单引号或换行。'
printf "PATH='%s'\nCODEX_BIN='%s'\n" "$path" "$codex_bin" > "$release/runtime.env"
ln -s -- "$base/data" "$release/data"
if [[ ! -e $config/server.env ]]; then
    install -m 600 "$deploy/server.env.example" "$config/server.env"
fi

select_release() {
    ln -s -- "$1" "$release/next" &&
        mv -Tf -- "$release/next" "$current" &&
        install -m 600 "$2" "$unit" &&
        systemctl --user daemon-reload
}

if [[ $mode == update ]]; then
    cp -- "$unit" "$release/previous.service"
    if ! select_release "$release" "$release/dotchat.service" ||
        ! systemctl --user restart dotchat.service; then
        echo '更新失败，正在尝试恢复先前版本。' >&2
        select_release "$previous" "$release/previous.service" &&
            systemctl --user restart dotchat.service || die '恢复失败，请检查用户服务状态和日志。'
        die '已切回先前版本。请检查日志和配置，数据未回滚。'
    fi
    printf '先前版本保留在 %s\n' "$previous"
else
    select_release "$release" "$release/dotchat.service"
    systemctl --user enable --now dotchat.service ||
        die '启动失败。请检查用户服务日志，修复配置后重启 dotchat.service。'
fi
printf 'DotChat 已通过本地健康检查。配置在 %s/server.env。\n' "$config"
printf '确认 HTTPS 可用后，在 %s 目录执行 npm run pair -- https://example.org（替换域名）。\n' "$current"
