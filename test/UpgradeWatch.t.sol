// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {IPayer} from "reactive-lib/interfaces/IPayer.sol";
import {DepositManager} from "../src/DepositManager.sol";
import {DemoCredits, VaultProxy, VaultV1, VaultV2, VaultV3} from "../src/Vault.sol";
import {VerdictRegistry} from "../src/VerdictRegistry.sol";
import {UpgradeWatchReactive} from "../src/UpgradeWatchReactive.sol";

// The pinned forge-std predates these cheatcode names.
interface VmGas {
    function cool(address account) external;
    function snapshotState() external returns (uint256);
    function revertToState(uint256 snapshotId) external returns (bool);
}

abstract contract MockBilling {
    error OutstandingDebt();

    mapping(address => uint256) public debt;

    receive() external payable {
        require(msg.value <= debt[msg.sender], "overpayment");
        debt[msg.sender] -= msg.value;
    }

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    function _requirePaid(address beneficiary) internal view {
        if (debt[beneficiary] > 0) revert OutstandingDebt();
    }
}

contract MockSystem is MockBilling {
    struct Subscription {
        uint256 chain;
        address emitter;
        uint256[4] topics;
    }

    mapping(address => Subscription[]) private subscriptions;

    function subscribe(uint256 chain, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        subscriptions[msg.sender].push(Subscription(chain, emitter, [topic0, topic1, topic2, topic3]));
    }

    function filters(address subscriber) external view returns (Subscription[] memory) {
        return subscriptions[subscriber];
    }

    function dispatch(address subscriber, IReactive reactiveVm, IReactive.LogRecord calldata log) external {
        _requirePaid(subscriber);
        reactiveVm.react(log);
    }
}

contract MockCallbackProxy is MockBilling {
    uint256 public constant DELIVERY_FEE = 1 wei;
    uint64 public overhead;
    uint256 public feesCollected;

    function setOverhead(uint64 fixedOverhead) external {
        overhead = fixedOverhead;
    }

    function deliver(address destination, uint64 gasLimit, bytes memory payload, address rvmId)
        external
        returns (uint256 used)
    {
        _requirePaid(destination);
        require(gasLimit > overhead && payload.length >= 36, "invalid callback");
        uint256 forwarded = gasLimit - overhead;
        assembly ("memory-safe") {
            mstore(add(payload, 36), rvmId)
        }
        uint256 beforeCall = gasleft();
        (bool ok, bytes memory result) = destination.call{gas: forwarded}(payload);
        used = beforeCall - gasleft();
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
        debt[destination] = DELIVERY_FEE;
        IPayer(payable(destination)).pay(DELIVERY_FEE);
        feesCollected += DELIVERY_FEE;
    }
}

contract NoopWithdrawal {
    function withdrawAll() external {}
}

abstract contract Fixture is Test {
    VmGas internal constant GAS_VM = VmGas(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 internal constant CHAIN = 84532;
    uint64 internal constant CALLBACK_GAS = 1_000_000;
    address internal constant SERVICE = 0x0000000000000000000000000000000000fffFfF;
    address internal constant CALLBACK_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
    address internal constant ADMIN = address(0xA11CE);
    address internal constant REVIEWER = address(0xB0B);
    address internal constant OUTSIDER = address(0xBAD);
    uint256 internal constant AMOUNT = 100;
    uint256 internal constant START = 100;
    bytes32 internal constant UPGRADED = keccak256("Upgraded(address)");
    bytes32 internal constant VERDICT = keccak256("Verdict(address,bool,uint16)");
    bytes32 internal constant CALLBACK = keccak256("Callback(uint256,address,uint64,bytes)");
    bytes32 internal constant REVIEW = keccak256("reviewRequested(address,uint256,bytes32)");
    uint256 internal constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    DemoCredits internal credits;
    VaultProxy internal vault;
    VerdictRegistry internal registry;
    DepositManager internal manager;
    UpgradeWatchReactive internal network;
    UpgradeWatchReactive internal reactVm;
    MockSystem internal system;
    MockCallbackProxy internal callbackProxy;
    address internal v1;
    address internal v2;
    address internal v3;

    function setUp() public virtual {
        vm.roll(START - 1);
        credits = new DemoCredits(address(this), AMOUNT + 1);
        v1 = address(new VaultV1(credits));
        v2 = address(new VaultV2(credits));
        v3 = address(new VaultV3(credits));
        vault = new VaultProxy(v1, ADMIN);
        registry = new VerdictRegistry(vault, REVIEWER);
        vm.etch(CALLBACK_PROXY, address(new MockCallbackProxy()).code);
        callbackProxy = MockCallbackProxy(payable(CALLBACK_PROXY));
        callbackProxy.setOverhead(75_000);
        manager =
            new DepositManager{value: 1 ether}(vault, credits, registry, address(callbackProxy), address(this), v2);
        reactVm = new UpgradeWatchReactive(address(vault), address(registry), address(manager), START);
        vm.etch(SERVICE, address(new MockSystem()).code);
        system = MockSystem(payable(SERVICE));
        network = new UpgradeWatchReactive(address(vault), address(registry), address(manager), START);
        network.registerSubscriptions();
        credits.approve(address(manager), AMOUNT);
        manager.seed(AMOUNT);
    }

    function _upgrade(address next) internal returns (IReactive.LogRecord memory) {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.recordLogs();
        vm.prank(ADMIN);
        vault.upgradeTo(next);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics.length, 2);
        assertEq(logs[0].topics[0], UPGRADED);
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(next))));
        return _record(logs[0]);
    }

    function _verdict(address implementation, bool safe, uint16 score) internal returns (IReactive.LogRecord memory) {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 epoch = vault.lastUpgradeBlock();
        vm.recordLogs();
        vm.prank(REVIEWER);
        registry.submit(implementation, epoch, safe, score, implementation.codehash);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], VERDICT);
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(implementation))));
        return _record(logs[0]);
    }

    function _record(Vm.Log memory log) internal view returns (IReactive.LogRecord memory) {
        uint256 height = vm.getBlockNumber();
        return IReactive.LogRecord({
            chain_id: CHAIN,
            _contract: log.emitter,
            topic_0: uint256(log.topics[0]),
            topic_1: uint256(log.topics[1]),
            topic_2: 0,
            topic_3: 0,
            data: log.data,
            block_number: height,
            op_code: 0,
            block_hash: 1,
            tx_hash: uint256(keccak256(abi.encode(height, log.emitter))),
            log_index: 0
        });
    }

    function _react(IReactive.LogRecord memory log) internal returns (Vm.Log[] memory logs, uint256 used) {
        vm.recordLogs();
        GAS_VM.cool(address(reactVm));
        uint256 beforeCall = gasleft();
        reactVm.react(log);
        used = beforeCall - gasleft();
        logs = vm.getRecordedLogs();
    }

    function _payload(Vm.Log memory log) internal view returns (bytes memory) {
        assertEq(log.emitter, address(reactVm));
        assertEq(log.topics.length, 4);
        assertEq(log.topics[0], CALLBACK);
        assertEq(uint256(log.topics[1]), CHAIN);
        assertEq(address(uint160(uint256(log.topics[2]))), address(manager));
        assertEq(uint256(log.topics[3]), CALLBACK_GAS);
        return abi.decode(log.data, (bytes));
    }

    function _deliver(bytes memory payload) internal returns (uint256) {
        _coolTargets();
        return callbackProxy.deliver(address(manager), CALLBACK_GAS, payload, address(this));
    }

    function _coolTargets() internal {
        GAS_VM.cool(vault.implementation());
        GAS_VM.cool(address(manager));
        GAS_VM.cool(address(vault));
        GAS_VM.cool(address(credits));
        GAS_VM.cool(address(registry));
    }

    function _exit(address implementation) internal returns (uint256) {
        (Vm.Log[] memory logs,) = _react(_upgrade(implementation));
        assertEq(logs.length, 2);
        return _deliver(_payload(logs[0]));
    }

    function _reenterData(address implementation, uint256 upgradeBlock, uint256 verdictBlock)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(DepositManager.reenter, (address(0), implementation, upgradeBlock, verdictBlock));
    }

    function _position() internal view returns (uint256) {
        return VaultV1(address(vault)).positions(address(manager));
    }
}

contract UpgradeWatchTest is Fixture {
    function testSubscriptionsAreExactAndOnlyOnNetworkInstance() public view {
        MockSystem.Subscription[] memory filters = system.filters(address(network));
        assertEq(filters.length, 2);
        assertEq(filters[0].emitter, address(vault));
        assertEq(filters[1].emitter, address(registry));
        assertEq(filters[0].topics[0], uint256(UPGRADED));
        assertEq(filters[1].topics[0], uint256(VERDICT));
        for (uint256 i; i < filters.length; ++i) {
            assertEq(filters[i].chain, CHAIN);
            for (uint256 k = 1; k < 4; ++k) assertEq(filters[i].topics[k], IGNORE);
        }
        assertEq(system.filters(address(reactVm)).length, 0);
    }

    function testReactiveDeploymentUnderLocalGasBudget() public {
        GAS_VM.cool(SERVICE);
        uint256 beforeCreate = gasleft();
        UpgradeWatchReactive instance =
            new UpgradeWatchReactive(address(vault), address(registry), address(manager), START);
        uint256 creationGas = beforeCreate - gasleft();
        assertEq(system.filters(address(instance)).length, 0);
        uint256 beforeRegister = gasleft();
        instance.registerSubscriptions();
        uint256 registrationGas = beforeRegister - gasleft() + 21_064;
        assertEq(system.filters(address(instance)).length, 2);
        assertLt(registrationGas, 900_000);
        console2.log("Gas: local subscription registration including calldata estimate", registrationGas);

        bytes memory creationInput = abi.encodePacked(
            type(UpgradeWatchReactive).creationCode,
            abi.encode(address(vault), address(registry), address(manager), START)
        );
        uint256 intrinsic = 21_000;
        for (uint256 i; i < creationInput.length; ++i) {
            intrinsic += creationInput[i] == 0 ? 4 : 16;
        }
        assertLt(creationGas + intrinsic, 900_000);
        console2.log("Gas: local reactive deployment including calldata estimate", creationGas + intrinsic);
    }

    function testDepositorCanClaimExitedCredits() public {
        _exit(v3);
        vm.expectRevert(DepositManager.UnauthorizedDepositor.selector);
        vm.prank(OUTSIDER);
        manager.claimExited(AMOUNT);
        manager.claimExited(40);
        assertEq(credits.balanceOf(address(this)), 41);
        assertEq(credits.balanceOf(address(manager)), 60);

        _exit(v2);
        (Vm.Log[] memory logs,) = _react(_verdict(v2, true, 9_000));
        _deliver(_payload(logs[0]));
        assertEq(_position(), 60);
        assertEq(credits.balanceOf(address(this)), 41);
    }

    function testRegistrationRequiresDeployerAndNetworkInstance() public {
        UpgradeWatchReactive instance =
            new UpgradeWatchReactive(address(vault), address(registry), address(manager), START);
        vm.expectRevert(UpgradeWatchReactive.RegistrationUnavailable.selector);
        vm.prank(OUTSIDER);
        instance.registerSubscriptions();
        instance.registerSubscriptions();
        vm.expectRevert(UpgradeWatchReactive.RegistrationUnavailable.selector);
        instance.registerSubscriptions();
        vm.expectRevert(bytes("Reactive Network only"));
        reactVm.registerSubscriptions();
    }

    function testHappyPathV2AndGas() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        (Vm.Log[] memory logs, uint256 upgradeGas) = _react(upgrade);
        assertEq(logs.length, 2);
        assertEq(logs[1].topics[0], REVIEW);
        assertEq(address(uint160(uint256(logs[1].topics[1]))), v2);
        assertEq(uint256(logs[1].topics[2]), upgrade.block_number);
        assertEq(uint256(logs[1].topics[3]), upgrade.tx_hash);
        bytes memory exitCall = _payload(logs[0]);
        assertEq(exitCall, abi.encodeCall(DepositManager.exit, (address(0), v2, upgrade.block_number)));

        uint256 exitGas = _deliver(exitCall);
        assertEq(manager.exitedUpgradeBlock(), upgrade.block_number);
        assertEq(_position(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);

        IReactive.LogRecord memory verdict = _verdict(v2, true, 8_000);
        (Vm.Log[] memory verdictLogs, uint256 verdictGas) = _react(verdict);
        assertEq(verdictLogs.length, 1);
        bytes memory reenterCall = _payload(verdictLogs[0]);
        assertEq(reenterCall, _reenterData(v2, upgrade.block_number, verdict.block_number));

        uint256 reenterGas = _deliver(reenterCall);
        assertEq(_position(), AMOUNT);
        assertEq(credits.balanceOf(address(manager)), 0);
        assertEq(manager.reenteredUpgradeBlock(), upgrade.block_number);
        assertEq(credits.allowance(address(manager), address(vault)), 0);
        assertEq(callbackProxy.feesCollected(), 2 * callbackProxy.DELIVERY_FEE());
        assertEq(address(callbackProxy).balance, callbackProxy.feesCollected());
        assertEq(address(manager).balance, 1 ether - callbackProxy.feesCollected());
        assertEq(callbackProxy.debt(address(manager)), 0);

        console2.log("Gas: react(Upgraded) external call", upgradeGas);
        console2.log("Gas: exit callback target call", exitGas);
        console2.log("Gas: react(Verdict) external call", verdictGas);
        console2.log("Gas: reenter callback target call", reenterGas);

        _deliver(exitCall);
        _deliver(reenterCall);
        assertEq(_position(), AMOUNT);
        (logs,) = _react(verdict);
        assertEq(logs.length, 0);
    }

    function testCallbackOverheadBreaksOldReentryBudget() public {
        _exit(v2);
        uint256 epoch = vault.lastUpgradeBlock();
        (Vm.Log[] memory logs,) = _react(_verdict(v2, true, 9_000));
        bytes memory payload = _payload(logs[0]);

        callbackProxy.setOverhead(75_000);
        _coolTargets();
        vm.expectRevert(bytes(""));
        callbackProxy.deliver(address(manager), 200_000, payload, address(this));
        assertEq(manager.reenteredUpgradeBlock(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
        assertEq(callbackProxy.feesCollected(), callbackProxy.DELIVERY_FEE());

        uint256 snapshot = GAS_VM.snapshotState();
        callbackProxy.setOverhead(0);
        _coolTargets();
        callbackProxy.deliver(address(manager), 200_000, payload, address(this));
        assertEq(manager.reenteredUpgradeBlock(), epoch);
        assertTrue(GAS_VM.revertToState(snapshot));

        _deliver(payload);
        assertEq(manager.reenteredUpgradeBlock(), epoch);
        assertEq(_position(), AMOUNT);
    }

    function testOnlyDepositorCanRecoverMissedExitAndReentry() public {
        (Vm.Log[] memory logs,) = _react(_upgrade(v2));
        uint256 epoch = vault.lastUpgradeBlock();
        bytes memory payload = _payload(logs[0]);
        callbackProxy.setOverhead(950_000);
        _coolTargets();
        vm.expectRevert(bytes(""));
        callbackProxy.deliver(address(manager), CALLBACK_GAS, payload, address(this));
        assertEq(manager.exitedUpgradeBlock(), 0);
        vm.expectRevert(DepositManager.UnauthorizedDepositor.selector);
        vm.prank(OUTSIDER);
        manager.retryExit(v2, epoch);
        manager.retryExit(v2, epoch - 1);
        assertEq(manager.exitedUpgradeBlock(), 0);
        manager.retryExit(v2, epoch);
        assertEq(manager.exitedUpgradeBlock(), epoch);

        IReactive.LogRecord memory verdict = _verdict(v2, true, 9_000);
        (logs,) = _react(verdict);
        payload = _payload(logs[0]);
        _coolTargets();
        vm.expectRevert(bytes(""));
        callbackProxy.deliver(address(manager), CALLBACK_GAS, payload, address(this));
        assertEq(manager.reenteredUpgradeBlock(), 0);
        vm.expectRevert(DepositManager.UnauthorizedDepositor.selector);
        vm.prank(OUTSIDER);
        manager.retryReentry(v2, epoch, verdict.block_number);
        manager.retryReentry(v2, epoch, verdict.block_number + 1);
        assertEq(manager.reenteredUpgradeBlock(), 0);
        manager.retryReentry(v2, epoch, verdict.block_number);
        callbackProxy.setOverhead(75_000);
        _deliver(_payload(logs[0]));
        manager.retryExit(v2, epoch);
        assertEq(_position(), AMOUNT);
        assertEq(manager.reenteredUpgradeBlock(), epoch);
    }

    function testNoopWithdrawalDoesNotCountAsExit() public {
        address noop = address(new NoopWithdrawal());
        (Vm.Log[] memory logs,) = _react(_upgrade(noop));
        bytes memory data = _payload(logs[0]);
        vm.expectRevert(DepositManager.IncompleteExit.selector);
        callbackProxy.deliver(address(manager), CALLBACK_GAS, data, address(this));
        assertEq(manager.exitedUpgradeBlock(), 0);
        assertEq(manager.depositedCredits(), AMOUNT);
        assertEq(credits.balanceOf(address(manager)), 0);
    }

    function testV3UnsafeLeavesCreditsOutside() public {
        _exit(v3);
        (Vm.Log[] memory logs,) = _react(_verdict(v3, false, 2_000));
        assertEq(logs.length, 0);
        assertEq(_position(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }

    function testFalseSafeOnV3CannotReenterUnpinnedCode() public {
        _exit(v3);
        IReactive.LogRecord memory verdict = _verdict(v3, true, 10_000);
        (Vm.Log[] memory logs,) = _react(verdict);
        assertEq(logs.length, 1);
        _deliver(_payload(logs[0]));
        manager.retryReentry(v3, vault.lastUpgradeBlock(), verdict.block_number);
        assertEq(manager.reenteredUpgradeBlock(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }

    function testCodeHashPinRejectsChangedBytecode() public {
        _exit(v2);
        (Vm.Log[] memory logs,) = _react(_verdict(v2, true, 9_000));
        vm.etch(v2, v1.code);
        _deliver(_payload(logs[0]));
        assertFalse(manager.isPinned(v2));
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }

    function testUntrustedSignerAndEmitterCannotForgeVerdict() public {
        _exit(v2);
        uint256 epoch = vault.lastUpgradeBlock();
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectRevert(VerdictRegistry.UnauthorizedReviewer.selector);
        vm.prank(OUTSIDER);
        registry.submit(v2, epoch, true, 10_000, v2.codehash);

        IReactive.LogRecord memory verdict = _verdict(v2, false, 0);
        verdict._contract = OUTSIDER;
        verdict.data = abi.encode(true, uint16(10_000));
        (Vm.Log[] memory logs,) = _react(verdict);
        assertEq(logs.length, 0);
        _deliver(_reenterData(v2, epoch, verdict.block_number));
        assertEq(_position(), 0);
    }

    function testVerdictThresholdAndMalformedInputs() public {
        _exit(v2);
        IReactive.LogRecord memory verdict = _verdict(v2, true, 7_999);
        (Vm.Log[] memory logs,) = _react(verdict);
        assertEq(logs.length, 0);
        _deliver(_reenterData(v2, vault.lastUpgradeBlock(), verdict.block_number));
        assertEq(_position(), 0);
        verdict.data = abi.encode(uint256(2), uint256(9_000));
        (logs,) = _react(verdict);
        assertEq(logs.length, 0);
        verdict.data = abi.encode(uint256(1), uint256(65_536));
        (logs,) = _react(verdict);
        assertEq(logs.length, 0);
        verdict.data = hex"01";
        (logs,) = _react(verdict);
        assertEq(logs.length, 0);
    }

    function testMalformedAndUnrelatedUpgradeInputsAreIgnored() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        upgrade.chain_id = 11155111;
        (Vm.Log[] memory logs,) = _react(upgrade);
        assertEq(logs.length, 0);
        upgrade.chain_id = CHAIN;
        upgrade._contract = OUTSIDER;
        (logs,) = _react(upgrade);
        assertEq(logs.length, 0);
        upgrade._contract = address(vault);
        upgrade.topic_1 = 1 << 160;
        (logs,) = _react(upgrade);
        assertEq(logs.length, 0);
        upgrade.topic_1 = uint160(v2);
        upgrade.block_number = START - 1;
        (logs,) = _react(upgrade);
        assertEq(logs.length, 0);
    }

    function testReactiveNetworkInstanceCannotReact() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        vm.expectRevert(bytes("VM only"));
        network.react(upgrade);
    }

    function testCallbackChecksBothProxyAndRvmId() public {
        _upgrade(v2);
        uint256 epoch = vault.lastUpgradeBlock();
        vm.expectRevert(bytes("Authorized sender only"));
        vm.prank(OUTSIDER);
        manager.exit(address(this), v2, epoch);
        vm.expectRevert(bytes("Authorized RVM ID only"));
        vm.prank(address(callbackProxy));
        manager.exit(OUTSIDER, v2, epoch);
        vm.expectRevert(bytes("Authorized sender only"));
        vm.prank(OUTSIDER);
        manager.reenter(address(this), v2, epoch, vm.getBlockNumber());
        vm.expectRevert(bytes("Authorized RVM ID only"));
        vm.prank(address(callbackProxy));
        manager.reenter(OUTSIDER, v2, epoch, vm.getBlockNumber());
        assertEq(_position(), AMOUNT);
    }

    function testStaleCallbacksCannotReenterAfterABARollback() public {
        _exit(v2);
        IReactive.LogRecord memory verdict = _verdict(v2, true, 9_000);
        (Vm.Log[] memory logs,) = _react(verdict);
        bytes memory stale = _payload(logs[0]);
        _exit(v3);
        _exit(v2);
        _deliver(stale);
        assertEq(_position(), 0);
        (logs,) = _react(verdict);
        assertEq(logs.length, 0);
        verdict = _verdict(v2, true, 9_000);
        (logs,) = _react(verdict);
        _deliver(_payload(logs[0]));
        assertEq(_position(), AMOUNT);
    }

    function testOutOfOrderUpgradeAndVerdictFailClosed() public {
        IReactive.LogRecord memory previous = _upgrade(v2);
        IReactive.LogRecord memory current = _upgrade(v3);
        (Vm.Log[] memory logs,) = _react(_verdict(v3, true, 10_000));
        assertEq(logs.length, 0);
        (logs,) = _react(current);
        _deliver(_payload(logs[0]));
        (logs,) = _react(previous);
        assertEq(logs.length, 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }

    function testReentryRequiresMatchingExitAndRegistryRecord() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        (Vm.Log[] memory logs,) = _react(upgrade);
        bytes memory exitCall = _payload(logs[0]);
        IReactive.LogRecord memory verdict = _verdict(v2, true, 9_000);
        bytes memory callData = _reenterData(v2, upgrade.block_number, verdict.block_number);
        _deliver(callData);
        assertEq(manager.reenteredUpgradeBlock(), 0);
        _deliver(exitCall);
        _deliver(_reenterData(v2, upgrade.block_number, verdict.block_number + 1));
        assertEq(manager.reenteredUpgradeBlock(), 0);
        _deliver(callData);
        assertEq(manager.reenteredUpgradeBlock(), upgrade.block_number);
    }

    function testRegistryRejectsEarlyStaleDuplicateAndBadHash() public {
        _exit(v2);
        uint256 epoch = vault.lastUpgradeBlock();
        vm.startPrank(REVIEWER);
        vm.expectRevert(VerdictRegistry.UpgradeBlockStillOpen.selector);
        registry.submit(v2, epoch, true, 9_000, v2.codehash);
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectRevert(VerdictRegistry.StaleUpgrade.selector);
        registry.submit(v2, epoch - 1, true, 9_000, v2.codehash);
        vm.expectRevert(VerdictRegistry.InvalidVerdict.selector);
        registry.submit(v2, epoch, true, 9_000, v1.codehash);
        vm.expectRevert(VerdictRegistry.InvalidVerdict.selector);
        registry.submit(v2, epoch, true, 10_001, v2.codehash);
        registry.submit(v2, epoch, true, 9_000, v2.codehash);
        vm.expectRevert(VerdictRegistry.AlreadyReviewed.selector);
        registry.submit(v2, epoch, true, 9_000, v2.codehash);
        vm.stopPrank();
    }

    function testProxyAdminERC1967SlotAndSingleUpgradePerBlock() public {
        vm.expectRevert(VaultProxy.Unauthorized.selector);
        vm.prank(OUTSIDER);
        vault.upgradeTo(v2);
        _upgrade(v2);
        bytes32 slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        assertEq(vm.load(address(vault), slot), bytes32(uint256(uint160(v2))));
        vm.expectRevert(VaultProxy.AlreadyUpgradedInBlock.selector);
        vm.prank(ADMIN);
        vault.upgradeTo(v3);
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectRevert(VaultProxy.InvalidImplementation.selector);
        vm.prank(ADMIN);
        vault.upgradeTo(address(0));
    }

    function testV2FixesOneCreditPositionDisplay() public {
        credits.approve(address(vault), 1);
        VaultV1(address(vault)).deposit(1);
        assertFalse(VaultV1(address(vault)).hasPosition(address(this)));
        _upgrade(v2);
        assertTrue(VaultV1(address(vault)).hasPosition(address(this)));
    }

    function testReactiveDebtBlocksReactionUntilCovered() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        system.setDebt(address(network), 3 wei);
        vm.expectRevert(MockBilling.OutstandingDebt.selector);
        system.dispatch(address(network), reactVm, upgrade);
        vm.deal(address(network), 2 wei);
        vm.expectRevert(bytes("Insufficient funds"));
        network.coverDebt();
        vm.deal(address(network), 3 wei);
        network.coverDebt();
        assertEq(system.debt(address(network)), 0);
        vm.recordLogs();
        system.dispatch(address(network), reactVm, upgrade);
        assertEq(vm.getRecordedLogs().length, 2);
    }

    function testCallbackDebtBlocksDeliveryUntilCovered() public {
        (Vm.Log[] memory logs,) = _react(_upgrade(v2));
        bytes memory data = _payload(logs[0]);
        callbackProxy.setDebt(address(manager), 5 wei);
        vm.expectRevert(MockBilling.OutstandingDebt.selector);
        callbackProxy.deliver(address(manager), CALLBACK_GAS, data, address(this));
        vm.deal(address(manager), 5 wei + callbackProxy.DELIVERY_FEE());
        manager.coverDebt();
        assertEq(callbackProxy.debt(address(manager)), 0);
        _deliver(data);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }
}

contract LifecycleHandler is Test {
    VaultProxy private immutable vault;
    VerdictRegistry private immutable registry;
    DepositManager private immutable manager;
    UpgradeWatchReactive private immutable reactor;
    MockCallbackProxy private immutable callbackProxy;
    address private immutable rvmId;
    address[3] private versions;
    bytes private priorExit;
    bytes private priorReentry;

    constructor(DepositManager destination, UpgradeWatchReactive reactive, address[3] memory implementations) {
        vault = destination.vault();
        registry = destination.registry();
        manager = destination;
        reactor = reactive;
        callbackProxy = MockCallbackProxy(payable(0x476F44b11F5C942c58f4c8E3d0300E5710743585));
        rvmId = msg.sender;
        versions = implementations;
    }

    function upgrade(uint8 variant, bool deliver) external {
        address implementation = versions[variant % 3];
        if (vault.implementation() == implementation) return;
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(vault.admin());
        vault.upgradeTo(implementation);

        vm.recordLogs();
        reactor.react(_log(address(vault), uint256(keccak256("Upgraded(address)")), implementation, ""));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        priorExit = abi.decode(logs[0].data, (bytes));
        if (deliver) _deliver(priorExit);
    }

    function exitLatest() external {
        if (priorExit.length > 0) _deliver(priorExit);
    }

    function verdict(bool safe, uint16 randomScore, bool deliver) external {
        uint256 epoch = vault.lastUpgradeBlock();
        (address previous,,,,) = registry.reviews(epoch);
        if (epoch == 0 || previous != address(0)) return;
        address implementation = vault.implementation();
        uint16 score = randomScore % 10_001;
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(registry.reviewer());
        registry.submit(implementation, epoch, safe, score, implementation.codehash);

        vm.recordLogs();
        reactor.react(
            _log(
                address(registry),
                uint256(keccak256("Verdict(address,bool,uint16)")),
                implementation,
                abi.encode(safe, score)
            )
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (logs.length > 0) {
            priorReentry = abi.decode(logs[0].data, (bytes));
            if (deliver) _deliver(priorReentry);
        }
    }

    function replayReentry() external {
        if (priorReentry.length > 0) _deliver(priorReentry);
    }

    function _deliver(bytes memory payload) private {
        callbackProxy.deliver(address(manager), 1_000_000, payload, rvmId);
    }

    function _log(address emitter, uint256 topic, address implementation, bytes memory data)
        private
        view
        returns (IReactive.LogRecord memory log)
    {
        log.chain_id = 84532;
        log._contract = emitter;
        log.topic_0 = topic;
        log.topic_1 = uint160(implementation);
        log.block_number = vm.getBlockNumber();
        log.data = data;
    }
}

contract UpgradeWatchInvariant is Fixture {
    function setUp() public override {
        super.setUp();
        LifecycleHandler handler = new LifecycleHandler(manager, reactVm, [v1, v2, v3]);
        targetContract(address(handler));
    }

    function invariant_CreditsConservedAndNoStandingVaultAllowance() public view {
        assertEq(credits.balanceOf(address(manager)) + credits.balanceOf(address(vault)), AMOUNT);
        assertEq(credits.balanceOf(address(vault)), _position());
        assertEq(manager.depositedCredits(), _position());
        assertEq(credits.allowance(address(manager), address(vault)), 0);
    }

    function invariant_ExitedEpochStaysOutUntilPinnedSafeReview() public view {
        uint256 epoch = vault.lastUpgradeBlock();
        if (epoch == 0 || manager.exitedUpgradeBlock() != epoch) return;
        if (manager.reenteredUpgradeBlock() != epoch) {
            assertEq(_position(), 0);
            return;
        }
        (address implementation, bool safe, uint16 score, bytes32 codeHash,) = registry.reviews(epoch);
        assertEq(implementation, vault.implementation());
        assertTrue(manager.isPinned(implementation));
        assertTrue(safe);
        assertGe(score, 8_000);
        assertEq(implementation.codehash, codeHash);
    }
}
