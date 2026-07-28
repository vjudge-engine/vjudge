//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
)

func stringValue(payload map[string]interface{}, key string) string {
	if value, ok := payload[key].(string); ok {
		return value
	}
	return ""
}

func boolValue(payload map[string]interface{}, key string) bool {
	if value, ok := payload[key].(bool); ok {
		return value
	}
	return false
}

func floatValue(payload map[string]interface{}, key string) float64 {
	return floatValueWithDefault(payload, key, 0)
}

func floatValueWithDefault(payload map[string]interface{}, key string, fallback float64) float64 {
	value, ok := payload[key]
	if !ok || value == nil {
		return fallback
	}

	switch typed := value.(type) {
	case float64:
		return typed
	case float32:
		return float64(typed)
	case int:
		return float64(typed)
	case int64:
		return float64(typed)
	case json.Number:
		parsed, err := typed.Float64()
		if err == nil {
			return parsed
		}
	case string:
		parsed, err := strconv.ParseFloat(typed, 64)
		if err == nil {
			return parsed
		}
	}

	return fallback
}

func int64Value(payload map[string]interface{}, key string) int64 {
	value, ok := payload[key]
	if !ok || value == nil {
		return 0
	}

	switch typed := value.(type) {
	case float64:
		return int64(typed)
	case float32:
		return int64(typed)
	case int:
		return int64(typed)
	case int64:
		return typed
	case json.Number:
		parsed, err := typed.Int64()
		if err == nil {
			return parsed
		}
	case string:
		parsed, err := strconv.ParseInt(typed, 10, 64)
		if err == nil {
			return parsed
		}
	}

	return 0
}

func absInt(value int) int {
	if value < 0 {
		return -value
	}
	return value
}

func fatalf(format string, args ...interface{}) {
	fmt.Printf(format+"\n", args...)
	os.Exit(1)
}
