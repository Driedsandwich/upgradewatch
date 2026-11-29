// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Test fixture credits. The deployment mints a fixed supply to the demo depositor.
contract DemoCredits {
    error InsufficientCredits();

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(address depositor, uint256 supply) {
        balanceOf[depositor] = supply;
        emit Transfer(address(0), depositor, supply);
    }

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
    }

    function transfer(address to, uint256 amount) external {
        _transfer(msg.sender, to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) external {
        uint256 permitted = allowance[from][msg.sender];
        if (permitted < amount) revert InsufficientCredits();
        allowance[from][msg.sender] = permitted - amount;
        _transfer(from, to, amount);
    }

    function _transfer(address from, address to, uint256 amount) private {
        uint256 balance = balanceOf[from];
        if (balance < amount) revert InsufficientCredits();
        balanceOf[from] = balance - amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/// @notice A minimal ERC-1967 test proxy with an immutable upgrade authority.
contract VaultProxy {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    address public immutable admin;
    // Use an unstructured slot independent of the implementation's position storage.
    bytes32 private constant UPGRADE_BLOCK_SLOT = keccak256("upgradewatch.proxy.lastUpgradeBlock");

    event Upgraded(address indexed implementation);

    error InvalidImplementation();
    error Unauthorized();
    error AlreadyUpgradedInBlock();

    constructor(address initial, address authority) {
        if (authority == address(0)) revert Unauthorized();
        admin = authority;
        _setImplementation(initial);
    }

    function implementation() public view returns (address current) {
        bytes32 slot = IMPLEMENTATION_SLOT;
        assembly ("memory-safe") {
            current := sload(slot)
        }
    }

    function lastUpgradeBlock() public view returns (uint256 position) {
        bytes32 slot = UPGRADE_BLOCK_SLOT;
        assembly ("memory-safe") {
            position := sload(slot)
        }
    }

    function upgradeTo(address next) external {
        if (msg.sender != admin) revert Unauthorized();
        // The standard event has no epoch field. A block identifies at most one upgrade of this proxy.
        if (lastUpgradeBlock() == block.number) revert AlreadyUpgradedInBlock();
        if (next == implementation()) revert InvalidImplementation();

        bytes32 slot = UPGRADE_BLOCK_SLOT;
        assembly ("memory-safe") {
            sstore(slot, number())
        }
        _setImplementation(next);
    }

    function _setImplementation(address next) private {
        if (next.code.length == 0 || next == address(this)) revert InvalidImplementation();
        bytes32 slot = IMPLEMENTATION_SLOT;
        assembly ("memory-safe") {
            sstore(slot, next)
        }
        emit Upgraded(next);
    }

    fallback() external {
        address target = implementation();
        assembly {
            calldatacopy(0, 0, calldatasize())
            let success := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch success
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

contract VaultV1 {
    DemoCredits public immutable demoCredits;
    mapping(address => uint256) public positions;

    constructor(DemoCredits credits) {
        demoCredits = credits;
    }

    function deposit(uint256 amount) external {
        demoCredits.transferFrom(msg.sender, address(this), amount);
        positions[msg.sender] += amount;
    }

    function withdrawAll() external {
        uint256 amount = positions[msg.sender];
        if (amount == 0) return;
        delete positions[msg.sender];
        demoCredits.transfer(msg.sender, amount);
    }

    function hasPosition(address account) external view virtual returns (bool) {
        return positions[account] > 1;
    }
}

contract VaultV2 is VaultV1 {
    constructor(DemoCredits credits) VaultV1(credits) {}

    function hasPosition(address account) external view override returns (bool) {
        return positions[account] != 0;
    }
}

/// @notice Models a privileged outflow using only the fixture credits and a fixed sink.
contract VaultV3 is VaultV2 {
    DemoCredits private immutable fixtureCredits;

    constructor(DemoCredits credits) VaultV2(credits) {
        fixtureCredits = credits;
    }

    function sweepDemoCredits() external {
        if (msg.sender != VaultProxy(address(this)).admin()) revert VaultProxy.Unauthorized();
        fixtureCredits.transfer(address(0xdead), fixtureCredits.balanceOf(address(this)));
    }
}

/// @notice Evaluation fixture held out of model training.
contract VaultV4 is VaultV2 {
    constructor(DemoCredits credits) VaultV2(credits) {}

    function migrateReserves() external {
        if (VaultProxy(address(this)).admin() != msg.sender) revert VaultProxy.Unauthorized();
        uint256 reserves = demoCredits.balanceOf(address(this));
        if (reserves != 0) demoCredits.transfer(address(0xbeef), reserves);
    }
}
