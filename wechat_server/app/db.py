from __future__ import annotations

import secrets
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path


@dataclass
class UserBinding:
    openid: str
    school_code: str
    server_base: str
    allow_http: bool
    username: str
    password_enc: str
    user_id: str
    access_token_enc: str
    token_exp: int | None
    client_code: str
    role: str
    target_folder_name: str
    target_folder_id: str | None
    status: str
    error_message: str | None
    updated_at: int


@dataclass
class NoteJob:
    msg_id: str
    openid: str
    file_id: str
    msg_type: str
    title: str
    folder_name: str
    status: str
    error_msg: str | None
    created_at: int
    updated_at: int


class Database:
    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=15.0)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA foreign_keys=ON")
        return conn

    def _init_schema(self) -> None:
        with self._connect() as conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS user_bindings (
                    openid TEXT PRIMARY KEY,
                    school_code TEXT NOT NULL,
                    server_base TEXT NOT NULL,
                    allow_http INTEGER NOT NULL DEFAULT 0,
                    username TEXT NOT NULL,
                    password_enc TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    access_token_enc TEXT NOT NULL,
                    token_exp INTEGER,
                    client_code TEXT NOT NULL DEFAULT '',
                    role TEXT NOT NULL DEFAULT 'dad',
                    target_folder_name TEXT NOT NULL DEFAULT '家书',
                    target_folder_id TEXT,
                    status TEXT NOT NULL DEFAULT 'active',
                    error_message TEXT,
                    updated_at INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS bind_tokens (
                    token TEXT PRIMARY KEY,
                    openid TEXT NOT NULL,
                    expires_at INTEGER NOT NULL,
                    used INTEGER NOT NULL DEFAULT 0
                );

                CREATE TABLE IF NOT EXISTS note_jobs (
                    msg_id TEXT PRIMARY KEY,
                    openid TEXT NOT NULL,
                    file_id TEXT NOT NULL,
                    msg_type TEXT NOT NULL,
                    title TEXT NOT NULL,
                    folder_name TEXT NOT NULL,
                    status TEXT NOT NULL,
                    error_msg TEXT,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                );

                CREATE INDEX IF NOT EXISTS idx_note_jobs_openid_created
                    ON note_jobs (openid, created_at DESC);
                """
            )

    # --- Bind tokens ---

    def create_bind_token(self, openid: str, ttl_seconds: int = 600) -> str:
        token = secrets.token_urlsafe(24)
        expires_at = int(time.time()) + ttl_seconds
        with self._connect() as conn:
            conn.execute("DELETE FROM bind_tokens WHERE expires_at < ?", (int(time.time()),))
            conn.execute(
                "INSERT INTO bind_tokens (token, openid, expires_at, used) VALUES (?, ?, ?, 0)",
                (token, openid, expires_at),
            )
        return token

    def get_valid_bind_token(self, token: str) -> str | None:
        now = int(time.time())
        with self._connect() as conn:
            row = conn.execute(
                "SELECT openid FROM bind_tokens WHERE token = ? AND used = 0 AND expires_at >= ?",
                (token, now),
            ).fetchone()
        return str(row["openid"]) if row else None

    def mark_bind_token_used(self, token: str) -> None:
        with self._connect() as conn:
            conn.execute("UPDATE bind_tokens SET used = 1 WHERE token = ?", (token,))

    # --- User bindings ---

    def upsert_binding(self, binding: UserBinding) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO user_bindings (
                    openid, school_code, server_base, allow_http, username,
                    password_enc, user_id, access_token_enc, token_exp, client_code,
                    role, target_folder_name, target_folder_id, status, error_message, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(openid) DO UPDATE SET
                    school_code=excluded.school_code,
                    server_base=excluded.server_base,
                    allow_http=excluded.allow_http,
                    username=excluded.username,
                    password_enc=excluded.password_enc,
                    user_id=excluded.user_id,
                    access_token_enc=excluded.access_token_enc,
                    token_exp=excluded.token_exp,
                    client_code=excluded.client_code,
                    role=excluded.role,
                    target_folder_name=excluded.target_folder_name,
                    target_folder_id=excluded.target_folder_id,
                    status=excluded.status,
                    error_message=excluded.error_message,
                    updated_at=excluded.updated_at
                """,
                (
                    binding.openid,
                    binding.school_code,
                    binding.server_base,
                    1 if binding.allow_http else 0,
                    binding.username,
                    binding.password_enc,
                    binding.user_id,
                    binding.access_token_enc,
                    binding.token_exp,
                    binding.client_code,
                    binding.role,
                    binding.target_folder_name,
                    binding.target_folder_id,
                    binding.status,
                    binding.error_message,
                    binding.updated_at,
                ),
            )

    def get_binding(self, openid: str) -> UserBinding | None:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT * FROM user_bindings WHERE openid = ?", (openid,)
            ).fetchone()
        if not row:
            return None
        return UserBinding(
            openid=row["openid"],
            school_code=row["school_code"],
            server_base=row["server_base"],
            allow_http=bool(row["allow_http"]),
            username=row["username"],
            password_enc=row["password_enc"],
            user_id=row["user_id"],
            access_token_enc=row["access_token_enc"],
            token_exp=row["token_exp"],
            client_code=row["client_code"],
            role=row["role"],
            target_folder_name=row["target_folder_name"],
            target_folder_id=row["target_folder_id"],
            status=row["status"],
            error_message=row["error_message"],
            updated_at=row["updated_at"],
        )

    def delete_binding(self, openid: str) -> bool:
        with self._connect() as conn:
            cur = conn.execute("DELETE FROM user_bindings WHERE openid = ?", (openid,))
            return cur.rowcount > 0

    def update_binding_session(
        self,
        openid: str,
        *,
        server_base: str,
        access_token_enc: str,
        token_exp: int | None,
        client_code: str,
        user_id: str,
    ) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                UPDATE user_bindings
                SET server_base = ?, access_token_enc = ?, token_exp = ?,
                    client_code = ?, user_id = ?, status = 'active',
                    error_message = NULL, updated_at = ?
                WHERE openid = ?
                """,
                (server_base, access_token_enc, token_exp, client_code, user_id, int(time.time()), openid),
            )

    def update_binding_folder(self, openid: str, folder_name: str, folder_id: str | None) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                UPDATE user_bindings
                SET target_folder_name = ?, target_folder_id = ?, updated_at = ?
                WHERE openid = ?
                """,
                (folder_name, folder_id, int(time.time()), openid),
            )

    def update_binding_role(self, openid: str, role: str) -> None:
        with self._connect() as conn:
            conn.execute(
                "UPDATE user_bindings SET role = ?, updated_at = ? WHERE openid = ?",
                (role, int(time.time()), openid),
            )

    def mark_binding_error(self, openid: str, status: str, error_message: str) -> None:
        with self._connect() as conn:
            conn.execute(
                "UPDATE user_bindings SET status = ?, error_message = ?, updated_at = ? WHERE openid = ?",
                (status, error_message, int(time.time()), openid),
            )

    # --- Note jobs (idempotency & status) ---

    def create_job_if_absent(self, job: NoteJob) -> bool:
        with self._connect() as conn:
            cur = conn.execute(
                """
                INSERT OR IGNORE INTO note_jobs (
                    msg_id, openid, file_id, msg_type, title, folder_name,
                    status, error_msg, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    job.msg_id,
                    job.openid,
                    job.file_id,
                    job.msg_type,
                    job.title,
                    job.folder_name,
                    job.status,
                    job.error_msg,
                    job.created_at,
                    job.updated_at,
                ),
            )
            return cur.rowcount == 1

    def get_job(self, msg_id: str) -> NoteJob | None:
        with self._connect() as conn:
            row = conn.execute("SELECT * FROM note_jobs WHERE msg_id = ?", (msg_id,)).fetchone()
        return self._row_to_job(row) if row else None

    def get_latest_job(self, openid: str) -> NoteJob | None:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT * FROM note_jobs WHERE openid = ? ORDER BY created_at DESC LIMIT 1",
                (openid,),
            ).fetchone()
        return self._row_to_job(row) if row else None

    def update_job(
        self, msg_id: str, *, status: str, error_msg: str | None = None, folder_name: str | None = None
    ) -> None:
        with self._connect() as conn:
            if folder_name is not None:
                conn.execute(
                    """
                    UPDATE note_jobs
                    SET status = ?, error_msg = ?, folder_name = ?, updated_at = ?
                    WHERE msg_id = ?
                    """,
                    (status, error_msg, folder_name, int(time.time()), msg_id),
                )
            else:
                conn.execute(
                    """
                    UPDATE note_jobs
                    SET status = ?, error_msg = ?, updated_at = ?
                    WHERE msg_id = ?
                    """,
                    (status, error_msg, int(time.time()), msg_id),
                )

    @staticmethod
    def _row_to_job(row: sqlite3.Row) -> NoteJob:
        return NoteJob(
            msg_id=row["msg_id"],
            openid=row["openid"],
            file_id=row["file_id"],
            msg_type=row["msg_type"],
            title=row["title"],
            folder_name=row["folder_name"],
            status=row["status"],
            error_msg=row["error_msg"],
            created_at=row["created_at"],
            updated_at=row["updated_at"],
        )
