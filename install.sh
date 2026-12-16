const express = require('express');
const { execFile } = require('child_process');

const app = express();
app.use(express.json());

const PORT = process.env.PORT || 9001;
const TOKEN = process.env.TRACE_TOKEN || process.env.PANEL_TOKEN || 'oci-trace-secret';
const NODE_NAME = process.env.NODE_NAME || process.env.NODE_ALIAS || require('os').hostname();

app.use((req, res, next) => {
  if (req.headers['x-trace-token'] !== TOKEN) {
    return res.status(401).json({ error: 'Unauthorized' });
  }
  next();
});

function isValidIp(ip) {
  const ipv4 = /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;
  const ipv6 = /^[0-9a-fA-F:]+$/;
  return ipv4.test(ip) || (ip.includes(':') && ipv6.test(ip));
}

app.get('/health', (req, res) => {
  res.json({ ok: true, nodeName: NODE_NAME });
});

app.post('/trace', (req, res) => {
  const { targetIp, maxHops = 25, queries = 2 } = req.body || {};
  if (!isValidIp(String(targetIp || '').trim())) {
    return res.status(400).json({ error: 'Invalid target IP' });
  }
  const ip = String(targetIp).trim();

  const args = [
    '--tcp',
    '--port', '443',
    '--json',
    '-m', String(Math.min(Math.max(Number(maxHops) || 25, 5), 35)),
    '-q', String(Math.min(Math.max(Number(queries) || 2, 1), 5)),
    ip
  ];

  execFile('nexttrace', args, { timeout: 45000, maxBuffer: 10 * 1024 * 1024 }, (err, stdout, stderr) => {
    if (err && !stdout) {
      return res.status(500).json({ error: stderr || err.message });
    }
    try {
      const parsed = JSON.parse(stdout);
      res.json({ nodeName: NODE_NAME, targetIp: ip, raw: parsed });
    } catch {
      const lines = String(stdout || '').split('\n').map(l => l.trim()).filter(Boolean);
      for (let i = lines.length - 1; i >= 0; i--) {
        try {
          const obj = JSON.parse(lines[i]);
          if (obj && (obj.Hops || obj.hops)) {
            return res.json({ nodeName: NODE_NAME, targetIp: ip, raw: obj });
          }
        } catch {}
      }
      res.json({ nodeName: NODE_NAME, targetIp: ip, rawText: stdout });
    }
  });
});

app.post('/mtr', (req, res) => {
  const { targetIp, count = 6 } = req.body || {};
  if (!isValidIp(String(targetIp || '').trim())) {
    return res.status(400).json({ error: 'Invalid target IP' });
  }
  const ip = String(targetIp).trim();
  const cycles = Math.min(Math.max(Number(count) || 6, 1), 30);

  const args = ['-rwz', '-c', String(cycles), '--tcp', '-P', '443', ip];
  execFile('mtr', args, { timeout: 70000, maxBuffer: 5 * 1024 * 1024 }, (err, stdout, stderr) => {
    if (err && !stdout) {
      return res.status(500).json({ error: stderr || err.message });
    }
    res.json({ nodeName: NODE_NAME, targetIp: ip, raw: stdout });
  });
});

app.listen(PORT, '0.0.0.0', () => {
  console.log(`[${NODE_NAME}] listening on :${PORT}`);
});
