"""Curated model-catalog management for a standard Amazon ECS service.

The console never discovers arbitrary Bedrock models. It displays only the
deployment's explicit AU inference-profile catalog and changes only the
AVAILABLE_MODELS_RAW environment value on the gateway container. Applying a
selection registers a new revision of the existing task definition and performs
a normal ECS rolling deployment.
"""
from __future__ import annotations

import copy
import json
from dataclasses import dataclass

import boto3

from app.config import settings

_ecs = None


def _ecs_client():
    global _ecs
    if _ecs is None:
        _ecs = boto3.client("ecs", region_name=settings.aws_region)
    return _ecs


class GatewayModelsError(Exception):
    def __init__(self, message: str):
        self.message = message
        super().__init__(message)


@dataclass
class CatalogModel:
    gateway_id: str
    bedrock_id: str
    label: str
    status: str
    enabled: bool


def _catalog() -> list[dict[str, str]]:
    try:
        raw = json.loads(settings.model_catalog_json)
    except (TypeError, json.JSONDecodeError) as exc:
        raise GatewayModelsError(f"The curated model catalog is invalid: {exc}") from exc

    if not isinstance(raw, list) or not raw:
        raise GatewayModelsError("The curated model catalog must contain at least one model.")

    required = {"gateway_id", "profile_id", "label"}
    catalog: list[dict[str, str]] = []
    seen: set[str] = set()
    for entry in raw:
        if not isinstance(entry, dict) or not required.issubset(entry):
            raise GatewayModelsError("Each catalog entry needs gateway_id, profile_id, and label.")
        gateway_id = str(entry["gateway_id"])
        profile_id = str(entry["profile_id"])
        if gateway_id in seen:
            raise GatewayModelsError(f"Duplicate gateway model ID: {gateway_id}")
        if not profile_id.startswith("au.anthropic."):
            raise GatewayModelsError(
                f"Profile {profile_id} is outside the required au.anthropic.* geography."
            )
        seen.add(gateway_id)
        catalog.append({
            "gateway_id": gateway_id,
            "profile_id": profile_id,
            "label": str(entry["label"]),
        })
    return catalog


def _parse_available_models_raw(raw: str) -> list[str]:
    raw = raw.strip()
    if raw.startswith("[") and raw.endswith("]"):
        raw = raw[1:-1]
    return [item.strip().strip("\"'") for item in raw.split(",") if item.strip()]


def _service() -> dict:
    try:
        response = _ecs_client().describe_services(
            cluster=settings.gateway_cluster,
            services=[settings.gateway_service],
        )
    except Exception as exc:  # noqa: BLE001
        raise GatewayModelsError(f"Could not describe the gateway service: {exc}") from exc

    failures = response.get("failures", [])
    services = response.get("services", [])
    if failures or not services:
        detail = failures[0].get("reason", "service not found") if failures else "service not found"
        raise GatewayModelsError(f"Could not find the gateway service: {detail}")
    return services[0]


def _task_definition() -> tuple[dict, dict]:
    service = _service()
    try:
        response = _ecs_client().describe_task_definition(taskDefinition=service["taskDefinition"])
    except Exception as exc:  # noqa: BLE001
        raise GatewayModelsError(f"Could not read the gateway task definition: {exc}") from exc

    task_definition = response["taskDefinition"]
    for container in task_definition.get("containerDefinitions", []):
        if container.get("name") == settings.gateway_container_name:
            return task_definition, container
    raise GatewayModelsError(
        f"Gateway container {settings.gateway_container_name!r} was not found in the task definition."
    )


def get_current_enabled_gateway_ids() -> list[str]:
    _, container = _task_definition()
    environment = {entry["name"]: entry["value"] for entry in container.get("environment", [])}
    return _parse_available_models_raw(environment.get("AVAILABLE_MODELS_RAW", ""))


def get_catalog_with_state() -> list[CatalogModel]:
    catalog = _catalog()
    enabled = set(get_current_enabled_gateway_ids())
    return [
        CatalogModel(
            gateway_id=entry["gateway_id"],
            bedrock_id=entry["profile_id"],
            label=entry["label"],
            status="ACTIVE",
            enabled=entry["gateway_id"] in enabled,
        )
        for entry in catalog
    ]


def _registration_parameters(task_definition: dict) -> dict:
    """Copy only fields accepted by RegisterTaskDefinition.

    DescribeTaskDefinition returns revision/status/registration metadata that
    RegisterTaskDefinition rejects if replayed verbatim.
    """
    allowed = (
        "family",
        "taskRoleArn",
        "executionRoleArn",
        "networkMode",
        "containerDefinitions",
        "volumes",
        "placementConstraints",
        "requiresCompatibilities",
        "cpu",
        "memory",
        "pidMode",
        "ipcMode",
        "proxyConfiguration",
        "inferenceAccelerators",
        "ephemeralStorage",
        "runtimePlatform",
        "enableFaultInjection",
    )
    return {key: copy.deepcopy(task_definition[key]) for key in allowed if key in task_definition}


def apply_model_selection(selected_gateway_ids: list[str]) -> None:
    if not selected_gateway_ids:
        raise GatewayModelsError("At least one model must be selected.")

    catalog_ids = {entry["gateway_id"] for entry in _catalog()}
    selected = list(dict.fromkeys(selected_gateway_ids))
    unexpected = sorted(set(selected) - catalog_ids)
    if unexpected:
        raise GatewayModelsError(
            "The selection contains models outside the approved AU catalog: " + ", ".join(unexpected)
        )

    task_definition, _ = _task_definition()
    params = _registration_parameters(task_definition)
    target = None
    for container in params["containerDefinitions"]:
        if container.get("name") == settings.gateway_container_name:
            target = container
            break
    if target is None:
        raise GatewayModelsError("The gateway container disappeared from the task definition.")

    new_raw = "[" + ", ".join(selected) + "]"
    environment = target.setdefault("environment", [])
    for entry in environment:
        if entry["name"] == "AVAILABLE_MODELS_RAW":
            entry["value"] = new_raw
            break
    else:
        environment.append({"name": "AVAILABLE_MODELS_RAW", "value": new_raw})

    try:
        registered = _ecs_client().register_task_definition(**params)
        new_task_definition = registered["taskDefinition"]["taskDefinitionArn"]
        _ecs_client().update_service(
            cluster=settings.gateway_cluster,
            service=settings.gateway_service,
            taskDefinition=new_task_definition,
            forceNewDeployment=True,
        )
    except Exception as exc:  # noqa: BLE001
        raise GatewayModelsError(f"Could not update the gateway model catalog: {exc}") from exc


def is_deployment_settled() -> bool:
    try:
        service = _service()
    except GatewayModelsError:
        return False

    deployments = service.get("deployments", [])
    if len(deployments) != 1:
        return False
    deployment = deployments[0]
    rollout_state = deployment.get("rolloutState")
    return (
        service.get("pendingCount", 0) == 0
        and service.get("runningCount", 0) == service.get("desiredCount", 0)
        and (rollout_state is None or rollout_state == "COMPLETED")
    )
