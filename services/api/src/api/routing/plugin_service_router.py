"""A plugin's own service principal maintaining its own table, with no user.

For every installed plugin table declaring ``plugin_service_access``, mounts the
granted operations for the owning plugin's Lambda (or the shared plugin host
asserting it, ADR-0021 §1a) to call with SigV4 alone:

- ``GET   /api/v1/internal/plugins/me/tables/<table>``       (``list``)
- ``POST  /api/v1/internal/plugins/me/tables/<table>``       (``create``)
- ``PUT``/``PATCH`` ``.../tables/<table>/{id}``              (``update``)

The case this exists for is a startup reconcile: the plugin seeds and repairs its
model catalog when nobody is signed in. The user-token routes
(``plugin_router``) and the table's ``permissions`` are not involved and do not
change. The handlers are the generic CRUD ones, so tenant scoping, list filters
and pagination, unwritable-field rejection and state-change events are the same
as on those routes; only who is admitted differs
(``dependencies.require_owning_plugin_tenant``).

A table that does not opt in gets no routes here, so it is a 404.
"""

from __future__ import annotations

from collections.abc import Sequence
from typing import Any

from aws_lambda_powertools import Logger
from fastapi import APIRouter, status

from ..dependencies import require_owning_plugin_tenant
from ..migrations.plugin_migrations import parse_plugin_tables_from_manifest
from ..plugins import discover_plugin_manifests
from .crud_handlers import (
    make_create_handler,
    make_list_handler,
    make_update_handler,
    user_columns_from_model,
)
from .plugin_router import _get_model

logger = Logger()


def build_plugin_service_router(manifests: Sequence[dict[str, Any]] | None = None) -> APIRouter:
    """Build one APIRouter covering every opted-in table's service routes.

    Args:
        manifests: Manifest dicts to build from. Defaults to
            ``discover_plugin_manifests()``; tests pass an explicit list.

    Returns an APIRouter with no prefix of its own — ``main.py`` mounts it at
    ``/api/v1``. A plugin whose manifest fails table parsing, or whose table name
    collides, is skipped with a warning, matching the plugin router's policy.
    """
    router = APIRouter()
    discovered = discover_plugin_manifests() if manifests is None else manifests

    for manifest in discovered:
        name = manifest.get("name")
        if not name:
            logger.warning("Skipping plugin manifest with no 'name'; cannot mount service routes.")
            continue
        try:
            tables = parse_plugin_tables_from_manifest(manifest)
        except (ValueError, TypeError) as exc:
            logger.warning(f"Skipping service routes for plugin {name!r}: invalid manifest: {exc}")
            continue

        for table_def in tables:
            access = table_def.plugin_service_access
            if access is None:
                continue
            try:
                model = _get_model(table_def, name)
            except (ValueError, TypeError) as exc:
                logger.warning(
                    f"Skipping service routes for plugin {name!r}, table {table_def.name!r}: {exc}"
                )
                continue
            user_columns = user_columns_from_model(model)
            owning_plugin = require_owning_plugin_tenant(name)
            table_router = APIRouter(
                prefix=f"/internal/plugins/me/tables/{table_def.name}",
                tags=[f"internal:plugin-service:{table_def.name}"],
            )

            if "list" in access.operations:
                table_router.add_api_route(
                    "",
                    make_list_handler(model, tenant_dependency=owning_plugin),
                    methods=["GET"],
                    summary=f"list {table_def.name} (owning plugin)",
                )
            if "create" in access.operations:
                table_router.add_api_route(
                    "",
                    make_create_handler(model, user_columns, tenant_dependency=owning_plugin),
                    methods=["POST"],
                    status_code=status.HTTP_201_CREATED,
                    summary=f"create {table_def.name} (owning plugin)",
                )
            if "update" in access.operations:
                update = make_update_handler(model, user_columns, tenant_dependency=owning_plugin)
                # Both verbs, as `api_routes` allows either for `update`; each
                # applies only the fields sent.
                for method in ("PUT", "PATCH"):
                    table_router.add_api_route(
                        "/{id}",
                        update,
                        methods=[method],
                        summary=f"update {table_def.name} (owning plugin)",
                    )
            router.include_router(table_router)

    return router
