/* MiniAMM web UI — plain JS + ethers v6 (vendored, no build step). */
const { ethers } = window;

const RPC_URL = "http://127.0.0.1:8545";
// Anvil's default accounts #0..#2. These keys are PUBLIC test keys: only for the local chain.
const ANVIL_KEYS = [
  "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
  "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
];

const POOL_ABI = [
  "function tokenA() view returns (address)",
  "function tokenB() view returns (address)",
  "function reserveA() view returns (uint256)",
  "function reserveB() view returns (uint256)",
  "function totalSupply() view returns (uint256)",
  "function balanceOf(address) view returns (uint256)",
  "function MINIMUM_LIQUIDITY() view returns (uint256)",
  "function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) view returns (uint256)",
  "function addLiquidity(uint256 amountADesired, uint256 amountBDesired, uint256 minShares) returns (uint256, uint256, uint256)",
  "function removeLiquidity(uint256 shares, uint256 minAmountA, uint256 minAmountB) returns (uint256, uint256)",
  "function swap(address tokenIn, uint256 amountIn, uint256 minAmountOut, address to) returns (uint256)",
  "event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares)",
  "event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares)",
  "event Swap(address indexed sender, address indexed tokenIn, uint256 amountIn, uint256 amountOut, address indexed to)",
];
const ERC20_ABI = [
  "function symbol() view returns (string)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address owner, address spender) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function mint(address to, uint256 amount)",
];

// ---------------------------------------------------------------- state
const S = {
  dep: null,            // deployments.json
  readProvider: null,
  signer: null,
  account: null,
  pool: null, tokA: null, tokB: null,  // read-only contracts
  symA: "A", symB: "B",
  rA: 0n, rB: 0n, ts: 0n,
  balA: 0n, balB: 0n, balLP: 0n,
  aToB: true,
  quoteOut: 0n,
  busy: false,
};

const $ = (id) => document.getElementById(id);
const ZERO = 0n;

// ---------------------------------------------------------------- helpers
function fmt(v, dp = 4) {
  const n = Number(ethers.formatUnits(v, 18));
  return n.toLocaleString("en-US", { maximumFractionDigits: dp });
}
function plain(v, dp = 6) {
  // number for an <input>: no thousands separators, at most `dp` decimals
  const [i, f = ""] = ethers.formatUnits(v, 18).split(".");
  const frac = f.slice(0, dp).replace(/0+$/, "");
  return frac ? `${i}.${frac}` : i;
}
function parse(str) {
  const s = (str || "").trim().replace(",", ".");
  if (!s || !/^\d*\.?\d*$/.test(s) || s === ".") return null;
  try { return ethers.parseUnits(s, 18); } catch { return null; }
}
function slippageBps() {
  const p = Number(($("slippage").value || "0").replace(",", "."));
  if (!isFinite(p) || p < 0) return 50;
  return Math.min(Math.round(p * 100), 5000);
}
function withSlippage(v) { return (v * BigInt(10000 - slippageBps())) / 10000n; }
function short(a) { return a.slice(0, 6) + "…" + a.slice(-4); }
function sqrt(n) {
  if (n < 2n) return n;
  let x = n, y = (x + 1n) / 2n;
  while (y < x) { x = y; y = (x + n / x) / 2n; }
  return x;
}
function errMsg(e) {
  if (e?.code === "ACTION_REJECTED" || e?.code === 4001) return "Transaction rejected in wallet";
  return e?.reason || e?.revert?.args?.[0] || e?.info?.error?.message || e?.shortMessage || e?.message || String(e);
}

let toastTimer;
function toast(msg, kind = "ok", sticky = false) {
  const t = $("toast");
  t.textContent = msg;
  t.className = "toast " + kind;
  clearTimeout(toastTimer);
  if (!sticky) toastTimer = setTimeout(() => t.classList.add("hidden"), 5000);
}
function banner(html) {
  const b = $("banner");
  if (!html) return b.classList.add("hidden");
  b.innerHTML = html;
  b.classList.remove("hidden");
}

// ---------------------------------------------------------------- boot
async function boot() {
  try {
    const res = await fetch("deployments.json", { cache: "no-store" });
    if (!res.ok) throw new Error("missing");
    S.dep = await res.json();
  } catch {
    banner("No <code>deployments.json</code> found. Start <code>anvil</code> and run " +
      "<code>forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast</code>, then reload.");
    return;
  }
  S.readProvider = new ethers.JsonRpcProvider(RPC_URL, undefined, { staticNetwork: true, pollingInterval: 1000, cacheTimeout: -1 });
  try {
    await S.readProvider.getBlockNumber();
    const code = await S.readProvider.getCode(S.dep.pool);
    if (code === "0x") throw new Error("no-code");
  } catch (e) {
    banner(e.message === "no-code"
      ? "The pool from <code>deployments.json</code> is not on this chain (Anvil was restarted?). Run the deploy script again and reload."
      : "Can't reach a local node at <code>" + RPC_URL + "</code>. Start it with <code>anvil</code> and reload.");
    return;
  }
  bindContracts(S.readProvider);
  S.symA = await S.tokA.symbol();
  S.symB = await S.tokB.symbol();
  document.querySelectorAll(".symA").forEach((el) => (el.textContent = S.symA));
  document.querySelectorAll(".symB").forEach((el) => (el.textContent = S.symB));
  $("network").textContent = "chain " + S.dep.chainId;
  $("network").classList.add("ok");
  await refresh();
  S.readProvider.on("block", () => refresh());
}

function bindContracts(runner) {
  S.pool = new ethers.Contract(S.dep.pool, POOL_ABI, runner);
  S.tokA = new ethers.Contract(S.dep.tokenA, ERC20_ABI, runner);
  S.tokB = new ethers.Contract(S.dep.tokenB, ERC20_ABI, runner);
}

// ---------------------------------------------------------------- wallets
async function connectDev() {
  if (!S.dep) return;
  const idx = Number($("devAccount").value);
  const wallet = new ethers.Wallet(ANVIL_KEYS[idx], S.readProvider);
  await setSigner(wallet, wallet.address, "Anvil #" + idx);
}

async function connectMetaMask() {
  if (!window.ethereum) return toast("MetaMask not found. Install it, or use a test account.", "err");
  if (!S.dep) return;
  try {
    const bp = new ethers.BrowserProvider(window.ethereum);
    await bp.send("eth_requestAccounts", []);
    const net = await bp.getNetwork();
    if (Number(net.chainId) !== Number(S.dep.chainId)) await switchChain();
    const signer = await new ethers.BrowserProvider(window.ethereum).getSigner();
    await setSigner(signer, await signer.getAddress(), "MetaMask");
    window.ethereum.on?.("accountsChanged", () => location.reload());
    window.ethereum.on?.("chainChanged", () => location.reload());
  } catch (e) {
    toast(errMsg(e), "err");
  }
}

async function switchChain() {
  const hex = "0x" + Number(S.dep.chainId).toString(16);
  try {
    await window.ethereum.request({ method: "wallet_switchEthereumChain", params: [{ chainId: hex }] });
  } catch (e) {
    if (e.code !== 4902) throw e;
    await window.ethereum.request({
      method: "wallet_addEthereumChain",
      params: [{ chainId: hex, chainName: "Anvil (local)", rpcUrls: [RPC_URL],
        nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 } }],
    });
  }
}

async function setSigner(signer, address, label) {
  S.signer = signer;
  S.account = address;
  $("address").textContent = label + " · " + short(address);
  $("btnFaucet").disabled = false;
  toast("Connected " + short(address));
  await refresh();
}

// ---------------------------------------------------------------- reads
let refreshing = false, refreshAgain = false;
async function refresh() {
  if (!S.pool) return;
  if (refreshing) { refreshAgain = true; return; }
  refreshing = true;
  try {
    [S.rA, S.rB, S.ts] = await Promise.all([S.pool.reserveA(), S.pool.reserveB(), S.pool.totalSupply()]);
    if (S.account) {
      [S.balA, S.balB, S.balLP] = await Promise.all([
        S.tokA.balanceOf(S.account), S.tokB.balanceOf(S.account), S.pool.balanceOf(S.account),
      ]);
    }
    renderPool();
    await updateSwapQuote();
    updateAddPreview();
    updateRemovePreview();
    await loadActivity();
  } catch (e) {
    console.error(e);
  } finally {
    refreshing = false;
    if (refreshAgain) { refreshAgain = false; refresh(); }
  }
}

function renderPool() {
  $("resA").textContent = fmt(S.rA, 2);
  $("resB").textContent = fmt(S.rB, 2);
  if (S.rA > ZERO && S.rB > ZERO) {
    const p = Number(S.rB) / Number(S.rA);
    $("price").textContent = `1 ${S.symA} = ${p.toLocaleString("en-US", { maximumFractionDigits: 6 })} ${S.symB}`;
    $("priceInv").textContent = `1 ${S.symB} = ${(1 / p).toLocaleString("en-US", { maximumFractionDigits: 6 })} ${S.symA}`;
  } else {
    $("price").textContent = "empty pool";
    $("priceInv").textContent = "";
  }
  $("k").textContent = Number(ethers.formatUnits(S.rA * S.rB, 36)).toExponential(6);
  if (S.account) {
    $("balA").textContent = fmt(S.balA, 2);
    $("balB").textContent = fmt(S.balB, 2);
    $("balLP").textContent = fmt(S.balLP, 4);
    $("share").textContent = S.ts > ZERO ? ((Number(S.balLP) / Number(S.ts)) * 100).toFixed(4) + "%" : "–";
  }
}

// ---------------------------------------------------------------- swap
function swapSides() {
  return S.aToB
    ? { tokIn: S.tokA, symIn: S.symA, symOut: S.symB, rIn: S.rA, rOut: S.rB, bal: S.balA }
    : { tokIn: S.tokB, symIn: S.symB, symOut: S.symA, rIn: S.rB, rOut: S.rA, bal: S.balB };
}

async function updateSwapQuote() {
  const side = swapSides();
  $("symIn").textContent = side.symIn;
  $("symOut").textContent = side.symOut;
  const amt = parse($("amountIn").value);
  S.quoteOut = ZERO;
  let label = S.account ? "Enter an amount" : "Connect a wallet";
  let enabled = false;
  $("impact").className = "";

  if (amt && amt > ZERO && side.rIn > ZERO) {
    try {
      // ask the contract itself (pure function, free eth_call)
      S.quoteOut = await S.pool.getAmountOut(amt, side.rIn, side.rOut);
    } catch { S.quoteOut = ZERO; }
    $("amountOut").value = S.quoteOut > ZERO ? plain(S.quoteOut) : "0";
    const exec = Number(S.quoteOut) / Number(amt);
    const spot = Number(side.rOut) / Number(side.rIn);
    const impact = (1 - exec / spot) * 100;
    $("rate").textContent = `1 ${side.symIn} ≈ ${exec.toLocaleString("en-US", { maximumFractionDigits: 6 })} ${side.symOut}`;
    $("impact").textContent = impact.toFixed(2) + "%";
    $("impact").className = impact > 15 ? "bad" : impact > 3 ? "warn" : "";
    $("minOut").textContent = `${fmt(withSlippage(S.quoteOut), 6)} ${side.symOut}`;
    if (S.account) {
      if (amt > side.bal) label = `Insufficient ${side.symIn} balance`;
      else if (S.quoteOut === ZERO) label = "Amount too small";
      else { label = "Swap"; enabled = true; }
    }
  } else {
    $("amountOut").value = "";
    $("rate").textContent = side.rIn > ZERO
      ? `1 ${side.symIn} = ${(Number(side.rOut) / Number(side.rIn)).toLocaleString("en-US", { maximumFractionDigits: 6 })} ${side.symOut} (spot)`
      : "–";
    $("impact").textContent = "–";
    $("minOut").textContent = "–";
  }
  setBtn("btnSwap", label, enabled);
}

async function doSwap() {
  const side = swapSides();
  const amt = parse($("amountIn").value);
  if (!amt) return;
  await run(async () => {
    await ensureAllowance(side.tokIn, side.symIn, amt);
    const quote = await S.pool.getAmountOut(amt, side.rIn, side.rOut);
    const minOut = withSlippage(quote);
    toast(`Swapping ${fmt(amt)} ${side.symIn}…`, "pending", true);
    const tx = await S.pool.connect(S.signer).swap(await side.tokIn.getAddress(), amt, minOut, S.account);
    await tx.wait();
    $("amountIn").value = "";
    toast(`Swapped ${fmt(amt)} ${side.symIn} → ≥ ${fmt(minOut)} ${side.symOut}`);
  });
}

// ---------------------------------------------------------------- liquidity
function addPlan() {
  const a = parse($("addA").value);
  const b = parse($("addB").value);
  if (!a || !b || a === ZERO || b === ZERO) return null;
  let usedA, usedB, shares;
  if (S.ts === ZERO) {
    usedA = a; usedB = b;
    const l = sqrt(a * b);
    shares = l > 1000n ? l - 1000n : ZERO;
  } else {
    const optB = (a * S.rB) / S.rA;
    if (optB <= b) { usedA = a; usedB = optB; } else { usedA = (b * S.rA) / S.rB; usedB = b; }
    const sA = (usedA * S.ts) / S.rA, sB = (usedB * S.ts) / S.rB;
    shares = sA < sB ? sA : sB;
  }
  return { a, b, usedA, usedB, shares };
}

function updateAddPreview() {
  const plan = addPlan();
  let label = S.account ? "Enter amounts" : "Connect a wallet", enabled = false;
  if (plan) {
    $("addUsed").textContent = `${fmt(plan.usedA)} ${S.symA} + ${fmt(plan.usedB)} ${S.symB}`;
    $("addShares").textContent = fmt(plan.shares, 6) + " MLP";
    if (S.account) {
      if (plan.usedA > S.balA) label = `Insufficient ${S.symA} balance`;
      else if (plan.usedB > S.balB) label = `Insufficient ${S.symB} balance`;
      else if (plan.shares === ZERO) label = "Amount too small";
      else { label = "Add liquidity"; enabled = true; }
    }
  } else {
    $("addUsed").textContent = "–";
    $("addShares").textContent = "–";
  }
  setBtn("btnAdd", label, enabled);
}

async function doAdd() {
  const plan = addPlan();
  if (!plan) return;
  await run(async () => {
    await ensureAllowance(S.tokA, S.symA, plan.usedA);
    await ensureAllowance(S.tokB, S.symB, plan.usedB);
    toast("Adding liquidity…", "pending", true);
    const tx = await S.pool.connect(S.signer).addLiquidity(plan.a, plan.b, withSlippage(plan.shares));
    await tx.wait();
    $("addA").value = ""; $("addB").value = "";
    toast(`Added ${fmt(plan.usedA)} ${S.symA} + ${fmt(plan.usedB)} ${S.symB}`);
  });
}

function removePlan() {
  const s = parse($("removeShares").value);
  if (!s || s === ZERO || S.ts === ZERO) return null;
  return { s, outA: (s * S.rA) / S.ts, outB: (s * S.rB) / S.ts };
}

function updateRemovePreview() {
  const plan = removePlan();
  let label = S.account ? "Enter shares" : "Connect a wallet", enabled = false;
  if (plan) {
    $("removeOut").textContent = `${fmt(plan.outA)} ${S.symA} + ${fmt(plan.outB)} ${S.symB}`;
    if (S.account) {
      if (plan.s > S.balLP) label = "Not enough LP shares";
      else if (plan.outA === ZERO || plan.outB === ZERO) label = "Amount too small";
      else { label = "Remove liquidity"; enabled = true; }
    }
  } else {
    $("removeOut").textContent = "–";
  }
  setBtn("btnRemove", label, enabled);
}

async function doRemove() {
  const plan = removePlan();
  if (!plan) return;
  await run(async () => {
    toast("Removing liquidity…", "pending", true);
    const tx = await S.pool.connect(S.signer).removeLiquidity(plan.s, withSlippage(plan.outA), withSlippage(plan.outB));
    await tx.wait();
    $("removeShares").value = "";
    toast(`Received ${fmt(plan.outA)} ${S.symA} + ${fmt(plan.outB)} ${S.symB}`);
  });
}

// ---------------------------------------------------------------- faucet
async function doFaucet() {
  await run(async () => {
    toast("Minting test tokens…", "pending", true);
    const amt = ethers.parseUnits("10000", 18);
    await (await S.tokA.connect(S.signer).mint(S.account, amt)).wait();
    await (await S.tokB.connect(S.signer).mint(S.account, amt)).wait();
    toast(`+10,000 ${S.symA} and +10,000 ${S.symB}`);
  });
}

// ---------------------------------------------------------------- tx plumbing
async function ensureAllowance(token, sym, amount) {
  const current = await token.allowance(S.account, S.dep.pool);
  if (current >= amount) return;
  toast(`Approving ${sym}…`, "pending", true);
  const tx = await token.connect(S.signer).approve(S.dep.pool, ethers.MaxUint256);
  await tx.wait();
}

async function run(fn) {
  if (S.busy || !S.signer) return;
  S.busy = true;
  document.querySelectorAll("button.primary").forEach((b) => (b.disabled = true));
  try {
    await fn();
  } catch (e) {
    console.error(e);
    toast(errMsg(e), "err");
  } finally {
    S.busy = false;
    await refresh();
  }
}

function setBtn(id, label, enabled) {
  const b = $(id);
  b.textContent = label;
  b.disabled = !enabled || S.busy;
}

// ---------------------------------------------------------------- activity
async function loadActivity() {
  const from = S.dep.startBlock ?? 0;
  const [swaps, adds, removes] = await Promise.all([
    S.pool.queryFilter("Swap", from),
    S.pool.queryFilter("LiquidityAdded", from),
    S.pool.queryFilter("LiquidityRemoved", from),
  ]);
  const tokAAddr = S.dep.tokenA.toLowerCase();
  const rows = [
    ...swaps.map((e) => {
      const aIn = e.args.tokenIn.toLowerCase() === tokAAddr;
      return { e, kind: "swap", label: "Swap",
        text: `${fmt(e.args.amountIn)} ${aIn ? S.symA : S.symB} → ${fmt(e.args.amountOut)} ${aIn ? S.symB : S.symA}`,
        who: e.args.sender };
    }),
    ...adds.map((e) => ({ e, kind: "add", label: "Add",
      text: `${fmt(e.args.amountA)} ${S.symA} + ${fmt(e.args.amountB)} ${S.symB} → ${fmt(e.args.shares)} MLP`,
      who: e.args.provider })),
    ...removes.map((e) => ({ e, kind: "remove", label: "Remove",
      text: `${fmt(e.args.shares)} MLP → ${fmt(e.args.amountA)} ${S.symA} + ${fmt(e.args.amountB)} ${S.symB}`,
      who: e.args.provider })),
  ].sort((x, y) => y.e.blockNumber - x.e.blockNumber || y.e.index - x.e.index).slice(0, 12);

  const body = $("activity");
  if (!rows.length) {
    body.innerHTML = '<tr><td colspan="4" class="muted">No events yet</td></tr>';
    return;
  }
  body.innerHTML = rows.map((r) =>
    `<tr><td class="muted">#${r.e.blockNumber}</td><td><span class="tag ${r.kind}">${r.label}</span></td>` +
    `<td>${r.text}</td><td class="mono muted">${short(r.who)}</td></tr>`).join("");
}

// ---------------------------------------------------------------- UI wiring
$("btnDev").onclick = connectDev;
$("btnMetaMask").onclick = connectMetaMask;
$("btnFaucet").onclick = doFaucet;
$("btnSwap").onclick = doSwap;
$("btnAdd").onclick = doAdd;
$("btnRemove").onclick = doRemove;
$("amountIn").oninput = updateSwapQuote;
$("slippage").oninput = () => { updateSwapQuote(); };
$("flip").onclick = () => {
  S.aToB = !S.aToB;
  if ($("amountOut").value) $("amountIn").value = $("amountOut").value;
  updateSwapQuote();
};
$("maxIn").onclick = (ev) => {
  ev.preventDefault();
  const side = swapSides();
  $("amountIn").value = ethers.formatUnits(side.bal, 18);
  updateSwapQuote();
};
$("addA").oninput = () => {
  const a = parse($("addA").value);
  if (a && S.rA > ZERO) $("addB").value = plain((a * S.rB) / S.rA);
  updateAddPreview();
};
$("addB").oninput = updateAddPreview;
$("removeShares").oninput = updateRemovePreview;
$("maxLP").onclick = (ev) => {
  ev.preventDefault();
  $("removeShares").value = ethers.formatUnits(S.balLP, 18);
  updateRemovePreview();
};
document.querySelectorAll(".pcts button").forEach((b) => (b.onclick = () => {
  const v = (S.balLP * BigInt(b.dataset.pct)) / 100n;
  $("removeShares").value = ethers.formatUnits(v, 18);
  updateRemovePreview();
}));
document.querySelectorAll(".tab").forEach((t) => (t.onclick = () => {
  document.querySelectorAll(".tab").forEach((x) => x.classList.toggle("active", x === t));
  $("tab-add").classList.toggle("hidden", t.dataset.tab !== "add");
  $("tab-remove").classList.toggle("hidden", t.dataset.tab !== "remove");
}));

boot();
