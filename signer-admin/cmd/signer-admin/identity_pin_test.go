package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// identity connects as import does, so the rule of the image pin holds for
// it too: a cloud.json whose pin no allowed_image_measurements of the
// cluster lists is refused before any request reaches the runner, by
// -cluster and by -conn with -setup, and -conn without -setup has no list
// to check against. A listed pin goes on to the runner, where the Nitro
// verifier refuses the fake runner's dev document.
func TestIdentityHeldToImagePin(t *testing.T) {
	p := newImagePinFixture(t)
	outPath := filepath.Join(t.TempDir(), "identity.json")
	p.writeConn(t, map[string]any{"nitro_pcrs": nitroPins("22")})
	const want = "allowed_image_measurements"
	wantIn(t, failTool(t, "identity", "-cluster", p.cl, "-signer", p.m.name, "-out", outPath), want, "nitro", strings.Repeat("22", 8))
	wantIn(t, failTool(t, "identity", "-conn", p.m.cloudPath, "-setup", p.setup, "-out", outPath), want, "nitro", strings.Repeat("22", 8))
	// -conn without -setup has no list to check against.
	wantIn(t, failTool(t, "identity", "-conn", p.m.cloudPath, "-out", outPath), "-conn needs -setup")
	if n := p.requests(); n != 0 {
		t.Fatalf("%d requests reached a runner whose pin no list names", n)
	}
	if _, err := os.Stat(outPath); !os.IsNotExist(err) {
		t.Fatalf("a refused identity wrote %s (%v)", outPath, err)
	}

	// The listed image: the check passes and the Nitro verifier refuses
	// the fake runner's dev document.
	p.writeConn(t, map[string]any{"nitro_pcrs": nitroPins("11")})
	before := p.requests()
	if out := failTool(t, "identity", "-conn", p.m.cloudPath, "-setup", p.setup, "-out", outPath); strings.Contains(out, want) {
		t.Fatalf("a listed pin refused:\n%s", out)
	}
	if p.requests() == before {
		t.Fatal("a listed pin did not reach the runner")
	}
}
