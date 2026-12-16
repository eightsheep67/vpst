# OCI Trace Panel & Agent (`vpst`)

用于跨 VPS 节点与面板节点进行双向网络路径追踪（`nexttrace`）与周期性丢包/延迟统计（`mtr`）的诊断面板。
<img width="917" height="638" alt="image" src="https://github.com/user-attachments/assets/08c6358c-e230-4056-915a-c19fe404374a" />

## 探测机制说明

- **路由追踪（`/trace` -> `nexttrace`）**：使用 TCP 443 探测模式（`--tcp --port 443 --json`）获取完整路径跳数、ASN 归属与跃点延迟，用于观察去程与返程的路由走向变化。
- **周期丢包与延迟统计（`/mtr` -> `mtr`）**：使用默认 ICMP 模式（`-rwz -c <count> <targetIp>`）统计链路丢包率与往返延迟。针对家宽或未开放/未转发 `443` 端口的目标，默认 ICMP 可避免因端口无响应导致的 `100%` 丢包误判以及部分环境下 `--tcp` 触发的 `mtr-packet` 异常。


## 部署与更新
一键部署，分vps和面板服务器端

```bash
curl -fsSL https://raw.githubusercontent.com/eightsheep67/vpst/main/install.sh -o /tmp/install.sh && chmod +x /tmp/install.sh && bash /tmp/install.sh

