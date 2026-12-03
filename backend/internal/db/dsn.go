package db

import (
	"cmp"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
)

const (
	defaultDBPort    = "5432"
	defaultDBSSLMode = "require"
)

// ResolveDatabaseURL returns DATABASE_URL when set, or builds a PostgreSQL URL from discrete DB_* variables.
// Returning an empty string with a nil error means no database configuration is present.
func ResolveDatabaseURL(lookup func(string) string) (string, error) {
	if lookup == nil {
		lookup = os.Getenv
	}

	if explicit := strings.TrimSpace(lookup("DATABASE_URL")); explicit != "" {
		return explicit, nil
	}

	host := strings.TrimSpace(lookup("DB_HOST"))
	portRaw := strings.TrimSpace(lookup("DB_PORT"))
	name := strings.TrimSpace(lookup("DB_NAME"))
	user := strings.TrimSpace(lookup("DB_USER"))
	password := strings.TrimSpace(lookup("DB_PASSWORD"))
	sslModeRaw := strings.TrimSpace(lookup("DB_SSLMODE"))

	if host == "" && portRaw == "" && name == "" && user == "" && password == "" && sslModeRaw == "" {
		return "", nil
	}

	if host == "" {
		return "", errors.New("DB_HOST is required when discrete DB_* variables are set")
	}
	if name == "" {
		return "", errors.New("DB_NAME is required when discrete DB_* variables are set")
	}
	if user == "" {
		return "", errors.New("DB_USER is required when discrete DB_* variables are set")
	}
	if password == "" {
		return "", errors.New("DB_PASSWORD is required when discrete DB_* variables are set")
	}

	port := cmp.Or(portRaw, defaultDBPort)
	portNum, err := strconv.Atoi(port)
	if err != nil || portNum < 1 || portNum > 65535 {
		return "", fmt.Errorf("DB_PORT must be a valid TCP port (1-65535): %q", port)
	}

	sslMode := cmp.Or(sslModeRaw, defaultDBSSLMode)

	u := &url.URL{
		Scheme: "postgres",
		User:   url.UserPassword(user, password),
		Host:   net.JoinHostPort(host, strconv.Itoa(portNum)),
		Path:   name,
	}
	q := u.Query()
	q.Set("sslmode", sslMode)
	u.RawQuery = q.Encode()

	return u.String(), nil
}
