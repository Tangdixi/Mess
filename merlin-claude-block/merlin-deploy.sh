#!/bin/bash
# 从 Mac / Linux 通过 ssh 把 merlin-claude-block.sh 推到梅林路由器并执行。
#
#   ./merlin-deploy.sh <路由器地址> <ssh 端口> <on|off|status> [用户名，默认 admin]
#   例：./merlin-deploy.sh 192.168.50.1 1234 on dctang
#
# 说明：
# - status 仅只读调用路由器上已有脚本，不会覆盖远端文件。
# - on / off 在同一个 ssh 会话内完成上传 + 执行，避免触发梅林 SSH 暴力破解保护。
# - 不依赖 scp（部分梅林固件的 dropbear 不带 scp），用 ssh 管道写文件。
# - 退出码和最后一行 RESULT=... 原样透传路由器端脚本的结果；ssh 连接失败时退出码 5。

set -uo pipefail

if [ $# -lt 3 ]; then
  echo "用法：$0 <路由器地址> <ssh 端口> <on|off|status> [用户名]" >&2
  exit 2
fi

HOST="$1"; PORT="$2"; ACTION="$3"; USER_NAME="${4:-admin}"
case "$ACTION" in on|off|status) ;; *) echo "动作只能是 on / off / status" >&2; exit 2 ;; esac

DIR="$(cd "$(dirname "$0")" && pwd)"
LOCAL="${DIR}/merlin-claude-block.sh"
REMOTE="/jffs/scripts/merlin-claude-block.sh"
[ -f "$LOCAL" ] || { echo "找不到 $LOCAL（两个脚本要放在同一个目录）" >&2; exit 2; }

SSH=(ssh -p "$PORT" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "${USER_NAME}@${HOST}")

if [ "$ACTION" = "status" ]; then
  "${SSH[@]}" "if [ -x ${REMOTE} ]; then sh ${REMOTE} status; else echo '远端尚未部署 ${REMOTE}'; echo 'RESULT=off'; exit 1; fi"
else
  "${SSH[@]}" "mkdir -p /jffs/scripts && cat > ${REMOTE} && chmod 755 ${REMOTE} && sh ${REMOTE} ${ACTION}" < "$LOCAL"
fi
rc=$?
if [ $rc -eq 255 ]; then
  echo "ssh 连接失败：检查地址、端口、用户名；如果刚才连续试了好几次，可能触发了路由器的 SSH 暴力破解保护，等 1～2 分钟再试" >&2
  echo "RESULT=error"
  exit 5
fi
exit $rc
