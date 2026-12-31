// The root pool pin: alpine-zfsboot.pool.guid=<pool>:<guid> in EFI/ALPINE/config,
// written by install and update so that the boot takes this machine's own pool
// and no other one of the same name.
package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/unidoc/alpine-zfsboot/internal/espconfig"
	"github.com/unidoc/alpine-zfsboot/internal/layout"
)

// poolPinOff is the value an operator sets to keep the pin away.
const poolPinOff = "off"

// bootPoolPin returns "<pool>:<guid>" of the imported pool the loader boots.
// bootPool is the loader's own alpine-zfsboot.pool=, "" when it names none.
// A variable so tests do not depend on the machine's pools.
var bootPoolPin = func(bootPool string) (string, error) {
	raw, err := exec.Command("zpool", "list", "-H", "-o", "name,guid").Output()
	if err != nil {
		return "", fmt.Errorf("zpool list: %w", err)
	}
	return pinFromPoolList(string(raw), bootPool)
}

func pinFromPoolList(raw, bootPool string) (string, error) {
	guids := map[string]string{}
	var names []string
	for _, line := range strings.Split(raw, "\n") {
		if f := strings.Fields(line); len(f) == 2 {
			guids[f[0]] = f[1]
			names = append(names, f[0])
		}
	}
	if len(names) == 0 {
		return "", fmt.Errorf("no imported pool found")
	}
	name, err := selectBootPool(bootPool, names)
	if err != nil {
		return "", err
	}
	return name + ":" + guids[name], nil
}

// installPin is the pin install writes: "" with a note when the pool cannot
// be determined, which leaves the boot importing by name as before.
func installPin(bootPool string) string {
	pin, err := bootPoolPin(bootPool)
	if err != nil {
		fmt.Printf("note: root pool not pinned by GUID (%v) - 'alpine-zfsboot update' on the installed system does it\n", err)
		return ""
	}
	fmt.Printf("root pool pinned: %s=%s\n", espconfig.PoolGUIDKey, pin)
	return pin
}

func configuredPin(mountpoint string) string {
	raw, _ := os.ReadFile(filepath.Join(mountpoint, layout.ConfigFile))
	v, _ := espconfig.ConfigValue(raw, espconfig.PoolGUIDKey)
	return strings.TrimSpace(v)
}

// recordPin brings the pin in mountpoint's config in line with the running
// root pool. wrote is true when the config changed.
func recordPin(mountpoint, bootPool string) (wrote bool, err error) {
	cur := configuredPin(mountpoint)
	if cur == poolPinOff {
		return false, nil
	}
	pin, err := bootPoolPin(bootPool)
	if err != nil {
		fmt.Printf("note: root pool not pinned by GUID (%v)\n", err)
		return false, nil
	}
	if pin == cur {
		return false, nil
	}
	if err := espconfig.SetConfigKey(mountpoint, espconfig.PoolGUIDKey, pin); err != nil {
		return false, err
	}
	fmt.Printf("root pool pinned: %s=%s recorded in %s\n", espconfig.PoolGUIDKey, pin, layout.ConfigFile)
	return true, nil
}

// pinProblem is verify's check: a pin naming the root pool with another GUID
// stops the next boot, and one naming another pool does not protect this host.
func pinProblem(mountpoint, bootPool string) error {
	cur := configuredPin(mountpoint)
	if cur == "" || cur == poolPinOff {
		return nil
	}
	pin, err := bootPoolPin(bootPool)
	if err != nil {
		return nil // no pool to compare with (a rescue environment)
	}
	name, _, _ := strings.Cut(pin, ":")
	if pin == cur {
		return nil
	}
	if !strings.HasPrefix(cur, name+":") {
		return fmt.Errorf("%s=%s in %s is not about the root pool %s: the boot imports it by name - 'alpine-zfsboot update' pins it (%s)", espconfig.PoolGUIDKey, cur, layout.ConfigFile, name, pin)
	}
	return fmt.Errorf("%s=%s in %s, but the pool here is %s: the next boot would stop in rescue - 'alpine-zfsboot update' records the new one", espconfig.PoolGUIDKey, cur, layout.ConfigFile, pin)
}
