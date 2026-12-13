// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import "lib/openzeppelin-contracts/contracts/interfaces/IERC20.sol";
import "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";

/// @title Collateral price oracle for a lending market
interface IPriceOracle {
    /// @notice Returns the value of one whole collateral token.
    /// @return The price in the smallest units of the loan token.
    function price() external view returns (uint256);
}

/// @title BufferLend lending market
/// @notice Lends one ERC-20 against another and lets borrowers set aside funds to repay debt.
/// @dev Each deployment tracks its own positions. Tokens must transfer the requested amount
///      and keep balances stable between transfers.
contract LendingMarket {
    using SafeERC20 for IERC20;

    /// @notice Token borrowers deposit as collateral.
    IERC20 public immutable collateralToken;
    /// @notice Token used for liquidity, debt and repayment reserves.
    IERC20 public immutable loanToken;
    /// @notice Oracle that quotes the collateral token in units of the loan token.
    IPriceOracle public immutable oracle;
    /// @notice Maximum loan-to-value ratio for borrowing and withdrawing collateral, in basis points.
    uint256 public immutable maxLtvBps;
    /// @notice Loan-to-value threshold a position must exceed before reserve repayment or liquidation.
    uint256 public immutable liquidationLtvBps;

    /// @notice Loan tokens contributed by each supplier, in smallest units.
    mapping(address => uint256) public supplied;
    /// @notice Collateral tokens held for each borrower, in smallest units.
    mapping(address => uint256) public collateral;
    /// @notice Outstanding principal for each borrower, in smallest units of the loan token.
    mapping(address => uint256) public debt;
    /// @notice Loan tokens set aside by each borrower to repay their own debt, in smallest units.
    mapping(address => uint256) public repayReserve;
    /// @notice Total loan tokens reserved for borrowers and excluded from available liquidity.
    uint256 public totalRepayReserve = 0;

    /// @notice Number of smallest units in one whole collateral token.
    uint256 public immutable collateralUnit;
    /// @notice Denominator used for ratios in basis points.
    uint256 public immutable BASIS_POINT = 10_000;
    /// @notice Extra collateral value paid to a liquidator in basis points.
    uint256 public constant LIQUIDATION_BONUS_BPS = 500;

    /// @notice A required address is zero or both tokens are the same.
    error InvalidAddress();
    /// @notice An amount is zero or a repayment exceeds the outstanding debt.
    error InvalidAmount();
    /// @notice The loan-to-value thresholds are out of range or out of order.
    error InvalidLtvBps();
    /// @notice The outstanding debt prevents the requested withdrawal.
    error DebtNotPaid();
    /// @notice The requested withdrawal exceeds the deposited collateral.
    error NotEnough();
    /// @notice The collateral decimals cannot be represented as a power of ten in a uint256.
    error InvalidCollateralDecimals();
    /// @notice Loan liquidity or a repayment reserve is insufficient, or the position is at or below the liquidation threshold.
    error NotEnoughMoney();
    /// @notice The caller has no outstanding debt.
    error NoMoneyDebt();
    /// @notice The oracle returned a zero price.
    error InvalidOraclePrice();

    /// @notice Creates a market for a collateral token and a distinct loan token.
    /// @param collateralToken_ Token accepted as collateral. It must expose its decimals.
    /// @param loanToken_ Token supplied, borrowed and repaid in this market.
    /// @param oracle_ Oracle that quotes one whole collateral token in smallest loan-token units.
    /// @param liquidationLtvBps_ Reserve activation and liquidation threshold in basis points, below 10,000.
    /// @param maxLtvBps_ Positive borrowing limit in basis points, below the activation threshold.
    constructor(
        address collateralToken_,
        address loanToken_,
        IPriceOracle oracle_,
        uint256 liquidationLtvBps_,
        uint256 maxLtvBps_
    ) {
        require(collateralToken_ != address(0), InvalidAddress());
        require(loanToken_ != address(0), InvalidAddress());
        require(address(oracle_) != address(0), InvalidAddress());
        require(liquidationLtvBps_ > maxLtvBps_ && liquidationLtvBps_ < BASIS_POINT, InvalidLtvBps());
        require(maxLtvBps_ > 0 && maxLtvBps_ < BASIS_POINT, InvalidLtvBps());
        require(collateralToken_ != loanToken_, InvalidAddress());

        collateralToken = IERC20(collateralToken_);
        loanToken = IERC20(loanToken_);
        oracle = oracle_;
        maxLtvBps = maxLtvBps_;
        liquidationLtvBps = liquidationLtvBps_;

        uint256 collateralDecimals = IERC20Metadata(collateralToken_).decimals();
        require(collateralDecimals <= 77, InvalidCollateralDecimals());
        collateralUnit = uint256(10) ** collateralDecimals;
    }

    /// @notice Adds loan tokens to the market's lending liquidity.
    /// @dev The caller must approve the market to transfer the loan tokens.
    /// @param amount Amount to supply in smallest loan-token units.
    function supply(uint256 amount) external {
        require(amount > 0, InvalidAmount());

        supplied[msg.sender] += amount;

        loanToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Deposits collateral for the caller's position.
    /// @dev The caller must approve the market to transfer the collateral tokens.
    /// @param amount Amount to deposit in smallest collateral-token units.
    function depositCollateral(uint256 amount) external {
        require(amount > 0, InvalidAmount());

        collateral[msg.sender] += amount;

        collateralToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Repays part or all of the caller's outstanding debt using their wallet balance.
    /// @dev The caller must approve the transfer. Repayment does not depend on the oracle.
    /// @param amount Amount to repay in smallest loan-token units.
    function repay(uint256 amount) external {
        uint256 debt_ = debt[msg.sender];

        require(amount > 0, InvalidAmount());
        require(debt_ > 0, NoMoneyDebt());
        require(debt_ >= amount, InvalidAmount());

        debt[msg.sender] -= amount;

        loanToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Returns collateral to the caller if the remaining position satisfies the borrowing limit.
    /// @dev Positions without debt can withdraw without an oracle quote.
    /// @param amount Amount to withdraw in smallest collateral-token units.
    function withdrawCollateral(uint256 amount) external {
        require(amount > 0, InvalidAmount());
        require(amount <= collateral[msg.sender], NotEnough());

        uint256 newCollateral = collateral[msg.sender] - amount;
        if (debt[msg.sender] > 0) {
            uint256 collateralValue = _collateralValue(newCollateral, _readOraclePrice());
            uint256 debtLimit = _debtLimit(collateralValue, maxLtvBps);
            require(debt[msg.sender] <= debtLimit, DebtNotPaid());
        }

        collateral[msg.sender] -= amount;

        collateralToken.safeTransfer(msg.sender, amount);
    }

    /// @notice Borrows loan tokens against the caller's deposited collateral.
    /// @dev Checks the resulting debt against the borrowing limit and excludes all reserves from liquidity.
    /// @param amount Amount to borrow in smallest loan-token units.
    function borrow(uint256 amount) external {
        uint256 newDebt = debt[msg.sender] + amount;

        require(amount > 0, InvalidAmount());
        uint256 collateralValue = _collateralValue(collateral[msg.sender], _readOraclePrice());
        uint256 debtLimit = _debtLimit(collateralValue, maxLtvBps);
        require(newDebt <= debtLimit, "");

        uint256 availableLiquidity = loanToken.balanceOf(address(this)) - totalRepayReserve;
        require(availableLiquidity >= amount, NotEnoughMoney());

        debt[msg.sender] += amount;

        loanToken.safeTransfer(msg.sender, amount);
    }

    /// @notice Sets aside loan tokens for the caller's active position.
    /// @dev The caller must approve the transfer. The reserve reduces debt when applied.
    /// @param amount Amount to reserve in smallest loan-token units.
    function fundRepayReserve(uint256 amount) external {
        require(debt[msg.sender] > 0, NoMoneyDebt());
        require(amount > 0, InvalidAmount());

        repayReserve[msg.sender] += amount;
        totalRepayReserve += amount;

        loanToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Uses the borrower's reserve to repay debt after their LTV exceeds the activation threshold.
    /// @dev Anyone can call this function. It uses at most the amount needed to reach the borrowing limit
    ///      and credits that amount to available liquidity by releasing it from the reserve.
    /// @param borrower Owner of the position and reserve to use.
    function applyRepayReserve(address borrower) external {
        uint256 collateralValue = _collateralValue(collateral[borrower], _readOraclePrice());
        uint256 liquidationDebtLimit = _debtLimit(collateralValue, liquidationLtvBps);
        require(debt[borrower] > liquidationDebtLimit, "Forbidden");
        require(repayReserve[borrower] > 0, NotEnoughMoney());

        uint256 targetDebt = _debtLimit(collateralValue, maxLtvBps);
        _applyRepayReserve(borrower, targetDebt);
    }

    /// @notice Returns unused reserve funds once the caller has repaid all debt.
    /// @param amount Amount to withdraw in smallest loan-token units.
    function withdrawRepayReserve(uint256 amount) external {
        require(debt[msg.sender] == 0, DebtNotPaid());
        require(amount > 0, InvalidAmount());
        require(repayReserve[msg.sender] >= amount, NotEnoughMoney());

        repayReserve[msg.sender] -= amount;
        totalRepayReserve -= amount;

        loanToken.safeTransfer(msg.sender, amount);
    }

    /// @notice Applies the borrower's reserve first, then liquidates collateral if the debt still exceeds the threshold.
    /// @dev The caller approves the market to collect the actual repayment in loan tokens. That amount is capped by
    ///      the debt after reserve repayment and the collateral available to cover both the payment and bonus.
    ///      One oracle quote is used throughout. Any residual debt stays recorded if all collateral is seized.
    /// @param borrower Owner of the position being liquidated.
    /// @param maxRepayAmount Maximum loan-token amount the caller will pay, in smallest units.
    function liquidate(address borrower, uint256 maxRepayAmount) external {
        uint256 oraclePrice = _readOraclePrice();
        uint256 collateralValue = _collateralValue(collateral[borrower], oraclePrice);
        uint256 liquidationDebtLimit = _debtLimit(collateralValue, liquidationLtvBps);
        uint256 targetDebt = _debtLimit(collateralValue, maxLtvBps);

        require(debt[borrower] > liquidationDebtLimit, NotEnoughMoney());
        _applyRepayReserve(borrower, targetDebt);

        if (debt[borrower] <= liquidationDebtLimit) {
            return;
        }

        uint256 repayAmount = Math.min(debt[borrower], maxRepayAmount);
        uint256 maxRepayByCollateral = Math.mulDiv(collateralValue, BASIS_POINT, BASIS_POINT + LIQUIDATION_BONUS_BPS);
        repayAmount = Math.min(repayAmount, maxRepayByCollateral);

        uint256 rewardValue = Math.mulDiv(repayAmount, BASIS_POINT + LIQUIDATION_BONUS_BPS, BASIS_POINT);
        uint256 collateralToSeize = Math.mulDiv(rewardValue, collateralUnit, oraclePrice);

        require(repayAmount > 0);
        require(collateralToSeize > 0 && collateralToSeize <= collateral[borrower]);

        debt[borrower] -= repayAmount;
        collateral[borrower] -= collateralToSeize;

        loanToken.safeTransferFrom(msg.sender, address(this), repayAmount);
        collateralToken.safeTransfer(msg.sender, collateralToSeize);
    }

    /// @dev Reads the oracle quote and rejects zero prices.
    function _readOraclePrice() internal view returns (uint256 oraclePrice) {
        oraclePrice = oracle.price();
        require(oraclePrice > 0, InvalidOraclePrice());
    }

    /// @dev Values a collateral amount in smallest loan-token units at the given price, rounded down.
    function _collateralValue(uint256 collateralAmount, uint256 oraclePrice) internal view returns (uint256) {
        return Math.mulDiv(collateralAmount, oraclePrice, collateralUnit);
    }

    /// @dev Applies an LTV ratio to a collateral value in smallest loan-token units, rounded down.
    function _debtLimit(uint256 collateralValue, uint256 ltvBps) internal pure returns (uint256) {
        return Math.mulDiv(collateralValue, ltvBps, BASIS_POINT);
    }

    /// @dev Uses the borrower's reserve to reduce debt toward the target.
    ///      The caller must ensure the current debt is at least the target debt.
    function _applyRepayReserve(address borrower, uint256 targetDebt) internal {
        uint256 amount = Math.min(debt[borrower] - targetDebt, repayReserve[borrower]);
        debt[borrower] -= amount;
        repayReserve[borrower] -= amount;
        totalRepayReserve -= amount;
    }
}
