// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {VaultProxy} from "./Vault.sol";

uint16 constant MIN_SAFE_SCORE = 8_000;
uint16 constant MAX_SCORE = 10_000;

/// @notice The reviewer can attest to a current upgrade once. This contract has no custody powers.
contract VerdictRegistry {
    struct Review {
        address implementation;
        bool safe;
        uint16 score;
        bytes32 codeHash;
        uint256 recordedBlock;
    }

    event Verdict(address indexed implementation, bool safe, uint16 score);

    error UnauthorizedReviewer();
    error StaleUpgrade();
    error AlreadyReviewed();
    error UpgradeBlockStillOpen();
    error InvalidVerdict();

    address public immutable reviewer;
    VaultProxy public immutable vault;
    mapping(uint256 upgradeBlock => Review review) public reviews;

    constructor(VaultProxy proxy, address signer) {
        if (signer == address(0)) revert UnauthorizedReviewer();
        reviewer = signer;
        vault = proxy;
    }

    function submit(address implementation, uint256 upgradeBlock, bool safe, uint16 score, bytes32 codeHash) external {
        if (msg.sender != reviewer) revert UnauthorizedReviewer();
        if (upgradeBlock == 0 || upgradeBlock != vault.lastUpgradeBlock() || implementation != vault.implementation()) {
            revert StaleUpgrade();
        }
        if (block.number <= upgradeBlock) revert UpgradeBlockStillOpen();
        if (reviews[upgradeBlock].implementation != address(0)) revert AlreadyReviewed();
        if (score > MAX_SCORE || implementation.code.length == 0 || codeHash != implementation.codehash) {
            revert InvalidVerdict();
        }
        reviews[upgradeBlock] = Review(implementation, safe, score, codeHash, block.number);
        emit Verdict(implementation, safe, score);
    }
}
