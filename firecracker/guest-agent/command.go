//go:build linux

package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func runCommand(command string, cpuTimeLimit float64, wallTimeLimit float64, maxFileSizeKB int64, redirectStderrToStdout bool) commandResult {
	stdinPath := filepath.Join(workdir, "stdin.txt")
	var stdinFile *os.File
	if info, err := os.Stat(stdinPath); err == nil && !info.IsDir() {
		file, openErr := os.Open(stdinPath)
		if openErr == nil {
			stdinFile = file
			defer stdinFile.Close()
		}
	}

	cmd := exec.Command("/bin/bash", "-lc", buildShellScript(command, cpuTimeLimit, maxFileSizeKB))
	cmd.Dir = workdir
	cmd.Stdin = stdinFile
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	var stdout bytes.Buffer
	var stderr bytes.Buffer
	cmd.Stdout = &stdout
	if redirectStderrToStdout {
		cmd.Stderr = &stdout
	} else {
		cmd.Stderr = &stderr
	}

	start := time.Now()
	if err := cmd.Start(); err != nil {
		return commandResult{
			stdout: "",
			stderr: err.Error(),
			metadata: map[string]string{
				"status":    "RE",
				"time":      "0.0",
				"time-wall": "0.0",
				"memory":    "0",
				"exitcode":  "1",
			},
		}
	}

	wallLimit := 30 * time.Second
	if wallTimeLimit > 0 {
		wallLimit = time.Duration(wallTimeLimit * float64(time.Second))
	}

	done := make(chan error, 1)
	go func() {
		done <- cmd.Wait()
	}()

	timedOut := false
	var waitErr error
	select {
	case waitErr = <-done:
	case <-time.After(wallLimit):
		timedOut = true
		_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		waitErr = <-done
	}

	elapsed := time.Since(start).Seconds()
	stdoutStr := stdout.String()
	stderrStr := stderr.String()

	if timedOut {
		return commandResult{
			stdout: stdoutStr,
			stderr: stderrStr,
			metadata: map[string]string{
				"status":    "TO",
				"message":   "Time limit exceeded (wall)",
				"time":      formatSeconds(elapsed),
				"time-wall": formatSeconds(elapsed),
				"memory":    "0",
				"exitcode":  exitCodeString(waitErr),
				"exitsig":   exitSignalString(waitErr),
			},
		}
	}

	status := "OK"
	exitCode := "0"
	exitSig := ""

	if waitErr != nil {
		var exitErr *exec.ExitError
		if errors.As(waitErr, &exitErr) {
			if waitStatus, ok := exitErr.Sys().(syscall.WaitStatus); ok {
				exitCode = strconv.Itoa(absInt(waitStatus.ExitStatus()))
				if waitStatus.Signaled() {
					sig := waitStatus.Signal()
					exitCode = strconv.Itoa(int(sig))
					exitSig = strconv.Itoa(int(sig))
					switch sig {
					case syscall.SIGXCPU:
						status = "TO"
					case syscall.SIGKILL:
						if cpuTimeLimit > 0 && elapsed >= cpuTimeLimit*0.9 {
							status = "TO"
						} else if strings.Contains(strings.ToLower(stderrStr), "cpu time limit exceeded") {
							status = "TO"
						} else {
							status = "SG"
						}
					case syscall.SIGXFSZ:
						status = "OL"
					case syscall.SIGSEGV:
						status = "SG"
					default:
						status = "SG"
					}
				} else {
					code := waitStatus.ExitStatus()
					exitCode = strconv.Itoa(absInt(code))
					status = "RE"
				}
			} else {
				exitCode = "1"
				status = "RE"
			}
		} else {
			exitCode = "1"
			status = "RE"
		}
	}

	return commandResult{
		stdout: stdoutStr,
		stderr: stderrStr,
		metadata: map[string]string{
			"status":    status,
			"time":      formatSeconds(elapsed),
			"time-wall": formatSeconds(elapsed),
			"memory":    "0",
			"exitcode":  exitCode,
			"exitsig":   exitSig,
		},
	}
}

func buildShellScript(command string, cpuTimeLimit float64, maxFileSizeKB int64) string {
	parts := []string{"set -e"}
	parts = append(parts, `export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"`)

	if cpuTimeLimit > 0 {
		soft := int(cpuTimeLimit) + 1
		hard := soft + 1
		parts = append(parts, fmt.Sprintf("ulimit -St %d", soft))
		parts = append(parts, fmt.Sprintf("ulimit -Ht %d", hard))
	}

	if maxFileSizeKB > 0 {
		blocks := maxFileSizeKB * 2
		if blocks < 1 {
			blocks = 1
		}
		parts = append(parts, fmt.Sprintf("ulimit -f %d", blocks))
	}

	parts = append(parts, command)
	return strings.Join(parts, "; ")
}

func formatSeconds(value float64) string {
	return fmt.Sprintf("%.3f", value)
}

func exitCodeString(err error) string {
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		if waitStatus, ok := exitErr.Sys().(syscall.WaitStatus); ok {
			if waitStatus.Signaled() {
				return strconv.Itoa(int(waitStatus.Signal()))
			}
			return strconv.Itoa(absInt(waitStatus.ExitStatus()))
		}
	}
	return "0"
}

func exitSignalString(err error) string {
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		if waitStatus, ok := exitErr.Sys().(syscall.WaitStatus); ok && waitStatus.Signaled() {
			return strconv.Itoa(int(waitStatus.Signal()))
		}
	}
	return ""
}
