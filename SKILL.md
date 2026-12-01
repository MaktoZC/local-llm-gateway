---
name: local-llm-gateway
display-name: Local LLM API Gateway (multi-engine)
version: 1.01
description: Expose every local LLM engine (Bionic/LM Studio, Ollama, Strata, any
  OpenAI-compatible server) behind one fixed OpenAI-compatible endpoint and one
  fixed key, routing each request by model name. Use when sharing local models
  with other devices, or when several local engines should answer on one address.
---

# Local LLM API Gateway（多引擎 · 一个地址）

> 版本 1.01 —— 多引擎聚合版（单后端版本为 1.x；`gateway8090.js` 作为回退保留）。

把本机**所有**本地引擎（Bionic / LM Studio 的 `llama-server`、Ollama、Strata、任何 OpenAI 兼容服务）收进**一个固定地址 + 一个固定 Key**：客户端只写 `http://<本机IP>:8090/v1`，请求体里 `model` 写哪个模型的 id，网关就把这次请求送到拥有该模型的那个引擎，并自动换上那个引擎自己的 Key。流式（SSE）原样透传。

```
客户端 ──> http://<IP>:8090/v1  (固定 Key, 固定端口)
              │  按 model 名查 catalog
              ├─> 127.0.0.1:18500  Strata      (动态 Key)   模型 gyro-gyro-s
              ├─> 127.0.0.1:11434  Ollama      (无 Key)     模型 qwen2.5:7b …
              └─> 127.0.0.1:1234   LM Studio   (无 Key)     模型 …
```

## 什么时候用

- 想把本机模型 API 共享给同一 Wi-Fi / 内网的设备（同事、其他电脑、NAS、手机）；
- 本机同时跑着多个引擎 / 多个模型，想让它们**共用一个地址**，不想记每个引擎的端口和 Key；
- 引擎每次重启端口和 Key 都会变（Strata、Bionic），希望客户端永远不用改配置；
- 要搭公网 relay 时，本 skill 是 GPU 侧的稳定入口（公网部分另行处理）。

不适用：公网入口（需要云机器 + SSH 隧道）；跨机器聚合（本网关只聚合**本机回环**上的引擎）。

## 同一件事的两种说法

- **切换**（v1 行为，仍在）：`backend.json` 指定唯一后端，后端变了就重启代理。适合只有一个引擎。
- **聚合**（v2 行为，默认）：`router8090.js` 常驻，同时连多个引擎，按 `model` 分发。装好即有，无需配置。
  两者共存：`engines.json` / 自动发现到的引擎都会被聚合；`backend.json` 只是「发现来源之一」。

## 工作原理

1. **发现**（守护进程 `gateway-daemon.ps1` 每 5 秒）：按下面顺序找引擎，按端口去重、先到先得。

   | 顺序 | 来源 | 说明 |
   |---|---|---|
   | 1 | `engines.json` | 用户显式声明，最优先。**只写你想手动管的引擎**，其余照常自动发现 |
   | 2 | `%USERPROFILE%\.strata\data\native-instances\*.json` | Strata 原生实例：读 `port` / `api_key` / `model_name` / `aliases`；**要求端口确实在听** |
   | 3 | `backend.json` | v1 兼容的固定后端 `{host,port,key}` |
   | 4 | `llama-server.exe` 命令行 | 解析 `--port` / `--api-key`（Bionic / LM Studio 动态端口） |
   | 5 | 固定端口 `11434` / `1234` | Ollama / LM Studio 的默认端口，在听就收 |

   发现的引擎合并写成 `upstreams.json`（每次集合变化才重写，**没有引擎时不覆盖**，避免打断在用入口）。

2. **热加载**（`router8090.js` 每 2 秒）：只读 `upstreams.json`，内容变了就地换配置，**不重启进程、不断正在进行的请求**。
3. **建目录**（每 15 秒，或首次请求时）：并发问每个引擎 `GET /v1/models`，把结果合成一张 `模型 id → 引擎` 的对照表。
4. **路由**：按请求体里的 `model` 依次尝试
   - 对照表精确命中（含引擎自己报的别名）→ 送到该引擎；
   - `"<引擎名>/<模型名>"` 前缀写法 → 送到指定引擎，转发前把 `model` 改回真实 id（同名模型并存时用这个）；
   - `DEFAULT_UPSTREAM` 指定的兜底引擎；
   - 都没有 → `404 model_not_found`，响应里带 `available` 清单。

5. **换 Key + 透传**：把客户端的 `Authorization: Bearer <固定Key>` 换成该引擎自己的 Key（引擎无 Key 就不带），请求体原样转发；回包 `pipe` 直出，不缓冲，SSE 逐块到达。响应头 `x-gateway-upstream: <引擎名>` 告诉你这次落在哪。

## 文件说明（本 skill 文件夹内）

| 文件 | 作用 |
|---|---|
| `router8090.js` | **主入口**（零依赖 Node）：鉴权 + 按模型名分发 + 换 Key + SSE 透传 + `/v1/models` 合并清单 + `/health` + 热加载 |
| `gateway8090.js` | v1 单后端代理，`router8090.js` 不存在时回退到它（兼容旧安装） |
| `gateway-daemon.ps1` | Windows 守护：发现引擎、写 `upstreams.json`、拉起/守护路由进程（崩溃自拉起，180s 内 3 次则退避 60s）、单实例锁 |
| `setup-lan-gateway.ps1` | 一键部署：复制文件 + 生成稳定 Key + 收紧 Key 权限 + 防火墙 + 开机自启 + 健康检查 |
| `gen-lan-key.ps1` | 单独生成稳定 Key（`sk-lm-<64hex>`，.NET 密码学随机数） |
| `engines.json` | （可选，装好后手建）用户显式声明的引擎清单 |
| `upstreams.json` | （运行时生成）发现结果，内含各引擎明文 Key，**每次写入后自动收权为仅当前用户可读+写** |
| `gateway-bind.txt` | （可选）绑定地址，如 `0.0.0.0`（默认）、`127.0.0.1`、组网虚拟 IP |
| `README.md` | 架构图 / 请求时序图（GitHub Mermaid 原生渲染） |

## 部署

```powershell
# 局域网可用（默认 0.0.0.0，需放行防火墙）
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1

# 只给本机用（绑 127.0.0.1，不建防火墙规则）
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -Local

# 换端口 / 装到别处 / 限流（默认 300 次每 IP 每 60s；0 = 不限；回环地址永不限流）
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -Port 8091 -InstallDir D:\gw -RateMax 120
```

脚本默认装到 `%USERPROFILE%\local-llm-gateway`，结束时打印 Base URL / API Key / 健康检查结果。部署前会用 `Get-NetTCPConnection` 做端口占用预检；失败时会直接打印 `gateway-daemon.log` 尾部。

**装完不用配引擎**：只要引擎在跑、端口在听，5 秒内自动出现在 `/v1/models` 里。

### 手动登记引擎（可选）

需要固定名字、或引擎在别的端口又不想被自动发现时，在安装目录建 `engines.json`：

```json
[
  { "name": "ollama", "port": 11434, "key": "", "models": ["qwen2.5:7b", "llama3.1:8b"] },
  { "name": "lmstudio", "port": 1234, "key": "sk-lm-xxxx", "models": [] },
  { "name": "remote-gpu", "host": "192.168.1.60", "port": 8080, "key": "k", "models": ["mixtral"] }
]
```

- `name` 会给路由用（`"ollama/qwen2.5:7b"` 这种前缀写法），也是 `/v1/models` 里的 `owned_by`；
- `models` 可以留空 —— 网关会自己问该引擎的 `/v1/models`；写了就当作提示，只影响首帧之前的路由；
- `host` 缺省 `127.0.0.1`；写成别的机器就等于把这台网关当成**反向代理**用（注意鉴权与网络可达性）。

## 客户端接入

```python
from openai import OpenAI
client = OpenAI(base_url="http://192.168.1.50:8090/v1", api_key="<固定Key>")

# 先看有什么
for m in client.models.list().data:
    print(m.id, m.owned_by)         # owned_by = 引擎名

# 直接按模型名用，网关自己找引擎
r = client.chat.completions.create(model="gyro-gyro-s", messages=[{"role":"user","content":"你好"}])
r = client.chat.completions.create(model="qwen2.5:7b", messages=[{"role":"user","content":"你好"}])

# 两个引擎有同名模型时，用引擎名显式指定
r = client.chat.completions.create(model="ollama/qwen2.5:7b", messages=[{"role":"user","content":"你好"}])
```

```bash
BASE=http://192.168.1.50:8090; K=<固定Key>
curl -s $BASE/v1/models -H "Authorization: Bearer $K"

curl -sN $BASE/v1/chat/completions -H "Authorization: Bearer $K" -H 'Content-Type: application/json' \
  -d '{"model":"gyro-gyro-s","messages":[{"role":"user","content":"你好"}],"stream":true}'
```

## 排障

1. **先看 `/v1/models`**：它同时是「引擎发现是否成功」的检查。
   - 空列表 → 守护没发现引擎：看 `<InstallDir>\gateway-daemon.log`（`no local engine found - waiting`），确认引擎端口在听（`Get-NetTCPConnection -State Listen -LocalPort <端口>`）；Strata 实例文件要求端口在听才会被收；
   - 少了某个模型 → 那个引擎的 `/v1/models` 没返回它，或它把模型放在别名里（我们只认 `data[].id`）；
   - 15 秒内新增的模型可能还没进表（`CATALOG_TTL_MS`）。
2. **`/health` 两个样**：本机访问返回完整清单（含每个引擎的 alive / 模型数）；**局域网访问只回 `{"status":"ok"}`**（不把内部引擎地址泄露给内网）。这不是故障。
3. **`404 model_not_found`**：模型名不被任何引擎承认，响应里的 `available` 就是当前全表。注意 `/v1/models` 里同一个模型可能出现两次（真实 id 和别名），两个都能直接用。
4. **502 `cannot reach engine X` / `upstream idle timeout`**：路由连上了但引擎长时间不回字节。单槽引擎（Strata、llama-server 单实例）会**排队**：前面有一个长 prompt 的 prefill 时，你的请求可能要等几分钟，期间一个字节都没有。空闲超时默认 10 分钟（`UPSTREAM_IDLE_MS`），客户端断开时会一并中断上游。查引擎是否在忙：`Get-Content <strata 日志> -Tail 20`。建议调用方用 `"stream": true`，至少能看到第一块。
5. **网关没起来**：看 `gateway-daemon.log` 尾部；`[FATAL] gateway crash loop` 说明路由进程反复崩，多半是 `upstreams.json` 写坏了或端口被别的程序占着。
6. **守护进程没起但端口在用**：单实例锁 `Global\GwGateway-<端口>` 被残留进程占着，看 `Get-CimInstance Win32_Process -Filter "Name='powershell.exe'"` 的命令行。
7. **改代理后局域网连不上、本机正常**：网卡网络配置文件是 `Public`。脚本默认建 `Profile Any` + 限本机网段的规则，若仍不通手动补：
   `New-NetFirewallRule -DisplayName 'Local-LLM-Gateway-8090' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 8090 -Profile Any -RemoteAddress 192.168.1.0/24`
8. **`[FATAL] stable-api-key.txt missing`**：Key 文件在，但当前用户读不到 —— 典型是历史上用 `icacls /inheritance:r` 收权时没留运行用户的读权限（Administrators 显示 `Group used for deny only` 的机器上很常见）。修：
   ```powershell
   $me = "$env:USERDOMAIN\$env:USERNAME"
   icacls "$env:USERPROFILE\local-llm-gateway\stable-api-key.txt" /grant:r "${me}:(R)"
   ```
   现在的 `setup-lan-gateway.ps1` 收权后会自动读一遍自检，读不到就回滚。
9. **`.ps1` 改完中文变乱码、`&`/引号报解析错** → 存成了无 BOM 的 UTF-8，Windows PowerShell 5.1 按 GBK 解码。用 `[IO.File]::WriteAllText($p, $txt, [Text.UTF8Encoding]::new($true))` 补 BOM。
10. **远程装完一会儿就没了**（SSH / WinRM 会话里 `Start-Process` 拉起的进程随会话回收）→ 用计划任务托管（同上文 `Register-ScheduledTask`，不带 `-Principal` 即当前用户）。
11. **速度参考**：27B + MTP 推测解码约 28~31 tok/s；裸跑无推测解码 5~6 t/s 属正常。

## 安全须知

- **固定 Key 等同密码**：拿到就能消耗本机算力和电费。勿提交仓库、勿乱发。
- **`upstreams.json` 含各引擎的真实 Key（明文）**。守护进程**每次**写完都会 `icacls /inheritance:r`，只留运行者读+写（`Move-Item` 生成的新文件会继承父目录 ACL，所以不能只做一次）；换机器或换用户后请确认该文件权限。
- 默认绑 `0.0.0.0`：同网段拿到 Key 就能用。只想本机用时部署加 `-Local`。
- 网关对引擎只读（只调 `/v1/models` 与转发），不写引擎、不动引擎的配置。
- 日志里 URL 上的 Key 参数会被脱敏；引擎的真实 Key 不出现在日志里。

## 限制

- `gateway-daemon.ps1` 是 Windows PowerShell 实现；Linux/macOS 上 `router8090.js` 可以直跑（自己给 `UPSTREAMS_FILE` + `LAN_GATEWAY_KEY`），但要自写等价守护。
- 只聚合**本机**引擎（`engines.json` 里写 `host` 可以借道做反代，但那时故障域也变成上游机器）。
- 不做负载均衡、不做重试转发：一个模型名只对应一个引擎。要「同一模型多副本」请用专门的推理网关。
- 只覆盖局域网；公网入口需额外搭云 relay + SSH 反向隧道。
