#!/bin/bash

# ==========================================================
# 脚本名称: tg_master.sh
# 核心功能: 监听并处理全局指令回调，安全下发 OTA、Webhook、节点改名及僵尸节点清洗
# ==========================================================

CONF="/opt/ip_sentinel_master/master.conf"
[ ! -f "$CONF" ] && exit 1
source "$CONF"

# 双轨密钥体系：优先使用 HMAC_SECRET，回退至 CHAT_ID 确保向后兼容
HMAC_SECRET=${HMAC_SECRET:-$CHAT_ID}

# [HMAC 密钥同步] Master 是唯一密钥权威
# [安全修复] 仅当 master.conf 完全缺失 HMAC_SECRET（或仍处于旧版 CHAT_ID 回退态）时才生成新密钥并持久化；
# 已有随机密钥一律保留不覆盖，防止升级场景下 Master 生成新密钥导致与存量 Agent 密钥失配而永久失联。
# 若确认处于回退态并重新生成，则置位 KEY_REGEN，供启动时对存量节点批量重发 /setkey 收敛密钥。
KEY_REGEN=0
if [ -z "$HMAC_SECRET" ] || [ "$HMAC_SECRET" = "$CHAT_ID" ]; then
    HMAC_SECRET=$(openssl rand -hex 32)
    if [ -f "$CONF" ]; then
        sed -i "/^HMAC_SECRET=/d" "$CONF"
        echo "HMAC_SECRET=\"$HMAC_SECRET\"" >> "$CONF"
        echo "ℹ️ [Master] 已生成并持久化新 HMAC_SECRET（启动后将对存量节点批量下发 setkey）" >&2
    fi
    KEY_REGEN=1
fi

REPO_RAW_URL="https://raw.githubusercontent.com/aduhappy/ip-sentinel-fork/main"
MASTER_VERSION=${MASTER_VERSION:-"3.5.0"}

OFFSET_FILE="${MASTER_DIR}/.tg_offset"
[[ -f $OFFSET_FILE ]] || echo "0" > $OFFSET_FILE

# ==========================================================
# 1. 核心工具组件
# ==========================================================

# [全局旗帜渲染引擎] 基于 ISO 代码动态匹配地区国旗
get_flag() {
    local region=$(echo "$1" | tr 'a-z' 'A-Z')
    local base_cc="${region%%-*}"
    local flag="🌐"
    case "$base_cc" in
        US) flag="🇺🇸" ;; JP) flag="🇯🇵" ;; HK) flag="🇭🇰" ;; TW) flag="🇹🇼" ;; SG) flag="🇸🇬" ;;
        UK|GB) flag="🇬🇧" ;; DE) flag="🇩🇪" ;; FR) flag="🇫🇷" ;; NL) flag="🇳🇱" ;; CA) flag="🇨🇦" ;;
        AU) flag="🇦🇺" ;; KR) flag="🇰🇷" ;; IN) flag="🇮🇳" ;; BR) flag="🇧🇷" ;; RU) flag="🇷🇺" ;;
        CH) flag="🇨🇭" ;; SE) flag="🇸🇪" ;; NO) flag="🇳🇴" ;; DK) flag="🇩🇰" ;; FI) flag="🇫🇮" ;;
        IT) flag="🇮🇹" ;; ES) flag="🇪🇸" ;; PT) flag="🇵🇹" ;; IE) flag="🇮🇪" ;; PL) flag="🇵🇱" ;;
        AT) flag="🇦🇹" ;; BE) flag="🇧🇪" ;; TR) flag="🇹🇷" ;; ZA) flag="🇿🇦" ;; AE) flag="🇦🇪" ;;
        MY) flag="🇲🇾" ;; ID) flag="🇮🇩" ;; VN) flag="🇻🇳" ;; TH) flag="🇹🇭" ;; PH) flag="🇵🇭" ;;
        NZ) flag="🇳🇿" ;; AR) flag="🇦🇷" ;; CL) flag="🇨🇱" ;; MX) flag="🇲🇽" ;; IL) flag="🇮🇱" ;;
        SA) flag="🇸🇦" ;; EG) flag="🇪🇬" ;; NG) flag="🇳🇬" ;; KE) flag="🇰🇪" ;; RO) flag="🇷🇴" ;;
        BG) flag="🇧🇬" ;; CZ) flag="🇨🇿" ;; HU) flag="🇭🇺" ;; GR) flag="🇬🇷" ;; UA) flag="🇺🇦" ;;
        MO) flag="🇲🇴" ;; KH) flag="🇰🇭" ;; MM) flag="🇲🇲" ;; LA) flag="🇱🇦" ;;
        MN) flag="🇲🇳" ;; NP) flag="🇳🇵" ;; BD) flag="🇧🇩" ;;
    esac
    echo "$flag"
}

# --- [UI Helpers Start] ---
# [安全] 清洗 chat_id 仅保留数字与负号，避免路径穿越并实现按会话隔离 .last_ui_id_${CHAT_ID}
sanitize_chat_id() {
    printf '%s' "$1" | tr -cd '0-9-'
}

last_ui_file() {
    local safe_cid
    safe_cid=$(sanitize_chat_id "$1")
    [ -z "$safe_cid" ] && return 1
    printf '%s/.last_ui_id_%s' "${MASTER_DIR:-/opt/ip_sentinel_master}" "$safe_cid"
}

# 以 JSON 方式发送 Markdown 文本（内容含 % & " \ 换行等字符时比表单编码的 send_msg 安全，规避 #E6）
# 传第 3 参数 --raw 时输出 Telegram API 原始 JSON 响应，供 render_msg 提取新 message_id
send_json_text() {
    local payload
    payload=$(jq -cn --arg cid "$1" --arg txt "$2" '{chat_id: $cid, text: $txt, parse_mode: "Markdown", disable_web_page_preview: true}')
    [ -z "$payload" ] && return 1
    if [ "${3:-}" = "--raw" ]; then
        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
            -H "Content-Type: application/json" -d "$payload"
    else
        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
            -H "Content-Type: application/json" -d "$payload" > /dev/null
    fi
}

# 以 jq -cn 安全构造带内联键盘的 Markdown 消息（传第 4 参数 --raw 时输出原始 JSON 响应）
send_ui() {
    local payload
    payload=$(jq -cn --arg cid "$1" --arg txt "$2" --argjson kb "$3" \
        '{chat_id: $cid, text: $txt, parse_mode: "Markdown", disable_web_page_preview: true, reply_markup: {inline_keyboard: $kb}}')
    [ -z "$payload" ] && return 1
    if [ "${4:-}" = "--raw" ]; then
        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
            -H "Content-Type: application/json" -d "$payload"
    else
        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
            -H "Content-Type: application/json" -d "$payload" > /dev/null
    fi
}

send_msg() {
    curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=$1" -d "text=$2" -d "parse_mode=Markdown" > /dev/null
}

# [安全] 清理旧 UI 面板：优先物理删除；若超 Telegram 48h 限制删除失败，则剥离内联键盘防止误点
clear_ui_message() {
    local chat_id="$1"
    local msg_id="$2"
    [ -z "$chat_id" ] && return 0
    [[ ! "$msg_id" =~ ^[0-9]+$ ]] && return 0

    local del_payload del_res strip_payload
    del_payload=$(jq -cn --arg cid "$chat_id" --argjson mid "$msg_id" '{chat_id: $cid, message_id: $mid}')
    del_res=$(curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/deleteMessage" \
        -H "Content-Type: application/json" -d "$del_payload")

    if ! printf '%s' "$del_res" | jq -e '.ok == true' >/dev/null 2>&1; then
        strip_payload=$(jq -cn --arg cid "$chat_id" --argjson mid "$msg_id" \
            '{chat_id: $cid, message_id: $mid, reply_markup: {inline_keyboard: []}}')
        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/editMessageReplyMarkup" \
            -H "Content-Type: application/json" -d "$strip_payload" > /dev/null
    fi
}

# [安全] 仅在所有者鉴权通过且非按钮回调场景下清理用户指令气泡（如 /start、/menu）
delete_user_cmd_bubble() {
    local chat_id="$1"
    local user_msg_id="$2"
    local cb_id="$3"
    local is_official="${4:-false}"
    local owner_id="${5:-}"

    if [ "$is_official" != "true" ]; then
        [ -z "$owner_id" ] && return 0
        [ "$chat_id" != "$owner_id" ] && return 0
    fi
    [ -n "$cb_id" ] && return 0
    [[ ! "$user_msg_id" =~ ^[0-9]+$ ]] && return 0

    local del_payload
    del_payload=$(jq -cn --arg cid "$chat_id" --argjson mid "$user_msg_id" '{chat_id: $cid, message_id: $mid}')
    curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/deleteMessage" \
        -H "Content-Type: application/json" -d "$del_payload" > /dev/null
}

# [核心重构] UI 沉底重绘引擎：抹杀旧面板堆积，永远在最底部唤出新视图并按 CHAT_ID 隔离追踪
render_ui() {
    local chat_id="$1"
    local msg_id="$2"
    local text="$3"
    local buttons="$4"
    local ui_file=""
    ui_file=$(last_ui_file "$chat_id") || ui_file=""

    if [ -n "$msg_id" ]; then
        clear_ui_message "$chat_id" "$msg_id"
        if [ -n "$ui_file" ] && [ -f "$ui_file" ]; then
            local prev_ui
            prev_ui=$(cat "$ui_file" 2>/dev/null | tr -cd '0-9')
            if [ -n "$prev_ui" ] && [ "$prev_ui" != "$msg_id" ]; then
                clear_ui_message "$chat_id" "$prev_ui"
            fi
        fi
    else
        if [ -n "$ui_file" ] && [ -f "$ui_file" ]; then
            local last_ui
            last_ui=$(cat "$ui_file" 2>/dev/null | tr -cd '0-9')
            [ -n "$last_ui" ] && clear_ui_message "$chat_id" "$last_ui"
        fi
    fi
    [ -n "$ui_file" ] && rm -f "$ui_file"

    local res new_id
    res=$(send_ui "$chat_id" "$text" "$buttons" --raw)
    new_id=$(printf '%s' "$res" | jq -r '.result.message_id // empty' 2>/dev/null | tr -cd '0-9')
    if [ -n "$ui_file" ] && [ -n "$new_id" ]; then
        printf '%s\n' "$new_id" > "$ui_file"
    fi
}

# [核心重构] 文本沉底重绘引擎：清理旧面板后统一经 send_json_text (jq -cn) 发送纯文本回执，规避 #E6 并更新 .last_ui_id_${CHAT_ID}
render_msg() {
    local chat_id="$1"
    local msg_id="$2"
    local text="$3"
    local ui_file=""
    ui_file=$(last_ui_file "$chat_id") || ui_file=""

    if [ -n "$msg_id" ]; then
        clear_ui_message "$chat_id" "$msg_id"
        if [ -n "$ui_file" ] && [ -f "$ui_file" ]; then
            local prev_ui
            prev_ui=$(cat "$ui_file" 2>/dev/null | tr -cd '0-9')
            if [ -n "$prev_ui" ] && [ "$prev_ui" != "$msg_id" ]; then
                clear_ui_message "$chat_id" "$prev_ui"
            fi
        fi
    else
        if [ -n "$ui_file" ] && [ -f "$ui_file" ]; then
            local last_ui
            last_ui=$(cat "$ui_file" 2>/dev/null | tr -cd '0-9')
            [ -n "$last_ui" ] && clear_ui_message "$chat_id" "$last_ui"
        fi
    fi
    [ -n "$ui_file" ] && rm -f "$ui_file"

    local res new_id
    res=$(send_json_text "$chat_id" "$text" --raw)
    new_id=$(printf '%s' "$res" | jq -r '.result.message_id // empty' 2>/dev/null | tr -cd '0-9')
    if [ -n "$ui_file" ] && [ -n "$new_id" ]; then
        printf '%s\n' "$new_id" > "$ui_file"
    fi
}
# --- [UI Helpers End] ---

# [SQLite 终极并发架构] 激活高并发 WAL 引擎防锁库，并设置安全锁时延
db_exec() {
    printf ".timeout 5000\n%s\n" "$1" | sqlite3 "$DB_FILE"
}

# [HMAC v2] 查询参数规范化：按 & 拆分 → 剔除空段 → 字节序排序 → 以 & 拼接（与 Agent 端算法严格一致）
canonical_query() {
    local part out=""
    local -a parts
    IFS='&' read -r -a parts <<< "$1"
    while IFS= read -r part; do
        [ -z "$part" ] && continue
        out="${out:+${out}&}${part}"
    done < <(printf '%s\n' "${parts[@]}" | LC_ALL=C sort)
    printf '%s' "$out"
}

# [HMAC 动态签名引擎] 下发指令挂载带有时效性的哈希签名，防止重放与中间人篡改
# 参数：ip port path [sign_key] [extra_query] [sig_ver]
#   sign_key    可选，用于注册阶段以 CHAT_ID 引导签名，默认使用 HMAC_SECRET
#   extra_query 业务参数（形如 "&k=v&k2=v2"），拼接在 URL 末尾
#   sig_ver     v2（默认）签名覆盖路径 + 全部业务参数；v1 仅签路径，只用于兼容未升级的旧 Agent
generate_signed_url() {
    local target_ip=$1
    local target_port=$2
    local action_path=$3
    local override_key=$4
    local extra_query=$5
    local sig_ver=${6:-v2}
    local current_t=$(date +%s)

    # [安全] v1 签名不覆盖查询参数，中间人可篡改 key/sha256/mod/b64 等参数而不破坏签名；v2 将其全部纳入签名
    local payload
    if [ "$sig_ver" = "v1" ]; then
        payload="${action_path}:${current_t}"
    else
        payload="v2:${action_path}?$(canonical_query "$extra_query"):${current_t}"
    fi
    # [v4.1.7 致命修复] 弃用 -hmac，改用 -macopt 标准语法，彻底杜绝 TG 群组负数 ID 导致的 OpenSSL 参数注入崩溃
    # [P0-003] 独立密钥体系：优先使用 HMAC_SECRET 作为 HMAC 签名密钥，回退至 CHAT_ID 确保向后兼容
    local HMAC_KEY="${override_key:-${HMAC_SECRET:-$CHAT_ID}}"
    local signature=$(echo -n "$payload" | openssl dgst -sha256 -mac HMAC -macopt key:"$HMAC_KEY" | awk '{print $NF}')

    echo "https://${target_ip}:${target_port}${action_path}?t=${current_t}&sign=${signature}${extra_query}"
}

# ==========================================================
# [新增插入] v4.2.2 终极容灾火力网：自动解析多宿主 IP 并执行无缝降级重试
# ==========================================================
call_agent() {
    local ips="$1"
    local port="$2"
    local path="$3"
    local suffix="$4"
    local cert_fingerprint="$5"   # [P1-002] 证书 SHA256 指纹，用于 TLS 固定钉扎验证
    local sign_key="$6"           # [HMAC 密钥同步] 可选签名密钥覆盖（注册阶段用 CHAT_ID 引导签名）
    local res="FAILED"

    # 将长串中的下划线统一洗回逗号，确保万无一失的弹匣拆解
    local clean_ips=$(echo "$ips" | tr '_' ',')
    IFS=',' read -r -a ip_array <<< "$clean_ips"
    for ip in "${ip_array[@]}"; do
        if [ -n "$ip" ]; then
            [ -z "$cert_fingerprint" ] && echo "[⚠️ P1-002] 节点 $ip 无证书指纹，使用 --insecure 回退模式（建议升级 Agent）" >&2

            # [HMAC 多轨回退] v2 全参数签名优先；仅在验签失败（"401 Unauthorized" 响应）时依次降级：
            #   v2+主密钥 → v2+CHAT_ID（未完成 setkey 的 Agent）→ v1+主密钥 → v1+CHAT_ID（未升级的旧 Agent，保证 OTA 可达）
            # 新版 Agent 拒绝携带业务参数的 v1 请求，因此降级不会重新打开参数篡改窗口。
            # 网络失败（FAILED）与验签无关，不做降级重试，直接切换下一个 IP。
            local primary_key="${sign_key:-${HMAC_SECRET:-$CHAT_ID}}"
            local -a sign_keys=("$primary_key")
            [ "$primary_key" != "$CHAT_ID" ] && sign_keys+=("$CHAT_ID")
            local sig_ver key url
            res="FAILED"
            for sig_ver in v2 v1; do
                for key in "${sign_keys[@]}"; do
                    url=$(generate_signed_url "$ip" "$port" "$path" "$key" "$suffix" "$sig_ver")

                    # [P1-002] 证书指纹验证：优先使用 pinnedpubkey，回退至 --insecure 确保向后兼容
                    if [ -n "$cert_fingerprint" ]; then
                        res=$(curl -ks --connect-timeout 4 -m 12 --pinnedpubkey "sha256//$cert_fingerprint" "$url")
                    else
                        res=$(curl --insecure -s --connect-timeout 4 -m 12 "$url")
                    fi
                    # 只在拿不到任何响应体时判定 FAILED。Agent 响应不带 Content-Length、关闭连接时也不发 TLS close_notify，
                    # 部分 curl/OpenSSL 组合读完正文仍以非零码退出；旧写法 "|| echo FAILED" 会把 FAILED 拼到正文后面，
                    # 形成两行回执（全舰队 OTA 汇总因此多出空白失败条目）
                    [ -z "$res" ] && res="FAILED"

                    # 仅匹配 Agent 验签拒绝的完整前缀，避免证书指纹等正常响应中偶含 "401" 被误判
                    if [ "$res" == "FAILED" ] || [[ "$res" != *"401 Unauthorized"* ]]; then
                        break 2
                    fi
                    echo "[ℹ️] 节点 $ip 签名验证失败 (${sig_ver})，降级重试..." >&2
                done
            done

            if [ "$res" != "FAILED" ] && [ -n "$res" ]; then
                echo "$res"
                return
            fi
        fi
    done
    echo "FAILED"
}

# ==========================================================
# [OTA 升级包准备] 解析锁定提交 + 计算 install.sh 完整性哈希
# 输出全局变量：OTA_REF（40 位提交 SHA，解析失败为空）、OTA_VERIFY_HASH（64 位 hex，失败为空）、OTA_SUFFIX
# ==========================================================
prepare_ota_package() {
    OTA_REF=""
    OTA_VERIFY_HASH=""
    OTA_SUFFIX=""
    local ota_base="${REPO_RAW_URL%/}"
    # [OTA 版本锁定] GitHub Raw 地址：经 API 解析分支当前提交，Master 校验与 Agent 安装均从该不可变提交拉取，
    # 杜绝 Raw 缓存（约 5 分钟）造成的新旧文件混装；解析失败或自建镜像时回退为分支地址
    if [[ "$ota_base" =~ ^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/]+)$ ]]; then
        local sha
        sha=$(curl -fsSL --connect-timeout 5 -m 10 -H "Accept: application/vnd.github.sha" \
            "https://api.github.com/repos/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}/commits/${BASH_REMATCH[3]}" 2>/dev/null)
        if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
            OTA_REF="$sha"
            ota_base="${ota_base%/*}/${OTA_REF}"
        fi
    fi

    # [P1-008] OTA 升级前从仓库拉取 install.sh 并计算 SHA256 哈希
    local ota_tmp_install
    ota_tmp_install=$(mktemp /tmp/ota_verify_install.XXXXXX) || return
    curl -fsSL --connect-timeout 10 --retry 2 "${ota_base}/core/install.sh" -o "$ota_tmp_install" 2>/dev/null
    if [ -s "$ota_tmp_install" ]; then
        OTA_VERIFY_HASH=$(sha256sum "$ota_tmp_install" | cut -d' ' -f1)
    fi
    rm -f "$ota_tmp_install"
    # [P1-008] 校验 OTA 哈希格式（防御纵深）
    if ! [[ "$OTA_VERIFY_HASH" =~ ^[0-9a-f]{64}$ ]]; then
        OTA_VERIFY_HASH=""
        return
    fi
    OTA_SUFFIX="&sha256=${OTA_VERIFY_HASH}"
    [ -n "$OTA_REF" ] && OTA_SUFFIX="${OTA_SUFFIX}&ref=${OTA_REF}"
}

# [双栈养护] 节点控制台的"养护 IP"按钮行（参数：节点名；读取当前会话 $CHAT_ID 的节点记录）
ipmode_button_row() {
    local fam label
    fam=$(db_exec "SELECT IFNULL(maint_family, '') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$1' LIMIT 1;")
    case "$fam" in
        4) label="IPv4" ;;
        6) label="IPv6" ;;
        dual) label="双栈轮流" ;;
        *) label="安装默认" ;;
    esac
    echo "[{\"text\":\"🌐 养护 IP: ${label}\",\"callback_data\":\"ipmode_menu:$1\"}]"
}

# ==========================================================
# [主控汇总] 并发拉取会话名下全部节点的 /report_data，合成一条全局简报（超长时自动分段）
# 参数：chat_id 标题。调用方应以后台子 shell 运行，避免 wait 等待到无关的后台任务
# ==========================================================
send_fleet_summary() {
    local chat="$1" title="$2" nodes tmpd idx=0 chunk
    nodes=$(db_exec "SELECT node_name, agent_ip, agent_port, IFNULL(cert_fp, ''), IFNULL(node_alias, node_name), IFNULL(region, '') FROM nodes WHERE chat_id='$chat';")
    if [ -z "$nodes" ]; then
        send_msg "$chat" "⚠️ 您名下暂无节点。"
        return
    fi
    tmpd=$(mktemp -d /tmp/ip_sentinel_summary.XXXXXX) || return
    while IFS='|' read -r NNAME AIP APORT AFP NALIAS NREGION; do
        [ -z "$NNAME" ] && continue
        idx=$((idx + 1))
        printf '%s|%s|%s\n' "$NNAME" "$NALIAS" "$NREGION" > "$tmpd/$idx.meta"
        ( call_agent "$AIP" "$APORT" "/report_data" "" "$AFP" > "$tmpd/$idx.json" 2>/dev/null ) &
        sleep 0.2
    done <<< "$nodes"
    wait
    python3 - "$tmpd" "$title" <<'PY' | while IFS= read -r -d $'\x1e' chunk; do send_json_text "$chat" "$chunk"; sleep 1; done
import sys, os, json, re, glob, datetime
tmpd, title = sys.argv[1], sys.argv[2]

def md(s):  # Markdown(v1) 纯文本转义
    s = str(s).replace('`', '')
    for ch in ('_', '*', '['):
        s = s.replace(ch, '\\' + ch)
    return s

def code(s):  # 行内代码中不能出现反引号
    return '`' + str(s).replace('`', '') + '`'

def flag(cc):
    cc = (cc or '').split('-')[0].upper()
    cc = 'GB' if cc == 'UK' else cc
    return ''.join(chr(0x1F1E6 + ord(c) - 65) for c in cc) if re.fullmatch(r'[A-Z]{2}', cc) else '🌐'

def verdict(last):
    if not last:
        return 'none', '⏳ 暂无判定'
    regs = dict(re.findall(r'(Jump|Prem|Music): ?([A-Z]{2})', last))
    cc = regs.get('Prem') or regs.get('Music') or regs.get('Jump') or ''
    if last.startswith('✅'):
        return 'ok', ('✅ ' + cc).strip()
    if last.startswith('❌'):
        return 'cn', '❌ 送中'
    if last.startswith('⚠️'):
        return 'drift', '⚠️ 漂移' + ('→' + cc if cc else '')
    if last.startswith('🚨'):
        return 'probe', '🚨 探针失效'
    return 'none', '❔ 未知'

blocks = []  # (排序键, 文本)
count = {'ok': 0, 'cn': 0, 'bad': 0}
for meta_path in sorted(glob.glob(os.path.join(tmpd, '*.meta')), key=lambda p: int(os.path.basename(p).split('.')[0])):
    idx = os.path.basename(meta_path).split('.')[0]
    name, alias, region = (open(meta_path, encoding='utf-8').read().strip().split('|') + ['', '', ''])[:3]
    try:
        data = json.load(open(os.path.join(tmpd, idx + '.json'), encoding='utf-8'))
    except Exception:
        data = None
    if not isinstance(data, dict):
        count['bad'] += 1
        blocks.append((2, f"🔌 {code(alias or name)} 无响应（离线或版本过旧，可先 OTA 升级）"))
        continue
    lines = [f"{flag(data.get('region') or region)} {code(data.get('alias') or alias or name)} · v{md(data.get('version', '?'))}"]
    kinds = []
    for fam, st in sorted((data.get('families') or {}).items()):
        g, t = st.get('google', {}), st.get('trust', {})
        parts = []
        if data.get('google_enabled', True):
            kind, label = verdict(g.get('last', ''))
            kinds.append(kind)
            rate = f"{round(g.get('ok', 0) * 100 / g['total'])}%" if g.get('total') else '-'
            parts.append(f"{label} · Google {g.get('total', 0)} 次 {rate}")
        else:
            parts.append('Google 已停')
        if data.get('trust_enabled', True):
            parts.append(f"信用 {t.get('total', 0)} 轮")
        lines.append(f"   v{fam} {code(st.get('ip') or '未知')} " + ' · '.join(parts))
    if 'cn' in kinds:
        count['cn'] += 1; order = 0
    elif kinds and all(k == 'ok' for k in kinds) or not kinds:
        count['ok'] += 1; order = 3
    else:
        count['bad'] += 1; order = 1
    blocks.append((order, '\n'.join(lines)))

now = datetime.datetime.utcnow().strftime('%Y-%m-%d %H:%M UTC')
total = sum(count.values())
header = (f"📊 *IP-Sentinel 全局简报 · {md(title)}*\n🕒 {now}\n"
          f"共 {total} 台 · ✅ 正常 {count['ok']} · ❌ 送中 {count['cn']} · ⚠️ 异常/无响应 {count['bad']}\n"
          "（统计近 24 小时；判定取各地址族最近一次 Google 自检）")
def tg_len(s):  # Telegram 按 UTF-16 码元计长（国旗 emoji 占 4），单条上限 4096
    return len(s.encode('utf-16-le')) // 2

chunks, cur = [], header
for _, text in sorted(blocks, key=lambda b: b[0]):
    if tg_len(cur) + tg_len(text) + 2 > 3800:
        chunks.append(cur)
        cur = '📊 *全局简报（续）*'
    cur += '\n\n' + text
chunks.append(cur)
for c in chunks:
    sys.stdout.write(c + '\x1e')
PY
    rm -rf "$tmpd"
}

# ==========================================================
# 2. 数据库热升级自愈系统
# ==========================================================
db_exec "PRAGMA journal_mode=WAL;" > /dev/null 2>&1
db_exec "PRAGMA synchronous=NORMAL;" > /dev/null 2>&1

# [P1-002] 确保 cert_fp 列存在（兼容旧数据库）
db_exec "ALTER TABLE nodes ADD COLUMN cert_fp TEXT DEFAULT '';" 2>/dev/null || true

# [P1-002] 清理旧版错误格式的 cert_fp（hex 证书指纹 64 字符 → 置空触发重新获取公钥 base64）
db_exec "UPDATE nodes SET cert_fp='' WHERE cert_fp != '' AND length(cert_fp) != 44;" 2>/dev/null || true

# 自动探测并动态扩展节点基础表结构，屏蔽已存在的报错
db_exec "ALTER TABLE nodes ADD COLUMN region TEXT DEFAULT 'UNKNOWN';" 2>/dev/null
db_exec "ALTER TABLE nodes ADD COLUMN node_alias TEXT;" 2>/dev/null
db_exec "ALTER TABLE nodes ADD COLUMN enable_google TEXT DEFAULT 'true';" 2>/dev/null
db_exec "ALTER TABLE nodes ADD COLUMN enable_trust TEXT DEFAULT 'true';" 2>/dev/null
db_exec "ALTER TABLE nodes ADD COLUMN enable_ota TEXT DEFAULT 'false';" 2>/dev/null
db_exec "ALTER TABLE nodes ADD COLUMN agent_version TEXT DEFAULT '';" 2>/dev/null
# [双栈养护] 节点养护地址族：'' 安装默认 / 4 / 6 / dual
db_exec "ALTER TABLE nodes ADD COLUMN maint_family TEXT DEFAULT '';" 2>/dev/null

# [数据自愈] 旧版注册解析把第 8 字段（版本号）并入 OTA 字段：版本号含字母（如 4.3.2-hardened.1）时会存成
# 'truehardened' 等，节点从此被全舰队 OTA 的 enable_ota='true' 查询漏掉；启动时归一化
db_exec "UPDATE nodes SET enable_ota='true' WHERE enable_ota LIKE 'true_%';" 2>/dev/null
db_exec "UPDATE nodes SET enable_ota='false' WHERE enable_ota LIKE 'false_%';" 2>/dev/null

# 构建与动态扩展 IP 质量历史趋势库
db_exec "CREATE TABLE IF NOT EXISTS ip_trend_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    node_name TEXT,
    check_time DATETIME DEFAULT CURRENT_TIMESTAMP,
    scam_score INTEGER,
    nf_status TEXT
);" 2>/dev/null
db_exec "ALTER TABLE ip_trend_log ADD COLUMN goog_status TEXT DEFAULT 'Unknown';" 2>/dev/null
db_exec "ALTER TABLE ip_trend_log ADD COLUMN gpt_status TEXT DEFAULT 'Unknown';" 2>/dev/null

# ==========================================================
# [访问控制] 私有中枢只服务所有者（官方公共网关模式除外）
# 此前司令部对任意会话一视同仁（按 chat_id 隔离数据），而 HMAC_SECRET 全局唯一：陌生人只需找到机器人、
# 用自己的 VPS 注册一个节点，就会经 /setkey 拿到全局密钥，进而签发指令控制所有者的全部节点。
# 绑定来源：master.conf 的 OWNER_CHAT_ID → 存量库中唯一的节点会话（升级迁移）→ 库为空时第一个发来消息的会话。
# 库中存在多个会话时不自动选择，拒绝一切请求直至手动配置（安全优先）。
# ==========================================================
persist_owner() {
    sed -i "/^OWNER_CHAT_ID=/d" "$CONF"
    echo "OWNER_CHAT_ID=\"$1\"" >> "$CONF"
}
OWNER_AMBIGUOUS=""
if [ "$IS_OFFICIAL_GATEWAY" != "true" ] && ! [[ "$OWNER_CHAT_ID" =~ ^-?[0-9]{5,}$ ]]; then
    OWNER_CHAT_ID=""
    KNOWN_CHATS=$(db_exec "SELECT DISTINCT chat_id FROM nodes;" 2>/dev/null | grep -E '^-?[0-9]{5,}$')
    KNOWN_N=$(printf '%s' "$KNOWN_CHATS" | grep -c .)
    if [ "$KNOWN_N" = "1" ]; then
        OWNER_CHAT_ID="$KNOWN_CHATS"
        persist_owner "$OWNER_CHAT_ID"
        echo "ℹ️ [Master] 已按存量节点将司令部绑定到会话 ${OWNER_CHAT_ID}" >&2
    elif [ "$KNOWN_N" -gt 1 ]; then
        OWNER_AMBIGUOUS="1"
        echo "⛔ [Master] 库中节点分属多个会话，无法自动确定所有者；请在 $CONF 中设置 OWNER_CHAT_ID 后重启，期间拒绝一切请求" >&2
        for KC in $KNOWN_CHATS; do
            send_msg "$KC" "⛔ **司令部已启用所有者锁定**%0A检测到节点分属多个会话，无法自动确定所有者。%0A请 SSH 登录司令部，在 \`$CONF\` 中加入 \`OWNER_CHAT_ID=\"你的ChatID\"\` 后重启服务。在此之前司令部不响应任何指令。"
        done
    fi
fi

# ==========================================================
# [HMAC 密钥同步] 启动时批量密钥收敛：用 CHAT_ID 引导签名重发 /setkey，将仍处于 CHAT_ID 验签态的存量 Agent 收敛到 HMAC_SECRET。
# 说明：CHAT_ID 引导验签仅在 Agent 密钥尚未轮换（AUTH_TOKEN == CHAT_ID，即旧版未配对节点）时有效，
# 已持有密钥或已配对 (PAIR_KEY) 的 Agent 会以 401 拒收，不受影响。
#   - 常态：每次启动只对已固定证书指纹的节点执行，密钥不会在未校验证书的 TLS 上发出
#   - 回退态重新生成密钥后（KEY_REGEN=1）：对全部节点执行（含尚无证书指纹的节点，沿用原逻辑）
# 后台执行，离线节点的连接超时不阻塞指令轮询启动。
# ==========================================================
# 注意：启动时 CHAT_ID 尚未从任何会话取得（master.conf 不含 CHAT_ID），引导密钥必须取节点所属会话的 chat_id，
# 此前直接用空的 $CHAT_ID，call_agent 退化为以 HMAC_SECRET/空串签名，收敛从未生效。
if [ "$KEY_REGEN" = "1" ]; then
    ALL_NODES=$(db_exec "SELECT node_name, agent_ip, agent_port, IFNULL(cert_fp, ''), chat_id FROM nodes;" 2>/dev/null)
else
    ALL_NODES=$(db_exec "SELECT node_name, agent_ip, agent_port, IFNULL(cert_fp, ''), chat_id FROM nodes WHERE IFNULL(cert_fp, '') != '';" 2>/dev/null)
fi
if [ -n "$ALL_NODES" ]; then
    [ "$KEY_REGEN" = "1" ] && echo "ℹ️ [Master] 检测到密钥回退态已重新生成，开始对存量节点批量下发 HMAC_SECRET..." >&2
    (
        echo "$ALL_NODES" | while IFS='|' read -r NNAME AIP APORT AFP NCHAT; do
            if [ -n "$AIP" ] && [ -n "$APORT" ] && [[ "$NCHAT" =~ ^-?[0-9]+$ ]]; then
                # call_agent 的 CHAT_ID 降级同样取该节点会话（子 shell 内赋值，不外泄）
                CHAT_ID="$NCHAT"
                # 证书指纹未知时此通道固定使用 --insecure（与注册时刻握手一致，仅 KEY_REGEN 时出现）
                SETKEY_RESP=$(call_agent "$AIP" "$APORT" "/setkey" "&key=${HMAC_SECRET}" "$AFP" "$NCHAT" 2>/dev/null)
                if [[ "$SETKEY_RESP" == *"Action Accepted: setkey"* ]]; then
                    echo "ℹ️ [Master] 节点 ${NNAME} 密钥同步成功（已脱离 CHAT_ID 验签）" >&2
                elif [ "$KEY_REGEN" = "1" ]; then
                    echo "⚠️ [Master] 节点 ${NNAME} 密钥同步失败/超时（Agent 可能旧版不支持 /setkey，将保持 CHAT_ID 回退兼容）" >&2
                fi
            fi
        done
    ) &
elif [ "$KEY_REGEN" = "1" ]; then
    echo "ℹ️ [Master] 未发现已注册节点，跳过批量密钥收敛" >&2
fi

# ==========================================================
# 3. 核心长轮询调度器
# ==========================================================
while true; do
    # [主控汇总] 每日 UTC 16:00（北京时间 0:00）向所有者推送一条全局汇总，每天一次；
    # 节点定时战报（UTC 16:10）检测到司令部已拉取数据即跳过单独推送
    if [ "$IS_OFFICIAL_GATEWAY" != "true" ] && [ "$(date -u +%H)" = "16" ]; then
        SUMMARY_DAY=$(date -u +%F)
        SUMMARY_STATE="${MASTER_DIR:-/opt/ip_sentinel_master}/.daily_summary"
        if [ "$(cat "$SUMMARY_STATE" 2>/dev/null)" != "$SUMMARY_DAY" ]; then
            echo "$SUMMARY_DAY" > "$SUMMARY_STATE"
            SUMMARY_OWNER=$(grep "^OWNER_CHAT_ID=" "$CONF" | cut -d'"' -f2)
            [[ "$SUMMARY_OWNER" =~ ^-?[0-9]{5,}$ ]] && ( send_fleet_summary "$SUMMARY_OWNER" "每日汇总" ) &
        fi
    fi

    OFFSET=$(cat $OFFSET_FILE)
    UPDATES=$(curl -s --connect-timeout 5 -m 35 "https://api.telegram.org/bot${TG_TOKEN}/getUpdates?offset=${OFFSET}&timeout=30")
    
    COUNT=$(echo "$UPDATES" | jq -r '.result | length' 2>/dev/null)
    
    if [[ "$COUNT" =~ ^[0-9]+$ ]] && [ "$COUNT" -gt 0 ]; then
        echo "$UPDATES" | jq -c '.result[]' | while read -r UPDATE; do
            UPDATE_ID=$(echo "$UPDATE" | jq -r '.update_id')
            echo $((UPDATE_ID + 1)) > $OFFSET_FILE
            
            CHAT_ID=$(echo "$UPDATE" | jq -r '.message.chat.id // .callback_query.message.chat.id')

            # [安全漏洞 #106 修复] 严格区分消息文本与按钮回调源，并提前提取交互回调 ID 与用户消息 ID（仅在鉴权后使用）
            MSG_TEXT=$(echo "$UPDATE" | jq -r '.message.text // empty')
            USER_MSG_ID=$(echo "$UPDATE" | jq -r '.message.message_id // empty')
            CB_DATA=$(echo "$UPDATE" | jq -r '.callback_query.data // empty')
            CB_ID=$(echo "$UPDATE" | jq -r '.callback_query.id // empty')
            MSG_ID=$(echo "$UPDATE" | jq -r '.callback_query.message.message_id // empty')

            # 优先级：按钮回调 > 纯文本
            if [ -n "$CB_DATA" ]; then
                TEXT="$CB_DATA"
            else
                TEXT="$MSG_TEXT"
            fi

            # [访问控制] 私有中枢只响应所有者，其余会话的消息与按钮回调一律静默丢弃
            if [ "$IS_OFFICIAL_GATEWAY" != "true" ]; then
                # 轮询批次在管道子 shell 中执行，跨批次的绑定结果需从 master.conf 重新读取
                [ -z "$OWNER_CHAT_ID" ] && OWNER_CHAT_ID=$(grep "^OWNER_CHAT_ID=" "$CONF" | cut -d'"' -f2)
                [ "$OWNER_AMBIGUOUS" = "1" ] && continue
                if [ -z "$OWNER_CHAT_ID" ] && [[ "$CHAT_ID" =~ ^-?[0-9]{5,}$ ]]; then
                    OWNER_CHAT_ID="$CHAT_ID"
                    persist_owner "$OWNER_CHAT_ID"
                    send_msg "$CHAT_ID" "🔐 **司令部已绑定到当前账号**%0A此后只响应你的指令，其他账号的消息将被忽略。"
                fi
                [ "$CHAT_ID" != "$OWNER_CHAT_ID" ] && continue
            fi

            # ----------------------------------------------------------
            # [业务流 A] 深海声呐态势感知一键入库模块
            # ----------------------------------------------------------
            if [[ "$TEXT" == "svq|"* ]]; then
                IFS='|' read -r MAGIC RAW_NODE_ID RAW_SCORE RAW_GOOG_ST RAW_NF_ST RAW_GPT_ST <<< "$TEXT"
                CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                
                # [安全防御] 严格正则清洗，封死所有 SQL 注入通道
                NODE_ID=$(echo "$RAW_NODE_ID" | tr -cd 'a-zA-Z0-9_.-')
                SCORE=$(echo "$RAW_SCORE" | tr -cd '0-9')
                GOOG_ST=$(echo "$RAW_GOOG_ST" | tr -d '"'\''\`\$\|&;<>\n\r')
                NF_ST=$(echo "$RAW_NF_ST" | tr -d '"'\''\`\$\|&;<>\n\r')
                GPT_ST=$(echo "$RAW_GPT_ST" | tr -d '"'\''\`\$\|&;<>\n\r')

                if [ -n "$NODE_ID" ] && [ -n "$SCORE" ]; then
                    db_exec "INSERT INTO ip_trend_log (node_name, scam_score, goog_status, nf_status, gpt_status) VALUES ('$NODE_ID', '$SCORE', '$GOOG_ST', '$NF_ST', '$GPT_ST');"
                    
                    if [ -n "$CB_ID" ]; then
                        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/answerCallbackQuery" \
                            -d "callback_query_id=${CB_ID}" \
                            -d "text=✅ 报告已成功录入趋势库！" \
                            -d "show_alert=false" > /dev/null
                    fi

                    # 无损修改原消息，擦除入库按钮保留逃生舱（jq -cn 安全构造 JSON）
                    if [[ "$MSG_ID" =~ ^[0-9]+$ ]]; then
                        SVQ_PAYLOAD=$(jq -cn --arg cid "$CHAT_ID" --argjson mid "$MSG_ID" --arg nid "$NODE_ID" \
                            '{chat_id: $cid, message_id: $mid, reply_markup: {inline_keyboard: [[{text: "✅ 此报告已存档", callback_data: "ignore"}], [{text: "⚙️ 调出该节点控制台", callback_data: ("manage:" + $nid)}]]}}')
                        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/editMessageReplyMarkup" \
                            -H "Content-Type: application/json" -d "$SVQ_PAYLOAD" > /dev/null
                    fi
                else
                    if [ -n "$CB_ID" ]; then
                        curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/answerCallbackQuery" \
                            -d "callback_query_id=${CB_ID}" \
                            -d "text=❌ 数据解析失败，入库中止。" \
                            -d "show_alert=true" > /dev/null
                    fi
                fi
                continue
            fi
            
            REPLY_TO_TEXT=$(echo "$UPDATE" | jq -r '.message.reply_to_message.text // empty')

            # ----------------------------------------------------------
            # [业务流 B] 拦截并解析别名重命名回执
            # ----------------------------------------------------------
            if [[ "$REPLY_TO_TEXT" == *"✏️ 请回复本消息以重命名节点:"* ]]; then
                TARGET_NODE=$(echo "$REPLY_TO_TEXT" | grep -v "✏️" | grep -v "仅限" | tr -d '\` ' | tr -cd 'a-zA-Z0-9_.-' | head -n 1)
                
                # 黑名单清洗策略，保护内部路由特征并容纳 Unicode
                NEW_ALIAS=$(echo "$TEXT" | sed 's/_/-/g' | tr -d '"'\''\`\$\|&;<>\n\r:' | cut -c 1-30)
                
                if [ -n "$TARGET_NODE" ] && [ -n "$NEW_ALIAS" ]; then
                    TEXT="do_rename:${TARGET_NODE}:${NEW_ALIAS}"
                fi
            fi

            # ----------------------------------------------------------
            # [业务流 B2] 拦截 Bot 凭证切换回执 (移植自上游 #102)
            # 识别：引用回复提示消息；或 10 分钟待填写窗口内直接发送的 Token 形态文本（部分客户端不附带引用）
            # ----------------------------------------------------------
            RECONFIG_PENDING_FILE="${MASTER_DIR:-/opt/ip_sentinel_master}/.reconfig_pending"
            RECONFIG_PENDING_AGE=999999
            [ -f "$RECONFIG_PENDING_FILE" ] && RECONFIG_PENDING_AGE=$(( $(date +%s) - $(cat "$RECONFIG_PENDING_FILE" 2>/dev/null || echo 0) ))
            if [[ "$REPLY_TO_TEXT" == *"🔁 请回复本消息填写新 Bot 凭证"* ]] || \
               { [ "$RECONFIG_PENDING_AGE" -lt 600 ] && [[ "$TEXT" =~ [0-9]{6,}:[A-Za-z0-9_-]{30,} ]]; }; then
                rm -f "$RECONFIG_PENDING_FILE"
                # [安全] 读取后立即删除含明文 Token 的用户消息（私聊中 Bot 可删除对方消息），并清空 USER_MSG_ID 防冲突
                IN_MSG_ID="$USER_MSG_ID"
                USER_MSG_ID=""
                if [[ "$IN_MSG_ID" =~ ^[0-9]+$ ]]; then
                    RECONFIG_DEL_PAYLOAD=$(jq -cn --arg cid "$CHAT_ID" --argjson mid "$IN_MSG_ID" '{chat_id: $cid, message_id: $mid}')
                    curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/deleteMessage" \
                        -H "Content-Type: application/json" -d "$RECONFIG_DEL_PAYLOAD" > /dev/null
                fi
                # 兼容上下两行或单行空格分隔
                TEXT="do_reconfig:$(printf '%s' "$TEXT" | tr '\n\t' '  ' | tr -s ' ' | sed 's/^ //; s/ $//')"
            fi

            # 消除终端 UI 加载状态圈
            if [ -n "$CB_ID" ]; then
                curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/answerCallbackQuery" -d "callback_query_id=${CB_ID}" > /dev/null
            fi

            # ----------------------------------------------------------
            # [业务流 C] 节点注册与通讯架构解包通道
            # ----------------------------------------------------------
            if [[ "$TEXT" == *"#REGISTER#"* ]]; then
                REG_LINE=$(echo "$TEXT" | grep "#REGISTER#" | head -n 1 | tr -d '\` ')
                
                # 兼容性拆包: 自动判定不同世代版本的挂载载荷
                FIELD_COUNT=$(echo "$REG_LINE" | awk -F'|' '{print NF}')
                # 循环内复用变量，先清空可选字段，防止沿用上一条注册的残值
                RAW_VERSION=""; RAW_PAIR=""; RAW_PIN=""
                if [ "$FIELD_COUNT" -ge 7 ]; then
                    # 第 8~10 字段：版本号、配对密钥、TLS 公钥指纹；末尾 _ 吸收多余字段，避免并入前一字段
                    IFS='|' read -r MAGIC RAW_REGION RAW_NODE RAW_IP RAW_PORT RAW_ALIAS RAW_OTA RAW_VERSION RAW_PAIR RAW_PIN _ <<< "$REG_LINE"
                elif [ "$FIELD_COUNT" -eq 6 ]; then
                    IFS='|' read -r MAGIC RAW_REGION RAW_NODE RAW_IP RAW_PORT RAW_ALIAS <<< "$REG_LINE"
                    RAW_OTA="false"
                elif [ "$FIELD_COUNT" -eq 5 ]; then
                    IFS='|' read -r MAGIC RAW_REGION RAW_NODE RAW_IP RAW_PORT <<< "$REG_LINE"
                    RAW_ALIAS="$RAW_NODE"
                    RAW_OTA="false"
                else
                    IFS='|' read -r MAGIC RAW_NODE RAW_IP RAW_PORT <<< "$REG_LINE"
                    RAW_REGION="UNKNOWN"
                    RAW_ALIAS="$RAW_NODE"
                    RAW_OTA="false"
                fi
                
                CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                AGENT_REGION=$(echo "$RAW_REGION" | tr -cd 'a-zA-Z0-9' | cut -c 1-10)
                NODE_NAME=$(echo "$RAW_NODE" | tr -cd 'a-zA-Z0-9_.-' | cut -c 1-30)
                AGENT_IP=$(echo "$RAW_IP" | tr -cd 'a-zA-Z0-9.:\[\]-_,' | cut -c 1-150)
                AGENT_PORT=$(echo "$RAW_PORT" | tr -cd '0-9' | cut -c 1-5)
                NODE_ALIAS=$(echo "$RAW_ALIAS" | tr -d '"'\''\`\$\|&;<>\n\r' | cut -c 1-30)
                [ -z "$NODE_ALIAS" ] && NODE_ALIAS="$NODE_NAME"
                AGENT_OTA=$(echo "$RAW_OTA" | tr -cd 'a-z')
                [ -z "$AGENT_OTA" ] && AGENT_OTA="false"

                # 第 8 字段（agent_version），用于 OTA 升级追踪
                AGENT_VERSION=$(echo "$RAW_VERSION" | tr -cd 'a-zA-Z0-9._-' | cut -c 1-20)

                # [配对引导] 第 9 字段：Agent 安装时生成的配对密钥；第 10 字段：Agent TLS 公钥指纹。
                # 二者只随注册暗号经用户自己的 Telegram 会话到达（已校验 CHAT_ID），据此完成首次握手：
                # 以配对密钥代替公开的 CHAT_ID 签名，并从第一个请求起就固定证书，不再 --insecure 盲信网络上取回的指纹。
                # 旧版 Agent 无这两个字段时回退原流程（CHAT_ID 引导 + 网络取指纹）。
                AGENT_PAIR_KEY=""
                [[ "$RAW_PAIR" =~ ^[0-9a-f]{64}$ ]] && AGENT_PAIR_KEY="$RAW_PAIR"
                AGENT_PIN=""
                [[ "$RAW_PIN" =~ ^[A-Za-z0-9+/]{43}=$ ]] && AGENT_PIN="$RAW_PIN"
                BOOT_KEY="${AGENT_PAIR_KEY:-$CHAT_ID}"
                
                # SSRF 拦截墙（使用 Python ipaddress 库全面验证 — 遍历所有 IP）
                if echo "$AGENT_IP" | python3 -c "
import sys, ipaddress
try:
    raw = sys.stdin.read().strip()
    # 统一分隔符：下划线转逗号
    raw = raw.replace('_', ',')
    # 按逗号拆分，去除方括号，过滤空值
    ips = [ip.strip().strip('[]') for ip in raw.split(',') if ip.strip()]
    # 空 IP 列表 → 拦截
    if not ips:
        sys.exit(0)
    for ip_str in ips:
        # 处理 IPv4_IPv6 混合格式（取第一部分）
        ip_str = ip_str.split('_')[0]
        ip = ipaddress.ip_address(ip_str)
        # 任一 IP 是内网/回环/链路本地/多播/保留/未指定 → 拦截
        if ip.is_private or ip.is_loopback or ip.is_link_local or \
           ip.is_multicast or ip.is_reserved or ip.is_unspecified:
            sys.exit(0)
    # 所有 IP 都是公网 → 放行
    sys.exit(1)
except ValueError:
    sys.exit(0)
" 2>/dev/null; then
                    send_msg "$CHAT_ID" "⛔ **安全拦截**：禁止注册内网/回环/保留 IP，防止 SSRF 攻击渗透。"
                    continue
                fi
                
                if [ -z "$NODE_NAME" ] || [ -z "$AGENT_IP" ] || [ -z "$AGENT_PORT" ] || [ -z "$CHAT_ID" ]; then
                    send_msg "$CHAT_ID" "⛔ **安全拦截**：检测到非法注册载荷，请求已拒绝。"
                    continue
                fi

                # [v4.2.2 容灾对齐] 允许 agent_ip 字段以逗号分隔的形式完整固化多路由通道
                db_exec "INSERT INTO nodes (chat_id, node_name, agent_ip, agent_port, last_seen, region, node_alias, enable_ota, cert_fp, agent_version) VALUES ('$CHAT_ID', '$NODE_NAME', '$AGENT_IP', '$AGENT_PORT', CURRENT_TIMESTAMP, '$AGENT_REGION', '$NODE_ALIAS', '$AGENT_OTA', '', '$AGENT_VERSION') ON CONFLICT(chat_id, node_name) DO UPDATE SET agent_ip='$AGENT_IP', agent_port='$AGENT_PORT', last_seen=CURRENT_TIMESTAMP, region='$AGENT_REGION', node_alias='$NODE_ALIAS', enable_ota='$AGENT_OTA', cert_fp=CASE WHEN cert_fp='' THEN '' ELSE cert_fp END, agent_version=CASE WHEN '$AGENT_VERSION' != '' THEN '$AGENT_VERSION' ELSE agent_version END;"

                # [P1-002] 注册后确定 Agent 证书指纹用于后续 TLS 固定钉扎：优先采用注册暗号携带的指纹
                CERT_FP="$AGENT_PIN"
                if [ -z "$CERT_FP" ] && [ -n "$AGENT_IP" ] && [ -n "$AGENT_PORT" ]; then
                    AGENT_SINGLE_IP=$(echo "$AGENT_IP" | tr '_' ',' | cut -d',' -f1 | tr -d '[]')
                    # [修复] /cert_fp 位于 Agent 验签门内，裸 curl 会被 401 拒收。
                    # 注册时刻双方共享秘密是 CHAT_ID（新 Agent 以 CHAT_ID 验签 / 老 Agent 走 CHAT_ID 引导），
                    # 因此用 CHAT_ID 签名构造 URL 拉取指纹，成功后 P1-002 证书固定才能真实生效。
                    # 首次获取指纹时 Agent 只有自签名证书，所以需要用 --insecure（call_agent 在无指纹时自动使用）；
                    # 经 call_agent 发出以复用 v2 签名及对旧 Agent 的 v1 降级
                    CERT_FP=$(call_agent "$AGENT_SINGLE_IP" "$AGENT_PORT" "/cert_fp" "" "" "$BOOT_KEY" 2>/dev/null)
                fi
                # [P1-002] 校验公钥 DER SHA256 的 base64（44 字符，末位 =）；旧版 hex 指纹不再接受
                if [[ "$CERT_FP" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
                    db_exec "UPDATE nodes SET cert_fp='$CERT_FP' WHERE chat_id='$CHAT_ID' AND node_name='$NODE_NAME';"
                else
                    CERT_FP=""
                fi

                # [HMAC 密钥同步] 向 Agent 下发 Master 的 HMAC_SECRET，确保双方密钥一致
                # 设计：新版 Agent 以配对密钥签名下发（Agent 对 /setkey 始终接受 PAIR_KEY，Master 重装后亦可重新配对）；
                #       旧版 Agent 无配对密钥，回退 CHAT_ID 引导签名（仅其尚未轮换密钥时有效）。
                # 证书指纹已知时固定证书下发，密钥不在未校验的 TLS 上传输。
                # Agent 的 /setkey 路由收到后即持久化为新密钥，后续指令由 Master 用新 HMAC_SECRET 签名。
                if [ -n "$AGENT_IP" ] && [ -n "$AGENT_PORT" ] && [ -n "$HMAC_SECRET" ]; then
                    SETKEY_RESP=$(call_agent "$AGENT_IP" "$AGENT_PORT" "/setkey" "&key=${HMAC_SECRET}" "$CERT_FP" "$BOOT_KEY")
                    if [[ "$SETKEY_RESP" == *"Action Accepted: setkey"* ]]; then
                        echo "ℹ️ [Master] 节点 ${NODE_NAME} 注册完成，已下发 HMAC_SECRET 密钥同步指令" >&2
                    else
                        echo "⚠️ [Master] 节点 ${NODE_NAME} 密钥下发失败/超时（Agent 可能旧版不支持 /setkey，将保持 CHAT_ID 回退兼容）" >&2
                    fi
                fi
                
                # 统一将下划线替换为逗号，再进行格式化输出，兼容您的所有测试版本
                FMT_AGENT_IP=$(echo "$AGENT_IP" | tr '_' ',')
                MAIN_SHOW_IP=$(echo "$FMT_AGENT_IP" | cut -d',' -f1)
                BACKUP_SHOW_IP=$(echo "$FMT_AGENT_IP" | cut -d',' -f2-)
                if [ -n "$BACKUP_SHOW_IP" ]; then
                    SHOW_MSG="✅ **司令部确认 (v${MASTER_VERSION})**%0A节点 \`${NODE_ALIAS}\` 档案已录入！%0A🌐 主通讯：\`${MAIN_SHOW_IP}\`%0A📡 容灾备用：\`${BACKUP_SHOW_IP}\`"
                else
                    SHOW_MSG="✅ **司令部确认 (v${MASTER_VERSION})**%0A节点 \`${NODE_ALIAS}\` 档案已录入！%0A🌐 通讯 IP：\`${MAIN_SHOW_IP}\`"
                fi
                # [配对引导] 回显握手方式，便于识别仍走 CHAT_ID 旧握手的节点
                if [ -n "$AGENT_PAIR_KEY" ]; then
                    SHOW_MSG="${SHOW_MSG}%0A🔐 安全握手：配对密钥$([ -n "$AGENT_PIN" ] && echo ' + 证书固定')"
                else
                    SHOW_MSG="${SHOW_MSG}%0A⚠️ 旧版注册格式（CHAT_ID 握手），建议升级该节点"
                fi
                send_msg "$CHAT_ID" "$SHOW_MSG"
                
                REGION_DATA=$(db_exec "SELECT region, COUNT(*) FROM nodes WHERE chat_id='$CHAT_ID' GROUP BY region;")
                if [ -n "$REGION_DATA" ]; then
                    BTNS="["
                    while IFS='|' read -r REGION_NAME NODE_COUNT; do
                        [ -z "$REGION_NAME" ] && REGION_NAME="UNKNOWN"
                        FLAG=$(get_flag "$REGION_NAME")
                        BTNS="$BTNS[{\"text\":\"$FLAG $REGION_NAME ($NODE_COUNT 台已登记)\",\"callback_data\":\"region:$REGION_NAME\"}],"
                    done <<< "$REGION_DATA"
                    BTNS="${BTNS%,}]"
                    render_ui "$CHAT_ID" "" $'🌍 **全视界战略雷达**\n请选择要检阅的战区：' "$BTNS"
                fi
                continue
            fi

            # ----------------------------------------------------------
            # [业务流 D] 控制中枢指令集与沉底呈现引擎
            # ----------------------------------------------------------
            case "$TEXT" in
                "/start"|"/menu"|"/start@"*|"/menu@"*)
                    # 仅在 OWNER_CHAT_ID 所有者鉴权通过后清理纯文本指令气泡，不与换 Bot 凭证删 Token 冲突
                    delete_user_cmd_bubble "$CHAT_ID" "$USER_MSG_ID" "$CB_ID" "${IS_OFFICIAL_GATEWAY:-false}" "${OWNER_CHAT_ID:-}"

                    REMOTE_VER=$(curl -s -m 2 "${REPO_RAW_URL}/version.txt" | grep "^MASTER_VERSION=" | cut -d'=' -f2 | tr -d '[:space:]')
                    VER_INFO="当前版本: \`v${MASTER_VERSION}\`"
                    
                    BTN_MASTER_OTA=""
                    if [ -n "$REMOTE_VER" ]; then
                        if [ "$REMOTE_VER" != "$MASTER_VERSION" ]; then
                            VER_INFO="${VER_INFO}"$'\n'"✨ **发现新版本**: \`v${REMOTE_VER}\` (可执行中枢热重载)"
                            if [ "$IS_OFFICIAL_GATEWAY" != "true" ] && [ "${ENABLE_MASTER_OTA:-false}" == "true" ]; then
                                BTN_MASTER_OTA="[{\"text\":\"🆙 升级控制中枢至 v${REMOTE_VER}\",\"callback_data\":\"master_ota_confirm\"}],"
                            fi
                        else
                            VER_INFO="当前版本: \`v${MASTER_VERSION}\` (✅已是最新)"
                        fi
                    fi

                    NODE_COUNT=$(db_exec "SELECT COUNT(*) FROM nodes WHERE chat_id='$CHAT_ID';")

                    if [ "$IS_OFFICIAL_GATEWAY" != "true" ]; then
                        BTNS="[${BTN_MASTER_OTA}[{\"text\":\"🌍 进入全球雷达 (管理节点)\",\"callback_data\":\"list_nodes\"}], [{\"text\":\"🚀 唤醒全局巡逻\",\"callback_data\":\"all_run\"}, {\"text\":\"📊 获取全局简报\",\"callback_data\":\"all_reports\"}], [{\"text\":\"🔄 全网节点 OTA 热重载\",\"callback_data\":\"all_ota_confirm\"}, {\"text\":\"🔁 全舰队切换 Bot 凭证\",\"callback_data\":\"reconfig_confirm\"}], [{\"text\":\"🌟 前往 GitHub 点亮星标\",\"url\":\"https://github.com/hotyue/IP-Sentinel\"}]]"
                    else
                        BTNS="[[{\"text\":\"🌍 进入全球雷达 (管理节点)\",\"callback_data\":\"list_nodes\"}], [{\"text\":\"🚀 唤醒全局巡逻\",\"callback_data\":\"all_run\"}, {\"text\":\"📊 获取全局简报\",\"callback_data\":\"all_reports\"}], [{\"text\":\"🌟 前往 GitHub 点亮星标\",\"url\":\"https://github.com/hotyue/IP-Sentinel\"}]]"
                    fi
                    DISP_MASTER="${MASTER_NODE_NAME:-未命名中枢}"
                    # [文案修正] 明确“已登记”语义，避免误导为“实时心跳在线”
                    TEXT_MSG="🛡️ **IP-Sentinel 控制中枢**"$'\n'"${VER_INFO}"$'\n'"中枢节点: \`${DISP_MASTER}\`"$'\n\n'"📋 档案库: 已登记 \`${NODE_COUNT}\` 台节点"$'\n'"欢迎回来，管理者。请下达系统指令："
                    render_ui "$CHAT_ID" "$MSG_ID" "$TEXT_MSG" "$BTNS"
                    ;;
                    
                "reconfig_confirm")
                    # [安全] 仅限按钮回调触发，手打文本无效
                    [ -z "$CB_ID" ] && continue
                    [ "$IS_OFFICIAL_GATEWAY" == "true" ] && continue
                    CONFIRM_BTNS="[[{\"text\":\"🚨 确认切换，填写新凭证\",\"callback_data\":\"reconfig_input\"}], [{\"text\":\"取消操作\",\"callback_data\":\"/start\"}]]"
                    WARNING_MSG=$'☢️ **【最高指令：全舰队切换 Bot 凭证】**\n\n将向您名下**开启 OTA 权限且已固定证书**的节点下发凭证切换指令，各节点会：\n1. 用新 Token 验证身份，并向新 Bot 发送注册暗号（含配对密钥）。\n2. 原子重写本地凭证 (Token / Chat ID / API 地址)，无需重启。\n\n⚠️ **风险提示**：\n1. 切换后节点战报发往新 Bot。本司令部需改用新 Token（或在新机器部署新司令部），并把注册暗号转发给新 Bot 入库。\n2. 未开启 OTA 或未固定证书的节点不会下发（防止 Token 经未校验的连接泄露），需 SSH 处理。\n3. 新司令部接管后请停止旧司令部，防止双司令部抢注。\n\n**是否确定执行切换？**'
                    render_ui "$CHAT_ID" "$MSG_ID" "$WARNING_MSG" "$CONFIRM_BTNS"
                    ;;

                "reconfig_input")
                    [ -z "$CB_ID" ] && continue
                    [ "$IS_OFFICIAL_GATEWAY" == "true" ] && continue
                    clear_ui_message "$CHAT_ID" "$MSG_ID"
                    date +%s > "$RECONFIG_PENDING_FILE"
                    # 纯文本提示 + jq 构造 JSON，避免 Markdown 反引号在 shell 中被当作命令替换（上游 #102 后续修复的根因）
                    PROMPT_JSON=$(jq -cn --arg cid "$CHAT_ID" --arg txt "🔁 请回复本消息填写新 Bot 凭证:
第一行：新 Bot Token
第二行：新 Chat ID
（也可同一行空格分隔；10 分钟内有效，读取后该消息会被自动删除）" '{chat_id: $cid, text: $txt, reply_markup: {force_reply: true}}')
                    curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
                        -H "Content-Type: application/json" -d "$PROMPT_JSON" > /dev/null
                    ;;

                do_reconfig:*)
                    [ "$IS_OFFICIAL_GATEWAY" == "true" ] && continue
                    RECONFIG_INPUT="${TEXT#do_reconfig:}"
                    NEW_TOKEN=$(echo "$RECONFIG_INPUT" | awk '{print $1}')
                    NEW_CHAT_ID=$(echo "$RECONFIG_INPUT" | awk '{print $2}')
                    if ! [[ "$NEW_TOKEN" =~ ^[0-9]{6,}:[A-Za-z0-9_-]{30,}$ ]] || ! [[ "$NEW_CHAT_ID" =~ ^-?[0-9]{5,}$ ]]; then
                        send_msg "$CHAT_ID" "⛔ **凭证格式校验失败**%0AToken 形如 \`123456789:AAH...\`，Chat ID 为纯数字。请重新点击切换按钮填写。"
                        continue
                    fi

                    # [步骤 0] 司令部先 getMe 验证新 Token，手误在此拦截
                    ME_RESULT=$(curl -s --connect-timeout 5 -m 10 "https://api.telegram.org/bot${NEW_TOKEN}/getMe")
                    if ! echo "$ME_RESULT" | jq -e '.ok == true' >/dev/null 2>&1; then
                        ME_ERR=$(echo "$ME_RESULT" | jq -r '.description // .error_code // "网络异常"' 2>/dev/null | tr -d '\`&')
                        send_msg "$CHAT_ID" "❌ **新 Token 验证失败**：\`${ME_ERR:-未知错误}\`%0A凭证未下发。"
                        continue
                    fi
                    NEW_BOT_NAME=$(echo "$ME_RESULT" | jq -r '.result.username // "未知"' 2>/dev/null | tr -d '\`&')

                    NODE_DATA=$(db_exec "SELECT node_name, agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND enable_ota='true';")
                    if [ -z "$NODE_DATA" ]; then
                        send_msg "$CHAT_ID" "⚠️ 您名下暂无开启 OTA 权限的节点，无需切换。"
                        continue
                    fi

                    # [载荷封装] jq 构造 JSON + URL 安全 Base64；载荷整体被 v2 签名覆盖
                    RECONFIG_B64=$(jq -cn --arg t "$NEW_TOKEN" --arg c "$NEW_CHAT_ID" '{token: $t, chat_id: $c}' | base64 | tr -d '\n=' | tr '+/' '-_')
                    send_msg "$CHAT_ID" "📢 **正在向全舰队切换 Bot 凭证...**%0A目标 Bot: \`@${NEW_BOT_NAME}\`"

                    RC_OK=0; RC_TOTAL=0; RC_FAIL=""; RC_SKIP=""; RC_NOPAIR=""
                    while IFS='|' read -r NNAME AIP APORT AFP; do
                        [ -z "$NNAME" ] && continue
                        RC_TOTAL=$((RC_TOTAL + 1))
                        # [安全] 未固定证书的节点不下发：Token 会随请求经 --insecure 连接传输
                        if [ -z "$AFP" ]; then
                            RC_SKIP="${RC_SKIP}%0A- \`${NNAME}\`"
                            continue
                        fi
                        RESPONSE=$(call_agent "$AIP" "$APORT" "/trigger_reconfig" "&b64=${RECONFIG_B64}" "$AFP" 2>/dev/null)
                        if [[ "$RESPONSE" == *"Action Accepted"* ]]; then
                            RC_OK=$((RC_OK + 1))
                            [[ "$RESPONSE" == *"pairing=no"* ]] && RC_NOPAIR="${RC_NOPAIR}%0A- \`${NNAME}\`"
                        else
                            RC_FAIL="${RC_FAIL}%0A- \`${NNAME}\` → \`$(printf '%s' "$RESPONSE" | head -n 1 | tr -d '\`&' | cut -c 1-80)\`"
                        fi
                        sleep 1
                    done <<< "$NODE_DATA"

                    SUMMARY="📡 **Bot 凭证切换结果**：成功 \`${RC_OK}/${RC_TOTAL}\` 台"
                    [ -n "$RC_FAIL" ] && SUMMARY="${SUMMARY}%0A%0A❌ **失败（凭证未改动）**：${RC_FAIL}"
                    [ -n "$RC_SKIP" ] && SUMMARY="${SUMMARY}%0A%0A⏭️ **未固定证书，未下发**（需 SSH 修改 config.conf）：${RC_SKIP}"
                    [ -n "$RC_NOPAIR" ] && SUMMARY="${SUMMARY}%0A%0A⚠️ **无配对密钥的旧节点**（新机器部署的司令部无法自动接管，需先升级节点）：${RC_NOPAIR}"
                    SUMMARY="${SUMMARY}%0A%0A📋 **后续**：%0A1. 在新 Bot 中把各节点发来的注册暗号转发给新 Bot。%0A2. 本机继续做司令部：修改 \`master.conf\` 的 \`TG_TOKEN\` 与 \`OWNER_CHAT_ID\` 后重启；或在新机器部署新司令部。%0A3. 新司令部接管后停止旧司令部。"
                    send_msg "$CHAT_ID" "$SUMMARY"
                    ;;

                "all_ota_confirm")
                    # [安全漏洞 #106 修复] 拦截未授权纯文本消息（全舰队 Agent OTA 按各节点 enable_ota 控制，不绑 ENABLE_MASTER_OTA）
                    if [ -z "$CB_ID" ]; then send_msg "$CHAT_ID" "⛔ 安全拦截：非法特权执行环境。"; continue; fi
                    CONFIRM_BTNS="[[{\"text\":\"🚨 我已了解风险，下发核按钮指令！\",\"callback_data\":\"all_ota_execute\"}], [{\"text\":\"取消操作\",\"callback_data\":\"/start\"}]]"
                    WARNING_MSG=$'☢️ **【最高指令：全舰队 OTA 升级】**\n\n此操作将向您名下**所有开启 OTA 权限的节点**下发重组指令，强制从云端拉取最新代码并进行热重载。\n\n⚠️ **核按钮风险提示**：\n1. 升级过程中守护进程会短暂重启，节点可能出现临时离线。\n2. 若遇 GitHub 源屏蔽或网络极度恶劣，少数节点可能需要手动干预。\n\n**是否确定挂载并执行 OTA 指令？**'
                    render_ui "$CHAT_ID" "$MSG_ID" "$WARNING_MSG" "$CONFIRM_BTNS"
                    ;;

                "all_ota_execute")
                    # [安全漏洞 #106 修复] 拦截未授权纯文本消息（全舰队 Agent OTA 按节点 enable_ota='true' 过滤）
                    if [ -z "$CB_ID" ]; then send_msg "$CHAT_ID" "⛔ 安全拦截：非法特权执行环境。"; continue; fi
                    prepare_ota_package

	                    NODE_DATA=$(db_exec "SELECT node_name, agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND enable_ota='true';")
	                    # [安全] 哈希为必填项：拿不到升级包哈希即中止，绝不下发无校验的 OTA（新 Agent 也会以 400 拒收）
	                    if [ -z "$OTA_VERIFY_HASH" ]; then
	                        render_msg "$CHAT_ID" "$MSG_ID" $'❌ **OTA 已取消**：司令部无法从仓库拉取升级包 (core/install.sh) 计算完整性哈希。\n🔒 为防止节点在无校验状态下执行升级，本次指令未下发，请检查 Master 网络后重试。'
	                    elif [ -z "$NODE_DATA" ]; then
	                        render_msg "$CHAT_ID" "$MSG_ID" "⚠️ 您名下暂无开启 OTA 权限的已登记节点。"
	                    else
	                        OTA_REF_LINE="⚠️ 未能锁定提交（GitHub API 不可达或自建镜像），按分支地址拉取"
	                        [ -n "$OTA_REF" ] && OTA_REF_LINE="📌 锁定提交: \`${OTA_REF:0:12}\`"
	                        render_msg "$CHAT_ID" "$MSG_ID" "📢 **司令部指令下达：正在唤醒全舰队执行 OTA 升级...**"$'\n'"🔒 升级包指纹: \`${OTA_VERIFY_HASH}\`"$'\n'"${OTA_REF_LINE}"$'\n'"*(节点升级成功后会主动发回新的入库确认，请注意查收)*"
		                        # [P1-008] 批量 OTA 结果汇总：后台子 shell 的变量累加不可见，改用临时文件收集各节点回执
		                        OTA_RPT="/tmp/ota_report_$$.log"
		                        : > "$OTA_RPT"
		                        while IFS='|' read -r NNAME AIP APORT AFP; do
		                            [ -z "$NNAME" ] && continue
		                            # 后台并发下发，回执写入临时文件；$$ 作文件后缀防多批次交错，>> 追加防并发写坏
		                            ( RESP=$(call_agent "$AIP" "$APORT" "/trigger_ota" "$OTA_SUFFIX" "$AFP")
		                              if [[ "$RESP" == *"Action Accepted"* ]]; then
		                                  echo "OK|$NNAME" >> "$OTA_RPT"
		                              else
		                                  # 回执压成单行并剔除分隔符/Markdown/表单敏感字符，避免汇总时被拆成多条
		                                  echo "FAIL|$NNAME|$(printf '%s' "$RESP" | tr '\n\r|`&' '     ' | tr -s ' ' | cut -c 1-80)" >> "$OTA_RPT"
		                              fi ) &
		                            sleep 0.3
		                        done <<< "$NODE_DATA"
		                        wait
		                        # [P1-008] 汇总播报：成功 N 台 / 失败 M 台并列出失败节点
		                        OTA_OK_N=0; OTA_FAIL_N=0; OTA_FAIL_LIST=""
		                        while IFS='|' read -r ST NN RESP; do
		                            if [ "$ST" == "OK" ]; then
		                                OTA_OK_N=$((OTA_OK_N + 1))
		                            else
		                                OTA_FAIL_N=$((OTA_FAIL_N + 1))
		                                OTA_FAIL_LIST="${OTA_FAIL_LIST}"$'\n'"- \`${NN}\` (${RESP})"
		                            fi
		                        done < "$OTA_RPT"
		                        rm -f "$OTA_RPT"
		                        OTA_SUMMARY="📡 **全网 OTA 结果回执汇总**：成功 \`${OTA_OK_N}\` 台，失败 \`${OTA_FAIL_N}\` 台"
		                        if [ "$OTA_FAIL_N" -gt 0 ]; then
		                            OTA_HINT=""
		                            [[ "$OTA_FAIL_LIST" == *"Request Expired"* ]] && OTA_HINT=$'\n\n⏱️ `Request Expired` 表示节点与司令部时钟相差超过 60 秒，请在两端开启 NTP 时间同步后重试。'
		                            send_json_text "$CHAT_ID" "${OTA_SUMMARY}"$'\n'"❌ 失败节点:${OTA_FAIL_LIST}${OTA_HINT}"
		                        else
		                            send_json_text "$CHAT_ID" "${OTA_SUMMARY}"$'\n'"🎉 全舰队 OTA 已全部受理成功！"
		                        fi
		                    fi
                    ;;

                "master_ota_confirm")
                    # [安全漏洞 #106 修复] 拦截纯文本触发与未授权中枢自升级
                    if [ -z "$CB_ID" ] || [ "${ENABLE_MASTER_OTA:-false}" != "true" ]; then
                        send_msg "$CHAT_ID" "⛔ 安全拦截：非法特权执行环境或权限未开。"
                        continue
                    fi
                    CONFIRM_BTNS="[[{\"text\":\"🚨 确认重构司令部\",\"callback_data\":\"master_ota_execute\"}], [{\"text\":\"取消操作\",\"callback_data\":\"/start\"}]]"
                    WARNING_MSG=$'☢️ **【最高指令：中枢金蝉脱壳】**\n\n此操作将拉取最新源码并强行覆盖司令部核心进程。\n\n⚠️ **风险提示**：\n升级期间司令部将短暂失联（约3-5秒）。完成后会自动发送捷报。\n\n**是否确定执行司令部自我升级？**'
                    render_ui "$CHAT_ID" "$MSG_ID" "$WARNING_MSG" "$CONFIRM_BTNS"
                    ;;

                "master_ota_execute")
                    # [安全漏洞 #106 修复] 拦截纯文本触发与未授权中枢自升级
                    if [ -z "$CB_ID" ] || [ "${ENABLE_MASTER_OTA:-false}" != "true" ]; then
                        send_msg "$CHAT_ID" "⛔ 安全拦截：非法特权执行环境或权限未开。"
                        continue
                    fi
                    render_msg "$CHAT_ID" "$MSG_ID" "⏳ 正在下载重构图纸，司令部即将进入静默重启..."

                    # [P1-008] Master OTA 完整性校验：先下载到临时文件计算 SHA256
                    MASTER_OTA_TMP="/tmp/install_master.sh"
                    MASTER_OTA_HASH=""
                    curl -fsSL --connect-timeout 10 --retry 2 "${REPO_RAW_URL}/master/install_master.sh" -o "$MASTER_OTA_TMP" 2>/dev/null
                    if [ -s "$MASTER_OTA_TMP" ]; then
                        MASTER_OTA_HASH=$(sha256sum "$MASTER_OTA_TMP" | cut -d' ' -f1)
                        send_json_text "$CHAT_ID" "🔒 升级包指纹: \`${MASTER_OTA_HASH}\`" 2>/dev/null
                    fi
                    
                    # [OTA 防砖机制] 严格校验脚本语法完整性，防止传输中断导致司令部失联
                    if [ ! -s "$MASTER_OTA_TMP" ] || ! bash -n "$MASTER_OTA_TMP" >/dev/null 2>&1; then
                        render_msg "$CHAT_ID" "" "❌ OTA 传输受损：脚本下载不完整，已触发防砖熔断，升级取消！"
                        continue
                    fi
                    
                    chmod +x "$MASTER_OTA_TMP"
                    
                    if command -v systemd-run >/dev/null 2>&1; then
                        systemd-run --quiet --no-block /bin/bash -c "export SILENT_MASTER_OTA='true'; export OTA_CHAT_ID='$CHAT_ID'; bash $MASTER_OTA_TMP"
                    else
                        export SILENT_MASTER_OTA="true"
                        export OTA_CHAT_ID="$CHAT_ID"
                        nohup bash $MASTER_OTA_TMP >/dev/null 2>&1 & disown
                    fi
                    sleep 10
                    ;;

	                "all_reports")
	                    NODE_DATA=$(db_exec "SELECT node_name, agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID';")
	                    if [ -z "$NODE_DATA" ]; then
	                        render_msg "$CHAT_ID" "$MSG_ID" "⚠️ 您名下暂无已登记的节点。"
	                    else
	                        # [主控汇总] 并发拉取各节点数据，合成一条全局简报（单机详细战报仍可在节点控制台单独生成）
	                        render_msg "$CHAT_ID" "$MSG_ID" "📢 **正在收集全舰队数据，稍后汇总为一条简报...**"
	                        ( send_fleet_summary "$CHAT_ID" "即时简报" ) &
                    fi
                    ;;

	                "all_run")
	                    NODE_DATA=$(db_exec "SELECT node_name, agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID';")
	                    if [ -z "$NODE_DATA" ]; then
	                        render_msg "$CHAT_ID" "$MSG_ID" "⚠️ 您名下暂无已登记的节点。"
	                    else
	                        render_msg "$CHAT_ID" "$MSG_ID" "📢 **司令部指令下达：正在唤醒所有哨兵执行系统维护...**"
	                        echo "$NODE_DATA" | while IFS='|' read -r NNAME AIP APORT AFP; do
	                            call_agent "$AIP" "$APORT" "/trigger_run" "" "$AFP" > /dev/null &
                            sleep 0.2  
                        done
                    fi
                    ;;

                "/quality"|"/quality@"*)
                    TARGET_NODE=$(echo "$TEXT" | awk '{print $2}')
                    if [ -z "$TARGET_NODE" ]; then
                        render_msg "$CHAT_ID" "$MSG_ID" $'⚠️ 请指定目标节点。例如: `/quality HK-1`\n或通过雷达面板进行选择操作。'
                    else
                        TARGET_NODE=$(echo "$TARGET_NODE" | tr -cd 'a-zA-Z0-9_.-')
                        CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                        
	                        AGENT_INFO=$(db_exec "SELECT agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
	                        AGENT_IP=$(echo "$AGENT_INFO" | cut -d'|' -f1)
	                        AGENT_PORT=$(echo "$AGENT_INFO" | cut -d'|' -f2)
	                        AGENT_FP=$(echo "$AGENT_INFO" | cut -d'|' -f3)

	                        if [ -n "$AGENT_IP" ] && [ -n "$AGENT_PORT" ]; then
	                            render_msg "$CHAT_ID" "$MSG_ID" "⏳ 正在向 \`$TARGET_NODE\` ($AGENT_IP) 下发 [quality] 指令，请稍候..."
	                            
	                            RESPONSE=$(call_agent "$AGENT_IP" "$AGENT_PORT" "/trigger_quality" "" "$AGENT_FP")
                            
                            if [ "$RESPONSE" == "FAILED" ]; then
                                render_msg "$CHAT_ID" "" "❌ 指令下发超时或失败！请检查节点公网 IP 或防火墙端口 ($AGENT_PORT) 是否放行。"
                            elif [[ "$RESPONSE" == *"403"* ]]; then
                                render_msg "$CHAT_ID" "" "⚠️ **拒绝执行**：该节点未在本地开启此模块，请检查安装时的配置！"
                            else
                                render_msg "$CHAT_ID" "" "✅ 节点 \`$TARGET_NODE\` 回应: 🔍 深海声呐已投放！请等待异步战报回传。"
                            fi
                        else
                            render_msg "$CHAT_ID" "$MSG_ID" "❌ 数据库中未找到该节点的通讯地址。"
                        fi
                    fi
                    ;;

                "/trend"|"/trend@"*)
                    TARGET_NODE=$(echo "$TEXT" | awk '{print $2}')
                    if [ -z "$TARGET_NODE" ]; then
                        render_msg "$CHAT_ID" "$MSG_ID" $'⚠️ 请指定目标节点。例如: `/trend HK-1`\n或通过雷达面板进行选择操作。'
                    else
                        TARGET_NODE=$(echo "$TARGET_NODE" | tr -cd 'a-zA-Z0-9_.-')
                        CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                        
                        TREND_DATA=$(db_exec "SELECT datetime(check_time, 'localtime'), scam_score, goog_status, nf_status, gpt_status FROM ip_trend_log WHERE node_name='$TARGET_NODE' ORDER BY check_time DESC LIMIT 15;")
                        
                        if [ -z "$TREND_DATA" ]; then
                            render_msg "$CHAT_ID" "$MSG_ID" "⚠️ 节点 \`$TARGET_NODE\` 暂无历史体检档案。请先执行 /quality 投放声呐进行探测。"
                        else
                            TARGET_ALIAS=$(db_exec "SELECT IFNULL(node_alias, node_name) FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                            [ -z "$TARGET_ALIAS" ] && TARGET_ALIAS="$TARGET_NODE"

                            TEXT_RES="📈 *[${TARGET_ALIAS}] 历史态势感知 (近15次)*"$'\n\n'
                            TEXT_RES+="时间(本地)  | 风险 | 谷歌 | NF | GPT"$'\n'
                            TEXT_RES+="-----------------------------------------"$'\n'
                            
                            while IFS='|' read -r c_time score goog nf gpt; do
                                [ -z "$score" ] && score="0"
                                [ -z "$goog" ] && goog="未知"
                                [ -z "$nf" ] && nf="未知"
                                [ -z "$gpt" ] && gpt="未知"
                                
                                short_time=$(echo "$c_time" | cut -c 6-16)
                                
                                if [ "$score" -le 20 ]; then SCORE_EMJ="🟢"
                                elif [ "$score" -le 60 ]; then SCORE_EMJ="🟡"
                                else SCORE_EMJ="🔴"
                                fi
                                
                                TEXT_RES+="\`${short_time}\` | ${SCORE_EMJ}\`${score}\` | \`${goog}\` | \`${nf}\` | \`${gpt}\`"$'\n'
                            done <<< "$TREND_DATA"
                            TEXT_RES+=$'\n'"_💡 提示：🔴风险分 >60 极易触发网页验证码拦截；谷歌显示 CN 即为高危送中。_"
                            
                            BTNS="[[{\"text\":\"⚙️ 调出该节点控制台\",\"callback_data\":\"manage:$TARGET_NODE\"}]]"
                            render_ui "$CHAT_ID" "$MSG_ID" "$TEXT_RES" "$BTNS"
                        fi
                    fi
                    ;;

                "list_nodes")
                    REGION_DATA=$(db_exec "SELECT region, COUNT(*) FROM nodes WHERE chat_id='$CHAT_ID' GROUP BY region;")
                    if [ -z "$REGION_DATA" ]; then
                        render_msg "$CHAT_ID" "$MSG_ID" "⚠️ 您名下暂无已登记的节点，请先在边缘机执行部署。"
                    else
                        BTNS="["
                        while IFS='|' read -r REGION_NAME NODE_COUNT; do
                            [ -z "$REGION_NAME" ] && REGION_NAME="UNKNOWN"
                        FLAG=$(get_flag "$REGION_NAME")
                        BTNS="$BTNS[{\"text\":\"$FLAG $REGION_NAME ($NODE_COUNT 台已登记)\",\"callback_data\":\"region:$REGION_NAME\"}],"
                        done <<< "$REGION_DATA"
                        BTNS="$BTNS[{\"text\":\"🏠 回到司令部\",\"callback_data\":\"/start\"}]]"
                        render_ui "$CHAT_ID" "$MSG_ID" $'🌍 **全视界战略雷达**\n已为您聚合当前舰队的部署大区，请选择要检阅的战区：' "$BTNS"
                    fi
                    ;;

                region:*)
                    TARGET_REGION=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9')
                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                    
                    NODE_LIST=$(db_exec "SELECT node_name, IFNULL(node_alias, node_name) FROM nodes WHERE chat_id='$CHAT_ID' AND region='$TARGET_REGION';")
                    if [ -z "$NODE_LIST" ]; then
                        render_msg "$CHAT_ID" "$MSG_ID" "⚠️ 该战区下暂无已登记的节点。"
                    else
                        BTNS="["
                        COL=0
                        ROW_STR="["
                        while IFS='|' read -r N_NAME N_ALIAS; do
                            [ -z "$N_NAME" ] && continue
                            SAFE_ALIAS=$(printf '%s' "$N_ALIAS" | tr -d '"\\')
                            ROW_STR="$ROW_STR{\"text\":\"🖥️ $SAFE_ALIAS\",\"callback_data\":\"manage:$N_NAME\"},"
                            COL=$((COL+1))
                            if [ $COL -eq 2 ]; then
                                ROW_STR="${ROW_STR%,}]"
                                BTNS="$BTNS$ROW_STR,"
                                COL=0
                                ROW_STR="["
                            fi
                        done <<< "$NODE_LIST"
                        if [ $COL -eq 1 ]; then
                            ROW_STR="${ROW_STR%,}]"
                            BTNS="$BTNS$ROW_STR,"
                        fi
                        BTNS="$BTNS[{\"text\":\"⬅️ 返回战区地图\",\"callback_data\":\"list_nodes\"}, {\"text\":\"🏠 回到司令部\",\"callback_data\":\"/start\"}]]"
                        render_ui "$CHAT_ID" "$MSG_ID" "📍 **[$TARGET_REGION] 战区哨兵矩阵**"$'\n'"请锁定要执行战术动作的具体目标：" "$BTNS"
                    fi
                    ;;

                manage:*)
                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
                    TARGET_ALIAS=$(db_exec "SELECT IFNULL(node_alias, node_name) FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                    [ -z "$TARGET_ALIAS" ] && TARGET_ALIAS="$TARGET_NODE"
                    
                    TOGGLE_INFO=$(db_exec "SELECT enable_google, enable_trust, enable_ota, agent_ip, IFNULL(last_seen, '未知') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                    ST_GOOGLE=$(echo "$TOGGLE_INFO" | cut -d'|' -f1)
                    ST_TRUST=$(echo "$TOGGLE_INFO" | cut -d'|' -f2)
                    ST_OTA=$(echo "$TOGGLE_INFO" | cut -d'|' -f3)
                    A_IP=$(echo "$TOGGLE_INFO" | cut -d'|' -f4)
                    LAST_SEEN=$(echo "$TOGGLE_INFO" | cut -d'|' -f5)
                    
                    [ "$ST_GOOGLE" == "true" ] && BTN_G="🟢 Google巡逻: 已开" && ACT_G="false" || { BTN_G="🔴 Google巡逻: 已停"; ACT_G="true"; }
                    [ "$ST_TRUST" == "true" ] && BTN_T="🟢 信用净化: 已开" && ACT_T="false" || { BTN_T="🔴 信用净化: 已停"; ACT_T="true"; }

                    BTN_ACTION="[{\"text\":\"📍 触发 Google 纠偏\",\"callback_data\":\"google:$TARGET_NODE\"}, {\"text\":\"🛡️ 触发信用净化\",\"callback_data\":\"trust:$TARGET_NODE\"}], [{\"text\":\"🔍 投放深海声呐 (查IP质量)\",\"callback_data\":\"quality:$TARGET_NODE\"}, {\"text\":\"📈 查看 IP 污染趋势图\",\"callback_data\":\"trend:$TARGET_NODE\"}], [{\"text\":\"📜 提取终端实时日志\",\"callback_data\":\"log:$TARGET_NODE\"}, {\"text\":\"📊 生成单机战报\",\"callback_data\":\"report:$TARGET_NODE\"}]"
                    BTN_TOGGLE="[{\"text\":\"$BTN_G\",\"callback_data\":\"toggle:google:$TARGET_NODE:$ACT_G\"}, {\"text\":\"$BTN_T\",\"callback_data\":\"toggle:trust:$TARGET_NODE:$ACT_T\"}]"

                    if [ "$IS_OFFICIAL_GATEWAY" != "true" ] && [ "$ST_OTA" == "true" ]; then
                        BTN_CONFIG="[{\"text\":\"✏️ 更改终端展示代号\",\"callback_data\":\"rename:$TARGET_NODE\"}, {\"text\":\"🆙 OTA 静默升级\",\"callback_data\":\"ota_confirm:$TARGET_NODE\"}]"
                    else
                        BTN_CONFIG="[{\"text\":\"✏️ 更改终端展示代号\",\"callback_data\":\"rename:$TARGET_NODE\"}]"
                    fi
                    
                    # 变更 callback_data 由 del 变为 del_confirm
                    BTN_DANGER="[{\"text\":\"🗑️ 从中枢销毁该档案\",\"callback_data\":\"del_confirm:$TARGET_NODE\"}, {\"text\":\"⬅️ 返回战区列表\",\"callback_data\":\"list_nodes\"}]"

                    BTNS="[$BTN_ACTION, $BTN_TOGGLE, $(ipmode_button_row "$TARGET_NODE"), $BTN_CONFIG, $BTN_DANGER]"
                    TEXT_MSG="⚙️ **目标锁定**: \`$TARGET_ALIAS\`"$'\n'"(底层标识: \`$TARGET_NODE\`)"$'\n'"🌐 IP 坐标: \`$A_IP\`"$'\n'"🕒 档案登记时间: \`$LAST_SEEN\`"$'\n\n'"请下达精确控制指令："

                    render_ui "$CHAT_ID" "$MSG_ID" "$TEXT_MSG" "$BTNS"
                    ;;

                ipmode_menu:*)
                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
                    BTNS="[[{\"text\":\"IPv4\",\"callback_data\":\"ipmode:$TARGET_NODE:4\"}, {\"text\":\"IPv6\",\"callback_data\":\"ipmode:$TARGET_NODE:6\"}, {\"text\":\"双栈轮流\",\"callback_data\":\"ipmode:$TARGET_NODE:dual\"}], [{\"text\":\"⬅️ 返回节点控制台\",\"callback_data\":\"manage:$TARGET_NODE\"}]]"
                    TEXT_MSG="🌐 **选择养护的出口 IP**: \`$TARGET_NODE\`"$'\n\n'"• IPv4 / IPv6：只养护该地址"$'\n'"• 双栈轮流：每轮巡逻交替养护 v4 与 v6（总请求量不变）"$'\n\n'"Google 对 v4 与 v6 分别定位：代理访问 Google 走哪个地址族，就要养护哪个。节点会自动探测出口，拒绝 WARP / 隧道等虚拟网卡。"
                    render_ui "$CHAT_ID" "$MSG_ID" "$TEXT_MSG" "$BTNS"
                    ;;

                ipmode:*)
                    IFS=':' read -r _ TARGET_NODE TARGET_MODE <<< "$TEXT"
                    TARGET_NODE=$(echo "$TARGET_NODE" | tr -cd 'a-zA-Z0-9_.-')
                    case "$TARGET_MODE" in
                        4|6|dual) ;;
                        *) render_msg "$CHAT_ID" "$MSG_ID" "⛔ 无效的养护模式。"; continue ;;
                    esac
                    AGENT_INFO=$(db_exec "SELECT agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                    AGENT_IP=$(echo "$AGENT_INFO" | cut -d'|' -f1)
                    AGENT_PORT=$(echo "$AGENT_INFO" | cut -d'|' -f2)
                    AGENT_FP=$(echo "$AGENT_INFO" | cut -d'|' -f3)
                    if [ -z "$AGENT_IP" ] || [ -z "$AGENT_PORT" ]; then
                        render_msg "$CHAT_ID" "$MSG_ID" "❌ 数据库中未找到该节点的通讯地址。"
                        continue
                    fi
                    render_msg "$CHAT_ID" "$MSG_ID" "⏳ 正在让 \`$TARGET_NODE\` 探测出口并切换养护模式..."
                    RESPONSE=$(call_agent "$AGENT_IP" "$AGENT_PORT" "/trigger_ipmode" "&mode=${TARGET_MODE}" "$AGENT_FP")
                    # 剔除反引号避免破坏 Markdown 行内代码；JSON 转义由 jq -cn 全权负责
                    RESP_CLEAN=$(printf '%s' "$RESPONSE" | head -n 1 | tr -d '`')
                    if [[ "$RESPONSE" == *"Action Accepted"* ]]; then
                        db_exec "UPDATE nodes SET maint_family='$TARGET_MODE' WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE';"
                        DETECTED="${RESP_CLEAN#*; }"
                        DETECTED="${DETECTED//; /$'\n'}"
                        RESULT="✅ **养护模式已切换**: \`$TARGET_NODE\` → $( [ "$TARGET_MODE" = "dual" ] && echo "双栈轮流" || echo "IPv$TARGET_MODE" )"$'\n\n'"探测到的出口:"$'\n'"${DETECTED}"$'\n\n'"下一轮巡逻起生效。"
                    elif [[ "$RESPONSE" == *"400 Bad Request"* ]]; then
                        RESULT="❌ **切换被节点拒绝**: ${RESP_CLEAN#400 Bad Request: }"
                    elif [ "$RESPONSE" == "FAILED" ]; then
                        RESULT="❌ 节点无响应：可能离线，或版本过旧不支持该功能（请先 OTA 升级）。"
                    else
                        RESULT="⚠️ 回执异常：\`${RESP_CLEAN:0:80}\`"
                    fi
                    BTNS="[[{\"text\":\"⬅️ 返回节点控制台\",\"callback_data\":\"manage:$TARGET_NODE\"}]]"
                    render_ui "$CHAT_ID" "" "$RESULT" "$BTNS"
                    ;;

                toggle:*)
                    IFS=':' read -r CMD MOD_NAME TARGET_NODE TARGET_STATE <<< "$TEXT"
                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                    
                    # [安全漏洞 #105 修复] 强制白名单校验防 SQL 注入（含 TARGET_NODE 字符集与严格 true|false）
                    if [[ ! "$MOD_NAME" =~ ^(google|trust)$ ]] || [[ ! "$TARGET_STATE" =~ ^(true|false)$ ]] || [[ ! "$TARGET_NODE" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
                        render_msg "$CHAT_ID" "$MSG_ID" "⛔ 安全拦截：控制参数不合法！"
                        continue
                    fi

                    VALID_OWNER=$(db_exec "SELECT 1 FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                    if [ "$VALID_OWNER" != "1" ]; then
                        continue
                    fi
                    
	                    AGENT_INFO=$(db_exec "SELECT agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
	                    AGENT_IP=$(echo "$AGENT_INFO" | cut -d'|' -f1)
	                    AGENT_PORT=$(echo "$AGENT_INFO" | cut -d'|' -f2)
	                    AGENT_FP=$(echo "$AGENT_INFO" | cut -d'|' -f3)
	                    
	                    if [ -n "$AGENT_IP" ] && [ -n "$AGENT_PORT" ]; then
	                        RESPONSE=$(call_agent "$AGENT_IP" "$AGENT_PORT" "/trigger_toggle" "&mod=${MOD_NAME}&state=${TARGET_STATE}" "$AGENT_FP")
                        
                        if [[ "$RESPONSE" == *"Action Accepted"* ]]; then
                            db_exec "UPDATE nodes SET enable_${MOD_NAME}='$TARGET_STATE' WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE';"
                            
                            TOGGLE_INFO=$(db_exec "SELECT enable_google, enable_trust, enable_ota, agent_ip, IFNULL(last_seen, '未知') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                            ST_GOOGLE=$(echo "$TOGGLE_INFO" | cut -d'|' -f1)
                            ST_TRUST=$(echo "$TOGGLE_INFO" | cut -d'|' -f2)
                            ST_OTA=$(echo "$TOGGLE_INFO" | cut -d'|' -f3)
                            A_IP=$(echo "$TOGGLE_INFO" | cut -d'|' -f4)
                            LAST_SEEN=$(echo "$TOGGLE_INFO" | cut -d'|' -f5)

                            [ "$ST_GOOGLE" == "true" ] && BTN_G="🟢 Google巡逻: 已开" && ACT_G="false" || { BTN_G="🔴 Google巡逻: 已停"; ACT_G="true"; }
                            [ "$ST_TRUST" == "true" ] && BTN_T="🟢 信用净化: 已开" && ACT_T="false" || { BTN_T="🔴 信用净化: 已停"; ACT_T="true"; }

                            BTN_ACTION="[{\"text\":\"📍 触发 Google 纠偏\",\"callback_data\":\"google:$TARGET_NODE\"}, {\"text\":\"🛡️ 触发信用净化\",\"callback_data\":\"trust:$TARGET_NODE\"}], [{\"text\":\"🔍 投放深海声呐 (查IP质量)\",\"callback_data\":\"quality:$TARGET_NODE\"}, {\"text\":\"📈 查看 IP 污染趋势图\",\"callback_data\":\"trend:$TARGET_NODE\"}], [{\"text\":\"📜 提取终端实时日志\",\"callback_data\":\"log:$TARGET_NODE\"}, {\"text\":\"📊 生成单机战报\",\"callback_data\":\"report:$TARGET_NODE\"}]"
                            BTN_TOGGLE="[{\"text\":\"$BTN_G\",\"callback_data\":\"toggle:google:$TARGET_NODE:$ACT_G\"}, {\"text\":\"$BTN_T\",\"callback_data\":\"toggle:trust:$TARGET_NODE:$ACT_T\"}]"
                            
                            if [ "$IS_OFFICIAL_GATEWAY" != "true" ] && [ "$ST_OTA" == "true" ]; then
                                BTN_CONFIG="[{\"text\":\"✏️ 更改终端展示代号\",\"callback_data\":\"rename:$TARGET_NODE\"}, {\"text\":\"🆙 OTA 静默升级\",\"callback_data\":\"ota_confirm:$TARGET_NODE\"}]"
                            else
                                BTN_CONFIG="[{\"text\":\"✏️ 更改终端展示代号\",\"callback_data\":\"rename:$TARGET_NODE\"}]"
                            fi
                            BTN_DANGER="[{\"text\":\"🗑️ 从中枢销毁该档案\",\"callback_data\":\"del_confirm:$TARGET_NODE\"}, {\"text\":\"⬅️ 返回战区列表\",\"callback_data\":\"list_nodes\"}]"

                            BTNS="[$BTN_ACTION, $BTN_TOGGLE, $(ipmode_button_row "$TARGET_NODE"), $BTN_CONFIG, $BTN_DANGER]"
                            TARGET_ALIAS=$(db_exec "SELECT IFNULL(node_alias, node_name) FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                            
                            TEXT_MSG="⚙️ **目标锁定**: \`$TARGET_ALIAS\`"$'\n'"(底层标识: \`$TARGET_NODE\`)"$'\n'"🌐 IP 坐标: \`$A_IP\`"$'\n'"🕒 档案登记时间: \`$LAST_SEEN\`"$'\n\n'"✅ **执行成功**: 模块 [$MOD_NAME] 状态已切换为 $TARGET_STATE！"
                            render_ui "$CHAT_ID" "$MSG_ID" "$TEXT_MSG" "$BTNS"
                        else
                            render_msg "$CHAT_ID" "$MSG_ID" "❌ 指令下发失败，安全策略禁止降级重试。"
                        fi
                    fi
                    ;;

                del_confirm:*)
                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
                    TARGET_ALIAS=$(db_exec "SELECT IFNULL(node_alias, node_name) FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                    [ -z "$TARGET_ALIAS" ] && TARGET_ALIAS="$TARGET_NODE"
                    
                    CONFIRM_BTNS="[[{\"text\":\"🚨 确定永久销毁该档案\",\"callback_data\":\"del_execute:$TARGET_NODE\"}], [{\"text\":\"取消操作\",\"callback_data\":\"manage:$TARGET_NODE\"}]]"
                    WARNING_MSG="☢️ **【高危操作：销毁节点档案】**"$'\n\n'"您即将从司令部彻底抹除节点 \`$TARGET_ALIAS\` 的追踪数据。"$'\n\n'"⚠️ **风险提示**："$'\n'"1. 中枢数据库将永久丢失该节点的存活记录与 IP 污染体检趋势历史。"$'\n'"2. 若边缘节点的 Agent 进程仍在运行，其下一次发送探测报告时将因未注册被司令部抛弃。"$'\n\n'"**是否确定执行销毁动作？**"
                    
                    render_ui "$CHAT_ID" "$MSG_ID" "$WARNING_MSG" "$CONFIRM_BTNS"
                    ;;

                del_execute:*)
                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                    
                    # [验权防御] 防止通过伪造回调接口越权摧毁他人节点档案
                    VALID_OWNER=$(db_exec "SELECT 1 FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                    
                    if [ "$VALID_OWNER" == "1" ]; then
                        db_exec "DELETE FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE';"
                        db_exec "DELETE FROM ip_trend_log WHERE node_name='$TARGET_NODE';"
                        
                        # 清理旧确认面板并保留永久销毁回执，随后在最底部重绘刷新后的雷达面板
                        clear_ui_message "$CHAT_ID" "$MSG_ID"
                        DEL_UI_FILE=$(last_ui_file "$CHAT_ID") || DEL_UI_FILE=""
                        if [ -n "$DEL_UI_FILE" ] && [ -f "$DEL_UI_FILE" ]; then
                            DEL_PREV_UI=$(cat "$DEL_UI_FILE" 2>/dev/null | tr -cd '0-9')
                            [ -n "$DEL_PREV_UI" ] && [ "$DEL_PREV_UI" != "$MSG_ID" ] && clear_ui_message "$CHAT_ID" "$DEL_PREV_UI"
                            rm -f "$DEL_UI_FILE"
                        fi
                        send_json_text "$CHAT_ID" "🗑️ 节点 \`$TARGET_NODE\` 的档案及历史污染趋势已从司令部彻底销毁！"
                    else
                        render_msg "$CHAT_ID" "$MSG_ID" "⛔ **安全拦截**：销毁失败。目标节点不存在或您无权越权操作！"
                        continue
                    fi
                    
                    # 销毁后重新加载战区级雷达矩阵
                    REGION_DATA=$(db_exec "SELECT region, COUNT(*) FROM nodes WHERE chat_id='$CHAT_ID' GROUP BY region;")
                    if [ -z "$REGION_DATA" ]; then
                        send_json_text "$CHAT_ID" "⚠️ 当前司令部已无任何节点挂载。"
                    else
                        BTNS="["
                        while IFS='|' read -r REGION_NAME NODE_COUNT; do
                            [ -z "$REGION_NAME" ] && REGION_NAME="UNKNOWN"
                            FLAG=$(get_flag "$REGION_NAME")
                            BTNS="$BTNS[{\"text\":\"$FLAG $REGION_NAME ($NODE_COUNT 台已登记)\",\"callback_data\":\"region:$REGION_NAME\"}],"
                        done <<< "$REGION_DATA"
                        BTNS="$BTNS[{\"text\":\"🏠 回到司令部\",\"callback_data\":\"/start\"}]]"
                        render_ui "$CHAT_ID" "" "🌍 刷新后的全视界雷达：" "$BTNS"
                    fi
                    ;;

                rename:*)
                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                    clear_ui_message "$CHAT_ID" "$MSG_ID"
                    RENAME_PROMPT=$(jq -cn --arg cid "$CHAT_ID" --arg txt "✏️ 请回复本消息以重命名节点:"$'\n'"\`${TARGET_NODE}\`"$'\n'"(仅限中英文、数字，最长20字符)" \
                        '{chat_id: $cid, text: $txt, parse_mode: "Markdown", reply_markup: {force_reply: true}}')
                    curl -s --connect-timeout 5 -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
                        -H "Content-Type: application/json" -d "$RENAME_PROMPT" > /dev/null
                    ;;

                do_rename:*)
                    IFS=':' read -r CMD TARGET_NODE NEW_ALIAS <<< "$TEXT"
                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')

		                    AGENT_INFO=$(db_exec "SELECT agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
		                    AGENT_IP=$(echo "$AGENT_INFO" | cut -d'|' -f1)
		                    AGENT_PORT=$(echo "$AGENT_INFO" | cut -d'|' -f2)
		                    AGENT_FP=$(echo "$AGENT_INFO" | cut -d'|' -f3)

		                    if [ -n "$AGENT_IP" ] && [ -n "$AGENT_PORT" ]; then
		                        render_msg "$CHAT_ID" "$MSG_ID" "⏳ 正在向 \`$TARGET_NODE\` 下发重命名指令，正在建立加密隧道..."

		                        # [防线穿越] 借由 Base64 编码对下发特征进行混淆与防篡改护甲加持
		                        ALIAS_B64=$(echo -n "$NEW_ALIAS" | base64 | tr -d '\n' | tr '+/' '-_')
		                        RESPONSE=$(call_agent "$AGENT_IP" "$AGENT_PORT" "/trigger_rename" "&b64=${ALIAS_B64}" "$AGENT_FP")
                        
                        if [ "$RESPONSE" == "FAILED" ]; then
                            render_msg "$CHAT_ID" "" "❌ 指令下发超时！为防范劫持风险，已终止请求。"
                        elif [[ "$RESPONSE" == *"Action Accepted"* ]]; then
                            db_exec "UPDATE nodes SET node_alias='$NEW_ALIAS' WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE';"
                            render_msg "$CHAT_ID" "" "✅ 通讯成功！节点别名已下发: \`$NEW_ALIAS\`"$'\n'"*(司令部档案已自动刷新，雷达面板已同步)*"
                        else
                            render_msg "$CHAT_ID" "" "⚠️ 节点拒绝了请求，请确保 Agent 已更新至 v3.5.2"$'\n'"(回传信息: \`${RESPONSE}\`)"
                        fi
                    else
                        render_msg "$CHAT_ID" "$MSG_ID" "❌ 数据库中未找到该节点的通讯地址。"
                    fi
                    ;;

                ota_confirm:*)
                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
                    CONFIRM_BTNS="[[{\"text\":\"🚨 确认执行远程升级\",\"callback_data\":\"ota_execute:$TARGET_NODE\"}], [{\"text\":\"取消\",\"callback_data\":\"manage:$TARGET_NODE\"}]]"
                    render_ui "$CHAT_ID" "$MSG_ID" "☢️ **操作确认**：即将向 \`$TARGET_NODE\` 下发 OTA 热更新指令。"$'\n'"节点更新完成后会自动发送包含新版本号的注册回执，确定执行？" "$CONFIRM_BTNS"
                    ;;

		                ota_execute:*)
		                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
		                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
		                    
		                    prepare_ota_package
		                    
		                    AGENT_INFO=$(db_exec "SELECT agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
		                    AGENT_IP=$(echo "$AGENT_INFO" | cut -d'|' -f1)
		                    AGENT_PORT=$(echo "$AGENT_INFO" | cut -d'|' -f2)
		                    AGENT_FP=$(echo "$AGENT_INFO" | cut -d'|' -f3)
	
		                    # [安全] 哈希为必填项：拿不到升级包哈希即中止，绝不下发无校验的 OTA
		                    if [ -z "$OTA_VERIFY_HASH" ]; then
		                        render_msg "$CHAT_ID" "$MSG_ID" $'❌ **OTA 已取消**：司令部无法从仓库拉取升级包 (core/install.sh) 计算完整性哈希。\n🔒 为防止节点在无校验状态下执行升级，本次指令未下发，请检查 Master 网络后重试。'
		                    # [修正点] 必须保留这层外壳判断
		                    elif [ -n "$AGENT_IP" ] && [ -n "$AGENT_PORT" ]; then
		                        render_msg "$CHAT_ID" "$MSG_ID" "⏳ 正在向 \`$TARGET_NODE\` 发送 OTA 触发报文..."
		                        
		                        RESPONSE=$(call_agent "$AGENT_IP" "$AGENT_PORT" "/trigger_ota" "$OTA_SUFFIX" "$AGENT_FP")
	                        
	                        # [P1-008] OTA 回执分级：区分 200 接受 / 400 哈希拒绝 / 403 策略拒绝 / FAILED 不可达
	                        if [[ "$RESPONSE" == *"Action Accepted"* ]]; then
	                            TEXT_RES="✅ OTA 触发成功！节点正在后台执行拉取重构..."
	                        elif [[ "$RESPONSE" == *"400"* ]] || [[ "$RESPONSE" == *"Invalid sha256"* ]]; then
	                            TEXT_RES="❌ OTA 指令被拒绝：哈希格式无效或完整性校验失败"
	                        elif [[ "$RESPONSE" == *"Request Expired"* ]]; then
	                            TEXT_RES="❌ 节点与司令部时钟相差超过 60 秒，指令被视为过期。请在两端开启 NTP 时间同步后重试。"
	                        elif [ "$RESPONSE" == "FAILED" ]; then
	                            TEXT_RES="❌ OTA 指令下发失败（节点不可达）"
	                        elif [[ "$RESPONSE" == *"403"* ]]; then
	                            TEXT_RES="❌ OTA 被节点本地策略拒绝"
	                        else
	                            TEXT_RES="⚠️ OTA 回执异常，节点响应：\`${RESPONSE}\`"
	                        fi
	                        
	                        render_msg "$CHAT_ID" "" "$TEXT_RES"
	                    else
	                        render_msg "$CHAT_ID" "$MSG_ID" "❌ 数据库中未找到该节点的通讯地址。"
	                    fi
	                    ;;

	                google:*|trust:*|run:*|report:*|log:*|quality:*)
	                    ACTION_TYPE=$(echo "$TEXT" | cut -d':' -f1)
	                    TARGET_NODE=$(echo "$TEXT" | cut -d':' -f2 | tr -cd 'a-zA-Z0-9_.-')
	                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
	                    
	                    AGENT_INFO=$(db_exec "SELECT agent_ip, agent_port, IFNULL(cert_fp, '') FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
	                    AGENT_IP=$(echo "$AGENT_INFO" | cut -d'|' -f1)
	                    AGENT_PORT=$(echo "$AGENT_INFO" | cut -d'|' -f2)
	                    AGENT_FP=$(echo "$AGENT_INFO" | cut -d'|' -f3)

	                    # [修正点] 必须保留这层外壳判断
	                    if [ -n "$AGENT_IP" ] && [ -n "$AGENT_PORT" ]; then
	                        render_msg "$CHAT_ID" "$MSG_ID" "⏳ 正在向 \`$TARGET_NODE\` ($AGENT_IP) 下发 [$ACTION_TYPE] 指令，请稍候..."
	                        
	                        RESPONSE=$(call_agent "$AGENT_IP" "$AGENT_PORT" "/trigger_${ACTION_TYPE}" "" "$AGENT_FP")
                        
                        if [ "$RESPONSE" == "FAILED" ]; then
                            TEXT_RES="❌ 指令下发超时或失败！为保护链路安全，已终止通信 (严禁降级为 HTTP)。"
                        elif [[ "$RESPONSE" == *"403"* ]]; then
                            TEXT_RES="⚠️ **拒绝执行**：该节点未在本地开启此模块，请检查安装时的配置！"
                        else
                            if [ "$ACTION_TYPE" == "google" ] || [ "$ACTION_TYPE" == "run" ]; then 
                                TEXT_RES="✅ 节点 \`$TARGET_NODE\` 回应: 📍 Google 纠偏程序启动。"
                            elif [ "$ACTION_TYPE" == "trust" ]; then 
                                TEXT_RES="✅ 节点 \`$TARGET_NODE\` 回应: 🛡️ IP 信用净化程序启动。"
                            elif [ "$ACTION_TYPE" == "quality" ]; then 
                                TEXT_RES="✅ 节点 \`$TARGET_NODE\` 回应: 🔍 深海声呐已投放！请等待异步战报回传。"
                            elif [ "$ACTION_TYPE" == "log" ]; then 
                                TEXT_RES="✅ 节点 \`$TARGET_NODE\` 正在抓取日志..."
                            else 
                                TEXT_RES="✅ 节点 \`$TARGET_NODE\` 接收指令: $ACTION_TYPE"
                            fi
                        fi
                        
                        render_msg "$CHAT_ID" "" "$TEXT_RES"
                    else
                        render_msg "$CHAT_ID" "$MSG_ID" "❌ 数据库中未找到该节点的通讯地址。"
                    fi
                    ;;


                trend:*)
                    # [态势感知面板] 提取近 15 次的历史追踪记录
                    TARGET_NODE=$(echo "${TEXT#*:}" | tr -cd 'a-zA-Z0-9_.-')
                    CHAT_ID=$(echo "$CHAT_ID" | tr -cd '0-9-')
                    
                    TREND_DATA=$(db_exec "SELECT datetime(check_time, 'localtime'), scam_score, goog_status, nf_status, gpt_status FROM ip_trend_log WHERE node_name='$TARGET_NODE' ORDER BY check_time DESC LIMIT 15;")
                    
                    if [ -z "$TREND_DATA" ]; then
                        TEXT_RES="⚠️ 节点 \`$TARGET_NODE\` 暂无历史体检档案。请先执行 [🔍 投放深海声呐] 进行探测。"
                    else
                        TARGET_ALIAS=$(db_exec "SELECT IFNULL(node_alias, node_name) FROM nodes WHERE chat_id='$CHAT_ID' AND node_name='$TARGET_NODE' LIMIT 1;")
                        [ -z "$TARGET_ALIAS" ] && TARGET_ALIAS="$TARGET_NODE"

                        TEXT_RES="📈 *[${TARGET_ALIAS}] 历史态势感知 (近15次)*"$'\n\n'
                        TEXT_RES+="时间(本地)  | 风险 | 谷歌 | NF | GPT"$'\n'
                        TEXT_RES+="-----------------------------------------"$'\n'
                        
                        while IFS='|' read -r c_time score goog nf gpt; do
                            [ -z "$score" ] && score="0"
                            [ -z "$goog" ] && goog="未知"
                            [ -z "$nf" ] && nf="未知"
                            [ -z "$gpt" ] && gpt="未知"
                            
                            short_time=$(echo "$c_time" | cut -c 6-16)
                            
                            if [ "$score" -le 20 ]; then SCORE_EMJ="🟢"
                            elif [ "$score" -le 60 ]; then SCORE_EMJ="🟡"
                            else SCORE_EMJ="🔴"
                            fi
                            
                            TEXT_RES+="\`${short_time}\` | ${SCORE_EMJ}\`${score}\` | \`${goog}\` | \`${nf}\` | \`${gpt}\`"$'\n'
                        done <<< "$TREND_DATA"
                        TEXT_RES+=$'\n'"_💡 提示：🔴风险分 >60 极易触发网页验证码拦截；谷歌显示 CN 即为高危送中。_"
                    fi
                    
                    BTNS="[[{\"text\":\"⚙️ 调出该节点控制台\",\"callback_data\":\"manage:$TARGET_NODE\"}]]"
                    render_ui "$CHAT_ID" "$MSG_ID" "$TEXT_RES" "$BTNS"
                    ;;
                    
            esac
        done
    fi
    sleep 1
done