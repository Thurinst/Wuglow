"""Mailer adapter. Local dev uses OutboxMailer (in-memory, inspectable by
tests and -- only when explicitly enabled -- the dev outbox endpoint) or
ConsoleMailer. Production swaps in SMTP / a hosted provider; the service
layer only knows send(to, subject, body). Tokens travel in the mail body
only, never in API responses or logs of the service layer.
"""
from __future__ import annotations

import os
import smtplib
import threading
from email.message import EmailMessage


class OutboxMailer:
    def __init__(self):
        self._lock = threading.Lock()
        self.messages: list = []

    def send(self, to: str, subject: str, body: str) -> None:
        with self._lock:
            self.messages.append({"to": to, "subject": subject, "body": body})

    def for_recipient(self, to: str) -> list:
        with self._lock:
            return [dict(m) for m in self.messages if m["to"] == to]


class ConsoleMailer:
    """Dev only: prints the mail (including token link) to stdout."""

    def send(self, to: str, subject: str, body: str) -> None:
        print(f"[mail] to={to} subject={subject}\n{body}", flush=True)


class SmtpMailer:
    """Stdlib SMTP. Config via SMTP_HOST/PORT/USER/PASSWORD/FROM, STARTTLS."""

    def __init__(self):
        self.host = os.environ["SMTP_HOST"]
        self.port = int(os.environ.get("SMTP_PORT", "587"))
        self.user = os.environ.get("SMTP_USER", "")
        self.password = os.environ.get("SMTP_PASSWORD", "")
        self.sender = os.environ.get("SMTP_FROM", self.user)

    def send(self, to: str, subject: str, body: str) -> None:
        msg = EmailMessage()
        msg["From"], msg["To"], msg["Subject"] = self.sender, to, subject
        msg.set_content(body)
        with smtplib.SMTP(self.host, self.port, timeout=15) as smtp:
            smtp.starttls()
            if self.user:
                smtp.login(self.user, self.password)
            smtp.send_message(msg)


def make_mailer(kind: str):
    kind = (kind or "outbox").lower()
    if kind == "outbox":
        return OutboxMailer()
    if kind == "console":
        return ConsoleMailer()
    if kind == "smtp":
        return SmtpMailer()
    raise ValueError(f"unknown MAILER={kind!r} (outbox|console|smtp)")
