"""brainsOS MCP — Dynamic Model Context Protocol Capabilities Server."""

from __future__ import annotations

__version__ = "0.1.0"

# Tool JSON schemas exposed via FastMCP are intentionally kept compact (< 800 cl100k_base
# tokens total across all 8 tools) to preserve LLM context windows and unified-memory
# KV-cache headroom on GX10 / Apple Silicon appliances.
