"""FastAPI 历史查询网页：源目录成组修改、提交点查询、捕获进度。

初始化未完成（phase != STREAMING）时，所有历史查询接口返回 503，
不对外开放尚未完整的历史；源目录修改走源库自身事务，不受此限制。
"""
from __future__ import annotations

import logging
import os
import threading
import time
from contextlib import asynccontextmanager
from typing import Annotated, Any, Literal, Union

from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, Field, field_validator

from .capture import CaptureWorker
from .config import settings
from .restore import (
    RestoreBusy,
    RestoreConflict,
    RestoreNoop,
    RestoreVerificationError,
    diff_directories,
    directory_fingerprint,
    has_changes,
    normalize_rows,
    preview_token,
)
from .source import SourceDB, SourceError, SourceRestoreFailed
from .storage import HistoryStore, lsn_to_num

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
)
log = logging.getLogger("web")

SHA256_RE = r"^[0-9a-fA-F]{64}$"


def _check_sha(v: str) -> str:
    import re

    if not re.match(SHA256_RE, v):
        raise ValueError("sha256 必须是 64 位十六进制")
    return v


class _Columns(BaseModel):
    """增/改共用的四列固定字段，严格拒绝额外列。"""

    artifact_no: int = Field(gt=0)
    service_name: str = Field(min_length=1, max_length=200)
    version: str = Field(min_length=1, max_length=100)
    sha256: str

    @field_validator("sha256")
    @classmethod
    def _sha(cls, v: str) -> str:
        return _check_sha(v)


class InsertOp(_Columns):
    op: Literal["insert"]


class UpdateOp(_Columns):
    op: Literal["update"]


class DeleteOp(BaseModel):
    op: Literal["delete"]
    artifact_no: int = Field(gt=0)


AnyOp = Annotated[
    Union[InsertOp, UpdateOp, DeleteOp], Field(discriminator="op")
]


class BatchRequest(BaseModel):
    operations: list[AnyOp] = Field(min_length=1)


class RestorePreviewRequest(BaseModel):
    point: str = Field(min_length=1, max_length=32)


class RestoreConfirmRequest(BaseModel):
    """确认恢复：必须带上预览返回的令牌与两个指纹，缺一不可。

    expected_source_state 是预览时源目录的状态指纹（内容 + 行版本 + 变更
    序号）；确认时在源事务内重新计算，不一致即整次拒绝。
    expected_target_fingerprint 绑定预览时看到的目标目录内容。
    """

    point: str = Field(min_length=1, max_length=32)
    preview_token: str = Field(min_length=64, max_length=64)
    expected_source_state: str = Field(min_length=64, max_length=64)
    expected_target_fingerprint: str = Field(min_length=64, max_length=64)


store = HistoryStore(settings.sqlite_path)
source = SourceDB(settings)
worker = CaptureWorker(store, source, settings)

# 预览簿记：令牌 -> 预览信息。确认时校验令牌存在、同进程、未过期。
PREVIEW_TTL_S = 15 * 60
_previews: dict[str, dict[str, Any]] = {}
_previews_lock = threading.Lock()


@asynccontextmanager
async def lifespan(app: FastAPI):
    worker.start()
    try:
        yield
    finally:
        worker.stop()
        store.close()


app = FastAPI(title="制品目录历史查询", lifespan=lifespan)


def _require_ready() -> None:
    if not store.is_ready():
        progress = store.get_progress()
        raise HTTPException(
            status_code=503,
            detail={
                "message": "捕获初始化尚未完成，历史暂不开放",
                "phase": progress.get("phase"),
                "last_error": progress.get("last_error"),
            },
        )


def _parse_point(point: str) -> tuple[int, dict[str, Any]]:
    """校验 LSN 且必须恰为已捕获提交点；返回 (数值, 提交点信息)。"""
    _require_ready()
    try:
        lsn_num = lsn_to_num(point)
    except (ValueError, IndexError, AttributeError):
        raise HTTPException(
            status_code=400, detail="point 必须是 LSN，形如 0/16B3748"
        )
    info = store.get_point(lsn_num)
    if info is None:
        raise HTTPException(
            status_code=404,
            detail="该 LSN 不是已捕获的提交点，请先在提交点列表中选择",
        )
    return lsn_num, info


def _prune_previews(now: float) -> None:
    expired = [
        token for token, p in _previews.items()
        if p["expires_at"] <= now
    ]
    for token in expired:
        _previews.pop(token, None)


# --------------------------------------------------------------------- 页面
@app.get("/", include_in_schema=False)
def index() -> FileResponse:
    return FileResponse(
        os.path.join(os.path.dirname(__file__), "static", "index.html")
    )


# --------------------------------------------------------------------- 进度
@app.get("/api/progress")
def api_progress() -> dict:
    return store.get_progress()


# --------------------------------------------------------------- 源目录读写
@app.get("/api/source/artifacts")
def api_source_list() -> dict:
    return {"artifacts": source.list_artifacts()}


@app.post("/api/source/operations")
def api_batch_write(req: BatchRequest) -> dict:
    """成组修改源目录；整组在一个源事务内提交，失败整体回滚。"""
    payload = [op.model_dump() for op in req.operations]
    try:
        result = source.apply_operations(payload)
    except SourceError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"源库错误: {exc}")
    result["operations"] = len(payload)
    return result


# ---------------------------------------------------------------- 历史查询
@app.get("/api/points")
def api_points() -> dict:
    _require_ready()
    return {"points": store.get_points()}


@app.get("/api/directory")
def api_directory(point: str) -> JSONResponse:
    """按提交点（LSN，如 0/16B3748）查看该时刻的整张目录。"""
    _require_ready()
    try:
        lsn_num = lsn_to_num(point)
    except (ValueError, IndexError):
        raise HTTPException(status_code=400, detail="point 必须是 LSN，形如 0/16B3748")
    points = store.get_points()
    valid_nums = {p["lsn_num"] for p in points}
    if lsn_num not in valid_nums:
        raise HTTPException(
            status_code=404,
            detail="该 LSN 不是已捕获的提交点，请先在 /api/points 中选择",
        )
    return JSONResponse(
        {
            "point": point,
            "point_lsn_num": lsn_num,
            "artifacts": store.get_directory_at(lsn_num),
        }
    )


@app.get("/api/history/{artifact_no}")
def api_artifact_history(artifact_no: int) -> dict:
    """单个制品编号的完整变更链；删除后重用编号，旧历史也全部保留。"""
    _require_ready()
    return {
        "artifact_no": artifact_no,
        "history": store.get_history_of(artifact_no),
    }


# ---------------------------------------------------------------- 源目录恢复
@app.get("/api/restores")
def api_restores(limit: int = 20) -> dict:
    """恢复审计账本（含被拒绝的尝试），新旧在前。"""
    _require_ready()
    return {"restores": store.get_restores(limit)}


@app.post("/api/restore/preview")
def api_restore_preview(req: RestorePreviewRequest) -> dict:
    """展示“目标提交点 vs 当前源目录”的增删改差异，返回确认令牌。

    预览是只读的：不写源库、不写历史库。确认时若源目录已变化，整次拒绝。
    """
    lsn_num, _info = _parse_point(req.point)
    target = normalize_rows(store.get_directory_at(lsn_num))
    target_fp = directory_fingerprint(target)

    try:
        state = source.preview_state()
    except RestoreBusy as exc:
        raise HTTPException(
            status_code=409,
            detail={"code": exc.code, "message": str(exc)},
        )
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"源库错误: {exc}")

    current = normalize_rows(state["rows"])
    diff = diff_directories(target, current)
    source_fp = directory_fingerprint(current)
    token = preview_token(req.point, target_fp, state["signature"])
    now = time.monotonic()
    with _previews_lock:
        _prune_previews(now)
        _previews[token] = {
            "point": req.point,
            "point_lsn_num": lsn_num,
            "target_fingerprint": target_fp,
            "source_state": state["signature"],
            "diff": diff,
            "expires_at": now + PREVIEW_TTL_S,
        }
    return {
        "point": req.point,
        "point_lsn_num": lsn_num,
        "preview_token": token,
        "target_fingerprint": target_fp,
        "source_state": state["signature"],
        "source_fingerprint": source_fp,
        "current_rows": len(current),
        "target_rows": len(target),
        "diff": diff,
        "summary": {
            "insert": len(diff["insert"]),
            "update": len(diff["update"]),
            "delete": len(diff["delete"]),
            "has_changes": has_changes(diff),
        },
        "expires_in_s": PREVIEW_TTL_S,
        "note": (
            "确认时若源目录已被普通 SQL 或其他网页操作改变，整次拒绝且"
            "不覆盖任何新变更；确认后恢复作为新的源事务进入历史。"
        ),
    }


@app.post("/api/restore/confirm")
def api_restore_confirm(req: RestoreConfirmRequest) -> dict:
    """按预览结果恢复整张源目录。

    一致性协议（全部满足才执行，否则整次拒绝）：
    1. 令牌必须由本进程最近一次预览签发且未过期；
    2. 请求里的 point / 目标指纹 / 源状态指纹必须与预览记录完全一致；
    3. 在源事务内取得表锁后重新计算源状态，必须与预览时一致。

    恢复在一个源事务内完成，失败（含回读校验失败）整体回滚。
    恢复作为普通源事务被逻辑复制捕获，成为历史中的新提交点；本接口
    不直接改历史库，因此“源库已恢复、捕获未跟上”时不会提前声称历史已更新。
    """
    lsn_num, _info = _parse_point(req.point)
    now = time.monotonic()
    with _previews_lock:
        _prune_previews(now)
        preview = _previews.get(req.preview_token)
    if preview is None:
        raise HTTPException(
            status_code=409,
            detail={
                "code": "preview_missing",
                "message": "预览已过期或不存在（可能服务重启），请重新预览",
            },
        )
    if (
        preview["point"] != req.point
        or preview["target_fingerprint"] != req.expected_target_fingerprint
        or preview["source_state"] != req.expected_source_state
    ):
        raise HTTPException(
            status_code=409,
            detail={
                "code": "preview_mismatch",
                "message": "确认参数与预览记录不一致，请重新预览",
            },
        )

    # 目标目录以历史库当下内容再取一次，防止预览后历史库被外部替换
    target = normalize_rows(store.get_directory_at(lsn_num))
    if directory_fingerprint(target) != preview["target_fingerprint"]:
        raise HTTPException(
            status_code=409,
            detail={
                "code": "preview_stale",
                "message": "目标提交点内容已变化，请重新预览",
            },
        )

    try:
        result = source.restore_directory(
            target,
            preview["source_state"],
            preview["target_fingerprint"],
        )
    except RestoreConflict as exc:
        store.record_restore(
            point=req.point,
            point_lsn_num=lsn_num,
            target_fingerprint=preview["target_fingerprint"],
            preview_source_fingerprint=preview["source_state"],
            status="REJECTED",
            conflict_code=exc.code,
            message=str(exc),
        )
        raise HTTPException(
            status_code=409,
            detail={"code": exc.code, "message": str(exc)},
        )
    except RestoreNoop as exc:
        # 没有可恢复的变更：不是冲突，但也无需建事务；令牌作废
        with _previews_lock:
            _previews.pop(req.preview_token, None)
        raise HTTPException(
            status_code=409,
            detail={"code": exc.code, "message": str(exc)},
        )
    except RestoreVerificationError as exc:
        store.record_restore(
            point=req.point,
            point_lsn_num=lsn_num,
            target_fingerprint=preview["target_fingerprint"],
            preview_source_fingerprint=preview["source_state"],
            status="REJECTED",
            conflict_code=exc.code,
            message=str(exc),
        )
        raise HTTPException(
            status_code=500,
            detail={"code": exc.code, "message": str(exc)},
        )
    except SourceRestoreFailed as exc:
        store.record_restore(
            point=req.point,
            point_lsn_num=lsn_num,
            target_fingerprint=preview["target_fingerprint"],
            preview_source_fingerprint=preview["source_state"],
            status="REJECTED",
            conflict_code="source_error",
            message=str(exc),
        )
        raise HTTPException(
            status_code=500,
            detail={"code": "source_error", "message": str(exc)},
        )
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"源库错误: {exc}")

    ledger_id = store.record_restore(
        point=req.point,
        point_lsn_num=lsn_num,
        target_fingerprint=preview["target_fingerprint"],
        preview_source_fingerprint=preview["source_state"],
        status="CONFIRMED",
        inserted=result["inserted"],
        updated=result["updated"],
        deleted=result["deleted"],
        xid=result["xid"],
        result_fingerprint=result["result_fingerprint"],
        message="源事务已提交",
    )
    with _previews_lock:
        _previews.pop(req.preview_token, None)

    # 立即回查：捕获线程可能还没消费到这个事务。两点状态分开报告，
    # 不把“源库已恢复”说成“历史已更新”。
    captured = store.get_point_by_xid(result["xid"])
    source_now = source.list_artifacts()
    return {
        "status": "committed",
        "ledger_id": ledger_id,
        "point": req.point,
        "restore_xid": result["xid"],
        "inserted": result["inserted"],
        "updated": result["updated"],
        "deleted": result["deleted"],
        "result_fingerprint": result["result_fingerprint"],
        "target_fingerprint": result["target_fingerprint"],
        "source": {
            "state": "restored",
            "matches_target": directory_fingerprint(source_now)
            == result["target_fingerprint"],
            "rows": len(source_now),
        },
        "history": {
            "state": "captured" if captured else "pending",
            "point": captured,
            "message": (
                "恢复事务已进入捕获历史"
                if captured
                else "源库已恢复，但捕获尚未消费到该事务；历史稍后会自动追平"
            ),
        },
    }


@app.get("/api/restore/status")
def api_restore_status(xid: int) -> dict:
    """按恢复事务 xid 查询两侧状态：源目录现状 + 历史捕获进度。"""
    _require_ready()
    captured = store.get_point_by_xid(xid)
    entry = store.get_restore_by_xid(xid)
    try:
        rows = source.list_artifacts()
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"源库错误: {exc}")
    source_fp = directory_fingerprint(rows)
    target_fp = entry["result_fingerprint"] if entry else None
    return {
        "restore_xid": xid,
        "source": {
            "state": "restored",
            "rows": len(rows),
            "fingerprint": source_fp,
            "matches_restore_result": (
                source_fp == target_fp if target_fp else None
            ),
        },
        "history": {
            "state": "captured" if captured else "pending",
            "point": captured,
            "hint": (
                "恢复事务已被捕获，历史新提交点可查"
                if captured
                else "源库已恢复，捕获线程尚未消费到该事务；"
                     "历史稍后自动追平，请勿据此认为历史已更新"
            ),
        },
    }
