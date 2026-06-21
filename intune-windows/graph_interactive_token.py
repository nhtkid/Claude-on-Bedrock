#!/usr/bin/env python3
import base64
import hashlib
import http.server
import json
import os
import secrets
import socketserver
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
import webbrowser

TENANT_ID = "00000000-0000-4000-8000-000000000000"
CLIENT_ID = "14d82eec-204b-4c2f-b7e8-296a70dab67e"  # Microsoft Graph PowerShell
PORT = 8400
REDIRECT_URI = f"http://localhost:{PORT}"
SCOPES = [
    "https://graph.microsoft.com/DeviceManagementApps.ReadWrite.All",
    "https://graph.microsoft.com/DeviceManagementConfiguration.ReadWrite.All",
    "https://graph.microsoft.com/DeviceManagementManagedDevices.PrivilegedOperations.All",
    "https://graph.microsoft.com/DeviceManagementScripts.ReadWrite.All",
    "https://graph.microsoft.com/Group.Read.All",
    "offline_access",
    "openid",
    "profile",
]
TOKEN_PATH = "/tmp/intune-graph-token.json"


def b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


state = secrets.token_urlsafe(24)
verifier = b64url(secrets.token_bytes(48))
challenge = b64url(hashlib.sha256(verifier.encode("ascii")).digest())
result = {}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        if parsed.path not in ("", "/"):
            self.send_response(404)
            self.end_headers()
            return
        result.update(qs)
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b"<html><body><h2>Graph sign-in received.</h2><p>You can return to Codex.</p></body></html>")


def build_auth_url():
    params = {
        "client_id": CLIENT_ID,
        "response_type": "code",
        "redirect_uri": REDIRECT_URI,
        "response_mode": "query",
        "scope": " ".join(SCOPES),
        "state": state,
        "prompt": "select_account",
    }
    return f"https://login.microsoftonline.com/{TENANT_ID}/oauth2/v2.0/authorize?{urllib.parse.urlencode(params)}&code_challenge={challenge}&code_challenge_method=S256"


def exchange(code: str):
    data = urllib.parse.urlencode({
        "client_id": CLIENT_ID,
        "grant_type": "authorization_code",
        "code": code,
        "redirect_uri": REDIRECT_URI,
        "scope": " ".join(SCOPES),
        "code_verifier": verifier,
    }).encode("utf-8")
    req = urllib.request.Request(
        f"https://login.microsoftonline.com/{TENANT_ID}/oauth2/v2.0/token",
        data=data,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    with urllib.request.urlopen(req, timeout=30) as response:
        return json.load(response)


def main():
    with socketserver.TCPServer(("127.0.0.1", PORT), Handler) as httpd:
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        auth_url = build_auth_url()
        print(f"Opening Edge for delegated Graph sign-in: {auth_url}", flush=True)
        try:
            subprocess.run(["open", "-a", "Microsoft Edge", auth_url], check=False)
        except Exception:
            webbrowser.open(auth_url)
        deadline = time.time() + 600
        while time.time() < deadline and "code" not in result and "error" not in result:
            time.sleep(0.5)
        httpd.shutdown()
    if "error" in result:
        print(json.dumps(result, indent=2), file=sys.stderr)
        return 2
    code = result.get("code", [None])[0]
    returned_state = result.get("state", [None])[0]
    if not code or returned_state != state:
        print("No valid authorization code received.", file=sys.stderr)
        return 1
    token = exchange(code)
    with open(TOKEN_PATH, "w", encoding="utf-8") as f:
        json.dump(token, f)
    print(f"Token saved to {TOKEN_PATH}")
    print(token.get("scope", ""))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
