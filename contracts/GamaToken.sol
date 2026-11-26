// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Fixed-supply token launched through GamaLaunchpad. A plain ERC-20: no transfer tax, ever.
/// Its Uniswap V2 pair only trades with the launchpad, before and after graduation, so every buy and
/// sell goes through the launchpad and pays its fee in ETH (fees are never taken in the
/// token). Before graduation this also keeps anyone from seeding the pool at a manipulated price.
/// Wallet-to-wallet transfers are never restricted, and selling needs no approval transaction.
contract GamaToken is ERC20 {
    address public immutable launchpad;
    address public immutable pair;

    bool public graduated;

    error OnlyLaunchpad();
    error PairLocked();

    constructor(string memory name_, string memory symbol_, uint256 supply, address v2Factory, address weth, bytes32 pairInitCodeHash)
        ERC20(name_, symbol_)
    {
        launchpad = msg.sender;
        (address t0, address t1) = address(this) < weth ? (address(this), weth) : (weth, address(this));
        pair = address(
            uint160(uint256(keccak256(abi.encodePacked(hex"ff", v2Factory, keccak256(abi.encodePacked(t0, t1)), pairInitCodeHash))))
        );
        _mint(msg.sender, supply);
    }

    function markGraduated() external {
        if (msg.sender != launchpad) revert OnlyLaunchpad();
        graduated = true;
    }

    /// Selling needs no approval: the launchpad counts as approved for everything. It only ever pulls tokens
    /// from the address that called sell (transferFrom(msg.sender, ...)), so it can't move anyone else's.
    function allowance(address owner, address spender) public view override returns (uint256) {
        if (spender == launchpad) return type(uint256).max;
        return super.allowance(owner, spender);
    }

    function _spendAllowance(address owner, address spender, uint256 value) internal override {
        if (spender == launchpad) return;
        super._spendAllowance(owner, spender, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        if ((to == pair && from != launchpad) || (from == pair && to != launchpad)) revert PairLocked();
        super._update(from, to, value);
    }
}
