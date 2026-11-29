// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {DepositManager} from "./DepositManager.sol";
import {MAX_SCORE, MIN_SAFE_SCORE} from "./VerdictRegistry.sol";

contract UpgradeWatchReactive is AbstractReactive {
    uint256 private constant BASE_SEPOLIA = 84532;
    uint256 private constant UPGRADED_TOPIC = uint256(keccak256("Upgraded(address)"));
    uint256 private constant VERDICT_TOPIC = uint256(keccak256("Verdict(address,bool,uint16)"));
    uint64 private constant CALLBACK_GAS = 1_000_000;

    address public immutable owner;
    address private immutable vault;
    address private immutable registry;
    uint256 private immutable firstWatchedBlock;
    address public destination;

    address private latestImplementation;
    uint64 private latestUpgradeBlock;
    bool private reentryDispatched;

    event reviewRequested(address indexed implementation, uint256 indexed upgradeBlock, bytes32 indexed originTxHash);
    event ReentryRequested(
        address indexed implementation, uint256 indexed upgradeBlock, bytes32 indexed verdictTxHash, uint256 verdictBlock
    );

    error InvalidSetup();
    error UnauthorizedOwner();

    constructor(address proxy, address verdicts, uint256 startBlock) payable {
        if (proxy == address(0) || verdicts == address(0) || startBlock == 0) revert InvalidSetup();
        owner = msg.sender;
        vault = proxy;
        registry = verdicts;
        firstWatchedBlock = startBlock;
        SYSTEM.subscribe(BASE_SEPOLIA, vault, UPGRADED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(BASE_SEPOLIA, registry, VERDICT_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert UnauthorizedOwner();
        _;
    }

    function setDestination(address manager) external onlyOwner {
        if (manager == address(0)) revert InvalidSetup();
        destination = manager;
    }

    function coverDebt() external onlyOwner {
        _coverDebt();
    }

    function react(LogRecord calldata log_) external override onlySystem {
        address manager = destination;
        if (
            manager == address(0) || log_.chainId != BASE_SEPOLIA || log_.opCode != 2
                || log_.blockNumber < firstWatchedBlock || log_.blockNumber > type(uint64).max
                || log_.topic1 == 0 || log_.topic1 > type(uint160).max
        ) return;
        // The guard above validates the full indexed ABI word.
        // forge-lint: disable-next-line(unsafe-typecast)
        address implementation = address(uint160(log_.topic1));
        if (log_.contractAddress == vault && log_.topic0 == UPGRADED_TOPIC) {
            if (log_.blockNumber <= latestUpgradeBlock || log_.data.length != 0) return;
            // The log block was checked against the uint64 bound above.
            // forge-lint: disable-next-line(unsafe-typecast)
            latestUpgradeBlock = uint64(log_.blockNumber);
            reentryDispatched = false;
            latestImplementation = implementation;
            _requestCallback(
                manager, abi.encodeCall(DepositManager.exit, (address(0), implementation, log_.blockNumber))
            );
            emit reviewRequested(implementation, log_.blockNumber, bytes32(log_.txHash));
        } else if (log_.contractAddress == registry && log_.topic0 == VERDICT_TOPIC) {
            uint256 upgradeBlock = latestUpgradeBlock;
            if (
                implementation != latestImplementation || log_.blockNumber <= upgradeBlock || reentryDispatched
                    || log_.data.length != 64
            ) return;
            (uint256 safe, uint256 score) = abi.decode(log_.data, (uint256, uint256));
            if (safe != 1 || score < MIN_SAFE_SCORE || score > MAX_SCORE) return;
            reentryDispatched = true;
            _requestCallback(
                manager,
                abi.encodeCall(DepositManager.reenter, (address(0), implementation, upgradeBlock, log_.blockNumber))
            );
            emit ReentryRequested(implementation, upgradeBlock, bytes32(log_.txHash), log_.blockNumber);
        }
    }

    function _requestCallback(address manager, bytes memory payload) private {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: BASE_SEPOLIA, recipient: manager, gasLimit: CALLBACK_GAS, payload: payload
            })
        );
    }
}
