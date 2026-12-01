---
name: lan-llm-gateway
display-name: LAN LLM API Gateway
description: Turn Bionic/LM Studio's local model backend into a stable
  OpenAI-compatible LAN API (fixed port + fixed key, auto-follows backend
  restarts). Use when sharing a local LLM API with other devices on the network.
---

# LAN LLM API Gateway

把本机 Bionic / LM Studio 的模型后端（`llama-server`，127.0.0.1 动态端口 + 每次重启都会变的动态 Key）包装成一个**稳定的局域网 OpenAI 兼容 API**：固定端口（默认 8090）+ 固定 Key + 自动跟随后端漂移 + SSE 流式无损透传。

## 适用场景

- 用户想把本机模型 API 共享给同一 Wi-Fi / 内网的设备（同事、其他电脑、NAS、手机）；
- 用户抱怨"LM Studio 的 API Key 每次重启都变 / 外面连不上"；
- 用户要搭公网 relay 时，本 skill 是它的 GPU 侧基础（公网部分另行处理）。

不适用：公网入口（需要云机器 + SSH 隧道）、非 Windows 守护（见"限制"）。

## 工作原理（一句话）

网关是一个"Key 翻译器"：校验客户端出示的**固定 Key** → 替换请求头为后端**真实动态 Key** → 流式透传。固定 Key 是我们自己发的（代理的属性），与 LM Studio 无关。守护进程每 5 秒扫描 `llama-server.exe` 进程命令行提取 `--port` / `--api-key`，变了就重启网关。客户端永远只看到固定入口。

如果安装目录下有 `backend.json`（`{host,port,key}`，`-BackendPort` 生成），守护进程直接采用它、完全不探测 `llama-server.exe` —— Ollama（11434）和 `lms server start`（1234）这类**地址固定**的后端走这条路，后端本来就出自本机回环。

```
局域网设备 ──HTTP 8090──> gateway8090.js (固定Key) ──HTTP 127.0.0.1:<动态端口>──> LM Studio 后端 (动态Key)
```

## 文件说明（本 skill 文件夹内）

| 文件 | 作用 |
|---|---|
| `gateway8090.js` | 零依赖 Node 反向代理：鉴权 + 换 Key + SSE 透传 + `/health` + 安全加固（见下） |
| `gateway-daemon.ps1` | Windows 看门狗：探测后端端口/Key、变化即重启网关、崩溃自拉起（180s 内 3 次崩溃熔断 60s）、单实例锁 |
| `backend.json` | （可选，部署时生成）固定后端 `{host,port,key}`；存在即跳过 `llama-server.exe` 探测，用于 Ollama / `lms server start` |
| `gateway-bind.txt` | （可选，部署时生成）网关绑定地址，填组网虚拟 IP，如 `10.144.0.5`；网关会自动补 `127.0.0.1` 供本机探测 |
| `gen-lan-key.ps1` | 生成稳定 Key（`sk-lm-<64hex>`，.NET 密码学随机数） |
| `setup-lan-gateway.ps1` | 一键部署：复制文件 + 生成 Key + 收紧 Key 文件权限 + 防火墙规则 + 开机自启 + 健康检查 |
| `README.md` | 项目结构图 / 架构图 / 请求时序图（GitHub Mermaid 原生渲染） |

网关已内置安全加固：Key 只认 `Authorization` 头（**URL 里传 `?api_key=` 不生效**）、SHA-256 + `timingSafeEqual` 恒定时间比较、每 IP 滑动窗口限流（默认 60 次/分钟，环境变量 `RATE_MAX` / `RATE_WINDOW_MS` 可调，`RATE_MAX=0` 关闭）、请求体上限 2 MiB（`MAX_BODY_BYTES`）、上游空闲超时 120s（`UPSTREAM_IDLE_MS`）、`/health` 非本机访问只回最小状态（不暴露后端地址）、日志里 URL 的 Key 参数自动脱敏、支持多地址绑定（`GATEWAY_BIND`，逗号分隔）。

## 部署流程（Windows 目标机）

1. **确认前置条件**：目标机装有 Node（守护进程会在 `%USERPROFILE%\tools\node-v*` 和 PATH 里找 `node.exe`）、Bionic / LM Studio 后端正在跑模型（`Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'"` 能看到进程）。**后端是 Ollama / `lms server start` 时不需要这一步**，改用 `-BackendPort`。
2. **一键部署**（在本 skill 文件夹内执行）：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1

   # 其他参数：-Port 8090 -InstallDir D:\gw -SkipFirewall -SkipAutostart

   # 后端不是 llama-server（Ollama / lms server start）：指定固定后端
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -BackendPort 11434
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -BackendPort 1234 -BackendKey <后端key>
   ```
   脚本默认装到 `%USERPROFILE%\lan-llm-gateway`，结束时打印 Base URL / API Key / 健康检查结果。给了 `-BackendPort` 就写 `backend.json`（默认 host `127.0.0.1`，`-BackendHost` 可改），守护进程直接用它，不再扫进程；不给则自动探测 `llama-server.exe`。
3. **向用户汇报**：Base URL（`http://<局域网IP>:8090/v1`）、API Key、健康检查地址（看 `backendReachable: true`）。
4. **给客户端示例**（OpenAI SDK / curl，见下）。

## 客户端接入示例

```python
from openai import OpenAI
client = OpenAI(base_url="http://<局域网IP>:8090/v1", api_key="<固定Key>")
r = client.chat.completions.create(model="任意名字", messages=[{"role":"user","content":"你好"}], max_tokens=256)
```

```bash
curl http://<局域网IP>:8090/v1/models \
  -H "Authorization: Bearer <固定Key>"

curl http://<局域网IP>:8090/v1/chat/completions \
  -H "Content-Type: application/json" -H "Authorization: Bearer <固定Key>" \
  -d '{"messages":[{"role":"user","content":"你好"}],"max_tokens":200,"stream":true}'
```

模型名后端不校验（`/v1/models` 返回 GGUF 全路径，照抄或自取均可）。

## 排障

1. `curl http://127.0.0.1:8090/health`：
   - 连不上 → 网关没跑：看 `<InstallDir>\gateway-daemon.log`；手动 `Start-Process powershell -WindowStyle Hidden -ExecutionPolicy Bypass -File <InstallDir>\gateway-daemon.ps1`；
   - `backendReachable:false` → 后端没跑或 Key 不匹配：确认 Bionic 模型已加载；守护进程日志会记录 `backend changed (...)`。
2. 局域网设备连不上端口 → 不在同一内网，或防火墙未放行（`New-NetFirewallRule ... -LocalPort <端口> -Profile Private,Domain`，需管理员）。
3. 守护进程没起来 → 检查单实例锁 `Global\Gw8090GatewayProart` 是否被残留进程占用（`Get-CimInstance Win32_Process -Filter "Name='powershell.exe'"` 看命令行）。
4. 速度参考：27B + MTP 推测解码约 28~31 tok/s；裸跑无推测解码 5~6 t/s 属正常，不是故障。
5. **`.ps1` 改完中文变乱码、`&`/引号报解析错** → 文件被存成了无 BOM 的 UTF-8，Windows PowerShell 5.1 会按 GBK 解码。用 `[IO.File]::WriteAllText($p, $txt, [Text.UTF8Encoding]::new($true))` 补上 BOM。
6. **`setup-lan-gateway.ps1` 报「网关尚未就绪」但日志里有 `[+] gateway started`** → 健康检查探不通，不一定是网关没起。若仍失败多为本机安全软件拦截，健康检查不影响实际服务。
7. **远程装机后网关一会儿就没了（端口连不上、日志停在 `[+] gateway started`）** → 通过 SSH / WinRM 会话里 `Start-Process` 拉起的进程会随会话结束被回收。改成计划任务托管：
   ```powershell
   $act = New-ScheduledTaskAction -Execute powershell.exe -Argument '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "<InstallDir>\gateway-daemon.ps1" -Port 8090'
   $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
   Register-ScheduledTask -TaskName 'LAN-LLM-Gateway' -Action $act -Trigger (New-ScheduledTaskTrigger -AtLogOn) `
     -Settings $set -Force
   Start-ScheduledTask -TaskName 'LAN-LLM-Gateway'
   ```
   上面不带 `-Principal`，计划任务默认以**当前登录用户**运行（最小权限，不再用 SYSTEM）—— 前提是这个用户已装好 node、且在 PATH 里。若你坚持改用 SYSTEM 身份，记得 SYSTEM 的 `%USERPROFILE%` 不是你的家目录，且 node 必须在**机器级 PATH** 里（`[Environment]::SetEnvironmentVariable('Path', "$mach;$nodeDir", 'Machine')`），否则报 `node.exe not found`。
8. **局域网连不上、本机 `127.0.0.1` 却正常** → 网卡网络配置文件是 `Public`（`Get-NetConnectionProfile`），而脚本建的防火墙规则只覆盖 `Private,Domain`。补一条限定网段的规则：`New-NetFirewallRule -DisplayName 'LAN-LLM-Gateway-8090-LAN' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 8090 -Profile Any -RemoteAddress 192.168.1.0/24`。（`setup-lan-gateway.ps1` 已改成默认这么建：`Profile Any` + 自动取本机网段，不再依赖网卡是不是 Private。）

## 安全须知（务必转告用户）

- **Key 等同密码**：拿到 Key 就能消耗这台机器的算力和电费。勿提交代码仓库、勿转发无关渠道；
- 固定 Key 长期稳定，后端重启换端口/Key 是内部事务，守护进程自动跟随；
- 网关绑 `0.0.0.0`，同一内网设备凭 Key 即可调用；把 Key 发给谁能用这台机器的算力，就把 Key 当密码管；
- 后端动态 Key 只留在本机（网关进程内存 + 守护进程），不落地、不外发。

## 限制

- `gateway-daemon.ps1` 是 Windows PowerShell 实现（进程命令行探测 + WScript 自启快捷方式）；Linux/macOS 上 `gateway8090.js` 可直接跑，但需要自写等价看门狗（探测后端身份的方式不同，例如读 LM Studio 配置文件或 `lsof` 找端口）。
- 仅覆盖局域网；公网入口需额外搭云 relay + SSH 反向隧道。
