package main

// state_bridge.go: thin conversion layer between the domain structs in
// models.go (used by the contractapi public surface) and the boundary
// structs defined in the state package (used by the Cap'n Proto codec).
//
// Keeping these shims here avoids an import cycle and keeps models.go
// JSON-clean. The conversions are trivial field copies; the hot paths
// bypass them via the zero-copy helpers in state/codec.go.

import (
	"github.com/redledger/chaincode/iam/state"
)

func toStateAsset(a *Asset) *state.Asset {
	return &state.Asset{
		ID: a.ID, Type: a.Type, Owner: a.Owner, Data: a.Data,
		CreatedBy: a.CreatedBy, CreatedAt: a.CreatedAt, UpdatedAt: a.UpdatedAt,
	}
}

func fromStateAsset(s *state.Asset) *Asset {
	return &Asset{
		ID: s.ID, Type: s.Type, Owner: s.Owner, Data: s.Data,
		CreatedBy: s.CreatedBy, CreatedAt: s.CreatedAt, UpdatedAt: s.UpdatedAt,
	}
}

func toStateRole(r *Role) *state.Role {
	return &state.Role{
		ID: r.ID, Name: r.Name, Permissions: r.Permissions,
		CreatedBy: r.CreatedBy, CreatedAt: r.CreatedAt,
	}
}

func fromStateRole(s *state.Role) *Role {
	return &Role{
		ID: s.ID, Name: s.Name, Permissions: s.Permissions,
		CreatedBy: s.CreatedBy, CreatedAt: s.CreatedAt,
	}
}

func toStateBinding(b *RoleBinding) *state.RoleBinding {
	return &state.RoleBinding{
		UserID: b.UserID, RoleID: b.RoleID,
		GrantedBy: b.GrantedBy, GrantedAt: b.GrantedAt,
	}
}

func fromStateBinding(s *state.RoleBinding) *RoleBinding {
	return &RoleBinding{
		UserID: s.UserID, RoleID: s.RoleID,
		GrantedBy: s.GrantedBy, GrantedAt: s.GrantedAt,
	}
}

func toStatePolicy(p *Policy) *state.Policy {
	sp := &state.Policy{
		ID: p.ID, Name: p.Name, Description: p.Description,
		Effect: string(p.Effect), Resource: p.Resource, Action: p.Action,
		Priority: int32(p.Priority),
		CreatedBy: p.CreatedBy, CreatedAt: p.CreatedAt,
	}
	if len(p.Conditions) > 0 {
		sp.Conditions = make([]state.AttributeCondition, len(p.Conditions))
		for i, c := range p.Conditions {
			sp.Conditions[i] = state.AttributeCondition{
				Attribute: c.Attribute, Operator: c.Operator, Value: c.Value,
			}
		}
	}
	return sp
}

func fromStatePolicy(s *state.Policy) *Policy {
	p := &Policy{
		ID: s.ID, Name: s.Name, Description: s.Description,
		Effect: PolicyEffect(s.Effect), Resource: s.Resource, Action: s.Action,
		Priority: int(s.Priority),
		CreatedBy: s.CreatedBy, CreatedAt: s.CreatedAt,
	}
	if len(s.Conditions) > 0 {
		p.Conditions = make([]AttributeCondition, len(s.Conditions))
		for i, c := range s.Conditions {
			p.Conditions[i] = AttributeCondition{
				Attribute: c.Attribute, Operator: c.Operator, Value: c.Value,
			}
		}
	}
	return p
}

func toStateDeletionRequest(d *DeletionRequest) *state.DeletionRequest {
	sr := &state.DeletionRequest{
		AssetID: d.AssetID, Reason: d.Reason,
		Status: d.Status, CreatedAt: d.CreatedAt,
	}
	if len(d.Approvals) > 0 {
		sr.Approvals = make([]state.DeletionApproval, len(d.Approvals))
		for i, a := range d.Approvals {
			sr.Approvals[i] = state.DeletionApproval{
				ApproverID: a.ApproverID, ApprovedAt: a.ApprovedAt, Reason: a.Reason,
			}
		}
	}
	return sr
}

func fromStateDeletionRequest(s *state.DeletionRequest) *DeletionRequest {
	r := &DeletionRequest{
		AssetID: s.AssetID, Reason: s.Reason,
		Status: s.Status, CreatedAt: s.CreatedAt,
	}
	if len(s.Approvals) > 0 {
		r.Approvals = make([]DeletionApproval, len(s.Approvals))
		for i, a := range s.Approvals {
			r.Approvals[i] = DeletionApproval{
				ApproverID: a.ApproverID, ApprovedAt: a.ApprovedAt, Reason: a.Reason,
			}
		}
	}
	return r
}

func toStateAudit(a *AuditRecord) *state.AuditRecord {
	return &state.AuditRecord{
		Action: a.Action, TargetAssetID: a.TargetAssetID,
		TargetAssetHash: a.TargetAssetHash, PerformedBy: a.PerformedBy,
		Details: a.Details,
	}
}

func fromStateAudit(s *state.AuditRecord) *AuditRecord {
	return &AuditRecord{
		Action: s.Action, TargetAssetID: s.TargetAssetID,
		TargetAssetHash: s.TargetAssetHash, PerformedBy: s.PerformedBy,
		Details: s.Details,
	}
}

func toStateRisk(r *RiskFactors) *state.RiskFactors {
	return &state.RiskFactors{
		FailedAuthAttempts:       int32(r.FailedAuthAttempts),
		UnusualAccessPattern:     r.UnusualAccessPattern,
		TimeSinceLastAccessHours: int32(r.TimeSinceLastAccess),
		AccessFromNewLocation:    r.AccessFromNewLocation,
		ConcurrentSessions:       int32(r.ConcurrentSessions),
		Score:                    r.Score,
	}
}

func fromStateRisk(s *state.RiskFactors) *RiskFactors {
	return &RiskFactors{
		FailedAuthAttempts:    int(s.FailedAuthAttempts),
		UnusualAccessPattern:  s.UnusualAccessPattern,
		TimeSinceLastAccess:   int(s.TimeSinceLastAccessHours),
		AccessFromNewLocation: s.AccessFromNewLocation,
		ConcurrentSessions:    int(s.ConcurrentSessions),
		Score:                 s.Score,
	}
}

func toStateConfig(c *SystemConfig) *state.SystemConfig {
	return &state.SystemConfig{
		ResolutionStrategy: string(c.ResolutionStrategy),
		MaxRiskScore:       c.MaxRiskScore,
		DeletionQuorum:     int32(c.DeletionQuorum),
		RateLimitPerMinute: int32(c.RateLimitPerMinute),
	}
}

func fromStateConfig(s *state.SystemConfig) *SystemConfig {
	return &SystemConfig{
		ResolutionStrategy: PolicyResolutionStrategy(s.ResolutionStrategy),
		MaxRiskScore:       s.MaxRiskScore,
		DeletionQuorum:     int(s.DeletionQuorum),
		RateLimitPerMinute: int(s.RateLimitPerMinute),
	}
}
