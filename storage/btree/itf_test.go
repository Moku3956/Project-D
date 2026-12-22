package btree

// Decoder for the ITF traces in testdata/quint. The traces are generated from the
// replay module of quint/btree.qnt:
//
//	cd storage/btree/quint
//	quint run --main replay --invariant allInvariants --mbt --max-samples 20 --n-traces 20 \
//	  --max-steps 60 --seed 0x5eed --out-itf '../testdata/quint/trace_{seq}.itf.json' btree.qnt

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// itfTrace is one execution of the model.
type itfTrace struct {
	States []itfState
}

// itfState is one step: the action the model took and its arguments, and the
// model's state after that action.
type itfState struct {
	Action  string    // mbt::actionTaken: "init", "insertKey", "updateKey" or "deleteKey"
	Key     *modelKey // mbt::nondetPicks.k, nil for None
	Payload *int      // mbt::nondetPicks.payload, nil for None

	Pages      map[int]modelPage
	Root       int
	NextID     int
	Dropped    []modelCell
	Expected   map[modelKey]int
	LastResult string
}

type modelKey struct{ Tid, Pk int }

type modelCell struct {
	Key   modelKey
	Size  int
	Child int
}

type modelPage struct {
	Leaf  bool
	Cells []modelCell
	Right int
	Dead  int
}

// --- ITF encodings ---

// itfInt is an integer, written as {"#bigint": "5"}.
type itfInt int

func (n *itfInt) UnmarshalJSON(b []byte) error {
	var v struct {
		Bigint string `json:"#bigint"`
	}
	if err := json.Unmarshal(b, &v); err != nil {
		return err
	}
	i, err := strconv.Atoi(v.Bigint)
	if err != nil {
		return fmt.Errorf("itf: bad #bigint %q: %w", v.Bigint, err)
	}
	*n = itfInt(i)
	return nil
}

// itfMap is a map, written as {"#map": [[key, value], ...]}.
type itfMap[K, V any] struct {
	Entries []itfEntry[K, V]
}

type itfEntry[K, V any] struct {
	Key   K
	Value V
}

func (m *itfMap[K, V]) UnmarshalJSON(b []byte) error {
	var v struct {
		Map *[][2]json.RawMessage `json:"#map"`
	}
	if err := json.Unmarshal(b, &v); err != nil {
		return err
	}
	if v.Map == nil {
		return fmt.Errorf("itf: expected #map, got %s", b)
	}
	m.Entries = make([]itfEntry[K, V], len(*v.Map))
	for i, kv := range *v.Map {
		if err := json.Unmarshal(kv[0], &m.Entries[i].Key); err != nil {
			return err
		}
		if err := json.Unmarshal(kv[1], &m.Entries[i].Value); err != nil {
			return err
		}
	}
	return nil
}

// itfOption is an Option, written as {"tag": "Some", "value": x} or {"tag": "None", ...}.
type itfOption[T any] struct {
	Value *T
}

func (o *itfOption[T]) UnmarshalJSON(b []byte) error {
	var v struct {
		Tag   string          `json:"tag"`
		Value json.RawMessage `json:"value"`
	}
	if err := json.Unmarshal(b, &v); err != nil {
		return err
	}
	switch v.Tag {
	case "None":
		o.Value = nil
	case "Some":
		o.Value = new(T)
		return json.Unmarshal(v.Value, o.Value)
	default:
		return fmt.Errorf("itf: unknown option tag %q", v.Tag)
	}
	return nil
}

// --- Model records as they appear in the trace ---

type itfKey struct {
	Tid itfInt `json:"tid"`
	Pk  itfInt `json:"pk"`
}

func (k itfKey) model() modelKey { return modelKey{Tid: int(k.Tid), Pk: int(k.Pk)} }

type itfCell struct {
	Key   itfKey `json:"key"`
	Size  itfInt `json:"size"`
	Child itfInt `json:"child"`
}

func (c itfCell) model() modelCell {
	return modelCell{Key: c.Key.model(), Size: int(c.Size), Child: int(c.Child)}
}

type itfPage struct {
	Leaf  bool      `json:"leaf"`
	Cells []itfCell `json:"cells"`
	Right itfInt    `json:"right"`
	Dead  itfInt    `json:"dead"`
}

type itfPicks struct {
	K       itfOption[itfKey] `json:"k"`
	Payload itfOption[itfInt] `json:"payload"`
}

// loadITFTrace reads one trace file.
func loadITFTrace(path string) (*itfTrace, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var raw struct {
		States []map[string]json.RawMessage `json:"states"`
	}
	if err := json.Unmarshal(b, &raw); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	tr := &itfTrace{States: make([]itfState, len(raw.States))}
	for i, vars := range raw.States {
		if err := decodeITFState(vars, &tr.States[i]); err != nil {
			return nil, fmt.Errorf("%s: state %d: %w", path, i, err)
		}
	}
	return tr, nil
}

// decodeITFState fills s from one state's variables. Variable names start with
// the module name (such as "replay::btree::pages"), so only the part after the
// last "::" is used.
func decodeITFState(vars map[string]json.RawMessage, s *itfState) error {
	for name, v := range vars {
		if name == "#meta" {
			continue
		}
		short := name[strings.LastIndex(name, "::")+len("::"):]
		var err error
		switch short {
		case "actionTaken":
			err = json.Unmarshal(v, &s.Action)
		case "nondetPicks":
			var p itfPicks
			if err = json.Unmarshal(v, &p); err == nil {
				if p.K.Value != nil {
					k := p.K.Value.model()
					s.Key = &k
				}
				if p.Payload.Value != nil {
					n := int(*p.Payload.Value)
					s.Payload = &n
				}
			}
		case "pages":
			var m itfMap[itfInt, itfPage]
			if err = json.Unmarshal(v, &m); err == nil {
				s.Pages = make(map[int]modelPage, len(m.Entries))
				for _, e := range m.Entries {
					cells := make([]modelCell, len(e.Value.Cells))
					for j, c := range e.Value.Cells {
						cells[j] = c.model()
					}
					s.Pages[int(e.Key)] = modelPage{Leaf: e.Value.Leaf, Cells: cells, Right: int(e.Value.Right), Dead: int(e.Value.Dead)}
				}
			}
		case "root":
			var n itfInt
			err = json.Unmarshal(v, &n)
			s.Root = int(n)
		case "nextId":
			var n itfInt
			err = json.Unmarshal(v, &n)
			s.NextID = int(n)
		case "dropped":
			var cs []itfCell
			if err = json.Unmarshal(v, &cs); err == nil {
				s.Dropped = make([]modelCell, len(cs))
				for j, c := range cs {
					s.Dropped[j] = c.model()
				}
			}
		case "expected":
			var m itfMap[itfKey, itfInt]
			if err = json.Unmarshal(v, &m); err == nil {
				s.Expected = make(map[modelKey]int, len(m.Entries))
				for _, e := range m.Entries {
					s.Expected[e.Key.model()] = int(e.Value)
				}
			}
		case "lastResult":
			err = json.Unmarshal(v, &s.LastResult)
		default:
			return fmt.Errorf("unknown variable %q", name)
		}
		if err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
	}
	return nil
}
