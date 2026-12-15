import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from src import publish_champion, training, training_common

REPOSITORY_CHAMPION_VERSION_PATH = training_common.CHAMPION_VERSION_PATH


class PublishChampionTests(unittest.TestCase):
    def test_serving_key_contains_champion_version_and_repo_marker(self) -> None:
        self.assertEqual(
            training_common.get_serving_model_key("12"),
            "serving/housing-model/v12/model.skops",
        )
        self.assertEqual(
            REPOSITORY_CHAMPION_VERSION_PATH,
            Path(__file__).resolve().parents[2] / ".champion-version",
        )

    def setUp(self) -> None:
        self.s3 = Mock()
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)
        self.marker_path = Path(self.temp_dir.name) / ".champion-version"
        self.marker_patch = patch.object(
            training_common,
            "CHAMPION_VERSION_PATH",
            self.marker_path,
        )
        self.marker_patch.start()
        self.addCleanup(self.marker_patch.stop)
        self.create_client = patch.object(
            training_common,
            "create_rustfs_client",
            return_value=self.s3,
        )
        self.create_client.start()
        self.addCleanup(self.create_client.stop)

    def test_skips_copy_when_published_version_is_current(self) -> None:
        self.marker_path.write_text("v12\n", encoding="utf-8")

        with patch.object(training_common, "serving_model_exists", return_value=True):
            with patch.object(
                training_common,
                "get_serving_s3_key",
            ) as get_source_key:
                training_common.publish_champion_if_changed(Mock(), "12")

        get_source_key.assert_not_called()
        self.s3.copy_object.assert_not_called()

    def test_republishes_if_marker_matches_but_s3_object_is_missing(self) -> None:
        self.marker_path.write_text("v12\n", encoding="utf-8")
        with patch.object(training_common, "serving_model_exists", return_value=False):
            with patch.object(
                training_common,
                "get_serving_s3_key",
                return_value="mlflow-artifacts/1/models/m-example/artifacts/model.skops",
            ):
                training_common.publish_champion_if_changed(Mock(), "12")

        self.s3.copy_object.assert_called_once_with(
            Bucket=training_common.MLFLOW_BUCKET,
            Key="serving/housing-model/v12/model.skops",
            CopySource={
                "Bucket": training_common.MLFLOW_BUCKET,
                "Key": "mlflow-artifacts/1/models/m-example/artifacts/model.skops",
            },
        )

    def test_copies_model_before_updating_version_marker(self) -> None:
        self.marker_path.write_text("v11\n", encoding="utf-8")
        client = Mock()
        self.s3.copy_object.side_effect = lambda **_: self.assertEqual(
            self.marker_path.read_text(encoding="utf-8").strip(),
            "v11",
        )

        with patch.object(
            training_common,
            "get_serving_s3_key",
            return_value="mlflow-artifacts/1/models/m-example/artifacts/model.skops",
        ):
            training_common.publish_champion_if_changed(client, "12")

        self.assertEqual(
            self.s3.method_calls,
            [
                call.copy_object(
                    Bucket=training_common.MLFLOW_BUCKET,
                    Key="serving/housing-model/v12/model.skops",
                    CopySource={
                        "Bucket": training_common.MLFLOW_BUCKET,
                        "Key": "mlflow-artifacts/1/models/m-example/artifacts/model.skops",
                    },
                ),
            ],
        )
        self.assertEqual(self.marker_path.read_text(encoding="utf-8"), "v12\n")

    def test_publishes_when_repository_marker_is_empty(self) -> None:
        self.marker_path.write_text("", encoding="utf-8")

        with patch.object(
            training_common,
            "get_serving_s3_key",
            return_value="mlflow-artifacts/1/models/m-example/artifacts/model.skops",
        ):
            training_common.publish_champion_if_changed(Mock(), "12")

        self.s3.copy_object.assert_called_once()
        self.assertEqual(self.marker_path.read_text(encoding="utf-8"), "v12\n")

    def test_propagates_repository_marker_read_errors(self) -> None:
        self.marker_path.mkdir()

        with self.assertRaises(OSError):
            training_common.get_recorded_champion_version()


class TrainingBatchTests(unittest.TestCase):
    def test_default_training_sends_all_candidates_in_one_batch(self) -> None:
        rf_candidates = [("rf", object(), {})]
        linear_candidates = [("linear", object(), {})]
        expected_candidates = rf_candidates + linear_candidates

        with (
            patch.object(
                training,
                "build_random_forest_grid_candidates",
                return_value=rf_candidates,
            ),
            patch.object(
                training,
                "build_linear_and_ridge_candidates",
                return_value=linear_candidates,
            ),
            patch.object(training, "run_candidates") as run_candidates,
            patch.object(sys, "argv", ["training.py"]),
        ):
            training.main()

        run_candidates.assert_called_once_with(
            expected_candidates,
            test_size=0.2,
            seed=training.DEFAULT_SEED,
        )


class PublishChampionScriptTests(unittest.TestCase):
    def test_publishes_current_alias_version(self) -> None:
        client = Mock()
        with (
            patch.object(publish_champion, "MlflowClient", return_value=client),
            patch.object(
                publish_champion,
                "get_champion",
                return_value=("12", 0.5),
            ),
            patch.object(publish_champion, "publish_champion_if_changed") as publish,
        ):
            publish_champion.main()

        publish.assert_called_once_with(client, "12")

    def test_reports_missing_champion_as_error(self) -> None:
        with (
            patch.object(publish_champion, "MlflowClient"),
            patch.object(
                publish_champion,
                "get_champion",
                return_value=(None, None),
            ),
            patch.object(publish_champion, "publish_champion_if_changed") as publish,
        ):
            with self.assertRaisesRegex(RuntimeError, "No model is assigned"):
                publish_champion.main()

        publish.assert_not_called()


if __name__ == "__main__":
    unittest.main()
