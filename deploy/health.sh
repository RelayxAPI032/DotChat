#!/usr/bin/env bash
set -eu

# systemd supplies the same environment to this check and the main process.
for ((attempt = 1; attempt <= 15; attempt++)); do
    if curl -q --silent --fail --noproxy '*' --max-time 1 \
        "http://127.0.0.1:${PORT:-8787}/health" >/dev/null; then
        exit 0
    fi
    sleep 1
done
echo 'DotChat 本机健康检查未通过。请检查服务日志和端口配置。' >&2
exit 1
