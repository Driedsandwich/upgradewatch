"""Offline feature extraction and inference. Scores measure the model's preference for safe."""
import argparse
import json
import re
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
SELECTORS = json.loads((HERE / "selectors.json").read_text())
RISK_OPCODES = {"SELFDESTRUCT": 0xFF, "DELEGATECALL": 0xF4, "CALL": 0xF1}
OUTFLOW_PATTERNS = ["pattern.fixedTokenRecipient", "pattern.callerCheckBeforeBalanceTransfer"]
THRESHOLD = 8000
FEATURES = (
    [f"opcode.0x{n:02x}.frequency" for n in range(256)]
    + [f"count.{name}" for name in RISK_OPCODES]
    + [f"selector.{signature}" for signature in SELECTORS.values()]
    + OUTFLOW_PATTERNS
)


def outflow_patterns(instructions):
    fixed_recipient = caller_checked_balance_transfer = False
    for i, instruction in enumerate(instructions):
        # Look for ERC-20 transfer(address,uint256) calldata setup and a nearby CALL.
        if instruction != (0x63, "a9059cbb"):
            continue
        after = instructions[i + 1:i + 25]
        call = next((j for j, (op, _) in enumerate(after) if op == 0xF1), None)
        if call is None:
            continue
        for j in range(call - 5):
            _, recipient = after[j + 1]
            fixed_recipient |= (
                after[j][0] == 0x52 and 2 <= len(recipient) <= 40 and int(recipient, 16) != 0
                and after[j + 2] == (0x60, "04") and 0x80 <= after[j + 3][0] <= 0x8F
                and after[j + 4][0] == 0x01 and after[j + 5][0] == 0x52
            )
        before = instructions[max(0, i - 128):i]
        ops = [op for op, _ in before]
        for j, item in enumerate(before):
            if item != (0x63, "70a08231") or 0xFA not in ops[j + 1:j + 41]:
                continue
            caller_checked_balance_transfer |= any(
                op == 0x33 and ops[k + 1] in (0x03, 0x14) and 0x57 in ops[k + 2:k + 6]
                and 0xFA in ops[max(0, k - 32):k]
                for k, op in enumerate(ops[:j])
            )
    return [int(fixed_recipient), int(caller_checked_balance_transfer)]


def extract(code):
    counts = np.zeros(256, dtype=np.int64)
    selectors = set()
    instructions = []
    offset = 0
    while offset < len(code):
        opcode = code[offset]
        counts[opcode] += 1
        width = opcode - 0x5F if 0x60 <= opcode <= 0x7F else 0
        end = offset + 1 + width
        operand = code[offset + 1:end].hex() if end <= len(code) else ""
        instructions.append((opcode, operand))
        if opcode == 0x63 and operand:
            selectors.add("0x" + operand)
        offset = end

    explicit = {name: int(counts[opcode]) for name, opcode in RISK_OPCODES.items()}
    vector = np.concatenate([
        counts / max(1, int(counts.sum())),
        [min(count, 8) / 8 for count in explicit.values()],
        [int(selector in selectors) for selector in SELECTORS],
        outflow_patterns(instructions),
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
    if weights["schema"] != 2 or weights["threshold"] != THRESHOLD or len(weights["w1"]) != len(FEATURES):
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
