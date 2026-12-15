# MiniAMM

![tests](https://github.com/Aiidanaqq/mini-amm/actions/workflows/test.yml/badge.svg)

A minimal constant-product automated market maker (the Uniswap V2 idea) for **one token pair**, written in Solidity
and tested with Foundry: unit tests, fuzz tests, stateful invariant tests and a re-entrancy attack.

The pool holds two ERC-20 tokens. Liquidity providers deposit both and get LP shares; the pool contract **is** the LP
token (it inherits OpenZeppelin `ERC20`). Traders swap one token for the other at the price given by
`reserveA · reserveB = k` and pay a 0.3% fee that stays in the pool and goes to the LPs.

```
src/MiniAMM.sol                 the pool
test/MiniAMM.t.sol              unit + fuzz tests (32)
test/MiniAMM.invariant.t.sol    stateful invariant tests (5)
test/mocks/Mocks.sol            mock ERC-20, ERC-777-style callback token, re-entrancy attacker
script/price_impact.py          reproduces the price-impact chart below
script/Deploy.s.sol             deploys test tokens + pool to a local Anvil chain for the web UI
frontend/                       web UI: wallet, reserves, swap, add/remove liquidity (plain JS + ethers v6)
lib/                            forge-std v1.9.7, OpenZeppelin Contracts v5.4.0 (git submodules)
.github/workflows/test.yml      CI: fmt check, build, tests on every push
```

## Quick start

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone --recurse-submodules https://github.com/Aiidanaqq/mini-amm.git
cd mini-amm
forge build
forge test            # 37 tests: unit, fuzz (1000 runs each), invariant (256 runs x 50 calls)
forge test -vvv --mt test_reentrancy   # just the attack tests
```

## API

| Function | What it does |
|---|---|
| `addLiquidity(amountADesired, amountBDesired, minShares)` | Deposit at the current ratio, pull only the amounts actually used, mint shares |
| `removeLiquidity(shares, minAmountA, minAmountB)` | Burn shares, receive a pro-rata part of both reserves |
| `swap(tokenIn, amountIn, minAmountOut, to)` | Exact-input swap with a 0.3% fee |
| `quote(amountIn, reserveIn, reserveOut)` | Amount of the other token at the current ratio (no fee) |
| `getAmountOut(amountIn, reserveIn, reserveOut)` | Output of an exact-input swap |
| `getAmountIn(amountOut, reserveIn, reserveOut)` | Input needed for an exact output (rounded up) |
| `sync()` / `skim(to)` | Absorb or withdraw tokens that were sent to the pool directly |

## Web UI

![MiniAMM web UI](docs/frontend.png)

A small single-page app in `frontend/` (plain HTML/CSS/JS, [ethers v6](https://docs.ethers.org/v6/) vendored, no build
step). It talks to the deployed pool directly:

- connect **MetaMask** (adds/switches to the local Anvil network) or use one of Anvil's **test accounts** in one click
- live reserves, spot price, `k`, your balances, LP shares and pool share (refreshes every block)
- **swap** in both directions: quote from the contract's own `getAmountOut`, price impact, slippage tolerance →
  `minAmountOut`, automatic `approve`
- **add liquidity** (amount B is auto-filled at the pool ratio, shows what will actually be used and the expected shares)
  and **remove liquidity** (25 / 50 / 75 / 100% buttons)
- revert reasons from the contract are shown as-is (e.g. `slippage: amountOut`)
- "Get 10,000 test tokens" faucet and a feed of recent `Swap` / `LiquidityAdded` / `LiquidityRemoved` events

### Run it locally (3 terminals)

```bash
# 1. local blockchain
anvil

# 2. deploy two test tokens + the pool, seed 100,000 A / 400,000 B, write frontend/deployments.json
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast

# 3. serve the page
cd frontend && python3 -m http.server 5173
```

Open http://127.0.0.1:5173 and click **Use test account** (no wallet needed) or **Connect MetaMask**. For MetaMask,
import one of the Anvil private keys printed by `anvil` (they are public test keys, never use them on a real network).
If you restart `anvil`, run the deploy script again: the chain starts empty.

## How it differs from Uniswap V2

| | Uniswap V2 | MiniAMM |
|---|---|---|
| Pairs | Factory deploys one pair contract per token pair, Router on top | One pool, one pair, no factory, no router |
| Swap API | Optimistic `swap(amount0Out, amount1Out, to, data)`: send first, check `k` after | Exact-input `swap(tokenIn, amountIn, minAmountOut, to)`: pull input, compute output |
| Flash swaps | Yes (`data` callback) | No |
| Price oracle | TWAP accumulators `price0CumulativeLast` / `price1CumulativeLast` | No |
| Protocol fee | Optional 1/6 of LP fees (`feeTo`) | No |
| Reserves | `uint112` + timestamp packed in one slot | Two `uint256` |
| Re-entrancy | Custom `lock` modifier | OpenZeppelin `ReentrancyGuard` + checks-effects-interactions |

The swap and liquidity math is the same, so `getAmountOut` gives the same numbers as Uniswap V2's
`UniswapV2Library.getAmountOut` for the same reserves.

## Deriving `getAmountOut` from `x · y = k`

Let `x = reserveIn`, `y = reserveOut`, the trader sends `Δx` and receives `Δy`. The fee is taken from the input,
so only `Δx' = Δx · 997/1000` takes part in the curve. The product must not drop:

```
(x + Δx') · (y − Δy) = x · y                       keep k constant (with the fee-reduced input)
y − Δy = x·y / (x + Δx')                           divide by (x + Δx')
Δy = y − x·y / (x + Δx') = y · Δx' / (x + Δx')     common denominator
Δy = y · (Δx·997/1000) / (x + Δx·997/1000)         substitute Δx'
Δy = (Δx·997 · y) / (x·1000 + Δx·997)              multiply top and bottom by 1000
```

That is exactly the code: `inWithFee = amountIn * 997; out = inWithFee * reserveOut / (reserveIn * 1000 + inWithFee)`.
Integer division rounds `Δy` down, so the trader gets at most the exact value and `k` can only grow. The pool then
holds the full `Δx` (not `Δx'`), so the remaining 0.3% stays in the reserves and raises `k` for the LPs.

Worked example (from the tests): reserves `1,000,000 A / 4,000,000 B`, sell `100,000 A`
→ `99,700,000 · 4,000,000 / (1,000,000,000 + 99,700,000) = 362,644 B`;
`k` goes from `4,000,000,000,000` to `1,100,000 · 3,637,356 = 4,001,091,600,000`.

`getAmountIn` is the same equation solved for `Δx`:
`Δx = x · Δy · 1000 / ((y − Δy) · 997)`, plus 1 wei so rounding goes in the pool's favour.

## Price impact

The spot price of A in the pool above is 4 B. A trade moves along the curve, so the average price you get is worse
than spot, and the gap grows quickly with trade size:

![Price impact vs trade size](docs/price-impact.png)

| Sell A (% of reserveA) | Receive B | Avg. price (B per A) | Worse than spot by |
|---:|---:|---:|---:|
| 1,000 (0.1%) | 3,984 | 3.984 | 0.40% |
| 10,000 (1%) | 39,486 | 3.949 | 1.29% |
| 50,000 (5%) | 189,931 | 3.799 | 5.03% |
| 100,000 (10%) | 362,644 | 3.626 | 9.34% |
| 250,000 (25%) | 798,078 | 3.192 | 20.19% |
| 500,000 (50%) | 1,330,663 | 2.661 | 33.47% |
| 1,000,000 (100%) | 1,996,995 | 1.997 | 50.08% |

For small trades the loss is about the 0.3% fee; for a trade the size of the pool it is about half the value.
Deep pools mean low price impact, which is why liquidity matters.

## Security model

**Slippage.** The price can change between signing and inclusion (other trades, front-running). Every state-changing
function takes a floor (`minShares`, `minAmountA` / `minAmountB`, `minAmountOut`) and reverts if the result is below
it. Tested in `test_addLiquidity_minShares`, `test_removeLiquidity_reverts`, `test_swap_minAmountOut`.

**Re-entrancy.** A token with transfer hooks (ERC-777 style) can call back into the pool in the middle of a transfer.
If reserves were updated only after sending tokens out, the attacker would swap again at the stale price. Two
independent defences:

1. `nonReentrant` on `addLiquidity`, `removeLiquidity`, `swap`, `sync`, `skim`: any nested call reverts with
   `ReentrancyGuardReentrantCall`.
2. Checks → effects → interactions: reserves (and the LP burn) are final **before** any token leaves the pool.

`test/mocks/Mocks.sol` has a `CallbackToken` and a `ReentrancyAttacker`. The tests show that the nested `swap`
reverts and that, inside the callback, the attacker already sees the post-trade reserves
(`test_reentrancy_reservesAlreadyUpdatedDuringCallback`).

**Share-inflation attack (first depositor).** Without protection, the first LP could mint 1 share, then donate a lot of
tokens, so one share becomes very expensive and later deposits round down to 0 shares, and the attacker takes their
tokens. Two things close this:

- `MINIMUM_LIQUIDITY = 1000` shares from the first deposit are minted to `0x…dEaD` and locked forever. The pool can
  never return to a near-empty state, and inflating the share price costs the attacker 1000× more.
- Reserves are internal accounting, not `balanceOf`, so a plain donation does not change the price or the share
  value until someone calls `sync()`. Deposits that would round to 0 shares revert (`insufficient shares minted`).

**Donations / balance manipulation.** Price and share maths never read `balanceOf(address(this))`.
Tokens sent directly to the pool are ignored until `sync()` (adds them to reserves, i.e. gifts them to LPs) or
`skim(to)` (sends the excess out). `test_donation_doesNotMovePrice`.

**Rounding.** Every rounding goes in favour of the pool: `getAmountOut` and LP payouts round down, `getAmountIn` rounds
up, minted shares round down. The invariant test checks that the value of one share (`k / totalSupply²`) never
decreases over random sequences of deposits, withdrawals, swaps and donations.

### Invariants checked by the fuzzer

| Invariant | Test |
|---|---|
| After any sequence of swaps, `reserveA · reserveB` never decreases | `invariant_kNeverDecreasesOnSwaps` |
| Value of one LP share never decreases (all operations mixed) | `invariant_shareValueNeverDecreases` |
| Reserves are always backed by real balances | `invariant_reservesBackedByBalances`, `invariant_reservesMatchBalances` |
| The 1000 locked shares stay locked, the pool is never empty | `invariant_lockedLiquidity` |
| `getAmountOut(x) < reserveOut` for any `x` | `testFuzz_getAmountOut_lessThanReserveOut` |
| Paying `getAmountIn(y)` always yields at least `y` | `testFuzz_getAmountIn_roundTrip` |
| Add + remove right away never returns more than deposited | `testFuzz_addRemove_noFreeMoney` |

## Known limitations

- **Fee-on-transfer tokens** are not supported: the pool assumes it received exactly `amountIn`, so reserves would
  drift above real balances.
- **Rebasing tokens** are not supported: balances change without transfers, and reserves go out of sync
  (`sync()` / `skim()` can fix this manually but not continuously).
- **Sandwich attacks**: the only protection is the trader's own `minAmountOut`. A loose limit can still be fully
  exploited by an MEV bot. There is no deadline parameter either, so a transaction can be held and included later.
- **No price oracle**: the spot price of this pool can be moved inside one transaction and must not be used as an
  oracle by other contracts.
- One pair per deployment, no factory, no router, no multi-hop swaps, no flash swaps.

## License

MIT
