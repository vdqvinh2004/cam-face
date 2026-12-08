#!/usr/bin/env python3
"""Test-only model of the gap between checking a recipient and its receipt.

There is no secret, native adapter, event posting, credential read, or OS state.
"""
from __future__ import annotations

from dataclasses import dataclass, replace


@dataclass(frozen=True)
class FixtureState:
    target: tuple[int, int, int, int] | None  # invented account, session, lock episode, field
    authorized: bool = True
    tick: int = 0


EXPECTED = (1, 2, 3, 4)
READY = FixtureState(EXPECTED)
EXPIRY = 15  # arbitrary model ticks, not an OS deadline


def eligible(state):
    return state.target == EXPECTED and state.authorized and 0 <= state.tick < EXPIRY


def model_receipt(at_check, at_receipt, *, receiver_validates):
    """Return (queued, accepted) for one symbolic item; acceptance is not secrecy."""
    if not eligible(at_check):
        return False, False
    # The second state is independent: dispatch returning gives no control over it.
    return True, eligible(at_receipt) if receiver_validates else True


class FallbackFixture:
    """One invented episode; qualification is a fixture input, never OS evidence."""

    def __init__(self):
        self.consumed = False

    def candidate(self, state, qualified, simulate_read):
        if self.consumed:
            return 'consumed'
        # Consume before the preflight or callback; a late or reentrant match cannot retry.
        self.consumed = True
        if not qualified or not eligible(state):
            return 'preflight_refused'
        return simulate_read()


def main():
    cases = (
        # label, precheck, receipt, sender-only outcome, receiver-checked outcome
        ('stable control', READY, READY, (True, True), (True, True)),
        ('wrong before enqueue', replace(READY, target=(1, 2, 3, 9)), READY, (False, False), (False, False)),
        ('field changed', READY, replace(READY, target=(1, 2, 3, 9)), (True, True), (True, False)),
        ('account changed', READY, replace(READY, target=(9, 2, 3, 4)), (True, True), (True, False)),
        ('session changed', READY, replace(READY, target=(1, 9, 3, 4)), (True, True), (True, False)),
        ('relocked same session', READY, replace(READY, target=(1, 2, 9, 4)), (True, True), (True, False)),
        ('target unknown', READY, replace(READY, target=None), (True, True), (True, False)),
        ('authorization revoked', READY, replace(READY, authorized=False), (True, True), (True, False)),
        ('expired at receipt', READY, replace(READY, tick=15), (True, True), (True, False)),
    )
    gaps = 0
    for label, before, after, sender_only, receiver_checked in cases:
        unchecked = model_receipt(before, after, receiver_validates=False)
        checked = model_receipt(before, after, receiver_validates=True)
        if (unchecked, checked) != (sender_only, receiver_checked):
            raise SystemExit(f'DELIVERY MODEL FAILED: {label}')
        gaps += unchecked[1] and not checked[1]
    print(f'DELIVERY MODEL PASS: {len(cases)} invented cases; {gaps} gaps after sender-only validation')
    check_fallback()
    print('No native receiver or macOS unlock tested.')


def check_fallback():
    cases = (
        # label, preflight, receiver, fixture outcome, first result, number of reads across two calls
        ('unqualified receiver', READY, False, 'receipt_observed', 'preflight_refused', 0),
        ('target unknown', replace(READY, target=None), True, 'receipt_observed', 'preflight_refused', 0),
        ('authorization revoked', replace(READY, authorized=False), True, 'receipt_observed', 'preflight_refused', 0),
        ('expired', replace(READY, tick=EXPIRY), True, 'receipt_observed', 'preflight_refused', 0),
        ('receipt observed', READY, True, 'receipt_observed', 'receipt_observed', 1),
        ('delivery rejected', READY, True, 'rejected', 'rejected', 1),
        ('delivery unknown', READY, True, 'unknown', 'unknown', 1),
    )
    for label, state, qualified, outcome, expected, read_count in cases:
        reads = []

        def use_symbolic_read():
            reads.append(True)
            return outcome

        episode = FallbackFixture()
        first = episode.candidate(state, qualified, use_symbolic_read)
        # Even a later valid preflight must not revive the spent candidate.
        second = episode.candidate(READY, True, use_symbolic_read)
        if (first, second, len(reads)) != (expected, 'consumed', read_count):
            raise SystemExit(f'FALLBACK FIXTURE FAILED: {label}')
    episode = FallbackFixture()
    reentered = episode.candidate(READY, True, lambda: episode.candidate(READY, True, lambda: 'unexpected'))
    if reentered != 'consumed':
        raise SystemExit('FALLBACK FIXTURE FAILED: reentrant candidate')
    print(f'FALLBACK FIXTURE PASS: {len(cases) + 1} invented paths; no real credential access')


if __name__ == '__main__':
    main()
