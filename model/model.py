"""Offline feature extraction and inference. Scores measure the model's preference for safe."""
import argparse
import json
import re
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
SELECTORS = json.loads((HERE / "selectors.json").read_text())
RISK_OPCODES = {"SELFDESTRUCT": 0xFF, "DELEGATECALL": 0xF4, "CALL": 0xF1}
THRESHOLD = 8000
FEATURES = (
    [f"opcode.0x{n:02x}.frequency" for n in range(256)]
    + [f"count.{name}" for name in RISK_OPCODES]
    + [f"selector.{signature}" for signature in SELECTORS.values()]
)


def extract(code):
    counts = np.zeros(256, dtype=np.int64)
    selectors = set()
    offset = 0
    while offset < len(code):
        opcode = code[offset]
        counts[opcode] += 1
        if opcode == 0x63 and offset + 5 <= len(code):
            selectors.add("0x" + code[offset + 1:offset + 5].hex())
        offset += 1 + (opcode - 0x5F if 0x60 <= opcode <= 0x7F else 0)

    explicit = {name: int(counts[opcode]) for name, opcode in RISK_OPCODES.items()}
    vector = np.concatenate([
        counts / max(1, int(counts.sum())),
        [min(count, 8) / 8 for count in explicit.values()],
        [int(selector in selectors) for selector in SELECTORS],
    ])
    return vector, explicit, sorted(selectors)


def _probability(logit):
    return float(1 / (1 + np.exp(-np.clip(logit, -40, 40))))


def evaluate(code, weights):
    if not code:
        raise ValueError("Runtime bytecode is empty")
    vector, counts, selectors = extract(code)
    w1, b1, w2 = (np.array(weights[key]) for key in ("w1", "b1", "w2"))
    hidden = vector @ w1 + b1
    probability = _probability(np.maximum(hidden, 0) @ w2 + weights["b2"])
    score = int(np.floor(10_000 * probability + 0.5))
    effects = []
    for index in np.flatnonzero(vector):
        value = vector[index]
        without = _probability(np.maximum(hidden - value * w1[index], 0) @ w2 + weights["b2"])
        impact = int(np.floor(10_000 * (probability - without) + 0.5))
        if impact:
            effects.append({"feature": FEATURES[index], "impactBps": impact})
    effects.sort(key=lambda effect: (-abs(effect["impactBps"]), effect["feature"]))
    return {
        "safe": score >= weights["threshold"],
        "score": score,
        "threshold": weights["threshold"],
        "opcodeCounts": counts,
        "push4Selectors": selectors,
        "influentialFeatures": effects[:6],
    }


def load_weights(path=HERE / "weights.json"):
    weights = json.loads(path.read_text())
    if weights["schema"] != 1 or weights["threshold"] != THRESHOLD or len(weights["w1"]) != len(FEATURES):
        raise ValueError("Unsupported weights")
    return weights


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("bytecode", help="0x-prefixed runtime bytecode")
    args = parser.parse_args()
    if not re.fullmatch(r"0x(?:[a-fA-F0-9]{2})+", args.bytecode):
        parser.error("Expected nonempty 0x-prefixed runtime bytecode")
    print(json.dumps(evaluate(bytes.fromhex(args.bytecode[2:]), load_weights())))


if __name__ == "__main__":
    main()
