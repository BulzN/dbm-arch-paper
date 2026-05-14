package main

import (
	"fmt"

	"github.com/hyperledger/fabric-contract-api-go/contractapi"

	"github.com/redledger/chaincode/iam/state"
)

func (c *IAMContract) CreateRole(ctx contractapi.TransactionContextInterface, id, name string, permissions []string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if !c.isBootstrap(ctx) {
		if err := c.requirePermission(ctx, clientID, permRoleManage); err != nil {
			return err
		}
	}

	existing, err := ctx.GetStub().GetState(prefixRole + id)
	if err != nil {
		return fmt.Errorf("failed to read state: %w", err)
	}
	if existing != nil {
		return fmt.Errorf("role %s already exists", id)
	}

	data, err := state.MarshalRole(&state.Role{
		ID:          id,
		Name:        name,
		Permissions: permissions,
		CreatedBy:   clientID,
		CreatedAt:   nowRFC3339(),
	})
	if err != nil {
		return err
	}

	if err := ctx.GetStub().PutState(prefixRole+id, data); err != nil {
		return err
	}

	return c.writeAudit(ctx, "role_created", id, "", fmt.Sprintf("role=%s perms=%v", name, permissions))
}

func (c *IAMContract) GetRole(ctx contractapi.TransactionContextInterface, id string) (*Role, error) {
	data, err := ctx.GetStub().GetState(prefixRole + id)
	if err != nil {
		return nil, fmt.Errorf("failed to read state: %w", err)
	}
	if data == nil {
		return nil, fmt.Errorf("role %s not found", id)
	}

	sr := &state.Role{}
	if err := state.UnmarshalRole(data, sr); err != nil {
		return nil, err
	}
	return fromStateRole(sr), nil
}

func (c *IAMContract) AssignRole(ctx contractapi.TransactionContextInterface, userID, roleID string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if !c.isBootstrap(ctx) {
		if err := c.requirePermission(ctx, clientID, permRoleManage); err != nil {
			return err
		}
	}

	roleData, err := ctx.GetStub().GetState(prefixRole + roleID)
	if err != nil || roleData == nil {
		return fmt.Errorf("role %s not found", roleID)
	}

	bindingKey := prefixBinding + userID + ":" + roleID
	existing, err := ctx.GetStub().GetState(bindingKey)
	if err != nil {
		return fmt.Errorf("failed to read state: %w", err)
	}
	if existing != nil {
		return fmt.Errorf("user %s already has role %s", userID, roleID)
	}

	data, err := state.MarshalRoleBinding(&state.RoleBinding{
		UserID:    userID,
		RoleID:    roleID,
		GrantedBy: clientID,
		GrantedAt: nowRFC3339(),
	})
	if err != nil {
		return err
	}

	if err := ctx.GetStub().PutState(bindingKey, data); err != nil {
		return err
	}

	return c.writeAudit(ctx, "role_assigned", userID, "", fmt.Sprintf("role=%s by=%s", roleID, clientID))
}

func (c *IAMContract) RevokeRole(ctx contractapi.TransactionContextInterface, userID, roleID string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if err := c.requirePermission(ctx, clientID, permRoleManage); err != nil {
		return err
	}

	bindingKey := prefixBinding + userID + ":" + roleID
	existing, err := ctx.GetStub().GetState(bindingKey)
	if err != nil {
		return fmt.Errorf("failed to read state: %w", err)
	}
	if existing == nil {
		return fmt.Errorf("binding not found for user %s role %s", userID, roleID)
	}

	if err := ctx.GetStub().DelState(bindingKey); err != nil {
		return err
	}

	return c.writeAudit(ctx, "role_revoked", userID, "", fmt.Sprintf("role=%s by=%s", roleID, clientID))
}

// CheckPermission is a COLD PATH intended for external queries and admin
// introspection. Internal handlers MUST NOT call this from invoke paths
// that also evaluate ABAC -- use authorize()/authorizeCached() from
// auth.go instead, which scans bindings+roles once and serves both RBAC
// and ABAC in a single pass. The duplicated scan (this function +
// enforceABAC) was the dominant per-invoke chaincode cost before the
// auth.go refactor; do not reintroduce it.
//
// The zero-copy helpers state.BindingRoleID and state.RoleHasPermission
// skip the full Go-struct decode (no []string alloc, no binding struct)
// so this path is fast enough for hot external callers that cannot use
// authorize() directly.
func (c *IAMContract) CheckPermission(ctx contractapi.TransactionContextInterface, userID, permission string) (bool, error) {
	iter, err := ctx.GetStub().GetStateByRange(prefixBinding+userID+":", prefixBinding+userID+";")
	if err != nil {
		return false, fmt.Errorf("failed to query bindings: %w", err)
	}
	defer iter.Close()

	for iter.HasNext() {
		kv, err := iter.Next()
		if err != nil {
			return false, err
		}

		roleID, err := state.BindingRoleID(kv.Value)
		if err != nil || roleID == "" {
			continue
		}

		roleData, err := ctx.GetStub().GetState(prefixRole + roleID)
		if err != nil || roleData == nil {
			continue
		}

		ok, err := state.RoleHasPermission(roleData, permission)
		if err != nil {
			continue
		}
		if ok {
			return true, nil
		}
	}

	return false, nil
}

func (c *IAMContract) getUserRoles(ctx contractapi.TransactionContextInterface, userID string) ([]string, error) {
	iter, err := ctx.GetStub().GetStateByRange(prefixBinding+userID+":", prefixBinding+userID+";")
	if err != nil {
		return nil, err
	}
	defer iter.Close()

	var roles []string
	for iter.HasNext() {
		kv, err := iter.Next()
		if err != nil {
			return nil, err
		}
		roleID, err := state.BindingRoleID(kv.Value)
		if err != nil || roleID == "" {
			continue
		}
		roles = append(roles, roleID)
	}
	return roles, nil
}

// isBootstrap returns true if no role bindings exist yet (first-time setup).
// Using bindings (not just roles) avoids the chicken-and-egg where creating
// the first role makes it impossible for anyone to be granted that role.
func (c *IAMContract) isBootstrap(ctx contractapi.TransactionContextInterface) bool {
	iter, err := ctx.GetStub().GetStateByRange(prefixBinding, prefixBinding+"~")
	if err != nil {
		return true
	}
	defer iter.Close()
	return !iter.HasNext()
}
