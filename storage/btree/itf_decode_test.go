package btree

import (
	"path/filepath"
	"testing"
)

// TestLoadITFTraceFirst checks the decoded values of the first trace.
func TestLoadITFTraceFirst(t *testing.T) {
	tr, err := loadITFTrace(filepath.Join("testdata", "quint", "trace_0.itf.json"))
	if err != nil {
		t.Fatal(err)
	}
	if got := len(tr.States); got != 61 {
		t.Fatalf("states = %d, want 61 (init + 60 steps)", got)
	}

	init := tr.States[0]
	if init.Action != "init" || init.Key != nil || init.Payload != nil {
		t.Errorf("state 0: action=%q key=%v payload=%v, want init with no picks", init.Action, init.Key, init.Payload)
	}
	if init.Root != 0 || init.NextID != 1 || init.LastResult != "init" {
		t.Errorf("state 0: root=%d nextId=%d lastResult=%q, want 0, 1, init", init.Root, init.NextID, init.LastResult)
	}
	root, ok := init.Pages[0]
	if len(init.Pages) != 1 || !ok || !root.Leaf || len(root.Cells) != 0 || root.Right != -1 || root.Dead != 0 {
		t.Errorf("state 0: pages = %+v, want only an empty leaf 0", init.Pages)
	}
	if len(init.Expected) != 0 || len(init.Dropped) != 0 {
		t.Errorf("state 0: expected=%v dropped=%v, want both empty", init.Expected, init.Dropped)
	}

	for i, s := range tr.States[1:] {
		switch s.Action {
		case "insertKey", "updateKey", "deleteKey":
		default:
			t.Errorf("state %d: action = %q", i+1, s.Action)
		}
		if s.Key == nil || s.Payload == nil {
			t.Errorf("state %d: key=%v payload=%v, want both picked", i+1, s.Key, s.Payload)
		}
		if len(s.Pages) != s.NextID {
			t.Errorf("state %d: %d pages, want nextId = %d", i+1, len(s.Pages), s.NextID)
		}
	}
}

// TestLoadITFTraceAll checks that every trace decodes.
func TestLoadITFTraceAll(t *testing.T) {
	paths, err := filepath.Glob(filepath.Join("testdata", "quint", "trace_*.itf.json"))
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) == 0 {
		t.Fatal("no traces in testdata/quint")
	}
	for _, p := range paths {
		if _, err := loadITFTrace(p); err != nil {
			t.Error(err)
		}
	}
}
