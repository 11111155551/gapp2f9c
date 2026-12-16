package core

// App 内代理的分流规则：对应小火箭首页那排模式的「配置 / 代理 / 直连」。
//
//   global  = 全部走节点（小火箭的「代理」）
//   direct  = 全部直连（小火箭的「直连」）
//   rule    = 按规则分流（小火箭的「配置」）：局域网与常见国内站点直连，
//             其余走节点；用户还能自己加「直连」「强制代理」两类后缀规则。
//
// 规则只做域名后缀与私有地址判断，不做完整 GeoSite：手上没有可靠的
// 离线域名库，硬塞一份反而容易把该代理的站直连掉。用户自定义规则优先。

import (
	"net"
	"strings"
)

// proxyDirectSuffixes 内置直连后缀（常见国内站点与国内 CDN）。
var proxyDirectSuffixes = []string{
	".cn", ".com.cn", ".net.cn", ".org.cn", ".gov.cn", ".edu.cn",
	"qq.com", "tencent.com", "weixin.qq.com", "gtimg.cn", "qpic.cn",
	"baidu.com", "bdstatic.com", "bdimg.com",
	"bilibili.com", "hdslb.com", "bilivideo.com",
	"alipay.com", "alibaba.com", "aliyun.com", "alicdn.com", "taobao.com", "tmall.com",
	"jd.com", "360buyimg.com", "360.cn", "so.com",
	"sohu.com", "sina.com.cn", "weibo.com", "weibo.cn", "163.com", "126.net", "netease.com",
	"zhihu.com", "douban.com", "douyin.com", "byteimg.com", "snssdk.com", "pstatp.com",
	"iqiyi.com", "youku.com", "mgtv.com", "qqmail.com", "wechat.com",
	"xiaomi.com", "mi.com", "huawei.com", "honor.com", "oppo.com", "vivo.com",
	"meituan.com", "dianping.com", "ctrip.com", "12306.cn", "amap.com", "autonavi.com",
	"kuaishou.com", "xiaohongshu.com", "xhscdn.com", "zhimg.com",
	// 模块常用的一批国内 CDN / 图床 / 站点：这些首访就直连，
	// 不用先绕一次隧道再学回来。表里任何一条失效也只是回退节点，
	// 不会把站点弄挂。
	"doubanio.com", "toutiao.com", "bytedance.com", "bytecdn.cn",
	"douyinstatic.com", "douyinpic.com", "douyinvod.com",
	"ixigua.com", "ixiguavideo.com", "acfun.cn", "aixifan.com",
	"mgtvimg.com", "hitv.com", "qqvideo.com",
	"myqcloud.com", "qcloudimg.com", "aliyuncs.com",
	"qiniucdn.com", "qiniudn.com", "qbox.me", "upyun.com", "sudoimg.com",
	"jianshu.com", "csdn.net", "cnblogs.com", "gitee.com", "oschina.net",
	"segmentfault.com", "v2ex.com",
	// 番茄/红果这一族（短剧、小说）：用户天天看，首访就该直连，
	// 不要先绕隧道再学回来，也别让一次隧道抖动把整站打过不开。
	"fqnovel.com", "fanqienovel.com", "hongguoduanju.com", "novelreader.com",
	"zijieapi.com",
	// 小果/半糖模块本网源：这些是自家模块的接口与静态站，必须直连，
	// 走隧道既慢又可能被机场按域名限速。
	"zzijzn.com", "h8h4h.com", "hebeisaixin.com",
	// 电商与本地生活
	"pinduoduo.com", "yangkeduo.com", "pddpic.com", "dewu.com", "shizhuang-inc.com",
	"ele.me", "meituan.net", "dianping.com", "ctrip.com", "ly.com", "tuniu.com",
	// 更多国内常见站与 CDN
	"le.com", "letv.com", "pptv.com", "wasu.cn", "bcebos.com", "jianguoyun.com",
	"lizhi.fm", "qingting.fm", "ximalaya.com", "xmcdn.com", "kuwo.cn", "kugou.com",
	"qidian.com", "jjwxc.net", "zongheng.com", "17k.com", "ciweimao.com", "motie.com",
	"58.com", "ganji.com", "anjuke.com", "ke.com", "lianjia.com", "zhaopin.com",
	"boss.com", "zhipin.com", "liepin.com", "51job.com",
	"wps.cn", "kingsoft.com", "deepin.org", "uniontech.com",
}

// proxyForceProxySuffixes 内置「必定走节点」的常见海外站点：这些在国内直连
// 基本不可能通，先试直连只会白等一个超时，所以直接送进隧道。
var proxyForceProxySuffixes = []string{
	"google.com", "googleapis.com", "gstatic.com", "googleusercontent.com",
	"youtube.com", "ytimg.com", "ggpht.com", "googlevideo.com", "googletagmanager.com",
	"twitter.com", "x.com", "twimg.com", "t.co",
	"facebook.com", "fbcdn.net", "instagram.com", "cdninstagram.com", "whatsapp.com",
	"telegram.org", "t.me", "telesco.pe", "telegram-cdn.org",
	"wikipedia.org", "wikimedia.org",
	"github.com", "githubusercontent.com", "githubassets.com", "github.io", "ghcr.io",
	"pixiv.net", "pximg.net", "fanbox.cc",
	"netflix.com", "nflxvideo.net", "nflxso.net", "twitch.tv", "ttvnw.net",
	"discord.com", "discordapp.com", "discord.gg",
	"reddit.com", "redd.it", "redditmedia.com", "reddituploads.com",
	"openai.com", "oaistatic.com", "oaiusercontent.com", "anthropic.com", "claude.ai",
	"spotify.com", "scdn.co", "soundcloud.com", "sndcdn.com",
	"dmm.co.jp", "dmm.com", "nicovideo.jp", "nimg.jp", "abema.tv",
	"medium.com", "quora.com", "imgur.com", "giphy.com",
	"archive.org", "bbc.com", "bbc.co.uk", "nytimes.com", "theguardian.com",
	"reuters.com", "bloomberg.com", "economist.com", "ft.com", "forbes.com",
	"android.com", "gvt1.com", "gvt2.com", "doubleclick.net",
}

// proxyPrivateHost 判断是否局域网/本机地址，这类永远直连。
func proxyPrivateHost(host string) bool {
	host = strings.Trim(host, "[]")
	ip := net.ParseIP(host)
	if ip == nil {
		return host == "localhost" || strings.HasSuffix(host, ".local")
	}
	return ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() || ip.IsUnspecified()
}

func proxySuffixMatch(host string, suffixes []string) bool {
	for _, suffix := range suffixes {
		suffix = strings.ToLower(strings.TrimSpace(suffix))
		if suffix == "" {
			continue
		}
		suffix = strings.TrimPrefix(suffix, ".")
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	return false
}

// routeDestination 返回 true 表示这条连接要走节点。
//
// 判断顺序照着 小火箭 / Clash 的规则表来，第一条命中就停：
//
//	1. 局域网与本机地址        直连
//	2. 用户自定义规则          按规则（RuleText，支持 DOMAIN/SUFFIX/KEYWORD/CIDR/GEOIP/MATCH）
//	3. 用户「强制代理」后缀    走节点
//	4. 用户「直连规则」后缀    直连
//	5. 全局模式              除直连规则与国内直连表外全走节点
//	6. 内置代理域名表        走节点（约 2.7 万条，来自公开规则集）
//	7. 内置必代理表          走节点（Google/YouTube/Telegram 等）
//	8. 内置国内直连表        直连（拨不通时 dial 会回退节点）
//	9. IP 段                中国段直连，其余走节点
//	10. 解析不出 IP          交给 dial 先试直连
func (agent *proxyAgent) routeDestination(target string) bool {
	host, _, err := net.SplitHostPort(target)
	if err != nil {
		host = target
	}
	host = strings.ToLower(strings.Trim(host, "[]"))
	if host == "" || proxyPrivateHost(host) {
		return false
	}
	var address net.IP
	if parsed := net.ParseIP(host); parsed != nil {
		address = parsed
	}
	agent.mu.Lock()
	mode := agent.settings.Mode
	direct := append([]string(nil), agent.settings.DirectRules...)
	proxyRules := append([]string(nil), agent.settings.ProxyRules...)
	ruleText := agent.settings.RuleText
	agent.mu.Unlock()

	if mode == "direct" {
		return false
	}
	// 2. 用户自定义规则：写在最前面的那些，命中就按它说的来。
	if rules := agent.customRules(ruleText); len(rules) > 0 {
		if action, matched := matchProxyRules(rules, host, address); matched {
			return action == proxyActionProxy
		}
	}
	// 3/4. 老的「强制代理」「直连规则」输入框继续有效。
	if proxySuffixMatch(host, proxyRules) {
		return true
	}
	if proxySuffixMatch(host, direct) {
		return false
	}
	if mode == "global" {
		// 全局：除了自己点名的直连和国内直连表，其余都进隧道。
		return !proxySuffixMatch(host, proxyDirectSuffixes)
	}
	// 5. 内置代理域名表：墙外站第一跳就到位，省掉一次直连超时。
	if builtinProxyRulesTable.match(host) {
		return true
	}
	// 6. 内置必代理表。
	if proxySuffixMatch(host, proxyForceProxySuffixes) {
		return true
	}
	// 7. 内置国内直连表。
	if proxySuffixMatch(host, proxyDirectSuffixes) {
		return false
	}
	// 8. 规则都没表态：按 IP 段判断，这就是 GEOIP 那一套。
	if address != nil {
		return !geoipIsChina(address)
	}
	if china, known := agent.geoipChinaHost(host); known {
		return !china
	}
	// 解析不出 IP、GeoIP 也判不出：陌生域名默认走隧道。先探直连再学通
	// 直连的老口径，会把墙外站误判成「可直连」，然后整段时间都往死路上撞。
	return true
}
