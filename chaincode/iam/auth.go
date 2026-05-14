package main

import (
	"fmt"

	"github.com/hyperledger/fabric-contract-api-go/contractapi"

	"github.com/redledger/chaincode/iam/state"
)

// authContext caches per-invoke authorization work so a single transaction
// does not pay the cost of scanning bindings/roles twice (once for RBAC
// and again for ABAC's subject attributes). It is an invoke-scoped value
// and must not be reused across transactions.
//
// The permissions store used to be a map[string]bool; now we keep the raw
// serialised role blobs so permission checks are zero-copy scans via
// state.RoleHasPermission. Avoids the []string/map allocation on the hot
// PutAsset path where most invokes check a single permission.
type authContext struct {
	userID    string
	roles     []string
	roleBlobs [][]byte
}

// loadAuthContext performs a single scan of the user's bindings + each
// referenced role and returns an authContext usable by both RBAC and ABAC
// downstream checks.
func (c *IAMContract) loadAuthContext(ctx contractapi.TransactionContextInterface, userID string) (*authContext, error) {
	ac := &authContext{userID: userID}

	iter, err := ctx.GetStub().GetStateByRange(prefixBinding+userID+":", prefixBinding+userID+";")
	if err != nil {
		return nil, fmt.Errorf("failed to query bindings: %w", err)
	}
	defer iter.Close()

	for iter.HasNext() {
		kv, err := iter.Next()
		if err != nil {
			return nil, err
		}
		roleID, err := state.BindingRoleID(kv.Value)
		if err != nil || roleID == "" {
			continue
		}
		ac.roles = append(ac.roles, roleID)

		roleData, err := ctx.GetStub().GetState(prefixRole + roleID)
		if err != nil || roleData == nil {
			continue
		}
		// Stash the raw blob; full decode is deferred until a permission
		// check actually needs to walk the list. RoleHasPermission is a
		// single capnp.Unmarshal + linear scan, no intermediate alloc.
		ac.roleBlobs = append(ac.roleBlobs, roleData)
	}
	return ac, nil
}

// hasPermission walks the user's roles looking for an exact permission
// match. Short-circuits on first hit.
func (ac *authContext) hasPermission(perm string) bool {
	if perm == "" {
		return true
	}
	for _, blob := range ac.roleBlobs {
		ok, err := state.RoleHasPermission(blob, perm)
		if err == nil && ok {
			return true
		}
	}
	return false
}

// authorize performs combined RBAC+ABAC authorization in a single pass.
//
//   - perm: required RBAC permission (e.g. permAssetWrite). Required. If
//     empty string, RBAC check is skipped (authenticated-only).
//   - resource, action: if both non-empty, ABAC policy evaluation runs.
//     Otherwise ABAC is skipped entirely.
//
// It is always cheaper than calling requirePermission followed by
// enforceABAC because the bindings+roles scan happens at most once.
func (c *IAMContract) authorize(ctx contractapi.TransactionContextInterface, perm, resource, action string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	ac, err := c.loadAuthContext(ctx, clientID)
	if err != nil {
		return err
	}

	if !ac.hasPermission(perm) {
		return fmt.Errorf("permission denied: %s lacks %s", clientID, perm)
	}

	if resource == "" || action == "" {
		return nil
	}

	policies, err := c.getPoliciesForResourceAction(ctx, resource, action)
	if err != nil {
		return err
	}
	if len(policies) == 0 {
		return nil
	}

	subject := &SubjectAttributes{Roles: ac.roles}
	if riskData, err := ctx.GetStub().GetState(prefixRiskFactors + clientID); err == nil && riskData != nil {
		sf := &state.RiskFactors{}
		if state.UnmarshalRiskFactors(riskData, sf) == nil {
			subject.RiskScore = sf.Score
		}
	}

	config, err := c.getConfig(ctx)
	if err != nil {
		return err
	}
	if subject.RiskScore > config.MaxRiskScore {
		return fmt.Errorf("access denied: risk score %.3f exceeds maximum %.3f", subject.RiskScore, config.MaxRiskScore)
	}
	if !resolveConflicts(policies, subject, config.ResolutionStrategy) {
		return fmt.Errorf("ABAC policy denied %s %s for resource %s", clientID, action, resource)
	}
	return nil
}

// authorizeCached is the same as authorize but accepts a pre-loaded
// authContext (useful when a handler has already called loadAuthContext
// earlier in the invoke, e.g. DeleteAsset which needs RBAC, then quorum
// check, then ABAC).
func (c *IAMContract) authorizeCached(ctx contractapi.TransactionContextInterface, ac *authContext, perm, resource, action string) error {
	if !ac.hasPermission(perm) {
		return fmt.Errorf("permission denied: %s lacks %s", ac.userID, perm)
	}
	if resource == "" || action == "" {
		return nil
	}
	policies, err := c.getPoliciesForResourceAction(ctx, resource, action)
	if err != nil {
		return err
	}
	if len(policies) == 0 {
		return nil
	}
	subject := &SubjectAttributes{Roles: ac.roles}
	if riskData, err := ctx.GetStub().GetState(prefixRiskFactors + ac.userID); err == nil && riskData != nil {
		sf := &state.RiskFactors{}
		if state.UnmarshalRiskFactors(riskData, sf) == nil {
			subject.RiskScore = sf.Score
		}
	}
	config, err := c.getConfig(ctx)
	if err != nil {
		return err
	}
	if subject.RiskScore > config.MaxRiskScore {
		return fmt.Errorf("access denied: risk score %.3f exceeds maximum %.3f", subject.RiskScore, config.MaxRiskScore)
	}
	if !resolveConflicts(policies, subject, config.ResolutionStrategy) {
		return fmt.Errorf("ABAC policy denied %s %s for resource %s", ac.userID, action, resource)
	}
	return nil
}
