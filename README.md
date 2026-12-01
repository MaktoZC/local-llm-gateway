# Local LLM Gateway（多引擎聚合）

把本机**所有** OpenAI 兼容的模型引擎（Strata、llama-server / Bionic / LM Studio、Ollama、以及任意自建服务）聚合成**一个固定地址 + 一个固定 Key**：客户端填一次 `http://<本机IP>:8090/v1`，用 `model` 字段选引擎——`qwen3.8-flash-next-gyro-gyro-s` 走 Strata，`llama3:8b` 走 Ollama，不需要记端口也不需要记各家 Key。

> 适用于 DSH（DeepSeek Harness）skill 目录。默认监听 `0.0.0.0`（`-Local` 可改为仅 `127.0.0.1`），明文 HTTP；固定 Key 等同密码，只发给可信设备。

## 1. 一句话原理

**发现 → 合并清单 → 按模型名分发。** 守护进程每 5 秒扫一遍本机有哪些引擎在听（端口 + Key + 模型清单），写成 `upstreams.json`；路由进程热加载这张表，把每个上游的 `/v1/models` 合成一份清单，然后按请求里的 `model` 把请求转给对应的那个引擎。引擎重启、换端口、新加载模型都不需要改客户端配置。

## 2. 文件结构

```mermaid
flowchart TB
    ROOT["local-llm-gateway/"]
    ROOT --> SK["SKILL.md<br/>部署步骤 / 用法 / 排障 11 条"]
    ROOT --> SETUP["setup-lan-gateway.ps1<br/>① 一键部署"]
    ROOT --> KEY["gen-lan-key.ps1<br/>② 生成固定 Key"]
    ROOT --> DAEMON["gateway-daemon.ps1<br/>③ 看门狗（发现引擎 + 拉起路由）"]
    ROOT --> ROUTER["router8090.js<br/>④ 多引擎路由器（零依赖）"]
    ROOT --> GW["gateway8090.js<br/>⑤ 旧版单后端代理（回退用）"]
    ROOT --> AK["stable-api-key.txt<br/>部署时生成"]
    ROOT --> UP["upstreams.json<br/>运行时生成：发现结果"]

    SETUP -.复制.-> ROUTER
    SETUP -.复制.-> DAEMON
    SETUP -.调用.-> KEY
    KEY -.写出.-> AK
    DAEMON -->|拉起 / 崩溃重启| ROUTER
    DAEMON -->|每 5s 写入| UP
    ROUTER -.热加载.-> UP
```

## 3. 运行时数据流

```mermaid
flowchart LR
    subgraph CLIENTS["客户端 · OpenAI SDK / curl / NAS / 手机 / 本机 agent"]
        C["POST http://host:8090/v1/chat/completions<br/>Bearer 固定 Key · model=具体模型名"]
    end

    subgraph GPU["本机（网关侧）"]
        FW["防火墙入站规则<br/>TCP 8090"]
        R["router8090.js<br/>校验固定 Key<br/>按 model 找引擎 → 换成该引擎的 Key<br/>SSE 不缓冲直通"]
        D["gateway-daemon.ps1<br/>每 5s 发现引擎<br/>变化只重写 upstreams.json（不断流）"]
        K[("stable-api-key.txt")]
        U[("upstreams.json")]
    end

    subgraph ENGINES["本机引擎"]
        S["Strata<br/>127.0.0.1:18500 + key"]
        O["Ollama :11434"]
        L["llama-server<br/>动态端口 + 动态 Key"]
        X["任意 OpenAI 兼容服务<br/>（engines.json 手写）"]
    end

    C --> FW --> R
    K -.读取.-> R
    D -->|扫描实例/进程/端口| S
    D -->|探测| O
    D -->|扫描进程| L
    D -->|读取| X
    D -->|写入| U
    U -.每 2s 检查 mtime 热加载.-> R
    R -->|带 Strata key| S
    R -->|带动态 Key| L
    R --> O
    R --> X
```

## 4. 发现顺序

守护进程每轮按下面的顺序找引擎，按端口先去重，先到先得：

| 顺序 | 来源 | 说明 |
| --- | --- | --- |
| 1 | `engines.json` | 手写清单，最可靠；适合任何源里没有的服务 |
| 2 | `%USERPROFILE%\.strata\data\native-instances\*.json` | Strata 实例，读 `port` / `api_key` / `model_name` / `aliases`，且要求端口确实在监听 |
| 3 | `backend.json` | 旧版单后端，只当候选之一；同样要求端口在听 |
| 4 | `llama-server.exe` 进程命令行 | 解析 `--port` / `--api-key`，Bionic / LM Studio 都走这条 |
| 5 | 固定端口 `11434`（Ollama）、`1234`（LM Studio） | 端口在听就接 |

`engines.json` 示例（字段都可省，`name` 缺省为 `engine-<port>`）：

```json
{
  "engines": [
    { "name": "vllm", "port": 8000, "key": "sk-xxx", "models": ["Qwen2.5-7B"] },
    { "name": "ollama", "port": 11434 }
  ]
}
```

## 5. 客户端怎么用

```bash
# 看所有可用模型（合并清单，带 owned_by 标明来自哪台引擎）
curl -s http://192.168.1.50:8090/v1/models -H "Authorization: Bearer $KEY"

# 直接按模型名调用，网关自己找引擎
curl -N http://192.168.1.50:8090/v1/chat/completions \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{"model":"qwen3.8-flash-next-gyro-gyro-s","stream":true,
       "messages":[{"role":"user","content":"你好"}]}'

# 模型名在不同引擎上撞车时，用「引擎名/模型名」强制指定
  -d '{"model":"ollama/llama3:8b", ...}'
```

```python
from openai import OpenAI
c = OpenAI(base_url="http://192.168.1.50:8090/v1", api_key="<固定 Key>")
print([m.id for m in c.models.list()])
print(c.chat.completions.create(model="qwen3.8-flash-next-gyro-gyro-s",
      messages=[{"role": "user", "content": "你好"}]).choices[0].message.content)
```

## 6. 行为约定

- **`/v1/models` 永远可用**，即使某个引擎暂时挂了（该引擎的模型会标 `status.unreachable`）。
- **未知模型返回 404**，响应体里带 `available` 列表，方便客户端自我纠正。
- **SSE 原样透传**，不缓冲、不改写；响应头带 `x-gateway-upstream: <引擎名>`。
- **热加载，不断流**：引擎增减只重写 `upstreams.json`，路由进程 2 秒内自己读到，**不重启进程**（旧版 v1 「一变就重启、断几百毫秒」的行为已去掉）。
- **单槽引擎会排队**：Strata 这类一次只能服务一个会话的引擎，并发请求会等前面的跑完（`UPSTREAM_IDLE_MS` 默认 600000，即 10 分钟无字节才断）。
- **限流**：默认每 IP 每 60 秒 300 次；回环地址（本机）永不限流。`-RateMax 0` 关闭。

## 7. 安全

- `upstreams.json` 含各引擎**明文 Key**（网关要拿它去调上游）。守护进程每次写完都会重设 ACL：`/inheritance:r` + 仅运行者 `(R,W)`，只留 SYSTEM / Administrators。
- 局域网口默认明文 HTTP：Key 只发给可信设备；要过不可信网络就自己套 TLS 反代（Caddy / nginx）。
- 不要把这个端口直接暴露到公网。

## 8. 常见坑（详见 SKILL.md 排障表）

| 现象 | 原因 |
| --- | --- |
| 日志 `[FATAL] stable-api-key.txt missing` | Key 文件 ACL 把运行者踢掉了；重跑 setup 会自检并在读不到时回滚 |
| 装完 `/health` 报未就绪但其实是好的 | 用旧判定读新 `/health`；本仓库已修 |
| 守护反复重启 | 通常是端口被别的进程占了（setup 现在会预检并警告） |
| `.ps1` 中文乱码 / 解析失败 | 必须存成 UTF-8 **带 BOM**（PS 5.1） |
| 模型列表里有 `unreachable` | 那个引擎没起或没加载模型；引擎起来后守护自动接上，不用重装 |

## 9. 端口与产物速查

| 项 | 值 |
| --- | --- |
| 网关端口 | `8090`（`-Port` 可改） |
| 安装目录 | `%USERPROFILE%\local-llm-gateway`（`-InstallDir` 可改） |
| 固定 Key | `<安装目录>\stable-api-key.txt` |
| 发现结果 | `<安装目录>\upstreams.json` |
| 守护日志 | `<安装目录>\gateway-daemon.log` |
| 自启 | Startup 里 `Local-AI-Gateway.lnk` → `start-gateway.ps1` |
