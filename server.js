const express = require('express');
const fs = require('fs');
const path = require('path');
const { execFile } = require('child_process');
const { promisify } = require('util');

const execFileAsync = promisify(execFile);
const app = express();
app.use(express.json());
app.use(express.static('public'));

const PORT = process.env.PORT || 8088;
const TOKEN = process.env.TRACE_TOKEN || process.env.PANEL_TOKEN || 'oci-trace-secret';
const PANEL_DIR = '/opt/oci-panel';
const LOG_FILE = path.join(PANEL_DIR, 'logs', 'history.jsonl');
const CONFIG_FILE = path.join(PANEL_DIR, 'config.json');
const NODES_FILE = process.env.VPS_NODES_FILE || path.join(PANEL_DIR, 'nodes.json');
const DEFAULT_CONFIG = {
  retentionDays: 7,
  intervalMinutes: 30,
  probeId: 'local',
  destIp: ''
};

const ASN_MAP = {
  '31898': 'Oracle Cloud',
  '4809':  '电信 CN2',
  '4134':  '电信 163',
  '4837':  '联通 4837',
  '9929':  '联通 9929/CUII',
  '9808':  '移动 CMI',
  '58807': '移动 CMIN2'
};

const IP_ENDPOINTS = [
  { url: 'https://api.myip.com', type: 'json', keys: ['ip'] },
  { url: 'https://ip-api.com/json/?fields=query', type: 'json', keys: ['query'] },
  { url: 'https://ipapi.co/json/', type: 'json', keys: ['ip'] },
  { url: 'https://ifconfig.co/json', type: 'json', keys: ['ip'] },
  { url: 'https://ifconfig.co/ip', type: 'text' },
  { url: 'https://checkip.dyndns.org', type: 'text' },
  { url: 'https://checkip.synology.com', type: 'text' },
  { url: 'https://members.3322.org/dyndns/getip', type: 'text' }
];

function isValidIpv4(ip) {
  return /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/.test(ip);
}

function isValidHttpUrl(u) {
  try {
    const parsed = new URL(u);
    return parsed.protocol === 'http:' || parsed.protocol === 'https:';
  } catch {
    return false;
  }
}

function sanitizeNodeId(raw) {
  const cleaned = String(raw || '')
    .trim()
    .replace(/[^a-zA-Z0-9._-]/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '');
  return cleaned || `node-${Date.now()}`;
}

function normalizeNode(item) {
  if (!item || typeof item !== 'object') return null;
  const ip = String(item.ip || '').trim();
  if (!isValidIpv4(ip)) return null;
  const id = sanitizeNodeId(item.id || item.alias || item.name || ip);
  const alias = String(item.alias || item.name || id).trim() || id;
  const displayName = String(item.name || '').trim() || `${alias} (${ip})`;
  const agentPort = Math.min(Math.max(Number(item.agentPort) || 9001, 1), 65535);
  let agentUrl = String(item.agentUrl || '').trim();
  if (!agentUrl || !isValidHttpUrl(agentUrl)) {
    agentUrl = `http://${ip}:${agentPort}`;
  }
  return { id, alias, name: displayName, ip, agentPort, agentUrl };
}

function loadNodes() {
  try {
    if (!fs.existsSync(NODES_FILE)) return [];
    const raw = JSON.parse(fs.readFileSync(NODES_FILE, 'utf8'));
    if (!Array.isArray(raw)) return [];
    return raw.map(normalizeNode).filter(Boolean);
  } catch {
    return [];
  }
}

function saveNodes(nodesArr) {
  const normalized = (Array.isArray(nodesArr) ? nodesArr : [])
    .map(normalizeNode)
    .filter(Boolean);
  fs.mkdirSync(path.dirname(NODES_FILE), { recursive: true });
  const tmp = `${NODES_FILE}.tmp.${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(normalized, null, 2) + '\n', 'utf8');
  fs.renameSync(tmp, NODES_FILE);
  return normalized;
}

function extractIpv4(text) {
  const match = String(text || '').match(/\b(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}\b/);
  return match ? match[0] : '';
}

function loadConfig() {
  try {
    if (fs.existsSync(CONFIG_FILE)) {
      const parsed = JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8'));
      return sanitizeConfig({ ...DEFAULT_CONFIG, ...parsed });
    }
  } catch {}
  return { ...DEFAULT_CONFIG };
}

function sanitizeConfig(raw) {
  const days = Number(raw?.retentionDays);
  const retentionDays = Number.isFinite(days) ? Math.min(30, Math.max(1, Math.round(days))) : 7;

  const allowedIntervals = [5, 10, 15, 30, 60, 120];
  const mins = Number(raw?.intervalMinutes);
  const intervalMinutes = allowedIntervals.includes(mins) ? mins : 30;

  const probeId = typeof raw?.probeId === 'string' ? raw.probeId : 'local';
  const destIp = typeof raw?.destIp === 'string' && isValidIpv4(raw.destIp.trim()) ? raw.destIp.trim() : '';

  return { retentionDays, intervalMinutes, probeId, destIp };
}

let autoProbeTimer = null;
let autoProbeRunning = false;

async function runScheduledProbeOnce() {
  if (autoProbeRunning) return;
  autoProbeRunning = true;
  try {
    const cfg = loadConfig();
    let destIp = cfg.destIp || '';
    if (!isValidIpv4(destIp)) {
      const info = await detectPublicIp();
      destIp = info.ip;
    }
    const outboundProbeId = cfg.probeId || 'local';
    const record = await runBidirectionalTrace({ destIp, outboundProbeId, source: 'cron' });
    appendHistoryLog(record);
    pruneAndReadLogs(168, 'all');
    console.log(`[timer] recorded ${record.timestamp} -> ${destIp} (probe=${outboundProbeId}, keep=${cfg.retentionDays}d)`);
  } catch (err) {
    console.error('[timer] failed:', err.message || err);
  } finally {
    autoProbeRunning = false;
  }
}

function scheduleAutoProbe() {
  if (autoProbeTimer) {
    clearInterval(autoProbeTimer);
    autoProbeTimer = null;
  }
  const cfg = loadConfig();
  const ms = Math.max(1, Number(cfg.intervalMinutes) || 30) * 60 * 1000;
  autoProbeTimer = setInterval(runScheduledProbeOnce, ms);
}

function saveConfig(nextRaw) {
  const cfg = sanitizeConfig(nextRaw);
  fs.mkdirSync(path.dirname(CONFIG_FILE), { recursive: true });
  fs.writeFileSync(CONFIG_FILE, JSON.stringify(cfg, null, 2) + '\n', 'utf8');
  return cfg;
}

async function detectPublicIp() {
  async function probeOne(ep) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 1500);
    try {
      const res = await fetch(ep.url, {
        signal: controller.signal,
        headers: { 'User-Agent': 'curl/8.0' }
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      let candidate = '';
      if (ep.type === 'json') {
        const data = await res.json();
        for (const k of ep.keys || []) {
          if (data?.[k]) {
            candidate = String(data[k]).trim();
            break;
          }
        }
      } else {
        candidate = extractIpv4(await res.text());
      }
      if (!isValidIpv4(candidate)) {
        throw new Error('invalid ipv4');
      }
      return { ip: candidate, source: ep.url };
    } finally {
      clearTimeout(timer);
    }
  }

  const tasks = IP_ENDPOINTS.map(ep => probeOne(ep));
  try {
    return await Promise.any(tasks);
  } catch {
    throw new Error('无法自动获取公网 IP（查询超时）');
  }
}

function parseMtrOutput(stdout, targetIp) {
  const lines = String(stdout || '').split('\n').map(l => l.trim()).filter(Boolean);
  let targetRow = null;
  let lastHopRow = null;
  let currentHop = null;

  const hopStartRe = /^(\d+)\.(?:\|--)?\s+(?:AS[\w?]+\s+)?(\S+)\s+(\d+(?:\.\d+)?)%?\s+(\d+)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)/;
  const continuationIpRe = /^(?:AS[\w?]+\s+)?(\d+\.\d+\.\d+\.\d+|[0-9a-fA-F:]+)$/;

  for (const line of lines) {
    const m = line.match(hopStartRe);
    if (m) {
      currentHop = {
        hop: Number(m[1]),
        host: m[2],
        ips: [m[2]],
        lossPct: Number(m[3]),
        sent: Number(m[4]),
        lastMs: Number(m[5]),
        avgMs: Number(m[6]),
        bestMs: Number(m[7]),
        worstMs: Number(m[8]),
        stdevMs: Number(m[9])
      };
      lastHopRow = currentHop;
      if (m[2] === targetIp) {
        targetRow = currentHop;
      }
      continue;
    }

    const cm = line.match(continuationIpRe);
    if (cm && currentHop) {
      const ip = cm[1];
      if (!currentHop.ips.includes(ip)) currentHop.ips.push(ip);
      if (ip === targetIp && !targetRow) {
        targetRow = { ...currentHop, host: ip };
      }
    }
  }

  const pick = targetRow || lastHopRow;
  if (!pick) {
    throw new Error('无法解析 mtr 输出');
  }

  return {
    targetIp,
    resolvedHost: pick.host,
    lossPct: Number.isFinite(pick.lossPct) ? pick.lossPct : null,
    avgMs: Number.isFinite(pick.avgMs) ? pick.avgMs : null,
    bestMs: Number.isFinite(pick.bestMs) ? pick.bestMs : null,
    worstMs: Number.isFinite(pick.worstMs) ? pick.worstMs : null,
    stdevMs: Number.isFinite(pick.stdevMs) ? pick.stdevMs : null
  };
}

async function queryLocalMtr(targetIp, count = 6) {
  const args = ['-rwz', '-c', String(count), targetIp];
  const { stdout } = await execFileAsync('mtr', args, { timeout: 65000, maxBuffer: 5 * 1024 * 1024 });
  return parseMtrOutput(stdout, targetIp);
}

async function queryAgentMtr(agentUrl, targetIp, count = 6) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 70000);
  try {
    const res = await fetch(`${agentUrl}/mtr`, {
      method: 'POST',
      signal: controller.signal,
      headers: {
        'Content-Type': 'application/json',
        'x-trace-token': TOKEN
      },
      body: JSON.stringify({ targetIp, count })
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
    if (data.mtr) return data.mtr;
    return parseMtrOutput(data.raw || data.stdout || '', targetIp);
  } finally {
    clearTimeout(timer);
  }
}

function parseRouteSummary(raw, targetIp = '') {
  const rawHops = raw?.Hops || raw?.hops || [];
  const hops = [];
  const asnOrder = [];

  rawHops.forEach((group, i) => {
    const item = Array.isArray(group) ? group[0] : group;
    const ip = item?.Address?.IP || item?.ip || '*';
    const asn = item?.Geo?.asnumber ? String(item.Geo.asnumber) : '';
    let rttMs = null;
    if (typeof item?.RTT === 'number' && item.RTT > 0) {
      rttMs = Number((item.RTT > 10000 ? item.RTT / 1e6 : item.RTT).toFixed(1));
    }

    const geo = [
      item?.Geo?.country,
      item?.Geo?.prov,
      item?.Geo?.city,
      item?.Geo?.owner
    ].filter(Boolean).join(' ') || (ip === '*' ? '请求超时' : '未知位置');

    if (asn && !asnOrder.includes(asn)) asnOrder.push(asn);

    hops.push({
      hop: i + 1,
      ip,
      asn,
      asnText: ASN_MAP[asn] || (asn ? `AS${asn}` : '-'),
      geo,
      rttMs
    });
  });

  const cleanTarget = String(targetIp || '').trim();
  const targetHop = cleanTarget
    ? [...hops].reverse().find(h => h.ip === cleanTarget && typeof h.rttMs === 'number')
    : null;
  const reachedTarget = Boolean(targetHop);
  const finalRtt = targetHop ? targetHop.rttMs : null;
  const timeoutHops = hops.filter(h => h.ip === '*').length;

  let maxJump = { hop: null, delta: 0 };
  for (let i = 1; i < hops.length; i++) {
    if (hops[i].rttMs !== null && hops[i - 1].rttMs !== null) {
      const delta = Number((hops[i].rttMs - hops[i - 1].rttMs).toFixed(1));
      if (delta > maxJump.delta) {
        maxJump = { hop: hops[i].hop, delta };
      }
    }
  }

  const highlights = [];
  if (asnOrder.includes('4809')) highlights.push('CN2 精品');
  if (asnOrder.includes('9929')) highlights.push('9929 精品');
  if (asnOrder.includes('58807')) highlights.push('CMIN2 精品');
  if (asnOrder.includes('4134')) highlights.push('163 骨干');
  if (asnOrder.includes('4837')) highlights.push('4837 骨干');
  if (asnOrder.includes('9808')) highlights.push('CMI 骨干');

  const baseChain = asnOrder.map(a => ASN_MAP[a] || `AS${a}`).join(' → ') || '无有效 ASN 链路';
  const pathChain = cleanTarget && !reachedTarget ? `${baseChain} (未达目标)` : baseChain;

  return {
    totalHops: hops.length,
    reachedTarget,
    finalRtt,
    timeoutHops,
    maxJump,
    highlights,
    pathChain,
    hops
  };
}

async function queryAgent(agentUrl, targetIp) {
  const res = await fetch(`${agentUrl}/trace`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'x-trace-token': TOKEN
    },
    body: JSON.stringify({ targetIp, maxHops: 25, queries: 2 })
  });
  const data = await res.json();
  if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
  return parseRouteSummary(data.raw, targetIp);
}

async function queryLocalNextTrace(targetIp) {
  const args = ['--tcp', '--port', '443', '-m', '25', '-q', '2', '--json', targetIp];
  const { stdout } = await execFileAsync('nexttrace', args, { timeout: 25000, maxBuffer: 10 * 1024 * 1024 });
  const jsonStart = stdout.indexOf('{');
  if (jsonStart === -1) throw new Error('本机 nexttrace 未返回有效 JSON');
  const parsed = JSON.parse(stdout.slice(jsonStart));
  return parseRouteSummary(parsed, targetIp);
}

async function runBidirectionalTrace({ destIp = '202.96.209.133', outboundProbeId = '', source = 'manual', tools = {}, nodeIds = [] }) {
  const allNodes = loadNodes();
  const enableNextTrace = tools.nexttrace !== undefined ? Boolean(tools.nexttrace) : true;
  const enableMtr = tools.mtr !== undefined ? Boolean(tools.mtr) : true;
  const isLocalProbe = outboundProbeId === 'local';
  const probeNode = isLocalProbe
    ? { id: 'local', name: '本机 (docker-lxc)', ip: 'local' }
    : (allNodes.find(n => n.id === outboundProbeId) || null);

  const filterSet = Array.isArray(nodeIds) && nodeIds.length > 0
    ? new Set(nodeIds.map(v => String(v).trim()).filter(Boolean))
    : null;
  const targetNodes = filterSet
    ? allNodes.filter(n => filterSet.has(n.id) || filterSet.has(n.ip))
    : allNodes;
  if (filterSet && targetNodes.length === 0) {
    throw new Error('未匹配到任何有效的目标 VPS 节点');
  }

  const list = [];
  for (const node of targetNodes) {
    const [ret, out, retMtr, outMtr] = await Promise.allSettled([
      enableNextTrace ? queryAgent(node.agentUrl, destIp) : Promise.resolve({ skipped: true }),
      !enableNextTrace
        ? Promise.resolve({ skipped: true })
        : (probeNode
            ? (isLocalProbe
                ? queryLocalNextTrace(node.ip)
                : (probeNode.id === node.id
                    ? Promise.resolve({
                        self: true,
                        reachedTarget: true,
                        finalRtt: 0.2,
                        totalHops: 1,
                        timeoutHops: 0,
                        maxJump: { hop: null, delta: 0 },
                        highlights: ['本机节点'],
                        pathChain: node.name,
                        hops: []
                      })
                    : queryAgent(probeNode.agentUrl, node.ip)))
            : Promise.resolve(null)),
      enableMtr ? queryAgentMtr(node.agentUrl, destIp, 6) : Promise.resolve({ skipped: true }),
      !enableMtr
        ? Promise.resolve({ skipped: true })
        : (probeNode
            ? (isLocalProbe
                ? queryLocalMtr(node.ip, 6)
                : (probeNode.id === node.id
                    ? Promise.resolve({ targetIp: node.ip, resolvedHost: node.ip, lossPct: 0, avgMs: 0.2, bestMs: 0.1, worstMs: 0.4, stdevMs: 0.1 })
                    : queryAgentMtr(probeNode.agentUrl, node.ip, 6)))
            : Promise.resolve(null))
    ]);

    const formatResult = (settled, noProbeMsg) => {
      if (!probeNode && noProbeMsg) return { ok: false, error: noProbeMsg };
      if (settled.status !== 'fulfilled') return { ok: false, error: settled.reason?.message };
      if (settled.value && settled.value.skipped) return { ok: false, skipped: true, error: '未勾选该探测项' };
      return settled.value;
    };

    const outVal = formatResult(out, '未选择去程探针');
    const retVal = formatResult(ret, null);
    const outMtrVal = formatResult(outMtr, '未选择去程探针');
    const retMtrVal = formatResult(retMtr, null);

    list.push({
      node: { id: node.id, alias: node.alias, name: node.name, ip: node.ip },
      probeName: probeNode ? probeNode.name : null,
      outbound: outVal.skipped
        ? { ok: false, skipped: true, error: outVal.error }
        : (probeNode
            ? (out.status === 'fulfilled' ? { ok: true, summary: out.value } : { ok: false, error: out.reason?.message })
            : { ok: false, error: '未选择去程探针' }),
      returnTrace: retVal.skipped
        ? { ok: false, skipped: true, error: retVal.error }
        : (ret.status === 'fulfilled' ? { ok: true, summary: ret.value } : { ok: false, error: ret.reason?.message }),
      outboundMtr: outMtrVal.skipped
        ? { ok: false, skipped: true, error: outMtrVal.error }
        : (probeNode
            ? (outMtr.status === 'fulfilled' ? { ok: true, data: outMtr.value } : { ok: false, error: outMtr.reason?.message })
            : { ok: false, error: '未选择去程探针' }),
      returnMtr: retMtrVal.skipped
        ? { ok: false, skipped: true, error: retMtrVal.error }
        : (retMtr.status === 'fulfilled' ? { ok: true, data: retMtr.value } : { ok: false, error: retMtr.reason?.message })
    });
  }

  return {
    id: `${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
    source,
    destIp,
    outboundProbeId,
    probeName: probeNode?.name || null,
    timestamp: new Date().toISOString(),
    results: list
  };
}

function appendHistoryLog(record) {
  fs.mkdirSync(path.dirname(LOG_FILE), { recursive: true });
  fs.appendFileSync(LOG_FILE, JSON.stringify(record) + '\n', 'utf8');
}

function pruneAndReadLogs(rangeHours = 168, sourceFilter = 'all') {
  const cfg = loadConfig();
  const retentionMs = cfg.retentionDays * 24 * 60 * 60 * 1000;
  if (!fs.existsSync(LOG_FILE)) return [];

  const cutoff = Date.now() - rangeHours * 3600 * 1000;
  const keepCutoff = Date.now() - retentionMs;
  const lines = fs.readFileSync(LOG_FILE, 'utf8').split('\n').filter(Boolean);
  const validLines = [];
  const matched = [];

  for (const line of lines) {
    try {
      const obj = JSON.parse(line);
      const ts = new Date(obj.timestamp).getTime();
      if (!Number.isFinite(ts) || ts < keepCutoff) continue;
      validLines.push(line);
      const recSource = obj.source === 'cron' ? 'cron' : 'manual';
      const sourceOk = sourceFilter === 'all' || recSource === sourceFilter;
      if (ts >= cutoff && sourceOk) {
        matched.push({ ...obj, source: recSource });
      }
    } catch {}
  }

  if (validLines.length !== lines.length) {
    fs.writeFileSync(LOG_FILE, validLines.join('\n') + (validLines.length ? '\n' : ''), 'utf8');
  }

  return matched;
}

app.get('/api/nodes', (req, res) => {
  const nodes = loadNodes();
  res.json({
    nodes: nodes.map(n => ({ id: n.id, alias: n.alias, name: n.name, ip: n.ip, agentPort: n.agentPort, agentUrl: n.agentUrl }))
  });
});

app.post('/api/nodes', (req, res) => {
  try {
    const { alias, name, ip, agentPort, agentUrl } = req.body || {};
    const cleanIp = String(ip || '').trim();
    if (!isValidIpv4(cleanIp)) {
      return res.status(400).json({ ok: false, error: '请输入合法的 IPv4 地址' });
    }
    const cleanAlias = String(alias || name || cleanIp).trim() || cleanIp;
    const id = sanitizeNodeId(req.body?.id || cleanAlias);
    const portNum = Math.min(Math.max(Number(agentPort) || 9001, 1), 65535);
    const finalUrl = (agentUrl && isValidHttpUrl(String(agentUrl).trim()))
      ? String(agentUrl).trim()
      : `http://${cleanIp}:${portNum}`;

    const current = loadNodes();
    const newItem = normalizeNode({
      id,
      alias: cleanAlias,
      name: String(name || '').trim() || `${cleanAlias} (${cleanIp})`,
      ip: cleanIp,
      agentPort: portNum,
      agentUrl: finalUrl
    });

    const idx = current.findIndex(x => x.id === newItem.id || x.ip === newItem.ip);
    if (idx >= 0) {
      current[idx] = newItem;
    } else {
      current.push(newItem);
    }

    const saved = saveNodes(current);
    res.json({ ok: true, node: newItem, nodes: saved });
  } catch (e) {
    res.status(500).json({ ok: false, error: e.message });
  }
});

app.delete('/api/nodes/:id', (req, res) => {
  try {
    const targetId = String(req.params.id || '').trim();
    if (!targetId) {
      return res.status(400).json({ ok: false, error: '缺少节点 ID' });
    }
    const current = loadNodes();
    const next = current.filter(x => x.id !== targetId);
    const saved = saveNodes(next);
    res.json({ ok: true, nodes: saved });
  } catch (e) {
    res.status(500).json({ ok: false, error: e.message });
  }
});

app.get('/api/my-ip', async (req, res) => {
  try {
    const info = await detectPublicIp();
    res.json({ ok: true, ip: info.ip, source: info.source });
  } catch (e) {
    res.status(502).json({ ok: false, error: e.message });
  }
});

app.get('/api/config', (req, res) => {
  res.json({ ok: true, config: loadConfig() });
});

app.post('/api/config', async (req, res) => {
  try {
    const cfg = saveConfig({ ...loadConfig(), ...req.body });
    scheduleAutoProbe();
    pruneAndReadLogs(168, 'all');
    res.json({ ok: true, config: cfg });
  } catch (e) {
    res.status(500).json({ ok: false, error: e.message });
  }
});

app.post('/api/history/delete', (req, res) => {
  try {
    const { id, timestamp, source, destIp } = req.body || {};
    if (!id && !timestamp) {
      return res.status(400).json({ ok: false, error: '缺少 id 或 timestamp' });
    }
    if (!fs.existsSync(LOG_FILE)) {
      return res.json({ ok: true, deleted: 0 });
    }
    const raw = fs.readFileSync(LOG_FILE, 'utf8');
    const lines = raw.split('\n').filter(Boolean);
    let deleted = 0;
    const kept = [];

    for (const line of lines) {
      let matched = false;
      try {
        const obj = JSON.parse(line);
        if (id && obj.id === id) {
          matched = true;
        } else if (!id && timestamp && obj.timestamp === timestamp) {
          const srcOk = !source || obj.source === source;
          const ipOk = !destIp || obj.destIp === destIp;
          if (srcOk && ipOk) matched = true;
        }
      } catch {}

      if (matched) {
        deleted += 1;
      } else {
        kept.push(line);
      }
    }

    fs.writeFileSync(LOG_FILE, kept.length ? kept.join('\n') + '\n' : '', 'utf8');
    res.json({ ok: true, deleted });
  } catch (e) {
    res.status(500).json({ ok: false, error: e.message });
  }
});

app.get('/api/history', (req, res) => {
  const range = req.query.range === '24h' ? 24 : 168;
  const source = ['cron', 'manual', 'all'].includes(req.query.source) ? req.query.source : 'all';
  const cfg = loadConfig();
  const records = pruneAndReadLogs(range, source);
  res.json({ range: req.query.range === '24h' ? '24h' : '7d', source, retentionDays: cfg.retentionDays, records });
});

app.post('/api/run', async (req, res) => {
  try {
    const { destIp = '202.96.209.133', outboundProbeId = '', saveLog = true, tools = {} } = req.body || {};
    const rawNodeIds = req.body?.nodeIds ?? req.body?.nodes ?? req.body?.selectedNodes ?? [];
    const nodeIds = Array.isArray(rawNodeIds) ? rawNodeIds : [];
    const payload = await runBidirectionalTrace({ destIp, outboundProbeId, source: 'manual', tools, nodeIds });
    if (saveLog) appendHistoryLog(payload);
    res.json(payload);
  } catch (e) {
    res.status(400).json({ ok: false, error: e.message });
  }
});

if (process.argv[2] === '--cron-run') {
  (async () => {
    const cfg = loadConfig();
    let destIp = process.env.CRON_DEST_IP || cfg.destIp || '';
    if (!isValidIpv4(destIp)) {
      const info = await detectPublicIp();
      destIp = info.ip;
    }
    const outboundProbeId = process.env.CRON_PROBE_ID || cfg.probeId || 'local';
    const record = await runBidirectionalTrace({ destIp, outboundProbeId, source: 'cron' });
    appendHistoryLog(record);
    pruneAndReadLogs(168, 'all');
    console.log(`[cron] recorded ${record.timestamp} -> ${destIp} (probe=${outboundProbeId}, keep=${cfg.retentionDays}d, mtr=enabled)`);
    process.exit(0);
  })().catch(err => {
    console.error('[cron] failed:', err);
    process.exit(1);
  });
} else {
  app.listen(PORT, '0.0.0.0', () => {
    console.log(`OCI Trace Panel running at http://0.0.0.0:${PORT}`);
    scheduleAutoProbe();
  });
}
