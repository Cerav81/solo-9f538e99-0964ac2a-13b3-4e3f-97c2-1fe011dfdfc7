#!/usr/bin/env bash
# 端到端自测：在本机用便携 PostgreSQL + uvicorn 跑全链路验证。
# 用法：bash tests/selftest.sh
# 不依赖 Docker；Docker Compose 场景的启动方式见 README。
set -u
cd "$(dirname "$0")/.."
REPO=$PWD

# ------------------------------------------------------------- 环境定位
PGBIN=${PGBIN:-/tmp/pgdeb/extracted/usr/lib/postgresql/15/bin}
PGCLIENT=${PGCLIENT:-/tmp/pgdeb/client/usr/lib/postgresql/15/bin}
export PATH="$PGCLIENT:$PGBIN:$PATH"
PGDATA=${PGDATA:-/tmp/selftest-pgdata}
PGPORT=55433
PGSOCK=/tmp/selftest-pgsock
SQLDIR=/tmp/selftest-sqlite
APPPORT=8011
BASE="http://127.0.0.1:$APPPORT"
SHA64="a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
DSN="host=$PGSOCK port=$PGPORT dbname=postgres user=postgres"
PASS=0; FAIL=0

ok()   { echo "PASS: $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
check(){ if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1' want '$2')"; fi; }
api()  { curl -s -m 10 "http://127.0.0.1:$APPPORT$1"; }
post() { # post <path> <json>
  curl -s -m 20 -X POST "http://127.0.0.1:$APPPORT$1" \
    -H 'Content-Type: application/json' -d "$2"
}
post_code() { # post_code <path> <json> -> http code, body in /tmp/post-body.json
  curl -s -m 20 -o /tmp/post-body.json -w '%{http_code}' -X POST \
    "http://127.0.0.1:$APPPORT$1" -H 'Content-Type: application/json' -d "$2"
}
wait_phase(){ # wait_phase <expected> <timeout_s>
  local want=$1 deadline=$((SECONDS+$2))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ "$(api /api/progress | jq -r .phase)" = "$want" ] && return 0
    sleep 0.5
  done
  return 1
}
start_app(){ # start_app <sqlite_dir> [init_sleep_ms]
  local dir=$1 sleep_ms=${2:-0}
  stop_app
  for _ in $(seq 1 20); do
    curl -s -m 1 "http://127.0.0.1:$APPPORT/api/progress" >/dev/null 2>&1 || break
    sleep 0.5
  done
  mkdir -p "$dir"
  PG_DSN="$DSN" SQLITE_PATH="$dir/history.db" CAPTURE_INIT_SLEEP_MS="$sleep_ms" \
    setsid nohup python3 -m uvicorn app.main:app --host 127.0.0.1 \
    --port "$APPPORT" > /tmp/selftest-app.log 2>&1 < /dev/null &
  local new_pid=$!
  echo "$new_pid" > /tmp/selftest-app.pid
  _wait_app_ready "$new_pid"
}
start_app_env(){ # start_app_env <sqlite_dir> <ENV=VAL>...
  local dir=$1; shift
  stop_app
  for _ in $(seq 1 20); do
    curl -s -m 1 "http://127.0.0.1:$APPPORT/api/progress" >/dev/null 2>&1 || break
    sleep 0.5
  done
  mkdir -p "$dir"
  setsid nohup env PG_DSN="$DSN" SQLITE_PATH="$dir/history.db" "$@" \
    python3 -m uvicorn app.main:app --host 127.0.0.1 \
    --port "$APPPORT" > /tmp/selftest-app.log 2>&1 < /dev/null &
  local new_pid=$!
  echo "$new_pid" > /tmp/selftest-app.pid
  _wait_app_ready "$new_pid"
}
_wait_app_ready(){ # _wait_app_ready <expected_pid>
  local expected=$1
  for _ in $(seq 1 40); do
    if ! kill -0 "$expected" 2>/dev/null; then
      echo "new app exited early:"; cat /tmp/selftest-app.log; return 1
    fi
    if curl -s -m 1 "http://127.0.0.1:$APPPORT/api/progress" >/dev/null 2>&1; then
      # 确认响应者确实是新进程而不是占用端口的旧实例
      [ "$(app_pid)" = "$expected" ] && return 0
    fi
    sleep 0.5
  done
  echo "app failed to become ready:"; cat /tmp/selftest-app.log; return 1
}
stop_app(){
  local pid
  pid=$(app_pid)
  [ -n "$pid" ] && kill $pid 2>/dev/null || true
  for _ in $(seq 1 20); do
    app_pid | grep -q . || return 0
    sleep 0.5
  done
}
force_kill_app(){
  local pid
  pid=$(app_pid)
  [ -n "$pid" ] && kill -9 $pid 2>/dev/null || true
  sleep 1
}
app_pid(){ ps -eo pid,comm,args | awk '$2=="python3" && /uvicorn app.main:app/ {print $1}'; }
pg_ctl_q(){ pg_ctl -D "$PGDATA" -l /tmp/selftest-pg.log "$@"; }

cleanup(){
  stop_app || true
  pg_ctl_q stop -m fast >/dev/null 2>&1 || true
}
trap cleanup EXIT

# ------------------------------------------------------------- 0. 准备源库
echo "=== 0. 准备全新源 PostgreSQL（wal_level=logical）==="
pg_ctl_q stop -m fast >/dev/null 2>&1 || true
rm -rf "$PGDATA" "$PGSOCK" "$SQLDIR"; mkdir -p "$PGSOCK"
initdb -D "$PGDATA" -U postgres --auth=trust -E UTF8 --no-sync >/dev/null
cat >> "$PGDATA/postgresql.conf" <<EOF
port = $PGPORT
unix_socket_directories = '$PGSOCK'
listen_addresses = ''
wal_level = logical
max_wal_senders = 10
max_replication_slots = 10
EOF
pg_ctl_q start -w >/dev/null
psql -h "$PGSOCK" -p "$PGPORT" -U postgres -q -f init/01_schema.sql
check "$(psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc 'select count(*) from artifacts')" \
      "3" "源表初始化 3 行示例数据"

# ------------------------------------------------------------- 1. 初始化未完成不开放历史（503）
echo "=== 1. 初始化窗口历史接口 503 ==="
start_app "$SQLDIR" 8000
sleep 1
code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/points")
check "$code" "503" "INITIALIZING 期间 /api/points 返回 503"
code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/directory?point=0/1")
check "$code" "503" "INITIALIZING 期间 /api/directory 返回 503"
check "$(api /api/progress | jq -r .phase)" "INITIALIZING" "进度接口暴露 INITIALIZING"
wait_phase STREAMING 15 && ok "初始化完成进入 STREAMING" || bad "初始化超时"
base_lsn=$(api /api/points | jq -r '.points[]|select(.kind=="BASELINE").lsn')
[ -n "$base_lsn" ] && ok "基线提交点存在: $base_lsn" || bad "缺少基线提交点"
check "$(api "/api/directory?point=$base_lsn" | jq '.artifacts|length')" "3" "基线目录 3 行"

# ------------------------------------------------------------- 2. 基线前开始、基线后提交的事务不漏
echo "=== 2. 跨基线事务（初始化窗口开启，基线后提交）==="
stop_app; sleep 1
rm -rf "$SQLDIR"
# 同步等待旧槽完全删除，避免新实例误走 resume 分支
for _ in $(seq 1 20); do
  psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc \
    "select pg_drop_replication_slot(slot_name) from pg_replication_slots" 2>/dev/null || true
  n=$(psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc \
    "select count(*) from pg_replication_slots")
  [ "$n" = "0" ] && break
  sleep 0.5
done
check "$(psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc \
  "select count(*) from pg_replication_slots")" "0" "旧复制槽已彻底删除，确保走全新基线"
# 清理历史失败运行可能残留的测试行（应用已停，不会再写入），
# 把源目录恢复到与 init/01_schema.sql 一致的 3 行初始状态
psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc \
  "delete from artifacts where artifact_no not in (1001,1002,1003)" >/dev/null
psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc \
  "insert into artifacts values
   (1001,'billing-gateway','1.4.2','a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90'),
   (1002,'risk-engine','2.7.0','0f1e2d3c4b5a69788796a5b4c3d2e1f009182736455463728190aabbccddeeff'),
   (1003,'notify-hub','0.9.3','ffeeddccbbaa9988776655443322110099887766554433221100998877665544')
   on conflict do nothing" >/dev/null
check "$(psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc "select count(*) from artifacts")" \
      "3" "源目录已重置为 3 行初始状态"
# 用应用内置测试钩子确定性构造"基线前开始、基线后提交"的事务：
# 应用在建槽/基线前打开源事务写入 2001 并持有，基线落盘后才提交。
start_app_hook(){
  stop_app
  for _ in $(seq 1 20); do
    curl -s -m 1 "http://127.0.0.1:$APPPORT/api/progress" >/dev/null 2>&1 || break
    sleep 0.5
  done
  mkdir -p "$SQLDIR"
  PG_DSN="$DSN" SQLITE_PATH="$SQLDIR/history.db" \
    TEST_INFLIGHT_ARTIFACT_NO=2001 TEST_INFLIGHT_SLEEP_S=3 \
    setsid nohup python3 -m uvicorn app.main:app --host 127.0.0.1 \
    --port "$APPPORT" > /tmp/selftest-app.log 2>&1 < /dev/null &
  local new_pid=$!
  echo "$new_pid" > /tmp/selftest-app.pid
  _wait_app_ready "$new_pid"
}
start_app_hook || bad "带钩子的应用启动失败"
wait_phase STREAMING 20 || bad "钩子场景初始化超时"
grep -q "TEST hook: inflight transaction opened" /tmp/selftest-app.log \
  && ok "测试钩子事务已在基线前打开" \
  || bad "测试钩子未生效: $(grep -c 'TEST hook' /tmp/selftest-app.log)"
# 基线快照里不允许出现 2001（事务尚未提交）
new_base=$(api /api/points | jq -r '.points[]|select(.kind=="BASELINE").lsn')
check "$(api "/api/directory?point=$new_base" | jq '[.artifacts[]|select(.artifact_no==2001)]|length')" \
      "0" "跨基线事务未混入基线快照（不重）"
# 等钩子事务在基线后提交并被复制流捕获
for _ in $(seq 1 30); do
  n=$(api /api/history/2001 | jq '[.history[]|select(.change_type=="INSERT")]|length')
  [ "$n" = "1" ] && break
  sleep 1
done
found=$(api /api/history/2001 | jq '[.history[]|select(.change_type=="INSERT")]|length')
check "$found" "1" "基线前开始、基线后提交的事务被复制流补捕获，无遗漏"
sleep 2
inflight_lsn=$(api /api/points | jq -r '.points[-1].lsn')
check "$(api "/api/directory?point=$inflight_lsn" | jq '[.artifacts[]|select(.artifact_no==2001)]|length')" \
      "1" "跨基线事务在其提交点目录中可见"

# ------------------------------------------------------------- 3. 多行事务整体可见 + 删除后重用编号
echo "=== 3. 多行事务原子性与编号重用 ==="
curl -s -X POST "$BASE/api/source/operations" -H 'Content-Type: application/json' -d "{
 \"operations\":[
  {\"op\":\"insert\",\"artifact_no\":3001,\"service_name\":\"g1\",\"version\":\"1\",\"sha256\":\"$SHA64\"},
  {\"op\":\"insert\",\"artifact_no\":3002,\"service_name\":\"g2\",\"version\":\"1\",\"sha256\":\"$SHA64\"},
  {\"op\":\"delete\",\"artifact_no\":1002}
 ]}" >/dev/null
sleep 2
points=$(api /api/points | jq '[.points[]|select(.kind=="TXN" and .change_count>=3)]|length')
[ "$points" -ge 1 ] && ok "三行操作只产生一个提交点（整体可见）" || bad "多行事务被拆分"
latest=$(api /api/points | jq -r '.points[-1].lsn')
dir3001=$(api "/api/directory?point=$latest" | jq '[.artifacts[]|select(.artifact_no==3001)]|length')
dir1002=$(api "/api/directory?point=$latest" | jq '[.artifacts[]|select(.artifact_no==1002)]|length')
check "$dir3001" "1" "同事务插入的 3001 在提交点可见"
check "$dir1002" "0" "同事务删除的 1002 在提交点消失"
# 重用 1002
curl -s -X POST "$BASE/api/source/operations" -H 'Content-Type: application/json' -d "{
 \"operations\":[{\"op\":\"insert\",\"artifact_no\":1002,\"service_name\":\"reborn\",\"version\":\"2\",\"sha256\":\"$SHA64\"}]}" >/dev/null
sleep 2
chain=$(api /api/history/1002 | jq -r '[.history[].change_type]|join(",")')
case "$chain" in
  *BASELINE*DELETE*INSERT*) ok "删除后重用编号，旧历史完整保留: $chain" ;;
  *) bad "编号重用历史链异常: $chain" ;;
esac

# ------------------------------------------------------------- 4. 失败整组回滚 + 输入校验
echo "=== 4. 回滚与固定结构校验 ==="
code=$(curl -s -o /tmp/r.json -w '%{http_code}' -X POST "$BASE/api/source/operations" \
  -H 'Content-Type: application/json' -d "{
 \"operations\":[
  {\"op\":\"insert\",\"artifact_no\":9001,\"service_name\":\"ghost\",\"version\":\"1\",\"sha256\":\"$SHA64\"},
  {\"op\":\"delete\",\"artifact_no\":999999}
 ]}")
check "$code" "400" "组内失败返回 400"
check "$(psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc \
  "select count(*) from artifacts where artifact_no=9001")" "0" "失败整组回滚，源库无残留"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/api/source/operations" \
  -H 'Content-Type: application/json' -d '{"operations":[{"op":"insert","artifact_no":1,"service_name":"x","version":"1","sha256":"bad"}]}')
check "$code" "422" "非法 sha256 被 pydantic 拒绝"
code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/directory?point=not-a-lsn")
check "$code" "400" "非法 LSN 参数 400"

# ------------------------------------------------------------- 5. 强杀应用后续接：无重复、无丢失、槽位不超前落盘
echo "=== 5. 强杀重启一致性 ==="
before_txns=$(api /api/progress | jq .captured_transactions)
curl -s -X POST "$BASE/api/source/operations" -H 'Content-Type: application/json' -d "{
 \"operations\":[{\"op\":\"update\",\"artifact_no\":1001,\"service_name\":\"billing-gateway\",\"version\":\"7.7.7\",\"sha256\":\"$SHA64\"}]}" >/dev/null
sleep 2
after_txns=$(api /api/progress | jq .captured_transactions)
[ "$after_txns" -gt "$before_txns" ] && ok "新事务已捕获 ($before_txns -> $after_txns)" || bad "新事务未捕获"
kill -9 "$(app_pid)" 2>/dev/null || true; sleep 2
start_app "$SQLDIR"
wait_phase STREAMING 15 || true
sleep 3
check "$(api /api/progress | jq .captured_transactions)" "$after_txns" "强杀重启后事务数不重复"
check "$(api /api/history/1001 | jq '[.history[]|select(.version=="7.7.7")]|length')" "1" "强杀前最后一次更新仍在"
flush=$(psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc \
  "select confirmed_flush_lsn from pg_replication_slots where slot_name='artifacts_history_slot'")
last=$(api /api/progress | jq -r .last_commit_lsn)
if [ -n "$flush" ] && [ -n "$last" ]; then
  fnum=$(python3 -c "h,l='$flush'.split('/');print((int(h,16)<<32)+int(l,16))")
  lnum=$(python3 -c "h,l='$last'.split('/');print((int(h,16)<<32)+int(l,16))")
  [ "$fnum" -le "$lnum" ] && ok "槽 confirmed_flush_lsn($flush) 不超前已落盘提交点($last)" \
                            || bad "槽位超前落盘位置: $flush > $last"
fi
# 重启后再写一条，验证续接后的流仍然工作
curl -s -X POST "$BASE/api/source/operations" -H 'Content-Type: application/json' -d "{
 \"operations\":[{\"op\":\"update\",\"artifact_no\":1001,\"service_name\":\"billing-gateway\",\"version\":\"8.8.8\",\"sha256\":\"$SHA64\"}]}" >/dev/null
sleep 2
check "$(api /api/history/1001 | jq '[.history[]|select(.version=="8.8.8")]|length')" "1" "续接后新变更继续被捕获"

# ------------------------------------------------------------- 6. 源库断连恢复
echo "=== 6. 源库重启后自动重连续接 ==="
pg_ctl_q restart -w >/dev/null
sleep 1
for _ in $(seq 1 20); do
  api /api/progress | jq -e '.phase=="STREAMING"' >/dev/null && break
  sleep 1
done
check "$(api /api/progress | jq -r .phase)" "STREAMING" "源库重启后应用自动恢复 STREAMING"
curl -s -X POST "$BASE/api/source/operations" -H 'Content-Type: application/json' -d "{
 \"operations\":[{\"op\":\"update\",\"artifact_no\":1001,\"service_name\":\"billing-gateway\",\"version\":\"9.9.9\",\"sha256\":\"$SHA64\"}]}" >/dev/null
sleep 2
check "$(api /api/history/1001 | jq '[.history[]|select(.version=="9.9.9")]|length')" "1" "断连恢复后的变更未丢失"

# ------------------------------------------------------------- 7. 持久化校验
echo "=== 7. 两侧持久化 ==="
[ -f "$SQLDIR/history.db" ] && ok "SQLite 历史库落盘: $SQLDIR/history.db" || bad "SQLite 未落盘"
[ -d "$PGDATA/pg_wal" ] && ok "PostgreSQL 数据目录持久化: $PGDATA" || bad "PG 数据目录缺失"

# ------------------------------------------------------------- 8. 源目录恢复到已捕获提交点
echo "=== 8. 恢复源目录到选定提交点：差异 / 并发拒绝 / 事务回滚 ==="
psqlq(){ psql -h "$PGSOCK" -p "$PGPORT" -U postgres -tAc "$1"; }

# 记录当前最新提交点作为恢复目标，然后把源目录改得面目全非
target_lsn=$(api /api/points | jq -r '.points[-1].lsn')
target_dir=$(api "/api/directory?point=$target_lsn" | jq -c '.artifacts')
target_count=$(jq 'length' <<< "$target_dir")
old1001=$(jq -r '.[]|select(.artifact_no==1001)|.version' <<< "$target_dir")
psqlq "insert into artifacts values (5005,'extra-svc','5.5.5','$SHA64')" >/dev/null
psqlq "delete from artifacts where artifact_no=3001" >/dev/null
psqlq "update artifacts set version='0.0.0-broken' where artifact_no=1001" >/dev/null
psqlq "insert into artifacts values (5006,'will-be-deleted','1','$SHA64')" >/dev/null
psqlq "delete from artifacts where artifact_no=5006" >/dev/null  # 净零变化：内容未见，序号已前进
sleep 2

pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
check "$(jq -r '.summary.insert' <<< "$pv")" "1" "预览：将新增 1 行（目标有、源已删）"
check "$(jq -r '.summary.update' <<< "$pv")" "1" "预览：将修改 1 行（版本被改坏）"
check "$(jq -r '.summary.delete' <<< "$pv")" "1" "预览：将删除 1 行（源多出新行）"
check "$(jq -r '.diff.insert[0].artifact_no' <<< "$pv")" "3001" "预览新增行编号正确"
check "$(jq -r '.diff.update[0].changed_fields|join(",")' <<< "$pv")" "version" "预览标出被改列"

# 8.1 普通 SQL 在预览后改动源目录：确认必须整次拒绝，且不覆盖新改动
psqlq "update artifacts set version='7.7.7' where artifact_no=1003" >/dev/null
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv")
tf=$(jq -r .target_fingerprint <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$code" "409" "预览后普通 SQL 改动源目录，确认返回 409"
check "$(jq -r '.detail.code' /tmp/post-body.json)" "preview_stale" "拒绝码为 preview_stale"
check "$(psqlq "select version from artifacts where artifact_no=1003")" "7.7.7" \
      "被拒绝的恢复未覆盖并发 SQL 的新改动"
check "$(psqlq "select count(*) from artifacts where artifact_no=5005")" "1" \
      "被拒绝的恢复未删除并发期间的新行"
# 同一条被拒绝的恢复在审计账本留痕
check "$(api '/api/restores?limit=5' | jq -r '[.restores[]|select(.status=="REJECTED")]|length >= 1')" \
      "true" "被拒绝的恢复写入审计账本"

# 8.2 网页操作在预览后改动源目录：同样整次拒绝
pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
post /api/source/operations \
  "{\"operations\":[{\"op\":\"insert\",\"artifact_no\":5007,\"service_name\":\"web\",\"version\":\"1\",\"sha256\":\"$SHA64\"}]}" >/dev/null
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$code" "409" "预览后网页操作改动源目录，确认返回 409"
check "$(psqlq "select count(*) from artifacts where artifact_no=5007")" "1" \
      "被拒绝的恢复未覆盖网页操作的新行"
sleep 2

# 8.3 令牌/参数缺失或被篡改一律拒绝
pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$(printf '0%.0s' {1..64})\",\"expected_target_fingerprint\":\"$(jq -r .target_fingerprint <<< "$pv")\"}")
check "$code" "409" "篡改源状态指纹被拒绝"
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$(printf 'f%.0s' {1..64})\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$(jq -r .target_fingerprint <<< "$pv")\"}")
check "$code" "409" "伪造预览令牌被拒绝"
code=$(post_code /api/restore/preview '{"point":"0/DEADBEEF"}')
check "$code" "404" "非已捕获提交点被拒绝"
code=$(post_code /api/restore/preview '{"point":"not-a-lsn"}')
check "$code" "400" "非法 LSN 被拒绝"

# 8.4 注入失败：恢复事务整组回滚，源库无任何部分恢复
stop_app; sleep 1
start_app_env "$SQLDIR" TEST_RESTORE_FAIL_AFTER=1
wait_phase STREAMING 15 || bad "注入失败场景启动超时"
before_sig=$(psqlq "select md5(string_agg(artifact_no::text||':'||service_name||':'||version||':'||sha256, ',' order by artifact_no)) from artifacts")
pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$code" "500" "注入失败返回 500"
after_sig=$(psqlq "select md5(string_agg(artifact_no::text||':'||service_name||':'||version||':'||sha256, ',' order by artifact_no)) from artifacts")
check "$after_sig" "$before_sig" "注入失败后源目录逐字节不变（整组回滚，无部分恢复）"
check "$(psqlq "select count(*) from artifacts where artifact_no=3001")" "0" \
      "回滚后注入前已执行的删除也被撤销"
check "$(sleep 2; api /api/points | jq -r --arg t "$target_lsn" '[.points[]|select(.lsn==$t)]|length')" \
      "1" "回滚未产生新的历史提交点"

# 8.5 正常恢复：一个源事务恢复整张目录，作为新提交点进入历史
stop_app; sleep 1
start_app_env "$SQLDIR" TEST_CAPTURE_COMMIT_DELAY_MS=4000
wait_phase STREAMING 15 || bad "正常恢复场景启动超时"
# 先等捕获排空（任何在途提交都要经过 4s 延迟），保证 pending 断言可确定观察
prev=""; stable=0
for _ in $(seq 1 40); do
  cur=$(api /api/progress | jq -r .last_commit_lsn)
  if [ "$cur" = "$prev" ]; then stable=$((stable+1)); else stable=0; fi
  [ "$stable" -ge 6 ] && break
  prev=$cur; sleep 1
done
pre_confirm_lsn=$(api /api/points | jq -r '.points[-1].lsn')
pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
confirm=$(post /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$(jq -r .status <<< "$confirm")" "committed" "恢复事务提交成功"
restore_xid=$(jq -r .restore_xid <<< "$confirm")
check "$(jq -r '.source.matches_target' <<< "$confirm")" "true" "恢复后源目录与目标指纹一致"
check "$(jq -r '.history.state' <<< "$confirm")" "pending" \
      "捕获未追平时，响应明确为 pending 而非声称历史已更新"
cur1001=$(psqlq "select version from artifacts where artifact_no=1001")
check "$cur1001" "$old1001" "源目录 1001 已恢复为目标值"
check "$(psqlq "select count(*) from artifacts")" "$target_count" "源目录行数与目标一致"
check "$(psqlq "select count(*) from artifacts where artifact_no in (5005,5007)")" "0" \
      "恢复删除了目标点之后新增的行"
check "$(psqlq "select count(*) from artifacts where artifact_no=3001")" "1" \
      "恢复补回了目标点之后被删除的行"
# pending 期间历史尚未更新：恢复事务还不在提交点列表里
check "$(api /api/points | jq -r '.points[-1].lsn')" "$pre_confirm_lsn" \
      "捕获未追平时历史最后提交点未提前变化"
check "$(api /api/points | jq -r '[.points[]|select(.xid=='"$restore_xid"')]|length')" "0" \
      "捕获未追平时恢复事务尚不可查"
# 等捕获追平，恢复作为新事务出现在历史中
for _ in $(seq 1 30); do
  st=$(api "/api/restore/status?xid=$restore_xid" | jq -r .history.state)
  [ "$st" = "captured" ] && break
  sleep 1
done
check "$st" "captured" "捕获追平后恢复事务被历史记录"
new_lsn=$(api "/api/restore/status?xid=$restore_xid" | jq -r '.history.point.lsn')
[ "$new_lsn" != "$target_lsn" ] && ok "恢复产生了新的历史提交点: $new_lsn" || bad "恢复未产生新提交点"
# 只比较四列内容；change_type 是该行在各自提交点里的来源标注，不参与比较
four_cols='.artifacts|map({artifact_no,service_name,version,sha256})'
check "$(api "/api/directory?point=$new_lsn" | jq -c "$four_cols")" \
      "$(jq -c '[.[]|{artifact_no,service_name,version,sha256}]' <<< "$target_dir")" \
      "新提交点的整目录四列与目标提交点完全一致"
check "$(api /api/points | jq -r --arg t "$target_lsn" '[.points[]|select(.lsn==$t)]|length')" \
      "1" "恢复后旧提交点仍然可查"
check "$(api "/api/history/1002" | jq -r '[.history[].change_type]|join(",")')" \
      "BASELINE,DELETE,INSERT" "恢复后删除后重用编号的旧历史仍完整"
check "$(api '/api/restores?limit=10' | jq -r '[.restores[]|select(.status=="CONFIRMED" and .xid=='"$restore_xid"')]|length')" \
      "1" "恢复写入审计账本并关联源事务 xid"

# 8.6 两阶段写入的历史一致性：恢复事务与普通事务一样可回看
check "$(api "/api/history/5005" | jq -r '[.history[]|select(.change_type=="DELETE")]|length')" \
      "1" "恢复删除的新行在单编号历史中留有 DELETE"

# 8.7 双向恢复：回到 1002 被删除但尚未重用的旧点，再恢复回后续点，
#     验证“删除后重用编号”的完整链在两轮恢复后仍逐条保留
stop_app; sleep 1
start_app_env "$SQLDIR"
wait_phase STREAMING 15 || bad "双向恢复场景启动超时"
del_point=$(api /api/points | jq -r '[.points[]|select(.kind=="TXN" and .change_count==3)][0].lsn')
[ -n "$del_point" ] && [ "$del_point" != "null" ] && ok "找到 1002 被删除的提交点: $del_point" \
  || bad "未找到 1002 删除提交点"
check "$(api "/api/directory?point=$del_point" | jq '[.artifacts[]|select(.artifact_no==1002)]|length')" \
      "0" "该旧提交点中 1002 不存在"
# 向后恢复
pv=$(post /api/restore/preview "{\"point\":\"$del_point\"}")
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$del_point\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$code" "200" "恢复到旧提交点成功"
check "$(psqlq 'select count(*) from artifacts where artifact_no=1002')" "0" \
      "恢复到旧点后 1002 被删除"
# 再向前恢复回原目标点
pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
check "$(jq -r '.summary.insert' <<< "$pv")" "1" "向前恢复预览：1002 将按重用后的值补回"
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$code" "200" "向前恢复回目标点成功"
check "$(psqlq "select service_name||'/'||version from artifacts where artifact_no=1002")" \
      "reborn/2" "1002 恢复为重用后的值"
for _ in $(seq 1 30); do
  chain=$(api /api/history/1002 | jq -r '[.history[].change_type]|join(",")')
  case "$chain" in *INSERT*DELETE*INSERT*) break ;; esac
  sleep 1
done
case "$chain" in
  BASELINE*DELETE*INSERT*DELETE*INSERT*)
    ok "两轮恢复后 1002 完整历史链保留: $chain" ;;
  *) bad "重用编号历史链在两轮恢复后不完整: $chain" ;;
esac
check "$(api "/api/directory?point=$del_point" | jq '[.artifacts[]|select(.artifact_no==1002)]|length')" \
      "0" "两轮恢复后旧提交点仍按当时事实展示（1002 不存在）"
check "$(api "/api/directory?point=$new_lsn" | jq '[.artifacts[]|select(.artifact_no==1002)]|length')" \
      "1" "第一轮恢复产生的新提交点仍可查"

# 8.8 恢复取不到表锁时快速失败：409 source_busy，整次拒绝，无部分恢复
stop_app; sleep 1
start_app_env "$SQLDIR" RESTORE_LOCK_TIMEOUT_MS=800
wait_phase STREAMING 15 || bad "锁争用场景启动超时"
psqlq "delete from artifacts where artifact_no=1002" >/dev/null
sleep 2
pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
check "$(jq -r '.summary.insert' <<< "$pv")" "1" "锁争用场景预览：1002 将被补回"
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
# 另一个会话持有 ROW EXCLUSIVE（写锁）6 秒，恢复的锁等待上限 0.8 秒
setsid nohup psql -h "$PGSOCK" -p "$PGPORT" -U postgres \
  -c "begin; lock table artifacts in row exclusive mode; select pg_sleep(6); commit;" \
  >/tmp/selftest-lockholder.log 2>&1 < /dev/null &
sleep 1.5
start_ns=$(date +%s)
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
elapsed=$(( $(date +%s) - start_ns ))
check "$code" "409" "并发写锁下恢复快速失败返回 409"
check "$(jq -r '.detail.code' /tmp/post-body.json)" "source_busy" "拒绝码为 source_busy"
[ "$elapsed" -le 3 ] && ok "锁等待按 RESTORE_LOCK_TIMEOUT_MS 快速超时（${elapsed}s）" \
                     || bad "锁等待未按超时快速失败（${elapsed}s）"
check "$(psqlq 'select count(*) from artifacts where artifact_no=1002')" "0" \
      "锁争用失败后源库无部分恢复"
check "$(api /api/points | jq -r --arg t "$target_lsn" '[.points[]|select(.lsn==$t)]|length')" \
      "1" "锁争用失败未产生历史提交点"
# 等外部锁释放后，重新预览确认可以成功
wait "$(jobs -p | tail -1)" 2>/dev/null || sleep 6
pv=$(post /api/restore/preview "{\"point\":\"$target_lsn\"}")
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$target_lsn\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$code" "200" "锁释放后重新预览并确认成功"
check "$(psqlq "select count(*) from artifacts where artifact_no=1002")" "1" "重试恢复补回 1002"
for _ in $(seq 1 20); do
  [ "$(api /api/progress | jq -r .last_commit_lsn)" != "$target_lsn" ] && break
  sleep 1
done
sleep 2

# 8.9 恢复到空目录后重启：幂等建表脚本不得凭空重播示例数据
stop_app; sleep 1
# 用一条源事务清空目录，验证应用重启重放建表脚本时不会“空表即播种”
psqlq "delete from artifacts" >/dev/null
sleep 2
check "$(psqlq 'select count(*) from artifacts')" "0" "源目录可被清空（恢复空目录的前提）"
stop_app; sleep 1
start_app_env "$SQLDIR"
wait_phase STREAMING 15 || bad "空目录重启场景启动超时"
check "$(psqlq 'select count(*) from artifacts')" "0" \
      "应用重启重放建表脚本时不会重新播种示例数据（空目录保持为空）"
check "$(api /api/progress | jq -r .phase)" "STREAMING" "空目录下捕获仍正常"

# 8.10 恢复到“空目录”提交点：目标为空时也整组一致
empty_point=$(api /api/points | jq -r '.points[-1].lsn')
check "$(api "/api/directory?point=$empty_point" | jq '.artifacts|length')" "0" \
      "已捕获一个目录为空的提交点"
psqlq "insert into artifacts values (6001,'after-empty','1','$SHA64')" >/dev/null
psqlq "insert into artifacts values (6002,'after-empty-2','2','$SHA64')" >/dev/null
sleep 2
pv=$(post /api/restore/preview "{\"point\":\"$empty_point\"}")
check "$(jq -r '.summary.delete' <<< "$pv")" "2" "预览：空目标将删除源中全部 2 行"
check "$(jq -r '.summary.insert' <<< "$pv")" "0" "预览：空目标无新增"
tok=$(jq -r .preview_token <<< "$pv"); ss=$(jq -r .source_state <<< "$pv"); tf=$(jq -r .target_fingerprint <<< "$pv")
code=$(post_code /api/restore/confirm \
  "{\"point\":\"$empty_point\",\"preview_token\":\"$tok\",\"expected_source_state\":\"$ss\",\"expected_target_fingerprint\":\"$tf\"}")
check "$code" "200" "恢复到空目录成功"
check "$(psqlq 'select count(*) from artifacts')" "0" "恢复后源目录为空"
for _ in $(seq 1 20); do
  [ "$(api /api/points | jq -r '.points[-1].lsn')" != "$empty_point" ] && break
  sleep 1
done
empty_restore_lsn=$(api /api/points | jq -r '.points[-1].lsn')
check "$(api "/api/directory?point=$empty_restore_lsn" | jq '.artifacts|length')" "0" \
      "恢复为空目录后的新提交点目录为空"
check "$(api /api/history/6001 | jq -r '[.history[]|select(.change_type=="DELETE")]|length')" \
      "1" "恢复删除的 6001 在历史中留有记录"

echo
echo "================ 自测结果: $PASS passed / $FAIL failed ================"
[ "$FAIL" -eq 0 ]
