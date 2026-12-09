/**
 * Emby Cloudflare 优选 IP - 定时直连探测脚本 (Surge type=cron)
 *
 * 特性：
 * 1. 全程使用 policy: "DIRECT" 强制走本地宽带真直连测速，不走代理、不耗 VPS 流量
 * 2. 直接以 Host: uuuoo.cc + auto-redirect: false 探测，强制验证 HTTP 301->https://uuuoo.cc/，
 *    100% 剔除返回 403/1034（Edge IP Restricted）的不可用 CF IP
 * 3. 通过 CF-RAY 精准识别落地机房，强力避开欧洲绕路节点 (AMS/FRA/LHR/CDG 等)，优先美西/亚太节点
 * 4. 分批低并发测速 + Top3 复测去抖，避免打满光猫连接数造成延迟失真
 * 5. 防抖切换机制：当前 IP 仍可用、处于优质机房且延迟健康时不无故切换，避免打断正在播放的视频
 */

const TARGET_HOST = "uuuoo.cc";
const STORE_IP_KEY = "emby_cf_best_ip_v2";
const STORE_META_KEY = "emby_cf_meta_v2";

// 经实测对 uuuoo.cc 有效（非 1034 限制段）的 Cloudflare Anycast 候选 IP
const CANDIDATE_IPS = [
  "162.159.135.42",
  "162.159.192.1",
  "162.159.195.1",
  "172.66.0.1",
  "172.64.155.1",
  "172.67.182.10",
  "188.114.96.1",
  "188.114.97.1",
  "188.114.98.1",
  "188.114.99.1",
  "104.16.0.1",
  "104.16.249.249",
  "104.17.0.1",
  "104.18.0.1",
  "104.18.32.7",
  "104.19.0.1",
  "104.21.0.1",
  "104.24.0.1",
  "104.26.0.1",
  "104.27.0.1",
];

// 机房分级：优先美西(近源站)与亚太直连，严厉惩罚欧洲绕路机房
const TIER1_COLOS = new Set(["LAX", "SJC", "SEA", "HKG", "NRT", "KIX", "SIN", "TPE", "ICN"]);
const TIER2_COLOS = new Set(["ORD", "DFW", "IAD", "EWR", "MIA", "DEN", "PHX", "SYD", "MEL"]);
const BAD_COLOS = new Set([
  "AMS", "FRA", "LHR", "CDG", "MAD", "MXP", "ZRH", "ARN", "WAW",
  "VIE", "CPH", "DUB", "MAN", "BRU", "HEL", "PRG", "LIS", "MRS", "DUS",
]);

const BATCH_SIZE = 5;
const REQ_TIMEOUT_SEC = 3;
// 防抖参数：当前 IP 仍有效、在 Tier1/2 且 RTT <= 260ms 时，只有新 IP 得分低 30% 且至少快 40ms 才切换
const KEEP_MAX_RTT_MS = 260;
const SWITCH_MIN_RATIO = 0.70;
const SWITCH_MIN_DIFF_MS = 40;

function parseArgs() {
  const args = {};
  if (typeof $argument === "string" && $argument.trim()) {
    $argument.split("&").forEach((pair) => {
      const [k, v] = pair.split("=");
      if (k) args[k.trim()] = (v || "").trim();
    });
  }
  return args;
}

function getHeader(headers, name) {
  if (!headers) return "";
  const target = name.toLowerCase();
  for (const k of Object.keys(headers)) {
    if (k.toLowerCase() === target) return String(headers[k] || "");
  }
  return "";
}

function coloPenalty(colo) {
  if (!colo) return 400;
  if (TIER1_COLOS.has(colo)) return 0;
  if (TIER2_COLOS.has(colo)) return 80;
  if (BAD_COLOS.has(colo)) return 600;
  return 200;
}

function probeOnce(ip) {
  return new Promise((resolve) => {
    const start = Date.now();
    $httpClient.get(
      {
        url: `http://${ip}/`,
        headers: {
          Host: TARGET_HOST,
          "User-Agent": "Mozilla/5.0",
          Connection: "close",
        },
        policy: "DIRECT",
        "auto-redirect": false,
        timeout: REQ_TIMEOUT_SEC,
      },
      (error, response) => {
        const rtt = Date.now() - start;
        if (error || !response) {
          resolve({ ip, ok: false, rtt: 9999, colo: "", score: 99999 });
          return;
        }
        const status = Number(response.status || 0);
        const ray = getHeader(response.headers, "cf-ray");
        const location = getHeader(response.headers, "location");
        const colo = ray.includes("-") ? ray.split("-").pop().trim().toUpperCase() : "";

        // 有效判断：必须有 CF-RAY，且状态码为 301/302 跳转至目标域名（或 200），拒绝 403/1034 边缘封禁 IP
        const validStatus =
          ((status === 301 || status === 302) && location.includes(TARGET_HOST)) ||
          status === 200;

        if (!colo || !validStatus) {
          resolve({ ip, ok: false, rtt: 9999, colo, status, score: 99999 });
          return;
        }
        const score = rtt + coloPenalty(colo);
        resolve({ ip, ok: true, rtt, colo, status, score });
      }
    );
  });
}

async function runInBatches(ips, batchSize) {
  const results = [];
  for (let i = 0; i < ips.length; i += batchSize) {
    const slice = ips.slice(i, i + batchSize);
    const batchRes = await Promise.all(slice.map((ip) => probeOnce(ip)));
    results.push(...batchRes);
  }
  return results;
}

(async function main() {
  const args = parseArgs();
  const enableNotify = args.notify === "1" || args.notify === "true";

  const currentIp = ($persistentStore.read(STORE_IP_KEY) || "").trim();
  const pool = Array.from(new Set(currentIp ? [currentIp, ...CANDIDATE_IPS] : CANDIDATE_IPS));

  // 第 1 轮：全池分批直连探测（同时校验目标站点可用性）
  const firstRound = await runInBatches(pool, BATCH_SIZE);
  const valid = firstRound.filter((r) => r.ok).sort((a, b) => a.score - b.score);

  if (valid.length === 0) {
    // 若所有候选均不可达，清空旧值避免持续命中坏 IP
    if (currentIp) {
      $persistentStore.write("", STORE_IP_KEY);
    }
    console.log("[Emby-CF] 所有候选 IP 探测失败，已清空缓存回落默认 DNS");
    $done();
    return;
  }

  // 第 2 轮：对 Top 3（以及当前在用且有效的 IP）复测取均值，过滤偶发抖动
  const retestTargets = valid.slice(0, 3).map((r) => r.ip);
  const curValidInRound1 = valid.some((r) => r.ip === currentIp);
  if (currentIp && curValidInRound1 && !retestTargets.includes(currentIp)) {
    retestTargets.push(currentIp);
  }
  const secondRound = await runInBatches(retestTargets, retestTargets.length);

  const firstMap = new Map(firstRound.map((r) => [r.ip, r]));
  const combined = secondRound
    .filter((r) => r.ok)
    .map((r2) => {
      const r1 = firstMap.get(r2.ip);
      const avgRtt = r1 && r1.ok ? Math.round((r1.rtt + r2.rtt) / 2) : r2.rtt;
      const colo = r2.colo || (r1 ? r1.colo : "");
      return {
        ip: r2.ip,
        colo,
        rtt: avgRtt,
        score: avgRtt + coloPenalty(colo),
      };
    })
    .sort((a, b) => a.score - b.score);

  if (combined.length === 0) {
    console.log("[Emby-CF] 复测无可用 IP，保留原配置");
    $done();
    return;
  }

  const best = combined[0];
  const curStats = combined.find((r) => r.ip === currentIp);

  let shouldSwitch = true;
  let reason = "首次优选";

  if (currentIp) {
    if (!curStats) {
      shouldSwitch = true;
      reason = "当前 IP 不可用(含403/1034或超时)";
    } else if (BAD_COLOS.has(curStats.colo) && !BAD_COLOS.has(best.colo)) {
      shouldSwitch = true;
      reason = `当前 IP 绕路(${curStats.colo}) -> 切至 ${best.colo}`;
    } else if (curStats.ip === best.ip) {
      shouldSwitch = false;
      reason = "当前 IP 已是最优";
    } else {
      const curHealthy =
        (TIER1_COLOS.has(curStats.colo) || TIER2_COLOS.has(curStats.colo)) &&
        curStats.rtt <= KEEP_MAX_RTT_MS;
      const significantlyBetter =
        best.score <= curStats.score * SWITCH_MIN_RATIO &&
        curStats.score - best.score >= SWITCH_MIN_DIFF_MS;

      if (curHealthy && !significantlyBetter) {
        shouldSwitch = false;
        reason = `防抖保持(当前 ${curStats.ip}/${curStats.colo} ${curStats.rtt}ms vs 最佳 ${best.ip}/${best.colo} ${best.rtt}ms)`;
      } else {
        shouldSwitch = true;
        reason = `提速切换(${curStats.ip}/${curStats.colo} ${curStats.rtt}ms -> ${best.ip}/${best.colo} ${best.rtt}ms)`;
      }
    }
  }

  const chosen = shouldSwitch ? best : curStats;
  if (shouldSwitch) {
    $persistentStore.write(chosen.ip, STORE_IP_KEY);
  }

  const meta = {
    ip: chosen.ip,
    colo: chosen.colo,
    rtt: chosen.rtt,
    switched: shouldSwitch,
    reason,
    top3: combined.slice(0, 3),
    updatedAt: new Date().toISOString(),
  };
  $persistentStore.write(JSON.stringify(meta), STORE_META_KEY);

  console.log(
    `[Emby-CF] ${shouldSwitch ? "已更新" : "保持"}: ${chosen.ip} (${chosen.colo}, ${chosen.rtt}ms) | ${reason}`
  );
  if (shouldSwitch && enableNotify) {
    $notification.post(
      "Emby CF 优选已更新",
      `${chosen.ip} (${chosen.colo} · ${chosen.rtt}ms)`,
      reason
    );
  }

  $done();
})();
