"""
Session and authorization helpers for the admin console.

The console never verifies the gateway JWT's signature itself -- it doesn't
have (and shouldn't have) the gateway's session.jwt_secret. Trust boundary:
the gateway is the only party that verifies the signature, on every admin
API call the console makes with the token attached. Here we only decode the
unverified payload to read `groups`/`email`/`sub` for *display* and for
gating which pages the console shows -- a cosmetic, UX-only check. Spend actions
are authorized by the gateway itself via admin.admin_groups. The ECS-backed model
action first asks the gateway to validate the token and role, so a forged/expired
token cannot authorize the AWS mutation.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import secrets
import time
from dataclasses import dataclass
from typing import Any

from fastapi import Request
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.responses import Response

from app.config import settings

# Session dict key name, not a credential -- Bandit's B105 heuristic flags
# any string literal assigned to a "*token*"-named variable regardless of
# whether it holds a value or just a lookup key.
SESSION_KEY_TOKEN = "gateway_token"  # nosec B105
SESSION_KEY_CLAIMS = "gateway_claims"
SESSION_KEY_EXPIRES_AT = "gateway_token_expires_at"
COOKIE_NAME = "claude_gateway_admin_session"
_sessions: dict[str, tuple[float, dict[str, Any]]] = {}


def _signature(session_id: str) -> str:
    return hmac.new(
        settings.session_secret_key.encode("utf-8"),
        session_id.encode("ascii"),
        hashlib.sha256,
    ).hexdigest()


def _decode_cookie(value: str | None) -> str | None:
    if not value or "." not in value:
        return None
    session_id, signature = value.rsplit(".", 1)
    if not hmac.compare_digest(signature, _signature(session_id)):
        return None
    return session_id


class OpaqueSessionMiddleware(BaseHTTPMiddleware):
    """Keep gateway bearer tokens in the admin task, never in browser cookies.

    The browser receives only a random, HMAC-authenticated session identifier.
    This intentionally supports one admin-console task; a restart signs admins
    out. Move the dictionary to a shared encrypted store before scaling out.
    """

    async def dispatch(self, request: Request, call_next) -> Response:
        now = time.time()
        for expired_id, (expires_at, _) in list(_sessions.items()):
            if expires_at <= now:
                _sessions.pop(expired_id, None)

        session_id = _decode_cookie(request.cookies.get(COOKIE_NAME))
        stored = _sessions.get(session_id) if session_id else None
        session: dict[str, Any] = stored[1] if stored and stored[0] > now else {}
        request.scope["session"] = session
        response = await call_next(request)

        if session:
            if not session_id:
                session_id = secrets.token_urlsafe(32)
            expires_at = now + settings.session_ttl_seconds
            _sessions[session_id] = (expires_at, session)
            response.set_cookie(
                COOKIE_NAME,
                f"{session_id}.{_signature(session_id)}",
                max_age=settings.session_ttl_seconds,
                secure=settings.public_url.startswith("https://"),
                httponly=True,
                samesite="lax",
                path="/",
            )
        elif session_id:
            _sessions.pop(session_id, None)
            response.delete_cookie(COOKIE_NAME, path="/")
        return response


def install_session_middleware(app):
    app.add_middleware(OpaqueSessionMiddleware)


def _b64url_decode(segment: str) -> bytes:
    padding = "=" * (-len(segment) % 4)
    return base64.urlsafe_b64decode(segment + padding)


def decode_jwt_payload_unverified(token: str) -> dict[str, Any]:
    """Decode a JWT's payload without verifying the signature. See module docstring
    for why this is safe: it's used only to render the UI, never to authorize an
    action -- every write still round-trips through the gateway, which verifies
    the signature and re-checks admin.admin_groups itself."""
    parts = token.split(".")
    if len(parts) != 3:
        raise ValueError("not a JWT")
    return json.loads(_b64url_decode(parts[1]))


@dataclass
class SignedInAdmin:
    sub: str
    email: str | None
    groups: list[str]
    token: str

    @property
    def is_admin(self) -> bool:
        return settings.admin_role in (self.groups or [])


def get_signed_in_admin(request: Request) -> SignedInAdmin | None:
    token = request.session.get(SESSION_KEY_TOKEN)
    expires_at = request.session.get(SESSION_KEY_EXPIRES_AT)
    if not token or not expires_at or time.time() >= expires_at:
        return None
    claims = request.session.get(SESSION_KEY_CLAIMS, {})
    return SignedInAdmin(
        sub=claims.get("sub", ""),
        email=claims.get("email"),
        groups=claims.get("groups", []),
        token=token,
    )


def store_gateway_token(request: Request, token: str) -> SignedInAdmin:
    claims = decode_jwt_payload_unverified(token)
    exp = claims.get("exp", time.time() + settings.session_ttl_seconds)
    request.session[SESSION_KEY_TOKEN] = token
    request.session[SESSION_KEY_CLAIMS] = claims
    request.session[SESSION_KEY_EXPIRES_AT] = exp
    return SignedInAdmin(
        sub=claims.get("sub", ""),
        email=claims.get("email"),
        groups=claims.get("groups", []),
        token=token,
    )


def clear_session(request: Request) -> None:
    request.session.clear()
