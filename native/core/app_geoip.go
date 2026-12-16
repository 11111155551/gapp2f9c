package core

// 按 IP 段判断落地：小火箭那套 GEOIP:CN 的简化实现。
//
// 域名后缀表只能覆盖"我认识的那批站"，剩下的陌生域名只能靠试。
// 这里把中国 IPv4 段（chnroute，7450 余条 CIDR）编进二进制，
// 连一个域名先解析成 IP，落在段内就直连、段外就进隧道——
// 判断依据从"域名长相"换成"这个站物理上在国内还是国外"。

import (
	"context"
	_ "embed"
	"net"
	"sort"
	"strings"
	"sync"
	"time"
)

//go:embed chnroute.txt
var chinaRouteData string

// geoipCacheTTL 是一个域名解析结论记多久。国内站的 A 记录很少变，
// 记十分钟足够，重开 App 也不会反复查 DNS。
const geoipCacheTTL = 10 * time.Minute

// geoipLookupTimeout 是解析域名的上限：这一步挡在真正建连之前，
// 不能比整条请求超时还长。要留够 DoH 兜底回包的时间。
const geoipLookupTimeout = 2500 * time.Millisecond

type chinaRange struct {
	from uint32
	to   uint32
}

var (
	chinaRangesOnce sync.Once
	chinaRanges     []chinaRange
)

func chinaRangesLoad() []chinaRange {
	chinaRangesOnce.Do(func() {
		lines := strings.Split(chinaRouteData, "\n")
		out := make([]chinaRange, 0, len(lines))
		for _, line := range lines {
			line = strings.TrimSpace(line)
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			_, network, err := net.ParseCIDR(line)
			if err != nil {
				continue
			}
			ip := network.IP.To4()
			ones, bits := network.Mask.Size()
			if ip == nil || bits != 32 {
				continue
			}
			from := uint32(ip[0])<<24 | uint32(ip[1])<<16 | uint32(ip[2])<<8 | uint32(ip[3])
			var size uint32
			if ones == 0 {
				size = ^uint32(0)
			} else {
				size = (uint32(1) << (32 - ones)) - 1
			}
			out = append(out, chinaRange{from: from, to: from + size})
		}
		sort.Slice(out, func(i, j int) bool { return out[i].from < out[j].from })
		// 相邻/重叠的段合一下，查询时少跳几次。
		merged := make([]chinaRange, 0, len(out))
		for _, item := range out {
			if n := len(merged); n > 0 && item.from <= merged[n-1].to+1 {
				if item.to > merged[n-1].to {
					merged[n-1].to = item.to
				}
				continue
			}
			merged = append(merged, item)
		}
		chinaRanges = merged
	})
	return chinaRanges
}

// geoipIsChina 判断一个 IP 是不是落在国内段里。
func geoipIsChina(ip net.IP) bool {
	v4 := ip.To4()
	if v4 == nil {
		return false
	}
	value := uint32(v4[0])<<24 | uint32(v4[1])<<16 | uint32(v4[2])<<8 | uint32(v4[3])
	ranges := chinaRangesLoad()
	index := sort.Search(len(ranges), func(i int) bool { return ranges[i].to >= value })
	if index >= len(ranges) {
		return false
	}
	return ranges[index].from <= value
}

type geoipEntry struct {
	china bool
	known bool
	at    time.Time
}

// geoipChinaHost 判断一个域名（或 IP 字面量）归属国内还是境外。
// 第二个返回值 false 表示"没解析出来"，调用方应回退到域名规则。
func (agent *proxyAgent) geoipChinaHost(host string) (bool, bool) {
	if value, ok := agent.geoip.Load(host); ok {
		if entry, ok := value.(geoipEntry); ok && time.Since(entry.at) < geoipCacheTTL {
			return entry.china, entry.known
		}
	}
	china, known := lookupChinaHost(host)
	agent.geoip.Store(host, geoipEntry{china: china, known: known, at: time.Now()})
	return china, known
}

func lookupChinaHost(host string) (bool, bool) {
	if ip := net.ParseIP(host); ip != nil {
		return geoipIsChina(ip), true
	}
	ctx, cancel := context.WithTimeout(context.Background(), geoipLookupTimeout)
	defer cancel()
	// 复用自研解析路径：系统 DNS + DoH 并发合并，比纯默认 resolver 在
	// iOS 受限环境下成功率高；解析失败拿不到有效 IP 时回落 unknown。
	ips := proxyResolveNodeHosts(ctx, host)
	valid := false
	for _, s := range ips {
		ip := net.ParseIP(s)
		if ip == nil {
			continue
		}
		valid = true
		// 一个域名常有多条 A 记录（CDN 混播）：只要有一条在国内就按国内处理。
		if geoipIsChina(ip) {
			return true, true
		}
	}
	if !valid {
		return false, false
	}
	return false, true
}