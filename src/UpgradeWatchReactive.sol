// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AbstractReactive} from "reactive-lib/abstract-base/AbstractReactive.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {DepositManager} from "./DepositManager.sol";
import {MAX_SCORE, MIN_SAFE_SCORE} from "./VerdictRegistry.sol";

contract UpgradeWatchReactive is AbstractReactive {
    uint256 private constant BASE_SEPOLIA = 84532;
    uint256 private constant UPGRADED_TOPIC = uint256(keccak256("Upgraded(address)"));
    uint256 private constant VERDICT_TOPIC = uint256(keccak256("Verdict(address,bool,uint16)"));
    uint64 private constant CALLBACK_GAS = 1_000_000;

    address private immutable registrar;
    address private immutable vault;
    address private immutable registry;
    address private immutable destination;
    uint256 private immutable firstWatchedBlock;

    address private latestImplementation;
    uint64 private latestUpgradeBlock;
    bool private reentryDispatched;
    bool private registered;

    event reviewRequested(address indexed implementation, uint256 indexed upgradeBlock, bytes32 indexed originTxHash);

    error InvalidSetup();
    error RegistrationUnavailable();

    constructor(address proxy, address verdicts, address manager, uint256 startBlock) payable {
        if (proxy == address(0) || verdicts == address(0) || manager == address(0) || startBlock == 0) {
            revert InvalidSetup();
        }
        registrar = msg.sender;
        vault = proxy;
        registry = verdicts;
        destination = manager;
        firstWatchedBlock = startBlock;
    }

    function registerSubscriptions() external rnOnly {
        if (msg.sender != registrar || registered) revert RegistrationUnavailable();
        registered = true;
        service.subscribe(BASE_SEPOLIA, vault, UPGRADED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        service.subscribe(BASE_SEPOLIA, registry, VERDICT_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function react(IReactive.LogRecord calldata log) external override vmOnly {
        if (
            log.chain_id != BASE_SEPOLIA || log.block_number < firstWatchedBlock || log.block_number > type(uint64).max
                || log.topic_1 == 0 || log.topic_1 > type(uint160).max
        ) return;
        // The guard above validates the full indexed ABI word.
        // forge-lint: disable-next-line(unsafe-typecast)
        address implementation = address(uint160(log.topic_1));
        if (log._contract == vault && log.topic_0 == UPGRADED_TOPIC) {
            if (log.block_number <= latestUpgradeBlock || log.data.length != 0) return;
            // The log block was checked against the uint64 bound above.
            // forge-lint: disable-next-line(unsafe-typecast)
            latestUpgradeBlock = uint64(log.block_number);
            reentryDispatched = false;
            latestImplementation = implementation;
            emit Callback(
                BASE_SEPOLIA,
                destination,
                CALLBACK_GAS,
                abi.encodeCall(DepositManager.exit, (address(0), implementation, log.block_number))
            );
            emit reviewRequested(implementation, log.block_number, bytes32(log.tx_hash));
        } else if (log._contract == registry && log.topic_0 == VERDICT_TOPIC) {
            uint256 upgradeBlock = latestUpgradeBlock;
            if (
                implementation != latestImplementation || log.block_number <= upgradeBlock || reentryDispatched
                    || log.data.length != 64
            ) return;
            (uint256 safe, uint256 score) = abi.decode(log.data, (uint256, uint256));
            if (safe != 1 || score < MIN_SAFE_SCORE || score > MAX_SCORE) return;
            reentryDispatched = true;
            emit Callback(
                BASE_SEPOLIA,
                destination,
                CALLBACK_GAS,
                abi.encodeCall(DepositManager.reenter, (address(0), implementation, upgradeBlock, log.block_number))
            );
        }
    }
}
