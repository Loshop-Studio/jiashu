from __future__ import annotations

import base64
import hashlib
import os

from cryptography.hazmat.primitives.ciphers.aead import AESGCM


class SecretBox:
    """AES-256-GCM symmetric encryption for stored credentials."""

    def __init__(self, master_key: str) -> None:
        if not master_key:
            raise ValueError("MASTER_KEY must not be empty")
        self._key = hashlib.sha256(master_key.encode("utf-8")).digest()
        self._aes = AESGCM(self._key)

    def encrypt(self, plaintext: str) -> str:
        nonce = os.urandom(12)
        ct = self._aes.encrypt(nonce, plaintext.encode("utf-8"), None)
        return base64.urlsafe_b64encode(nonce + ct).decode("ascii")

    def decrypt(self, token: str) -> str:
        raw = base64.urlsafe_b64decode(token.encode("ascii"))
        if len(raw) < 13:
            raise ValueError("Invalid ciphertext")
        nonce, ct = raw[:12], raw[12:]
        return self._aes.decrypt(nonce, ct, None).decode("utf-8")
