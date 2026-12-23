// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ElysiumTokenLib} from "../src/libraries/ElysiumTokenLib.sol";

/// @notice Live Elysium mainnet (`99901`) fork verification for `ElysiumTokenLib`.
/// Run with: `forge test --fork-url https://rpc.elysium.kinetiq.xyz --match-contract ElysiumTokenLibForkTest -vvv`
contract ElysiumTokenLibForkTest is Test {
    address internal constant H_USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address internal constant E_USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    address internal constant H_WHYPE = 0x5555555555555555555555555555555555555555;
    address internal constant E_WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;

    address internal constant H_KNTQ = 0x000000000000780555bD0BCA3791f89f9542c2d6;
    address internal constant E_KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;

    modifier onlyMainnetFork() {
        if (block.chainid != 99901) vm.skip(true);
        _;
    }

    function testFork_mainnetUsdcWhypeAndKntqRoundTrip() public onlyMainnetFork {
        // USDC (STANDARD_GATEWAY)
        assertEq(ElysiumTokenLib.hyperEvmToElysium(H_USDC), E_USDC);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(E_USDC), H_USDC);

        // WHYPE (WHYPE_GATEWAY)
        assertEq(ElysiumTokenLib.hyperEvmToElysium(H_WHYPE), E_WHYPE);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(E_WHYPE), H_WHYPE);

        // KNTQ (STANDARD_GATEWAY)
        assertEq(ElysiumTokenLib.hyperEvmToElysium(H_KNTQ), E_KNTQ);
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(E_KNTQ), H_KNTQ);
    }

    function testFork_mainnetUndeployedAndInvalidTokens() public onlyMainnetFork {
        assertEq(ElysiumTokenLib.hyperEvmToElysium(address(0x1234567890AbcdEF1234567890aBcdef12345678)), address(0));
        assertEq(ElysiumTokenLib.hyperEvmToElysium(address(0)), address(0));
        assertEq(ElysiumTokenLib.elysiumToHyperEvm(address(0xE0A1)), address(0));
    }
}
