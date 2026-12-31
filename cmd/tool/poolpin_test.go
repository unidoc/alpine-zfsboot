package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/unidoc/alpine-zfsboot/internal/layout"
)

func TestPinFromPoolList(t *testing.T) {
	for _, c := range []struct{ raw, boot, want string }{
		{"zroot\t111\n", "", "zroot:111"},
		{"tank\t222\nzroot\t111\n", "zroot", "zroot:111"},
		{"tank\t222\nzroot\t111\n", "", ""},
		{"tank\t222\n", "zroot", ""},
		{"", "zroot", ""},
	} {
		got, err := pinFromPoolList(c.raw, c.boot)
		if got != c.want || (err == nil) != (c.want != "") {
			t.Errorf("pinFromPoolList(%q, %q) = %q, %v; want %q", c.raw, c.boot, got, err, c.want)
		}
	}
}

func TestRecordPinAndPinProblem(t *testing.T) {
	saved := bootPoolPin
	t.Cleanup(func() { bootPoolPin = saved })
	bootPoolPin = func(string) (string, error) { return "zroot:222", nil }

	mnt := t.TempDir()
	cfg := filepath.Join(mnt, layout.ConfigFile)
	if err := os.MkdirAll(filepath.Dir(cfg), 0o755); err != nil {
		t.Fatal(err)
	}
	set := func(content string) {
		if err := os.WriteFile(cfg, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	set("alpine-zfsboot.net=auto\nalpine-zfsboot.pool.guid=zroot:111\n")
	if pinProblem(mnt, "zroot") == nil {
		t.Error("a stale pin is not reported")
	}
	if wrote, err := recordPin(mnt, "zroot"); !wrote || err != nil {
		t.Fatalf("recordPin = %v, %v", wrote, err)
	}
	got, _ := os.ReadFile(cfg)
	if string(got) != "alpine-zfsboot.net=auto\nalpine-zfsboot.pool.guid=zroot:222\n" {
		t.Errorf("config = %q", got)
	}
	if err := pinProblem(mnt, "zroot"); err != nil {
		t.Errorf("a current pin is reported: %v", err)
	}
	if wrote, err := recordPin(mnt, "zroot"); wrote || err != nil {
		t.Errorf("second recordPin = %v, %v", wrote, err)
	}

	set("alpine-zfsboot.pool.guid=tank:9\n")
	if pinProblem(mnt, "zroot") == nil {
		t.Error("a pin about another pool is not reported")
	}

	set("alpine-zfsboot.pool.guid=off\n")
	if wrote, err := recordPin(mnt, "zroot"); wrote || err != nil || pinProblem(mnt, "zroot") != nil {
		t.Errorf("off is not respected: %v, %v", wrote, err)
	}
}
