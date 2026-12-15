"""Check and publish the current MLflow champion artifact for P4."""

from mlflow import MlflowClient

if __package__:
    from .training_common import (
        MLFLOW_BUCKET,
        get_champion,
        get_serving_model_key,
        publish_champion_if_changed,
    )
else:
    from training_common import (
        MLFLOW_BUCKET,
        get_champion,
        get_serving_model_key,
        publish_champion_if_changed,
    )


def main() -> None:
    client = MlflowClient()
    champion_version, _ = get_champion(client)
    if champion_version is None:
        raise RuntimeError("No model is assigned to the MLflow champion alias.")

    publish_champion_if_changed(client, champion_version)
    serving_key = get_serving_model_key(champion_version)
    print(
        f"P4 artifact: s3://{MLFLOW_BUCKET}/{serving_key} "
        f"(version marker: .champion-version = v{champion_version})"
    )


if __name__ == "__main__":
    main()
