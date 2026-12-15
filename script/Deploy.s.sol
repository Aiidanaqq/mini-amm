// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "../test/mocks/Mocks.sol";

/// @notice Deploys two test tokens + the pool, funds the first Anvil accounts, seeds liquidity
///         and writes the addresses to frontend/deployments.json for the web UI.
/// @dev Local:  anvil  (in another terminal), then
///      forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
contract Deploy is Script {
    // Anvil's default account #0. Public test key — never use it on a real network.
    uint256 internal constant ANVIL_KEY_0 = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function run() external {
        uint256 key = vm.envOr("PRIVATE_KEY", ANVIL_KEY_0);
        address deployer = vm.addr(key);

        // first three Anvil accounts get test tokens
        address[3] memory users =
            [deployer, 0x70997970C51812dc3A010C7d01b50e0d17dc79C8, 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC];

        vm.startBroadcast(key);

        MockERC20 tokenA = new MockERC20("Token A", "TKA");
        MockERC20 tokenB = new MockERC20("Token B", "TKB");
        MiniAMM pool = new MiniAMM(tokenA, tokenB);

        for (uint256 i; i < users.length; ++i) {
            tokenA.mint(users[i], 1_000_000 ether);
            tokenB.mint(users[i], 1_000_000 ether);
        }

        // seed the pool: 100,000 A / 400,000 B  ->  1 A = 4 B
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        pool.addLiquidity(100_000 ether, 400_000 ether, 0);

        vm.stopBroadcast();

        string memory obj = "deployment";
        vm.serializeUint(obj, "chainId", block.chainid);
        vm.serializeAddress(obj, "tokenA", address(tokenA));
        vm.serializeAddress(obj, "tokenB", address(tokenB));
        string memory json = vm.serializeAddress(obj, "pool", address(pool));
        vm.writeJson(json, "./frontend/deployments.json");

        console.log("tokenA", address(tokenA));
        console.log("tokenB", address(tokenB));
        console.log("pool  ", address(pool));
    }
}
