package main

import (
	"fmt"

	"github.com/hyperledger/fabric-contract-api-go/contractapi"

	"github.com/redledger/chaincode/iam/state"
)

// writeAudit creates an immutable audit record under the "audit:" prefix.
// Audit records are stored in a non-erasable namespace: even when a data asset
// is deleted via blockmatrix erasure, the audit record persists, preserving
// the fact that a deletion happened (with a hash of the deleted content)
// without retaining the actual personal data.
//
// Trimmed record format: ID and TxID are derivable from the state key
// (auditID == txID + "-" + action, and key == prefixAudit + auditID),
// and Timestamp is recoverable from the enclosing block header. Dropping
// these three fields shrinks the LevelDB value and removes them from the
// encoded record on the hot write path.
func (c *IAMContract) writeAudit(ctx contractapi.TransactionContextInterface, action, targetID, contentHash, details string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	txID := ctx.GetStub().GetTxID()
	auditID := txID + "-" + action

	data, err := state.MarshalAuditRecord(&state.AuditRecord{
		Action:          action,
		TargetAssetID:   targetID,
		TargetAssetHash: contentHash,
		PerformedBy:     clientID,
		Details:         details,
	})
	if err != nil {
		return err
	}

	return ctx.GetStub().PutState(prefixAudit+auditID, data)
}

// reconstructAuditID derives ID and TxID from the state key and stored
// action. Used by the Query* helpers so callers still get a populated
// AuditRecord even though we no longer persist those fields.
func reconstructAuditID(key string, record *AuditRecord) {
	if record == nil {
		return
	}
	auditID := key
	if len(key) > len(prefixAudit) && key[:len(prefixAudit)] == prefixAudit {
		auditID = key[len(prefixAudit):]
	}
	record.ID = auditID
	// auditID is "<txID>-<action>"; recover txID by trimming the trailing "-<action>".
	if record.Action != "" {
		suffix := "-" + record.Action
		if len(auditID) > len(suffix) && auditID[len(auditID)-len(suffix):] == suffix {
			record.TxID = auditID[:len(auditID)-len(suffix)]
		}
	}
}

// QueryAuditByAsset returns all audit records related to a specific asset ID.
// Uses the zero-copy state.AuditRecordTargetAssetID filter so we only
// full-decode records that actually match the requested asset.
func (c *IAMContract) QueryAuditByAsset(ctx contractapi.TransactionContextInterface, assetID string) ([]*AuditRecord, error) {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return nil, fmt.Errorf("failed to get client identity: %w", err)
	}

	hasPerm, err := c.CheckPermission(ctx, clientID, permAuditRead)
	if err != nil {
		return nil, err
	}
	if !hasPerm {
		return nil, fmt.Errorf("permission denied: %s lacks %s", clientID, permAuditRead)
	}

	iter, err := ctx.GetStub().GetStateByRange(prefixAudit, prefixAudit+"~")
	if err != nil {
		return nil, err
	}
	defer iter.Close()

	var records []*AuditRecord
	for iter.HasNext() {
		kv, err := iter.Next()
		if err != nil {
			return nil, err
		}

		target, err := state.AuditRecordTargetAssetID(kv.Value)
		if err != nil || target != assetID {
			continue
		}

		sa := &state.AuditRecord{}
		if err := state.UnmarshalAuditRecord(kv.Value, sa); err != nil {
			continue
		}
		record := fromStateAudit(sa)
		reconstructAuditID(kv.Key, record)
		records = append(records, record)
	}

	return records, nil
}

// QueryAuditLog returns all audit records (paginated via startKey/endKey).
func (c *IAMContract) QueryAuditLog(ctx contractapi.TransactionContextInterface, startKey, endKey string) ([]*AuditRecord, error) {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return nil, fmt.Errorf("failed to get client identity: %w", err)
	}

	hasPerm, err := c.CheckPermission(ctx, clientID, permAuditRead)
	if err != nil {
		return nil, err
	}
	if !hasPerm {
		return nil, fmt.Errorf("permission denied: %s lacks %s", clientID, permAuditRead)
	}

	if startKey == "" {
		startKey = prefixAudit
	}
	if endKey == "" {
		endKey = prefixAudit + "~"
	}

	iter, err := ctx.GetStub().GetStateByRange(startKey, endKey)
	if err != nil {
		return nil, err
	}
	defer iter.Close()

	var records []*AuditRecord
	for iter.HasNext() {
		kv, err := iter.Next()
		if err != nil {
			return nil, err
		}

		sa := &state.AuditRecord{}
		if err := state.UnmarshalAuditRecord(kv.Value, sa); err != nil {
			continue
		}
		record := fromStateAudit(sa)
		reconstructAuditID(kv.Key, record)
		records = append(records, record)
	}

	return records, nil
}
