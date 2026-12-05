from __future__ import annotations

import asyncio
import hashlib
import io
import re
import time
import xml.etree.ElementTree as ET
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient
from PIL import Image

from app.config import Settings
from app.main import create_app
from app.wechat import WeChatCrypto
from app.zhongyu import ZhongyuSession

TOKEN = "test-wechat-token"


def _sign(timestamp: str, nonce: str) -> str:
    return hashlib.sha1("".join(sorted([TOKEN, timestamp, nonce])).encode("utf-8")).hexdigest()


class FakeZhongyuClient:
    def __init__(self, delay: float = 0.0) -> None:
        self.delay = delay
        self.created_notes: list[dict] = []

    async def login(self, school, username, password, *, allow_http=False, previous_base=None):
        return ZhongyuSession(
            school=school,
            username=username,
            server_base="http://sxz.api.zykj.org",
            access_token="fake-token",
            client_code="cli",
            user_id="10001",
            token_exp=int(time.time()) + 7200,
        )

    async def ensure_root_folder(self, session, folder_name, *, cached_folder_id=None):
        return f"folder-{folder_name}"

    async def ensure_role_folder(self, session, role, family="家书"):
        return f"folder-{family}/{role}"

    async def create_native_note(self, session, *, parent_id, title, page_png, file_id=None, now=None, validate_destination=None):
        if self.delay > 0:
            await asyncio.sleep(self.delay)
        self.created_notes.append(
            {"parent_id": parent_id, "title": title, "file_id": file_id, "png_len": len(page_png)}
        )
        return file_id or "a" * 32


def _make_settings(tmp_path: Path, sync_wait_seconds: float = 3.5) -> Settings:
    return Settings(
        public_base_url="https://notes.example.com",
        wechat_token=TOKEN,
        wechat_app_id="",
        wechat_encoding_aes_key="",
        master_key="unit-test-master-key",
        database_path=tmp_path / "test.db",
        native_note_assets_dir=Path(__file__).resolve().parents[2] / "assets" / "native_note",
        default_folder_name="家书",
        sync_wait_seconds=sync_wait_seconds,
        font_path="",
    )


def _post_wechat_text(client: TestClient, openid: str, content: str, msg_id: str) -> str:
    return _post_message(client, openid, f"<MsgType>text</MsgType><Content><![CDATA[{content}]]></Content>", msg_id)


def _post_message(client: TestClient, openid: str, payload: str, msg_id: str) -> str:
    ts = "1700000000"
    nonce = "abc123"
    sig = _sign(ts, nonce)
    xml = (
        "<xml>"
        "<ToUserName><![CDATA[gh_test]]></ToUserName>"
        f"<FromUserName><![CDATA[{openid}]]></FromUserName>"
        f"<CreateTime>{ts}</CreateTime>"
        f"{payload}"
        f"<MsgId>{msg_id}</MsgId>"
        "</xml>"
    )
    resp = client.post(
        f"/wechat?signature={sig}&timestamp={ts}&nonce={nonce}",
        content=xml.encode("utf-8"),
        headers={"Content-Type": "application/xml"},
    )
    assert resp.status_code == 200
    root = ET.fromstring(resp.text)
    return root.find("Content").text  # type: ignore[union-attr, return-value]


def test_wechat_verify_and_full_bind_then_create_note_flow(tmp_path: Path) -> None:
    fake_zy = FakeZhongyuClient()
    app = create_app(_make_settings(tmp_path), zhongyu_client=fake_zy)  # type: ignore[arg-type]
    client = TestClient(app)

    # 1. Server URL verification
    ts, nonce = "1700000000", "nonce1"
    sig = _sign(ts, nonce)
    r = client.get(f"/wechat?signature={sig}&timestamp={ts}&nonce={nonce}&echostr=hello_wx")
    assert r.status_code == 200
    assert r.text == "hello_wx"

    # 2. Request bind link
    reply = _post_wechat_text(client, "openid_1", "绑定", "1001")
    match = re.search(r"https://notes\.example\.com/bind\?token=([A-Za-z0-9_-]+)", reply)
    assert match is not None
    bind_token = match.group(1)

    # 3. Open H5 bind page and submit form
    page = client.get(f"/bind?token={bind_token}")
    assert page.status_code == 200
    assert "家书" in page.text

    submit = client.post(
        "/bind",
        data={
            "token": bind_token,
            "school_code": "sxz",
            "username": "student1",
            "password": "secret",
            "role": "mom",
            "folder_name": "家书",
            "allow_http": "1",
        },
    )
    assert submit.status_code == 200
    assert "绑定成功" in submit.text

    # 4. Send text message -> creates Zhongyu note synchronously within 4s
    note_reply = _post_wechat_text(client, "openid_1", "今天降温了记得加衣服", "1002")
    assert "已新建中育云笔记" in note_reply
    assert "妈妈：今天降温了记得加衣服" in note_reply
    assert "保存目录：家书" in note_reply
    assert len(fake_zy.created_notes) == 1
    assert fake_zy.created_notes[0]["parent_id"] == "folder-家书/mom"

    # 5. Duplicate MsgId (WeChat retry) does NOT create a second note
    dup_reply = _post_wechat_text(client, "openid_1", "今天降温了记得加衣服", "1002")
    assert "已新建中育云笔记" in dup_reply
    assert len(fake_zy.created_notes) == 1

    png = io.BytesIO()
    Image.new("RGB", (32, 32), "white").save(png, "PNG")
    with patch("app.service.WeChatNoteService._download_wechat_image", return_value=png.getvalue()):
        _post_message(
            client, "openid_1",
            "<MsgType>image</MsgType><PicUrl>https://example.com/IMG_001.png</PicUrl>",
            "1002-image",
        )
    assert fake_zy.created_notes[-1]["title"] == "妈妈：【图片】"

    # 6. Switch role (preset & custom) and folder commands
    assert "爸爸" in _post_wechat_text(client, "openid_1", "署名 爸爸", "1003")
    assert "爷爷" in _post_wechat_text(client, "openid_1", "署名 爷爷", "1003b")
    assert "语文" in _post_wechat_text(client, "openid_1", "目录 语文", "1004")
    status_reply = _post_wechat_text(client, "openid_1", "状态", "1005")
    assert "目标目录：语文" in status_reply
    assert "当前署名：爷爷" in status_reply

    # 7. Health endpoint reports CJK font status
    health = client.get("/health").json()
    assert health["status"] == "ok"
    assert health["cjk_font_ok"] is True
    assert health["cjk_font"] is not None


def test_slow_note_falls_back_before_wechat_5s_timeout(tmp_path: Path) -> None:
    fake_zy = FakeZhongyuClient(delay=0.4)
    app = create_app(
        _make_settings(tmp_path, sync_wait_seconds=0.05),
        zhongyu_client=fake_zy,  # type: ignore[arg-type]
    )
    client = TestClient(app)

    reply = _post_wechat_text(client, "openid_slow", "绑定", "2001")
    token = re.search(r"token=([A-Za-z0-9_-]+)", reply).group(1)  # type: ignore[union-attr]
    client.post(
        "/bind",
        data={
            "token": token,
            "school_code": "sxz",
            "username": "stu2",
            "password": "pwd",
            "role": "dad",
            "folder_name": "家书",
            "allow_http": "1",
        },
    )

    # Exceeds 0.05s wait -> returns pending reply immediately without failing
    pending_reply = _post_wechat_text(client, "openid_slow", "稍慢的一条消息", "2002")
    assert "正在写入中育云笔记" in pending_reply


def test_wechat_aes_crypto_roundtrip() -> None:
    # 43-char valid base64 key (32 bytes decoded)
    aes_key = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG"
    crypto = WeChatCrypto(TOKEN, aes_key, "wx1234567890abcdef")
    raw_xml = "<xml><Content><![CDATA[你好中育]]></Content></xml>"
    encrypted_xml = crypto.encrypt(raw_xml, nonce="n1", timestamp="1700000001")
    root = ET.fromstring(encrypted_xml)
    enc_field = root.find("Encrypt").text  # type: ignore[union-attr]
    msg_sig = root.find("MsgSignature").text  # type: ignore[union-attr]
    assert crypto.decrypt(enc_field, msg_sig, "1700000001", "n1") == raw_xml  # type: ignore[arg-type]
