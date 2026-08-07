import copy
import json
import os
from unittest.mock import patch

os.environ.setdefault("SESSION_SECRET_KEY", "test-session-secret")
os.environ.setdefault("GATEWAY_BASE_URL", "https://gateway.internal.example.com")
os.environ.setdefault("GATEWAY_CLUSTER", "test-cluster")
os.environ.setdefault("GATEWAY_SERVICE", "test-service")
TEST_CATALOG = json.dumps([
    {
        "gateway_id": "claude-sonnet-5",
        "label": "Claude Sonnet 5",
        "profile_id": "au.anthropic.claude-sonnet-5",
    },
    {
        "gateway_id": "claude-haiku-4-5",
        "label": "Claude Haiku 4.5",
        "profile_id": "au.anthropic.claude-haiku-4-5-20251001-v1:0",
    },
])
os.environ.setdefault("MODEL_CATALOG_JSON", TEST_CATALOG)

from app import gateway_models  # noqa: E402


TASK_DEFINITION = {
    "taskDefinitionArn": "arn:aws:ecs:ap-southeast-2:111122223333:task-definition/test:4",
    "family": "test",
    "revision": 4,
    "status": "ACTIVE",
    "taskRoleArn": "arn:aws:iam::111122223333:role/task",
    "executionRoleArn": "arn:aws:iam::111122223333:role/execution",
    "networkMode": "awsvpc",
    "requiresCompatibilities": ["FARGATE"],
    "cpu": "512",
    "memory": "1024",
    "containerDefinitions": [
        {
            "name": "gateway",
            "image": "example.invalid/gateway:one",
            "environment": [
                {"name": "AVAILABLE_MODELS_RAW", "value": "[claude-sonnet-5]"},
                {"name": "UNCHANGED", "value": "yes"},
            ],
        },
        {"name": "otel-collector", "image": "example.invalid/otel:one"},
    ],
}


class FakeEcs:
    def __init__(self):
        self.registered = None
        self.updated = None

    def describe_services(self, **_kwargs):
        return {
            "services": [{
                "serviceName": "test-service",
                "taskDefinition": TASK_DEFINITION["taskDefinitionArn"],
                "desiredCount": 2,
                "runningCount": 2,
                "pendingCount": 0,
                "deployments": [{"rolloutState": "COMPLETED"}],
            }],
            "failures": [],
        }

    def describe_task_definition(self, **_kwargs):
        return {"taskDefinition": copy.deepcopy(TASK_DEFINITION)}

    def register_task_definition(self, **kwargs):
        self.registered = kwargs
        return {"taskDefinition": {"taskDefinitionArn": "arn:aws:ecs:task-definition/test:5"}}

    def update_service(self, **kwargs):
        self.updated = kwargs
        return {"service": {}}


def test_catalog_is_curated_and_marks_current_state():
    fake = FakeEcs()
    with patch.object(gateway_models, "_ecs", fake), patch.object(
        gateway_models.settings, "model_catalog_json", TEST_CATALOG
    ):
        catalog = gateway_models.get_catalog_with_state()
    assert [model.gateway_id for model in catalog] == ["claude-sonnet-5", "claude-haiku-4-5"]
    assert [model.enabled for model in catalog] == [True, False]


def test_apply_registers_one_new_standard_ecs_revision():
    fake = FakeEcs()
    with patch.object(gateway_models, "_ecs", fake), patch.object(
        gateway_models.settings, "model_catalog_json", TEST_CATALOG
    ):
        gateway_models.apply_model_selection(["claude-haiku-4-5"])

    assert "revision" not in fake.registered
    containers = fake.registered["containerDefinitions"]
    gateway = next(container for container in containers if container["name"] == "gateway")
    environment = {entry["name"]: entry["value"] for entry in gateway["environment"]}
    assert environment["AVAILABLE_MODELS_RAW"] == "[claude-haiku-4-5]"
    assert environment["UNCHANGED"] == "yes"
    assert fake.updated["taskDefinition"].endswith(":5")
    assert fake.updated["forceNewDeployment"] is True


def test_apply_rejects_models_outside_au_catalog():
    fake = FakeEcs()
    with patch.object(gateway_models, "_ecs", fake), patch.object(
        gateway_models.settings, "model_catalog_json", TEST_CATALOG
    ):
        try:
            gateway_models.apply_model_selection(["claude-unknown"])
        except gateway_models.GatewayModelsError as exc:
            assert "outside the approved AU catalog" in str(exc)
        else:
            raise AssertionError("expected GatewayModelsError")
    assert fake.registered is None


def test_catalog_rejects_non_au_profile():
    bad_catalog = json.dumps([
        {"gateway_id": "bad", "label": "Bad", "profile_id": "global.anthropic.bad"}
    ])
    with patch.object(gateway_models.settings, "model_catalog_json", bad_catalog):
        try:
            gateway_models.get_catalog_with_state()
        except gateway_models.GatewayModelsError as exc:
            assert "outside the required au.anthropic" in str(exc)
        else:
            raise AssertionError("expected GatewayModelsError")
