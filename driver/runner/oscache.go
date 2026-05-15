package runner

import (
	"fmt"
	"os/exec"
	"runtime"
)

// dropOSPageCache best-effort drops the OS page cache. The driver
// process must run with sudo on the load VM (or the script that
// launches it must do so). Failures are not fatal; the runner logs
// and continues. On non-Linux hosts (e.g. dev macbook) the function
// returns a sentinel so callers can ignore it.
func dropOSPageCache() error {
	if runtime.GOOS != "linux" {
		return fmt.Errorf("os page cache drop unsupported on %s", runtime.GOOS)
	}
	cmd := exec.Command("sh", "-c", "sync && echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("drop_caches: %w (output=%s)", err, string(out))
	}
	return nil
}
