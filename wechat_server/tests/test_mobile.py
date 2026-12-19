import io
import uuid
from unittest.mock import AsyncMock

import httpx
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.mobile import create_app, ROOT
from app.zhongyu import ZhongyuClient, ZhongyuSession, ZhongyuError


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
