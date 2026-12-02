// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { FHE, ebool, euint64 } from "@fhenixprotocol/cofhe-contracts/FHE.sol";
import { FHESafeMath } from "./FHESafeMath.sol";
import { TrackedHandle } from "./TrackedHandle.sol";

/**
 * @dev An encrypted `uint64` in storage that remembers which of its past handles an off-chain
 * attestation may still be made against. Use it in place of a bare `euint64` for any value you
 * want provable statements about — `amount <= balance`, `debt <= limit` — without those proofs
 * breaking every time the value is touched. {TrackedHandle} explains why that works.
 *
 *     mapping(address => TrackedEuint64) balances;
 *
 *     balances[to].tryIncrease(amount);
 *     balances[from].tryDecrease(amount);
 *     balances[from].isLowerBound(provenHandle);   // may `x <= balance` be proven against it?
 *     euint64 current = balances[from].value;
 *
 * The point of making this a type is that the tracking cannot be forgotten or pointed the wrong
 * way: the operation you call IS the direction. Always change the value through the functions
 * below — writing `.value` directly leaves the tracking describing a value that no longer exists.
 *
 * STORAGE ONLY. The struct contains a mapping, so it cannot be copied to memory, passed by value,
 * or returned; read the handle with `.value`.
 *
 * LAYOUT. `value` is the first slot, so an existing `euint64` slot (or `mapping(... => euint64)`
 * entry) can be retyped to `TrackedEuint64` in an upgrade, provided the two slots after it are
 * unused — always true for a mapping entry. A value carried over this way has no recorded handles
 * until its first change.
 *
 * ACL is the caller's job, exactly as with a bare `euint64`: these functions are `internal`, so
 * the FHE operations run as the calling contract, and the caller grants access on the handles
 * they return.
 */
struct TrackedEuint64 {
    euint64 value;
    TrackedHandle.State _state;
}

using TrackedEuint64Lib for TrackedEuint64 global;

library TrackedEuint64Lib {
    using TrackedHandle for TrackedHandle.State;

    // =========================================================================
    //  Changing the value
    // =========================================================================

    /// @dev Adds `delta`, unless that would overflow, in which case the value is left as it was
    /// and `success` is an encrypted `false`. Either way the result is >= the old value, so every
    /// existing lower bound survives; upper bounds are dropped.
    function tryIncrease(TrackedEuint64 storage self, euint64 delta) internal returns (ebool success, euint64 updated) {
        euint64 old = self.value;
        (success, updated) = FHESafeMath.tryIncrease(old, delta);
        self.value = updated;
        self._state.noteIncrease(FHE.unwrap(old), FHE.unwrap(updated));
    }

    /// @dev Adds `delta` with a plain wrapping `FHE.add` — two FHE operations cheaper than
    /// {tryIncrease}. ONLY for callers that already guarantee the sum cannot overflow (e.g. the
    /// value is a share of a total that is itself overflow-checked). A wrapped add is really a
    /// decrease: it would leave every recorded lower bound standing above the true value, and
    /// proofs against them would be forgeable.
    function increaseUnchecked(TrackedEuint64 storage self, euint64 delta) internal returns (euint64 updated) {
        euint64 old = self.value;
        updated = FHE.add(old, delta);
        self.value = updated;
        self._state.noteIncrease(FHE.unwrap(old), FHE.unwrap(updated));
    }

    /// @dev Subtracts `delta`, unless the value is smaller than `delta`, in which case the value
    /// is left as it was and `success` is an encrypted `false`. Either way the result is <= the
    /// old value, so every existing upper bound survives; lower bounds are dropped.
    function tryDecrease(TrackedEuint64 storage self, euint64 delta) internal returns (ebool success, euint64 updated) {
        euint64 old = self.value;
        (success, updated) = FHESafeMath.tryDecrease(old, delta);
        self.value = updated;
        self._state.noteDecrease(FHE.unwrap(old), FHE.unwrap(updated));
    }

    /// @dev Overwrites the value with something whose relation to the old value is unknown (a
    /// reset, a `select` between unrelated values, ...). No earlier handle
    /// remains a bound of either kind.
    function set(TrackedEuint64 storage self, euint64 newValue) internal {
        euint64 old = self.value;
        self.value = newValue;
        self._state.noteReplace(FHE.unwrap(old), FHE.unwrap(newValue));
    }

    /**
     * @dev Conditionally undoes the LAST change made to this value in the current transaction:
     * if `condition` is true the value goes back to what it was before that change, otherwise it
     * stays as it is. Works after any of the functions above. A change can be undone once.
     *
     * For the FHE pattern where a contract cannot branch on an encrypted answer, so it acts first
     * and takes the action back afterwards:
     *
     *     balances[to].tryIncrease(amount);          // credit the recipient
     *     ebool accepted = askRecipient(...);
     *     balances[to].undoIf(FHE.not(accepted));    // take it back if declined
     *
     * Unlike a second `tryDecrease`, this does NOT drop the bounds the original change kept.
     * Undoing an increase leaves the lower bounds standing; undoing a decrease leaves the upper
     * bounds standing. In the example, that is what stops a stranger invalidating the recipient's
     * `x <= balance` proofs just by sending it a transfer it then declines (or accepts).
     *
     * Nothing here rests on a promise from the caller. The result is a `select` between the two
     * handles of that last change, so it cannot undo more than the change did; and it reverts
     * with {TrackedHandle-TrackedNothingToUndo} if there is no change from this transaction to
     * undo, or if the value has been changed again since.
     */
    function undoIf(TrackedEuint64 storage self, ebool condition) internal returns (euint64 updated) {
        (bytes32 beforeChange, ) = self._state.lastChange();
        euint64 current = self.value;

        updated = FHE.select(condition, euint64.wrap(beforeChange), current);
        self.value = updated;
        self._state.noteUndo(FHE.unwrap(current), FHE.unwrap(updated));
    }

    // =========================================================================
    //  What may be proven against which handle
    // =========================================================================

    /// @dev Whether `handle` is a value this has held since its last DECREASE — something the
    /// current value is at least. Proofs of `x <= value` / `x < value` may be made against it.
    function isLowerBound(TrackedEuint64 storage self, euint64 handle) internal view returns (bool) {
        return self._state.holds(FHE.unwrap(handle), TrackedHandle.Bound.Lower);
    }

    /// @dev Whether `handle` is a value this has held since its last INCREASE — something the
    /// current value is at most. Proofs of `x >= value` / `x > value` may be made against it.
    function isUpperBound(TrackedEuint64 storage self, euint64 handle) internal view returns (bool) {
        return self._state.holds(FHE.unwrap(handle), TrackedHandle.Bound.Upper);
    }

    /// @dev Whether `handle` is known to equal the current value. Proofs of `x == value` /
    /// `x != value` may be made against it.
    function isExact(TrackedEuint64 storage self, euint64 handle) internal view returns (bool) {
        return self._state.holds(FHE.unwrap(handle), TrackedHandle.Bound.Exact);
    }

    /// @dev How many times the value has decreased and increased.
    function changeCounts(TrackedEuint64 storage self) internal view returns (uint64 decreases, uint64 increases) {
        return (self._state.decreases, self._state.increases);
    }
}
