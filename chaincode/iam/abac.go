package main

import (
	"encoding/json"
	"fmt"
	"math"
	"strconv"
	"strings"

	"github.com/hyperledger/fabric-contract-api-go/contractapi"

	"github.com/redledger/chaincode/iam/state"
)

func (c *IAMContract) CreatePolicy(ctx contractapi.TransactionContextInterface, policyJSON string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if err := c.requirePermission(ctx, clientID, permPolicyManage); err != nil {
		return err
	}

	policy := &Policy{}
	if err := json.Unmarshal([]byte(policyJSON), policy); err != nil {
		return fmt.Errorf("invalid policy JSON: %w", err)
	}

	if policy.ID == "" || policy.Resource == "" || policy.Action == "" {
		return fmt.Errorf("policy must have id, resource, and action")
	}

	existing, err := ctx.GetStub().GetState(prefixPolicy + policy.ID)
	if err != nil {
		return fmt.Errorf("failed to read state: %w", err)
	}
	if existing != nil {
		return fmt.Errorf("policy %s already exists", policy.ID)
	}

	policy.CreatedBy = clientID
	policy.CreatedAt = nowRFC3339()

	data, err := state.MarshalPolicy(toStatePolicy(policy))
	if err != nil {
		return err
	}

	if err := ctx.GetStub().PutState(prefixPolicy+policy.ID, data); err != nil {
		return err
	}

	// Mark that at least one policy now exists. Idempotent: PutState the
	// sentinel unconditionally; the state DB collapses it to one value.
	if err := ctx.GetStub().PutState(policyExistsKey, []byte{'1'}); err != nil {
		return err
	}

	return c.writeAudit(ctx, "policy_created", policy.ID, "", fmt.Sprintf("resource=%s action=%s effect=%s", policy.Resource, policy.Action, policy.Effect))
}

func (c *IAMContract) UpdatePolicy(ctx contractapi.TransactionContextInterface, policyJSON string) error {
	clientID, err := ctx.GetClientIdentity().GetID()
	if err != nil {
		return fmt.Errorf("failed to get client identity: %w", err)
	}

	if err := c.requirePermission(ctx, clientID, permPolicyManage); err != nil {
		return err
	}

	policy := &Policy{}
	if err := json.Unmarshal([]byte(policyJSON), policy); err != nil {
		return fmt.Errorf("invalid policy JSON: %w", err)
	}

	existing, err := ctx.GetStub().GetState(prefixPolicy + policy.ID)
	if err != nil {
		return fmt.Errorf("failed to read state: %w", err)
	}
	if existing == nil {
		return fmt.Errorf("policy %s not found", policy.ID)
	}

	policy.CreatedBy = clientID
	policy.CreatedAt = nowRFC3339()

	data, err := state.MarshalPolicy(toStatePolicy(policy))
	if err != nil {
		return err
	}

	if err := ctx.GetStub().PutState(prefixPolicy+policy.ID, data); err != nil {
		return err
	}

	return c.writeAudit(ctx, "policy_updated", policy.ID, "", fmt.Sprintf("by=%s", clientID))
}

func (c *IAMContract) GetPolicy(ctx contractapi.TransactionContextInterface, id string) (*Policy, error) {
	data, err := ctx.GetStub().GetState(prefixPolicy + id)
	if err != nil {
		return nil, fmt.Errorf("failed to read state: %w", err)
	}
	if data == nil {
		return nil, fmt.Errorf("policy %s not found", id)
	}

	sp := &state.Policy{}
	if err := state.UnmarshalPolicy(data, sp); err != nil {
		return nil, err
	}
	return fromStatePolicy(sp), nil
}

// EvaluatePolicy evaluates all policies for a given resource+action against subject attributes.
// Uses the resolution strategy from system config to resolve conflicts.
func (c *IAMContract) EvaluatePolicy(ctx contractapi.TransactionContextInterface, resource, action, subjectJSON string) (bool, error) {
	subject := &SubjectAttributes{}
	if err := json.Unmarshal([]byte(subjectJSON), subject); err != nil {
		return false, fmt.Errorf("invalid subject JSON: %w", err)
	}

	config, err := c.getConfig(ctx)
	if err != nil {
		return false, err
	}

	if subject.RiskScore > config.MaxRiskScore {
		return false, nil
	}

	policies, err := c.getPoliciesForResourceAction(ctx, resource, action)
	if err != nil {
		return false, err
	}

	if len(policies) == 0 {
		return false, nil
	}

	return resolveConflicts(policies, subject, config.ResolutionStrategy), nil
}

// ComputeRiskScore computes a risk score from 0.0-1.0 based on weighted factors.
//
// The risk score formula:
//   score = w1*min(failedAuth/5, 1.0) + w2*unusualPattern + w3*sigmoid(hoursSinceAccess)
//           + w4*newLocation + w5*min(concurrentSessions/3, 1.0)
//
// Weights: w1=0.25, w2=0.20, w3=0.15, w4=0.25, w5=0.15
func (c *IAMContract) ComputeRiskScore(ctx contractapi.TransactionContextInterface, userID string, factorsJSON string) (*RiskFactors, error) {
	factors := &RiskFactors{}
	if err := json.Unmarshal([]byte(factorsJSON), factors); err != nil {
		return nil, fmt.Errorf("invalid factors JSON: %w", err)
	}

	failedAuthNorm := math.Min(float64(factors.FailedAuthAttempts)/5.0, 1.0)
	var unusualNorm float64
	if factors.UnusualAccessPattern {
		unusualNorm = 1.0
	}
	timeFactor := 1.0 / (1.0 + math.Exp(-0.1*(float64(factors.TimeSinceLastAccess)-48)))
	var newLocNorm float64
	if factors.AccessFromNewLocation {
		newLocNorm = 1.0
	}
	sessionsNorm := math.Min(float64(factors.ConcurrentSessions)/3.0, 1.0)

	factors.Score = 0.25*failedAuthNorm + 0.20*unusualNorm + 0.15*timeFactor + 0.25*newLocNorm + 0.15*sessionsNorm
	factors.Score = math.Round(factors.Score*1000) / 1000

	data, err := state.MarshalRiskFactors(toStateRisk(factors))
	if err != nil {
		return nil, err
	}
	if err := ctx.GetStub().PutState(prefixRiskFactors+userID, data); err != nil {
		return nil, err
	}

	return factors, nil
}

func (c *IAMContract) getPoliciesForResourceAction(ctx contractapi.TransactionContextInterface, resource, action string) ([]*Policy, error) {
	// Fast path: if no policy has ever been created on this channel, skip
	// the range scan entirely. This is the common case on fresh ledgers and
	// benchmark workloads where ABAC is unused.
	exists, err := ctx.GetStub().GetState(policyExistsKey)
	if err != nil {
		return nil, err
	}
	if exists == nil {
		return nil, nil
	}

	iter, err := ctx.GetStub().GetStateByRange(prefixPolicy, prefixPolicy+"~")
	if err != nil {
		return nil, err
	}
	defer iter.Close()

	var matched []*Policy
	for iter.HasNext() {
		kv, err := iter.Next()
		if err != nil {
			return nil, err
		}
		// The existence sentinel lives under prefixPolicy; skip it explicitly.
		if kv.Key == policyExistsKey {
			continue
		}
		sp := &state.Policy{}
		if err := state.UnmarshalPolicy(kv.Value, sp); err != nil {
			continue
		}
		if matchResource(sp.Resource, resource) && matchAction(sp.Action, action) {
			matched = append(matched, fromStatePolicy(sp))
		}
	}
	return matched, nil
}

func matchResource(pattern, resource string) bool {
	if pattern == "*" {
		return true
	}
	if strings.HasSuffix(pattern, "*") {
		return strings.HasPrefix(resource, strings.TrimSuffix(pattern, "*"))
	}
	return pattern == resource
}

func matchAction(pattern, action string) bool {
	if pattern == "*" {
		return true
	}
	return pattern == action
}

func evaluateConditions(conditions []AttributeCondition, subject *SubjectAttributes) bool {
	for _, cond := range conditions {
		if !evaluateSingleCondition(cond, subject) {
			return false
		}
	}
	return true
}

func evaluateSingleCondition(cond AttributeCondition, subject *SubjectAttributes) bool {
	var actualValue string
	switch cond.Attribute {
	case "security_clearance":
		actualValue = strconv.Itoa(subject.SecurityClearance)
	case "geographic_region":
		actualValue = subject.GeographicRegion
	case "department":
		actualValue = subject.Department
	case "risk_score":
		actualValue = strconv.FormatFloat(subject.RiskScore, 'f', 3, 64)
	default:
		return false
	}

	switch cond.Operator {
	case "eq":
		return actualValue == cond.Value
	case "neq":
		return actualValue != cond.Value
	case "gt":
		return compareNumeric(actualValue, cond.Value) > 0
	case "gte":
		return compareNumeric(actualValue, cond.Value) >= 0
	case "lt":
		return compareNumeric(actualValue, cond.Value) < 0
	case "lte":
		return compareNumeric(actualValue, cond.Value) <= 0
	case "in":
		for _, v := range strings.Split(cond.Value, ",") {
			if strings.TrimSpace(v) == actualValue {
				return true
			}
		}
		return false
	case "contains":
		return strings.Contains(actualValue, cond.Value)
	default:
		return false
	}
}

func compareNumeric(a, b string) int {
	fa, errA := strconv.ParseFloat(a, 64)
	fb, errB := strconv.ParseFloat(b, 64)
	if errA != nil || errB != nil {
		return strings.Compare(a, b)
	}
	if fa < fb {
		return -1
	}
	if fa > fb {
		return 1
	}
	return 0
}

func resolveConflicts(policies []*Policy, subject *SubjectAttributes, strategy PolicyResolutionStrategy) bool {
	type evaluated struct {
		effect   PolicyEffect
		priority int
	}

	var results []evaluated
	for _, p := range policies {
		if evaluateConditions(p.Conditions, subject) {
			results = append(results, evaluated{effect: p.Effect, priority: p.Priority})
		}
	}

	if len(results) == 0 {
		return false
	}

	switch strategy {
	case StrategyDenyOverrides:
		for _, r := range results {
			if r.effect == PolicyEffectDeny {
				return false
			}
		}
		return true

	case StrategyPermitOverrides:
		for _, r := range results {
			if r.effect == PolicyEffectAllow {
				return true
			}
		}
		return false

	case StrategyFirstApplicable:
		best := results[0]
		for _, r := range results[1:] {
			if r.priority > best.priority {
				best = r
			}
		}
		return best.effect == PolicyEffectAllow

	default:
		return false
	}
}

func (c *IAMContract) getConfig(ctx contractapi.TransactionContextInterface) (*SystemConfig, error) {
	data, err := ctx.GetStub().GetState(prefixConfig + configKey)
	if err != nil {
		return nil, err
	}
	if data == nil {
		return defaultConfig(), nil
	}
	sc := &state.SystemConfig{}
	if err := state.UnmarshalSystemConfig(data, sc); err != nil {
		return nil, err
	}
	return fromStateConfig(sc), nil
}

func (c *IAMContract) UpdateConfig(ctx contractapi.TransactionContextInterface, configJSON string) error {
	config := &SystemConfig{}
	if err := json.Unmarshal([]byte(configJSON), config); err != nil {
		return fmt.Errorf("invalid config JSON: %w", err)
	}

	data, err := state.MarshalSystemConfig(toStateConfig(config))
	if err != nil {
		return err
	}

	return ctx.GetStub().PutState(prefixConfig+configKey, data)
}
