"""恢复源目录的纯逻辑：目录规范化、内容/状态指纹、差异计算、预览令牌。

内容指纹覆盖整张目录的四列固定值（按 artifact_no 排序、长度前缀编码），
因此普通 SQL 或其他网页操作造成的任何增/改/删都会改变指纹。预览时记录
源目录状态指纹；确认时在源事务内、持有表锁的情况下重新计算并比对，
不一致就整次拒绝，绝不覆盖预览之后出现的新变更。
"""
from __future__ import annotations

import hashlib
from typing import Any, Iterable, Mapping

FIELDS = ("artifact_no", "service_name", "version", "sha256")


class RestoreConflict(Exception):
    """预览之后源目录或目标目录发生变化，整次拒绝。"""

    code = "preview_stale"


class RestoreBusy(RestoreConflict):
    """源目录正被并发事务修改，无法在限定时间内取得一致性视图。"""

    code = "source_busy"


class RestoreNoop(Exception):
    """源目录已经与目标提交点一致，无需恢复。"""

    code = "no_changes"


class RestoreVerificationError(Exception):
    """恢复写入后的回读校验失败（事务会整体回滚）。"""

    code = "verification_failed"


def normalize_rows(rows: Iterable[Mapping[str, Any]]) -> list[dict[str, Any]]:
    """只保留固定四列，统一类型并按制品编号排序，便于比较与哈希。"""
    out = [
        {
            "artifact_no": int(row["artifact_no"]),
            "service_name": str(row["service_name"]),
            "version": str(row["version"]),
            "sha256": str(row["sha256"]),
        }
        for row in rows
    ]
    out.sort(key=lambda r: r["artifact_no"])
    return out


def directory_fingerprint(rows: Iterable[Mapping[str, Any]]) -> str:
    """整张目录的规范化 SHA-256 指纹（与行顺序无关，对内容敏感）。"""
    digest = hashlib.sha256()
    digest.update(b"artifacts-directory-v1\0")
    for row in normalize_rows(rows):
        digest.update(b"row\0")
        for field in FIELDS:
            if field == "artifact_no":
                raw = b"i" + str(row[field]).encode("ascii")
            else:
                raw = b"s" + row[field].encode("utf-8")
            digest.update(len(raw).to_bytes(8, "big"))
            digest.update(raw)
    return digest.hexdigest()


def diff_directories(
    target: Iterable[Mapping[str, Any]],
    current: Iterable[Mapping[str, Any]],
) -> dict[str, list[dict[str, Any]]]:
    """比较目标（历史提交点）与当前源目录。

    insert：目标有、源没有 -> 恢复时新增
    delete：源有、目标没有 -> 恢复时删除
    update：两边都有但四列有差异 -> 恢复时改回目标值
    """
    target_map = {r["artifact_no"]: r for r in normalize_rows(target)}
    current_map = {r["artifact_no"]: r for r in normalize_rows(current)}

    inserts = [target_map[no] for no in sorted(target_map.keys() - current_map.keys())]
    deletes = [current_map[no] for no in sorted(current_map.keys() - target_map.keys())]
    updates: list[dict[str, Any]] = []
    for no in sorted(target_map.keys() & current_map.keys()):
        before = current_map[no]
        after = target_map[no]
        if before != after:
            updates.append(
                {
                    "artifact_no": no,
                    "before": before,
                    "after": after,
                    "changed_fields": [
                        field
                        for field in FIELDS
                        if field != "artifact_no" and before[field] != after[field]
                    ],
                }
            )
    return {"insert": inserts, "update": updates, "delete": deletes}


def has_changes(diff: Mapping[str, list[Any]]) -> bool:
    return any(diff[k] for k in ("insert", "update", "delete"))


def source_state_signature(
    rows: Iterable[Mapping[str, Any]],
    xmins: Iterable[tuple[int, int]],
    change_seq: int,
) -> str:
    """源目录“状态”指纹：内容 + 行版本 + 目录变更序号。

    仅比内容不足以发现“预览后又被改回原值”或“新增后又删除”这类
    净零变化；行版本与变更序号能让确认时发现任何并发写，从而整次拒绝。
    行版本是 32 位 xid，回卷后可能重复，但配合单调递增的变更序号，
    误判概率可忽略；误判方向是“多拒绝”，不会覆盖新变更。
    """
    normalized = normalize_rows(rows)
    digest = hashlib.sha256()
    digest.update(b"artifacts-source-state-v1\0")
    digest.update(directory_fingerprint(normalized).encode("ascii"))
    digest.update(b"\0xmin\0")
    for artifact_no, xmin in sorted((int(a), int(x)) for a, x in xmins):
        digest.update(f"{artifact_no}:{xmin};".encode("ascii"))
    digest.update(b"\0seq\0")
    digest.update(str(int(change_seq)).encode("ascii"))
    return digest.hexdigest()


def preview_token(point: str, target_fingerprint: str,
                  source_fingerprint: str) -> str:
    """把预览时的目标点、目标指纹、源目录指纹绑定成一个无状态令牌。"""
    raw = "\0".join(
        ("restore-preview-v1", point, target_fingerprint, source_fingerprint)
    )
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()
