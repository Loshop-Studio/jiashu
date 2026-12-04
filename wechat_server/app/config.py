from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

from dotenv import load_dotenv

BASE_DIR = Path(__file__).resolve().parent.parent


@dataclass(frozen=True)
class Settings:
    public_base_url: str
    wechat_token: str
    wechat_app_id: str
    wechat_encoding_aes_key: str
    master_key: str
    database_path: Path
    native_note_assets_dir: Path
    default_folder_name: str
    sync_wait_seconds: float
    font_path: str

    @classmethod
    def from_env(cls) -> "Settings":
        load_dotenv(BASE_DIR / ".env")
        raw_db = os.getenv("DATABASE_PATH", "./data/wechat_notes.db")
        db_path = Path(raw_db)
        if not db_path.is_absolute():
            db_path = (BASE_DIR / db_path).resolve()

        raw_assets = os.getenv("NATIVE_NOTE_ASSETS_DIR", "../assets/native_note")
        assets_dir = Path(raw_assets)
        if not assets_dir.is_absolute():
            assets_dir = (BASE_DIR / assets_dir).resolve()

        return cls(
            public_base_url=os.getenv("PUBLIC_BASE_URL", "http://localhost:8000").rstrip("/"),
            wechat_token=os.getenv("WECHAT_TOKEN", ""),
            wechat_app_id=os.getenv("WECHAT_APP_ID", ""),
            wechat_encoding_aes_key=os.getenv("WECHAT_ENCODING_AES_KEY", ""),
            master_key=os.getenv("MASTER_KEY", ""),
            database_path=db_path,
            native_note_assets_dir=assets_dir,
            default_folder_name=os.getenv("DEFAULT_FOLDER_NAME", "家书").strip() or "家书",
            sync_wait_seconds=float(os.getenv("SYNC_WAIT_SECONDS", "4.0")),
            font_path=os.getenv("FONT_PATH", "").strip(),
        )
