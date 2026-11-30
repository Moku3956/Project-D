package btree

import (
	"errors"
	"strings"
	"testing"

	"github.com/Moku3956/Project-D/types"
)

// These tests cover the split rules checked by the Quint model in quint/btree.qnt.

// wideSchema allows long names so that a single row can take up a large part of a page.
func wideSchema() *types.Schema {
	return &types.Schema{
		TableName: "wide",
		TableID:   testTableID,
		Columns: []types.Column{
			{Name: "id", Type: types.DataType{Kind: types.KindIntType}, PrimaryKey: true, NotNull: true},
			{Name: "name", Type: types.DataType{Kind: types.KindVarcharType, Length: 4000}, NotNull: true},
		},
	}
}

// wideRow returns a row whose leaf cell is 28 + nameLen bytes
// (composite key 13 + NULL bitmap 1 + offsets 4 + id 8 + name length prefix 2 + name).
func wideRow(id int64, nameLen int) types.Row {
	return types.Row{Values: []types.Value{types.IntValue{V: id}, types.StringValue{V: strings.Repeat("x", nameLen)}}}
}

func mustInsert(t *testing.T, bt *BTree, sc *types.Schema, row types.Row) {
	t.Helper()
	if err := bt.Insert(testTableID, row.Values[0], row, sc, testTxnID); err != nil {
		t.Fatalf("insert id=%v: %v", row.Values[0], err)
	}
}

func assertRowCount(t *testing.T, bt *BTree, sc *types.Schema, want int) {
	t.Helper()
	rows, err := bt.Scan(testTableID, sc)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != want {
		t.Fatalf("scan returned %d rows, want %d", len(rows), want)
	}
}

// TestSplitKeepsAllCells reproduces a split where splitting by cell count would
// put 2 small cells on the left and 3 large cells (4700 bytes) on the right,
// which does not fit in one page. Every row must survive the split.
func TestSplitKeepsAllCells(t *testing.T) {
	bt, cleanup := setupBTree(t)
	defer cleanup()
	sc := wideSchema()

	mustInsert(t, bt, sc, wideRow(1, 0))
	mustInsert(t, bt, sc, wideRow(2, 0))
	mustInsert(t, bt, sc, wideRow(3, 1318))
	mustInsert(t, bt, sc, wideRow(4, 1318))
	// This insert overflows the leaf and triggers the split.
	mustInsert(t, bt, sc, wideRow(5, 1968))

	for id := int64(1); id <= 5; id++ {
		got, err := bt.Search(testTableID, types.IntValue{V: id}, sc)
		if err != nil {
			t.Fatal(err)
		}
		if got == nil {
			t.Errorf("id=%d was lost by the split", id)
		}
	}
	assertRowCount(t, bt, sc, 5)
}

// TestInsertCellTooLarge checks that a row whose cell exceeds MaxCellSize is
// rejected and the tree is unchanged.
func TestInsertCellTooLarge(t *testing.T) {
	bt, cleanup := setupBTree(t)
	defer cleanup()
	sc := wideSchema()

	err := bt.Insert(testTableID, types.IntValue{V: 1}, wideRow(1, MaxCellSize), sc, testTxnID)
	if !errors.Is(err, ErrCellTooLarge) {
		t.Fatalf("insert error = %v, want ErrCellTooLarge", err)
	}
	assertRowCount(t, bt, sc, 0)
}

// TestInsertCellAtMaxSize checks that a cell of exactly MaxCellSize bytes is accepted.
func TestInsertCellAtMaxSize(t *testing.T) {
	bt, cleanup := setupBTree(t)
	defer cleanup()
	sc := wideSchema()

	mustInsert(t, bt, sc, wideRow(1, MaxCellSize-28))
	assertRowCount(t, bt, sc, 1)
}

// TestUpdateCellTooLarge checks that an update that would grow the cell past
// MaxCellSize is rejected and the old row is kept.
func TestUpdateCellTooLarge(t *testing.T) {
	bt, cleanup := setupBTree(t)
	defer cleanup()
	sc := wideSchema()

	mustInsert(t, bt, sc, wideRow(1, 10))
	err := bt.Update(testTableID, types.IntValue{V: 1}, wideRow(1, MaxCellSize), sc, testTxnID)
	if !errors.Is(err, ErrCellTooLarge) {
		t.Fatalf("update error = %v, want ErrCellTooLarge", err)
	}
	got, err := bt.Search(testTableID, types.IntValue{V: 1}, sc)
	if err != nil {
		t.Fatal(err)
	}
	if got == nil || len(got.Values[1].(types.StringValue).V) != 10 {
		t.Errorf("row after rejected update = %v, want the original row", got)
	}
}

// TestRepeatedUpdateDoesNotSplit checks that updating the same row many times
// reuses the bytes left behind by the old cells instead of splitting the leaf.
func TestRepeatedUpdateDoesNotSplit(t *testing.T) {
	bt, cleanup := setupBTree(t)
	defer cleanup()
	sc := wideSchema()

	mustInsert(t, bt, sc, wideRow(1, 1900))
	pagesBefore := bt.disk.NumPages()

	for i := 0; i < 5; i++ {
		if err := bt.Update(testTableID, types.IntValue{V: 1}, wideRow(1, 1900), sc, testTxnID); err != nil {
			t.Fatalf("update #%d: %v", i+1, err)
		}
	}

	if got := bt.disk.NumPages(); got != pagesBefore {
		t.Errorf("page count = %d after updates, want %d (no split)", got, pagesBefore)
	}
	assertRowCount(t, bt, sc, 1)
}

// TestInsertAfterDeleteReusesSpace checks that a leaf filled with deleted cells
// is compacted instead of split when the live cells and the new cell fit.
func TestInsertAfterDeleteReusesSpace(t *testing.T) {
	bt, cleanup := setupBTree(t)
	defer cleanup()
	sc := wideSchema()

	mustInsert(t, bt, sc, wideRow(1, 1900))
	mustInsert(t, bt, sc, wideRow(2, 1900))
	if err := bt.Delete(testTableID, types.IntValue{V: 1}, testTxnID); err != nil {
		t.Fatal(err)
	}
	pagesBefore := bt.disk.NumPages()

	mustInsert(t, bt, sc, wideRow(3, 1900))

	if got := bt.disk.NumPages(); got != pagesBefore {
		t.Errorf("page count = %d after insert, want %d (no split)", got, pagesBefore)
	}
	assertRowCount(t, bt, sc, 2)
}
