from __future__ import annotations

import html
import logging
from pathlib import Path

from fastapi import FastAPI, Form, HTTPException, Query, Request, Response
from fastapi.responses import HTMLResponse, PlainTextResponse

from .config import Settings
from .crypto import SecretBox
from .db import Database
from .renderer import detect_cjk_font
from .service import WeChatNoteService
from .wechat import (
    WeChatCrypto,
    WeChatCryptoError,
    build_text_reply,
    extract_encrypt_field,
    parse_message_xml,
    verify_signature,
)
from .zhongyu import HttpConfirmationRequired, ZhongyuClient, ZhongyuError, display_signature

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
logger = logging.getLogger(__name__)

TEMPLATE_PATH = Path(__file__).resolve().parent / "templates" / "bind.html"


def _render_bind_page(
    *,
    token: str = "",
    school_code: str = "",
    username: str = "",
    role: str = "dad",
    folder_name: str = "家书",
    allow_http: bool = False,
    error: str | None = None,
    success: str | None = None,
    show_form: bool = True,
) -> str:
    template = TEMPLATE_PATH.read_text(encoding="utf-8")

    alert_block = ""
    if error:
        alert_block = f'<div class="alert alert-error">{html.escape(error)}</div>'
    elif success:
        alert_block = f'<div class="alert alert-success">{html.escape(success)}</div>'

    if not show_form:
        form_block = ""
    else:
        is_custom_role = role not in ("dad", "mom", "")
        dad_checked = "checked" if role in ("dad", "") else ""
        mom_checked = "checked" if role == "mom" else ""
        custom_role_val = role if is_custom_role else ""
        http_checked = "checked" if allow_http else ""
        form_block = f"""
        <form method="post" action="/bind">
          <input type="hidden" name="token" value="{html.escape(token)}" />
          <div class="field">
            <label for="school_code">学校代码</label>
            <input id="school_code" name="school_code" type="text" required
                   placeholder="例如：sxz" value="{html.escape(school_code)}" />
          </div>
          <div class="field">
            <label for="username">学生账号</label>
            <input id="username" name="username" type="text" required
                   placeholder="中育学生登录账号" value="{html.escape(username)}" />
          </div>
          <div class="field">
            <label for="password">学生密码</label>
            <input id="password" name="password" type="password" required
                   placeholder="密码将加密保存，仅用于同步笔记" />
          </div>
          <div class="field">
            <label>署名（显示在笔记标题和正文开头）</label>
            <div class="radio-group">
              <label class="radio-label"><input type="radio" name="role" value="dad" {dad_checked} /> 爸爸</label>
              <label class="radio-label"><input type="radio" name="role" value="mom" {mom_checked} /> 妈妈</label>
            </div>
            <input id="custom_role" name="custom_role" type="text" maxlength="10"
                   style="margin-top: 8px;"
                   placeholder="或填写其他署名（如：爷爷、外婆；留空则使用上方选项）"
                   value="{html.escape(custom_role_val)}" />
            <div class="hint">选择「爸爸」或「妈妈」可与 Android 家书 App 保持完全兼容；也可发「署名 名称」随时修改。</div>
          </div>
          <div class="field">
            <label for="folder_name">默认保存目录</label>
            <input id="folder_name" name="folder_name" type="text" required
                   value="{html.escape(folder_name)}" />
            <div class="hint">默认「家书」，可与 Android 家书 App 互通；也可随时发「目录 名称」修改。</div>
          </div>
          <label class="checkbox-row">
            <input type="checkbox" name="allow_http" value="1" {http_checked} />
            <span>若学校服务器仅提供 HTTP 接口，我知晓并确认通过 HTTP 连接学校服务器。</span>
          </label>
          <button type="submit">验证并绑定</button>
        </form>
        """

    return template.replace("{{ALERT_BLOCK}}", alert_block).replace("{{FORM_BLOCK}}", form_block)


def create_app(
    settings: Settings | None = None,
    *,
    zhongyu_client: ZhongyuClient | None = None,
    pic_http=None,
) -> FastAPI:
    cfg = settings or Settings.from_env()
    db = Database(cfg.database_path)
    secret_box = SecretBox(cfg.master_key or "dev-insecure-master-key-change-me")
    zy = zhongyu_client or ZhongyuClient(cfg.native_note_assets_dir)
    service = WeChatNoteService(cfg, db, secret_box, zy, pic_http=pic_http)

    wx_crypto: WeChatCrypto | None = None
    if cfg.wechat_encoding_aes_key:
        wx_crypto = WeChatCrypto(cfg.wechat_token, cfg.wechat_encoding_aes_key, cfg.wechat_app_id)

    app = FastAPI(title="WeChat Zhongyu Notes Server")
    app.state.settings = cfg
    app.state.db = db
    app.state.service = service

    @app.get("/health")
    async def health() -> dict[str, object]:
        font_info = detect_cjk_font(cfg.font_path)
        return {
            "status": "ok",
            "cjk_font_ok": font_info is not None,
            "cjk_font": font_info[0] if font_info else None,
        }

    @app.get("/wechat", response_class=PlainTextResponse)
    async def wechat_verify(
        signature: str = Query(""),
        timestamp: str = Query(""),
        nonce: str = Query(""),
        echostr: str = Query(""),
    ) -> PlainTextResponse:
        if not verify_signature(cfg.wechat_token, signature, timestamp, nonce):
            raise HTTPException(status_code=403, detail="Invalid WeChat signature")
        return PlainTextResponse(echostr)

    @app.post("/wechat")
    async def wechat_callback(
        request: Request,
        signature: str = Query(""),
        timestamp: str = Query(""),
        nonce: str = Query(""),
        encrypt_type: str = Query(""),
        msg_signature: str = Query(""),
    ) -> Response:
        if not verify_signature(cfg.wechat_token, signature, timestamp, nonce):
            raise HTTPException(status_code=403, detail="Invalid WeChat signature")

        raw_xml = (await request.body()).decode("utf-8")
        use_aes = encrypt_type.lower() == "aes"

        if use_aes:
            if wx_crypto is None:
                raise HTTPException(status_code=500, detail="WECHAT_ENCODING_AES_KEY not configured")
            enc_field = extract_encrypt_field(raw_xml)
            if not enc_field:
                raise HTTPException(status_code=400, detail="Missing Encrypt field")
            try:
                plain_xml = wx_crypto.decrypt(enc_field, msg_signature, timestamp, nonce)
            except WeChatCryptoError as exc:
                raise HTTPException(status_code=403, detail=str(exc)) from exc
        else:
            plain_xml = raw_xml

        try:
            msg = parse_message_xml(plain_xml)
        except Exception as exc:
            raise HTTPException(status_code=400, detail="Invalid XML payload") from exc

        reply_text = await service.handle_message(msg)
        if not reply_text:
            return PlainTextResponse("success")

        reply_xml = build_text_reply(msg.from_user, msg.to_user, reply_text)
        if use_aes and wx_crypto is not None:
            reply_xml = wx_crypto.encrypt(reply_xml, nonce=nonce)

        return Response(content=reply_xml, media_type="application/xml; charset=utf-8")

    @app.get("/bind", response_class=HTMLResponse)
    async def bind_page(token: str = Query("")) -> HTMLResponse:
        openid = db.get_valid_bind_token(token)
        if not openid:
            return HTMLResponse(
                _render_bind_page(
                    error="绑定链接已失效或已使用，请回到微信公众号重新发送「绑定」。",
                    show_form=False,
                ),
                status_code=400,
            )
        existing = db.get_binding(openid)
        return HTMLResponse(
            _render_bind_page(
                token=token,
                school_code=existing.school_code if existing else "",
                username=existing.username if existing else "",
                role=existing.role if existing else "dad",
                folder_name=existing.target_folder_name if existing else cfg.default_folder_name,
                allow_http=existing.allow_http if existing else False,
            )
        )

    @app.post("/bind", response_class=HTMLResponse)
    async def bind_submit(
        token: str = Form(""),
        school_code: str = Form(""),
        username: str = Form(""),
        password: str = Form(""),
        role: str = Form("dad"),
        custom_role: str = Form(""),
        folder_name: str = Form(""),
        allow_http: str = Form(""),
    ) -> HTMLResponse:
        is_allow_http = allow_http == "1"
        target_folder = folder_name.strip() or cfg.default_folder_name
        chosen_role = custom_role.strip() or role
        try:
            binding = await service.complete_binding(
                token=token,
                school_code=school_code,
                username=username,
                password=password,
                role=chosen_role,
                folder_name=target_folder,
                allow_http=is_allow_http,
            )
        except HttpConfirmationRequired as exc:
            return HTMLResponse(
                _render_bind_page(
                    token=token,
                    school_code=school_code,
                    username=username,
                    role=chosen_role,
                    folder_name=target_folder,
                    allow_http=False,
                    error=str(exc),
                ),
                status_code=400,
            )
        except (ValueError, ZhongyuError) as exc:
            return HTMLResponse(
                _render_bind_page(
                    token=token,
                    school_code=school_code,
                    username=username,
                    role=chosen_role,
                    folder_name=target_folder,
                    allow_http=is_allow_http,
                    error=str(exc),
                ),
                status_code=400,
            )

        who = display_signature(binding.role)
        return HTMLResponse(
            _render_bind_page(
                success=(
                    f"绑定成功！学校：{binding.school_code}，账号：{binding.username}，"
                    f"署名：{who}，默认目录：{binding.target_folder_name}。"
                    "现在可以关闭此页面，直接回到公众号发消息新建中育笔记。"
                ),
                show_form=False,
            )
        )

    return app


app = create_app()
