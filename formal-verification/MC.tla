---------------------------------- MODULE MC -----------------------------
(***************************************************************************)
(* Model-check configuration for IAMDeletion.tla at a bounded scope.       *)
(*                                                                          *)
(* Scope:                                                                   *)
(*   Orgs    = {o1, o2, o3}      3 organizations                           *)
(*   Assets  = {a1, a2}          2 assets                                  *)
(*   Quorum  = 2                 2-of-3 majority (matches the 3-org        *)
(*                                testbed's OutOf(2,...) signature policy) *)
(*                                                                          *)
(* This gives a reachable state space bounded by:                          *)
(*   |state spaces| <= 4^|Assets| * 2^(|Assets|*|Orgs|) * 2^(|Assets|*3)   *)
(*   = 16 * 64 * 64 = 65536 combinations (upper bound; many unreachable)   *)
(***************************************************************************)

EXTENDS IAMDeletion

CONSTANTS o1, o2, o3, a1, a2

Orgs_MC   == {o1, o2, o3}
Assets_MC == {a1, a2}
Quorum_MC == 2

=============================================================================
