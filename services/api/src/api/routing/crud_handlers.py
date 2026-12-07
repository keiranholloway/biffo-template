"""Generic CRUD request handlers, shared by the plugin router
(``routing/plugin_router.py``) and the core-table router
(``routing/core_crud_router.py``).

A handler is synthesized against a SQLAlchemy model — whether that model was
built dynamically from a plugin manifest (``PluginTableDefinition.
to_sqlalchemy_model``) or is a hand-written core ``TenantScopedModel`` subclass
makes no difference here. Every handler is tenant-scoped unconditionally via
``require_plugin_tenant_context`` (ADR-0001): ``tenant_id`` always comes from
the verified caller, never the request body, and every query is filtered by it.

Authorization is NOT done here — it is a separate route-level guard
(``dependencies.require_crud_permission``) attached by each router, so a handler
only ever runs for a ``(table, operation)`` the caller is already allowed to
perform (ADR-0004).

List filtering: the ``list`` handler narrows on the scope columns a model
declares (``filterable_columns``) and rejects, with a 400, any query parameter
it cannot honour. It used to accept no query parameters at all, so every filter
sent over HTTP was silently discarded and a caller whose grant spanned several
scopes received every scope's rows for a single-scope request (tabsii-crm#239).
Filters only ever AND conditions onto the tenant-scoped SELECT; they cannot
widen what tenant scoping (or, in an instance, RLS) already permits.

Pagination: the ``list`` handler bounds and pages its result with ``limit``/
``offset`` query parameters (biffo-template#1016), the same shape already used
by ``agent_runs.list_runs`` and the admin agent-run routers rather than a new
convention. Before this, ``make_list_handler`` built one unbounded query and
returned every row a caller's tenant owned — a scaling problem independent of
filtering, since a tenant-scoped, fully-filtered query is still a table scan
once the table is large enough. ``limit`` defaults to 50 and is capped at 200;
``offset`` defaults to 0. Results are ordered ``created_at DESC, id DESC`` so a
page is stable across requests — an unordered ``LIMIT``/``OFFSET`` pair is free
to return overlapping or skipped rows between calls, which would make paging
silently lossy rather than loudly wrong. ``limit`` and ``offset`` are reserved
query-parameter names: a model can never declare a filterable column with
either name (``filterable_columns`` excludes them), so the two mechanisms can
never collide over the same query string. Eager-loading (``?include=<relation>``)
is the other half of biffo-template#1016 and is NOT implemented here — see that
issue for why it is a separate, deferred change.
"""

from __future__ import annotations

from collections.abc import Awaitable, Callable, Sequence
from datetime import date, datetime
from typing import Any, cast
from uuid import UUID

from aws_lambda_powertools import Logger
from fastapi import Body, Depends, HTTPException, Request, status
from pydantic_core import to_jsonable_python
from sqlalchemy import Date, DateTime, String, Uuid, func, select
from sqlalchemy.exc import DBAPIError, IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from ..database import get_db
from ..dependencies import require_plugin_tenant_context
from ..events import emit_event
from ..events.registry import EventType

logger = Logger()

# Column names never put on the bus — credentials/secrets/PII. Matched
# case-insensitively as substrings; a model may exclude more via a
# ``__event_exclude__`` ClassVar. State-change events carry the row, so this is
# the guard that keeps a table's secret/token/PII column off EventBridge.
_SENSITIVE_SUBSTRINGS = (
    "password",
    "secret",
    "token",
    "api_key",
    "apikey",
    "private_key",
    "credential",
    "ssn",
)


def _event_payload(row: Any, exclude: frozenset[str]) -> dict[str, Any]:
    """JSON-safe dict of the row's columns for an event payload, minus sensitive
    and explicitly-excluded columns. ``to_jsonable_python`` normalises datetimes/
    UUIDs/Decimals that the raw ``serialize`` leaves as native objects."""
    out: dict[str, Any] = {}
    for col in row.__table__.columns:
        name = col.name
        if name in exclude or any(s in name.lower() for s in _SENSITIVE_SUBSTRINGS):
            continue
        out[name] = to_jsonable_python(getattr(row, name))
    return out


def _emit_crud_event(
    db: AsyncSession,
    model: type[Any],
    op: str,
    tenant_id: Any,
    *,
    row: Any = None,
    payload: dict[str, Any] | None = None,
) -> None:
    """Buffer a ``<table>.<op>`` state-change event (ADR-0002 / #222) for the
    mutation just performed. ``op`` is ``created``/``updated``/``deleted``. A model
    opts out with ``__emit_events__ = False``. Published after commit by get_db;
    the event is declared implicitly by the table's ``__crud_permissions__``."""
    if not getattr(model, "__emit_events__", True):
        return
    table = model.__tablename__
    exclude = frozenset(getattr(model, "__event_exclude__", ()) or ())
    data = payload if payload is not None else _event_payload(row, exclude)
    event = EventType(
        source="biffo.core",
        detail_type=f"{table}.{op}",
        label=f"{table} {op}",
        description=f"A {table} row was {op}.",
    )
    emit_event(db, event, data, tenant_id=str(tenant_id))


# Auto-managed columns (ADR-0001) — never settable from a request body. Kept in
# sync with TenantScopedModel in models/base.py / _AUTO_COLUMNS in
# models/plugin_table.py.
AUTO_COLUMN_NAMES: frozenset[str] = frozenset({"id", "tenant_id", "created_at", "updated_at"})

# The soft-delete marker. A model carrying this column is tombstoned by the
# delete handler rather than destroyed, and its tombstoned rows are excluded
# from every generic read. Deliberately NOT in AUTO_COLUMN_NAMES: that set
# mirrors TenantScopedModel's own columns, and this one is not on the base —
# it is opt-in per model, declared by simply having the column.
SOFT_DELETE_COLUMN = "deleted_at"


def serialize(row: Any) -> dict[str, Any]:
    """Convert a mapped row into a plain JSON-able dict of its own columns."""
    return {col.name: getattr(row, col.name) for col in row.__table__.columns}


def soft_delete_attr(model: type[Any]) -> Any | None:
    """The model's soft-delete marker attribute, or ``None`` if this model is
    hard-deleted.

    A model opts in by declaring a ``deleted_at`` column — the same signal the
    hand-written domain endpoints already use — and can opt back out with
    ``__soft_delete__ = False`` for a table that genuinely wants rows destroyed
    (an append-only log being pruned, say). Presence of the column is the
    trigger because that is what the DDL and the instances' own queries already
    treat as authoritative; requiring a second declaration would be one more
    hand-maintained copy of a fact the schema already states.
    """
    if not getattr(model, "__soft_delete__", True):
        return None
    if SOFT_DELETE_COLUMN not in model.__table__.columns:
        return None
    return getattr(model, SOFT_DELETE_COLUMN, model.__table__.columns[SOFT_DELETE_COLUMN])


def visible_rows(model: type[Any], query: Any) -> Any:
    """Narrow a query to rows that are not tombstoned. A no-op for a model with
    no soft-delete column, so every caller can apply it unconditionally — which
    is the point: the owner-data handlers share it, so there is one place that
    decides what "still exists" means rather than two that can drift."""
    tombstone = soft_delete_attr(model)
    return query if tombstone is None else query.where(tombstone.is_(None))


def user_columns_from_model(model: type[Any]) -> frozenset[str]:
    """Column names a caller may set via the request body — every column on the
    model except the auto-managed id/tenant_id/created_at/updated_at ones, the
    ``deleted_at`` soft-delete marker, and any column the model declares via
    ``__crud_forbidden_fields__`` (see ``_reject_forbidden_fields``).
    ``tenant_id`` in particular must never be settable from the body: it always
    comes from require_plugin_tenant_context (ADR-0001), and ``deleted_at``
    must not be either — a body-settable tombstone lets any caller with
    ``update`` delete a row, or resurrect one, without ever holding the
    ``delete`` permission.

    A forbidden field stays mapped and readable — list/read/filter are
    unaffected, only its write path is closed — it is excluded here the same
    way an auto-managed column is."""
    forbidden = getattr(model, "__crud_forbidden_fields__", {})
    return frozenset(
        c.name
        for c in model.__table__.columns
        if c.name not in AUTO_COLUMN_NAMES
        and c.name != SOFT_DELETE_COLUMN
        and c.name not in forbidden
    )


def _reject_forbidden_fields(payload: dict[str, Any], model: type[Any]) -> None:
    """400, in the model's own words, for any payload key the model declares
    via ``__crud_forbidden_fields__: ClassVar[dict[str, str]]`` — field name to
    refusal message. A plain ``ClassVar`` a model declares for itself and this
    reads via ``getattr``, the same opt-in shape as ``__event_exclude__`` and
    ``__soft_delete__`` elsewhere in this module.

    For a column that must stay mapped — list/read/filter may legitimately
    depend on it — but must never be settable through generic create/update: a
    retired capability the table still carries a column for is the motivating
    case, but the hook is general. Without it, a caller supplying such a field
    gets one of two worse answers: a generic, reason-free 422 from
    ``_reject_unwritable_fields`` (the field is also absent from
    ``user_columns`` — see ``user_columns_from_model`` above), or, if a
    database constraint is what actually stops the write, a driver
    ``IntegrityError`` reaching ``_integrity_error_response`` — a clean 400,
    but one that names a database condition rather than the reason a caller
    can act on. A refusal naming neither the cause nor the remedy is a repeat
    mistake this estate keeps having to fix after the fact; a model that knows
    a column is off-limits also knows why, and this is the hook that lets it
    say so at the point of refusal rather than after a failed write.

    Checked BEFORE ``_reject_unwritable_fields`` so the specific message wins
    over the generic one for a key that is both forbidden and, consequently,
    outside the writable set.
    """
    forbidden: dict[str, str] = getattr(model, "__crud_forbidden_fields__", {})
    for key in payload:
        if key in forbidden:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=forbidden[key])


def _reject_unwritable_fields(payload: dict[str, Any], user_columns: frozenset[str]) -> None:
    """422 on any payload key that isn't a user-writable column, instead of the
    old behaviour of silently ignoring it (``if key in user_columns`` with no
    else). Silent drop is worse than a straightforward rejection: the handler
    still returns 200/201 with the full serialized row, so a caller checking
    only the status code concludes an unknown/unwritable field (a typo, or
    ``id``/``tenant_id``/``deleted_at``) was written when it was dropped on the
    floor (tabsii-platform#474). This only rejects keys NOT in ``user_columns``
    — a partial payload that supplies a subset of writable fields is untouched.
    """
    unknown = sorted(set(payload) - user_columns)
    if unknown:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
            detail=f"Unwritable or unknown field(s): {', '.join(unknown)}",
        )


# SQLSTATE class 23 = integrity constraint violation (PostgreSQL). asyncpg sets
# ``.sqlstate`` on every ``PostgresError`` it raises, so this is driver-neutral
# even though it's a Postgres code — it's what ``exc.orig`` carries in
# production (postgresql+asyncpg). Other DBAPIs (e.g. the sqlite3 driver the
# test suite runs against) won't have `.sqlstate`, hence the ``getattr`` below
# and the generic fallback message — never the raw driver text.
_INTEGRITY_ERROR_MESSAGES: dict[str, str] = {
    "23505": "That value conflicts with an existing record.",
    "23503": "This action references a record that does not exist.",
    "23502": "A required value is missing.",
    "23514": "That value does not satisfy a required condition.",
}
_DEFAULT_INTEGRITY_MESSAGE = "That value conflicts with an existing record."

# 23505 messages that name the actual problem, keyed by constraint/index name.
# Never the generic text for a pipeline-stage clash (module 209).
_UNIQUE_VIOLATION_MESSAGES: dict[str, str] = {
    "uq_pipeline_stages_brand_sequence_live": (
        "Another stage already holds that position. Refresh the stage list and try again."
    ),
    "uq_pipeline_stages_brand_sequence": (
        "Another stage already holds that position. Refresh the stage list and try again."
    ),
    "uq_pipeline_stages_one_default_per_brand": (
        "This brand already has a default stage. Choose another default before adding one."
    ),
    "uq_pipeline_stages_one_kind_per_brand": ("This brand already has a stage of that kind."),
}


#: Driver error fields by which Postgres names the schema object behind a refusal
#: it raised itself. A trigger's ``RAISE`` sets none of them unless its ``USING``
#: clause asks to.
_SCHEMA_OBJECT_FIELDS = ("constraint_name", "table_name", "column_name", "data_type_name")


def _driver_error(exc: DBAPIError) -> Any:
    """The REAL driver exception, not the DBAPI wrapper SQLAlchemy raises.

    ``exc.orig`` is ``AsyncAdapt_asyncpg_dbapi.<Error>`` — a thin wrapper the
    asyncpg dialect raises ``from`` the genuine ``asyncpg.exceptions.*``. It is
    not the driver exception, and the difference is not cosmetic:

        exc.orig             str() -> "<class 'asyncpg…ForeignKeyViolationError'>: <msg>"
                             constraint_name -> ATTRIBUTE ABSENT, always
                             message         -> ATTRIBUTE ABSENT, always
        exc.orig.__cause__   str() -> "<msg>"
                             constraint_name -> the real value, or None
                             message         -> the server's primary message

    Falls back to ``exc.orig`` when there is no ``__cause__``: sqlite (the unit
    lane) and psycopg raise the driver error directly, with no wrapper.
    """
    cause = getattr(exc.orig, "__cause__", None)
    return exc.orig if cause is None else cause


def _is_permission_denied(exc: DBAPIError) -> bool:
    """A PostgreSQL insufficient-privilege refusal (SQLSTATE 42501) — an RLS
    ``WITH CHECK`` denial, or a missing grant on the app role.

    Mapped to 403: the caller is authenticated but not authorised for this row,
    which is distinct from an ``IntegrityError`` (the body, or the current state
    of the data). Without this arm such a refusal reaches the caller as a 500 —
    the server reporting itself broken when it had correctly declined.
    """
    return getattr(getattr(exc, "orig", None), "sqlstate", None) == "42501"


#: SQLSTATE an instance's own triggers raise to say "this row references a
#: parent in a different scope". A user-defined class, so Postgres never
#: produces it itself and the match needs no message-text heuristics.
#:
#: The letters are historical — first raised by tabsii-platform#701/#789, whose
#: triggers refuse a child row whose denormalised scope columns disagree with
#: the parent its foreign key points at. Kept as one estate-wide constant so a
#: code means the same thing everywhere, rather than each instance minting its
#: own and this mapping having to learn all of them.
SCOPE_INCONSISTENCY_SQLSTATE = "TB701"


def _is_scope_inconsistency(exc: DBAPIError) -> bool:
    """Whether a trigger refused this row for referencing a parent in another
    scope.

    Checked BEFORE ``_is_permission_denied``, and the order is the point. These
    refusals were spelled 42501 downstream, so they mapped to 403 and told a
    caller who HELD the permission that they did not — measured against a
    deployed instance, where the same caller writing the same table succeeded
    with a same-scope parent and got 403 with a cross-scope one. The remedy a
    403 implies (obtain a grant) cannot fix it; the row has to change, which is
    a 422.
    """
    return getattr(getattr(exc, "orig", None), "sqlstate", None) == SCOPE_INCONSISTENCY_SQLSTATE


def _scope_inconsistency_detail(exc: DBAPIError) -> str:
    """The trigger's own message, and only that.

    Read off ``_driver_error``: the wrapper has no ``.message`` at all, so
    reading ``exc.orig`` would silently degrade every 422 to the fallback — the
    right status code with no explanation, which a status-only assertion would
    call correct.

    The fallback is a fixed string rather than ``str(exc)``, so a response body
    can never carry the failing statement or its bound parameters.
    """
    message = getattr(_driver_error(exc), "message", None)
    if isinstance(message, str) and message.strip():
        return message
    return "This row references a parent in a different scope"


def _integrity_error_response(
    exc: IntegrityError, *, model: type[Any], operation: str
) -> HTTPException:
    """Map a driver ``IntegrityError`` to a stable, generic 400.

    The raw driver exception (``exc.orig``) is schema reconnaissance handed to
    any authenticated caller — driver name, exception class, physical table
    name, constraint name — and it's unstable, breaking whenever the
    driver/constraint wording changes (tabsii-platform#473). None of that
    reaches the response. The real detail is logged server-side at WARN
    (correlated automatically via ``Logger.inject_lambda_context`` on the
    Lambda entrypoint); the caller gets a stable, generic message and, when the
    driver names one, a machine-readable ``constraint`` field.

    **Exception: an integrity error our own schema AUTHORED, rather than one
    Postgres raised, is forwarded with its message intact (#1349).**

    The discriminator is which schema object the error names, measured against a
    real Postgres rather than assumed:

        FK violation          23503  constraint_name='lessons_course_id_fkey'
        NOT NULL violation    23502  table_name, column_name; NO constraint_name
        domain NOT NULL       23502  data_type_name; NO constraint_name
        no partition for row  23514  table_name; NO constraint_name
        a trigger's RAISE     any    none of the four

    A missing constraint name alone proves nothing: several errors Postgres
    raises itself have none. They do name the table or type they came from,
    which a ``RAISE EXCEPTION`` inside one of our own triggers does not. So a
    class-23 error naming no schema object at all means the schema refused this
    deliberately, in a sentence somebody wrote for a caller to read — not a
    generic driver complaint.

    This does NOT weaken #473. That rule exists because the raw driver
    exception is schema reconnaissance — driver name, exception class,
    physical table, constraint name — and unstable besides. An authored
    refusal is the opposite: it names what depends on the row and prescribes
    the remedy, and the remedy clause is the load-bearing half. Replacing it
    with a fixed sentence such as "This action references a record that does
    not exist" is not merely unhelpful, it is backwards for a trigger guarding
    a delete — the row referenced by other rows, not the reverse.

    The contract this creates, and it is on the guard's author: a message
    raised by one of our triggers is USER-FACING and must contain nothing a
    caller should not read.
    """
    # The REAL driver error, not exc.orig: the wrapper has no
    # `constraint_name` attribute at ALL, so reading it there returns None
    # for every integrity error, and `authored` below is then true for
    # genuine FK and unique violations too -- forwarding their raw driver
    # text, which is the schema reconnaissance this function exists to
    # prevent. The discriminator has to be able to discriminate.
    driver = _driver_error(exc)
    sqlstate = getattr(driver, "sqlstate", None)
    constraint = getattr(driver, "constraint_name", None)

    authored = (
        isinstance(sqlstate, str)
        and sqlstate.startswith("23")
        and all(getattr(driver, field, None) is None for field in _SCHEMA_OBJECT_FIELDS)
    )
    if authored:
        # Logged the same as any other integrity error before the early
        # return — the response differs from the generic path, the
        # server-side record should not.
        logger.warning(
            f"Authored integrity refusal on {operation} {model.__tablename__}",
            extra={
                "table": model.__tablename__,
                "operation": operation,
                "sqlstate": sqlstate,
                "authored": True,
                "driver_detail": str(driver),
            },
        )
        return HTTPException(
            # 409, not 400: the body the caller sent was fine, the current
            # state of the data is what refuses it, and retrying with a
            # different body is not the fix.
            status_code=status.HTTP_409_CONFLICT,
            detail={
                # First line only: asyncpg keeps DETAIL/HINT/CONTEXT on later
                # lines, and CONTEXT in particular carries internal query
                # text — exactly the reconnaissance #473 excludes.
                "message": str(driver).split("\n", 1)[0].strip(),
                "constraint": None,
            },
        )

    message = (
        _INTEGRITY_ERROR_MESSAGES.get(sqlstate, _DEFAULT_INTEGRITY_MESSAGE)
        if isinstance(sqlstate, str)
        else _DEFAULT_INTEGRITY_MESSAGE
    )
    if sqlstate == "23505" and constraint in _UNIQUE_VIOLATION_MESSAGES:
        message = _UNIQUE_VIOLATION_MESSAGES[constraint]
    logger.warning(
        f"IntegrityError on {operation} {model.__tablename__}",
        extra={
            "table": model.__tablename__,
            "operation": operation,
            "sqlstate": sqlstate,
            "constraint": constraint,
            "driver_detail": str(driver),
        },
    )
    detail: dict[str, Any] = {"message": message}
    if constraint:
        detail["constraint"] = constraint
    return HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=detail)


# Column types a list filter can compare against a raw query-string value.
# Exactly the types `_coerce_user_field` converts (Uuid, DateTime, Date) plus
# String/Text, which needs no conversion because a text column and a query
# parameter are already the same thing. Everything else is deliberately absent:
# JSON, ARRAY and geometry types have no useful equality-against-a-string
# semantics, and Integer/Float/Boolean would reach the driver as strings and
# surface as a 500 — so they stay rejected until someone adds their coercion
# beside the others.
_FILTERABLE_TYPES: tuple[type[Any], ...] = (Uuid, String, DateTime, Date)


def _coerce_user_field(model: type[Any], key: str, value: Any) -> Any:
    """Coerce one caller-supplied value to what its column needs before it is
    compared.

    A query string has no UUID, datetime or date type, so a typed column's
    filter arrives as text. SQLAlchemy's bind processors then raise at execute
    rather than coercing, which surfaces to the caller as a 500 — "the server is
    broken" — for what is plainly bad input. Convert here instead, and 400 on
    something unparseable: the same "bad input is a 400" contract the rest of
    this layer follows. ``None`` and already-native values pass straight
    through; column types outside the conversion set are untouched, so a
    ``String`` table behaves exactly as before.

    Deliberately scoped to the **filter** path for now. The create/update body
    path has the same shape of problem and does not use this yet; an instance
    that has diverged (tabsii-platform) already applies it to both, and bringing
    the body path upstream is its own change with its own tests rather than a
    silent rider on this one.
    """
    column = model.__table__.columns.get(key)
    if column is None or value is None or not isinstance(value, str):
        return value
    if isinstance(column.type, Uuid):
        try:
            return UUID(value)
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail=f"{key} is not a valid UUID",
            ) from exc
    if isinstance(column.type, DateTime):
        try:
            return datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail=f"{key} is not a valid datetime",
            ) from exc
    if isinstance(column.type, Date):
        try:
            return date.fromisoformat(value)
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail=f"{key} is not a valid date",
            ) from exc
    return value


# Query-parameter names the pagination mechanism owns (biffo-template#1016).
# Excluded from `filterable_columns` below so a model can never declare a
# column that collides with them — without this, a table with a genuine
# `limit` or `offset` column would have no way to ask this layer to filter on
# it, because the pagination reader would always intercept the parameter
# first. Also read by `make_list_handler` to strip these two names out of the
# raw query string before it reaches `apply_list_filters`, so they are never
# mistaken for an unrecognised filter and 400'd.
RESERVED_PAGINATION_PARAMS: frozenset[str] = frozenset({"limit", "offset"})

# Defaults and bound for the `list` route's `limit`/`offset` pagination
# (biffo-template#1016). Matches the shape already in use for `agent_runs.
# list_runs` and its admin routers (`Query(50, ge=1, le=200)`) rather than
# inventing a new convention for generic CRUD specifically.
DEFAULT_LIST_LIMIT = 50
MAX_LIST_LIMIT = 200


def filterable_columns(model: type[Any]) -> frozenset[str]:
    """Query-parameter names a generic list route will honour as equality
    filters on ``model`` — derived from the model's own columns, never a
    hardcoded list.

    The rule: **every user column whose type can be compared against a raw
    query-string value** (``_FILTERABLE_TYPES``). ``user_columns_from_model``
    supplies the "user column" half, so the auto-managed columns and the
    ``deleted_at`` tombstone are excluded here for the same reasons they are
    excluded from the write path — ``tenant_id`` in particular is never a
    caller's to choose, it comes from the tenant-context dependency (ADR-0001),
    and it ends in ``_id`` so it has to be excluded deliberately. ``limit`` and
    ``offset`` (``RESERVED_PAGINATION_PARAMS``) are excluded for the same
    reason: they are never available as filters, because the pagination reader
    in ``make_list_handler`` claims them first.

    ## Why column type rather than declared foreign keys

    Foreign-key metadata would be the more direct signal for *scope* columns,
    and it is not usable — for reasons that are properties of how these tables
    come to exist, not an oversight anyone can fix later:

    * A **plugin** table is built from a manifest, and ``ColumnDefinition`` has
      no way to declare a ``ForeignKey`` at all (``models/plugin_table.py``), so
      a dynamically-built model never carries one.
    * An **instance's** DDL-imported tables keep their real constraints in SQL
      rather than in the mapped model: ``tabsii-platform``'s entire
      ``api/models`` package declares zero SQLAlchemy foreign keys — measured,
      not assumed.
    * The one place a **core** model does declare one — ``User.organization_id``
      — belongs to a table that deliberately stays off the generic CRUD layer
      (ADR-0004 §1), so it is not a counter-example this rule ever sees.

    Deriving the allowed set from ``column.foreign_keys`` would therefore yield
    an empty set on every table this handler serves and quietly filter nothing:
    the estate's standard failure shape, a check that passes because it cannot
    see its input.

    ## Why not only ``_id`` columns

    Scope is carried by foreign keys, so an ``_id`` suffix names most of what
    matters, and an earlier draft of this rule allowed only that. The type rule
    is wider on purpose: hand-written list routes exist in instances *solely*
    because this layer could not filter, and retiring them onto generic CRUD
    needs ``status`` as much as it needs ``brand_id``. Honouring every filter
    this layer can honour correctly is what eventually removes the "do not
    simplify this back to generic CRUD" warnings rather than restating them.

    A column outside the set is **rejected**, naming itself, rather than
    silently ignored — see ``apply_list_filters``. Widening later means adding a
    type to ``_FILTERABLE_TYPES`` plus its coercion in ``_coerce_user_field``;
    nothing else reads this set.
    """
    user_columns = user_columns_from_model(model)
    return frozenset(
        column.name
        for column in model.__table__.columns
        if column.name in user_columns
        and column.name not in RESERVED_PAGINATION_PARAMS
        and isinstance(column.type, _FILTERABLE_TYPES)
    )


def apply_list_filters(
    model: type[Any],
    query: Any,
    query_params: Sequence[tuple[str, str]],
    *,
    filterable: frozenset[str] | None = None,
) -> Any:
    """AND the caller's equality filters onto an already-scoped list ``query``,
    rejecting anything this layer will not honour.

    ``query`` arrives already carrying whatever scoping the route enforces —
    tenant for the generic list route, tenant *and* owner for the owner-scoped
    one (``owner_data_handlers``). This function only ever narrows it further,
    so no query parameter can widen a result beyond what the caller was already
    entitled to; the scoping predicates are not this function's to relax.

    ``query_params`` is the raw ``(name, value)`` sequence — Starlette's
    ``request.query_params.multi_items()`` — deliberately not a dict, so a
    parameter repeated in the query string is *visible* here rather than
    silently collapsed to its last occurrence.

    Three ways a caller is told "no", all of them 400 and all of them naming the
    parameter at fault:

    * a parameter this route cannot filter on (``filterable``);
    * the same parameter more than once — last-wins would be a silent choice
      between two things the caller asked for, which is the defect, not the fix;
    * a value that is not valid for its column, e.g. a non-UUID for a ``Uuid``
      column (``_coerce_user_field``), which would otherwise reach the driver
      and surface as a 500.

    **Why loud rejection is the point.** Both list surfaces used to drop what
    they could not honour on the floor: the generic one took no query parameters
    at all (tabsii-crm#239) and the owner-scoped one had an ``if key in
    user_columns`` with no ``else`` (tabsii-platform#665). Either way the filter
    was accepted by FastAPI, discarded, and answered with a 200 — a caller could
    not tell that ``?brand_id=X`` had narrowed nothing. Scoping was never
    bypassed (it still is not; this only ever ANDs conditions on), so the answer
    was authorised — it was simply not the answer that was asked for. Converting
    a silent wrong answer into a visible error is the whole objective, and it is
    why an unrecognised parameter is a 400 rather than a shrug.

    This is a pure query builder with no session access, so it is testable
    without a database and, in an instance, executable on an RLS-bound
    connection to observe the narrowing under live policies.
    """
    if filterable is None:
        filterable = filterable_columns(model)

    names = [name for name, _ in query_params]

    unknown = sorted({name for name in names if name not in filterable})
    if unknown:
        supported = (
            f"This endpoint filters on: {', '.join(sorted(filterable))}."
            if filterable
            else "This endpoint accepts no filters."
        )
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"Unsupported query parameter(s): {', '.join(unknown)}. {supported}",
        )

    repeated = sorted({name for name in names if names.count(name) > 1})
    if repeated:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=(
                f"Query parameter(s) given more than once: {', '.join(repeated)}. "
                "Provide each filter at most once."
            ),
        )

    for name, value in query_params:
        query = query.where(getattr(model, name) == _coerce_user_field(model, name, value))
    return query


def build_list_query(
    model: type[Any],
    tenant_id: Any,
    query_params: Sequence[tuple[str, str]],
    *,
    filterable: frozenset[str] | None = None,
) -> Any:
    """The SELECT behind the generic list route: tenant-scoped, tombstone-free,
    and narrowed by whichever filters the caller asked for.

    Only the base query is this function's own; every rejection and coercion
    rule lives in ``apply_list_filters``, which the owner-scoped list route
    shares. Two list handlers deciding independently what an unknown parameter
    is worth is exactly the drift that had ``_extract_detail`` written twice
    (biffo-template#1108).
    """
    return apply_list_filters(
        model,
        visible_rows(model, select(model).where(model.tenant_id == tenant_id)),
        query_params,
        filterable=filterable,
    )


# Default for the list handler's ``request`` parameter, so the handler stays
# callable as a plain coroutine — several tests exercise it that way, and a
# direct call has no query string to read.
#
# Spelled as a cast rather than ``Request | None`` because FastAPI recognises the
# parameter by its **annotation**: a plain ``Request`` is injected from the ASGI
# scope, while ``Request | None`` is a Union it does not special-case and instead
# tries to build a Pydantic field from, which raises at import time. The default
# is invisible over HTTP — FastAPI always supplies the real request — so the
# ``None`` branch is reachable only from an in-process call.
#
# "No request" therefore means "no query string", which resolves to no filters:
# the tenant-scoped result the route returned before filtering existed. That is
# the widest answer this handler has ever given and it is still tenant-bounded,
# so the fallback cannot widen scope — it only declines to narrow.
_NO_REQUEST: Request = cast(Request, None)


def _validate_pagination(limit: int, offset: int) -> None:
    """400, naming the parameter, for a ``limit``/``offset`` outside its bound
    — the same "bad input is a 400" contract ``apply_list_filters`` and
    ``_coerce_user_field`` already follow for the filter half of this route,
    kept here rather than expressed as FastAPI ``Query(ge=..., le=...)``
    constraints because ``make_list_handler``'s handler is also called
    directly in tests, bypassing FastAPI's request parsing entirely (see
    ``test_crud_soft_delete.py``) — a ``Query`` object used as a plain default
    is never resolved to an ``int`` on that path, so validation has to live in
    the handler body rather than in the parameter declaration.
    """
    if limit < 1 or limit > MAX_LIST_LIMIT:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"limit must be between 1 and {MAX_LIST_LIMIT}",
        )
    if offset < 0:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="offset must be >= 0",
        )


#: A FastAPI dependency yielding the tenant_id a handler is scoped to. It is also
#: what authenticates the caller inside the handler, so a router serving a
#: different caller shape (``plugin_service_router``) supplies its own.
TenantDependency = Callable[..., Any]


def make_list_handler(
    model: type[Any], *, tenant_dependency: TenantDependency = require_plugin_tenant_context
) -> Callable[..., Awaitable[Any]]:
    # Resolved once per route at build time — the model's columns cannot change
    # between requests, and this is what the 400 message quotes back.
    filterable = filterable_columns(model)

    async def handler(
        tenant_id: str = Depends(tenant_dependency),
        db: AsyncSession = Depends(get_db),
        request: Request = _NO_REQUEST,
        limit: int = DEFAULT_LIST_LIMIT,
        offset: int = 0,
    ) -> list[dict[str, Any]]:
        _validate_pagination(limit, offset)
        params = (
            [
                (name, value)
                for name, value in request.query_params.multi_items()
                if name not in RESERVED_PAGINATION_PARAMS
            ]
            if request is not None
            else []
        )
        query = build_list_query(model, tenant_id, params, filterable=filterable)
        query = query.order_by(model.created_at.desc(), model.id.desc())
        query = query.limit(limit).offset(offset)
        result = await db.execute(query)
        return [serialize(row) for row in result.scalars().all()]

    return handler


def make_read_handler(model: type[Any]) -> Callable[..., Awaitable[Any]]:
    async def handler(
        id: str,
        tenant_id: str = Depends(require_plugin_tenant_context),
        db: AsyncSession = Depends(get_db),
    ) -> dict[str, Any]:
        query = visible_rows(
            model, select(model).where(model.id == id, model.tenant_id == tenant_id)
        )
        result = await db.execute(query)
        row = result.scalar_one_or_none()
        if row is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Not found")
        return serialize(row)

    return handler


async def _run_created_hook(model: type[Any], db: AsyncSession, row: Any, tenant_id: Any) -> None:
    """Give a model a say in what its creation *means*, beyond the row.

    The `<table>.created` event this layer emits is a faithful record of a row
    appearing, and for most tables that is the whole story. For some it is not:
    a row of foreign keys can be a genuine business moment whose useful payload
    needs a lookup the CRUD layer has no business doing — tabsii's
    `user_role_assignments` row means "someone was granted access to this
    brand", and an automation that reacts to it wants the person's email, which
    the row does not carry.

    A model opts in with an async `__on_created__(db, row, tenant_id)`. It runs
    **after** the generic event, on the same session, so anything it emits is
    buffered and published by the same post-commit path (ADR-0002) and is
    dropped with the row if the transaction rolls back.

    The alternative was a bespoke create route per such table, which would mean
    reimplementing tenant injection and the RLS `WITH CHECK` this handler
    already gets right — duplicating a write path to add an event to it is a bad
    trade on any table, and a worse one on a grant.
    """
    hook = getattr(model, "__on_created__", None)
    if hook is None:
        return
    await hook(db, row, tenant_id)


def make_create_handler(
    model: type[Any],
    user_columns: frozenset[str],
    *,
    tenant_dependency: TenantDependency = require_plugin_tenant_context,
) -> Callable[..., Awaitable[Any]]:
    async def handler(
        payload: dict[str, Any] = Body(default_factory=dict),
        tenant_id: str = Depends(tenant_dependency),
        db: AsyncSession = Depends(get_db),
    ) -> dict[str, Any]:
        _reject_forbidden_fields(payload, model)
        _reject_unwritable_fields(payload, user_columns)
        row = model(tenant_id=tenant_id, **payload)
        db.add(row)
        try:
            await db.flush()
        except IntegrityError as exc:
            raise _integrity_error_response(exc, model=model, operation="create") from exc
        except DBAPIError as exc:
            if _is_scope_inconsistency(exc):
                raise HTTPException(
                    status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
                    detail=_scope_inconsistency_detail(exc),
                ) from exc
            if _is_permission_denied(exc):
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="You do not have permission to perform this action",
                ) from exc
            raise
        await db.refresh(row)
        _emit_crud_event(db, model, "created", tenant_id, row=row)
        await _run_created_hook(model, db, row, tenant_id)
        return serialize(row)

    return handler


def make_update_handler(
    model: type[Any],
    user_columns: frozenset[str],
    *,
    tenant_dependency: TenantDependency = require_plugin_tenant_context,
) -> Callable[..., Awaitable[Any]]:
    async def handler(
        id: str,
        payload: dict[str, Any] = Body(default_factory=dict),
        tenant_id: str = Depends(tenant_dependency),
        db: AsyncSession = Depends(get_db),
    ) -> dict[str, Any]:
        _reject_forbidden_fields(payload, model)
        _reject_unwritable_fields(payload, user_columns)
        # A tombstoned row is invisible to read, so it must be invisible to
        # update too — otherwise a caller who cannot see a row can still write
        # to it, and the 404 read becomes a lie rather than a boundary.
        query = visible_rows(
            model, select(model).where(model.id == id, model.tenant_id == tenant_id)
        )
        result = await db.execute(query)
        row = result.scalar_one_or_none()
        if row is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Not found")
        for key, value in payload.items():
            setattr(row, key, value)
        try:
            await db.flush()
        except IntegrityError as exc:
            raise _integrity_error_response(exc, model=model, operation="update") from exc
        except DBAPIError as exc:
            if _is_scope_inconsistency(exc):
                raise HTTPException(
                    status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
                    detail=_scope_inconsistency_detail(exc),
                ) from exc
            if _is_permission_denied(exc):
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="You do not have permission to perform this action",
                ) from exc
            raise
        await db.refresh(row)
        _emit_crud_event(db, model, "updated", tenant_id, row=row)
        return serialize(row)

    return handler


def make_delete_handler(model: type[Any]) -> Callable[..., Awaitable[Any]]:
    async def handler(
        id: str,
        tenant_id: str = Depends(require_plugin_tenant_context),
        db: AsyncSession = Depends(get_db),
    ) -> dict[str, Any]:
        query = visible_rows(
            model, select(model).where(model.id == id, model.tenant_id == tenant_id)
        )
        result = await db.execute(query)
        row = result.scalar_one_or_none()
        if row is None:
            # Includes an already-tombstoned row: deleting one twice is a 404,
            # not a second `<table>.deleted` event for the same row.
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Not found")
        exclude = frozenset(getattr(model, "__event_exclude__", ()) or ())
        tombstone = soft_delete_attr(model)
        if tombstone is None:
            # Capture the row for the event before it's deleted/expired.
            deleted_payload = _event_payload(row, exclude)
            await db.delete(row)
            try:
                await db.flush()
            except IntegrityError as exc:
                raise _integrity_error_response(exc, model=model, operation="delete") from exc
            except DBAPIError as exc:
                if _is_scope_inconsistency(exc):
                    raise HTTPException(
                        status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
                        detail=_scope_inconsistency_detail(exc),
                    ) from exc
                if _is_permission_denied(exc):
                    raise HTTPException(
                        status_code=status.HTTP_403_FORBIDDEN,
                        detail="You do not have permission to perform this action",
                    ) from exc
                raise
        else:
            # A model carrying deleted_at is tombstoned, never destroyed, and
            # the event carries the tombstoned row — deleted_at included, so a
            # consumer can see when it happened.
            #
            # Note for a table under RLS: this makes the statement an UPDATE,
            # so the table's UPDATE grants and UPDATE policy are what must
            # admit the caller. A DELETE policy alone no longer authorises the
            # generic delete on such a table.
            setattr(row, SOFT_DELETE_COLUMN, func.now())
            try:
                await db.flush()
            except IntegrityError as exc:
                # A trigger guarding a SOFT delete refuses it here: the
                # tombstone write is an UPDATE, so the refusal arrives on this
                # flush, not on a DELETE statement (#1349). Before this, delete
                # was the only writer with no `try` at all — create and update
                # both catch IntegrityError — so a caller doing exactly what
                # the schema asked (soft-delete, don't destroy) got a 500
                # telling them the server had broken, when it had correctly
                # declined.
                raise _integrity_error_response(exc, model=model, operation="delete") from exc
            except DBAPIError as exc:
                if _is_scope_inconsistency(exc):
                    raise HTTPException(
                        status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
                        detail=_scope_inconsistency_detail(exc),
                    ) from exc
                if _is_permission_denied(exc):
                    raise HTTPException(
                        status_code=status.HTTP_403_FORBIDDEN,
                        detail="You do not have permission to perform this action",
                    ) from exc
                raise
            await db.refresh(row)
            deleted_payload = _event_payload(row, exclude)
        _emit_crud_event(db, model, "deleted", tenant_id, payload=deleted_payload)
        return {"deleted": True, "id": id}

    return handler


# operation name -> factory building the handler for it. create/update also
# need the user-settable column set; list/read/delete ignore it.
HANDLER_FACTORIES: dict[
    str, Callable[[type[Any], frozenset[str]], Callable[..., Awaitable[Any]]]
] = {
    "list": lambda model, _cols: make_list_handler(model),
    "read": lambda model, _cols: make_read_handler(model),
    "create": make_create_handler,
    "update": make_update_handler,
    "delete": lambda model, _cols: make_delete_handler(model),
}

SUCCESS_STATUS: dict[str, int] = {
    "list": status.HTTP_200_OK,
    "read": status.HTTP_200_OK,
    "create": status.HTTP_201_CREATED,
    "update": status.HTTP_200_OK,
    "delete": status.HTTP_200_OK,
}
