"""brainsos_mcp.server — FastMCP server instantiation and entry point."""

from __future__ import annotations

import logging
import sys

from mcp.server.fastmcp import FastMCP

from brainsos_mcp.registry import discover_and_register_capabilities

logger = logging.getLogger("brainsos_mcp")


def create_server() -> FastMCP:
    """Instantiate and configure the brainsOS FastMCP server."""
    # Instructions stay brief and domain tools load dynamically via registry.py so
    # combined tool schemas remain well under the 800-token budget.
    mcp = FastMCP(
        "brainsos",
        instructions=(
            "brainsOS universal agent capabilities server. "
            "Provides decoupled access to memory, asynchronous work queue, email, and energy telemetry."
        ),
    )
    discover_and_register_capabilities(mcp)
    return mcp


mcp_server = create_server()


def main() -> None:
    """CLI and module execution entry point (runs stdio transport by default)."""
    # MCP's stdio transport reserves stdout strictly for JSON-RPC protocol frames;
    # sending logs to stderr prevents diagnostic lines from corrupting the wire stream.
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
        stream=sys.stderr,
    )
    logger.info("Starting brainsOS MCP server over stdio...")
    mcp_server.run()


if __name__ == "__main__":
    main()
