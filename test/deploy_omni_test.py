#!/usr/bin/env python3
"""Run the deployment script in a temporary copy with local Forge and Cast stubs."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BASE_RPC = "https://base.invalid"
LASNA_RPC = "https://lasna.invalid"
MOCK_KEY = "mock-deployer-key"
MIN_CREATION_GAS = 1_968_493
CONTRACTS = {
    "credits": "src/Vault.sol:DemoCredits",
    "vaultV1": "src/Vault.sol:VaultV1",
    "vaultV2": "src/Vault.sol:VaultV2",
    "vaultV3": "src/Vault.sol:VaultV3",
    "vault": "src/Vault.sol:VaultProxy",
    "verdictRegistry": "src/VerdictRegistry.sol:VerdictRegistry",
    "reactive": "src/UpgradeWatchReactive.sol:UpgradeWatchReactive",
    "depositManager": "src/DepositManager.sol:DepositManager",
}
SENDS = ("setDestination", "fundReactive", "fundCallback")
STAGES = (*CONTRACTS, *SENDS)


def address(number):
    return f"0x{number:040x}"


def contract_address(stage):
    return address(100 + STAGES.index(stage))


def transaction(stage):
    return f"0x{1 + STAGES.index(stage):064x}"


def run_stub(tool, *args):
    with Path(os.environ["MOCK_CALLS"]).open("a") as log:
        print(json.dumps([tool, *args]), file=log)

    def option(name):
        return args[args.index(name) + 1]

    if "--rpc-url" in args and option("--rpc-url") not in (BASE_RPC, LASNA_RPC):
        sys.exit("Unexpected RPC URL in deployment test")
    if "--private-key" in args and option("--private-key") != MOCK_KEY:
        sys.exit("Unexpected key in deployment test")

    if tool == "forge" and args[0] == "create":
        stage = next(name for name, contract in CONTRACTS.items() if contract == args[1])
        if stage == "reactive":
            limit = int(option("--gas-limit"))
            if limit < MIN_CREATION_GAS:
                sys.exit(f"Mock Forge: reactive creation gas limit {limit} is below {MIN_CREATION_GAS}")
        print(json.dumps({"deployedTo": contract_address(stage), "transactionHash": transaction(stage)}))
    elif tool == "cast" and args[:2] == ("wallet", "address"):
        print(address(1))
    elif tool == "cast" and args[0] == "chain-id":
        print({BASE_RPC: 84532, LASNA_RPC: 5318007}[option("--rpc-url")])
    elif tool == "cast" and args[0] == "code":
        print("0x6000")
    elif tool == "cast" and args[0] == "receipt":
        stage = next(name for name in STAGES if transaction(name) == args[1])
        if stage == os.environ.get("MOCK_MISSING_RECEIPT"):
            sys.exit(f"Mock Cast: receipt unavailable for {stage}")
        print(json.dumps({"status": "0x1", "blockNumber": "0x64"}))
    elif tool == "cast" and args[0] == "to-dec":
        print(int(args[1], 16))
    elif tool == "cast" and args[0] == "send":
        if "setDestination(address)" in args:
            print(transaction("setDestination"))
        elif "depositTo(address)" in args:
            print(transaction("fundReactive" if option("--rpc-url") == LASNA_RPC else "fundCallback"))
        else:
            sys.exit("Unexpected send in deployment test")
    else:
        sys.exit("Unexpected command in deployment test")


class DeployOmniTest(unittest.TestCase):
    def setUp(self):
        self.repo = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for directory in ("script", "config"):
            (self.repo / directory).mkdir()
        for filename in ("script/deploy-omni.sh", "config/chains.json"):
            shutil.copyfile(ROOT / filename, self.repo / filename)
        bin_dir = self.repo / "bin"
        bin_dir.mkdir()
        for tool in ("forge", "cast"):
            (bin_dir / tool).symlink_to(Path(__file__).resolve())
        self.calls = self.repo / "calls.jsonl"
        self.record = self.repo / "deployments/lasna-omni.json"
        self.env = {
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "MOCK_CALLS": str(self.calls),
            "BASE_SEPOLIA_RPC_URL": BASE_RPC,
            "LASNA_RPC_URL": LASNA_RPC,
            "DEPLOYER_PRIVATE_KEY": MOCK_KEY,
            "UPGRADE_ADMIN_ADDRESS": address(2),
            "REVIEWER_ADDRESS": address(3),
        }

    def deploy(self, **overrides):
        self.calls.write_text("")
        return subprocess.run(
            ["bash", "script/deploy-omni.sh"], cwd=self.repo,
            env={**self.env, **overrides}, capture_output=True, text=True, timeout=30,
        )

    def broadcasts(self):
        calls = (json.loads(line) for line in self.calls.read_text().splitlines())
        return [call for call in calls if call[:2] in (["forge", "create"], ["cast", "send"])]

    def expected_broadcasts(self, limit):
        chains = json.loads((self.repo / "config/chains.json").read_text())
        proxy = chains["destinations"]["baseSepolia"]["callbackProxy"]
        system = chains["reactive"]["systemContract"]
        credits = contract_address("credits")
        vault = contract_address("vault")
        registry = contract_address("verdictRegistry")
        reactive = contract_address("reactive")
        manager = contract_address("depositManager")
        constructors = {
            "credits": [address(1), "1000"],
            "vaultV1": [credits],
            "vaultV2": [credits],
            "vaultV3": [credits],
            "vault": [contract_address("vaultV1"), address(2)],
            "verdictRegistry": [vault, address(3)],
            "reactive": [vault, registry, "101"],
            "depositManager": [vault, credits, registry, proxy, reactive, address(1), contract_address("vaultV2")],
        }
        legacy = ["--legacy", "--gas-price", "100gwei"]
        calls = []
        for stage, contract in CONTRACTS.items():
            rpc = LASNA_RPC if stage == "reactive" else BASE_RPC
            options = ["--broadcast", "--json", "--rpc-url", rpc, "--private-key", MOCK_KEY]
            if stage == "reactive":
                options += [*legacy, "--gas-limit", str(limit)]
            calls.append(["forge", "create", contract, *options, "--constructor-args", *constructors[stage]])

        sends = [
            (LASNA_RPC, "0", reactive, "setDestination(address)", manager),
            (LASNA_RPC, "100000000000000000", system, "depositTo(address)", reactive),
            (BASE_RPC, "10000000000000000", proxy, "depositTo(address)", manager),
        ]
        for rpc, value, recipient, signature, beneficiary in sends:
            options = ["--rpc-url", rpc, "--private-key", MOCK_KEY, "--value", value]
            if rpc == LASNA_RPC:
                options += legacy
            calls.append(["cast", "send", *options, "--async", recipient, signature, beneficiary])
        return calls

    def assert_recorded(self, *stages):
        record = json.loads(self.record.read_text())
        self.assertEqual(record["firstWatchedBlock"], 101)
        self.assertEqual(record["transactions"], {stage: transaction(stage) for stage in stages})
        self.assertEqual(record["contracts"], {
            stage: {"address": contract_address(stage), "blockNumber": 100}
            for stage in stages if stage in CONTRACTS
        })
        self.assertEqual(list(self.record.parent.iterdir()), [self.record])

    def test_default_reactive_creation_gas_completes_deployment(self):
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.broadcasts(), self.expected_broadcasts(2_500_000))
        self.assert_recorded(*STAGES)

    def test_positive_override_completes_deployment(self):
        result = self.deploy(REACTIVE_CREATION_GAS_LIMIT="2100000")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.broadcasts(), self.expected_broadcasts(2_100_000))
        self.assert_recorded(*STAGES)

    def test_insufficient_override_stops_at_reactive_creation(self):
        result = self.deploy(REACTIVE_CREATION_GAS_LIMIT=str(MIN_CREATION_GAS - 1))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Mock Forge: reactive creation gas limit 1968492 is below 1968493", result.stderr)
        self.assertEqual(self.broadcasts(), self.expected_broadcasts(MIN_CREATION_GAS - 1)[:7])
        self.assert_recorded(*STAGES[:6])

    def test_invalid_overrides_fail_before_chain_checks_or_broadcasts(self):
        for invalid in ("0", "-1", "invalid", ""):
            with self.subTest(invalid=invalid):
                result = self.deploy(REACTIVE_CREATION_GAS_LIMIT=invalid)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("REACTIVE_CREATION_GAS_LIMIT must be a positive integer.", result.stderr)
                self.assertEqual(self.calls.read_text(), "")
                self.assertFalse(self.record.parent.exists())

    def test_interrupted_send_keeps_transaction_for_retry(self):
        result = self.deploy(MOCK_MISSING_RECEIPT="fundReactive")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Mock Cast: receipt unavailable for fundReactive", result.stderr)
        self.assertEqual(self.broadcasts(), self.expected_broadcasts(2_500_000)[:-1])
        self.assert_recorded(*STAGES[:-1])

        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.broadcasts(), self.expected_broadcasts(2_500_000)[-1:])
        self.assert_recorded(*STAGES)


if __name__ == "__main__":
    tool = Path(sys.argv[0]).name
    if tool in ("forge", "cast"):
        run_stub(tool, *sys.argv[1:])
    else:
        unittest.main()
