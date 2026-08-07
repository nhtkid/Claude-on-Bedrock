"""
Configuration for the Claude apps gateway admin console.

All values are read from environment variables so the same container image
can be promoted across environments without a rebuild. Secrets are injected
into the standard ECS Fargate task from AWS Secrets Manager.

Auth model: this console does not run a second OIDC client against Entra.
The gateway's own OAuth token endpoint only supports the device-code grant
and refresh tokens (confirmed via GET /.well-known/oauth-authorization-server:
grant_types_supported = ["urn:ietf:params:oauth:grant-type:device_code",
"refresh_token"] -- there is no authorization_code grant, so a standard OIDC
redirect against the gateway is not available). Instead, the console starts
a device authorization against the gateway, shows the admin the verification
link, polls the gateway's token endpoint, and on success holds a
gateway-issued bearer token. The gateway itself checks that token's `groups`
claim against `admin.admin_groups` on every admin API call, so:
  - every admin action audits as oidc:<sub> in the gateway's own audit log
  - this console never holds a static x-api-key admin credential
  - Entra app-role membership is enforced by the gateway,
    not re-implemented here

Model catalog management is an AWS-side operation against one standard ECS
service, so it uses this console's narrowly scoped task role. Immediately before
that AWS write, the console asks the gateway to validate the signed token and
admin role. It also writes an application audit event containing the signed-in
administrator and requested model IDs to CloudWatch Logs.
"""
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="", case_sensitive=False)

    # --- Server ---
    # Must bind all interfaces inside the container -- the container's own
    # network boundary (only the port the internal ALB forwards is
    # reachable at all) is what actually restricts exposure, not the app's
    # own bind address. Binding to 127.0.0.1 here would make the app
    # unreachable from the ALB's health checks too.
    host: str = "0.0.0.0"  # nosec B104
    port: int = 8080
    public_url: str = "http://localhost:8080"

    # --- Session (the browser receives only an opaque session ID; the gateway
    # bearer token remains in the single admin task's memory) ---
    session_secret_key: str
    session_ttl_seconds: int = 8 * 60 * 60  # 8 hours, matches gateway session.ttl_hours

    # --- Claude apps gateway ---
    gateway_base_url: str  # e.g. https://claude-gateway.internal.example.com
    # Poll interval/timeout for the device-authorization flow. The gateway's
    # own device_authorization response includes `interval` and `expires_in`;
    # these are just client-side safety bounds if the gateway ever omits them.
    device_poll_interval_seconds: int = 5
    device_poll_timeout_seconds: int = 600

    # --- Authorization ---
    # Entra app role emitted through the OIDC `roles` claim. The gateway
    # performs the authoritative check on every admin API request; this value
    # only controls which pages the console presents after sign-in.
    admin_role: str = "ClaudeGateway.Admin"

    # --- Model catalog management ---
    # The gateway has no runtime API for changing availableModels. The console
    # therefore registers a new revision of the gateway's standard ECS task
    # definition with only AVAILABLE_MODELS_RAW changed, then updates this one
    # service. The task role is scoped to the named service and gateway roles.
    gateway_cluster: str
    gateway_service: str
    gateway_container_name: str = "gateway"
    model_catalog_json: str
    aws_region: str = "ap-southeast-2"


settings = Settings()
