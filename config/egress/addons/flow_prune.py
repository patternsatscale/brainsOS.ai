"""Bound in-memory mitmweb flow history to prevent unbounded RSS growth (#356)."""

import os
from mitmproxy import ctx

MAX_FLOWS = int(os.environ.get("TOOL_EGRESS_MAX_FLOWS", "250"))


class FlowPruner:
    """Prunes oldest flows from mitmweb's view when count exceeds MAX_FLOWS."""

    def _prune(self) -> None:
        view = getattr(ctx.master, "view", None)
        if view is None:
            return
        excess = len(view) - MAX_FLOWS
        if excess > 0:
            to_remove = list(view)[:excess]
            view.remove(to_remove)

    def response(self, flow) -> None:  # noqa: ARG002
        self._prune()

    def error(self, flow) -> None:  # noqa: ARG002
        self._prune()


addons = [FlowPruner()]
