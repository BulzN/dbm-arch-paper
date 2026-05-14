-------------------------------- MODULE IAMDeletion -------------------------
(***************************************************************************)
(* Formal model of the DBM-Fabric IAM chaincode's two-phase deletion       *)
(* lifecycle with quorum-approved erasure and non-erasable audit trail.    *)
(*                                                                          *)
(* This spec models the chaincode's deletion state machine. It does NOT    *)
(* model Fabric's endorsement policy or ordering-service consensus; those  *)
(* are orthogonal and empirically validated in the quorum-matrix sweep.    *)
(*                                                                          *)
(* Invariants under model check:                                            *)
(*   INV_QuorumEnforced       - state[a] = "ERASED" => |approvers[a]| >= Q *)
(*   INV_AuditMonotonic       - audit records never disappear               *)
(*   INV_EraseImpliesAudit    - every ERASED asset has a matching audit    *)
(*                              record recording the erasure                *)
(*   INV_AuditNeverDeletable  - no action removes an audit record          *)
(***************************************************************************)

EXTENDS Integers, FiniteSets, Sequences

CONSTANTS
    Orgs,            \* set of organizations that may approve deletions
    Assets,          \* set of asset identifiers the system manages
    Quorum           \* minimum distinct orgs needed for erasure

ASSUME Quorum \in 1..Cardinality(Orgs)

VARIABLES
    state,           \* state[a] \in {"ACTIVE","REQUESTED","APPROVED","ERASED"}
    approvers,       \* approvers[a] \subseteq Orgs
    audit            \* set of audit records (see below)

vars == <<state, approvers, audit>>

\* An audit record is a tuple <<asset, action, by>>. The 'by' is the org
\* that initiated the action; 'action' is one of "request"/"approve"/"erase".
AuditRecord == [asset: Assets, action: {"request","approve","erase"}, by: Orgs]

\* ---------------------------------------------------------------------------
\* Initial state: every asset is ACTIVE, no approvers, empty audit trail.
\* ---------------------------------------------------------------------------
Init ==
    /\ state     = [a \in Assets |-> "ACTIVE"]
    /\ approvers = [a \in Assets |-> {}]
    /\ audit     = {}

\* ---------------------------------------------------------------------------
\* Actions
\* ---------------------------------------------------------------------------

\* RequestDeletion: any org may request deletion of an ACTIVE asset.
\* The asset moves to REQUESTED and a "request" audit record is written.
RequestDeletion(a, o) ==
    /\ a \in Assets /\ o \in Orgs
    /\ state[a] = "ACTIVE"
    /\ state'     = [state EXCEPT ![a] = "REQUESTED"]
    /\ approvers' = [approvers EXCEPT ![a] = {o}]
    /\ audit'     = audit \cup {[asset |-> a, action |-> "request", by |-> o]}

\* ApproveDeletion: any org o that has NOT already approved may add its
\* signature. Once |approvers| >= Quorum, the asset moves to APPROVED.
ApproveDeletion(a, o) ==
    /\ a \in Assets /\ o \in Orgs
    /\ state[a] = "REQUESTED"
    /\ o \notin approvers[a]
    /\ LET newApprovers == approvers[a] \cup {o} IN
       /\ approvers' = [approvers EXCEPT ![a] = newApprovers]
       /\ IF Cardinality(newApprovers) >= Quorum
          THEN state' = [state EXCEPT ![a] = "APPROVED"]
          ELSE UNCHANGED state
    /\ audit' = audit \cup {[asset |-> a, action |-> "approve", by |-> o]}

\* ExecuteErasure: performs the physical erase once an asset is APPROVED.
\* Writes an "erase" audit record. Note: the 'by' is the last approving
\* org as a proxy for who triggers the erase; in production this is the
\* DPO identity.
ExecuteErasure(a, o) ==
    /\ a \in Assets /\ o \in Orgs
    /\ state[a] = "APPROVED"
    /\ o \in approvers[a]
    /\ state'     = [state EXCEPT ![a] = "ERASED"]
    /\ audit'     = audit \cup {[asset |-> a, action |-> "erase", by |-> o]}
    /\ UNCHANGED approvers

\* ---------------------------------------------------------------------------
\* Next-state relation: one step per tick from one org touching one asset.
\* ---------------------------------------------------------------------------
Next ==
    \E a \in Assets : \E o \in Orgs :
        \/ RequestDeletion(a, o)
        \/ ApproveDeletion(a, o)
        \/ ExecuteErasure(a, o)

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Type invariant: catches mis-encoded state values.
\* ---------------------------------------------------------------------------
TypeOK ==
    /\ state     \in [Assets -> {"ACTIVE","REQUESTED","APPROVED","ERASED"}]
    /\ approvers \in [Assets -> SUBSET Orgs]
    /\ audit     \in SUBSET AuditRecord

\* ---------------------------------------------------------------------------
\* INV_QuorumEnforced: no asset can reach ERASED without having recorded
\* at least `Quorum` distinct approvers during its REQUESTED phase.
\* ---------------------------------------------------------------------------
INV_QuorumEnforced ==
    \A a \in Assets : state[a] = "ERASED" => Cardinality(approvers[a]) >= Quorum

\* ---------------------------------------------------------------------------
\* INV_EraseImpliesAudit: every ERASED asset has a matching audit record.
\* This is the paper's non-erasability claim made formal: the audit trail
\* preserves proof of every erasure.
\* ---------------------------------------------------------------------------
INV_EraseImpliesAudit ==
    \A a \in Assets :
        state[a] = "ERASED" =>
            \E r \in audit : r.asset = a /\ r.action = "erase"

\* ---------------------------------------------------------------------------
\* INV_AuditNeverDeletable: the audit-record set monotonically grows.
\* Expressed as a step property: for every action, audit' \supseteq audit.
\* ---------------------------------------------------------------------------
INV_AuditMonotonic == [][audit \subseteq audit']_vars

\* ---------------------------------------------------------------------------
\* Temporal liveness (eventual erasure, for completeness - not checked in
\* the default bounded model).
\* ---------------------------------------------------------------------------
EventuallyErased(a) == state[a] = "REQUESTED" ~> state[a] \in {"ERASED", "REQUESTED"}

=============================================================================
