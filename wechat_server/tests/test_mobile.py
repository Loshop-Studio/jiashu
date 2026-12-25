import io
import uuid
from unittest.mock import AsyncMock

import httpx
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.mobile import create_app, ROOT
from app.zhongyu import ZhongyuClient, ZhongyuSession, ZhongyuError, ZhongyuAuthError


def row(key, parent, name, kind="0"):
    return dict(fileId=key, parentId=parent, fileName=name, type=kind, shared=False, version=1)


class Cloud(ZhongyuClient):
    def __init__(self):
        super().__init__(ROOT / "assets/native_note")
        self.rows = []
        self.uploads = []

    async def login(self, school, username, password, **kwargs):
        return ZhongyuSession(school, username, "https://test.zykj.org", "secret", "", "123", None)

    async def get_all_notes(self, session, **kwargs):
        return self.rows[:]

    async def _call_api(self, session, path, **kwargs):
        assert path.endswith("/Notes/AddOrUpdate")
        self.rows.append(dict(**kwargs["body"], shared=False))

    async def create_native_note(self, session, *, parent_id, title, page_png, file_id, validate_destination):
        await validate_destination()
        assert page_png.startswith(b"\x89PNG")
        self.uploads.append(row(file_id, parent_id, title, "12"))
        self.rows.append(self.uploads[-1])
        return file_id

    async def note_pages(self, session, key):
        return ["https://example.com/1.png","https://example.com/2.png"]


def login(c, role):
    r = c.post("/api/login",json=dict(school="sxz",username="student",password="pwd",role=role))
    assert r.status_code == 200 and "secret" not in r.text and "pwd" not in r.text
    return {"Authorization":"Bearer "+r.json()["token"]}, r.json()["folder"]


def test_isolation_and_reply():
    cloud = Cloud()
    c = TestClient(create_app(cloud))
    assert c.get("/api/messages").status_code == 401
    dad, a = login(c, "dad")
    mom, b = login(c, "mom")
    assert a != b
    assert a == login(c, "dad")[1]
    cloud.rows.extend([row("topic", b, "周末"),row("reply", "topic", "好呀", "12")])
    assert c.get("/api/messages",headers=dad).json() == []
    assert len(c.get("/api/messages",headers=mom).json()) == 2
    assert c.get("/api/pages/reply",headers=dad).status_code == 404
    assert len(c.get("/api/pages/reply",headers=mom).json()) == 2
    data = dict(nonce=uuid.uuid4().hex, text="周末见", topic="topic")
    assert c.post("/api/text",headers=dad,json=data).status_code == 404
    for _ in range(2):
        assert c.post("/api/text",headers=mom,json=data).status_code == 200
    assert len(cloud.uploads) == 1 and cloud.uploads[0]["parentId"] == "topic"
    assert cloud.uploads[0]["fileName"] == "妈妈：周末见"
    cloud.rows[2]["parentId"] = a
    assert c.get("/api/messages",headers=mom).status_code == 409
    assert c.delete("/api/session",headers=dad).status_code == 200
    assert c.get("/api/messages",headers=dad).status_code == 401


def test_photo_validation():
    cloud = Cloud()
    c = TestClient(create_app(cloud))
    auth, folder = login(c,"dad")
    def send(raw):
        return c.post("/api/image", headers=auth, files={"photo":("IMG_319.png",raw)},
                      data={"nonce":uuid.uuid4().hex})
    assert send(b"invalid").status_code == 400
    image = io.BytesIO()
    Image.new("RGB",(10,10)).save(image,"PNG")
    assert send(image.getvalue()).status_code == 200
    assert cloud.uploads[0]["fileName"] == "爸爸：【图片】"
    assert cloud.uploads[0]["parentId"] == folder


@pytest.mark.asyncio
async def test_order_and_identity_of_pages():
    client = ZhongyuClient(ROOT / "assets/native_note")
    student = await Cloud().login("sxz","user","pwd")
    base = "ezy-demo.oss-cn-hangzhou.aliyuncs.com"
    rows = [dict(userId="123",fileId="n",resourceType=2,pageIndex=i,
                 ossImageUrl=f"http://{base}/{i}.png") for i in (1,0)]
    client._call_api = AsyncMock(return_value={"userId":"123","resourceList":rows})
    assert await client.note_pages(student,"n") == [f"https://{base}/{i}.png" for i in (0,1)]
    rows[0]["ossImageUrl"]="https://example.org/a"
    with pytest.raises(ZhongyuError):
        await client.note_pages(student,"n")
    rows[0]["userId"]="456"
    with pytest.raises(ZhongyuError):
        await client.note_pages(student,"n")

@pytest.mark.parametrize(("failure", "status", "expected"), [
    (ZhongyuError("学校查询网关返回 HTTP 503"), 502, "学校查询网关返回 HTTP 503"),
    (httpx.ReadTimeout("sensitive-value"), 504, "超时"),
])
def test_login_shows_failure_stage_without_http_details(failure, status, expected):
    cloud = Cloud()
    cloud.login = AsyncMock(side_effect=failure)
    response = TestClient(create_app(cloud)).post("/api/login", json={
        "school": "test", "username": "student", "password": "secret", "role": "dad",
    })
    assert response.status_code == status
    detail = response.json()["detail"]
    assert "中育登录" in detail and expected in detail
    assert "secret" not in detail and "sensitive-value" not in detail


def test_directory_failure_after_login_and_recovery():
    cloud = Cloud()
    cloud.rows = [row("root", "0", "家书"), row("a", "root", "妈妈"), row("b", "root", "妈妈")]
    client = TestClient(create_app(cloud))
    data = {"school": "test", "username": "student", "password": "secret", "role": "mom"}
    response = client.post("/api/login", json=data)
    assert response.status_code == 409
    assert "打开家书 / 妈妈" in response.json()["detail"] and "多个" in response.json()["detail"]
    cloud.rows.pop()
    assert client.post("/api/login", json=data).json()["folder"] == "a"


def test_login_survives_recreated_folder_path():
    cloud = Cloud()
    client = TestClient(create_app(cloud))
    headers, old = login(client, "dad")
    cloud.rows.extend([row("old-note", old, "原来的回信", "12")])
    for item in cloud.rows:
        item["isRecycleBin"] = True
    assert client.get("/api/messages", headers=headers).status_code == 409
    cloud.rows.extend([
        row("family2", "0", "家书"), row("dad2", "family2", "爸爸"),
        row("mom2", "family2", "妈妈"), row("other", "mom2", "妈妈的消息", "12"),
        row("reply", "dad2", "爸爸的消息", "12"),
    ])
    messages = client.get("/api/messages", headers=headers).json()
    assert [(m["id"], m["topic"]) for m in messages] == [("reply", "")]
    assert client.get("/api/pages/old-note", headers=headers).status_code == 404
    assert client.get("/api/pages/reply", headers=headers).status_code == 200
    data = {"nonce": uuid.uuid4().hex, "text": "测试"}
    assert client.post("/api/text", headers=headers, json=data).status_code == 200
    assert cloud.uploads[-1]["parentId"] == "dad2"
    cloud.rows.append(row("duplicate", "family2", "爸爸"))
    assert client.get("/api/messages", headers=headers).status_code == 409


def test_folder_replaced_during_upload_blocks_registration():
    cloud = Cloud()
    client = TestClient(create_app(cloud))
    headers, old = login(client, "mom")

    async def replace_and_check(session, *, validate_destination, **kwargs):
        folder = next(n for n in cloud.rows if n["fileId"] == old)
        folder["fileId"] = "mom2"
        await validate_destination()
        pytest.fail("registered under replaced folder")

    cloud.create_native_note = replace_and_check
    response = client.post("/api/text", headers=headers,
                           json={"nonce": uuid.uuid4().hex, "text": "测试"})
    assert response.status_code == 409


def login_for_days(client, days=30):
    response = client.post("/api/login", json=dict(
        school="sxz", username="student", password="pwd", role="dad", remember_days=days))
    assert response.status_code == 200
    assert "pwd" not in response.text and "secret" not in response.text
    return {"Authorization": "Bearer " + response.json()["token"]}


@pytest.mark.parametrize("days", [0, 91, -1, 1.5, True, "7"])
def test_remember_range(days):
    response = TestClient(create_app(Cloud())).post("/api/login", json=dict(
        school="sxz", username="student", password="pwd", role="dad", remember_days=days))
    assert response.status_code == 422 and "pwd" not in response.text


def test_remember_renews_only_until_requested_deadline(monkeypatch):
    from types import SimpleNamespace
    clock = SimpleNamespace(time=lambda: 1000)
    monkeypatch.setattr("app.mobile.time", clock)
    cloud = Cloud()
    first = ZhongyuSession("sxz", "student", "https://test.zykj.org", "old", "", "123", 1060)
    fresh = ZhongyuSession("sxz", "student", first.server_base, "new", "", "123", None)
    cloud.login = AsyncMock(side_effect=[first, fresh])
    with TestClient(create_app(cloud)) as client:
        headers = login_for_days(client, 7)
        clock.time = lambda: 1000 + 3 * 86400
        assert client.get("/api/messages", headers=headers).status_code == 200
        assert cloud.login.await_count == 2
        assert cloud.login.await_args.kwargs["allow_http"] is False
        clock.time = lambda: 1000 + 7 * 86400
        assert client.get("/api/messages", headers=headers).status_code == 401
        assert cloud.login.await_count == 2


def test_early_token_rejection_renews_reads_and_logout_revokes():
    cloud = Cloud()
    cloud.login = AsyncMock(wraps=cloud.login)
    client = TestClient(create_app(cloud))
    headers = login_for_days(client)
    cloud.get_all_notes = AsyncMock(side_effect=[ZhongyuAuthError("expired"), cloud.rows])
    assert client.get("/api/messages", headers=headers).status_code == 200
    assert cloud.login.await_count == 2
    assert client.delete("/api/session", headers=headers).status_code == 200
    assert client.get("/api/messages", headers=headers).status_code == 401
    assert cloud.login.await_count == 2


def test_default_session_does_not_reuse_password():
    cloud = Cloud()
    cloud.login = AsyncMock(wraps=cloud.login)
    client = TestClient(create_app(cloud))
    headers, _ = login(client, "mom")
    cloud.get_all_notes = AsyncMock(side_effect=ZhongyuAuthError("expired"))
    assert client.get("/api/messages", headers=headers).status_code == 401
    assert cloud.login.await_count == 1


def test_renewal_never_switches_students_or_replays_writes():
    cloud = Cloud()
    client = TestClient(create_app(cloud))
    headers = login_for_days(client)
    cloud.create_native_note = AsyncMock(side_effect=ZhongyuAuthError("expired"))
    response = client.post("/api/text", headers=headers, json={"text": "你好", "nonce": uuid.uuid4().hex})
    assert response.status_code == 409 and cloud.create_native_note.await_count == 1
    assert client.get("/api/messages", headers=headers).status_code == 200
    cloud.get_all_notes = AsyncMock(side_effect=ZhongyuAuthError("expired"))
    cloud.login = AsyncMock(return_value=ZhongyuSession(
        "sxz", "student", "https://test.zykj.org", "token", "", "another", None))
    assert client.get("/api/messages", headers=headers).status_code == 401
    assert client.get("/api/messages", headers=headers).status_code == 401
    assert cloud.login.await_count == 1


def test_web_conversation_append_poll_and_retry():
    cloud = Cloud()
    client = TestClient(create_app(cloud))
    headers, root = login(client, "dad")
    note = dict(row("book", root, "爸爸：读书", "12"), fileUrl="http://ezy-test.oss-cn-hangzhou.aliyuncs.com/original")
    cloud.rows.extend([note, dict(note, fileId="other", parentId="outside")])
    base = "https://ezy-test.oss-cn-hangzhou.aliyuncs.com"
    resources = [dict(fileId="book", userId="123", id="first", pageName="first", resourceType=2,
                      pageIndex=0, ossImageUrl=base + "/1.png")]
    original = resources[0].copy()

    async def api(student, path, **kw):
        if path.startswith("/CloudNotes/api/Resources/GetByFileId"):
            return dict(userId="123", resourceList=resources[:])
        if path.endswith("GenerateTokenV2Async"):
            return {}
        if path.endswith("Resources/AddOrUpdate"):
            assert all(r["fileId"] == "book" and r["pageIndex"] > 0 for r in kw["body"])
            resources.extend(dict(r, userId="123") for r in kw["body"])
        elif path.endswith("Notes/AddOrUpdate"):
            assert all(kw["body"][k] == note[k] for k in ("parentId", "fileId", "fileName", "fileUrl"))
            note["version"] += 1
        else:
            pytest.fail(path)

    cloud._call_api = api
    cloud._upload_oss_blobs = AsyncMock(return_value=base + "/")
    data = dict(text="收到", nonce=uuid.uuid4().hex, note="book")
    assert client.post("/api/text", headers=headers, json=dict(data, note="other")).status_code == 409
    for _ in range(2):
        reply = client.post("/api/text", headers=headers, json=data)
        assert reply.status_code == 200 and reply.json()["id"] == "book", reply.text
    assert cloud._upload_oss_blobs.await_count == 1
    assert len(resources) == 10 and resources[0] == original
    pages = client.get("/api/pages/book?detail=true", headers=headers).json()
    assert [p["index"] for p in pages] == [0, 1]
    assert pages[-1]["author"] == "dad"
    assert client.get("/api/messages?scan=0", headers=headers).json()[0]["lastIncoming"] == ""
    resources.append(dict(original, id="child", pageIndex=2, pageName="child"))
    summary = client.get("/api/messages?scan=0", headers=headers).json()[0]
    assert summary["pageCount"] == 3 and summary["lastIncoming"]
    picture = io.BytesIO()
    Image.new("RGB", (20, 20), "blue").save(picture, "PNG")
    res = client.post("/api/image", headers=headers, data=dict(note="book", nonce=uuid.uuid4().hex),
                      files={"photo": ("image.png", picture.getvalue(), "image/png")})
    assert res.status_code == 200
    assert len(resources) == 20 and resources[-1]["pageIndex"] == 3
    assert client.get("/api/messages?scan=0", headers=headers).json()[0]["lastIncoming"] == summary["lastIncoming"]
    assert resources[0] == original

    async def concurrent(*args):
        resources.append(dict(original, id="concurrent", pageIndex=4, pageName="concurrent"))
        return base + "/"

    cloud._upload_oss_blobs = concurrent
    changed = client.post("/api/text", headers=headers, json=dict(data, nonce=uuid.uuid4().hex))
    assert changed.status_code == 409
    assert len(resources) == 21 and resources[-1]["pageName"] == "concurrent"
