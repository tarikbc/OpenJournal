package codes_test

import (
	"bytes"
	"strings"
	"testing"

	"github.com/tarikbc/openjournal/server/internal/codes"
)

func TestInviteCodeAlphabetAndLength(t *testing.T) {
	c := codes.NewInviteCode()
	if len(c) != 8 || strings.Trim(c, "0123456789ABCDEFGHJKMNPQRSTVWXYZ") != "" {
		t.Fatalf("bad code %q", c)
	}
}

func TestHashNormalizesInviteCode(t *testing.T) {
	if !bytes.Equal(codes.HashInviteCode("ab12-cd34"), codes.HashInviteCode("AB12CD34")) {
		t.Fatal("not normalized")
	}
}

func TestHashTokenDoesNotNormalize(t *testing.T) {
	if bytes.Equal(codes.HashToken("ab-c"), codes.HashToken("ABC")) {
		t.Fatal("token hash must not normalize")
	}
}

func TestNewTokenIsUniqueBase64URL(t *testing.T) {
	a, b := codes.NewToken(), codes.NewToken()
	if a == b || len(a) != 43 || strings.ContainsAny(a, "+/=") {
		t.Fatalf("bad tokens %q %q", a, b)
	}
}

func TestNewIDIsUniqueHex(t *testing.T) {
	a, b := codes.NewID(), codes.NewID()
	if a == b || len(a) != 32 || strings.Trim(a, "0123456789abcdef") != "" {
		t.Fatalf("bad ids %q %q", a, b)
	}
}
