"""The two steps every edit of an existing ``PluginChatAgent`` row takes.

Two writers edit these rows: the admin API (``routers/admin/plugin_chat_agents``)
and a plugin updating its own rows (``routers/internal_plugin_config``). Both
lock the row first and record its previous values before changing it, so the
history stays a complete timeline whoever made the edit.
"""

from __future__ import annotations

from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from .models.plugin_chat_agent import PluginChatAgent
from .models.plugin_chat_agent_history import PluginChatAgentHistory


async def lock_agent_for_edit(
    db: AsyncSession, *, tenant_id: str, plugin_name: str, agent_key: str
) -> PluginChatAgent | None:
    """The row, active or not, locked until this transaction ends.

    The lock serialises concurrent edits of one row. Without it, two of them
    (a burst of plugin cold starts applying the same change, #924's shape) both
    compute the same next history version and the loser fails on the unique
    constraint. With it, the second waits and then reads the first one's values.
    """
    return await db.scalar(
        select(PluginChatAgent)
        .where(
            PluginChatAgent.tenant_id == tenant_id,
            PluginChatAgent.plugin_name == plugin_name,
            PluginChatAgent.agent_key == agent_key,
        )
        .with_for_update()
    )


async def record_history(db: AsyncSession, row: PluginChatAgent, *, changed_by: str) -> None:
    """Store the row's current values as history. Call *before* mutating it."""
    max_version = await db.scalar(
        select(func.max(PluginChatAgentHistory.version)).where(
            PluginChatAgentHistory.tenant_id == row.tenant_id,
            PluginChatAgentHistory.plugin_chat_agent_id == row.id,
        )
    )
    db.add(
        PluginChatAgentHistory(
            tenant_id=row.tenant_id,
            plugin_chat_agent_id=row.id,
            plugin_name=row.plugin_name,
            agent_key=row.agent_key,
            version=(max_version or 0) + 1,
            agent_name=row.agent_name,
            role=row.role,
            system_prompt=row.system_prompt,
            model=row.model,
            required_group=row.required_group,
            active=row.active,
            max_history_messages=row.max_history_messages,
            max_output_tokens=row.max_output_tokens,
            timeout_seconds=row.timeout_seconds,
            changed_by=changed_by,
        )
    )
