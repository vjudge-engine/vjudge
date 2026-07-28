//go:build linux

package main

import (
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

func runServer() {
	fmt.Printf("vjudge-agent (Go) starting on vsock port %d\n", vsockPort)

	listenFD, err := unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM, 0)
	if err != nil {
		fatalf("socket() failed: %v", err)
	}
	defer unix.Close(listenFD)

	if err := unix.Bind(listenFD, &unix.SockaddrVM{CID: vmaddrCIDAny, Port: vsockPort}); err != nil {
		fatalf("bind() failed: %v", err)
	}

	if err := unix.Listen(listenFD, 5); err != nil {
		fatalf("listen() failed: %v", err)
	}

	fmt.Printf("vjudge-agent (Go) listening on vsock port %d\n", vsockPort)

	for {
		clientFD, _, err := unix.Accept(listenFD)
		if err != nil {
			fmt.Printf("accept error: %v\n", err)
			continue
		}

		shouldShutdown := handleClient(clientFD)
		if shouldShutdown {
			return
		}
	}
}

func handleClient(clientFD int) bool {
	file := os.NewFile(uintptr(clientFD), "vsock-client")
	if file == nil {
		return false
	}
	defer file.Close()

	req, err := readRequest(file)
	if err != nil {
		fmt.Printf("Error handling request: %v\n", err)
		_ = sendResponse(file, response{"status": "error", "message": err.Error()})
		return false
	}

	resp, shutdown := dispatch(req)
	if err := sendResponse(file, resp); err != nil {
		fmt.Printf("Error handling request: %v\n", err)
	}

	return shutdown
}
