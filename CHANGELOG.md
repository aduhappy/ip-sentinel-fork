# Changelog

## [v4.3.6-hardened.1] - 2026-12-11

> **版本号说明**：已完成上游至 Master v4.3.5 / Agent v4.3.6 全部有价值变更的按需改造同步，基线跃迁至 `4.3.6-hardened.1`（`sort -V` 满足 `4.3.2-hardened.7 < 4.3.6-hardened.1`）。保留全部两轮安全加固防线且兼容新旧 Master/Agent 混跑。

### ✨ 地区数据同步（批次 1）
- **新增与完善地区支持** — 同步上游地区数据：补全夏威夷州中文注释（`data/map.json`）、新增南非约翰内斯堡（#120，`data/regions/ZA/Default/Johannesburg.json` 与 `data/keywords/kw_ZA.txt`）及美国田纳西州纳什维尔（#113，`data/regions/US/TN/Nashville.json`）。

### 🔒 安全补缺与日报统计双栈改造（批次 2）
- **Master 回调与白名单安全补缺**（摘取改造上游 #105 / #106）— `master/tg_master.sh` 显式分离 `MSG_TEXT`/`CB_DATA` 回调源；拆分 OTA 权限校验（`all_ota_confirm`/`all_ota_execute` 校验 `CB_ID` 并按各节点 `enable_ota='true'` 过滤，不绑 `ENABLE_MASTER_OTA`；`master_ota_confirm`/`master_ota_execute` 同时校验 `CB_ID` 与 `ENABLE_MASTER_OTA=true`）；`toggle:*` 强化 `MOD_NAME`/`TARGET_STATE`/`TARGET_NODE` 白名单与归属权校验，并修复切换后销毁按钮残留错误回调 `del:` → `del_confirm:`。
- **PR #116 双栈改造版日报统计与 9/9 安装自检墙** — 移植并改造 `core/extract_report_stats.sh` 与 `core/tg_report.sh`：兼容 fork 单/双栈日志标签 `^(Google|Trust)[46]?$` 与含空格标签（`[Trust  ]`/`[Trust4 ]`/`[Trust6 ]`），以 `[SCORE]` 结束轮次作成功率分母并排除非 `[SCORE]` 行 emoji 误计数，支持 `4`/`6` 分族统计并保留 `.master_polled` 26h 去重与 IPv6 精准匹配；校准 `core/agent_daemon.sh` `/report_data` 以 `[SCORE]` 为 `total`/`ended` 分母并补充 `started`/`abort` 字段；两条安装路径自检墙扩展至 **9/9** 模块（非空 + `bash -n`），`install/build_agent.sh` 与 `install/build_master.sh` 加载子模块新增 `bash -n` 校验；新增 `tests/test_report_stats.sh` 回归测试。

### 🎨 Master UI 沉底重绘与气泡清理（批次 3）
- **UI 沉底重绘与 `/start` 气泡清理**（按 fork 安全架构重写上游 #104 与气泡追踪）— `master/tg_master.sh` 引入 `render_ui`/`render_msg`/`clear_ui_message`/`delete_user_cmd_bubble` 并移除旧 `edit_ui`/`edit_msg`：所有 Telegram JSON 载荷统一经 `jq -cn` 安全构造（规避双引号 JSON 注入与 `#E6` `%`/`&` 截断）；面板追踪文件按清洗后的 `CHAT_ID` 隔离为 `${MASTER_DIR}/.last_ui_id_${CHAT_ID}` 杜绝多会话串话；删除旧面板超 48 小时限制时自动降级剥离内联按钮；`/start`/`/menu` 文本指令气泡清理严格位于 `OWNER_CHAT_ID` 所有者锁定之后且与换 Bot 凭证删明文 Token 逻辑零冲突；节点登记数文案统一为「已登记」并保留全部 fork 独有路由与安全防线；新增 `tests/test_master_ui_helpers.sh` 回归测试。

## [v4.3.2-hardened.7] - 2026-10-01

### 🐛 Bug Fixes
- **OTA 在 systemd 节点上从未真正完成（升级进程被连带杀掉）** — 第一轮加固把 `os.system` 换成 `subprocess` 时，顺带去掉了上游 OTA 的 `systemd-run` 逃逸，升级进程留在 `ip-sentinel-agent-daemon.service` 的 cgroup 内；安装程序执行 `systemctl kill` 旧守护进程时把自己一并杀掉，systemd 随即按 `Restart=always` 拉起旧版。表现为 OTA 显示"受理成功"但收不到「引擎热更新完成」、版本不变（定时器在被杀之前尚未停止，节点养护不受影响）。修复：
  - Agent 改回经 `systemd-run` 在独立临时单元中执行升级脚本（无 systemd 时退回独立会话子进程）
  - `core/install.sh` 在 OTA 模式下检测自身是否处于守护服务 cgroup，是则复制自身经 `systemd-run` 转移后继续——**旧版 Agent 下载到新安装脚本后即可自救，存量节点重新执行一次全舰队 OTA 即可，无需 SSH**

## [v4.3.2-hardened.6] - 2026-10-01

### ✨ 新功能
- **司令部选择养护 IP（IPv4 / IPv6 / 双栈轮流）** — 节点控制台新增「🌐 养护 IP」。Google 对 v4、v6 分别定位，代理访问 Google 走哪个地址族就需要养护哪个。双栈模式下 Google 纠偏与信用净化各自交替使用 v4 / v6，总请求量不变；v4、v6 使用各自的浏览器画像与 Cookie。切换时节点现场探测出口，拒绝无路由、WARP / 隧道虚拟网卡及非公网出口；未设置的节点保持安装时的单栈行为
- **全舰队汇总简报** — 「📊 获取全局简报」改为司令部并发拉取各节点近 24 小时数据（Agent 新接口 `/report_data`，只读配置与日志），合成一条消息：每节点各地址族的 IP、最近一次 Google 判定、次数与成功率、信用净化轮数，问题节点排前，超长按 Telegram 上限自动分段
- **每日北京时间 0:00 司令部推送汇总** — 节点定时战报改到 UTC 16:10，司令部 26 小时内拉取过数据则跳过单独推送；司令部失联超过 26 小时自动恢复单独推送。手动「生成单机战报」不受影响
- 节点战报（`tg_report.sh`）在双栈模式下分地址族展示 Google 统计；日志模块名携带地址族（`Google4/6`、`Trust4/6`）

## [v4.3.2-hardened.5] - 2026-10-01

### 🐛 Bug Fixes
- **全舰队 OTA 汇总出现空白失败条目、失败数虚高** — Agent 响应无 `Content-Length` 且不发 TLS close_notify，部分 curl/OpenSSL 组合读完正文仍以非零码退出，`call_agent` 的 `|| echo FAILED` 把 `FAILED` 拼到正文后形成两行回执，汇总时第二行被计为一个无名失败节点。现仅在无响应体时判定 FAILED，汇总回执压成单行
- **汇总消息显示字面 `\n`** — 改用 `%0A` 换行
- **`Request Expired` 无提示** — 汇总与单节点 OTA 回执明确提示节点与司令部时钟相差超过 60 秒，需开启 NTP

## [v4.3.2-hardened.4] - 2026-10-01

### ✨ 新功能
- **全舰队切换 Bot 凭证**（移植自上游 #102，按 fork 安全模型改造）— 司令部主菜单新增「🔁 全舰队切换 Bot 凭证」：填写新 Token + Chat ID 后，司令部先 `getMe` 验证，再向开启 OTA 权限的节点下发；节点验证新 Token、向新 Bot 推送注册暗号、原子重写本地凭证。相对上游的改动：
  - 注册暗号采用 fork 10 字段格式（含配对密钥与证书指纹），新机器上部署的司令部也能凭配对密钥直接接管
  - **只向已固定证书的节点下发**，Token 不经 `--insecure` 连接传输；未固定的节点在回执中单独列出
  - 读取凭证后**立即删除含明文 Token 的聊天消息**；确认与填写步骤仅限按钮触发
  - fork 验签不依赖 CHAT_ID，切换后无需重启守护进程（上游以 `os.system` 自杀重启，本 fork 已禁用 `os.system`）
  - 不移植上游写入 `/tmp/reconfig_debug.log` 的调试日志（该日志含明文 Token）
  - 提示消息用 jq 构造纯文本 JSON，规避上游 Markdown 反引号被当作命令替换的问题；同时支持引用回复与 10 分钟窗口内直接发送

## [v4.3.2-hardened.3] - 2026-10-01

### 🔒 安全修复 (Hardened)
- **私有中枢只响应所有者** — 司令部此前响应任意 Telegram 会话（仅按 chat_id 隔离数据），而 `HMAC_SECRET` 全局唯一并经 `/setkey` 下发给每个注册节点：陌生人找到机器人后用自己的 VPS 注册一个节点即可拿到全局密钥，进而向所有者的全部节点签发任意指令（含 `/setkey` 夺取节点）。现 `master.conf` 新增 `OWNER_CHAT_ID`，非所有者的消息与按钮回调一律丢弃。绑定来源：安装时填写 → 升级时由库中唯一的节点会话自动迁移 → 空库时绑定首个发来消息的会话；库中存在多个会话时拒绝一切请求并通知手动配置。官方公共网关模式不受影响

### 🐛 Bug Fixes
- **启动密钥收敛从未生效** — `master.conf` 不含 `CHAT_ID`，启动时 `$CHAT_ID` 为空，收敛（含原 KEY_REGEN 分支）实际以 `HMAC_SECRET`/空串签名，CHAT_ID 态节点全部拒收。现取数据库中节点所属会话的 `chat_id` 作为引导密钥

## [v4.3.2-hardened.2] - 2026-10-01

### 🔒 安全修复 (Hardened)
- **首次握手不再依赖公开的 CHAT_ID（配对密钥）** — 此前新节点在收到 `/setkey` 前以 `CHAT_ID` 作为验签密钥，知道"IP + 端口 + CHAT_ID"的人即可抢先下发自己的密钥接管节点，且密钥经 `--insecure` 连接下发。现 Agent 安装时生成 `PAIR_KEY`，与本机 TLS 公钥指纹一起作为注册暗号第 9、10 字段经用户 Telegram 会话交给 Master：Master 以 `PAIR_KEY` 签名、固定暗号中的证书后下发 `HMAC_SECRET`，新装节点全程不接受 `CHAT_ID`
- **Master 重装后可凭注册暗号重新配对** — Agent 对 `/setkey`、`/cert_fp` 始终接受 `PAIR_KEY` 签名；此前已轮换密钥的节点在 Master 重装后只能重装 Agent
- **存量 CHAT_ID 态节点自动收敛** — Master 每次启动在后台对已固定证书的节点用 `CHAT_ID` 引导下发 `HMAC_SECRET`（已轮换节点以 401 拒收，无副作用），密钥不在未校验证书的连接上发出
- **注册确认回显握手方式**，便于识别仍走旧握手的节点
- **模块化安装路径的注册暗号补齐版本号字段**（此前缺第 8 字段）

### 🐛 Bug Fixes
- **注册解析把版本号并入 OTA 字段** — Master 按 7 个变量拆分注册暗号，第 7 字段 (OTA) 会吞下 `true|版本号`；旧版本号全为数字时恰好被过滤掉，`4.3.2-hardened.1` 含字母后会存成 `truehardened`，节点被全舰队 OTA 漏掉。现按位拆分全部字段，并在 Master 启动时自愈已被污染的记录

## [v4.3.2-hardened.1] - 2026-10-01

> **版本号说明**：fork 版本号改为 `<上游基线>-hardened.<序号>`，基线为分叉时的上游 v4.3.2，避免与上游 v4.3.3~v4.3.5（内容不同）重名。`sort -V` 下 `4.3.2 < 4.3.2-hardened.1 < 4.3.2-hardened.2 < 4.3.3`，现有 v4.3.1/v4.3.2 节点会被识别为可升级。
> **升级顺序**：先升级 Master（首页「升级控制中枢」按钮），再全舰队 OTA；若先用旧 Master OTA 了 Agent，旧 Master 的带参指令（OTA/开关/改名）会被拒绝，升级 Master 后即恢复，不会失联。

### 🔒 安全修复 (Hardened)
- **HMAC 签名覆盖全部查询参数（v2 签名）** — 旧签名仅覆盖 `路径:时间戳`，`/setkey` 的 `key`、`/trigger_ota` 的 `sha256`、`/trigger_toggle` 的 `mod/state`、`/trigger_rename` 的 `b64` 均可被中间人篡改（例如删除 `sha256` 使 OTA 跳过完整性校验）。v2 签名改为 `v2:路径?排序后全部业务参数:时间戳`，Master/Agent 同算法规范化；新 Agent 仅对无业务参数的请求保留 v1 兼容，Master 在 401 时自动降级以保证旧 Agent 仍可 OTA 升级（对应上游 #108，覆盖范围更完整）
- **call_agent 网络失败不再重复降级重试** — 仅验签失败时回退，避免离线节点重复等待超时
- **OTA 完整性哈希改为必填** — Agent 收到不带（或格式非法的）`sha256` 的 OTA 指令直接 400 拒绝，不再"跳过校验照常升级"；Master 无法从仓库拉取 `install.sh` 计算哈希时中止下发并告警，而非发送无校验的 OTA
- **OTA 锁定到提交 SHA** — Master 下发 OTA 前经 GitHub API 解析分支当前提交，`install.sh` 哈希与 Agent 端全部文件（核心脚本、版本号、数据）均从该不可变提交拉取，杜绝 GitHub Raw 约 5 分钟缓存造成的新旧文件混装，TG 播报同时显示锁定的提交号便于核对；API 不可达或自建镜像时自动回退为分支地址。Master 校验用临时文件改用 `mktemp`，不再使用固定 `/tmp` 路径

### 🐛 Bug Fixes
- **升级后 Master 与节点失联（证书固定失配）** — 两条安装路径（`core/install.sh` 与模块化 `install/sys_daemon.sh`）升级时都会销毁 TLS 证书并整体替换 `core/` 目录，Agent 重铸新证书后与 Master 已固定的公钥指纹不符，所有指令 `FAILED`，直至手动转发新的注册暗号。现升级不再销毁证书，并在替换核心目录前迁移 `cert.pem`/`key.pem`；v4.2.2 前的陈旧证书仍由 `agent_daemon.sh` 按签发日期自动重铸
- **探针哈希锁随升级失效** — 同一原因导致 `.probe_hash` 与已锁定的 `ip_probe.sh` 每次升级被清空，锁定机制退化为重新信任首次下载；现一并迁移
- **核心模块自检仅覆盖 2/8 个文件** — 安装/升级时只校验 `runner.sh` 与 `agent_daemon.sh` 非空，其余 6 个模块下载失败或被截断仍会覆盖上线；现对全部 8 个核心文件做非空 + `bash -n` 语法检查，任一不通过即中止覆写、保留旧版
- **OTA 读取 REPO_RAW_URL 未去除行尾换行** — 导致结尾引号残留、OTA 脚本引号错位（潜伏缺陷，仅当 `/opt/ip_sentinel/core/install.sh` 存在时触发）

## [v4.3.2-hardened.0] - 2026-07-29

> fork 首轮安全加固。当时 `version.txt` 未随之更新，节点仍显示 v4.3.1/v4.3.2；此前文档中的 "v4.3.3" 均指此版本，与上游 v4.3.3 无关。

### 🔒 安全修复 (Hardened)

#### P0 — 严重
- **SSRF 保护全面升级** — 弃用正则匹配，改用 Python `ipaddress` 标准库精准验证 IPv4/IPv6 地址，覆盖私有/回环/链路本地/多播/保留/未指定地址
- **SSRF 保护逻辑反转修复** — `if !` 否定符与 Python 退出码组合错误导致保护完全反转的重大回归修复
- **命令注入防御** — 全量替换 `os.system()` 为 `subprocess.Popen` 列表参数调用，彻底消除 shell 注入
- **HMAC 独立密钥系统** — 使用 `openssl rand -hex 32` 生成独立 HMAC 密钥，废弃使用公开 CHAT_ID 签名的安全缺陷
- **OTA 升级路径 HMAC_SECRET 补充** — OTA 首次安装和版本升级时自动生成/保留 HMAC_SECRET，防止通过 OTA 路径静默降级为 CHAT_ID 签名

#### P1 — 高危
- **证书固定验证** — Agent 新增 `/cert_fp` 端点返回 SHA256 指纹，Master 优先使用 `--pinnedpubkey`，移除 `--insecure` 安全缺陷
- **OTA 包 SHA256 完整性校验** — Master 预先校验升级包哈希并传递给 Agent，Agent 下载后二次校验，不匹配即熔断
- **探针脚本 SHA256 校验** — 探针脚本下载后锁定哈希，后续更新哈希不匹配时拒绝更新
- **SQL 注入防护** — toggle handler 输入白名单验证（MOD_NAME + TARGET_STATE 双重过滤）
- **Nonce 缓存上限与线程安全** — OrderedDict 上限 100,000 + `threading.Lock` 防竞态
- **线程池限制** — 改用 `threading.BoundedSemaphore(50)` 防止资源耗尽
- **Bash word splitting 数组化** — 全部 `CURL_CMD`/`CURL_BIND_OPT` 改为 Bash 数组，消除参数注入风险
- **OTW 升级曲线失败熔断** — OTA 下载 `install.sh` 失败后发送 TG 告警并终止执行，空文件拒绝执行
- **Master OTA SHA256 校验** — 对齐 Agent OTA，Master 自升级时增加 SHA256 完整性验证
- **updater.sh 安全加固** — 添加 EXIT trap 清理临时文件、SHA256 不匹配时拒绝更新
- **agent_daemon.sh 安全加固** — webhook 进程 Nonce 锁、线程 Semaphore、query 变量越界修复
- **ENABLE_MASTER_OTA 升级后默认开启** — 修复升级后自动关闭 OTA 功能的可用性问题

### ✨ 新功能
- **Agent 升级自动备份回退** — OTA 升级前 `cp -a core core.bak`，新引擎启动失败 3 秒后自动回退旧版本并发送 TG 通知
- **Master 追踪 Agent 版本** — SQLite 数据库新增 `agent_version` 列，Master 可查看各节点升级状态
- **Agent OTA 后携带版本号注册** — Agent 升级完成后注册消息附带版本号，自动更新 Master 数据库
- **注册解析支持 8 字段格式** — 兼容旧 Agent 的同时支持版本号新字段

### ⚡ 性能优化
- **updater.sh 数组化** — 消除 word splitting 性能隐患
- **日志 TOCTOU 防护** — 日志轮转使用原子 `mv` 操作

## [v4.3.2] - 2026-07-24

### ✨ Features
- **新增重新发送注册指令** — Master 重新部署导致 Agent 节点信息丢失时，无需重新安装 Agent，直接运行 `bash /opt/ip_sentinel/core/install.sh` 选择选项 3，一键向 Telegram 推送注册命令即可恢复节点连接
- **添加布法罗地区信息** (#100)
- **注入尔湾 (Irvine) 节点** (#98)
- **扩编芝加哥 (Chicago) 节点** (#90)

### 🐛 Bug Fixes
- **修复模块化入口缺少选项3** — `install/ui_menu.sh` 同步新增重新注册功能（实际运行走此入口）
- **Telegram MarkdownV2 消息换行乱码** — `\n` 字面量改为实际换行，特殊字符正确转义

### 🎨 Improvements
- **暗黑模式星标图表修复** — 采用 GitHub 原生深色主题渲染，坐标轴不再隐形
- **升级星标趋势图引擎** — 自研渲染引擎，彻底摆脱第三方服务 502 问题

### 🔒 Security
- **添加 .gitignore** — 防止密钥泄露

## [v4.3.1] - 2026-07-24

### ✨ Features
- 分布式 VPS IP 养护系统 v4.3.1
- Master-Agent 架构，Telegram Bot 控制
- Agent 每20分钟执行养护循环（mod_google 区域模拟搜索、mod_quality IP质量探测、mod_trust 白名单访问）
- HMAC-SHA256 动态签名 60 秒有效期
- WARP 过滤、防火墙自动管理
- Python3 标准库零第三方依赖
