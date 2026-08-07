import json
import os

os.environ.setdefault("SESSION_SECRET_KEY", "test-session-secret")
os.environ.setdefault("GATEWAY_BASE_URL", "https://gateway.internal.example.com")
os.environ.setdefault("GATEWAY_CLUSTER", "test-cluster")
os.environ.setdefault("GATEWAY_SERVICE", "test-service")
os.environ.setdefault("MODEL_CATALOG_JSON", json.dumps([
    {
        "gateway_id": "claude-sonnet-5",
        "label": "Claude Sonnet 5",
        "profile_id": "au.anthropic.claude-sonnet-5",
    }
]))

from fastapi import FastAPI, Request  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from app.auth import COOKIE_NAME, install_session_middleware  # noqa: E402


def test_browser_cookie_is_opaque_and_server_session_round_trips():
    app = FastAPI()
    install_session_middleware(app)

    @app.get("/set")
    async def set_session(request: Request):
        request.session["gateway_token"] = "sensitive-bearer-token"
        return {"ok": True}

    @app.get("/get")
    async def get_session(request: Request):
        return {"token": request.session.get("gateway_token")}

    with TestClient(app, base_url="https://admin.internal.example.com") as client:
        response = client.get("/set")
        cookie_value = client.cookies.get(COOKIE_NAME)
        assert response.status_code == 200
        assert cookie_value
        assert "sensitive-bearer-token" not in cookie_value
        assert client.get("/get").json() == {"token": "sensitive-bearer-token"}
