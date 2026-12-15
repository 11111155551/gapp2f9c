package core

import (
	"net"
	"testing"
)

func TestBuiltinProxyTable(t *testing.T) {
	cases := []struct {
		host  string
		proxy bool
	}{
		{"www.google.com", true},
		{"google.com", true},
		{"a.b.youtube.com", true},
		{"www.baidu.com", false},
		{"api5-normal-sinfonlineb.fqnovel.com", false},
	}
	for _, item := range cases {
		if got := builtinProxyRulesTable.match(item.host); got != item.proxy {
			t.Fatalf("%s proxy=%v want %v", item.host, got, item.proxy)
		}
	}
}

func TestParseAndMatchProxyRules(t *testing.T) {
	text := `
# 注释
DOMAIN,exact.example.com,DIRECT
DOMAIN-SUFFIX,porn,DIRECT
DOMAIN-KEYWORD,adult,DIRECT
IP-CIDR,10.0.0.0/8,DIRECT
GEOIP,CN,DIRECT
- '+.jable.tv'
MATCH,PROXY
`
	rules := parseProxyRuleText(text)
	if len(rules) != 7 {
		t.Fatalf("parsed %d rules, want 7", len(rules))
	}
	check := func(host string, ip string, want proxyRuleAction) {
		var address net.IP
		if ip != "" {
			address = net.ParseIP(ip)
		}
		got, matched := matchProxyRules(rules, host, address)
		if !matched || got != want {
			t.Fatalf("%s -> %v matched=%v want %v", host, got, matched, want)
		}
	}
	check("exact.example.com", "", proxyActionDirect)
	check("www.jable.tv", "", proxyActionProxy)
	check("jable.tv", "", proxyActionProxy)
	check("foo.adultbar.com", "", proxyActionDirect)
	check("10.1.2.3", "10.1.2.3", proxyActionDirect)
	check("223.5.5.5", "223.5.5.5", proxyActionDirect)
	check("anything", "", proxyActionProxy)
}

func TestRouteDestinationBuiltinRules(t *testing.T) {
	agent := &proxyAgent{}
	if !agent.routeDestination("www.google.com:443") {
		t.Fatal("google should go through the proxy")
	}
	if agent.routeDestination("www.baidu.com:443") {
		t.Fatal("baidu should be direct")
	}
}
