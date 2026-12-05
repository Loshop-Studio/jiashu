from __future__ import annotations

import asyncio
import logging
import re
import time
import uuid
from datetime import datetime, timezone
from urllib.parse import urlparse

import httpx

from .config import Settings
from .crypto import SecretBox
from .db import Database, NoteJob, UserBinding
from .renderer import render_image_note, render_text_note
from .wechat import WeChatMessage
from .zhongyu import (
    HttpConfirmationRequired,
    ZhongyuAuthError,
    ZhongyuClient,
    ZhongyuError,
    ZhongyuSession,
    display_signature,
    format_jiashu_title,
    normalize_role_value,
)

logger = logging.getLogger(__name__)

WECHAT_PIC_HOSTS = (
    "mmbiz.qpic.cn",
    "mmbiz.qlogo.cn",
    ".qpic.cn",
    ".weixin.qq.com",
)


def _is_allowed_wechat_pic_url(url: str) -> bool:
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        return False
    host = parsed.hostname.lower()
    return any(
        host == pattern if not pattern.startswith(".") else host.endswith(pattern)
        for pattern in WECHAT_PIC_HOSTS
    )


class WeChatNoteService:
    def __init__(
        self,
        settings: Settings,
        db: Database,
        secret_box: SecretBox,
        zhongyu: ZhongyuClient,
        pic_http: httpx.AsyncClient | None = None,
    ) -> None:
        self.settings = settings
        self.db = db
        self.secret_box = secret_box
        self.zhongyu = zhongyu
        self._pic_http = pic_http
        self._in_flight: dict[str, asyncio.Task[None]] = {}
        self._user_locks: dict[str, asyncio.Lock] = {}

    def _lock_for(self, openid: str) -> asyncio.Lock:
        lock = self._user_locks.get(openid)
        if lock is None:
            lock = asyncio.Lock()
            self._user_locks[openid] = lock
        return lock

    def create_bind_link(self, openid: str) -> str:
        token = self.db.create_bind_token(openid, ttl_seconds=600)
        return f"{self.settings.public_base_url}/bind?token={token}"

    async def complete_binding(
        self,
        *,
        token: str,
        school_code: str,
        username: str,
        password: str,
        role: str,
        folder_name: str,
        allow_http: bool,
    ) -> UserBinding:
        openid = self.db.get_valid_bind_token(token)
        if not openid:
            raise ValueError("绑定链接已失效或已使用，请回到公众号重新发送「绑定」")

        clean_role = normalize_role_value(role)
        clean_folder = re.sub(r"[\r\n\x00-\x1f]+", " ", folder_name).strip() or self.settings.default_folder_name
        if len(clean_folder) > 40:
            raise ValueError("目标目录名称不能超过 40 个字符")

        session = await self.zhongyu.login(
            school_code,
            username.strip(),
            password,
            allow_http=allow_http,
        )

        # Best-effort resolve/create target folder immediately so first note is fast
        folder_id: str | None = None
        try:
            folder_id = await self.zhongyu.ensure_root_folder(session, clean_folder)
        except ZhongyuError:
            logger.warning("Folder pre-check failed during bind for %s; will retry on first note", openid)

        binding = UserBinding(
            openid=openid,
            school_code=session.school,
            server_base=session.server_base,
            allow_http=allow_http,
            username=session.username,
            password_enc=self.secret_box.encrypt(password),
            user_id=session.user_id,
            access_token_enc=self.secret_box.encrypt(session.access_token),
            token_exp=session.token_exp,
            client_code=session.client_code,
            role=clean_role,
            target_folder_name=clean_folder,
            target_folder_id=folder_id,
            status="active",
            error_message=None,
            updated_at=int(time.time()),
        )
        self.db.upsert_binding(binding)
        self.db.mark_bind_token_used(token)
        return binding

    async def handle_message(self, msg: WeChatMessage) -> str:
        openid = msg.from_user

        if msg.msg_type == "event":
            if msg.event == "subscribe":
                link = self.create_bind_link(openid)
                return (
                    "欢迎关注！给公众号发文字或图片，即可自动在孩子的中育云笔记里新建笔记。\n\n"
                    f"请先点击链接绑定中育学生账号（10分钟内有效）：\n{link}\n\n"
                    "常用指令：绑定 / 解绑 / 状态 / 目录 名称 / 署名 爸爸或妈妈 / 帮助"
                )
            return ""

        if msg.msg_type == "text":
            text = msg.content.strip()
            if not text:
                return "请输入文字内容，或发送「帮助」查看使用说明。"
            cmd_reply = self._handle_command(openid, text)
            if cmd_reply is not None:
                return cmd_reply
            return await self._submit_note_job(msg, text=text, pic_url=None)

        if msg.msg_type == "image":
            if not msg.pic_url:
                return "未获取到图片地址，请重试。"
            return await self._submit_note_job(msg, text=None, pic_url=msg.pic_url)

        return "目前支持发送【文字】和【图片】新建中育云笔记，发送「帮助」查看全部指令。"

    def _handle_command(self, openid: str, text: str) -> str | None:
        if text in ("帮助", "help", "?", "？"):
            return (
                "使用说明：\n"
                "1. 发送「绑定」获取专属网页链接，绑定中育学生账号\n"
                "2. 绑定后直接发【文字】或【图片】，自动在云笔记新建笔记（默认写入「家书 / 当前署名」目录，兼容家书 App）\n"
                "3. 发送「目录 名称」切换目标文件夹（如：目录 家书）\n"
                "4. 发送「署名 名称」切换署名（如：署名 爸爸 / 署名 妈妈 / 署名 爷爷）\n"
                "5. 发送「状态」查看绑定信息与最近一条笔记结果\n"
                "6. 发送「解绑」清除账号绑定"
            )

        if text == "绑定":
            link = self.create_bind_link(openid)
            return f"请点击以下链接绑定中育学生账号（10分钟内有效，请勿转发给他人）：\n{link}"

        if text == "解绑":
            removed = self.db.delete_binding(openid)
            return "已解除中育账号绑定并清除登录凭据。" if removed else "当前尚未绑定中育账号。"

        if text == "状态":
            return self._format_status(openid)

        if text.startswith("目录 ") or text.startswith("目录：") or text.startswith("目录:"):
            binding = self.db.get_binding(openid)
            if not binding:
                return "请先发送「绑定」绑定中育账号。"
            folder_name = re.sub(r"^目录[\s:：]+", "", text).strip()
            if not folder_name or len(folder_name) > 40:
                return "目录名称需为 1–40 个字符，例如：目录 家书"
            self.db.update_binding_folder(openid, folder_name, None)
            return f"已将默认保存目录切换为「{folder_name}」，下次发送消息生效。"

        if text.startswith("署名 ") or text.startswith("署名：") or text.startswith("署名:"):
            binding = self.db.get_binding(openid)
            if not binding:
                return "请先发送「绑定」绑定中育账号。"
            raw_who = re.sub(r"^署名[\s:：]+", "", text).strip()
            clean_who = re.sub(r"[\r\n\x00-\x1f:：]+", "", raw_who).strip()
            if not clean_who or len(clean_who) > 10:
                return "署名需为 1–10 个字符，例如：署名 爸爸、署名 妈妈、署名 爷爷。"
            stored_role = normalize_role_value(clean_who)
            self.db.update_binding_role(openid, stored_role)
            return f"已将署名切换为「{display_signature(stored_role)}」，后续发送的笔记标题和正文都会带上该署名。"

        return None

    def _format_status(self, openid: str) -> str:
        binding = self.db.get_binding(openid)
        if not binding:
            link = self.create_bind_link(openid)
            return f"当前未绑定中育账号。\n请点击链接绑定：\n{link}"

        who = display_signature(binding.role)
        status_text = "正常" if binding.status == "active" else f"需重新绑定（{binding.error_message or binding.status}）"
        lines = [
            f"学校代码：{binding.school_code}",
            f"学生账号：{binding.username}",
            f"当前署名：{who}",
            f"目标目录：{binding.target_folder_name}",
            f"连接状态：{status_text}",
        ]
        job = self.db.get_latest_job(openid)
        if job:
            if job.status == "success":
                lines.append(f"最近笔记：✅ 《{job.title}》（目录：{job.folder_name}）")
            elif job.status == "pending":
                lines.append(f"最近笔记：⏳ 正在写入《{job.title}》")
            else:
                lines.append(f"最近笔记：❌ 失败（{job.error_msg or '未知错误'}）")
        return "\n".join(lines)

    async def _submit_note_job(
        self, msg: WeChatMessage, *, text: str | None, pic_url: str | None
    ) -> str:
        openid = msg.from_user
        binding = self.db.get_binding(openid)
        if not binding:
            link = self.create_bind_link(openid)
            return f"请先绑定中育学生账号，再发送消息新建笔记：\n{link}"
        if binding.status != "active":
            link = self.create_bind_link(openid)
            return (
                f"当前中育账号登录已失效（{binding.error_message or '请重新验证'}）。\n"
                f"请重新绑定：\n{link}"
            )

        now_dt = datetime.now(timezone.utc)
        now_ts = int(now_dt.timestamp())
        if text is not None:
            title = format_jiashu_title(binding.role, text)
            msg_type = "text"
        else:
            title = format_jiashu_title(binding.role, "【图片】")
            msg_type = "image"

        file_id = uuid.uuid4().hex
        job = NoteJob(
            msg_id=msg.msg_id,
            openid=openid,
            file_id=file_id,
            msg_type=msg_type,
            title=title,
            folder_name=f"{binding.target_folder_name}/{display_signature(binding.role)}",
            status="pending",
            error_msg=None,
            created_at=now_ts,
            updated_at=now_ts,
        )
        created = self.db.create_job_if_absent(job)

        if created:
            task = asyncio.create_task(
                self._execute_note_job(
                    msg_id=msg.msg_id,
                    openid=openid,
                    file_id=file_id,
                    title=title,
                    text=text,
                    pic_url=pic_url,
                    instant=now_dt,
                )
            )
            self._in_flight[msg.msg_id] = task
            task.add_done_callback(lambda _t, mid=msg.msg_id: self._in_flight.pop(mid, None))
        else:
            existing = self.db.get_job(msg.msg_id)
            if existing and existing.status != "pending":
                return self._format_job_result(existing)
            task = self._in_flight.get(msg.msg_id)
            if task is None:
                return "⏳ 该消息正在处理中，请稍后发送「状态」查看结果。"

        try:
            await asyncio.wait_for(asyncio.shield(task), timeout=self.settings.sync_wait_seconds)
        except asyncio.TimeoutError:
            return (
                f"⏳ 正在写入中育云笔记《{title}》，请稍候。\n"
                "写入完成后可在平板同步查看，或回复「状态」确认结果。"
            )

        finished = self.db.get_job(msg.msg_id)
        if not finished:
            return "✅ 笔记已提交。"
        return self._format_job_result(finished)

    def _format_job_result(self, job: NoteJob) -> str:
        if job.status == "success":
            return (
                f"✅ 已新建中育云笔记：《{job.title}》\n"
                f"保存目录：{job.folder_name}\n"
                "提示：孩子在平板云笔记点「同步」后即可查看。"
            )
        if job.status == "pending":
            return f"⏳ 正在写入《{job.title}》，请稍后回复「状态」查看。"
        return f"❌ 新建笔记失败：{job.error_msg or '网络异常，请稍后重试'}"

    async def _get_valid_session(self, binding: UserBinding, *, force_relogin: bool = False) -> ZhongyuSession:
        now = int(time.time())
        near_expiry = binding.token_exp is not None and binding.token_exp <= now + 120
        if not force_relogin and not near_expiry:
            return ZhongyuSession(
                school=binding.school_code,
                username=binding.username,
                server_base=binding.server_base,
                access_token=self.secret_box.decrypt(binding.access_token_enc),
                client_code=binding.client_code,
                user_id=binding.user_id,
                token_exp=binding.token_exp,
            )

        password = self.secret_box.decrypt(binding.password_enc)
        fresh = await self.zhongyu.login(
            binding.school_code,
            binding.username,
            password,
            allow_http=binding.allow_http,
            previous_base=binding.server_base,
        )
        self.db.update_binding_session(
            binding.openid,
            server_base=fresh.server_base,
            access_token_enc=self.secret_box.encrypt(fresh.access_token),
            token_exp=fresh.token_exp,
            client_code=fresh.client_code,
            user_id=fresh.user_id,
        )
        return fresh

    async def _download_wechat_image(self, pic_url: str) -> bytes:
        if not _is_allowed_wechat_pic_url(pic_url):
            raise ZhongyuError("图片地址不在微信允许范围内")
        if self._pic_http is not None:
            resp = await self._pic_http.get(pic_url, timeout=15.0, follow_redirects=False)
        else:
            async with httpx.AsyncClient(follow_redirects=False, timeout=15.0) as client:
                resp = await client.get(pic_url)
        if resp.status_code != 200 or not resp.content:
            raise ZhongyuError(f"下载微信图片失败（HTTP {resp.status_code}）")
        if len(resp.content) > 10 * 1024 * 1024:
            raise ZhongyuError("图片体积超过 10MB 限制")
        return resp.content

    async def _execute_note_job(
        self,
        *,
        msg_id: str,
        openid: str,
        file_id: str,
        title: str,
        text: str | None,
        pic_url: str | None,
        instant: datetime,
    ) -> None:
        async with self._lock_for(openid):
            try:
                binding = self.db.get_binding(openid)
                if not binding:
                    self.db.update_job(msg_id, status="failed", error_msg="账号已解绑")
                    return

                # 1. Render PNG image (in thread pool so event loop stays responsive)
                if text is not None:
                    page_png = await asyncio.to_thread(
                        render_text_note,
                        text,
                        role=binding.role,
                        instant=instant,
                        font_path=self.settings.font_path,
                    )
                else:
                    assert pic_url is not None
                    raw_img = await self._download_wechat_image(pic_url)
                    page_png = await asyncio.to_thread(
                        render_image_note,
                        raw_img,
                        role=binding.role,
                        instant=instant,
                        font_path=self.settings.font_path,
                    )

                # 2. Authenticate + ensure folder + upload & publish note (retry once on 401)
                for attempt in range(2):
                    session = await self._get_valid_session(binding, force_relogin=(attempt == 1))
                    try:
                        folder_id = await self.zhongyu.ensure_role_folder(
                            session, binding.role, binding.target_folder_name
                        )
                        async def validate_destination():
                            rows = await self.zhongyu.get_all_notes(session)
                            root = self.zhongyu.private_folder(rows, "0", binding.target_folder_name)
                            if not root or self.zhongyu.private_folder(rows, root, display_signature(binding.role)) != folder_id:
                                raise ZhongyuError("身份目录已变化")

                        await self.zhongyu.create_native_note(
                            session,
                            parent_id=folder_id,
                            validate_destination=validate_destination,
                            title=title,
                            page_png=page_png,
                            file_id=file_id,
                            now=instant,
                        )
                        self.db.update_job(
                            msg_id,
                            status="success",
                            folder_name=f"{binding.target_folder_name}/{display_signature(binding.role)}",
                        )
                        return
                    except ZhongyuAuthError:
                        if attempt == 0:
                            continue
                        raise
            except (ZhongyuAuthError, HttpConfirmationRequired) as exc:
                self.db.mark_binding_error(openid, "rebind_required", str(exc))
                self.db.update_job(msg_id, status="failed", error_msg=str(exc))
            except Exception as exc:
                logger.exception("Failed to create Zhongyu note for msg_id=%s", msg_id)
                self.db.update_job(msg_id, status="failed", error_msg=str(exc))
