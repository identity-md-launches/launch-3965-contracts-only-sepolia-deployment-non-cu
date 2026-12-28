# D@D Sovereign Liquidity Pools

This contracts-only project targets Sepolia (chain ID **11155111**). The application entry point is [DadPoolFactory](src/DadPoolFactory.sol), deployed with **no constructor arguments and no ETH**. It creates independent [DadPool](src/DadPool.sol) instances. Neither contract has an owner, privileged operator, upgrade path, pause, arbitrary withdrawal, or protocol fee. The factory has no token ledger. Its `symbol()` is `DPFL` and `totalSupply()` is always zero.

The factory holds no reserves. Each pool holds its own token pair and issues only its own ERC-20 liquidity receipts. A receipt holder can redeem directly without the creator, factory, or a Personal Data Server (PDS). There is no platform token or contributor allocation.

## Build and test

The Solidity sources use `^0.8.24`. The default Foundry build pins **0.8.26** to compile the protected deployment harness, which requires that exact version. It targets Cancun, uses 200 optimizer runs, and sets `bytecode_hash = "none"`. Use the default build for launch and verification. The project also compiles with 0.8.24 for source compatibility.

The required OpenZeppelin Contracts 5.4.0 sources and forge-std 1.9.7 are ordinary files under `lib/` with their licenses. With Foundry and the pinned compiler installed, the project needs no package install, RPC, wallet, FFI, or file permissions.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x91cdec843a77db9dd9b2cba82496ecc293f968abbbf5d0f7375111e4ed1d682c forge test
forge fmt --check
```

The tests cover independent registrations, authority checks, LP allowances, exact settlement and rollback, deadlines, slippage, callback attempts, both swap directions, rounding, reserve limits, and both deployment paths. They also cover fee accrual and collection, a recipient that cannot be credited, an LP exit after a reserve token starts withholding from receivers, a hostile opening deposit, and recovery after a reserve balance falls outside the pool. The stateful handler tracks a separate ledger for three users and a fee recipient. It mixes deposits, withdrawals, share transfers, swaps and fee collection, with unexpected reverts treated as failures, and checks on every call that there is never a deficit to write down. After every sequence it redeems all live claims, pays the recipient, and checks that the pool holds exactly the remaining lock's reserves. The default campaign runs 128 sequences of 64 calls and 512 cases per parameterized fuzz test.

## Register a pool

Call `createPool(address tokenA, address tokenB, uint16 swapFeeBps, address feeRecipient, bytes32 dadDidHash, string name, string symbol)`. It returns the new pool address. The factory checks for deployed token code and the pool constructor enforces the static parameters. A direct pool deployment uses just the first five arguments and has no registry entry.

| Input | Meaning |
| --- | --- |
| `tokenA`, `tokenB` | Distinct reserve contracts, kept in the supplied order. All amounts use raw token units. |
| `swapFeeBps` | Creator's choice of 0 through 100 inclusive, in basis points out of 10,000. Immutable. |
| `feeRecipient` | Optional immutable local destination. The zero address explicitly disables payouts. The registry, this pool, and its tokens cannot be recipients through this factory. |
| `dadDidHash` | Nonzero digest. Use Keccak-256 of the UTF-8 bytes of the exact canonical ATProto DID, without a newline. |
| `name`, `symbol` | Nonempty, permanent registry labels available via `poolMetadata(pool)`. Every ERC-20 receipt has the fixed name **D@D Liquidity Share**, symbol **DLP**, and 18 decimals. |

Anyone may create another pool for the same pair or DID. Discover addresses with `PoolCreated`, `allPoolsLength()`, `allPools(index)`, and `isPool(pool)`. CREATE2 uses the salt `keccak256(abi.encode(creator, poolsCreated[creator]))` with the creator's count before registration. One creator's transactions cannot shift another's predicted address. The event also records the creator, DID hash, pair, fee and recipient.

A DID hash commits to a string. Anyone can submit that string's digest. The organization should publish the chain, factory, pool address and parameters through its authenticated channel. Users must check that announcement, the registry and the immutable pool getters. No DID credentials, signing keys, or PDS custody are involved.

## Pool operations

Use the pool address for allowances. **Never transfer reserves to the pool in advance.** Each operation acts on the caller's own funds and pays the caller directly, apart from the configured fee. All deadlines are inclusive Unix timestamps. Set short deadlines, tight maxima and useful minimum outputs. Quotes can change before inclusion.

- `getReserves()` returns the recorded A and B balances. The first LP chooses their ratio and takes the risk of establishing the initial price.
- **Seeding.** Registration and the first deposit are two transactions, and anyone may make the first deposit into any pool. When seeding, pass the exact `shares` from `previewAddLiquidity` on the empty pool as `minShares`. If a stranger set a different opening price first, the deposit then reverts with `Slippage` and nothing is charged. A loose `minShares` on a first deposit accepts whatever price is there. After such a revert, register a fresh pool (registration is permissionless) or trade the dust pool back to the intended price before depositing.
- `previewAddLiquidity(maxA, maxB)` returns `(amountA, amountB, shares)`. Approve the required amounts. `addLiquidity(maxA, maxB, minShares, deadline)` returns the same tuple at execution. It pulls only the amounts needed. Unused approval can be revoked.
- At the first deposit, total supply becomes `floor(sqrt(amountA * amountB))`, which must exceed 1,000. Exactly **1,000 raw LP units** go to the permanent lock at `address(0xdead)`. The depositor gets the remainder. The contract prevents moving or redeeming locked shares.
- For supply `S` and reserves `x,y`, further deposits mint `m = min(floor(maxA*S/x), floor(maxB*S/y))` shares. The pool charges `ceil(m*x/S)` and `ceil(m*y/S)`. Zero-share deposits revert.
- `removeLiquidity(shares, minA, minB, deadline)` burns the caller's shares and returns `(floor(shares*x/S), floor(shares*y/S))`, the amounts the pool sent. Small claims in a very asymmetric pool can round to zero on one side. Set both minima according to the acceptable outcome. The minima are checked against the computed amounts and again against what the caller's balance actually gained. An exit needs only the pool's own debit to be exact, so it stays available if a reserve token later starts withholding part of what receivers are sent. The LP then receives the net amount and should lower the minimum for that asset accordingly.
- `quoteOut(tokenIn, amountIn)` quotes a trade in either direction. `swap(tokenIn, amountIn, minOut, deadline)` returns the output and reverts on zero output. The swap never changes LP supply and makes no transfer to the fee recipient.
- `pendingFees()` returns the whole units of each asset accrued for the fee recipient. `collectFees(token)` pays the full accrued amount of one reserve asset to the immutable `feeRecipient`. Anyone may call it, and nobody else can be paid. It reverts with `ZeroAmount` when nothing is due.
- `syncDeficit()` is the counterpart of `skimSurplus()` for a reserve asset whose balance fell without a pool call. Anyone may call it. It can only lower recorded amounts, and only down to what the pool holds. It reverts with `ZeroAmount` when the pool is fully backed, which is always the case with fixed-balance tokens.

### Pricing and fees

For input reserve `x`, output reserve `y`, input `d`, and fee rate `f`, the quote uses integer arithmetic with one final floor.

```text
adjusted = d * (10_000 - f)
out      = floor(adjusted * y / (10_000 * x + adjusted))
fee      = floor(d * f / 10_000)
carry    = carry[tokenIn] + d * f * 5_000              (scaled by 10^8; 0 without a recipient)
payout   = min(floor(carry / 10^8), fee)
carry[tokenIn] = carry - payout * 10^8
owed[tokenIn] += payout
nextX    = x + d - payout
nextY    = y - out
```

The chosen local split is **50% of the fee** (`RECIPIENT_SHARE_BPS = 5_000`) to the recipient and the remainder to LP reserves. Without a recipient the entire fee compounds. The recipient's half is carried per input token at full precision, so the same volume pays the same share whether it arrives as one swap or as many small ones. A swap never books more than its own whole fee. While a swap's fee is below one raw unit the share waits in the carry, inside the reserves, and is booked by later swaps of that token. Rounding favors the pool. The `Swap` event reports the whole input units retained for LPs and booked for the recipient.

The booked share stays in the pool as `pendingFees()` until `collectFees(token)` sends it to the recipient. It is not part of the reserves, earns nothing, cannot be skimmed and cannot be redirected. Because swaps never transfer to the recipient, a recipient that cannot be credited (blocked by an issuer, or a contract that reverts on receipt) delays only its own payout in that asset. The quote already accounts for the fee. The recipient receives no additional charge or authority.

The floor on output leaves at least `x*y/(x + adjusted/10_000)` in the output reserve. Since `payout <= d*f/10_000`, `nextX >= x + adjusted/10_000`, so the product cannot fall on a swap. The pool checks this before settlement. Each reserve, deposit maximum and gross input-side balance is capped at `2^112 - 1` raw units, keeping even the scaled products in range.

### Backing and rounding

The initial square-root calculation gives `S² <= x*y`. Rounding deposits up and withdrawals down preserves backing per share. For a withdrawal of `s` shares, each remaining reserve is exactly `ceil(oldReserve*(S-s)/S)`. After the last circulating LP exits, the residual reserves back the permanently locked shares, including their fees and rounding. **Zero unaccounted dust** means each asset's pool balance equals its recorded reserve plus `pendingFees()` after every operation, and equals the reserve alone once the recipient has collected. The lock prevents a literal drain to zero.

Unsolicited transfers do not change prices or earn shares. Anyone can call `skimSurplus()` to take only the two reserve assets' excess above recorded reserves and uncollected fees, including before first mint. There is no recovery path for unrelated tokens sent by mistake. Direct transfers of DLP to its issuing pool revert.

The pool commits reserve and LP effects before token transfers under a reentrancy guard. OpenZeppelin SafeERC20 checks return values. Every transfer into the pool must debit the payer and credit the pool by exactly the stated amount, which rejects fee-on-transfer deposits and swap inputs. Every transfer out must debit the pool by exactly the stated amount. Swap outputs and skims must also credit the receiver exactly. LP exits and fee payouts do not require that: the receiver alone bears what its token withholds, bounded for an LP by `minA` and `minB`. A final check requires both reserves and the uncollected fees to remain covered. A failed transfer reverts the entire operation.

Every operation reverts with `ReserveDeficit` while an asset's balance is below what the pool has recorded. This cannot happen with fixed-balance tokens. If a token reduces the pool's balance on its own (negative rebase, slashing, issuer burn), either anyone transfers the missing units to the pool, or anyone calls `syncDeficit()`. The write-down sets the recorded reserve and the uncollected fees of the short asset to the actual balance, shared pro rata, and never raises anything. All LPs then bear the loss through their shares, the price moves accordingly, and exits work again. A reserve written down to zero accepts no further deposits or swaps, and LPs can still withdraw the other asset. The product and the `S² <= x*y` bound are guarantees for swaps and for tokens that keep their balances. A write-down records a loss that already happened.

## Sepolia deployment and verification

The launch service deploys and records the reviewed factory. The smoke pool must be created **through that factory** so the registry and event agree. The two fixed-supply mocks live only in [the Sepolia script](script/DeploySepolia.s.sol). They have no post-deployment mint or admin. Each constructor takes the smoke operator's address and issues 1,000,000 tokens with 18 decimals to it.

| Script entry point | Purpose |
| --- | --- |
| `smokeOn(address factory,address operator,bytes32 dadDidHash,uint16 swapFeeBps)` | Use the confirmed factory after launch. This is the path for the one registered live smoke pool. |
| `run(address operator,bytes32 dadDidHash,uint16 swapFeeBps)` | Rehearse the full sequence with a newly deployed factory in isolation. |

Use the authorized testnet operator's public address, the organization's public DID, and the operator-selected smoke fee within the cap. The script rejects other chains. It deploys MockReserveA (MRA) and MockReserveB (MRB), registers the pair with local payouts disabled, checks the empty pool, supplies 10,000 of each, swaps 100 MRA at the quoted minimum and redeems half the operator's minted shares. It uses exact approvals and a one-hour deadline. The operator retains the remaining shares for follow-up tests.

The service can simulate the post-launch sequence with its own public inputs. The following command omits broadcasting.

```sh
DID_HASH=$(cast keccak "$DID")
forge script script/DeploySepolia.s.sol:DeploySepolia --rpc-url "$SEPOLIA_RPC" \
  --sig 'smokeOn(address,address,bytes32,uint16)' "$FACTORY" "$OPERATOR" "$DID_HASH" "$FEE_BPS"
```

Only the authorized deployment service should sign and broadcast the reviewed transactions. Use one operator sequence at a time. These are separate transactions. If interrupted, inspect mined receipts, the registration and remaining allowances before resuming. Recheck the actual token addresses and pool state after confirmation. A rehearsal does not produce live addresses.

For explorer verification use the same release sources and build settings. Obtain `FACTORY`, `MRA`, `MRB` and `POOL` from confirmed launch and transaction records. Check that `POOL` is the address in the factory's `PoolCreated` event. Use the actual operator and creation arguments. The smoke recipient must read back as the disabled address. Submit the child pool explicitly, even if the top-level creations have already been verified.

```sh
forge verify-contract --chain 11155111 --watch "$FACTORY" src/DadPoolFactory.sol:DadPoolFactory
MOCK_ARGS=$(cast abi-encode 'f(address)' "$OPERATOR")
forge verify-contract --chain 11155111 --watch --constructor-args "$MOCK_ARGS" \
  "$MRA" script/DeploySepolia.s.sol:MockReserveA
forge verify-contract --chain 11155111 --watch --constructor-args "$MOCK_ARGS" \
  "$MRB" script/DeploySepolia.s.sol:MockReserveB
RECIPIENT=$(cast call --rpc-url "$SEPOLIA_RPC" "$POOL" 'feeRecipient()(address)')
POOL_ARGS=$(cast abi-encode 'f(address,address,uint16,address,bytes32)' \
  "$MRA" "$MRB" "$FEE_BPS" "$RECIPIENT" "$DID_HASH")
forge verify-contract --chain 11155111 --watch --constructor-args "$POOL_ARGS" \
  "$POOL" src/DadPool.sol:DadPool
```

## After launch

- The service should publish the confirmed addresses, transaction hashes and explorer results. Check both million-token supplies, zero remaining smoke allowances, recorded versus actual reserves, locked DLP, and the operator's remaining LP balance.
- Each D@D chooses and checks its assets, DID, fee and recipient **before creation**. There are no configuration setters. Changing terms requires a fresh pool and voluntary LP migration.
- Seed each pool with the exact previewed `minShares`, as described under Pool operations.
- The fee recipient, or anyone on its behalf, calls `collectFees(token)` for each asset whenever it wants its accrued share. Nothing expires. The recipient address must be able to receive both reserve tokens.
- Use honest, fixed-balance ERC-20 reserves. Rebasing, transfer taxes, dishonest balance reporting, issuer freezes and blocklists can break settlement. A token that taxes transfers is refused as a deposit and as a swap input, and its swap outputs revert, while LP exits continue at the net amount. A token that blocks the pool itself freezes that asset for as long as the block lasts. A balance that rises on its own is open to `skimSurplus()` and one that falls is written down by `syncDeficit()`, so a rebasing reserve loses value for its LPs. Review each token separately.
- A pool quote is a manipulable spot price. LPs bear price, inventory and token risks. Independent review is required before entrusting real funds. Local tests do not establish an audit or live explorer verification.
