#!/usr/bin/env bash
# ComfyUI 短命令（启停不需要 sudo，靠 polkit 规则 comfyui.rules 放行）
# 用法: comfy start|stop|restart     启停服务
#       comfy status                 服务状态 + HTTP + 任务队列
#       comfy log [行数]              不带行数：持续跟踪日志；带行数：打印最近 N 行
#       comfy -h                     显示本帮助
# 安装：ln -sfn /mnt/data/ComfyUI/local_service/comfy.sh ~/.local/bin/comfy
#       polkit 规则由 install_comfyui_service.sh 安装（一次性，需 sudo）

set -euo pipefail
URL=http://127.0.0.1:8189

case "${1:-}" in
    start|stop|restart) systemctl "$1" comfyui ;;
    status)
        systemctl status comfyui --no-pager -n 0 || true
        echo "http: $(curl -s --noproxy '*' -m 3 -o /dev/null -w '%{http_code}' $URL/system_stats || true)（000=无响应）"
        echo "queue: $(curl -s --noproxy '*' -m 3 $URL/queue | python3 -c 'import sys,json; d=json.load(sys.stdin); print("运行", len(d["queue_running"]), "排队", len(d["queue_pending"]))' 2>/dev/null || echo 无响应)" ;;
    log)
        if [ -n "${2:-}" ]; then journalctl -u comfyui -n "$2" --no-pager
        else journalctl -u comfyui -f; fi ;;
    -h|--help|help) sed -n '3,6p' "$(readlink -f "$0")" | sed 's/^# \{0,1\}//' ;;
    *) "$0" -h; exit 1 ;;
esac
