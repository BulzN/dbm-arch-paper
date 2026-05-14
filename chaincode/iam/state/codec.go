// Package state provides the binary encoding bridge between the chaincode's
// in-memory Go structs (defined in package iam) and their on-disk Cap'n Proto
// representation (generated in package iampb).
//
// Every persisted type on the state DB lives here. The goal is:
//
//  1. Fast Marshal/Unmarshal on the hot path (PutAsset / GetAsset / loadAuthContext
//     all call these per invoke).
//  2. Zero-copy accessors where we only need one or two fields (e.g. permission
//     check walks role permissions without materialising a full Role struct).
//  3. Never leak the Cap'n Proto message type into the caller's API. The caller
//     hands us a *Asset, we hand back []byte, and vice versa.
//
// The Go structs themselves stay JSON-tagged in chaincode/iam/models.go so
// the contractapi-go surface (CreateRole args, GetAsset returns, etc.) keeps
// working unchanged.
package state

import (
	"fmt"

	capnp "capnproto.org/go/capnp/v3"

	"github.com/redledger/chaincode/iam/capnp/iampb"
)

// -----------------------------------------------------------------------------
// Message construction helpers
// -----------------------------------------------------------------------------

// newMsg allocates a single-segment capnp message. A sync.Pool of messages
// is tempting here but go-capnp v3 already uses a zeropool internally for
// segment buffers, and the user-facing Message type carries a root pointer
// that is cheap to allocate. Keep this allocation-per-marshal pattern; the
// dominant cost is the segment, which capnp pools.
func newMsg() (*capnp.Message, *capnp.Segment, error) {
	return capnp.NewMessage(capnp.SingleSegment(nil))
}

// -----------------------------------------------------------------------------
// Domain structs (match chaincode/iam/models.go). We redefine them here as
// "boundary" types so state/ has no import cycle on the parent iam package.
// Caller converts from its Asset/Role/etc. to ours via trivial field-copy.
// -----------------------------------------------------------------------------

type Asset struct {
	ID        string
	Type      string
	Owner     string
	Data      string
	CreatedBy string
	CreatedAt string
	UpdatedAt string
}

type Role struct {
	ID          string
	Name        string
	Permissions []string
	CreatedBy   string
	CreatedAt   string
}

type RoleBinding struct {
	UserID    string
	RoleID    string
	GrantedBy string
	GrantedAt string
}

type AttributeCondition struct {
	Attribute string
	Operator  string
	Value     string
}

type Policy struct {
	ID          string
	Name        string
	Description string
	Effect      string
	Resource    string
	Action      string
	Conditions  []AttributeCondition
	Priority    int32
	CreatedBy   string
	CreatedAt   string
}

type DeletionApproval struct {
	ApproverID string
	ApprovedAt string
	Reason     string
}

type DeletionRequest struct {
	AssetID   string
	Reason    string
	Approvals []DeletionApproval
	Status    string
	CreatedAt string
}

type AuditRecord struct {
	Action          string
	TargetAssetID   string
	TargetAssetHash string
	PerformedBy     string
	Details         string
}

type RiskFactors struct {
	FailedAuthAttempts       int32
	UnusualAccessPattern     bool
	TimeSinceLastAccessHours int32
	AccessFromNewLocation    bool
	ConcurrentSessions       int32
	Score                    float64
}

type SystemConfig struct {
	ResolutionStrategy string
	MaxRiskScore       float64
	DeletionQuorum     int32
	RateLimitPerMinute int32
}

// -----------------------------------------------------------------------------
// Asset
// -----------------------------------------------------------------------------

func MarshalAsset(a *Asset) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	ca, err := iampb.NewRootAsset(seg)
	if err != nil {
		return nil, err
	}
	_ = ca.SetId(a.ID)
	_ = ca.SetType(a.Type)
	_ = ca.SetOwner(a.Owner)
	_ = ca.SetData(a.Data)
	_ = ca.SetCreatedBy(a.CreatedBy)
	_ = ca.SetCreatedAt(a.CreatedAt)
	_ = ca.SetUpdatedAt(a.UpdatedAt)
	return msg.Marshal()
}

func UnmarshalAsset(data []byte, out *Asset) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalAsset: %w", err)
	}
	ca, err := iampb.ReadRootAsset(msg)
	if err != nil {
		return err
	}
	out.ID, _ = ca.Id()
	out.Type, _ = ca.Type()
	out.Owner, _ = ca.Owner()
	out.Data, _ = ca.Data()
	out.CreatedBy, _ = ca.CreatedBy()
	out.CreatedAt, _ = ca.CreatedAt()
	out.UpdatedAt, _ = ca.UpdatedAt()
	return nil
}

// -----------------------------------------------------------------------------
// Role
// -----------------------------------------------------------------------------

func MarshalRole(r *Role) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	cr, err := iampb.NewRootRole(seg)
	if err != nil {
		return nil, err
	}
	_ = cr.SetId(r.ID)
	_ = cr.SetName(r.Name)
	_ = cr.SetCreatedBy(r.CreatedBy)
	_ = cr.SetCreatedAt(r.CreatedAt)
	if len(r.Permissions) > 0 {
		tl, err := cr.NewPermissions(int32(len(r.Permissions)))
		if err != nil {
			return nil, err
		}
		for i, p := range r.Permissions {
			_ = tl.Set(i, p)
		}
	}
	return msg.Marshal()
}

func UnmarshalRole(data []byte, out *Role) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalRole: %w", err)
	}
	cr, err := iampb.ReadRootRole(msg)
	if err != nil {
		return err
	}
	out.ID, _ = cr.Id()
	out.Name, _ = cr.Name()
	out.CreatedBy, _ = cr.CreatedBy()
	out.CreatedAt, _ = cr.CreatedAt()
	if cr.HasPermissions() {
		perms, err := cr.Permissions()
		if err != nil {
			return err
		}
		n := perms.Len()
		if n > 0 {
			out.Permissions = make([]string, n)
			for i := 0; i < n; i++ {
				out.Permissions[i], _ = perms.At(i)
			}
		}
	}
	return nil
}

// RoleHasPermission is a zero-copy predicate: it decodes only enough of the
// Role byte blob to scan the permissions list for an exact match, short-
// circuiting on the first hit. No Role allocation, no []string allocation.
// Used by loadAuthContext on the hot PutAsset/GetAsset path.
func RoleHasPermission(data []byte, wanted string) (bool, error) {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return false, fmt.Errorf("state.RoleHasPermission: %w", err)
	}
	cr, err := iampb.ReadRootRole(msg)
	if err != nil {
		return false, err
	}
	if !cr.HasPermissions() {
		return false, nil
	}
	perms, err := cr.Permissions()
	if err != nil {
		return false, err
	}
	wantedB := []byte(wanted)
	for i := 0; i < perms.Len(); i++ {
		// BytesAt avoids the string copy that .At() does; compare raw bytes.
		pb, err := perms.BytesAt(i)
		if err != nil {
			continue
		}
		if len(pb) == len(wantedB) {
			match := true
			for j := range pb {
				if pb[j] != wantedB[j] {
					match = false
					break
				}
			}
			if match {
				return true, nil
			}
		}
	}
	return false, nil
}

// -----------------------------------------------------------------------------
// RoleBinding
// -----------------------------------------------------------------------------

func MarshalRoleBinding(b *RoleBinding) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	cb, err := iampb.NewRootRoleBinding(seg)
	if err != nil {
		return nil, err
	}
	_ = cb.SetUserId(b.UserID)
	_ = cb.SetRoleId(b.RoleID)
	_ = cb.SetGrantedBy(b.GrantedBy)
	_ = cb.SetGrantedAt(b.GrantedAt)
	return msg.Marshal()
}

func UnmarshalRoleBinding(data []byte, out *RoleBinding) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalRoleBinding: %w", err)
	}
	cb, err := iampb.ReadRootRoleBinding(msg)
	if err != nil {
		return err
	}
	out.UserID, _ = cb.UserId()
	out.RoleID, _ = cb.RoleId()
	out.GrantedBy, _ = cb.GrantedBy()
	out.GrantedAt, _ = cb.GrantedAt()
	return nil
}

// BindingRoleID reads only the RoleID field from a persisted RoleBinding.
// Used in the hot-path binding scan to avoid allocating the full Go struct.
func BindingRoleID(data []byte) (string, error) {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return "", fmt.Errorf("state.BindingRoleID: %w", err)
	}
	cb, err := iampb.ReadRootRoleBinding(msg)
	if err != nil {
		return "", err
	}
	return cb.RoleId()
}

// -----------------------------------------------------------------------------
// Policy
// -----------------------------------------------------------------------------

func MarshalPolicy(p *Policy) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	cp, err := iampb.NewRootPolicy(seg)
	if err != nil {
		return nil, err
	}
	_ = cp.SetId(p.ID)
	_ = cp.SetName(p.Name)
	_ = cp.SetDescription(p.Description)
	_ = cp.SetEffect(p.Effect)
	_ = cp.SetResource(p.Resource)
	_ = cp.SetAction(p.Action)
	cp.SetPriority(p.Priority)
	_ = cp.SetCreatedBy(p.CreatedBy)
	_ = cp.SetCreatedAt(p.CreatedAt)
	if len(p.Conditions) > 0 {
		cl, err := cp.NewConditions(int32(len(p.Conditions)))
		if err != nil {
			return nil, err
		}
		for i, c := range p.Conditions {
			_ = cl.At(i).SetAttribute(c.Attribute)
			_ = cl.At(i).SetOperator(c.Operator)
			_ = cl.At(i).SetValue(c.Value)
		}
	}
	return msg.Marshal()
}

func UnmarshalPolicy(data []byte, out *Policy) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalPolicy: %w", err)
	}
	cp, err := iampb.ReadRootPolicy(msg)
	if err != nil {
		return err
	}
	out.ID, _ = cp.Id()
	out.Name, _ = cp.Name()
	out.Description, _ = cp.Description()
	out.Effect, _ = cp.Effect()
	out.Resource, _ = cp.Resource()
	out.Action, _ = cp.Action()
	out.Priority = cp.Priority()
	out.CreatedBy, _ = cp.CreatedBy()
	out.CreatedAt, _ = cp.CreatedAt()
	if cp.HasConditions() {
		cl, err := cp.Conditions()
		if err != nil {
			return err
		}
		n := cl.Len()
		if n > 0 {
			out.Conditions = make([]AttributeCondition, n)
			for i := 0; i < n; i++ {
				c := cl.At(i)
				out.Conditions[i].Attribute, _ = c.Attribute()
				out.Conditions[i].Operator, _ = c.Operator()
				out.Conditions[i].Value, _ = c.Value()
			}
		}
	}
	return nil
}

// -----------------------------------------------------------------------------
// DeletionRequest
// -----------------------------------------------------------------------------

func MarshalDeletionRequest(d *DeletionRequest) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	cd, err := iampb.NewRootDeletionRequest(seg)
	if err != nil {
		return nil, err
	}
	_ = cd.SetAssetId(d.AssetID)
	_ = cd.SetReason(d.Reason)
	_ = cd.SetStatus(d.Status)
	_ = cd.SetCreatedAt(d.CreatedAt)
	if len(d.Approvals) > 0 {
		al, err := cd.NewApprovals(int32(len(d.Approvals)))
		if err != nil {
			return nil, err
		}
		for i, a := range d.Approvals {
			_ = al.At(i).SetApproverId(a.ApproverID)
			_ = al.At(i).SetApprovedAt(a.ApprovedAt)
			_ = al.At(i).SetReason(a.Reason)
		}
	}
	return msg.Marshal()
}

func UnmarshalDeletionRequest(data []byte, out *DeletionRequest) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalDeletionRequest: %w", err)
	}
	cd, err := iampb.ReadRootDeletionRequest(msg)
	if err != nil {
		return err
	}
	out.AssetID, _ = cd.AssetId()
	out.Reason, _ = cd.Reason()
	out.Status, _ = cd.Status()
	out.CreatedAt, _ = cd.CreatedAt()
	if cd.HasApprovals() {
		al, err := cd.Approvals()
		if err != nil {
			return err
		}
		n := al.Len()
		if n > 0 {
			out.Approvals = make([]DeletionApproval, n)
			for i := 0; i < n; i++ {
				a := al.At(i)
				out.Approvals[i].ApproverID, _ = a.ApproverId()
				out.Approvals[i].ApprovedAt, _ = a.ApprovedAt()
				out.Approvals[i].Reason, _ = a.Reason()
			}
		}
	}
	return nil
}

// -----------------------------------------------------------------------------
// AuditRecord
// -----------------------------------------------------------------------------

func MarshalAuditRecord(a *AuditRecord) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	ca, err := iampb.NewRootAuditRecord(seg)
	if err != nil {
		return nil, err
	}
	_ = ca.SetAction(a.Action)
	_ = ca.SetTargetAssetId(a.TargetAssetID)
	_ = ca.SetTargetAssetHash(a.TargetAssetHash)
	_ = ca.SetPerformedBy(a.PerformedBy)
	_ = ca.SetDetails(a.Details)
	return msg.Marshal()
}

func UnmarshalAuditRecord(data []byte, out *AuditRecord) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalAuditRecord: %w", err)
	}
	ca, err := iampb.ReadRootAuditRecord(msg)
	if err != nil {
		return err
	}
	out.Action, _ = ca.Action()
	out.TargetAssetID, _ = ca.TargetAssetId()
	out.TargetAssetHash, _ = ca.TargetAssetHash()
	out.PerformedBy, _ = ca.PerformedBy()
	out.Details, _ = ca.Details()
	return nil
}

// AuditRecordTargetAssetID extracts just the target asset id from a persisted
// AuditRecord blob, for QueryAuditByAsset's per-record filter.
func AuditRecordTargetAssetID(data []byte) (string, error) {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return "", fmt.Errorf("state.AuditRecordTargetAssetID: %w", err)
	}
	ca, err := iampb.ReadRootAuditRecord(msg)
	if err != nil {
		return "", err
	}
	return ca.TargetAssetId()
}

// -----------------------------------------------------------------------------
// RiskFactors
// -----------------------------------------------------------------------------

func MarshalRiskFactors(r *RiskFactors) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	cr, err := iampb.NewRootRiskFactors(seg)
	if err != nil {
		return nil, err
	}
	cr.SetFailedAuthAttempts(r.FailedAuthAttempts)
	cr.SetUnusualAccessPattern(r.UnusualAccessPattern)
	cr.SetTimeSinceLastAccessHours(r.TimeSinceLastAccessHours)
	cr.SetAccessFromNewLocation(r.AccessFromNewLocation)
	cr.SetConcurrentSessions(r.ConcurrentSessions)
	cr.SetScore(r.Score)
	return msg.Marshal()
}

func UnmarshalRiskFactors(data []byte, out *RiskFactors) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalRiskFactors: %w", err)
	}
	cr, err := iampb.ReadRootRiskFactors(msg)
	if err != nil {
		return err
	}
	out.FailedAuthAttempts = cr.FailedAuthAttempts()
	out.UnusualAccessPattern = cr.UnusualAccessPattern()
	out.TimeSinceLastAccessHours = cr.TimeSinceLastAccessHours()
	out.AccessFromNewLocation = cr.AccessFromNewLocation()
	out.ConcurrentSessions = cr.ConcurrentSessions()
	out.Score = cr.Score()
	return nil
}

// -----------------------------------------------------------------------------
// SystemConfig
// -----------------------------------------------------------------------------

func MarshalSystemConfig(c *SystemConfig) ([]byte, error) {
	msg, seg, err := newMsg()
	if err != nil {
		return nil, err
	}
	cc, err := iampb.NewRootSystemConfig(seg)
	if err != nil {
		return nil, err
	}
	_ = cc.SetResolutionStrategy(c.ResolutionStrategy)
	cc.SetMaxRiskScore(c.MaxRiskScore)
	cc.SetDeletionQuorum(c.DeletionQuorum)
	cc.SetRateLimitPerMinute(c.RateLimitPerMinute)
	return msg.Marshal()
}

func UnmarshalSystemConfig(data []byte, out *SystemConfig) error {
	msg, err := capnp.Unmarshal(data)
	if err != nil {
		return fmt.Errorf("state.UnmarshalSystemConfig: %w", err)
	}
	cc, err := iampb.ReadRootSystemConfig(msg)
	if err != nil {
		return err
	}
	out.ResolutionStrategy, _ = cc.ResolutionStrategy()
	out.MaxRiskScore = cc.MaxRiskScore()
	out.DeletionQuorum = cc.DeletionQuorum()
	out.RateLimitPerMinute = cc.RateLimitPerMinute()
	return nil
}
