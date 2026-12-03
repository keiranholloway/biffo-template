"""Reporting that a plugin's Core-side seeded state has been reconciled.

For a plugin whose manifest declares ``reconcile``. Call
:func:`report_reconciled` from the startup reconcile, **after every step has
succeeded** and never from a ``finally`` or a handler that swallows a failure.
The shared plugin host (ADR-0021) reads the report and answers the plugin's
reconcile-status route with the vendored plugin sha.

The report lives in the process, like the startup that produces it: each Lambda
execution environment runs its own startup and answers for its own reconcile.
"""

from __future__ import annotations

import logging

from .signed_client import acting_as_plugin

_LOGGER = logging.getLogger(__name__)

_reported: set[str] = set()


def report_reconciled() -> None:
    """Record that the plugin currently acting has fully reconciled.

    The plugin's identity is the one the shared host binds around startup and
    each request. Outside the host (a plugin's own tests, a local run) there is
    none, so nothing is recorded and a warning is logged.
    """
    plugin = acting_as_plugin.get()
    if not plugin:
        _LOGGER.warning(
            "report_reconciled() called with no acting plugin (outside the shared "
            "plugin host); nothing recorded."
        )
        return
    _reported.add(plugin)


def has_reported_reconciled(plugin: str) -> bool:
    """Whether ``plugin`` has called :func:`report_reconciled` in this process."""
    return plugin in _reported
