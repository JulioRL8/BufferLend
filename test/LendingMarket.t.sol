// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {IERC20Errors} from "lib/openzeppelin-contracts/contracts/interfaces/draft-IERC6093.sol";
import {IPriceOracle, LendingMarket} from "../src/LendingMarket.sol";

contract MockMarketToken is ERC20 {
    uint8 private immutable tokenDecimals;

    constructor(uint8 decimals_) ERC20("Mock Market Token", "MMT") {
        tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return tokenDecimals;
    }

    function mint(address receiver, uint256 amount) external {
        _mint(receiver, amount);
    }
}

contract MockMarketOracle is IPriceOracle {
    uint256 public price;

    constructor(uint256 initialPrice) {
        price = initialPrice;
    }

    function setPrice(uint256 newPrice) external {
        price = newPrice;
    }
}

contract LendingMarketTest is Test {
    uint256 private constant MAX_LTV = 7_000;
    uint256 private constant LIQUIDATION_LTV = 8_000;
    uint256 private constant INITIAL_LIQUIDITY = 1_000e6;
    uint256 private constant INITIAL_LOAN = 650e6;
    uint256 private constant COLLATERAL_DEPOSIT = 0.5 ether;

    LendingMarket private market;
    MockMarketToken private weth;
    MockMarketToken private usdc;
    MockMarketOracle private oracle;

    address private alice = makeAddr("Alice");
    address private bob = makeAddr("Bob");
    address private carol = makeAddr("Carol");

    function setUp() public {
        weth = new MockMarketToken(18);
        usdc = new MockMarketToken(6);
        oracle = new MockMarketOracle(2_000e6);
        market = new LendingMarket(address(weth), address(usdc), oracle, LIQUIDATION_LTV, MAX_LTV);

        usdc.mint(alice, INITIAL_LIQUIDITY);
        vm.prank(alice);
        usdc.approve(address(market), INITIAL_LIQUIDITY);

        weth.mint(bob, COLLATERAL_DEPOSIT);
        vm.startPrank(bob);
        weth.approve(address(market), COLLATERAL_DEPOSIT);
        usdc.approve(address(market), type(uint256).max);
        vm.stopPrank();
    }

    function testConstructorStoresMarketConfiguration() public view {
        assertEq(address(market.collateralToken()), address(weth));
        assertEq(address(market.loanToken()), address(usdc));
        assertEq(address(market.oracle()), address(oracle));
        assertEq(market.maxLtvBps(), MAX_LTV);
        assertEq(market.liquidationLtvBps(), LIQUIDATION_LTV);
        assertEq(market.collateralUnit(), 1e18);
        assertEq(market.BASIS_POINT(), 10_000);
    }

    function testConstructorRejectsZeroAddresses() public {
        vm.expectRevert(LendingMarket.InvalidAddress.selector);
        new LendingMarket(address(0), address(usdc), oracle, LIQUIDATION_LTV, MAX_LTV);
        vm.expectRevert(LendingMarket.InvalidAddress.selector);
        new LendingMarket(address(weth), address(0), oracle, LIQUIDATION_LTV, MAX_LTV);
        vm.expectRevert(LendingMarket.InvalidAddress.selector);
        new LendingMarket(address(weth), address(usdc), IPriceOracle(address(0)), LIQUIDATION_LTV, MAX_LTV);
    }

    function testConstructorRejectsIdenticalTokens() public {
        vm.expectRevert(LendingMarket.InvalidAddress.selector);
        new LendingMarket(address(weth), address(weth), oracle, LIQUIDATION_LTV, MAX_LTV);
    }

    function testConstructorRejectsInvalidLtvThresholds() public {
        vm.expectRevert(LendingMarket.InvalidLtvBps.selector);
        new LendingMarket(address(weth), address(usdc), oracle, LIQUIDATION_LTV, LIQUIDATION_LTV);
        vm.expectRevert(LendingMarket.InvalidLtvBps.selector);
        new LendingMarket(address(weth), address(usdc), oracle, 10_000, MAX_LTV);
        vm.expectRevert(LendingMarket.InvalidLtvBps.selector);
        new LendingMarket(address(weth), address(usdc), oracle, LIQUIDATION_LTV, 0);
    }

    function testConstructorRejectsUnsupportedCollateralDecimals() public {
        MockMarketToken unsupported = new MockMarketToken(78);
        vm.expectRevert(LendingMarket.InvalidCollateralDecimals.selector);
        new LendingMarket(address(unsupported), address(usdc), oracle, LIQUIDATION_LTV, MAX_LTV);
    }

    function testSupplyTransfersLoanTokensAndCreditsSupplier() public {
        _supplyLiquidity();
        assertEq(market.supplied(alice), INITIAL_LIQUIDITY);
        assertEq(usdc.balanceOf(alice), 0);
        assertEq(usdc.balanceOf(address(market)), INITIAL_LIQUIDITY);
    }

    function testSupplyRejectsZeroAmount() public {
        vm.prank(alice);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.supply(0);
    }

    function testSupplyWithoutAllowanceLeavesAccountingUntouched() public {
        vm.startPrank(alice);
        usdc.approve(address(market), 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, address(market), 0, INITIAL_LIQUIDITY
            )
        );
        market.supply(INITIAL_LIQUIDITY);
        vm.stopPrank();
        assertEq(market.supplied(alice), 0);
        assertEq(usdc.balanceOf(alice), INITIAL_LIQUIDITY);
    }

    function testDepositTransfersCollateralAndCreditsBorrower() public {
        _depositCollateral();
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
        assertEq(weth.balanceOf(bob), 0);
        assertEq(weth.balanceOf(address(market)), COLLATERAL_DEPOSIT);
    }

    function testDepositRejectsZeroAmount() public {
        vm.prank(bob);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.depositCollateral(0);
    }

    function testBorrowAndRepayFlow() public {
        _openPosition();
        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(usdc.balanceOf(bob), INITIAL_LOAN);
        assertEq(usdc.balanceOf(address(market)), 350e6);

        vm.startPrank(bob);
        market.repay(200e6);
        assertEq(market.debt(bob), 450e6);
        assertEq(usdc.balanceOf(address(market)), 550e6);
        market.repay(450e6);
        market.withdrawCollateral(COLLATERAL_DEPOSIT);
        vm.stopPrank();

        assertEq(market.debt(bob), 0);
        assertEq(market.collateral(bob), 0);
        assertEq(usdc.balanceOf(address(market)), INITIAL_LIQUIDITY);
        assertEq(market.supplied(alice), INITIAL_LIQUIDITY);
        assertEq(weth.balanceOf(bob), COLLATERAL_DEPOSIT);
        assertEq(weth.balanceOf(address(market)), 0);
    }

    function testBorrowRejectsZeroAmount() public {
        vm.prank(bob);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.borrow(0);
    }

    function testBorrowRejectsPositiveAmountWithoutCollateral() public {
        _supplyLiquidity();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", ""));
        market.borrow(1);
        assertEq(market.debt(bob), 0);
    }

    function testBorrowChecksTotalDebtAt70PercentBoundary() public {
        _openPosition();
        vm.startPrank(bob);
        market.borrow(50e6);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", ""));
        market.borrow(1);
        vm.stopPrank();
        assertEq(market.debt(bob), 700e6);
        assertEq(usdc.balanceOf(bob), 700e6);
    }

    function testBorrowUsesOnlyUnreservedLiquidity() public {
        _openPosition();
        _fundReserve(100e6);
        assertEq(usdc.balanceOf(address(market)), 450e6);

        weth.mint(carol, COLLATERAL_DEPOSIT);
        vm.startPrank(carol);
        weth.approve(address(market), COLLATERAL_DEPOSIT);
        market.depositCollateral(COLLATERAL_DEPOSIT);
        vm.expectRevert(LendingMarket.NotEnoughMoney.selector);
        market.borrow(350e6 + 1);
        market.borrow(350e6);
        vm.stopPrank();

        assertEq(market.debt(carol), 350e6);
        assertEq(usdc.balanceOf(address(market)), 100e6);
        assertEq(market.repayReserve(bob), 100e6);
        assertEq(market.totalRepayReserve(), 100e6);
    }

    function testBorrowSupportsEightDecimalCollateralAndEighteenDecimalLoanToken() public {
        MockMarketToken collateralToken = new MockMarketToken(8);
        MockMarketToken loanToken = new MockMarketToken(18);
        MockMarketOracle scaledOracle = new MockMarketOracle(2_000e18);
        LendingMarket otherMarket =
            new LendingMarket(address(collateralToken), address(loanToken), scaledOracle, LIQUIDATION_LTV, MAX_LTV);

        loanToken.mint(alice, 1_000e18);
        vm.startPrank(alice);
        loanToken.approve(address(otherMarket), 1_000e18);
        otherMarket.supply(1_000e18);
        vm.stopPrank();

        collateralToken.mint(bob, 50_000_000);
        vm.startPrank(bob);
        collateralToken.approve(address(otherMarket), 50_000_000);
        otherMarket.depositCollateral(50_000_000);
        otherMarket.borrow(700e18);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", ""));
        otherMarket.borrow(1);
        vm.stopPrank();

        assertEq(otherMarket.collateralUnit(), 1e8);
        assertEq(otherMarket.debt(bob), 700e18);
        assertEq(loanToken.balanceOf(bob), 700e18);
        assertEq(market.debt(bob), 0);
    }

    function testRepayRejectsZeroAndExcessAmounts() public {
        _openPosition();
        vm.startPrank(bob);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.repay(0);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.repay(INITIAL_LOAN + 1);
        vm.stopPrank();
        assertEq(market.debt(bob), INITIAL_LOAN);
    }

    function testRepayRejectsCallerWithoutDebt() public {
        vm.prank(bob);
        vm.expectRevert(LendingMarket.NoMoneyDebt.selector);
        market.repay(1);
    }

    function testWithdrawCollateralRejectsZeroAndExcessAmounts() public {
        _depositCollateral();
        vm.startPrank(bob);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.withdrawCollateral(0);
        vm.expectRevert(LendingMarket.NotEnough.selector);
        market.withdrawCollateral(COLLATERAL_DEPOSIT + 1);
        vm.stopPrank();
    }

    function testWithdrawCollateralChecksRemainingCollateralAt70Percent() public {
        _openPosition();
        vm.startPrank(bob);
        vm.expectRevert(LendingMarket.DebtNotPaid.selector);
        market.withdrawCollateral(0.1 ether);
        market.repay(90e6);
        market.withdrawCollateral(0.1 ether);
        vm.stopPrank();
        assertEq(market.debt(bob), 560e6);
        assertEq(market.collateral(bob), 0.4 ether);
        assertEq(weth.balanceOf(bob), 0.1 ether);
    }

    function testBorrowRejectsZeroPrice() public {
        _supplyLiquidity();
        _depositCollateral();
        oracle.setPrice(0);
        vm.prank(bob);
        vm.expectRevert(LendingMarket.InvalidOraclePrice.selector);
        market.borrow(1);
    }

    function testRepayAndWithdrawCollateralAfterClosingDebtWorkWithoutAValidPrice() public {
        _openPosition();
        oracle.setPrice(0);
        vm.startPrank(bob);
        vm.expectRevert(LendingMarket.InvalidOraclePrice.selector);
        market.withdrawCollateral(1);
        market.repay(INITIAL_LOAN);
        market.withdrawCollateral(COLLATERAL_DEPOSIT);
        vm.stopPrank();
        assertEq(market.debt(bob), 0);
        assertEq(weth.balanceOf(bob), COLLATERAL_DEPOSIT);
    }

    function testFundReserveTransfersTokensAndAccumulatesDeposits() public {
        _openPosition();
        _fundReserve(40e6);
        _fundReserve(60e6);
        assertEq(market.repayReserve(bob), 100e6);
        assertEq(market.totalRepayReserve(), 100e6);
        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(usdc.balanceOf(bob), 550e6);
        assertEq(usdc.balanceOf(address(market)), 450e6);
    }

    function testFundReserveRejectsCallerWithoutDebt() public {
        vm.prank(bob);
        vm.expectRevert(LendingMarket.NoMoneyDebt.selector);
        market.fundRepayReserve(1);
    }

    function testFundReserveRejectsZeroAmount() public {
        _openPosition();
        vm.prank(bob);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.fundRepayReserve(0);
    }

    function testApplyReserveRevertsAtExactly80Percent() public {
        _openPosition();
        _fundReserve(100e6);
        oracle.setPrice(1_625e6);

        vm.expectRevert(abi.encodeWithSignature("Error(string)", "Forbidden"));
        market.applyRepayReserve(bob);
        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(market.repayReserve(bob), 100e6);
    }

    function testApplyReserveRejectsEmptyReserveAboveThreshold() public {
        _openPosition();
        oracle.setPrice(1_600e6);
        vm.expectRevert(LendingMarket.NotEnoughMoney.selector);
        market.applyRepayReserve(bob);
    }

    function testApplyReserveRejectsZeroPrice() public {
        _openPosition();
        _fundReserve(100e6);
        oracle.setPrice(0);
        vm.expectRevert(LendingMarket.InvalidOraclePrice.selector);
        market.applyRepayReserve(bob);
        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(market.totalRepayReserve(), 100e6);
    }

    function testApplyReserveUsesOnePriceAndLeavesUnusedFunds() public {
        _openPosition();
        _fundReserve(100e6);
        oracle.setPrice(1_600e6);

        vm.expectCall(address(oracle), abi.encodeCall(IPriceOracle.price, ()), 1);
        vm.prank(carol);
        market.applyRepayReserve(bob);

        assertEq(market.debt(bob), 560e6);
        assertEq(market.repayReserve(bob), 10e6);
        assertEq(market.totalRepayReserve(), 10e6);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
        assertEq(usdc.balanceOf(address(market)), 450e6);
        assertEq(usdc.balanceOf(address(market)) - market.totalRepayReserve(), 440e6);
    }

    function testApplyReserveCanEndBetweenBorrowAndLiquidationThresholds() public {
        _openPosition();
        _fundReserve(30e6);
        oracle.setPrice(1_600e6);
        market.applyRepayReserve(bob);

        assertEq(market.debt(bob), 620e6);
        assertEq(market.repayReserve(bob), 0);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "Forbidden"));
        market.applyRepayReserve(bob);
    }

    function testApplyReserveCanLeaveDebtAboveLiquidationThreshold() public {
        _openPosition();
        _fundReserve(5e6);
        oracle.setPrice(1_600e6);
        market.applyRepayReserve(bob);

        assertEq(market.debt(bob), 645e6);
        assertEq(market.repayReserve(bob), 0);
        assertEq(market.totalRepayReserve(), 0);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
        vm.expectRevert(LendingMarket.NotEnoughMoney.selector);
        market.applyRepayReserve(bob);
    }

    function testApplyReserveOnlyUsesTheSpecifiedBorrowersFunds() public {
        _openPosition();
        _fundReserve(100e6);

        weth.mint(carol, COLLATERAL_DEPOSIT);
        vm.startPrank(carol);
        weth.approve(address(market), COLLATERAL_DEPOSIT);
        market.depositCollateral(COLLATERAL_DEPOSIT);
        market.borrow(200e6);
        usdc.approve(address(market), 50e6);
        market.fundRepayReserve(50e6);
        vm.stopPrank();

        oracle.setPrice(1_600e6);
        market.applyRepayReserve(bob);
        assertEq(market.debt(bob), 560e6);
        assertEq(market.repayReserve(bob), 10e6);
        assertEq(market.debt(carol), 200e6);
        assertEq(market.repayReserve(carol), 50e6);
        assertEq(market.totalRepayReserve(), 60e6);
    }

    function testFuzz_ApplyReserveIsCappedAndPreservesAccounting(uint256 amount) public {
        _openPosition();
        amount = bound(amount, 1, INITIAL_LOAN);
        _fundReserve(amount);
        oracle.setPrice(1_600e6);

        uint256 expectedRepayment = amount < 90e6 ? amount : 90e6;
        uint256 poolBalance = usdc.balanceOf(address(market));
        market.applyRepayReserve(bob);

        assertEq(market.debt(bob), INITIAL_LOAN - expectedRepayment);
        assertEq(market.repayReserve(bob), amount - expectedRepayment);
        assertEq(market.totalRepayReserve(), amount - expectedRepayment);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
        assertEq(usdc.balanceOf(address(market)), poolBalance);
    }

    function testLiquidateUsesOneOracleQuoteForEligibilityAndCollateralPayout() public {
        _openPosition();
        _fundReserve(5e6);
        oracle.setPrice(1_600e6);

        usdc.mint(carol, 100e6);
        vm.prank(carol);
        usdc.approve(address(market), 100e6);

        vm.expectCall(address(oracle), abi.encodeCall(IPriceOracle.price, ()), 1);
        vm.prank(carol);
        market.liquidate(bob, 100e6);

        assertEq(market.debt(bob), 545e6);
        assertEq(market.repayReserve(bob), 0);
        assertEq(market.totalRepayReserve(), 0);
        assertEq(market.collateral(bob), 0.434375 ether);
        assertEq(weth.balanceOf(carol), 0.065625 ether);
        assertEq(usdc.balanceOf(carol), 0);
        assertEq(usdc.balanceOf(address(market)), 455e6);
    }

    function testLiquidateRejectsZeroOraclePrice() public {
        _openPosition();
        _fundReserve(5e6);
        oracle.setPrice(0);

        vm.prank(carol);
        vm.expectRevert(LendingMarket.InvalidOraclePrice.selector);
        market.liquidate(bob, 100e6);

        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(market.repayReserve(bob), 5e6);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
    }

    function testLiquidateRejectsPositionAtExactly80Percent() public {
        _openPosition();
        _fundReserve(30e6);
        oracle.setPrice(1_625e6);

        vm.prank(carol);
        vm.expectRevert(LendingMarket.NotEnoughMoney.selector);
        market.liquidate(bob, 100e6);

        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(market.repayReserve(bob), 30e6);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
    }

    function testLiquidateRejectsZeroRepaymentAndKeepsReserveWhenItCannotRescuePosition() public {
        _openPosition();
        _fundReserve(5e6);
        oracle.setPrice(1_600e6);

        vm.prank(carol);
        vm.expectRevert(bytes(""));
        market.liquidate(bob, 0);

        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(market.repayReserve(bob), 5e6);
        assertEq(market.totalRepayReserve(), 5e6);
    }

    function testLiquidateRejectsRepaymentWhenCollateralPayoutRoundsToZero() public {
        MockMarketToken indivisibleCollateral = new MockMarketToken(0);
        LendingMarket otherMarket =
            new LendingMarket(address(indivisibleCollateral), address(usdc), oracle, LIQUIDATION_LTV, MAX_LTV);

        vm.startPrank(alice);
        usdc.approve(address(otherMarket), INITIAL_LIQUIDITY);
        otherMarket.supply(INITIAL_LIQUIDITY);
        vm.stopPrank();

        indivisibleCollateral.mint(bob, 1);
        vm.startPrank(bob);
        indivisibleCollateral.approve(address(otherMarket), 1);
        otherMarket.depositCollateral(1);
        otherMarket.borrow(INITIAL_LOAN);
        vm.stopPrank();
        oracle.setPrice(800e6);

        vm.prank(carol);
        vm.expectRevert(bytes(""));
        otherMarket.liquidate(bob, 100e6);

        assertEq(otherMarket.debt(bob), INITIAL_LOAN);
        assertEq(otherMarket.collateral(bob), 1);
    }

    function testLiquidateStopsWhenReserveBringsDebtBelowThreshold() public {
        _openPosition();
        _fundReserve(30e6);
        oracle.setPrice(1_600e6);

        vm.prank(carol);
        market.liquidate(bob, 100e6);

        assertEq(market.debt(bob), 620e6);
        assertEq(market.repayReserve(bob), 0);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
        assertEq(weth.balanceOf(carol), 0);
        assertEq(usdc.balanceOf(address(market)), 380e6);
    }

    function testLiquidateCapsRepaymentAtCollateralValueIncludingBonus() public {
        _openPosition();
        oracle.setPrice(1_050e6);

        usdc.mint(carol, INITIAL_LOAN);
        vm.startPrank(carol);
        usdc.approve(address(market), INITIAL_LOAN);
        market.liquidate(bob, INITIAL_LOAN);
        vm.stopPrank();

        assertEq(market.debt(bob), 150e6);
        assertEq(market.collateral(bob), 0);
        assertEq(weth.balanceOf(carol), COLLATERAL_DEPOSIT);
        assertEq(usdc.balanceOf(carol), 150e6);
        assertEq(usdc.balanceOf(address(market)), 850e6);
    }

    function testLiquidateCapsRepaymentAtOutstandingDebt() public {
        _openPosition();
        oracle.setPrice(1_600e6);

        usdc.mint(carol, 700e6);
        vm.startPrank(carol);
        usdc.approve(address(market), 700e6);
        market.liquidate(bob, 700e6);
        vm.stopPrank();

        assertEq(market.debt(bob), 0);
        assertEq(usdc.balanceOf(carol), 50e6);
        assertEq(weth.balanceOf(carol), 0.4265625 ether);
        assertEq(market.collateral(bob), 0.0734375 ether);
    }

    function testLiquidateRollsBackWhenLiquidatorHasNotApprovedRepayment() public {
        _openPosition();
        _fundReserve(5e6);
        oracle.setPrice(1_600e6);
        usdc.mint(carol, 100e6);

        vm.prank(carol);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(market), 0, 100e6)
        );
        market.liquidate(bob, 100e6);

        assertEq(market.debt(bob), INITIAL_LOAN);
        assertEq(market.repayReserve(bob), 5e6);
        assertEq(market.totalRepayReserve(), 5e6);
        assertEq(market.collateral(bob), COLLATERAL_DEPOSIT);
        assertEq(usdc.balanceOf(carol), 100e6);
        assertEq(weth.balanceOf(carol), 0);
    }

    function testWithdrawReserveRequiresFullyRepaidDebt() public {
        _openPosition();
        _fundReserve(100e6);
        vm.prank(bob);
        vm.expectRevert(LendingMarket.DebtNotPaid.selector);
        market.withdrawRepayReserve(100e6);
        assertEq(market.repayReserve(bob), 100e6);
    }

    function testWithdrawReserveRejectsZeroAndExcessAmounts() public {
        _openPosition();
        _fundReserve(100e6);
        usdc.mint(bob, 100e6);
        vm.startPrank(bob);
        market.repay(INITIAL_LOAN);
        vm.expectRevert(LendingMarket.InvalidAmount.selector);
        market.withdrawRepayReserve(0);
        vm.expectRevert(LendingMarket.NotEnoughMoney.selector);
        market.withdrawRepayReserve(100e6 + 1);
        vm.stopPrank();
    }

    function testWithdrawUnusedReserveInTwoPaymentsWithoutAValidPrice() public {
        _openPosition();
        _fundReserve(100e6);
        oracle.setPrice(1_600e6);
        market.applyRepayReserve(bob);
        usdc.mint(bob, 10e6);
        oracle.setPrice(0);

        vm.startPrank(bob);
        market.repay(560e6);
        market.withdrawRepayReserve(4e6);
        assertEq(market.repayReserve(bob), 6e6);
        assertEq(market.totalRepayReserve(), 6e6);
        market.withdrawRepayReserve(6e6);
        vm.stopPrank();

        assertEq(market.repayReserve(bob), 0);
        assertEq(market.totalRepayReserve(), 0);
        assertEq(usdc.balanceOf(bob), 10e6);
        assertEq(usdc.balanceOf(address(market)), INITIAL_LIQUIDITY);
    }

    function _supplyLiquidity() private {
        vm.prank(alice);
        market.supply(INITIAL_LIQUIDITY);
    }

    function _depositCollateral() private {
        vm.prank(bob);
        market.depositCollateral(COLLATERAL_DEPOSIT);
    }

    function _openPosition() private {
        _supplyLiquidity();
        _depositCollateral();
        vm.prank(bob);
        market.borrow(INITIAL_LOAN);
    }

    function _fundReserve(uint256 amount) private {
        vm.prank(bob);
        market.fundRepayReserve(amount);
    }
}
