package main

import (
	"crypto/x509"
	"encoding/csv"
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strconv"
	"testing"
	"time"

	"github.com/golang/protobuf/ptypes/timestamp"
	"github.com/hyperledger/fabric-chaincode-go/pkg/cid"
	"github.com/hyperledger/fabric-chaincode-go/shim"
	"github.com/hyperledger/fabric-protos-go/ledger/queryresult"
	pb "github.com/hyperledger/fabric-protos-go/peer"

	"github.com/redledger/chaincode/iam/state"
)

// --- Minimal mock ChaincodeStubInterface ---

type mockStub struct {
	state   map[string][]byte
	txID    string
	txCount int
}

func newMockStub() *mockStub {
	return &mockStub{state: make(map[string][]byte), txID: "tx-0"}
}

func (m *mockStub) advanceTx() {
	m.txCount++
	m.txID = fmt.Sprintf("tx-%d", m.txCount)
}

func (m *mockStub) GetState(key string) ([]byte, error)   { return m.state[key], nil }
func (m *mockStub) PutState(key string, val []byte) error  { m.state[key] = val; return nil }
func (m *mockStub) DelState(key string) error              { delete(m.state, key); return nil }
func (m *mockStub) GetTxID() string                        { return m.txID }
func (m *mockStub) GetChannelID() string                   { return "iam-channel" }

func (m *mockStub) GetStateByRange(startKey, endKey string) (shim.StateQueryIteratorInterface, error) {
	var keys []string
	for k := range m.state {
		if k >= startKey && k < endKey {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	items := make([]*queryresult.KV, 0, len(keys))
	for _, k := range keys {
		items = append(items, &queryresult.KV{Key: k, Value: m.state[k]})
	}
	return &mockIterator{items: items}, nil
}

func (m *mockStub) GetHistoryForKey(string) (shim.HistoryQueryIteratorInterface, error) {
	return &mockHistoryIterator{}, nil
}

func (m *mockStub) GetTxTimestamp() (*timestamp.Timestamp, error)   { return &timestamp.Timestamp{Seconds: time.Now().Unix()}, nil }
func (m *mockStub) GetArgs() [][]byte                               { return nil }
func (m *mockStub) GetStringArgs() []string                         { return nil }
func (m *mockStub) GetFunctionAndParameters() (string, []string)    { return "", nil }
func (m *mockStub) GetArgsSlice() ([]byte, error)                   { return nil, nil }
func (m *mockStub) InvokeChaincode(string, [][]byte, string) pb.Response { return pb.Response{Status: 200} }
func (m *mockStub) SetStateValidationParameter(string, []byte) error     { return nil }
func (m *mockStub) GetStateValidationParameter(string) ([]byte, error)   { return nil, nil }
func (m *mockStub) GetStateByPartialCompositeKey(string, []string) (shim.StateQueryIteratorInterface, error) {
	return &mockIterator{}, nil
}
func (m *mockStub) GetStateByRangeWithPagination(string, string, int32, string) (shim.StateQueryIteratorInterface, *pb.QueryResponseMetadata, error) {
	return &mockIterator{}, nil, nil
}
func (m *mockStub) GetStateByPartialCompositeKeyWithPagination(string, []string, int32, string) (shim.StateQueryIteratorInterface, *pb.QueryResponseMetadata, error) {
	return &mockIterator{}, nil, nil
}
func (m *mockStub) CreateCompositeKey(string, []string) (string, error) { return "", nil }
func (m *mockStub) SplitCompositeKey(string) (string, []string, error)  { return "", nil, nil }
func (m *mockStub) GetQueryResult(string) (shim.StateQueryIteratorInterface, error) {
	return &mockIterator{}, nil
}
func (m *mockStub) GetQueryResultWithPagination(string, int32, string) (shim.StateQueryIteratorInterface, *pb.QueryResponseMetadata, error) {
	return &mockIterator{}, nil, nil
}
func (m *mockStub) SetEvent(string, []byte) error                            { return nil }
func (m *mockStub) GetBinding() ([]byte, error)                              { return nil, nil }
func (m *mockStub) GetDecorations() map[string][]byte                        { return nil }
func (m *mockStub) GetSignedProposal() (*pb.SignedProposal, error)           { return nil, nil }
func (m *mockStub) GetCreator() ([]byte, error)                              { return nil, nil }
func (m *mockStub) GetTransient() (map[string][]byte, error)                 { return nil, nil }
func (m *mockStub) PutPrivateData(string, string, []byte) error              { return nil }
func (m *mockStub) GetPrivateData(string, string) ([]byte, error)            { return nil, nil }
func (m *mockStub) GetPrivateDataByRange(string, string, string) (shim.StateQueryIteratorInterface, error) {
	return &mockIterator{}, nil
}
func (m *mockStub) GetPrivateDataByPartialCompositeKey(string, string, []string) (shim.StateQueryIteratorInterface, error) {
	return &mockIterator{}, nil
}
func (m *mockStub) GetPrivateDataQueryResult(string, string) (shim.StateQueryIteratorInterface, error) {
	return &mockIterator{}, nil
}
func (m *mockStub) GetPrivateDataHash(string, string) ([]byte, error)                    { return nil, nil }
func (m *mockStub) GetPrivateDataValidationParameter(string, string) ([]byte, error)     { return nil, nil }
func (m *mockStub) SetPrivateDataValidationParameter(string, string, []byte) error        { return nil }
func (m *mockStub) DelPrivateData(string, string) error                                   { return nil }
func (m *mockStub) PurgePrivateData(string, string) error                                 { return nil }

// --- Mock iterators ---

type mockIterator struct {
	items []*queryresult.KV
	pos   int
}

func (it *mockIterator) HasNext() bool { return it.pos < len(it.items) }
func (it *mockIterator) Close() error  { return nil }
func (it *mockIterator) Next() (*queryresult.KV, error) {
	if it.pos >= len(it.items) {
		return nil, fmt.Errorf("no more items")
	}
	item := it.items[it.pos]
	it.pos++
	return item, nil
}

type mockHistoryIterator struct{}

func (it *mockHistoryIterator) HasNext() bool                               { return false }
func (it *mockHistoryIterator) Close() error                                { return nil }
func (it *mockHistoryIterator) Next() (*queryresult.KeyModification, error) { return nil, fmt.Errorf("empty") }

// --- Mock client identity ---

type mockClientIdentity struct{ id string }

func (ci *mockClientIdentity) GetID() (string, error)                            { return ci.id, nil }
func (ci *mockClientIdentity) GetMSPID() (string, error)                         { return "Org1MSP", nil }
func (ci *mockClientIdentity) GetAttributeValue(string) (string, bool, error)    { return "", false, nil }
func (ci *mockClientIdentity) AssertAttributeValue(string, string) error         { return nil }
func (ci *mockClientIdentity) GetX509Certificate() (*x509.Certificate, error)    { return nil, nil }

var _ cid.ClientIdentity = (*mockClientIdentity)(nil)

// --- Mock transaction context ---

type mockTransactionContext struct {
	stub     *mockStub
	clientID *mockClientIdentity
}

func (ctx *mockTransactionContext) GetStub() shim.ChaincodeStubInterface { return ctx.stub }
func (ctx *mockTransactionContext) GetClientIdentity() cid.ClientIdentity { return ctx.clientID }

func newBenchContext(clientIDStr string) (*mockTransactionContext, *mockStub) {
	s := newMockStub()
	return &mockTransactionContext{stub: s, clientID: &mockClientIdentity{id: clientIDStr}}, s
}

// --- State setup ---

func bootstrapUser(stub *mockStub, userID, roleID string, perms []string) {
	roleBytes, _ := state.MarshalRole(&state.Role{
		ID: roleID, Name: roleID, Permissions: perms,
		CreatedBy: "bootstrap", CreatedAt: nowRFC3339(),
	})
	stub.PutState(prefixRole+roleID, roleBytes)

	bindingBytes, _ := state.MarshalRoleBinding(&state.RoleBinding{
		UserID: userID, RoleID: roleID,
		GrantedBy: "bootstrap", GrantedAt: nowRFC3339(),
	})
	stub.PutState(prefixBinding+userID+":"+roleID, bindingBytes)
}

func setupIAMState(ctx *mockTransactionContext, stub *mockStub, c *IAMContract) {
	bootstrapUser(stub, ctx.clientID.id, "admin", []string{
		permAssetRead, permAssetWrite, permAssetDelete, permRoleManage, permPolicyManage, permAuditRead,
	})

	cfg := defaultConfig()
	cfgBytes, _ := state.MarshalSystemConfig(toStateConfig(cfg))
	stub.PutState(prefixConfig+configKey, cfgBytes)

	for i := 0; i < 100; i++ {
		stub.advanceTx()
		c.PutAsset(ctx, fmt.Sprintf("asset-%03d", i), "personal",
			fmt.Sprintf(`{"name":"user%d","email":"u%d@example.com"}`, i, i))
	}
}

// --- Go benchmarks ---

func BenchmarkWorkflow_CreateRole(b *testing.B) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stub.advanceTx()
		c.CreateRole(ctx, fmt.Sprintf("role-bench-%d", i), "Bench Role", []string{"asset:read"})
	}
}

func BenchmarkWorkflow_AssignRole(b *testing.B) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stub.advanceTx()
		c.AssignRole(ctx, fmt.Sprintf("user-bench-%d", i), "admin")
	}
}

func BenchmarkWorkflow_PutAsset(b *testing.B) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stub.advanceTx()
		c.PutAsset(ctx, fmt.Sprintf("bench-asset-%d", i), "personal",
			fmt.Sprintf(`{"name":"b%d","email":"b%d@example.com"}`, i, i))
	}
}

func BenchmarkWorkflow_GetAsset(b *testing.B) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stub.advanceTx()
		c.GetAsset(ctx, fmt.Sprintf("asset-%03d", i%100))
	}
}

func BenchmarkWorkflow_AuditQuery(b *testing.B) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stub.advanceTx()
		c.QueryAuditByAsset(ctx, fmt.Sprintf("asset-%03d", i%100))
	}
}

func BenchmarkWorkflow_RiskScore(b *testing.B) {
	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)
	factors := `{"failed_auth_attempts":2,"unusual_access_pattern":false,"time_since_last_access_hours":12,"access_from_new_location":false,"concurrent_sessions":1}`
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		stub.advanceTx()
		c.ComputeRiskScore(ctx, "admin-user", factors)
	}
}

// --- CSV generation test ---

func TestGenerateWorkflowCSV(t *testing.T) {
	if os.Getenv("GENERATE_CSV") == "" {
		t.Skip("set GENERATE_CSV=1 to run workflow measurements")
	}

	outPath := os.Getenv("CSV_OUTPUT")
	if outPath == "" {
		outPath = "iam-workflows.csv"
	}

	ctx, stub := newBenchContext("admin-user")
	c := &IAMContract{}
	setupIAMState(ctx, stub, c)

	cfg := defaultConfig()
	cfg.DeletionQuorum = 1
	cfgBytes, _ := state.MarshalSystemConfig(toStateConfig(cfg))
	stub.PutState(prefixConfig+configKey, cfgBytes)

	type result struct {
		name    string
		iters   int
		totalNs int64
		avgUs   float64
	}

	const iters = 1000
	var results []result

	measure := func(name string, fn func(i int)) {
		for i := 0; i < 50; i++ {
			fn(i)
		}
		start := time.Now()
		for i := 0; i < iters; i++ {
			stub.advanceTx()
			fn(i)
		}
		elapsed := time.Since(start)
		avgUs := float64(elapsed.Microseconds()) / float64(iters)
		results = append(results, result{name, iters, elapsed.Nanoseconds(), avgUs})
		t.Logf("%-30s %d iters  avg=%.2f us  total=%.2f ms", name, iters, avgUs, float64(elapsed.Microseconds())/1000.0)
	}

	measure("IdentityRegistration", func(i int) {
		id := fmt.Sprintf("reg-role-%d", i)
		c.CreateRole(ctx, id, "TestRole", []string{"asset:read"})
		c.AssignRole(ctx, fmt.Sprintf("reg-user-%d", i), id)
	})

	measure("PolicyCreation", func(i int) {
		p := Policy{
			ID: fmt.Sprintf("meas-pol-%d", i), Name: "MeasPolicy",
			Effect: PolicyEffectAllow, Resource: "asset:personal", Action: "read",
			Conditions: []AttributeCondition{{Attribute: "security_clearance", Operator: "gte", Value: "2"}},
			Priority: 10,
		}
		pJSON, _ := json.Marshal(p)
		c.CreatePolicy(ctx, string(pJSON))
	})

	measure("AssetWrite", func(i int) {
		c.PutAsset(ctx, fmt.Sprintf("meas-asset-%d", i), "personal",
			fmt.Sprintf(`{"name":"m%d","email":"m%d@example.com"}`, i, i))
	})

	measure("AssetRead_RBAC_ABAC", func(i int) {
		c.GetAsset(ctx, fmt.Sprintf("asset-%03d", i%100))
	})

	measure("AuditQuery", func(i int) {
		c.QueryAuditByAsset(ctx, fmt.Sprintf("asset-%03d", i%100))
	})

	for i := 0; i < iters; i++ {
		assetID := fmt.Sprintf("del-meas-%d", i)
		stub.advanceTx()
		c.PutAsset(ctx, assetID, "personal", `{"temp":"data"}`)
		stub.advanceTx()
		c.RequestDeletion(ctx, assetID, "GDPR Art. 17")
	}

	measure("DeletionLifecycle", func(i int) {
		c.ApproveDeletion(ctx, fmt.Sprintf("del-meas-%d", i))
	})

	measure("RiskScoreComputation", func(i int) {
		c.ComputeRiskScore(ctx, "admin-user",
			`{"failed_auth_attempts":2,"unusual_access_pattern":false,"time_since_last_access_hours":12,"access_from_new_location":false,"concurrent_sessions":1}`)
	})

	f, err := os.Create(outPath)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()

	w := csv.NewWriter(f)
	defer w.Flush()
	w.Write([]string{"workflow", "iterations", "total_ns", "avg_latency_us", "est_tps"})
	for _, r := range results {
		tps := 1e6 / r.avgUs
		w.Write([]string{
			r.name, strconv.Itoa(r.iters), strconv.FormatInt(r.totalNs, 10),
			fmt.Sprintf("%.2f", r.avgUs), fmt.Sprintf("%.0f", tps),
		})
	}
}
