# 制品目录历史查询与恢复服务

发布值班工程师追查“误上线时制品目录实际指向哪个版本”的历史查询系统，
并支持把源 PostgreSQL 的整张制品目录**恢复到选定的已捕获提交点**。
源目录（制品编号 / 服务名 / 版本 / SHA-256）通过**一致基线 + 逻辑复制**
被完整捕获到本地 SQLite 仅增日志，可按任意已捕获提交点回看整张目录，
支持删除后编号重用、多行事务整体可见。

## 1. 架构与正确性设计

```
PostgreSQL 源库 (artifacts 固定四列)
   │  ① 建逻辑复制槽 test_decoding + pg_export_snapshot 导出一致性快照
   │  ② 另开连接 SET TRANSACTION SNAPSHOT 复用快照做整表基线
   │  ③ 从槽 LSN 持续消费逻辑变更流（walsender）
   ▼
捕获工作线程（FastAPI 进程内 daemon thread）
   │  每个源事务：先整体写 SQLite（行变更 + 提交点同一事务）
   │              落盘成功后才 send_feedback 推进源端槽位
   ▼
SQLite 历史库（WAL，仅增不改）  ←→  FastAPI 网页 / JSON API
   ▲
   └─ 恢复：把整张源目录改回选定提交点（一个新的普通源事务，随即被捕获）
```

### 关键不变量

| 需求 | 实现方式 |
| --- | --- |
| 一致基线，普通 SQL 不中断 | 建槽与 `pg_export_snapshot()` 在同一事务完成；基线用 `SET TRANSACTION SNAPSHOT` 读一致性快照，源库无需停机、普通读写照常提交 |
| 基线前开始、基线后提交的事务不漏 | 该事务对导出快照不可见（不进基线），但其提交记录的 LSN 晚于槽起始 LSN，必然出现在逻辑流中被补捕获（自测第 2 组确定性验证） |
| 多行事务整体可见 | 一个源事务的全部行变更与提交点在**同一个 SQLite 事务**落盘，不存在半条事务 |
| 删除后重用编号保留旧历史 | `artifact_history` 仅追加，每行带 `change_type` 与提交点；按编号取“最后一条 ≤ 查询点”的记录重建目录，DELETE 与后续 INSERT 各自留痕 |
| 源断连 / 强杀重启后续接 | 复制槽持久化在源库；应用重启从槽位重放，SQLite 以源事务 xid 为主键幂等去重；断线自动指数/固定退避重连 |
| 不确认尚未落盘的更改 | 严格“先 SQLite commit，后 `send_feedback(flush_lsn=...)`”；keepalive 与无关消息一律不回送反馈。自测断言槽 `confirmed_flush_lsn` 永不超前已落盘提交点 |
| 初始化未完成不开放历史 | 状态机 `INITIALIZING → STREAMING / ERROR`；未到 STREAMING 时 `/api/points`、`/api/directory`、`/api/history/*` 一律 503 |
| 固定结构的增改删 | 网页/API 只接受 `insert/update/delete` 三类操作，pydantic 判别联合按 `op` 分流，仅四列，sha256 强制 64 位十六进制；无任何 DDL/任意 SQL 通道 |

### 源目录恢复的正确性设计

恢复不是“直接改历史库”，而是**在源库上再提交一个普通事务**，由逻辑复制
照常捕获，因此历史仍只有“捕获到的事实”这一个来源。

| 需求 | 实现方式 |
| --- | --- |
| 先展示目标与当前源目录的增删改差异 | `POST /api/restore/preview` 只读预览：按四列比较目标提交点整目录与源目录现状，返回 `insert/update/delete` 明细与变化列；同时签发一次性预览令牌 |
| 确认时源目录已被改变则整次拒绝 | 预览记录源目录**状态指纹**：四列内容指纹 + 每行 `xmin` 行版本 + `artifact_directory_seq` 变更序号（表上语句级触发器自增）。确认时在源事务内取表锁后重算，任一不符返回 409 `preview_stale`，绝不覆盖新变更 |
| 不覆盖预览后的新变更 | 校验先于任何写入；拒绝路径不执行任何源库写语句。普通 SQL 与网页操作（都经该表）均可被识别，含“改成别的值再改回”“新增又删除”这类内容净零的变化 |
| 恢复整张目录，任一步失败不留部分恢复 | 全部删除/更新/插入在**一个源事务**内完成；提交前事务内回读整目录并与目标指纹比对，不符即抛错；任何异常都走 `rollback`，源库逐字节不变 |
| 作为新事务进入原捕获历史 | 恢复事务提交后由复制槽捕获，产生新的提交点与变更行；恢复不直接写历史表，崩溃也无法造成“历史已改、源未改” |
| 旧提交点与删除后重用编号记录继续可查 | 历史库仍仅追加；恢复只是在链尾新增 INSERT/UPDATE/DELETE，按提交点重建目录的逻辑不变 |
| 源库已恢复但捕获未跟上时分别说明 | 确认响应把 `source.state=restored` 与 `history.state=pending/captured` 分开返回；`GET /api/restore/status?xid=` 可反复查询，pending 时明确提示“历史稍后追平”，不提前声称历史已更新 |

恢复审计账本 `restore_ledger` 记录每次预览确认的成功/拒绝（目标点、指纹、
源事务 xid、增删改数量、拒绝码），被拒绝的尝试同样留痕，网页可查。

### 关于并发

- 预览先短暂持有 `SHARE` 表锁再读取：`SHARE` 与所有写事务持有的
  `ROW EXCLUSIVE` 互斥，保证读到的目录与变更序号对应同一时刻。
- 恢复用 `LOCK TABLE artifacts IN SHARE ROW EXCLUSIVE MODE`，与普通写互斥；
  等待上限由 `RESTORE_LOCK_TIMEOUT_MS` 控制（默认 3s）。拿不到锁即返回
  409 `source_busy`，不排队、不部分执行。
- 死锁/序列化失败（`40P01`/`40001`/`55P03`）统一转为“整体回滚 + 提示重试”。

### SQLite 表结构（`/data/history.db`）

- `capture_state`：阶段、槽名、基线 LSN、最近提交点/消息 LSN、错误信息。
- `txns`：源事务 xid（主键）、提交 LSN、提交时间。
- `artifact_history`：仅增变更链（BASELINE/INSERT/UPDATE/DELETE），带 xid、
  提交 LSN 与数值化 LSN，支持按提交点过滤与编号重建。
- `restore_ledger`：恢复审计账本（成功/拒绝、目标点、指纹、源事务 xid）。

## 2. 用 Docker Compose 启动（交付方式）

```bash
docker compose up --build
# 网页：http://localhost:8000/
# 源 PostgreSQL：localhost:5432（user/pass/db = postgres/postgres/postgres）
```

- `postgres` 服务：`postgres:16-bookworm`，已开启 `wal_level=logical`，
  命名卷 `pgdata` 持久化；首次启动自动执行 `init/01_schema.sql`
  建表并播种 3 行示例数据（仅建表时播种一次；应用重启重放脚本不会
  因表为空而重新播种，恢复到空目录不会被悄悄填回示例数据）。
- `app` 服务：本仓库构建的 Python 3.12 镜像，命名卷 `historydata`
  挂载到 `/data` 持久化 SQLite；`restart: unless-stopped`，源库健康检查
  通过后才启动。
- 两侧均为命名卷，`docker compose down` 不丢数据，`down -v` 才清空。

## 3. 网页功能（单页应用，无前端构建）

1. **捕获进度**：阶段徽章、复制槽、基线/最近提交 LSN、已捕获事务数、
   历史行数、最近错误，3 秒自动刷新。
2. **成组修改源目录**：动态增删 insert/update/delete 行，整组在一个源事务
   提交；任一操作失败整组回滚。
3. **提交点回看**：列出 BASELINE 与每个源事务提交点（LSN、xid、时间、
   变更行数），点击任一行即查看该时刻整张目录。
4. **恢复源目录到已捕获提交点**：从下拉框选择提交点 → “预览差异”
   （增/改/删三张表，修改行高亮变化列并显示“当前值 → 目标值”）→ 核对后
   “确认恢复”。确认成功后页面把**当前源状态**与**历史状态**分栏展示；
   捕获未跟上时显示“历史待追平”并可点“刷新恢复状态”，不把源已恢复
   说成历史已更新。
5. **单编号完整历史**：含 BASELINE/INSERT/UPDATE/DELETE 全链，
   直观验证“删除后重用编号，旧历史保留”。
6. **恢复审计账本**：每次恢复的成功/拒绝、目标点、xid、增删改数量与拒绝原因。

## 4. HTTP API

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/progress` | 捕获状态与进度（初始化期也可用） |
| GET | `/api/source/artifacts` | 源库当前目录 |
| POST | `/api/source/operations` | 成组增改删，单源事务，失败整组回滚 |
| GET | `/api/points` | 全部可查询提交点（未就绪时 503） |
| GET | `/api/directory?point=0/16B3748` | 该提交点（含）的整目录 |
| GET | `/api/history/{artifact_no}` | 单编号完整变更链 |
| POST | `/api/restore/preview` | 只读预览恢复差异，返回令牌与两个指纹 |
| POST | `/api/restore/confirm` | 按预览在一个源事务内恢复；指纹不符 409 整次拒绝 |
| GET | `/api/restore/status?xid=742` | 按恢复事务 xid 查源/历史两侧状态 |
| GET | `/api/restores` | 恢复审计账本（含被拒绝的尝试） |

请求示例：

```bash
curl -X POST localhost:8000/api/source/operations -H 'Content-Type: application/json' -d '{
  "operations": [
    {"op":"insert","artifact_no":1004,"service_name":"cart-svc","version":"3.1.0",
     "sha256":"abcd1234abcd1234abcd1234abcd1234abcd1234abcd1234abcd1234abcd1234"},
    {"op":"delete","artifact_no":1003}
  ]}'
curl 'localhost:8000/api/directory?point=0/16B3748'

# 恢复：先预览
curl -X POST localhost:8000/api/restore/preview \
  -H 'Content-Type: application/json' -d '{"point":"0/16B3748"}' > /tmp/pv.json
# 人工核对 /tmp/pv.json 里的 diff 后确认（令牌与指纹缺一不可）
curl -X POST localhost:8000/api/restore/confirm -H 'Content-Type: application/json' -d "{
  \"point\": \"$(jq -r .point /tmp/pv.json)\",
  \"preview_token\": \"$(jq -r .preview_token /tmp/pv.json)\",
  \"expected_source_state\": \"$(jq -r .source_state /tmp/pv.json)\",
  \"expected_target_fingerprint\": \"$(jq -r .target_fingerprint /tmp/pv.json)\"}"
# 捕获追平情况可反复查询
curl 'localhost:8000/api/restore/status?xid=742'
```

恢复相关拒绝码：`preview_stale`（预览后源目录已变，整次拒绝）、
`preview_missing`/`preview_mismatch`（令牌过期或参数被篡改）、
`source_busy`（并发写锁下超时）、`no_changes`（源已与目标一致）。

## 5. 自测

### 5.1 解析器与恢复逻辑单元测试

```bash
python3 -m unittest tests.test_decoder tests.test_restore -v
```

覆盖 BEGIN/COMMIT、带空格与转义引号的值、DELETE 仅主键、其他表/DDL 忽略；
以及目录指纹（顺序无关、长度前缀防歧义）、增删改差异计算、状态指纹能识别
“改回原值/新增又删除”的净零变化、预览令牌绑定全部输入。

### 5.2 端到端自测（94 项断言）

`tests/selftest.sh` 在本机自动拉起一个便携 PostgreSQL（不依赖 Docker）、
启停应用并完成全链路验证：

```bash
# 可选：指定本机 PostgreSQL 二进制位置
export PGBIN=/path/to/postgresql/bin PGCLIENT=/path/to/client/bin
bash tests/selftest.sh
```

覆盖场景：

1. 初始化窗口历史接口 503，完成后 STREAMING 与基线目录正确；
2. **跨基线事务**：通过应用内置测试钩子
   （`TEST_INFLIGHT_ARTIFACT_NO` 环境变量，默认关闭）确定性构造
   “基线快照点之后打开、基线落盘之后提交”的事务，断言不进基线、
   不被遗漏、在其提交点可见；
3. 多行事务只产生一个提交点、同事务插入/删除同时生效；
4. 删除后重用编号，旧历史链完整（BASELINE,DELETE,INSERT）；
5. 失败整组回滚、非法 sha256/非法 LSN 参数校验；
6. `kill -9` 强杀应用后重启：事务数不重复、最后更新仍在、
   槽 `confirmed_flush_lsn` 不超前已落盘 LSN、续接后新变更继续捕获；
7. 源 PostgreSQL 重启后应用自动重连恢复 STREAMING，恢复后变更不丢；
8. SQLite 与 PostgreSQL 数据目录均落盘持久化；
9. **恢复**：预览差异正确；预览后普通 SQL 改动 → 409 且不覆盖；
   预览后网页操作改动 → 409 且不覆盖；篡改指纹/伪造令牌/非法点被拒；
   注入失败 → 500 且源目录逐字节不变、无新提交点；正常恢复 → 源目录
   与目标一致、捕获未跟上前历史不提前变化、追平后成为新提交点且旧点与
   重用编号历史仍可查；**双向恢复**（先回旧点再回新点）后
   `BASELINE,DELETE,INSERT,DELETE,INSERT` 完整链仍逐条保留；并发写锁下
   快速 409 `source_busy` 且无部分恢复，锁释放后重试成功；恢复到空目录后
   重启不重播示例数据；恢复到“空目录提交点”也整组一致并成为新提交点。

最近一次结果：**94 passed / 0 failed**。

## 6. 配置（环境变量）

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `PG_DSN` | 本地开发 DSN | 源库 libpq 连接串，Compose 中指向 `postgres` 服务 |
| `SQLITE_PATH` | `/tmp/capture/history.db` | 历史库路径（Compose 中为 `/data/history.db`） |
| `REPLICATION_SLOT` | `artifacts_history_slot` | 逻辑复制槽名 |
| `SOURCE_TABLE` | `artifacts` | 捕获的源表（结构固定） |
| `REPL_STATUS_INTERVAL_S` | `5` | 复制协议 keepalive 间隔 |
| `REPL_RECONNECT_BACKOFF_S` | `2` | 断线重连退避秒数 |
| `RESTORE_LOCK_TIMEOUT_MS` | `3000` | 恢复/预览等待源表锁上限，超时返回 409 |
| `CAPTURE_INIT_SLEEP_MS` | `0` | 测试钩子：拉长初始化窗口 |
| `TEST_INFLIGHT_ARTIFACT_NO` | `0`(关) | 测试钩子：跨基线事务编号 |
| `TEST_INFLIGHT_SLEEP_S` | `3` | 测试钩子：在途事务持有秒数 |
| `TEST_RESTORE_FAIL_AFTER` | `0`(关) | 测试钩子：第 N 个恢复变更后注入失败 |
| `TEST_CAPTURE_COMMIT_DELAY_MS` | `0`(关) | 测试钩子：落盘前延迟，观察历史待追平 |

## 7. 已知边界 / 未完成项

- 逻辑解码使用 PostgreSQL 内置 `test_decoding`（无需安装插件），解析器
  依赖本项目固定的四列结构；表结构变更不在支持范围内（需求明确禁止 DDL）。
- 历史库为单进程 SQLite，适合值班排查类读多写少场景；如需多副本水平扩展
  需更换存储层。
- 复制槽若被人工从源库删除，应用进入 ERROR 并在 `/api/progress` 暴露，
  不会自动重建（重建会使旧 LSN 失效，需人工确认后清空历史库重新基线）。
- 恢复只支持把目录恢复到**已捕获提交点**；不支持恢复“某个未提交状态”，
  也不支持只恢复单个编号（按需求整张目录恢复）。
- 预览令牌保存在进程内存、有效期 15 分钟；应用重启后需重新预览。
- `artifact_directory_seq` 由 `init/01_schema.sql` 创建；对未安装该序列的
  既有库，状态指纹退化为“内容 + 行版本”，仍能识别改值/增删，但“改成别的值
  再改回”且行版本未被回收时理论上可能漏判；用当前脚本建库/升级即可获得完整保护。
- 沙箱环境未提供 Docker，Compose 文件未经本机 `docker compose` 实跑，
  但应用本体已用同等配置在本机 PostgreSQL 15 + uvicorn 下完成全部端到端
  验证（94 项）；Compose 镜像基于官方 `python:3.12-slim` 与
  `postgres:16-bookworm`。触发器/序列/`xmin` 用法在 PG 15 已验证，
  PG 16 语法一致但本环境未实跑。
