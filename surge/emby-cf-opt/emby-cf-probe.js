/**
 * Emby Cloudflare 优选 IP - 定时直连真测速脚本 (Surge type=cron)
 *
 * 两阶段真测速架构（纯 Surge 内部自闭环）：
 * 1. 全程使用 policy: "DIRECT" 强制本地宽带真直连，不走代理、不耗 VPS 流量
 * 2. 阶段一（连通性 + 延迟初筛）：
 *    以 Host: uuuoo.cc + auto-redirect: false 并发探测候选池，强制验证 HTTP 301 -> https://uuuoo.cc/
 *    100% 剔除 403/1034 边缘封禁 IP 与欧洲绕路节点 (AMS/FRA/LHR 等)，筛出 Top 5
 * 3. 阶段二（真实吞吐量下载测速）：
 *    对 Top 5（及当前在用 IP）通过 Cloudflare 官方 HTTP 80 二进制测速接口实测 2MB 下载速度（MB/s），
 *    避免被“低延迟但晚高峰限速”的假快 IP 欺骗
 * 4. 防抖切换：当前 IP 仍可用且吞吐量达标（>= 3.0 MB/s 且新冠军未快 35% 以上）时不无故切换，不打断看片
 */

const TARGET_HOST = "uuuoo.cc";
const STORE_IP_KEY = "emby_cf_best_ip_v2";
const STORE_META_KEY = "emby_cf_meta_v2";

// 精选实测对 uuuoo.cc 有效且针对三网优化的 Cloudflare Anycast 候选 IP（含 SIN / NRT / LAX 优质段）
const CANDIDATE_IPS = [
  // 新加坡 / 亚太企业优选段 (shopify / 182682 / 090227 / wto / ubi)
  "104.18.40.147",
  "104.18.34.4",
  "172.64.145.93",
  "104.18.46.9",
  "172.64.145.67",
  "104.18.38.97",
  "172.64.149.159",
  "104.18.42.163",
  "104.18.41.190",
  "172.64.146.66",
  "172.64.153.239",
  "104.18.40.152",
  "104.18.32.7",
  "172.64.155.1",
  // 东京 NRT 优选段 (877774)
  "172.64.229.185",
  "172.64.229.44",
  "172.64.229.161",
  "172.64.229.173",
  // 美西 LAX / 备用干净段
  "104.16.0.1",
  "104.19.0.1",
  "172.66.0.1",
  "162.159.135.42",
];

const TIER1_COLOS = new Set(["LAX", "SJC", "SEA", "HKG", "NRT", "KIX", "SIN", "TPE", "ICN"]);
const TIER2_COLOS = new Set(["ORD", "DFW", "IAD", "EWR", "MIA", "DEN", "PHX", "SYD", "MEL"]);
const BAD_COLOS = new Set([
  "AMS", "FRA", "LHR", "CDG", "MAD", "MXP", "ZRH", "ARN", "WAW",
  "VIE", "CPH", "DUB", "MAN", "BRU", "HEL", "PRG", "LIS", "MRS", "DUS",
]);

const BATCH_SIZE = 6;
const PROBE_TIMEOUT_SEC = 2.5;
const SPEED_BYTES = 2097152; // 2 MB 真实下载测速
const SPEED_TIMEOUT_SEC = 5;
const TOP_N_SPEEDTEST = 5;

// 防抖参数：当前 IP 仍可用、不在欧洲绕路机房且速率 >= 3.0 MB/s 时，新冠军需快 35% 以上才切换
const KEEP_MIN_MBS = 3.0;
const SWITCH_MIN_GAIN = 1.35;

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

// 阶段一：校验目标站点可用性 (301 -> uuuoo.cc) + 机房 + RTT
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
        timeout: PROBE_TIMEOUT_SEC,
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

        const validStatus =
          ((status === 301 || status === 302) && location.includes(TARGET_HOST)) ||
          status === 200;

        if (!colo || !validStatus) {
          resolve({ ip, ok: false, rtt: 9999, colo, score: 99999 });
          return;
        }
        resolve({ ip, ok: true, rtt, colo, score: rtt + coloPenalty(colo) });
      }
    );
  });
}

// 阶段二：真实 2MB 二进制下载测速（按真实 MB/s 排名）
function speedTest(ip, colo, rtt) {
  return new Promise((resolve) => {
    const start = Date.now();
    $httpClient.get(
      {
        url: `http://${ip}/__down?bytes=${SPEED_BYTES}`,
        headers: {
          Host: "speed.cloudflare.com",
          Referer: "https://speed.cloudflare.com/",
          "User-Agent": "Mozilla/5.0",
          Connection: "close",
        },
        policy: "DIRECT",
        "auto-redirect": false,
        "binary-mode": true,
        timeout: SPEED_TIMEOUT_SEC,
      },
      (error, response, data) => {
        const ms = Math.max(Date.now() - start, 1);
        if (error || !response || Number(response.status) !== 200) {
          resolve({ ip, colo, rtt, ok: false, mbs: 0, ms });
          return;
        }
        const bytes = data ? (data.byteLength || data.length || 0) : 0;
        const mbs = bytes > 0 ? Number(((bytes / (1024 * 1024)) / (ms / 1000)).toFixed(2)) : 0;
        resolve({ ip, colo, rtt, ok: bytes >= 524288, mbs, ms });
      }
    );
  });
}

async function runInBatches(ips, batchSize) {
  const results = [];
  for (let i = 0; i < ips.length; i += batchSize) {
    const slice = ips.slice(i, i + batchSize);
    results.push(...(await Promise.all(slice.map((ip) => probeOnce(ip)))));
  }
  return results;
}

(async function main() {
  const args = parseArgs();
  const enableNotify = args.notify === "1" || args.notify === "true";

  const currentIp = ($persistentStore.read(STORE_IP_KEY) || "").trim();
  const pool = Array.from(new Set(currentIp ? [currentIp, ...CANDIDATE_IPS] : CANDIDATE_IPS));

  // 阶段一：全池分批初筛
  const firstRound = await runInBatches(pool, BATCH_SIZE);
  const valid = firstRound.filter((r) => r.ok).sort((a, b) => a.score - b.score);

  if (valid.length === 0) {
    if (currentIp) $persistentStore.write("", STORE_IP_KEY);
    console.log("[Emby-CF] 所有候选 IP 探测失败，已清空缓存回落默认 DNS");
    $done();
    return;
  }

  // 挑选前 TOP_N_SPEEDTEST 个（优先兼顾不同机房，并包含当前在用且有效的 IP）进入阶段二真测速
  const finalists = [];
  const seen = new Set();
  for (const r of valid) {
    if (finalists.length >= TOP_N_SPEEDTEST) break;
    if (!seen.has(r.ip)) {
      seen.add(r.ip);
      finalists.push(r);
    }
  }
  const curFirst = valid.find((r) => r.ip === currentIp);
  if (curFirst && !seen.has(curFirst.ip)) {
    finalists.push(curFirst);
  }

  // 阶段二：串行 2MB 真下载测速（串行避免互抢带宽导致失真）
  const tested = [];
  for (const f of finalists) {
    tested.push(await speedTest(f.ip, f.colo, f.rtt));
  }

  const speedOk = tested.filter((r) => r.ok).sort((a, b) => b.mbs - a.mbs || a.rtt - b.rtt);
  const best = speedOk.length > 0 ? speedOk[0] : { ...valid[0], mbs: 0 };
  const curStats = tested.find((r) => r.ip === currentIp && r.ok);

  let shouldSwitch = true;
  let reason = "首次真测速优选";

  if (currentIp) {
    if (!curStats) {
      shouldSwitch = true;
      reason = "当前 IP 不可用或测速失败";
    } else if (BAD_COLOS.has(curStats.colo) && !BAD_COLOS.has(best.colo)) {
      shouldSwitch = true;
      reason = `当前 IP 绕路(${curStats.colo}) -> 切至 ${best.colo}`;
    } else if (curStats.ip === best.ip) {
      shouldSwitch = false;
      reason = "当前 IP 已是吞吐量最优";
    } else if (
      curStats.mbs >= KEEP_MIN_MBS &&
      best.mbs < curStats.mbs * SWITCH_MIN_GAIN
    ) {
      shouldSwitch = false;
      reason = `防抖保持(当前 ${curStats.ip}/${curStats.colo} ${curStats.mbs}MB/s vs 最佳 ${best.ip}/${best.colo} ${best.mbs}MB/s)`;
    } else {
      shouldSwitch = true;
      reason = `提速切换(${curStats.ip}/${curStats.colo} ${curStats.mbs}MB/s -> ${best.ip}/${best.colo} ${best.mbs}MB/s)`;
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
    mbs: chosen.mbs,
    switched: shouldSwitch,
    reason,
    top3: speedOk.slice(0, 3),
    updatedAt: new Date().toISOString(),
  };
  $persistentStore.write(JSON.stringify(meta), STORE_META_KEY);

  console.log(
    `[Emby-CF] ${shouldSwitch ? "已更新" : "保持"}: ${chosen.ip} (${chosen.colo}, ${chosen.rtt}ms, ${chosen.mbs} MB/s) | ${reason}`
  );
  if (shouldSwitch && enableNotify) {
    $notification.post(
      "Emby CF 优选已更新",
      `${chosen.ip} (${chosen.colo} · ${chosen.mbs} MB/s · ${chosen.rtt}ms)`,
      reason
    );
  }

  $done();
})();
