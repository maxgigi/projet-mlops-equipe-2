"""Unified command-line entrypoint for the Random Forest and linear experiments.

Examples (from the repository root):
    python ml/src/training.py
    python ml/src/training.py --model random-forest --n-estimators 200 --max-depth 20
    python ml/src/training.py --model ridge --alpha 0.1

Without --model, this runs 12 Random Forest configurations, Linear Regression,
and three Ridge configurations.
"""

import argparse

if __package__:
    from .init_linear import (
        build_linear_and_ridge_candidates,
        run_linear_regression,
        run_ridge,
    )
    from .init_random_forest import (
        build_random_forest_grid_candidates,
        run_random_forest,
    )
    from .training_common import run_candidates
else:
    from init_linear import (
        build_linear_and_ridge_candidates,
        run_linear_regression,
        run_ridge,
    )
    from init_random_forest import (
        build_random_forest_grid_candidates,
        run_random_forest,
    )
    from training_common import run_candidates

DEFAULT_SEED = 42


def parse_max_depth(value: str) -> int | None:
    """Parse a positive tree depth or the case-insensitive value 'none'."""
    if value.lower() == "none":
        return None
    try:
        depth = int(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(
            "max-depth must be a positive integer or 'none'"
        ) from exc
    if depth < 1:
        raise argparse.ArgumentTypeError("max-depth must be a positive integer")
    return depth


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--model",
        choices=("all", "random-forest", "linear", "ridge"),
        default="all",
        help="experiment to train (default: all configured experiments)",
    )
    parser.add_argument(
        "--n-estimators",
        type=int,
        default=argparse.SUPPRESS,
        help="number of trees for one Random Forest run",
    )
    parser.add_argument(
        "--max-depth",
        type=parse_max_depth,
        default=argparse.SUPPRESS,
        help="maximum depth for one Random Forest run, or 'none'",
    )
    parser.add_argument(
        "--alpha",
        type=float,
        default=argparse.SUPPRESS,
        help="regularization strength for one Ridge run",
    )
    parser.add_argument(
        "--test-size",
        type=float,
        default=0.2,
        help="fraction of data used for testing (default: 0.2)",
    )
    parser.add_argument(
        "--seed",
        type=int,
        default=DEFAULT_SEED,
        help=f"random seed (default: {DEFAULT_SEED})",
    )
    args = parser.parse_args()

    if hasattr(args, "n_estimators") and args.n_estimators < 1:
        parser.error("--n-estimators must be positive")
    if hasattr(args, "alpha") and args.alpha <= 0:
        parser.error("--alpha must be positive")
    if not 0 < args.test_size < 1:
        parser.error("--test-size must be between 0 and 1")
    if args.model == "all" and any(
        hasattr(args, name) for name in ("n_estimators", "max_depth", "alpha")
    ):
        parser.error(
            "choose one --model to set hyperparameters; "
            "the default run uses the full configured grids"
        )
    if args.model not in ("random-forest", "all") and any(
        hasattr(args, name) for name in ("n_estimators", "max_depth")
    ):
        parser.error("--n-estimators and --max-depth require --model random-forest")
    if args.model not in ("ridge", "all") and hasattr(args, "alpha"):
        parser.error("--alpha requires --model ridge")
    return args


def main() -> None:
    args = parse_args()
    common = {"test_size": args.test_size, "seed": args.seed}

    if args.model == "all":
        candidates = build_random_forest_grid_candidates(**common)
        candidates.extend(build_linear_and_ridge_candidates(**common))
        run_candidates(candidates, **common)
    elif args.model == "random-forest":
        run_random_forest(
            n_estimators=getattr(args, "n_estimators", 100),
            max_depth=getattr(args, "max_depth", None),
            **common,
        )
    elif args.model == "linear":
        run_linear_regression(**common)
    elif args.model == "ridge":
        run_ridge(alpha=getattr(args, "alpha", 1.0), **common)


if __name__ == "__main__":
    main()
