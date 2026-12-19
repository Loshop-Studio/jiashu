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
from dataclasses import dataclass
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


class Letter(BaseModel):
    text: str = Field(min_length=1, max_length=60)
    topic: str = Field("", max_length=128)
    nonce: str = Field(pattern=r"^[a-zA-Z0-9-]{16,64}$")


@dataclass
class Chat:
    student: ZhongyuSession
    role: str
    expiry: float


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
                sessions.pop(request.headers.get("authorization"), None)
                status = 401
        logging.getLogger(__name__).warning("%s失败 (%d): %s", stage, status, detail)
        return JSONResponse({"detail": f"{stage}：{detail}"}, status)

    async def identity(request: Request):
        key = request.headers.get("authorization")
        chat = sessions.get(key)
        if not chat or chat.expiry <= time.time():
            sessions.pop(key, None)
            raise HTTPException(401, "登录已过期")
        return chat

    @app.post("/api/login")
    async def login(body: Login, request: Request):
        now = time.time()
        while attempts and attempts[0] < now - 60:
            attempts.popleft()
        for key in list(sessions):
            if sessions[key].expiry <= now:
                del sessions[key]
        if len(attempts) >= 20 or len(sessions) >= 256:
            raise HTTPException(429, "登录次数过多，请稍后再试")
        attempts.append(now)
        request.state.stage = "中育登录"
        student = await zy.login(body.school, body.username, body.password.get_secret_value(),
                                 allow_http=body.allow_http)
        request.state.stage = f"打开家书 / {display_signature(body.role)}"
        folder = await zy.ensure_role_folder(student, body.role)
        token = secrets.token_urlsafe(32)
        expiry = min(student.token_exp or now + 86400, now + 86400)
        sessions["Bearer " + token] = Chat(student, body.role, expiry)
        return {"token": token, "role": display_signature(body.role), "folder": folder}

    @app.delete("/api/session")
    async def logout(request: Request, chat=Depends(identity)):
        sessions.pop(request.headers["authorization"], None)
        return {"ok": True}

    @app.get("/api/messages")
    async def messages(chat=Depends(identity)):
        folder, nodes = tree(await zy.get_all_notes(chat.student), chat)
        return sorted([{
            "id": key, "topic": "" if n["parentId"] == folder else n["parentId"],
            "title": n.get("fileName") or "无标题", "folder": str(n["type"]) == "0",
            "time": str(n.get("createTime") or ""),
            "version": str(n.get("version", "")) + ":" + str(n.get("updateTime", "")),
        } for key, n in nodes.items()], key=lambda m: (m["time"], m["id"]))

    @app.get("/api/pages/{key}")
    async def pages(key: str, chat=Depends(identity)):
        _, nodes = tree(await zy.get_all_notes(chat.student), chat)
        if key not in nodes or str(nodes[key]["type"]) != "12":
            raise HTTPException(404, "笔记已移走或不可用")
        return await zy.note_pages(chat.student, key)

    async def send(chat, topic, nonce, text, raw=None):
        if not re.fullmatch(r"[a-zA-Z0-9-]{16,64}", nonce):
            raise HTTPException(400, "消息编号无效")
        async with writes:
            rows = await zy.get_all_notes(chat.student, include_recycled=True)
            folder, nodes = tree(rows, chat)
            if topic and (topic not in nodes or str(nodes[topic]["type"]) != "0"):
                raise HTTPException(404, "话题已移走或不可用")
            parent = topic or folder
            digest = hashlib.sha256(raw if raw is not None else text.encode()).hexdigest()
            key = uuid.uuid5(uuid.NAMESPACE_URL,
                f"jiashu:mobile:{folder}:{parent}:{nonce}:{raw is not None}:{digest}").hex
            title = format_jiashu_title(chat.role, text)
            if any(n.get("fileId") == key for n in rows):
                n = nodes.get(key, {})
                if n.get("parentId") != parent or n.get("fileName") != title or str(n.get("type")) != "12":
                    raise HTTPException(409, "笔记已变化，请刷新核对")
                if int(n.get("version") or 0) < 1:
                    await zy._publish_native_note(chat.student, n)
            else:
                if raw is not None:
                    png = await asyncio.to_thread(photo_page, raw, chat.role)
                else:
                    png = await asyncio.to_thread(render_text_note, text, role=chat.role,
                                                   font_path=os.getenv("FONT_PATH", ""))
                async def validate_destination():
                    current = await zy.get_all_notes(chat.student, include_recycled=True)
                    current_folder, scope = tree(current, chat)
                    if (current_folder != folder
                            or (topic and str(scope.get(topic, {}).get("type")) != "0")
                            or any(n.get("fileId") == key for n in current)):
                        raise HTTPException(409, "话题或笔记已变化，请刷新核对")

                await zy.create_native_note(chat.student, parent_id=parent, title=title,
                                            validate_destination=validate_destination,
                                            page_png=png, file_id=key)
            return {"id": key}

    @app.post("/api/text")
    async def text(body: Letter, chat=Depends(identity)):
        value = body.text.strip()
        if not value or re.search(r"[\x00-\x1f]", value):
            raise HTTPException(400, "请输入一行文字")
        return await send(chat, body.topic, body.nonce, value)

    @app.post("/api/image")
    async def image(photo: UploadFile = File(), nonce: str = Form(), topic: str = Form(""),
                    chat=Depends(identity)):
        raw = await photo.read(LIMIT + 1)
        if len(raw) > LIMIT:
            raise HTTPException(413, "图片超过 10 MB")
        return await send(chat, topic, nonce, "【图片】", raw)

    web = ROOT / "uniapp/dist/build/h5"
    if web.is_dir():
        app.mount("/", StaticFiles(directory=web, html=True))
    return app


app = create_app()
