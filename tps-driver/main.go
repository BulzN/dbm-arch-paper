// tps-driver drives load at a Fabric peer via the fabric-gateway SDK.
//
// Two modes:
//
//   -mode sync     : original behaviour. Each worker calls
//                    contract.SubmitWithContext per tx, which serialises
//                    Endorse + Submit + CommitStatus on one goroutine.
//                    Useful as a baseline / A-B comparator.
//
//   -mode pipeline : three decoupled goroutine pools connected by bounded
//                    channels. Pool 1 endorses proposals. Pool 2 submits
//                    endorsed transactions. Pool 3 awaits commit events.
//                    Each pool's goroutines are idle-safe; the bottleneck
//                    stage (typically pool 3 waiting for a block) no
//                    longer backpressures the endorse stage for the next
//                    transaction. This is the mode that cracks the
//                    per-tx-wait write-TPS ceiling.
//
// Evaluate-only functions (GetRole, GetAsset) always use sync mode --
// they do not go through ordering and have no commit event to await.
package main

import (
	"context"
	"crypto/x509"
	"encoding/pem"
	"flag"
	"fmt"
	"log"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/hyperledger/fabric-gateway/pkg/client"
	"github.com/hyperledger/fabric-gateway/pkg/identity"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/keepalive"
)

type config struct {
	mspID        string
	peerEndpoint string   // single-peer legacy (ignored if peers is set)
	peers        []string // host:port list; round-robin across these
	peerHosts    []string // per-peer SNI, 1:1 with peers (optional; fallback: peerHost or endpoint host)
	peerCA       string
	peerHost     string
	certPath     string
	keyPath      string
	channel      string
	chaincode    string
	workers      int // sync mode
	txPerWorker  int // sync mode
	total        int // pipeline mode (if > 0 overrides workers*txPerWorker)
	function     string
	warmup       int
	mode         string // "sync" | "pipeline"
	kEndorse     int
	kSubmit      int
	kCommit      int
}

func main() {
	cfg := config{}
	var peersCSV, peerHostsCSV string
	flag.StringVar(&cfg.mspID, "mspid", "Org1MSP", "MSP ID")
	flag.StringVar(&cfg.peerEndpoint, "peer", "", "single peer endpoint host:port (legacy; overridden by -peers)")
	flag.StringVar(&peersCSV, "peers", "", "comma-separated list of peer host:port endpoints; round-robin")
	flag.StringVar(&peerHostsCSV, "peerhosts", "", "comma-separated per-peer SNI hostnames 1:1 with -peers. Needed for cross-cluster round-robin where each peer has a distinct TLS SAN.")
	flag.StringVar(&cfg.peerCA, "peerca", "", "peer TLS CA cert file; may be a concatenated bundle of multiple cluster TLS CAs for cross-cluster -peers")
	flag.StringVar(&cfg.peerHost, "peerhost", "", "peer host for SNI (optional; applies to ALL peers when -peerhosts is not set)")
	flag.StringVar(&cfg.certPath, "cert", "", "user signcert PEM")
	flag.StringVar(&cfg.keyPath, "key", "", "user key PEM")
	flag.StringVar(&cfg.channel, "channel", "iam-channel", "channel name")
	flag.StringVar(&cfg.chaincode, "chaincode", "iam", "chaincode name")
	flag.IntVar(&cfg.workers, "workers", 8, "[sync mode] concurrent workers")
	flag.IntVar(&cfg.txPerWorker, "txpw", 100, "[sync mode] transactions per worker")
	flag.IntVar(&cfg.total, "total", 0, "[pipeline mode] total transactions; if 0 in sync mode falls back to workers*txpw")
	flag.StringVar(&cfg.function, "fn", "PutAsset", "chaincode function; writes: PutAsset, CreateRole, AssignRole, CreatePolicy, UpdatePolicy, RequestDeletion, ApproveDeletion, DeleteAssetErasure, ComputeRiskScore; reads: GetAsset, GetRole, GetPolicy, CheckPermission, QueryAuditByAsset")
	flag.IntVar(&cfg.warmup, "warmup", 10, "warmup transactions before measurement")
	flag.StringVar(&cfg.mode, "mode", "sync", "sync | pipeline")
	flag.IntVar(&cfg.kEndorse, "kendorse", 128, "[pipeline mode] endorse pool size")
	flag.IntVar(&cfg.kSubmit, "ksubmit", 64, "[pipeline mode] submit pool size")
	flag.IntVar(&cfg.kCommit, "kcommit", 128, "[pipeline mode] commit-status pool size")
	flag.Parse()

	if peersCSV != "" {
		for _, p := range strings.Split(peersCSV, ",") {
			p = strings.TrimSpace(p)
			if p != "" {
				cfg.peers = append(cfg.peers, p)
			}
		}
	} else if cfg.peerEndpoint != "" {
		cfg.peers = []string{cfg.peerEndpoint}
	}
	if peerHostsCSV != "" {
		for _, h := range strings.Split(peerHostsCSV, ",") {
			h = strings.TrimSpace(h)
			if h != "" {
				cfg.peerHosts = append(cfg.peerHosts, h)
			}
		}
		if len(cfg.peerHosts) != len(cfg.peers) {
			log.Fatalf("-peerhosts has %d entries but -peers has %d; must match 1:1",
				len(cfg.peerHosts), len(cfg.peers))
		}
	}

	if len(cfg.peers) == 0 || cfg.certPath == "" || cfg.keyPath == "" || cfg.peerCA == "" {
		log.Fatal("required flags: (-peer | -peers), -peerca, -cert, -key")
	}
	if cfg.mode != "sync" && cfg.mode != "pipeline" {
		log.Fatalf("unknown -mode %q (want sync|pipeline)", cfg.mode)
	}

	conns := connectAll(cfg)
	defer func() {
		for _, c := range conns {
			c.close()
		}
	}()
	log.Printf("Connected to %d peer(s): %v", len(conns), cfg.peers)

	// Warmup uses the first peer only (cheap and predictable).
	if cfg.warmup > 0 {
		log.Printf("Warming up with %d %s txs on %s...", cfg.warmup, cfg.function, cfg.peers[0])
		for i := 0; i < cfg.warmup; i++ {
			_, _ = invokeSync(conns[0].contract, cfg.function, fmt.Sprintf("warmup-%d-%d", i, time.Now().UnixNano()))
		}
	}

	effectiveMode := cfg.mode
	// Evaluate-only functions bypass ordering and have no commit event to await.
	// Force sync mode (which uses Evaluate) even if user passed -mode pipeline.
	switch cfg.function {
	case "GetRole", "GetAsset", "GetPolicy", "CheckPermission", "QueryAuditByAsset":
		effectiveMode = "sync"
	}

	var res result
	switch effectiveMode {
	case "sync":
		res = runSync(cfg, conns)
	case "pipeline":
		res = runPipeline(cfg, conns)
	}

	res.print(cfg)
}

// -----------------------------------------------------------------------------
// Connection setup (one per peer, round-robin by worker/job id)
// -----------------------------------------------------------------------------

type peerConn struct {
	endpoint string
	gw       *client.Gateway
	contract *client.Contract
	close    func()
}

// connectAll opens one gateway per endpoint in cfg.peers. Each gateway has its
// own underlying gRPC channel and its own commit-status stream, which is the
// point: multiple peers' endorser/gateway services work in parallel rather
// than serialising on one peer's goroutine pool.
func connectAll(cfg config) []*peerConn {
	caData, err := os.ReadFile(cfg.peerCA)
	if err != nil {
		log.Fatalf("read peerca: %v", err)
	}
	caCert, err := identity.CertificateFromPEM(caData)
	if err != nil {
		log.Fatalf("parse peer CA cert: %v", err)
	}
	certPool := x509.NewCertPool()
	certPool.AddCert(caCert)

	userCertPEM, err := os.ReadFile(cfg.certPath)
	if err != nil {
		log.Fatal(err)
	}
	userCert, err := identity.CertificateFromPEM(userCertPEM)
	if err != nil {
		log.Fatalf("parse user cert: %v", err)
	}
	id, err := identity.NewX509Identity(cfg.mspID, userCert)
	if err != nil {
		log.Fatal(err)
	}
	keyPEM, err := os.ReadFile(cfg.keyPath)
	if err != nil {
		log.Fatal(err)
	}
	privKey, err := parsePrivateKey(keyPEM)
	if err != nil {
		log.Fatalf("parse key: %v", err)
	}
	sign, err := identity.NewPrivateKeySign(privKey)
	if err != nil {
		log.Fatal(err)
	}

	conns := make([]*peerConn, 0, len(cfg.peers))
	for i, ep := range cfg.peers {
		// Per-peer SNI resolution order:
		//   1. -peerhosts csv[i] (explicit per-peer; required for cross-cluster
		//      round-robin where each cluster's Istio ingress demands its own SNI)
		//   2. -peerhost (applies to all peers; legacy / single-cluster case)
		//   3. endpoint host
		var serverName string
		switch {
		case i < len(cfg.peerHosts):
			serverName = cfg.peerHosts[i]
		case cfg.peerHost != "":
			serverName = cfg.peerHost
		default:
			serverName = ep
		}
		tc := credentials.NewClientTLSFromCert(certPool, serverName)
		conn, err := grpc.NewClient(ep,
			grpc.WithTransportCredentials(tc),
			grpc.WithKeepaliveParams(keepalive.ClientParameters{
				Time:    60 * time.Second,
				Timeout: 20 * time.Second,
			}),
		)
		if err != nil {
			log.Fatalf("grpc dial %s: %v", ep, err)
		}
		gw, err := client.Connect(id,
			client.WithSign(sign),
			client.WithClientConnection(conn),
			client.WithEvaluateTimeout(30*time.Second),
			client.WithEndorseTimeout(30*time.Second),
			client.WithSubmitTimeout(30*time.Second),
			client.WithCommitStatusTimeout(60*time.Second),
		)
		if err != nil {
			log.Fatalf("gateway connect %s: %v", ep, err)
		}
		network := gw.GetNetwork(cfg.channel)
		contract := network.GetContract(cfg.chaincode)
		local := conn
		localGw := gw
		conns = append(conns, &peerConn{
			endpoint: ep,
			gw:       gw,
			contract: contract,
			close: func() {
				_ = localGw.Close()
				_ = local.Close()
			},
		})
	}
	return conns
}

// -----------------------------------------------------------------------------
// Result aggregation
// -----------------------------------------------------------------------------

type result struct {
	total     int64
	ok        int64
	failed    int64
	elapsed   time.Duration
	latencies []time.Duration
	firstErr  string
	// Pipeline-only, per-stage medians. Zero if sync mode.
	endorseP50 time.Duration
	submitP50  time.Duration
	commitP50  time.Duration
}

func (r result) print(cfg config) {
	sort.Slice(r.latencies, func(i, j int) bool { return r.latencies[i] < r.latencies[j] })
	pct := func(p float64) time.Duration {
		if len(r.latencies) == 0 {
			return 0
		}
		idx := int(float64(len(r.latencies)-1) * p)
		return r.latencies[idx]
	}
	var sum time.Duration
	for _, l := range r.latencies {
		sum += l
	}
	var mean time.Duration
	if len(r.latencies) > 0 {
		mean = sum / time.Duration(len(r.latencies))
	}
	tps := float64(r.ok) / r.elapsed.Seconds()

	if r.firstErr != "" {
		fmt.Printf("\nFirst error (of %d): %s\n", r.failed, r.firstErr)
	}
	fmt.Printf("\n=== Results ===\n")
	fmt.Printf("mode:      %s\n", cfg.mode)
	fmt.Printf("function:  %s\n", cfg.function)
	if cfg.mode == "pipeline" {
		fmt.Printf("pools:     endorse=%d submit=%d commit=%d\n", cfg.kEndorse, cfg.kSubmit, cfg.kCommit)
	} else {
		fmt.Printf("workers:   %d\n", cfg.workers)
	}
	fmt.Printf("duration:  %s\n", r.elapsed.Round(time.Millisecond))
	fmt.Printf("total tx:  %d\n", r.total)
	fmt.Printf("success:   %d\n", r.ok)
	fmt.Printf("failed:    %d\n", r.failed)
	fmt.Printf("tps:       %.1f\n", tps)
	if len(r.latencies) > 0 {
		fmt.Printf("latency min:  %s\n", r.latencies[0].Round(time.Millisecond))
		fmt.Printf("latency p50:  %s\n", pct(0.5).Round(time.Millisecond))
		fmt.Printf("latency p95:  %s\n", pct(0.95).Round(time.Millisecond))
		fmt.Printf("latency p99:  %s\n", pct(0.99).Round(time.Millisecond))
		fmt.Printf("latency max:  %s\n", r.latencies[len(r.latencies)-1].Round(time.Millisecond))
		fmt.Printf("latency mean: %s\n", mean.Round(time.Millisecond))
	}
	if cfg.mode == "pipeline" && (r.endorseP50 > 0 || r.submitP50 > 0 || r.commitP50 > 0) {
		fmt.Printf("stage p50  endorse=%s submit=%s commit=%s\n",
			r.endorseP50.Round(time.Millisecond),
			r.submitP50.Round(time.Millisecond),
			r.commitP50.Round(time.Millisecond))
	}

	fmt.Printf("\nCSV: mode,fn,concurrency,total,success,failed,tps,p50_ms,p95_ms,p99_ms,mean_ms\n")
	concurrency := cfg.workers
	if cfg.mode == "pipeline" {
		concurrency = cfg.kEndorse
	}
	fmt.Printf("CSV: %s,%s,%d,%d,%d,%d,%.1f,%.0f,%.0f,%.0f,%.0f\n",
		cfg.mode, cfg.function, concurrency, r.total, r.ok, r.failed, tps,
		float64(pct(0.5).Microseconds())/1000.0,
		float64(pct(0.95).Microseconds())/1000.0,
		float64(pct(0.99).Microseconds())/1000.0,
		float64(mean.Microseconds())/1000.0)
}

// -----------------------------------------------------------------------------
// Sync mode: goroutine-per-tx, each waits for commit inline.
// -----------------------------------------------------------------------------

func runSync(cfg config, conns []*peerConn) result {
	totalTx := cfg.workers * cfg.txPerWorker
	if cfg.total > 0 {
		totalTx = cfg.total
	}
	txPerWorker := totalTx / cfg.workers
	remainder := totalTx - txPerWorker*cfg.workers

	log.Printf("[sync] %d workers x ~%d tx = %d total %s txs across %d peer(s)",
		cfg.workers, txPerWorker, totalTx, cfg.function, len(conns))

	var wg sync.WaitGroup
	var ok, fail atomic.Int64
	var firstErr atomic.Value
	latencies := make(chan time.Duration, totalTx)
	start := time.Now()
	for w := 0; w < cfg.workers; w++ {
		count := txPerWorker
		if w < remainder {
			count++
		}
		// Pin each worker to one peer: spreads load deterministically and
		// keeps gRPC streams warm per worker.
		contract := conns[w%len(conns)].contract
		wg.Add(1)
		go func(wi, n int, c *client.Contract) {
			defer wg.Done()
			for i := 0; i < n; i++ {
				key := fmt.Sprintf("w%d-t%d-%d", wi, i, time.Now().UnixNano())
				t0 := time.Now()
				_, err := invokeSync(c, cfg.function, key)
				latencies <- time.Since(t0)
				if err != nil {
					fail.Add(1)
					if firstErr.Load() == nil {
						firstErr.Store(err.Error())
					}
				} else {
					ok.Add(1)
				}
			}
		}(w, count, contract)
	}
	wg.Wait()
	elapsed := time.Since(start)
	close(latencies)

	ls := make([]time.Duration, 0, totalTx)
	for l := range latencies {
		ls = append(ls, l)
	}
	res := result{
		total:     int64(totalTx),
		ok:        ok.Load(),
		failed:    fail.Load(),
		elapsed:   elapsed,
		latencies: ls,
	}
	if e := firstErr.Load(); e != nil {
		res.firstErr = e.(string)
	}
	return res
}

func invokeSync(contract *client.Contract, fn, key string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	switch fn {
	// -- read-only (evaluate path, no ordering) --
	// Read benchmarks target pre-seeded state rather than the per-call
	// `key` arg so the happy path is exercised every time. The seed
	// identities are created by paper-iam-workflows-run.sh.
	case "GetAsset":
		return contract.EvaluateWithContext(ctx, "GetAsset",
			client.WithArguments("bench-read-asset"))
	case "GetRole":
		return contract.EvaluateWithContext(ctx, "GetRole", client.WithArguments("admin"))
	case "GetPolicy":
		return contract.EvaluateWithContext(ctx, "GetPolicy",
			client.WithArguments("pol-update-bench"))
	case "CheckPermission":
		return contract.EvaluateWithContext(ctx, "CheckPermission",
			client.WithArguments(iamClientID, "asset:read"))
	case "QueryAuditByAsset":
		return contract.EvaluateWithContext(ctx, "QueryAuditByAsset",
			client.WithArguments("bench-read-asset"))

	// -- write path (submit, ordering, commit) --
	case "PutAsset":
		return contract.SubmitWithContext(ctx, "PutAsset",
			client.WithArguments(key, "personal",
				fmt.Sprintf("{\"name\":\"%s\",\"email\":\"%s@example.com\"}", key, key)),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "CreateRole":
		return contract.SubmitWithContext(ctx, "CreateRole",
			client.WithArguments(key, key, `["asset:read","asset:write"]`),
			client.WithEndorsingOrganizations("Org1MSP"))

	// -- identity registration (R1.5 "identity registration" workflow) --
	// AssignRole assigns an existing role to a fresh user id each call
	// (key is unique) so parallel invocations do not collide on the
	// (user, role) binding uniqueness check. The role 'member' must be
	// pre-created by seed-iam-state.sh.
	case "AssignRole":
		return contract.SubmitWithContext(ctx, "AssignRole",
			client.WithArguments("user-"+key, "member"),
			client.WithEndorsingOrganizations("Org1MSP"))

	// -- policy update (R1.5 "policy update" workflow) --
	// UpdatePolicy requires the policy to already exist; all workers
	// update the SAME policy id 'pol-update-bench', which is pre-seeded.
	// Each call overwrites the value, which is exactly the workload
	// reviewer #5 asked about (repeated policy edits). State-key
	// contention is real but it is the same contention an actual
	// enterprise IAM would see under a burst of policy edits.
	case "UpdatePolicy":
		// Policy.Conditions is []AttributeCondition; pass a well-formed
		// array (or omit) rather than an object. Priority varies per
		// call as a no-op differentiator so the serialized payload
		// differs even though the state-key is constant.
		pol := fmt.Sprintf(
			`{"id":"pol-update-bench","resource":"asset:personal","action":"read","effect":"ALLOW","priority":%d,"conditions":[{"attribute":"rev","operator":"eq","value":"%s"}]}`,
			len(key)%10+1, key)
		return contract.SubmitWithContext(ctx, "UpdatePolicy",
			client.WithArguments(pol),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "CreatePolicy":
		pol := fmt.Sprintf(
			`{"id":"pol-%s","resource":"asset:personal","action":"read","effect":"ALLOW","priority":1}`,
			key)
		return contract.SubmitWithContext(ctx, "CreatePolicy",
			client.WithArguments(pol),
			client.WithEndorsingOrganizations("Org1MSP"))

	// -- deletion lifecycle (R1.5 "deletion request handling" workflow) --
	// Each call targets a unique pre-seeded asset id "delseed-<key>" so
	// we can measure request-only TPS without hitting the quorum+erasure
	// dependency graph. For the full lifecycle (Request -> Approve ->
	// Erasure) run each sub-op in its own benchmark iteration.
	case "RequestDeletion":
		return contract.SubmitWithContext(ctx, "RequestDeletion",
			client.WithArguments("delseed-"+key, "gdpr-article-17"),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "ApproveDeletion":
		return contract.SubmitWithContext(ctx, "ApproveDeletion",
			client.WithArguments("delseed-"+key),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "DeleteAssetErasure":
		return contract.SubmitWithContext(ctx, "DeleteAssetErasure",
			client.WithArguments("delseed-"+key, "gdpr-article-17"),
			client.WithEndorsingOrganizations("Org1MSP"))

	// -- risk scoring (R2.9 referenced risk score input model) --
	// Each call uses a unique userID so concurrent writes never collide
	// on the risk-factors state key.
	case "ComputeRiskScore":
		factors := `{"failed_attempts":2,"unusual_pattern":0,"hours_since_last_access":12,"new_geo":0,"concurrent_sessions":1}`
		return contract.SubmitWithContext(ctx, "ComputeRiskScore",
			client.WithArguments("user-"+key, factors),
			client.WithEndorsingOrganizations("Org1MSP"))
	default:
		return nil, fmt.Errorf("unknown function: %s", fn)
	}
}

// iamClientID is the x509::Subject::Issuer string the peer computes for the
// explorer-admin cert used by this driver. Kept in one place so IAM ops that
// need a user-id argument match the actual invoker identity.
const iamClientID = "x509::CN=explorer-admin,OU=admin::CN=ca,OU=Tech,O=Kung Fu Software,STREET=Alicante,L=Alicante,C=ES"

// -----------------------------------------------------------------------------
// Pipeline mode: 3-stage bounded-pool pipeline.
// -----------------------------------------------------------------------------

type pipeJob struct {
	id      int
	key     string
	peerIdx int
}

type endorsedJob struct {
	id          int
	key         string
	peerIdx     int
	tx          *client.Transaction
	endorseTime time.Duration
	err         error
}

type submittedJob struct {
	id          int
	key         string
	peerIdx     int
	commit      *client.Commit
	endorseTime time.Duration
	submitTime  time.Duration
	err         error
}

type pipeResult struct {
	id          int
	err         error
	endorseTime time.Duration
	submitTime  time.Duration
	commitTime  time.Duration
	totalTime   time.Duration
}

func runPipeline(cfg config, conns []*peerConn) result {
	total := cfg.total
	if total <= 0 {
		total = cfg.workers * cfg.txPerWorker
	}
	log.Printf("[pipeline] total=%d pools: endorse=%d submit=%d commit=%d (%s) across %d peer(s)",
		total, cfg.kEndorse, cfg.kSubmit, cfg.kCommit, cfg.function, len(conns))

	// Bounded channels sized for backpressure without unbounded memory.
	proposalsCh := make(chan pipeJob, cfg.kEndorse*2)
	endorsedCh := make(chan endorsedJob, cfg.kSubmit*2)
	submittedCh := make(chan submittedJob, cfg.kCommit*2)
	resultsCh := make(chan pipeResult, cfg.kCommit*2)

	// Generator assigns each job to a peer index via round-robin. The peer
	// index rides with the job through the entire pipeline so endorse,
	// submit, and commit-status for that tx all hit the same peer -- keeps
	// each peer's gateway stream fed continuously.
	go func() {
		for i := 0; i < total; i++ {
			proposalsCh <- pipeJob{
				id:      i,
				key:     fmt.Sprintf("p-%d-%d", i, time.Now().UnixNano()),
				peerIdx: i % len(conns),
			}
		}
		close(proposalsCh)
	}()

	// Stage 1: endorse
	var wgEndorse sync.WaitGroup
	for i := 0; i < cfg.kEndorse; i++ {
		wgEndorse.Add(1)
		go func() {
			defer wgEndorse.Done()
			for job := range proposalsCh {
				contract := conns[job.peerIdx].contract
				t0 := time.Now()
				prop, err := newProposal(contract, cfg.function, job.key)
				if err != nil {
					endorsedCh <- endorsedJob{id: job.id, key: job.key, peerIdx: job.peerIdx, err: err, endorseTime: time.Since(t0)}
					continue
				}
				ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
				tx, err := prop.EndorseWithContext(ctx)
				cancel()
				endorsedCh <- endorsedJob{id: job.id, key: job.key, peerIdx: job.peerIdx, tx: tx, endorseTime: time.Since(t0), err: err}
			}
		}()
	}
	go func() {
		wgEndorse.Wait()
		close(endorsedCh)
	}()

	// Stage 2: submit
	var wgSubmit sync.WaitGroup
	for i := 0; i < cfg.kSubmit; i++ {
		wgSubmit.Add(1)
		go func() {
			defer wgSubmit.Done()
			for ej := range endorsedCh {
				if ej.err != nil {
					submittedCh <- submittedJob{id: ej.id, key: ej.key, peerIdx: ej.peerIdx, err: ej.err, endorseTime: ej.endorseTime}
					continue
				}
				t0 := time.Now()
				ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
				sr, err := ej.tx.SubmitWithContext(ctx)
				cancel()
				submittedCh <- submittedJob{
					id:          ej.id,
					key:         ej.key,
					peerIdx:     ej.peerIdx,
					commit:      sr,
					endorseTime: ej.endorseTime,
					submitTime:  time.Since(t0),
					err:         err,
				}
			}
		}()
	}
	go func() {
		wgSubmit.Wait()
		close(submittedCh)
	}()

	// Stage 3: commit status
	var wgCommit sync.WaitGroup
	for i := 0; i < cfg.kCommit; i++ {
		wgCommit.Add(1)
		go func() {
			defer wgCommit.Done()
			for sj := range submittedCh {
				if sj.err != nil {
					resultsCh <- pipeResult{
						id:          sj.id,
						err:         sj.err,
						endorseTime: sj.endorseTime,
						submitTime:  sj.submitTime,
						totalTime:   sj.endorseTime + sj.submitTime,
					}
					continue
				}
				t0 := time.Now()
				ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
				status, err := sj.commit.StatusWithContext(ctx)
				cancel()
				commitDur := time.Since(t0)
				if err == nil && status != nil && !status.Successful {
					err = fmt.Errorf("tx invalidated: code=%d", status.Code)
				}
				resultsCh <- pipeResult{
					id:          sj.id,
					err:         err,
					endorseTime: sj.endorseTime,
					submitTime:  sj.submitTime,
					commitTime:  commitDur,
					totalTime:   sj.endorseTime + sj.submitTime + commitDur,
				}
			}
		}()
	}
	go func() {
		wgCommit.Wait()
		close(resultsCh)
	}()

	// Collector
	start := time.Now()
	ls := make([]time.Duration, 0, total)
	endorse := make([]time.Duration, 0, total)
	submit := make([]time.Duration, 0, total)
	commit := make([]time.Duration, 0, total)
	var ok, fail int64
	var firstErr string
	for r := range resultsCh {
		ls = append(ls, r.totalTime)
		endorse = append(endorse, r.endorseTime)
		submit = append(submit, r.submitTime)
		commit = append(commit, r.commitTime)
		if r.err != nil {
			fail++
			if firstErr == "" {
				firstErr = r.err.Error()
			}
		} else {
			ok++
		}
	}
	elapsed := time.Since(start)

	medianOf := func(v []time.Duration) time.Duration {
		if len(v) == 0 {
			return 0
		}
		cp := make([]time.Duration, len(v))
		copy(cp, v)
		sort.Slice(cp, func(i, j int) bool { return cp[i] < cp[j] })
		return cp[len(cp)/2]
	}

	return result{
		total:      int64(total),
		ok:         ok,
		failed:     fail,
		elapsed:    elapsed,
		latencies:  ls,
		firstErr:   firstErr,
		endorseP50: medianOf(endorse),
		submitP50:  medianOf(submit),
		commitP50:  medianOf(commit),
	}
}

func newProposal(contract *client.Contract, fn, key string) (*client.Proposal, error) {
	switch fn {
	case "PutAsset":
		return contract.NewProposal("PutAsset",
			client.WithArguments(key, "personal",
				fmt.Sprintf("{\"name\":\"%s\",\"email\":\"%s@example.com\"}", key, key)),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "CreateRole":
		return contract.NewProposal("CreateRole",
			client.WithArguments(key, key, `["asset:read","asset:write"]`),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "AssignRole":
		return contract.NewProposal("AssignRole",
			client.WithArguments("user-"+key, "member"),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "UpdatePolicy":
		pol := fmt.Sprintf(
			`{"id":"pol-update-bench","resource":"asset:personal","action":"read","effect":"ALLOW","priority":%d,"conditions":[{"attribute":"rev","operator":"eq","value":"%s"}]}`,
			len(key)%10+1, key)
		return contract.NewProposal("UpdatePolicy",
			client.WithArguments(pol),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "CreatePolicy":
		pol := fmt.Sprintf(
			`{"id":"pol-%s","resource":"asset:personal","action":"read","effect":"ALLOW","priority":1}`,
			key)
		return contract.NewProposal("CreatePolicy",
			client.WithArguments(pol),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "RequestDeletion":
		return contract.NewProposal("RequestDeletion",
			client.WithArguments("delseed-"+key, "gdpr-article-17"),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "ApproveDeletion":
		return contract.NewProposal("ApproveDeletion",
			client.WithArguments("delseed-"+key),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "DeleteAssetErasure":
		return contract.NewProposal("DeleteAssetErasure",
			client.WithArguments("delseed-"+key, "gdpr-article-17"),
			client.WithEndorsingOrganizations("Org1MSP"))
	case "ComputeRiskScore":
		factors := `{"failed_attempts":2,"unusual_pattern":0,"hours_since_last_access":12,"new_geo":0,"concurrent_sessions":1}`
		return contract.NewProposal("ComputeRiskScore",
			client.WithArguments("user-"+key, factors),
			client.WithEndorsingOrganizations("Org1MSP"))
	default:
		return nil, fmt.Errorf("pipeline mode does not support read-only fn %q; use -mode sync", fn)
	}
}

// -----------------------------------------------------------------------------
// Crypto helpers
// -----------------------------------------------------------------------------

func parsePrivateKey(pemBytes []byte) (any, error) {
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, fmt.Errorf("no PEM block found")
	}
	if k, err := x509.ParsePKCS8PrivateKey(block.Bytes); err == nil {
		return k, nil
	}
	if k, err := x509.ParseECPrivateKey(block.Bytes); err == nil {
		return k, nil
	}
	if k, err := x509.ParsePKCS1PrivateKey(block.Bytes); err == nil {
		return k, nil
	}
	return nil, fmt.Errorf("unrecognized key format")
}
