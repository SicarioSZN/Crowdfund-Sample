// SPDX-License-Identifier: Unlicense
pragma solidity ^0.8.9;

import "hardhat/console.sol";
import "./Token.sol";

/**
 * @title Crowdsale
 * @notice A feature-rich crowdfunding token sale contract with goal tracking,
 *         refunds, whitelisting, vesting, and per-wallet caps.
 */
contract Crowdsale {
    // ─────────────────────────────────────────────
    //  State Variables
    // ─────────────────────────────────────────────

    address immutable public owner;
    Token   public token;

    uint256 public price;           // ETH per token (in wei)
    uint256 public maxTokens;       // total token supply available (in full tokens, no decimals)
    uint256 public tokensSold;      // tokens sold so far (18-decimal units)

    // --- Funding goal ---
    uint256 public goal;            // fundraise target in wei
    uint256 public deadline;        // Unix timestamp for sale end

    // --- Per-wallet cap ---
    uint256 public maxPerWallet;                        // max tokens per wallet (18-decimal units)
    mapping(address => uint256) public tokensPurchased; // tokens bought per wallet

    // --- Whitelist ---
    bool public whitelistEnabled;
    mapping(address => bool) public whitelist;

    // --- Sale state ---
    bool public isOpen;
    bool public isFinalized;

    // --- Refunds ---
    // Refunds are only available if the goal was NOT met after finalization
    mapping(address => uint256) public contributions; // ETH contributed per buyer

    // --- Vesting ---
    // Tokens are locked for `vestingDuration` seconds after purchase
    uint256 public vestingDuration;                         // 0 = no vesting
    mapping(address => uint256) public vestingStart;        // when vesting began
    mapping(address => uint256) public vestedTokenBalance;  // tokens pending vesting

    // ─────────────────────────────────────────────
    //  Events
    // ─────────────────────────────────────────────

    event Buy(uint256 amount, address indexed buyer);
    event Finalize(uint256 tokensSold, uint256 ethRaised, bool goalMet);
    event Refund(address indexed buyer, uint256 ethAmount);
    event TokensClaimed(address indexed buyer, uint256 amount);
    event WhitelistUpdated(address indexed account, bool status);
    event PriceUpdated(uint256 oldPrice, uint256 newPrice);
    event SaleToggled(bool isOpen);
    event GoalUpdated(uint256 goal, uint256 deadline);

    // ─────────────────────────────────────────────
    //  Modifiers
    // ─────────────────────────────────────────────

    modifier onlyOwner() {
        require(msg.sender == owner, "Caller is not the owner");
        _;
    }

    modifier saleOpen() {
        require(isOpen,                          "Sale is not open");
        require(!isFinalized,                    "Sale already finalized");
        require(block.timestamp <= deadline,     "Sale deadline has passed");
        _;
    }

    modifier notFinalized() {
        require(!isFinalized, "Sale already finalized");
        _;
    }

    // ─────────────────────────────────────────────
    //  Constructor
    // ─────────────────────────────────────────────

    /**
     * @param _token           ERC-20 token being sold
     * @param _price           ETH price per token in wei
     * @param _maxTokens       Maximum tokens available (no decimals — 1e18 applied internally)
     * @param _goal            Fundraising goal in wei (0 = no goal)
     * @param _deadline        Unix timestamp when sale ends
     * @param _maxPerWallet    Max tokens per wallet (no decimals — 0 = unlimited)
     * @param _vestingDuration Seconds tokens are locked after purchase (0 = instant)
     * @param _whitelistEnabled Whether whitelist is active at launch
     */
    constructor(
        Token   _token,
        uint256 _price,
        uint256 _maxTokens,
        uint256 _goal,
        uint256 _deadline,
        uint256 _maxPerWallet,
        uint256 _vestingDuration,
        bool    _whitelistEnabled
    ) {
        require(_deadline > block.timestamp, "Deadline must be in the future");
        require(_price > 0,                  "Price must be > 0");
        require(_maxTokens > 0,              "Max tokens must be > 0");

        owner             = msg.sender;
        token             = _token;
        price             = _price;
        maxTokens         = _maxTokens;
        goal              = _goal;
        deadline          = _deadline;
        maxPerWallet      = _maxPerWallet == 0 ? type(uint256).max : _maxPerWallet * 1e18;
        vestingDuration   = _vestingDuration;
        whitelistEnabled  = _whitelistEnabled;
    }

    // ─────────────────────────────────────────────
    //  Receive ETH  →  buy tokens
    // ─────────────────────────────────────────────

    receive() external payable {
        require(msg.value % price == 0, "Send an exact multiple of token price");
        uint256 amount = (msg.value / price) * 1e18;
        buyTokens(amount);
    }

    // ─────────────────────────────────────────────
    //  Core: Buy Tokens
    // ─────────────────────────────────────────────

    /**
     * @notice Purchase `_amount` tokens (18-decimal units).
     * @param  _amount  Number of tokens to buy, scaled to 1e18.
     */
    function buyTokens(uint256 _amount) public payable saleOpen {
        // ── Input validation ──────────────────────────────────────
        require(_amount > 0,                              "Amount must be > 0");
        require(msg.value == (_amount / 1e18) * price,   "Incorrect ETH sent");

        // ── Supply cap ────────────────────────────────────────────
        require(
            tokensSold + _amount <= maxTokens * 1e18,
            "Exceeds available token supply"
        );

        // ── Per-wallet cap ────────────────────────────────────────
        require(
            tokensPurchased[msg.sender] + _amount <= maxPerWallet,
            "Exceeds per-wallet purchase limit"
        );

        // ── Whitelist ─────────────────────────────────────────────
        if (whitelistEnabled) {
            require(whitelist[msg.sender], "Address not whitelisted");
        }

        // ── Contract has enough tokens ────────────────────────────
        require(
            token.balanceOf(address(this)) >= _amount,
            "Insufficient token balance in contract"
        );

        // ── Update state ──────────────────────────────────────────
        tokensSold                      += _amount;
        tokensPurchased[msg.sender]     += _amount;
        contributions[msg.sender]       += msg.value;

        if (vestingDuration > 0) {
            // Queue tokens — buyer claims after vesting period
            vestedTokenBalance[msg.sender] += _amount;
            if (vestingStart[msg.sender] == 0) {
                vestingStart[msg.sender] = block.timestamp;
            }
        } else {
            // Instant transfer
            require(token.transfer(msg.sender, _amount), "Token transfer failed");
        }

        emit Buy(_amount, msg.sender);
    }

    // ─────────────────────────────────────────────
    //  Vesting: Claim Tokens
    // ─────────────────────────────────────────────

    /**
     * @notice Claim vested tokens after the vesting duration has elapsed.
     */
    function claimTokens() external {
        require(vestingDuration > 0,                        "No vesting configured");
        uint256 pending = vestedTokenBalance[msg.sender];
        require(pending > 0,                                "No tokens to claim");
        require(
            block.timestamp >= vestingStart[msg.sender] + vestingDuration,
            "Tokens are still vesting"
        );

        vestedTokenBalance[msg.sender] = 0;
        require(token.transfer(msg.sender, pending), "Token transfer failed");

        emit TokensClaimed(msg.sender, pending);
    }

    // ─────────────────────────────────────────────
    //  Refunds (goal not met)
    // ─────────────────────────────────────────────

    /**
     * @notice Claim an ETH refund if the sale ended without meeting the goal.
     */
    function claimRefund() external {
        require(isFinalized,                      "Sale not finalized yet");
        require(address(this).balance > 0 || goal == 0, "Nothing to refund");
        // Refunds only if goal was not met
        require(
            goal > 0 && address(this).balance > 0,
            "Goal was met; no refunds available"
        );

        uint256 amount = contributions[msg.sender];
        require(amount > 0, "No contribution to refund");

        contributions[msg.sender] = 0;
        (bool sent, ) = msg.sender.call{value: amount}("");
        require(sent, "Refund transfer failed");

        emit Refund(msg.sender, amount);
    }

    // ─────────────────────────────────────────────
    //  Owner: Finalize Sale
    // ─────────────────────────────────────────────

    /**
     * @notice Finalize the sale.
     *         - If goal met (or no goal): sweep ETH + unsold tokens to owner.
     *         - If goal not met: keep ETH for refunds; return unsold tokens to owner.
     */
    function finalize() external onlyOwner notFinalized {
        require(
            block.timestamp > deadline || tokensSold == maxTokens * 1e18,
            "Sale still active"
        );

        isFinalized = true;
        bool goalMet = (goal == 0) || (address(this).balance >= goal);

        // Always return unsold tokens to owner
        uint256 unsold = token.balanceOf(address(this));
        if (unsold > 0) {
            require(token.transfer(owner, unsold), "Unsold token transfer failed");
        }

        if (goalMet) {
            // Sweep all ETH to owner
            uint256 raised = address(this).balance;
            (bool sent, ) = owner.call{value: raised}("");
            require(sent, "ETH transfer failed");
            emit Finalize(tokensSold, raised, true);
        } else {
            // Keep ETH in contract for refunds
            emit Finalize(tokensSold, address(this).balance, false);
        }
    }

    // ─────────────────────────────────────────────
    //  Owner: Configuration
    // ─────────────────────────────────────────────

    function setPrice(uint256 _price) external onlyOwner notFinalized {
        require(_price > 0, "Price must be > 0");
        emit PriceUpdated(price, _price);
        price = _price;
    }

    function setGoal(uint256 _goal, uint256 _deadline) external onlyOwner notFinalized {
        require(_deadline > block.timestamp, "Deadline must be in the future");
        goal     = _goal;
        deadline = _deadline;
        emit GoalUpdated(_goal, _deadline);
    }

    function toggleSale(bool _isOpen) external onlyOwner notFinalized {
        isOpen = _isOpen;
        emit SaleToggled(_isOpen);
    }

    function setWhitelistEnabled(bool _enabled) external onlyOwner {
        whitelistEnabled = _enabled;
    }

    function addToWhitelist(address _account) external onlyOwner {
        whitelist[_account] = true;
        emit WhitelistUpdated(_account, true);
    }

    function removeFromWhitelist(address _account) external onlyOwner {
        whitelist[_account] = false;
        emit WhitelistUpdated(_account, false);
    }

    function batchAddToWhitelist(address[] calldata _accounts) external onlyOwner {
        for (uint256 i = 0; i < _accounts.length; i++) {
            whitelist[_accounts[i]] = true;
            emit WhitelistUpdated(_accounts[i], true);
        }
    }

    function setMaxPerWallet(uint256 _max) external onlyOwner notFinalized {
        maxPerWallet = _max == 0 ? type(uint256).max : _max * 1e18;
    }

    // ─────────────────────────────────────────────
    //  View Helpers
    // ─────────────────────────────────────────────

    /// @notice ETH raised so far
    function ethRaised() external view returns (uint256) {
        return address(this).balance;
    }

    /// @notice Percentage of goal reached (0–100), 0 if no goal set
    function goalProgress() external view returns (uint256) {
        if (goal == 0) return 0;
        uint256 bal = address(this).balance;
        return bal >= goal ? 100 : (bal * 100) / goal;
    }

    /// @notice Seconds remaining until deadline (0 if expired)
    function timeRemaining() external view returns (uint256) {
        if (block.timestamp >= deadline) return 0;
        return deadline - block.timestamp;
    }

    /// @notice Tokens still available for purchase (18-decimal units)
    function tokensAvailable() external view returns (uint256) {
        return (maxTokens * 1e18) - tokensSold;
    }
}
