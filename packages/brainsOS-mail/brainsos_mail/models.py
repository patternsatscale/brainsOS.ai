"""Data models for brainsOS email parsing and transport."""

from __future__ import annotations

from pydantic import BaseModel, Field


class Attachment(BaseModel):
    """MIME attachment contained within an inbound or outbound email."""

    filename: str
    content_type: str
    payload: bytes
    size: int


class ParsedInboundEmail(BaseModel):
    """Cleaned and normalized inbound email payload."""

    message_id: str
    thread_id: str
    sender: str
    recipient: str
    subject: str
    # clean_body: signature-trimmed plain text (keeps reply chain by default);
    # body: raw plain text; html_body: raw HTML part if any; raw_mime: original RFC 5322 bytes.
    clean_body: str
    body: str = ""
    html_body: str | None = None
    date: str = ""
    raw_mime: bytes
    attachments: list[Attachment] = Field(default_factory=list)
