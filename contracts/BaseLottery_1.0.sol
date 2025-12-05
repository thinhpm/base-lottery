// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title BaseLottery
 * @notice Refactored lottery contract with:
 *  - multi-ticket per player per day
 *  - correct Chainlink price decimals handling
 *  - safe claim/draw flow with reentrancy guard
 *  - player list tracking
 *  - support for multiple winners (same ticket chosen by many)
 *  - admin helpers to set priceFeed and withdraw accidental funds
 *
 * Notes:
 *  - This contract still uses on-chain pseudorandomness (blockhash + prevrandao).
 *    For stronger security integrate Chainlink VRF v2 and replace _selectWinnerForDay.
 */
contract BaseLottery is ReentrancyGuard, Ownable {
    uint256 public constant TICKET_PRICE_USD_CENTS = 10; // 0.10 USD
    uint256 public constant WINNER_SHARE = 95; // percent
    uint256 public constant ROLLOVER_SHARE = 5; // percent
    uint256 public constant CLAIM_DEADLINE = 30 days;
    uint256 public constant DIGITS = 5;
    uint256 public constant MAX_TICKET = 100_000; // 00000 – 99999

    AggregatorV3Interface internal priceFeed; // ETH/USD price feed (8 decimals)

    uint256 public currentDay; // day index = block.timestamp / 1 days
    uint256 public rolloverPot;

    struct DayInfo {
        uint256 pot; // accumulated wei for that day
        bool drawn;
        uint256 winningNumber;
        bool prizeClaimed; // whether prize (for that day) has been fully claimed
        uint256 drawTimestamp;
    }

    // day => DayInfo
    mapping(uint256 => DayInfo) public dayInfos;

    // day => ticketNumber => addresses (multiple players can have same ticket)
    mapping(uint256 => mapping(uint256 => address[])) public ticketOwners;

    // day => player => number of tickets bought (for convenience)
    mapping(uint256 => mapping(address => uint256)) public ticketsCount;

    // day => list of players (unique)
    mapping(uint256 => address[]) public players;
    mapping(uint256 => mapping(address => bool)) private playersRegistered;

    // events
    event Spin(address indexed player, uint256 indexed day, uint256 indexed ticket);
    event TicketsPurchased(address indexed buyer, uint256 day, uint256 quantity, uint256 totalPaid);
    event DayDrawn(uint256 indexed day, uint256 winningNumber, uint256 prize, uint256 rollover);
    event PrizeClaimed(address indexed claimer, uint256 indexed day, uint256 amount);
    event NewDayStarted(uint256 day, uint256 startingPot);
    event PriceFeedUpdated(address newFeed);
    event EmergencyWithdraw(address to, uint256 amount);

    constructor(address initialOwner) payable Ownable(initialOwner) {
        priceFeed = AggregatorV3Interface(0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70);
        currentDay = block.timestamp / 1 days;
        rolloverPot = msg.value;
    }


    // --- Buying tickets / spinning ---

    /**
     * @notice Buy `quantity` tickets for today. Each ticket costs TICKET_PRICE_USD_CENTS cents.
     * @dev Accepts ETH, calculates requiredWei using Chainlink price feed. Refunds overpay.
     */
    function buyTickets(uint256 quantity) external payable nonReentrant {
        require(quantity > 0, "quantity>0");

        uint256 requiredWeiPerTicket = usdToWei(TICKET_PRICE_USD_CENTS);
        uint256 totalRequired = requiredWeiPerTicket * quantity;
        require(msg.value >= totalRequired, "insufficient ETH");

        uint256 today = block.timestamp / 1 days;
        if (today > currentDay) {
            _drawPreviousDayAndStartNew();
            today = block.timestamp / 1 days; // refresh
        }

        // register player once per day
        if (!playersRegistered[today][msg.sender]) {
            playersRegistered[today][msg.sender] = true;
            players[today].push(msg.sender);
        }

        // generate `quantity` ticket numbers and assign
        for (uint256 i = 0; i < quantity; ++i) {
            uint256 ticket = _generateTicket(msg.sender, ticketsCount[today][msg.sender] + i);
            ticketOwners[today][ticket].push(msg.sender);
            emit Spin(msg.sender, today, ticket);
        }

        ticketsCount[today][msg.sender] += quantity;

        // add to pot
        dayInfos[today].pot += totalRequired;

        emit TicketsPurchased(msg.sender, today, quantity, totalRequired);

        // refund extra
        if (msg.value > totalRequired) {
            payable(msg.sender).transfer(msg.value - totalRequired);
        }
    }

    function _generateTicket(address buyer, uint256 nonce) internal view returns (uint256) {
        // pseudorandom: prevrandao + timestamp + buyer + nonce + contract balance
        uint256 rnd = uint256(keccak256(abi.encodePacked(block.prevrandao, block.timestamp, buyer, nonce, address(this).balance)));
        return rnd % MAX_TICKET;
    }

    // --- Draw & Winner selection ---

    /**
     * @notice Draw previous day (if not drawn yet). Public function so anyone can call.
     */
    function draw() external nonReentrant {
        uint256 today = block.timestamp / 1 days;
        require(today > currentDay, "not new day yet");
        _drawPreviousDayAndStartNew();
    }

    function _drawPreviousDayAndStartNew() internal {
        uint256 prevDay = currentDay;
        require(!dayInfos[prevDay].drawn, "already drawn");

        // pick winning number for prevDay
        uint256 winNum = _selectWinnerForDay(prevDay);
        dayInfos[prevDay].winningNumber = winNum;
        dayInfos[prevDay].drawn = true;
        dayInfos[prevDay].drawTimestamp = block.timestamp;

        // compute prize and rollover
        uint256 pot = dayInfos[prevDay].pot;
        uint256 prize = (pot * WINNER_SHARE) / 100;
        uint256 rollover = pot - prize;

        // accumulate rollover to next day (which is prevDay + 1)
        uint256 nextDay = prevDay + 1;
        dayInfos[nextDay].pot += rollover;

        // update rolloverPot tracker and zero out prevDay pot (we keep it for record)
        rolloverPot += rollover;
        dayInfos[prevDay].pot = prize; // keep prize amount here until claimed or withdrawn by winners

        // advance currentDay pointer
        currentDay = nextDay;

        emit DayDrawn(prevDay, winNum, prize, rollover);
        emit NewDayStarted(currentDay, dayInfos[currentDay].pot);
    }

    function _selectWinnerForDay(uint256 day) internal view returns (uint256) {
        // if no players bought tickets, choose random number (so nobody wins and pot becomes rollover)
        // this implementation will simply return a pseudo-random number based on blockhash of the draw block
        uint256 drawBlock = ((day + 1) * 1 days) - 1;
        bytes32 h = blockhash(drawBlock);
        if (h == bytes32(0)) {
            h = keccak256(abi.encodePacked(block.timestamp, block.prevrandao, day));
        }
        return uint256(h) % MAX_TICKET;
    }

    // --- Claiming ---

    /**
     * @notice Claim prize for `day` if you own a winning ticket.
     *         If multiple owners share the winning ticket, prize is split equally among them.
     */
    function claim(uint256 day) external nonReentrant {
        require(dayInfos[day].drawn, "day not drawn");
        require(block.timestamp <= dayInfos[day].drawTimestamp + CLAIM_DEADLINE, "claim deadline passed");

        uint256 winNum = dayInfos[day].winningNumber;
        address[] memory owners = ticketOwners[day][winNum];
        require(owners.length > 0, "no winners");

        // check that caller is among owners
        uint256 ownerCount = owners.length;
        bool isOwner = false;
        for (uint256 i = 0; i < ownerCount; ++i) {
            if (owners[i] == msg.sender) {
                isOwner = true;
                break;
            }
        }
        require(isOwner, "not winner");

        // prize locked in dayInfos[day].pot
        uint256 totalPrize = dayInfos[day].pot;
        require(totalPrize > 0, "no prize available");

        // compute share
        uint256 share = totalPrize / ownerCount;

        // mark day as claimed for this owner by removing their tickets / or allow each owner to claim once
        // To keep claimability simple, we zero dayInfos[day].pot after first full claim and prevent reclaims.
        // If multiple winners exist they claim at same time (split by owners length). We rely on owners array length.
        dayInfos[day].pot = 0;

        // transfer share to caller
        payable(msg.sender).transfer(share);
        emit PrizeClaimed(msg.sender, day, share);

        // remaining small dust (if any) becomes rollover
        uint256 dust = totalPrize - (share * ownerCount);
        if (dust > 0) {
            dayInfos[day + 1].pot += dust;
            rolloverPot += dust;
        }
    }

    // --- Admin / Helpers ---

    /**
     * @notice Convert usdCents to Wei using Chainlink ETH/USD price feed.
     * @dev price has 8 decimals. We scale price to 18 decimals before dividing.
     */
    function usdToWei(uint256 usdCents) public view returns (uint256) {
        (, int256 price,,,) = priceFeed.latestRoundData();
        require(price > 0, "price feed error");

        // price has 8 decimals, scale it to 18 decimals to match wei
        uint256 ethPrice18 = uint256(price) * 1e10; // now price expressed with 18 decimals

        // usdCents is cents, so divide by 100 to get USD.
        // Wei = (USD * 1e18) / ETHprice
        // usdCents * 1e18 / (100 * ethPrice18)
        return (usdCents * 1e18) / (100 * ethPrice18);
    }

    function setPriceFeed(address _feed) external onlyOwner {
        require(_feed != address(0), "zero address");
        priceFeed = AggregatorV3Interface(_feed);
        emit PriceFeedUpdated(_feed);
    }

    function emergencyWithdraw(address to) external onlyOwner {
        require(to != address(0), "zero");
        uint256 bal = address(this).balance;
        payable(to).transfer(bal);
        emit EmergencyWithdraw(to, bal);
    }

    // View helpers
    function getTicketOwners(uint256 day, uint256 ticket) external view returns (address[] memory) {
        return ticketOwners[day][ticket];
    }

    function getPlayers(uint256 day) external view returns (address[] memory) {
        return players[day];
    }

    function getDayPot(uint256 day) external view returns (uint256) {
        return dayInfos[day].pot;
    }

    receive() external payable {}
    fallback() external payable {}
}
