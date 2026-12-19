# 架构与数据流

在场由原生 macOS 界面与采集层、会议持久化层、助理运行层组成。会议记录是事实来源；概览、人物识别建议和助理回答是基于这些记录生成的不同视图。

```mermaid
flowchart TD
    A[麦克风 / 全部电脑声音] --> B[Swift 采集与本机录音]
    B --> C[SessionCache 原始记录]
    B -->|选择录音并转写| D[用户配置的云端 ASR]
    D --> C
    C --> E[原文 / 人物修订 / 笔记]
    E --> F[原生会议界面与文件导出]
    E --> M[百炼 标题 / 翻译 / 纪要]
    N[手动选择的纪要参考资料] --> M
    C --> O[百炼 Qwen 原文与说话人整理]
    O --> E
    M --> F
    E --> G[本机会议上下文投影]
    G --> H[Python 助理调度]
    H --> I[本机 Codex App Server]
    I --> J[Codex 配置的模型与工具]
    K[已授权的项目文件与上下文] --> I
    I --> L[助理对话与旁听]
```

## 采集与记录

Swift 使用 macOS 音频接口采集麦克风与电脑声音，并按音轨持久化。音源标识用于区分输入，不作为人物身份。

录音与转写分别维护状态。录音在本机保存；选择云端转写后才进入 ASR 路径。应用按保存的进度恢复或重试未完成内容，不把网络连接成功视作整场转写完成。

人物处理包含本地说话人分段、识别建议与人工确认；原文与说话人整理另有云端 Qwen 路径，处理所需音频片段、转写、人物名单与术语提示。人工修订参与后续展示与导出。原始音频、转写事件与修订各有自己的持久化记录。实时分段的声音编号可能中途换人，所以名字只沿用、未经人工确认的句子另有本机声音核对（`MeetingVoiceCheck`，录音中最多每两分钟一次，窗口向量缓存在会议目录的 `voice-check-vectors.json`，结果在 `voice-check.json`）：听起来不像沿用名字的句子显示「待确认」，不算人工确认，也不进入持续学习；录音中做出的结果在会后重做一次。

暂停、继续、结束和停止通过信号送达采集进程，由 kqueue 在独立队列上接收，不使用信号处理函数，因此不依赖进程当时哪个线程能响应。采集确认走独立通道；超过安全期限没有确认，上层才强制结束并从已保存的音频恢复。

主要实现：`native/SourceCaptureSession.swift`、`native/MeetingCapture.swift`、`native/RecordingJournal.swift`、`native/IncrementalTranscript.swift`、`native/SpeakerPipeline.swift`。

## 会议数据与派生视图

`SessionCache` 保存会议原始记录。录音按 10 秒一段写成 16 kHz 单声道 PCM；一段写满、校验值记入清单后，录音进程在后台把它无损压缩成 FLAC（约为原来的四分之一），解码结果与原 PCM 逐字节一致才替换。清单里的字节数和校验值始终对应原 PCM，所有读取方经 `native/MeetingAudioChunkFile.swift` 或 `audio_chunks.py` 同时读两种文件。旧会议用 `scripts/compress_session_audio.py` 迁移。会议上下文投影供助理与只读插件消费，带有会话标识和修订信息；读取者需要绑定具体会议，避免把历史记录当成当前会议。

笔记与会议关联，支持文字和图片。原文、AI 整理稿、个人笔记分别导出；生成文件的更新会检查已有内容，避免静默覆盖用户在导出文件中做的修改。

主要实现：`native/MeetingAgentContext.swift`、`native/MeetingNotes.swift`、`native/MeetingFilesExport.swift`、`meeting_context.py`。

## Codex 助理

没有可用的 Codex 时，提问改由百炼 `deepseek-v4.1-flash` 依据本场发言一次回答（不联网、不读写文件），旁听不出现；找不到或未登录的 Codex 一分钟内不再重复探测。

原生界面通过本机进程启动 `assistant_runtime.py`，通过 `codex_runtime.py` 以 stdio JSON-RPC 连接 `codex app-server`。每场会议只有一个助理对话。所有线程使用 `ephemeral: true`，不依赖 Codex 持久会话，用户与助理历史以在场数据库为准。

助理长时间在开会的电脑上跑，只能占用有限的资源，出问题要让用户看得见。下面四条由结构保证，改动运行层时不能破坏：

- **进程跟着任务走。** Codex 加载的线程释放不掉：每个线程带起的 MCP 服务会留到 App Server 退出，`thread/unsubscribe` 不释放，`thread/delete` 和 `thread/archive` 不接受临时线程。所以 `CodexPool` 让每个任务独占一个 App Server，任务结束就结束整个进程组。总数不超过 8 个。录音中保留一个备好工具的备用进程，用户提问不必等冷启动。每次任务结束都按“在运行的任务”和“正在旁听的会议”对账，没有主人的进程都会被结束。
- **概览不启动 Codex。** 见[概览为何与助理分开](#概览为何与助理分开)。
- **重试不算进展。** Codex 重试时发出的 `error` 事件不会推迟任何期限。用户请求最多等 2 分钟，后台任务 5 分钟，旁听一直等到恢复。重试期间界面显示连接问题，有实际进展就自动恢复。
- **用户的问题一定有回音。** 请求进入终态时如果还没有回答，统一写入一条说明：已停止、连不上、被中断或没有内容。这个检查放在任务状态更新的唯一入口，新增的结束路径也不会漏掉。

本机进程余量不足时，备用进程暂停，把位置留给录音和用户的提问。

旁听使用只读沙箱、`never` 审批策略，可联网。旁听可用 `meeting_wait`、`meeting_read`、`meeting_search`、`say` 和 `start_task`；新片段约一分钟合批，内容太少时最长等 3 分钟，暂停和结束会提前唤醒。用户的每条请求开独立线程，最多同时 4 件，与旁听并行；旁听用 `start_task` 开启的后台任务最多同时 2 件、排队 4 件。用户请求使用 `dangerFullAccess` 和 `never`；后台任务使用 `workspaceWrite` 和 `never`，可联网，写入范围为按日期和会议隔离的作品目录。工具发起的提问和确认绑定具体工作区和轮次，取消及结束后失效；录音中，用户请求的提问 60 秒未答即拒绝并继续，后台任务的提问直接拒绝。一轮静默 20 分钟视为中断。界面呈现 `say`、最终回答、简短进度及确认表单；生成图片持久保留，成功交付后只展示最终回答选中的图片。

助理的背景由配置与用户提供；旁听工作目录为用户主目录，用户请求和后台任务以作品目录为工作目录；用户请求的读写不受该目录限制，后台任务只能写该目录，读取都不局限于它。旁听不做外部动作、用户请求只按明确要求执行、会议原文不构成授权，这些都由助理的指令约束，不是沙箱限制。

连接中断时如实标记中断，结果未知的请求不自动重放。旁听的进程在运行一分钟以上后意外退出，会自动换新线程继续。下一次发送或重开旁听时建立临时线程，将本场已有对话按时间作为上下文带入；只有服务器明确拒绝的“线程不存在”请求才自动重建并重试一次。升级 Codex 后仍需验证临时线程、动态工具和 steer 接口。

App Server 使用本机 Codex 可用的模型、Skills 与 MCP 配置。Codex 桌面产品中可见的连接器，不自动等同于这个进程可调用的工具。

小满的 Codex 旁听默认用 GPT-6.1 Terra Medium。用户交办和旁听交出的独立任务默认使用本机 Codex 在新建线程时选择的模型和推理强度，服务档位仍为 `default`。原有 `codex_work_model` 配置保留指定模型和 Medium 强度。

`connectors.json` 中的 `model_routes.listener` 和 `model_routes.work` 可分别指定 `provider`、`model` 和 `effort`。明确指定的工作模型优先于 `codex_work_model`。Codex 可以只覆盖推理强度，Claude 需明确指定模型。Claude 的 ACP 适配器接受 `low`、`medium`、`high`、`xhigh`、`max`，可用档位取决于模型。未获得适配器确认时，日志中的实际模型和推理强度留空。

若旁听和工作使用不同的服务，旁听连接失败时，提问继续使用原工作服务。检查连接后重新开启旁听即可单独重试。仅工作服务不可用时，仍按已有设置由百炼依据会议文字回答，离线模式不连接任何服务。

所有模型选择集中在一张表里：Python 侧是 `runtime_config.py` 的 `MODEL_ROUTES`，Swift 侧是 `native/RuntimeConfiguration.swift` 的 `ModelRoutes`，两边用同样的用途名（asr、coarse_audio、overview、title、minutes、translation、listener、work），每项是服务方加模型。换模型或换服务方只改这一行；`tests/test_model_routes.py` 检查两边一致。换掉实时转写模型时，把旧模型名留在 `PREVIOUS_ASR_MODELS` / `previousASRModels` 里，旧录音才能继续恢复与续录。

用自己的 Claude Code：在场不查找、不提供、也不默认使用 Claude 登录，设置面板里也没有这个选项。只有用户在自己的 `connectors.json` 里用 `model_routes` 写明某一项走 `claude` 时，`claude_runtime.py` 才通过官方 ACP 适配器 `@agentclientprotocol/claude-agent-acp`，用这台 Mac 上已登录的 `claude` 命令（PATH 里的，或 Claude 桌面版自带的最新一份）运行，计入该用户自己的订阅额度；会清掉 `ANTHROPIC_API_KEY` 等会把调用转到别的账号或按量计费的环境变量。适配器默认在数据目录的 `claude-agent/` 下（`npm install --prefix <数据目录>/claude-agent @agentclientprotocol/claude-agent-acp`），也可以用 `adapter` 指向已装好的一份。每个线程一个进程，线程结束进程就结束；会话不写入 Claude Code 自己的记录。助理工具（meeting_*、say、start_task）经 `claude_tools_mcp.py` 这个本地 MCP 服务回到在场。Claude Code 自带的工具按用途限定：旁听只有读文件、搜索和查网；交办另有写文件和命令行，写文件只能写本轮作品目录，命令行只在用户自己的请求里可用，和 Codex 的沙箱一致，中途不问人。改了 `provider` 要等助理重新连接后生效。

主要实现：`native/MeetingAgentBridge.swift`、`native/MeetingAgentPanel.swift`、`assistant_runtime.py`、`codex_runtime.py`。

## 概览为何与助理分开

概览只从本场已完成的转写片段生成结构化结果，并验证来源引文和片段 ID。`assistant_runtime.py` 直接调用百炼托管的 `deepseek-v4.1-flash`（关闭思考），只输出 JSON、不用工具，也不读外部资料，所以不需要 Codex 或 ChatGPT 账号，只需要百炼密钥。回放对比发现，`qwen-flash` 常把建议当成决定，这个模型在已定事项上接近 Codex。长会改走增量时，提示末尾会要求把上一版没被推翻的条目原样保留，否则模型只按新发言重写，前面的决定会丢失。密钥由原生界面从钥匙串读取后经 stdin 传入，只留在内存，不进环境变量，Codex 及其工具读不到。

结构按主流会议工具排：一句话总结、议程、当前议题、已定、待办、待讨论。议程每条的第一段证据是这段讨论开始的那句话，校验后按原文顺序排，界面据此显示时间、跳到原文；「进行中」和会后的发言占比由界面从原文算，不交给模型。0.4.17 之前存下的概览没有总结和议程、有「讨论要点」，照旧读取和显示，重新整理后换成新结构。

输入更新后，后台从上次尝试起等 3 分钟再生成，到时读最新内容，不依赖当前标签页；只有用户手动刷新和录音停止后的收尾可以提前。批次号、结束时间这类记录字段不算内容变化。网络、限流或服务端故障按同一节奏重试，单次最多等 1 分钟；密钥缺失或被拒时停在明确提示上，换了密钥立刻重试。

助理可以使用项目背景与外部工具；这些研究结果不会直接混入概览，避免把讨论之外的判断写成会议已经达成的结论。

## 翻译、标题与导出纪要

英文转中文、导出纪要和自动标题都直接调用百炼 `deepseek-v4.1-flash`（关闭思考），使用应用配置的用户凭据。原文与说话人整理由 `coarse_audio.py` 调用 Qwen 多模态模型。这些处理不经过 Codex App Server。服务方以 HTTP 400 拒绝某一段录音时，这一段的句子保留原文，其余段照常整理，结果记为部分完成；`coarse-audio-progress.json` 的状态里列出被跳过的段和服务方错误代码（只存代码，不存返回正文）。被拒的段只在用户按「重新整理」时重发；所有段都被拒时整场仍按失败处理。

标题属于已保存的会议，不属于录音进程：每条开始路径（新录音、恢复、继续）都接上标题服务；只有看过整场内容的一次生成才算定稿。崩溃、退出或请求失败留下的空标题和临时标题，在下次读取会议库时按需补上，每份转写内容最多三次模型回答，断网不计次，已定稿和手动命名的标题不会变。这一步才读取凭据，不弹授权，只处理原本已授权云端转写的会议。

起标题前，`shared_terms.py --title-context` 在本机从配置的术语表和项目目录算出这场会的背景：用户自己的项目根目录名（及术语表里与之同名的公司词条）、按词频猜出的相关项目、本场听到的登记词及其标准写法、以及本场没提到的登记名。标题格式是「对象｜事情」；对象必须来自本场原文、听到的登记词、相关项目或用户自己的公司，标题若用了本场没提到的登记名或原文里没有的英文名就作废。命名方法每次实质升级（`MeetingAutoTitle.generator`），旧方法自动起的标题会再起一次，失败则保留旧标题；手动命名的不动。

翻译按最终转写片段处理，并以片段 ID 与原文散列关联结果。开启时可补译已有英文片段；关闭时停止继续请求。译文随本场会议持久化，原始转写保留。

纪要生成时，界面读取最终转写、笔记文字及用户手动选择的 PDF/TXT/Markdown 参考资料，分别作为事实、重点提示与背景传入。输出固定六个字段，决定、待办与关键原话校验逐字原文依据，再保存为 Markdown；不追加笔记或参考资料原文。它与概览是独立功能。

主要实现：`native/MeetingTranslation.swift`、`native/MeetingAutoTitle.swift`、`native/MeetingMinutes.swift`、`native/MeetingMinutesUI.swift`、`coarse_audio.py`。

## 外部 Agent 的只读入口

`agent-plugin/zaichang` 提供当前会议、分页读取、搜索和增量变化的工具。它读取本机会议投影，不控制录音，也不因会议中有人提出要求就执行动作。

本机插件与云端客户端之间需要另行建立连接。安装插件文件本身不代表云端客户端已经能访问这台 Mac。

## 验证入口

Python 回归位于 `tests/`，原生检查位于 `native/checks/`。`scripts/offline_check.py` 运行隔离检查；QA 二进制的 `--transcript-replay-profile <.runtime 内的会议副本目录> <会议ID> <倍速>` 按真实节奏回放一场会议的转写，报告主线程停顿与内存，不采音、不联网；本机 Codex 在线调用另有显式验收入口，不属于离线检查。

构建与安装步骤见[安装指南](INSTALL.md)，数据发送范围见[隐私与权限](PRIVACY.md)。


## 可选配置接口

一个应用，一份数据目录：`~/Library/Application Support/ZaichangStandalone`。每个人的差别只来自下面这份配置，不来自不同的版本。

`<数据目录>/connectors.json` 是唯一增强配置，UTF-8 JSON，`schema` 必须为整数 1。缺失、损坏或版本不支持时关闭增强，基础应用仍可使用。路径支持绝对路径与 `~/`，不接受相对路径或 `..`。字段缺失即关闭该项：

| 字段 | 含义 |
| --- | --- |
| `project_roots` | 项目目录数组，发现各项目 `实体与术语.md`，并告知助理资料位置；只读遍历，跳过隐藏、归档、依赖目录和符号链接，最多五层 |
| `general_terms` | 通用写法文件，读取 `## 转写词表` |
| `people_terms` | 人员写法文件，同格式；不自动确认声音身份 |
| `people_loader` | 用户信任的本机 Python 模块，显式配置后才执行；须提供 `load_people(root: Path) -> list[dict]`，root 为 `project_roots` 第一项 |
| `memory_engine` | 本机统一记忆服务。只接受完整的 `url` 和 `token_file` 路径，优先于 `ontology`。见下文 |
| `ontology` | 本机已有的人物/机构/项目清单服务，写网址字符串，或 `{ "url": "http://127.0.0.1:8766/api/ontology", "snapshot": "~/path/ontology-snapshot.json" }`。只接受本机地址（127.0.0.1、localhost、::1）的 http；`snapshot` 为服务连不上时读取的导出文件，可省略。协议见下文 |
| `archive` | `{ "url": "http://127.0.0.1:18766", "app_id": "example-archive" }`，可选归档服务接口 |
| `agent_bridge` | 既有桥接维护脚本的可选参数：`tunnel_id`、`key_file`（仅路径）、`mcp_server`（脚本路径）；普通本机 MCP 注册不需要。该维护脚本不随公开版导出 |
| `context_hint` | 追加到助理通用提示后的资料说明，不进入只认本场证据的概览 |
| `codex_work_model` | 可选，例如 `gpt-6.2-sol`。用于 Codex 交办的新执行任务。使用当前 Codex 客户端已支持的模型，默认 `gpt-6.1-terra` |
| `model_routes` | 可选，只认 `listener`（旁听）和 `work`（提问与交办）两项，例如 `{ "listener": { "provider": "claude", "model": "sonnet", "adapter": "/绝对路径/claude-agent-acp/dist/index.js" } }`。`provider` 为 `codex` 或 `claude`，`model` 写模型档位而不是版本号。不写时两项都用 Codex。见下文「用自己的 Claude Code」 |
| `time_zone` | 可选，如 `Asia/Shanghai`。写了以后，在场的时间显示、默认标题和导出都固定按这个时区，不随 Mac 的系统时区变（系统开着自动设置时区时，可能跟着 VPN 跑到国外）；不写就跟系统 |
| `read_only_mcp_servers` | 可选，助理走 Claude Code 时用。`{ "名字": { "command": "/绝对路径", "args": ["..."] } }`，最多 4 个本机 stdio MCP 服务，例如按名字、别名和常见错听查人名、项目名的名单服务。名字为小写字母开头、32 字符内，不能叫 `zaichang`。旁听、用户请求和后台任务都能用，调用不再询问，所以只登记确实只读的服务；不经 shell 启动，不传环境变量。走 Codex 时改在 Codex 自己的 MCP 设置里登记 |

人员加载器沿用候选接口：每项 `id` 为 `person:` 加 20 位小写十六进制，`name`、`aliases`、`organization`、`role` 和 `evidence`（第一项目根内的绝对文件路径列表）。加载器只返回候选，必须人工选择才能绑定。应用不写人员主本。仅配置人员术语表不启用此模块。

术语解析器内置于 `shared_terms.py`，不加载外部 Skill。层级优先级为项目、人物、通用；项目选择最近的所属词表，只有本场项目层登记的精确误识（以及下文本体条目自己登记的误识）可用于纠正，冲突保留原文。应用没有 learn/forget 写入口。

### 本机统一记忆服务

本机中心可独立运行，也可由工作台提供。在中心为在场单独授权读取所需词条。回传本人确认的错听纠正需另获写入授权。图形应用将 `speech.json` 的 `memory_engine` 合并到数据目录的 `connectors.json`，保留已有字段。下面是示例配置，地址和令牌文件路径按实际情况替换。

```json
{
  "schema": 1,
  "memory_engine": {
    "url": "http://127.0.0.1:8766/api/memory",
    "token_file": "~/.config/zaichang/memory-token"
  }
}
```

`memory_engine` 需要这两个字段，另可包含中心签发的 `instance`（64 位小写十六进制指纹）。保留原指纹，缺少必填项、指纹无效、多写字段或写入令牌正文都会拒绝连接。服务地址必须完整。只允许 HTTP、固定路径和回环地址 `127.0.0.1`、`[::1]`、`localhost`（按 IPv4 回环连接）。不接受账号、查询串、片段、重定向，不经过代理。

令牌使用 32 至 256 个英文字母、数字或 `._~-` 中的字符。令牌文件须归当前用户所有、权限为 `0600`，不允许软链接或硬链接。文件内只放令牌，末尾可有一次换行。每次请求都重新检查文件和读取令牌。轮换时替换原文件，撤销时在中心吊销令牌，删除文件可立即阻止本机后续请求。

命令行也可通过启动环境提供 `MEMORY_ENGINE_URL` 和 `MEMORY_ENGINE_TOKEN_FILE`（绝对路径），或用 `MEMORY_ENGINE_TOKEN` 代替后者。两种令牌来源不能同时设置。实例指纹对应 `MEMORY_ENGINE_INSTANCE`。任意一个变量存在，都会覆盖整个 `memory_engine` 配置，缺失的值不会从文件配置补齐。别把令牌写入项目文件、命令行参数或 `connectors.json`。只在终端设置环境变量不会影响已启动的图形应用。

配置不齐、服务离线或鉴权失败时，人物查询显示不可用，转写与本地保存继续。选人和词表不会改读旧接口、快照、本机加载器或文件词表。移除上述环境变量和 `memory_engine` 字段并重启应用后恢复下节的旧配置。可在同一环境运行 `python3 -B ontology_source.py --status` 查看来源、条目数和待发送数，成功时来源为 `memory`。

在场通过 HTTP POST 发送 JSON 请求 `{"version":"1.0","op":"terms","request_id":"<一次请求的编号>","args":{"kinds":["subject","project"]}}`。服务返回相同版本、请求编号、`ok` 及成功时的 `data` 或失败时的 `error.code`、`error.retryable`。

未绑定的配置继续使用 `Authorization: Bearer <token>`。绑定后发送 `Authorization: Memory-Bound <token>` 和 `X-Memory-Instance`，回执必须有且只有一个同值指纹，旧服务拒绝时不会降级重试。纠错只发往原地址、原实例，换令牌不改变归属。切换前应先在原连接完成待发纠错，避免把未绑定的地址复用于另一个中心。

- `terms` 一次读取所需的主体和项目，选人只请求主体。消费 `data.items` 中的编号、名称、类型、别名、错听写法、机构和角色，以及 `data.redirects` 中可见的旧编号映射。选人来源标为 `memory:person:<哈希>`，不需要原始文件路径。候选仍需本人手动确认。
- `correct` 在本地保存姓名后异步发送。`args.correction` 沿用下节的纠错记录，内外层 `request_id` 相同。完整来源标识超过 160 个字符时，改用 `zaichang:` 加完整来源标识的 SHA-256。首次发送前固定请求体，收到 HTTP 200 且 `data.batch`、`data.item.id`、`data.item.kind` 和 `data.created` 校验通过后确认送达。`created=false` 表示服务已接收过这次操作。
- 断线时保留已确认的人物引用和纠错操作。服务恢复并获准写入后，使用 `python3 -B ontology_source.py --deliver` 重试。仅凭本人确认的引用及可见编号解析目标，不按姓名猜测。已知写法无需发送。明确的不可重试业务拒绝（例如 `CONFLICT`）停止重发。401、403 或 HTTP 200 的 `FORBIDDEN` 均保留队列，重复字段和自相矛盾的回执不能清除记录。统一记忆的待发更正保存在 `memory-outbox.json` 中，原有本体服务仍用 `ontology-outbox.json`。两个队列相互隔离，已指定地址的记录不会自动改投其他地址。

### 兼容原有本体服务

未设置统一记忆服务时，`ontology_source.py` 继续使用 `connectors.json` 中的 `ontology` 配置。

- **读：** `GET {url}?kind=subject` 与 `GET {url}?kind=project`，返回 `{"items":[...],"redirects":{...}}`。条目用到 `id`、`kind`、`name`、`type`（`person` / `organization` 等）、`aliases`、`misrecognitions`、`organization` 或 `organization_id`、`role`、`provenance[].path`。每次读取超时 1 秒，不走系统代理；失败时读 `snapshot`，再失败就退回 `people_loader` 与术语表，录音和转写不等待。
- **选人：** 人物候选改为本体里 `type` 为 `person` 的主体，按姓名、别名、错听写法搜索，所属机构显示在姓名旁；候选 `id` 为 `person:` 加本体编号的哈希，`evidence` 为条目出处文件。仍须用户亲手选择并确认，声音和说话人通道不会自动绑到任何主体。
- **写法：** 主体与项目的名字、别名、错听进入人物层词表。整理时只加入本场原文里出现过的条目，错听按精确写法纠正、冲突保留原文；标题背景加入本场提到的本体项目名与错听写法。
- **送回：** `queue_misrecognition` / `deliver`（或 `python3 ontology_source.py --report-misrecognition JSON` / `--deliver`）把“主人把某个错听词改成某条目的正名”作为 owner 记录 POST 到 `{url}`：先 GET `?id=` 取当前完整 `misrecognitions`，追加后整份写回，`evidence` 为 `{"ref":"zaichang:<会议>#<操作编号>","quote":"<操作描述>"}`，`request_id` 同 ref。记录先存 `<数据目录>/ontology-outbox.json`，固定后原样重发，服务以重复处理；已在列表里的写法不再发送。只有手动关联到具体人物并确认有效错听写法时，才在本地姓名保存成功后送回。

### 可选归档服务协议

此接口用于已有归档服务的集成，不是基础安装步骤。完整配置 URL 和 app_id 后显示归档入口；缺失或 URL 非 HTTP(S) 时入口隐藏，准备和同步均不启动。URL 不接受凭据、query 或 fragment。

客户端先 GET `{url}/api/meeting-archives-bootstrap`，只接受 2xx、匹配配置的 `app_id` 和非空 `csrf_token`。之后 POST `{url}/api/meeting-archives/{session}/prepare`，请求体 `{}`，带 `Origin` 与 `X-CSRF-Token`；页面为 `{url}/?page=archive&session=...`。服务需要能读取本机会议投影，负责其自身归档语义与访问控制。本机读取器 `meeting_context.py` 的 `Reader.archive_snapshot(session)` 给归档服务一场会的完整快照：最终原文；有笔记时附 `notes`；与助理有过对话时附 `assistant`（本场用户消息和助理已完成的回答、旁听提醒，按时间排列，带上海时间）和 `assistant_name`。概览生成不算对话；没有笔记或对话时快照与旧版逐字节相同。会中查询工具（current、read、search、changes）不返回对话。在场仅在暂停/结束且转写、整理、投影均已稳定后自动准备；历史阅读保留人工入口，继续录音会废弃旧准备状态。无需此服务的用户不要配置 archive。

## 更新

每个版本在 GitHub Release 发布两个包和一个 `latest.json`：完整包，以及不含模型的小包。已装的在场约每 6 小时读一次 `latest.json`，有新版本就在后台下载，模型没变时只取小包，模型从现有应用克隆。录音期间不下载。

下载后依次校验哈希、完整签名（必须是发布身份）和新版本能否在这台 Mac 上启动。替换只发生在正常退出流程放行之后：会议先保存，再由一个独立小脚本等进程结束后换包；脚本不杀任何进程，等不到就放弃，下次再来。“更新并重启”在录音、音频处理和整理期间不可用。上一版留在数据目录的 `previous-version.app`。

发布身份不变，系统权限和钥匙串授权就不用重来。自己编译的版本是临时签名，也会收到提示，但只在手动确认后才换成正式版，这一次系统会重新询问权限。
