"""Shared dataset, MLflow logging, and champion-promotion helpers."""

import hashlib
import json
import os
import sys
from pathlib import Path

import boto3
import dotenv
import mlflow
import numpy as np
import pandas as pd
from botocore.client import BaseClient
from botocore.config import Config
from botocore.exceptions import ClientError
from mlflow import MlflowClient
from mlflow.exceptions import MlflowException
from mlflow.models import infer_signature
from sklearn.ensemble import RandomForestRegressor
from sklearn.linear_model import LinearRegression, Ridge
from sklearn.metrics import mean_absolute_error, r2_score, root_mean_squared_error
from sklearn.model_selection import train_test_split
from sklearn.pipeline import Pipeline

DATA_DIR = Path(__file__).resolve().parent.parent / "data"
CSV_PATH = DATA_DIR / "california_housing.csv"
MANIFEST_PATH = DATA_DIR / "california_housing.manifest.json"

EXPERIMENT = "california-housing"
REGISTERED_MODEL = "california-housing"
ALIAS = "champion"
SERVING_S3_PREFIX = "serving/housing-model"
REPO_ROOT = Path(__file__).resolve().parents[2]
CHAMPION_VERSION_PATH = REPO_ROOT / ".champion-version"

ENV_PATH = Path(__file__).resolve().parent.parent / ".env"
MLFLOW_TRACKING_URI = (
    os.getenv("MLFLOW_TRACKING_URI")
    or dotenv.get_key(str(ENV_PATH), "MLFLOW_URI")
    or "http://localhost:5000"
)

Model = Pipeline | LinearRegression | Ridge | RandomForestRegressor
Candidate = tuple[str, Model, dict[str, str | int | float]]
MLFLOW_BUCKET = (
    os.getenv("MLFLOW_BUCKET")
    or dotenv.get_key(str(ENV_PATH), "MLFLOW_BUCKET")
    or "mlflow"
)
RUSTFS_ENDPOINT_URL = (
    os.getenv("RUSTFS_ENDPOINT_URL")
    or os.getenv("MLFLOW_S3_ENDPOINT_URL")
    or "http://localhost:9000"
)

mlflow.set_tracking_uri(MLFLOW_TRACKING_URI)


def load_dataset() -> tuple[pd.DataFrame, pd.Series, str]:
    """Load the frozen dataset and verify its SHA-256 digest."""
    if not CSV_PATH.exists():
        sys.exit(f"{CSV_PATH} is missing; run `python ml/src/prepare_data.py`")
    if not MANIFEST_PATH.exists():
        sys.exit(f"{MANIFEST_PATH} is missing; run `python ml/src/prepare_data.py`")

    manifest = json.loads(MANIFEST_PATH.read_text())
    digest = hashlib.sha256(CSV_PATH.read_bytes()).hexdigest()
    if digest != manifest["sha256"]:
        sys.exit(f"Dataset modified: sha256 {digest} != {manifest['sha256']}")

    dataframe = pd.read_csv(CSV_PATH)
    return dataframe[manifest["features"]], dataframe[manifest["target"]], digest


def get_champion(client: MlflowClient) -> tuple[str | None, float | None]:
    """Return the current champion version and RMSE, if present."""
    try:
        champion = client.get_model_version_by_alias(REGISTERED_MODEL, ALIAS)
    except MlflowException as exc:
        alias_not_found = (
            exc.error_code == "INVALID_PARAMETER_VALUE"
            and f"Registered model alias {ALIAS} not found." in str(exc)
        )
        if exc.error_code != "RESOURCE_DOES_NOT_EXIST" and not alias_not_found:
            raise
        return None, None

    run = client.get_run(champion.run_id)
    rmse = run.data.metrics.get("rmse")
    return str(champion.version), float(rmse) if rmse is not None else None


def get_serving_s3_key(client: MlflowClient, version: str) -> str:
    """Return the model.skops key in the MLflow artifact bucket."""
    model_version = client.get_model_version(REGISTERED_MODEL, version)
    if not model_version.source.startswith("models:/"):
        raise RuntimeError(
            f"Unexpected MLflow model source for version {version}: "
            f"{model_version.source}"
        )

    model_id = model_version.source.removeprefix("models:/")
    logged_model = client.get_logged_model(model_id)
    artifact_location = logged_model.artifact_location.rstrip("/")

    if artifact_location.startswith("mlflow-artifacts:/"):
        object_key = (
            "mlflow-artifacts/"
            + artifact_location.removeprefix("mlflow-artifacts:/").lstrip("/")
        )
    elif artifact_location.startswith(f"s3://{MLFLOW_BUCKET}/"):
        object_key = (
            artifact_location.removeprefix(f"s3://{MLFLOW_BUCKET}/").lstrip("/")
        )
    else:
        raise RuntimeError(
            f"Unexpected MLflow artifact location for version {version}: "
            f"{artifact_location}"
        )

    return f"{object_key}/model.skops"


def create_rustfs_client() -> BaseClient:
    """Create an S3 client using RustFS credentials from env or ml/.env."""
    access_key = (
        os.getenv("RUSTFS_ACCESS_KEY")
        or dotenv.get_key(str(ENV_PATH), "RUSTFS_ACCESS_KEY")
        or os.getenv("AWS_ACCESS_KEY_ID")
    )
    secret_key = (
        os.getenv("RUSTFS_SECRET_KEY")
        or dotenv.get_key(str(ENV_PATH), "RUSTFS_SECRET_KEY")
        or os.getenv("AWS_SECRET_ACCESS_KEY")
    )
    return boto3.client(
        "s3",
        endpoint_url=RUSTFS_ENDPOINT_URL,
        aws_access_key_id=access_key,
        aws_secret_access_key=secret_key,
        region_name=os.getenv("AWS_DEFAULT_REGION", "us-east-1"),
        config=Config(s3={"addressing_style": "path"}),
    )


def get_recorded_champion_version() -> str | None:
    """Read the champion version marker from the repository root."""
    if not CHAMPION_VERSION_PATH.exists():
        return None
    version = CHAMPION_VERSION_PATH.read_text(encoding="utf-8").strip()
    return version or None


def get_serving_model_key(champion_version: str) -> str:
    """Build the version-specific serving model key in RustFS."""
    return f"{SERVING_S3_PREFIX}/v{champion_version}/model.skops"


def serving_model_exists(s3_client: BaseClient, key: str) -> bool:
    """Return whether a serving artifact exists, propagating other S3 errors."""
    try:
        s3_client.head_object(Bucket=MLFLOW_BUCKET, Key=key)
    except ClientError as exc:
        error_code = exc.response.get("Error", {}).get("Code")
        if error_code in {"NoSuchKey", "404", "NotFound"}:
            return False
        raise
    return True


def publish_champion_if_changed(
    client: MlflowClient,
    champion_version: str,
) -> None:
    """Copy a changed champion to its versioned key and update the repo marker."""
    recorded_version = get_recorded_champion_version()
    version_tag = f"v{champion_version}"
    serving_key = get_serving_model_key(champion_version)
    s3_client = create_rustfs_client()
    if recorded_version == version_tag:
        if serving_model_exists(s3_client, serving_key):
            print(f"Serving artifact already contains champion v{champion_version}")
            return

    source_key = get_serving_s3_key(client, champion_version)
    s3_client.copy_object(
        Bucket=MLFLOW_BUCKET,
        Key=serving_key,
        CopySource={"Bucket": MLFLOW_BUCKET, "Key": source_key},
    )
    CHAMPION_VERSION_PATH.write_text(f"{version_tag}\n", encoding="utf-8")
    print(
        f"Published champion v{champion_version} to "
        f"s3://{MLFLOW_BUCKET}/{serving_key}"
    )


def promote_if_better(
    client: MlflowClient,
    model_version: str,
    model_rmse: float,
    champion_version: str | None,
    champion_rmse: float | None,
) -> tuple[str, float | None, str]:
    """Promote a candidate only if it beats the known champion RMSE."""
    if champion_version is None:
        client.set_registered_model_alias(REGISTERED_MODEL, ALIAS, model_version)
        return model_version, model_rmse, "set as initial champion"
    if champion_rmse is None:
        return (
            champion_version,
            None,
            "kept current champion: its RMSE is unavailable for comparison",
        )
    if model_rmse < champion_rmse:
        client.set_registered_model_alias(REGISTERED_MODEL, ALIAS, model_version)
        return model_version, model_rmse, "promoted: lower RMSE than current champion"
    return (
        champion_version,
        champion_rmse,
        "kept current champion: its RMSE is equal or lower",
    )


def run_candidates(
    candidates: list[Candidate],
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> None:
    """Train, log, verify, and compare a group of candidates with the champion."""
    # Host clients cannot resolve the internal hostname in RustFS presigned URLs.
    os.environ["MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD"] = "false"

    X, y, data_sha = load_dataset()
    X_train, X_test, y_train, y_test = train_test_split(
        X,
        y,
        test_size=test_size,
        random_state=seed,
    )

    mlflow.set_experiment(EXPERIMENT)
    client = MlflowClient()
    champion_version, champion_rmse = get_champion(client)

    if champion_version is None:
        print("Current champion: none")
    elif champion_rmse is None:
        print(f"Current champion: v{champion_version} (RMSE unavailable)")
    else:
        print(f"Current champion: v{champion_version} (RMSE={champion_rmse:.4f})")

    for model_name, model, params in candidates:
        model.fit(X_train, y_train)
        predictions = model.predict(X_test)
        rmse = root_mean_squared_error(y_test, predictions)
        metrics = {
            "rmse": rmse,
            "mae": mean_absolute_error(y_test, predictions),
            "r2": r2_score(y_test, predictions),
        }

        with mlflow.start_run(run_name=model_name) as run:
            mlflow.log_params(params)
            mlflow.set_tags({"data.sha256": data_sha, "data.file": CSV_PATH.name})
            mlflow.log_metrics(metrics)
            model_info = mlflow.sklearn.log_model(
                model,
                name="model",
                signature=infer_signature(X_train, model.predict(X_train)),
                input_example=X_train.head(3),
                registered_model_name=REGISTERED_MODEL,
                serialization_format="skops",
                **(
                    {"skops_trusted_types": ["sklearn.tree._tree.Tree"]}
                    if isinstance(model, RandomForestRegressor)
                    else {}
                ),
            )

        if model_info.registered_model_version is None:
            raise RuntimeError(f"MLflow did not register the {model_name} model")
        version = str(model_info.registered_model_version)
        reloaded = mlflow.sklearn.load_model(
            f"models:/{REGISTERED_MODEL}/{version}"
        )
        max_gap = float(np.max(np.abs(reloaded.predict(X_test) - predictions)))

        champion_version, champion_rmse, promotion_status = promote_if_better(
            client,
            version,
            rmse,
            champion_version,
            champion_rmse,
        )
        print(
            f"{model_name}: run_id={run.info.run_id}, version={version}, "
            f"rmse={rmse:.4f}, reload_gap={max_gap:.2e}, {promotion_status}"
        )

    final_champion_version, final_champion_rmse = get_champion(client)
    if final_champion_version is None:
        print(f"No model is assigned to @{ALIAS}; nothing to publish.")
        return

    print(f"Champion: v{final_champion_version} @{ALIAS}")
    print(
        "Champion RMSE: "
        + (
            "unavailable"
            if final_champion_rmse is None
            else f"{final_champion_rmse:.4f}"
        )
    )
    publish_champion_if_changed(client, final_champion_version)
