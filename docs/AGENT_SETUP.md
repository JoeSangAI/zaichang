# Agent 安装在场

用户说“帮我安装在场”时，从这里执行。默认由 Codex 完成；其他有本机终端能力的 agent 也可按同样步骤操作。先完成基础安装，再主动推荐下面的可选增强，每项获得用户同意后才配置。不要因为用户暂时不配置增强而阻止使用。

仓库应放在用户目录下（例如 `~/zaichang` 或 `~/Documents/zaichang`），不要放在 `/tmp`、`/private/tmp` 等系统临时目录：在场的数据安全检查会拒绝这些目录的路径别名。在仓库根目录执行命令，记录每步退出状态。安装会从 GitHub 下载签好名的安装包；先告诉用户。已有应用运行时，提醒用户保存并退出，再更新。不要替用户开始录音，不改系统隐私授权，不读取凭据文件或钥匙串。

## 必做：逐步安装并核验

1. 检查环境：

   ```sh
   uname -m
   sw_vers -productVersion
   python3 --version
   ```

   必须是 Apple Silicon（`arm64`）、macOS 15+。Python 3 任意版本、任意安装方式都行（python.org、Homebrew、uv、pyenv、conda、Xcode 命令行工具），不要求用户换版本或换安装方式；一个都没有时，按 [INSTALL](INSTALL.md) 装一个。修复缺项后重查，不继续带病安装。

2. Python 依赖由下一步的安装脚本处理：它按固定顺序找到本机的 Python，先用已经装好 certifi 和 numpy 的那个；都没有时，用 `pip install --user` 给第一个找到的 Python 装这两个包（Homebrew、uv 的 Python 会再加 `--break-system-packages`，只写用户目录），并打印选中的路径。应用运行时按同样顺序找到同一个。不要用全局 `pip check` 判断，也不要为此改动用户的其他包，不用 `sudo pip`。若装包报访问 PyPI 的证书校验失败（`CERTIFICATE_VERIFY_FAILED`），python.org 的 Python 请用户运行安装目录里的 `Install Certificates.command`（例如 `open "/Applications/Python 3.14/Install Certificates.command"`，按实际版本号换）后重跑。

3. 下载并安装正式版（应用约 40 MB，语音模型约 210 MB；首次需要能访问 GitHub）：

   ```sh
   bash install.sh
   ```

   脚本校验哈希和签名，装到 `~/Applications/在场.app`（已有 `/Applications/在场.app` 时更新那一份），不会关闭正在运行的在场：提示已打开时请用户保存并退出后重跑。任一步失败就停止。

4. 核验：

   ```sh
   APP="$HOME/Applications/在场.app"; [ -d "$APP" ] || APP="/Applications/在场.app"
   test -x "$APP/Contents/MacOS/MeetingAssistant"
   /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"
   codesign --verify --deep --strict "$APP"
   ```

   版本应与 GitHub 最新 Release 一致，签名检查退出 0。这不代表麦克风权限、真实录音或云端转写已经验证。数据目录为 `~/Library/Application Support/ZaichangStandalone`；安装不会清空会议资料。以后的版本在场会自己下载并在退出时换上，不用再运行这些步骤。

   只有用户明确要求从源码构建时，才改走 [INSTALL](INSTALL.md) 的源码安装。

5. 检查本机 Codex：

   ```sh
   command -v codex
   codex --version
   codex login status
   ```

   没装 CLI 时按 [官方安装文档](https://developers.openai.com/codex/cli/) 安装。未登录时，请用户**自己在终端运行 `codex login`** 并完成登录。agent 不代登、不索要密码或令牌。用户选择暂不使用 Codex 时，录音、转写、概览、导出和向助理提问都可以用（提问由百炼依据本场发言回答），明确标注旁听和查资料尚未就绪；以后可在设置里点「连接 Codex」。

6. 登录后验证本机连接：

   ```sh
   python3 scripts/check_codex_runtime.py --connection-only --output .runtime/codex-connection
   ```

   确认 `ok: true`、`initialized: true`、`logged_in: true`。此模式只握手和读取登录状态，不启动模型轮次、不发送会议。`--live` 是单独的模型调用验收，基础安装不需要运行。

7. 交接给用户（这一步 agent 无法、也不应核验，告诉用户怎么做即可，不要去读钥匙串或系统隐私数据库）：请用户打开 `~/Applications/在场.app`，按首次启动引导**自己填写百炼密钥**（以后也可以在设置里改）；没填时应用会显示“去设置里填写百炼密钥”，填好后这句提示消失。agent 不在对话中索要、不接收、不替用户写入密钥，也不把它放进 `connectors.json`。用户首次点击开始录音时，再按 macOS 提示授权麦克风与电脑声音；agent 不替用户采音。没有密钥时仍可选择仅录音；实时转写、整理、翻译与生成纪要需要该用户自己的服务凭据。

## 可选增强：安装完成后主动推荐

建议用一句话介绍：“基础功能已装好。还可以让助理了解你的项目，或让你自己的 Codex 读取在场会议。”每项都可选，按需询问；用户拒绝就保持基础安装。

唯一配置文件是 `~/Library/Application Support/ZaichangStandalone/connectors.json`。不存在即可正常使用；首建写 `{"schema":1}`。已有文件先读取、保留未修改字段，只合并获同意的项目，不整份覆盖。使用 UTF-8 JSON；路径可写绝对路径或 `~/`。修改后退出并重开应用；术语文件在运行中最长约一分钟刷新。配置文件不是密钥存放处，不提交到仓库。

### 项目资料目录

可选。不关联时，录音、转写、概览、纪要和提问照常可用，只是助理查不到项目背景，原文整理也学不到项目里的写法。由 agent 先替用户找到工作文件夹，用户确认一次即可。

- **为什么要用户点头：** 配置后，开会时助理能查到项目背景、核对数字；整理原文时，也会按项目里的写法把客户名、产品名写对。这些用途都会让文件内容经用户自己的 Codex 或百炼账号送到云端，所以只用用户同意的文件夹，不扫描整台电脑。另一个原因是：文件夹就是项目的边界，同音词只在本项目内纠正，不会张冠李戴。
- **先自己找：** 只看文件夹名和修改时间，不打开文件内容。在 `~/Documents`、`~/Desktop`、`~/Library/CloudStorage`、iCloud 云盘的前两层里，找近 90 天内有较多文档（PDF、Word、PPT、表格、Markdown）更新的文件夹。跳过下载、应用、代码依赖，以及照片、家庭、财务这类私人文件夹。最多挑 3 个。
- **再问一句：** 把为什么和找到的结果一起说，例如：“想让助理开会时能查你的项目资料，并把客户名、产品名写对吗？我看你的工作文件主要在 `~/Documents/客户` 和 `~/Desktop/方案`。这两个文件夹里的内容，会在需要时经你的 Codex 和百炼使用；其他文件不会碰。用这两个可以吗？”用户可以增删，或者说不用。没找到合适的文件夹，就直接问工作文件放在哪儿。不要提议整个个人主目录。
- **用户说不用：** 什么都不写，也不再追问，接着介绍下一项。
- **以后想关联或取消：** 用户跟 agent 说一句就行。取消就是从 `connectors.json` 删掉 `project_roots`（以及只为它加的 `context_hint`），重开应用。在场不再读取这些文件夹；文件夹里的文件，包括术语表，都属于用户自己，原样保留，在场不删、不留副本。
- **写入：** `project_roots` 为目录数组，例如 `{"schema":1,"project_roots":["~/Documents/Projects"]}`。可加 `context_hint`，例如“先看项目上下文.md 和 README，历史纪要用于背景核对”；指引追加在通用提示之后，不改变会议事实的证据规则。
- **验证：** 确认目录实际存在；运行下面的检查，核对目录数量；重开应用后，请助理找一份用户指定的公开或可读文件并给出实际路径。不要把配置存在等同于模型已读到文件。

### 术语表

- **好处：** 暂停整理参考标准写法，降低跨项目同音词误改。实时识别不注入热词。
- **不必主动问：** 不要让用户整理词表。只有用户已经有现成的名词表，或主动提到总被写错的词时，才帮他写进对应项目的术语表；只写有书面依据或用户确认过的词。
- **写入：** 项目表放在已配置目录下各项目的 `实体与术语.md`，不需要逐项目增加配置。跨项目通用表用 `general_terms` 指向一个文件。可在用户同意后创建模板：

   ```markdown
   # 实体与术语

   在正文记录来源、含义和待确认内容。

   ## 转写词表

   - 示例产品｜确认过的别名｜本项目确认过的误识写法
   ```

   每行 `标准写法｜别名｜常被误识为`，多项用 `、` 分隔，后两栏可省略。模板里的示例须替换为用户确认的写法，否则删除示例行。只有本场匹配项目层的“常被误识为”可作为精确纠正依据；通用层和人员层只提供标准写法与别名。不要猜读音、批量造词；应用只读，编辑由用户或获授权的 agent 完成。
- **验证：** 运行检查确认读取行数和无解析错误；必要时在 Python 中调用 `shared_terms.project_rows(已确认项目路径)` 核对层级。不要为了测试去录音或调用云服务。

### 人员表

- **好处：** 整理时能参考已确认姓名和别名；不会凭名字猜测声音是谁。
- **先问：** “要参考哪份人员文件？其中哪些姓名和别名已经确认？”
- **写入：** 使用同样的 `## 转写词表` 格式，将 `people_terms` 指向该文件，例如 `~/Documents/People.md`。人物层的误识栏不参与自动纠正。已有自有人员系统的用户可另接 `people_loader`，契约见 [架构](ARCHITECTURE.md#可选配置接口)；普通使用不需要 Python 人员加载器。
- **验证：** 检查人员层行数、解析错误为 0。人物候选搜索只有配置加载器或本体服务才启用；都没有时仍可手动纠正发言人、使用声音记忆。

### 本机统一记忆服务（已有才接）

用户同意后，按[统一记忆服务配置](ARCHITECTURE.md#本机统一记忆服务)接入。可只授权读取指定词条，回传本人确认的错听纠正要另获授权。只使用专为在场签发的令牌文件，不能将令牌正文写进配置。运行 `python3 scripts/check_connectors.py`，确认 `memory_engine_enabled` 和 `memory_engine_reachable` 均为真。已接入但读不到时，只向用户转达 `memory_engine_next_step` 所示的一步。检查只验证读取，获准词条可以为空。断连时仍可本地保存会议，恢复并获准写入后用 `python3 ontology_source.py --deliver` 重试待发纠正。若返回 `outbox_unavailable`，保留原有队列，先检查文件可读性与完整性。

### 本机本体服务（已有才接）

- **适用：** 用户本机已经有一个工作台类应用，统一维护人、机构、项目（例如在 `http://127.0.0.1:8766/api/ontology` 提供清单）。没有就跳过，不要替用户搭建。
- **好处：** 选人时直接用那份唯一名单，所属机构一起显示；整理原文和起标题时认得这些名字、别名和常见错听。不用再在在场里维护第二份人员表。
- **先问：** “要让在场读取你本机工作台里的人物和项目名单吗？只在本机读取，选人仍要你亲手确认。”
- **写入：** `{"ontology":{"url":"http://127.0.0.1:8766/api/ontology","snapshot":"~/路径/ontology-snapshot.json"}}`，与已有字段合并；没有导出文件就只写网址字符串。只能填本机地址。
- **取消：** 删掉 `ontology` 字段并重开应用，就回到人员加载器和术语表；那份名单仍归工作台所有，在场不留副本。若想清掉尚未送达的纠正，一并删除 `<数据目录>/ontology-outbox.json`。
- **验证：** `python3 scripts/check_connectors.py` 看 `ontology_enabled` 与 `ontology_reachable`；`python3 ontology_source.py --status` 只输出来源（service / snapshot）和条目数量，不输出名字。

合并字段后，在仓库根目录验证（只读本机配置，不调用模型）：

```sh
python3 scripts/check_connectors.py
```

输出只含路径存在性、层级数量和配置状态；未配置项显示关闭，非法配置返回错误。它验证读取链路，不证明云端整理效果。

### 让用户自己的 Codex 读取在场会议

- **好处：** 在自己的 Codex 对话中问“看看在场正在开的会”，按需只读当前会议，无需手动粘贴逐字稿。
- **先问：** “是否把本机在场的只读会议工具注册到你的 Codex？调用时会议文字会进入该对话的模型上下文。”用户同意才执行注册。
- **注册：** 此项配置属于 Codex MCP，不向 `connectors.json` 增加伪字段。先 `codex mcp get zaichang` 检查是否已有同名配置；已有配置先核对，改动需用户同意。在仓库根目录运行：

   ```sh
   codex mcp add zaichang -- python3 "$PWD/agent-plugin/zaichang/scripts/mcp_server.py"
   codex mcp get zaichang
   ```

   核对绝对脚本路径；保留仓库目录，移动后更新注册路径。其他 agent 使用同一 stdio 服务：命令 `python3`、参数为该脚本绝对路径。插件目录还包含 meeting-context Skill，可按客户端支持的插件方式安装；MCP 命令是本机直接可用的通路。
- **验证：** 重开 Codex 会话，实际调用 `zaichang.current_meeting`。空闲时应返回无当前会议；未装读取器会返回 unavailable，不能当作成功。活跃会议必须先获得用户授权，再核对返回的会话及 revision，用同一会话读原文。不要为验收启动录音。仅 `mcp get` 成功不证明工具可调用；本机成功也不证明云端 Chat 已连通。

### MCP 协议兼容

独立插件和 Claude 会话内的工具桥均支持 [MCP 2026-07-28 的请求级版本声明](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning)。每个请求的 `params._meta` 应包含 `io.modelcontextprotocol/protocolVersion` 和对象类型的 `io.modelcontextprotocol/clientCapabilities`，无额外能力时填空对象。可以先调用 [server/discover](https://modelcontextprotocol.io/specification/2026-07-28/server/discover)，也可以直接列出或调用工具。遇到 `-32022` 时按服务返回的版本列表选择双方都支持的协议。

旧客户端继续用 `initialize` 握手，支持 `2024-11-05`、`2025-03-26`、`2025-06-18` 和 `2025-11-25`。未识别的握手版本会收到 `2025-11-25` 的协商建议，客户端确认支持后发送 `notifications/initialized`。独立插件只读。Claude 工具桥按当前会话的授权目录校验调用，协议协商不会授予额外权限。

## 排错

- **日志：** 构建目录 `.runtime/build/standalone/`，离线验收日志 `.runtime/standalone-review/`，连接检查 `.runtime/codex-connection/result.json`，助理启动日志在数据目录 `Assistant/runtime-startup.log`；分享前去除私人内容。
- **依赖下载失败：** 脚本会自动重试网络错误，已校验的文件下次复用，直接重跑 `python3 scripts/bootstrap_dependencies.py` 即可。若始终在 huggingface.co 失败而其他站点正常，多半是本机代理不通 Hugging Face：先用 `curl -I https://huggingface.co` 分别在开/关代理时测试，能直连就去掉代理环境变量重跑（例如 `env -u HTTPS_PROXY -u HTTP_PROXY python3 scripts/bootstrap_dependencies.py`）。
- **离线自检失败：** 重跑 `python3 scripts/offline_check.py`，查看首个失败项对应的日志，修复后重验，不跳过失败继续安装。
- **未授权麦克风：** 请用户到 macOS“系统设置 → 隐私与安全性 → 麦克风”开启在场，再重开应用；电脑声音按系统对应权限处理。
- **无密钥：** 请用户自己在在场设置中填写百炼密钥；agent 不索要密钥。
- **Codex 未登录：** 请用户自己运行 `codex login`，再执行连接检查。
