"""Mounting and group-gating user-facing and admin-facing plugin apps in the shared
plugin host (ADR-0021 §1/§1a).

The shared plugin host is ONE Lambda that runs every installed user-facing plugin's
API. Each plugin contributes an ASGI app (a FastAPI app or router); the host mounts
it at ``/<name>`` behind a group-gate, and optionally at ``/<name>/admin`` for the
admin ingress. The gate:

- authorizes the founder JWT against the plugin's declared ``required_group`` — the
  host, being platform code, enforces authorization (ADR-0011), not the plugin;
- on success binds the plugin's identity (``current_plugin``) for the request, so
  the outbound Core transport can assert *which* plugin is calling Core's internal
  endpoints (ADR-0021 §1a — the shared IAM role no longer identifies the plugin);
- on failure returns **JSON**, never the HTML the shared SPA distribution would
  (the ADR-0018 ``Unexpected token '<'`` bug).

This module is pure: the authorizer is injected, so it is fully testable without
FastAPI, Cognito, or a real token. `app.py` binds the real Cognito authorizer.
"""

from __future__ import annotations

import contextlib
import json
import logging
from collections.abc import AsyncIterator, Callable
from contextvars import ContextVar
from dataclasses import dataclass
from typing import Any

from biffo_plugin_sdk import acting_as_plugin
from biffo_plugin_sdk.reconcile import has_reported_reconciled
from starlette.applications import Starlette
from starlette.exceptions import HTTPException
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Mount, Route
from starlette.staticfiles import StaticFiles

from .discover import DeclaredRoute
from .forward import DeclaredRouteForwarder, forwarding_gate
from .lifespan import PluginLifespans

_LOGGER = logging.getLogger(__name__)


class _SpaStaticFiles(StaticFiles):
    """``StaticFiles(html=True)`` extended with an SPA deep-link fallback
    (ADR-0021 §2): an unknown path under the mount — a client-side route the
    SPA's own router resolves, e.g. ``/session/42`` — serves ``index.html``
    instead of a real 404.

    Stock ``StaticFiles(html=True)`` only serves ``index.html`` for a
    directory-shaped request (the mount root) and otherwise raises a genuine
    404 (or serves a ``404.html`` if one exists) — proven directly against the
    installed Starlette version before writing this, not assumed. Without this
    override, a founder's deep link into the shell 404s instead of loading the
    app, and — per the #647 trap this same module already documents — a CDN
    rule could then rewrite that 404 into unrelated portal HTML.

    Deliberately covers every unmatched GET/HEAD path, not just paths that
    "look like" client-side routes: a genuinely missing asset (a stale
    reference to a deleted hashed filename) also serves the shell rather than
    a bare 404, which is the standard, accepted SPA-hosting trade-off (the
    same one Netlify/Vercel-style catch-all rewrites make) and is exactly what
    the issue's "a 404 under /ui/ must return the SPA's index.html" done-when
    criterion asks for.
    """

    async def get_response(self, path: str, scope: Any) -> Any:
        try:
            return await super().get_response(path, scope)
        except HTTPException as exc:
            if exc.status_code != 404 or scope["method"] not in ("GET", "HEAD"):
                raise
            full_path, stat_result = self.lookup_path("index.html")
            if stat_result is None:
                raise  # no index.html at all — a genuinely empty/broken bundle
            return self.file_response(full_path, stat_result, scope)


#: The plugin whose router is handling the current request. None outside a gated
#: plugin request. Bound alongside the SDK's ``acting_as_plugin`` (which the
#: outbound Core transport actually reads to assert plugin identity, ADR-0021 §1a).
current_plugin: ContextVar[str | None] = ContextVar("current_plugin", default=None)


class GateError(Exception):
    """Authorization failed. ``status`` is 401 (no/invalid token) or 403 (wrong group)."""

    def __init__(self, status: int, detail: str) -> None:
        super().__init__(detail)
        self.status = status
        self.detail = detail


#: ``(token, required_group) -> identity`` — returns the authorized founder (any
#: truthy value), or raises :class:`GateError`. Injected so the core is testable.
Authorizer = Callable[[str, str], Any]


@dataclass(frozen=True)
class MountedPlugin:
    """A plugin ready to mount: its name (URL segment + asserted identity), its ASGI
    app, and the Cognito group a caller must be in. Optionally includes an admin app
    mounted at ``/<name>/admin``."""

    name: str
    #: ``None`` when the plugin declares only ``admin_ingress``.
    app: Any | None
    required_group: str | None
    admin_app: Any | None = None
    admin_required_group: str | None = None
    #: Manifest-declared api_routes (ADR-0003). Served by Core, not by the
    #: plugin — the host forwards them (#652). Empty means nothing to forward.
    api_routes: tuple[DeclaredRoute, ...] = ()
    #: Filesystem directory to serve as the plugin's ``user_frontend`` shell at
    #: ``/<name>/ui`` (already resolved against ``BIFFO_PLUGINS_ROOT/<name>``,
    #: see ``app.py``), or ``None`` if not declared (ADR-0021 §2, M2).
    user_frontend_dir: str | None = None
    #: ``True`` when the plugin declared an ``app_ref`` but importing it raised
    #: (biffo-template#2092/#2095). ``app`` is then ``None`` — there is nothing to
    #: mount — but the plugin's ``/<name>`` URL space must stay OWNED by a 503
    #: mount rather than simply vanish, so a failed import reads as "this plugin
    #: is down", never as "plugin not installed" and never as a different
    #: plugin surface answering the path.
    app_load_failed: bool = False
    #: Same for ``admin_app_ref``. Load-bearing for authorization, not just for
    #: the status code: with no ``/<name>/admin`` mount, ``/<name>/admin/*`` falls
    #: through to the FOUNDER-gated ``/<name>`` mount (the trap
    #: :func:`_normalize_bare_admin_paths` documents), so an import failure would
    #: silently change which gate answers an admin path.
    admin_app_load_failed: bool = False
    #: ``True`` when the manifest declares ``reconcile``: the host then serves
    #: ``GET /<name>/reconcile-status`` without a token.
    reconcile_declared: bool = False
    #: The plugin repo commit this copy was vendored from, or ``None``.
    vendored_sha: str | None = None


def _founder_token(headers: list[tuple[bytes, bytes]]) -> str:
    """The founder JWT from request headers. Prefers ``X-Biffo-Founder-Token`` (raw),
    falls back to ``Authorization: Bearer`` (ADR-0018 header decision)."""
    lookup = {k.decode().lower(): v.decode() for k, v in headers}
    token = lookup.get("x-biffo-founder-token", "").strip()
    if token:
        return token.split(" ", 1)[1].strip() if token.lower().startswith("bearer ") else token
    auth = lookup.get("authorization", "")
    if auth.lower().startswith("bearer "):
        return auth.split(" ", 1)[1].strip()
    return ""


async def _send_json(send: Callable, status: int, body: dict) -> None:
    payload = json.dumps(body).encode()
    await send(
        {
            "type": "http.response.start",
            "status": status,
            "headers": [
                (b"content-type", b"application/json"),
                (b"content-length", str(len(payload)).encode()),
            ],
        }
    )
    await send({"type": "http.response.body", "body": payload})


#: Paths within an admin_ingress mount that are the built UI shell, not the JSON
#: API — served publicly (no token). A ``user_frontend`` shell (below) is a
#: *separate*, wholly unauthenticated mount at ``/<name>/ui``, because it needs
#: no group_gate at all (ADR-0021 §2 supersedes ADR-0018 §2's per-plugin
#: CloudFront distribution). admin_ingress instead shares one mount for both
#: its gated JSON API and its public shell, so the exemption has to happen
#: here, in-request, rather than by simply not gating the mount. Matches
#: Vite's own build-output convention (``dist/index.html`` + hashed files under
#: ``dist/assets/``) — a plugin's admin API must not declare routes at ``/`` or
#: under ``/assets/*``.
def _is_public_admin_asset(path: str) -> bool:
    return path in ("", "/") or path.startswith("/assets/")


def _route_path(scope: dict) -> str:
    """The request path relative to this ASGI callable's own mount point.

    Starlette's ``Mount`` does not rewrite ``scope["path"]`` in place — it only
    grows ``scope["root_path"]`` by the matched prefix, leaving ``path`` as the
    full original request path throughout (verified against Starlette's own
    ``Mount.matches``/``get_route_path``). This mirrors that same, tiny
    computation without importing Starlette's private ``_utils`` module.
    """
    path: str = scope["path"]
    root_path = scope.get("root_path", "")
    if not root_path or not path.startswith(root_path):
        return path
    if path == root_path:
        return ""
    return path[len(root_path) :] if path[len(root_path)] == "/" else path


def group_gate(
    app: Any,
    required_group: str,
    plugin_name: str,
    authorize: Authorizer,
    *,
    is_public_path: Callable[[str], bool] | None = None,
) -> Callable:
    """Wrap a plugin's ASGI app so every HTTP request is authorized against the
    required group and runs with the plugin's identity bound.

    ``is_public_path``, when given, exempts matching request paths from the
    token check entirely — used only for the admin mount's static UI shell
    (see :func:`_is_public_admin_asset`). The API Gateway route this Lambda sits
    behind must independently allow these same paths through unauthenticated
    (biffo-template#627) — this in-Lambda exemption alone does not help if the
    Gateway itself already rejected the request first.
    """

    async def gated(scope: dict, receive: Callable, send: Callable) -> None:
        if scope["type"] != "http":
            await app(scope, receive, send)
            return
        if is_public_path is not None and is_public_path(_route_path(scope)):
            await app(scope, receive, send)
            return
        token = _founder_token(scope.get("headers", []))
        try:
            authorize(token, required_group)
        except GateError as exc:
            await _send_json(send, exc.status, {"detail": exc.detail})
            return
        reset = current_plugin.set(plugin_name)
        # The SDK's SignedCoreClient reads this to stamp the X-Biffo-Plugin identity
        # header on the plugin's outbound Core calls (ADR-0021 §1a), so Core grants
        # `system:<plugin>` rather than the host's own role identity.
        reset_sdk = acting_as_plugin.set(plugin_name)
        try:
            await app(scope, receive, send)
        finally:
            current_plugin.reset(reset)
            acting_as_plugin.reset(reset_sdk)

    return gated


def _normalize_bare_admin_paths(app: Any, bare_paths: frozenset[str]) -> Callable:
    """Rewrite scope["path"] to add a trailing slash for an exact, bare
    ``/<name>/admin`` or ``/<name>/ui`` request before Starlette's own router
    ever sees it.

    Starlette's ``Mount("/<name>/admin", ...)`` (and, identically,
    ``Mount("/<name>/ui", ...)``) compiles to a regex requiring a trailing
    slash (``^/<name>/admin/(?P<path>.*)$``) — proven by inspecting
    ``Mount(...).path_regex.pattern`` directly. A request for the bare path
    with NO trailing slash and nothing after it therefore never matches that
    Mount at all; Starlette falls through to the next route that DOES match —
    the founder-facing ``Mount("/<name>", ...)``, which happens to also match
    ``/<name>/admin`` (or ``/<name>/ui``) as "founder mount, sub-path admin/ui"
    and gates it with the wrong (founder) group entirely. Confirmed live: a
    real deployed request to the bare admin path returned "No bearer token"
    from the FOUNDER gate, not a 404 or the admin gate — i.e. it silently
    routed to the wrong plugin app. The same trap applies to ``/<name>/ui``:
    without this normalization a bare request there would fall through to the
    founder mount and get gated with a token the caller structurally cannot
    supply (see ADR-0021 §2's "SPA deep links").

    This can't be fixed by redirecting to the trailing-slash form either: the
    API Gateway route in front of this Lambda has no unauthenticated route for
    that form at all (AWS rejects a route_key ending in a bare "/" —
    biffo-template#631) — the bare, no-slash path is the ONLY form reachable
    unauthenticated at the Gateway, so it has to resolve correctly as-is.
    """

    async def normalized(scope: dict, receive: Callable, send: Callable) -> None:
        if scope["type"] == "http" and scope.get("path") in bare_paths:
            scope = {**scope, "path": scope["path"] + "/"}
        await app(scope, receive, send)

    return normalized


def _quarantine(app: Any, label: str, failures: dict[str, str]) -> Callable:
    """Wrap a mount so it hard-fails once its plugin's startup has failed.

    ``failures`` is read per request (not captured), because it is filled in during
    the host's lifespan startup — after the routes are built. A quarantined plugin
    returns 503 rather than serving a half-initialised app; only that plugin's mount
    is affected. See :meth:`PluginLifespans.startup` for why the failure is contained
    here rather than failing the whole host.

    **The stored reason is deliberately NOT put in the response.** Starlette reports
    a failed startup by sending the whole formatted traceback as the
    ``lifespan.startup.failed`` message, so ``failures[label]`` holds absolute
    filesystem paths, dependency versions, source lines, and whatever the exception
    itself carried — a DSN with its password, for instance. Interpolating it into the
    body leaked all of that to any caller that could reach the mount. The plugin
    *name* is host-controlled and safe, so the 503 stays attributable ("which plugin
    is down") without being disclosive ("and here is its stack"); the reason goes to
    the host's logs only, via :meth:`PluginLifespans.startup`. Same rule as
    :func:`plugin_host.forward.forwarding_gate`'s "never leak a stack trace to a
    caller". Guarded by a test asserting the body carries no traceback.
    """

    async def guarded(scope: dict, receive: Callable, send: Callable) -> None:
        if failures.get(label) is not None and scope["type"] == "http":
            await _send_json(
                send,
                503,
                {"detail": f"Plugin '{label}' failed to start. See the plugin host logs."},
            )
            return
        await app(scope, receive, send)

    return guarded


def _load_failed(label: str) -> Callable:
    """The stand-in mounted where a plugin's app failed to IMPORT.

    Answers 503 to every HTTP request under its mount — every method, every path,
    authenticated or not — and refuses websocket upgrades. It is registered exactly
    where the real (gated) mount would have been, so the plugin's URL space stays
    owned: without it a missing ``/<name>/admin`` mount lets ``/<name>/admin/*`` fall
    through to the founder-gated user mount (#2095).

    Deliberately not behind a group gate: it serves nothing but a fixed message, and
    a 503 that only an authorised caller could see would be a 401 for everyone the
    operator most needs to see the outage. The body names only the plugin — the
    exception itself goes to the host log (see :func:`_quarantine` for why a reason
    is never put in a response).
    """

    async def unavailable(scope: dict, receive: Callable, send: Callable) -> None:
        if scope["type"] == "http":
            await _send_json(
                send,
                503,
                {"detail": f"Plugin '{label}' failed to load. See the plugin host logs."},
            )
        elif scope["type"] == "websocket":
            await send({"type": "websocket.close", "code": 1013})

    return unavailable


def _reconcile_status(plugin: MountedPlugin, failures: dict[str, str]) -> Route:
    """``GET /<name>/reconcile-status``: ``{"sha": ...}`` once the plugin has
    reported a successful reconcile, 503 until then.

    No token, because the fleet reads it without one; the API Gateway route in
    front of it is unauthenticated too (``plugin-host.core.tf``). It discloses
    only the vendored commit sha.
    """

    async def status(_request: Request) -> JSONResponse:
        failed = plugin.name in failures or f"{plugin.name}/admin" in failures
        if failed or not has_reported_reconciled(plugin.name):
            detail = f"Plugin '{plugin.name}' has not reported a successful reconcile."
        elif plugin.vendored_sha is None:
            detail = f"Plugin '{plugin.name}' reconciled, but its vendored sha is not recorded."
        else:
            return JSONResponse({"sha": plugin.vendored_sha}, headers={"cache-control": "no-store"})
        return JSONResponse({"detail": detail}, status_code=503)

    return Route(f"/{plugin.name}/reconcile-status", status, methods=["GET"])


def build_host(
    plugins: list[MountedPlugin],
    *,
    authorize: Authorizer,
    send_to_core: Any | None = None,
) -> Any:
    """The shared plugin-host ASGI app: each plugin mounted, gated, under ``/<name>``
    and optionally under ``/<name>/admin`` if an admin ingress is declared.

    Starlette's ``Mount`` strips the ``/<name>`` prefix, so a plugin's routes stay
    clean (``/sessions``, …) with no per-plugin knowledge of where it is mounted —
    replacing ADR-0018's per-plugin Mangum ``api_gateway_base_path`` hack.

    The host also owns a **lifespan** that runs each mounted plugin's own startup
    handler, because ``Mount`` does not (#924) — see :mod:`plugin_host.lifespan`.
    It runs before the first request is served, so a plugin's cold-start work
    (self-seeding via Core's service-principal routes) has completed by then.
    """
    routes = []
    #: Bare (no trailing slash) mount roots needing ``_normalize_bare_admin_paths``
    #: — both ``/<name>/admin`` and ``/<name>/ui`` share the same Starlette
    #: trailing-slash trap (see that function's docstring).
    bare_admin_paths = set()
    #: (mount label, app) for every app whose lifespan the host must run.
    mounted: list[tuple[str, Any]] = []
    #: Filled in place during lifespan startup; read per request by _quarantine.
    failures: dict[str, str] = {}
    for p in plugins:
        # Before the user mount, which would otherwise gate it.
        if p.reconcile_declared:
            routes.append(_reconcile_status(p, failures))
        # Admin app mount (if declared) — must come before user-facing mount so
        # /ideation/admin/* matches before /ideation/* (Starlette routes are
        # checked in order, and a Mount matches if the path starts with its prefix)
        if p.admin_app_load_failed:
            # Keep /<name>/admin owned (#2095): see MountedPlugin.admin_app_load_failed.
            routes.append(Mount(f"/{p.name}/admin", app=_load_failed(f"{p.name}/admin")))
            bare_admin_paths.add(f"/{p.name}/admin")
        elif p.admin_app is not None and p.admin_required_group is not None:
            admin_label = f"{p.name}/admin"
            routes.append(
                Mount(
                    f"/{p.name}/admin",
                    app=_quarantine(
                        group_gate(
                            p.admin_app,
                            p.admin_required_group,
                            p.name,
                            authorize,
                            is_public_path=_is_public_admin_asset,
                        ),
                        admin_label,
                        failures,
                    ),
                )
            )
            bare_admin_paths.add(f"/{p.name}/admin")
            mounted.append((admin_label, p.admin_app))
        # user_frontend static shell mount (if declared) — ADR-0021 §2, M2.
        # Wholly unauthenticated: NO group_gate at all, unlike the admin mount
        # above. A plain browser navigation to this URL can never attach a
        # bearer token, and required_group has never gated this shell (see the
        # ADR's "What required_group does and does not gate") — the API
        # Gateway routes in front of this Lambda independently allow these
        # paths through unauthenticated (biffo-template#627's pattern, applied
        # here). Registered before the user-facing mount below for the same
        # ordering reason as the admin mount: /<name>/ui/* must match before
        # the broader /<name>/* founder mount.
        if p.user_frontend_dir is not None:
            ui_label = f"{p.name}/ui"
            try:
                static_app = _SpaStaticFiles(directory=p.user_frontend_dir, html=True)
            except (RuntimeError, OSError) as exc:
                # A declared-but-missing/unreadable directory must not crash
                # the whole host at cold start (build_host runs once, for
                # every plugin, before the first request) — the same
                # contain-the-blast-radius rule discover.py's module docstring
                # states for a malformed manifest. deploy-app.yml's own
                # fail-closed check (mirroring web-admin's) should make this
                # unreachable in a real deploy; this is the host's own
                # fail-closed backstop if it ever isn't.
                _LOGGER.error(
                    "Plugin %r declares user_frontend.dir %r but it could not be "
                    "mounted as a static directory; skipping its /ui shell so the "
                    "rest of the host still starts: %s",
                    p.name,
                    p.user_frontend_dir,
                    exc,
                )
            else:
                routes.append(
                    Mount(f"/{p.name}/ui", app=_quarantine(static_app, ui_label, failures))
                )
                bare_admin_paths.add(f"/{p.name}/ui")
        # User-facing app mount. When the plugin declares api_routes, the
        # forwarder wraps the gated app OUTSIDE the group gate: those routes are
        # authorised by their table's own permissions in Core (ADR-0004), and
        # gating them on the plugin's user group as well would reject the admin
        # an admin-only required_role exists to admit (#652). Everything else
        # falls through to the gated plugin app untouched.
        # The plugin's group and this host's authorizer are handed to the
        # forwarder so it can fall back to them for the one case where the table
        # rule authorises nobody and so nothing would be checked anywhere
        # (#1837) — it is not a second, unconditional gate.
        # An admin-only plugin has no user-facing app; its admin mount above is
        # the whole of its surface.
        if p.app_load_failed:
            # Keep /<name> owned by a 503 rather than absent (#2092/#2095).
            routes.append(Mount(f"/{p.name}", app=_load_failed(p.name)))
            continue
        if p.app is None or p.required_group is None:
            continue
        user_app = group_gate(p.app, p.required_group, p.name, authorize)
        if p.api_routes and send_to_core is not None:
            user_app = forwarding_gate(
                user_app,
                DeclaredRouteForwarder(p.name, p.api_routes, send_to_core=send_to_core),
                token_of=_founder_token,
                required_group=p.required_group,
                authorize=authorize,
            )
        routes.append(Mount(f"/{p.name}", app=_quarantine(user_app, p.name, failures)))
        mounted.append((p.name, p.app))

    lifespans = PluginLifespans(mounted, failures=failures)

    @contextlib.asynccontextmanager
    async def host_lifespan(_app: Any) -> AsyncIterator[None]:
        # Mangum enters this before the request cycle, so every plugin's startup
        # has run by the time the first request is served. `PluginLifespans` makes
        # it a no-op on warm invocations (Mangum re-enters the cycle every time).
        await lifespans.startup()
        yield

    host = Starlette(routes=routes, lifespan=host_lifespan)
    if not bare_admin_paths:
        return host
    return _normalize_bare_admin_paths(host, frozenset(bare_admin_paths))
