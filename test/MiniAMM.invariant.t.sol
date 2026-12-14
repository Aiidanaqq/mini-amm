// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "./mocks/Mocks.sol";

/// @notice Random actor that the invariant fuzzer drives. Every action is bounded to valid inputs.
contract Handler is Test {
    MiniAMM public immutable pool;
    MockERC20 public immutable a;
    MockERC20 public immutable b;
    bool public immutable swapsOnly;

    address[] internal actors;

    // ghost state checked by the invariants
    uint256 public lastK;
    uint256 public lastSupply;
    bool public kDecreased;
    bool public shareValueDecreased;
    uint256 public calls;

    constructor(MiniAMM p, MockERC20 _a, MockERC20 _b, bool _swapsOnly) {
        pool = p;
        a = _a;
        b = _b;
        swapsOnly = _swapsOnly;
        for (uint256 i; i < 4; ++i) {
            address actor = address(uint160(0xA11CE + i));
            actors.push(actor);
            a.mint(actor, 1e30);
            b.mint(actor, 1e30);
            vm.startPrank(actor);
            a.approve(address(p), type(uint256).max);
            b.approve(address(p), type(uint256).max);
            vm.stopPrank();
        }
        _snapshot();
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _snapshot() internal {
        lastK = pool.reserveA() * pool.reserveB();
        lastSupply = pool.totalSupply();
    }

    /// k / supply^2 must never go down (value of one share in "geometric mean" units).
    /// Compared as kNew * supplyOld^2 >= kOld * supplyNew^2 with 512-bit products to avoid overflow.
    function _check(bool tradeOnly) internal {
        uint256 k = pool.reserveA() * pool.reserveB();
        uint256 s = pool.totalSupply();
        if (tradeOnly && k < lastK) kDecreased = true;
        (uint256 h1, uint256 l1) = Math.mul512(k, lastSupply * lastSupply);
        (uint256 h2, uint256 l2) = Math.mul512(lastK, s * s);
        if (h1 < h2 || (h1 == h2 && l1 < l2)) shareValueDecreased = true;
        _snapshot();
        calls++;
    }

    function swap(uint256 seed, uint256 amountIn, bool aToB) external {
        (uint256 rIn, uint256 rOut) = aToB ? (pool.reserveA(), pool.reserveB()) : (pool.reserveB(), pool.reserveA());
        amountIn = bound(amountIn, 1, rIn * 3 + 1); // up to "huge" trades that move price a lot
        if (pool.getAmountOut(amountIn, rIn, rOut) == 0) return;
        vm.prank(_actor(seed));
        pool.swap(aToB ? IERC20(a) : IERC20(b), amountIn, 0, _actor(seed + 1));
        _check(true);
    }

    function addLiquidity(uint256 seed, uint256 amtA, uint256 amtB) external {
        if (swapsOnly) return;
        amtA = bound(amtA, 1, 1e24);
        amtB = bound(amtB, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.addLiquidity(amtA, amtB, 0) {
            _check(false);
        } catch {}
    }

    function removeLiquidity(uint256 seed, uint256 shares) external {
        if (swapsOnly) return;
        address actor = _actor(seed);
        uint256 bal = pool.balanceOf(actor);
        if (bal == 0) return;
        shares = bound(shares, 1, bal);
        vm.prank(actor);
        try pool.removeLiquidity(shares, 0, 0) {
            _check(false);
        } catch {}
    }

    function donate(uint256 amtA, uint256 amtB) external {
        if (swapsOnly) return;
        a.mint(address(pool), bound(amtA, 0, 1e20));
        b.mint(address(pool), bound(amtB, 0, 1e20));
        // donations do not touch reserves -> nothing to check
    }
}

/// @notice Invariant: after ANY sequence of swaps, reserveA * reserveB never decreases.
contract MiniAMMSwapInvariantTest is Test {
    MiniAMM internal pool;
    MockERC20 internal a;
    MockERC20 internal b;
    Handler internal handler;

    function setUp() public {
        a = new MockERC20("A", "A");
        b = new MockERC20("B", "B");
        pool = new MiniAMM(a, b);
        a.mint(address(this), 1e24);
        b.mint(address(this), 1e24);
        a.approve(address(pool), type(uint256).max);
        b.approve(address(pool), type(uint256).max);
        pool.addLiquidity(1e21, 4e21, 0);

        handler = new Handler(pool, a, b, true);
        targetContract(address(handler));
    }

    function invariant_kNeverDecreasesOnSwaps() public view {
        assertFalse(handler.kDecreased());
    }

    function invariant_reservesMatchBalances() public view {
        assertEq(pool.reserveA(), a.balanceOf(address(pool)));
        assertEq(pool.reserveB(), b.balanceOf(address(pool)));
    }
}

/// @notice Invariants with swaps, deposits, withdrawals and donations mixed together.
contract MiniAMMFullInvariantTest is Test {
    MiniAMM internal pool;
    MockERC20 internal a;
    MockERC20 internal b;
    Handler internal handler;

    function setUp() public {
        a = new MockERC20("A", "A");
        b = new MockERC20("B", "B");
        pool = new MiniAMM(a, b);
        a.mint(address(this), 1e24);
        b.mint(address(this), 1e24);
        a.approve(address(pool), type(uint256).max);
        b.approve(address(pool), type(uint256).max);
        pool.addLiquidity(1e21, 4e21, 0);

        handler = new Handler(pool, a, b, false);
        targetContract(address(handler));
    }

    /// Rounding always favours the pool: one share is never worth less than before.
    function invariant_shareValueNeverDecreases() public view {
        assertFalse(handler.shareValueDecreased());
    }

    /// Internal accounting never claims more tokens than the pool really holds.
    function invariant_reservesBackedByBalances() public view {
        assertLe(pool.reserveA(), a.balanceOf(address(pool)));
        assertLe(pool.reserveB(), b.balanceOf(address(pool)));
    }

    /// The 1000 locked shares can never be withdrawn, so the pool never becomes empty.
    function invariant_lockedLiquidity() public view {
        assertEq(pool.balanceOf(pool.DEAD()), pool.MINIMUM_LIQUIDITY());
        assertGt(pool.reserveA(), 0);
        assertGt(pool.reserveB(), 0);
    }
}
