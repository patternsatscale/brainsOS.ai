"""Shared primitives for the email -> Hermes run -> reply pipeline (Ticket #295).

* ``canonical_session_id`` — the single session key used for one agent's email thread across
  Hermes (``/v1/runs`` ``session_id``), Hermes Langfuse traces, LiteLLM Langfuse traces and the
  worker's own ``email-run`` trace.
* ``failure_email_body`` — the plain-language failure reply sent to the sender when a run does
  not complete. Raw errors and stack traces are never included (they go to logs/Langfuse only).
"""

from __future__ import annotations

import hashlib
import html
import re
from html.parser import HTMLParser
from typing import Any
from urllib.parse import urlparse

# ==============================================================================
# 1. Run Outcomes, Session Keys, and Failure Replies
# ==============================================================================

# Terminal outcomes produced by the adapter / worker.
RUN_COMPLETED = "completed"
RUN_FAILED = "failed"
RUN_CANCELLED = "cancelled"
RUN_INTERRUPTED = "interrupted"
RUN_TIMEOUT = "timeout"
RUN_REJECTED = "rejected"
RUN_EMPTY = "empty"
RUN_UNREACHABLE = "unreachable"

_MAX_SESSION_LEN = 160


def reply_subject(subject: str) -> str:
    """Ensure email reply subjects have a single 'Re: ' prefix."""
    return subject if subject.lower().startswith("re:") else f"Re: {subject}"


def _strip_code_fence(text: str, *, allow_markdown: bool = False) -> str:
    """Strip an outer ```html (or ```markdown) code fence if the entire payload is wrapped."""
    lang_group = r"(?:html|markdown)?" if allow_markdown else r"(?:html)?"
    match = re.match(rf"^\s*```{lang_group}\s*\n(.*?)\n\s*```\s*$", text, re.DOTALL | re.IGNORECASE)
    return match.group(1).strip() if match else text


def canonical_session_id(agent_id: str, thread_id: str) -> str:
    """Return the canonical session key ``mail-<agent>-<thread>`` (``[A-Za-z0-9_-]`` only).

    The key is scoped per agent so two agents on the same email thread never share a session.
    Long thread ids are truncated and suffixed with a short stable hash.
    """
    agent = re.sub(r"[^A-Za-z0-9_-]", "_", (agent_id or "agent").strip()) or "agent"
    thread = re.sub(r"[^A-Za-z0-9_-]", "_", (thread_id or "").strip().strip("<>").strip()) or "no-thread"
    session = f"mail-{agent}-{thread}"
    if len(session) > _MAX_SESSION_LEN:
        digest = hashlib.sha256(thread.encode("utf-8")).hexdigest()[:12]
        session = f"{session[: _MAX_SESSION_LEN - 13]}-{digest}"
    return session


def idempotency_key_for(message_id: str | None, fallback: str) -> str:
    """Hermes ``Idempotency-Key``: 1-255 visible ASCII characters derived from the Message-ID."""
    raw = (message_id or "").strip().strip("<>").strip() or fallback
    key = "".join(ch for ch in raw if 33 <= ord(ch) <= 126)
    if not key:
        key = hashlib.sha256(fallback.encode("utf-8")).hexdigest()
    if len(key) > 200:
        key = f"{key[:180]}-{hashlib.sha256(key.encode('utf-8')).hexdigest()[:16]}"
    return f"mail:{key}"


_EXPLANATIONS: dict[str, str] = {
    RUN_FAILED: "I ran into a problem while working on your request and could not finish it.",
    RUN_CANCELLED: "Your request was stopped before it finished.",
    RUN_INTERRUPTED: "The agent service restarted while I was working on your request, so the work did not finish.",
    RUN_TIMEOUT: "Your request ran longer than the maximum time allowed for a single run ({budget}) and was stopped.",
    RUN_REJECTED: "I could not start working on your request because of a configuration problem on our side.",
    RUN_EMPTY: "I finished working on your request but did not produce a reply.",
    RUN_UNREACHABLE: "I could not reach the agent service to work on your request.",
}


def _format_budget(seconds: float | None) -> str:
    if not seconds:
        return "the configured limit"
    seconds = int(seconds)
    if seconds >= 3600:
        hours = seconds / 3600
        return f"{hours:g} hour" + ("" if hours == 1 else "s")
    minutes = max(1, seconds // 60)
    return f"{minutes} minute" + ("" if minutes == 1 else "s")


def failure_email_body(
    status: str,
    *,
    agent_name: str,
    reference: str | None = None,
    budget_sec: float | None = None,
) -> str:
    """Builds the plain-language failure reply (explanation + recommendations, no raw errors)."""
    explanation = _EXPLANATIONS.get(status, _EXPLANATIONS[RUN_FAILED]).format(budget=_format_budget(budget_sec))

    recommendations = [
        "Reply to this email to try again. Your original message is kept in this thread's history.",
    ]
    if status == RUN_TIMEOUT:
        recommendations.append(
            "Large jobs work best in stages: ask for a first milestone (for example an outline or a "
            "single page) and build on it in follow-up emails."
        )
    elif status in (RUN_FAILED, RUN_EMPTY):
        recommendations.append(
            "If the request is large or has several parts, try splitting it into smaller, specific steps."
        )
    elif status in (RUN_INTERRUPTED, RUN_UNREACHABLE):
        recommendations.append("This is usually temporary. Waiting a few minutes before retrying often helps.")
    recommendations.append(
        "If it keeps happening, contact the system operator"
        + (f" and quote reference {reference}." if reference else ".")
    )

    lines = [
        "Hello,",
        "",
        explanation,
        "",
        "What you can do:",
        *[f"- {item}" for item in recommendations],
        "",
        f"— {agent_name}",
    ]
    return "\n".join(lines)


# ==============================================================================
# 2. Markdown-to-HTML Formatter
# ==============================================================================


def _replace_markdown_links(text: str, render_fn: Any) -> str:
    """Replace Markdown [label](url) links with balanced parenthesis support in url."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        if text[i] == "[":
            close_bracket = text.find("]", i + 1)
            if (
                close_bracket != -1
                and close_bracket > i + 1
                and close_bracket + 1 < n
                and text[close_bracket + 1] == "("
                and "\n" not in text[i + 1 : close_bracket]
            ):
                label = text[i + 1 : close_bracket]
                j = close_bracket + 2
                depth = 1
                while j < n and depth > 0:
                    ch = text[j]
                    if ch == "\n":
                        break
                    if ch == "(":
                        depth += 1
                    elif ch == ")":
                        depth -= 1
                        if depth == 0:
                            break
                    j += 1
                if depth == 0 and j > close_bracket + 2:
                    url = text[close_bracket + 2 : j]
                    out.append(render_fn(label, url))
                    i = j + 1
                    continue
        out.append(text[i])
        i += 1
    return "".join(out)


_INLINE_RAW_HTML_TAG_RE = re.compile(r"<(/?)([a-zA-Z][a-zA-Z0-9]*)\b([^>]*)>")
_INLINE_DROP_BLOCK_RE = re.compile(
    r"<(script|style|iframe|object|embed|applet|svg|math|form|textarea|select|template|noscript)\b[^>]*>.*?</\1>",
    re.IGNORECASE | re.DOTALL,
)


def _format_inline_markdown(text: str) -> str:
    """Formats inline Markdown (bold, italic, code, links) to safe HTML."""
    # Pipeline order: (1) stash `code` spans as placeholders so Markdown/HTML rules don't
    # alter literal code, (2) scrub raw HTML tags, (3) html.escape remaining text,
    # (4) render bold/italic/safe links, (5) unstash code placeholders.
    code_tokens: list[str] = []

    def _stash_code(m: re.Match[str]) -> str:
        idx = len(code_tokens)
        code_html = (
            '<code style="background-color: #f3f4f6; padding: 2px 4px; border-radius: 4px; '
            f'font-family: monospace; font-size: 13px;">{html.escape(m.group(1))}</code>'
        )
        code_tokens.append(code_html)
        return f"@@BRAINSOS_CODE_{idx}@@"

    stashed = re.sub(r"`([^`]+)`", _stash_code, text)

    # Scrub any raw HTML tags / event-handler attributes outside inline code spans
    stashed = _INLINE_DROP_BLOCK_RE.sub("", stashed)

    def _scrub_tag(m: re.Match[str]) -> str:
        tag_name = m.group(2).lower()
        if tag_name not in _STANDARD_HTML_TAGS:
            return m.group(0)
        return sanitize_html(m.group(0))

    stashed = _INLINE_RAW_HTML_TAG_RE.sub(_scrub_tag, stashed)

    safe = html.escape(stashed)

    # Bold: **text** or __text__
    safe = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", safe)
    safe = re.sub(r"__([^_]+)__", r"<strong>\1</strong>", safe)
    # Italic: *text* or _text_
    safe = re.sub(r"\*([^*]+)\*", r"<em>\1</em>", safe)
    safe = re.sub(r"(?<!\w)_([^_]+)_(?!\w)", r"<em>\1</em>", safe)

    # Links: [text](url) with strict http/https/mailto scheme allowlisting
    def _render_link(label: str, raw_url: str) -> str:
        decoded_url = html.unescape(raw_url).strip()
        if not _is_safe_url(decoded_url, allow_cid=False):
            return label
        safe_href = html.escape(decoded_url, quote=True)
        return f'<a href="{safe_href}" style="color: #2563eb; text-decoration: underline;">{label}</a>'

    safe = _replace_markdown_links(safe, _render_link)

    for idx, code_html in enumerate(code_tokens):
        safe = safe.replace(f"@@BRAINSOS_CODE_{idx}@@", code_html)

    return safe


_STANDARD_HTML_TAGS = {
    "a", "abbr", "address", "area", "article", "aside", "audio", "b", "base",
    "bdi", "bdo", "blockquote", "body", "br", "button", "canvas", "caption",
    "cite", "code", "col", "colgroup", "data", "datalist", "dd", "del",
    "details", "dfn", "dialog", "div", "dl", "dt", "em", "embed", "fieldset",
    "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5",
    "h6", "head", "header", "hgroup", "hr", "html", "i", "iframe", "img",
    "input", "ins", "kbd", "label", "legend", "li", "link", "main", "map",
    "mark", "meta", "meter", "nav", "noscript", "object", "ol", "optgroup",
    "option", "output", "p", "param", "picture", "pre", "progress", "q", "rp",
    "rt", "ruby", "s", "samp", "script", "section", "select", "small",
    "source", "span", "strong", "style", "sub", "summary", "sup", "table",
    "tbody", "td", "template", "textarea", "tfoot", "th", "thead", "time",
    "title", "tr", "track", "u", "ul", "var", "video", "wbr",
}

_VOID_HTML_TAGS = {
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
    "param", "source", "track", "wbr",
}

_BLOCK_OR_STRUCTURAL_TAGS = {
    "html", "body", "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
    "ul", "ol", "li", "table", "tr", "td", "th", "blockquote", "pre",
    "section", "article", "header", "footer", "main", "nav",
}


class _HTMLValidator(HTMLParser):
    """Checks whether a string forms well-structured, valid HTML tags."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.tags: list[str] = []
        self.stack: list[str] = []
        self.has_block_tags: bool = False
        self.invalid_tags: list[str] = []
        self.mismatched: bool = False

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag_lower = tag.lower()
        if tag_lower in _STANDARD_HTML_TAGS:
            self.tags.append(tag_lower)
            if tag_lower in _BLOCK_OR_STRUCTURAL_TAGS:
                self.has_block_tags = True
            # HTML5 implicit closes for list items and table cells
            if tag_lower in ("li", "dt", "dd") and self.stack and self.stack[-1] == tag_lower:
                self.stack.pop()
            if tag_lower in ("td", "th") and self.stack and self.stack[-1] in ("td", "th"):
                self.stack.pop()
            if tag_lower == "tr" and self.stack and self.stack[-1] == "tr":
                self.stack.pop()
            if tag_lower not in _VOID_HTML_TAGS:
                self.stack.append(tag_lower)
        else:
            self.invalid_tags.append(tag)

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag_lower = tag.lower()
        if tag_lower in _STANDARD_HTML_TAGS:
            self.tags.append(tag_lower)
            if tag_lower in _BLOCK_OR_STRUCTURAL_TAGS:
                self.has_block_tags = True
        else:
            self.invalid_tags.append(tag)

    def handle_endtag(self, tag: str) -> None:
        tag_lower = tag.lower()
        if tag_lower in _STANDARD_HTML_TAGS:
            if tag_lower in _VOID_HTML_TAGS:
                return
            # Implicit closing of inner items on parent close
            if tag_lower in ("ul", "ol") and self.stack and self.stack[-1] == "li":
                self.stack.pop()
            if tag_lower == "table" and self.stack and self.stack[-1] in ("tr", "td", "th", "tbody"):
                while self.stack and self.stack[-1] in ("tr", "td", "th", "tbody"):
                    self.stack.pop()
            if self.stack and self.stack[-1] == tag_lower:
                self.stack.pop()
            elif tag_lower in self.stack:
                while self.stack and self.stack[-1] != tag_lower:
                    self.stack.pop()
                if self.stack and self.stack[-1] == tag_lower:
                    self.stack.pop()
            else:
                self.mismatched = True
        else:
            self.invalid_tags.append(tag)


def is_valid_html(text: str) -> bool:
    """Returns True if the text is already well-formed HTML (fragment or document).

    Distinguishes genuine HTML from plain text, Markdown, mathematical inequalities
    (e.g., '5 < 10'), and email addresses in angle brackets (e.g., '<user@domain>').
    """
    if not text or not isinstance(text, str):
        return False
    raw = _strip_code_fence(text.strip())

    if not ("<" in raw and ">" in raw):
        return False

    validator = _HTMLValidator()
    try:
        validator.feed(raw)
        validator.close()
    except Exception:
        return False

    if validator.invalid_tags:
        return False
    if not validator.tags:
        return False
    if validator.mismatched:
        return False
    if validator.stack:
        return False
    # Must have structural block elements OR balanced standard inline tags
    if not validator.has_block_tags and not any(
        t in ("a", "span", "b", "strong", "em", "i", "code") for t in validator.tags
    ):
        return False

    return True


# ==============================================================================
# 3. HTML & CSS XSS Sanitizer (Allowlist-Based)
# ==============================================================================

_SAFE_EMAIL_HTML_TAGS = {
    "html", "head", "title", "body",
    "div", "span", "p", "br", "hr",
    "h1", "h2", "h3", "h4", "h5", "h6",
    "strong", "b", "em", "i", "u", "s", "del", "ins", "small", "sub", "sup",
    "code", "pre", "blockquote", "q",
    "ul", "ol", "li", "dl", "dt", "dd",
    "a", "img",
    "table", "thead", "tbody", "tfoot", "tr", "th", "td", "caption", "colgroup", "col",
}

_DROP_CONTENT_HTML_TAGS = {
    "script", "style", "iframe", "object", "embed", "applet",
    "svg", "math", "form", "input", "button", "textarea", "select",
    "meta", "link", "base", "template", "noscript",
}

_SAFE_HTML_GLOBAL_ATTRS = {"class", "title", "dir", "lang", "align", "valign", "style"}
_SAFE_HTML_TAG_ATTRS = {
    "a": {"href", "name", "target"},
    "img": {"src", "alt", "width", "height"},
    "table": {"border", "cellpadding", "cellspacing", "width"},
    "td": {"colspan", "rowspan", "width", "height"},
    "th": {"colspan", "rowspan", "width", "height", "scope"},
    "col": {"span", "width"},
    "colgroup": {"span", "width"},
}

_UNSAFE_STYLE_RE = re.compile(
    r"(?:expression\s*\(|javascript\s*:|vbscript\s*:|data\s*:|-moz-binding|behavior\s*:|@import|url\s*\(|(?:-\w+-)?image-set\s*\(|progid\s*:)",
    re.IGNORECASE,
)
_CSS_COMMENT_RE = re.compile(r"/\*[\s\S]*?(?:\*/|$)")
_CSS_ESCAPE_HEX_RE = re.compile(r"\\([0-9a-fA-F]{1,6})[ \t\r\n\f]?")
_CSS_ESCAPE_LINE_CONT_RE = re.compile(r"\\(?:\r\n|[\r\n\f])")
_CSS_ESCAPE_CHAR_RE = re.compile(r"\\(.)", re.DOTALL)
_STYLE_CTRL_WHITESPACE_RE = re.compile(r"[\x00-\x20\x7f]+")
_STYLE_FORBIDDEN_CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")


def _decode_css_escapes(text: str) -> str:
    """Decode CSS backslash escapes (CSS Syntax Level 3) for fail-closed inspection."""
    # Attackers disguise CSS keywords with hex escapes or backslash-newlines (e.g.
    # 'ex\70 ression(' or 'u\000072l('); decoding reveals the real identifier.
    text = _CSS_ESCAPE_LINE_CONT_RE.sub("", text)

    def _repl_hex(m: re.Match[str]) -> str:
        code = int(m.group(1), 16)
        if code == 0 or code > 0x10FFFF or 0xD800 <= code <= 0xDFFF:
            return ""
        return chr(code)

    text = _CSS_ESCAPE_HEX_RE.sub(_repl_hex, text)
    return _CSS_ESCAPE_CHAR_RE.sub(r"\1", text)


def _is_safe_url(raw_url: str, *, allow_cid: bool = False) -> bool:
    """Validate URLs against explicit safe URI schemes after iterative entity decoding."""
    # Browsers decode HTML entities and ignore tabs/newlines inside URI schemes (e.g.
    # 'java&#x09;script:alert(1)'), so unescape up to 5 passes and strip control chars
    # before urlparse. Protocol-relative '//host' is blocked so it cannot inherit schemes.
    decoded = raw_url or ""
    for _ in range(5):
        next_decoded = html.unescape(decoded)
        if next_decoded == decoded:
            break
        decoded = next_decoded
    candidate = re.sub(r"[\x00-\x20\x7f]+", "", decoded.strip())
    if not candidate or candidate.startswith("//"):
        return False
    parsed = urlparse(candidate)
    scheme = (parsed.scheme or "").lower()
    allowed = {"http", "https", "mailto"}
    if allow_cid:
        allowed.add("cid")
    if scheme not in allowed:
        return False
    if scheme in ("http", "https") and not parsed.netloc:
        return False
    if scheme == "mailto" and not parsed.path.strip():
        return False
    return True


def _sanitize_style(raw_style: str) -> str:
    """Strip unsafe CSS directives, comments, backslash escapes, and control characters."""
    if not raw_style or not isinstance(raw_style, str):
        return ""

    decoded = raw_style
    for _ in range(5):
        next_decoded = html.unescape(decoded)
        if next_decoded == decoded:
            break
        decoded = next_decoded

    # Two-layer fail-closed CSS defense:
    # 1. Reject backslashes, CSS comments ('/*','*/'), or control chars immediately.
    # 2. Strip comments/escapes/whitespace and test _UNSAFE_STYLE_RE as defense-in-depth.
    if "\\" in raw_style or "\\" in decoded:
        return ""
    if "/*" in raw_style or "*/" in raw_style or "/*" in decoded or "*/" in decoded:
        return ""
    if _STYLE_FORBIDDEN_CTRL_RE.search(raw_style) or _STYLE_FORBIDDEN_CTRL_RE.search(decoded):
        return ""

    normalized = _CSS_COMMENT_RE.sub("", decoded)
    normalized = _decode_css_escapes(normalized)
    if _UNSAFE_STYLE_RE.search(normalized):
        return ""
    if _UNSAFE_STYLE_RE.search(_STYLE_CTRL_WHITESPACE_RE.sub("", normalized)):
        return ""
    return raw_style.strip()


class _AllowlistHtmlSanitizer(HTMLParser):
    """Strict allowlist HTML sanitizer preventing stored XSS in email bodies & webmail."""

    # Allowlist design: only explicitly permitted tags/attributes survive; _drop_depth
    # tracks nested <script>/<style>/<svg> blocks so their inner text never leaks out.

    def __init__(self) -> None:
        super().__init__(convert_charrefs=False)
        self._out: list[str] = []
        self._drop_depth: list[str] = []
        self._doctype: str = ""

    def handle_decl(self, decl: str) -> None:
        if decl.strip().lower().startswith("doctype html"):
            self._doctype = f"<!{decl}>"

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tl = tag.lower()
        if self._drop_depth:
            if tl in _DROP_CONTENT_HTML_TAGS:
                self._drop_depth.append(tl)
            return
        if tl in _DROP_CONTENT_HTML_TAGS:
            if tl not in _VOID_HTML_TAGS:
                self._drop_depth.append(tl)
            return
        if tl not in _SAFE_EMAIL_HTML_TAGS:
            return
        attr_str = self._filter_attrs(tl, attrs)
        self._out.append(f"<{tl}{attr_str}>")

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tl = tag.lower()
        if self._drop_depth or tl in _DROP_CONTENT_HTML_TAGS or tl not in _SAFE_EMAIL_HTML_TAGS:
            return
        attr_str = self._filter_attrs(tl, attrs)
        self._out.append(f"<{tl}{attr_str}>")

    def handle_endtag(self, tag: str) -> None:
        tl = tag.lower()
        if self._drop_depth:
            if tl == self._drop_depth[-1]:
                self._drop_depth.pop()
            elif tl in self._drop_depth:
                while self._drop_depth and self._drop_depth[-1] != tl:
                    self._drop_depth.pop()
                if self._drop_depth and self._drop_depth[-1] == tl:
                    self._drop_depth.pop()
            return
        if tl in _SAFE_EMAIL_HTML_TAGS and tl not in _VOID_HTML_TAGS:
            self._out.append(f"</{tl}>")

    def handle_data(self, data: str) -> None:
        if not self._drop_depth:
            self._out.append(html.escape(data, quote=False))

    def handle_entityref(self, name: str) -> None:
        if not self._drop_depth:
            self._out.append(f"&{name};")

    def handle_charref(self, name: str) -> None:
        if not self._drop_depth:
            self._out.append(f"&#{name};")

    def _filter_attrs(self, tag_lower: str, attrs: list[tuple[str, str | None]]) -> str:
        allowed_for_tag = _SAFE_HTML_GLOBAL_ATTRS | _SAFE_HTML_TAG_ATTRS.get(tag_lower, set())
        parts: list[str] = []
        has_target = False
        for name, val in attrs:
            if not name:
                continue
            nl = name.lower().strip()
            # Drop all inline JS event handlers (on*) and any attribute outside the allowlist.
            if nl.startswith("on") or nl not in allowed_for_tag:
                continue
            v = html.unescape("" if val is None else str(val))
            if nl == "href":
                if not _is_safe_url(v, allow_cid=False):
                    continue
            elif nl == "src":
                if not _is_safe_url(v, allow_cid=True):
                    continue
            elif nl == "style":
                v = _sanitize_style(v)
                if not v:
                    continue
            elif nl == "target":
                has_target = True
                if v.lower() not in ("_blank", "_self"):
                    continue
            parts.append(f'{nl}="{html.escape(v, quote=True)}"')
        # Prevent reverse tabnabbing: force rel="noopener noreferrer" whenever <a target=...>
        # is set so the opened tab cannot redirect the parent webmail page via window.opener.
        if tag_lower == "a" and has_target:
            parts.append('rel="noopener noreferrer"')
        return (" " + " ".join(parts)) if parts else ""

    def get_html(self) -> str:
        body = "".join(self._out)
        if self._doctype:
            return f"{self._doctype}{body}"
        return body


def sanitize_html(raw_html: str) -> str:
    """Sanitize untrusted or agent-generated HTML through an explicit tag/attribute allowlist (#388)."""
    if not raw_html or not isinstance(raw_html, str):
        return ""
    sanitizer = _AllowlistHtmlSanitizer()
    sanitizer.feed(raw_html)
    sanitizer.close()
    return sanitizer.get_html()


def markdown_to_clean_html(text: str) -> str:
    """Converts Markdown or raw text into clean, modern email-safe HTML.

    If the payload is already valid HTML, it is sanitized via ``sanitize_html``
    and preserved without Markdown conversion.
    """
    raw = (text or "").strip()
    if not raw:
        return ""

    # Strip code block wrappers if the model wrapped the entire response
    raw = _strip_code_fence(raw, allow_markdown=True)

    # Pre-check: If already valid HTML, sanitize through allowlist and preserve structure
    if is_valid_html(raw):
        sanitized = sanitize_html(raw)
        lower_raw = sanitized.lower()
        if "<!doctype" in lower_raw or "<html" in lower_raw or "<body" in lower_raw:
            return sanitized

        if sanitized.startswith("<div") and "font-family" in lower_raw:
            return sanitized

        return (
            f'<div style="font-family: -apple-system, BlinkMacSystemFont, \'Segoe UI\', Roboto, Helvetica, Arial, sans-serif; '
            f'font-size: 14px; line-height: 1.6; color: #111827;">\n{sanitized}\n</div>'
        )

    # Convert Markdown to HTML
    lines = raw.split("\n")
    html_pieces: list[str] = []
    in_code_block = False
    code_block_lines: list[str] = []
    in_list = False
    list_type = "ul"
    in_blockquote = False
    blockquote_lines: list[str] = []

    def close_list():
        nonlocal in_list, list_type
        if in_list:
            html_pieces.append(f"</{list_type}>")
            in_list = False

    def close_blockquote():
        nonlocal in_blockquote, blockquote_lines
        if in_blockquote:
            quote_content = "<br>".join(blockquote_lines)
            html_pieces.append(
                f'<blockquote style="margin: 8px 0; padding-left: 10px; border-left: 3px solid #d1d5db; color: #4b5563;">'
                f'{quote_content}</blockquote>'
            )
            in_blockquote = False
            blockquote_lines = []

    for line in lines:
        stripped = line.strip()

        # Code block fence
        if stripped.startswith("```"):
            if in_code_block:
                code_content = html.escape("\n".join(code_block_lines))
                html_pieces.append(
                    f'<pre style="background-color: #f3f4f6; padding: 10px; border-radius: 6px; overflow-x: auto; '
                    f'font-family: monospace; font-size: 13px;"><code>{code_content}</code></pre>'
                )
                in_code_block = False
                code_block_lines = []
            else:
                close_list()
                close_blockquote()
                in_code_block = True
                code_block_lines = []
            continue

        if in_code_block:
            code_block_lines.append(line)
            continue

        # Blockquote
        if stripped.startswith(">"):
            close_list()
            in_blockquote = True
            bq_text = _format_inline_markdown(stripped[1:].strip())
            blockquote_lines.append(bq_text)
            continue
        elif in_blockquote and not stripped:
            close_blockquote()
            continue

        # Blank line
        if not stripped:
            close_list()
            close_blockquote()
            continue

        # Headings
        header_match = re.match(r"^(#{1,6})\s+(.*)$", stripped)
        if header_match:
            close_list()
            close_blockquote()
            level = len(header_match.group(1))
            tag_level = min(6, level + 1)
            h_text = _format_inline_markdown(header_match.group(2).strip())
            html_pieces.append(
                f'<h{tag_level} style="margin: 16px 0 8px 0; color: #111827; font-weight: 600;">{h_text}</h{tag_level}>'
            )
            continue

        # Unordered list: - item or * item
        ul_match = re.match(r"^[-*]\s+(.*)$", stripped)
        if ul_match:
            close_blockquote()
            if not in_list or list_type != "ul":
                close_list()
                html_pieces.append('<ul style="margin: 8px 0; padding-left: 20px;">')
                in_list = True
                list_type = "ul"
            item_text = _format_inline_markdown(ul_match.group(1).strip())
            html_pieces.append(f'<li style="margin: 4px 0;">{item_text}</li>')
            continue

        # Ordered list: 1. item
        ol_match = re.match(r"^\d+\.\s+(.*)$", stripped)
        if ol_match:
            close_blockquote()
            if not in_list or list_type != "ol":
                close_list()
                html_pieces.append('<ol style="margin: 8px 0; padding-left: 20px;">')
                in_list = True
                list_type = "ol"
            item_text = _format_inline_markdown(ol_match.group(1).strip())
            html_pieces.append(f'<li style="margin: 4px 0;">{item_text}</li>')
            continue

        # Normal paragraph
        close_list()
        close_blockquote()
        p_text = _format_inline_markdown(stripped)
        html_pieces.append(f'<p style="margin: 8px 0;">{p_text}</p>')

    close_list()
    close_blockquote()
    if in_code_block and code_block_lines:
        code_content = html.escape("\n".join(code_block_lines))
        html_pieces.append(f'<pre style="background-color: #f3f4f6; padding: 10px;"><code>{code_content}</code></pre>')

    inner_html = "\n".join(html_pieces)
    rendered = (
        f'<div style="font-family: -apple-system, BlinkMacSystemFont, \'Segoe UI\', Roboto, Helvetica, Arial, sans-serif; '
        f'font-size: 14px; line-height: 1.6; color: #111827;">\n{inner_html}\n</div>'
    )
    return sanitize_html(rendered)


def html_to_plain_text(html_text: str) -> str:
    """Extracts human-readable plain text from HTML, preserving line breaks."""
    if not html_text:
        return ""
    text = _strip_code_fence(html_text.strip())
    # Code blocks
    text = re.sub(r"<pre[^>]*><code[^>]*>(.*?)</code></pre>", r"\n\1\n", text, flags=re.DOTALL | re.IGNORECASE)
    # Line breaks and paragraphs
    text = re.sub(r"<br\s*/?>", "\n", text, flags=re.IGNORECASE)
    text = re.sub(r"</p>", "\n\n", text, flags=re.IGNORECASE)
    text = re.sub(r"</div>", "\n", text, flags=re.IGNORECASE)
    text = re.sub(r"</h[1-6]>", "\n\n", text, flags=re.IGNORECASE)
    text = re.sub(r"<li[^>]*>", "- ", text, flags=re.IGNORECASE)
    text = re.sub(r"</li>", "\n", text, flags=re.IGNORECASE)
    text = re.sub(r"</blockquote>", "\n\n", text, flags=re.IGNORECASE)
    # Strip remaining tags
    text = re.sub(r"<[^>]+>", "", text)
    # Unescape HTML entities
    text = html.unescape(text)
    # Normalize multiple blank lines
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()


# ==============================================================================
# 4. Reply-Chain Composer & Diagnostic Preamble Scrubber
# ==============================================================================

_SALUTATION_RE = re.compile(
    r"^(?P<preamble>.+?\n\s*)(?P<greeting>(?:<(?:p|div|html|body|h[1-6])\b[^>]*>(?:<strong>|<b>)?\s*)?(?:Dear|Hello|Hi)\b[^\n]*)",
    re.DOTALL | re.IGNORECASE,
)

_HTML_PREAMBLE_RE = re.compile(
    r"^(?P<preamble>[^<]+?\n\s*)(?P<html><(?:p|div|html|body|table|h[1-6])\b.*)$",
    re.DOTALL | re.IGNORECASE,
)

_FOOTER_PATTERNS = [
    re.compile(r"\s*(?:⚠️|⚠)?\s*File-mutation verifier:.*$", re.DOTALL | re.IGNORECASE),
    re.compile(r"\s*(?:⚠️|⚠)?\s*Turn completion explainer:.*$", re.DOTALL | re.IGNORECASE),
]


def sanitize_agent_reply(text: str) -> str:
    """Strips runtime diagnostic footers and leading preambles from agent email replies."""
    cleaned = (text or "").strip()

    # 1. Strip trailing verifier/diagnostic footers
    for footer_re in _FOOTER_PATTERNS:
        cleaned = footer_re.sub("", cleaned).strip()

    # 2. Strip leading conversational preamble before greetings or HTML elements
    salutation_match = _SALUTATION_RE.match(cleaned)
    if salutation_match:
        cleaned = cleaned[salutation_match.start("greeting") :].strip()
    else:
        html_match = _HTML_PREAMBLE_RE.match(cleaned)
        if html_match:
            cleaned = cleaned[html_match.start("html") :].strip()

    return cleaned


def compose_reply_body(
    agent_output: str,
    inbound_email: Any | None = None,
) -> tuple[str, str]:
    """Composes (plain_text_with_chain, html_with_chain) for an agent email reply.

    Ensures the agent reply is formatted in clean HTML and quotes the previous
    email chain below it so email conversations maintain full context.
    """
    raw_output = sanitize_agent_reply(agent_output)
    unfenced_output = _strip_code_fence(raw_output)

    if is_valid_html(raw_output):
        agent_html = markdown_to_clean_html(raw_output)
        agent_text = html_to_plain_text(unfenced_output)
    else:
        agent_text = raw_output
        agent_html = markdown_to_clean_html(raw_output)

    if not inbound_email:
        return agent_text, agent_html

    # Extract inbound email content for chain quotation
    sender = getattr(inbound_email, "sender", "user")
    date_str = getattr(inbound_email, "date", "") or ""
    header_line = f"On {date_str}, {sender} wrote:" if date_str else f"{sender} wrote:"

    inbound_text = (
        getattr(inbound_email, "body", "")
        or getattr(inbound_email, "clean_body", "")
        or ""
    ).strip()

    if not inbound_text:
        return agent_text, agent_html

    # Plain text quoted chain: prefix lines with '> '
    quoted_lines = [f"> {line}" if line else ">" for line in inbound_text.split("\n")]
    plain_chain = f"\n\n{header_line}\n" + "\n".join(quoted_lines)
    full_plain_text = f"{agent_text}{plain_chain}".strip()

    # HTML quoted chain: blockquote (strictly allowlist-sanitized against stored XSS, #388)
    inbound_html = getattr(inbound_email, "html_body", None)
    if inbound_html:
        inbound_html = sanitize_html(inbound_html)
    if not inbound_html and inbound_text:
        inbound_html = "<br>".join(html.escape(line) for line in inbound_text.split("\n"))

    quoted_html_content = inbound_html or html.escape(inbound_text)
    html_chain = (
        f'<br><br>\n'
        f'<div class="brainsos-quote" style="border-left: 2px solid #d1d5db; padding-left: 12px; margin-left: 0; color: #4b5563;">\n'
        f'  <p style="color: #6b7280; margin: 0 0 8px 0; font-size: 13px;">{html.escape(header_line)}</p>\n'
        f'  <div style="font-size: 13px; line-height: 1.5;">\n{quoted_html_content}\n  </div>\n'
        f'</div>'
    )

    if "</body>" in agent_html.lower():
        idx = agent_html.lower().rfind("</body>")
        full_html = agent_html[:idx] + f"\n{html_chain}\n" + agent_html[idx:]
    else:
        full_html = f"{agent_html}{html_chain}"

    return full_plain_text, full_html
