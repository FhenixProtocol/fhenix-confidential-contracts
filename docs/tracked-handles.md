# Tracked handles: making attestations survive balance changes

Status: prototype on `feat/attested-unshield-epochs`. Compiles and the existing suite passes. The
attestation check is a stub, and nothing here has dedicated tests yet.

## What this is for

We want to use CoFHE attestations (the `/attest lhs op rhs` API sketched in
[cofhesdk#33](https://github.com/FhenixProtocol/cofhesdk/pull/33)) inside contracts. The first use
is a single-transaction unshield:

1. Off-chain, the user asks CoFHE to attest `plaintext(50) <= enc_balance`.
2. On-chain, `unshieldWithProof` verifies the signature, burns 50 and pays out 50 in the same
   transaction. No pending claim, no decryption round-trip.

## The problem

An attestation is a signature over ciphertext **handles**. Every balance update produces a new
handle, including receiving an encrypted zero. If a contract only accepts a proof against the
account's current balance handle, then:

- anyone can invalidate a pending proof by sending the account a zero-value transfer, and
- an account that receives payments regularly loses the race with no attacker at all.

## The idea

A value only moves one way between two moves the other way.

- Between two **decreases** it can only go up. Every handle it has held since its last decrease is
  a **lower bound** on what it is now.
- Between two **increases** it can only go down. Every handle it has held since its last increase
  is an **upper bound** on what it is now.

So `amount <= oldHandle` implies `amount <= currentBalance`, as long as `oldHandle` is from after
the last decrease. The contract can accept a proof against any such handle, not only the current
one.

Each tracked value keeps two counters (number of decreases, number of increases) and stamps every
new handle with both. A handle is still a lower bound while its decrease stamp matches the counter,
and still an upper bound while its increase stamp does.

Example for one account's balance:

| Event | Balance | Handles usable for `x <= balance` |
| --- | --- | --- |
| Receives 100 | 100 | H1 |
| Receives 20 | 120 | H1, H2 |
| Stranger sends 0 | 120 | H1, H2, H3 |
| Spends 30 | 90 | H4 only |

A proof against H2 survives the stranger's transfer. The spend invalidates H1 to H3, which is also
what stops a proof being replayed: using it lowers the balance.

Which proofs need which bound:

| To rely on | The handle must be |
| --- | --- |
| `x <= value`, `x < value` | a lower bound |
| `x >= value`, `x > value` | an upper bound |
| `x == value`, `x != value` | exact (both at once) |

Which bound is robust depends on who can move the value. Anyone can raise a token balance, only the
owner can lower it, so lower-bound proofs about a balance can't be invalidated by third parties.
A debt position is the mirror image.

## What is on the branch

| File | Role |
| --- | --- |
| `contracts/utils/TrackedEuint64.sol` | The datatype developers use in place of a stored `euint64`. |
| `contracts/utils/TrackedHandle.sol` | The width-independent engine: counters, stamps, bound checks. |
| `contracts/FHERC20/FHERC20Core.sol` | Balances are now `mapping(address => TrackedEuint64)`. |
| `contracts/FHERC20/extensions/FHERC20ERC20WrapperCore.sol` | `unshieldWithProof`, with the attestation check stubbed. |

### The type

```solidity
mapping(address => TrackedEuint64) balances;

balances[to].tryIncrease(amount);
balances[from].tryDecrease(amount);
balances[from].isLowerBound(provenHandle);
euint64 current = balances[from].value;
```

| Method | Effect on bounds |
| --- | --- |
| `tryIncrease(delta)` | Checked add. Lower bounds kept, upper bounds dropped. |
| `increaseUnchecked(delta)` | Plain add, for callers that already rule out overflow. |
| `tryDecrease(delta)` | Saturating subtract. Upper bounds kept, lower bounds dropped. |
| `set(newValue)` | Unknown direction. Both dropped. |
| `undoIf(condition)` | Conditionally reverts the last change without dropping the bounds it kept. |
| `isLowerBound` / `isUpperBound` / `isExact` | Which proofs a handle supports. |

Making it a type means the bookkeeping can't be skipped or pointed the wrong way: the operation
called is the direction.

### `undoIf`

A contract can't branch on an encrypted answer, so it acts first and takes the action back
afterwards. Transfer-and-call does this: credit the recipient, ask whether it accepts, take the
credit back if not.

If that take-back were an ordinary decrease it would drop the recipient's lower bounds, and since
it runs on every transfer-and-call, anyone could invalidate anyone's proofs that way. `undoIf`
instead sets the value to `select(condition, beforeLastChange, current)` and forgets only the
intermediate handle. It is self-checking: the last change is noted in transient storage, and the
call reverts if the value has changed since.

### The token

`FHERC20Core` exposes `isBalanceLowerBound`, `isBalanceUpperBound`, `isBalanceExact` and
`balanceChangeCounts`. The wrapper adds:

```solidity
function unshieldWithProof(
    address from,
    address to,
    uint64 amount,
    euint64 provenBalance,   // any lower-bound handle of `from`'s balance
    bytes calldata proof     // attestation of plaintext(amount) <= provenBalance
) external;
```

`_checkLteAttestation` is a stub that always reverts, so the function is unusable until a real
verifier exists.

## What we need from CoFHE

1. **A production attester and an on-chain verify function.** `cofhe-contracts` 1.0.0 has neither;
   PR #33 was mock-only.
2. **A digest with operand type tags and a chain id.** In the mock, the digest is
   `keccak256(lhs, rhs, functionId)`, so a plaintext and a handle are interchangeable. Attesting
   `amountHandle <= plaintext(uint256(balanceHandle))` is trivially true and verifies on-chain as
   `amountHandle <= balanceHandle`.
3. **ACL enforcement on every encrypted operand** at attest time. Otherwise the API is an oracle
   for binary-searching anyone's balance.
4. **Attestations against handles that are no longer current.** This design depends on CoFHE being
   able to evaluate a comparison against an older handle the account still has ACL access to. Is
   that guaranteed, and for how long are ciphertexts retained?
5. **Key custody equal to the decrypt-result signer.** In `unshieldWithProof` the attestation is
   the only solvency check on the payout. The burn still saturates, but the payout is plaintext and
   already decided, so a forged attestation pays out against a zero burn.

## Open questions

- **Where should this live?** Every consumer of attestations hits the stale-handle problem, so
  `TrackedHandle` and the `Tracked*` types probably belong in `cofhe-contracts`.
- **Other widths.** Only `TrackedEuint64` exists. The engine is shared; each width needs a thin
  typed wrapper.
- **Wrap-around.** The bounds argument assumes an increase never overflows. `FHERC20Core` is safe
  because total supply is overflow-checked on mint. The dual-ledger `ERC20ConfidentialLib` path does
  an unchecked add and is not yet converted.

## Known limitations

- **Gas is unmeasured.** Each balance change adds one stamp slot and one counter-slot write, so
  roughly 50k to 55k gas per transfer by estimate.
- **Upgrades.** Retyping `mapping(address => euint64)` to `mapping(address => TrackedEuint64)`
  keeps each handle in its original slot by Solidity's layout rules, but there is no upgrade test,
  and upgrade tooling may need an explicit override. Existing balances have no recorded handles
  until their first change.
- **Refunds bypass `_update`.** The transfer-and-call refund now moves balances directly, so a host
  that overrides `_update` does not observe it.
- **Not converted:** the native wrapper and the dual-ledger (`ERC20Confidential*`) family.
