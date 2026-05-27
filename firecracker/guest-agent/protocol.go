//go:build linux

package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"strconv"
	"strings"
)

func readRequest(r io.Reader) (request, error) {
	reader := bufio.NewReader(r)
	lengthLine, err := reader.ReadString('\n')
	if err != nil {
		return request{}, err
	}

	length, err := strconv.Atoi(strings.TrimSpace(lengthLine))
	if err != nil {
		return request{}, err
	}

	body := make([]byte, length)
	if _, err := io.ReadFull(reader, body); err != nil {
		return request{}, err
	}

	var req request
	if err := json.Unmarshal(body, &req); err != nil {
		return request{}, err
	}

	if req.Payload == nil {
		req.Payload = map[string]interface{}{}
	}

	return req, nil
}

func sendResponse(w io.Writer, resp response) error {
	body, err := json.Marshal(resp)
	if err != nil {
		return err
	}

	if _, err := fmt.Fprintf(w, "%d\n", len(body)); err != nil {
		return err
	}

	_, err = w.Write(body)
	return err
}
