package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/unidoc/alpine-zfsboot/internal/layout"
	"github.com/unidoc/alpine-zfsboot/internal/release"
)

// Answering no to the update prompt leaves the pin as it was.
func TestDeclinedUpdateKeepsPin(t *testing.T) {
	saved, stdin := bootPoolPin, os.Stdin
	t.Cleanup(func() { bootPoolPin, os.Stdin = saved, stdin })
	bootPoolPin = func(string) (string, error) { return "zroot:111", nil }
	f := newFakeHost(t, true)
	a := f.addESP("AAAA-0001", "/dev/vda1")
	root := f.mountAsRoot(a)
	if c := runInstall(installRun{arch: detectArch(), uefi: true, mountpoint: filepath.Join(root, "boot/efi"), yes: true,
		efi: uefiBuild(t, "20261001T000000Z"), sshKey: testSSHKey}); c != 0 {
		t.Fatal("install", c)
	}
	f.mounts = map[string]string{}
	before := readESP(t, a, layout.ConfigFile)
	bootPoolPin = func(string) (string, error) { return "zroot:222", nil }
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	w.WriteString("n\n")
	w.Close()
	os.Stdin = r
	out := captureOutput(t, func() {
		runUpdate("/", "", hostOpts{}, false, uefiBuild(t, "20261005T000000Z"), release.BIOSSources{}, biosOpts{})
	})
	if !strings.Contains(out, "not updated") {
		t.Fatalf("the prompt was not declined:\n%s", out)
	}
	if after := readESP(t, a, layout.ConfigFile); after != before {
		t.Errorf("declined update changed the config: %q -> %q", before, after)
	}
}
