"""源 PostgreSQL 访问：固定结构的增/改/删、快照基线、复制槽推进。

所有写接口都只操作 artifacts 表的四列固定结构，不接受任意 SQL。
"""
from __future__ import annotations

from contextlib import contextmanager
from typing import Any, Iterator

import psycopg2
import psycopg2.extras

from .config import Settings
from .restore import (
    RestoreBusy,
    RestoreNoop,
    RestoreConflict,
    RestoreVerificationError,
    directory_fingerprint,
    source_state_signature,
)

FIXED_COLUMNS = ("artifact_no", "service_name", "version", "sha256")


class SourceError(Exception):
    pass


class SourceRestoreFailed(SourceError):
    """恢复事务提交前失败，事务已整体回滚。"""


class SourceDB:
    def __init__(self, settings: Settings) -> None:
        self._settings = settings

    @contextmanager
    def connect(self) -> Iterator[psycopg2.extensions.connection]:
        conn = psycopg2.connect(self._settings.pg_dsn)
        try:
            yield conn
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            conn.close()

    def ensure_schema(self) -> None:
        """幂等建表/补触发器；只在表不存在时播种示例数据。"""
        import os

        sql_path = os.path.join(
            os.path.dirname(os.path.dirname(__file__)), "init", "01_schema.sql"
        )
        with self.connect() as conn, conn.cursor() as cur:
            with open(sql_path, "r", encoding="utf-8") as fh:
                cur.execute(fh.read())

    # ------------------------------------------------------------- 业务写入
    def apply_operations(self, operations: list[dict[str, Any]]) -> dict[str, Any]:
        """成组修改源目录：全部操作在同一个源事务里，要么全成功要么全回滚。"""
        inserted = updated = deleted = 0
        with self.connect() as conn, conn.cursor() as cur:
            for op in operations:
                kind = op["op"]
                if kind == "insert":
                    cur.execute(
                        "INSERT INTO artifacts(artifact_no, service_name, version,"
                        " sha256) VALUES (%s, %s, %s, %s)",
                        (
                            op["artifact_no"],
                            op["service_name"],
                            op["version"],
                            op["sha256"],
                        ),
                    )
                    inserted += 1
                elif kind == "update":
                    cur.execute(
                        "UPDATE artifacts SET service_name=%s, version=%s,"
                        " sha256=%s WHERE artifact_no=%s",
                        (
                            op["service_name"],
                            op["version"],
                            op["sha256"],
                            op["artifact_no"],
                        ),
                    )
                    if cur.rowcount == 0:
                        raise SourceError(
                            f"UPDATE 失败：artifact_no={op['artifact_no']} 不存在"
                        )
                    updated += 1
                elif kind == "delete":
                    cur.execute(
                        "DELETE FROM artifacts WHERE artifact_no=%s",
                        (op["artifact_no"],),
                    )
                    if cur.rowcount == 0:
                        raise SourceError(
                            f"DELETE 失败：artifact_no={op['artifact_no']} 不存在"
                        )
                    deleted += 1
                else:  # pydantic 已拦截，这里只是防御
                    raise SourceError(f"不支持的操作类型: {kind}")
        return {"inserted": inserted, "updated": updated, "deleted": deleted}

    def list_artifacts(self) -> list[dict[str, Any]]:
        with self.connect() as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT artifact_no, service_name, version, sha256"
                " FROM artifacts ORDER BY artifact_no"
            )
            return [dict(zip(FIXED_COLUMNS, row)) for row in cur.fetchall()]

    # ------------------------------------------------------------- 源目录状态
    def _read_state(self, cur: psycopg2.extensions.cursor) -> tuple[
        list[dict[str, Any]], str
    ]:
        """在已持有锁的事务里读取整张目录及其状态签名。

        状态签名覆盖：
        - 四列固定值的内容指纹；
        - 每行的事务行版本（xmin），识别“改回原值”“按原值重建”；
        - 目录变更序号（catalog_change_seq），由触发器在每次普通写时
          自增，识别“新增后又删除”这类净零变化。

        变更序号来自 artifacts 表上的触发器/序列表，预览与确认都在
        各自事务内读取同一份已提交值；它只随普通写变化，恢复事务自身
        会先核对再写，不会污染指纹。缺失时退化为 NULL（只靠内容+行版本）。
        """
        cur.execute(
            "SELECT artifact_no, service_name, version, sha256,"
            " xmin::text::bigint FROM artifacts ORDER BY artifact_no"
        )
        raw = cur.fetchall()
        rows = [dict(zip(FIXED_COLUMNS, r[:4])) for r in raw]
        xmins = [(int(r[0]), int(r[4])) for r in raw]
        return rows, source_state_signature(
            rows, xmins, self._read_change_seq(cur)
        )

    @staticmethod
    def _read_change_seq(cur: psycopg2.extensions.cursor) -> int:
        """读取目录变更序号；旧库未安装触发器时返回 -1。

        用 to_regclass 探测，绝不在恢复路径上执行 DDL。
        """
        cur.execute("SELECT to_regclass('artifact_directory_seq')")
        if cur.fetchone()[0] is None:
            return -1
        cur.execute("SELECT last_value FROM artifact_directory_seq")
        return int(cur.fetchone()[0])

    def preview_state(self) -> dict[str, Any]:
        """取当前源目录的一致性快照与状态指纹。

        先短暂持有 SHARE 表锁：SHARE 与所有写事务持有的 ROW EXCLUSIVE
        互斥，因此拿到锁后、提交前不会再有源目录写入完成。READ COMMITTED
        下锁后的查询读到的是最新已提交状态，内容与变更序号对应同一时刻。
        拿不到锁（有长事务在写）就明确报“源库忙”，不返回可能失真的预览。
        """
        timeout = max(100, int(self._settings.restore_lock_timeout_ms))
        with self.connect() as conn, conn.cursor() as cur:
            cur.execute(f"SET LOCAL lock_timeout = {timeout}")
            try:
                cur.execute("LOCK TABLE artifacts IN SHARE MODE")
            except psycopg2.Error as exc:
                raise RestoreBusy(
                    "源目录正在被其他事务修改，暂时无法生成一致预览，"
                    "请稍后重试"
                ) from exc
            rows, signature = self._read_state(cur)
            return {
                "rows": rows,
                "signature": signature,
            }

    def restore_directory(
        self,
        target_rows: list[dict[str, Any]],
        expected_source_signature: str,
        expected_target_fingerprint: str,
    ) -> dict[str, Any]:
        """在一个源事务内把整张目录恢复为 target_rows。

        流程：短暂等锁 → SHARE ROW EXCLUSIVE 锁表（阻断并发写）→
        核对预览指纹 → 删除/更新/插入 → 事务内回读校验 → 提交。
        任何异常（含校验失败）都会让整个事务回滚，不留下部分恢复。
        """
        timeout = max(100, int(self._settings.restore_lock_timeout_ms))
        target_fp = directory_fingerprint(target_rows)
        if target_fp != expected_target_fingerprint:
            # 目标点内容与预览时不一致（历史库被替换等）：直接拒绝
            raise RestoreConflict("目标提交点内容已变化，请重新预览")

        try:
            with self.connect() as conn, conn.cursor() as cur:
                cur.execute(f"SET LOCAL lock_timeout = {timeout}")
                try:
                    # 与自身及所有普通写事务互斥：拿到锁后源目录不会被并发修改
                    cur.execute(
                        "LOCK TABLE artifacts IN SHARE ROW EXCLUSIVE MODE"
                    )
                except psycopg2.Error as exc:
                    raise RestoreBusy(
                        "源目录正在被其他事务修改，无法取得恢复锁，请稍后重试"
                    ) from exc

                current_rows, signature = self._read_state(cur)
                if signature != expected_source_signature:
                    raise RestoreConflict(
                        "预览之后源目录已被普通 SQL 或其他网页操作改变，"
                        "本次恢复已整次拒绝；请重新预览差异后再确认"
                    )

                from .restore import diff_directories, has_changes

                diff = diff_directories(target_rows, current_rows)
                if not has_changes(diff):
                    raise RestoreNoop("源目录已与目标提交点一致，无需恢复")

                mutated = 0
                fail_after = int(self._settings.test_restore_fail_after)
                for row in diff["delete"]:
                    cur.execute(
                        "DELETE FROM artifacts WHERE artifact_no=%s",
                        (row["artifact_no"],),
                    )
                    mutated += 1
                    self._maybe_fail(mutated, fail_after)
                for item in diff["update"]:
                    after = item["after"]
                    cur.execute(
                        "UPDATE artifacts SET service_name=%s, version=%s,"
                        " sha256=%s WHERE artifact_no=%s",
                        (
                            after["service_name"],
                            after["version"],
                            after["sha256"],
                            after["artifact_no"],
                        ),
                    )
                    if cur.rowcount != 1:
                        raise SourceRestoreFailed(
                            f"恢复 UPDATE 影响行数异常: {after['artifact_no']}"
                        )
                    mutated += 1
                    self._maybe_fail(mutated, fail_after)
                for row in diff["insert"]:
                    cur.execute(
                        "INSERT INTO artifacts(artifact_no, service_name,"
                        " version, sha256) VALUES (%s, %s, %s, %s)",
                        (
                            row["artifact_no"],
                            row["service_name"],
                            row["version"],
                            row["sha256"],
                        ),
                    )
                    mutated += 1
                    self._maybe_fail(mutated, fail_after)

                # 事务自己的 xid：与逻辑复制流里的 BEGIN xid 对齐（低 32 位）
                cur.execute("SELECT (txid_current() & 4294967295)::bigint")
                xid = int(cur.fetchone()[0])

                # 提交前在事务内回读：内容必须精确等于目标目录
                cur.execute(
                    "SELECT artifact_no, service_name, version, sha256"
                    " FROM artifacts ORDER BY artifact_no"
                )
                verify_rows = [
                    dict(zip(FIXED_COLUMNS, r)) for r in cur.fetchall()
                ]
                verify_fp = directory_fingerprint(verify_rows)
                if verify_fp != target_fp:
                    raise RestoreVerificationError(
                        "恢复后回读校验失败，事务已整体回滚"
                    )
                return {
                    "xid": xid,
                    "inserted": len(diff["insert"]),
                    "updated": len(diff["update"]),
                    "deleted": len(diff["delete"]),
                    "result_fingerprint": verify_fp,
                    "target_fingerprint": target_fp,
                }
        except (RestoreConflict, RestoreNoop, RestoreVerificationError,
                SourceRestoreFailed):
            raise
        except psycopg2.Error as exc:
            # 死锁、锁超时、序列化失败等并发错误：整体回滚，提示重试
            if exc.pgcode in ("40P01", "55P03", "40001"):
                raise RestoreBusy(
                    f"源库并发冲突（{exc.pgcode}），本次恢复已整体回滚，"
                    "请重新预览后重试"
                ) from exc
            raise SourceRestoreFailed(f"恢复事务失败，已整体回滚: {exc}") from exc

    @staticmethod
    def _maybe_fail(mutated: int, fail_after: int) -> None:
        """测试钩子：在第 N 个变更执行后抛错，验证整组回滚（默认关闭）。"""
        if fail_after and mutated >= fail_after:
            raise SourceRestoreFailed(
                f"测试注入失败：第 {mutated} 个变更后中止，事务应整体回滚"
            )

    # ------------------------------------------------------------- 复制槽
    def slot_exists(self, slot_name: str) -> bool:
        with self.connect() as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT 1 FROM pg_replication_slots WHERE slot_name=%s",
                (slot_name,),
            )
            return cur.fetchone() is not None

    def create_slot_with_snapshot(
        self, slot_name: str
    ) -> tuple[str, psycopg2.extensions.connection, str]:
        """创建逻辑复制槽并返回 (consistent_point LSN, 持有快照的连接, snapshot_id)。

        在一条普通连接的事务里先建槽（拿到槽的一致性 LSN），再
        pg_export_snapshot() 导出同一时刻快照；事务在基线读取完成前保持
        打开，另一条普通连接 SET TRANSACTION SNAPSHOT 复用该快照做基线，
        保证基线与复制流起点严格一致。兼容 PG 14/15/16。
        """
        conn = psycopg2.connect(self._settings.pg_dsn)
        conn.autocommit = False
        cur = conn.cursor()
        try:
            cur.execute("BEGIN")
            cur.execute(
                "SELECT lsn::text FROM pg_create_logical_replication_slot(%s, %s)",
                (slot_name, "test_decoding"),
            )
            consistent_lsn = cur.fetchone()[0]
            cur.execute("SELECT pg_export_snapshot()")
            snapshot_id = cur.fetchone()[0]
        except Exception:
            try:
                conn.close()
            except Exception:
                pass
            raise
        return consistent_lsn, conn, snapshot_id

    def baseline_rows_using_snapshot(self, snapshot_id: str) -> list[tuple]:
        """在普通连接上复用导出快照，读取基线时刻整目录。"""
        conn = psycopg2.connect(self._settings.pg_dsn)
        try:
            conn.autocommit = False
            with conn.cursor() as cur:
                cur.execute("BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ")
                cur.execute("SET TRANSACTION SNAPSHOT %s", (snapshot_id,))
                cur.execute(
                    "SELECT artifact_no, service_name, version, sha256"
                    " FROM artifacts ORDER BY artifact_no"
                )
                rows = cur.fetchall()
            conn.rollback()  # 只读事务，回滚即可释放快照引用
            return rows
        finally:
            conn.close()
