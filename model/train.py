"""Fit a small ReLU network on deterministic synthetic examples and fixture variants."""
import json

import numpy as np

from model import FEATURES, HERE, THRESHOLD, extract

ROOT = HERE.parent
BENIGN = [0x00, 0x01, 0x10, 0x14, 0x20, 0x34, 0x50, 0x51, 0x52, 0x54, 0x55, 0x5B, 0x80, 0x90, 0xF3, 0xFD]
OWNERSHIP = ["13af4035", "715018a6", "79ba5097", "f2fde38b"]


def fixture(version):
    artifact = ROOT / "out" / "Vault.sol" / f"VaultV{version}.json"
    return bytes.fromhex(json.loads(artifact.read_text())["deployedBytecode"]["object"][2:])


def transfer_snippet(rng, fixed_recipient, checked_balance):
    # Byte sequences for pattern training, with a random literal or the caller as recipient.
    prefix = b""
    if checked_balance:
        comparison = int(rng.choice([0x03, 0x14]))
        prefix = bytes([0x30, 0x5A, 0xFA, 0x33, comparison, 0x60, 0x10, 0x57])
        prefix += bytes.fromhex("6370a0823160e01b81523060048301525afa")
    recipient = b"\x33"
    if fixed_recipient:
        width = int(rng.integers(1, 21))
        recipient = bytes([0x5F + width]) + rng.bytes(width - 1) + b"\x01"
    return prefix + bytes.fromhex("63a9059cbb60e01b8452") + recipient + bytes.fromhex("60048501525af1")


def examples(rng, fixtures, count):
    features, labels = [], []
    for index in range(count):
        family = index % 9
        base = fixtures[family] if family < len(fixtures) else b""
        noise = bytes(rng.choice(BENIGN, size=int(rng.integers(20, 400))).tolist())
        random_selector = int(rng.integers(0, 2**32))
        padding = noise + b"\x63" + random_selector.to_bytes(4, byteorder="big")
        padding += b"\xf1" * int(rng.integers(0, 4))
        safe = family < 4
        if family == 2:
            base = transfer_snippet(rng, False, False)
        if family == 4:
            padding += bytes([int(rng.choice([0xF4, 0xFF]))]) * int(rng.integers(1, 7))
        if family == 5:
            selector = str(rng.choice(OWNERSHIP))
            padding += b"\x63" + bytes.fromhex(selector)
        if family >= 6:
            base = transfer_snippet(rng, family in (6, 8), family in (7, 8))
            variant = int(rng.integers(0, len(fixtures) + 1))
            if variant:
                base = fixtures[variant - 1] + base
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
        "schema": 2,
        "threshold": THRESHOLD,
        "w1": w1.round(10).tolist(),
        "b1": b1.round(10).tolist(),
        "w2": w2.round(10).tolist(),
        "b2": round(float(b2), 10),
    }


def main():
    rng = np.random.default_rng(2481)
    fixtures = [fixture(version) for version in (1, 2)]
    x, y = examples(rng, fixtures, 3600)
    valid_x, valid_y = examples(rng, fixtures, 600)
    weights = fit(rng, x, y)
    hidden = np.maximum(0, valid_x @ np.array(weights["w1"]) + weights["b1"])
    raw = 1 / (1 + np.exp(-(hidden @ np.array(weights["w2"]) + weights["b2"])))
    passed = np.count_nonzero((np.floor(10_000 * raw + 0.5) >= THRESHOLD) == valid_y)
    print(f"Synthetic holdout correct at {THRESHOLD} bps: {passed}/{len(valid_y)}")
    (HERE / "weights.json").write_text(json.dumps(weights, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
