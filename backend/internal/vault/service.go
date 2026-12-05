package vault

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"strings"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
)

const (
	// CurrentVaultVersion is the v1 client-side E2EE vault envelope version.
	CurrentVaultVersion uint32 = 1
	// KDFIDHKDFSHA256V1 identifies HKDF-SHA256 key wrapping with a 256-bit Recovery Key.
	KDFIDHKDFSHA256V1 = "hkdf-sha256-v1"
	// RecoverySaltBytes is the required length of the per-vault recovery salt.
	RecoverySaltBytes = 32
	// WrappedMasterKeyV1Bytes is [1B version][12B nonce][32B ciphertext][16B GCM tag].
	WrappedMasterKeyV1Bytes = 61
	// EnvelopeVersionV1 is the leading version byte for v1 wrapped master keys.
	EnvelopeVersionV1 byte = 0x01
)

var (
	// ErrInvalidInput indicates malformed vault parameters or wire envelope lengths.
	ErrInvalidInput = errors.New("invalid vault input")
	// ErrVaultNotFound indicates the authenticated user has not created a vault yet.
	ErrVaultNotFound = errors.New("vault not found")
	// ErrVaultAlreadyExists indicates the authenticated user already has an initialized vault.
	ErrVaultAlreadyExists = errors.New("vault already exists")
	// ErrVersionConflict indicates a concurrent Recovery Key rotation changed recovery_key_version.
	ErrVersionConflict = errors.New("vault recovery key version conflict")
)

// ServiceConfig configures the zero-knowledge VaultService.
type ServiceConfig struct {
	Pool   *pgxpool.Pool
	Now    func() time.Time
	Logger *slog.Logger
}

// Service manages opaque client-side key-wrapping metadata in user_vaults.
type Service struct {
	pool   *pgxpool.Pool
	now    func() time.Time
	logger *slog.Logger
}

// UserVault holds the opaque client-wrapped master key metadata for a tenant.
type UserVault struct {
	VaultVersion       uint32
	KDFID              string
	RecoverySalt       []byte
	WrappedMasterKey   []byte
	RecoveryKeyVersion uint32
	CreatedAt          time.Time
	UpdatedAt          time.Time
}

// CreateVaultInput carries client-generated wrapping material for initial vault creation.
type CreateVaultInput struct {
	VaultVersion     uint32
	KDFID            string
	RecoverySalt     []byte
	WrappedMasterKey []byte
}

// RotateRecoveryKeyInput carries re-wrapped master key material and optimistic concurrency version.
type RotateRecoveryKeyInput struct {
	ExpectedRecoveryKeyVersion uint32
	KDFID                      string
	RecoverySalt               []byte
	WrappedMasterKey           []byte
}

// NewService constructs a VaultService backed by PostgreSQL.
func NewService(cfg *ServiceConfig) *Service {
	var (
		pool   *pgxpool.Pool
		nowFn  func() time.Time
		logger *slog.Logger
	)
	if cfg != nil {
		pool = cfg.Pool
		nowFn = cfg.Now
		logger = cfg.Logger
	}
	if nowFn == nil {
		nowFn = time.Now
	}
	return &Service{
		pool:   pool,
		now:    nowFn,
		logger: cmp.Or(logger, slog.Default()),
	}
}

// GetVault returns the authenticated user's vault metadata or ErrVaultNotFound.
func (s *Service) GetVault(ctx context.Context, userID uuid.UUID) (*UserVault, error) {
	if s.pool == nil {
		return nil, errors.New("vault database pool is not configured")
	}

	var out UserVault
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		v, err := scanUserVault(tx.QueryRow(ctx, `
			SELECT vault_version, kdf_id, recovery_salt, wrapped_master_key,
			       recovery_key_version, created_at, updated_at
			FROM user_vaults
			WHERE user_id = $1
		`, userID.String()))
		if err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return ErrVaultNotFound
			}
			return fmt.Errorf("select user vault: %w", err)
		}
		out = v
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// CreateVault persists initial wrapped master key metadata once per user.
func (s *Service) CreateVault(ctx context.Context, userID uuid.UUID, in *CreateVaultInput) (*UserVault, error) {
	if s.pool == nil {
		return nil, errors.New("vault database pool is not configured")
	}
	if err := validateCreateInput(in); err != nil {
		return nil, err
	}

	now := s.now().UTC()
	var out UserVault
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var exists int
		if err := tx.QueryRow(ctx, `SELECT 1 FROM users WHERE id = $1`, userID.String()).Scan(&exists); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return auth.ErrUserNotFound
			}
			return fmt.Errorf("verify vault user exists: %w", err)
		}
		isPro, err := auth.HasActiveProTx(ctx, tx, userID, now)
		if err != nil {
			return err
		}
		if !isPro {
			return auth.ErrProRequired
		}

		v, err := scanUserVault(tx.QueryRow(ctx, `
			INSERT INTO user_vaults (
				user_id, vault_version, kdf_id, recovery_salt, wrapped_master_key, recovery_key_version
			) VALUES ($1, $2, $3, $4, $5, 1)
			RETURNING vault_version, kdf_id, recovery_salt, wrapped_master_key,
			          recovery_key_version, created_at, updated_at
		`, userID.String(), int16(in.VaultVersion), strings.TrimSpace(in.KDFID), in.RecoverySalt, in.WrappedMasterKey))
		if err != nil {
			if pgErr, ok := errors.AsType[*pgconn.PgError](err); ok {
				switch pgErr.Code {
				case "23505":
					return ErrVaultAlreadyExists
				case "23503":
					return auth.ErrUserNotFound
				}
			}
			return fmt.Errorf("insert user vault: %w", err)
		}
		out = v
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// RotateRecoveryKey replaces the recovery salt and wrapped master key under optimistic concurrency.
func (s *Service) RotateRecoveryKey(ctx context.Context, userID uuid.UUID, in *RotateRecoveryKeyInput) (*UserVault, error) {
	if s.pool == nil {
		return nil, errors.New("vault database pool is not configured")
	}
	if err := validateRotateInput(in); err != nil {
		return nil, err
	}

	now := s.now().UTC()
	var out UserVault
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var userExists int
		if err := tx.QueryRow(ctx, `SELECT 1 FROM users WHERE id = $1`, userID.String()).Scan(&userExists); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return auth.ErrUserNotFound
			}
			return fmt.Errorf("verify vault user exists: %w", err)
		}
		isPro, err := auth.HasActiveProTx(ctx, tx, userID, now)
		if err != nil {
			return err
		}
		if !isPro {
			return auth.ErrProRequired
		}

		v, err := scanUserVault(tx.QueryRow(ctx, `
			UPDATE user_vaults
			SET kdf_id = $2,
			    recovery_salt = $3,
			    wrapped_master_key = $4,
			    recovery_key_version = recovery_key_version + 1
			WHERE user_id = $1 AND recovery_key_version = $5
			RETURNING vault_version, kdf_id, recovery_salt, wrapped_master_key,
			          recovery_key_version, created_at, updated_at
		`, userID.String(), strings.TrimSpace(in.KDFID), in.RecoverySalt, in.WrappedMasterKey, int32(in.ExpectedRecoveryKeyVersion)))
		if err == nil {
			out = v
			return nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return fmt.Errorf("update user vault recovery key: %w", err)
		}

		var exists int
		checkErr := tx.QueryRow(ctx, `SELECT 1 FROM user_vaults WHERE user_id = $1`, userID.String()).Scan(&exists)
		if errors.Is(checkErr, pgx.ErrNoRows) {
			return ErrVaultNotFound
		}
		if checkErr != nil {
			return fmt.Errorf("check user vault existence: %w", checkErr)
		}
		return ErrVersionConflict
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

func validateCreateInput(in *CreateVaultInput) error {
	if in == nil {
		return fmt.Errorf("%w: input is required", ErrInvalidInput)
	}
	if in.VaultVersion != CurrentVaultVersion {
		return fmt.Errorf("%w: unsupported vault_version %d", ErrInvalidInput, in.VaultVersion)
	}
	return validateWrappingMaterial(in.KDFID, in.RecoverySalt, in.WrappedMasterKey)
}

func validateRotateInput(in *RotateRecoveryKeyInput) error {
	if in == nil {
		return fmt.Errorf("%w: input is required", ErrInvalidInput)
	}
	if in.ExpectedRecoveryKeyVersion == 0 || in.ExpectedRecoveryKeyVersion > math.MaxInt32 {
		return fmt.Errorf("%w: expected_recovery_key_version must be positive", ErrInvalidInput)
	}
	return validateWrappingMaterial(in.KDFID, in.RecoverySalt, in.WrappedMasterKey)
}

func validateWrappingMaterial(kdfID string, recoverySalt, wrappedMasterKey []byte) error {
	if strings.TrimSpace(kdfID) != KDFIDHKDFSHA256V1 {
		return fmt.Errorf("%w: unsupported kdf_id", ErrInvalidInput)
	}
	if len(recoverySalt) != RecoverySaltBytes {
		return fmt.Errorf("%w: recovery_salt must be %d bytes", ErrInvalidInput, RecoverySaltBytes)
	}
	if len(wrappedMasterKey) != WrappedMasterKeyV1Bytes {
		return fmt.Errorf("%w: wrapped_master_key must be %d bytes", ErrInvalidInput, WrappedMasterKeyV1Bytes)
	}
	if wrappedMasterKey[0] != EnvelopeVersionV1 {
		return fmt.Errorf("%w: unsupported wrapped_master_key version byte", ErrInvalidInput)
	}
	return nil
}

func scanUserVault(row pgx.Row) (UserVault, error) {
	var (
		vaultVersion       int16
		kdfID              string
		recoverySalt       []byte
		wrappedMasterKey   []byte
		recoveryKeyVersion int32
		createdAt          time.Time
		updatedAt          time.Time
	)
	if err := row.Scan(
		&vaultVersion,
		&kdfID,
		&recoverySalt,
		&wrappedMasterKey,
		&recoveryKeyVersion,
		&createdAt,
		&updatedAt,
	); err != nil {
		return UserVault{}, err
	}
	if vaultVersion < 1 || recoveryKeyVersion < 1 {
		return UserVault{}, fmt.Errorf("invalid persisted vault version metadata: %d/%d", vaultVersion, recoveryKeyVersion)
	}
	return UserVault{
		VaultVersion:       uint32(vaultVersion),
		KDFID:              kdfID,
		RecoverySalt:       recoverySalt,
		WrappedMasterKey:   wrappedMasterKey,
		RecoveryKeyVersion: uint32(recoveryKeyVersion),
		CreatedAt:          createdAt,
		UpdatedAt:          updatedAt,
	}, nil
}
