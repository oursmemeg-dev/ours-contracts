// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

// Constant-product USDC / meme token pool. Fees are taken in USDC, kept out of reserves, tracked in accruedFee.
interface ITokenPool {
    event TokenBuy(address indexed trader, address indexed to, uint256 usdcIn, uint256 tokenOut, uint256 fee, uint256 usdcReserve, uint256 tokenReserve);
    event TokenSell(address indexed trader, address indexed to, uint256 tokenIn, uint256 usdcOut, uint256 fee, uint256 usdcReserve, uint256 tokenReserve);
    event FeeSkimmed(address indexed distributor, uint256 usdcAmount);

    function usdc() external view returns (address);
    function token() external view returns (address);
    function reserves() external view returns (uint256 usdcReserve, uint256 tokenReserve);
    function feeBps() external view returns (uint16);
    function accruedFee() external view returns (uint256 usdcAmount);

    function buy(uint256 usdcIn, uint256 minTokenOut, address to, uint256 deadline) external returns (uint256 tokenOut);
    function sell(uint256 tokenIn, uint256 minUsdcOut, address to, uint256 deadline) external returns (uint256 usdcOut);
    function quoteBuy(uint256 usdcIn) external view returns (uint256 tokenOut, uint256 fee);
    function quoteSell(uint256 tokenIn) external view returns (uint256 usdcOut, uint256 fee);

    // Uniswap V2 style cumulative price: usdcReserve * 1e18 / tokenReserve, accumulated per second.
    // The pool stores a finer accumulator internally; this view stays in the legacy unit.
    function priceCumulativeLast() external view returns (uint256 cumulative, uint32 timestamp);
    // USDC raw per 1e18 token. window == 1800 may return the pre-trade cache.
    function twap(uint32 window) external view returns (uint256 usdcPerToken1e18);
    // USDC raw * 1e36 / token raw. Always recomputed; does not read the twap(1800) cache.
    // floor(twapE36 / 1e18) is the legacy twap() unit.
    function twapE36(uint32 window) external view returns (uint256 usdcPerTokenE36);

    // only this market's distributor: transfers accruedFee to the caller
    function skimFee() external returns (uint256 usdcAmount);
}
