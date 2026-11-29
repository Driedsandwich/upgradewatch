// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script} from "forge-std/Script.sol";
import {DepositManager} from "../src/DepositManager.sol";
import {VaultProxy} from "../src/Vault.sol";

abstract contract TestnetDeployment is Script {
    error WrongChain(uint256 expected, uint256 actual);

    function _chainConfig() internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), "/config/chains.json"));
    }

    function _requireChain(uint256 expected) internal view {
        if (block.chainid != expected) revert WrongChain(expected, block.chainid);
    }
}

contract SeedDemo is TestnetDeployment {
    function run() external {
        _requireChain(vm.parseJsonUint(_chainConfig(), ".destinations.baseSepolia.chainId"));
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        DepositManager manager = DepositManager(payable(vm.envAddress("DEPOSIT_MANAGER_ADDRESS")));
        uint256 amount = vm.envUint("DEMO_CREDITS");

        vm.startBroadcast(key);
        manager.credits().approve(address(manager), amount);
        manager.seed(amount);
        vm.stopBroadcast();
    }
}

contract UpgradeDemo is TestnetDeployment {
    function run() external {
        _requireChain(vm.parseJsonUint(_chainConfig(), ".destinations.baseSepolia.chainId"));
        uint256 key = vm.envUint("UPGRADE_PRIVATE_KEY");
        VaultProxy vault = VaultProxy(vm.envAddress("VAULT_ADDRESS"));
        address implementation = vm.envAddress("NEXT_IMPLEMENTATION");

        vm.startBroadcast(key);
        vault.upgradeTo(implementation);
        vm.stopBroadcast();
    }
}
