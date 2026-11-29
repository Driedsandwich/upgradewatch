// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {DemoCredits, VaultProxy, VaultV1} from "./Vault.sol";
import {MIN_SAFE_SCORE, VerdictRegistry} from "./VerdictRegistry.sol";

contract DepositManager is AbstractCallback {
    event Seeded(uint256 amount);
    event Exited(address indexed implementation, uint256 indexed upgradeBlock, uint256 credits, uint256 at);
    event Reentered(address indexed implementation, uint256 indexed upgradeBlock, uint256 credits, uint256 at);

    error InvalidSetup();
    error InvalidSeed();
    error IncompleteExit();
    error UnauthorizedDepositor();

    VaultProxy public immutable vault;
    DemoCredits public immutable credits;
    VerdictRegistry public immutable registry;
    address public immutable owner;
    address public immutable initialImplementation;
    address public immutable reviewedImplementation;
    bytes32 public immutable initialCodeHash;
    bytes32 public immutable reviewedCodeHash;
    uint256 public depositedCredits;
    uint256 public exitedUpgradeBlock;
    uint256 public reenteredUpgradeBlock;
    bool public seeded;

    constructor(
        VaultProxy proxy,
        DemoCredits demoCredits,
        VerdictRegistry verdicts,
        IPayable callbackProxy,
        address reactive,
        address depositor,
        address approvedV2
    ) payable AbstractCallback(callbackProxy, reactive) {
        address initial = proxy.implementation();
        if (
            address(callbackProxy) == address(0) || reactive == address(0) || depositor == address(0)
                || approvedV2 == address(0) || approvedV2 == initial || approvedV2.code.length == 0
                || initial.code.length == 0 || verdicts.vault() != proxy || proxy.lastUpgradeBlock() != 0
        ) revert InvalidSetup();
        vault = proxy;
        credits = demoCredits;
        registry = verdicts;
        owner = depositor;
        initialImplementation = initial;
        initialCodeHash = initial.codehash;
        reviewedImplementation = approvedV2;
        reviewedCodeHash = approvedV2.codehash;
    }

    function seed(uint256 amount) external {
        if (msg.sender != owner) revert UnauthorizedDepositor();
        if (seeded || amount == 0 || vault.lastUpgradeBlock() != 0 || !isPinned(vault.implementation())) {
            revert InvalidSeed();
        }
        seeded = true;
        emit Seeded(amount);
        credits.transferFrom(owner, address(this), amount);
        _deposit(amount);
    }

    function claimExited(uint256 amount) external {
        if (msg.sender != owner) revert UnauthorizedDepositor();
        credits.transfer(owner, amount);
    }

    function isPinned(address implementation) public view returns (bool) {
        return (implementation == initialImplementation && implementation.codehash == initialCodeHash)
            || (implementation == reviewedImplementation && implementation.codehash == reviewedCodeHash);
    }

    function coverDebt() external {
        if (msg.sender != owner) revert UnauthorizedDepositor();
        _coverDebt();
    }

    function exit(address reactive, address implementation, uint256 upgradeBlock)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive)
    {
        _exit(implementation, upgradeBlock);
    }

    function retryExit(address implementation, uint256 upgradeBlock) external {
        if (msg.sender != owner) revert UnauthorizedDepositor();
        _exit(implementation, upgradeBlock);
    }

    function _exit(address implementation, uint256 upgradeBlock) private {
        if (upgradeBlock <= exitedUpgradeBlock || !_isCurrent(implementation, upgradeBlock)) {
            return;
        }
        exitedUpgradeBlock = upgradeBlock;
        uint256 expected = depositedCredits;
        if (expected != 0) {
            uint256 balanceBefore = credits.balanceOf(address(this));
            depositedCredits = 0;
            VaultV1(address(vault)).withdrawAll();
            if (credits.balanceOf(address(this)) < balanceBefore + expected) revert IncompleteExit();
        }
        // Callback and depositor recovery share the same exit checks.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Exited(implementation, upgradeBlock, credits.balanceOf(address(this)), block.timestamp);
    }

    function reenter(address reactive, address implementation, uint256 upgradeBlock, uint256 verdictBlock)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive)
    {
        _reenter(implementation, upgradeBlock, verdictBlock);
    }

    function retryReentry(address implementation, uint256 upgradeBlock, uint256 verdictBlock) external {
        if (msg.sender != owner) revert UnauthorizedDepositor();
        _reenter(implementation, upgradeBlock, verdictBlock);
    }

    function _reenter(address implementation, uint256 upgradeBlock, uint256 verdictBlock) private {
        if (
            upgradeBlock != exitedUpgradeBlock || upgradeBlock <= reenteredUpgradeBlock
                || !_isCurrent(implementation, upgradeBlock) || !isPinned(implementation)
        ) return;
        (address reviewed, bool safe, uint16 score, bytes32 codeHash, uint256 recordedBlock) =
            registry.reviews(upgradeBlock);
        if (
            reviewed != implementation || !safe || score < MIN_SAFE_SCORE || codeHash != implementation.codehash
                || recordedBlock != verdictBlock
        ) return;

        uint256 amount = credits.balanceOf(address(this));
        if (amount == 0) return;
        reenteredUpgradeBlock = upgradeBlock;
        emit Reentered(implementation, upgradeBlock, amount, block.timestamp);
        _deposit(amount);
    }

    function _isCurrent(address implementation, uint256 upgradeBlock) private view returns (bool) {
        return upgradeBlock == vault.lastUpgradeBlock() && implementation == vault.implementation();
    }

    function _deposit(uint256 amount) private {
        depositedCredits = amount;
        credits.approve(address(vault), amount);
        VaultV1(address(vault)).deposit(amount);
    }
}
