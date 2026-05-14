package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/hyperledger/fabric-contract-api-go/contractapi"

	"github.com/redledger/chaincode/iam/state"
)

func (c *IAMContract) PutAsset(ctx contractapi.TransactionContextInterface, id, assetType, data string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	// Single-pass RBAC + ABAC; replaces the old requirePermission+enforceABAC
	// which scanned bindings twice.
	if err := c.authorize(ctx, permAssetWrite, "asset:"+assetType, "write"); err != nil {
		return err
	}

	now := nowRFC3339()
	assetBytes, err := state.MarshalAsset(&state.Asset{
		ID:        id,
		Type:      assetType,
		Owner:     clientID,
		Data:      data,
		CreatedBy: clientID,
		CreatedAt: now,
		UpdatedAt: now,
	})
	if err != nil {
		return err
	}

	if err := ctx.GetStub().PutState(prefixAsset+id, assetBytes); err != nil {
		return err
	}

	return c.writeAudit(ctx, "asset_created", id, hashBytes(assetBytes), fmt.Sprintf("type=%s", assetType))
}

func (c *IAMContract) GetAsset(ctx contractapi.TransactionContextInterface, id string) (*Asset, error) {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return nil, fmt.Errorf("failed to get client identity: %w", err)
	}

	// Load auth context once so both the read permission check and the
	// post-fetch ABAC evaluation can share the binding/role scan.
	ac, err := c.loadAuthContext(ctx, clientID)
	if err != nil {
		return nil, err
	}
	if err := c.authorizeCached(ctx, ac, permAssetRead, "", ""); err != nil {
		return nil, err
	}

	data, err := ctx.GetStub().GetState(prefixAsset + id)
	if err != nil {
		return nil, fmt.Errorf("failed to read state: %w", err)
	}
	if data == nil {
		return nil, fmt.Errorf("asset %s not found", id)
	}

	sa := &state.Asset{}
	if err := state.UnmarshalAsset(data, sa); err != nil {
		return nil, err
	}

	if err := c.authorizeCached(ctx, ac, "", "asset:"+sa.Type, "read"); err != nil {
		return nil, err
	}

	return fromStateAsset(sa), nil
}

// GetAssetHistory returns the mutation history of an asset.
//
// This requires the peer's history DB to be enabled
// (core.yaml: ledger.history.enableHistoryDatabase: true). Our benchmark
// testbed runs with history disabled for throughput; in that configuration
// GetHistoryForKey returns an error from the shim. We surface a clear
// message instead of leaking the internal Fabric error.
func (c *IAMContract) GetAssetHistory(ctx contractapi.TransactionContextInterface, id string) ([]map[string]interface{}, error) {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return nil, fmt.Errorf("failed to get client identity: %w", err)
	}

	if err := c.requirePermission(ctx, clientID, permAssetRead); err != nil {
		return nil, err
	}

	iter, err := ctx.GetStub().GetHistoryForKey(prefixAsset + id)
	if err != nil {
		return nil, fmt.Errorf("asset history unavailable (peer history DB disabled): %w", err)
	}
	defer iter.Close()

	var history []map[string]interface{}
	for iter.HasNext() {
		mod, err := iter.Next()
		if err != nil {
			return nil, err
		}

		entry := map[string]interface{}{
			"tx_id":     mod.TxId,
			"is_delete": mod.IsDelete,
		}

		if mod.Value != nil {
			// History entries were written before or after the codec swap.
			// Try capnp first (new format), fall back to JSON for legacy.
			sa := &state.Asset{}
			if err := state.UnmarshalAsset(mod.Value, sa); err == nil {
				entry["value"] = fromStateAsset(sa)
			} else {
				asset := &Asset{}
				if err := json.Unmarshal(mod.Value, asset); err == nil {
					entry["value"] = asset
				}
			}
		}

		history = append(history, entry)
	}

	return history, nil
}

// RequestDeletion initiates a GDPR erasure request. When DeletionQuorum > 1,
// multiple approvers must call ApproveDeletion before the asset is erased.
// When DeletionQuorum <= 1, the deletion is executed immediately.
func (c *IAMContract) RequestDeletion(ctx contractapi.TransactionContextInterface, id, reason string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if err := c.authorize(ctx, permAssetDelete, "asset:*", "delete"); err != nil {
		return err
	}

	if err := c.checkRateLimit(ctx, clientID); err != nil {
		return err
	}

	assetBytes, err := ctx.GetStub().GetState(prefixAsset + id)
	if err != nil {
		return fmt.Errorf("failed to read state: %w", err)
	}

	// Load config unconditionally. Previously this was loaded only on
	// the happy path, which left the early-return reject path (below)
	// measurably faster than the happy path. The timing side-channel
	// sweep (benchmark-results/paper-timing-sidechannel-summary.md)
	// demonstrated a ~103 ms mean latency gap between existing and
	// non-existent target IDs (p=3e-67, n=200+200). Moving getConfig
	// above the existence check, plus the constant-time padding below,
	// equalizes the chaincode-phase workload. A complete mitigation
	// requires always-commit semantics (structural change to the
	// protocol) which is out of scope for this revision and is
	// documented as future work.
	config, err := c.getConfig(ctx)
	if err != nil {
		return err
	}

	if assetBytes == nil {
		// Constant-time padding: perform equivalent cryptographic and
		// timestamp work so the chaincode-phase reject-path latency
		// matches the happy path up to the PutState boundary. The
		// values are discarded - this is pure cost equalisation, not a
		// state change.
		_ = hashBytes([]byte(id + clientID))
		_ = nowRFC3339()
		_ = nowRFC3339()
		return fmt.Errorf("asset %s not found", id)
	}

	if config.DeletionQuorum <= 1 {
		return c.executeDeletion(ctx, clientID, id, reason, assetBytes)
	}

	request := &state.DeletionRequest{
		AssetID:   id,
		Reason:    reason,
		Approvals: []state.DeletionApproval{{ApproverID: clientID, ApprovedAt: nowRFC3339(), Reason: reason}},
		Status:    "pending",
		CreatedAt: nowRFC3339(),
	}

	reqBytes, err := state.MarshalDeletionRequest(request)
	if err != nil {
		return err
	}

	if err := ctx.GetStub().PutState(prefixDeletionReq+id, reqBytes); err != nil {
		return err
	}

	return c.writeAudit(ctx, "deletion_requested", id, hashBytes(assetBytes), fmt.Sprintf("reason=%s quorum=%d", reason, config.DeletionQuorum))
}

// ApproveDeletion adds an approval to a pending deletion request.
// When the quorum is reached, the asset is erased.
func (c *IAMContract) ApproveDeletion(ctx contractapi.TransactionContextInterface, id string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if err := c.authorize(ctx, permAssetDelete, "", ""); err != nil {
		return err
	}

	reqBytes, err := ctx.GetStub().GetState(prefixDeletionReq + id)
	if err != nil {
		return fmt.Errorf("failed to read state: %w", err)
	}
	if reqBytes == nil {
		return fmt.Errorf("no pending deletion request for asset %s", id)
	}

	request := &state.DeletionRequest{}
	if err := state.UnmarshalDeletionRequest(reqBytes, request); err != nil {
		return err
	}

	if request.Status != "pending" {
		return fmt.Errorf("deletion request for %s is already %s", id, request.Status)
	}

	for _, a := range request.Approvals {
		if a.ApproverID == clientID {
			return fmt.Errorf("caller already approved deletion of %s", id)
		}
	}

	request.Approvals = append(request.Approvals, state.DeletionApproval{
		ApproverID: clientID,
		ApprovedAt: nowRFC3339(),
		Reason:     "approved",
	})

	config, err := c.getConfig(ctx)
	if err != nil {
		return err
	}

	if len(request.Approvals) >= config.DeletionQuorum {
		assetBytes, err := ctx.GetStub().GetState(prefixAsset + id)
		if err != nil {
			return err
		}
		if assetBytes == nil {
			return fmt.Errorf("asset %s no longer exists", id)
		}

		request.Status = "executed"
		reqBytes, _ = state.MarshalDeletionRequest(request)
		_ = ctx.GetStub().PutState(prefixDeletionReq+id, reqBytes)

		return c.executeDeletion(ctx, clientID, id, request.Reason, assetBytes)
	}

	reqBytes, err = state.MarshalDeletionRequest(request)
	if err != nil {
		return err
	}

	if err := ctx.GetStub().PutState(prefixDeletionReq+id, reqBytes); err != nil {
		return err
	}

	return c.writeAudit(ctx, "deletion_approved", id, "", fmt.Sprintf("approvals=%d/%d", len(request.Approvals), config.DeletionQuorum))
}

// DeleteAssetErasure performs immediate GDPR-compliant deletion (backward compatible).
// Equivalent to RequestDeletion when DeletionQuorum <= 1.
func (c *IAMContract) DeleteAssetErasure(ctx contractapi.TransactionContextInterface, id, reason string) error {
	return c.RequestDeletion(ctx, id, reason)
}

func (c *IAMContract) executeDeletion(ctx contractapi.TransactionContextInterface, clientID, id, reason string, assetBytes []byte) error {
	contentHash := hashBytes(assetBytes)

	if err := ctx.GetStub().DelState(prefixAsset + id); err != nil {
		return fmt.Errorf("failed to delete asset: %w", err)
	}

	if err := c.incrementRateCounter(ctx, clientID); err != nil {
		return err
	}

	return c.writeAudit(ctx, "asset_deleted_erasure", id, contentHash, fmt.Sprintf("reason=%s by=%s", reason, clientID))
}

// --- Time-bucketed sliding window rate limiter ---

// checkRateLimit sums counters across the sliding window.
// A single range scan over `ratelimit:<clientID>:` is cheaper than
// rateLimitWindowMinutes sequential Gets and scales the same way when
// the window grows.
func (c *IAMContract) checkRateLimit(ctx contractapi.TransactionContextInterface, clientID string) error {
	config, err := c.getConfig(ctx)
	if err != nil {
		return err
	}

	windowStart := time.Now().UTC().Add(-time.Duration(rateLimitWindowMinutes) * time.Minute).Format("2006-01-02T15:04")
	startKey := prefixRateLimit + clientID + ":" + windowStart
	endKey := prefixRateLimit + clientID + ";" // ':'+1 character, covers all buckets for this user
	iter, err := ctx.GetStub().GetStateByRange(startKey, endKey)
	if err != nil {
		return err
	}
	defer iter.Close()

	total := 0
	for iter.HasNext() {
		kv, err := iter.Next()
		if err != nil {
			return err
		}
		// Counters stored as decimal strings (strconv.Itoa): cheaper than
		// json.Unmarshal for integers since encoding/json walks a reflect
		// tree and allocates a decoder.
		if n, err := strconv.Atoi(string(kv.Value)); err == nil {
			total += n
		}
	}

	if total >= config.RateLimitPerMinute {
		return fmt.Errorf("rate limit exceeded: %d deletions in %d-minute window (limit=%d)", total, rateLimitWindowMinutes, config.RateLimitPerMinute)
	}
	return nil
}

func (c *IAMContract) incrementRateCounter(ctx contractapi.TransactionContextInterface, clientID string) error {
	bucket := time.Now().UTC().Format("2006-01-02T15:04")
	key := prefixRateLimit + clientID + ":" + bucket

	data, err := ctx.GetStub().GetState(key)
	if err != nil {
		return err
	}

	counter := 0
	if data != nil {
		if n, err := strconv.Atoi(string(data)); err == nil {
			counter = n
		}
	}
	counter++

	return ctx.GetStub().PutState(key, []byte(strconv.Itoa(counter)))
}

func (c *IAMContract) ResetRateLimit(ctx contractapi.TransactionContextInterface, clientID string) error {
	callerID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if err := c.requirePermission(ctx, callerID, permRoleManage); err != nil {
		return err
	}

	now := time.Now().UTC()
	// checkRateLimit reads buckets from windowStart = now - rateLimitWindowMinutes,
	// which INCLUDES the bucket `rateLimitWindowMinutes` minutes in the past.
	// The previous implementation only cleared `rateLimitWindowMinutes` buckets
	// (i=0..N-1 = current through current-(N-1)min), leaving the boundary
	// bucket at current-Nmin visible to checkRateLimit. We clear
	// rateLimitWindowMinutes+1 buckets here to cover the entire window AND
	// one extra to absorb any clock-skew edge cases between tx endorsement
	// time and rate-check evaluation time.
	for i := 0; i <= rateLimitWindowMinutes; i++ {
		bucket := now.Add(-time.Duration(i) * time.Minute).Format("2006-01-02T15:04")
		key := prefixRateLimit + clientID + ":" + bucket
		_ = ctx.GetStub().DelState(key)
	}

	return nil
}

// --- Helpers ---

// requirePermission is a thin wrapper around CheckPermission for cold
// admin paths (CreateRole, AssignRole, etc.). Hot-path handlers that
// also need ABAC evaluation MUST use authorize() from auth.go instead --
// this wrapper triggers a bindings+roles scan each call.
func (c *IAMContract) requirePermission(ctx contractapi.TransactionContextInterface, clientID, perm string) error {
	hasPerm, err := c.CheckPermission(ctx, clientID, perm)
	if err != nil {
		return err
	}
	if !hasPerm {
		return fmt.Errorf("permission denied: %s lacks %s", clientID, perm)
	}
	return nil
}

func (c *IAMContract) enforceABAC(ctx contractapi.TransactionContextInterface, clientID, resource, action string) error {
	riskData, err := ctx.GetStub().GetState(prefixRiskFactors + clientID)
	if err != nil {
		return err
	}

	roles, err := c.getUserRoles(ctx, clientID)
	if err != nil {
		return err
	}

	subject := &SubjectAttributes{Roles: roles}
	if riskData != nil {
		sf := &state.RiskFactors{}
		if err := state.UnmarshalRiskFactors(riskData, sf); err == nil {
			subject.RiskScore = sf.Score
		}
	}

	policies, err := c.getPoliciesForResourceAction(ctx, resource, action)
	if err != nil {
		return err
	}

	if len(policies) == 0 {
		return nil
	}

	config, err := c.getConfig(ctx)
	if err != nil {
		return err
	}

	if subject.RiskScore > config.MaxRiskScore {
		return fmt.Errorf("access denied: risk score %.3f exceeds maximum %.3f", subject.RiskScore, config.MaxRiskScore)
	}

	allowed := resolveConflicts(policies, subject, config.ResolutionStrategy)
	if !allowed {
		return fmt.Errorf("ABAC policy denied %s %s for resource %s", clientID, action, resource)
	}

	return nil
}

func hashBytes(data []byte) string {
	h := sha256.Sum256(data)
	return hex.EncodeToString(h[:])
}

// protectAuditNamespace prevents deletion of audit keys
func protectAuditNamespace(key string) error {
	if strings.HasPrefix(key, prefixAudit) {
		return fmt.Errorf("audit records are non-erasable: cannot delete key %s", key)
	}
	return nil
}
