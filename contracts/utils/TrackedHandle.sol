// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

/**
 * @dev The engine behind the `Tracked*` encrypted types (see {TrackedEuint64}) — use those rather
 * than this library directly. It works on raw `bytes32` handles so every width can share it.
 *
 * It tracks which past ciphertext handles of a changing encrypted value are still safe to accept
 * an off-chain attestation against.
 *
 * THE PROBLEM. An attestation such as `50 <= value` is a signature over the value's ciphertext
 * HANDLE, and every update produces a new handle — even adding an encrypted zero. A contract that
 * only accepted proofs against the CURRENT handle would have them invalidated by any update at
 * all, including ones made by other people.
 *
 * THE IDEA. A value only moves one way between two moves the other way:
 *
 *   - between two DECREASES it can only go up, so every handle it has had since its last decrease
 *     is a LOWER bound on what it is now;
 *   - between two INCREASES it can only go down, so every handle it has had since its last
 *     increase is an UPPER bound on what it is now.
 *
 * So each value carries two counters — how many times it has decreased, and how many times it has
 * increased — and every new handle is stamped with both. A handle is still a lower bound while its
 * decrease-stamp matches the counter, and still an upper bound while its increase-stamp does.
 *
 * WHICH BOUND A PROOF NEEDS (see {Bound}):
 *
 *   to rely on `x <= value` or `x < value`   →  the handle must be a LOWER bound
 *   to rely on `x >= value` or `x > value`   →  the handle must be an UPPER bound
 *   to rely on `x == value`                  →  the handle must be EXACT (both at once)
 *   `x != value` is not preserved by either bound; accept it against an EXACT handle only.
 *
 * WHICH BOUND IS ROBUST depends on who can move the value, not on this library. Anyone can raise a
 * token balance (by sending to it) but only its owner can lower it, so LOWER-bound proofs about a
 * balance cannot be invalidated by third parties, while UPPER-bound proofs can — and must be,
 * since an incoming encrypted amount may really be large. A debt position is the mirror image:
 * anyone can repay it, only the borrower can grow it, so its UPPER-bound proofs are the robust ones.
 *
 * Counters only ever move FORWARD. There is deliberately no way to rewind one: stamps hold the
 * counter value, so reusing a value would bring every handle stamped with it back to life.
 */
library TrackedHandle {
    /// @dev What a recorded handle is known to be, relative to the value's current plaintext.
    enum Bound {
        Lower, // handle's value <= current value
        Upper, // handle's value >= current value
        Exact // handle's value == current value
    }

    /// @dev One storage slot per recorded handle: the counters as they stood when it was recorded.
    struct Stamp {
        uint64 decreases;
        uint64 increases;
        bool recorded;
    }

    /// @dev The tracking state of ONE encrypted value. Two slots, plus one per recorded handle.
    /// Stamps live inside the value's own struct, so two values that happen to share a handle
    /// (CoFHE handles are content-addressed) can never overwrite each other's record.
    struct State {
        uint64 decreases;
        uint64 increases;
        mapping(bytes32 handle => Stamp) _stamps;
    }

    /// @dev {noteUndo} was called with no change to undo, or the value has changed since.
    error TrackedNothingToUndo();

    /// @dev The value INCREASED from `oldHandle` to `newHandle`. Every earlier handle stops being
    /// an upper bound. Lower bounds are untouched.
    function noteIncrease(State storage self, bytes32 oldHandle, bytes32 newHandle) internal {
        self.increases++;
        _record(self, newHandle);
        _setLastChange(self, oldHandle, newHandle);
    }

    /// @dev The value DECREASED from `oldHandle` to `newHandle`. Every earlier handle stops being
    /// a lower bound. Upper bounds are untouched.
    function noteDecrease(State storage self, bytes32 oldHandle, bytes32 newHandle) internal {
        self.decreases++;
        _record(self, newHandle);
        _setLastChange(self, oldHandle, newHandle);
    }

    /// @dev The value changed from `oldHandle` to `newHandle` in an unknown direction. Every
    /// earlier handle stops being a bound of either kind.
    function noteReplace(State storage self, bytes32 oldHandle, bytes32 newHandle) internal {
        self.decreases++;
        self.increases++;
        _record(self, newHandle);
        _setLastChange(self, oldHandle, newHandle);
    }

    /**
     * @dev The most recent change to this value in the CURRENT TRANSACTION, as the handle it
     * started from and the handle it produced (both zero if there is none). Kept in transient
     * storage, so it costs ~200 gas per change and is gone when the transaction ends.
     *
     * This is what makes a conditional undo checkable — see {noteUndo}.
     */
    function lastChange(State storage self) internal view returns (bytes32 oldHandle, bytes32 newHandle) {
        bytes32 slot = _lastChangeSlot(self);
        assembly {
            oldHandle := tload(slot)
            newHandle := tload(add(slot, 1))
        }
    }

    /**
     * @dev The last change was CONDITIONALLY UNDONE: the value is now `undoneHandle`, which the
     * caller built as `select(condition, oldHandle, newHandle)` over the two handles returned by
     * {lastChange} — so it decrypts to one of those two values and nothing else.
     *
     * `currentHandle` is what the value held just before the undo. It must still be the handle
     * that last change produced; otherwise something else has happened since and this reverts.
     *
     * No counter moves, which is the point: whichever bounds the original change left standing
     * are still standing afterwards.
     *
     *   - Undoing an INCREASE: the value ends at or above where it was before the increase, and
     *     every surviving lower bound was already at or below that.
     *   - Undoing a DECREASE: the mirror image, for upper bounds.
     *
     * The one handle that can now be wrong is the intermediate one (it would overstate the value
     * after an undone increase, understate it after an undone decrease), so it is forgotten.
     * A change can be undone once.
     */
    function noteUndo(State storage self, bytes32 currentHandle, bytes32 undoneHandle) internal {
        (, bytes32 produced) = lastChange(self);
        if (produced == bytes32(0) || produced != currentHandle) revert TrackedNothingToUndo();

        delete self._stamps[produced];
        _record(self, undoneHandle);
        _setLastChange(self, bytes32(0), bytes32(0));
    }

    /// @dev Stamps `handle` with the CURRENT counters.
    function _record(State storage self, bytes32 handle) private {
        self._stamps[handle] = Stamp({ decreases: self.decreases, increases: self.increases, recorded: true });
    }

    function _setLastChange(State storage self, bytes32 oldHandle, bytes32 newHandle) private {
        bytes32 slot = _lastChangeSlot(self);
        assembly {
            tstore(slot, oldHandle)
            tstore(add(slot, 1), newHandle)
        }
    }

    /// @dev A transient slot unique to this value: derived from where its {State} lives in storage.
    function _lastChangeSlot(State storage self) private pure returns (bytes32 slot) {
        assembly {
            mstore(0x00, self.slot)
            mstore(0x20, 0x547261636b656448616e646c652e6c6173744368616e6765) // "TrackedHandle.lastChange"
            slot := keccak256(0x00, 0x40)
        }
    }

    /// @dev Whether `handle` is currently known to be `bound` for this value.
    function holds(State storage self, bytes32 handle, Bound bound) internal view returns (bool) {
        Stamp memory s = self._stamps[handle];
        if (!s.recorded || handle == bytes32(0)) return false;

        bool lower = s.decreases == self.decreases;
        bool upper = s.increases == self.increases;

        if (bound == Bound.Lower) return lower;
        if (bound == Bound.Upper) return upper;
        return lower && upper;
    }
}
