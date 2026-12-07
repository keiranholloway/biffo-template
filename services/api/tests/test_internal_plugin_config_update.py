"""PUT /api/v1/internal/plugins/me/config/{agent_key} (biffo-template#2581).

A plugin changes the model and system prompt on its own agent rows with its
service principal alone. These tests run the real ``require_service_principal``
over an injected API Gateway event, so "no user token" is what they exercise,
not an override of the dependency.
"""

import asyncio
from collections.abc import AsyncGenerator

import pytest
from api.config import settings
from api.database import get_db
from api.models.base import Base
from api.models.plugin_chat_agent import PluginChatAgent
from api.models.plugin_chat_agent_history import PluginChatAgentHistory
from api.plugin_chat_agent_edits import lock_agent_for_edit
from api.routers import internal_plugin_config
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import select
from sqlalchemy.dialects import postgresql
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine
from sqlalchemy.pool import StaticPool

_BASE = "/api/v1/internal/plugins/me/config"
_ROLE = "arn:aws:sts::123456789012:assumed-role/proj-dev-plugin-{}-role/session"

# Every column the route must never change.
_IMMUTABLE = (
    "tenant_id",
    "plugin_name",
    "agent_key",
    "agent_name",
    "role",
    "required_group",
    "active",
    "max_history_messages",
    "max_output_tokens",
    "timeout_seconds",
)


class _InjectAwsEvent:
    """Stands in for Mangum: a SigV4-verified IAM principal on ``aws.event``."""

    def __init__(self, app, user_arn: str):
        self.app = app
        self.user_arn = user_arn

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http":
            scope["aws.event"] = {
                "requestContext": {"authorizer": {"iam": {"userArn": self.user_arn}}}
            }
        await self.app(scope, receive, send)


@pytest.fixture(autouse=True)
def _allowlist(monkeypatch):
    monkeypatch.setattr(
        settings,
        "service_principal_arn_allowlist",
        ["arn:aws:sts::123456789012:assumed-role/proj-dev-plugin-*/*"],
    )


@pytest.fixture
def db():
    engine = create_async_engine(
        "sqlite+aiosqlite:///:memory:",
        poolclass=StaticPool,
        connect_args={"check_same_thread": False},
    )

    async def _create() -> None:
        async with engine.begin() as conn:
            await conn.run_sync(Base.metadata.create_all)

    asyncio.run(_create())
    yield async_sessionmaker(engine, expire_on_commit=False)
    asyncio.run(engine.dispose())


def _client(session_factory, *, arn: str | None = _ROLE.format("idea-scout")) -> TestClient:
    async def override_get_db() -> AsyncGenerator[AsyncSession]:
        async with session_factory() as session:
            try:
                yield session
                await session.commit()
            except Exception:
                await session.rollback()
                raise

    app = FastAPI()
    app.include_router(internal_plugin_config.router, prefix="/api/v1")
    app.dependency_overrides[get_db] = override_get_db
    if arn is not None:
        app.add_middleware(_InjectAwsEvent, user_arn=arn)
    return TestClient(app)


def _insert(session_factory, **over) -> None:
    values = {
        "tenant_id": "default",
        "plugin_name": "idea-scout",
        "agent_key": "idea-scout-synthesis",
        "agent_name": "Synthesis",
        "role": "idea-scout-synthesis",
        "system_prompt": "Old prompt",
        "model": "old/model",
        "required_group": "founder",
        "active": True,
        "max_history_messages": 12,
        "max_output_tokens": 512,
        "timeout_seconds": 30.0,
    }
    values.update(over)

    async def _go() -> None:
        async with session_factory() as session:
            session.add(PluginChatAgent(**values))
            await session.commit()

    asyncio.run(_go())


def _rows(session_factory) -> list[PluginChatAgent]:
    async def _go() -> list[PluginChatAgent]:
        async with session_factory() as session:
            return list(
                await session.scalars(
                    select(PluginChatAgent).order_by(
                        PluginChatAgent.tenant_id, PluginChatAgent.plugin_name
                    )
                )
            )

    return asyncio.run(_go())


def _history(session_factory) -> list[PluginChatAgentHistory]:
    async def _go() -> list[PluginChatAgentHistory]:
        async with session_factory() as session:
            return list(
                await session.scalars(
                    select(PluginChatAgentHistory).order_by(PluginChatAgentHistory.version)
                )
            )

    return asyncio.run(_go())


def _snapshot(row: PluginChatAgent) -> dict:
    return {f: getattr(row, f) for f in (*_IMMUTABLE, "model", "system_prompt")}


def test_owning_plugin_updates_model_and_prompt_with_no_user_token(db):
    _insert(db)

    resp = _client(db).put(
        f"{_BASE}/idea-scout-synthesis",
        json={"model": "new/model", "system_prompt": "New prompt"},
    )

    assert resp.status_code == 200, resp.text
    assert resp.json()["model"] == "new/model"
    assert resp.json()["system_prompt"] == "New prompt"
    (row,) = _rows(db)
    assert (row.model, row.system_prompt) == ("new/model", "New prompt")


def test_the_shared_plugin_host_updates_as_the_plugin_it_asserts(db):
    _insert(db)

    resp = _client(db, arn=_ROLE.format("host")).put(
        f"{_BASE}/idea-scout-synthesis",
        json={"model": "new/model"},
        headers={"X-Biffo-Plugin": "idea-scout"},
    )

    assert resp.status_code == 200, resp.text
    assert _rows(db)[0].model == "new/model"


@pytest.mark.parametrize(
    ("body", "expected"),
    [
        ({"model": "new/model"}, ("new/model", "Old prompt")),
        ({"system_prompt": "New prompt"}, ("old/model", "New prompt")),
        ({"model": "new/model", "system_prompt": None}, ("new/model", "Old prompt")),
    ],
)
def test_an_omitted_field_keeps_its_stored_value(db, body, expected):
    _insert(db)

    resp = _client(db).put(f"{_BASE}/idea-scout-synthesis", json=body)

    assert resp.status_code == 200, resp.text
    (row,) = _rows(db)
    assert (row.model, row.system_prompt) == expected


def test_the_stored_rows_fields_are_accepted_but_nothing_else_changes(db):
    """The plugin today sends back the row it read, with the changed value. Here
    every other field is also given a different value: none may take effect."""
    _insert(db)
    client = _client(db)
    stored = client.get(f"{_BASE}/idea-scout-synthesis").json()
    before = _snapshot(_rows(db)[0])
    body = {k: v for k, v in stored.items() if k not in ("id", "created_at", "updated_at")}
    body.update(
        {
            "model": "new/model",
            "id": "another-id",
            "tenant_id": "other",
            "plugin_name": "marketing",
            "agent_key": "another-key",
            "agent_name": "Renamed",
            "role": "another-role",
            "required_group": "admin",
            "active": False,
            "max_history_messages": 99,
            "max_output_tokens": 9999,
            "timeout_seconds": 999.0,
        }
    )

    resp = client.put(f"{_BASE}/idea-scout-synthesis", json=body)

    assert resp.status_code == 200, resp.text
    (row,) = _rows(db)
    assert row.id == stored["id"]
    assert _snapshot(row) == {**before, "model": "new/model"}


def test_an_inactive_row_is_updated_and_stays_inactive(db):
    _insert(db, active=False)

    resp = _client(db).put(
        f"{_BASE}/idea-scout-synthesis",
        json={"model": "new/model", "system_prompt": "New prompt", "active": True},
    )

    assert resp.status_code == 200, resp.text
    assert resp.json()["active"] is False
    (row,) = _rows(db)
    assert (row.model, row.system_prompt, row.active) == ("new/model", "New prompt", False)


@pytest.mark.parametrize(
    "other_owner",
    [{"plugin_name": "marketing"}, {"tenant_id": "other"}],
    ids=["another-plugin", "another-tenant"],
)
def test_a_row_the_caller_does_not_own_is_a_404_and_unchanged(db, other_owner):
    _insert(db, **other_owner)
    before = _snapshot(_rows(db)[0])

    resp = _client(db).put(
        f"{_BASE}/idea-scout-synthesis",
        json={"model": "new/model", "system_prompt": "New prompt"},
    )

    assert resp.status_code == 404, resp.text
    (row,) = _rows(db)
    assert _snapshot(row) == before
    assert _history(db) == []


def test_only_the_callers_row_changes_when_two_plugins_share_a_key(db):
    _insert(db)
    _insert(db, plugin_name="marketing")

    resp = _client(db).put(f"{_BASE}/idea-scout-synthesis", json={"model": "new/model"})

    assert resp.status_code == 200, resp.text
    assert {r.plugin_name: r.model for r in _rows(db)} == {
        "idea-scout": "new/model",
        "marketing": "old/model",
    }


def test_an_unknown_key_is_a_404_and_creates_nothing(db):
    _insert(db)
    before = _snapshot(_rows(db)[0])

    resp = _client(db).put(f"{_BASE}/no-such-agent", json={"model": "new/model"})

    assert resp.status_code == 404, resp.text
    (row,) = _rows(db)
    assert _snapshot(row) == before


@pytest.mark.parametrize(
    "body",
    [
        {},
        {"active": False},
        {"model": ""},
        {"system_prompt": ""},
        {"model": "m" * 201},
    ],
)
def test_a_body_with_nothing_valid_to_apply_is_rejected(db, body):
    _insert(db)
    before = _snapshot(_rows(db)[0])

    resp = _client(db).put(f"{_BASE}/idea-scout-synthesis", json=body)

    assert resp.status_code == 422, resp.text
    assert _snapshot(_rows(db)[0]) == before


@pytest.mark.parametrize(
    ("arn", "status_code"),
    [
        (None, 401),
        ("arn:aws:sts::123456789012:assumed-role/some-other-role/session", 403),
    ],
    ids=["no-service-identity", "not-allowlisted"],
)
def test_a_caller_without_an_allowlisted_service_identity_changes_nothing(db, arn, status_code):
    _insert(db)

    resp = _client(db, arn=arn).put(f"{_BASE}/idea-scout-synthesis", json={"model": "new/model"})

    assert resp.status_code == status_code, resp.text
    assert _rows(db)[0].model == "old/model"


def test_each_change_records_the_previous_values_once(db):
    _insert(db)
    client = _client(db)
    url = f"{_BASE}/idea-scout-synthesis"

    for body in (
        {"model": "new/model"},
        {"model": "new/model"},  # resent: nothing changed, nothing recorded
        {"system_prompt": "New prompt"},
    ):
        assert client.put(url, json=body).status_code == 200

    assert [(h.version, h.model, h.system_prompt, h.changed_by) for h in _history(db)] == [
        (1, "old/model", "Old prompt", "system:idea-scout"),
        (2, "new/model", "Old prompt", "system:idea-scout"),
    ]


def test_seeding_after_an_update_still_never_overwrites(db):
    _insert(db, active=False)
    client = _client(db)
    assert (
        client.put(f"{_BASE}/idea-scout-synthesis", json={"model": "new/model"}).status_code == 200
    )

    resp = client.post(
        f"{_BASE}/seed",
        json=[
            {
                "agent_key": "idea-scout-synthesis",
                "agent_name": "Built-in",
                "role": "idea-scout-synthesis",
                "system_prompt": "Built-in prompt",
                "model": "built-in/model",
                "required_group": "founder",
                "active": True,
            }
        ],
    )

    assert resp.json() == [{"role": "idea-scout-synthesis", "created": False}]
    (row,) = _rows(db)
    assert (row.model, row.system_prompt, row.active) == ("new/model", "Old prompt", False)


def test_the_row_is_locked_for_the_edit():
    """SQLite ignores ``FOR UPDATE``, so assert the statement Postgres receives."""

    class _Capture:
        async def scalar(self, statement):
            self.sql = str(statement.compile(dialect=postgresql.dialect()))

    capture = _Capture()
    asyncio.run(
        lock_agent_for_edit(
            capture,  # type: ignore[arg-type]
            tenant_id="default",
            plugin_name="idea-scout",
            agent_key="idea-scout-synthesis",
        )
    )

    assert capture.sql.rstrip().endswith("FOR UPDATE")
