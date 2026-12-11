#!/usr/bin/env bash
set -euo pipefail
export PYTHONIOENCODING=utf-8
export PYTHONUTF8=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MASTER_SCRIPT="$SCRIPT_DIR/../master/tg_master.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

assert_eq() {
  local label="$1"
  local expected="$2"
  local actual="$3"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL [$label]" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
}

# 定位可用的 Python 解释器（用于校验 JSON 载荷，及在无 jq 的 Windows Git Bash 中提供等价 jq 垫片）
resolve_python_bin() {
  local cand resolved=""
  # 1) 优先使用外部显式传入的 PYTHON_BIN
  if [ -n "${PYTHON_BIN:-}" ]; then
    if resolved="$(command -v "$PYTHON_BIN" 2>/dev/null)" && "$resolved" -c "import json" >/dev/null 2>&1; then
      printf '%s\n' "$resolved"
      return 0
    fi
  fi
  # 2) 探测 PATH 中的 python3 / python（自动跳过无实际解释器的 Store 占位）
  for cand in python3 python; do
    if resolved="$(command -v "$cand" 2>/dev/null)" && "$resolved" -c "import json" >/dev/null 2>&1; then
      printf '%s\n' "$resolved"
      return 0
    fi
  done
  # 3) 探测 Windows Python Launcher (py -3) 并解析真实可执行路径
  if command -v py >/dev/null 2>&1; then
    if resolved="$(py -3 -c "import json, sys; print(sys.executable)" 2>/dev/null)" && [ -n "$resolved" ]; then
      resolved="${resolved//$'\r'/}"
      if command -v cygpath >/dev/null 2>&1; then
        resolved="$(cygpath -u "$resolved")"
      fi
      if "$resolved" -c "import json" >/dev/null 2>&1; then
        printf '%s\n' "$resolved"
        return 0
      fi
    fi
  fi
  # 4) 扫描通用环境变量下的 Python 安装目录（不含任何个人用户名路径）
  local base_dirs=()
  local dir
  if [ -n "${LOCALAPPDATA:-}" ]; then
    dir="$LOCALAPPDATA"
    if command -v cygpath >/dev/null 2>&1; then
      dir="$(cygpath -u "$dir")"
    fi
    base_dirs+=("$dir/Programs/Python")
  fi
  if [ -n "${ProgramFiles:-}" ]; then
    dir="$ProgramFiles"
    if command -v cygpath >/dev/null 2>&1; then
      dir="$(cygpath -u "$dir")"
    fi
    base_dirs+=("$dir")
  fi
  if [ "${#base_dirs[@]}" -gt 0 ]; then
    for dir in "${base_dirs[@]}"; do
      [ -d "$dir" ] || continue
      for cand in "$dir"/Python*/python.exe; do
        if [ -x "$cand" ] && "$cand" -c "import json" >/dev/null 2>&1; then
          printf '%s\n' "$cand"
          return 0
        fi
      done
    done
  fi
  return 1
}

PYTHON_BIN="$(resolve_python_bin || true)"
if [ -z "$PYTHON_BIN" ]; then
  echo "FAIL: python with json module is required for test verification" >&2
  exit 1
fi

MOCK_BIN="$TMP_ROOT/bin"
mkdir -p "$MOCK_BIN" "$TMP_ROOT/master"
export MASTER_DIR="$TMP_ROOT/master"
export TG_TOKEN="TEST_DUMMY_TOKEN"
export CURL_LOG="$TMP_ROOT/curl_calls.jsonl"
export MOCK_MSG_SEQ_FILE="$TMP_ROOT/msg_seq"
echo "1000" > "$MOCK_MSG_SEQ_FILE"
: > "$CURL_LOG"

# 若运行环境无真实 jq（如 Windows Git Bash），提供一个严格实现本脚本所用 jq 子集的 Python 垫片
if ! command -v jq >/dev/null 2>&1; then
  cat > "$MOCK_BIN/jq_shim.py" <<'PY'
import sys, json

if hasattr(sys.stdout, 'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8')
if hasattr(sys.stderr, 'reconfigure'):
    sys.stderr.reconfigure(encoding='utf-8')
if hasattr(sys.stdin, 'reconfigure'):
    sys.stdin.reconfigure(encoding='utf-8')

args = sys.argv[1:]
raw_output = False
null_input = False
exit_status = False
str_vars = {}
json_vars = {}
expr = None

i = 0
while i < len(args):
    a = args[i]
    if a in ('-cn', '-nc'):
        null_input = True
        i += 1
    elif a == '-c':
        i += 1
    elif a == '-n':
        null_input = True
        i += 1
    elif a == '-r':
        raw_output = True
        i += 1
    elif a == '-e':
        exit_status = True
        i += 1
    elif a == '--arg':
        str_vars[args[i + 1]] = args[i + 2]
        i += 3
    elif a == '--argjson':
        json_vars[args[i + 1]] = json.loads(args[i + 2])
        i += 3
    else:
        expr = a
        i += 1

if null_input:
    if 'reply_markup' in (expr or '') and 'inline_keyboard: $kb' in expr:
        obj = {
            'chat_id': str_vars['cid'],
            'text': str_vars['txt'],
            'parse_mode': 'Markdown',
            'disable_web_page_preview': True,
            'reply_markup': {'inline_keyboard': json_vars['kb']},
        }
    elif 'disable_web_page_preview' in (expr or ''):
        obj = {
            'chat_id': str_vars['cid'],
            'text': str_vars['txt'],
            'parse_mode': 'Markdown',
            'disable_web_page_preview': True,
        }
    elif 'inline_keyboard: []' in (expr or ''):
        obj = {
            'chat_id': str_vars['cid'],
            'message_id': json_vars['mid'],
            'reply_markup': {'inline_keyboard': []},
        }
    elif 'message_id: $mid' in (expr or ''):
        obj = {
            'chat_id': str_vars['cid'],
            'message_id': json_vars['mid'],
        }
    else:
        sys.stderr.write(f'mock jq unsupported -n expr: {expr}\n')
        sys.exit(2)
    print(json.dumps(obj, ensure_ascii=True, separators=(',', ':')))
    sys.exit(0)

raw = sys.stdin.read().strip()
data = json.loads(raw) if raw else {}
if expr == '.ok == true':
    ok = (data.get('ok') is True)
    print('true' if ok else 'false')
    sys.exit(0 if (not exit_status or ok) else 1)
elif expr == '.result.message_id // empty':
    val = (data.get('result') or {}).get('message_id')
    if val is not None:
        print(val if raw_output else json.dumps(val))
    sys.exit(0)
else:
    sys.stderr.write(f'mock jq unsupported filter: {expr}\n')
    sys.exit(2)
PY
  cat > "$MOCK_BIN/jq" <<EOF
#!/usr/bin/env bash
exec "$PYTHON_BIN" "$MOCK_BIN/jq_shim.py" "\$@"
EOF
  chmod +x "$MOCK_BIN/jq"
fi

# 构造 mock curl：记录每个 Telegram Bot API 请求的 endpoint 与解析后的 JSON payload
cat > "$MOCK_BIN/curl_shim.py" <<'PY'
import sys, os, json

if hasattr(sys.stdout, 'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8')
if hasattr(sys.stderr, 'reconfigure'):
    sys.stderr.reconfigure(encoding='utf-8')

args = sys.argv[1:]
url = ''
payload = ''
i = 0
while i < len(args):
    a = args[i]
    if a == '-d':
        payload = args[i + 1]
        i += 2
    elif a in ('-X', '-H', '-m', '--connect-timeout', '-o'):
        i += 2
    elif a.startswith('http://') or a.startswith('https://'):
        url = a
        i += 1
    else:
        i += 1

endpoint = url.rsplit('/', 1)[-1] if '/' in url else url
parsed = json.loads(payload)
with open(os.environ['CURL_LOG'], 'a', encoding='utf-8') as f:
    f.write(json.dumps({'endpoint': endpoint, 'payload': parsed}, ensure_ascii=False) + '\n')

if endpoint == 'sendMessage':
    seq_file = os.environ['MOCK_MSG_SEQ_FILE']
    with open(seq_file, 'r+', encoding='utf-8') as sf:
        n = int(sf.read().strip()) + 1
        sf.seek(0)
        sf.write(str(n))
        sf.truncate()
    print(json.dumps({'ok': True, 'result': {'message_id': n}}))
elif endpoint == 'deleteMessage':
    if os.environ.get('MOCK_DELETE_FAIL') == '1':
        print(json.dumps({'ok': False, 'error_code': 400, 'description': "Bad Request: message can't be deleted"}))
    else:
        print(json.dumps({'ok': True, 'result': True}))
elif endpoint == 'editMessageReplyMarkup':
    print(json.dumps({'ok': True, 'result': True}))
else:
    print(json.dumps({'ok': True}))
PY
cat > "$MOCK_BIN/curl" <<EOF
#!/usr/bin/env bash
exec "$PYTHON_BIN" "$MOCK_BIN/curl_shim.py" "\$@"
EOF
chmod +x "$MOCK_BIN/curl"

export PATH="$MOCK_BIN:$PATH"

# 从真实 master/tg_master.sh 中提取 UI Helper 函数块并做语法检查 + source
HELPERS_FILE="$TMP_ROOT/ui_helpers.sh"
awk '
  /# --- \[UI Helpers Start\] ---/ { flag=1; next }
  /# --- \[UI Helpers End\] ---/   { flag=0; next }
  flag { print }
' "$MASTER_SCRIPT" > "$HELPERS_FILE"

[ -s "$HELPERS_FILE" ] || { echo "FAIL: could not extract UI helpers from $MASTER_SCRIPT" >&2; exit 1; }
bash -n "$HELPERS_FILE"
# shellcheck source=/dev/null
source "$HELPERS_FILE"

# ==========================================================
# Case 1: 特殊字符（% / & / 双引号 / 反斜杠 / 换行）JSON 构造与 #E6 防护
# ==========================================================
SPECIAL_TEXT=$'✅ 状态 100% 正常 & 无截断\n路径: C:\\opt\\node "Alpha-1"\n反引号: `v4.3.6-hardened.1`'
BTNS_JSON='[[{"text":"⚙️ 节点 \"Alpha\"","callback_data":"manage:node-1"}]]'

render_ui "111111" "" "$SPECIAL_TEXT" "$BTNS_JSON"
assert_eq "Case1 last_ui_id_111111 after render_ui" "1001" "$(cat "$MASTER_DIR/.last_ui_id_111111")"

render_msg "111111" "1001" "$SPECIAL_TEXT"
assert_eq "Case1 last_ui_id_111111 after render_msg" "1002" "$(cat "$MASTER_DIR/.last_ui_id_111111")"

"$PYTHON_BIN" - "$CURL_LOG" "$SPECIAL_TEXT" <<'PY'
import sys, json
calls = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8') if line.strip()]
expected_text = sys.argv[2]
assert len(calls) == 3, f'expected 3 calls, got {len(calls)}: {calls}'
# 1: sendMessage (render_ui)
assert calls[0]['endpoint'] == 'sendMessage'
p0 = calls[0]['payload']
assert p0['chat_id'] == '111111'
assert p0['text'] == expected_text, f"text mismatch: {p0['text']!r} != {expected_text!r}"
assert p0['parse_mode'] == 'Markdown'
assert p0['disable_web_page_preview'] is True
assert p0['reply_markup']['inline_keyboard'][0][0]['callback_data'] == 'manage:node-1'
# 2: deleteMessage on 1001
assert calls[1]['endpoint'] == 'deleteMessage'
assert calls[1]['payload'] == {'chat_id': '111111', 'message_id': 1001}
# 3: sendMessage (render_msg -> send_json_text)
assert calls[2]['endpoint'] == 'sendMessage'
p2 = calls[2]['payload']
assert p2['chat_id'] == '111111'
assert p2['text'] == expected_text
assert p2['disable_web_page_preview'] is True
assert 'reply_markup' not in p2
PY

# ==========================================================
# Case 2: 多 CHAT_ID 隔离（含负数群组 ID 与路径穿越清洗），绝无共享 .last_ui_id
# ==========================================================
: > "$CURL_LOG"
render_ui "-100222222" "" "群组面板 B" "$BTNS_JSON"
assert_eq "Case2 user B id" "1003" "$(cat "$MASTER_DIR/.last_ui_id_-100222222")"
assert_eq "Case2 user A id untouched" "1002" "$(cat "$MASTER_DIR/.last_ui_id_111111")"
[ ! -e "$MASTER_DIR/.last_ui_id" ] || { echo "FAIL: shared .last_ui_id file must not exist" >&2; exit 1; }

# 用户 A 再次文本触发 /start（msg_id=""）仅删除 1002，绝不删除用户 B 的 1003
render_ui "111111" "" "用户 A 新面板" "$BTNS_JSON"
assert_eq "Case2 user A updated" "1004" "$(cat "$MASTER_DIR/.last_ui_id_111111")"
assert_eq "Case2 user B still 1003" "1003" "$(cat "$MASTER_DIR/.last_ui_id_-100222222")"

# 非法路径穿越 chat_id 清洗后为空，不落盘
set +e
bad_file="$(last_ui_file "../../etc/passwd")"
rc_bad=$?
set -e
assert_eq "Case2 traversal chat_id rejected" "1" "$rc_bad"
assert_eq "Case2 traversal output empty" "" "$bad_file"

"$PYTHON_BIN" - "$CURL_LOG" <<'PY'
import sys, json
calls = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8') if line.strip()]
# call 0: sendMessage to -100222222 (no delete because user B had no previous ui)
assert calls[0]['endpoint'] == 'sendMessage' and calls[0]['payload']['chat_id'] == '-100222222'
# call 1: deleteMessage on 111111 / 1002 (NOT 1003!)
assert calls[1]['endpoint'] == 'deleteMessage' and calls[1]['payload'] == {'chat_id': '111111', 'message_id': 1002}
# call 2: sendMessage to 111111
assert calls[2]['endpoint'] == 'sendMessage' and calls[2]['payload']['chat_id'] == '111111'
PY

# ==========================================================
# Case 3: 删除旧面板失败（模拟 Telegram 48h 限制）→ 自动剥离 inline_keyboard
# ==========================================================
: > "$CURL_LOG"
MOCK_DELETE_FAIL=1 render_msg "111111" "1004" "48小时回退测试 50% & OK"
assert_eq "Case3 user A updated after 48h fallback" "1005" "$(cat "$MASTER_DIR/.last_ui_id_111111")"

"$PYTHON_BIN" - "$CURL_LOG" <<'PY'
import sys, json
calls = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8') if line.strip()]
assert [c['endpoint'] for c in calls] == ['deleteMessage', 'editMessageReplyMarkup', 'sendMessage'], calls
assert calls[1]['payload'] == {'chat_id': '111111', 'message_id': 1004, 'reply_markup': {'inline_keyboard': []}}
assert calls[2]['payload']['text'] == '48小时回退测试 50% & OK'
PY

# ==========================================================
# Case 4: 所有者鉴权前严禁删除指令气泡 + 按钮回调不误删 + 静态顺序断言
# ==========================================================
: > "$CURL_LOG"
# 4a: 私有模式未绑定所有者 → 不删
delete_user_cmd_bubble "111111" "701" "" "false" ""
# 4b: 私有模式非所有者 → 不删
delete_user_cmd_bubble "999999" "702" "" "false" "111111"
# 4c: 私有模式所有者但为按钮回调（CB_ID 非空）→ 不删
delete_user_cmd_bubble "111111" "703" "cb-99" "false" "111111"
# 4d: 私有模式所有者纯文本指令 → 删除 704
delete_user_cmd_bubble "111111" "704" "" "false" "111111"
# 4e: 官方公共网关模式纯文本指令 → 删除 705
delete_user_cmd_bubble "222222" "705" "" "true" ""

"$PYTHON_BIN" - "$CURL_LOG" "$MASTER_SCRIPT" <<'PY'
import sys, json, re, pathlib
calls = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8') if line.strip()]
assert len(calls) == 2, f'expected exactly 2 deleteMessage calls, got {len(calls)}: {calls}'
assert calls[0] == {'endpoint': 'deleteMessage', 'payload': {'chat_id': '111111', 'message_id': 704}}
assert calls[1] == {'endpoint': 'deleteMessage', 'payload': {'chat_id': '222222', 'message_id': 705}}

src = pathlib.Path(sys.argv[2]).read_text(encoding='utf-8')
lines = src.splitlines()

def first_line(pattern):
    for idx, line in enumerate(lines, 1):
        if re.search(pattern, line):
            return idx
    raise AssertionError(f'pattern not found: {pattern}')

owner_gate = first_line(r'\[ "\$CHAT_ID" != "\$OWNER_CHAT_ID" \] && continue')
reconfig_clear = first_line(r'USER_MSG_ID=""')
cmd_bubble_call = first_line(r'delete_user_cmd_bubble "\$CHAT_ID" "\$USER_MSG_ID"')
assert owner_gate < reconfig_clear < cmd_bubble_call, (owner_gate, reconfig_clear, cmd_bubble_call)

# 严禁残留已删函数调用与双引号 JSON 拼接
assert not re.search(r'\bedit_ui\b|\bedit_msg\b', src), 'dangling edit_ui/edit_msg found'
assert not re.search(r'-d\s+"\{\\"chat_id', src), 'raw double-quoted JSON payload found'
assert not re.search(r'\.last_ui_id"', src), 'shared .last_ui_id found'
PY

echo "master UI helpers regression passed: special_chars_json + multi_chat_isolation + fallback_48h + owner_gate_bubble_delete"
