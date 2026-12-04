from __future__ import annotations

import base64
import hashlib
import hmac
import os
import struct
import time
import xml.etree.ElementTree as ET
from dataclasses import dataclass

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes


class WeChatCryptoError(Exception):
    """Raised when WeChat signature verification or AES crypto fails."""


@dataclass
class WeChatMessage:
    to_user: str
    from_user: str
    create_time: int
    msg_type: str
    msg_id: str
    content: str = ""
    pic_url: str = ""
    event: str = ""
    event_key: str = ""


def verify_signature(token: str, signature: str, timestamp: str, nonce: str) -> bool:
    if not token or not signature:
        return False
    items = sorted([token, timestamp, nonce])
    digest = hashlib.sha1("".join(items).encode("utf-8")).hexdigest()
    return hmac.compare_digest(digest, signature)


def verify_msg_signature(
    token: str, msg_signature: str, timestamp: str, nonce: str, encrypt_b64: str
) -> bool:
    if not token or not msg_signature:
        return False
    items = sorted([token, timestamp, nonce, encrypt_b64])
    digest = hashlib.sha1("".join(items).encode("utf-8")).hexdigest()
    return hmac.compare_digest(digest, msg_signature)


def _pkcs7_pad_32(data: bytes) -> bytes:
    block_size = 32
    pad_len = block_size - (len(data) % block_size)
    return data + bytes([pad_len] * pad_len)


def _pkcs7_unpad_32(data: bytes) -> bytes:
    if not data:
        raise WeChatCryptoError("Empty decrypted payload")
    pad_len = data[-1]
    if pad_len < 1 or pad_len > 32 or pad_len > len(data):
        raise WeChatCryptoError("Invalid PKCS7 padding")
    if data[-pad_len:] != bytes([pad_len] * pad_len):
        raise WeChatCryptoError("Corrupted PKCS7 padding")
    return data[:-pad_len]


class WeChatCrypto:
    """WeChat Official Account AES-256-CBC message encryption/decryption."""

    def __init__(self, token: str, encoding_aes_key: str, app_id: str) -> None:
        self.token = token
        self.app_id = app_id
        if len(encoding_aes_key) != 43:
            raise WeChatCryptoError("WECHAT_ENCODING_AES_KEY must be 43 characters")
        self.aes_key = base64.b64decode(encoding_aes_key + "=")
        if len(self.aes_key) != 32:
            raise WeChatCryptoError("Decoded AES key must be 32 bytes")
        self.iv = self.aes_key[:16]

    def decrypt(self, encrypt_b64: str, msg_signature: str, timestamp: str, nonce: str) -> str:
        if not verify_msg_signature(self.token, msg_signature, timestamp, nonce, encrypt_b64):
            raise WeChatCryptoError("WeChat msg_signature verification failed")
        raw = base64.b64decode(encrypt_b64)
        cipher = Cipher(algorithms.AES(self.aes_key), modes.CBC(self.iv))
        decryptor = cipher.decryptor()
        padded = decryptor.update(raw) + decryptor.finalize()
        plain = _pkcs7_unpad_32(padded)
        if len(plain) < 20:
            raise WeChatCryptoError("Decrypted payload too short")
        msg_len = struct.unpack("!I", plain[16:20])[0]
        xml_bytes = plain[20 : 20 + msg_len]
        from_app_id = plain[20 + msg_len :].decode("utf-8")
        if self.app_id and from_app_id != self.app_id:
            raise WeChatCryptoError("WeChat AppID mismatch")
        return xml_bytes.decode("utf-8")

    def encrypt(self, reply_xml: str, nonce: str, timestamp: str | None = None) -> str:
        ts = timestamp or str(int(time.time()))
        xml_bytes = reply_xml.encode("utf-8")
        packed = (
            os.urandom(16)
            + struct.pack("!I", len(xml_bytes))
            + xml_bytes
            + self.app_id.encode("utf-8")
        )
        padded = _pkcs7_pad_32(packed)
        cipher = Cipher(algorithms.AES(self.aes_key), modes.CBC(self.iv))
        encryptor = cipher.encryptor()
        enc_b64 = base64.b64encode(encryptor.update(padded) + encryptor.finalize()).decode("ascii")
        sig = hashlib.sha1("".join(sorted([self.token, ts, nonce, enc_b64])).encode("utf-8")).hexdigest()
        return (
            "<xml>"
            f"<Encrypt><![CDATA[{enc_b64}]]></Encrypt>"
            f"<MsgSignature><![CDATA[{sig}]]></MsgSignature>"
            f"<TimeStamp>{ts}</TimeStamp>"
            f"<Nonce><![CDATA[{nonce}]]></Nonce>"
            "</xml>"
        )


def _safe_parse_xml(xml_text: str) -> ET.Element:
    if "<!DOCTYPE" in xml_text.upper() or "<!ENTITY" in xml_text.upper():
        raise ValueError("XML DTD/ENTITY is not allowed")
    return ET.fromstring(xml_text)


def extract_encrypt_field(xml_text: str) -> str | None:
    root = _safe_parse_xml(xml_text)
    node = root.find("Encrypt")
    return node.text.strip() if node is not None and node.text else None


def parse_message_xml(xml_text: str) -> WeChatMessage:
    root = _safe_parse_xml(xml_text)

    def get(tag: str) -> str:
        node = root.find(tag)
        return node.text if node is not None and node.text is not None else ""

    create_time = int(get("CreateTime") or "0")
    from_user = get("FromUserName")
    msg_id = get("MsgId") or f"{from_user}:{create_time}:{get('Event')}"
    return WeChatMessage(
        to_user=get("ToUserName"),
        from_user=from_user,
        create_time=create_time,
        msg_type=get("MsgType"),
        msg_id=msg_id,
        content=get("Content"),
        pic_url=get("PicUrl"),
        event=get("Event"),
        event_key=get("EventKey"),
    )


def _escape_cdata(text: str) -> str:
    return text.replace("]]>", "]]]]><![CDATA[>")


def build_text_reply(to_user: str, from_user: str, content: str) -> str:
    ts = int(time.time())
    safe_content = _escape_cdata(content)
    return (
        "<xml>"
        f"<ToUserName><![CDATA[{_escape_cdata(to_user)}]]></ToUserName>"
        f"<FromUserName><![CDATA[{_escape_cdata(from_user)}]]></FromUserName>"
        f"<CreateTime>{ts}</CreateTime>"
        "<MsgType><![CDATA[text]]></MsgType>"
        f"<Content><![CDATA[{safe_content}]]></Content>"
        "</xml>"
    )
