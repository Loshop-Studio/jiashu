"""Standalone uni-app API. Run one worker behind HTTPS."""
import asyncio
import hashlib
import io
import logging
import os
import re
import secrets
import time
import uuid
from collections import Counter, defaultdict, deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal

import httpx
from fastapi import Depends, FastAPI, File, Form, HTTPException, Request, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from fastapi.staticfiles import StaticFiles
from PIL import Image, ImageOps
from pydantic import BaseModel, Field, SecretStr

from .renderer import render_image_note, render_text_note
from .zhongyu import (ZhongyuClient, ZhongyuError, ZhongyuAuthError, ZhongyuSession,
                      display_signature, format_jiashu_title, HttpConfirmationRequired,
                      ZhongyuDirectoryError, ZhongyuSchoolCodeError)

ROOT = Path(__file__).resolve().parents[2]
LIMIT = 10 * 1024 * 1024


class Login(BaseModel):
    school: str = Field(min_length=1, max_length=64)
    username: str = Field(min_length=1, max_length=128)
    password: SecretStr = Field(min_length=1, max_length=256)
    role: Literal["dad", "mom"]
    allow_http: bool = False
    remember_days: int | None = Field(default=None, strict=True, ge=1, le=90)


class Letter(BaseModel):
    text: str = Field(min_length=1, max_length=60)
    topic: str = Field("", max_length=128)
    note: str = Field("", max_length=128)
    nonce: str = Field(pattern=r"^[a-zA-Z0-9-]{16,64}$")


@dataclass
class Chat:
    student: ZhongyuSession
    role: str
    expiry: float
    password: SecretStr | None = field(default=None, repr=False)
    renewal: asyncio.Lock = field(default_factory=asyncio.Lock)
    timer: asyncio.TimerHandle | None = None


def tree(rows, chat):
    family = ZhongyuClient.private_folder(rows, "0", "家书")
    name = display_signature(chat.role)
    folder = family and ZhongyuClient.private_folder(rows, family, name)
    if not folder:
        raise HTTPException(409, f"找不到「家书 / {name}」，请在平板恢复或按原名重建后刷新")
    counts = Counter(str(n.get("fileId")) for n in rows)
    children = defaultdict(list)
    for n in rows:
        key = n.get("fileId")
        if (isinstance(key, str) and re.fullmatch(r"[\w-]{1,128}", key, re.ASCII)
                and counts[key] == 1 and n.get("shared") in (False, 0)
                and n.get("isRecycleBin") not in (True, 1)
                and str(n.get("type")) in ("0", "12")):
            children[n.get("parentId")].append(n)
    found = {}
    queue = deque([(folder, 0)])
    while queue:
        parent, depth = queue.popleft()
        for n in children[parent]:
            key = n["fileId"]
            if key in found or key == folder or depth >= 64:
                continue
            found[key] = n
            if str(n["type"]) == "0":
                queue.append((key, depth + 1))
    return folder, found


def photo_page(raw, role):
    try:
        with Image.open(io.BytesIO(raw), formats=["JPEG", "PNG", "WEBP"]) as src:
            if src.width * src.height > 32_000_000:
                raise HTTPException(413, "图片分辨率过大，请先缩小")
            src.thumbnail((1920, 2184))
            output = io.BytesIO()
            ImageOps.exif_transpose(src).convert("RGB").save(output, "PNG")
    except (ValueError, OSError, Image.DecompressionBombError):
        raise HTTPException(400, "请选择有效的 JPEG、PNG 或 WebP 图片") from None
    return render_image_note(output.getvalue(), role=role, font_path=os.getenv("FONT_PATH", ""))


def create_app(zy=None):
    zy = zy or ZhongyuClient(ROOT / "assets/native_note")
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    sessions = {}
    attempts = deque()
    writes = asyncio.Lock()

    def revoke(key):
        chat = sessions.pop(key, None)
        if chat is not None:
            chat.password = None
            if chat.timer:
                chat.timer.cancel()

    async def renew(chat, previous):
        async with chat.renewal:
            if chat.password is None or chat.expiry <= time.time():
                raise ZhongyuAuthError("登录已过期，请重新登录")
            if chat.student is not previous:
                return  # Another simultaneous request already renewed this session.
            fresh = await zy.login(
                previous.school, previous.username, chat.password.get_secret_value(),
                allow_http=previous.server_base.startswith("http://"),
                previous_base=previous.server_base,
            )
            if (fresh.user_id != previous.user_id or fresh.school != previous.school
                    or fresh.username != previous.username or chat.password is None
                    or chat.expiry <= time.time() or (fresh.token_exp and fresh.token_exp <= time.time())):
                raise ZhongyuAuthError("无法确认登录身份或有效期，请重新登录")
            chat.student = fresh

    async def authorized(chat, operation, *args, write=False, **kwargs):
        student = chat.student
        expired = student.token_exp is not None and student.token_exp <= time.time()
        if expired:
            await renew(chat, student)
            student = chat.student
        try:
            return await operation(student, *args, **kwargs)
        except ZhongyuAuthError:
            if expired or chat.password is None:
                raise
            await renew(chat, student)
        # A write may already have reached the cloud. Never replay it blindly.
        if write:
            raise HTTPException(409, "已恢复登录，请先刷新核对消息再重试")
        return await operation(chat.student, *args, **kwargs)

    @app.middleware("http")
    async def limits(request, call_next):
        if request.method == "POST":
            maximum = LIMIT + 65536 if request.url.path == "/api/image" else 8192
            length = request.headers.get("content-length", "")
            if not length.isdecimal() or int(length) > maximum:
                return JSONResponse({"detail": "请求过大或缺少长度"}, 413)
        response = await call_next(request)
        response.headers["Cache-Control"] = "no-store" if request.url.path.startswith("/api/") else "no-cache"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["X-Content-Type-Options"] = "nosniff"
        return response

    @app.exception_handler(RequestValidationError)
    async def invalid(request, exc):
        return JSONResponse({"detail": "请检查登录信息或消息格式"}, 422)

    @app.exception_handler(ZhongyuError)
    @app.exception_handler(httpx.HTTPError)
    async def upstream(request, exc):
        stage = getattr(request.state, "stage", {
            "/api/messages": "读取消息", "/api/text": "发送文字", "/api/image": "发送图片",
        }.get(request.url.path, "读取笔记"))
        status = 502
        if isinstance(exc, httpx.TimeoutException):
            status, detail = 504, "连接中育超时，请稍后重试"
        elif isinstance(exc, httpx.HTTPError):
            detail = "家书服务器连接中育失败，请检查服务器的网络连接"
        else:
            # ZhongyuError messages are provider-client diagnostics. Do not expose
            # HTTP exceptions, upstream bodies, URLs, usernames or session headers.
            detail = str(exc).replace("重新绑定", "重新登录")
            if isinstance(exc, HttpConfirmationRequired):
                status, detail = 400, "学校仅支持 HTTP，请确认传输风险后再登录"
            elif isinstance(exc, ZhongyuSchoolCodeError):
                status = 400
            elif isinstance(exc, ZhongyuDirectoryError):
                status = 409
            elif isinstance(exc, ZhongyuAuthError):
                revoke(request.headers.get("authorization"))
                status = 401
        logging.getLogger(__name__).warning("%s失败 (%d): %s", stage, status, detail)
        return JSONResponse({"detail": f"{stage}：{detail}"}, status)

    async def identity(request: Request):
        key = request.headers.get("authorization")
        chat = sessions.get(key)
        if not chat or chat.expiry <= time.time():
            revoke(key)
            raise HTTPException(401, "登录已过期")
        return chat

    @app.post("/api/login")
    async def login(body: Login, request: Request):
        now = time.time()
        while attempts and attempts[0] < now - 60:
            attempts.popleft()
        for key in list(sessions):
            if sessions[key].expiry <= now:
                revoke(key)
        if len(attempts) >= 20 or len(sessions) >= 256:
            raise HTTPException(429, "登录次数过多，请稍后再试")
        attempts.append(now)
        request.state.stage = "中育登录"
        student = await zy.login(body.school, body.username, body.password.get_secret_value(),
                                 allow_http=body.allow_http)
        request.state.stage = f"打开家书 / {display_signature(body.role)}"
        folder = await zy.ensure_role_folder(student, body.role)
        token = secrets.token_urlsafe(32)
        key = "Bearer " + token
        expiry = now + (body.remember_days or 1) * 86400
        if body.remember_days is None and student.token_exp is not None:
            expiry = min(expiry, student.token_exp)
        chat = Chat(student, body.role, expiry, body.password if body.remember_days else None)
        sessions[key] = chat
        chat.timer = asyncio.get_running_loop().call_later(max(0, expiry - time.time()), revoke, key)
        return {"token": token, "role": display_signature(body.role), "folder": folder}

    @app.delete("/api/session")
    async def logout(request: Request, chat=Depends(identity)):
        revoke(request.headers["authorization"])
        return {"ok": True}

    @app.get("/api/messages")
    async def messages(chat=Depends(identity), scan: int = -1):
        folder, nodes = tree(await authorized(chat, zy.get_all_notes), chat)
        items = sorted([{
            "id": key, "topic": "" if n["parentId"] == folder else n["parentId"],
            "title": n.get("fileName") or "无标题", "folder": str(n["type"]) == "0",
            "time": str(n.get("createTime") or ""),
            "version": str(n.get("version", "")) + ":" + str(n.get("updateTime", "")),
        } for key, n in nodes.items()], key=lambda m: (m["time"], m["id"]))

        if scan >= 0:
            notes = [m for m in reversed(items) if not m["folder"]]
            # Bound unchanged-note polling. Every cycle continues where the last ended.
            async def inspect_pages(m):
                try:
                    detail = await authorized(chat, zy.page_details, m["id"])
                except ZhongyuAuthError:
                    raise
                except (ZhongyuError, httpx.HTTPError, ValueError):
                    return
                m["pageCount"] = len(detail)
                incoming = [p["id"] for pos, p in enumerate(detail)
                            if p["author"] != chat.role and
                            (pos > 0 or not m["title"].startswith(display_signature(chat.role) + "："))]
                m["lastIncoming"] = incoming[-1] if incoming else ""
            for start in range(0, min(len(notes), 12), 4):
                await asyncio.gather(*(inspect_pages(notes[(scan + i) % len(notes)])
                                       for i in range(start, min(start + 4, len(notes), 12))))
        return items

    @app.get("/api/pages/{key}")
    async def pages(key: str, detail: bool = False, chat=Depends(identity)):
        _, nodes = tree(await authorized(chat, zy.get_all_notes), chat)
        if key not in nodes or str(nodes[key]["type"]) != "12":
            raise HTTPException(404, "笔记已移走或不可用")
        if detail:
            return await authorized(chat, zy.page_details, key)
        return await authorized(chat, zy.note_pages, key)

    async def send(chat, topic, nonce, text, raw=None, note=""):
        if not re.fullmatch(r"[a-zA-Z0-9-]{16,64}", nonce):
            raise HTTPException(400, "消息编号无效")
        async with writes:
            rows = await authorized(chat, zy.get_all_notes, include_recycled=True)
            folder, nodes = tree(rows, chat)
            if topic and (topic not in nodes or str(nodes[topic]["type"]) != "0"):
                raise HTTPException(404, "话题已移走或不可用")
            parent = topic or folder
            digest = hashlib.sha256(raw if raw is not None else text.encode()).hexdigest()
            key = uuid.uuid5(uuid.NAMESPACE_URL,
                f"jiashu:mobile:{folder}:{parent}:{nonce}:{raw is not None}:{digest}").hex
            title = format_jiashu_title(chat.role, text)

            async def render():
                if raw is not None:
                    return await asyncio.to_thread(photo_page, raw, chat.role)
                return await asyncio.to_thread(render_text_note, text, role=chat.role,
                                               font_path=os.getenv("FONT_PATH", ""))

            if note:
                original = dict(nodes.get(note, {}))
                if (not original or str(original.get("type")) != "12" or original.get("parentId") != parent
                        or original.get("shared") not in (False, 0) or not original.get("fileUrl")
                        or not str(original.get("version")).isdecimal()):
                    raise HTTPException(409, "会话已变化，请刷新后核对")

                async def validate_note(published=False):
                    current_folder, scope = tree(await authorized(chat, zy.get_all_notes), chat)
                    current = scope.get(note, {})
                    fields = ["fileName", "fileUrl", "parentId", "type"]
                    if not published:
                        fields.append("version")
                    if (current_folder != folder or current.get("shared") not in (False, 0)
                            or any(current.get(k) != original.get(k) for k in fields)):
                        raise HTTPException(409, "笔记已变化，请刷新后核对")
                    return current

                marker = f"js-{chat.role}-{key}"
                await authorized(chat, zy.append_native_page, write=True, note=original,
                                 marker=marker, page_png=await render(), validate_destination=validate_note)
                return {"id": note, "page": marker}

            if any(n.get("fileId") == key for n in rows):
                n = nodes.get(key, {})
                if n.get("parentId") != parent or n.get("fileName") != title or str(n.get("type")) != "12":
                    raise HTTPException(409, "笔记已变化，请刷新核对")
                if int(n.get("version") or 0) < 1:
                    await authorized(chat, zy._publish_native_note, n, write=True)
            else:
                png = await render()

                async def validate_destination():
                    current = await authorized(chat, zy.get_all_notes, include_recycled=True)
                    current_folder, scope = tree(current, chat)
                    if (current_folder != folder
                            or (topic and str(scope.get(topic, {}).get("type")) != "0")
                            or any(n.get("fileId") == key for n in current)):
                        raise HTTPException(409, "话题或笔记已变化，请刷新核对")

                await authorized(chat, zy.create_native_note, write=True,
                                 parent_id=parent, title=title, validate_destination=validate_destination,
                                 page_png=png, file_id=key)
            return {"id": key}

    @app.post("/api/text")
    async def text(body: Letter, chat=Depends(identity)):
        value = body.text.strip()
        if not value or re.search(r"[\x00-\x1f]", value):
            raise HTTPException(400, "请输入一行文字")
        return await send(chat, body.topic, body.nonce, value, note=body.note)

    @app.post("/api/image")
    async def image(photo: UploadFile = File(), nonce: str = Form(), topic: str = Form(""), note: str = Form(""),
                    chat=Depends(identity)):
        raw = await photo.read(LIMIT + 1)
        if len(raw) > LIMIT:
            raise HTTPException(413, "图片超过 10 MB")
        return await send(chat, topic, nonce, "【图片】", raw, note=note)

    web = ROOT / "uniapp/dist/build/h5"
    if web.is_dir():
        app.mount("/", StaticFiles(directory=web, html=True))
    return app


app = create_app()
