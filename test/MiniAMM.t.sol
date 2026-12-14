// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20, CallbackToken, ReentrancyAttacker} from "./mocks/Mocks.sol";

contract MiniAMMTest is Test {
    MockERC20 internal a;
    MockERC20 internal b;
    MiniAMM internal pool;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal trader = makeAddr("trader");

    event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event Swap(
        address indexed sender, address indexed tokenIn, uint256 amountIn, uint256 amountOut, address indexed to
    );

    function setUp() public {
        a = new MockERC20("Token A", "A");
        b = new MockERC20("Token B", "B");
        pool = new MiniAMM(a, b);

        address[3] memory users = [alice, bob, trader];
        for (uint256 i; i < users.length; ++i) {
            a.mint(users[i], 1e30);
            b.mint(users[i], 1e30);
            vm.startPrank(users[i]);
            a.approve(address(pool), type(uint256).max);
            b.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _seed() internal returns (uint256 shares) {
        vm.prank(alice);
        (,, shares) = pool.addLiquidity(1_000_000, 4_000_000, 0);
    }

    // =============================================================
    //  Constructor
    // =============================================================

    function test_constructor_rejectsBadTokens() public {
        vm.expectRevert("zero token");
        new MiniAMM(IERC20(address(0)), b);
        vm.expectRevert("identical tokens");
        new MiniAMM(a, a);
    }

    // =============================================================
    //  Step 1 — math (values computed independently in Python)
    // =============================================================

    function test_getAmountOut_knownValues() public view {
        assertEq(pool.getAmountOut(100, 1000, 1000), 90);
        assertEq(pool.getAmountOut(100_000, 1_000_000, 4_000_000), 362_644);
        assertEq(pool.getAmountOut(1, 1000, 1000), 0); // dust rounds to 0, no revert
        assertEq(pool.getAmountOut(1e18, 50e18, 100e18), 1_955_016_961_782_065_611);
        assertEq(pool.getAmountOut(5_000_000, 1_000_000, 1_000_000), 832_915);
        assertEq(pool.getAmountOut(12_345, 67_890, 111_111), 17_052);
    }

    function test_getAmountOut_reverts() public {
        vm.expectRevert("insufficient input amount");
        pool.getAmountOut(0, 1000, 1000);
        vm.expectRevert("insufficient liquidity");
        pool.getAmountOut(1, 0, 1000);
        vm.expectRevert("insufficient liquidity");
        pool.getAmountOut(1, 1000, 0);
    }

    function test_quote() public {
        assertEq(pool.quote(100, 1000, 4000), 400);
        assertEq(pool.quote(3, 7, 10), 4); // 30/7 = 4.28 -> 4
        vm.expectRevert("insufficient amount");
        pool.quote(0, 1, 1);
        vm.expectRevert("insufficient liquidity");
        pool.quote(1, 0, 1);
    }

    // =============================================================
    //  Step 2 — addLiquidity
    // =============================================================

    function test_addLiquidity_first() public {
        vm.expectEmit(address(pool));
        emit LiquidityAdded(alice, 1_000_000, 4_000_000, 1_999_000);
        uint256 shares = _seed();

        assertEq(shares, 1_999_000);
        assertEq(pool.balanceOf(alice), 1_999_000);
        assertEq(pool.balanceOf(pool.DEAD()), 1000);
        assertEq(pool.totalSupply(), 2_000_000);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(pool.reserveB(), 4_000_000);
        assertEq(a.balanceOf(address(pool)), 1_000_000);
        assertEq(b.balanceOf(address(pool)), 4_000_000);
    }

    function test_addLiquidity_firstTooSmall() public {
        vm.prank(alice);
        vm.expectRevert("insufficient initial liquidity");
        pool.addLiquidity(1000, 1000, 0); // sqrt = 1000, not > 1000
    }

    function test_addLiquidity_zeroAmounts() public {
        vm.startPrank(alice);
        vm.expectRevert("insufficient amount");
        pool.addLiquidity(0, 1000, 0);
        vm.expectRevert("insufficient amount");
        pool.addLiquidity(1000, 0, 0);
        vm.stopPrank();
    }

    function test_addLiquidity_proportional() public {
        _seed();
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(500_000, 2_000_000, 0);
        assertEq(usedA, 500_000);
        assertEq(usedB, 2_000_000);
        assertEq(shares, 1_000_000); // half of the existing 2_000_000 supply
        assertEq(pool.reserveA(), 1_500_000);
        assertEq(pool.reserveB(), 6_000_000);
    }

    function test_addLiquidity_unbalanced_tooMuchB_excessNotTaken() public {
        _seed();
        uint256 bBefore = b.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(500_000, 9_999_999, 0);
        assertEq(usedA, 500_000);
        assertEq(usedB, 2_000_000);
        assertEq(shares, 1_000_000);
        assertEq(bBefore - b.balanceOf(bob), 2_000_000, "only usedB pulled");
        assertEq(b.balanceOf(address(pool)), 6_000_000);
    }

    function test_addLiquidity_unbalanced_tooMuchA_excessNotTaken() public {
        _seed();
        uint256 aBefore = a.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(9_999_999, 400_000, 0);
        assertEq(usedA, 100_000);
        assertEq(usedB, 400_000);
        assertEq(shares, 200_000);
        assertEq(aBefore - a.balanceOf(bob), 100_000, "only usedA pulled");
    }

    function test_addLiquidity_minShares() public {
        _seed();
        vm.prank(bob);
        vm.expectRevert("slippage: shares");
        pool.addLiquidity(500_000, 2_000_000, 1_000_001);
    }

    function test_addLiquidity_dustGivesZeroShares() public {
        _seed();
        // 1 wei of A -> quote 4 B -> shares = min(1*2e6/1e6, 4*2e6/4e6) = 2, fine;
        // but with a big pool a tiny deposit rounds to 0 shares and must revert.
        vm.prank(bob);
        (,, uint256 s) = pool.addLiquidity(1, 4, 0);
        assertEq(s, 2);

        MockERC20 x = new MockERC20("X", "X");
        MockERC20 y = new MockERC20("Y", "Y");
        MiniAMM p2 = new MiniAMM(x, y);
        x.mint(address(this), 1e40);
        y.mint(address(this), 1e40);
        x.approve(address(p2), type(uint256).max);
        y.approve(address(p2), type(uint256).max);
        p2.addLiquidity(1e24, 1e24, 0);
        // donate to make each share worth a lot, then sync
        x.transfer(address(p2), 1e30);
        y.transfer(address(p2), 1e30);
        p2.sync();
        vm.expectRevert("insufficient shares minted");
        p2.addLiquidity(1, 1, 0);
    }

    function test_addLiquidity_noApprove_revertsWithoutSideEffects() public {
        _seed();
        address carol = makeAddr("carol");
        a.mint(carol, 1e24);
        b.mint(carol, 1e24);
        vm.prank(carol);
        a.approve(address(pool), type(uint256).max); // approves only A
        vm.prank(carol);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(pool), 0, 400_000)
        );
        pool.addLiquidity(100_000, 400_000, 0);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(a.balanceOf(carol), 1e24);
        assertEq(pool.balanceOf(carol), 0);
    }

    // =============================================================
    //  Step 3 — removeLiquidity
    // =============================================================

    function test_removeLiquidity_partial() public {
        _seed();
        uint256 aBefore = a.balanceOf(alice);
        uint256 bBefore = b.balanceOf(alice);

        vm.expectEmit(address(pool));
        emit LiquidityRemoved(alice, 500_000, 2_000_000, 1_000_000);
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(1_000_000, 500_000, 2_000_000);

        assertEq(outA, 500_000);
        assertEq(outB, 2_000_000);
        assertEq(a.balanceOf(alice) - aBefore, 500_000);
        assertEq(b.balanceOf(alice) - bBefore, 2_000_000);
        assertEq(pool.reserveA(), 500_000);
        assertEq(pool.reserveB(), 2_000_000);
        assertEq(pool.totalSupply(), 1_000_000);
    }

    function test_removeLiquidity_lastProvider_lockedSharesStay() public {
        _seed();
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(1_999_000, 0, 0);
        assertEq(outA, 999_500); // 1_999_000 * 1_000_000 / 2_000_000
        assertEq(outB, 3_998_000);
        assertEq(pool.totalSupply(), 1000);
        assertEq(pool.balanceOf(pool.DEAD()), 1000);
        assertEq(pool.reserveA(), 500);
        assertEq(pool.reserveB(), 2000);

        // the pool still works: a new LP can join at the same price
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(1000, 4000, 0);
        assertEq(usedA, 1000);
        assertEq(usedB, 4000);
        assertEq(shares, 2000);
    }

    function test_removeLiquidity_reverts() public {
        _seed();
        vm.startPrank(alice);
        vm.expectRevert("zero shares");
        pool.removeLiquidity(0, 0, 0);
        vm.expectRevert("slippage: amountA");
        pool.removeLiquidity(1_000_000, 500_001, 0);
        vm.expectRevert("slippage: amountB");
        pool.removeLiquidity(1_000_000, 0, 2_000_001);
        vm.expectRevert("insufficient liquidity burned");
        pool.removeLiquidity(1, 0, 0); // 1 * 1e6 / 2e6 = 0
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 1_999_000, 2_000_000)
        );
        pool.removeLiquidity(2_000_000, 0, 0);
        vm.stopPrank();
    }

    // =============================================================
    //  Step 4 — swap
    // =============================================================

    function test_swap_AtoB_matchesTaskExample() public {
        _seed();
        uint256 kBefore = pool.reserveA() * pool.reserveB();
        uint256 bBefore = b.balanceOf(bob);

        vm.expectEmit(address(pool));
        emit Swap(trader, address(a), 100_000, 362_644, bob);
        vm.prank(trader);
        uint256 out = pool.swap(a, 100_000, 362_644, bob);

        assertEq(out, 362_644);
        assertEq(b.balanceOf(bob) - bBefore, 362_644, "recipient is `to`");
        assertEq(pool.reserveA(), 1_100_000);
        assertEq(pool.reserveB(), 3_637_356);
        uint256 kAfter = pool.reserveA() * pool.reserveB();
        assertEq(kBefore, 4_000_000_000_000);
        assertEq(kAfter, 4_001_091_600_000);
    }

    function test_swap_BtoA() public {
        _seed();
        uint256 expected = pool.getAmountOut(400_000, 4_000_000, 1_000_000);
        vm.prank(trader);
        uint256 out = pool.swap(b, 400_000, expected, trader);
        assertEq(out, expected);
        assertEq(out, 90_661);
        assertEq(pool.reserveA(), 1_000_000 - out);
        assertEq(pool.reserveB(), 4_400_000);
    }

    function test_swap_minAmountOut() public {
        _seed();
        vm.prank(trader);
        vm.expectRevert("slippage: amountOut");
        pool.swap(a, 100_000, 362_645, trader);
    }

    function test_swap_reverts() public {
        vm.startPrank(trader);
        vm.expectRevert("no liquidity");
        pool.swap(a, 100, 0, trader);
        vm.stopPrank();

        _seed();
        MockERC20 other = new MockERC20("O", "O");
        vm.startPrank(trader);
        vm.expectRevert("invalid token");
        pool.swap(other, 100, 0, trader);
        vm.expectRevert("zero recipient");
        pool.swap(a, 100, 0, address(0));
        vm.expectRevert("insufficient input amount");
        pool.swap(a, 0, 0, trader);
        vm.expectRevert("insufficient output amount");
        pool.swap(b, 1, 0, trader); // 1 wei of B -> 0 A
        vm.stopPrank();
    }

    function test_swap_feeGoesToLPs() public {
        _seed();
        for (uint256 i; i < 20; ++i) {
            vm.startPrank(trader);
            uint256 out = pool.swap(a, 50_000, 0, trader);
            pool.swap(b, out, 0, trader);
            vm.stopPrank();
        }
        // round trips leave fees in the pool -> alice gets more than she put in (in value terms)
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(1_999_000, 0, 0);
        // price-independent value check: the product of what she gets back grew vs. a no-trade exit
        // (no-trade exit would be 999_500 A and 3_998_000 B)
        assertGt(outA * outB, uint256(999_500) * 3_998_000);
    }

    // =============================================================
    //  Step 5 — security
    // =============================================================

    function _callbackPool() internal returns (MiniAMM p, CallbackToken cb, MockERC20 mb, ReentrancyAttacker att) {
        cb = new CallbackToken();
        mb = new MockERC20("B", "B");
        p = new MiniAMM(cb, mb);
        cb.mint(address(this), 1e24);
        mb.mint(address(this), 1e24);
        cb.approve(address(p), type(uint256).max);
        mb.approve(address(p), type(uint256).max);
        p.addLiquidity(100e18, 100e18, 0);

        att = new ReentrancyAttacker(p);
        mb.mint(address(att), 1e24);
        cb.mint(address(att), 1e24);
    }

    function test_reentrancy_swapCallbackIsBlocked() public {
        (,,, ReentrancyAttacker att) = _callbackPool();
        att.setMode(ReentrancyAttacker.Mode.Revert);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        att.doSwapBtoA(10e18);
    }

    function test_reentrancy_reservesAlreadyUpdatedDuringCallback() public {
        (MiniAMM p,,, ReentrancyAttacker att) = _callbackPool();
        att.setMode(ReentrancyAttacker.Mode.TryCatch);
        uint256 out = att.doSwapBtoA(10e18);

        assertTrue(att.hookCalled());
        assertFalse(att.reentrySucceeded(), "re-entry must fail");
        // CEI: inside the callback the attacker already sees the post-trade reserves
        assertEq(att.seenReserveA(), 100e18 - out);
        assertEq(att.seenReserveB(), 110e18);
        assertEq(p.reserveA(), 100e18 - out);
        assertEq(p.reserveB(), 110e18);
    }

    function test_reentrancy_removeLiquidityCallbackIsBlocked() public {
        (MiniAMM p,,, ReentrancyAttacker att) = _callbackPool();
        uint256 shares = att.doAdd(10e18, 10e18);
        att.setMode(ReentrancyAttacker.Mode.TryCatch);
        att.doRemove(shares);
        assertFalse(att.reentrySucceeded());
        // tokenA is sent first; at that moment BOTH reserves are already reduced
        assertEq(att.seenReserveA(), p.reserveA());
        assertEq(att.seenReserveB(), p.reserveB());
    }

    function test_donation_doesNotMovePrice() public {
        _seed();
        uint256 before = pool.getAmountOut(10_000, pool.reserveA(), pool.reserveB());
        vm.prank(bob);
        b.transfer(address(pool), 1_000_000); // direct donation
        assertEq(pool.reserveB(), 4_000_000);
        vm.prank(trader);
        uint256 out = pool.swap(a, 10_000, 0, trader);
        assertEq(out, before);
    }

    // =============================================================
    //  Bonus 1 — getAmountIn
    // =============================================================

    function test_getAmountIn() public {
        assertEq(pool.getAmountIn(90, 1000, 1000), 100);
        assertEq(pool.getAmountIn(1e18, 100e18, 50e18), 2_046_957_198_124_987_207);
        vm.expectRevert("insufficient output amount");
        pool.getAmountIn(0, 1000, 1000);
        vm.expectRevert("insufficient liquidity");
        pool.getAmountIn(1, 0, 1000);
        vm.expectRevert("insufficient liquidity");
        pool.getAmountIn(1000, 1000, 1000);
    }

    // =============================================================
    //  Bonus 2 — sync / skim
    // =============================================================

    function test_sync_absorbsDonation() public {
        _seed();
        vm.prank(bob);
        a.transfer(address(pool), 500);
        vm.prank(bob);
        b.transfer(address(pool), 700);
        vm.prank(trader); // anyone
        pool.sync();
        assertEq(pool.reserveA(), 1_000_500);
        assertEq(pool.reserveB(), 4_000_700);
    }

    function test_skim_sendsExcess() public {
        _seed();
        vm.prank(bob);
        a.transfer(address(pool), 500);
        address sink = makeAddr("sink");
        vm.prank(trader);
        pool.skim(sink);
        assertEq(a.balanceOf(sink), 500);
        assertEq(b.balanceOf(sink), 0);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(a.balanceOf(address(pool)), 1_000_000);
    }

    // =============================================================
    //  Fuzz
    // =============================================================

    /// getAmountOut can never drain the pool.
    function testFuzz_getAmountOut_lessThanReserveOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public
        view
    {
        amountIn = bound(amountIn, 1, 1e36);
        reserveIn = bound(reserveIn, 1, 1e36);
        reserveOut = bound(reserveOut, 1, 1e36);
        assertLt(pool.getAmountOut(amountIn, reserveIn, reserveOut), reserveOut);
    }

    /// Paying getAmountIn(x) always yields at least x (rounding favours the pool).
    function testFuzz_getAmountIn_roundTrip(uint256 amountOut, uint256 reserveIn, uint256 reserveOut) public view {
        // keep amountIn * 997 * reserveOut inside uint256 when amountOut is close to reserveOut
        reserveIn = bound(reserveIn, 1e3, 1e18);
        reserveOut = bound(reserveOut, 1e3, 1e18);
        amountOut = bound(amountOut, 1, reserveOut - 1);
        uint256 amountIn = pool.getAmountIn(amountOut, reserveIn, reserveOut);
        assertGe(pool.getAmountOut(amountIn, reserveIn, reserveOut), amountOut);
    }

    /// A single swap never decreases k.
    function testFuzz_swap_kNeverDecreases(uint256 amountIn, bool aToB) public {
        _seed();
        amountIn = bound(amountIn, 1, 1e24);
        IERC20 tIn = aToB ? IERC20(a) : IERC20(b);
        (uint256 rIn, uint256 rOut) = aToB ? (pool.reserveA(), pool.reserveB()) : (pool.reserveB(), pool.reserveA());
        vm.assume(pool.getAmountOut(amountIn, rIn, rOut) > 0);
        uint256 kBefore = pool.reserveA() * pool.reserveB();
        vm.prank(trader);
        pool.swap(tIn, amountIn, 0, trader);
        assertGe(pool.reserveA() * pool.reserveB(), kBefore);
    }

    /// Add then immediately remove never returns more than was deposited.
    function testFuzz_addRemove_noFreeMoney(uint256 amtA, uint256 amtB) public {
        _seed();
        amtA = bound(amtA, 1, 1e24);
        amtB = bound(amtB, 1, 1e24);
        vm.startPrank(bob);
        uint256 a0 = a.balanceOf(bob);
        uint256 b0 = b.balanceOf(bob);
        try pool.addLiquidity(amtA, amtB, 0) returns (uint256, uint256, uint256 shares) {
            try pool.removeLiquidity(shares, 0, 0) {} catch {}
        } catch {}
        vm.stopPrank();
        assertLe(a.balanceOf(bob), a0);
        assertLe(b.balanceOf(bob), b0);
    }
}
