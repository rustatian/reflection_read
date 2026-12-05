package vault_test

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json/v2"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	crockfordAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	vectorRelPath     = "../../../ios/Packages/ReflectionReadCore/Tests/ReflectionReadCoreTests/Resources/e2ee_v1_vectors.json"
)

type e2eeVectors struct {
	Version     int                `json:"version"`
	RecoveryKey recoveryKeyVector  `json:"recovery_key"`
	VaultWrap   vaultWrapVector    `json:"vault_wrap"`
	Records     []recordVector     `json:"records"`
	Blobs       []blobStreamVector `json:"blobs"`
}

type recoveryKeyVector struct {
	RawHex      string `json:"raw_hex"`
	ChecksumHex string `json:"checksum_hex"`
	Encoded     string `json:"encoded"`
	NoisyInput  string `json:"noisy_input"`
}

type vaultWrapVector struct {
	UserID              string `json:"user_id"`
	VaultVersion        uint32 `json:"vault_version"`
	KDFID               string `json:"kdf_id"`
	RecoveryKeyHex      string `json:"recovery_key_hex"`
	MasterKeyHex        string `json:"master_key_hex"`
	RecoverySaltHex     string `json:"recovery_salt_hex"`
	NonceHex            string `json:"nonce_hex"`
	DerivedWrapKeyHex   string `json:"derived_wrap_key_hex"`
	AADHex              string `json:"aad_hex"`
	WrappedMasterKeyHex string `json:"wrapped_master_key_hex"`
}

type recordVector struct {
	Name                string `json:"name"`
	UserID              string `json:"user_id"`
	RecordID            string `json:"record_id"`
	Version             uint64 `json:"version"`
	MasterKeyHex        string `json:"master_key_hex"`
	SaltHex             string `json:"salt_hex"`
	NonceHex            string `json:"nonce_hex"`
	PlaintextUTF8       string `json:"plaintext_utf8"`
	DerivedRecordKeyHex string `json:"derived_record_key_hex"`
	AADHex              string `json:"aad_hex"`
	EnvelopeHex         string `json:"envelope_hex"`
}

type blobStreamVector struct {
	Name              string   `json:"name"`
	UserID            string   `json:"user_id"`
	BlobID            string   `json:"blob_id"`
	ChunkSize         uint32   `json:"chunk_size"`
	MasterKeyHex      string   `json:"master_key_hex"`
	BlobSaltHex       string   `json:"blob_salt_hex"`
	ChunkNoncesHex    []string `json:"chunk_nonces_hex"`
	PlaintextHex      string   `json:"plaintext_hex"`
	DerivedBlobKeyHex string   `json:"derived_blob_key_hex"`
	EncryptedBlobHex  string   `json:"encrypted_blob_hex"`
}

func TestCrossPlatformE2EEV1Vectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Clean(vectorRelPath))
	if err != nil {
		t.Fatalf("read shared crypto vectors: %v", err)
	}

	var vec e2eeVectors
	if err := json.Unmarshal(raw, &vec); err != nil {
		t.Fatalf("unmarshal shared crypto vectors: %v", err)
	}
	if vec.Version != 1 {
		t.Fatalf("unexpected vector version %d", vec.Version)
	}

	t.Run("recovery_key", func(t *testing.T) {
		rawKey := mustDecodeHex(t, vec.RecoveryKey.RawHex)
		check := recoveryKeyChecksum(rawKey)
		if got := hex.EncodeToString(check); got != vec.RecoveryKey.ChecksumHex {
			t.Fatalf("checksum mismatch: got %s want %s", got, vec.RecoveryKey.ChecksumHex)
		}
		encoded := encodeRecoveryKey(rawKey)
		if encoded != vec.RecoveryKey.Encoded {
			t.Fatalf("encoded recovery key mismatch: got %s want %s", encoded, vec.RecoveryKey.Encoded)
		}
		decoded, err := decodeRecoveryKey(vec.RecoveryKey.NoisyInput)
		if err != nil {
			t.Fatalf("decode noisy recovery key: %v", err)
		}
		if !bytes.Equal(decoded, rawKey) {
			t.Fatalf("decoded noisy key mismatch: got %x want %x", decoded, rawKey)
		}

		// Flip one character and verify checksum rejects tampering.
		tampered := []byte(encoded)
		if tampered[0] == '0' {
			tampered[0] = '1'
		} else {
			tampered[0] = '0'
		}
		if _, err := decodeRecoveryKey(string(tampered)); err == nil {
			t.Fatal("expected tampered recovery key to fail checksum")
		}
	})

	t.Run("vault_wrap", func(t *testing.T) {
		v := vec.VaultWrap
		rk := mustDecodeHex(t, v.RecoveryKeyHex)
		mk := mustDecodeHex(t, v.MasterKeyHex)
		salt := mustDecodeHex(t, v.RecoverySaltHex)
		nonce := mustDecodeHex(t, v.NonceHex)

		wrapKey, err := hkdf.Key(sha256.New, rk, salt, "rr-v1:vault-wrap:"+strings.ToLower(v.UserID), 32)
		if err != nil {
			t.Fatalf("derive wrap key: %v", err)
		}
		if got := hex.EncodeToString(wrapKey); got != v.DerivedWrapKeyHex {
			t.Fatalf("wrap key mismatch: got %s want %s", got, v.DerivedWrapKeyHex)
		}

		aad := fmt.Appendf(nil, "rr-v1|vault|%s|%d", strings.ToLower(v.UserID), v.VaultVersion)
		if got := hex.EncodeToString(aad); got != v.AADHex {
			t.Fatalf("vault AAD mismatch: got %s want %s", got, v.AADHex)
		}

		sealed := sealAESGCM(t, wrapKey, nonce, mk, aad)
		envelope := make([]byte, 0, 1+len(nonce)+len(sealed))
		envelope = append(envelope, 0x01)
		envelope = append(envelope, nonce...)
		envelope = append(envelope, sealed...)
		if len(envelope) != 61 {
			t.Fatalf("wrapped master key length = %d, want 61", len(envelope))
		}
		if got := hex.EncodeToString(envelope); got != v.WrappedMasterKeyHex {
			t.Fatalf("wrapped master key mismatch: got %s want %s", got, v.WrappedMasterKeyHex)
		}

		opened := openAESGCM(t, wrapKey, envelope[1:13], envelope[13:], aad)
		if !bytes.Equal(opened, mk) {
			t.Fatal("unwrapped master key did not match original")
		}
	})

	for _, tc := range vec.Records {
		t.Run("record_"+tc.Name, func(t *testing.T) {
			mk := mustDecodeHex(t, tc.MasterKeyHex)
			salt := mustDecodeHex(t, tc.SaltHex)
			nonce := mustDecodeHex(t, tc.NonceHex)

			recKey, err := hkdf.Key(sha256.New, mk, salt, "rr-v1:rec:"+strings.ToLower(tc.RecordID), 32)
			if err != nil {
				t.Fatalf("derive record key: %v", err)
			}
			if got := hex.EncodeToString(recKey); got != tc.DerivedRecordKeyHex {
				t.Fatalf("record key mismatch: got %s want %s", got, tc.DerivedRecordKeyHex)
			}

			aad := fmt.Appendf(nil, "rr-v1|rec|%s|%s|", strings.ToLower(tc.UserID), strings.ToLower(tc.RecordID))
			aad = binary.BigEndian.AppendUint64(aad, tc.Version)
			if got := hex.EncodeToString(aad); got != tc.AADHex {
				t.Fatalf("record AAD mismatch: got %s want %s", got, tc.AADHex)
			}

			sealed := sealAESGCM(t, recKey, nonce, []byte(tc.PlaintextUTF8), aad)
			envelope := make([]byte, 0, 1+len(salt)+len(nonce)+len(sealed))
			envelope = append(envelope, 0x01)
			envelope = append(envelope, salt...)
			envelope = append(envelope, nonce...)
			envelope = append(envelope, sealed...)
			if got := hex.EncodeToString(envelope); got != tc.EnvelopeHex {
				t.Fatalf("record envelope mismatch: got %s want %s", got, tc.EnvelopeHex)
			}

			opened := openAESGCM(t, recKey, envelope[33:45], envelope[45:], aad)
			if string(opened) != tc.PlaintextUTF8 {
				t.Fatalf("decrypted plaintext mismatch: got %q want %q", string(opened), tc.PlaintextUTF8)
			}
		})
	}

	for _, tc := range vec.Blobs {
		t.Run("blob_"+tc.Name, func(t *testing.T) {
			mk := mustDecodeHex(t, tc.MasterKeyHex)
			salt := mustDecodeHex(t, tc.BlobSaltHex)
			plaintext := mustDecodeHex(t, tc.PlaintextHex)

			blobKey, err := hkdf.Key(sha256.New, mk, salt, "rr-v1:blob:"+strings.ToLower(tc.BlobID), 32)
			if err != nil {
				t.Fatalf("derive blob key: %v", err)
			}
			if got := hex.EncodeToString(blobKey); got != tc.DerivedBlobKeyHex {
				t.Fatalf("blob key mismatch: got %s want %s", got, tc.DerivedBlobKeyHex)
			}

			nonces := make([][]byte, len(tc.ChunkNoncesHex))
			for i, h := range tc.ChunkNoncesHex {
				nonces[i] = mustDecodeHex(t, h)
			}

			encrypted := encryptBlobStream(t, blobKey, salt, tc.UserID, tc.BlobID, tc.ChunkSize, plaintext, nonces)
			if got := hex.EncodeToString(encrypted); got != tc.EncryptedBlobHex {
				t.Fatalf("encrypted blob mismatch:\ngot  %s\nwant %s", got, tc.EncryptedBlobHex)
			}

			decrypted, err := decryptBlobStream(blobKey, tc.UserID, tc.BlobID, encrypted)
			if err != nil {
				t.Fatalf("decrypt blob stream: %v", err)
			}
			if !bytes.Equal(decrypted, plaintext) {
				t.Fatalf("decrypted blob mismatch: len %d want %d", len(decrypted), len(plaintext))
			}

			// Verify truncation and trailing byte tampering are rejected.
			if _, err := decryptBlobStream(blobKey, tc.UserID, tc.BlobID, encrypted[:len(encrypted)-1]); err == nil {
				t.Fatal("expected truncated blob to fail decryption")
			}
			withTrailing := append(bytes.Clone(encrypted), 0x00)
			if _, err := decryptBlobStream(blobKey, tc.UserID, tc.BlobID, withTrailing); err == nil {
				t.Fatal("expected trailing garbage after final chunk to fail decryption")
			}
		})
	}
}

func recoveryKeyChecksum(raw []byte) []byte {
	h := sha256.New()
	_, _ = h.Write([]byte("rr-v1:rk-check|"))
	_, _ = h.Write(raw)
	sum := h.Sum(nil)
	return sum[:3]
}

func encodeRecoveryKey(raw []byte) string {
	payload := make([]byte, 0, len(raw)+3)
	payload = append(payload, raw...)
	payload = append(payload, recoveryKeyChecksum(raw)...)

	var chars strings.Builder
	var bitBuf uint32
	var bitCount uint
	symbolCount := 0
	for _, b := range payload {
		bitBuf = (bitBuf << 8) | uint32(b)
		bitCount += 8
		for bitCount >= 5 {
			bitCount -= 5
			idx := (bitBuf >> bitCount) & 0x1F
			if symbolCount > 0 && symbolCount%4 == 0 {
				chars.WriteByte('-')
			}
			chars.WriteByte(crockfordAlphabet[idx])
			symbolCount++
		}
	}
	return chars.String()
}

func decodeRecoveryKey(input string) ([]byte, error) {
	var values []byte
	for _, r := range strings.ToUpper(input) {
		switch r {
		case '-', ' ', '\t', '\n', '\r':
			continue
		case 'O':
			r = '0'
		case 'I', 'L':
			r = '1'
		}
		idx := strings.IndexRune(crockfordAlphabet, r)
		if idx < 0 {
			return nil, errors.New("invalid recovery key character")
		}
		values = append(values, byte(idx))
	}
	if len(values) != 56 {
		return nil, errors.New("invalid recovery key length")
	}

	out := make([]byte, 0, 35)
	var bitBuf uint32
	var bitCount uint
	for _, v := range values {
		bitBuf = (bitBuf << 5) | uint32(v)
		bitCount += 5
		for bitCount >= 8 {
			bitCount -= 8
			out = append(out, byte((bitBuf>>bitCount)&0xFF))
		}
	}
	raw := out[:32]
	wantCheck := recoveryKeyChecksum(raw)
	if !bytes.Equal(out[32:35], wantCheck) {
		return nil, errors.New("invalid recovery key checksum")
	}
	return raw, nil
}

func encryptBlobStream(
	t *testing.T,
	blobKey, blobSalt []byte,
	userID, blobID string,
	chunkSize uint32,
	plaintext []byte,
	nonces [][]byte,
) []byte {
	t.Helper()

	var buf bytes.Buffer
	buf.WriteString("RRE1")
	buf.WriteByte(0x01)
	buf.Write(blobSalt)
	buf.Write(binary.BigEndian.AppendUint32(nil, chunkSize))

	chunkCount := max((len(plaintext)+int(chunkSize)-1)/int(chunkSize), 1)
	if len(nonces) != chunkCount {
		t.Fatalf("nonce count = %d, want %d", len(nonces), chunkCount)
	}

	for idx := range chunkCount {
		start := idx * int(chunkSize)
		end := min(start+int(chunkSize), len(plaintext))
		chunk := plaintext[start:end]
		isFinal := byte(0)
		if idx == chunkCount-1 {
			isFinal = 1
		}
		aad := blobChunkAAD(userID, blobID, uint32(idx), isFinal)
		sealed := sealAESGCM(t, blobKey, nonces[idx], chunk, aad)
		buf.Write(binary.BigEndian.AppendUint32(nil, uint32(len(chunk))))
		buf.Write(nonces[idx])
		buf.Write(sealed)
	}
	return buf.Bytes()
}

func decryptBlobStream(blobKey []byte, userID, blobID string, data []byte) ([]byte, error) {
	if len(data) < 41 || string(data[:4]) != "RRE1" || data[4] != 0x01 {
		return nil, errors.New("invalid blob header")
	}
	chunkSize := binary.BigEndian.Uint32(data[37:41])
	if chunkSize < 4096 || chunkSize > 1<<20 {
		return nil, errors.New("invalid chunk size")
	}

	block, err := aes.NewCipher(blobKey)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}

	pos := 41
	var out bytes.Buffer
	for idx := uint32(0); ; idx++ {
		if pos+4+12+16 > len(data) {
			return nil, errors.New("truncated blob chunk")
		}
		ctLen := binary.BigEndian.Uint32(data[pos : pos+4])
		if ctLen > chunkSize {
			return nil, errors.New("chunk exceeds chunk size")
		}
		pos += 4
		frameEnd := pos + 12 + int(ctLen) + 16
		if frameEnd > len(data) {
			return nil, errors.New("truncated chunk payload")
		}
		nonce := data[pos : pos+12]
		sealed := data[pos+12 : frameEnd]
		pos = frameEnd

		isFinal := byte(0)
		if pos == len(data) {
			isFinal = 1
		}
		aad := blobChunkAAD(userID, blobID, idx, isFinal)
		plain, err := gcm.Open(nil, nonce, sealed, aad)
		if err != nil {
			return nil, err
		}
		out.Write(plain)
		if isFinal == 1 {
			return out.Bytes(), nil
		}
	}
}

func blobChunkAAD(userID, blobID string, chunkIdx uint32, isFinal byte) []byte {
	aad := fmt.Appendf(nil, "rr-v1|blob|%s|%s|", strings.ToLower(userID), strings.ToLower(blobID))
	aad = binary.BigEndian.AppendUint32(aad, chunkIdx)
	return append(aad, isFinal)
}

func sealAESGCM(t *testing.T, key, nonce, plaintext, aad []byte) []byte {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("aes.NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("cipher.NewGCM: %v", err)
	}
	return gcm.Seal(nil, nonce, plaintext, aad)
}

func openAESGCM(t *testing.T, key, nonce, ciphertext, aad []byte) []byte {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("aes.NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("cipher.NewGCM: %v", err)
	}
	plain, err := gcm.Open(nil, nonce, ciphertext, aad)
	if err != nil {
		t.Fatalf("gcm.Open: %v", err)
	}
	return plain
}

func mustDecodeHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatalf("hex.DecodeString(%q): %v", s, err)
	}
	return b
}
