using Go = import "/go.capnp";
@0xcf2851b483f0a11f;
$Go.package("iampb");
$Go.import("github.com/redledger/chaincode/iam/capnp/iampb");

# WARNING: field numbers (@0, @1, ...) are part of the wire format and
# MUST NOT be reused or renumbered. New fields always get a new number.
# Removed fields must be commented out, not deleted. Breaking this
# discipline corrupts already-committed state on any running ledger.

struct Asset @0xa1000000000000a1 {
  id        @0 :Text;
  type      @1 :Text;
  owner     @2 :Text;
  data      @3 :Text;
  createdBy @4 :Text;
  createdAt @5 :Text;
  updatedAt @6 :Text;
}

struct Role @0xa1000000000000a2 {
  id          @0 :Text;
  name        @1 :Text;
  permissions @2 :List(Text);
  createdBy   @3 :Text;
  createdAt   @4 :Text;
}

struct RoleBinding @0xa1000000000000a3 {
  userId    @0 :Text;
  roleId    @1 :Text;
  grantedBy @2 :Text;
  grantedAt @3 :Text;
}

struct AttributeCondition @0xa1000000000000a4 {
  attribute @0 :Text;
  operator  @1 :Text;
  value     @2 :Text;
}

struct Policy @0xa1000000000000a5 {
  id          @0 :Text;
  name        @1 :Text;
  description @2 :Text;
  effect      @3 :Text;
  resource    @4 :Text;
  action      @5 :Text;
  conditions  @6 :List(AttributeCondition);
  priority    @7 :Int32;
  createdBy   @8 :Text;
  createdAt   @9 :Text;
}

struct DeletionApproval @0xa1000000000000a6 {
  approverId @0 :Text;
  approvedAt @1 :Text;
  reason     @2 :Text;
}

struct DeletionRequest @0xa1000000000000a7 {
  assetId   @0 :Text;
  reason    @1 :Text;
  approvals @2 :List(DeletionApproval);
  status    @3 :Text;
  createdAt @4 :Text;
}

struct AuditRecord @0xa1000000000000a8 {
  action          @0 :Text;
  targetAssetId   @1 :Text;
  targetAssetHash @2 :Text;
  performedBy     @3 :Text;
  details         @4 :Text;
}

struct RiskFactors @0xa1000000000000a9 {
  failedAuthAttempts       @0 :Int32;
  unusualAccessPattern     @1 :Bool;
  timeSinceLastAccessHours @2 :Int32;
  accessFromNewLocation    @3 :Bool;
  concurrentSessions       @4 :Int32;
  score                    @5 :Float64;
}

struct SystemConfig @0xa1000000000000aa {
  resolutionStrategy @0 :Text;
  maxRiskScore       @1 :Float64;
  deletionQuorum     @2 :Int32;
  rateLimitPerMinute @3 :Int32;
}
