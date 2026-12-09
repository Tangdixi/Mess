# Emby Cloudflare 优选直连（纯 Surge 模块自闭环）

零外部依赖，全部在 Surge 内部完成：
- **强制直连不吃 VPS 流量**：规则强制 `DIRECT`，探测脚本使用 `policy: "DIRECT"` 真直连测速。
- **避开欧洲绕路机房**：通过 `CF-RAY` 自动识别机房，严厉过滤 `AMS`/`FRA`/`LHR` 等欧洲节点，优先锁定 `LAX`/`SJC`/`HKG`/`NRT`/`SIN` 等美西/亚太节点。
- **防抖不打断播放**：当前 IP 处于优质机房且延迟健康（≤ 260ms）时不无故切换；仅当绕路、超时或新节点明显更快时才无缝切换。
- **自动禁用 QUIC (UDP 443)**：防止第三方播放器在弱网/运营商 QoS 下走 HTTP/3 断流。

## 安装地址

在 Surge（Apple TV / iOS / macOS）→ **模块（Modules）** → **从 URL 安装模块**，粘贴：

```
https://raw.githubusercontent.com/Tangdixi/Mess/main/surge/emby-cf-opt/emby-cf-opt.sgmodule
```

首次安装后，可在 Surge 的 **脚本（Scripting）** 页面手动运行一次 `emby-cf-probe`，立刻写入首批优选 IP（之后每 15 分钟自动后台运行）。

## 新增其他 Emby 域名

在 `emby-cf-opt.sgmodule` 中按同样格式追加三行即可（对所有端口通用，无需写端口号）：

```ini
[Rule]
AND,((DOMAIN-SUFFIX,another-emby.com),(PROTOCOL,UDP),(DEST-PORT,443)),REJECT
DOMAIN-SUFFIX,another-emby.com,DIRECT

[Host]
another-emby.com = script:emby-cf-dns
```
