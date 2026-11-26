//go:build linux

// atavachron-sealed runs one attempt command with the Sprite API socket
// covered and every capability dropped. Run it as:
//
//	/usr/bin/unshare --mount --propagation private --pid --fork --mount-proc -- /usr/local/bin/atavachron-sealed <cmd> [args...]
//
// Before the drop it loads no libraries and looks nothing up in PATH.
package main

import (
	"os"
	"syscall"
)

const (
	socket  = "/.sprite/api.sock"
	setpriv = "/usr/bin/setpriv"
)

func main() {
	if len(os.Args) < 2 {
		fail("usage: atavachron-sealed <cmd> [args...]")
	}

	if os.Getpid() != 1 {
		fail("must run as PID 1 under unshare --mount --pid --fork --mount-proc")
	}

	if err := syscall.Mount("/dev/null", socket, "", syscall.MS_BIND, ""); err != nil {
		fail("cover " + socket + ": " + err.Error())
	}

	argv := append([]string{setpriv, "--no-new-privs",
		"--ambient-caps=-all", "--inh-caps=-all", "--bounding-set=-all",
		"--"}, os.Args[1:]...)

	err := syscall.Exec(setpriv, argv, os.Environ())
	
	fail("exec " + setpriv + ": " + err.Error())
}

func fail(msg string) {
	os.Stderr.WriteString("atavachron-sealed: " + msg + "\n")
	os.Exit(125)
}
