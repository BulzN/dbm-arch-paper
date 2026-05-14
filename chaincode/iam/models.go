package main

import "time"

// --- RBAC Models ---

type Role struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	Permissions []string `json:"permissions"`
	CreatedBy   string   `json:"created_by"`
	CreatedAt   string   `json:"created_at"`
}

type RoleBinding struct {
	UserID    string `json:"user_id"`
	RoleID    string `json:"role_id"`
	GrantedBy string `json:"granted_by"`
	GrantedAt string `json:"granted_at"`
}

// --- ABAC Models ---

type PolicyEffect string

const (
	PolicyEffectAllow PolicyEffect = "allow"
	PolicyEffectDeny  PolicyEffect = "deny"
)

type PolicyResolutionStrategy string

const (
	StrategyDenyOverrides   PolicyResolutionStrategy = "deny-overrides"
	StrategyPermitOverrides PolicyResolutionStrategy = "permit-overrides"
	StrategyFirstApplicable PolicyResolutionStrategy = "first-applicable"
)

type AttributeCondition struct {
	Attribute string `json:"attribute"`
	Operator  string `json:"operator"` // eq, neq, gt, gte, lt, lte, in, contains
	Value     string `json:"value"`
}

type Policy struct {
	ID          string               `json:"id"`
	Name        string               `json:"name"`
	Description string               `json:"description"`
	Effect      PolicyEffect         `json:"effect"`
	Resource    string               `json:"resource"`
	Action      string               `json:"action"`
	Conditions  []AttributeCondition `json:"conditions"`
	Priority    int                  `json:"priority"`
	CreatedBy   string               `json:"created_by"`
	CreatedAt   string               `json:"created_at"`
}

type SubjectAttributes struct {
	SecurityClearance int      `json:"security_clearance"` // 1-5
	GeographicRegion  string   `json:"geographic_region"`
	Department        string   `json:"department"`
	RiskScore         float64  `json:"risk_score"` // 0.0-1.0
	Roles             []string `json:"roles"`
}

type RiskFactors struct {
	FailedAuthAttempts    int     `json:"failed_auth_attempts"`
	UnusualAccessPattern  bool    `json:"unusual_access_pattern"`
	TimeSinceLastAccess   int     `json:"time_since_last_access_hours"`
	AccessFromNewLocation bool    `json:"access_from_new_location"`
	ConcurrentSessions    int     `json:"concurrent_sessions"`
	Score                 float64 `json:"score"`
}

// --- Asset Models ---

type Asset struct {
	ID        string `json:"id"`
	Type      string `json:"type"`
	Owner     string `json:"owner"`
	Data      string `json:"data"`
	CreatedBy string `json:"created_by"`
	CreatedAt string `json:"created_at"`
	UpdatedAt string `json:"updated_at"`
}

// --- GDPR Deletion Models ---

type DeletionApproval struct {
	ApproverID string `json:"approver_id"`
	ApprovedAt string `json:"approved_at"`
	Reason     string `json:"reason"`
}

type DeletionRequest struct {
	AssetID   string             `json:"asset_id"`
	Reason    string             `json:"reason"`
	Approvals []DeletionApproval `json:"approvals"`
	Status    string             `json:"status"` // pending, executed, rejected
	CreatedAt string             `json:"created_at"`
}

// --- Audit Models ---

// AuditRecord is persisted under prefixAudit + "<txID>-<action>".
// Only Action/TargetAssetID/TargetAssetHash/PerformedBy/Details are
// persisted (omitempty on the rest). ID and TxID are derived from the
// key; Timestamp is derivable from the enclosing block header.
type AuditRecord struct {
	ID              string `json:"id,omitempty"`
	Action          string `json:"action"`
	TargetAssetID   string `json:"target_asset_id"`
	TargetAssetHash string `json:"target_asset_hash,omitempty"`
	PerformedBy     string `json:"performed_by"`
	Timestamp       string `json:"timestamp,omitempty"`
	Details         string `json:"details,omitempty"`
	TxID            string `json:"tx_id,omitempty"`
}

// --- System Config ---

type SystemConfig struct {
	ResolutionStrategy PolicyResolutionStrategy `json:"resolution_strategy"`
	MaxRiskScore       float64                  `json:"max_risk_score"`
	DeletionQuorum     int                      `json:"deletion_quorum"`
	RateLimitPerMinute int                      `json:"rate_limit_per_minute"`
}

func nowRFC3339() string {
	return time.Now().UTC().Format(time.RFC3339)
}
