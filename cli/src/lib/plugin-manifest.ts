/**
 * Validation for a plugin's `biffo.plugin.json` manifest.
 *
 * This mirrors — field-for-field — the ground-truth Pydantic models the
 * Core API and biffo-plugin-sdk actually validate against:
 *
 *   - `packages/python-sdk/src/biffo_plugin_sdk/plugin.py`'s
 *     `ColumnDefinition` / `IndexDefinition` / `PermissionRule` /
 *     `TablePermissions` / `TableDefinition` / `RouteDef` / `ToolDeclaration` /
 *     `PluginManifest`
 *   - `services/api/src/api/models/plugin_table.py`'s
 *     `ColumnDefinition` / `IndexDefinition` / `PermissionRule` /
 *     `TablePermissions` / `PluginTableDefinition`
 *   - `services/api/src/api/models/plugin_route.py`'s `RouteDefinition`
 *   - `services/api/src/api/models/plugin_user_surface.py`'s
 *     `UserIngress` / `AdminIngress` / `UserFrontend` (ADR-0018/0021)
 *
 * NOT the older `_skeletons/registry/registry-schema.json` shape, which
 * (as of writing) still requires an `api_routes[].handler` free-form
 * function-name field — that predates issue #19's declarative
 * table/operation CRUD-synthesis design and no longer matches what the
 * Core API (or the SDK) actually parses. The CLI validates against the
 * real, currently-enforced shape so a manifest that passes here is
 * guaranteed to also pass `sync_plugin_migrations()` /
 * `parse_plugin_routes_from_manifest()`, rather than failing at the next
 * db-init after already being committed to the user's repo.
 *
 * This package can't import the Python models directly, so the duplication
 * is unavoidable — same rationale the Python side already documents for why
 * biffo-plugin-sdk duplicates the Core API's models. If any of the three
 * Python sources above change, update this file too.
 *
 * Note: manifest *validation* here stays pure TypeScript/Zod, no Python
 * needed. `biffo plugin install`/`upgrade`/`sync-migrations` as a whole,
 * however, DO require a local Python/`uv` toolchain for the migration
 * *generation* step downstream of this validation (see
 * `adapters/plugin-migrations/index.ts`'s docstring for that trade-off) —
 * this file's validation logic itself has no such requirement.
 */
import { z } from 'zod'

// Mirrors _AUTO_COLUMN_NAMES in plugin_table.py / plugin.py — these columns
// are injected automatically by the Core API (id, tenant_id, created_at,
// updated_at) and must not be redeclared, since doing so could silently
// weaken the tenant-isolation guarantee (ADR-0001).
const RESERVED_COLUMN_NAMES = new Set(['id', 'tenant_id', 'created_at', 'updated_at'])

// Mirrors plugin_table.py's _TYPE_MAP — the only base types the Core API
// actually resolves into SQLAlchemy columns. Anything else silently falls
// back to String there, so this schema rejects it up front instead.
const COLUMN_TYPE_PATTERN = /^(String|Integer|Text|Boolean|Float|DateTime)(\(.*\))?$/

const ColumnDefinitionSchema = z.object({
  name: z.string().refine((n) => !RESERVED_COLUMN_NAMES.has(n), {
    error: (iss) =>
      `Column '${String(iss.input)}' is reserved and added automatically; it must not be declared in the manifest.`,
  }),
  type: z
    .string()
    .regex(
      COLUMN_TYPE_PATTERN,
      "must be one of String, Integer, Text, Boolean, Float, DateTime (e.g. 'String(255)')",
    ),
  primary_key: z.boolean().default(false),
  nullable: z.boolean().default(false),
  index: z.boolean().default(false),
  default: z.string().optional(),
  description: z.string().default(''),
})

const IndexDefinitionSchema = z.object({
  name: z.string(),
  columns: z.array(z.string()).min(1),
  unique: z.boolean().default(false),
})

// Mirrors plugin_table.py's PermissionRule (ADR-0004). Default-deny: an
// operation is invisible to the generic CRUD layer unless `allowed` is
// explicitly true. `required_role` is an any-of allow-list matched against the
// caller's roles; an empty list means any authenticated caller. `.strict()`
// mirrors the Pydantic `extra="forbid"` so a typo'd key (e.g. `role` for
// `required_role`) fails loudly rather than being silently ignored on a
// security surface.
//
// `permission_code` is ADR-0004's second axis (#889/#896): a DB-held
// permission code rather than a Cognito group, resolved per request through
// the ADR-0012 identity seam. Core already enforced it (`dependencies.py`'s
// `require_crud_permission` ANDs it with `required_role`) and Core's own
// PermissionRule already carried it — a plugin manifest was the one place
// that could not declare it, which was the entirety of #1606 ("a plugin
// manifest cannot express a read narrower than 'any authenticated caller'").
// Empty by default: every manifest in the estate already omits this key, and
// an empty string leaves `required_role`-only authorization byte-for-byte
// unchanged. `allowed_principals` (ADR-0014 §7) stays unmirrored — see the
// exception documented in plugin_table.py's module docstring, which this
// schema's `.strict()` enforces by simply having no such key to accept.
const PermissionRuleSchema = z
  .object({
    allowed: z.boolean().default(false),
    required_role: z.array(z.string()).default([]),
    permission_code: z.string().default(''),
  })
  .strict()

// Mirrors plugin_table.py's TablePermissions (ADR-0004). Every operation
// defaults to a fully-denied rule, so a table with no permissions block — or
// one that omits an operation — is invisible to the generic CRUD layer for
// that operation. `.strict()` mirrors `extra="forbid"` so an unknown operation
// key (e.g. `delet`) is a hard error rather than a silently-denied operation.
const TablePermissionsSchema = z
  .object({
    list: PermissionRuleSchema.prefault({}),
    read: PermissionRuleSchema.prefault({}),
    create: PermissionRuleSchema.prefault({}),
    update: PermissionRuleSchema.prefault({}),
    delete: PermissionRuleSchema.prefault({}),
  })
  .strict()

const TableDefinitionSchema = z
  .object({
    name: z.string().regex(/^[a-z][a-z0-9_]*$/, 'table name must be snake_case, e.g. rbac_roles'),
    columns: z.array(ColumnDefinitionSchema).default([]),
    indexes: z.array(IndexDefinitionSchema).default([]),
    permissions: TablePermissionsSchema.prefault({}),
  })
  .superRefine((table, ctx) => {
    const colCounts = new Map<string, number>()
    for (const c of table.columns) colCounts.set(c.name, (colCounts.get(c.name) ?? 0) + 1)
    for (const [name, count] of colCounts) {
      if (count > 1) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          message: `Duplicate column name '${name}' in table '${table.name}'`,
        })
      }
    }

    const idxCounts = new Map<string, number>()
    for (const i of table.indexes) idxCounts.set(i.name, (idxCounts.get(i.name) ?? 0) + 1)
    for (const [name, count] of idxCounts) {
      if (count > 1) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          message: `Duplicate index name '${name}' in table '${table.name}'`,
        })
      }
    }

    // Mirrors plugin_table.py's PluginTableDefinition: _ensure_auto_columns
    // merges the four auto-injected columns (id, tenant_id, created_at,
    // updated_at) into `columns` *before* _validate_uniqueness checks index
    // references, so indexing on e.g. tenant_id (a common tenant-scoped
    // uniqueness pattern — e.g. a plugin table's idx_<table>_tenant_name in its
    // biffo.plugin.json) is valid there. This must accept the
    // same auto-column names as valid index targets, or a manifest the real
    // Core API happily accepts gets rejected here first.
    const validColumns = new Set([...table.columns.map((c) => c.name), ...RESERVED_COLUMN_NAMES])
    for (const idx of table.indexes) {
      for (const col of idx.columns) {
        if (!validColumns.has(col)) {
          ctx.addIssue({
            code: z.ZodIssueCode.custom,
            message: `Index '${idx.name}' on table '${table.name}' references unknown column '${col}'`,
          })
        }
      }
    }
  })

// Mirrors _OPERATION_METHODS / _SINGLE_ROW_OPERATIONS in plugin_route.py.
const OPERATION_METHODS: Record<string, ReadonlySet<string>> = {
  list: new Set(['GET']),
  read: new Set(['GET']),
  create: new Set(['POST']),
  update: new Set(['PUT', 'PATCH']),
  delete: new Set(['DELETE']),
}
const SINGLE_ROW_OPERATIONS = new Set(['read', 'update', 'delete'])

const RouteDefSchema = z
  .object({
    method: z.enum(['GET', 'POST', 'PUT', 'PATCH', 'DELETE']),
    path: z.string().startsWith('/', "path must start with '/'"),
    table: z.string(),
    operation: z.enum(['list', 'read', 'create', 'update', 'delete']),
    description: z.string().default(''),
  })
  .superRefine((route, ctx) => {
    const allowed = OPERATION_METHODS[route.operation]
    if (allowed && !allowed.has(route.method)) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        message: `operation '${route.operation}' requires method in [${[...allowed].sort().join(', ')}], got '${route.method}'`,
      })
    }

    const hasId = route.path.includes('{id}')
    const needsId = SINGLE_ROW_OPERATIONS.has(route.operation)
    if (needsId && !hasId) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        message: `operation '${route.operation}' addresses a single row and requires an '{id}' path parameter: ${route.path}`,
      })
    }
    if (!needsId && hasId) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        message: `operation '${route.operation}' is collection-level and must not have an '{id}' path parameter: ${route.path}`,
      })
    }
  })

// Mirrors plugin_user_surface.py (ADR-0018). Both are authenticated security
// surfaces, so `.strict()` mirrors their `extra="forbid"`. Parsed (not dropped
// as unknown keys) so `biffo plugin install` can recognise a user-facing plugin
// and surface the two-apply register + frontend-sync flow it needs.
const REL_DIR = /^[\w][\w./-]*$/
// Mirrors biffo_plugin_sdk.plugin.SETTING_REF_PREFIX / parse_setting_ref.
export const SETTING_REF_PREFIX = 'setting:'
export function parseSettingRef(value: string): string | null {
  return value.startsWith(SETTING_REF_PREFIX) ? value.slice(SETTING_REF_PREFIX.length).trim() : null
}
const NON_EMPTY_GROUP = 'required_group must be a non-empty Cognito group name.'

// Mirrors plugin_user_surface.py's UserIngress (ADR-0021): `app` names the ASGI app
// the shared plugin host mounts at /api/v1/plugins/<name>/*; the host provides the
// Lambda entry and enforces required_group. No per-plugin handler/infrastructure.
const APP_REF = /^[a-zA-Z_]\w*(\.[a-zA-Z_]\w*)*:[a-zA-Z_]\w*$/
// required_group here is a DEFAULT — an instance can override it without a
// manifest change via BIFFO_PLUGIN_<PLUGIN>_USER_INGRESS_REQUIRED_GROUP,
// resolved at discovery time (services/_plugin-host/src/plugin_host/discover.py's
// _resolve_required_group, biffo-template#1517 Option B). Deliberately an
// override, not a required reference into this manifest's own `config:` (the
// shape chat_agents[].required_group uses below) — every already-shipped
// plugin manifest bakes a literal group name in here, and requiring a
// matching `config` declaration would break all of them at once.
const UserIngressSchema = z
  .object({
    required_group: z.string().min(1, NON_EMPTY_GROUP),
    app: z
      .string()
      .regex(APP_REF, "must be an ASGI app reference '<module>:<attr>', e.g. 'ideation.app:app'"),
  })
  .strict()

// Mirrors plugin_user_surface.py's AdminIngress (same schema as UserIngress; `app`
// mounts at /api/v1/plugins/<name>/admin/* instead). Until biffo-template#1517 this
// field was invisible to the CLI entirely (`grep -rn "admin_ingress" cli/src`
// returned zero non-test hits) — the top-level schema below had no `.strict()`, so
// an unknown `admin_ingress` key parsed fine and was silently stripped, and
// `biffo plugin install` had no way to see the surface it was vendoring.
const AdminIngressSchema = z
  .object({
    required_group: z.string().min(1, NON_EMPTY_GROUP),
    app: z
      .string()
      .regex(APP_REF, "must be an ASGI app reference '<module>:<attr>', e.g. 'ideation.admin:app'"),
  })
  .strict()

const UserFrontendSchema = z
  .object({
    dir: z
      .string()
      .regex(
        REL_DIR,
        'must be a repo-relative path with no leading slash or traversal, e.g. web/dist',
      ),
    required_group: z.string().min(1, NON_EMPTY_GROUP),
  })
  .strict()

// A tool a plugin's runtime exposes to an agentic worker (ADR-0014 §7). Mirrors
// biffo_plugin_sdk.plugin.ToolDeclaration field-for-field — pure declaration
// (name/description/parameters), never the executor or availability predicate
// (those stay in the plugin's own Python and are never on the wire). NOT
// `.strict()`: ToolDeclaration carries no `model_config = ConfigDict(extra=
// "forbid")` on the Python side, so an unknown key there is silently ignored,
// not rejected — this mirrors that permissiveness rather than tightening it.
//
// Note what this schema does NOT yet do: no Core-side code reads a
// general (non-agent-runtime) plugin's declared `tools` to populate anything —
// see the docstring correction on `ToolDeclaration` in plugin.py. Parsing it
// here closes the *silent-strip* landmine (a manifest declaring `tools` used to
// validate fine and lose the field with no error); it does not, by itself, wire
// the field up to any Core behaviour.
const ToolDeclarationSchema = z.object({
  name: z.string(),
  description: z.string(),
  parameters: z.record(z.string(), z.unknown()).prefault({}),
})

// A plugin's tenant-scoped baseline-row seed (ADR-0005 DDL import,
// biffo-template#1554). `dir` reuses UserFrontendSchema's REL_DIR pattern — a
// repo-relative path, no leading slash or traversal. Mirrors
// packages/python-sdk/src/biffo_plugin_sdk/plugin.py's `SeedDeclaration` and
// _skeletons/registry/registry-schema.json's `seed` (both copies — see that
// file's own note on why the two skeleton copies must stay identical).
const SeedDeclarationSchema = z
  .object({
    dir: z
      .string()
      .regex(
        REL_DIR,
        'must be a plugin-relative path with no leading slash or traversal, e.g. db/seed',
      ),
    baseline_tables: z.array(z.string()).default([]),
  })
  .strict()

// A buffered chat agent the plugin registers with Core (ADR-0017 seam #1). The
// system_prompt is the install-vetted instruction channel (ADR-0016 §1) — never
// request-supplied. `.strict()` mirrors the SDK/Core models' extra="forbid".
//
// `required_group` is a REFERENCE, not a value (biffo-template#1517) — mirrors
// biffo_plugin_sdk.plugin.ChatAgentDeclaration's docstring. It must name a
// `config` declaration (below) of `kind: "setting"` on this same manifest,
// never a literal Cognito group name baked in directly (the same defect
// UserIngress/AdminIngress's required_group has, one layer up — marketing#46).
// Cross-checked in PluginManifestSchema's superRefine, since it needs the
// sibling `config` array to validate against.
const ChatAgentDeclarationSchema = z
  .object({
    key: z.string().regex(/^[a-z][a-z0-9-]*$/, 'must be a lowercase kebab-case slug'),
    agent_name: z.string().optional(),
    system_prompt: z.string().min(1),
    model: z.string().min(1),
    required_group: z.string().min(1),
    max_history_messages: z.number().int().positive().default(40),
    max_output_tokens: z.number().int().positive().default(1024),
    timeout_seconds: z.number().positive().default(20),
  })
  .strict()

// A named need this plugin's manifest declares that the INSTANCE must supply
// (biffo-template#1517) — never a value, only the shape of one. Mirrors
// biffo_plugin_sdk.plugin.ConfigDeclaration field-for-field; see that class's
// docstring for the full mechanism (the `<NAME>_PARAMETER` SSM convention,
// the install-time fail-closed gate, the per-plugin-scoped env var names this
// schema's sibling `pluginConfigEnvNames()` in plugin-config-resolution.ts
// computes from `name`).
const ConfigDeclarationSchema = z
  .object({
    name: z.string().regex(/^[a-z][a-z0-9_]*$/, 'must be snake_case, e.g. image_provider_api_key'),
    kind: z.enum(['secret', 'setting']),
    required: z.boolean().default(true),
    description: z
      .string()
      .min(1, 'description is required so an installer knows what this need is for'),
  })
  .strict()

// Mirrors biffo_plugin_sdk.plugin.ReconcileDeclaration: where the fleet reads the
// plugin's reconcile status from.
const ReconcileDeclarationSchema = z
  .object({
    status_url: z
      .string()
      .regex(
        /^https?:\/\/[^\s]+$/,
        'must be an absolute URL, e.g. https://example.com/api/v1/plugins/<name>/reconcile-status',
      ),
  })
  .strict()

export const PluginManifestSchema = z
  .object({
    name: z.string().regex(/^[a-z][a-z0-9-]*$/, 'must be a lowercase kebab-case slug'),
    version: z.string().regex(/^\d+\.\d+\.\d+$/, 'must be a full semver, e.g. 1.2.3'),
    description: z.string().default(''),
    author: z.string().default('Biffo Team'),
    tags: z.array(z.string()).default([]),
    tables: z.array(TableDefinitionSchema).default([]),
    api_routes: z.array(RouteDefSchema).default([]),
    // Events the plugin reacts to. Parsed (rather than dropped as an unknown
    // key) so `biffo plugin install` can warn when a plugin declares
    // subscriptions but ships no terraform/ to route them — see #194 and
    // lib/plugin-terraform-guard.ts. Kept loose deliberately: the authoritative
    // schema is the registry's, and this consumer only needs to count them.
    event_subscriptions: z
      .array(z.object({ source: z.string(), detail_type: z.string() }).passthrough())
      .default([]),
    required_core_version: z.string().default('>=0.0.0'),
    // ADR-0018/0021 user-facing and admin-facing surfaces. Optional: a plugin
    // without them is an ordinary (data/event/CRUD) plugin.
    user_ingress: UserIngressSchema.optional(),
    admin_ingress: AdminIngressSchema.optional(),
    user_frontend: UserFrontendSchema.optional(),
    // Tools the plugin's runtime exposes to an agentic worker (ADR-0014 §7,
    // #569). Default empty — an ordinary plugin declares none. Parsing this
    // (rather than leaving it to fall through the non-`.strict()` top-level
    // object and get silently dropped) is the fix for the parity gap: before
    // this, a manifest declaring `tools` validated with no error and lost the
    // field entirely.
    tools: z.array(ToolDeclarationSchema).default([]),
    // Chat agents the plugin registers with Core (ADR-0017). Default empty — an
    // ordinary plugin declares none.
    chat_agents: z.array(ChatAgentDeclarationSchema).default([]),
    // The plugin's tenant-scoped baseline-row seed (ADR-0005, biffo-template#1554).
    // Optional — a plugin with no baseline data omits this entirely, and
    // `biffo plugin install`/`upgrade` vendor nothing for it.
    seed: SeedDeclarationSchema.optional(),
    // The needs this plugin declares the instance must supply (biffo-template#1517)
    // — never values, only name/kind/required/description.
    config: z.array(ConfigDeclarationSchema).default([]),
    // Optional — a plugin that reports no reconcile status omits it.
    reconcile: ReconcileDeclarationSchema.optional(),
  })
  .superRefine((manifest, ctx) => {
    const tableNames = new Set(manifest.tables.map((t) => t.name))
    for (const route of manifest.api_routes) {
      if (!tableNames.has(route.table)) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          message:
            `Route ${route.method} ${route.path} references table '${route.table}', ` +
            `which is not declared in this manifest's 'tables' (${[...tableNames].sort().join(', ') || 'none'})`,
        })
      }
    }

    // A plugin's baseline seed can only promise rows for its OWN tables — it
    // has no business declaring another plugin's or Core's table populated,
    // and the post-deploy check (services/api/src/api/plugin_baseline_check.py)
    // only ever reads a table this same manifest declares.
    if (manifest.seed) {
      for (const table of manifest.seed.baseline_tables) {
        if (!tableNames.has(table)) {
          ctx.addIssue({
            code: z.ZodIssueCode.custom,
            message:
              `seed.baseline_tables references table '${table}', which is not declared ` +
              `in this manifest's 'tables' (${[...tableNames].sort().join(', ') || 'none'})`,
          })
        }
      }
    }

    // config declaration names must be unique — "the config entry named X" has
    // to be unambiguous for both the install-time gate and the host's runtime
    // resolution (biffo-template#1517).
    const configCounts = new Map<string, number>()
    for (const c of manifest.config) configCounts.set(c.name, (configCounts.get(c.name) ?? 0) + 1)
    for (const [name, count] of configCounts) {
      if (count > 1) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          message: `Duplicate config declaration name '${name}'`,
        })
      }
    }

    // chat_agents[].required_group must reference a declared `config` entry of
    // kind: "setting" — mirrors biffo_plugin_sdk.plugin.PluginManifest's own
    // `_validate_config_declarations`. Never a literal Cognito group name
    // (marketing#46's defect, one level up).
    const settingNames = new Set(
      manifest.config.filter((c) => c.kind === 'setting').map((c) => c.name),
    )
    // user_ingress / admin_ingress / user_frontend `required_group` may reference a
    // `kind: "setting"` config entry as `setting:<name>` — mirrors the SDK's
    // `_validate_required_group_references`. A reference to a missing or
    // non-setting entry is rejected; a legacy literal still validates (the SDK
    // validator emits the deprecation warning; the CLI has no warning channel
    // here, so it only guards the reference shape).
    const configKinds = new Map(manifest.config.map((c) => [c.name, c.kind]))
    const surfaces = [
      ['user_ingress', manifest.user_ingress],
      ['admin_ingress', manifest.admin_ingress],
      ['user_frontend', manifest.user_frontend],
    ] as const
    for (const [label, surface] of surfaces) {
      const ref = surface ? parseSettingRef(surface.required_group) : null
      if (ref === null) continue
      const kind = configKinds.get(ref)
      if (kind !== 'setting') {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          message:
            `${label}.required_group '${surface!.required_group}' references config entry ` +
            `'${ref}', which ${kind === undefined ? 'this manifest does not declare' : `is kind '${kind}', not "setting"`}. ` +
            `Declared setting config names: ${[...settingNames].sort().join(', ') || 'none'}`,
        })
      }
    }

    for (const agent of manifest.chat_agents) {
      if (!settingNames.has(agent.required_group)) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          message:
            `chat_agents[key=${agent.key}].required_group '${agent.required_group}' must name ` +
            `a 'config' declaration with kind: "setting" on this same manifest — a literal ` +
            `Cognito group name is no longer accepted here (biffo-template#1517). Declared ` +
            `setting config names: ${[...settingNames].sort().join(', ') || 'none'}`,
        })
      }
    }
  })

export type PluginManifest = z.infer<typeof PluginManifestSchema>

/**
 * Parse and validate a plugin manifest, throwing a descriptive Error on
 * failure rather than a raw ZodError — the CLI surfaces this message
 * directly to the user.
 */
export function validateManifest(raw: unknown): PluginManifest {
  const result = PluginManifestSchema.safeParse(raw)
  if (!result.success) {
    const messages = result.error.issues
      .map((issue) => {
        const path = issue.path.join('.')
        return path ? `${path}: ${issue.message}` : issue.message
      })
      .join('; ')
    throw new Error(messages)
  }
  return result.data
}
