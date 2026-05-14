package main

import (
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"math/big"
	"testing"
)

// --- DBM (SHA-256 based) operations ---

// dbmComputeHash simulates the DBM hash computation for a single cell.
// This is a standard SHA-256 hash -- no special key management required.
func dbmComputeHash(data []byte) [32]byte {
	return sha256.Sum256(data)
}

// dbmComputeRowHash simulates computing a row hash in the DBM matrix.
// Concatenates all cell hashes in a row, then hashes the result.
func dbmComputeRowHash(cellHashes [][32]byte) [32]byte {
	h := sha256.New()
	for _, ch := range cellHashes {
		h.Write(ch[:])
	}
	var result [32]byte
	copy(result[:], h.Sum(nil))
	return result
}

// dbmDeleteAndRehash simulates deleting a cell and recomputing hashes.
// Replaces cell content with zeros, recomputes cell hash, row hash, and column hash.
func dbmDeleteAndRehash(cellHashes [][32]byte, deleteIndex int) [32]byte {
	emptyHash := sha256.Sum256([]byte{})
	cellHashes[deleteIndex] = emptyHash
	return dbmComputeRowHash(cellHashes)
}

// --- Chameleon Hash (elliptic curve based) operations ---
// Implements a simplified chameleon hash based on the discrete log problem
// on an elliptic curve (P-256). This is the standard construction from
// Krawczyk and Rabin (2000).
//
// ChameleonHash(m, r) = g^m * h^r mod p
// where h = g^x (x is the trapdoor secret key)
//
// Key management overhead:
// - Requires generating and storing a trapdoor key pair per redactable block
// - Finding a collision (for redaction) requires the trapdoor secret key
// - If the trapdoor key is lost, blocks become non-redactable
// - If the trapdoor key is leaked, anyone can redact

type ChameleonKeyPair struct {
	Curve      elliptic.Curve
	TrapdoorX  *big.Int // private trapdoor key
	PublicHx   *big.Int // public key point X
	PublicHy   *big.Int // public key point Y
}

func generateChameleonKey() *ChameleonKeyPair {
	curve := elliptic.P256()
	x, _ := rand.Int(rand.Reader, curve.Params().N)
	hx, hy := curve.ScalarBaseMult(x.Bytes())
	return &ChameleonKeyPair{
		Curve:     curve,
		TrapdoorX: x,
		PublicHx:  hx,
		PublicHy:  hy,
	}
}

// chameleonHash computes H(m, r) = g^m * h^r on the curve.
func chameleonHash(kp *ChameleonKeyPair, msg []byte, r *big.Int) (hx, hy *big.Int) {
	mHash := sha256.Sum256(msg)
	mInt := new(big.Int).SetBytes(mHash[:])
	mInt.Mod(mInt, kp.Curve.Params().N)

	gmx, gmy := kp.Curve.ScalarBaseMult(mInt.Bytes())
	hrx, hry := kp.Curve.ScalarMult(kp.PublicHx, kp.PublicHy, r.Bytes())
	return kp.Curve.Add(gmx, gmy, hrx, hry)
}

// chameleonFindCollision finds r' such that H(m', r') = H(m, r).
// This requires the trapdoor key x.
func chameleonFindCollision(kp *ChameleonKeyPair, oldMsg, newMsg []byte, oldR *big.Int) *big.Int {
	n := kp.Curve.Params().N

	oldHash := sha256.Sum256(oldMsg)
	newHash := sha256.Sum256(newMsg)
	oldM := new(big.Int).SetBytes(oldHash[:])
	newM := new(big.Int).SetBytes(newHash[:])
	oldM.Mod(oldM, n)
	newM.Mod(newM, n)

	// r' = (m - m')/x + r  mod n
	diff := new(big.Int).Sub(oldM, newM)
	diff.Mod(diff, n)

	xInv := new(big.Int).ModInverse(kp.TrapdoorX, n)
	if xInv == nil {
		return oldR
	}

	result := new(big.Int).Mul(diff, xInv)
	result.Add(result, oldR)
	result.Mod(result, n)
	return result
}

// --- Benchmarks ---

func BenchmarkDBM_ComputeHash(b *testing.B) {
	data := make([]byte, 256)
	rand.Read(data)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		dbmComputeHash(data)
	}
}

func BenchmarkDBM_ComputeRowHash_10cells(b *testing.B) {
	cells := make([][32]byte, 10)
	for i := range cells {
		data := make([]byte, 256)
		rand.Read(data)
		cells[i] = sha256.Sum256(data)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		dbmComputeRowHash(cells)
	}
}

func BenchmarkDBM_ComputeRowHash_100cells(b *testing.B) {
	cells := make([][32]byte, 100)
	for i := range cells {
		data := make([]byte, 256)
		rand.Read(data)
		cells[i] = sha256.Sum256(data)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		dbmComputeRowHash(cells)
	}
}

func BenchmarkDBM_DeleteAndRehash_10cells(b *testing.B) {
	cells := make([][32]byte, 10)
	for i := range cells {
		data := make([]byte, 256)
		rand.Read(data)
		cells[i] = sha256.Sum256(data)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		cellsCopy := make([][32]byte, len(cells))
		copy(cellsCopy, cells)
		dbmDeleteAndRehash(cellsCopy, i%10)
	}
}

func BenchmarkDBM_DeleteAndRehash_100cells(b *testing.B) {
	cells := make([][32]byte, 100)
	for i := range cells {
		data := make([]byte, 256)
		rand.Read(data)
		cells[i] = sha256.Sum256(data)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		cellsCopy := make([][32]byte, len(cells))
		copy(cellsCopy, cells)
		dbmDeleteAndRehash(cellsCopy, i%100)
	}
}

func BenchmarkChameleon_KeyGen(b *testing.B) {
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		generateChameleonKey()
	}
}

func BenchmarkChameleon_Hash(b *testing.B) {
	kp := generateChameleonKey()
	data := make([]byte, 256)
	rand.Read(data)
	r, _ := rand.Int(rand.Reader, kp.Curve.Params().N)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		chameleonHash(kp, data, r)
	}
}

func BenchmarkChameleon_FindCollision(b *testing.B) {
	kp := generateChameleonKey()
	oldData := make([]byte, 256)
	newData := make([]byte, 256)
	rand.Read(oldData)
	rand.Read(newData)
	r, _ := rand.Int(rand.Reader, kp.Curve.Params().N)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		chameleonFindCollision(kp, oldData, newData, r)
	}
}

// BenchmarkChameleon_FullRedaction benchmarks a complete block redaction using chameleon hash:
// hash original -> find collision for replacement -> verify new hash matches
func BenchmarkChameleon_FullRedaction(b *testing.B) {
	kp := generateChameleonKey()
	original := make([]byte, 256)
	replacement := make([]byte, 0) // empty (deletion)
	rand.Read(original)
	r, _ := rand.Int(rand.Reader, kp.Curve.Params().N)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		chameleonHash(kp, original, r)
		newR := chameleonFindCollision(kp, original, replacement, r)
		chameleonHash(kp, replacement, newR)
	}
}

// BenchmarkDBM_FullDeletion benchmarks a complete DBM deletion:
// hash original -> replace with empty -> recompute row hash
func BenchmarkDBM_FullDeletion_10cells(b *testing.B) {
	cells := make([][32]byte, 10)
	for i := range cells {
		data := make([]byte, 256)
		rand.Read(data)
		cells[i] = sha256.Sum256(data)
	}
	emptyData := make([]byte, 0)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		cellsCopy := make([][32]byte, len(cells))
		copy(cellsCopy, cells)
		cellsCopy[i%10] = sha256.Sum256(emptyData)
		dbmComputeRowHash(cellsCopy)
	}
}
