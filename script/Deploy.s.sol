// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {DepositManager} from "../src/DepositManager.sol";
import {UpgradeWatchReactive} from "../src/UpgradeWatchReactive.sol";
import {VerdictRegistry} from "../src/VerdictRegistry.sol";
import {DemoCredits, VaultProxy, VaultV1, VaultV2, VaultV3} from "../src/Vault.sol";

abstract contract TestnetDeployment is Script {
    address internal constant REACTIVE_SERVICE = 0x0000000000000000000000000000000000fffFfF;

    error WrongChain(uint256 expected, uint256 actual);
    error MissingService(address service);
    error SharedRoleKey();

    function _chainConfig() internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), "/config/chains.json"));
    }

    function _requireChain(uint256 expected) internal view {
        if (block.chainid != expected) revert WrongChain(expected, block.chainid);
    }
}

contract DeployBase is TestnetDeployment {
    function run()
        external
        returns (
            DemoCredits credits,
            VaultV1 v1,
            VaultV2 v2,
            VaultV3 v3,
            VaultProxy vault,
            VerdictRegistry registry,
            DepositManager manager
        )
    {
        string memory config = _chainConfig();
        _requireChain(vm.parseJsonUint(config, ".destinations.baseSepolia.chainId"));
        address callbackProxy = vm.parseJsonAddress(config, ".destinations.baseSepolia.callbackProxy");
        if (callbackProxy.code.length == 0) revert MissingService(callbackProxy);

        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address depositor = vm.addr(key);
        address admin = vm.envAddress("UPGRADE_ADMIN_ADDRESS");
        address reviewer = vm.envAddress("REVIEWER_ADDRESS");
        if (admin == reviewer || admin == depositor || reviewer == depositor) revert SharedRoleKey();
        uint256 funding = vm.envOr("BASE_CALLBACK_TOPUP_WEI", uint256(0));

        vm.startBroadcast(key);
        credits = new DemoCredits(depositor, 1_000);
        v1 = new VaultV1(credits);
        v2 = new VaultV2(credits);
        v3 = new VaultV3(credits);
        vault = new VaultProxy(address(v1), admin);
        registry = new VerdictRegistry(vault, reviewer);
        manager = new DepositManager{value: funding}(vault, credits, registry, callbackProxy, depositor, address(v2));
        vm.stopBroadcast();
    }
}

contract DeployReactive is TestnetDeployment {
    function run() external returns (UpgradeWatchReactive reactive) {
        _requireChain(vm.parseJsonUint(_chainConfig(), ".reactive.chainId"));
        if (REACTIVE_SERVICE.code.length == 0) revert MissingService(REACTIVE_SERVICE);

        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address vault = vm.envAddress("VAULT_ADDRESS");
        address registry = vm.envAddress("VERDICT_REGISTRY_ADDRESS");
        address manager = vm.envAddress("DEPOSIT_MANAGER_ADDRESS");
        uint256 firstWatchedBlock = vm.envUint("FIRST_WATCHED_BLOCK");
        uint256 funding = vm.envOr("LASNA_TOPUP_WEI", uint256(0));

        vm.startBroadcast(key);
        reactive = new UpgradeWatchReactive{value: funding}(vault, registry, manager, firstWatchedBlock);
        vm.stopBroadcast();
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
