//go:build linux

package main

const (
	vsockPort    = 5000
	workdir      = "/sandbox"
	vmaddrCIDAny = ^uint32(0)
)

type request struct {
	Action  string                 `json:"action"`
	Payload map[string]interface{} `json:"payload"`
}

type response map[string]interface{}

type commandResult struct {
	stdout   string
	stderr   string
	metadata map[string]string
}
