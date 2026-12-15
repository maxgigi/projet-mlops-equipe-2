"""Random Forest experiments and backwards-compatible command-line entrypoint."""

import itertools

from sklearn.ensemble import RandomForestRegressor

if __package__:
    from .training_common import Candidate, run_candidates
else:
    from training_common import Candidate, run_candidates

N_ESTIMATORS_VALUES = [50, 100, 150, 200]
MAX_DEPTH_VALUES = [10, 20, None]


def _candidate(n_estimators: int, max_depth: int | None, seed: int) -> Candidate:
    run_name = f"rf-n{n_estimators}-depth{max_depth}"
    return (
        run_name,
        RandomForestRegressor(
            n_estimators=n_estimators,
            max_depth=max_depth,
            random_state=seed,
            n_jobs=-1,
        ),
        {
            "algorithm": "RandomForestRegressor",
            "n_estimators": n_estimators,
            "max_depth": str(max_depth),
            "random_state": seed,
            "test_size": 0.2,
            "n_jobs": -1,
        },
    )


def run_random_forest(
    n_estimators: int = 100,
    max_depth: int | None = None,
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> None:
    """Train and log one Random Forest configuration."""
    _, model, params = _candidate(n_estimators, max_depth, seed)
    params["test_size"] = test_size
    run_candidates(
        [("random-forest", model, params)],
        test_size=test_size,
        seed=seed,
    )


def build_random_forest_grid_candidates(
    n_estimators_values: list[int] | None = None,
    max_depth_values: list[int | None] | None = None,
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> list[Candidate]:
    """Build candidates for every configured Random Forest parameter combination."""
    estimator_values = n_estimators_values or N_ESTIMATORS_VALUES
    depth_values = max_depth_values or MAX_DEPTH_VALUES
    candidates = [
        _candidate(n_estimators, max_depth, seed)
        for n_estimators, max_depth in itertools.product(
            estimator_values,
            depth_values,
        )
    ]
    for _, _, params in candidates:
        params["test_size"] = test_size
    return candidates


def run_random_forest_grid(
    n_estimators_values: list[int] | None = None,
    max_depth_values: list[int | None] | None = None,
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> None:
    """Train and log every configured Random Forest parameter combination."""
    candidates = build_random_forest_grid_candidates(
        n_estimators_values,
        max_depth_values,
        test_size=test_size,
        seed=seed,
    )
    run_candidates(candidates, test_size=test_size, seed=seed)


def main() -> None:
    run_random_forest_grid()


if __name__ == "__main__":
    main()
