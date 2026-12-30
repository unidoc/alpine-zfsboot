// `alpine-zfsboot detect` - print the config lines that describe the running
// machine: the drivers of its network cards and the GUID of its root pool.
package main

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strings"

	"github.com/spf13/cobra"
)

// bundledNICModules are the network drivers build.sh puts into the image.
// virtio_net is loaded without being asked for, the others only when
// alpine-zfsboot.modules= names them.
var bundledNICModules = []string{"e1000e", "igb", "ixgbe", "r8169", "tg3", "virtio_net"}

// nicModules returns the modules driving the network cards under sysfs.
// Virtual interfaces have no device, and a driver built into the kernel has no
// module: neither is listed.
func nicModules(sysfs string) ([]string, error) {
	ifaces, err := os.ReadDir(filepath.Join(sysfs, "class", "net"))
	if err != nil {
		return nil, err
	}
	var mods []string
	for _, i := range ifaces {
		link, err := os.Readlink(filepath.Join(sysfs, "class", "net", i.Name(), "device", "driver", "module"))
		if err != nil {
			continue
		}
		mods = append(mods, filepath.Base(link))
	}
	sort.Strings(mods)
	return slices.Compact(mods), nil
}

// writeDetected prints the config lines to out and everything the operator
// should know about them to notes.
func writeDetected(out, notes io.Writer, sysfs, pool, guid string) error {
	mods, err := nicModules(sysfs)
	if err != nil {
		return err
	}
	if len(mods) == 0 {
		fmt.Fprintln(notes, "note: no network driver module found, nothing to list")
	} else {
		fmt.Fprintf(out, "alpine-zfsboot.modules=%s\n", strings.Join(mods, ","))
	}
	for _, m := range mods {
		if !slices.Contains(bundledNICModules, m) {
			fmt.Fprintf(notes, "WARNING: %s is not in the standard image: rescue SSH will have no network through it\n", m)
		}
	}
	fmt.Fprintf(out, "alpine-zfsboot.pool=%s\nalpine-zfsboot.pool.guid=%s\n", pool, guid)
	return nil
}

// poolGUID returns name and GUID of the named pool, or of the only imported
// pool when name is empty.
func poolGUID(name string) (string, string, error) {
	args := []string{"list", "-H", "-o", "name,guid"}
	if name != "" {
		args = append(args, name)
	}
	raw, err := exec.Command("zpool", args...).Output()
	if err != nil {
		return "", "", fmt.Errorf("zpool %s: %w", strings.Join(args, " "), err)
	}
	return parsePoolList(string(raw))
}

func parsePoolList(raw string) (string, string, error) {
	lines := strings.Split(strings.TrimSpace(raw), "\n")
	if len(lines) != 1 || lines[0] == "" {
		return "", "", fmt.Errorf("expected exactly one pool, choose it with --pool")
	}
	f := strings.Fields(lines[0])
	if len(f) != 2 {
		return "", "", fmt.Errorf("unexpected zpool list output %q", lines[0])
	}
	return f[0], f[1], nil
}

func newDetectCmd() *cobra.Command {
	var pool string
	cmd := &cobra.Command{
		Use:   "detect",
		Short: "print the config lines for this machine's network driver and root pool",
		Long: `Prints the EFI/ALPINE/config lines that describe this machine. Nothing is
written: read them, then add the ones you want to the config on the ESP.
Disk controllers need no line, they are always loaded.`,
		Args:         cobra.NoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, _ []string) error {
			name, guid, err := poolGUID(pool)
			if err != nil {
				return err
			}
			return writeDetected(cmd.OutOrStdout(), cmd.ErrOrStderr(), "/sys", name, guid)
		},
	}
	cmd.Flags().StringVar(&pool, "pool", "", "root pool (default: the only imported pool)")
	return cmd
}
