"""Linear and Ridge experiments with a backwards-compatible entrypoint."""

from sklearn.linear_model import LinearRegression, Ridge
from sklearn.pipeline import Pipeline
from sklearn.preprocessing import StandardScaler

if __package__:
    from .training_common import Candidate, run_candidates
else:
    from training_common import Candidate, run_candidates

RIDGE_ALPHAS = [0.1, 1.0, 10.0]


def _linear_candidate(seed: int, test_size: float) -> Candidate:
    return (
        "linear-regression",
        LinearRegression(),
        {
            "algorithm": "LinearRegression",
            "random_state": seed,
            "test_size": test_size,
        },
    )


def _ridge_candidate(alpha: float, seed: int, test_size: float) -> Candidate:
    return (
        f"ridge-alpha-{alpha}",
        Pipeline(
            [
                ("scaler", StandardScaler()),
                ("ridge", Ridge(alpha=alpha)),
            ]
        ),
        {
            "algorithm": "Ridge",
            "alpha": alpha,
            "scaler": "StandardScaler",
            "random_state": seed,
            "test_size": test_size,
        },
    )


def run_linear_regression(*, test_size: float = 0.2, seed: int = 42) -> None:
    """Train and log one Linear Regression."""
    run_candidates(
        [_linear_candidate(seed, test_size)],
        test_size=test_size,
        seed=seed,
    )


def run_ridge(
    alpha: float = 1.0,
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> None:
    """Train and log one scaled Ridge configuration."""
    run_candidates(
        [_ridge_candidate(alpha, seed, test_size)],
        test_size=test_size,
        seed=seed,
    )


def run_ridge_grid(
    alphas: list[float] | None = None,
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> None:
    """Train and log one scaled Ridge model for every requested alpha."""
    candidates = [
        _ridge_candidate(alpha, seed, test_size)
        for alpha in (alphas or RIDGE_ALPHAS)
    ]
    run_candidates(candidates, test_size=test_size, seed=seed)


def build_linear_and_ridge_candidates(
    alphas: list[float] | None = None,
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> list[Candidate]:
    """Build Linear Regression and the configured scaled Ridge candidates."""
    candidates = [_linear_candidate(seed, test_size)]
    candidates.extend(
        _ridge_candidate(alpha, seed, test_size)
        for alpha in (alphas or RIDGE_ALPHAS)
    )
    return candidates


def run_linear_and_ridge_grid(
    alphas: list[float] | None = None,
    *,
    test_size: float = 0.2,
    seed: int = 42,
) -> None:
    """Train Linear Regression and the configured scaled Ridge models."""
    candidates = build_linear_and_ridge_candidates(
        alphas,
        test_size=test_size,
        seed=seed,
    )
    run_candidates(candidates, test_size=test_size, seed=seed)


def main() -> None:
    run_linear_and_ridge_grid()


if __name__ == "__main__":
    main()
