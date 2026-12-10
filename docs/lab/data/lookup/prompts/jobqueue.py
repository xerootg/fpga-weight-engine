"""A small persistent job queue backed by SQLite.

Jobs are rows with a state machine: queued -> running -> done | failed.
Workers lease jobs for a fixed time; an expired lease puts the job back.
"""

import json
import sqlite3
import threading
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, List, Optional

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    payload TEXT NOT NULL,
    state TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL DEFAULT 3,
    lease_until REAL,
    created REAL NOT NULL,
    updated REAL NOT NULL,
    error TEXT
);
CREATE INDEX IF NOT EXISTS jobs_state ON jobs(state, created);
"""

QUEUED = "queued"
RUNNING = "running"
DONE = "done"
FAILED = "failed"


@dataclass
class Job:
    id: str
    kind: str
    payload: Dict[str, Any]
    state: str
    attempts: int
    max_attempts: int
    lease_until: Optional[float]
    created: float
    updated: float
    error: Optional[str] = None

    @classmethod
    def from_row(cls, row: sqlite3.Row) -> "Job":
        return cls(
            id=row["id"],
            kind=row["kind"],
            payload=json.loads(row["payload"]),
            state=row["state"],
            attempts=row["attempts"],
            max_attempts=row["max_attempts"],
            lease_until=row["lease_until"],
            created=row["created"],
            updated=row["updated"],
            error=row["error"],
        )


class JobQueue:
    def __init__(self, path: str, lease_seconds: float = 30.0):
        self.path = path
        self.lease_seconds = lease_seconds
        self._lock = threading.Lock()
        self._conn = sqlite3.connect(path, check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._conn.executescript(SCHEMA)
        self._conn.commit()

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    def enqueue(self, kind: str, payload: Dict[str, Any], max_attempts: int = 3) -> str:
        job_id = uuid.uuid4().hex
        now = time.time()
        with self._lock:
            self._conn.execute(
                "INSERT INTO jobs (id, kind, payload, state, attempts, max_attempts, created, updated)"
                " VALUES (?, ?, ?, ?, 0, ?, ?, ?)",
                (job_id, kind, json.dumps(payload), QUEUED, max_attempts, now, now),
            )
            self._conn.commit()
        return job_id

    def get(self, job_id: str) -> Optional[Job]:
        with self._lock:
            row = self._conn.execute("SELECT * FROM jobs WHERE id = ?", (job_id,)).fetchone()
        return Job.from_row(row) if row else None

    def _requeue_expired(self, now: float) -> int:
        cur = self._conn.execute(
            "UPDATE jobs SET state = ?, lease_until = NULL, updated = ?"
            " WHERE state = ? AND lease_until < ?",
            (QUEUED, now, RUNNING, now),
        )
        return cur.rowcount

    def lease(self, kinds: Optional[List[str]] = None) -> Optional[Job]:
        now = time.time()
        with self._lock:
            self._requeue_expired(now)
            if kinds:
                marks = ",".join("?" for _ in kinds)
                row = self._conn.execute(
                    f"SELECT * FROM jobs WHERE state = ? AND kind IN ({marks})"
                    " ORDER BY created LIMIT 1",
                    (QUEUED, *kinds),
                ).fetchone()
            else:
                row = self._conn.execute(
                    "SELECT * FROM jobs WHERE state = ? ORDER BY created LIMIT 1",
                    (QUEUED,),
                ).fetchone()
            if row is None:
                self._conn.commit()
                return None
            self._conn.execute(
                "UPDATE jobs SET state = ?, attempts = attempts + 1, lease_until = ?, updated = ?"
                " WHERE id = ?",
                (RUNNING, now + self.lease_seconds, now, row["id"]),
            )
            self._conn.commit()
            row = self._conn.execute("SELECT * FROM jobs WHERE id = ?", (row["id"],)).fetchone()
        return Job.from_row(row)

    def complete(self, job_id: str) -> None:
        now = time.time()
        with self._lock:
            self._conn.execute(
                "UPDATE jobs SET state = ?, lease_until = NULL, updated = ?, error = NULL WHERE id = ?",
                (DONE, now, job_id),
            )
            self._conn.commit()

    def fail(self, job_id: str, error: str) -> None:
        now = time.time()
        with self._lock:
            row = self._conn.execute("SELECT * FROM jobs WHERE id = ?", (job_id,)).fetchone()
            if row is None:
                return
            if row["attempts"] >= row["max_attempts"]:
                state = FAILED
            else:
                state = QUEUED
            self._conn.execute(
                "UPDATE jobs SET state = ?, lease_until = NULL, updated = ?, error = ? WHERE id = ?",
                (state, now, error, job_id),
            )
            self._conn.commit()

    def counts(self) -> Dict[str, int]:
        with self._lock:
            rows = self._conn.execute("SELECT state, COUNT(*) AS n FROM jobs GROUP BY state").fetchall()
        result = {QUEUED: 0, RUNNING: 0, DONE: 0, FAILED: 0}
        for row in rows:
            result[row["state"]] = row["n"]
        return result

    def purge_done(self, older_than: float) -> int:
        cutoff = time.time() - older_than
        with self._lock:
            cur = self._conn.execute("DELETE FROM jobs WHERE state = ? AND updated < ?", (DONE, cutoff))
            self._conn.commit()
        return cur.rowcount


@dataclass
class Worker:
    queue: JobQueue
    handlers: Dict[str, Callable[[Dict[str, Any]], None]]
    poll_seconds: float = 1.0
    _stop: threading.Event = field(default_factory=threading.Event)

    def stop(self) -> None:
        self._stop.set()

    def run_once(self) -> bool:
        job = self.queue.lease(list(self.handlers))
        if job is None:
            return False
        handler = self.handlers[job.kind]
        try:
            handler(job.payload)
        except Exception as exc:  # noqa: BLE001
            self.queue.fail(job.id, repr(exc))
        else:
            self.queue.complete(job.id)
        return True

    def run_forever(self) -> None:
        while not self._stop.is_set():
            if not self.run_once():
                self._stop.wait(self.poll_seconds)


def main() -> None:
    q = JobQueue(":memory:")
    q.enqueue("echo", {"text": "hello"})
    q.enqueue("echo", {"text": "world"})
    w = Worker(q, {"echo": lambda p: print(p["text"])})
    while w.run_once():
        pass
    print(q.counts())


if __name__ == "__main__":
    main()
