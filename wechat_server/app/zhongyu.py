from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import json
import re
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from email.utils import formatdate
from pathlib import Path
from typing import Any
from urllib.parse import urljoin, urlparse

import httpx
from cryptography.hazmat.primitives import padding as sym_padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

CHINA_TZ = timezone(timedelta(hours=8))

NATIVE_PAGE_ID = "a888b5fb-e65d-4611-a3af-1f80a0fb6ced"
NATIVE_IMAGE_NAME = (
    "B466246B6F67160E63431159941CD9A9screenCapture"
    "b59d24b6-00fa-4f53-bc4f-1df255a5101a.webp"
)
NATIVE_TEMPLATE_PATHS = (
    "page_router.bin",
    f"{NATIVE_PAGE_ID}/059848e4-1971-47fb-9e47-517266cdef05_matrix.bin",
    f"{NATIVE_PAGE_ID}/a2b4fb47-3623-45be-9fe9-57fc62e66651_file.bin",
    f"{NATIVE_PAGE_ID}/e339e39b-64d9-4de0-bfaa-dace2a3f8e7d_command.bin",
    f"{NATIVE_PAGE_ID}/header.bin",
    f"{NATIVE_PAGE_ID}/router.bin",
    f"{NATIVE_PAGE_ID}/snapshot.bin",
)

OSS_HOST_RE = re.compile(r"^ezy-[a-z0-9-]+\.oss-cn-[a-z0-9-]+\.aliyuncs\.com$")
SCHOOL_CODE_RE = re.compile(r"^[a-zA-Z0-9_-]{1,40}$")
AUTH_ERROR_RE = re.compile(
    r"密码错误|密码不正确|用户名或密码|账号或密码|身份验证|短信验证|"
    r"invalid (user|password|credential)|incorrect password",
    re.IGNORECASE,
)


class ZhongyuError(Exception):
    """Base error for Zhongyu API operations."""


class ZhongyuDirectoryError(ZhongyuError):
    """The selected folder cannot safely be used."""


class FolderIdConflict(ZhongyuDirectoryError):
    """The notes service explicitly rejected a new folder's primary key."""


def _duplicate_folder_id(envelope: dict) -> bool:
    # The service also uses 9999 for unrelated errors. Never expose database text.
    if str(envelope.get("code")) != "9999":
        return False
    for field in ("msg", "message"):
        value = envelope.get(field)
        if isinstance(value, str) and re.search(
            r"""Duplicate\s+entry\b[^\r\n]*?\bfor\s+key\s+['"`](?:ezy_notes\.)?PRIMARY['"`]""",
            value, re.IGNORECASE,
        ):
            return True
    return False


class ZhongyuSchoolCodeError(ZhongyuError):
    """A school code was invalid or did not resolve."""


class ZhongyuAuthError(ZhongyuError):
    """Credentials rejected or official App verification required."""


class HttpConfirmationRequired(ZhongyuAuthError):
    """School server only provides HTTP and user has not confirmed plaintext transport."""


@dataclass
class ZhongyuSession:
    school: str
    username: str
    server_base: str
    access_token: str
    client_code: str
    user_id: str
    token_exp: int | None


class NotesCodec:
    """Compatibility AES-128-ECB/PKCS7 codec for CloudNotes API."""

    ALPHABET = ":F0wKU!Qg3}UkbW+w[:9|D3-5h=:T;7t#_GZ4#G;~ZNSq{8;}QIP>'{q.lje"

    def __init__(self, instant: datetime | None = None) -> None:
        self.instant = instant or datetime.now(timezone.utc)

    @classmethod
    def derive_key(cls, instant: datetime) -> bytes:
        d = instant.astimezone(CHINA_TZ)
        offset = (d.year * d.month * d.day) % 60
        rotated = cls.ALPHABET[offset:] + cls.ALPHABET[:offset]
        first = chr(((d.day * d.month * 33 + 33) % 94) + 33)
        key_str = first + rotated[:14] + cls.ALPHABET[d.day + d.month]
        return key_str.encode("utf-8")

    def encode(self, text: str) -> str:
        key = self.derive_key(self.instant)
        padder = sym_padding.PKCS7(128).padder()
        padded = padder.update(text.encode("utf-8")) + padder.finalize()
        cipher = Cipher(algorithms.AES(key), modes.ECB())
        encryptor = cipher.encryptor()
        encrypted = encryptor.update(padded) + encryptor.finalize()
        return base64.b64encode(encrypted).decode("ascii")

    def decode(self, b64_text: str) -> Any:
        key = self.derive_key(self.instant)
        raw = base64.b64decode(b64_text)
        cipher = Cipher(algorithms.AES(key), modes.ECB())
        decryptor = cipher.decryptor()
        padded = decryptor.update(raw) + decryptor.finalize()
        unpadder = sym_padding.PKCS7(128).unpadder()
        plain = unpadder.update(padded) + unpadder.finalize()
        return json.loads(plain.decode("utf-8"))


def decode_jwt_payload(token: str) -> dict[str, Any]:
    parts = token.split(".")
    if len(parts) < 2:
        raise ZhongyuAuthError("登录响应缺少有效令牌")
    b64 = parts[1]
    b64 += "=" * ((4 - len(b64) % 4) % 4)
    try:
        return json.loads(base64.urlsafe_b64decode(b64).decode("utf-8"))
    except Exception as exc:
        raise ZhongyuAuthError("无法解析登录令牌") from exc


def parse_token_identity(token: str) -> tuple[str, int | None]:
    claims = decode_jwt_payload(token)
    uid = claims.get("http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier")
    if uid is None or not re.fullmatch(r"\d+", str(uid)):
        raise ZhongyuAuthError("登录响应缺少学生身份")
    exp_raw = claims.get("exp")
    exp = int(exp_raw) if isinstance(exp_raw, (int, float)) else None
    return str(uid), exp


def validate_school_base(address: str | None, allow_http: bool) -> str:
    parsed = urlparse(address or "")
    if (
        parsed.scheme not in ("http", "https")
        or parsed.username
        or parsed.password
        or parsed.query
        or not parsed.hostname
        or not (
            parsed.hostname.endswith(".zykj.org")
            or parsed.hostname.endswith(".zyai.cc")
        )
    ):
        raise ZhongyuError("学校网关返回了未识别的服务器地址")
    if parsed.scheme == "http" and not allow_http:
        raise HttpConfirmationRequired("该学校服务器仅提供 HTTP，请勾选确认传输说明后再绑定")
    return f"{parsed.scheme}://{parsed.netloc}{parsed.path}".rstrip("/")


def validate_oss_endpoint(value: Any) -> str:
    parsed = urlparse(str(value or ""))
    if (
        parsed.scheme not in ("http", "https")
        or parsed.username
        or parsed.password
        or parsed.query
        or parsed.fragment
        or (parsed.path not in ("", "/"))
        or not parsed.hostname
        or not OSS_HOST_RE.fullmatch(parsed.hostname)
    ):
        raise ZhongyuError("上传地址不在已验证的存储范围")
    return f"https://{parsed.hostname}/"


def china_day(instant: datetime) -> str:
    return instant.astimezone(CHINA_TZ).strftime("%Y%m%d")


def china_timestamp(instant: datetime) -> str:
    return instant.astimezone(CHINA_TZ).strftime("%Y-%m-%d %H:%M:%S")


def load_native_templates(assets_dir: Path) -> dict[str, bytes]:
    blobs: dict[str, bytes] = {}
    for rel in NATIVE_TEMPLATE_PATHS:
        file_path = assets_dir / rel
        if not file_path.is_file():
            raise FileNotFoundError(f"缺少中育原生笔记模板文件: {file_path}")
        blobs[rel] = file_path.read_bytes()
    return blobs


def display_signature(role: str | None) -> str:
    """Resolve stored role/signature to display name.

    Supports Android Jiashu presets ('dad' -> '爸爸', 'mom' -> '妈妈') as well as
    arbitrary custom signatures (e.g. '爷爷', '外婆').
    """
    raw = re.sub(r"[\r\n\x00-\x1f:：]+", "", (role or "")).strip()
    if not raw or raw == "dad":
        return "爸爸"
    if raw == "mom":
        return "妈妈"
    return raw[:10]


def normalize_role_value(raw: str | None) -> str:
    """Normalize user-provided role/signature for storage."""
    clean = re.sub(r"[\r\n\x00-\x1f:：]+", "", (raw or "")).strip()
    if not clean or clean in ("dad", "爸爸"):
        return "dad"
    if clean in ("mom", "妈妈"):
        return "mom"
    return clean[:10]


def format_jiashu_title(role: str, text: str, max_body_len: int = 60) -> str:
    """Format note title compatible with Android Jiashu app's parseLetter().

    Android Jiashu expects `爸爸：<1..60 chars single-line>` or `妈妈：<1..60 chars single-line>`.
    Also supports custom signatures like `爷爷：<正文>`.
    """
    prefix = display_signature(role)
    single = re.sub(r"[\r\n\x00-\x1f]+", " ", text).strip()
    # Avoid doubling prefix if the user already started their message with `<署名>：`
    for sep in ("：", ":"):
        lead = f"{prefix}{sep}"
        if single.startswith(lead) and single[len(lead) :].strip():
            single = single[len(lead) :].strip()
            break
    if not single:
        single = "微信消息"
    if len(single) > max_body_len:
        single = single[: max_body_len - 1] + "…"
    return f"{prefix}：{single}"


class ZhongyuClient:
    """Async client for Zhongyu CloudNotes operations."""

    def __init__(
        self,
        assets_dir: Path,
        http_client: httpx.AsyncClient | None = None,
        oss_client: httpx.AsyncClient | None = None,
    ) -> None:
        self.assets_dir = assets_dir
        self._templates: dict[str, bytes] | None = None
        self._http = http_client
        self._oss = oss_client

    def _get_templates(self) -> dict[str, bytes]:
        if self._templates is None:
            self._templates = load_native_templates(self.assets_dir)
        return self._templates

    async def _request_school(
        self,
        method: str,
        url: str,
        *,
        headers: dict[str, str],
        content: bytes | str | None = None,
        timeout: float = 20.0,
    ) -> httpx.Response:
        async def request(client):
            # A lost response to a write may already represent a successful save.
            attempts = 2 if method == "GET" else 1
            for attempt in range(attempts):
                try:
                    response = await client.request(
                        method, url, headers=headers, content=content, timeout=timeout,
                        follow_redirects=False,
                    )
                except (httpx.ConnectError, httpx.TimeoutException, httpx.ReadError):
                    if attempt + 1 == attempts:
                        raise
                else:
                    if attempt + 1 == attempts or response.status_code not in (502, 503, 504):
                        return response
                await asyncio.sleep(0.2)

        if self._http is not None:
            return await request(self._http)
        async with httpx.AsyncClient() as client:
            return await request(client)

    async def login(
        self,
        school: str,
        username: str,
        password: str,
        *,
        allow_http: bool = False,
        previous_base: str | None = None,
    ) -> ZhongyuSession:
        school = school.strip()
        if not SCHOOL_CODE_RE.fullmatch(school):
            raise ZhongyuSchoolCodeError("学校代码应为 1–40 个字母、数字、下划线或连字符")

        address = previous_base
        try:
            disc_resp = await self._request_school(
                "GET",
                f"https://hagateway.zyai.cc/api/discovery/{school}",
                headers={"Accept": "application/json"},
                timeout=15.0,
            )
        except httpx.RequestError as exc:
            if not previous_base:
                detail = "查询学校地址超时，请稍后重试" if isinstance(exc, httpx.TimeoutException) else "家书服务器无法连接中育学校查询网关"
                raise ZhongyuError(detail) from exc
        else:
            if disc_resp.status_code == 200:
                try:
                    data = disc_resp.json()
                except ValueError as exc:
                    raise ZhongyuError("学校查询网关返回了无效数据") from exc
                if not isinstance(data, dict) or not isinstance(data.get("server"), str) or not data["server"].strip():
                    raise ZhongyuSchoolCodeError("未查到学校服务器，请核对学校代码")
                address = data["server"]
            elif disc_resp.status_code == 404:
                raise ZhongyuSchoolCodeError("未查到这所学校，请核对学校代码")
            elif disc_resp.status_code < 500 or not previous_base:
                raise ZhongyuError(f"学校查询网关返回 HTTP {disc_resp.status_code}")

        base = validate_school_base(address, allow_http)
        resp = await self._request_school(
            "POST",
            f"{base}/api/TokenAuth/Login",
            headers={
                "Content-Type": "application/json",
                "AppName": "WebClient",
                "AppVersion": "0",
                "ClientCode": "",
            },
            content=json.dumps(
                {"userName": username, "password": password, "clientType": 1},
                ensure_ascii=False,
            ).encode("utf-8"),
            timeout=20.0,
        )
        if resp.status_code in (401, 403):
            raise ZhongyuAuthError("账号或密码未被接受，请重新绑定")
        if resp.status_code < 200 or resp.status_code >= 300:
            raise ZhongyuError(f"登录服务暂不可用（HTTP {resp.status_code}）")

        try:
            envelope = resp.json()
        except ValueError as exc:
            raise ZhongyuError("登录响应格式不正确") from exc

        if isinstance(envelope, dict) and envelope.get("success") is False:
            err = envelope.get("error") or {}
            reason = f"{err.get('message', '')} {err.get('details', '')}" if isinstance(err, dict) else ""
            if AUTH_ERROR_RE.search(reason):
                raise ZhongyuAuthError("账号或密码错误，或需先在官方 App 完成验证")
            raise ZhongyuError("登录服务未接受请求，请稍后重试")

        result = envelope.get("result") if isinstance(envelope, dict) else None
        if not isinstance(result, dict):
            raise ZhongyuError("登录响应缺少结果数据")

        if (
            result.get("needSmsVerification") is True
            or result.get("needSmsVerify") is True
            or result.get("needChangePwd") is True
        ):
            raise ZhongyuAuthError("请先在官方 App 完成短信验证或修改密码，再重新绑定")

        if result.get("roleType") != 1 or not isinstance(result.get("accessToken"), str):
            raise ZhongyuAuthError("仅支持有效的学生账号登录")

        token = result["accessToken"]
        user_id, exp = parse_token_identity(token)
        return ZhongyuSession(
            school=school,
            username=username,
            server_base=base,
            access_token=token,
            client_code=str(result.get("clientCode") or ""),
            user_id=user_id,
            token_exp=exp,
        )

    async def _call_api(
        self,
        session: ZhongyuSession,
        path: str,
        *,
        body: Any | None = None,
        notes: bool = False,
        instant: datetime | None = None,
    ) -> Any:
        codec = NotesCodec(instant) if notes else None
        method = "GET" if body is None else "POST"
        headers = {
            "Authorization": f"Bearer {session.access_token}",
            "AppName": "WebClient",
            "AppVersion": "0",
            "ClientCode": session.client_code,
            "Content-Type": "application/json",
        }
        payload: bytes | None = None
        if body is not None:
            raw_json = json.dumps(body, ensure_ascii=False, separators=(",", ":"))
            if codec is not None:
                payload = codec.encode(raw_json).encode("ascii")
            else:
                payload = raw_json.encode("utf-8")

        resp = await self._request_school(
            method,
            f"{session.server_base}{path}",
            headers=headers,
            content=payload,
            timeout=25.0,
        )
        if resp.status_code == 401:
            raise ZhongyuAuthError("登录令牌已失效")
        if resp.status_code == 403:
            raise ZhongyuError("服务器拒绝访问（HTTP 403）")
        if resp.status_code < 200 or resp.status_code >= 300:
            raise ZhongyuError(f"服务器返回 HTTP {resp.status_code}")

        try:
            envelope = resp.json()
        except ValueError as exc:
            raise ZhongyuError(f"服务器响应无法解析（HTTP {resp.status_code}）") from exc

        if not isinstance(envelope, dict):
            raise ZhongyuError("服务器响应格式不正确")

        if codec is not None:
            if str(envelope.get("code")) != "0":
                if (path == "/CloudNotes/api/Notes/AddOrUpdate"
                        and isinstance(body, dict) and str(body.get("type")) == "0"
                        and _duplicate_folder_id(envelope)):
                    raise FolderIdConflict("中育云笔记的目录编号已被占用")
                code = str(envelope.get("code", ""))
                safe_code = code if re.fullmatch(r"-?[0-9]{1,10}", code) else "未知"
                raise ZhongyuError(f"云笔记未接受请求（业务码 {safe_code}）")
            data = envelope.get("data")
            if isinstance(data, str) and data:
                try:
                    return codec.decode(data)
                except (ValueError, UnicodeError) as exc:
                    raise ZhongyuError("云笔记响应解码失败，请检查家书服务器的系统时间并重试") from exc
            return data

        if envelope.get("success") is not True:
            raise ZhongyuError("服务器未接受请求")
        return envelope.get("result")

    async def get_all_notes(
        self,
        session: ZhongyuSession,
        *,
        include_recycled: bool = False,
        instant: datetime | None = None,
    ) -> list[dict[str, Any]]:
        data = await self._call_api(
            session, "/CloudNotes/api/Notes/GetAll", notes=True, instant=instant
        )
        if (
            not isinstance(data, dict)
            or str(data.get("userId")) != session.user_id
            or not isinstance(data.get("noteList"), list)
        ):
            raise ZhongyuError("云笔记账号身份不匹配")
        notes: list[dict[str, Any]] = []
        for item in data["noteList"]:
            if not isinstance(item, dict):
                continue
            if not include_recycled and item.get("isRecycleBin") in (True, 1):
                continue
            notes.append(item)
        return notes

    async def ensure_root_folder(
        self,
        session: ZhongyuSession,
        folder_name: str,
        *,
        cached_folder_id: str | None = None,
        instant: datetime | None = None,
    ) -> str:
        seed = f"jiashu:v1:{session.school}:{session.user_id}"
        if folder_name != "家书":
            seed += ":" + folder_name
        return await self._ensure_folder(session, "0", folder_name, seed, instant)

    @staticmethod
    def private_folder(rows, parent, name):
        matches = [n for n in rows if str(n.get("type")) == "0"
                   and str(n.get("parentId")) == parent and n.get("fileName") == name
                   and n.get("isRecycleBin") not in (True, 1)]
        if not matches:
            return None
        key = matches[0].get("fileId")
        if len(matches) != 1:
            raise ZhongyuDirectoryError(f"发现多个「{name}」目录，请在平板核对同一层的同名目录并同步")
        if matches[0].get("shared") not in (False, 0):
            raise ZhongyuDirectoryError(f"无法确认「{name}」为私有目录，请在平板核对共享状态并同步")
        if (not isinstance(key, str) or not key or key == "0"
                or sum(n.get("fileId") == key for n in rows) != 1):
            raise ZhongyuDirectoryError("云笔记目录编号异常，请在平板同步后重试")
        return key

    async def _ensure_folder(self, session, parent, name, seed, instant=None, family=None):
        async def lookup():
            rows = await self.get_all_notes(session, include_recycled=True, instant=instant)
            if family and self.private_folder(rows, "0", family) != parent:
                raise ZhongyuDirectoryError("家书目录已变化，请在平板同步后重试")
            return self.private_folder(rows, parent, name), {n.get("fileId") for n in rows}

        existing, occupied = await lookup()
        if existing:
            return existing

        primary = uuid.uuid5(uuid.NAMESPACE_URL, seed).hex
        fallback = uuid.uuid5(uuid.NAMESPACE_URL, f"jiashu:retry:v1:{primary}").hex
        for key in (primary, fallback):
            if key in occupied:
                raise ZhongyuDirectoryError(
                    f"请在平板检查原有的「{name}」目录是否被移动或移入回收站，恢复后同步"
                )
            try:
                await self._call_api(
                    session, "/CloudNotes/api/Notes/AddOrUpdate",
                    body={"fileId": key, "fileName": name, "fileUrl": "", "parentId": parent, "type": "0"},
                    notes=True, instant=instant,
                )
            except FolderIdConflict:
                # A concurrent creator may already have registered the intended folder.
                # Give the index a chance to catch up before using a second ID.
                for delay in (0, 0.3):
                    if delay:
                        await asyncio.sleep(delay)
                    existing, occupied = await lookup()
                    if existing:
                        return existing
                    if key in occupied:
                        raise ZhongyuDirectoryError("原目录已移动或被回收，请在平板核对后同步") from None
                continue

            confirmed, _ = await lookup()
            if confirmed != key:
                raise ZhongyuDirectoryError("新建目录回读失败，请稍后重新登录")
            return key
        raise ZhongyuDirectoryError(f"「{name}」的两个目录编号均已被占用，请联系中育核查")

    async def ensure_role_folder(self, session, role, family="家书"):
        name = display_signature(role)
        rows = await self.get_all_notes(session, include_recycled=True)
        root = self.private_folder(rows, "0", family)
        if root:
            existing = self.private_folder(rows, root, name)
            if existing:
                return existing
        else:
            root = await self.ensure_root_folder(session, family)
        return await self._ensure_folder(session, root, name, f"jiashu:role:{root}:{name}", family=family)

    async def note_resources(self, session, key):
        query = NotesCodec().encode(f"fileId={key}")
        data = await self._call_api(session, "/CloudNotes/api/Resources/GetByFileId?" + query, notes=True)
        if str(data.get("userId")) != session.user_id or not isinstance(data.get("resourceList"), list):
            raise ZhongyuError("云笔记账号身份不匹配")
        pages = []
        for r in data["resourceList"]:
            if r.get("wasDeleted") in (True, 1):
                continue
            if r.get("fileId") != key or str(r.get("userId")) != session.user_id:
                raise ZhongyuError("笔记页面身份不匹配")
            pages.append(r)
        return pages

    async def page_details(self, session, key):
        pages = []
        for r in await self.note_resources(session, key):
            if str(r.get("resourceType")) != "2":
                continue
            url = urlparse(str(r.get("ossImageUrl", "")))
            if url.scheme not in ("http","https") or not OSS_HOST_RE.fullmatch(url.netloc):
                raise ZhongyuError("笔记图片地址异常")
            name = str(r.get("pageName") or r.get("id") or url.path)
            author = re.fullmatch(r"js-(dad|mom)-[a-f0-9]{32}", name.split("/")[-1])
            pages.append(dict(index=int(r.get("pageIndex", 0)),
                              id=hashlib.sha256(name.encode()).hexdigest(),
                              author=author[1] if author else "",
                              url=url._replace(scheme="https").geturl()))
        return sorted(pages, key=lambda p: p["index"])

    async def note_pages(self, session, key):
        return [p["url"] for p in await self.page_details(session, key)]

    async def _upload_oss_blobs(
        self,
        sts: dict[str, Any],
        prefix: str,
        page_hash: str,
        blobs: dict[str, bytes],
    ) -> str:
        https_root = validate_oss_endpoint(sts.get("endpoint"))
        bucket = str(sts.get("bucket") or "")
        access_key_id = str(sts.get("accessKeyId") or "")
        access_key_secret = str(sts.get("accessKeySecret") or "")
        security_token = str(sts.get("securityToken") or "")

        host_bucket = urlparse(https_root).hostname.split(".")[0]  # type: ignore[union-attr]
        if host_bucket != bucket or not all((access_key_id, access_key_secret, security_token)):
            raise ZhongyuError("临时上传凭据格式不正确")

        async def put_one(client: httpx.AsyncClient, rel_path: str, data: bytes) -> None:
            object_key = f"{prefix}{page_hash}/{rel_path}"
            http_date = formatdate(usegmt=True)
            content_type = "application/octet-stream" if rel_path.endswith(".bin") else "image/png"
            canonical = (
                f"PUT\n\n{content_type}\n{http_date}\n"
                f"x-oss-security-token:{security_token}\n/{bucket}/{object_key}"
            )
            sig = base64.b64encode(
                hmac.new(
                    access_key_secret.encode("utf-8"),
                    canonical.encode("utf-8"),
                    hashlib.sha1,
                ).digest()
            ).decode("ascii")
            resp = await client.put(
                urljoin(https_root, object_key),
                headers={
                    "Date": http_date,
                    "Content-Type": content_type,
                    "x-oss-security-token": security_token,
                    "Authorization": f"OSS {access_key_id}:{sig}",
                },
                content=data,
                timeout=25.0,
                follow_redirects=False,
            )
            if resp.status_code != 200:
                raise ZhongyuError(f"笔记资源上传失败（HTTP {resp.status_code}）")

        if self._oss is not None:
            await asyncio.gather(*(put_one(self._oss, k, v) for k, v in blobs.items()))
        else:
            async with httpx.AsyncClient(follow_redirects=False, timeout=25.0) as oss_client:
                await asyncio.gather(*(put_one(oss_client, k, v) for k, v in blobs.items()))

        # Match tablet 1.13.6 stored URL format (http://) while uploads used https://
        parsed = urlparse(https_root)
        return f"http://{parsed.hostname}/"

    async def _register_page(self, session, note_id, page_png, instant, page_hash, page_index,
                             validate_destination):
        day = china_day(instant)
        prefix = f"note_v2/res/{session.user_id}/{day}/{note_id}/"
        page_base = (
            f"/storage/emulated/0/Android/data/com.friday.cloudsnote/"
            f"userNote/{session.user_id}/note/{note_id}/{page_hash}"
        )

        # 1. Request STS upload token
        ts_ms = int(instant.timestamp() * 1000)
        sign_plain = f"{session.user_id}+note_v2+res+2++0+{note_id}+{ts_ms}"
        sign = hashlib.md5(sign_plain.encode("utf-8")).hexdigest().upper()
        sts = await self._call_api(
            session,
            "/api/services/app/ObjectStorage/GenerateTokenV2Async",
            body={
                "fc": 1,
                "fr": 1,
                "ft": 2,
                "fe": "",
                "fo": "0",
                "nonce": note_id,
                "ts": ts_ms,
                "sign": sign,
            },
            notes=False,
        )
        if not isinstance(sts, dict):
            raise ZhongyuError("服务器未返回上传凭据")

        # 2. Prepare 9 blobs and upload concurrently to OSS
        blobs = dict(self._get_templates())
        blobs[f"{NATIVE_PAGE_ID}/screenshot.png"] = page_png
        blobs[NATIVE_IMAGE_NAME] = page_png

        http_root = await self._upload_oss_blobs(sts, prefix, page_hash, blobs)

        # 3. Register 9 resources
        stamp = china_timestamp(instant)
        resources: list[dict[str, Any]] = []
        for rel_path, content in blobs.items():
            if rel_path == NATIVE_IMAGE_NAME:
                res_id = f"{page_base}/res/image/{NATIVE_IMAGE_NAME}"
                res_type = 0
            elif rel_path.endswith(".png"):
                res_id = f"{page_base}/{rel_path}"
                res_type = 2
            else:
                res_id = f"{page_base}/{rel_path}"
                res_type = 1
            resources.append(
                {
                    "id": res_id,
                    "fileId": note_id,
                    "pageName": page_base,
                    "pageIndex": page_index,
                    "md5": hashlib.md5(content).hexdigest().upper(),
                    "resourceType": res_type,
                    "ossImageUrl": urljoin(http_root, f"{prefix}{page_hash}/{rel_path}"),
                    "createTimeStamp": stamp,
                    "updateTimeStamp": stamp,
                    "toBeUploaded": False,
                    "wasDeleted": False,
                }
            )

        if validate_destination is not None:
            await validate_destination()
        await self._call_api(
            session,
            "/CloudNotes/api/Resources/AddOrUpdate",
            body=resources,
            notes=True,
            instant=instant,
        )

        return urljoin(http_root, prefix)

    async def append_native_page(self, session, *, note, page_png, marker, validate_destination):
        key = note["fileId"]
        if not re.fullmatch(r"[a-zA-Z0-9_-]+", key) or not re.fullmatch(r"js-(dad|mom)-[a-f0-9]{32}", marker):
            raise ZhongyuError("会话或页面编号无效")
        def manifest(rows):
            return sorted(tuple(str(r.get(k)) for k in
                                ("id", "pageName", "pageIndex", "resourceType", "md5", "ossImageUrl"))
                          for r in rows)

        def validate(rows):
            slots, names = {}, {}
            for row in rows:
                idx = str(row.get("pageIndex", ""))
                name = row.get("pageName")
                if (not isinstance(name, str) or not name or not idx.isdecimal()
                        or slots.setdefault(int(idx), name) != name or names.setdefault(name, int(idx)) != int(idx)):
                    raise ZhongyuDirectoryError("笔记页码冲突，已暂停追加")
            if not slots or not any(str(r.get("resourceType")) == "2" for r in rows):
                raise ZhongyuDirectoryError("笔记页面尚未同步")
            return max(slots) + 1

        before = await self.note_resources(session, key)
        index = validate(before)
        page = f"/storage/emulated/0/Android/data/com.friday.cloudsnote/userNote/{session.user_id}/note/{key}/{marker}"
        existing = [r for r in before if r.get("pageName") == page]
        if not existing:
            async def guard():
                await validate_destination()
                if manifest(await self.note_resources(session, key)) != manifest(before):
                    raise ZhongyuDirectoryError("笔记已变化，请刷新后重试")
            await self._register_page(session, key, page_png, datetime.now(timezone.utc), marker, index, guard)
        rows = await self.note_resources(session, key)
        validate(rows)
        mine = [r for r in rows if r.get("pageName") == page]
        if len(mine) != 9 or sum(str(r.get("resourceType")) == "2" for r in mine) != 1:
            raise ZhongyuDirectoryError("新页尚未完整同步，请刷新核对")
        await validate_destination()
        await self._call_api(session, "/CloudNotes/api/Notes/AddOrUpdate", notes=True,
                             body={**{k: note[k] for k in ("fileId", "parentId", "fileName", "fileUrl")}, "type": "12"})
        updated = await validate_destination(published=True)
        if int(updated.get("version") or 0) <= int(note.get("version") or 0):
            raise ZhongyuDirectoryError("新页发布尚未确认，请刷新核对")

    async def create_native_note(
        self,
        session: ZhongyuSession,
        *,
        parent_id: str,
        title: str,
        page_png: bytes,
        validate_destination=None,
        file_id: str | None = None,
        now: datetime | None = None,
    ) -> str:
        instant = now or datetime.now(timezone.utc)
        note_id = file_id or uuid.uuid4().hex
        if not re.fullmatch(r"[a-f0-9]{32}", note_id):
            raise ValueError("file_id must be 32 lowercase hex characters")

        page_hash = str(int(instant.timestamp() * 1000))
        file_url = await self._register_page(session, note_id, page_png, instant, page_hash, 0,
                                             validate_destination)
        # 4. Register note index (version=0)
        note_body = {
            "fileId": note_id,
            "fileName": title,
            "parentId": parent_id,
            "type": "12",
            "fileUrl": file_url,
        }
        await self._call_api(
            session,
            "/CloudNotes/api/Notes/AddOrUpdate",
            body=note_body,
            notes=True,
            instant=instant,
        )

        # 5. Tablet 1.13.6 compatibility: advance version 0 -> 1
        await self._publish_native_note(session, note_body, instant=instant)
        return note_id

    async def _publish_native_note(
        self,
        session: ZhongyuSession,
        expected: dict[str, Any],
        *,
        instant: datetime | None = None,
    ) -> None:
        notes = await self.get_all_notes(session, instant=instant)
        matches = [n for n in notes if n.get("fileId") == expected["fileId"]]
        if len(matches) != 1:
            raise ZhongyuError("笔记登记后未能回读确认")
        current = matches[0]
        if (
            str(current.get("type")) != "12"
            or current.get("shared") not in (False, 0, None)
            or any(current.get(k) != expected[k] for k in ("fileName", "parentId", "fileUrl"))
        ):
            raise ZhongyuError("笔记登记回读字段不一致")

        try:
            version = int(current.get("version"))
        except (TypeError, ValueError):
            raise ZhongyuError("笔记版本号异常")

        if version >= 1:
            return

        await self._call_api(
            session,
            "/CloudNotes/api/Notes/AddOrUpdate",
            body={
                "fileId": current["fileId"],
                "fileName": current["fileName"],
                "fileUrl": current["fileUrl"],
                "parentId": current["parentId"],
                "type": "12",
            },
            notes=True,
            instant=instant,
        )
