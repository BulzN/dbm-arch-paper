package main

import (
	"crypto/rand"
	"crypto/sha256"
	"fmt"
	"math"
	"os"
	"runtime"
	"sync"
	"testing"
)

// --- Full NxM DBM matrix primitive benchmarks ---
//
// Unlike chameleon_bench_test.go which benchmarks individual hash
// operations at toy matrix sizes (10, 100 cells), these benchmarks
// exercise a TRUE sqrt(N) x sqrt(N) matrix with row-hash, column-hash,
// and matrix-hash chains matching the DBM architecture described in
// NIST IR 8479.
//
// Benchmarks produced:
//   - BenchmarkDBM_Insert/N                - fresh insert into matrix
//   - BenchmarkDBM_DeleteRehash/N          - erase cell, rehash affected row + column
//   - BenchmarkDBM_VerifyFull/N            - recompute all row+col hashes, verify matrix hash
//   - BenchmarkDBM_VerifyProof/N           - O(sqrt(N)) single-row + single-col verification
//   - BenchmarkDBM_ParallelRehash/cores/N  - parallel independent-row rehashing
//
// Output (when invoked with -csv flag via BENCH_CSV env var): writes
// CSV rows to benchmark-results/paper-dbm-baremetal.csv for the R^2 fit.
//
// Invocation:
//   go test -run=^$ -bench='BenchmarkDBM_Full' -benchmem -benchtime=3x ./...
//   (benchtime=3x runs each inner loop 3 times; enough to stabilize
//    latency for single-run measurement; Go's testing.B auto-scales
//    to meet benchtime= for longer runs)

type fullMatrix struct {
	side     int         // sqrt(N) rows == columns
	cells    [][][32]byte // cells[row][col] = cell hash
	rowHash  [][32]byte   // per-row SHA256 of concatenated cell hashes
	colHash  [][32]byte   // per-column SHA256 of concatenated cell hashes
	matrixHash [32]byte   // SHA256 of concatenated row hashes
}

// newFullMatrix creates a sqrt(N) x sqrt(N) matrix, each cell seeded
// with SHA256 of a random 256-byte payload. Row, column, and matrix
// hashes are then computed.
func newFullMatrix(n int) *fullMatrix {
	side := int(math.Ceil(math.Sqrt(float64(n))))
	m := &fullMatrix{
		side:    side,
		cells:   make([][][32]byte, side),
		rowHash: make([][32]byte, side),
		colHash: make([][32]byte, side),
	}
	payload := make([]byte, 256)
	for r := 0; r < side; r++ {
		m.cells[r] = make([][32]byte, side)
		for c := 0; c < side; c++ {
			rand.Read(payload)
			m.cells[r][c] = sha256.Sum256(payload)
		}
	}
	m.recomputeAllRowHashes()
	m.recomputeAllColHashes()
	m.recomputeMatrixHash()
	return m
}

func (m *fullMatrix) recomputeAllRowHashes() {
	for r := 0; r < m.side; r++ {
		m.rowHash[r] = m.computeRowHash(r)
	}
}

func (m *fullMatrix) recomputeAllColHashes() {
	for c := 0; c < m.side; c++ {
		m.colHash[c] = m.computeColHash(c)
	}
}

func (m *fullMatrix) computeRowHash(r int) [32]byte {
	h := sha256.New()
	for c := 0; c < m.side; c++ {
		h.Write(m.cells[r][c][:])
	}
	var out [32]byte
	copy(out[:], h.Sum(nil))
	return out
}

func (m *fullMatrix) computeColHash(c int) [32]byte {
	h := sha256.New()
	for r := 0; r < m.side; r++ {
		h.Write(m.cells[r][c][:])
	}
	var out [32]byte
	copy(out[:], h.Sum(nil))
	return out
}

func (m *fullMatrix) recomputeMatrixHash() {
	h := sha256.New()
	for r := 0; r < m.side; r++ {
		h.Write(m.rowHash[r][:])
	}
	copy(m.matrixHash[:], h.Sum(nil))
}

// insert updates a single cell and recomputes affected row, column, and
// matrix hashes. Models a single block-insert operation.
func (m *fullMatrix) insert(r, c int, newHash [32]byte) {
	m.cells[r][c] = newHash
	m.rowHash[r] = m.computeRowHash(r)
	m.colHash[c] = m.computeColHash(c)
	m.recomputeMatrixHash()
}

// deleteAndRehash erases cell (r, c) (sets to SHA256 of empty) and
// rehashes the affected row + column + matrix. This is the DBM GDPR
// deletion primitive.
func (m *fullMatrix) deleteAndRehash(r, c int) {
	m.cells[r][c] = sha256.Sum256(nil)
	m.rowHash[r] = m.computeRowHash(r)
	m.colHash[c] = m.computeColHash(c)
	m.recomputeMatrixHash()
}

// verifyFull recomputes ALL row+column hashes and checks against the
// stored matrix hash. Complexity: O(N) - two passes over every cell.
// This is NOT the O(sqrt(N)) fast path; it is the worst-case audit.
func (m *fullMatrix) verifyFull() bool {
	for r := 0; r < m.side; r++ {
		if m.computeRowHash(r) != m.rowHash[r] {
			return false
		}
	}
	for c := 0; c < m.side; c++ {
		if m.computeColHash(c) != m.colHash[c] {
			return false
		}
	}
	h := sha256.New()
	for r := 0; r < m.side; r++ {
		h.Write(m.rowHash[r][:])
	}
	var expected [32]byte
	copy(expected[:], h.Sum(nil))
	return expected == m.matrixHash
}

// verifyProof validates ONE row-hash and ONE column-hash intersecting at
// cell (r, c). Complexity: O(sqrt(N)). This is the DBM fast-audit path
// exploiting matrix structure.
func (m *fullMatrix) verifyProof(r, c int) bool {
	if m.computeRowHash(r) != m.rowHash[r] {
		return false
	}
	if m.computeColHash(c) != m.colHash[c] {
		return false
	}
	return true
}

// parallelRehash recomputes all row hashes using `cores` goroutines and
// then recomputes all col hashes with the same parallelism. Used to
// benchmark multi-core scaling of the DBM rehash primitive.
func (m *fullMatrix) parallelRehash(cores int) {
	rowsPerGoroutine := (m.side + cores - 1) / cores
	var wg sync.WaitGroup
	for g := 0; g < cores; g++ {
		wg.Add(1)
		go func(g int) {
			defer wg.Done()
			start := g * rowsPerGoroutine
			end := start + rowsPerGoroutine
			if end > m.side {
				end = m.side
			}
			for r := start; r < end; r++ {
				m.rowHash[r] = m.computeRowHash(r)
			}
		}(g)
	}
	wg.Wait()
	// Columns: same pattern
	wg = sync.WaitGroup{}
	colsPerGoroutine := (m.side + cores - 1) / cores
	for g := 0; g < cores; g++ {
		wg.Add(1)
		go func(g int) {
			defer wg.Done()
			start := g * colsPerGoroutine
			end := start + colsPerGoroutine
			if end > m.side {
				end = m.side
			}
			for c := start; c < end; c++ {
				m.colHash[c] = m.computeColHash(c)
			}
		}(g)
	}
	wg.Wait()
}

// --- Size sweep ---

var sizesForSweep = []int{100, 1000, 10_000, 100_000, 1_000_000}

// Insert benchmark: measures a single insert (cell update + row/col/matrix rehash).
func BenchmarkDBM_FullInsert(b *testing.B) {
	for _, n := range sizesForSweep {
		b.Run(fmt.Sprintf("N=%d", n), func(b *testing.B) {
			m := newFullMatrix(n)
			payload := make([]byte, 256)
			rand.Read(payload)
			newHash := sha256.Sum256(payload)
			b.ResetTimer()
			b.ReportAllocs()
			for i := 0; i < b.N; i++ {
				r := i % m.side
				c := (i / m.side) % m.side
				m.insert(r, c, newHash)
			}
		})
	}
}

// DeleteRehash benchmark: erase cell + rehash row/col/matrix.
func BenchmarkDBM_FullDeleteRehash(b *testing.B) {
	for _, n := range sizesForSweep {
		b.Run(fmt.Sprintf("N=%d", n), func(b *testing.B) {
			m := newFullMatrix(n)
			b.ResetTimer()
			b.ReportAllocs()
			for i := 0; i < b.N; i++ {
				r := i % m.side
				c := (i / m.side) % m.side
				m.deleteAndRehash(r, c)
			}
		})
	}
}

// VerifyFull: O(N) audit (every cell touched).
func BenchmarkDBM_FullVerifyFull(b *testing.B) {
	for _, n := range sizesForSweep {
		b.Run(fmt.Sprintf("N=%d", n), func(b *testing.B) {
			m := newFullMatrix(n)
			b.ResetTimer()
			b.ReportAllocs()
			for i := 0; i < b.N; i++ {
				_ = m.verifyFull()
			}
		})
	}
}

// VerifyProof: O(sqrt(N)) fast audit (one row + one column).
// This is the advantage claim the paper makes over linear chain
// verification.
func BenchmarkDBM_FullVerifyProof(b *testing.B) {
	for _, n := range sizesForSweep {
		b.Run(fmt.Sprintf("N=%d", n), func(b *testing.B) {
			m := newFullMatrix(n)
			b.ResetTimer()
			b.ReportAllocs()
			for i := 0; i < b.N; i++ {
				r := i % m.side
				c := (i / m.side) % m.side
				_ = m.verifyProof(r, c)
			}
		})
	}
}

// ParallelRehash at fixed N=1M, varying cores to measure scaling.
func BenchmarkDBM_FullParallelRehash(b *testing.B) {
	const n = 1_000_000
	coreCounts := []int{1, 2, 4}
	if runtime.NumCPU() >= 8 {
		coreCounts = append(coreCounts, 8)
	}
	for _, cores := range coreCounts {
		b.Run(fmt.Sprintf("cores=%d/N=%d", cores, n), func(b *testing.B) {
			m := newFullMatrix(n)
			b.ResetTimer()
			b.ReportAllocs()
			for i := 0; i < b.N; i++ {
				m.parallelRehash(cores)
			}
		})
	}
}

// TestDBM_SqrtN_Scaling is a long-form bench harness that writes
// results to a CSV file for the R^2 fit. Run with:
//   go test -run=TestDBM_SqrtN_Scaling -v -timeout=30m
func TestDBM_SqrtN_Scaling(t *testing.T) {
	csvPath := os.Getenv("DBM_BAREMETAL_CSV")
	if csvPath == "" {
		csvPath = "../benchmark-results/paper-dbm-baremetal.csv"
	}
	f, err := os.Create(csvPath)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	fmt.Fprintln(f, "N,side,op,trials,total_ns,ns_per_op")

	measure := func(label string, n, trials int, fn func()) {
		// Warmup
		for i := 0; i < 2; i++ {
			fn()
		}
		// Measure
		result := testing.Benchmark(func(b *testing.B) {
			for i := 0; i < b.N; i++ {
				fn()
			}
		})
		side := int(math.Ceil(math.Sqrt(float64(n))))
		fmt.Fprintf(f, "%d,%d,%s,%d,%d,%.2f\n", n, side, label, result.N, result.T.Nanoseconds(), float64(result.NsPerOp()))
		t.Logf("%-14s N=%-8d side=%-4d trials=%d %.2f ns/op", label, n, side, result.N, float64(result.NsPerOp()))
	}

	for _, n := range sizesForSweep {
		m := newFullMatrix(n)
		payload := make([]byte, 256)
		rand.Read(payload)
		newHash := sha256.Sum256(payload)

		measure("insert", n, 100, func() {
			m.insert(0, 0, newHash)
		})
		measure("delete_rehash", n, 100, func() {
			m.deleteAndRehash(0, 0)
		})
		measure("verify_full", n, 100, func() {
			_ = m.verifyFull()
		})
		measure("verify_proof", n, 100, func() {
			_ = m.verifyProof(0, 0)
		})
	}
	t.Logf("CSV written: %s", csvPath)
}
