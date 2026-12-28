# Additional Foundry coverage

These tests extend the existing unit, deployment-rehearsal and single-pool invariant suites. Application contracts, scripts, dependencies and project configuration are unchanged.

## Properties and their evidence

| Review pass | Property | Coverage |
| --- | --- | --- |
| Conservation | Every issued reserve token is held by a tracked user, pool or local recipient. Each pool's token balances equal recorded reserves plus uncollected recipient fees and explicitly tracked donations. | `DadPoolSequenceInvariant.t.sol`, `MultiPoolHandler.assertState` |
| Conservation | LP supply equals all circulating receipts plus the 1,000-unit lock. Summed proportional claims cannot exceed either reserve. Rounding over four users and the lock leaves less than five raw units unallocated by individual floor calculations. | Both stateful suites |
| State transitions | LP supply changes only on deposits and redemptions. Swaps, donations, skims and LP transfers preserve it. Failed calls leave balances, allowances, reserves and shares unchanged. | `DadPoolAtomicity.t.sol`, both stateful suites |
| State transitions | Failed registration preserves the creator's counter and the next predicted pool address. Other creators' entries remain intact. | `DadPoolAuthorization.t.sol` |
| Round trips and rounding | Repeated deposit/redeem cycles cannot enrich the actor; each subsequent-deposit cycle loses at most one raw unit of each token. Reversing a swap cannot increase the actor's initial input balance, including when the trader receives and collects the local fee. | `DadPoolRounding.t.sol`, `MultiPoolHandler.roundTrip` |
| Round trips and rounding | First-mint supply satisfies `S² <= A*B < (S+1)²`. Later deposit payments are the smallest integers backing the shares minted, and at least one maximum cannot purchase another share. | Full uint112 first-mint fuzzing, deposit fuzzing and handler inequalities |
| Adversarial inputs | Missing allowances, exhausted balances, invalid LP destinations, revoked delegation, expired calls, zero inputs and amounts above bounds revert. Neither the lock nor someone else's receipts can be redeemed through approval alone. | `DadPoolAtomicity.t.sol`, `DadPoolAuthorization.t.sol`, `DadPoolRounding.t.sol` |
| Adversarial settlement | Reverting transfers, a full-width invalid boolean, empty returns without movement, excess credits and sender refunds cannot leave partial settlement. Failures on the second leg also undo first-leg transfers, fee accrual, share issuance or burns. LP exits and fee payouts require an exact pool debit but not an exact credit. | `HostileAsset.sol`, `DadPoolAtomicity.t.sol` |
| AMM properties | `k` never decreases across a successful swap. The output is maximal subject to the fee-adjusted product, and strictly below the output reserve. LP backing satisfies `S² <= k`. | Both stateful suites and `DadPoolRounding.t.sol` |
| Privileges | The deployed bytecode of the pool and the factory dispatches exactly the reviewed functions, and nothing else answers. Every pool function treats the deployer, creator, recipient and factory like an unrelated account: the same calls succeed, and none moves LP value, supply or terms. | `DadPoolPrivileges.t.sol` |
| Isolation | Pools with shared assets but distinct fees and recipients retain independent accounting and immutable metadata; the factory collects no reserve tokens or receipts. | Three-pool sequence suite; existing factory authority tests |
| Wallet gas | Registration and every reserve-moving operation return and emit identically at the minimum successful gas limit and with gas to spare. | `DadPoolWalletGas.t.sol`, supplied `helpers/WalletGas.sol` |

The properties follow the requested exact-transfer model, constant-product constraint and ERC-20 receipt accounting. Arithmetic checks use conservation, inequalities and round trips alongside fixed examples; the added handler does not recompute the pool's square-root, deposit or quote formula as its oracle.

## Stateful campaign

`DadPoolSequenceInvariantTest` runs 256 sequences of 96 actions. It starts with three empty pools, fees of 0, 1 and 100 bps, and four funded users. The two fee-paying pools have distinct recipients. All assets are minted once in setup; the handler never mints assets, edits storage, or replenishes balances.

The nine actions mix deposits, partial/full withdrawals, swaps in both directions, direct donations, skims, fee collection, direct/delegated LP transfers, repeated deposit/redeem cycles, and invalid calls. Amounts range from single raw units through entire available balances, with a separate small-input branch. Rejections are asserted with their specific errors; unexpected reverts fail the campaign under the existing configuration. A deterministic test exercises every action, pays both local recipients, empties circulating claims, and adds liquidity again.

After every action, an independent ledger reconciles all three pools and all four wallets. After every sequence, the harness actually redeems every circulating receipt, pays the recipients and skims all donations. Remaining recorded balances back the permanent lock. The original stateful suite separately exercises a seeded 30-bps pool with large amounts.

## Wallet gas and failure report

`helpers/WalletGas.sol` is copied in full from the supplied reference. Its snapshot-based search compares returned bytes and emitted events without leaving the probed transaction's effects behind. Coverage includes first/subsequent deposits, both swap directions, enabled/disabled local fees, fee collection, partial/full withdrawals, two-asset skimming and a reserve that returns no value.

One malformed-return case was reported separately with the first submission of this suite: the bundled SafeERC20 can accept a single zero byte by retaining a previous `true` in its scratch memory. A self-contained proof was run and failed for that exact reason. The report includes the proof source; the passing suite does not assert that accepting this malformed response is correct. Exact balance-delta checks still protect settlement in that reproduction.

## Reproducibility and scope

```sh
forge build
FOUNDRY_FUZZ_SEED=0x91cdec843a77db9dd9b2cba82496ecc293f968abbbf5d0f7375111e4ed1d682c forge test
```

The arithmetic fuzz suite specifies 1,000 runs inline. Invariant run count and depth are also set inline; the project configuration is unchanged. All tests use ordinary files already present in the repository and run offline. `test/scratch/` contains only disposable local build/check artifacts and is excluded from delivery.

This is local behavioral coverage. The existing Sepolia script is rehearsed by its tests; live deployment and explorer verification require the deployment service. Stateful solvency assumes honest, fixed-balance reserve tokens; hostile settlement behavior is covered in isolated rejection tests. The permanent liquidity lock and its backing are intentional, while unaccounted reserve-token surplus remains recoverable through `skimSurplus`.
