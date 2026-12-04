"""Bound in-memory mitmweb flow history to prevent unbounded RSS growth (#356)."""

import os

from mitmproxy import ctx

# Parse the flow cap safely: treat an empty string like the default "250" and
# clamp negatives to 0 so `list(view)[:excess]` cannot accidentally slice from the end.
MAX_FLOWS = max(0, int(os.environ.get("TOOL_EGRESS_MAX_FLOWS") or "250"))


class FlowPruner:
    """Prunes oldest flows from mitmweb's view when count exceeds MAX_FLOWS.

    mitmweb retains every proxied HTTP request/response pair in RAM so operators
    can inspect traffic in the browser UI. Without FIFO eviction, long-running
    appliances accumulate flows until the egress proxy hits its container OOM limit.
    """

    def _prune(self) -> None:
        view = getattr(ctx.master, "view", None)
        if view is None:
            return
        excess = len(view) - MAX_FLOWS
        if excess > 0:
            # mitmweb's view stores flows in chronological order, so [:excess] removes the oldest entries first.
            to_remove = list(view)[:excess]
            view.remove(to_remove)

    def response(self, flow) -> None:  # noqa: ARG002
        self._prune()

    def error(self, flow) -> None:  # noqa: ARG002
        self._prune()


addons = [FlowPruner()]
