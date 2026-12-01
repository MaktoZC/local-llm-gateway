# LAN LLM API Gateway

把本机任意 OpenAI 兼容的模型后端（LM Studio / llama-server 自动探测，或 Ollama / lms server 等手动指定固定地址）包装成一个**稳定的局域网 OpenAI 兼容 API**：固定端口 + 固定 Key + 自动跟随后端重启 + SSE 流式无损透传，简化本地部署时 API 网关与密钥的配置流程。

> 适用于 DSH（DeepSeek Harness）skill 目录。网关默认监听 `0.0.0.0`（可用 GATEWAY_BIND 指定地址），内网访问由防火墙规则收敛，明文 HTTP；固定 Key 等同密码，只发给可信设备。

## 1. 文件结构与职责

```mermaid
flowchart TB
    ROOT["lan-llm-gateway/"]
    ROOT --> SK["SKILL.md<br/>技能说明 / 部署步骤 / 排障 8 条"]
    ROOT --> SETUP["setup-lan-gateway.ps1<br/>① 一键部署入口"]
    ROOT --> KEY["gen-lan-key.ps1<br/>② 生成固定 Key"]
    ROOT --> DAEMON["gateway-daemon.ps1<br/>③ 看门狗"]
    ROOT --> GW["gateway8090.js<br/>④ 反向代理（零依赖）"]
    ROOT --> BK["backend.json<br/>部署时可选生成"]
    ROOT --> AK["stable-api-key.txt<br/>部署时生成"]

    SETUP -.复制.-> GW
    SETUP -.复制.-> DAEMON
    SETUP -.调用.-> KEY
    SETUP -.生成.-> BK
    KEY -.写出.-> AK
    DAEMON -->|拉起 / 重启| GW
```

## 2. 运行时架构与数据流

```mermaid
flowchart LR
    subgraph CLIENTS["局域网客户端 · OpenAI SDK / curl / NAS / 手机"]
        C["HTTP :8090<br/>Bearer 固定 Key"]
    end

    subgraph GPU["GPU 机器 · Windows（网关侧）"]
        FW["防火墙入站规则<br/>TCP 8090 · 限定内网网段"]
        G["gateway8090.js<br/>校验固定 Key → 换成后端动态 Key<br/>SSE 透传（不缓冲）"]
        D["gateway-daemon.ps1<br/>每 5s 探测后端 · 变化即重启<br/>崩溃熔断 · 单实例锁"]
        K[("stable-api-key.txt")]
        BJ[("backend.json<br/>可选固定后端")]
    end

    subgraph BACKEND["本机模型后端"]
        L["llama-server<br/>127.0.0.1:动态端口 + 动态 Key"]
        O["Ollama :11434 / lms :1234"]
    end

    C --> FW --> G
    K -.读取.-> G
    BJ -.读取.-> D
    D -->|env 注入 + 拉起| G
    D -->|扫描进程命令行| L
    D -->|读 backend.json| O
    G -->|127.0.0.1:动态端口<br/>带后端 Key| L
    G -->|SSE 透传| O
```

一句话原理：**网关是个 Key 翻译器**。客户端只认我们发的固定 Key；网关校验通过后把请求头换成后端当前的真实动态 Key，再流式透传。后端重启换端口/换 Key 是内部事务，守护进程发现变化就重启网关，客户端无感。

## 3. 一次请求怎么走

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端
    participant G as gateway8090.js
    participant D as gateway-daemon.ps1
    participant B as 模型后端

    Note over D,B: 守护循环：每 5 秒探测后端 port/key，变化就重启网关

    C->>G: POST /v1/chat/completions（Bearer 固定 Key）
    alt Key 不匹配
        G-->>C: 401 invalid_api_key
    else Key 匹配
        G->>G: 过滤 hop-by-hop 头，Authorization 换成后端动态 Key
        G->>B: 转发请求（stream: true）
        loop 每个 token
            B-->>G: SSE data 块
            G-->>C: 原样透传（pipe，不缓冲）
        end
    end

    Note over G,D: 崩溃 exit 97 → 守护拉起；180s 内 3 次 → 熔断 60s
```

## 4. 文件清单

| 文件 | 行数 | 职责 |
|---|---:|---|
| `SKILL.md` | 108 | DSH skill 定义：触发场景、工作原理、部署、客户端示例、排障、安全须知 |
| `setup-lan-gateway.ps1` | 204 | 一键部署：复制文件 → 生成 Key → 写可选 `backend.json` → 防火墙 → 开机自启 → 守护进程 → 健康检查 |
| `gateway-daemon.ps1` | 175 | 看门狗：双后端发现（`backend.json` 优先，回退扫描 `llama-server.exe`）、单实例锁、签名变化重启、崩溃熔断 |
| `gateway8090.js` | 178 | 零依赖 Node 反向代理：固定 Key 鉴权、动态 Key 注入、SSE 流式透传、`/health` 后端探测、优雅退出 |
| `gen-lan-key.ps1` | 36 | 用 .NET 密码学随机数生成 `sk-lm-<64hex>`（256 bit）固定 Key |

部署后在安装目录还会生成 `stable-api-key.txt`、`backend.json`（可选）、`gateway-daemon.log`、`gateway.out.log`、`gateway.err.log`。

## 5. 快速开始

在本 skill 文件夹内执行（Windows，需 Node）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1
```

后端是 Ollama / `lms server start` 这类固定地址时，跳过进程探测：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -BackendPort 11434
```

客户端接入：

```python
from openai import OpenAI
client = OpenAI(base_url="http://<局域网IP>:8090/v1", api_key="<固定Key>")
r = client.chat.completions.create(
    model="任意名字",
    messages=[{"role": "user", "content": "你好"}],
    max_tokens=256,
)
```

健康检查：`curl http://127.0.0.1:8090/health`，看 `backendReachable: true`。

## 6. 边界

- 守护进程是 Windows PowerShell 实现（CIM 进程扫描 + WScript 自启快捷方式）；Linux/macOS 可直接跑 `gateway8090.js`，但要自写等价看门狗。
- 仅覆盖局域网；公网入口需另搭云 relay + SSH 反向隧道。
- 明文 HTTP，Key 在网络里不加密——只在可信内网使用。
