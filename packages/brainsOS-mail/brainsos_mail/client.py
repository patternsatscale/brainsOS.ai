"""brainsOS Mail Client.

Zero-dependency RFC 5322 compliant client utilizing python standard library
smtplib and imaplib.
"""

from __future__ import annotations

import email
import imaplib
import logging
import os
import re
import smtplib
import socket
import subprocess
import time
from email.message import EmailMessage
from email.utils import formatdate, make_msgid, parseaddr
from typing import Any

logger = logging.getLogger("brainsos_mail.client")


def _is_tcp_reachable(host: str, port: int, timeout: float = 0.2) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def _resolve_mail_container_ip() -> str | None:
    """Resolve mail-server container bridge IP when host ports are unpublished (compose.appliance.yml)."""
    for name in ("brainsos-app-mail-server", "brainsos-net-mail-server", "brainsos-mail-server"):
        try:
            proc = subprocess.run(
                ["docker", "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", name],
                capture_output=True,
                text=True,
                timeout=2.0,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                ip = proc.stdout.strip().split()[0]
                if ip:
                    return ip
        except (OSError, subprocess.SubprocessError) as exc:
            logger.debug("Docker inspect skipped for %s: %s", name, exc)
            continue
    return None


def _resolve_mail_endpoint(
    explicit_host: str | None,
    port_env: str,
    loopback_port_env: str,
    default_loopback_port: int,
    container_port: int,
) -> tuple[str, int]:
    """Resolve SMTP or IMAP (host, port) via 3-tier discovery:

    1. Explicit host override -> container_port.
    2. Docker internal DNS ('mail-server') -> container_port.
    3. Host loopback port -> container bridge IP -> loopback fallback.
    """
    if explicit_host:
        host = explicit_host
        default_port = str(container_port)
    else:
        try:
            socket.gethostbyname("mail-server")
            host = "mail-server"
            default_port = str(container_port)
        except (socket.gaierror, OSError):
            loopback_port = int(os.getenv(loopback_port_env, str(default_loopback_port)))
            if _is_tcp_reachable("127.0.0.1", loopback_port):
                host = "127.0.0.1"
                default_port = str(loopback_port)
            else:
                container_ip = _resolve_mail_container_ip()
                if container_ip:
                    host = container_ip
                    default_port = str(container_port)
                else:
                    host = "127.0.0.1"
                    default_port = str(loopback_port)

    return host, int(os.getenv(port_env, default_port))


def _format_msg_id(val: str) -> str:
    """Ensures message ID is enclosed in RFC 5322 angle brackets."""
    v = val.strip()
    if not v:
        return ""
    if not v.startswith("<") and not v.endswith(">"):
        return f"<{v}>"
    return v


def _escape_imap_search_term(val: str) -> str:
    """Strip CR/LF/NUL and escape backslashes then double quotes for IMAP SEARCH."""
    # Prevents IMAP command injection: without stripping CR/LF and escaping quotes
    # (backslash first so escaped quotes aren't double-escaped), untrusted input
    # could break out of "..." and inject commands like '\r\nLOGOUT' or 'OR ALL'.
    cleaned = re.sub(r"[\r\n\x00]", "", str(val))
    return cleaned.replace("\\", "\\\\").replace('"', '\\"')


def _sanitize_imap_mailbox(folder: str) -> str:
    """Strip CR/LF/NUL from IMAP mailbox name and quote if it contains spaces."""
    # Rejects control characters that could split an IMAP SELECT/APPEND line into
    # a second injected protocol command.
    cleaned = re.sub(r"[\r\n\x00]", "", str(folder)).strip()
    if not cleaned:
        raise ValueError("IMAP folder name must not be empty")
    if " " in cleaned and not (cleaned.startswith('"') and cleaned.endswith('"')):
        escaped = cleaned.replace("\\", "\\\\").replace('"', '\\"')
        return f'"{escaped}"'
    return cleaned


def _parse_imap_message(raw_email: bytes | bytearray, seq_num: str) -> dict[str, Any]:
    """Decode raw RFC 822 bytes into the standard 9-field message summary dictionary."""
    msg = email.message_from_bytes(raw_email)
    body = ""
    if msg.is_multipart():
        for part in msg.walk():
            if part.get_content_type() == "text/plain":
                payload = part.get_payload(decode=True)
                if isinstance(payload, bytes):
                    body = payload.decode(part.get_content_charset() or "utf-8", errors="replace")
                break
    else:
        payload = msg.get_payload(decode=True)
        if isinstance(payload, bytes):
            body = payload.decode(msg.get_content_charset() or "utf-8", errors="replace")

    return {
        "seq_num": seq_num,
        "message_id": msg.get("Message-ID", ""),
        "from": msg.get("From", ""),
        "to": msg.get("To", ""),
        "subject": msg.get("Subject", ""),
        "date": msg.get("Date", ""),
        "in_reply_to": msg.get("In-Reply-To", ""),
        "references": msg.get("References", ""),
        "body": body.strip(),
    }


class BrainsOSMailClient:
    """Lightweight mail client for brainsOS agents."""

    def __init__(
        self,
        smtp_host: str = "127.0.0.1",
        smtp_port: int = 25,
        imap_host: str = "127.0.0.1",
        imap_port: int = 143,
        username: str | None = None,
        password: str | None = None,
    ) -> None:
        self.smtp_host = smtp_host
        self.smtp_port = smtp_port
        self.imap_host = imap_host
        self.imap_port = imap_port
        self.username = username
        self.password = password

    @classmethod
    def from_env(cls) -> BrainsOSMailClient:
        """Initialize client from container or host environment variables."""
        smtp_host, smtp_port = _resolve_mail_endpoint(
            explicit_host=os.getenv("BRAINSOS_MAIL_SMTP_HOST", os.getenv("MAIL_SERVER_HOST")),
            port_env="BRAINSOS_MAIL_SMTP_PORT",
            loopback_port_env="MAIL_SMTP_PORT",
            default_loopback_port=10025,
            container_port=25,
        )
        imap_host, imap_port = _resolve_mail_endpoint(
            explicit_host=os.getenv("BRAINSOS_MAIL_IMAP_HOST", os.getenv("MAIL_SERVER_HOST")),
            port_env="BRAINSOS_MAIL_IMAP_PORT",
            loopback_port_env="MAIL_IMAP_PORT",
            default_loopback_port=10143,
            container_port=143,
        )

        return cls(
            smtp_host=smtp_host,
            smtp_port=smtp_port,
            imap_host=imap_host,
            imap_port=imap_port,
            username=os.getenv("AGENT_MAIL_USER"),
            password=os.getenv("AGENT_MAIL_PASSWORD"),
        )

    def sync_to_sent_folder(
        self,
        msg: EmailMessage | bytes,
        sent_folder: str = "Sent",
        flags: str = "\\Seen",
    ) -> bool:
        """Appends the raw RFC 822 email payload to the mailbox's Sent folder.

        Logs warnings without failing delivery if IMAP append encounters a transient error.
        """
        if not self.username or not self.password:
            logger.debug("IMAP sync skipped: username or password not configured")
            return False

        try:
            raw_bytes = msg.as_bytes() if isinstance(msg, EmailMessage) else msg
            msg_id = msg.get("Message-ID", "") if isinstance(msg, EmailMessage) else ""

            with imaplib.IMAP4(self.imap_host, self.imap_port) as imap:
                imap.login(self.username, self.password)
                mailbox = _sanitize_imap_mailbox(sent_folder)
                internal_date = imaplib.Time2Internaldate(time.time())

                status, response = imap.append(mailbox, flags, internal_date, raw_bytes)
                if status == "OK":
                    logger.debug("Successfully synced message %s to IMAP %s", msg_id, sent_folder)
                    return True
                else:
                    logger.warning(
                        "IMAP append to '%s' returned status %s: %s",
                        sent_folder,
                        status,
                        response,
                    )
                    return False
        except Exception as e:
            logger.warning("Transient error syncing message to IMAP folder '%s': %s", sent_folder, e)
            return False

    def _send_via_ses(
        self,
        msg: EmailMessage,
        source: str | None = None,
        destinations: list[str] | None = None,
    ) -> str:
        """Dispatches email via Amazon SES SendRawEmail API using boto3."""
        import boto3
        from botocore.exceptions import BotoCoreError, ClientError

        aws_region = (
            os.getenv("BRAINSOS_INFRA_AWS_REGION")
            or os.getenv("AWS_REGION")
            or os.getenv("AWS_DEFAULT_REGION")
            or "us-east-1"
        )
        aws_key = (
            os.getenv("INGRESS_AWS_ACCESS_KEY_ID")
            or os.getenv("BRAINSOS_INFRA_AWS_ACCESS_KEY_ID")
            or os.getenv("AWS_ACCESS_KEY_ID")
        )
        aws_secret = (
            os.getenv("INGRESS_AWS_SECRET_ACCESS_KEY")
            or os.getenv("BRAINSOS_INFRA_AWS_SECRET_ACCESS_KEY")
            or os.getenv("AWS_SECRET_ACCESS_KEY")
        )

        client_kwargs: dict[str, Any] = {"region_name": aws_region}
        if aws_key and aws_secret:
            client_kwargs["aws_access_key_id"] = aws_key
            client_kwargs["aws_secret_access_key"] = aws_secret

        ses_client = boto3.client("ses", **client_kwargs)

        send_args: dict[str, Any] = {
            "RawMessage": {"Data": msg.as_bytes()},
        }
        if source:
            send_args["Source"] = source
        if destinations:
            send_args["Destinations"] = destinations

        try:
            resp = ses_client.send_raw_email(**send_args)
            msg_id = resp.get("MessageId", "")
            logger.info("Email dispatched successfully via Amazon SES (MessageId: %s)", msg_id)
            return msg_id
        except (BotoCoreError, ClientError) as e:
            logger.error("Failed to send email via Amazon SES: %s", e)
            raise

    def _require_imap_credentials(self) -> tuple[str, str]:
        """Ensure IMAP username and password are configured before connecting."""
        if not self.username or not self.password:
            raise ValueError("IMAP operations require username and password")
        return self.username, self.password

    def _send_via_smtp(self, msg: EmailMessage) -> None:
        """Deliver an EmailMessage through the configured Postfix/SMTP relay."""
        with smtplib.SMTP(self.smtp_host, self.smtp_port) as server:
            if self.username and self.password:
                try:
                    server.login(self.username, self.password)
                except smtplib.SMTPException as exc:
                    # Trusted internal Postfix relays on brainsos-mail-net may accept
                    # messages without SASL AUTH when relaying locally.
                    logger.debug("SMTP login skipped (%s); attempting unauthenticated local relay", exc)
            server.send_message(msg)

    def send_mail(
        self,
        to: str,
        subject: str,
        body: str,
        from_addr: str | None = None,
        in_reply_to: str | None = None,
        references: str | None = None,
        html_body: str | None = None,
        extra_headers: dict[str, str] | None = None,
        sync_imap: bool = True,
        sent_folder: str = "Sent",
        force_ses: bool = False,
    ) -> str:
        """Compose and dispatch an RFC-compliant email message with dual-dispatch IMAP sync.

        Returns the generated Message-ID.
        """
        domain = os.getenv("BRAINSOS_LOCAL_DOMAIN") or os.getenv("BRAINSOS_DOMAIN", "brainsos.local")
        sender = from_addr or self.username or f"agent@{domain}"
        msg = EmailMessage()
        msg_id = make_msgid(domain=domain)

        msg["Message-ID"] = msg_id
        msg["Date"] = formatdate(localtime=True)
        msg["From"] = sender
        msg["To"] = to

        # RFC 5322 threading headers: normalize 'Re:' prefix so long chains stay readable,
        # and append in_reply_to to References so mail clients group the full thread.
        clean_subj = subject.strip()
        if in_reply_to:
            raw_subj = re.sub(r"^(re:\s*)+", "", clean_subj, flags=re.IGNORECASE).strip()
            msg["Subject"] = f"Re: {raw_subj}"

            reply_id = _format_msg_id(in_reply_to)
            msg["In-Reply-To"] = reply_id

            if references:
                ref_tokens = [_format_msg_id(t) for t in references.strip().split() if t.strip()]
                if reply_id not in ref_tokens:
                    ref_tokens.append(reply_id)
                msg["References"] = " ".join(ref_tokens)
            else:
                msg["References"] = reply_id
        else:
            msg["Subject"] = clean_subj
            if references:
                ref_tokens = [_format_msg_id(t) for t in references.strip().split() if t.strip()]
                msg["References"] = " ".join(ref_tokens)

        if extra_headers:
            for k, v in extra_headers.items():
                msg[k] = v

        msg.set_content(body)
        if html_body:
            msg.add_alternative(html_body, subtype="html")

        # Step 1: Outbound Dispatch
        # Internal domains (*.local, localhost, configured appliance domain) route via local
        # Postfix SMTP; external domains route via Amazon SES (with optional SMTP fallback).
        _, clean_to = parseaddr(to)
        effective_to = (clean_to or to).strip()
        _, clean_sender = parseaddr(sender)
        effective_sender = (clean_sender or sender).strip()
        to_domain = effective_to.split("@")[-1].lower().rstrip(">") if "@" in effective_to else ""
        is_internal = (
            not to_domain
            or to_domain.endswith(".local")
            or to_domain == "localhost"
            or "local.brainsos.ai" in to_domain
            or to_domain == os.getenv("BRAINSOS_LOCAL_DOMAIN", "").lower()
            or to_domain == os.getenv("BRAINSOS_DOMAIN", "").lower()
            or to_domain == os.getenv("BRAINSOS_MAIL_DOMAIN", "").lower()
        )
        is_external = not is_internal
        use_ses = force_ses or (is_external and os.getenv("BRAINSOS_MAIL_OUTBOUND_BACKEND", "ses") != "smtp")

        if use_ses:
            try:
                self._send_via_ses(msg, source=effective_sender, destinations=[effective_to])
            except Exception as e:
                logger.warning("SES outbound dispatch failed (%s), evaluating fallback...", e)
                if os.getenv("BRAINSOS_MAIL_ALLOW_FALLBACK", "true").lower() == "true":
                    self._send_via_smtp(msg)
                else:
                    raise
        else:
            self._send_via_smtp(msg)

        # Step 2: Dual-dispatch IMAP synchronization appends outbound mail to Sent so
        # agents and webmail users share a consistent conversation history.
        if sync_imap and self.username and self.password:
            self.sync_to_sent_folder(msg, sent_folder=sent_folder)

        return msg_id

    def fetch_messages(
        self,
        folder: str = "INBOX",
        criteria: str = "ALL",
        limit: int = 10,
    ) -> list[dict[str, Any]]:
        """Fetch messages matching criteria from the specified IMAP folder."""
        username, password = self._require_imap_credentials()
        results: list[dict[str, Any]] = []

        with imaplib.IMAP4(self.imap_host, self.imap_port) as imap:
            imap.login(username, password)

            mailbox = _sanitize_imap_mailbox(folder)
            status, _ = imap.select(mailbox)
            if status != "OK":
                return results

            status, msg_nums = imap.search(None, criteria)
            if status != "OK" or not msg_nums[0]:
                return results

            id_list = msg_nums[0].split()
            # Fetch latest messages up to limit
            for num in id_list[-limit:]:
                seq_str = num.decode() if isinstance(num, bytes) else str(num)
                typ, data = imap.fetch(seq_str, "(RFC822)")
                if typ != "OK" or not data or not isinstance(data[0], tuple) or len(data[0]) < 2:
                    continue

                raw_email = data[0][1]
                if not isinstance(raw_email, (bytes, bytearray)):
                    continue
                results.append(_parse_imap_message(raw_email, seq_str))

        return results

    def get_unread_messages(
        self,
        folder: str = "INBOX",
        limit: int = 10,
    ) -> list[dict[str, Any]]:
        """Fetch unread (UNSEEN) messages from the specified folder."""
        return self.fetch_messages(folder=folder, criteria="UNSEEN", limit=limit)

    def search_messages(
        self,
        query: str | None = None,
        subject: str | None = None,
        from_addr: str | None = None,
        since_date: str | None = None,
        before_date: str | None = None,
        unread_only: bool = False,
        folder: str = "INBOX",
        limit: int = 10,
    ) -> list[dict[str, Any]]:
        """Search messages matching criteria (keywords, subject, sender, date).

        Builds standard RFC 3501 IMAP SEARCH query.
        Example queries:
          - search_messages(query="deployment")
          - search_messages(subject="approval", unread_only=True)
          - search_messages(from_addr="admin@brainsos.local", since_date="20-Sep-2026")
        """
        tokens: list[str] = []
        if unread_only:
            tokens.append("UNSEEN")
        if query:
            tokens.append(f'TEXT "{_escape_imap_search_term(query)}"')
        if subject:
            tokens.append(f'SUBJECT "{_escape_imap_search_term(subject)}"')
        if from_addr:
            tokens.append(f'FROM "{_escape_imap_search_term(from_addr)}"')
        if since_date:
            tokens.append(f'SINCE "{_escape_imap_search_term(since_date)}"')
        if before_date:
            tokens.append(f'BEFORE "{_escape_imap_search_term(before_date)}"')

        criteria = " ".join(tokens) if tokens else "ALL"
        return self.fetch_messages(folder=folder, criteria=criteria, limit=limit)

    def list_folders(self) -> list[str]:
        """List all visible IMAP folders for the authenticated user."""
        username, password = self._require_imap_credentials()

        with imaplib.IMAP4(self.imap_host, self.imap_port) as imap:
            imap.login(username, password)
            status, folders = imap.list()
            if status != "OK" or not folders:
                return []
            result: list[str] = []
            for f in folders:
                if isinstance(f, bytes):
                    result.append(f.decode())
                elif isinstance(f, tuple) and f and isinstance(f[0], bytes):
                    result.append(f[0].decode())
            return result

    def read_message(
        self,
        message_id: str | None = None,
        seq_num: str | None = None,
        folder: str = "INBOX",
    ) -> dict[str, Any] | None:
        """Fetch and return a single message by Message-ID or IMAP sequence number."""
        username, password = self._require_imap_credentials()

        if message_id:
            clean_id = message_id.strip()
            # Clean enclosing angle brackets if present for IMAP header query
            header_query = clean_id
            if header_query.startswith("<") and header_query.endswith(">"):
                header_query = header_query[1:-1]
            criteria = f'HEADER Message-ID "{_escape_imap_search_term(header_query)}"'
            msgs = self.fetch_messages(folder=folder, criteria=criteria, limit=1)
            if msgs:
                return msgs[0]
            # Fallback search if exact HEADER match didn't return
            msgs = self.search_messages(query=clean_id, folder=folder, limit=1)
            return msgs[0] if msgs else None

        if seq_num:
            with imaplib.IMAP4(self.imap_host, self.imap_port) as imap:
                imap.login(username, password)
                mailbox = _sanitize_imap_mailbox(folder)
                status, _ = imap.select(mailbox)
                if status != "OK":
                    return None
                fetch_id = str(seq_num)
                typ, data = imap.fetch(fetch_id, "(RFC822)")
                if typ != "OK" or not data or not isinstance(data[0], tuple) or len(data[0]) < 2:
                    return None
                raw_email = data[0][1]
                if not isinstance(raw_email, (bytes, bytearray)):
                    return None
                return _parse_imap_message(raw_email, fetch_id)

        # If neither specified, fetch latest message in folder
        latest = self.fetch_messages(folder=folder, criteria="ALL", limit=1)
        return latest[0] if latest else None
