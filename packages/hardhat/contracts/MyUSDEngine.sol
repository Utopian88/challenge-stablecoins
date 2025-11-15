// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MyUSD} from "./MyUSD.sol";
import {Oracle} from "./Oracle.sol";
import {MyUSDStaking} from "./MyUSDStaking.sol";
import {RateController} from "./RateController.sol";
import "hardhat/console.sol";

/**
 * @title MyUSDEngine
 * @author (Diadaptasi dari SpeedRunEthereum)
 */
contract MyUSDEngine {
    
    // --- State Variables ---
    
    IERC20 public i_myUSD;
    Oracle public i_oracle;
    MyUSDStaking public i_staking;
    RateController public i_rateController;

    mapping(address => uint256) public s_userCollateral;
    mapping(address => uint256) public s_userDebtShares;

    uint256 public totalDebtShares;
    uint256 public debtExchangeRate = PRECISION;
    uint256 public lastUpdateTime;
    uint256 public borrowRate;

    // --- Constants ---
    uint256 public constant PRECISION = 1e18;
    uint256 public constant SECONDS_PER_YEAR = 31536000;
    uint256 public constant COLLATERAL_RATIO = 150;
    uint256 public constant LIQUIDATOR_REWARD = 10;

    // --- Events ---
    event CollateralAdded(address indexed user, uint256 amount, uint256 price);
    event CollateralWithdrawn(address indexed user, uint256 amount, uint256 price);
    event DebtSharesMinted(address indexed user, uint256 amount, uint256 shares);
    event DebtSharesBurned(address indexed user, uint256 amount, uint256 shares);
    event BorrowRateUpdated(uint256 newRate);
    event Liquidation(address indexed user, address indexed liquidator, uint256 collateralLiquidated, uint256 debtPaid, uint256 price);

    // --- Errors ---
    error Engine__InvalidAmount();
    error Engine__UnsafePositionRatio();
    error MyUSD__InsufficientBalance();
    error MyUSD__InsufficientAllowance();
    error Engine__InsufficientCollateral();
    error Engine__TransferFailed();
    error Engine__NotLiquidatable();
    error Engine__InvalidBorrowRate();
    error Engine__NotRateController(); // <-- PERBAIKAN 1: Menambahkan error yang hilang

    // --- Constructor ---
    constructor(
        address oracleAddress,
        address myUSDAddress,
        address stakingAddress,
        address rateControllerAddress
    ) {
        i_oracle = Oracle(oracleAddress);
        i_myUSD = IERC20(myUSDAddress);
        i_staking = MyUSDStaking(stakingAddress);
        i_rateController = RateController(rateControllerAddress);
        lastUpdateTime = block.timestamp;
    }

    // --- Modifier ---
    modifier onlyRateController() {
        if (msg.sender != address(i_rateController)) {
            revert Engine__NotRateController(); // <-- PERBAIKAN 2: Menggunakan custom error
        }
        _;
    }

    // --- Checkpoint 2: Collateral Functions ---

    function addCollateral() public payable {
        if (msg.value == 0) revert Engine__InvalidAmount();
        
        s_userCollateral[msg.sender] += msg.value;
        emit CollateralAdded(msg.sender, msg.value, i_oracle.getETHMyUSDPrice());
    }

    function calculateCollateralValue(address user) public view returns (uint256) {
        uint256 collateralAmount = s_userCollateral[user];
        return (collateralAmount * i_oracle.getETHMyUSDPrice()) / PRECISION;
    }

    // --- Checkpoint 3: Interest Calculation (Share-Based) ---

    function _getCurrentExchangeRate() internal view returns (uint256) {
        if (totalDebtShares == 0) return debtExchangeRate;
        
        uint256 timeElapsed = block.timestamp - lastUpdateTime;
        if (timeElapsed == 0 || borrowRate == 0) return debtExchangeRate;
        
        uint256 totalDebtValue = (totalDebtShares * debtExchangeRate) / PRECISION;
        uint256 interest = (totalDebtValue * borrowRate * timeElapsed) / (SECONDS_PER_YEAR * 10000);
        
        return debtExchangeRate + (interest * PRECISION) / totalDebtShares;
    }

    function _accrueInterest() internal {
        if (totalDebtShares == 0) {
            lastUpdateTime = block.timestamp;
            return;
        }
        
        debtExchangeRate = _getCurrentExchangeRate();
        lastUpdateTime = block.timestamp;
    }

    function _getMyUSDToShares(uint256 amount) internal view returns (uint256) {
        uint256 currentExchangeRate = _getCurrentExchangeRate();
        return (amount * PRECISION) / currentExchangeRate;
    }

    // --- Checkpoint 4: Minting & Position Health ---

    function getCurrentDebtValue(address user) public view returns (uint256) {
        if (s_userDebtShares[user] == 0) return 0;
        uint256 currentExchangeRate = _getCurrentExchangeRate();
        return (s_userDebtShares[user] * currentExchangeRate) / PRECISION;
    }

    function calculatePositionRatio(address user) public view returns (uint256) {
        uint256 debtValue = getCurrentDebtValue(user);
        if (debtValue == 0) return type(uint256).max;
        
        uint256 collateralValue = calculateCollateralValue(user);
        return (collateralValue * PRECISION) / debtValue;
    }

    function _validatePosition(address user) internal view {
        uint256 positionRatio = calculatePositionRatio(user);
        if ((positionRatio * 100) < COLLATERAL_RATIO * PRECISION) {
            revert Engine__UnsafePositionRatio();
        }
    }

    function mintMyUSD(uint256 mintAmount) public {
        if (mintAmount == 0) revert Engine__InvalidAmount();
        
        uint256 shares = _getMyUSDToShares(mintAmount);
        s_userDebtShares[msg.sender] += shares;
        totalDebtShares += shares;
        
        _validatePosition(msg.sender);
        MyUSD(address(i_myUSD)).mintTo(msg.sender, mintAmount);
        
        emit DebtSharesMinted(msg.sender, mintAmount, shares);
    }

    // --- Checkpoint 5 & 9: Rate Management ---

    function setBorrowRate(uint256 newRate) external onlyRateController {
        if (newRate < i_staking.savingsRate()) revert Engine__InvalidBorrowRate();
        _accrueInterest();
        borrowRate = newRate;
        emit BorrowRateUpdated(newRate);
    }

    // --- Checkpoint 6: Repaying & Withdrawing ---

    function repayUpTo(uint256 amount) public {
        uint256 amountInShares = _getMyUSDToShares(amount);
        if (amountInShares > s_userDebtShares[msg.sender]) {
            amountInShares = s_userDebtShares[msg.sender];
            amount = getCurrentDebtValue(msg.sender);
        }

        if (amount == 0 || i_myUSD.balanceOf(msg.sender) < amount) {
            revert MyUSD__InsufficientBalance();
        }

        if (i_myUSD.allowance(msg.sender, address(this)) < amount) {
            revert MyUSD__InsufficientAllowance();
        }

        s_userDebtShares[msg.sender] -= amountInShares;
        totalDebtShares -= amountInShares;

        MyUSD(address(i_myUSD)).burnFrom(msg.sender, amount);

        emit DebtSharesBurned(msg.sender, amount, amountInShares);
    }

    function withdrawCollateral(uint256 amount) external {
        if (amount == 0) revert Engine__InvalidAmount();
        if (s_userCollateral[msg.sender] < amount) revert Engine__InsufficientCollateral();
        
        uint256 newCollateral = s_userCollateral[msg.sender] - amount;
        s_userCollateral[msg.sender] = newCollateral;

        if (s_userDebtShares[msg.sender] > 0) {
            _validatePosition(msg.sender);
        }

        (bool success, ) = payable(msg.sender).call{ value: amount }("");
        if (!success) revert Engine__TransferFailed();

        emit CollateralWithdrawn(msg.sender, amount, i_oracle.getETHMyUSDPrice());
    }

    // --- Checkpoint 7: Liquidation ---

    function isLiquidatable(address user) public view returns (bool) {
        uint256 positionRatio = calculatePositionRatio(user);
        return (positionRatio * 100) < COLLATERAL_RATIO * PRECISION;
    }

    function liquidate(address user) external {
        if (!isLiquidatable(user)) {
            revert Engine__NotLiquidatable();
        }

        uint256 userDebtValue = getCurrentDebtValue(user);
        uint256 userCollateral = s_userCollateral[user];
        uint256 collateralValue = calculateCollateralValue(user);

        if (i_myUSD.balanceOf(msg.sender) < userDebtValue) {
            revert MyUSD__InsufficientBalance();
        }

        if (i_myUSD.allowance(msg.sender, address(this)) < userDebtValue) {
            revert MyUSD__InsufficientAllowance();
        }

        MyUSD(address(i_myUSD)).burnFrom(msg.sender, userDebtValue);

        totalDebtShares -= s_userDebtShares[user];
        s_userDebtShares[user] = 0;

        uint256 collateralToCoverDebt = (userDebtValue * userCollateral) / collateralValue;
        uint256 rewardAmount = (collateralToCoverDebt * LIQUIDATOR_REWARD) / 100;
        uint256 amountForLiquidator = collateralToCoverDebt + rewardAmount;
        
        if (amountForLiquidator > userCollateral) {
            amountForLiquidator = userCollateral;
        }

        s_userCollateral[user] = userCollateral - amountForLiquidator;

        (bool sent, ) = payable(msg.sender).call{ value: amountForLiquidator }("");
        if (!sent) revert Engine__TransferFailed();

        emit Liquidation(user, msg.sender, amountForLiquidator, userDebtValue, i_oracle.getETHMyUSDPrice());
    }

    // --- Fallback ---
    receive() external payable {}
}