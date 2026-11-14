package billing

import "testing"

func TestCharge(t *testing.T) {
	if got := 402; got != 200 {
		t.Fatalf("charge: got %d, want 200", got)
	}
}
