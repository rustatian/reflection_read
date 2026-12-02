// Package books implements catalog book search, cover normalization, and AI skill suggestions.
package books

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	_ "image/png" // Register PNG decoder for source cover normalization.
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"time"

	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp" // Register WebP decoder for source cover normalization.
)

const (
	// DefaultCoverMaxWidth is the target maximum width in pixels for normalized catalog covers.
	DefaultCoverMaxWidth = 400
	// MaxCoverDownloadBytes caps remote cover downloads at 5 MiB.
	MaxCoverDownloadBytes int64 = 5 * 1024 * 1024

	maxCoverDimension = 4096
	maxCoverPixels    = 16_000_000
	coverJPEGQuality  = 82
	coverHTTPTimeout  = 10 * time.Second
	maxCoverRedirects = 3
)

var restrictedCoverPrefixes = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
	netip.MustParsePrefix("::/96"),
	netip.MustParsePrefix("64:ff9b::/96"),
	netip.MustParsePrefix("100::/64"),
	netip.MustParsePrefix("2001::/32"),
	netip.MustParsePrefix("2001:db8::/32"),
	netip.MustParsePrefix("2002::/16"),
	netip.MustParsePrefix("fec0::/10"),
}

// ErrInvalidCoverImage indicates a rejected MIME type, oversized payload, invalid dimensions, or corrupt image.
var ErrInvalidCoverImage = errors.New("invalid cover image")

// NormalizeCoverImage validates raw image bytes, resizes images wider than maxWidth proportionally,
// and encodes a clean JPEG cover suitable for immutable GCS catalog caching.
func NormalizeCoverImage(data []byte, maxWidth int) ([]byte, error) {
	if len(data) == 0 {
		return nil, fmt.Errorf("%w: empty image data", ErrInvalidCoverImage)
	}
	if maxWidth <= 0 {
		maxWidth = DefaultCoverMaxWidth
	}

	switch mimeType := http.DetectContentType(data); mimeType {
	case "image/jpeg", "image/png", "image/webp":
	default:
		return nil, fmt.Errorf("%w: unsupported mime type %q", ErrInvalidCoverImage, mimeType)
	}

	// Inspect header dimensions before full pixel decode to block decompression bombs.
	cfg, _, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("%w: decode config: %w", ErrInvalidCoverImage, err)
	}
	if cfg.Width <= 0 || cfg.Height <= 0 || cfg.Width > maxCoverDimension || cfg.Height > maxCoverDimension {
		return nil, fmt.Errorf("%w: dimensions %dx%d out of bounds", ErrInvalidCoverImage, cfg.Width, cfg.Height)
	}
	if int64(cfg.Width)*int64(cfg.Height) > maxCoverPixels {
		return nil, fmt.Errorf("%w: pixel count exceeds limit", ErrInvalidCoverImage)
	}

	src, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("%w: decode image: %w", ErrInvalidCoverImage, err)
	}

	bounds := src.Bounds()
	dstW := bounds.Dx()
	dstH := bounds.Dy()
	if dstW > maxWidth {
		dstW = maxWidth
		dstH = max(1, (bounds.Dy()*maxWidth)/bounds.Dx())
	}

	// Composite onto a white canvas so transparent PNG/WebP covers do not encode with black backgrounds in JPEG.
	dst := image.NewRGBA(image.Rect(0, 0, dstW, dstH))
	draw.Draw(dst, dst.Bounds(), image.NewUniform(color.White), image.Point{}, draw.Src)
	if dstW == bounds.Dx() && dstH == bounds.Dy() {
		draw.Draw(dst, dst.Bounds(), src, bounds.Min, draw.Over)
	} else {
		draw.CatmullRom.Scale(dst, dst.Bounds(), src, bounds, draw.Over, nil)
	}

	var out bytes.Buffer
	if err := jpeg.Encode(&out, dst, &jpeg.Options{Quality: coverJPEGQuality}); err != nil {
		return nil, fmt.Errorf("encode normalized jpeg: %w", err)
	}
	return out.Bytes(), nil
}

func newSafeCoverHTTPClient() *http.Client {
	dialer := &net.Dialer{Timeout: 5 * time.Second}
	transport := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, fmt.Errorf("parse cover host: %w", err)
			}
			ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
			if err != nil {
				return nil, fmt.Errorf("resolve cover host: %w", err)
			}
			if len(ips) == 0 {
				return nil, fmt.Errorf("%w: cover host returned no ip addresses", ErrInvalidCoverImage)
			}
			for _, ip := range ips {
				if !IsPublicCoverIP(ip) {
					return nil, fmt.Errorf("%w: cover host resolves to restricted ip", ErrInvalidCoverImage)
				}
			}

			// Try each validated IP so dual-stack CDNs fall back to IPv4 on IPv4-only Cloud Run VPCs.
			var lastErr error
			for _, ip := range ips {
				conn, dialErr := dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
				if dialErr == nil {
					return conn, nil
				}
				lastErr = dialErr
			}
			return nil, lastErr
		},
	}

	return &http.Client{
		Timeout:   coverHTTPTimeout,
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) > maxCoverRedirects {
				return fmt.Errorf("%w: too many cover redirects", ErrInvalidCoverImage)
			}
			if req.URL.Scheme != "https" && req.URL.Scheme != "http" {
				return fmt.Errorf("%w: unsupported redirect scheme", ErrInvalidCoverImage)
			}
			return nil
		},
	}
}

// IsPublicCoverIP reports whether ip is a globally routable unicast IP allowed for remote cover fetches.
func IsPublicCoverIP(ip netip.Addr) bool {
	if !ip.IsValid() || ip.Zone() != "" {
		return false
	}
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() ||
		ip.IsPrivate() ||
		ip.IsLoopback() ||
		ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() ||
		ip.IsMulticast() ||
		ip.IsUnspecified() {
		return false
	}
	for _, prefix := range restrictedCoverPrefixes {
		if prefix.Contains(ip) {
			return false
		}
	}
	return true
}

func fetchAndNormalizeCover(ctx context.Context, client *http.Client, rawURL string) ([]byte, error) {
	parsed, err := url.Parse(rawURL)
	if err != nil || parsed.Hostname() == "" || (parsed.Scheme != "https" && parsed.Scheme != "http") {
		return nil, fmt.Errorf("%w: invalid source cover url", ErrInvalidCoverImage)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, fmt.Errorf("build cover request: %w", err)
	}
	req.Header.Set("Accept", "image/webp,image/png,image/jpeg,*/*;q=0.1")

	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("fetch source cover: %w", err)
	}
	defer func() {
		_ = resp.Body.Close()
	}()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%w: source cover returned status %d", ErrInvalidCoverImage, resp.StatusCode)
	}

	data, err := io.ReadAll(io.LimitReader(resp.Body, MaxCoverDownloadBytes+1))
	if err != nil {
		return nil, fmt.Errorf("read source cover: %w", err)
	}
	if int64(len(data)) > MaxCoverDownloadBytes {
		return nil, fmt.Errorf("%w: cover exceeds %d bytes", ErrInvalidCoverImage, MaxCoverDownloadBytes)
	}

	return NormalizeCoverImage(data, DefaultCoverMaxWidth)
}
