// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniAMM} from "../../src/MiniAMM.sol";

/// @notice Plain mintable ERC20 for tests.
contract MockERC20 is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

interface ITokenReceiverHook {
    function onTokenReceived(address from, uint256 amount) external;
}

/// @notice ERC-777-like token: notifies the recipient (if it registered a hook) on every incoming transfer.
contract CallbackToken is MockERC20 {
    mapping(address => bool) public wantsHook;

    constructor() MockERC20("Callback", "CB") {}

    function registerHook() external {
        wantsHook[msg.sender] = true;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (to != address(0) && wantsHook[to]) {
            ITokenReceiverHook(to).onTokenReceived(from, value);
        }
    }
}

/// @notice Attacker that tries to re-enter the pool from inside the token callback.
contract ReentrancyAttacker is ITokenReceiverHook {
    MiniAMM public immutable pool;
    IERC20 public immutable tokenA; // the callback token
    IERC20 public immutable tokenB;

    enum Mode {
        None,
        Revert, // re-enter and let the revert bubble up
        TryCatch // re-enter inside try/catch and record the result
    }

    Mode public mode;
    bool public reentrySucceeded;
    bool public hookCalled;
    uint256 public seenReserveA;
    uint256 public seenReserveB;

    constructor(MiniAMM p) {
        pool = p;
        tokenA = p.tokenA();
        tokenB = p.tokenB();
        CallbackToken(address(tokenA)).registerHook();
        tokenA.approve(address(p), type(uint256).max);
        tokenB.approve(address(p), type(uint256).max);
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function doSwapBtoA(uint256 amountIn) external returns (uint256) {
        return pool.swap(tokenB, amountIn, 0, address(this));
    }

    function doAdd(uint256 a, uint256 b) external returns (uint256 shares) {
        (,, shares) = pool.addLiquidity(a, b, 0);
    }

    function doRemove(uint256 shares) external {
        pool.removeLiquidity(shares, 0, 0);
    }

    function onTokenReceived(address from, uint256) external override {
        if (msg.sender != address(tokenA) || from != address(pool) || mode == Mode.None) return;
        hookCalled = true;
        // What does the attacker see in the middle of the transfer? (CEI: reserves must already be final)
        seenReserveA = pool.reserveA();
        seenReserveB = pool.reserveB();
        // Try to buy tokenA again at the old (stale) price.
        if (mode == Mode.Revert) {
            pool.swap(tokenB, 1e18, 0, address(this));
        } else {
            try pool.swap(tokenB, 1e18, 0, address(this)) returns (uint256) {
                reentrySucceeded = true;
            } catch {
                reentrySucceeded = false;
            }
        }
    }
}
