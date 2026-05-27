//go:build linux

package main

import (
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
)

func dispatch(req request) (response, bool) {
	switch req.Action {
	case "ping":
		return response{"status": "ok"}, false
	case "reset":
		return handleReset(), false
	case "stage":
		resp, err := handleStage(req.Payload)
		if err != nil {
			return response{"status": "error", "message": err.Error()}, false
		}
		return resp, false
	case "compile":
		return handleCompile(req.Payload), false
	case "run":
		return handleRun(req.Payload), false
	case "shutdown":
		return response{"status": "ok"}, true
	default:
		return response{"status": "error", "message": fmt.Sprintf("unknown action: %s", req.Action)}, false
	}
}

func handleReset() response {
	_ = os.RemoveAll(workdir)
	if err := os.MkdirAll(workdir, 0755); err != nil {
		return response{"status": "error", "message": err.Error()}
	}

	return response{"status": "ok"}
}

func handleStage(payload map[string]interface{}) (response, error) {
	files, _ := payload["files"].(map[string]interface{})
	hasArchive := boolValue(payload, "has_archive")

	if err := os.MkdirAll(workdir, 0755); err != nil {
		return nil, err
	}

	for name, rawContent := range files {
		encoded, ok := rawContent.(string)
		if !ok {
			return nil, fmt.Errorf("invalid file payload for %s", name)
		}

		content, err := base64.StdEncoding.DecodeString(encoded)
		if err != nil {
			return nil, err
		}

		path := filepath.Join(workdir, name)
		if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
			return nil, err
		}

		if err := os.WriteFile(path, content, 0644); err != nil {
			return nil, err
		}
	}

	if hasArchive {
		archivePath := filepath.Join(workdir, "additional_files.zip")
		cmd := exec.Command("unzip", "-o", archivePath, "-d", workdir)
		_ = cmd.Run()
	}

	return response{"status": "ok"}, nil
}

func handleCompile(payload map[string]interface{}) response {
	result := runCommand(
		stringValue(payload, "command"),
		floatValue(payload, "cpu_time_limit"),
		floatValueWithDefault(payload, "wall_time_limit", 30.0),
		int64Value(payload, "max_file_size"),
		false,
	)

	if result.metadata["status"] == "OK" {
		return response{"status": "success", "output": result.stdout}
	}

	output := result.stderr
	if output == "" {
		output = result.stdout
	}

	return response{
		"status":      "error",
		"output":      output,
		"meta_status": result.metadata["status"],
	}
}

func handleRun(payload map[string]interface{}) response {
	result := runCommand(
		stringValue(payload, "command"),
		floatValue(payload, "cpu_time_limit"),
		floatValueWithDefault(payload, "wall_time_limit", 30.0),
		int64Value(payload, "max_file_size"),
		boolValue(payload, "redirect_stderr_to_stdout"),
	)

	return response{
		"stdout":   result.stdout,
		"stderr":   result.stderr,
		"metadata": result.metadata,
	}
}
