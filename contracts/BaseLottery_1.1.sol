// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

using SafeERC20 for IERC20;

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
    uint256 public constant WINNER_SHARE = 90; // percent
    uint256 public constant ECO_SHARE = 5; // percent
    uint256 public constant ROLLOVER_SHARE = 5; // percent
    uint256 public constant CLAIM_DEADLINE = 30 days;
    uint256 public constant DIGITS = 5;
    uint256 public constant MAX_TICKET = 100_000; // 00000 – 99999
    address public TREASURY = address(0xa129fdf9a91a6049e3064a3A4b3262eE042f9E77);

    
    AggregatorV3Interface internal priceFeed; // ETH/USD price feed (8 decimals)

    uint256 public currentDay; // day index = block.timestamp / 1 days
    uint256 public rolloverPot;

    struct DayInfo {
        uint256 pot; // accumulated wei for that day
        uint256 eco;
        bool drawn;
        bool paid;               
        uint256 winningNumber;
        bool prizeClaimed; // whether prize (for that day) has been fully claimed
        uint256 drawTimestamp;
        bool hasWinner;
    }
    struct Ticket {
        uint256 day;
        uint256 number;
    }

    mapping(uint256 => address[]) public dayWinners;

    mapping(address => Ticket[]) public userTickets;

    // day => DayInfo
    mapping(uint256 => DayInfo) public dayInfos;

    // day => ticketNumber => addresses (multiple players can have same ticket)
    mapping(uint256 => mapping(uint256 => address[])) public ticketOwners;

    // day => player => number of tickets bought (for convenience)
    mapping(uint256 => mapping(address => uint256)) public ticketsCount;

    // day => list of players (unique)
    mapping(uint256 => address[]) public players;
    mapping(uint256 => mapping(address => bool)) private playersRegistered;
    mapping(uint256 => uint256) public totalTicketsPerDay;


    // events
    event Spin(address indexed player, uint256 indexed day, uint256 indexed ticket);
    event TicketsPurchased(address indexed buyer, uint256 day, uint256 quantity, uint256 totalPaid);
    event DayDrawn(uint256 indexed day, uint256 winningNumber, uint256 prize, uint256 rollover);
    event PrizeClaimed(address indexed claimer, uint256 indexed day, uint256 amount);
    event NewDayStarted(uint256 day, uint256 startingPot);
    event DayWinners(uint256 indexed day, address[] winners);
    event WithdrawToken(address indexed token, address indexed to, uint256 amount);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event PriceFeedUpdated(address indexed oldFeed, address indexed newFeed);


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

        uint256 requiredWeiPerTicket = getRequiredETH();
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
            userTickets[msg.sender].push(Ticket(today, ticket));
            emit Spin(msg.sender, today, ticket);
        }

        ticketsCount[today][msg.sender] += quantity;
        totalTicketsPerDay[today] += quantity;

        // add to pot
        dayInfos[today].pot += totalRequired;

        emit TicketsPurchased(msg.sender, today, quantity, totalRequired);
    }

    function getEthPrice() public view returns (uint256) {
        (, int256 price,,,) = priceFeed.latestRoundData();
        return uint256(price); // 8 decimals
    }

    function getRequiredETH() public view returns (uint256) {
        uint256 ethPrice = getEthPrice(); // 3000 * 1e8

        uint256 usdWei = TICKET_PRICE_USD_CENTS * 1e18 / 100; // convert $0.10 → wei

        uint256 ethAmount = (usdWei * 1e8) / ethPrice;
        return ethAmount;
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
        uint256 eco = (pot * ECO_SHARE) / 100;

        uint256 rollover = pot - prize - eco;

        // accumulate rollover to next day (which is prevDay + 1)
        uint256 nextDay = prevDay + 1;

        address[] memory owners = ticketOwners[prevDay][winNum];
        uint256 winnerCount = owners.length;

        if (winnerCount == 0) {
            rollover = pot;
            dayInfos[prevDay].paid = true;
            dayInfos[prevDay].prizeClaimed = true;
            dayInfos[prevDay].hasWinner = false;
        }

        dayInfos[nextDay].pot += rollover;

        // update rolloverPot tracker and zero out prevDay pot (we keep it for record)
        rolloverPot += rollover;
        dayInfos[prevDay].pot = prize; // keep prize amount here until claimed or withdrawn by winners

        // update eco prize
        dayInfos[prevDay].eco = eco;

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
    function payoutWinners(uint256 day) external nonReentrant {
        DayInfo storage info = dayInfos[day];

        require(info.drawn, "day not drawn");
        require(!info.paid, "already paid");

        // Load values once
        uint256 winNum = info.winningNumber;
        uint256 pot = info.pot;
        uint256 eco = info.eco;
        uint256 rollover = pot;
        uint256 nextDay = day + 1;

        address[] memory owners = ticketOwners[day][winNum];
        uint256 winnerCount = owners.length;

        require(winnerCount > 0, "no winners");

        // Prize split
        uint256 prize = (pot * WINNER_SHARE) / 100;
        rollover = pot - prize;

        // Move rollover to next day
        dayInfos[nextDay].pot += rollover;
        rolloverPot += rollover;
        dayWinners[day] = owners;

        // Now prize becomes the only amount distributed to winners
        uint256 share = prize / winnerCount;

        // ---- PAY TREASURY FIRST ----
        if (eco > 0) {
            (bool ok, ) = payable(TREASURY).call{value: eco}("");
            require(ok, "treasury transfer failed");
        }

        // ---- PAY WINNERS ----
        for (uint256 i = 0; i < winnerCount; i++) {
            (bool sent, ) = payable(owners[i]).call{value: share}("");
            require(sent, "winner transfer failed");
            emit PrizeClaimed(owners[i], day, share);
        }

        // ---- HANDLE DUST ----
        uint256 dust = prize - (share * winnerCount);
        if (dust > 0) {
            dayInfos[nextDay].pot += dust;
            rolloverPot += dust;
        }

        // Mark day as paid and zero out pot
        info.paid = true;
        info.eco = 0;
        info.hasWinner = true;
        info.prizeClaimed = true;

        emit DayWinners(day, dayWinners[day]);
    }


    // --- Admin / Helpers ---

    function getDayWinners(uint256 day) external view returns (address[] memory) {
        return dayWinners[day];
    }

    function getUserTickets(address user) external view returns (Ticket[] memory) {
        return userTickets[user];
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

    function getTotalTicketsPerDay(uint256 day) external view returns (uint256) {
        return totalTicketsPerDay[day];
    }

    function getTotalTicketsToday() external view returns (uint256) {
        return totalTicketsPerDay[currentDay];
    }

    function withdrawToken(address token) external {
        require(token != address(0), "Invalid token");
        require(token != address(0), "ETH not allowed");

        address treasury = TREASURY;
        uint256 amount = IERC20(token).balanceOf(address(this));
        require(amount > 0, "No funds to withdraw");

        IERC20(token).safeTransfer(treasury, amount);

        emit WithdrawToken(token, treasury, amount);
    }

    /// @notice TEST-ONLY: Manually set winning number for a day.
    /// @dev Only owner, only when day not drawn & not paid.
    event WinningNumberSet(uint256 day, uint256 number);

    function setWinningNumber(uint256 day, uint256 number) external onlyOwner {
        DayInfo storage info = dayInfos[day];

        require(!info.drawn, "already drawn");
        require(!info.paid, "already paid");
        require(number <= MAX_TICKET, "invalid number"); // optional validation

        info.winningNumber = number;
        info.drawn = true;
        uint256 pot = dayInfos[day].pot;
        uint256 prize = (pot * WINNER_SHARE) / 100;
        uint256 eco = (pot * ECO_SHARE) / 100;

        uint256 rollover = pot - prize - eco;

        // accumulate rollover to next day (which is prevDay + 1)
        uint256 nextDay = day + 1;
        dayInfos[nextDay].pot += rollover;

        // update rolloverPot tracker and zero out prevDay pot (we keep it for record)
        rolloverPot += rollover;
        dayInfos[day].pot = prize; // keep prize amount here until claimed or withdrawn by winners

        // update eco prize
        dayInfos[day].eco = eco;

        emit WinningNumberSet(day, number);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        require(newTreasury != address(0), "Treasury cannot be zero");
        require(newTreasury != TREASURY, "Same treasury");

        address old = TREASURY;
        TREASURY = newTreasury;

        emit TreasuryUpdated(old, newTreasury);
    }

    function setPriceFeed(address newFeed) external onlyOwner {
        require(newFeed != address(0), "Invalid feed");
        require(newFeed != address(priceFeed), "Same feed");

        address old = address(priceFeed);
        priceFeed = AggregatorV3Interface(newFeed);

        emit PriceFeedUpdated(old, newFeed);
    }

    receive() external payable {}
    fallback() external payable {}
}
