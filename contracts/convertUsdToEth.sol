// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";

contract PayPerCallETH {
    AggregatorV3Interface public priceFeed;
    uint256 public constant USD_PRICE = 10; // 0.10 USD (2 decimals)
    address payable receiver = payable(address(0x0083f27d55e738c0f2a687c2f36cd797db7c32d810));

    constructor() {
        priceFeed = AggregatorV3Interface(0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70);
    }

    function getEthPrice() public view returns (uint256) {
        (, int256 price,,,) = priceFeed.latestRoundData();
        return uint256(price); // 8 decimals
    }

    function getRequiredETH() public view returns (uint256) {
        uint256 ethPrice = getEthPrice(); // 3000 * 1e8

        uint256 usdWei = USD_PRICE * 1e18 / 100; // convert $0.10 → wei

        uint256 ethAmount = (usdWei * 1e8) / ethPrice;
        return ethAmount;
    }

    function Spin() external payable {
        uint256 required = getRequiredETH();
        require(msg.value >= required, "Not enough ETH");

        // (bool ok, ) = payable(address(this)).call{value: required}("");

        // require(ok, "Send to receiver failed");
    }

    event WithdrawAll(address indexed to, uint256 amount);


    function withdraw() external {
        address payable treasury = payable(address(0x0083f27d55e738c0f2a687c2f36cd797db7c32d810)); // your special wallet

        uint256 amount = address(this).balance;
        require(amount > 0, "No funds to withdraw");

        (bool ok, ) = treasury.call{value: amount}("");
        require(ok, "Withdraw failed");

        emit WithdrawAll(treasury, amount);
    }



}
