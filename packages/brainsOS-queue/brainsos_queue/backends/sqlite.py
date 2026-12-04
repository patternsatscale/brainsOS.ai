"""brainsos_queue sqlite backend — Persistent SQLite work queue backend."""

from __future__ import annotations

import asyncio
import contextlib
import json
import os
import sqlite3
import time
from pathlib import Path
from typing import Any

from brainsos_queue.backends.base import QueueBackend
from brainsos_queue.models import Task, TaskStatus


def get_default_queue_db_path() -> str:
    """Return default queue database path from environment or container default."""
    if "BRAINSOS_QUEUE_DB" in os.environ:
        return os.environ["BRAINSOS_QUEUE_DB"]
    if "BRAINSOS_DATA_DIR" in os.environ:
        return str(Path(os.environ["BRAINSOS_DATA_DIR"]) / "queue" / "tasks.db")
    return "/workspace/queue.db"


class SQLiteQueueBackend(QueueBackend):
    """Persistent SQLite-backed work queue.

    Enforces Rule 1 (Memory Plane Purity): Database path must never be placed inside /memories.
    """

    def __init__(self, db_path: str | Path | None = None) -> None:
        target_path = str(db_path) if db_path is not None else get_default_queue_db_path()
        # Rule 1 invariant: /memories is strictly for human-auditable Markdown notes,
        # never binary SQLite databases.
        resolved = Path(target_path).resolve()
        path_str = str(resolved)
        if "/memories" in path_str or "agent_memories" in path_str:
            raise ValueError(
                f"Rule 1 Invariant Violation: Queue database path '{db_path}' resides within /memories. "
                "Queue persistence files must reside in container workspace or host data paths."
            )

        self.db_path = str(resolved)
        # Ensure parent directory exists
        resolved.parent.mkdir(parents=True, exist_ok=True)

        self._lock = asyncio.Lock()
        self._notify_events: dict[str, asyncio.Event] = {}
        self._init_db()

    def _get_connection(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=30.0)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_db(self) -> None:
        # Note: `with sqlite3.Connection:` only commits/rolls back transactions without
        # closing the OS file descriptor; contextlib.closing() guarantees deterministic close.
        with contextlib.closing(self._get_connection()) as conn:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS tasks (
                    id TEXT PRIMARY KEY,
                    queue TEXT NOT NULL,
                    payload TEXT NOT NULL,
                    status TEXT NOT NULL,
                    partition_key TEXT,
                    created_at REAL NOT NULL,
                    started_at REAL,
                    completed_at REAL,
                    locked_at REAL,
                    locked_by TEXT,
                    retries INTEGER NOT NULL DEFAULT 0,
                    max_retries INTEGER NOT NULL DEFAULT 3,
                    error TEXT,
                    result TEXT
                )
                """
            )
            # Additive schema migration: inspect existing columns via PRAGMA table_info
            # so older queue databases gain lease/partition columns without losing tasks.
            cursor = conn.execute("PRAGMA table_info(tasks)")
            existing_cols = {col["name"] for col in cursor.fetchall()}
            if "partition_key" not in existing_cols:
                conn.execute("ALTER TABLE tasks ADD COLUMN partition_key TEXT")
            if "locked_at" not in existing_cols:
                conn.execute("ALTER TABLE tasks ADD COLUMN locked_at REAL")
            if "locked_by" not in existing_cols:
                conn.execute("ALTER TABLE tasks ADD COLUMN locked_by TEXT")

            conn.execute("CREATE INDEX IF NOT EXISTS idx_tasks_queue_status ON tasks(queue, status, created_at)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_tasks_partition_status ON tasks(partition_key, status)")
            conn.commit()

    def _get_event(self, queue_name: str) -> asyncio.Event:
        if queue_name not in self._notify_events:
            self._notify_events[queue_name] = asyncio.Event()
        return self._notify_events[queue_name]

    def notify(self, queue_name: str) -> None:
        """Signal waiting workers that a task in queue_name may be ready."""
        self._get_event(queue_name).set()

    def _row_to_task(self, row: sqlite3.Row) -> Task:
        row_keys = row.keys()
        return Task(
            id=row["id"],
            queue=row["queue"],
            payload=json.loads(row["payload"]),
            status=TaskStatus(row["status"]),
            partition_key=row["partition_key"] if "partition_key" in row_keys else None,
            created_at=row["created_at"],
            started_at=row["started_at"],
            completed_at=row["completed_at"],
            locked_at=row["locked_at"] if "locked_at" in row_keys else None,
            locked_by=row["locked_by"] if "locked_by" in row_keys else None,
            retries=row["retries"],
            max_retries=row["max_retries"],
            error=row["error"],
            result=json.loads(row["result"]) if row["result"] is not None else None,
        )

    async def enqueue(self, task: Task) -> Task:
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                conn.execute(
                    """
                    INSERT INTO tasks (
                        id, queue, payload, status, partition_key, created_at, started_at,
                        completed_at, locked_at, locked_by, retries, max_retries, error, result
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        task.id,
                        task.queue,
                        json.dumps(task.payload),
                        task.status.value,
                        task.partition_key,
                        task.created_at,
                        task.started_at,
                        task.completed_at,
                        task.locked_at,
                        task.locked_by,
                        task.retries,
                        task.max_retries,
                        task.error,
                        json.dumps(task.result) if task.result is not None else None,
                    ),
                )
                conn.commit()
            self.notify(task.queue)
        return task

    async def dequeue(self, queue_name: str) -> Task | None:
        return await self.acquire_task(worker_id="default-sqlite-worker", queue_name=queue_name)

    async def acquire_task(
        self,
        worker_id: str,
        lease_timeout_sec: float = 120.0,
        queue_name: str | None = None,
    ) -> Task | None:
        """Atomically acquires the oldest queued task whose partition is not currently executing."""
        async with self._lock:
            now = time.time()
            active_cutoff = now - lease_timeout_sec

            with contextlib.closing(self._get_connection()) as conn:
                # Why BEGIN IMMEDIATE: SQLite's default DEFERRED transaction only takes a
                # write lock on the first INSERT/UPDATE, which would let two connections
                # SELECT the same queued row before either marks it 'processing' (a classic
                # check-then-act race). BEGIN IMMEDIATE grabs the write lock up front so
                # lease reclamation, partition filtering, and checkout are strictly atomic.
                conn.isolation_level = None
                conn.execute("BEGIN IMMEDIATE")
                try:
                    # 1. Reclaim expired leases (locked_at <= active_cutoff) so a crashed
                    # worker cannot permanently wedge a thread partition.
                    conn.execute(
                        """
                        UPDATE tasks
                        SET status = 'failed',
                            error = 'Lease timeout exceeded (worker crashed)',
                            retries = retries + 1,
                            locked_at = NULL,
                            locked_by = NULL
                        WHERE status = 'processing'
                          AND locked_at IS NOT NULL
                          AND locked_at <= ?
                        """,
                        (active_cutoff,),
                    )

                    # 2. Partition serialization: partition_key NOT IN (...) ensures replies
                    # in the same thread run one at a time while independent threads run concurrently.
                    query = """
                        SELECT * FROM tasks
                        WHERE status IN ('queued', 'failed')
                          AND retries < max_retries
                          AND (
                              partition_key IS NULL
                              OR partition_key NOT IN (
                                  SELECT partition_key FROM tasks
                                  WHERE status = 'processing'
                                    AND partition_key IS NOT NULL
                                    AND locked_at IS NOT NULL
                                    AND locked_at > ?
                              )
                          )
                    """
                    params: list[Any] = [active_cutoff]
                    if queue_name is not None:
                        query += " AND queue = ?"
                        params.append(queue_name)

                    query += " ORDER BY created_at ASC LIMIT 1"

                    cursor = conn.execute(query, tuple(params))
                    row = cursor.fetchone()

                    if not row:
                        conn.execute("COMMIT")
                        if queue_name is not None:
                            event = self._get_event(queue_name)
                            event.clear()
                        return None

                    task = self._row_to_task(row)
                    task.mark_started(worker_id=worker_id)

                    conn.execute(
                        """
                        UPDATE tasks
                        SET status = ?,
                            started_at = ?,
                            locked_at = ?,
                            locked_by = ?
                        WHERE id = ?
                        """,
                        (task.status.value, task.started_at, task.locked_at, task.locked_by, task.id),
                    )
                    conn.execute("COMMIT")
                    return task
                except Exception:
                    conn.execute("ROLLBACK")
                    raise

    async def peek(self, queue_name: str) -> Task | None:
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                cursor = conn.execute(
                    """
                    SELECT * FROM tasks
                    WHERE queue = ? AND status IN ('queued', 'failed') AND retries < max_retries
                    ORDER BY created_at ASC
                    LIMIT 1
                    """,
                    (queue_name,),
                )
                row = cursor.fetchone()
                return self._row_to_task(row) if row else None

    async def update_task(self, task: Task) -> Task:
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                conn.execute(
                    """
                    UPDATE tasks SET
                        payload = ?,
                        status = ?,
                        started_at = ?,
                        completed_at = ?,
                        locked_at = ?,
                        locked_by = ?,
                        retries = ?,
                        error = ?,
                        result = ?
                    WHERE id = ?
                    """,
                    (
                        json.dumps(task.payload),
                        task.status.value,
                        task.started_at,
                        task.completed_at,
                        task.locked_at,
                        task.locked_by,
                        task.retries,
                        task.error,
                        json.dumps(task.result) if task.result is not None else None,
                        task.id,
                    ),
                )
                conn.commit()
            # Notify waiting workers on any state transition so released partitions can be scheduled
            self.notify(task.queue)
        return task

    async def heartbeat(self, task_id: str) -> None:
        """Refresh locked_at for a PROCESSING task so its lease is not reclaimed mid-run."""
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                conn.execute(
                    "UPDATE tasks SET locked_at = ? WHERE id = ? AND status = 'processing'",
                    (time.time(), task_id),
                )
                conn.commit()

    async def get_task(self, task_id: str) -> Task | None:
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                cursor = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,))
                row = cursor.fetchone()
                return self._row_to_task(row) if row else None

    async def size(self, queue_name: str, status: TaskStatus | None = None) -> int:
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                if status is None:
                    cursor = conn.execute("SELECT COUNT(*) FROM tasks WHERE queue = ?", (queue_name,))
                else:
                    cursor = conn.execute(
                        "SELECT COUNT(*) FROM tasks WHERE queue = ? AND status = ?",
                        (queue_name, status.value),
                    )
                return cursor.fetchone()[0]

    async def list_tasks(self, queue_name: str, status: TaskStatus | None = None) -> list[Task]:
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                if status is None:
                    cursor = conn.execute("SELECT * FROM tasks WHERE queue = ? ORDER BY created_at ASC", (queue_name,))
                else:
                    cursor = conn.execute(
                        "SELECT * FROM tasks WHERE queue = ? AND status = ? ORDER BY created_at ASC",
                        (queue_name, status.value),
                    )
                return [self._row_to_task(r) for r in cursor.fetchall()]

    async def clear(self, queue_name: str | None = None) -> None:
        async with self._lock:
            with contextlib.closing(self._get_connection()) as conn:
                if queue_name is None:
                    conn.execute("DELETE FROM tasks")
                    for event in self._notify_events.values():
                        event.clear()
                else:
                    conn.execute("DELETE FROM tasks WHERE queue = ?", (queue_name,))
                    event = self._get_event(queue_name)
                    event.clear()
                conn.commit()

    async def wait_for_item(self, queue_name: str, timeout: float | None = None) -> bool:
        event = self._get_event(queue_name)
        try:
            if timeout is not None:
                await asyncio.wait_for(event.wait(), timeout=timeout)
            else:
                await event.wait()
            return True
        except asyncio.TimeoutError:
            return False
