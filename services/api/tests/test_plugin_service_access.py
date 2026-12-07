"""A plugin's service principal maintaining its own catalog table (#2580).

Requests go through the real ``require_service_principal``: the IAM principal is
planted where API Gateway/Mangum put it (``scope["aws.event"]``), never
dependency-overridden, so the host assertion and the bearer refusal are the real
ones.
"""

from __future__ import annotations

import asyncio
import copy
from collections.abc import AsyncGenerator
from typing import Any

import pytest
from api.config import settings
from api.database import get_db
from api.dependencies import require_principal_crud_permission
from api.middleware.auth import AuthenticatedUser, require_auth
from api.middleware.principal import Principal, require_principal
from api.models.base import Base
from api.models.plugin_table import PluginTableDefinition
from api.routing.plugin_router import build_plugin_router
from api.routing.plugin_service_router import build_plugin_service_router
from fastapi import FastAPI
from fastapi.testclient import TestClient
from pydantic import ValidationError
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine
from sqlalchemy.pool import StaticPool

_CATALOG = "svcaccess_model_catalog"
_UNGRANTED = "svcaccess_ungranted"
_LIST_ONLY = "svcaccess_list_only"

_ADMIN_WRITES = {
    "list": {"allowed": True},
    "create": {"allowed": True, "required_role": ["admin"]},
    "update": {"allowed": True, "required_role": ["admin"]},
}


def _columns() -> list[dict[str, Any]]:
    return [
        {"name": "model_id", "type": "String(200)"},
        {"name": "label", "type": "String(200)", "nullable": True},
        {"name": "active", "type": "Boolean", "nullable": True},
    ]


_MANIFEST: dict[str, Any] = {
    "name": "demo",
    "tables": [
        {
            "name": _CATALOG,
            "columns": _columns(),
            "permissions": _ADMIN_WRITES,
            "plugin_service_access": {"operations": ["list", "create", "update"]},
        },
        {"name": _UNGRANTED, "columns": _columns(), "permissions": _ADMIN_WRITES},
        {
            "name": _LIST_ONLY,
            "columns": _columns(),
            "plugin_service_access": {"operations": ["list"]},
        },
    ],
    "api_routes": [
        {"method": "GET", "path": "/catalog", "table": _CATALOG, "operation": "list"},
        {"method": "POST", "path": "/catalog", "table": _CATALOG, "operation": "create"},
        {"method": "PUT", "path": "/catalog/{id}", "table": _CATALOG, "operation": "update"},
    ],
}

_ROLE = "arn:aws:sts::123456789012:assumed-role/biffo-dev-plugin-{}-role/s"
_DEMO_ARN = _ROLE.format("demo")
_OTHER_ARN = _ROLE.format("other")
_HOST_ARN = _ROLE.format("host")

_BASE = f"/api/v1/internal/plugins/me/tables/{_CATALOG}"

# The two ways the owning plugin's principal reaches Core: its own role, and the
# shared plugin host asserting it (ADR-0021 §1a).
_OWNERS = [
    pytest.param(_DEMO_ARN, {}, id="own-role"),
    pytest.param(_HOST_ARN, {"X-Biffo-Plugin": "demo"}, id="host-asserted"),
]


class _Harness:
    def __init__(self) -> None:
        self.engine = create_async_engine(
            "sqlite+aiosqlite:///:memory:",
            poolclass=StaticPool,
            connect_args={"check_same_thread": False},
        )
        self.session_factory = async_sessionmaker(self.engine, expire_on_commit=False)

        async def override_get_db() -> AsyncGenerator[AsyncSession]:
            async with self.session_factory() as session:
                try:
                    yield session
                    await session.commit()
                except Exception:
                    await session.rollback()
                    raise

        # Assembled as main.py does: both user-token mounts plus the service one.
        # Parsing mutates a manifest (auto-columns), hence the deep copies.
        self.app = FastAPI()
        for router in (
            build_plugin_router([copy.deepcopy(_MANIFEST)]),
            build_plugin_router(
                [copy.deepcopy(_MANIFEST)],
                path_prefix="/internal/plugins",
                guard_factory=require_principal_crud_permission,
            ),
            build_plugin_service_router([copy.deepcopy(_MANIFEST)]),
        ):
            self.app.include_router(router, prefix="/api/v1")
        self.app.dependency_overrides[get_db] = override_get_db

        async def _create() -> None:
            async with self.engine.begin() as conn:
                await conn.run_sync(Base.metadata.create_all)

        asyncio.run(_create())

    def service(self, arn: str = _DEMO_ARN, headers: dict[str, str] | None = None) -> TestClient:
        """A SigV4 caller: an IAM principal on the event, and no user token."""

        async def with_iam(scope: Any, receive: Any, send: Any) -> None:
            scope["aws.event"] = {"requestContext": {"authorizer": {"iam": {"userArn": arn}}}}
            await self.app(scope, receive, send)

        return TestClient(with_iam, headers=headers)

    def user(self, roles: list[str]) -> TestClient:
        """A bearer-token user: a verified Cognito identity and no IAM principal."""
        caller = AuthenticatedUser(
            sub="u", email="u@x.com", username="u", tenant_id="default", roles=roles, user_id=None
        )
        # The public routes' guard resolves the user via require_auth, their
        # handler via require_principal. Neither stands in for the service gate.
        self.app.dependency_overrides[require_auth] = lambda: caller
        self.app.dependency_overrides[require_principal] = lambda: Principal(user=caller)
        return TestClient(self.app, headers={"Authorization": "Bearer user-token"})

    def dispose(self) -> None:
        asyncio.run(self.engine.dispose())


@pytest.fixture
def harness(monkeypatch):
    monkeypatch.setattr(
        settings,
        "service_principal_arn_allowlist",
        ["arn:aws:sts::*:assumed-role/biffo-dev-plugin-*/*"],
    )
    h = _Harness()
    yield h
    h.dispose()


def _seed(harness) -> str:
    response = harness.service().post(_BASE, json={"model_id": "a/one", "label": "One"})
    assert response.status_code == 201, response.text
    return response.json()["id"]


def _rows(harness) -> list[dict[str, Any]]:
    return harness.service().get(_BASE).json()


@pytest.mark.parametrize(("arn", "headers"), _OWNERS)
def test_the_owning_plugin_lists_creates_and_updates_with_no_user_token(harness, arn, headers):
    client = harness.service(arn, headers)

    assert client.get(_BASE).json() == []
    created = client.post(_BASE, json={"model_id": "a/one", "label": "One", "active": True})
    assert created.status_code == 201, created.text
    row_id = created.json()["id"]
    assert created.json()["tenant_id"] == "default"

    put = client.put(f"{_BASE}/{row_id}", json={"model_id": "a/one", "label": "Uno"})
    assert put.status_code == 200, put.text
    patched = client.patch(f"{_BASE}/{row_id}", json={"active": False})
    assert patched.status_code == 200, patched.text

    [row] = client.get(_BASE).json()
    assert (row["model_id"], row["label"], row["active"]) == ("a/one", "Uno", False)
    assert [r["id"] for r in client.get(f"{_BASE}?model_id=a/one").json()] == [row_id]
    assert client.get(f"{_BASE}?model_id=nope").json() == []


@pytest.mark.parametrize(
    ("arn", "headers"),
    [
        pytest.param(_OTHER_ARN, {}, id="other-role"),
        # Only the host may assert an identity; another plugin's header is ignored.
        pytest.param(_OTHER_ARN, {"X-Biffo-Plugin": "demo"}, id="other-role-spoofing"),
        pytest.param(_HOST_ARN, {"X-Biffo-Plugin": "other"}, id="host-asserting-other"),
        pytest.param(_HOST_ARN, {}, id="host-asserting-nobody"),
    ],
)
def test_another_plugins_principal_is_refused(harness, arn, headers):
    row_id = _seed(harness)
    client = harness.service(arn, headers)

    assert client.get(_BASE).status_code == 404
    assert client.post(_BASE, json={"model_id": "b/two"}).status_code == 404
    assert client.put(f"{_BASE}/{row_id}", json={"label": "x"}).status_code == 404
    assert client.patch(f"{_BASE}/{row_id}", json={"label": "x"}).status_code == 404
    assert [(r["model_id"], r["label"]) for r in _rows(harness)] == [("a/one", "One")]


def test_a_non_allowlisted_principal_is_refused(harness):
    client = harness.service("arn:aws:sts::123456789012:assumed-role/someone-else/s")
    assert client.get(_BASE).status_code == 403


def test_a_table_without_the_grant_is_refused(harness):
    base = f"/api/v1/internal/plugins/me/tables/{_UNGRANTED}"
    client = harness.service()

    assert client.get(base).status_code == 404
    assert client.post(base, json={"model_id": "a/one"}).status_code == 404
    assert client.put(f"{base}/x", json={"label": "x"}).status_code == 404


def test_only_the_granted_operations_are_served(harness):
    base = f"/api/v1/internal/plugins/me/tables/{_LIST_ONLY}"
    client = harness.service()

    assert client.get(base).status_code == 200
    assert client.post(base, json={"model_id": "a/one"}).status_code == 405
    assert client.put(f"{base}/x", json={"label": "x"}).status_code == 404


def test_delete_is_not_served(harness):
    row_id = _seed(harness)
    assert harness.service().delete(f"{_BASE}/{row_id}").status_code == 405
    assert len(_rows(harness)) == 1


@pytest.mark.parametrize("roles", [[], ["admin"], ["demo", "system:demo"]])
def test_a_bearer_token_user_cannot_use_the_service_grant(harness, roles):
    row_id = _seed(harness)
    client = harness.user(roles)

    assert client.get(_BASE).status_code == 401
    assert client.post(_BASE, json={"model_id": "b/two"}).status_code == 401
    assert client.patch(f"{_BASE}/{row_id}", json={"label": "x"}).status_code == 401
    assert [(r["model_id"], r["label"]) for r in _rows(harness)] == [("a/one", "One")]


@pytest.mark.parametrize("field", ["id", "tenant_id", "created_at", "nope"])
def test_unwritable_fields_are_rejected(harness, field):
    row_id = _seed(harness)
    client = harness.service()

    assert client.post(_BASE, json={"model_id": "b/two", field: "x"}).status_code == 422
    assert client.patch(f"{_BASE}/{row_id}", json={field: "x"}).status_code == 422


def test_the_user_routes_keep_their_admin_role_requirement(harness):
    row_id = _seed(harness)
    url = "/api/v1/plugins/demo/catalog"

    member = harness.user([])
    assert member.get(url).status_code == 200
    assert member.post(url, json={"model_id": "b/two"}).status_code == 403
    assert member.put(f"{url}/{row_id}", json={"label": "x"}).status_code == 403

    admin = harness.user(["admin"])
    assert admin.post(url, json={"model_id": "b/two"}).status_code == 201
    assert admin.put(f"{url}/{row_id}", json={"label": "Uno"}).status_code == 200


def test_the_grant_does_not_open_the_internal_user_token_mount(harness):
    url = "/api/v1/internal/plugins/demo/catalog"
    client = harness.service()

    assert client.get(url).status_code == 401
    assert client.post(url, json={"model_id": "b/two"}).status_code == 401


# ── the manifest declaration ────────────────────────────────────────────────────


def _table(**overrides: Any) -> dict[str, Any]:
    return {"name": "svcaccess_parse", "columns": _columns(), **overrides}


def test_a_table_has_no_grant_by_default():
    assert PluginTableDefinition.model_validate(_table()).plugin_service_access is None


@pytest.mark.parametrize(
    "access",
    [
        {},
        {"operations": []},
        {"operations": ["delete"]},
        {"operations": ["list"], "allowed_principals": ["system:other"]},
    ],
)
def test_a_malformed_grant_is_rejected(access):
    with pytest.raises(ValidationError):
        PluginTableDefinition.model_validate(_table(plugin_service_access=access))


def test_the_grant_cannot_be_put_on_an_owner_scoped_table():
    with pytest.raises(ValidationError, match="owner_scoped_service"):
        PluginTableDefinition.model_validate(
            _table(
                columns=[{"name": "owner_sub", "type": "String(64)"}],
                owner_scoped_service={
                    "owner_column": "owner_sub",
                    "allowed_principals": ["system:demo"],
                },
                plugin_service_access={"operations": ["list"]},
            )
        )


@pytest.mark.parametrize(
    "broken_table",
    [
        pytest.param(
            _table(plugin_service_access={"operations": ["delete"]}), id="invalid-manifest"
        ),
        pytest.param(
            _table(name=_CATALOG, plugin_service_access={"operations": ["list"]}),
            id="table-owned-by-another-plugin",
        ),
    ],
)
def test_a_broken_plugin_is_skipped_and_the_others_are_still_served(broken_table):
    # "demo" claims its table names first, so the collision case really collides.
    build_plugin_service_router([copy.deepcopy(_MANIFEST)])
    broken = {"name": "broken", "tables": [broken_table]}

    app = FastAPI()
    app.include_router(build_plugin_service_router([broken, copy.deepcopy(_MANIFEST)]))

    # Exactly demo's routes, once each: nothing mounted for the broken plugin.
    operations = [
        (path, method, op["tags"])
        for path, methods in app.openapi()["paths"].items()
        for method, op in methods.items()
    ]
    assert sorted((path, method) for path, method, _ in operations) == [
        (f"/internal/plugins/me/tables/{_LIST_ONLY}", "get"),
        (f"/internal/plugins/me/tables/{_CATALOG}", "get"),
        (f"/internal/plugins/me/tables/{_CATALOG}", "post"),
        (f"/internal/plugins/me/tables/{_CATALOG}/{{id}}", "patch"),
        (f"/internal/plugins/me/tables/{_CATALOG}/{{id}}", "put"),
    ]
    assert all(len(tags) == 1 for _, _, tags in operations)
