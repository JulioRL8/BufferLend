# BufferLend

BufferLend is a Solidity lending market with a borrower-funded repayment reserve. Suppliers contribute liquidity in one ERC-20 token, borrowers deposit a different ERC-20 as collateral, and the market uses an oracle to value each position. When a position crosses the liquidation threshold, its reserve can pay down debt before any collateral is seized.

## How a market works

Each deployment serves one collateral and loan token pair. Loan-to-value (LTV) is outstanding debt divided by the current value of the collateral. The constructor takes two thresholds in basis points. The borrowing limit applies when taking out a loan or withdrawing collateral with debt. The liquidation threshold is higher, giving borrowers room to absorb a price drop. For example, the tests use a 70% borrowing limit and an 80% liquidation threshold.

| Action | What happens |
| --- | --- |
| `supply` | Adds loan tokens to the market's liquidity. |
| `depositCollateral` / `withdrawCollateral` | Adds or removes collateral. A withdrawal with outstanding debt must respect the borrowing limit. |
| `borrow` / `repay` | Draws liquidity against collateral or pays back principal. Borrowing excludes tokens held in repayment reserves. |
| `fundRepayReserve` / `withdrawRepayReserve` | Sets aside loan tokens for an active position or returns unused reserve tokens once its debt reaches zero. |
| `applyRepayReserve` | Lets anyone use a borrower's reserve once the position exceeds the liquidation threshold. Uses up to the amount needed to reach the borrowing limit. |
| `liquidate` | Applies the reserve first. If the position is still above the threshold, the caller repays debt and receives collateral with a 5% bonus. |

The liquidation payment is capped by the caller's maximum, the remaining debt, and the collateral available to cover both the payment and bonus. Applying the reserve reduces the debt and makes the applied loan tokens available to lend again.

### Worked example

A borrower deposits **0.5 WETH**, borrows **650 USDC**, and funds their reserve with **5 USDC**. The price falls to **1,600 USDC per WETH**. The collateral is now worth **800 USDC**, so the initial LTV is **81.25%**.

1. The reserve repays **5 USDC**, leaving **645 USDC** in debt. This still exceeds the **640 USDC** threshold.
2. A liquidator pays **100 USDC** and receives **0.065625 WETH**, worth **105 USDC** at the same oracle price.
3. The borrower is left with **545 USDC** in debt and **0.434375 WETH** in collateral. The resulting LTV is approximately **78.4%**.

With **30 USDC** in reserve instead, the debt drops to **620 USDC** and the call ends before the liquidator pays anything or receives collateral.

## Oracle and token units

`IPriceOracle.price()` returns the value of one whole collateral token in the smallest units of the loan token. For WETH/USDC, a quote of **1,600 USDC per WETH** is returned as `1_600e6`. The market reads the collateral token's decimals to scale its balance. Liquidation reuses the same oracle quote for the threshold, reserve repayment target, and collateral payout.

## Run locally

Install [Foundry](https://getfoundry.sh/) and clone the Git submodules along with the project:

```bash
git clone --recurse-submodules https://github.com/JulioRL8/BufferLend.git
cd BufferLend
forge build
forge test
forge coverage --report summary
```

For an existing checkout, run `git submodule update --init --recursive` before building. Run `forge test --match-contract LendingMarketTest -vv` for the market suite. It uses local ERC-20 and oracle mocks and exercises token decimals, LTV boundaries, reserve accounting, liquidation payments and rollbacks.

- [Market contract and NatSpec](src/LendingMarket.sol)
- [Foundry test suite](test/LendingMarket.t.sol)

## Prototype scope

This repository is an educational prototype. Debt tracks principal, suppliers can deposit liquidity, and supplier withdrawals and interest accrual are outside the current implementation. A liquidation can exhaust collateral and leave uncovered debt recorded against the borrower. Oracle freshness and feed validation beyond a nonzero quote belong in the oracle adapter. The token model assumes standard ERC-20 transfers with exact amounts and stable balances between transfers.
