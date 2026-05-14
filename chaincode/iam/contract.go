package main

import (
	"github.com/hyperledger/fabric-contract-api-go/contractapi"
)

type IAMContract struct {
	contractapi.Contract
}

const (
	prefixRole        = "role:"
	prefixBinding     = "binding:"
	prefixPolicy      = "policy:"
	prefixAsset       = "asset:"
	prefixAudit       = "audit:"
	prefixConfig      = "config:"
	prefixRateLimit   = "ratelimit:"
	prefixRiskFactors = "risk:"
	prefixDeletionReq = "delreq:"

	configKey = "system_config"

	// policyExistsKey is a sentinel key set the first time a policy is
	// created. Its presence lets the ABAC hot path skip the
	// GetStateByRange over all policies when nothing has been defined
	// (the common case in fresh deployments / benchmark workloads).
	policyExistsKey = prefixPolicy + "_exists"

	permAssetRead    = "asset:read"
	permAssetWrite   = "asset:write"
	permAssetDelete  = "asset:delete"
	permRoleManage   = "role:manage"
	permPolicyManage = "policy:manage"
	permAuditRead    = "audit:read"

	rateLimitWindowMinutes = 5
)

func defaultConfig() *SystemConfig {
	return &SystemConfig{
		ResolutionStrategy: StrategyDenyOverrides,
		MaxRiskScore:       0.7,
		DeletionQuorum:     2,
		RateLimitPerMinute: 10,
	}
}
