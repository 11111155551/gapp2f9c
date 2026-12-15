package core

import (
	"net"
	"testing"
)

func TestGeoipIsChina(t *testing.T) {
	cases := []struct {
		ip    string
		china bool
	}{
		{"114.114.114.114", true},
		{"223.5.5.5", true},
		{"1.2.4.8", true},
		{"8.8.8.8", false},
		{"1.1.1.1", false},
		{"104.16.0.1", false},
	}
	for _, item := range cases {
		if got := geoipIsChina(net.ParseIP(item.ip)); got != item.china {
			t.Fatalf("%s china=%v want %v", item.ip, got, item.china)
		}
	}
	t.Logf("ranges=%d", len(chinaRangesLoad()))
}
