package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeSysNet makes sysfs/class/net/<iface>, with a driver module link unless
// module is "".
func fakeSysNet(t *testing.T, root, iface, module string) {
	t.Helper()
	driver := filepath.Join(root, "class", "net", iface, "device", "driver")
	if module == "" {
		driver = filepath.Join(root, "class", "net", iface)
	}
	if err := os.MkdirAll(driver, 0o755); err != nil {
		t.Fatal(err)
	}
	if module != "" {
		if err := os.Symlink("../../../module/"+module, filepath.Join(driver, "module")); err != nil {
			t.Fatal(err)
		}
	}
}

func TestWriteDetected(t *testing.T) {
	root := t.TempDir()
	fakeSysNet(t, root, "eth1", "igb")
	fakeSysNet(t, root, "eth0", "igb")
	fakeSysNet(t, root, "eth2", "mlx5_core")
	fakeSysNet(t, root, "lo", "")

	var out, notes bytes.Buffer
	if err := writeDetected(&out, &notes, root, "zroot", "123"); err != nil {
		t.Fatal(err)
	}
	want := "alpine-zfsboot.modules=igb,mlx5_core\nalpine-zfsboot.pool=zroot\nalpine-zfsboot.pool.guid=123\n"
	if out.String() != want {
		t.Errorf("out = %q, want %q", out.String(), want)
	}
	if !strings.Contains(notes.String(), "mlx5_core is not in the standard image") || strings.Contains(notes.String(), "igb is not") {
		t.Errorf("notes = %q", notes.String())
	}
}

func TestParsePoolList(t *testing.T) {
	name, guid, err := parsePoolList("zroot\t123\n")
	if err != nil || name != "zroot" || guid != "123" {
		t.Errorf("got %q %q %v", name, guid, err)
	}
	for _, raw := range []string{"", "zroot\t1\ntank\t2\n", "zroot\n"} {
		if _, _, err := parsePoolList(raw); err == nil {
			t.Errorf("parsePoolList(%q): no error", raw)
		}
	}
}
