# The shared plugin host (ADR-0021) — ONE Lambda that runs every installed
# user-facing plugin's API, behind the shared API Gateway at /api/v1/plugins/*.
# Template-owned core infrastructure (like plugins.core.tf): it replaces ADR-0018's
# per-plugin Lambda / API Gateway / CloudFront hosting with a single shared runtime.
#
# It holds NO database access (ADR-0002) — it calls Core's /api/v1/internal/*
# over SigV4 (ADR-0009), asserting each plugin's identity (ADR-0021 §1a) — and is
# NOT the Core process (ADR-0013 §3). Its code (host + installed plugins' packages
# + a generated installed-plugins.json) is pushed by the Deploy Application step,
# so Terraform ships a placeholder and ignores the code (the compute module does).
module "plugin_host" {
  source = "../../../modules/cloud/aws/compute"

  project_name  = var.project_name
  environment   = local.environment
  function_name = "plugin-host"
  handler       = "plugin_host.app.handler"
  runtime       = "python3.13"
  memory_size   = 512
  timeout       = 30

  event_bus_name = module.events.event_bus_name

  # The founder gate reads the shared-Cognito config from the environment
  # (SDK CognitoConfig.from_env); no DB credentials are injected (ADR-0002).
  # `plugin_host_environment` first so a core key can never be silently
  # overridden by instance config — a plugin shadowing BIFFO_CORE_API_URL
  # would break every plugin on the host, not just its own.
  environment_variables = merge(var.plugin_host_environment, {
    BIFFO_COGNITO_JWKS_JSON    = data.http.cognito_jwks.response_body
    BIFFO_COGNITO_USER_POOL_ID = module.auth.user_pool_id
    BIFFO_COGNITO_CLIENT_ID    = module.auth.client_id
    BIFFO_COGNITO_REGION       = var.aws_region
    BIFFO_CORE_API_URL         = module.api_gateway.api_endpoint
    BIFFO_PLUGINS_ROOT         = "/var/task/services"
    # Plugin object storage (ADR-0021, #1437) — a core key, not instance
    # config, so it lives in this second merge() argument alongside the
    # others rather than in plugin_host_environment. admin_ingress apps run
    # ON THIS FUNCTION, not the plugin's own Lambda, so without this the host
    # has no bucket to sign against no matter what plugin-storage.core.tf
    # grants its role. Bucket name rather than ARN, matching Core's own copy
    # of this key in main.tf: every boto3 call takes a name, and deriving one
    # from the other in code is a second place to get it wrong.
    BIFFO_PLUGIN_MEDIA_BUCKET = module.storage.plugin_media_bucket_name
  })

  tags = local.tags
}

# The host signs SigV4 calls to Core's IAM-authorized internal routes only
# (ADR-0009), exactly like a first-party plugin's engine role.
data "aws_iam_policy_document" "plugin_host_core_calls" {
  statement {
    sid       = "InvokeCoreInternal"
    effect    = "Allow"
    actions   = ["execute-api:Invoke"]
    resources = ["${module.api_gateway.execution_arn}/*/*/api/v1/internal/*"]
  }
}

resource "aws_iam_role_policy" "plugin_host_core_calls" {
  name   = "core-internal-calls"
  role   = module.plugin_host.role_name
  policy = data.aws_iam_policy_document.plugin_host_core_calls.json
}

# The user-facing plugin ingress: ANY /api/v1/plugins/{proxy+} on the shared API
# Gateway routes to the host. The gateway's Cognito JWT authorizer authenticates
# the founder here (same authorizer as every other route, via the module output);
# the host then enforces each plugin's declared group (ADR-0011) and dispatches to
# its router. This route is more specific than the API's $default route (which
# targets Core), so plugin traffic reaches the host and everything else Core.
#
# Defined here, not in the api-gateway module, so all of the host's wiring lives in
# this one template-owned file and rides `biffo core upgrade` — no instance has to
# edit its user-owned root module to provision the host.
resource "aws_apigatewayv2_integration" "plugin_host" {
  api_id                 = module.api_gateway.api_id
  integration_type       = "AWS_PROXY"
  integration_uri        = module.plugin_host.function_arn
  payload_format_version = "2.0"
  timeout_milliseconds   = 29000
}

resource "aws_apigatewayv2_route" "plugins" {
  api_id             = module.api_gateway.api_id
  route_key          = "ANY /api/v1/plugins/{proxy+}"
  target             = "integrations/${aws_apigatewayv2_integration.plugin_host.id}"
  authorization_type = "JWT"
  authorizer_id      = module.api_gateway.cognito_authorizer_id
}

resource "aws_lambda_permission" "plugin_host_api_gateway" {
  statement_id  = "AllowAPIGatewayInvokePluginHost"
  action        = "lambda:InvokeFunction"
  function_name = module.plugin_host.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${module.api_gateway.execution_arn}/*/*"
}

# admin_ingress's built UI shell (index.html + hashed assets/*) is served from
# INSIDE the same /<name>/admin path space as its gated JSON API — a deliberate
# M2 tradeoff to avoid provisioning per-plugin CloudFront/S3 for a handful of
# trusted admins. A founder-facing user_frontend is served the SAME way, from
# INSIDE /<name>/ui (below) — ADR-0021 §2 (decided 2026-08-16, #558 M2)
# supersedes ADR-0018 §2's per-plugin CloudFront distribution; no plugin
# provisions its own frontend infrastructure any more. But the blanket JWT
# authorizer above covers ALL of /api/v1/plugins/{proxy+}, and a plain browser
# navigation can never attach a custom Authorization header — so without these
# more specific, unauthenticated routes, neither shell's own index.html/JS/CSS
# could ever load, for anyone (biffo-template#627). API Gateway v2 prefers a
# route with more literal path segments over a less specific catch-all
# matching the same prefix, so these win for exactly the shell paths they name
# and leave everything else on the blanket JWT route above. The plugin-host
# Lambda's own logic independently exempts these same paths from its token
# check — mount.py's group_gate is bypassed entirely for /ui (it needs no gate
# at all) and its _is_public_admin_asset exemption covers /admin — so both
# JSON APIs stay fully gated either way.
resource "aws_apigatewayv2_route" "plugin_admin_shell_root" {
  api_id = module.api_gateway.api_id
  # No trailing slash: API Gateway v2 rejects a route_key with an empty final
  # path segment ("Part of the given route key path is empty", confirmed by a
  # real failed apply) -- there is no way to express the trailing-slash form
  # literally. Whether this alone also serves a browser's GET .../admin/
  # (with the slash) needs confirming against the real deployed API.
  route_key          = "GET /api/v1/plugins/{name}/admin"
  target             = "integrations/${aws_apigatewayv2_integration.plugin_host.id}"
  authorization_type = "NONE"
}

resource "aws_apigatewayv2_route" "plugin_admin_shell_assets" {
  api_id             = module.api_gateway.api_id
  route_key          = "GET /api/v1/plugins/{name}/admin/assets/{proxy+}"
  target             = "integrations/${aws_apigatewayv2_integration.plugin_host.id}"
  authorization_type = "NONE"
}

# user_frontend's built UI shell (index.html + hashed assets/*), same shape as
# the admin pair above but for a founder-facing plugin (ADR-0021 §2, #558 M2).
# Mounted by the host itself at /<name>/ui (mount.py), with NO group_gate at
# all — unlike admin_ingress there is no in-Lambda exemption to mirror, since
# the whole mount is public by construction. The {proxy+} route here is
# deliberately broader than the admin pair's (which is scoped to
# admin/assets/{proxy+} only): /ui/{proxy+} must catch EVERY path under /ui/,
# not just /assets/*, because an unknown path there is a client-side SPA route
# that needs the index.html fallback (mount.py's _SpaStaticFiles), not a 404.
resource "aws_apigatewayv2_route" "plugin_ui_shell_root" {
  api_id = module.api_gateway.api_id
  # No trailing slash, for the same reason as plugin_admin_shell_root above:
  # API Gateway v2 rejects a route_key with an empty final path segment
  # (biffo-template#631) — this bare form is the only one expressible.
  route_key          = "GET /api/v1/plugins/{name}/ui"
  target             = "integrations/${aws_apigatewayv2_integration.plugin_host.id}"
  authorization_type = "NONE"
}

resource "aws_apigatewayv2_route" "plugin_ui_shell_assets" {
  api_id             = module.api_gateway.api_id
  route_key          = "GET /api/v1/plugins/{name}/ui/{proxy+}"
  target             = "integrations/${aws_apigatewayv2_integration.plugin_host.id}"
  authorization_type = "NONE"
}

# A plugin's reconcile status (manifest `reconcile`), read by the fleet with no
# user token. The host serves it itself (mount.py) and answers only with the
# vendored plugin commit sha; a plugin that declares no `reconcile` has no such
# route there, so the request falls through to its token-gated app.
resource "aws_apigatewayv2_route" "plugin_reconcile_status" {
  api_id             = module.api_gateway.api_id
  route_key          = "GET /api/v1/plugins/{name}/reconcile-status"
  target             = "integrations/${aws_apigatewayv2_integration.plugin_host.id}"
  authorization_type = "NONE"
}

variable "plugin_host_environment" {
  description = <<-EOT
    Extra environment variables for the shared plugin host (ADR-0021).

    The host runs every installed plugin's `user_ingress`/`admin_ingress` app,
    and a plugin that needs configuration — a provider credential, an endpoint,
    a feature switch — has nowhere else to be told about it. Its own Terraform
    module configures the plugin's OWN Lambda, which is a DIFFERENT function
    that those apps do not run on. Without this, a plugin can declare that it
    needs a value and no instance can supply one.

    Secrets belong here by PARAMETER NAME, never by value: pass
    `<PLUGIN>_..._PARAMETER = "/project/env/plugin/thing"` and grant the host's
    role `ssm:GetParameter` on that exact path. Putting a secret's value in a
    Lambda environment variable puts it in every `get-function-configuration`
    response and in Terraform state.

    Two limits worth knowing. This map is FLAT and the host is SHARED, so names
    are first-come-first-served across plugins and any plugin's code can read
    any other's values — prefix per plugin, and do not put one tenant's secret
    here expecting isolation. And nothing checks that a plugin's declared needs
    were actually supplied; an unconfigured plugin still mounts and fails at
    request time. Making the declaration machine-checked at install, and scoping
    resolution per plugin, is tracked in #1517.
  EOT
  type        = map(string)
  default     = {}
}
