// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";


contract BaseLottery {
    uint256 public constant TICKET_PRICE_USD_CENTS = 10; // 0.1 USD
    uint256 public constant WINNER_SHARE = 90;
    uint256 public constant ECO_SHARE = 5;
    uint256 public constant ROLLOVER_SHARE = 5;
    uint256 public constant CLAIM_DEADLINE = 30 days;
    uint256 public constant DIGITS = 5;
    uint256 public constant MAX_TICKET = 100_000; // 00000 – 99999

    // Chainlink ETH/USD Price Feed trên Base mainnet
    AggregatorV3Interface internal priceFeed;
    
    // Chainlink decimals: ETH/USD = 8, ETH balance = 18 → total 26 decimals
    uint256 private constant CHAINLINK_DECIMALS = 8;
    uint256 private constant USD_CENTS_MULTIPLIER = 1e16; // 0.1 USD = 10 cents * 1e16
    

    uint256 public currentDay;
    uint256 public rolloverPot;

    mapping(uint256 => uint256) public dailyPot;
    mapping(uint256 => uint256) public winningNumber;
    mapping(uint256 => mapping(address => uint256)) public playerTicket;
    mapping(uint256 => address[]) public players;
    mapping(uint256 => bool) public dayClaimed;

    event Spin(address indexed player, uint256 day, uint256 ticket);
    event Winner(address indexed winner, uint256 day, uint256 ticket, uint256 prize);
    event NewDay(uint256 day, uint256 winningNumber, uint256 startingPot);

    constructor() payable {
        priceFeed = AggregatorV3Interface(0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70);
        currentDay = block.timestamp / 1 days;
        rolloverPot = msg.value;
    }

    function spin() external payable {
        uint256 requiredWei = usdToWei(TICKET_PRICE_USD_CENTS);
        require(msg.value >= requiredWei, "Send at least ~0.1 USD in ETH");

        uint256 today = block.timestamp / 1 days;
        if (today > currentDay) _drawPreviousDay();

        uint256 ticket = uint256(keccak256(abi.encodePacked(
            block.prevrandao,
            block.timestamp,
            msg.sender,
            address(this).balance
        ))) % MAX_TICKET;

        playerTicket[today][msg.sender] = ticket;
        dailyPot[today] += requiredWei;

        emit Spin(msg.sender, today, ticket);

        if (msg.value > requiredWei) {
            payable(msg.sender).transfer(msg.value - requiredWei);
        }
    }

    function claim(uint256 day) external {
        require(block.timestamp > (day + 1) * 1 days, "Too early");
        require(!dayClaimed[day], "Already claimed");
        require(playerTicket[day][msg.sender] == winningNumber[day], "Not the winner");

        dayClaimed[day] = true;
        uint256 prize = (dailyPot[day] * WINNER_SHARE) / 100;

        rolloverPot += dailyPot[day] - prize;
        dailyPot[day] = 0;

        payable(msg.sender).transfer(prize);
        emit Winner(msg.sender, day, winningNumber[day], prize);
    }

    function draw() external {
        uint256 today = block.timestamp / 1 days;
        require(today > currentDay, "Not new day yet");
        _drawPreviousDay();
    }

    function _drawPreviousDay() internal {
        uint256 prevDay = currentDay;

        uint256 drawBlock = ((prevDay + 1) * 1 days) - 1;
        bytes32 hash = blockhash(drawBlock);
        if (hash == 0) hash = keccak256(abi.encodePacked(block.timestamp, block.prevrandao));

        uint256 winNum = uint256(hash) % MAX_TICKET;
        winningNumber[prevDay] = winNum;

        dailyPot[currentDay + 1] = rolloverPot;
        rolloverPot = 0;

        currentDay += 1;

        emit NewDay(currentDay, winNum, dailyPot[currentDay]);
    }

    // View functions
    function getCurrentPot() external view returns (uint256) {
        return address(this).balance;
    }

    function getMyTicketToday() external view returns (uint256) {
        return playerTicket[block.timestamp / 1 days][msg.sender];
    }

    function usdToWei(uint256 usdCents) public view returns (uint256) {
    (, int256 price,,,) = priceFeed.latestRoundData();
        require(price > 0, "Price feed error");

        uint256 ethPrice = uint256(price); // 8 decimals

        // usdCents → USD: divide by 100
        // Wei = USD * 1e18 / price
        return (usdCents * 1e18) / (100 * ethPrice);
    }


    receive() external payable {}
}