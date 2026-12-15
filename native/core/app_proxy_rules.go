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
	"segmentfault.com", "v2ex.com", "hifini.com",
	// 番茄/红果这一族（短剧、小说）：用户天天看，首访就该直连，
	// 不要先绕隧道再学回来，也别让一次隧道抖动把整站打过不开。
	"fqnovel.com", "fanqienovel.com", "hongguoduanju.com", "novelreader.com",
	"zijieapi.com", "snssdk.com", "byteoversea.com",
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
func (agent *proxyAgent) routeDestination(target string) bool {
	host, _, err := net.SplitHostPort(target)
	if err != nil {
		host = target
	}
	host = strings.ToLower(strings.Trim(host, "[]"))
	if host == "" || proxyPrivateHost(host) {
		return false
	}
	agent.mu.Lock()
	mode := agent.settings.Mode
	direct := append([]string(nil), agent.settings.DirectRules...)
	proxy := append([]string(nil), agent.settings.ProxyRules...)
	agent.mu.Unlock()
	switch mode {
	case "direct":
		return false
	case "global":
		// 「全局」也是按规则来的：用户自定义的直连规则、内置国内直连表、
		// 局域网一律直连，剩下的才走节点。真要全部进隧道，把域名写进
		// 「强制代理」规则即可，能力还在，只是不再默认拖累国内站。
		if proxySuffixMatch(host, direct) {
			return false
		}
		return !proxySuffixMatch(host, proxyDirectSuffixes)
	}
	if proxySuffixMatch(host, proxy) {
		return true
	}
	if proxySuffixMatch(host, direct) {
		return false
	}
	if proxySuffixMatch(host, proxyForceProxySuffixes) {
		return true
	}
	if ip := net.ParseIP(host); ip != nil {
		// 直接拿 IP 连的：按 IP 段判断。落在国内段就直连，
		// 境外 IP 才进隧道——不再"公网 IP 一律走节点"。
		return !geoipIsChina(ip)
	}
	// 剩下的都是规则没表态的域名：解析一次拿 IP，按 IP 段判断。
	// 这就是小火箭 GEOIP:CN 的思路，比"看域名长相"准得多：
	// 认不出的国内站不会再被拖进隧道，境外的也不会先白等一次直连超时。
	if china, known := agent.geoipChinaHost(host); known {
		return !china
	}
	// 解析不出来（断网/域名不存在）：交回 dial 先试直连，失败再进隧道。
	return false
}
