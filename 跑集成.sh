#!/usr/bin/env bash
# qi-test 集成运行器 —— 起「假模型服务器」+「实时页服务器」，跑 集成/*（端到端，无真 LLM）。
#
# 跟 跑测试.sh（纯本地单元）分开：集成用例要起 HTTP 服务器、跨进程，不适合塞进单元跑。
#
# 用法：./跑集成.sh           （用 ../target/debug/qi）
set -uo pipefail
cd "$(dirname "$0")"

QI_BIN="${QI_BIN:-../target/debug/qi}"
PORT="${QI_FAKE_PORT:-41877}"
LIVE_PORT="${QI_LIVE_PORT:-41902}"
[ -x "$QI_BIN" ] || { echo "找不到 qi 二进制：$QI_BIN" >&2; exit 1; }

TMP="$(mktemp -d)"
SRV_PID=""
LIVE_PID=""
# qi-web 捕获 SIGTERM 走优雅关闭、未必退干净 → 用 -9 强杀，并按端口兜底清残留，
# 否则下次连到上一轮游标已前进的僵尸服务器 → 假阴性。
cleanup() {
    [ -n "$SRV_PID" ] && kill -9 "$SRV_PID" 2>/dev/null
    [ -n "$LIVE_PID" ] && kill -9 "$LIVE_PID" 2>/dev/null
    lsof -ti "tcp:${PORT}" 2>/dev/null | xargs kill -9 2>/dev/null
    lsof -ti "tcp:${LIVE_PORT}" 2>/dev/null | xargs kill -9 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT
# 启动前先清掉占用该端口的任何残留服务器
lsof -ti "tcp:${PORT}" 2>/dev/null | xargs kill -9 2>/dev/null
lsof -ti "tcp:${LIVE_PORT}" 2>/dev/null | xargs kill -9 2>/dev/null

export QI_FAKE_PORT="${PORT}"
export QI_LLM_KEY="dummy"                       # harness 要个非空 key
# 假模型按回合顺序发脚本，**顺序必须和用例实际执行顺序对齐**（glob 序：
# 记忆注入 → 假模型 → 实时页）。记忆注入 要一回合「回显」（它靠回显来断言
# 记忆块有没有被拼进提示），假模型 要「工具」+「文本」两回合。
# 排错了不会报错，只会拿到上一个用例的回合 → 断言莫名其妙地不匹配。
export QI_FAKE_SCRIPT=$'回显|\n工具|查天气|{"city":"Tokyo"}\n文本|东京现在18度，晴。'

echo "▶ 编译并启动 假模型服务器（127.0.0.1:${PORT}）"
"$QI_BIN" compile 工具/假模型服务器.qi -o "$TMP/server" >/dev/null 2>"$TMP/err" || {
    echo "  ✗ 服务器编译失败"; sed 's/^/    /' "$TMP/err"; exit 1; }
"$TMP/server" >"$TMP/srv.log" 2>&1 &
SRV_PID=$!

# 等服务器就绪（轮询端口，最多 ~5s）
ready=0
for _ in $(seq 1 50); do
    if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:${PORT}/"; then
        ready=1; break
    fi
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "  ✗ 服务器未就绪"; cat "$TMP/srv.log"; exit 1; }

echo "▶ 编译并启动 实时页服务器（127.0.0.1:${LIVE_PORT}）"
export QI_LIVE_PORT="${LIVE_PORT}"
"$QI_BIN" compile 工具/实时页服务器.qi -o "$TMP/live" >/dev/null 2>"$TMP/err" || {
    echo "  ✗ 实时页服务器编译失败"; sed 's/^/    /' "$TMP/err"; exit 1; }
"$TMP/live" >"$TMP/live.log" 2>&1 &
LIVE_PID=$!
live_ready=0
for _ in $(seq 1 50); do
    if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:${LIVE_PORT}/"; then
        live_ready=1; break
    fi
    sleep 0.1
done
[ "$live_ready" = 1 ] || { echo "  ✗ 实时页服务器未就绪"; cat "$TMP/live.log"; exit 1; }

# 执行顺序**写死在这里**，不靠 glob —— 假模型服务器按回合顺序发脚本（见上面
# QI_FAKE_SCRIPT），顺序错了不会报错，只会拿到上一个用例的回合，断言莫名其妙
# 地不匹配。而 glob 序是 locale 决定的：LC_COLLATE=zh_CN 按拼音（记→假→实），
# LC_COLLATE=C 按字节（假→实→记），同一份脚本在两台机器上跑出不同顺序。
# 用假模型的用例必须排在最前，且与 QI_FAKE_SCRIPT 的回合一一对应。
ORDER="记忆注入_集成测 假模型_集成测 实时页_集成测 实时JSON_集成测"

# 新增用例忘了登记 ORDER 就直接失败 —— 否则它会被静默跳过，看着还是全绿。
for f in 集成/*.qi; do
    [ -e "$f" ] || continue
    n="$(basename "$f" .qi)"
    case " $ORDER " in
        *" $n "*) ;;
        *) echo "✗ 集成用例 $n 没登记进 跑集成.sh 的 ORDER（用假模型的要排在最前，并对齐 QI_FAKE_SCRIPT 的回合）"; exit 1 ;;
    esac
done

total=0; fail=0
for n in $ORDER; do
    f="集成/$n.qi"
    [ -e "$f" ] || { echo "✗ ORDER 里的 $n 找不到对应文件 $f"; exit 1; }
    total=$((total + 1))
    name="$(basename "$f" .qi)"
    echo "▶ $name"
    if ! "$QI_BIN" compile "$f" -o "$TMP/suite" >/dev/null 2>"$TMP/err"; then
        echo "  ✗ COMPILE FAIL"; sed 's/^/    /' "$TMP/err"; fail=$((fail + 1)); echo ""; continue
    fi
    if "$TMP/suite"; then echo "  ✓ SUITE PASS"; else echo "  ✗ SUITE FAIL"; fail=$((fail + 1)); fi
    echo ""
done

echo "════════════════════════════"
echo "集成套件: $((total - fail))/$total 通过"
[ "$fail" -gt 0 ] && exit 1
exit 0
