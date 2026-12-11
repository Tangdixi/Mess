#!/bin/bash
# 出差途经不在 Claude 支持范围内的地区前，在员工 Mac 上屏蔽 Claude / Anthropic；回来后恢复。
# 设计为由内部工具以 root 身份非交互触发，也可以手动执行：
#
#   sudo ./claude-travel-block.sh on      # 开启屏蔽（重启后依然有效）
#   sudo ./claude-travel-block.sh off     # 解除屏蔽，恢复原状
#   sudo ./claude-travel-block.sh status  # 查看状态
#
# 退出码（供调用方判断）：
#   on / off ：0 = 成功并已校验；1 = 失败
#   status   ：0 = 已屏蔽；1 = 未屏蔽；3 = 只生效了一部分（建议重新执行 on 或 off）
#   2 = 参数错误；4 = 没有 root 权限
# 最后一行固定输出 RESULT=on|off|partial|error，方便程序解析；每次执行同时追加到 /var/log/claude-travel-block.log。
#
# 两层屏蔽：
#   1. /etc/hosts：把 Claude / Anthropic 的域名指向 0.0.0.0 和 ::
#   2. pf 防火墙：屏蔽 Anthropic 自有网段（AS399358）。挂在系统自带的 com.apple/* anchor 下，
#      不改 /etc/pf.conf；用 LaunchDaemon 保证开机后自动重新加载。
# 开着 VPN / 代理时，流量经加密隧道发往代理服务器，这两层都拦不住。

set -uo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin   # 被工具 / launchd 触发时 PATH 可能不完整

TAG="claude-travel-block"
ANCHOR="com.apple/${TAG}"
# 路径可用环境变量覆盖，仅用于测试
HOSTS="${CTB_HOSTS:-/etc/hosts}"
PF_FILE="${CTB_PF_FILE:-/etc/pf.anchors/${TAG}}"
PLIST="${CTB_PLIST:-/Library/LaunchDaemons/local.${TAG}.plist}"
LOG="${CTB_LOG:-/var/log/${TAG}.log}"
BEGIN="# >>> ${TAG} >>>"
END="# <<< ${TAG} <<<"

DOMAINS=(
  claude.ai www.claude.ai downloads.claude.ai cdn.claude.ai assets.claude.ai
  claude.com www.claude.com code.claude.com platform.claude.com docs.claude.com support.claude.com
  anthropic.com www.anthropic.com api.anthropic.com a-api.anthropic.com s-api.anthropic.com
  console.anthropic.com docs.anthropic.com statsig.anthropic.com auth.anthropic.com
  claudeusercontent.com www.claudeusercontent.com
  clau.de www.clau.de
  claude.site www.claude.site
)

# 160.79.104.0/21：按官方文档 platform.claude.com/docs/en/api/ip-addresses 核对
# 其余：Anthropic, PBC（AS399358）宣告的网段，更新：
#   whois -h whois.radb.net -- "-i origin AS399358" | awk '/^route6?:/{print $2}'
PREFIXES=(
  160.79.104.0/21 38.46.212.0/24 38.84.152.0/24 209.249.57.0/24
  2607:6bc0::/32
)

log() {
  echo "$*"
  { printf '%s [%s] %s\n' "$(date '+%F %T')" "${ACTION:-?}" "$*" >> "$LOG"; } 2>/dev/null || true
}

finish() {  # finish <RESULT> <exit code>
  log "RESULT=$1"
  exit "$2"
}

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "需要 root 权限：sudo $0 ${ACTION:-}" >&2
    echo "RESULT=error"
    exit 4
  fi
}

flush_dns() {
  dscacheutil -flushcache 2>/dev/null || true
  killall -HUP mDNSResponder 2>/dev/null || true
}

# pfctl 会往 stderr 打 ALTQ / “-f 可能清空规则”之类的固定提示，过滤掉，只留真正的错误
pf() {
  local out rc
  out="$(pfctl "$@" 2>&1)"; rc=$?
  printf '%s\n' "$out" | grep -vE 'ALTQ|could result in flushing|present in the main ruleset|/etc/pf.conf for further|^$' || true
  return $rc
}

hosts_has_block() { grep -qxF "$BEGIN" "$HOSTS" 2>/dev/null; }
pf_is_enabled()   { pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; }
pf_has_rules()    { pfctl -a "$ANCHOR" -s rules 2>/dev/null | grep -q '<claude>'; }
pf_has_block()    { pf_is_enabled && pf_has_rules; }

hosts_remove() {
  local tmp
  tmp="$(mktemp)" || return 1
  awk -v b="$BEGIN" -v e="$END" '$0==b{skip=1;next} $0==e{skip=0;next} !skip' "$HOSTS" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$HOSTS"   # 原地写回，保留 /etc/hosts 的属主和权限
  rm -f "$tmp"
}

hosts_add() {
  # 原文件最后一行没有换行时先补一个，避免标记行粘到上一行末尾
  if [ -s "$HOSTS" ] && [ -n "$(tail -c1 "$HOSTS")" ]; then echo >> "$HOSTS"; fi
  {
    echo "$BEGIN"
    for d in "${DOMAINS[@]}"; do
      printf '0.0.0.0 %s\n:: %s\n' "$d" "$d"
    done
    echo "$END"
  } >> "$HOSTS"
}

write_pf() {
  local list
  list="$(IFS=,; echo "${PREFIXES[*]}" | sed 's/,/, /g')"
  mkdir -p "$(dirname "$PF_FILE")"
  cat > "$PF_FILE" <<EOF
# ${TAG}：屏蔽 Anthropic 自有网段（AS399358）
table <claude> persist { ${list} }
block drop out quick to <claude>
block drop in quick from <claude>
EOF
}

write_plist() {
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.${TAG}</string>
  <key>ProgramArguments</key><array>
    <string>/bin/sh</string><string>-c</string>
    <string>/sbin/pfctl -a ${ANCHOR} -f ${PF_FILE} 2>/dev/null; /sbin/pfctl -s info 2>/dev/null | /usr/bin/grep -q 'Status: Enabled' || /sbin/pfctl -E 2>/dev/null; exit 0</string>
  </array>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
  chown root:wheel "$PLIST" && chmod 644 "$PLIST"
}

warn_proxy() {
  if scutil --proxy 2>/dev/null | grep -qE '(HTTPS?Enable|SOCKSEnable) : 1'; then
    log "提示：系统代理已开启，走代理的流量拦不住。"
  fi
  if ifconfig 2>/dev/null | grep -A3 '^utun' | grep -q 'inet 198\.18\.'; then
    log "提示：检测到疑似代理软件的虚拟网卡（198.18.x.x），开着代理时屏蔽不生效。"
  fi
}

# 仅在屏蔽已开启时做本地连通性验证，避免解除屏蔽或未屏蔽时主动外连 claude.ai
probe() {
  local code
  code="$(curl -m 5 -s -o /dev/null -w '%{http_code}' https://claude.ai 2>/dev/null)"
  if [ -z "$code" ] || [ "$code" = "000" ]; then
    log "连通性：claude.ai 无法连接"
  else
    log "连通性：claude.ai 可以连接（HTTP ${code}），可能正在走代理"
  fi
}

cmd_on() {
  need_root
  [ -f "${HOSTS}.bak-${TAG}" ] || cp -p "$HOSTS" "${HOSTS}.bak-${TAG}" || finish error 1
  hosts_remove && hosts_add || { log "写入 hosts 失败"; finish error 1; }
  write_pf || { log "写入防火墙规则文件失败"; finish error 1; }
  write_plist || { log "写入开机任务失败"; finish error 1; }
  launchctl bootout system "$PLIST" 2>/dev/null || true
  launchctl bootstrap system "$PLIST" 2>/dev/null || true
  # 若 RunAtLoad 尚未完成或未生效，兜底加载一次
  if ! pf_has_rules; then
    pf -a "$ANCHOR" -f "$PF_FILE" || { log "加载防火墙规则失败"; finish error 1; }
  fi
  if ! pf_is_enabled; then
    pf -E >/dev/null || true
  fi
  flush_dns
  if hosts_has_block && pf_has_block; then
    log "已开启 Claude 屏蔽：域名 ${#DOMAINS[@]} 个，网段 ${#PREFIXES[@]} 个，重启后仍有效。"
    warn_proxy
    probe
    finish on 0
  fi
  log "校验失败：hosts=$(hosts_has_block && echo 有 || echo 无)，pf规则=$(pf_has_rules && echo 有 || echo 无)，pf启用=$(pf_is_enabled && echo 是 || echo 否)"
  finish error 1
}

cmd_off() {
  need_root
  hosts_remove || { log "清理 hosts 失败"; finish error 1; }
  pf -a "$ANCHOR" -F all >/dev/null || true
  launchctl bootout system "$PLIST" 2>/dev/null || true
  rm -f "$PLIST" "$PF_FILE"
  flush_dns
  if ! hosts_has_block && ! pf_has_rules && [ ! -e "$PLIST" ]; then
    log "已解除 Claude 屏蔽（pf 防火墙保持开启，只剩 macOS 自带规则，不影响上网）。"
    finish off 0
  fi
  log "校验失败：仍有残留，hosts=$(hosts_has_block && echo 有 || echo 无)，pf规则=$(pf_has_rules && echo 有 || echo 无)"
  finish error 1
}

cmd_status() {
  need_root
  local h=0 p=0 l=0
  hosts_has_block && h=1
  pf_has_block && p=1
  [ -f "$PLIST" ] && l=1
  log "hosts 屏蔽：$([ $h = 1 ] && echo 开启 || echo 未开启)"
  log "防火墙屏蔽：$([ $p = 1 ] && echo "开启（$(pfctl -a "$ANCHOR" -t claude -T show 2>/dev/null | wc -l | tr -d ' ') 个网段）" || echo "未开启（规则=$(pf_has_rules && echo 有 || echo 无)，pf全局=$(pf_is_enabled && echo 启用 || echo 关闭)）")"
  log "开机自动生效：$([ $l = 1 ] && echo 是 || echo 否)"
  warn_proxy
  if [ $h = 1 ] && [ $p = 1 ] && [ $l = 1 ]; then
    probe
    finish on 0
  fi
  if [ $h = 0 ] && [ $p = 0 ] && [ $l = 0 ]; then finish off 1; fi
  finish partial 3
}

ACTION="${1:-}"
case "$ACTION" in
  on) cmd_on ;;
  off) cmd_off ;;
  status) cmd_status ;;
  *) echo "用法：sudo $0 on | off | status" >&2; echo "RESULT=error"; exit 2 ;;
esac
