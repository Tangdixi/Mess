/**
 * Emby Cloudflare 优选 IP - 热路径 DNS 注入脚本 (Surge type=dns)
 * 从持久化存储中毫秒级读取 emby-cf-probe.js 测出的最优 Cloudflare IP
 */

const STORE_IP_KEY = "emby_cf_best_ip_v2";
const TTL_SECONDS = 300;
const IPV4_RE = /^(?:\d{1,3}\.){3}\d{1,3}$/;
const BLOCKED_IPS = new Set([
  "104.16.51.111",
  "104.16.132.229",
  "104.17.24.14",
  "162.159.36.1",
]);

(function main() {
  const bestIp = ($persistentStore.read(STORE_IP_KEY) || "").trim();
  if (bestIp && IPV4_RE.test(bestIp) && !BLOCKED_IPS.has(bestIp)) {
    $done({
      addresses: [bestIp],
      ttl: TTL_SECONDS,
    });
    return;
  }
  // 首次安装尚未完成探测时，回落到 Surge 默认 DNS
  $done({});
})();
