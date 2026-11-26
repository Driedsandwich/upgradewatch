"""Fit a small ReLU network on deterministic synthetic examples and fixture variants."""
import json
from pathlib import Path

import numpy as np

from model import FEATURES, HERE, THRESHOLD, evaluate, extract

ROOT = HERE.parent
BENIGN = [0x00, 0x01, 0x10, 0x14, 0x20, 0x34, 0x50, 0x51, 0x52, 0x54, 0x55, 0x5B, 0x80, 0x90, 0xF3, 0xFD]
OWNERSHIP = ["13af4035", "715018a6", "79ba5097", "f2fde38b"]
FIXTURE_SWEEP = "a63992aa"


def fixture(version):
    artifact = ROOT / "out" / "Vault.sol" / f"VaultV{version}.json"
    return bytes.fromhex(json.loads(artifact.read_text())["deployedBytecode"]["object"][2:])


def examples(rng, fixtures, count):
    features, labels = [], []
    for index in range(count):
        family = index % 6
        base = b"" if family >= 3 else fixtures[family]
        noise = bytes(rng.choice(BENIGN, size=int(rng.integers(20, 400))).tolist())
        random_selector = int(rng.integers(0, 2**32))
        padding = noise + b"\x63" + random_selector.to_bytes(4, byteorder="big")
        padding += b"\xf1" * int(rng.integers(0, 4))
        safe = family in (0, 1, 3)
        if family == 4:
            padding += bytes([int(rng.choice([0xF4, 0xFF]))]) * int(rng.integers(1, 7))
        if family == 5:
            selector = str(rng.choice(OWNERSHIP + [FIXTURE_SWEEP]))
            padding += b"\x63" + bytes.fromhex(selector)
        features.append(extract(base + padding)[0])
        labels.append(int(safe))
    return np.array(features), np.array(labels)


def fit(rng, x, y):
    width = 16
    w1 = rng.normal(0, 0.15, (len(FEATURES), width))
    b1 = np.zeros(width)
    w2 = rng.normal(0, 0.15, width)
    b2 = 0.0
    for _ in range(220):
        order = rng.permutation(len(y))
        for start in range(0, len(y), 128):
            indices = order[start:start + 128]
            batch = x[indices]
            hidden = batch @ w1 + b1
            activation = np.maximum(0, hidden)
            probability = 1 / (1 + np.exp(-np.clip(activation @ w2 + b2, -40, 40)))
            residual = (probability - y[indices]) / len(indices)
            gradient = (residual[:, None] * w2) * (hidden > 0)
            rate = 0.12
            w2 -= rate * (activation.T @ residual + 0.0004 * w2)
            b2 -= rate * residual.sum()
            w1 -= rate * (batch.T @ gradient + 0.0004 * w1)
            b1 -= rate * gradient.sum(axis=0)

    return {
        "schema": 1,
        "threshold": THRESHOLD,
        "w1": w1.round(10).tolist(),
        "b1": b1.round(10).tolist(),
        "w2": w2.round(10).tolist(),
        "b2": round(float(b2), 10),
    }


def main():
    rng = np.random.default_rng(2481)
    fixtures = [fixture(version) for version in range(1, 4)]
    x, y = examples(rng, fixtures, 3600)
    valid_x, valid_y = examples(rng, fixtures, 600)
    weights = fit(rng, x, y)
    hidden = np.maximum(0, valid_x @ np.array(weights["w1"]) + weights["b1"])
    raw = 1 / (1 + np.exp(-(hidden @ np.array(weights["w2"]) + weights["b2"])))
    passed = np.count_nonzero((np.floor(10_000 * raw + 0.5) >= THRESHOLD) == valid_y)
    print(f"Synthetic holdout correct at {THRESHOLD} bps: {passed}/{len(valid_y)}")
    for version, code in enumerate(fixtures, 1):
        result = evaluate(code, weights)
        print(f"V{version}: safe={result['safe']}, score={result['score']}")
        if result["safe"] != (version != 3):
            raise SystemExit("Fixture classification failed")
    (HERE / "weights.json").write_text(json.dumps(weights, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
