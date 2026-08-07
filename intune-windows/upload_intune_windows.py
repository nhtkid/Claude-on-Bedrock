#!/usr/bin/env python3
import base64
import hashlib
import hmac
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

GRAPH = "https://graph.microsoft.com"
TOKEN_PATH = "/tmp/intune-graph-token.json"
MSIX_PATH = "<path-to-Claude.msix>"
GROUP_ID = "00000000-0000-4000-8000-000000000102"
GROUP_NAME = "Claude-Bedrock-Pilot"


def token():
    with open(TOKEN_PATH, "r", encoding="utf-8") as f:
        return json.load(f)["access_token"]


ACCESS_TOKEN = token()


def request(method, path, body=None, headers=None, api="beta", raw=False):
    if path.startswith("https://"):
        url = path
    else:
        if "?" in path:
            base, query = path.split("?", 1)
            url = f"{GRAPH}/{api}{base}?{urllib.parse.quote(query, safe='=&$(),')}"
        else:
            url = f"{GRAPH}/{api}{path}"
    data = None
    req_headers = {"Authorization": f"Bearer {ACCESS_TOKEN}"}
    if headers:
        req_headers.update(headers)
    if body is not None:
        if raw:
            data = body
        else:
            data = json.dumps(body).encode("utf-8")
            req_headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            payload = resp.read()
            if not payload:
                return None, resp.headers
            ctype = resp.headers.get("Content-Type", "")
            if "json" in ctype:
                return json.loads(payload), resp.headers
            return payload, resp.headers
    except urllib.error.HTTPError as e:
        text = e.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"{method} {url} failed: {e.code} {text}") from e


def msix_manifest():
    with zipfile.ZipFile(MSIX_PATH) as z:
        xml = z.read("AppxManifest.xml")
    root = ET.fromstring(xml)
    ns = {"m": "http://schemas.microsoft.com/appx/manifest/foundation/windows10"}
    ident = root.find("m:Identity", ns)
    props = root.find("m:Properties", ns)
    return {
        "name": ident.attrib["Name"],
        "publisher": ident.attrib["Publisher"],
        "version": ident.attrib["Version"],
        "architecture": ident.attrib["ProcessorArchitecture"],
        "displayName": props.find("m:DisplayName", ns).text,
        "publisherDisplayName": props.find("m:PublisherDisplayName", ns).text,
    }


def b64_file(path):
    with open(path, "rb") as f:
        return base64.b64encode(f.read()).decode("ascii")


def create_script(display_name, description, path):
    body = {
        "@odata.type": "#microsoft.graph.deviceManagementScript",
        "displayName": display_name,
        "description": description,
        "scriptContent": b64_file(path),
        "runAsAccount": "system",
        "enforceSignatureCheck": False,
        "fileName": os.path.basename(path),
        "roleScopeTagIds": ["0"],
        "runAs32Bit": False,
    }
    escaped_display_name = display_name.replace("'", "''")
    existing, _ = request(
        "GET",
        f"/deviceManagement/deviceManagementScripts?$filter=displayName eq '{escaped_display_name}'",
    )
    for item in existing.get("value", []):
        print(f"Existing script found, deleting stale object: {display_name} ({item['id']})")
        request("DELETE", f"/deviceManagement/deviceManagementScripts/{item['id']}")
    script, _ = request("POST", "/deviceManagement/deviceManagementScripts", body)
    print(f"Created script: {display_name} ({script['id']})")
    assign_script(script["id"])
    return script


def assign_script(script_id):
    body = {
        "deviceManagementScriptAssignments": [
            {
                "@odata.type": "#microsoft.graph.deviceManagementScriptAssignment",
                "target": {
                    "@odata.type": "#microsoft.graph.groupAssignmentTarget",
                    "groupId": GROUP_ID,
                },
            }
        ]
    }
    request("POST", f"/deviceManagement/deviceManagementScripts/{script_id}/assign", body)
    print(f"Assigned script to {GROUP_NAME}")


def create_lob_app(manifest):
    display_name = "Claude Desktop - Bedrock"
    existing, _ = request(
        "GET",
        f"/deviceAppManagement/mobileApps?$filter=displayName eq '{display_name}'",
        api="v1.0",
    )
    for item in existing.get("value", []):
        print(f"Existing app found, deleting stale object: {display_name} ({item['id']})")
        request("DELETE", f"/deviceAppManagement/mobileApps/{item['id']}", api="v1.0")

    body = {
        "@odata.type": "#microsoft.graph.windowsUniversalAppX",
        "displayName": display_name,
        "description": "Claude Desktop deployed as an Intune LOB MSIX app for Amazon Bedrock 3P configuration.",
        "publisher": manifest["publisherDisplayName"],
        "isFeatured": False,
        "privacyInformationUrl": "https://www.anthropic.com/privacy",
        "informationUrl": "https://support.claude.com/en/articles/12622703-deploy-claude-desktop-for-windows",
        "owner": "Example Corp",
        "developer": "Anthropic",
        "notes": "Managed configuration is deployed separately through Intune PowerShell scripts.",
        "applicableArchitectures": "x64",
        "applicableDeviceTypes": "desktop",
        "identityName": manifest["name"],
        "identityPublisherHash": "pzs8sxrjxfjjc",
        "identityResourceIdentifier": "",
        "isBundle": False,
        "minimumSupportedOperatingSystem": {"v10_0": True},
        "identityVersion": manifest["version"],
        "committedContentVersion": None,
    }
    app, _ = request("POST", "/deviceAppManagement/mobileApps", body, api="v1.0")
    print(f"Created LOB app metadata: {display_name} ({app['id']})")
    upload_content(app["id"], display_name)
    assign_app(app["id"])
    return app


def upload_content(app_id, display_name):
    # Intune LOB uploads use the mobile app content file flow. The service may return an
    # Azure Storage URI for chunk upload.
    version, _ = request("POST", f"/deviceAppManagement/mobileApps/{app_id}/microsoft.graph.windowsUniversalAppX/contentVersions", {}, api="v1.0")
    version_id = version["id"]
    encrypted_path, encryption_info = encrypt_for_intune(MSIX_PATH)
    size = os.path.getsize(MSIX_PATH)
    encrypted_size = os.path.getsize(encrypted_path)
    with zipfile.ZipFile(MSIX_PATH) as z:
        manifest_b64 = base64.b64encode(z.read("AppxManifest.xml")).decode("ascii")
    file_body = {
        "@odata.type": "#microsoft.graph.mobileAppContentFile",
        "name": os.path.basename(MSIX_PATH),
        "size": size,
        "sizeEncrypted": encrypted_size,
        "manifest": manifest_b64,
        "isDependency": False,
    }
    content_file, _ = request(
        "POST",
        f"/deviceAppManagement/mobileApps/{app_id}/microsoft.graph.windowsUniversalAppX/contentVersions/{version_id}/files",
        file_body,
        api="v1.0",
    )
    file_id = content_file["id"]
    print(f"Created content file placeholder: {file_id}")

    upload_state = content_file.get("uploadState")
    azure_uri = content_file.get("azureStorageUri")
    for _ in range(60):
        if azure_uri:
            break
        time.sleep(2)
        content_file, _ = request(
            "GET",
            f"/deviceAppManagement/mobileApps/{app_id}/microsoft.graph.windowsUniversalAppX/contentVersions/{version_id}/files/{file_id}",
            api="v1.0",
        )
        upload_state = content_file.get("uploadState")
        azure_uri = content_file.get("azureStorageUri")
        print(f"Waiting for upload URI: {upload_state}")
    if not azure_uri:
        raise RuntimeError(f"No azureStorageUri returned for content upload. State={upload_state}")

    print("Uploading MSIX to Intune storage...")
    with open(encrypted_path, "rb") as f:
        data = f.read()
    headers = {
        "x-ms-blob-type": "BlockBlob",
        "Content-Type": "application/octet-stream",
    }
    req = urllib.request.Request(azure_uri, data=data, headers=headers, method="PUT")
    with urllib.request.urlopen(req, timeout=600) as resp:
        resp.read()

    request(
        "POST",
        f"/deviceAppManagement/mobileApps/{app_id}/microsoft.graph.windowsUniversalAppX/contentVersions/{version_id}/files/{file_id}/commit",
        {"fileEncryptionInfo": encryption_info},
        api="v1.0",
    )
    print("Committed MSIX upload.")

    for _ in range(60):
        time.sleep(2)
        content_file, _ = request(
            "GET",
            f"/deviceAppManagement/mobileApps/{app_id}/microsoft.graph.windowsUniversalAppX/contentVersions/{version_id}/files/{file_id}",
            api="v1.0",
        )
        print(f"Commit state: {content_file.get('uploadState')}")
        if content_file.get("uploadState") in ("commitFileSuccess", "success"):
            break
        if content_file.get("uploadState") == "commitFileFailed":
            raise RuntimeError("Intune reported commitFileFailed for uploaded MSIX content.")

    request(
        "PATCH",
        f"/deviceAppManagement/mobileApps/{app_id}",
        {"committedContentVersion": version_id},
        api="v1.0",
    )
    print(f"Committed content version {version_id} for {display_name}.")


def encrypt_for_intune(path):
    key = os.urandom(32)
    mac_key = os.urandom(32)
    iv = os.urandom(16)
    encrypted_path = "/tmp/Claude.msix.intune-encrypted"
    subprocess.run(
        [
            "openssl",
            "enc",
            "-aes-256-cbc",
            "-K",
            key.hex(),
            "-iv",
            iv.hex(),
            "-nosalt",
            "-in",
            path,
            "-out",
            encrypted_path,
        ],
        check=True,
    )
    with open(encrypted_path, "rb") as f:
        encrypted = f.read()
    with open(path, "rb") as f:
        plain = f.read()
    return encrypted_path, {
        "@odata.type": "#microsoft.graph.fileEncryptionInfo",
        "encryptionKey": base64.b64encode(key).decode("ascii"),
        "macKey": base64.b64encode(mac_key).decode("ascii"),
        "initializationVector": base64.b64encode(iv).decode("ascii"),
        "mac": base64.b64encode(hmac.new(mac_key, plain, hashlib.sha256).digest()).decode("ascii"),
        "profileIdentifier": "ProfileVersion1",
        "fileDigest": base64.b64encode(hashlib.sha256(plain).digest()).decode("ascii"),
        "fileDigestAlgorithm": "SHA256",
    }


def assign_app(app_id):
    body = {
        "mobileAppAssignments": [
            {
                "@odata.type": "#microsoft.graph.mobileAppAssignment",
                "intent": "required",
                "target": {
                    "@odata.type": "#microsoft.graph.groupAssignmentTarget",
                    "groupId": GROUP_ID,
                },
                "settings": {
                    "@odata.type": "#microsoft.graph.windowsUniversalAppXAppAssignmentSettings",
                    "useDeviceContext": True,
                },
            }
        ]
    }
    request("POST", f"/deviceAppManagement/mobileApps/{app_id}/assign", body, api="v1.0")
    print(f"Assigned app to {GROUP_NAME}")


def main():
    manifest = msix_manifest()
    print("MSIX manifest:", json.dumps(manifest, indent=2))
    if "--app-only" not in sys.argv:
        create_script(
            "Claude Desktop - Apply Bedrock Managed Policy",
            "Writes HKLM Claude Desktop policy keys for Bedrock 3P deployment.",
            "intune-windows/Apply-Claude-Bedrock-Policy.ps1",
        )
        create_script(
            "Claude Desktop - Enable Virtual Machine Platform",
            "Enables the Windows VirtualMachinePlatform optional feature required by Claude Cowork.",
            "intune-windows/Enable-VirtualMachinePlatform.ps1",
        )
    create_lob_app(manifest)


if __name__ == "__main__":
    raise SystemExit(main())
