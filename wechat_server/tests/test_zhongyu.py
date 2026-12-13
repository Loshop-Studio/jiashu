from __future__ import annotations

import base64
import json
from datetime import datetime, timezone
from pathlib import Path

import httpx
import pytest

from app.zhongyu import (
    NATIVE_IMAGE_NAME,
    NATIVE_PAGE_ID,
    HttpConfirmationRequired,
    NotesCodec,
    ZhongyuClient,
    ZhongyuError,
    ZhongyuSession,
    format_jiashu_title,
)

ASSETS_DIR = Path(__file__).resolve().parents[2] / "assets" / "native_note"


def _make_fake_jwt(uid: str = "123456", exp: int = 1999999999) -> str:
    header = base64.urlsafe_b64encode(b'{"alg":"HS256","typ":"JWT"}').decode().rstrip("=")
    payload_dict = {
        "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier": uid,
        "exp": exp,
    }
    payload = base64.urlsafe_b64encode(json.dumps(payload_dict).encode()).decode().rstrip("=")
    return f"{header}.{payload}.sig"


def test_notes_codec_matches_official_test_vector() -> None:
    instant = datetime(2026, 11, 17, 4, 0, 0, tzinfo=timezone.utc)
    codec = NotesCodec(instant)
    plaintext = '{"hello":"家书"}'
    encoded = codec.encode(plaintext)
    assert encoded == "+XEkh506/b4v+cxrcLp7pu2h4SH844tG/cIGLQKv3K0="
    assert codec.decode(encoded) == {"hello": "家书"}


def test_format_jiashu_title_compatible_with_android_app() -> None:
    assert format_jiashu_title("dad", "周六想去哪里？") == "爸爸：周六想去哪里？"
    assert format_jiashu_title("dad", "爸爸：周六想去哪里？") == "爸爸：周六想去哪里？"
    assert format_jiashu_title("mom", "第一行\n第二行") == "妈妈：第一行 第二行"
    assert format_jiashu_title("爷爷", "天冷多穿衣") == "爷爷：天冷多穿衣"
    long_title = format_jiashu_title("dad", "一" * 80)
    assert long_title.startswith("爸爸：")
    assert len(long_title) == 3 + 60
    assert long_title.endswith("…")


@pytest.mark.asyncio
async def test_login_requires_http_confirmation_for_http_school() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.host == "hagateway.zyai.cc":
            return httpx.Response(200, json={"server": "http://sxz.api.zykj.org"})
        raise AssertionError(f"Unexpected request: {request.url}")

    async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
        zy = ZhongyuClient(ASSETS_DIR, http_client=client)
        with pytest.raises(HttpConfirmationRequired):
            await zy.login("sxz", "stu01", "secret", allow_http=False)


@pytest.mark.asyncio
async def test_full_native_note_creation_and_version_bump() -> None:
    fixed_now = datetime(2026, 11, 17, 4, 0, 0, tzinfo=timezone.utc)
    codec = NotesCodec(fixed_now)
    token = _make_fake_jwt("98765")
    notes_store: list[dict] = []
    oss_uploads: list[tuple[str, str, int]] = []
    resources_registered: list[dict] = []
    note_add_calls = 0

    def school_handler(request: httpx.Request) -> httpx.Response:
        nonlocal note_add_calls
        if request.url.host == "hagateway.zyai.cc":
            return httpx.Response(200, json={"server": "http://sxz.api.zykj.org"})

        path = request.url.path
        if path == "/api/TokenAuth/Login":
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "result": {
                        "accessToken": token,
                        "roleType": 1,
                        "clientCode": "cli-1",
                    },
                },
            )

        assert request.headers["Authorization"] == f"Bearer {token}"

        if path == "/CloudNotes/api/Notes/GetAll":
            payload = {"userId": "98765", "schoolCode": "sxz", "noteList": notes_store}
            return httpx.Response(200, json={"code": 0, "data": codec.encode(json.dumps(payload))})

        if path == "/api/services/app/ObjectStorage/GenerateTokenV2Async":
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "result": {
                        "endpoint": "https://ezy-test.oss-cn-hangzhou.aliyuncs.com",
                        "bucket": "ezy-test",
                        "accessKeyId": "ak",
                        "accessKeySecret": "sk",
                        "securityToken": "sts-tok",
                    },
                },
            )

        if path == "/CloudNotes/api/Resources/AddOrUpdate":
            decoded = codec.decode(request.content.decode("ascii"))
            resources_registered.extend(decoded)
            return httpx.Response(200, json={"code": 0, "data": ""})

        if path == "/CloudNotes/api/Notes/AddOrUpdate":
            decoded = codec.decode(request.content.decode("ascii"))
            existing = next((n for n in notes_store if n["fileId"] == decoded["fileId"]), None)
            if existing is None:
                item = dict(decoded)
                item["shared"] = False
                item["isRecycleBin"] = False
                item["version"] = 0
                notes_store.append(item)
            else:
                existing["version"] = int(existing["version"]) + 1
            if decoded.get("type") == "12":
                note_add_calls += 1
            return httpx.Response(200, json={"code": 0, "data": ""})

        raise AssertionError(f"Unhandled path: {path}")

    def oss_handler(request: httpx.Request) -> httpx.Response:
        # Must NEVER carry school Bearer token
        assert "Bearer" not in request.headers.get("Authorization", "")
        assert request.headers["Authorization"].startswith("OSS ak:")
        oss_uploads.append((str(request.url), request.headers["Content-Type"], len(request.content)))
        return httpx.Response(200)

    async with (
        httpx.AsyncClient(transport=httpx.MockTransport(school_handler)) as school_client,
        httpx.AsyncClient(transport=httpx.MockTransport(oss_handler)) as oss_client,
    ):
        zy = ZhongyuClient(ASSETS_DIR, http_client=school_client, oss_client=oss_client)
        session = await zy.login("sxz", "stu01", "pwd", allow_http=True)
        folder_id = await zy.ensure_root_folder(session, "家书", instant=fixed_now)
        note_id = await zy.create_native_note(
            session,
            parent_id=folder_id,
            title="爸爸：周末安排",
            page_png=b"\x89PNG\r\n\x1a\nfake-png-bytes",
            now=fixed_now,
        )

    assert len(oss_uploads) == 9
    assert len(resources_registered) == 9
    res_types = sorted(r["resourceType"] for r in resources_registered)
    assert res_types == [0, 1, 1, 1, 1, 1, 1, 1, 2]
    assert any(r["id"].endswith(f"/res/image/{NATIVE_IMAGE_NAME}") for r in resources_registered)
    assert any(r["id"].endswith(f"/{NATIVE_PAGE_ID}/screenshot.png") for r in resources_registered)
    # Initial register (version 0) + publishNativeNote bump (version 1)
    assert note_add_calls == 2
    saved_note = next(n for n in notes_store if n["fileId"] == note_id)
    assert saved_note["version"] == 1
    assert saved_note["parentId"] == folder_id
    assert saved_note["fileUrl"].startswith("http://ezy-test.oss-cn-hangzhou.aliyuncs.com/note_v2/res/98765/20261117/")

@pytest.mark.asyncio
async def test_retry_temporary_read_failure_but_send_login_only_once():
    calls = []
    def handler(request):
        calls.append(request.method)
        if len(calls) == 1:
            raise httpx.ConnectError("connection reset", request=request)
        if request.method == "GET":
            return httpx.Response(200, json={"server": "https://test.zykj.org"})
        raise httpx.ReadTimeout("response lost", request=request)

    async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
        with pytest.raises(httpx.ReadTimeout):
            await ZhongyuClient(ASSETS_DIR, client).login("test", "student", "pwd")
    assert calls == ["GET", "GET", "POST"]

@pytest.mark.asyncio
@pytest.mark.parametrize("field", ["message", "msg"])
@pytest.mark.parametrize("case", ["hidden", "concurrent", "recycled", "unrelated", "both"])
async def test_folder_conflict_login(field, case):
    session = ZhongyuSession("sxz", "demo", "https://test.zykj.org", "token", "cli", "123", None)
    rows = [{"fileId": "root", "parentId": "0", "fileName": "家书", "type": 0, "shared": False}]
    calls = []
    codec = NotesCodec()

    def respond(request):
        if request.url.path.endswith("/GetAll"):
            return httpx.Response(200, json={"code": 0, "data": {"userId": "123", "noteList": rows}})
        assert request.url.path.endswith("/Notes/AddOrUpdate")
        folder = codec.decode(request.content.decode())
        assert folder["parentId"] == "root" and folder["fileName"] == "妈妈"
        calls.append(folder["fileId"])
        if case == "hidden" and len(calls) % 2 == 0:
            rows.append(dict(folder, shared=False))
            return httpx.Response(200, json={"code": 0, "data": ""})
        if case in ("concurrent", "recycled"):
            rows.append(dict(folder, shared=False, isRecycleBin=case == "recycled"))
        message = "Duplicate entry 'sensitive' for key 'ezy_notes.PRIMARY'"
        if case == "unrelated":
            message = "Duplicate entry 'sensitive' for key 'ezy_notes.other_index'"
        return httpx.Response(200, json={"code": 9999, field: message})

    async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as http:
        client = ZhongyuClient(ASSETS_DIR, http)
        if case in ("unrelated", "both", "recycled"):
            with pytest.raises(ZhongyuError) as error:
                await client.ensure_role_folder(session, "mom")
            assert "sensitive" not in str(error.value)
            assert len(calls) == (2 if case == "both" else 1)
            return
        key = await client.ensure_role_folder(session, "mom")
        assert key == calls[-1] == await client.ensure_role_folder(session, "mom")
        assert len(calls) == (2 if case == "hidden" else 1)
        if case == "hidden":
            assert calls[0] != calls[1]
            rows.pop()
            assert await client.ensure_role_folder(session, "mom") == key
            assert calls[:2] == calls[2:]
