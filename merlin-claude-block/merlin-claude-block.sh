#!/bin/sh
# Asuswrt-Merlin 路由器：屏蔽 Claude / Anthropic（整个局域网 + 路由器自身）。
# BusyBox ash 下运行，只用 POSIX sh 语法。
#
#   sh /jffs/scripts/merlin-claude-block.sh on        # 开启屏蔽（重启 / 防火墙重载后自动恢复）
#   sh /jffs/scripts/merlin-claude-block.sh off       # 解除屏蔽（连同旧版手写规则一起清掉）
#   sh /jffs/scripts/merlin-claude-block.sh status    # 查看状态
#   （apply-fw 由 firewall-start 钩子调用，不需要手动执行）
#
# 退出码：on/off 0=成功并已校验，1=失败；status 0=已屏蔽，1=未屏蔽，3=部分生效；2=参数错误
# 最后一行固定输出 RESULT=on|off|partial|error。日志：/jffs/merlin-claude-block.log
#
# 三层（沿用运维原有方案，补齐缺口）：
#   1. IP：自建链 CLAUDE_BLOCK 挂到 FORWARD（局域网设备）和 OUTPUT（路由器自身），
#      拒绝发往 Anthropic 网段的流量；路由器开了 IPv6 时 ip6tables 同样处理。
#   2. 关键字：443 端口 TCP（TLS SNI）与 UDP（QUIC）前 4KB 出现目标完整域名就拦截。
#      内核支持 connbytes 时只检查每条连接的前 4KB，减少 CPU 占用。
#   3. DNS：dnsmasq 对这些域名及所有子域名直接返回“不存在”。
# 首次 on 会迁移旧版手写规则（firewall-start 里的 anthropic-block 段、旧 iptables 规则、
# dnsmasq.conf.add 里的旧 address 行），改动前先备份为 *.bak-merlin-claude-block-时间。

# ssh 远程执行（非交互）时 PATH 很短，找不到 /usr/sbin 下的 iptables、/sbin 下的 service，必须补全
export PATH="${MCB_PATH:-/bin:/usr/bin:/sbin:/usr/sbin:/opt/sbin:/opt/bin}"   # MCB_PATH 仅测试时覆盖
# 交互登录时由 /etc/profile 设置；ssh 远程执行时可能没有，iptables 等程序会加载不了库
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-/lib:/usr/lib:/lib/aarch64}"

TAG="merlin-claude-block"
JFFS="${MCB_JFFS:-/jffs}"   # 仅测试时覆盖
SELF="${JFFS}/scripts/${TAG}.sh"
DNSMASQ_ADD="${JFFS}/configs/dnsmasq.conf.add"
FW_HOOK="${JFFS}/scripts/firewall-start"
LOG="${JFFS}/${TAG}.log"
CHAIN="CLAUDE_BLOCK"
BEGIN="# >>> ${TAG} >>>"
END="# <<< ${TAG} <<<"
LEGACY_BEGIN="# BEGIN anthropic-block"
LEGACY_END="# END anthropic-block"

DOMAINS="claude.ai claude.com anthropic.com claudeusercontent.com clau.de claude.site"
# 使用完整域名作为关键字，既覆盖 clau.de / claude.site，又避免误杀无关站点
KEYWORDS="$DOMAINS"
# 160.79.104.0/21：运维按官方文档 platform.claude.com/docs/en/api/ip-addresses 核对（2026-11-06）
# 其余：Anthropic, PBC（AS399358）宣告的网段（2026-11 查询），更新：
#   whois -h whois.radb.net -- "-i origin AS399358" | awk '/^route6?:/{print $2}'
PREFIXES4="160.79.104.0/21 38.46.212.0/24 38.84.152.0/24 209.249.57.0/24"
PREFIXES6="2607:6bc0::/32"

ACTION="${1:-}"

log() {
  echo "$*"
  echo "$(date '+%Y-%m-%d %H:%M:%S') [${ACTION}] $*" >> "$LOG" 2>/dev/null
}
finish() { log "RESULT=$1"; exit "$2"; }
# 不用 command -v / type：华硕固件的 BusyBox ash 可能裁掉了这些内置命令，直接在 PATH 里找可执行文件
have() {
  _old_ifs="$IFS"; IFS=:
  for _d in $PATH; do
    if [ -n "$_d" ] && [ -x "$_d/$1" ] && [ ! -d "$_d/$1" ]; then IFS="$_old_ifs"; return 0; fi
  done
  IFS="$_old_ifs"; return 1
}
count() { echo $1 | wc -w | tr -d ' '; }

backup() {  # 只在本脚本第一次改动这个文件前备份一次，保留最原始的状态
  [ -f "$1" ] || return 0
  ls "$1".bak-"${TAG}"-* >/dev/null 2>&1 && return 0
  cp -p "$1" "$1.bak-${TAG}-${STAMP}"
}
STAMP="$(date '+%Y%m%d%H%M%S')"

# 删除文件中两条标记行之间（含标记）的内容
strip_between() {  # strip_between <文件> <开始标记> <结束标记>
  [ -f "$1" ] || return 0
  grep -qxF "$2" "$1" || return 0
  awk -v b="$2" -v e="$3" '$0==b{skip=1;next} $0==e{skip=0;next} !skip' "$1" > "$1.tmp.$$" && cat "$1.tmp.$$" > "$1"
  rm -f "$1.tmp.$$"
}

ensure_newline() {
  if [ -s "$1" ] && [ -n "$(tail -c1 "$1")" ]; then echo >> "$1"; fi
}

# ---------- 旧版手写规则（迁移 / 清理） ----------
legacy_dns_lines() {  # 不在本脚本标记块里的旧 address 行
  [ -f "$DNSMASQ_ADD" ] || return 0
  awk -v b="$BEGIN" -v e="$END" '$0==b{inb=1;next} $0==e{inb=0;next} !inb' "$DNSMASQ_ADD" \
    | grep -E '^address=/(claude\.ai|claude\.com|anthropic\.com|claudeusercontent\.com|clau\.de|claude\.site)/'
}

legacy_fw_rules() {  # 直接挂在 FORWARD / OUTPUT 上、不属于 CLAUDE_BLOCK 的旧规则（iptables -S 格式）
  ipt="$1"
  have "$ipt" || return 0
  $ipt -S 2>/dev/null | grep -E '^-A (FORWARD|OUTPUT) ' \
    | grep -E '160\.79\.10[4-9]\.|160\.79\.11[01]\.|2607:6bc0|--string "?(claude|anthropic|clau\.de)"?'
}

legacy_present() {
  [ -f "$FW_HOOK" ] && grep -qxF "$LEGACY_BEGIN" "$FW_HOOK" && return 0
  [ -n "$(legacy_dns_lines)" ] && return 0
  [ -n "$(legacy_fw_rules iptables)" ] && return 0
  [ -n "$(legacy_fw_rules ip6tables)" ] && return 0
  return 1
}

legacy_remove() {
  if [ -f "$FW_HOOK" ] && grep -qxF "$LEGACY_BEGIN" "$FW_HOOK"; then
    backup "$FW_HOOK"
    strip_between "$FW_HOOK" "$LEGACY_BEGIN" "$LEGACY_END"
    log "已移除 firewall-start 里的旧版 anthropic-block 段（备份：$(basename "$FW_HOOK").bak-${TAG}-${STAMP}）"
  fi
  if [ -n "$(legacy_dns_lines)" ]; then
    backup "$DNSMASQ_ADD"
    awk -v b="$BEGIN" -v e="$END" '
      $0==b{inb=1} $0==e{inb=0; print; next}
      !inb && $0 ~ /^address=\/(claude\.ai|claude\.com|anthropic\.com|claudeusercontent\.com|clau\.de|claude\.site)\// {next}
      {print}' "$DNSMASQ_ADD" > "$DNSMASQ_ADD.tmp.$$" && cat "$DNSMASQ_ADD.tmp.$$" > "$DNSMASQ_ADD"
    rm -f "$DNSMASQ_ADD.tmp.$$"
    log "已移除 dnsmasq.conf.add 里的旧版 address 行"
  fi
  for ipt in iptables ip6tables; do
    n=0
    legacy_fw_rules "$ipt" | sed 's/^-A /-D /' > "/tmp/${TAG}.del.$$"
    while IFS= read -r rule; do
      eval "$ipt $rule" 2>/dev/null && n=$((n + 1))
    done < "/tmp/${TAG}.del.$$"
    rm -f "/tmp/${TAG}.del.$$"
    [ "$n" -gt 0 ] && log "已删除 ${ipt} 旧规则 ${n} 条"
  done
  return 0
}

# ---------- DNS ----------
dns_add() {
  mkdir -p "${JFFS}/configs"
  touch "$DNSMASQ_ADD"
  strip_between "$DNSMASQ_ADD" "$BEGIN" "$END"
  ensure_newline "$DNSMASQ_ADD"
  {
    echo "$BEGIN"
    for d in $DOMAINS; do echo "address=/${d}/"; done   # 不写 IP = 该域名及子域名一律返回“不存在”
    echo "$END"
  } >> "$DNSMASQ_ADD"
}
dns_has() { [ -f "$DNSMASQ_ADD" ] && grep -qxF "$BEGIN" "$DNSMASQ_ADD"; }
dns_restart() { service restart_dnsmasq >/dev/null 2>&1; sleep 2; }
dns_live() {  # 路由器自己的 dnsmasq 查不到 claude.ai 才算生效
  have nslookup || return 0
  ! nslookup claude.ai 127.0.0.1 2>/dev/null | awk '/^Name:/{f=1} f' | grep -qE 'Address.*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|Address.*:[0-9a-f]*:'
}

# ---------- 防火墙 ----------
ipv6_on() { have ip6tables && [ "$(nvram get ipv6_service 2>/dev/null)" != "disabled" ]; }

# 关键字规则：同时覆盖 TCP 443 (TLS SNI) 与 UDP 443 (QUIC)，优先带 connbytes（只看连接前 4KB）
add_keyword_rule() {  # add_keyword_rule <iptables|ip6tables> <关键字>
  _tcp_ok=0
  $1 -A "$CHAIN" -p tcp --dport 443 -m connbytes --connbytes 0:4096 --connbytes-dir original --connbytes-mode bytes \
       -m string --string "$2" --algo bm -j REJECT --reject-with tcp-reset 2>/dev/null && _tcp_ok=1
  if [ "$_tcp_ok" = "0" ]; then
    $1 -A "$CHAIN" -p tcp --dport 443 -m string --string "$2" --algo bm -j REJECT --reject-with tcp-reset 2>/dev/null && _tcp_ok=1
  fi

  _udp_ok=0
  $1 -A "$CHAIN" -p udp --dport 443 -m connbytes --connbytes 0:4096 --connbytes-dir original --connbytes-mode bytes \
       -m string --string "$2" --algo bm -j DROP 2>/dev/null && _udp_ok=1
  if [ "$_udp_ok" = "0" ]; then
    $1 -A "$CHAIN" -p udp --dport 443 -m string --string "$2" --algo bm -j DROP 2>/dev/null && _udp_ok=1
  fi

  if [ "$_tcp_ok" = "0" ] && [ "$_udp_ok" = "0" ]; then
    log "提示：${1} 不支持 string 模块，关键字屏蔽未加上（IP / DNS 屏蔽不受影响）"
  fi
  return 0
}

fw_apply_one() {  # fw_apply_one <iptables|ip6tables> <网段>
  ipt="$1"; prefixes="$2"
  have "$ipt" || return 0
  $ipt -N "$CHAIN" 2>/dev/null || $ipt -F "$CHAIN"
  for p in $prefixes; do
    $ipt -A "$CHAIN" -d "$p" -p tcp -j REJECT --reject-with tcp-reset 2>/dev/null || $ipt -A "$CHAIN" -d "$p" -p tcp -j DROP
    $ipt -A "$CHAIN" -d "$p" -j REJECT 2>/dev/null || $ipt -A "$CHAIN" -d "$p" -j DROP
  done
  for k in $KEYWORDS; do add_keyword_rule "$ipt" "$k"; done
  for parent in FORWARD OUTPUT; do
    $ipt -C "$parent" -j "$CHAIN" 2>/dev/null || $ipt -I "$parent" 1 -j "$CHAIN"
  done
}

fw_remove_one() {
  ipt="$1"
  have "$ipt" || return 0
  for parent in FORWARD OUTPUT; do
    while $ipt -C "$parent" -j "$CHAIN" 2>/dev/null; do $ipt -D "$parent" -j "$CHAIN"; done
  done
  $ipt -F "$CHAIN" 2>/dev/null
  $ipt -X "$CHAIN" 2>/dev/null
  return 0
}

fw_apply() {
  fw_apply_one iptables "$PREFIXES4"
  if ipv6_on; then fw_apply_one ip6tables "$PREFIXES6"; fi
}
fw_remove() { fw_remove_one iptables; fw_remove_one ip6tables; }

fw_has_one() {  # fw_has_one <iptables|ip6tables> <应出现的网段>
  $1 -C FORWARD -j "$CHAIN" 2>/dev/null && $1 -C OUTPUT -j "$CHAIN" 2>/dev/null \
    && $1 -S "$CHAIN" 2>/dev/null | grep -qF "$2"
}
fw_has() {
  fw_has_one iptables "160.79.104.0/21" || return 1
  if ipv6_on; then fw_has_one ip6tables "2607:6bc0::/32" || return 1; fi
  return 0
}
fw_chain_exists() {
  have "$1" || return 1
  $1 -S "$CHAIN" >/dev/null 2>&1
}
fw_keyword_count() { iptables -S "$CHAIN" 2>/dev/null | grep -c -- '--string'; }

# ---------- 持久化钩子 ----------
hook_add() {
  [ -f "$FW_HOOK" ] || printf '#!/bin/sh\n' > "$FW_HOOK"
  strip_between "$FW_HOOK" "$BEGIN" "$END"
  ensure_newline "$FW_HOOK"
  { echo "$BEGIN"; echo "[ -x $SELF ] && $SELF apply-fw"; echo "$END"; } >> "$FW_HOOK"
  chmod 755 "$FW_HOOK"
  if [ "$(nvram get jffs2_scripts 2>/dev/null)" != "1" ]; then   # 不开这个开关 firewall-start 不会被执行
    nvram set jffs2_scripts=1 && nvram commit
    log "已打开 JFFS 自定义脚本开关（jffs2_scripts=1）"
  fi
}
hook_has() { [ -f "$FW_HOOK" ] && grep -qxF "$BEGIN" "$FW_HOOK"; }

yn() { if "$@"; then echo 有; else echo 无; fi; }

# ---------- 命令 ----------
cmd_on() {
  [ -d "${JFFS}/scripts" ] || { log "找不到 ${JFFS}/scripts：请在路由器管理页面开启 JFFS 分区"; finish error 1; }
  for c in iptables service nvram; do
    have "$c" || { log "找不到 ${c} 命令（PATH=${PATH}），已中止，没有做任何改动"; finish error 1; }
  done
  _err="$(iptables -S FORWARD 2>&1 >/dev/null)" || { log "iptables 无法运行：${_err}，已中止，没有做任何改动"; finish error 1; }
  if [ "$(readlink -f "$0" 2>/dev/null || echo "$0")" != "$SELF" ]; then
    cp "$0" "$SELF" || { log "无法复制脚本到 $SELF"; finish error 1; }
  fi
  chmod 755 "$SELF"
  legacy_present && legacy_remove
  backup "$DNSMASQ_ADD"; dns_add; dns_restart
  fw_apply
  backup "$FW_HOOK"; hook_add
  if dns_has && fw_has && hook_has && ! legacy_present; then
    dns_live || log "提示：dnsmasq 规则已写入，但本机解析暂未生效，稍后再查 status"
    log "已开启 Claude 屏蔽：域名 $(count "$DOMAINS") 个（含子域名），IPv4 网段 $(count "$PREFIXES4") 个$(ipv6_on && echo "，IPv6 网段 $(count "$PREFIXES6") 个")，关键字规则 $(fw_keyword_count) 条"
    finish on 0
  fi
  log "校验失败：dnsmasq=$(yn dns_has) 防火墙=$(yn fw_has) 钩子=$(yn hook_has) 旧规则残留=$(yn legacy_present)"
  finish error 1
}

cmd_off() {
  legacy_present && legacy_remove
  strip_between "$DNSMASQ_ADD" "$BEGIN" "$END"
  dns_restart
  fw_remove
  strip_between "$FW_HOOK" "$BEGIN" "$END"
  _v6_left=0
  ipv6_on && fw_chain_exists ip6tables && _v6_left=1
  if ! dns_has && ! fw_chain_exists iptables && [ "$_v6_left" = "0" ] && ! hook_has && ! legacy_present; then
    log "已解除 Claude 屏蔽（JFFS 自定义脚本开关保持不变，以免影响其他脚本）"
    finish off 0
  fi
  log "校验失败：仍有残留 dnsmasq=$(yn dns_has) v4链=$(yn fw_chain_exists iptables) v6链=$([ "$_v6_left" = "1" ] && echo 有 || echo 无) 钩子=$(yn hook_has) 旧规则=$(yn legacy_present)"
  finish error 1
}

cmd_status() {
  d=0; f=0; h=0; l=0
  dns_has && d=1
  fw_has && f=1
  hook_has && h=1
  legacy_present && l=1
  log "DNS 屏蔽：$([ $d = 1 ] && { dns_live && echo '开启（claude.ai 已解析不到）' || echo '开启（解析暂未生效）'; } || echo 未开启)"
  log "IP 屏蔽：$([ $f = 1 ] && echo "开启$(ipv6_on && echo '（含 IPv6）')" || echo 未开启)"
  log "关键字屏蔽：$([ "$(fw_keyword_count)" -gt 0 ] && echo "开启（$(fw_keyword_count) 条，含 TCP/UDP 443）" || echo 未开启)"
  log "重启后自动恢复：$([ $h = 1 ] && echo 是 || echo 否)"
  [ $l = 1 ] && log "发现旧版手写规则，执行 on 会自动迁移（先备份）"
  [ $d = 1 ] && [ $f = 1 ] && [ $h = 1 ] && finish on 0
  [ $d = 0 ] && [ $f = 0 ] && [ $h = 0 ] && [ $l = 0 ] && finish off 1
  finish partial 3
}

case "$ACTION" in
  on) cmd_on ;;
  off) cmd_off ;;
  status) cmd_status ;;
  apply-fw) fw_apply; exit 0 ;;   # firewall-start 钩子调用：只重建防火墙规则
  *) echo "用法：sh $0 on | off | status" >&2; echo "RESULT=error"; exit 2 ;;
esac
