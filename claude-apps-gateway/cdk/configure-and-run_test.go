package main

import (
	"reflect"
	"testing"
)

func TestParseRawList(t *testing.T) {
	got, err := parseRawList(`[claude-sonnet-5, "claude-haiku-4-5", claude-sonnet-5]`)
	if err != nil {
		t.Fatalf("parseRawList returned an error: %v", err)
	}
	want := []string{"claude-sonnet-5", "claude-haiku-4-5"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestParseRawListRejectsYamlInjection(t *testing.T) {
	if _, err := parseRawList(`[claude-sonnet-5, "bad: value"]`); err == nil {
		t.Fatal("expected an invalid model ID error")
	}
}

func TestParseRawListAllowsEmptyForCallerValidation(t *testing.T) {
	got, err := parseRawList(`[]`)
	if err != nil || len(got) != 0 {
		t.Fatalf("got %v, %v; want an empty list", got, err)
	}
}
