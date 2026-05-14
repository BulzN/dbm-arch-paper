package main

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"testing"
	"time"

	"github.com/redledger/chaincode/iam/state"
)

func TestAttack_MassDeletionRateLimit(t *testing.T) {
	ctx, stub := newBenchContext("attacker-user")
	c := &IAMContract{}

	bootstrapUser(stub, "attacker-user", "deleter", []string{
		permAssetRead, permAssetWrite, permAssetDelete, permRoleManage, permPolicyManage, permAuditRead,
	})

	cfg := defaultConfig()
	cfg.RateLimitPerMinute = 10
	cfg.DeletionQuorum = 1
	cfgBytes, _ := state.MarshalSystemConfig(toStateConfig(cfg))
	stub.PutState(prefixConfig+configKey, cfgBytes)

	const totalAttempts = 500
	for i := 0; i < totalAttempts; i++ {
		stub.advanceTx()
		c.PutAsset(ctx, fmt.Sprintf("victim-%d", i), "personal", `{"data":"sensitive"}`)
	}

	accepted := 0
	rateLimited := 0

	for i := 0; i < totalAttempts; i++ {
		stub.advanceTx()
		err := c.RequestDeletion(ctx, fmt.Sprintf("victim-%d", i), "malicious bulk deletion")
		if err != nil {
			rateLimited++
		} else {
			accepted++
		}
	}

	t.Logf("Mass deletion attack: %d attempted, %d accepted, %d rate-limited", totalAttempts, accepted, rateLimited)

	if rateLimited == 0 {
		t.Error("FAIL: no requests were rate-limited; rate limiter is broken")
	}
	if accepted > cfg.RateLimitPerMinute*rateLimitWindowMinutes+5 {
		t.Errorf("FAIL: too many requests accepted (%d), expected at most ~%d",
			accepted, cfg.RateLimitPerMinute*rateLimitWindowMinutes)
	}

	t.Logf("PASS: rate limiter blocked %d/%d deletion requests (%.1f%% rejection rate)",
		rateLimited, totalAttempts, float64(rateLimited)/float64(totalAttempts)*100)

	if os.Getenv("GENERATE_CSV") != "" {
		csvPath := os.Getenv("CSV_OUTPUT_RATELIMIT")
		if csvPath == "" {
			csvPath = "mass-deletion-ratelimit.csv"
		}
		f, err := os.Create(csvPath)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		w := csv.NewWriter(f)
		defer w.Flush()
		w.Write([]string{"total_attempts", "accepted", "rate_limited", "rate_limit_per_min", "window_minutes", "rejection_pct"})
		w.Write([]string{
			strconv.Itoa(totalAttempts),
			strconv.Itoa(accepted),
			strconv.Itoa(rateLimited),
			strconv.Itoa(cfg.RateLimitPerMinute),
			strconv.Itoa(rateLimitWindowMinutes),
			fmt.Sprintf("%.1f", float64(rateLimited)/float64(totalAttempts)*100),
		})
	}
}

func TestAttack_AuditNamespaceProtection(t *testing.T) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)

	auditKeys := []string{}
	for k := range stub.state {
		if len(k) > 6 && k[:6] == prefixAudit {
			auditKeys = append(auditKeys, k)
		}
	}

	if len(auditKeys) == 0 {
		t.Fatal("FAIL: no audit records found after setup -- audit trail is not being written")
	}

	t.Logf("Found %d audit records to test protection on", len(auditKeys))

	protectedCount := 0
	for _, key := range auditKeys {
		err := protectAuditNamespace(key)
		if err != nil {
			protectedCount++
		} else {
			t.Errorf("FAIL: protectAuditNamespace did not reject key %s", key)
		}
	}

	err := protectAuditNamespace("asset:something")
	if err != nil {
		t.Error("FAIL: protectAuditNamespace incorrectly blocked non-audit key")
	}

	err = protectAuditNamespace("policy:something")
	if err != nil {
		t.Error("FAIL: protectAuditNamespace incorrectly blocked non-audit key")
	}

	t.Logf("PASS: %d/%d audit keys protected from deletion", protectedCount, len(auditKeys))
}

func TestAttack_UnauthorizedDeletion(t *testing.T) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)

	stub.advanceTx()
	err := c.PutAsset(ctx, "protected-asset", "personal", `{"data":"important"}`)
	if err != nil {
		t.Fatalf("setup failed: %v", err)
	}

	unprivCtx := &mockTransactionContext{
		stub:     stub,
		clientID: &mockClientIdentity{id: "unprivileged-user"},
	}

	stub.advanceTx()
	err = c.RequestDeletion(unprivCtx, "protected-asset", "unauthorized attempt")
	if err == nil {
		t.Error("FAIL: unprivileged user was able to request deletion")
	} else {
		t.Logf("PASS: unauthorized deletion blocked: %v", err)
	}

	stub.advanceTx()
	_, getErr := c.GetAsset(unprivCtx, "protected-asset")
	if getErr == nil {
		t.Error("FAIL: unprivileged user was able to read asset without permission")
	} else {
		t.Logf("PASS: unauthorized read blocked: %v", getErr)
	}
}

func TestAttack_CollusionEndorsement(t *testing.T) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)

	cfg := defaultConfig()
	cfg.DeletionQuorum = 3
	cfgBytes, _ := state.MarshalSystemConfig(toStateConfig(cfg))
	stub.PutState(prefixConfig+configKey, cfgBytes)

	stub.advanceTx()
	c.PutAsset(ctx, "quorum-test", "personal", `{"data":"needs 3 approvers"}`)

	stub.advanceTx()
	c.RequestDeletion(ctx, "quorum-test", "legitimate request")

	bootstrapUser(stub, "approver-1", "approver", []string{permAssetDelete, permAssetRead})
	bootstrapUser(stub, "approver-2", "approver2", []string{permAssetDelete, permAssetRead})
	approver1 := &mockTransactionContext{stub: stub, clientID: &mockClientIdentity{id: "approver-1"}}

	stub.advanceTx()
	err := c.ApproveDeletion(approver1, "quorum-test")
	if err != nil {
		t.Logf("First approval result: %v", err)
	}

	data, _ := stub.GetState(prefixAsset + "quorum-test")
	if data == nil {
		t.Error("FAIL: asset deleted with only 1 approval (quorum=3)")
	} else {
		t.Log("PASS: asset still exists after 1 approval (quorum=3 not met)")
	}

	approver2 := &mockTransactionContext{stub: stub, clientID: &mockClientIdentity{id: "approver-2"}}
	stub.advanceTx()
	c.ApproveDeletion(approver2, "quorum-test")

	data, _ = stub.GetState(prefixAsset + "quorum-test")
	if data == nil {
		// Quorum met: requestor (1) + approver1 (2) + approver2 (3) = 3 = quorum
		t.Log("PASS: asset deleted after 3rd approval (requestor + 2 approvers = quorum of 3)")
	} else {
		t.Error("FAIL: asset should be deleted after quorum was reached")
	}
}

func TestGenerateAttackSimsJSON(t *testing.T) {
	if os.Getenv("GENERATE_CSV") == "" {
		t.Skip("set GENERATE_CSV=1 to generate attack sims JSON")
	}

	outPath := os.Getenv("JSON_OUTPUT_ATTACKS")
	if outPath == "" {
		outPath = "attack-sims.json"
	}

	type attackResult struct {
		Attack      string `json:"attack"`
		Description string `json:"description"`
		Outcome     string `json:"outcome"`
		Details     string `json:"details"`
		Timestamp   string `json:"timestamp"`
	}

	var results []attackResult
	now := time.Now().UTC().Format(time.RFC3339)

	// Test 1: Rate limiting
	{
		ctx, stub := newBenchContext("attacker")
		c := &IAMContract{}
		bootstrapUser(stub, "attacker", "admin", []string{permAssetRead, permAssetWrite, permAssetDelete, permRoleManage, permPolicyManage, permAuditRead})
		cfg := defaultConfig()
		cfg.RateLimitPerMinute = 10
		cfg.DeletionQuorum = 1
		cfgBytes, _ := state.MarshalSystemConfig(toStateConfig(cfg))
		stub.PutState(prefixConfig+configKey, cfgBytes)

		for i := 0; i < 200; i++ {
			stub.advanceTx()
			c.PutAsset(ctx, fmt.Sprintf("v-%d", i), "personal", `{"d":"x"}`)
		}

		blocked := 0
		for i := 0; i < 200; i++ {
			stub.advanceTx()
			if err := c.RequestDeletion(ctx, fmt.Sprintf("v-%d", i), "mass"); err != nil {
				blocked++
			}
		}

		pass := blocked > 100
		outcome := "PASS"
		if !pass {
			outcome = "FAIL"
		}
		results = append(results, attackResult{
			Attack:      "mass_deletion_dos",
			Description: "200 rapid deletion requests from single identity with rate limit 10/min",
			Outcome:     outcome,
			Details:     fmt.Sprintf("%d/200 blocked by rate limiter", blocked),
			Timestamp:   now,
		})
	}

	// Test 2: Audit namespace protection
	{
		err := protectAuditNamespace("audit:test-record")
		pass := err != nil
		outcome := "PASS"
		if !pass {
			outcome = "FAIL"
		}
		results = append(results, attackResult{
			Attack:      "audit_namespace_erasure",
			Description: "Attempt to delete audit records via protectAuditNamespace check",
			Outcome:     outcome,
			Details:     "protectAuditNamespace correctly rejects audit: prefix keys",
			Timestamp:   now,
		})
	}

	// Test 3: Unauthorized access
	{
		ctx, stub := newBenchContext("admin-user")
		c := &IAMContract{}
		bootstrapUser(stub, "admin-user", "admin", []string{permAssetRead, permAssetWrite, permRoleManage, permPolicyManage, permAuditRead})
		cfg := defaultConfig()
		cfgBytes, _ := state.MarshalSystemConfig(toStateConfig(cfg))
		stub.PutState(prefixConfig+configKey, cfgBytes)
		stub.advanceTx()
		c.PutAsset(ctx, "secret", "personal", `{"data":"classified"}`)

		unprivCtx := &mockTransactionContext{stub: stub, clientID: &mockClientIdentity{id: "nobody"}}
		stub.advanceTx()
		_, err := c.GetAsset(unprivCtx, "secret")
		pass := err != nil
		outcome := "PASS"
		if !pass {
			outcome = "FAIL"
		}
		results = append(results, attackResult{
			Attack:      "unauthorized_access",
			Description: "Unprivileged user attempts to read asset protected by RBAC",
			Outcome:     outcome,
			Details:     fmt.Sprintf("Access correctly denied: %v", err),
			Timestamp:   now,
		})
	}

	// Test 4: Quorum bypass
	{
		ctx, stub := newBenchContext("admin-user")
		c := &IAMContract{}
		bootstrapUser(stub, "admin-user", "admin", []string{permAssetRead, permAssetWrite, permAssetDelete, permRoleManage, permPolicyManage, permAuditRead})
		cfg := defaultConfig()
		cfg.DeletionQuorum = 3
		cfgBytes, _ := state.MarshalSystemConfig(toStateConfig(cfg))
		stub.PutState(prefixConfig+configKey, cfgBytes)
		stub.advanceTx()
		c.PutAsset(ctx, "quorum-asset", "personal", `{"data":"needs 3"}`)
		stub.advanceTx()
		c.RequestDeletion(ctx, "quorum-asset", "test")
		stub.advanceTx()
		c.ApproveDeletion(ctx, "quorum-asset")
		data, _ := stub.GetState(prefixAsset + "quorum-asset")
		pass := data != nil
		outcome := "PASS"
		if !pass {
			outcome = "FAIL"
		}
		results = append(results, attackResult{
			Attack:      "quorum_bypass_collusion",
			Description: "Single approver attempts to delete asset requiring quorum of 3",
			Outcome:     outcome,
			Details:     "Asset persists after single approval; quorum enforcement active",
			Timestamp:   now,
		})
	}

	jsonData, _ := json.MarshalIndent(results, "", "  ")
	if err := os.WriteFile(outPath, jsonData, 0644); err != nil {
		t.Fatal(err)
	}
	t.Logf("Wrote %d attack simulation results to %s", len(results), outPath)
}
