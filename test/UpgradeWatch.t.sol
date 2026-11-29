// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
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
    mapping(address => uint256) public reserves;

    receive() external payable {
        require(msg.value <= debt[msg.sender], "overpayment");
        debt[msg.sender] -= msg.value;
    }

    function depositTo(address beneficiary) external payable {
        uint256 covered = msg.value < debt[beneficiary] ? msg.value : debt[beneficiary];
        debt[beneficiary] -= covered;
        reserves[beneficiary] += msg.value - covered;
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

    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    mapping(address => Subscription[]) private subscriptions;
    mapping(address => ISystemContract.CallbackConfiguration_V_1_0[]) private requests;

    function subscribe(uint256 chain, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        subscriptions[msg.sender].push(Subscription(chain, emitter, [topic0, topic1, topic2, topic3]));
    }

    function unsubscribe(uint256 chain, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        Subscription[] storage active = subscriptions[msg.sender];
        for (uint256 i; i < active.length; ++i) {
            Subscription storage filter = active[i];
            if (
                filter.chain == chain && filter.emitter == emitter && filter.topics[0] == topic0
                    && filter.topics[1] == topic1 && filter.topics[2] == topic2 && filter.topics[3] == topic3
            ) {
                active[i] = active[active.length - 1];
                active.pop();
                return;
            }
        }
    }

    function filters(address subscriber) external view returns (Subscription[] memory) {
        return subscriptions[subscriber];
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata config) external {
        require(config.gasLimit >= 100_000, "callback gas limit");
        requests[msg.sender].push(config);
    }

    function requestCount(address sender) external view returns (uint256) {
        return requests[sender].length;
    }

    function requestAt(address sender, uint256 index)
        external
        view
        returns (ISystemContract.CallbackConfiguration_V_1_0 memory)
    {
        return requests[sender][index];
    }

    function dispatch(address subscriber, IReactive.LogRecord calldata log) external returns (uint256 used) {
        _requirePaid(subscriber);
        Subscription[] storage active = subscriptions[subscriber];
        uint256[4] memory topics = [log.topic0, log.topic1, log.topic2, log.topic3];
        for (uint256 i; i < active.length; ++i) {
            Subscription storage filter = active[i];
            if (filter.chain != log.chainId || filter.emitter != log.contractAddress) continue;
            bool matches = true;
            for (uint256 k; k < topics.length; ++k) {
                if (filter.topics[k] != IGNORE && filter.topics[k] != topics[k]) {
                    matches = false;
                    break;
                }
            }
            if (matches) {
                uint256 beforeCall = gasleft();
                IReactive(payable(subscriber)).react(log);
                return beforeCall - gasleft();
            }
        }
    }
}

contract MockCallbackProxy is MockBilling {
    uint256 public constant DELIVERY_FEE = 1 wei;
    uint64 public overhead;
    uint256 public feesCollected;

    function setOverhead(uint64 fixedOverhead) external {
        overhead = fixedOverhead;
    }

    function deliverRequest(MockSystem system, address sender, uint256 index) external returns (uint256) {
        ISystemContract.CallbackConfiguration_V_1_0 memory config = system.requestAt(sender, index);
        return deliver(config.recipient, config.gasLimit, config.payload, sender);
    }

    function deliver(address destination, uint64 gasLimit, bytes memory payload, address sender)
        public
        returns (uint256 used)
    {
        _requirePaid(destination);
        require(gasLimit > overhead && payload.length >= 36, "invalid callback");
        uint256 forwarded = gasLimit - overhead;
        assembly ("memory-safe") {
            mstore(add(payload, 36), and(sender, 0xffffffffffffffffffffffffffffffffffffffff))
        }
        uint256 beforeCall = gasleft();
        (bool ok, bytes memory result) = destination.call{gas: forwarded}(payload);
        used = beforeCall - gasleft();
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
        if (reserves[destination] >= DELIVERY_FEE) {
            reserves[destination] -= DELIVERY_FEE;
        } else {
            debt[destination] = DELIVERY_FEE;
            IPayer(payable(destination)).pay(DELIVERY_FEE);
        }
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
    address internal constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address internal constant CALLBACK_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
    address internal constant ADMIN = address(0xA11CE);
    address internal constant REVIEWER = address(0xB0B);
    address internal constant OUTSIDER = address(0xBAD);
    uint256 internal constant AMOUNT = 100;
    uint256 internal constant START = 100;
    bytes32 internal constant UPGRADED = keccak256("Upgraded(address)");
    bytes32 internal constant VERDICT = keccak256("Verdict(address,bool,uint16)");
    bytes32 internal constant REVIEW = keccak256("reviewRequested(address,uint256,bytes32)");
    bytes32 internal constant REENTRY = keccak256("ReentryRequested(address,uint256,bytes32,uint256)");
    uint256 internal constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    DemoCredits internal credits;
    VaultProxy internal vault;
    VerdictRegistry internal registry;
    DepositManager internal manager;
    UpgradeWatchReactive internal reactive;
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
        vm.etch(SYSTEM, address(new MockSystem()).code);
        system = MockSystem(payable(SYSTEM));
        reactive = new UpgradeWatchReactive(address(vault), address(registry), START);
        manager = new DepositManager{value: 1 ether}(
            vault, credits, registry, IPayable(payable(CALLBACK_PROXY)), address(reactive), address(this), v2
        );
        reactive.setDestination(address(manager));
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
            chainId: CHAIN,
            contractAddress: log.emitter,
            topic0: uint256(log.topics[0]),
            topic1: uint256(log.topics[1]),
            topic2: 0,
            topic3: 0,
            data: log.data,
            blockNumber: height,
            opCode: log.topics.length,
            blockHash: 1,
            txHash: uint256(keccak256(abi.encode(height, log.emitter))),
            logIndex: 0
        });
    }

    function _react(IReactive.LogRecord memory log) internal returns (bytes memory payload, uint256 used) {
        uint256 index = system.requestCount(address(reactive));
        GAS_VM.cool(address(reactive));
        used = system.dispatch(address(reactive), log);
        payload = _newPayload(index);
    }

    function _reactWithoutFilter(IReactive.LogRecord memory log) internal returns (bytes memory) {
        uint256 index = system.requestCount(address(reactive));
        vm.prank(SYSTEM);
        reactive.react(log);
        return _newPayload(index);
    }

    function _newPayload(uint256 index) private view returns (bytes memory) {
        uint256 count = system.requestCount(address(reactive));
        if (count == index) return "";
        assertEq(count, index + 1);
        ISystemContract.CallbackConfiguration_V_1_0 memory request = system.requestAt(address(reactive), index);
        assertEq(request.chainId, CHAIN);
        assertEq(request.recipient, address(manager));
        assertEq(request.gasLimit, CALLBACK_GAS);
        return request.payload;
    }

    function _deliver(bytes memory payload) internal returns (uint256) {
        _coolTargets();
        return callbackProxy.deliver(address(manager), CALLBACK_GAS, payload, address(reactive));
    }

    function _deliverRequest(uint256 index) internal returns (uint256) {
        _coolTargets();
        return callbackProxy.deliverRequest(system, address(reactive), index);
    }

    function _coolTargets() internal {
        GAS_VM.cool(vault.implementation());
        GAS_VM.cool(address(manager));
        GAS_VM.cool(address(vault));
        GAS_VM.cool(address(credits));
        GAS_VM.cool(address(registry));
    }

    function _exit(address implementation) internal returns (uint256) {
        (bytes memory payload,) = _react(_upgrade(implementation));
        return _deliver(payload);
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
    function testConstructorRegistersExactOmniSubscriptions() public view {
        MockSystem.Subscription[] memory filters = system.filters(address(reactive));
        assertEq(filters.length, 2);
        assertEq(filters[0].emitter, address(vault));
        assertEq(filters[1].emitter, address(registry));
        assertEq(filters[0].topics[0], uint256(UPGRADED));
        assertEq(filters[1].topics[0], uint256(VERDICT));
        for (uint256 i; i < filters.length; ++i) {
            assertEq(filters[i].chain, CHAIN);
            for (uint256 k = 1; k < 4; ++k) assertEq(filters[i].topics[k], IGNORE);
        }
    }

    function testMockUnsubscribeRequiresAllSixFields() public {
        vm.startPrank(address(reactive));
        system.unsubscribe(CHAIN, address(vault), uint256(UPGRADED), IGNORE, IGNORE, 0);
        assertEq(system.filters(address(reactive)).length, 2);
        system.unsubscribe(CHAIN, address(vault), uint256(UPGRADED), IGNORE, IGNORE, IGNORE);
        vm.stopPrank();
        assertEq(system.filters(address(reactive)).length, 1);
        (bytes memory payload,) = _react(_upgrade(v2));
        assertEq(payload.length, 0);
    }

    function testReactiveDeploymentUnderLocalGasBudget() public {
        GAS_VM.cool(SYSTEM);
        uint256 beforeCreate = gasleft();
        UpgradeWatchReactive instance = new UpgradeWatchReactive(address(vault), address(registry), START);
        uint256 creationGas = beforeCreate - gasleft();
        assertEq(system.filters(address(instance)).length, 2);

        bytes memory creationInput = abi.encodePacked(
            type(UpgradeWatchReactive).creationCode, abi.encode(address(vault), address(registry), START)
        );
        uint256 intrinsic = 21_000;
        for (uint256 i; i < creationInput.length; ++i) {
            intrinsic += creationInput[i] == 0 ? 4 : 16;
        }
        // The 900,000 cap applies to reactive transactions (react), not to deployments.
        // Lasna accepted reactive deployments of 1,760,347 and 1,968,493 gas on 2026-11-29 (UTC).
        assertLt(creationGas + intrinsic, 3_000_000);
        console2.log("Gas: local reactive deployment including subscriptions and intrinsic estimate", creationGas + intrinsic);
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
        (bytes memory payload,) = _react(_verdict(v2, true, 9_000));
        _deliver(payload);
        assertEq(_position(), 60);
        assertEq(credits.balanceOf(address(this)), 41);
    }

    function testOnlyOwnerCanSetDestinationAndPreSetupLogsDoNotAdvanceState() public {
        UpgradeWatchReactive instance = new UpgradeWatchReactive(address(vault), address(registry), START);
        vm.expectRevert(UpgradeWatchReactive.UnauthorizedOwner.selector);
        vm.prank(OUTSIDER);
        instance.setDestination(address(manager));
        vm.expectRevert(UpgradeWatchReactive.InvalidSetup.selector);
        instance.setDestination(address(0));

        IReactive.LogRecord memory upgrade = _upgrade(v2);
        system.dispatch(address(instance), upgrade);
        assertEq(system.requestCount(address(instance)), 0);

        instance.setDestination(address(manager));
        system.dispatch(address(instance), upgrade);
        assertEq(system.requestCount(address(instance)), 1);
    }

    function testHappyPathV2AndGas() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        vm.recordLogs();
        (bytes memory exitCall, uint256 upgradeGas) = _react(upgrade);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(reactive));
        assertEq(logs[0].topics[0], REVIEW);
        assertEq(address(uint160(uint256(logs[0].topics[1]))), v2);
        assertEq(uint256(logs[0].topics[2]), upgrade.blockNumber);
        assertEq(uint256(logs[0].topics[3]), upgrade.txHash);
        assertEq(exitCall, abi.encodeCall(DepositManager.exit, (address(0), v2, upgrade.blockNumber)));

        uint256 exitGas = _deliverRequest(0);
        assertEq(manager.exitedUpgradeBlock(), upgrade.blockNumber);
        assertEq(_position(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);

        IReactive.LogRecord memory verdict = _verdict(v2, true, 8_000);
        vm.recordLogs();
        (bytes memory reenterCall, uint256 verdictGas) = _react(verdict);
        logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(reactive));
        assertEq(logs[0].topics[0], REENTRY);
        assertEq(address(uint160(uint256(logs[0].topics[1]))), v2);
        assertEq(uint256(logs[0].topics[2]), upgrade.blockNumber);
        assertEq(uint256(logs[0].topics[3]), verdict.txHash);
        assertEq(abi.decode(logs[0].data, (uint256)), verdict.blockNumber);
        assertEq(reenterCall, _reenterData(v2, upgrade.blockNumber, verdict.blockNumber));

        uint256 reenterGas = _deliverRequest(1);
        assertEq(_position(), AMOUNT);
        assertEq(credits.balanceOf(address(manager)), 0);
        assertEq(manager.reenteredUpgradeBlock(), upgrade.blockNumber);
        assertEq(credits.allowance(address(manager), address(vault)), 0);
        assertEq(callbackProxy.feesCollected(), 2 * callbackProxy.DELIVERY_FEE());
        assertEq(address(callbackProxy).balance, callbackProxy.feesCollected());
        assertEq(address(manager).balance, 1 ether - callbackProxy.feesCollected());
        assertEq(callbackProxy.debt(address(manager)), 0);
        assertLt(upgradeGas, 900_000);
        assertLt(verdictGas, 900_000);

        console2.log("Gas: react(Upgraded) external call", upgradeGas);
        console2.log("Gas: exit callback target call", exitGas);
        console2.log("Gas: react(Verdict) external call", verdictGas);
        console2.log("Gas: reenter callback target call", reenterGas);

        _deliverRequest(0);
        _deliverRequest(1);
        assertEq(_position(), AMOUNT);
        (bytes memory duplicate,) = _react(verdict);
        assertEq(duplicate.length, 0);
    }

    function testCallbackOverheadBreaksOldReentryBudget() public {
        _exit(v2);
        uint256 epoch = vault.lastUpgradeBlock();
        (bytes memory payload,) = _react(_verdict(v2, true, 9_000));

        callbackProxy.setOverhead(75_000);
        _coolTargets();
        vm.expectRevert(bytes(""));
        callbackProxy.deliver(address(manager), 200_000, payload, address(reactive));
        assertEq(manager.reenteredUpgradeBlock(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
        assertEq(callbackProxy.feesCollected(), callbackProxy.DELIVERY_FEE());

        uint256 snapshot = GAS_VM.snapshotState();
        callbackProxy.setOverhead(0);
        _coolTargets();
        callbackProxy.deliver(address(manager), 200_000, payload, address(reactive));
        assertEq(manager.reenteredUpgradeBlock(), epoch);
        assertTrue(GAS_VM.revertToState(snapshot));

        _deliver(payload);
        assertEq(manager.reenteredUpgradeBlock(), epoch);
        assertEq(_position(), AMOUNT);
    }

    function testOnlyDepositorCanRecoverMissedExitAndReentry() public {
        (bytes memory payload,) = _react(_upgrade(v2));
        uint256 epoch = vault.lastUpgradeBlock();
        callbackProxy.setOverhead(950_000);
        _coolTargets();
        vm.expectRevert(bytes(""));
        callbackProxy.deliver(address(manager), CALLBACK_GAS, payload, address(reactive));
        assertEq(manager.exitedUpgradeBlock(), 0);
        vm.expectRevert(DepositManager.UnauthorizedDepositor.selector);
        vm.prank(OUTSIDER);
        manager.retryExit(v2, epoch);
        manager.retryExit(v2, epoch - 1);
        assertEq(manager.exitedUpgradeBlock(), 0);
        manager.retryExit(v2, epoch);
        assertEq(manager.exitedUpgradeBlock(), epoch);

        IReactive.LogRecord memory verdict = _verdict(v2, true, 9_000);
        (payload,) = _react(verdict);
        _coolTargets();
        vm.expectRevert(bytes(""));
        callbackProxy.deliver(address(manager), CALLBACK_GAS, payload, address(reactive));
        assertEq(manager.reenteredUpgradeBlock(), 0);
        vm.expectRevert(DepositManager.UnauthorizedDepositor.selector);
        vm.prank(OUTSIDER);
        manager.retryReentry(v2, epoch, verdict.blockNumber);
        manager.retryReentry(v2, epoch, verdict.blockNumber + 1);
        assertEq(manager.reenteredUpgradeBlock(), 0);
        manager.retryReentry(v2, epoch, verdict.blockNumber);
        callbackProxy.setOverhead(75_000);
        _deliver(payload);
        manager.retryExit(v2, epoch);
        assertEq(_position(), AMOUNT);
        assertEq(manager.reenteredUpgradeBlock(), epoch);
    }

    function testNoopWithdrawalDoesNotCountAsExit() public {
        address noop = address(new NoopWithdrawal());
        (bytes memory payload,) = _react(_upgrade(noop));
        vm.expectRevert(DepositManager.IncompleteExit.selector);
        callbackProxy.deliver(address(manager), CALLBACK_GAS, payload, address(reactive));
        assertEq(manager.exitedUpgradeBlock(), 0);
        assertEq(manager.depositedCredits(), AMOUNT);
        assertEq(credits.balanceOf(address(manager)), 0);
    }

    function testV3UnsafeLeavesCreditsOutside() public {
        _exit(v3);
        (bytes memory payload,) = _react(_verdict(v3, false, 2_000));
        assertEq(payload.length, 0);
        assertEq(_position(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }

    function testFalseSafeOnV3CannotReenterUnpinnedCode() public {
        _exit(v3);
        IReactive.LogRecord memory verdict = _verdict(v3, true, 10_000);
        (bytes memory payload,) = _react(verdict);
        assertGt(payload.length, 0);
        _deliver(payload);
        manager.retryReentry(v3, vault.lastUpgradeBlock(), verdict.blockNumber);
        assertEq(manager.reenteredUpgradeBlock(), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }

    function testCodeHashPinRejectsChangedBytecode() public {
        _exit(v2);
        (bytes memory payload,) = _react(_verdict(v2, true, 9_000));
        vm.etch(v2, v1.code);
        _deliver(payload);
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
        verdict.contractAddress = OUTSIDER;
        verdict.data = abi.encode(true, uint16(10_000));
        bytes memory payload = _reactWithoutFilter(verdict);
        assertEq(payload.length, 0);
        _deliver(_reenterData(v2, epoch, verdict.blockNumber));
        assertEq(_position(), 0);
    }

    function testVerdictThresholdAndMalformedInputs() public {
        _exit(v2);
        IReactive.LogRecord memory verdict = _verdict(v2, true, 7_999);
        bytes memory payload = _reactWithoutFilter(verdict);
        assertEq(payload.length, 0);
        _deliver(_reenterData(v2, vault.lastUpgradeBlock(), verdict.blockNumber));
        assertEq(_position(), 0);
        verdict.data = abi.encode(uint256(2), uint256(9_000));
        payload = _reactWithoutFilter(verdict);
        assertEq(payload.length, 0);
        verdict.data = abi.encode(uint256(1), uint256(65_536));
        payload = _reactWithoutFilter(verdict);
        assertEq(payload.length, 0);
        verdict.data = hex"01";
        payload = _reactWithoutFilter(verdict);
        assertEq(payload.length, 0);
    }

    function testMalformedAndUnrelatedUpgradeInputsAreIgnored() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        upgrade.chainId = 11155111;
        bytes memory payload = _reactWithoutFilter(upgrade);
        assertEq(payload.length, 0);
        upgrade.chainId = CHAIN;
        upgrade.contractAddress = OUTSIDER;
        payload = _reactWithoutFilter(upgrade);
        assertEq(payload.length, 0);
        upgrade.contractAddress = address(vault);
        upgrade.topic1 = 1 << 160;
        payload = _reactWithoutFilter(upgrade);
        assertEq(payload.length, 0);
        upgrade.topic1 = uint160(v2);
        upgrade.opCode = 1;
        payload = _reactWithoutFilter(upgrade);
        assertEq(payload.length, 0);
        upgrade.opCode = 2;
        upgrade.blockNumber = START - 1;
        payload = _reactWithoutFilter(upgrade);
        assertEq(payload.length, 0);
    }

    function testOnlySystemCanReact() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, OUTSIDER, SYSTEM));
        vm.prank(OUTSIDER);
        reactive.react(upgrade);
    }

    function testCallbackChecksBothProxyAndReactiveSender() public {
        _upgrade(v2);
        uint256 epoch = vault.lastUpgradeBlock();
        bytes memory wrongProxy =
            abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, OUTSIDER, CALLBACK_PROXY);
        bytes memory wrongSender =
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, OUTSIDER, address(reactive));

        vm.expectRevert(wrongProxy);
        vm.prank(OUTSIDER);
        manager.exit(address(reactive), v2, epoch);
        vm.expectRevert(wrongSender);
        vm.prank(CALLBACK_PROXY);
        manager.exit(OUTSIDER, v2, epoch);
        vm.expectRevert(wrongProxy);
        vm.prank(OUTSIDER);
        manager.reenter(address(reactive), v2, epoch, vm.getBlockNumber());
        vm.expectRevert(wrongSender);
        vm.prank(CALLBACK_PROXY);
        manager.reenter(OUTSIDER, v2, epoch, vm.getBlockNumber());
        assertEq(_position(), AMOUNT);
    }

    function testStaleCallbacksCannotReenterAfterABARollback() public {
        _exit(v2);
        IReactive.LogRecord memory verdict = _verdict(v2, true, 9_000);
        (bytes memory payload,) = _react(verdict);
        bytes memory stale = payload;
        _exit(v3);
        _exit(v2);
        _deliver(stale);
        assertEq(_position(), 0);
        (payload,) = _react(verdict);
        assertEq(payload.length, 0);
        verdict = _verdict(v2, true, 9_000);
        (payload,) = _react(verdict);
        _deliver(payload);
        assertEq(_position(), AMOUNT);
    }

    function testOutOfOrderUpgradeAndVerdictFailClosed() public {
        IReactive.LogRecord memory previous = _upgrade(v2);
        IReactive.LogRecord memory current = _upgrade(v3);
        (bytes memory payload,) = _react(_verdict(v3, true, 10_000));
        assertEq(payload.length, 0);
        (payload,) = _react(current);
        _deliver(payload);
        (payload,) = _react(previous);
        assertEq(payload.length, 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }

    function testReentryRequiresMatchingExitAndRegistryRecord() public {
        IReactive.LogRecord memory upgrade = _upgrade(v2);
        (bytes memory payload,) = _react(upgrade);
        bytes memory exitCall = payload;
        IReactive.LogRecord memory verdict = _verdict(v2, true, 9_000);
        bytes memory callData = _reenterData(v2, upgrade.blockNumber, verdict.blockNumber);
        _deliver(callData);
        assertEq(manager.reenteredUpgradeBlock(), 0);
        _deliver(exitCall);
        _deliver(_reenterData(v2, upgrade.blockNumber, verdict.blockNumber + 1));
        assertEq(manager.reenteredUpgradeBlock(), 0);
        _deliver(callData);
        assertEq(manager.reenteredUpgradeBlock(), upgrade.blockNumber);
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
        system.setDebt(address(reactive), 5 wei);
        vm.expectRevert(MockBilling.OutstandingDebt.selector);
        system.dispatch(address(reactive), upgrade);
        vm.expectRevert(UpgradeWatchReactive.UnauthorizedOwner.selector);
        vm.prank(OUTSIDER);
        reactive.coverDebt();
        vm.deal(address(reactive), 2 wei);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 5 wei, 2 wei));
        reactive.coverDebt();

        system.depositTo{value: 2 wei}(address(reactive));
        assertEq(system.debt(address(reactive)), 3 wei);
        assertEq(system.reserves(address(reactive)), 0);
        vm.deal(address(reactive), 3 wei);
        reactive.coverDebt();
        assertEq(system.debt(address(reactive)), 0);
        system.depositTo{value: 2 wei}(address(reactive));
        assertEq(system.reserves(address(reactive)), 2 wei);
        assertEq(address(reactive).balance, 0);

        system.dispatch(address(reactive), upgrade);
        assertEq(system.requestCount(address(reactive)), 1);
    }

    function testCallbackDebtBlocksDeliveryUntilCovered() public {
        _react(_upgrade(v2));
        callbackProxy.setDebt(address(manager), 5 wei);
        vm.expectRevert(MockBilling.OutstandingDebt.selector);
        callbackProxy.deliverRequest(system, address(reactive), 0);
        vm.expectRevert(DepositManager.UnauthorizedDepositor.selector);
        vm.prank(OUTSIDER);
        manager.coverDebt();
        vm.deal(address(manager), 5 wei);
        manager.coverDebt();
        assertEq(callbackProxy.debt(address(manager)), 0);
        assertEq(address(manager).balance, 0);

        uint256 funding = 3 wei + callbackProxy.DELIVERY_FEE();
        callbackProxy.setDebt(address(manager), 3 wei);
        callbackProxy.depositTo{value: funding}(address(manager));
        assertEq(callbackProxy.debt(address(manager)), 0);
        assertEq(callbackProxy.reserves(address(manager)), callbackProxy.DELIVERY_FEE());
        _deliverRequest(0);
        assertEq(callbackProxy.reserves(address(manager)), 0);
        assertEq(credits.balanceOf(address(manager)), AMOUNT);
    }
}

contract LifecycleHandler is Test {
    VaultProxy private immutable vault;
    VerdictRegistry private immutable registry;
    DepositManager private immutable manager;
    UpgradeWatchReactive private immutable reactor;
    MockCallbackProxy private immutable callbackProxy;
    MockSystem private immutable system;
    address[3] private versions;
    bytes private priorExit;
    bytes private priorReentry;

    constructor(DepositManager destination, UpgradeWatchReactive reactive, MockSystem mockSystem, address[3] memory implementations) {
        vault = destination.vault();
        registry = destination.registry();
        manager = destination;
        reactor = reactive;
        callbackProxy = MockCallbackProxy(payable(0x476F44b11F5C942c58f4c8E3d0300E5710743585));
        system = mockSystem;
        versions = implementations;
    }

    function upgrade(uint8 variant, bool deliver) external {
        address implementation = versions[variant % 3];
        if (vault.implementation() == implementation) return;
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(vault.admin());
        vault.upgradeTo(implementation);

        uint256 index = system.requestCount(address(reactor));
        system.dispatch(address(reactor), _log(address(vault), uint256(keccak256("Upgraded(address)")), implementation, ""));
        assertEq(system.requestCount(address(reactor)), index + 1);
        priorExit = system.requestAt(address(reactor), index).payload;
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

        uint256 index = system.requestCount(address(reactor));
        system.dispatch(
            address(reactor),
            _log(
                address(registry),
                uint256(keccak256("Verdict(address,bool,uint16)")),
                implementation,
                abi.encode(safe, score)
            )
        );
        if (system.requestCount(address(reactor)) > index) {
            priorReentry = system.requestAt(address(reactor), index).payload;
            if (deliver) _deliver(priorReentry);
        }
    }

    function replayReentry() external {
        if (priorReentry.length > 0) _deliver(priorReentry);
    }

    function _deliver(bytes memory payload) private {
        callbackProxy.deliver(address(manager), 1_000_000, payload, address(reactor));
    }

    function _log(address emitter, uint256 topic, address implementation, bytes memory data)
        private
        view
        returns (IReactive.LogRecord memory log)
    {
        log.chainId = 84532;
        log.contractAddress = emitter;
        log.topic0 = topic;
        log.topic1 = uint160(implementation);
        log.blockNumber = vm.getBlockNumber();
        log.opCode = 2;
        log.data = data;
    }
}

contract UpgradeWatchInvariant is Fixture {
    function setUp() public override {
        super.setUp();
        LifecycleHandler handler = new LifecycleHandler(manager, reactive, system, [v1, v2, v3]);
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
