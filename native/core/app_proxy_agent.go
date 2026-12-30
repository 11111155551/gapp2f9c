package core

// App 内代理管理器：订阅导入、节点选择、一键测速、开关。
//
// 开启后在本机 127.0.0.1:<port> 起 SOCKS5 + HTTP 混合端口，
// 并把「连接方式」切成手动指向该端口，App 内的站源请求、模块 JS、
// 播放与下载都由 Go 核心的 proxyRouter 从这里出网。
// 与 mihomo 子进程方案的区别：内核能力编译进 App，不需要执行外部二进制，
// 因此 iOS 沙盒下可用；代价是只支持 vless / trojan / ss 三类出站。
// 关闭时把「连接方式」还原成开启前的值。

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
)

// proxyMaxConcurrentTunnels 同时向节点开多少条隧道。
// 每个目标请求都要新建一条 TLS/QUIC 隧道，播放拖动、封面并发一多，
// 机场那边按并发数踢人，表现就是「节点老是掉」；这里排队限流。
// 48 足够：直播/点播各挂一条 + 目录/搜索并发若干，超出的排队等槽，
// 避免一次性上百条握手把节点并发额度打满。
const proxyMaxConcurrentTunnels = 48

// proxyDialRaceWidth 是「选中节点最近没拨通过」时的并发拨号宽度。
// 节点十秒内刚通过的话只用宽度 1：没必要每个请求都往两条隧道上各烧一次握手，
// 机场按并发数计费/限速，这等于把可用额度砍掉一半。
const proxyDialRaceWidth = 2

// proxyDialAliveWindow 内拨通过的节点不再参与竞速。
const proxyDialAliveWindow = 120 * time.Second

// proxyDirectProbeTimeout 是「规则没表态」时探测直连的超时。
// 短一些：墙外站在这一步注定失败，等太久反而比直接走代理还慢。
const proxyDirectProbeTimeout = 2 * time.Second

// proxyDirectProbeDeadline 是探针拿到连接后等握手/首字节的总时长。
const proxyDirectProbeDeadline = 5 * time.Second

// proxyMaxConcurrentProbes 后台「直连学习」探针的全局并发上限。
// 以前只按域名去重，陌生域名一多就会并发堆一堆 TCP+TLS+HEAD 探测，
// 占满本地连接和 CPU，把同 App 里的前台直连/隧道请求一起拖慢；这里排队限流。
const proxyMaxConcurrentProbes = 4

// singboxCoreEnabled 决定 vless/trojan/ss 走哪个内核：true 优先走 sing-box 出站
// （拨号失败自动回退 xray），false 走 xray。真机对照阶段：同一节点换 sing-box
// 成熟内核跑一遍，区分是 xray 侧问题还是公共接线问题；两条内核就绪/握手/失败
// 日志都会落盘。真机对照：xray 优先可稳定读到目标首包，sing-box 在同节点上连接
// 挂住/被 RST，先回退 xray 兜底，避免每个请求先撞一层挂住再回退带来的卡顿。
const singboxCoreEnabled = false

// singboxBuildTimeout 给 sing-box 实例构造/启动的上限；超时即判失败回退 xray，
// 避免真机上内核起不来时整条拨号挂到前端 70s 兜底。
const singboxBuildTimeout = 10 * time.Second

// proxyDirectBadWindow 记住「这个域名直连不通」多久。
const proxyDirectBadWindow = 10 * time.Minute

// proxyDirectGoodWindow 记住「这个域名直连真能用」多久。
// 比坏结果长：学通一次能省十分钟起步的隧道开销。
const proxyDirectGoodWindow = 30 * time.Minute

// proxyNodeFailStreak 是「判定节点暂时废了」要连续失败几次。
const proxyNodeFailStreak = 2

// proxyNodeDownCooldown 是判定废了之后多久内不再把请求送去撞节点。
const proxyNodeDownCooldown = 5 * time.Second

// proxyAutoSwitchCooldown 是自动优选两次切换之间的最短间隔，避免在两个节点
// 之间来回横跳；抖动自愈不切，只有当前节点不可用才补位。
const proxyAutoSwitchCooldown = 30 * time.Second

// proxyNodeDownDirectTimeout 是节点故障期间「临时改直连试试」的超时。
// 必须短：这会儿已经是不正常状态，不能每个请求再拖八秒。
const proxyNodeDownDirectTimeout = 2 * time.Second

// proxyNodeProbeTarget 是节点自愈探测用的固定目标。
const proxyNodeProbeTarget = "1.1.1.1:443"

// errProxyNodeDown 表示「不是这个站的问题，是当前节点连不上」。
var errProxyNodeDown = errors.New("当前节点连不上，请在「网络与代理」里测速或换一个节点")

// proxyLogClock 是代理日志用的时区。iOS 侧进程拿到的 time.Now() 常是 UTC，
// 直接显示会让用户看到「日志时间一直停在凌晨」，与实际操作对不上；
// 统一按东八区打戳，和手机状态栏一致。
var proxyLogClock = time.FixedZone("CST", 8*3600)

// proxyLogStamp 返回日志行首的「时:分:秒」。
func proxyLogStamp() string {
	return time.Now().In(proxyLogClock).Format("15:04:05")
}

const (
	proxyAgentDefaultPort = 31600
	proxyAgentMaxNodes    = 2000
	proxyAgentMaxBody     = 8 << 20
	proxyAgentSpeedLimit  = 5
	// 拉订阅整体超时：切换订阅要快，源卡死时最多等这个时长就快速失败，
	// 不死等 30 秒。
	proxySubFetchTimeout  = 12 * time.Second
	proxySubHeaderTimeout = 12 * time.Second
	// 同一节点连续几次出站被风控（403/CF 挑战/重置）就暂停优选。
	proxyOutboundBlockFailStreak = 2
)

type proxyAgentSettings struct {
	SubscriptionURL  string `json:"subscriptionUrl,omitempty"`
	SubscriptionName string `json:"subscriptionName,omitempty"`
	// Subscriptions 是已保存的多条订阅链接；ActiveSubscription 是当前激活的那条。
	// 旧版本只存单条 SubscriptionURL，load 时迁移进这个列表。
	Subscriptions      []proxySubscription `json:"subscriptions,omitempty"`
	ActiveSubscription string              `json:"activeSubscription,omitempty"`
	UpdatedAt          int64               `json:"updatedAt,omitempty"`
	Nodes              []proxyNode         `json:"nodes,omitempty"`
	SelectedID         string              `json:"selectedId,omitempty"`
	// PinnedID 是用户手动点选锁定的节点；自动优选不覆盖它，只有它也不可用
	// 时才解除锁定交回自动选择。空表示当前主用节点是自动选的。
	PinnedID     string            `json:"pinnedId,omitempty"`
	Enabled      bool              `json:"enabled,omitempty"`
	Port         int               `json:"port,omitempty"`
	Delays       map[string]int    `json:"delays,omitempty"`
	Errors       map[string]string `json:"errors,omitempty"`
	PreviousMode string            `json:"previousMode,omitempty"`
	// AutoSwitch 打开才允许「竞速换更快的节点」。默认关：用户选好哪个
	// 节点就一直是哪个，出口 IP 不跳，播放和下载不会被机场切换掐断。
	AutoSwitch  bool   `json:"autoSwitch,omitempty"`
	PreviousURL string `json:"previousUrl,omitempty"`

	Mode string `json:"mode,omitempty"`
	// RuleText 是用户自己写的规则（Clash 语法，见 app_proxy_ruleengine.go），
	// 优先级最高；RuleURL 是规则订阅地址，拉下来的内容同样并进 RuleText。
	RuleText    string   `json:"ruleText,omitempty"`
	RuleURL     string   `json:"ruleUrl,omitempty"`
	RuleUpdated int64    `json:"ruleUpdated,omitempty"`
	DirectRules []string `json:"directRules,omitempty"`
	// Learned 是「哪个域名直连通不通」的长期结论，落盘保存。
	// 不存的话每次重启都要从零再学一遍，表现就是刚开 App 时一会儿通一会儿卡。
	Learned    map[string]bool `json:"learned,omitempty"`
	ProxyRules []string        `json:"proxyRules,omitempty"`
	Scenes     []proxyScene    `json:"scenes,omitempty"`

	// MeasureMethod 测速方法：tcp（直连节点 TCP 握手 RTT）、icmp（ping 节点）、
	// connect（经隧道对探测 URL 发请求验转发）。空值归一为 connect。
	MeasureMethod string `json:"measureMethod,omitempty"`
	// MeasureURL connect 方式的探测地址，留空用默认探测站。
	MeasureURL string `json:"measureUrl,omitempty"`
	// ProxyLogOn 代理内存日志开关；指针类型，nil（旧配置缺省）视为默认开。
	ProxyLogOn *bool `json:"proxyLogOn,omitempty"`

	Traffic map[string]proxyTrafficStat `json:"traffic,omitempty"`
}

// proxyTrafficStat 单个节点的累计流量（字节），落在 proxy-agent.json 里。
type proxyTrafficStat struct {
	Up   int64 `json:"up,omitempty"`
	Down int64 `json:"down,omitempty"`
	At   int64 `json:"at,omitempty"`
}

// proxyDirectTrafficKey 直连（不走节点）的流量也单独累计，UI 里用来对比「节点 / 本机网络」。
const proxyDirectTrafficKey = "__direct__"

// proxyTrafficCounter 本次运行期间的实时计数，保存时并入 Traffic。
type proxyTrafficCounter struct {
	up   atomic.Int64
	down atomic.Int64
}

// proxyScene 一套可一键切换的组合：模式 + 节点（小火箭的「场景」）。
type proxyScene struct {
	Name   string `json:"name"`
	Mode   string `json:"mode"`
	NodeID string `json:"nodeId,omitempty"`
}

// proxySubscription 一条已保存的订阅链接：URL 去重，Name 用域名做展示。
type proxySubscription struct {
	URL  string `json:"url"`
	Name string `json:"name"`
}

func proxyNormalizeMode(mode string) string {
	switch strings.ToLower(strings.TrimSpace(mode)) {
	case "global", "proxy":
		return "global"
	case "direct":
		return "direct"
	}
	return "rule"
}

type proxyAgentNode struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Type        string `json:"type"`
	Server      string `json:"server"`
	Port        int    `json:"port"`
	Delay       int    `json:"delay"`
	OK          bool   `json:"ok"`
	Unsupported string `json:"unsupported,omitempty"`
	Error       string `json:"error,omitempty"`
	Selected    bool   `json:"selected,omitempty"`
	TrafficUp   int64  `json:"trafficUp"`
	TrafficDown int64  `json:"trafficDown"`
	TrafficAll  int64  `json:"trafficTotal"`
}

// proxyLastRoute 记录最近一条连接最终走了本地直连还是节点隧道，
// 供前端把诊断标签标准（避免规则分流模式下一刀切写「代理」）。
type proxyLastRoute struct {
	Via  string `json:"via"` // direct | proxy
	Host string `json:"host"`
	Node string `json:"node"`
	At   int64  `json:"at"`
}

type proxyAgentStatus struct {
	Running bool `json:"running"`
	Enabled bool `json:"enabled"`
	// Testing 表示后台测速正在进行，前端据此持续轮询刷新。
	Testing bool `json:"testing"`
	Port    int  `json:"port"`
	// WebPort 是 HTTP CONNECT 端口，内嵌浏览器用它走代理。
	WebPort            int                 `json:"webPort"`
	SubscriptionURL    string              `json:"subscriptionUrl"`
	SubscriptionName   string              `json:"subscriptionName"`
	Subscriptions      []proxySubscription `json:"subscriptions"`
	ActiveSubscription string              `json:"activeSubscription"`
	UpdatedAt          int64               `json:"updatedAt"`
	SelectedID         string              `json:"selectedId"`
	SelectedName       string              `json:"selectedName"`
	AutoSwitch         bool                `json:"autoSwitch"`
	Summary            string              `json:"summary"`
	Mode               string              `json:"mode"`
	DirectRules        []string            `json:"directRules"`
	ProxyRules         []string            `json:"proxyRules"`
	MeasureMethod      string              `json:"measureMethod"`
	MeasureURL         string              `json:"measureUrl"`
	ProxyLogOn         bool                `json:"proxyLogOn"`
	Scenes             []proxyScene        `json:"scenes"`
	Nodes              []proxyAgentNode    `json:"nodes"`
	ProxyUp            int64               `json:"proxyUp"`
	ProxyDown          int64               `json:"proxyDown"`
	DirectUp           int64               `json:"directUp"`
	DirectDown         int64               `json:"directDown"`
	LastRoute          *proxyLastRoute     `json:"lastRoute,omitempty"`
	Error              string              `json:"error,omitempty"`
	Logs               []string            `json:"logs,omitempty"`
}

type proxyAgent struct {
	mu       sync.Mutex
	engine   *nativeEngine
	settings proxyAgentSettings
	loaded   bool
	listener net.Listener
	running  bool
	// port 是本次真正绑上的监听端口。settings.Port 是用户的首选端口，
	// 首选端口被占时会临时让位到别的端口监听，但不回写 settings.Port，
	// 否则用户手填的地址会被静默改掉、下次启动又往后挪一格。
	port      int
	startedAt time.Time
	lastError string
	logs      []string
	importing bool
	// speedTesting 标记后台测速是否正在跑，避免重复触发叠跑。
	speedTesting bool

	trafficMu   sync.Mutex
	traffic     map[string]*proxyTrafficCounter
	trafficStop chan struct{}

	// tunnelSlots 限制同时开向节点的隧道数，见 proxyMaxConcurrentTunnels。
	tunnelSlots chan struct{}
	// nodeFails 记录各节点「只上行不下行」的连续次数。
	nodeFails map[string]int
	// nodeAlive 记录各节点最近一次拨通的时间：刚通的节点不必再并发第二条
	// 来「竞速」，省一半握手和并发名额。
	nodeAlive map[string]time.Time
	// dialFails 记录各节点连续拨号失败次数，用来判断该不该换选中节点。
	dialFails map[string]int
	// blockFails 记录各节点连续「出站被站点风控」（隧道通、应用层 403/CF 挑战/
	// 被重置）的次数：这种失败现有判废链路识别不到，单独记一份，连续几次就把
	// 这个节点延迟清零、退出优选队首。内存计数，不落盘。
	blockFails map[string]int
	// directState 记住各域名「直连到底通不通」，避免每开一个请求都重试一遍。
	directState sync.Map
	// geoip 缓存"这个域名解析到国内还是境外"，用于按 IP 段分流。
	geoip sync.Map
	// 自定义规则的解析缓存：文本没变就不重复解析。
	ruleMu    sync.Mutex
	ruleSrc   string
	ruleCache []proxyRule
	// learned 与 directState 并行：这里只放「要落盘的结论」，
	// 避免把带时间窗的临时判断也写进磁盘。
	learned      sync.Map
	learnedDirty int32
	learnedAt    atomic.Int64
	// directProbing 记住正在后台学「能不能直连」的域名，同一域名只探一条。
	directProbing sync.Map
	// probeSlots 限制后台直连探针的全局并发数，见 proxyMaxConcurrentProbes。
	probeSlots chan struct{}
	// nodeFailStreak / nodeDownUntil 是「选中节点当前是不是废的」。
	// 连续拨不通几次后短时间直接快速失败，不再把每个请求都送去撞一次
	// 八秒超时——那样一百多个隧道名额会被瞬间占满，后面所有请求排队到
	// deadline，整屏 timeout 就是这么来的。
	nodeFailStreak int
	nodeDownUntil  time.Time
	// lastAutoSwitchAt 记录上一次自动优选切节点的时间，用于切换冷却，避免横跳。
	lastAutoSwitchAt time.Time
	// probingNode 防止「节点故障自愈探测」叠着跑好几轮。
	probingNode sync.Map
	// webListener/webPort 是给内嵌浏览器用的 HTTP CONNECT 代理。
	webListener net.Listener
	webPort     int
	// lastRoute 最近一条连接的最终分流结论：本地直连还是节点隧道。
	lastRoute proxyLastRoute
	// xrayByID 按节点缓存的 xray 内核实例：vless/trojan/ss 走成熟内核，
	// 同一节点复用实例，不每条连接重建。
	xrayByID map[string]*xrayEndpoint
	// singboxByID 按节点缓存的 sing-box 内核实例，作为第二出站内核与 xray 并列。
	singboxByID map[string]*singboxEndpoint
}

func (engine *nativeEngine) proxyAgent() *proxyAgent {
	engine.proxyAgentOnce.Do(func() {
		agent := &proxyAgent{engine: engine}
		agent.load()
		engine.proxyAgentManager = agent
		go agent.autoStart()
	})
	return engine.proxyAgentManager
}

// autoStart 在 App 起来后把上次开启着的代理重新拉起来。
// 不做这件事的话，「连接方式」里存着 socks5://127.0.0.1:31600 但没人在监听，
// 所有站源都会报 connection refused（红果、91Porn 一起废）。
func (agent *proxyAgent) autoStart() {
	agent.mu.Lock()
	enabled := agent.settings.Enabled && len(agent.settings.Nodes) > 0
	agent.mu.Unlock()
	if !enabled {
		return
	}
	if err := agent.start(); err != nil {
		agent.note("代理自启失败：" + err.Error())
		return
	}
}

// customRules 返回解析过的自定义规则；文本没变就复用上次结果。
func (agent *proxyAgent) customRules(text string) []proxyRule {
	agent.ruleMu.Lock()
	defer agent.ruleMu.Unlock()
	if text == agent.ruleSrc {
		return agent.ruleCache
	}
	agent.ruleSrc = text
	agent.ruleCache = parseProxyRuleText(text)
	return agent.ruleCache
}

func (agent *proxyAgent) file() string {
	return filepath.Join(agent.engine.directory, "proxy-agent.json")
}

func (agent *proxyAgent) load() {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	agent.loaded = true
	data, err := os.ReadFile(agent.file())
	if err != nil {
		return
	}
	if len(data) > proxyAgentMaxBody {
		return
	}
	var settings proxyAgentSettings
	if json.Unmarshal(data, &settings) != nil {
		return
	}
	if len(settings.Nodes) > proxyAgentMaxNodes {
		settings.Nodes = settings.Nodes[:proxyAgentMaxNodes]
	}
	if settings.Delays == nil {
		settings.Delays = map[string]int{}
	}
	if settings.Port < 1024 || settings.Port > 65535 {
		settings.Port = proxyAgentDefaultPort
	}
	settings.Mode = proxyNormalizeMode(settings.Mode)
	// 旧版本单条订阅迁移进多条列表。
	if len(settings.Subscriptions) == 0 && strings.TrimSpace(settings.SubscriptionURL) != "" {
		name := strings.TrimSpace(settings.SubscriptionName)
		settings.Subscriptions = []proxySubscription{{URL: settings.SubscriptionURL, Name: name}}
		settings.ActiveSubscription = settings.SubscriptionURL
	}
	if strings.TrimSpace(settings.ActiveSubscription) == "" && len(settings.Subscriptions) > 0 {
		settings.ActiveSubscription = settings.Subscriptions[0].URL
	}
	agent.settings = settings
	// 把上次学到的分流结论装回内存：重启后不用从零再试一遍，
	// 该直连的一上来就直连，该走节点的一上来就进隧道。
	for host, ok := range settings.Learned {
		if host == "" {
			continue
		}
		agent.learned.Store(host, ok)
		agent.directState.Store(host, proxyDirectState{bad: !ok, sticky: true})
	}
}

// exportLearned 把内存里的分流结论导出成可落盘的形式，上限 800 条。
func (agent *proxyAgent) exportLearned() map[string]bool {
	out := make(map[string]bool, 256)
	agent.learned.Range(func(key, value any) bool {
		host, _ := key.(string)
		ok, _ := value.(bool)
		if host != "" {
			out[host] = ok
		}
		return len(out) < 800
	})
	return out
}

func (agent *proxyAgent) saveLocked() {
	settings := agent.settings
	if learned := agent.exportLearned(); len(learned) > 0 {
		settings.Learned = learned
	}
	if len(agent.traffic) > 0 {
		merged := map[string]proxyTrafficStat{}
		for id, stat := range settings.Traffic {
			merged[id] = stat
		}
		now := time.Now().Unix()
		for id, counter := range agent.traffic {
			up := counter.up.Swap(0)
			down := counter.down.Swap(0)
			if up == 0 && down == 0 {
				continue
			}
			stat := merged[id]
			stat.Up += up
			stat.Down += down
			stat.At = now
			merged[id] = stat
		}
		settings.Traffic = merged
	}
	data, err := json.Marshal(settings)
	if err != nil {
		return
	}
	_ = nativeDownloadWrite(agent.file(), data)
}

// proxyLogEnabled 代理内存日志是否记录；指针 nil（旧配置缺省）视为开。
func (agent *proxyAgent) proxyLogEnabled() bool {
	return agent.settings.ProxyLogOn == nil || *agent.settings.ProxyLogOn
}

func (agent *proxyAgent) note(message string) {
	if !agent.proxyLogEnabled() {
		return
	}
	if agent.engine != nil && agent.engine.downloader != nil && !agent.engine.downloader.loggingOn() {
		return
	}
	agent.logs = append(agent.logs, proxyLogStamp()+" "+message)
	if len(agent.logs) > 500 {
		agent.logs = agent.logs[len(agent.logs)-500:]
	}
}

// recordRoute 记一条最终分流结论：via=direct 本地直连，via=proxy 走节点隧道。
func (agent *proxyAgent) recordRoute(via, host, node string) {
	agent.mu.Lock()
	agent.lastRoute = proxyLastRoute{Via: via, Host: host, Node: node, At: time.Now().Unix()}
	agent.mu.Unlock()
}

// diagRaw 只把事件写进原生诊断日志（app.log），不碰 agent.mu，可在持锁
// 路径上安全调用；diag 在其之外再进内存代理日记。level 用 info/warning/error。
func (agent *proxyAgent) diagRaw(level, eventName, host, message string) {
	if agent.engine != nil && agent.engine.downloader != nil {
		agent.engine.downloader.recordDiagnostic(diagnosticEvent{
			Level:   level,
			Event:   eventName,
			Host:    host,
			Message: Truncate(message, 4096),
		})
	}
}

// diag 记一条代理诊断事件：同时进代理日记和原生诊断日志（两者都会进
// 可复制的「播放调试日记」）。level 用 info/warning/error。
func (agent *proxyAgent) diag(level, eventName, host, message string) {
	line := "[" + eventName + "]"
	if host != "" {
		line += " " + host
	}
	line += " " + message
	agent.mu.Lock()
	agent.note(line)
	agent.mu.Unlock()
	agent.diagRaw(level, eventName, host, message)
}

// nodeBrief 生成一条不带 uuid/密钥的节点摘要，用于代理日志定位用了哪个节点。
func nodeBrief(node proxyNode) string {
	parts := []string{node.displayName(), node.Type}
	if node.Security != "" && node.Security != "none" {
		parts = append(parts, node.Security)
	}
	if node.Network != "" && node.Network != "tcp" {
		parts = append(parts, node.Network)
	}
	if node.Vision {
		parts = append(parts, "vision")
	}
	return strings.Join(parts, "/") + " " + node.address()
}

// nodeParamMsg 汇总出站参数供真机诊断核对：UUID 只记长度不落明文，Reality 公钥
// 截断展示并附长度（正常 pbk 为 43 位 base64url、sid 为 0~16 位 hex、uuidLen 36/32）。
func nodeParamMsg(node proxyNode) string {
	return fmt.Sprintf("sec=%s net=%s flow=%s fp=%s sni=%s pbk=%s(pbkLen=%d) sid=%s(sidLen=%d) uuidLen=%d",
		node.Security, node.Network, node.Flow, node.Fingerprint,
		node.SNI, Truncate(node.PublicKey, 10), len(node.PublicKey),
		node.ShortID, len(node.ShortID), len(node.UUID))
}

// resume 在 App 启动时恢复上次开启状态；失败则退回直连，避免全部请求打空端口。
func (engine *nativeEngine) resumeProxyAgent() {
	agent := engine.proxyAgent()
	agent.mu.Lock()
	enabled := agent.settings.Enabled
	agent.mu.Unlock()
	if !enabled {
		return
	}
	if err := agent.start(); err != nil {
		agent.mu.Lock()
		agent.settings.Enabled = false
		agent.lastError = err.Error()
		agent.note("恢复代理失败：" + err.Error())
		agent.saveLocked()
		agent.mu.Unlock()
		agent.diagRaw("error", "proxy.boot", "", "自启代理失败："+Truncate(err.Error(), 300))
	}
}

func (agent *proxyAgent) selectedNodeLocked() (proxyNode, error) {
	if len(agent.settings.Nodes) == 0 {
		return proxyNode{}, errors.New("还没有导入节点，请先添加订阅")
	}
	for _, node := range agent.settings.Nodes {
		if node.ID == agent.settings.SelectedID {
			if !node.supported() {
				return proxyNode{}, errors.New(node.Unsupported)
			}
			return node, nil
		}
	}
	for _, node := range agent.settings.Nodes {
		if node.supported() {
			return node, nil
		}
	}
	return proxyNode{}, errors.New("没有可用节点")
}

func (agent *proxyAgent) trafficCounter(nodeID string) *proxyTrafficCounter {
	agent.trafficMu.Lock()
	defer agent.trafficMu.Unlock()
	if agent.traffic == nil {
		agent.traffic = map[string]*proxyTrafficCounter{}
	}
	counter := agent.traffic[nodeID]
	if counter == nil {
		counter = &proxyTrafficCounter{}
		agent.traffic[nodeID] = counter
	}
	return counter
}

// trafficOf 返回 base（已落盘）+ live（本次运行）的合计。
func (agent *proxyAgent) trafficOfLocked(nodeID string) (int64, int64) {
	var up, down int64
	if stat, ok := agent.settings.Traffic[nodeID]; ok {
		up, down = stat.Up, stat.Down
	}
	if counter := agent.traffic[nodeID]; counter != nil {
		up += counter.up.Load()
		down += counter.down.Load()
	}
	return up, down
}

// proxyTrafficConn 统计单条连接的上下行字节，读=下行，写=上行。
type proxyTrafficConn struct {
	net.Conn
	counter *proxyTrafficCounter
	// 这条连接自己的收发字节：关的时候用来自查「只上行、不下行」的节点。
	agent  *proxyAgent
	nodeID string
	up     atomic.Int64
	down   atomic.Int64
	closed sync.Once
}

func (conn *proxyTrafficConn) Write(buffer []byte) (int, error) {
	n, err := conn.Conn.Write(buffer)
	if n > 0 {
		conn.counter.up.Add(int64(n))
		conn.up.Add(int64(n))
	}
	return n, err
}

func (conn *proxyTrafficConn) Read(buffer []byte) (int, error) {
	n, err := conn.Conn.Read(buffer)
	if n > 0 {
		conn.counter.down.Add(int64(n))
		conn.down.Add(int64(n))
	}
	return n, err
}

// Close 顺带评估这条隧道到底通不通，交给 agent 记账。
func (conn *proxyTrafficConn) Close() error {
	conn.closed.Do(func() {
		if conn.agent == nil || conn.nodeID == "" {
			return
		}
		switch {
		case conn.down.Load() > 0:
			conn.agent.noteNodeAlive(conn.nodeID)
		case conn.up.Load() > 0:
			conn.agent.noteNodeDead(conn.nodeID)
		}
	})
	return conn.Conn.Close()
}

func (conn *proxyTrafficConn) CloseWrite() error {
	if closer, ok := conn.Conn.(interface{ CloseWrite() error }); ok {
		return closer.CloseWrite()
	}
	return nil
}

// xrayEndpointFor 按节点取（或新建）xray 内核实例，同一节点复用。
func (agent *proxyAgent) xrayEndpointFor(node proxyNode) (*xrayEndpoint, error) {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	if agent.xrayByID == nil {
		agent.xrayByID = map[string]*xrayEndpoint{}
	}
	if ep, ok := agent.xrayByID[node.ID]; ok {
		return ep, nil
	}
	// 先把节点域名解析成 IP（系统 DNS + DoH 兜底），再落 xray 配置。
	resolved := resolveNodeServerForXray(node)
	paramMsg := "xray 出站参数：" + nodeParamMsg(resolved)
	agent.diagRaw("info", "proxy.dial", resolved.Server, paramMsg)
	agent.note("[proxy.dial] " + resolved.Server + " " + paramMsg)
	ep, err := newXrayEndpoint(resolved, agent.xrayDiagnosticSink)
	if err != nil {
		msg := "xray 实例构造失败：" + nodeBrief(node) + "｜" + Truncate(err.Error(), 200)
		agent.diagRaw("error", "proxy.dial", node.Server, msg)
		agent.note("[proxy.dial] " + node.Server + " " + msg)
		return nil, err
	}
	agent.xrayByID[node.ID] = ep
	readyMsg := "xray 实例就绪：" + nodeBrief(node)
	agent.diagRaw("info", "proxy.dial", node.Server, readyMsg)
	agent.note("[proxy.dial] " + node.Server + " " + readyMsg)
	return ep, nil
}

// singboxEndpointFor 按节点取（或新建）sing-box 内核实例，同一节点复用。
// 构造/启动放锁外完成：内核 new/start 可能阻塞或耗时，不能在持有 agent.mu
// 时等待，否则会卡住其它代理操作（启停、切换、自愈、端口探测）。
func (agent *proxyAgent) singboxEndpointFor(node proxyNode) (*singboxEndpoint, error) {
	agent.mu.Lock()
	if agent.singboxByID == nil {
		agent.singboxByID = map[string]*singboxEndpoint{}
	}
	if ep, ok := agent.singboxByID[node.ID]; ok {
		agent.mu.Unlock()
		return ep, nil
	}
	agent.mu.Unlock()

	resolved := resolveNodeServerForXray(node)
	cacheDir := ""
	if agent.engine != nil {
		cacheDir = agent.engine.directory
	}
	// 构造/启动放进 goroutine 并套超时：真机上若 box.New 或 b.Start 阻塞，
	// 超时即判失败回退 xray，不让整条拨号挂到前端 70s 兜底。超时后那个
	// 半启动实例不缓存，下次拨号重新构造；诊断阶段允许一次性 goroutine 残留。
	type buildResult struct {
		ep  *singboxEndpoint
		err error
	}
	ch := make(chan buildResult, 1)
	go func() {
		ep, err := newSingboxEndpoint(resolved, cacheDir, agent.xrayDiagnosticSink)
		ch <- buildResult{ep, err}
	}()
	select {
	case r := <-ch:
		if r.err != nil {
			agent.diagRaw("error", "proxy.dial", node.Server, "sing-box 实例构造失败："+nodeBrief(node)+"｜"+Truncate(r.err.Error(), 200))
			return nil, r.err
		}
		agent.mu.Lock()
		// 并发下同节点可能已被别的调用写过缓存；保留先到的实例，关掉重复构造的。
		if existing, ok := agent.singboxByID[node.ID]; ok {
			agent.mu.Unlock()
			r.ep.close()
			return existing, nil
		}
		agent.singboxByID[node.ID] = r.ep
		agent.mu.Unlock()
		sbParam := "sing-box 出站参数：" + nodeParamMsg(resolved)
		agent.diagRaw("info", "proxy.dial", node.Server, "sing-box 实例就绪："+nodeBrief(node))
		agent.diagRaw("info", "proxy.dial", node.Server, sbParam)
		agent.note("[proxy.dial] " + node.Server + " " + sbParam)
		return r.ep, nil
	case <-time.After(singboxBuildTimeout):
		agent.diagRaw("error", "proxy.dial", node.Server, "sing-box 构造/启动超时（"+nodeBrief(node)+"），回退 xray")
		return nil, errors.New("sing-box 内核启动超时，回退 xray")
	}
}

// dropSingboxEndpoint 移除并关闭指定节点的 sing-box 实例。构造或拨号失败后调用，
// 避免把坏实例留在缓存里，下次请求还先拿它撞一次超时才回退 xray。
func (agent *proxyAgent) dropSingboxEndpoint(id string) {
	agent.mu.Lock()
	ep, ok := agent.singboxByID[id]
	if ok {
		delete(agent.singboxByID, id)
	}
	agent.mu.Unlock()
	if ep != nil {
		ep.close()
	}
}

// dropXrayEndpoint 移除并关闭指定节点的 xray 实例。拨号/握手失败后调用，
// 避免坏实例留在缓存里下次还先撞一次超时才回退。
func (agent *proxyAgent) dropXrayEndpoint(id string) {
	agent.mu.Lock()
	ep, ok := agent.xrayByID[id]
	if ok {
		delete(agent.xrayByID, id)
	}
	agent.mu.Unlock()
	if ep != nil {
		ep.close()
	}
}

// pruneEndpointsLocked 关闭并清掉不在新节点列表里的内核实例。切换/刷新订阅后，
// 旧节点的隧道实例不再有用，留着只会占连接和内存，也避免下次拨号先撞一次旧实例。
// 调用方持 mu。
func (agent *proxyAgent) pruneEndpointsLocked(valid map[string]bool) {
	for id, ep := range agent.xrayByID {
		if !valid[id] {
			ep.close()
			delete(agent.xrayByID, id)
		}
	}
	for id, ep := range agent.singboxByID {
		if !valid[id] {
			ep.close()
			delete(agent.singboxByID, id)
		}
	}
}

// probeXrayEndpoint 经给定 xray 实例拨一次探测站，读到 HTTP 响应首行即认为隧道可用。
// 用于 Reality 节点在正式拨号前判断认证是否被前置 ALB/CDN 终结；探测连接用完即关。
func (agent *proxyAgent) probeXrayEndpoint(ctx context.Context, ep *xrayEndpoint) bool {
	target := proxyParseProbeURL(agent.settings.MeasureURL)
	probeCtx, cancel := context.WithTimeout(ctx, proxyMeasureTimeout)
	defer cancel()
	conn, err := ep.dial(probeCtx, target.addr)
	if err != nil {
		return false
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(proxyMeasureTimeout))
	if _, err := io.WriteString(conn,
		"GET "+target.path+" HTTP/1.1\r\nHost: "+target.hostHead+"\r\n"+
			"User-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"); err != nil {
		return false
	}
	reader := bufio.NewReader(io.LimitReader(conn, 512))
	line, err := reader.ReadString('\n')
	return err == nil && strings.HasPrefix(line, "HTTP/")
}

// dialXrayTLSFallback 把 Reality 节点降级为普通 TLS：保留 SNI/指纹/flow，
// 去掉 Reality 公钥/shortId，用 xray 重建一份 TLS 出站实例拨号。
func (agent *proxyAgent) dialXrayTLSFallback(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	tlsNode := node
	tlsNode.Security = "tls"
	tlsNode.PublicKey = ""
	tlsNode.ShortID = ""
	// ID 由含 Security 的字段哈希而来，降级后必须重算，否则 reality 实例与
	// TLS 副本会落在同一缓存键下互相覆盖。
	tlsNode.ID = proxyNodeID(tlsNode)
	ep, err := agent.xrayEndpointFor(tlsNode)
	if err != nil {
		return nil, err
	}
	// 降级实例也先探一次，确认隧道真的通再返回正式连接；不通就清掉坏实例。
	if !agent.probeXrayEndpoint(ctx, ep) {
		agent.dropXrayEndpoint(tlsNode.ID)
		return nil, errors.New("降级普通 TLS 后隧道仍无响应：" + nodeBrief(node))
	}
	return ep.dial(ctx, target)
}

// dialXrayNode 走 xray 成熟内核拨号。Reality 节点若被前置 ALB/CDN 终结 TLS
// （Reality 认证被拒、隧道无响应），自动降级成普通 TLS 出站再试一次；
// 真 Reality 节点认证一次通过，不会进入降级分支。其余协议行为保持不变。
func (agent *proxyAgent) dialXrayNode(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	ep, err := agent.xrayEndpointFor(node)
	if err != nil {
		// 实例构造就失败：Reality 节点换 TLS 副本重试一次。
		if node.Security == "reality" {
			return agent.dialXrayTLSFallback(ctx, node, target)
		}
		return nil, err
	}

	// 非 Reality 节点：保持原有行为，拨号成功即返回。
	if node.Security != "reality" {
		return ep.dial(ctx, target)
	}

	// Reality 节点：先探一次隧道，认证被前置 ALB 拒绝时探测无响应。
	if agent.probeXrayEndpoint(ctx, ep) {
		return ep.dial(ctx, target)
	}

	agent.diagRaw("warning", "proxy.dial", node.Server,
		"Reality 认证被拒（疑似前置 ALB/CDN 终结 TLS），降级普通 TLS 重试："+nodeBrief(node))
	agent.note("[proxy.dial] Reality 降级 TLS：" + nodeBrief(node))
	agent.dropXrayEndpoint(node.ID)
	return agent.dialXrayTLSFallback(ctx, node, target)
}

// xrayDiagnosticSink 把 xray/sing-box 内核的出站握手/传输错误接到诊断文件，
// 避免真机上只看到首包 EOF、拿不到 Reality/VLESS 层的真实原因。
// 注意：内核回调可能发生在持锁构造/拨号路径上，这里只写诊断文件、不碰
// agent.mu，否则回调再抢同一把锁会死锁。内存代理日记由上层 diagRaw 补关键节点。
func (agent *proxyAgent) xrayDiagnosticSink(msg string) {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return
	}
	if agent.engine != nil && agent.engine.downloader != nil {
		agent.engine.downloader.recordDiagnostic(diagnosticEvent{
			Level:   "warning",
			Event:   "proxy.kernel",
			Source:  "proxy",
			Message: Truncate(msg, 4096),
		})
	}
}

// dialThroughNode 按节点类型分流：vless/trojan/ss 走 xray 成熟内核；
// Hysteria2 等 xray 不支持的类型回退自研出站。主拨号与自愈探测共用。
func (agent *proxyAgent) dialThroughNode(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	switch node.Type {
	case "vless", "trojan", "ss", "shadowsocks":
		if singboxCoreEnabled {
			agent.diagRaw("info", "proxy.dial", node.Server, "拨号：sing-box 优先，节点 "+nodeBrief(node))
			if ep, sErr := agent.singboxEndpointFor(node); sErr == nil {
				if conn, dErr := ep.dial(ctx, target); dErr == nil {
					return conn, nil
				} else {
					// 拨号失败：剔除坏实例，下次不再先拿它撞超时。
					agent.dropSingboxEndpoint(node.ID)
					agent.note("sing-box 出站失败，回退 xray：" + Truncate(dErr.Error(), 120))
					agent.diagRaw("warning", "proxy.dial", node.Server, "sing-box 拨号失败，回退 xray："+Truncate(dErr.Error(), 200))
				}
			} else {
				agent.note("sing-box 初始化失败，回退 xray：" + Truncate(sErr.Error(), 120))
				agent.diagRaw("warning", "proxy.dial", node.Server, "sing-box 初始化失败，回退 xray："+Truncate(sErr.Error(), 200))
			}
			// sing-box 构造/拨号失败：回退 xray 出站兜底，不阻断整条链路。
		}
		conn, dErr := agent.dialXrayNode(ctx, node, target)
		if dErr != nil {
			msg := "xray 拨号失败：" + Truncate(dErr.Error(), 200)
			agent.diagRaw("warning", "proxy.dial", node.Server, msg)
			agent.note("[proxy.dial] " + node.Server + " " + msg)
			return nil, dErr
		}
		dialMsg := fmt.Sprintf("xray 拨号返回 conn 非空：local=%v remote=%v",
			conn.LocalAddr(), conn.RemoteAddr())
		agent.diagRaw("info", "proxy.dial", node.Server, dialMsg)
		agent.note("[proxy.dial] " + node.Server + " " + dialMsg)
		return conn, nil
	default:
		conn, err := dialProxyNode(ctx, node, target)
		if err != nil {
			return nil, err
		}
		return &proxyTrafficConn{
			Conn:    conn,
			counter: agent.trafficCounter(node.ID),
			agent:   agent,
			nodeID:  node.ID,
		}, nil
	}
}

func (agent *proxyAgent) dial(target string) (net.Conn, error) {
	host := target
	if parsed, _, splitErr := net.SplitHostPort(target); splitErr == nil {
		host = parsed
	}
	host = strings.ToLower(strings.Trim(host, "[]"))
	if !agent.routeDestination(target) {
		// 规则表态「这一跳不必走隧道」之后，按确定程度分五档：
		// 内网直接连；用户点名直连的直接连；确认过能直连的直连；
		// 国内表里的先直连、不通再回退节点；剩下的陌生域名
		// 这一次先走节点、后台去学，学通了下一轮才直连。
		if proxyPrivateHost(host) {
			return agent.dialDirect(target)
		}
		if agent.forcedDirectRule(host) {
			// 用户自己把域名填进「直连规则」：就该直连，拨不通也认了。
			return agent.dialDirect(target)
		}
		if agent.directKnownGood(host) {
			if conn, directErr := agent.dialDirect(target); directErr == nil {
				return conn, nil
			}
			// 上次学的是「能直连」，现在拨不通了：当场改走节点，
			// 不要让用户在那儿等重试。
			agent.noteDirectResult(host, false)
		} else if agent.directKnownBad(host) {
			// 十分钟内试过、确定直连拿不到数据：直接进隧道。
		} else if proxySuffixMatch(host, proxyDirectSuffixes) {
			// 内置国内直连表：先直连（省掉一整条隧道），拨不通才回退。
			// 表里偶尔有域名被 CDN 调到境外，所以这里必须留回退，
			// 否则一改表就可能把本来能打开的站弄挂。
			if conn, directErr := agent.dialDirect(target); directErr == nil {
				agent.noteDirectResult(host, true)
				return conn, nil
			}
			agent.noteDirectResult(host, false)
		} else if china, known := agent.geoipChinaHost(host); known && china {
			// geoip 已解析出国内 IP（routeDestination 那步查过、命中缓存）：
			// 直接直连，不再把国内陌生域名先绕一趟隧道再学回来。
			if conn, directErr := agent.dialDirect(target); directErr == nil {
				agent.noteDirectResult(host, true)
				return conn, nil
			}
			agent.noteDirectResult(host, false)
		} else {
			// 从没见过的域名。这里以前是「先探一次直连、TCP 通了就当能直连」，
			// 但 TCP 建连成功不代表拿得到数据：被挡的站 SYN 能过去、
			// 紧接着 TLS 握手或首个响应就被切断，探针会把这种站误判成
			// 「可直连」，然后十来分钟里每个请求都往这条死路上撞——
			// 表现出来就是模块转圈、报 read tcp ... i/o timeout。
			// 现在改成：这一次照旧走节点保证能打开，后台悄悄学这条域名
			// 到底能不能真拿到数据，学通了下次再直连。
			agent.learnDirectAsync(target, host)
		}
	}
	if agent.nodeDownNow() {
		// 节点已经判废：这段时间绝不把请求再送去撞一次超时（那会占满
		// 隧道名额，把本来能直连的站也一起拖死）。能直连的照旧直连，
		// 剩下的立刻带着「节点连不上」的明文错误返回。
		if agent.directKnownGood(host) || !agent.directKnownBad(host) {
			quickCtx, quickCancel := context.WithTimeout(context.Background(), proxyNodeDownDirectTimeout)
			conn, directErr := proxyDialNetwork(quickCtx, "tcp4", target)
			quickCancel()
			if directErr == nil {
				agent.recordRoute("direct", host, "")
				return &proxyTrafficConn{Conn: conn, counter: agent.trafficCounter(proxyDirectTrafficKey)}, nil
			}
		}
		return nil, errProxyNodeDown
	}
	agent.mu.Lock()
	candidates, err := agent.candidateNodesLocked()
	agent.mu.Unlock()
	if err != nil {
		return nil, err
	}
	// 只拨用户选中的那一个节点，永远不借备用、永远不改选择。
	// 以前这里会在「选中节点不通」时临时借用备用节点，出口 IP 就在两个
	// 节点之间来回跳，用户看到的是一下快一下卡、还查不出是谁换的。
	// 现在规矩很简单：节点是用户选的，程序不替他做主——不通就报不通。
	candidates = candidates[:1]
	// 几个候选并行拨号，谁先通就用谁：串行一个个试的话，一个请求要等
	// 好几个 8 秒超时，表现出来就是「一直转圈、连不上」。
	type dialResult struct {
		index   int
		node    proxyNode
		conn    net.Conn
		release func()
		err     error
	}
	ctx, cancel := context.WithTimeout(context.Background(), proxyDialTimeout)
	defer cancel()
	results := make(chan dialResult, len(candidates))
	launched := 0
	for index, node := range candidates {
		release := agent.acquireTunnel()
		if release == nil {
			break
		}
		launched++
		go func(index int, node proxyNode, release func()) {
			var conn net.Conn
			var dialErr error
			conn, dialErr = agent.dialThroughNode(ctx, node, target)
			if dialErr != nil {
				release()
				release = nil
				conn = nil
			}
			results <- dialResult{index: index, node: node, conn: conn, release: release, err: dialErr}
		}(index, node, release)
	}
	var lastErr error
	for pending := launched; pending > 0; pending-- {
		result := <-results
		if result.err == nil && result.conn != nil {
			// 赢了：取消其余在途拨号，并把它们的结果收干净，别漏隧道名额。
			cancel()
			go func(left int) {
				for i := 0; i < left; i++ {
					rest := <-results
					if rest.conn != nil {
						_ = rest.conn.Close()
					}
					if rest.release != nil {
						rest.release()
					}
				}
			}(pending - 1)
			agent.noteDialResult(result.node.ID, true)
			agent.note("代理隧道已建立 → " + host + "（" + nodeBrief(result.node) + "）")
			agent.recordRoute("proxy", host, nodeBrief(result.node))
			// 竞速里「另一个节点先通了」不构成换节点的理由：每个请求都这么
			// 判一次，选中节点就会来回漂，连接散到不同出口 IP 上，播放和
			// 下载都更容易被机场限速。只有选中节点确实连续拨不通才换。
			return &proxyReleaseConn{
				Conn: &proxyTrafficConn{
					Conn:    result.conn,
					counter: agent.trafficCounter(result.node.ID),
					agent:   agent,
					nodeID:  result.node.ID,
				},
				release: result.release,
			}, nil
		}
		if result.err != nil {
			lastErr = result.err
			agent.noteDialResult(result.node.ID, false)
		}
	}
	if launched == 0 {
		lastErr = errors.New("代理隧道已排满，稍后重试")
	}
	if lastErr == nil {
		lastErr = errors.New("所有节点都连不上")
	}
	if lastErr != nil && proxyNodeRejected(lastErr) {
		// 节点被 CDN 拒（503/429/WS 握手失败）是瞬时的、只影响这次请求，
		// 不代表节点废了。以前这种也算进去，两次就把节点判废 15 秒，
		// 期间所有境外站只剩 2 秒直连试探，表现出来就是「一下好一下卡」。
		agent.mu.Lock()
		agent.note("节点暂时被拒（" + Truncate(lastErr.Error(), 80) + "），不判废")
		agent.mu.Unlock()
	}
	if lastErr != nil && !proxyNodeRejected(lastErr) {
		agent.mu.Lock()
		agent.nodeFailStreak++
		if agent.nodeFailStreak >= proxyNodeFailStreak {
			agent.nodeFailStreak = 0
			agent.nodeDownUntil = time.Now().Add(proxyNodeDownCooldown)
			agent.note("当前节点连续拨不通，暂停 15 秒；这段时间能直连的站点走直连")
			// 自动优选打开：当前节点判废后补位到另一个最快可用节点。
			agent.autoSelectBestLocked("掉线切换")
			agent.kickNodeProbeLocked()
		}
		agent.mu.Unlock()
		agent.mu.Lock()
		nodeLabel := ""
		if len(candidates) > 0 {
			nodeLabel = nodeBrief(candidates[0])
		}
		agent.note("节点连接失败：" + host + "（" + nodeLabel + "）：" + PublicError(lastErr).Error())
		agent.mu.Unlock()
		if engine := agent.engine; engine != nil && engine.downloader != nil {
			engine.downloader.recordDiagnostic(diagnosticEvent{
				Level: "error",
				Event: "proxy.dial",
				Host:  host,
				Message: fmt.Sprintf("隧道失败：%s｜节点 %s｜%s",
					proxyMeasureReason(lastErr), nodeLabel, PublicError(lastErr).Error()),
			})
		}
		// 节点全不通时退回直连：国内能直连的站照常可用，
		// 不至于开了代理整个 App 都转圈。
		dialer := &net.Dialer{Timeout: 6 * time.Second, KeepAlive: 30 * time.Second}
		if conn, directErr := dialer.Dial("tcp", target); directErr == nil {
			agent.recordRoute("direct", host, "")
			return &proxyTrafficConn{
				Conn:    conn,
				counter: agent.trafficCounter(proxyDirectTrafficKey),
			}, nil
		}
	}
	return nil, lastErr
}

type proxyDirectState struct {
	bad bool
	at  time.Time
	// sticky 表示这是从磁盘读回来的长期结论：不随时间窗过期，
	// 只有真跑一次相反结果才会被覆盖。
	sticky bool
}

// directKnownBad 判断这个域名最近是不是已经试过直连、试不通。
func (agent *proxyAgent) directKnownBad(host string) bool {
	value, ok := agent.directState.Load(host)
	if !ok {
		return false
	}
	entry, _ := value.(proxyDirectState)
	if entry.sticky {
		return entry.bad
	}
	return entry.bad && time.Since(entry.at) < proxyDirectBadWindow
}

// directKnownGood 判断这个域名最近是不是已经确认过「直连真能用」。
func (agent *proxyAgent) directKnownGood(host string) bool {
	value, ok := agent.directState.Load(host)
	if !ok {
		return false
	}
	entry, _ := value.(proxyDirectState)
	if entry.sticky {
		return !entry.bad
	}
	return !entry.bad && time.Since(entry.at) < proxyDirectGoodWindow
}

// dialDirect 建立一条纯直连，并计入直连流量。
func (agent *proxyAgent) dialDirect(target string) (net.Conn, error) {
	// 直连一律走 IPv4。系统解析会把 IPv6 排在前面，被污染的域名
	// 常常解到境外某个大厂的 IPv6 段，于是先撞满一整个超时才轮到
	// IPv4，表现出来就是「有网、但某些站死活打不开」。
	ctx, cancel := context.WithTimeout(context.Background(), proxyDialTimeout)
	defer cancel()
	// 解析复用系统 DNS + DoH 兜底、多 IP 竞速：避免真机 DNS 被污染
	// 解析到坏 IP 后，TCP 连上去却挂死等不到响应头。
	conn, err := proxyDialTCP(ctx, target)
	if err != nil {
		return nil, err
	}
	// 直连也落一条日志：避免日志里只看得到「代理隧道已建立」，
	// 误以为所有请求都在走节点。
	host := target
	if parsed, _, splitErr := net.SplitHostPort(target); splitErr == nil {
		host = parsed
	}
	agent.note("直连 → " + host)
	agent.recordRoute("direct", host, "")
	return &proxyTrafficConn{Conn: conn, counter: agent.trafficCounter(proxyDirectTrafficKey)}, nil
}

// learnDirectAsync 后台学一条陌生域名到底能不能直连。
// 只学不挡路：调用方这一次照旧走节点，学通了下次才直连。
func (agent *proxyAgent) learnDirectAsync(target, host string) {
	if _, busy := agent.directProbing.LoadOrStore(host, struct{}{}); busy {
		return
	}
	go func() {
		defer agent.directProbing.Delete(host)
		// 探针名额满了就跳过本次学习：不阻塞排队、不堆挂起的 goroutine，
		// 这个域名下次访问再补学。
		if !agent.acquireProbeSlot() {
			return
		}
		defer agent.releaseProbeSlot()
		agent.noteDirectResult(host, probeDirectUsable(target, host))
	}()
}

// acquireProbeSlot 非阻塞取一个后台探针名额，拿不到返回 false。
func (agent *proxyAgent) acquireProbeSlot() bool {
	agent.mu.Lock()
	if agent.probeSlots == nil {
		agent.probeSlots = make(chan struct{}, proxyMaxConcurrentProbes)
	}
	slots := agent.probeSlots
	agent.mu.Unlock()
	select {
	case slots <- struct{}{}:
		return true
	default:
		return false
	}
}

func (agent *proxyAgent) releaseProbeSlot() {
	<-agent.probeSlots
}

// probeDirectUsable 判断一条直连「真能拿到数据」，而不是只看 TCP 通没通。
// 被挡的站往往 SYN 能过、握手或首个响应才被切断，所以这里要走到
// TLS 握手 + 读到响应字节才算通。
func probeDirectUsable(target, host string) bool {
	dialer := &net.Dialer{Timeout: proxyDirectProbeTimeout, KeepAlive: 30 * time.Second}
	conn, err := dialer.Dial("tcp", target)
	if err != nil {
		return false
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(proxyDirectProbeDeadline))
	_, portText, _ := net.SplitHostPort(target)
	var useTLS bool
	switch portText {
	case "443", "8443", "2053", "2083", "2087", "2096":
		useTLS = true
	case "80", "8080", "8880", "2052", "2082", "2086", "2095":
		useTLS = false
	default:
		// 其它端口没有通用的「活着」判据，TCP 通了就算通。
		return true
	}
	var raw net.Conn = conn
	if useTLS {
		// #nosec G402 -- 这里只测连通性，不做任何敏感数据交换。
		tlsConn := tls.Client(conn, &tls.Config{
			ServerName:         host,
			InsecureSkipVerify: true,
			NextProtos:         []string{"http/1.1"},
		})
		if err := tlsConn.Handshake(); err != nil {
			return false
		}
		raw = tlsConn
	}
	if _, err := io.WriteString(raw, "HEAD / HTTP/1.1\r\nHost: "+host+"\r\nConnection: close\r\n\r\n"); err != nil {
		return false
	}
	// 拿到 HTTP 状态行即算站点活着：模块站根路径常返回 401/403/404/405/
	// 301/302，不能因为没有可读 body 就误判成「直连不通」，进而长期被塞进隧道。
	reader := bufio.NewReader(raw)
	line, err := reader.ReadString('\n')
	if err != nil {
		return false
	}
	return strings.HasPrefix(line, "HTTP/")
}

// noteDirectResult 记住直连结果。通的也记：下次直接直连不再试探，
// 国内站不用为每个请求付一次往返。
func (agent *proxyAgent) noteDirectResult(host string, ok bool) {
	agent.directState.Store(host, proxyDirectState{bad: !ok, at: time.Now()})
	if host == "" {
		return
	}
	agent.learned.Store(host, ok)
	// 结论攒够一批或距上次落盘超过 30 秒再写盘：
	// 每个请求都写一次磁盘在 iOS 上开销太大，也没必要。
	agent.learnedDirty++
	if agent.learnedDirty < 20 && time.Since(time.Unix(agent.learnedAt.Load(), 0)) < 30*time.Second {
		return
	}
	agent.learnedDirty = 0
	agent.learnedAt.Store(time.Now().Unix())
	go func() {
		agent.mu.Lock()
		defer agent.mu.Unlock()
		if agent.loaded {
			agent.saveLocked()
		}
	}()
}

// forcedDirectRule 判断这个域名是不是用户自己在「直连规则」里点名的。
// 只有这种情况才「直连到底」：拨不通也不回退，因为那是用户的明确选择。
// 内置国内直连表不在此列——那张表只是「优先直连」，仍允许失败后回退，
// 免得 CDN 调度到境外时把本来能打开的站弄挂。
func (agent *proxyAgent) forcedDirectRule(host string) bool {
	agent.mu.Lock()
	mode := agent.settings.Mode
	direct := append([]string(nil), agent.settings.DirectRules...)
	agent.mu.Unlock()
	if mode == "direct" {
		return true
	}
	return proxySuffixMatch(host, direct)
}

// noteDialResult 记录一次拨号结果：通了就记时间（后面 120 秒内不再竞速），
// 失败就累计，连续失败才允许换选中节点。
func (agent *proxyAgent) noteDialResult(id string, ok bool) {
	if id == "" {
		return
	}
	agent.mu.Lock()
	defer agent.mu.Unlock()
	if ok {
		if agent.nodeAlive == nil {
			agent.nodeAlive = map[string]time.Time{}
		}
		agent.nodeAlive[id] = time.Now()
		if agent.dialFails != nil {
			agent.dialFails[id] = 0
		}
		agent.nodeFailStreak = 0
		agent.nodeDownUntil = time.Time{}
		return
	}
	if agent.dialFails == nil {
		agent.dialFails = map[string]int{}
	}
	agent.dialFails[id]++
}

// proxyNodeRejected 判断这次失败是不是「节点本身被 CDN 拒了」。
//
// 机场的 WS/CDN 层会间歇性回 503、429，或者直接断在握手阶段；
// 这不代表节点挂了，换个域名往往就好。把它算进「节点废了」会误伤：
// 两次就把整个节点熔断，接下来所有境外站都被改成直连，越用越卡。
func proxyNodeRejected(err error) bool {
	if err == nil {
		return false
	}
	text := err.Error()
	for _, marker := range []string{"503", "429", "Service Unavailable", "握手失败"} {
		if strings.Contains(text, marker) {
			return true
		}
	}
	return false
}

// noteNodeDead 记一次「只上行、不下行」：连续三次就把这个节点的
// 延迟清掉，让它退出候选队首，别一直卡在死节点上。
func (agent *proxyAgent) noteNodeDead(id string) {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	if agent.nodeFails == nil {
		agent.nodeFails = map[string]int{}
	}
	agent.nodeFails[id]++
	if agent.nodeFails[id] < 3 {
		return
	}
	agent.nodeFails[id] = 0
	name := ""
	for _, node := range agent.settings.Nodes {
		if node.ID == id {
			name = node.displayName()
			break
		}
	}
	// 延迟数字只由用户点「一键测速」刷新：这里只记一条日志，
	// 不清 Delays、不落盘，免得界面上的数字自己变回「未测」。
	agent.note(name + " 连着三次不回数据")
}

// noteNodeAlive 这条隧道有下行，说明节点是通的，把失败计数清零。
func (agent *proxyAgent) noteNodeAlive(id string) {
	agent.mu.Lock()
	if agent.nodeFails != nil && agent.nodeFails[id] != 0 {
		agent.nodeFails[id] = 0
	}
	agent.mu.Unlock()
}

// reportOutboundBlocked 记一次「出站被站点风控」：隧道握手是通的，但应用层被
// 站点 403 / CF 挑战 / 连接重置挡掉。现有判废链路只认拨号失败，识别不到这种
// 情况，于是被风控的节点测速 RTT 正常、被误标可用，不会自动换线。这里单独
// 记账：连续几次就把当前节点延迟清零、退出优选队首，交自动优选换一条出口。
// host 仅用于诊断日志，不参与匹配。
func (agent *proxyAgent) reportOutboundBlocked(host string) {
	agent.mu.Lock()
	if !agent.settings.Enabled || !agent.running || len(agent.settings.Nodes) == 0 ||
		agent.settings.Mode == "direct" {
		agent.mu.Unlock()
		return
	}
	node, err := agent.selectedNodeLocked()
	if err != nil {
		agent.mu.Unlock()
		return
	}
	if agent.blockFails == nil {
		agent.blockFails = map[string]int{}
	}
	agent.blockFails[node.ID]++
	agent.note(fmt.Sprintf("出站被风控（%s）：%s", host, node.displayName()))
	deadID := node.ID
	if agent.blockFails[node.ID] < proxyOutboundBlockFailStreak {
		agent.mu.Unlock()
		return
	}
	agent.blockFails[node.ID] = 0
	if agent.settings.Delays != nil {
		agent.settings.Delays[node.ID] = 0
	}
	agent.note(fmt.Sprintf("节点出站连续被风控，暂停优选：%s", node.displayName()))
	agent.autoSelectBestLocked("出站风控切换")
	agent.saveLocked()
	agent.mu.Unlock()
	// drop 方法自己加锁，必须在解锁后再清旧内核实例缓存。
	agent.dropXrayEndpoint(deadID)
	agent.dropSingboxEndpoint(deadID)
}

// acquireTunnel 占用一个隧道名额，最多等 8 秒；拿不到返回 nil。
// nodeDownNow 判断当前是否处在「节点判废」的冷却窗口里。
func (agent *proxyAgent) nodeDownNow() bool {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	return agent.nodeDownUntil.After(time.Now())
}

// kickNodeProbeLocked 在节点判废期间后台自愈：拨得通就提前解除冷却。
// 只拨固定目标、不写界面上的延迟数字、也不动用户选的节点。
func (agent *proxyAgent) kickNodeProbeLocked() {
	if _, busy := agent.probingNode.LoadOrStore("probe", struct{}{}); busy {
		return
	}
	nodes, err := agent.candidateNodesLocked()
	if err != nil || len(nodes) == 0 {
		agent.probingNode.Delete("probe")
		return
	}
	node := nodes[0]
	go func() {
		defer agent.probingNode.Delete("probe")
		for i := 0; i < 4; i++ {
			time.Sleep(3 * time.Second)
			agent.mu.Lock()
			down := agent.nodeDownUntil.After(time.Now())
			agent.mu.Unlock()
			if !down {
				return
			}
			ctx, cancel := context.WithTimeout(context.Background(), proxyDialTimeout)
			conn, dialErr := agent.dialThroughNode(ctx, node, proxyNodeProbeTarget)
			cancel()
			if dialErr == nil && conn != nil {
				_ = conn.Close()
				agent.mu.Lock()
				agent.nodeDownUntil = time.Time{}
				agent.nodeFailStreak = 0
				agent.note("节点已恢复，继续走节点")
				agent.mu.Unlock()
				return
			}
		}
		agent.mu.Lock()
		agent.note("节点仍未恢复：可以点「一键测速」或换一个节点")
		agent.mu.Unlock()
	}()
}

func (agent *proxyAgent) acquireTunnel() func() {
	agent.mu.Lock()
	if agent.tunnelSlots == nil {
		agent.tunnelSlots = make(chan struct{}, proxyMaxConcurrentTunnels)
	}
	slots := agent.tunnelSlots
	agent.mu.Unlock()
	timer := time.NewTimer(1200 * time.Millisecond)
	defer timer.Stop()
	select {
	case slots <- struct{}{}:
		return func() { <-slots }
	case <-timer.C:
		return nil
	}
}

// proxyReleaseConn 在连接关闭时归还隧道名额。
type proxyReleaseConn struct {
	net.Conn
	once    sync.Once
	release func()
}

func (conn *proxyReleaseConn) Close() error {
	conn.once.Do(conn.release)
	return conn.Conn.Close()
}

// candidateNodesLocked 返回按优先级排好的候选节点：当前选中的排第一，
// 其余已测可用（delay>0）的按延迟从低到高，最多 3 个。
// 排第一的连不上时依次再试，避免一个节点挂了整个 App 没网。
func (agent *proxyAgent) candidateNodesLocked() ([]proxyNode, error) {
	if len(agent.settings.Nodes) == 0 {
		return nil, errors.New("还没有导入节点，请先添加订阅")
	}
	selected, err := agent.selectedNodeLocked()
	if err != nil {
		return nil, err
	}
	candidates := []proxyNode{selected}
	rest := make([]proxyNode, 0, len(agent.settings.Nodes))
	for _, node := range agent.settings.Nodes {
		if node.ID == selected.ID || !node.supported() {
			continue
		}
		// 没测过速、或者被记过一次「不回数据」的节点也要留在候选池里，
		// 只是排在后面。否则一次误判就能把整池节点排除干净，变成全站连不上。
		rest = append(rest, node)
	}
	sort.SliceStable(rest, func(i, j int) bool {
		// 先用不需要 Vision 流控的节点，Vision 的实现万一不稳也还有退路。
		if rest[i].Vision != rest[j].Vision {
			return !rest[i].Vision
		}
		left := agent.settings.Delays[rest[i].ID]
		right := agent.settings.Delays[rest[j].ID]
		if (left > 0) != (right > 0) {
			return left > 0
		}
		if left > 0 && right > 0 && left != right {
			return left < right
		}
		return false
	})
	for _, node := range rest {
		if len(candidates) >= proxyDialRaceWidth {
			break
		}
		candidates = append(candidates, node)
	}
	return candidates, nil
}

// localPortAlive 探测本地代理端口是否真的在接受连接（150ms 超时）。
func (agent *proxyAgent) localPortAlive(port int) bool {
	if port <= 0 {
		return false
	}
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 150*time.Millisecond)
	if conn != nil {
		_ = conn.Close()
	}
	return err == nil
}

// recoverIfDown 回前台/网络恢复后自检：代理本该开着但本地端口已不监听时，
// 重启监听，避免「开关看着开着、端口其实不活」导致请求一直回退直连。
func (agent *proxyAgent) recoverIfDown() proxyAgentStatus {
	agent.mu.Lock()
	enabled := agent.settings.Enabled
	hasNodes := len(agent.settings.Nodes) > 0
	port := agent.activePortLocked()
	agent.mu.Unlock()
	if !enabled || !hasNodes {
		return agent.status()
	}
	if agent.localPortAlive(port) {
		return agent.status()
	}
	agent.note("代理端口无响应，回前台自动重连")
	agent.stop()
	if err := agent.start(); err != nil {
		agent.note("代理重连失败：" + err.Error())
		return agent.status()
	}
	agent.note("代理已恢复监听")
	return agent.status()
}

// activePortLocked 返回此刻真正在监听的端口：运行中用实际绑上的端口，
// 没运行时回落到用户的首选端口。界面显示、探活、订阅拉取都用它，
// 这样首选端口被占而临时让位时，「代理地址」也不会和实际端口错位。
func (agent *proxyAgent) activePortLocked() int {
	if agent.running && agent.port > 0 {
		return agent.port
	}
	if agent.settings.Port >= 1024 && agent.settings.Port <= 65535 {
		return agent.settings.Port
	}
	return proxyAgentDefaultPort
}

func (agent *proxyAgent) status() proxyAgentStatus {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	return agent.statusLocked()
}

func (agent *proxyAgent) statusLocked() proxyAgentStatus {
	status := proxyAgentStatus{
		Running:            agent.running,
		Enabled:            agent.settings.Enabled,
		Testing:            agent.speedTesting,
		Port:               agent.activePortLocked(),
		WebPort:            agent.webPort,
		SubscriptionURL:    agent.settings.SubscriptionURL,
		SubscriptionName:   agent.settings.SubscriptionName,
		Subscriptions:      append([]proxySubscription(nil), agent.settings.Subscriptions...),
		ActiveSubscription: agent.settings.ActiveSubscription,
		UpdatedAt:          agent.settings.UpdatedAt,
		SelectedID:         agent.settings.SelectedID,
		AutoSwitch:         agent.settings.AutoSwitch,
		Summary:            proxyNodeSummary(agent.settings.Nodes),
		Mode:               proxyNormalizeMode(agent.settings.Mode),
		MeasureMethod:      proxyNormalizeMeasureMethod(agent.settings.MeasureMethod),
		MeasureURL:         proxyMeasureURLOrDefault(agent.settings.MeasureURL),
		ProxyLogOn:         agent.proxyLogEnabled(),
		DirectRules:        append([]string(nil), agent.settings.DirectRules...),
		ProxyRules:         append([]string(nil), agent.settings.ProxyRules...),
		Scenes:             append([]proxyScene(nil), agent.settings.Scenes...),
		Error:              agent.lastError,
		Logs:               append([]string(nil), agent.logs...),
	}
	for _, node := range agent.settings.Nodes {
		view := proxyAgentNode{
			ID: node.ID, Name: node.displayName(), Type: node.Type,
			Server: node.Server, Port: node.Port,
			Delay: agent.settings.Delays[node.ID], Unsupported: node.Unsupported,
			Error:    agent.settings.Errors[node.ID],
			Selected: node.ID == agent.settings.SelectedID,
		}
		view.TrafficUp, view.TrafficDown = agent.trafficOfLocked(node.ID)
		view.TrafficAll = view.TrafficUp + view.TrafficDown
		status.ProxyUp += view.TrafficUp
		status.ProxyDown += view.TrafficDown
		view.OK = node.supported() && view.Delay > 0
		if view.Selected {
			status.SelectedName = node.Name
			if status.SelectedName == "" {
				status.SelectedName = node.Server
			}
		}
		status.Nodes = append(status.Nodes, view)
	}
	status.DirectUp, status.DirectDown = agent.trafficOfLocked(proxyDirectTrafficKey)
	if agent.lastRoute.Via != "" {
		route := agent.lastRoute
		status.LastRoute = &route
	}
	if status.Nodes == nil {
		status.Nodes = []proxyAgentNode{}
	}
	return status
}

func (agent *proxyAgent) start() error {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	return agent.startLocked()
}

// listenAgentPort 在 127.0.0.1 上给代理内核找一个监听端口。
//
// 先试用户的首选端口；被占用就往后挪，最多挪 11 格。返回的 port 是真正
// 绑上的端口，调用方只把它记在 agent.port 上，**不写回 settings.Port**：
// 首选端口冲突一次就把用户手填的地址改掉，会让「代理地址」和实际端口错位，
// 而且每次启动都再往后挪一格（31600 → 31602 → …）。
func listenAgentPort(preferred int) (net.Listener, int, error) {
	port := preferred
	var (
		listener net.Listener
		err      error
	)
	for attempt := 0; attempt < 12; attempt++ {
		listener, err = net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
		if err == nil {
			break
		}
		if port == 0 {
			break
		}
		port++
		if port > 65530 {
			port = 0
		}
	}
	if err != nil || listener == nil {
		return nil, 0, err
	}
	if address, ok := listener.Addr().(*net.TCPAddr); ok {
		port = address.Port
	}
	return listener, port, nil
}

func (agent *proxyAgent) startLocked() error {
	if agent.running {
		return nil
	}
	if _, err := agent.selectedNodeLocked(); err != nil {
		return err
	}
	agent.settingsMuPrepareLocked()
	agent.startTrafficFlusherLocked()
	preferred := agent.settings.Port
	if preferred < 1024 || preferred > 65535 {
		preferred = proxyAgentDefaultPort
	}
	listener, port, err := listenAgentPort(preferred)
	if err != nil || listener == nil {
		agent.lastError = fmt.Sprintf("本地端口 %d 不可用，请关闭占用它的程序或换一个端口", preferred)
		return errors.New(agent.lastError)
	}
	agent.listener = listener
	agent.port = port
	agent.running = true
	agent.startedAt = time.Now()
	agent.lastError = ""
	// 只记录本次实际监听端口，绝不回写 settings.Port：用户填多少就是多少，
	// 免得端口冲突一次就把「代理地址」静默改掉、之后每次启动都再往后挪一格。
	agent.settings.Enabled = true
	if agent.settings.Delays == nil {
		agent.settings.Delays = map[string]int{}
		agent.settings.Errors = map[string]string{}
	}
	node, _ := agent.selectedNodeLocked()
	if port != preferred {
		agent.note(fmt.Sprintf("首选端口 %d 被占用，本次改用 %d 监听（设置里的端口保持不变）", preferred, port))
	}
	agent.note(fmt.Sprintf("代理已开启，端口 %d，节点 %s", port, node.displayName()))
	agent.saveLocked()
	go (&proxyLocalServer{agent: agent, listener: listener}).serve()
	agent.startWebViewProxyLocked(port)
	if err := agent.engine.setProxyRoute("manual", fmt.Sprintf("socks5://127.0.0.1:%d", port)); err != nil {
		agent.running = false
		listener.Close()
		agent.settings.Enabled = false
		agent.lastError = err.Error()
		agent.saveLocked()
		return err
	}
	return nil
}

func (agent *proxyAgent) stop() {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	agent.stopLocked()
}

func (agent *proxyAgent) startTrafficFlusherLocked() {
	if agent.trafficStop != nil {
		return
	}
	stop := make(chan struct{})
	agent.trafficStop = stop
	go func() {
		ticker := time.NewTicker(60 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				agent.mu.Lock()
				agent.saveLocked()
				agent.mu.Unlock()
			case <-stop:
				return
			}
		}
	}()
}

func (agent *proxyAgent) stopTrafficFlusherLocked() {
	if agent.trafficStop != nil {
		close(agent.trafficStop)
		agent.trafficStop = nil
	}
}

func (agent *proxyAgent) stopLocked() {
	if agent.listener != nil {
		_ = agent.listener.Close()
		agent.listener = nil
	}
	agent.port = 0
	for _, ep := range agent.xrayByID {
		ep.close()
	}
	agent.xrayByID = nil
	for _, ep := range agent.singboxByID {
		ep.close()
	}
	agent.singboxByID = nil
	agent.running = false
	agent.settings.Enabled = false
	agent.stopWebViewProxyLocked()
	agent.stopTrafficFlusherLocked()
	agent.saveLocked()
	proxyHysteriaReset()
	mode := agent.settings.PreviousMode
	address := agent.settings.PreviousURL
	if mode == "" || mode == "manual" && strings.Contains(address, "127.0.0.1") {
		mode, address = "auto", ""
	}
	_ = agent.engine.setProxyRoute(mode, address)
	agent.note("代理已关闭，连接方式还原")
}

func (agent *proxyAgent) toggle(enabled bool) (proxyAgentStatus, error) {
	if enabled {
		err := agent.start()
		return agent.status(), err
	}
	agent.stop()
	return agent.status(), nil
}

// settingsMuPrepareLocked 在开启代理前记住当前连接方式，关闭时原样还原。
func (agent *proxyAgent) settingsMuPrepareLocked() {
	if agent.running {
		return
	}
	engine := agent.engine
	engine.settingsMu.Lock()
	mode, address := engine.settings.ProxyMode, engine.settings.ProxyURL
	engine.settingsMu.Unlock()
	if mode == "" {
		mode = "auto"
	}
	if mode == "manual" && strings.Contains(address, "127.0.0.1") {
		return
	}
	agent.settings.PreviousMode = mode
	agent.settings.PreviousURL = address
}

func (agent *proxyAgent) importSubscription(address string) (proxyAgentStatus, error) {
	address = strings.TrimSpace(address)
	if address == "" {
		return agent.status(), errors.New("请填写订阅地址或节点链接")
	}
	// 不是 http(s) 就当作手贴的分享链接（vless:// / trojan:// / ss:// / 整段 base64），
	// 本地解析成节点，不需要联网拉订阅。
	if !strings.HasPrefix(strings.ToLower(address), "http://") &&
		!strings.HasPrefix(strings.ToLower(address), "https://") {
		return agent.importManual(address)
	}
	parsed, err := url.Parse(address)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
		return agent.status(), errors.New("订阅地址需要以 http:// 或 https:// 开头")
	}
	agent.mu.Lock()
	if agent.importing {
		agent.mu.Unlock()
		return agent.status(), errors.New("正在导入，请稍后")
	}
	agent.importing = true
	agent.mu.Unlock()
	defer func() {
		agent.mu.Lock()
		agent.importing = false
		agent.mu.Unlock()
	}()
	agent.diagRaw("info", "proxy.sub", parsed.Hostname(), "导入命令已到达内核（地址已接收，准备拉取订阅）")

	// 订阅域名（常是中文域名的 punycode）在 iOS 系统 DNS 上会解析 i/o timeout。
	// 先用现成的「系统 DNS + 国内 DoH 竞速」解析出 IP，拨号直接落到 IP；原域名
	// 仍作为 TLS SNI 和 Host 头，避免 CDN/证书按 IP 拒绝。DoH 端点本身直连 IP、
	// 不依赖系统 DNS，系统解析挂掉时仍能拿到地址。解析失败则回退默认拨号。
	subHost := normalizeIDNHost(parsed.Hostname())
	subPort := parsed.Port()
	// 中文域名先归一化成 punycode 再拼请求地址：Go 的拨号、TLS SNI、Host 头都
	// 要求 ASCII，Safari 会自动做 IDN 转换，App 侧不转就会卡在解析/SNI 阶段。
	reqURL := address
	if subHost != "" && parsed.Host != "" {
		rebuilt := *parsed
		rebuilt.Host = net.JoinHostPort(subHost, subPort)
		reqURL = rebuilt.String()
	}
	subResolveCtx, subResolveCancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer subResolveCancel()

	// 判断代理此刻是否真的可用：已开启、在运行、有节点、不在直连模式、
	// 选中节点有效、本地端口在接受连接。可用时订阅拉取走当前节点的拨号链路，
	// 避免 raw.githubusercontent.com 这类墙外域名在直连下被 DNS 污染成
	// 0.0.0.0 连不上；不可用则回退直连，保证没节点时也能拉国内订阅源。
	agent.mu.Lock()
	proxyActive := agent.settings.Enabled && agent.running &&
		len(agent.settings.Nodes) > 0 && agent.settings.Mode != "direct"
	if proxyActive {
		if _, selErr := agent.selectedNodeLocked(); selErr != nil {
			proxyActive = false
		}
	}
	if proxyActive {
		proxyActive = agent.localPortAlive(agent.activePortLocked())
	}
	agent.mu.Unlock()

	subIP := ""
	if subHost != "" && net.ParseIP(subHost) == nil && !proxyActive {
		// 走节点时不在本地预解析域名，把域名交给远端节点解析，避免被污染的
		// 本地 IP 带进隧道；只有直连拉取才用系统 DNS + DoH 竞速的结果落地。
		if ips := proxyResolveNodeHosts(subResolveCtx, subHost); len(ips) > 0 && isValidUnicastIP(ips[0]) {
			subIP = ips[0]
		}
	}
	switch {
	case proxyActive:
		agent.diag("info", "proxy.sub", subHost, "代理已连接，经节点拉取订阅")
	case subHost == "":
		agent.diag("info", "proxy.sub", "", "开始导入订阅（链接直连拉取）")
	case subIP == "":
		agent.diag("warning", "proxy.sub", subHost, "域名未解析到 IP，回退系统 DNS 拨号")
	default:
		agent.diag("info", "proxy.sub", subHost, "解析到 IP "+subIP)
	}

	subDialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 15 * time.Second}
	var subTransport *http.Transport
	if proxyActive {
		subTransport = &http.Transport{
			DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
				return agent.dial(addr)
			},
			TLSClientConfig:       &tls.Config{MinVersion: tls.VersionTLS12, ServerName: subHost},
			TLSHandshakeTimeout:   10 * time.Second,
			ResponseHeaderTimeout: proxySubHeaderTimeout,
			IdleConnTimeout:       15 * time.Second,
			Proxy:                 nil,
		}
	} else {
		subTransport = &http.Transport{
			DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
				if subIP == "" {
					return subDialer.DialContext(ctx, network, addr)
				}
				if _, port, err := net.SplitHostPort(addr); err == nil {
					addr = net.JoinHostPort(subIP, port)
				} else {
					addr = net.JoinHostPort(subIP, subPort)
				}
				return subDialer.DialContext(ctx, network, addr)
			},
			TLSClientConfig:       &tls.Config{MinVersion: tls.VersionTLS12, ServerName: subHost},
			TLSHandshakeTimeout:   10 * time.Second,
			ResponseHeaderTimeout: proxySubHeaderTimeout,
			IdleConnTimeout:       15 * time.Second,
			Proxy:                 nil,
		}
	}
	client := &http.Client{Transport: subTransport, Timeout: proxySubFetchTimeout}
	// 机场常按 UA 或拉取频次判重：先按小火箭 UA 拉，被 4xx 挡掉再换默认 UA 重试一次。
	// 两次都失败时把实际请求地址和响应开头一起写进提示，便于判断是链接写错还是服务端拒绝。
	fetch := func(ua string) (int, []byte, error) {
		request, err := http.NewRequest(http.MethodGet, reqURL, nil)
		if err != nil {
			return 0, nil, err
		}
		if ua != "" {
			request.Header.Set("User-Agent", ua)
		}
		if subHost != "" {
			request.Host = subHost
		}
		request.Header.Set("Accept", "*/*")
		response, err := client.Do(request)
		if err != nil {
			return 0, nil, err
		}
		defer response.Body.Close()
		body, readErr := io.ReadAll(io.LimitReader(response.Body, proxyAgentMaxBody))
		if readErr != nil {
			return response.StatusCode, nil, readErr
		}
		return response.StatusCode, body, nil
	}
	statusCode, body, err := fetch("Shadowrocket/2.2.30")
	if err != nil {
		reason := proxyMeasureReason(err)
		agent.diag("error", "proxy.sub", subHost, "拉取失败："+reason+"｜"+Truncate(err.Error(), 300))
		agent.mu.Lock()
		agent.lastError = "订阅拉取失败：" + err.Error()
		agent.mu.Unlock()
		return agent.status(), errors.New(agent.status().Error)
	}
	if statusCode >= 400 {
		retryCode, retryBody, retryErr := fetch("")
		if retryErr == nil && retryCode < 400 {
			statusCode, body = retryCode, retryBody
		} else {
			detail := proxyAgentSnippet(body)
			if retryErr != nil {
				detail = retryErr.Error()
			}
			agent.diag("error", "proxy.sub", subHost,
				fmt.Sprintf("订阅返回 HTTP %d｜响应开头：%s", statusCode, Truncate(detail, 200)))
			agent.mu.Lock()
			agent.lastError = fmt.Sprintf("订阅返回 HTTP %d（GET %s，响应开头：%s）", statusCode, address, detail)
			agent.mu.Unlock()
			return agent.status(), errors.New(agent.status().Error)
		}
	}
	subscriptionName := parsed.Host
	nodes, err := parseProxySubscription(string(body))
	if err != nil {
		agent.diag("error", "proxy.sub", subHost, "解析节点列表失败："+Truncate(err.Error(), 200))
		agent.mu.Lock()
		agent.lastError = err.Error()
		agent.mu.Unlock()
		return agent.status(), err
	}
	agent.diag("info", "proxy.sub", subHost, fmt.Sprintf("解析成功，共 %d 个节点", len(nodes)))
	agent.mu.Lock()
	previous := agent.settings.SelectedID
	previousName := ""
	for _, node := range agent.settings.Nodes {
		if node.ID == previous {
			previousName = node.displayName()
			break
		}
	}
	agent.settings.SubscriptionURL = address
	agent.settings.SubscriptionName = subscriptionName
	agent.upsertSubscriptionLocked(address, subscriptionName)
	agent.settings.Nodes = nodes
	if len(nodes) > proxyAgentMaxNodes {
		agent.settings.Nodes = nodes[:proxyAgentMaxNodes]
	}
	agent.settings.UpdatedAt = time.Now().Unix()
	agent.settings.Delays = map[string]int{}
	agent.settings.Errors = map[string]string{}
	keep := ""
	fallback := ""
	visionCount := 0
	plain := ""
	hysteria := ""
	for _, node := range agent.settings.Nodes {
		if !node.supported() {
			continue
		}
		if node.Vision {
			visionCount++
		}
		if fallback == "" {
			fallback = node.ID
		}
		// HY2 用的是官方 hysteria 客户端，实现最完整，优先用它；
		// 其次是普通（非 Vision）节点。
		if node.Type == "hysteria2" && hysteria == "" {
			hysteria = node.ID
		}
		if !node.Vision && plain == "" {
			plain = node.ID
		}
	}
	switch {
	case hysteria != "":
		keep = hysteria
	case plain != "":
		keep = plain
	default:
		keep = fallback
	}
	// 订阅刷新不该动用户挑的节点：只要它还在新列表里就继续用它，
	// 否则每次自动更新订阅都会把「定好的那个」换成系统觉得更好的。
	if previous != "" {
		matched := false
		for _, node := range agent.settings.Nodes {
			if node.ID == previous && node.supported() {
				keep = previous
				matched = true
				break
			}
		}
		// 机场改过名或改过端口，节点 ID 会跟着变；同名节点接着用，
		// 别让一次订阅刷新就把用户定的节点悄悄换掉。
		if !matched && previousName != "" {
			for _, node := range agent.settings.Nodes {
				if node.supported() && node.displayName() == previousName {
					keep = node.ID
					break
				}
			}
		}
	}
	agent.settings.SelectedID = keep
	agent.settings.PinnedID = keep
	// 新节点池确定后，关掉并清掉旧订阅里那些已不在列表的内核实例，
	// 释放连接和内存，也避免下次拨号先撞一次过期实例。
	validIDs := make(map[string]bool, len(agent.settings.Nodes))
	for _, node := range agent.settings.Nodes {
		validIDs[node.ID] = true
	}
	agent.pruneEndpointsLocked(validIDs)
	agent.lastError = ""
	agent.note(fmt.Sprintf("订阅导入成功：%d 个节点（%s）", len(agent.settings.Nodes), proxyNodeSummary(agent.settings.Nodes)))
	if visionCount > 0 {
		agent.note(fmt.Sprintf("其中 %d 个是 Vision（xtls-rprx-vision）节点，已按 Vision 流控封装", visionCount))
	}
	agent.saveLocked()
	if agent.running && keep == "" {
		agent.stopLocked()
	}
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

// importManual 把手贴的分享链接解析成节点列表（覆盖当前列表）。
// proxyAgentSnippet 把响应体前一小段压成单行，写进提示里方便定位问题。
func proxyAgentSnippet(body []byte) string {
	text := strings.TrimSpace(string(body))
	text = strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == '\t' {
			return ' '
		}
		if r < 32 {
			return -1
		}
		return r
	}, text)
	text = strings.Join(strings.Fields(text), " ")
	runes := []rune(text)
	if len(runes) > 120 {
		return string(runes[:120]) + "…"
	}
	if text == "" {
		return "（空）"
	}
	return text
}

func (agent *proxyAgent) importManual(raw string) (proxyAgentStatus, error) {
	agent.mu.Lock()
	if agent.importing {
		agent.mu.Unlock()
		return agent.status(), errors.New("正在导入，请稍后")
	}
	agent.importing = true
	agent.mu.Unlock()
	defer func() {
		agent.mu.Lock()
		agent.importing = false
		agent.mu.Unlock()
	}()
	nodes, err := parseProxySubscription(raw)
	if err != nil {
		agent.mu.Lock()
		agent.lastError = err.Error()
		agent.mu.Unlock()
		return agent.status(), err
	}
	agent.mu.Lock()
	if len(nodes) > proxyAgentMaxNodes {
		nodes = nodes[:proxyAgentMaxNodes]
	}
	agent.settings.Nodes = nodes
	agent.settings.SubscriptionURL = ""
	agent.settings.SubscriptionName = "手动导入"
	agent.settings.UpdatedAt = time.Now().Unix()
	agent.settings.Delays = map[string]int{}
	agent.settings.Errors = map[string]string{}
	previous := agent.settings.SelectedID
	previousName := ""
	for _, node := range agent.settings.Nodes {
		if node.ID == previous {
			previousName = node.displayName()
			break
		}
	}
	keep := ""
	for _, node := range nodes {
		if node.supported() {
			keep = node.ID
			break
		}
	}
	matched := false
	for _, node := range nodes {
		if node.ID == previous && node.supported() {
			keep = previous
			matched = true
			break
		}
	}
	if !matched && previousName != "" {
		for _, node := range nodes {
			if node.supported() && node.displayName() == previousName {
				keep = node.ID
				break
			}
		}
	}
	agent.settings.SelectedID = keep
	agent.settings.PinnedID = keep
	agent.lastError = ""
	agent.note(fmt.Sprintf("手动导入节点：%d 个（%s）", len(nodes), proxyNodeSummary(nodes)))
	agent.saveLocked()
	if agent.running && keep == "" {
		agent.stopLocked()
	}
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

func (agent *proxyAgent) selectNode(id string) (proxyAgentStatus, error) {
	agent.mu.Lock()
	found := false
	for _, node := range agent.settings.Nodes {
		if node.ID != id {
			continue
		}
		if !node.supported() {
			agent.mu.Unlock()
			return agent.status(), errors.New(node.Unsupported)
		}
		found = true
		break
	}
	if !found {
		agent.mu.Unlock()
		return agent.status(), errors.New("节点不存在")
	}
	agent.settings.SelectedID = id
	// 手动点选即锁定：自动优选不覆盖这个节点，直到它也不可用。
	agent.settings.PinnedID = id
	agent.saveLocked()
	agent.note("已切换节点")
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

// nodeByIDLocked 按 ID 取节点，调用方必须持有 agent.mu。
func (agent *proxyAgent) nodeByIDLocked(id string) (proxyNode, bool) {
	for _, node := range agent.settings.Nodes {
		if node.ID == id {
			return node, true
		}
	}
	return proxyNode{}, false
}

// nodeUsableLocked 判断指定节点是否可用（支持且测速延迟>0），调用方持 mu。
func (agent *proxyAgent) nodeUsableLocked(id string) bool {
	node, ok := agent.nodeByIDLocked(id)
	if !ok || !node.supported() {
		return false
	}
	return agent.settings.Delays[id] > 0
}

// autoSelectBestLocked 在自动优选打开时，把主用节点切到最快可用节点；
// 手动锁定的节点仍可用时不覆盖。调用方必须持有 agent.mu。
//
// 只做「补位」不做「追优」：当前节点还能用就不动，避免出口 IP 来回跳；
// 两次切换之间隔冷却期，防止在两个节点之间横跳。
func (agent *proxyAgent) autoSelectBestLocked(reason string) {
	if !agent.settings.AutoSwitch {
		return
	}
	// 锁定节点仍可用：保持不动。
	if pinned := agent.settings.PinnedID; pinned != "" {
		if agent.nodeUsableLocked(pinned) {
			return
		}
		// 锁定节点已不可用：解除锁定，交回自动选择。
		agent.settings.PinnedID = ""
	}
	// 冷却期内不重复切。
	if !agent.lastAutoSwitchAt.IsZero() &&
		time.Since(agent.lastAutoSwitchAt) < proxyAutoSwitchCooldown {
		return
	}
	bestID, bestDelay := "", 0
	for _, node := range agent.settings.Nodes {
		if !node.supported() {
			continue
		}
		delay := agent.settings.Delays[node.ID]
		if delay <= 0 {
			continue
		}
		if bestID == "" || delay < bestDelay {
			bestID, bestDelay = node.ID, delay
		}
	}
	if bestID == "" || bestID == agent.settings.SelectedID {
		return
	}
	agent.settings.SelectedID = bestID
	agent.lastAutoSwitchAt = time.Now()
	if bestNode, ok := agent.nodeByIDLocked(bestID); ok {
		agent.note(fmt.Sprintf("自动优选（%s）→ %s", reason, nodeBrief(bestNode)))
	}
	agent.saveLocked()
}

// resetTraffic 清零全部流量统计（节点 + 直连）。
func (agent *proxyAgent) resetTraffic() proxyAgentStatus {
	agent.mu.Lock()
	agent.settings.Traffic = map[string]proxyTrafficStat{}
	agent.trafficMu.Lock()
	for _, counter := range agent.traffic {
		counter.up.Store(0)
		counter.down.Store(0)
	}
	agent.trafficMu.Unlock()
	agent.note("流量统计已清零")
	agent.saveLocked()
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status
}

func (agent *proxyAgent) speedTest(ids []string) proxyAgentStatus {
	agent.mu.Lock()
	nodes := make([]proxyNode, 0, len(agent.settings.Nodes))
	for _, node := range agent.settings.Nodes {
		if len(ids) > 0 && !proxyContains(ids, node.ID) {
			continue
		}
		if !node.supported() {
			continue
		}
		nodes = append(nodes, node)
	}
	supportedTotal := 0
	for _, node := range agent.settings.Nodes {
		if node.supported() {
			supportedTotal++
		}
	}
	agent.note(fmt.Sprintf("测速开始：本次指定 %d 个，库内 %d 个（可测 %d）", len(ids), len(agent.settings.Nodes), supportedTotal))
	if agent.settings.Delays == nil {
		agent.settings.Delays = map[string]int{}
	}
	if agent.settings.Errors == nil {
		agent.settings.Errors = map[string]string{}
	}
	for _, node := range nodes {
		delete(agent.settings.Delays, node.ID)
		delete(agent.settings.Errors, node.ID)
	}
	measureMethod := proxyNormalizeMeasureMethod(agent.settings.MeasureMethod)
	measureURL := proxyMeasureURLOrDefault(agent.settings.MeasureURL)
	busy := agent.speedTesting
	agent.mu.Unlock()

	if len(nodes) == 0 || busy {
		return agent.status()
	}

	agent.mu.Lock()
	agent.speedTesting = true
	agent.mu.Unlock()

	// 异步跑测速：命令立刻返回，不阻塞原生通道（前端调用有 70s 超时）；
	// 每个节点测完就回写 Delays/Errors，前端轮询 status 渐进看到结果。
	go func() {
		semaphore := make(chan struct{}, proxyAgentSpeedLimit)
		var wait sync.WaitGroup
		var reachable int32
		for _, node := range nodes {
			wait.Add(1)
			go func(node proxyNode) {
				defer wait.Done()
				semaphore <- struct{}{}
				defer func() { <-semaphore }()
				delay, reason := proxyMeasureDelay(agent, node, measureMethod, measureURL)
				agent.mu.Lock()
				agent.settings.Delays[node.ID] = delay
				if delay > 0 {
					atomic.AddInt32(&reachable, 1)
					delete(agent.settings.Errors, node.ID)
				} else if reason != "" {
					agent.settings.Errors[node.ID] = reason
				}
				agent.mu.Unlock()
			}(node)
		}
		wait.Wait()

		agent.mu.Lock()
		agent.speedTesting = false
		agent.note(fmt.Sprintf("测速完成：%d/%d 可用", reachable, len(nodes)))
		if int(reachable) < len(nodes) {
			names := make([]string, 0, 3)
			for _, node := range nodes {
				if agent.settings.Delays[node.ID] > 0 {
					continue
				}
				reason := agent.settings.Errors[node.ID]
				if reason == "" {
					reason = "无响应"
				}
				names = append(names, node.displayName()+"："+reason)
				if len(names) >= 3 {
					break
				}
			}
			if len(names) > 0 {
				agent.note("不可用原因 " + strings.Join(names, "；"))
			}
		}
		// 测速完成后走自动优选补位（受自动优选开关与冷却约束）。
		agent.autoSelectBestLocked("测速优选")
		agent.saveLocked()
		agent.mu.Unlock()
	}()

	return agent.status()
}

func proxyModeLabel(mode string) string {
	switch proxyNormalizeMode(mode) {
	case "global":
		return "代理"
	case "direct":
		return "直连"
	}
	return "配置"
}

func proxyCleanRules(values []string) []string {
	cleaned := make([]string, 0, len(values))
	seen := map[string]bool{}
	for _, value := range values {
		value = strings.ToLower(strings.TrimSpace(value))
		value = strings.TrimPrefix(value, ".")
		if value == "" || len(value) > 128 || seen[value] {
			continue
		}
		seen[value] = true
		cleaned = append(cleaned, value)
		if len(cleaned) >= 200 {
			break
		}
	}
	return cleaned
}

func (agent *proxyAgent) setMode(mode string) (proxyAgentStatus, error) {
	agent.mu.Lock()
	agent.settings.Mode = proxyNormalizeMode(mode)
	agent.saveLocked()
	agent.note("模式切换为「" + proxyModeLabel(agent.settings.Mode) + "」")
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

// setAutoSwitch 开/关节点自动优选。打开时若已有测速结果，立即补位一次；
// 关闭时保留当前选中节点，不自动回退。
func (agent *proxyAgent) setAutoSwitch(on bool) (proxyAgentStatus, error) {
	agent.mu.Lock()
	agent.settings.AutoSwitch = on
	if on {
		// 打开自动优选：清掉手动锁定，按测速结果补位到最快可用节点。
		agent.settings.PinnedID = ""
		agent.autoSelectBestLocked("开启优选")
	}
	agent.saveLocked()
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

// setProxyLogOn 开/关代理内存日志。关闭后不再记录，并清掉已攒的日志；
// 打开时继续在原日志后追加。
func (agent *proxyAgent) setProxyLogOn(on bool) (proxyAgentStatus, error) {
	agent.mu.Lock()
	agent.settings.ProxyLogOn = &on
	if !on {
		agent.logs = nil
	}
	agent.saveLocked()
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

func (agent *proxyAgent) setRules(direct, proxy []string) (proxyAgentStatus, error) {
	agent.mu.Lock()
	agent.settings.DirectRules = proxyCleanRules(direct)
	agent.settings.ProxyRules = proxyCleanRules(proxy)
	agent.saveLocked()
	agent.note(fmt.Sprintf("规则已更新：直连 %d 条，强制代理 %d 条",
		len(agent.settings.DirectRules), len(agent.settings.ProxyRules)))
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

// setMeasure 保存测速方法（tcp/icmp/connect）与 connect 探测地址。
// command 为 measureMethod（只改方法，保留原探测地址）/ measureUrl（只改地址）/
// measure（两者都改）；method、measureURL 传空的对应项保留原值。
func (agent *proxyAgent) setMeasure(command, method, measureURL string) (proxyAgentStatus, error) {
	agent.mu.Lock()
	defer agent.mu.Unlock()
	if strings.TrimSpace(method) != "" {
		agent.settings.MeasureMethod = proxyNormalizeMeasureMethod(method)
	}
	if command == "measureUrl" || command == "measure" {
		agent.settings.MeasureURL = strings.TrimSpace(measureURL)
	}
	agent.saveLocked()
	return agent.statusLocked(), nil
}

func (agent *proxyAgent) saveScene(name string) (proxyAgentStatus, error) {
	name = strings.TrimSpace(name)
	if name == "" {
		return agent.status(), errors.New("给场景起个名字")
	}
	if len([]rune(name)) > 24 {
		return agent.status(), errors.New("场景名太长")
	}
	agent.mu.Lock()
	scene := proxyScene{
		Name:   name,
		Mode:   proxyNormalizeMode(agent.settings.Mode),
		NodeID: agent.settings.SelectedID,
	}
	replaced := false
	for index := range agent.settings.Scenes {
		if agent.settings.Scenes[index].Name == name {
			agent.settings.Scenes[index] = scene
			replaced = true
			break
		}
	}
	if !replaced {
		if len(agent.settings.Scenes) >= 20 {
			agent.mu.Unlock()
			return agent.status(), errors.New("场景最多 20 套")
		}
		agent.settings.Scenes = append(agent.settings.Scenes, scene)
	}
	agent.saveLocked()
	agent.note("已保存场景「" + name + "」")
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

func (agent *proxyAgent) applyScene(name string) (proxyAgentStatus, error) {
	agent.mu.Lock()
	var scene *proxyScene
	for index := range agent.settings.Scenes {
		if agent.settings.Scenes[index].Name == name {
			scene = &agent.settings.Scenes[index]
			break
		}
	}
	if scene == nil {
		agent.mu.Unlock()
		return agent.status(), errors.New("场景不存在")
	}
	agent.settings.Mode = proxyNormalizeMode(scene.Mode)
	if scene.NodeID != "" {
		agent.settings.SelectedID = scene.NodeID
		agent.settings.PinnedID = scene.NodeID
	}
	agent.saveLocked()
	agent.note("已切到场景「" + name + "」")
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

func (agent *proxyAgent) deleteScene(name string) (proxyAgentStatus, error) {
	agent.mu.Lock()
	kept := make([]proxyScene, 0, len(agent.settings.Scenes))
	for _, scene := range agent.settings.Scenes {
		if scene.Name != name {
			kept = append(kept, scene)
		}
	}
	agent.settings.Scenes = kept
	agent.saveLocked()
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

// upsertSubscriptionLocked 追加或更新一条订阅链接，按 URL 去重，上限 20 条。
// 调用方持 mu。
func (agent *proxyAgent) upsertSubscriptionLocked(url, name string) {
	url = strings.TrimSpace(url)
	if url == "" {
		return
	}
	name = strings.TrimSpace(name)
	for i := range agent.settings.Subscriptions {
		if agent.settings.Subscriptions[i].URL == url {
			if name != "" {
				agent.settings.Subscriptions[i].Name = name
			}
			agent.settings.ActiveSubscription = url
			return
		}
	}
	agent.settings.Subscriptions = append(agent.settings.Subscriptions, proxySubscription{URL: url, Name: name})
	if len(agent.settings.Subscriptions) > 20 {
		agent.settings.Subscriptions = agent.settings.Subscriptions[len(agent.settings.Subscriptions)-20:]
	}
	agent.settings.ActiveSubscription = url
}

// removeSubscriptionLocked 移除一条订阅链接；删的是当前激活条时回退到首条。
// 调用方持 mu。
func (agent *proxyAgent) removeSubscriptionLocked(url string) {
	url = strings.TrimSpace(url)
	kept := make([]proxySubscription, 0, len(agent.settings.Subscriptions))
	for _, s := range agent.settings.Subscriptions {
		if s.URL != url {
			kept = append(kept, s)
		}
	}
	agent.settings.Subscriptions = kept
	if agent.settings.ActiveSubscription == url {
		agent.settings.ActiveSubscription = ""
		if len(kept) > 0 {
			agent.settings.ActiveSubscription = kept[0].URL
		}
	}
}

// applySubscription 切换到已保存的订阅链接并重新拉取导入。
func (agent *proxyAgent) applySubscription(url string) (proxyAgentStatus, error) {
	url = strings.TrimSpace(url)
	if url == "" {
		return agent.status(), errors.New("缺少订阅链接")
	}
	agent.mu.Lock()
	found := false
	for _, s := range agent.settings.Subscriptions {
		if s.URL == url {
			found = true
			break
		}
	}
	agent.mu.Unlock()
	if !found {
		return agent.status(), errors.New("订阅链接未保存")
	}
	return agent.importSubscription(url)
}

// deleteSubscription 删除一条已保存的订阅链接（不动当前已导入的节点）。
func (agent *proxyAgent) deleteSubscription(url string) (proxyAgentStatus, error) {
	url = strings.TrimSpace(url)
	if url == "" {
		return agent.status(), errors.New("缺少订阅链接")
	}
	agent.mu.Lock()
	agent.removeSubscriptionLocked(url)
	agent.saveLocked()
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status, nil
}

func (agent *proxyAgent) clear() proxyAgentStatus {
	agent.mu.Lock()
	if agent.running {
		agent.stopLocked()
	}
	agent.settings.Nodes = nil
	agent.settings.SubscriptionURL = ""
	agent.settings.SubscriptionName = ""
	agent.settings.Subscriptions = nil
	agent.settings.ActiveSubscription = ""
	agent.settings.SelectedID = ""
	agent.settings.PinnedID = ""
	agent.settings.Delays = map[string]int{}
	agent.settings.Errors = map[string]string{}
	agent.settings.UpdatedAt = 0
	agent.lastError = ""
	agent.note("已清空节点")
	agent.saveLocked()
	status := agent.statusLocked()
	agent.mu.Unlock()
	return status
}

func proxyContains(values []string, target string) bool {
	for _, value := range values {
		if value == target {
			return true
		}
	}
	return false
}

// proxyMeasureResult 一次测速的结果：Delay>0 表示可用。
type proxyMeasureResult struct {
	Delay  int
	Reason string
}

// 测速方法取值。
const (
	proxyMeasureMethodConnect = "connect"
	proxyMeasureMethodTCP     = "tcp"
	proxyMeasureMethodICMP    = "icmp"
)

// 默认探测站：connect 方式经隧道请求这个地址，只看是否有 HTTP 状态行回来。
const proxyDefaultMeasureURL = "http://cp.cloudflare.com/generate_204"

const proxyMeasureTimeout = 10 * time.Second

// proxyMeasureTarget 只用来生成协议头，不会真的发请求（默认探测站地址）。
const proxyMeasureTarget = "cp.cloudflare.com:80"

func proxyNormalizeMeasureMethod(method string) string {
	switch strings.ToLower(strings.TrimSpace(method)) {
	case proxyMeasureMethodTCP, proxyMeasureMethodICMP:
		return strings.ToLower(strings.TrimSpace(method))
	default:
		return proxyMeasureMethodConnect
	}
}

func proxyMeasureURLOrDefault(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return proxyDefaultMeasureURL
	}
	if !strings.HasPrefix(strings.ToLower(raw), "http://") &&
		!strings.HasPrefix(strings.ToLower(raw), "https://") {
		raw = "http://" + raw
	}
	return raw
}

// probeTarget 解析后的探测目标：addr 给拨号/协议头，path 是 HTTP 路径，hostHead 是 Host 头。
type probeTarget struct {
	addr     string
	path     string
	hostHead string
}

func proxyParseProbeURL(raw string) probeTarget {
	u, err := url.Parse(proxyMeasureURLOrDefault(raw))
	if err != nil || u.Hostname() == "" {
		return probeTarget{addr: proxyMeasureTarget, path: "/generate_204", hostHead: "cp.cloudflare.com"}
	}
	host := u.Hostname()
	port := u.Port()
	if port == "" {
		if strings.EqualFold(u.Scheme, "https") {
			port = "443"
		} else {
			port = "80"
		}
	}
	path := u.EscapedPath()
	if path == "" {
		path = "/"
	}
	if u.RawQuery != "" {
		path += "?" + u.RawQuery
	}
	return probeTarget{addr: net.JoinHostPort(host, port), path: path, hostHead: host}
}

// proxyMeasureDelay 按选定方法测一个节点：
//   - connect（默认）：混合判定，先 TCP 握手 RTT（快、与小火箭可比），再经隧道
//     探测确认能真转发；隧道通显示 TCP RTT，不通置 0 标失败；
//   - tcp：只测节点握手 RTT，不经过代理隧道；
//   - icmp：ping 节点。
//
// method 为归一后的方法，measureURL 为 connect 探测地址（可空）。
func proxyMeasureDelay(agent *proxyAgent, node proxyNode, method, measureURL string) (int, string) {
	switch method {
	case proxyMeasureMethodTCP:
		return proxyMeasureTCP(node)
	case proxyMeasureMethodICMP:
		return proxyMeasureICMP(node)
	default:
		return agent.measureHybrid(node, measureURL)
	}
}

// measureHybrid 混合判定：先量 TCP 握手 RTT 作为显示数字，再走一次隧道探测
// 确认节点能真转发。这样列表延迟数字接近小火箭的握手 RTT，又不会把 Reality
// 握手失败、隧道不通的死节点误标成可用（TCP 层握手通不代表协议隧道能转发）。
// HY2 是 UDP，没有 TCP 握手可量，退回纯隧道探测。
func (agent *proxyAgent) measureHybrid(node proxyNode, measureURL string) (int, string) {
	if node.Type == "hysteria2" {
		return agent.measureConnect(node, measureURL)
	}
	rtt, rttReason := proxyMeasureTCP(node)
	if rtt <= 0 {
		return 0, rttReason
	}
	// 隧道校验：不通就丢弃 RTT，按隧道失败上报原因。
	if _, reason := agent.measureConnect(node, measureURL); reason != "" {
		return 0, reason
	}
	if rtt <= 0 {
		rtt = 1
	}
	return rtt, ""
}

// measureConnect 经隧道对探测站发一次请求，看有没有 HTTP 状态行回来。
// vless/trojan/ss 走与播放完全相同的成熟内核出站（避免手写 Reality 探测误判
// 节点好坏）；hysteria2 走自研 HY2 探测。握手成功不代表节点会转发，这里真发
// 一个 HTTP 请求，只看首行。
func (agent *proxyAgent) measureConnect(node proxyNode, measureURL string) (int, string) {
	if node.Type == "hysteria2" {
		return proxyMeasureHysteria(node, measureURL)
	}
	delay, reason := agent.measureOnceThroughNode(node, measureURL)
	if delay > 0 {
		return delay, ""
	}
	// 被对方 RST 有时只是瞬时风控（机场限并发、防探测），隔一下再量一次。
	if strings.Contains(reason, "重置") {
		time.Sleep(300 * time.Millisecond)
		if retryDelay, retryReason := agent.measureOnceThroughNode(node, measureURL); retryDelay > 0 {
			return retryDelay, ""
		} else if retryReason != "" {
			reason = retryReason
		}
	}
	if reason == "" {
		reason = "无响应"
	}
	return 0, reason
}

// measureOnceThroughNode 走与播放一致的出站（agent.dialThroughNode）建一条临时
// 隧道，对探测站发 GET，读首行 HTTP 状态行。返回毫秒数与失败原因（0 表示不可用）。
// 注意：xray/sing-box 内核返回的连接 SetDeadline 多为空实现（不生效），隧道不通时
// Read 会永久阻塞；这里把整段探测放进内层 goroutine，外层用 time.After 硬超时兜底，
// 超时即返回并释放测速并发槽，避免卡死节点占满槽位、后面节点一直排队。
func (agent *proxyAgent) measureOnceThroughNode(node proxyNode, measureURL string) (int, string) {
	target := proxyParseProbeURL(measureURL)
	type probeResult struct {
		delay  int
		reason string
	}
	ch := make(chan probeResult, 1)
	var connMu sync.Mutex
	var connRef net.Conn
	go func() {
		timing := &proxyProbeTiming{}
		ctx, cancel := context.WithTimeout(context.Background(), proxyMeasureTimeout)
		defer cancel()
		ctx = context.WithValue(ctx, proxyProbeKey{}, timing)
		start := time.Now()
		conn, err := agent.dialThroughNode(ctx, node, target.addr)
		if err != nil {
			ch <- probeResult{0, proxyMeasureReason(err)}
			return
		}
		connMu.Lock()
		connRef = conn
		connMu.Unlock()
		defer conn.Close()
		// 内核连接 SetDeadline 可能是空实现，仅作兜底，真正超时由外层 select 兜底。
		_ = conn.SetDeadline(time.Now().Add(proxyMeasureTimeout))
		if _, err := io.WriteString(conn,
			"GET "+target.path+" HTTP/1.1\r\nHost: "+target.hostHead+"\r\n"+
				"User-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"); err != nil {
			ch <- probeResult{0, "节点不转发（写入失败）"}
			return
		}
		reader := bufio.NewReader(io.LimitReader(conn, 2048))
		line, err := reader.ReadString('\n')
		if err != nil || !strings.HasPrefix(line, "HTTP/") {
			ch <- probeResult{0, "节点不通（隧道无响应）"}
			return
		}
		// 解析状态码：隧道握手成功 ≠ 出站能取到页面。探测站被拒（403/429/5xx）
		// 或返回 CF 挑战页时，节点在真机上同样进不了模块站，必须判不可用，
		// 不能把它当成低延迟可用节点误选为首线。
		status := 0
		if parts := strings.SplitN(strings.TrimSpace(line), " ", 3); len(parts) >= 2 {
			status, _ = strconv.Atoi(parts[1])
		}
		headRest, _ := io.ReadAll(io.LimitReader(reader, 2048))
		page := strings.ToLower(string(headRest))
		switch {
		case status == http.StatusForbidden || status == http.StatusTooManyRequests ||
			status == http.StatusBadGateway || status == http.StatusServiceUnavailable:
			ch <- probeResult{0, fmt.Sprintf("节点出站被风控（HTTP %d）", status)}
			return
		case status == http.StatusUnauthorized:
			ch <- probeResult{0, "节点出站被拒（HTTP 401）"}
			return
		case strings.Contains(page, "_cf_chl_opt") || strings.Contains(page, "just a moment") ||
			strings.Contains(page, "sorry, you have been blocked") || strings.Contains(page, "you are unable to access"):
			ch <- probeResult{0, "节点出站遇 CF 挑战/拒绝"}
			return
		}
		elapsed := int(time.Since(start).Milliseconds())
		if elapsed <= 0 {
			elapsed = 1
		}
		ch <- probeResult{elapsed, ""}
	}()
	select {
	case r := <-ch:
		return r.delay, r.reason
	case <-time.After(proxyMeasureTimeout):
		// 内核 Read 无法被 deadline 打断，超时后主动关闭连接，避免半开连接堆积、
		// 也让悬挂的内层 goroutine 尽快退出。
		connMu.Lock()
		c := connRef
		connMu.Unlock()
		if c != nil {
			_ = c.Close()
		}
		return 0, "节点超时（隧道无响应）"
	}
}

// proxyMeasureTCP 只直连节点服务器测 TCP 握手 RTT，不建协议隧道、不发业务请求。
func proxyMeasureTCP(node proxyNode) (int, string) {
	if node.Port <= 0 {
		return 0, "节点端口无效"
	}
	ctx, cancel := context.WithTimeout(context.Background(), proxyMeasureTimeout)
	defer cancel()
	start := time.Now()
	conn, err := proxyDialNetwork(ctx, "tcp", node.address())
	if err != nil {
		return 0, proxyMeasureReason(err)
	}
	_ = conn.Close()
	elapsed := int(time.Since(start).Milliseconds())
	if elapsed <= 0 {
		elapsed = 1
	}
	return elapsed, ""
}

// proxyMeasureICMP ping 节点服务器。iOS 沙盒通常不给 raw ICMP 权限，
// 拨号/收发失败就如实回原因；能通则返回往返毫秒数。
func proxyMeasureICMP(node proxyNode) (int, string) {
	defer func() { _ = recover() }()
	ips := proxyResolveNodeHosts(context.Background(), node.Server)
	if len(ips) == 0 {
		return 0, "域名解析失败"
	}
	ip := net.ParseIP(ips[0])
	if ip == nil || ip.To4() == nil {
		return 0, "ICMP 仅支持 IPv4"
	}
	conn, err := icmp.ListenPacket("ip4:icmp", "0.0.0.0")
	if err != nil {
		return 0, "ICMP 不可用（沙盒限制）"
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(proxyMeasureTimeout))
	echo := &icmp.Echo{ID: os.Getpid() & 0xffff, Seq: 1, Data: []byte("guoapp-probe")}
	msg := icmp.Message{Type: ipv4.ICMPTypeEcho, Code: 0, Body: echo}
	wb, err := msg.Marshal(nil)
	if err != nil {
		return 0, "ICMP 组包失败"
	}
	start := time.Now()
	if _, err := conn.WriteTo(wb, &net.IPAddr{IP: ip}); err != nil {
		return 0, proxyMeasureReason(err)
	}
	reply := make([]byte, 1500)
	n, _, err := conn.ReadFrom(reply)
	if err != nil {
		return 0, "ICMP 无响应"
	}
	rm, err := icmp.ParseMessage(1, reply[:n])
	if err != nil {
		return 0, "ICMP 回包无效"
	}
	body, ok := rm.Body.(*icmp.Echo)
	if !ok || body.ID != echo.ID {
		return 0, "ICMP 回包不匹配"
	}
	elapsed := int(time.Since(start).Milliseconds())
	if elapsed <= 0 {
		elapsed = 1
	}
	return elapsed, ""
}

// proxyMeasureReason 把底层错误压成一句人话。
func proxyMeasureReason(err error) string {
	text := strings.TrimSpace(err.Error())
	lower := strings.ToLower(text)
	for _, prefix := range []string{"connect error: ", "proxyconnect tcp: ", "dial tcp4 ", "dial tcp6 ", "dial tcp "} {
		text = strings.TrimPrefix(text, prefix)
	}
	switch {
	case strings.Contains(text, "REALITY 认证被节点拒绝"):
		return "节点拒绝 REALITY 认证"
	case strings.Contains(text, "REALITY 认证签名不匹配"):
		return "REALITY 参数已失效"
	case strings.Contains(text, "REALITY 公钥无效"):
		return "REALITY 公钥无效"
	case strings.Contains(text, "Hysteria2 证书指纹不匹配"):
		return "证书指纹不匹配"
	case strings.Contains(lower, "http3: parsing frame failed"):
		return "节点不认 Hysteria2 握手"
	case strings.Contains(lower, "no recent network activity"):
		return "UDP 无响应（HY2）"
	case strings.Contains(lower, " 503"):
		return "节点返回 503（限流）"
	case strings.Contains(text, "WebSocket 握手失败"):
		return "WebSocket 被节点拒绝"
	case strings.Contains(text, "TLS 握手被重置"), strings.Contains(text, "uTLS 握手失败"):
		return "TLS 握手被重置"
	case strings.Contains(text, "REALITY 握手失败"):
		return "REALITY 握手被重置"
	case strings.Contains(lower, "i/o timeout"), strings.Contains(lower, "deadline exceeded"):
		return "连接超时"
	case strings.Contains(lower, "connection refused"):
		return "端口拒绝连接"
	case strings.Contains(lower, "no such host"), strings.Contains(lower, "server misbehaving"):
		return "域名解析失败"
	case strings.Contains(lower, "reset by peer"):
		return "连接被重置"
	case strings.Contains(lower, "eof"):
		return "连接被中断"
	case strings.Contains(text, "Hysteria2"):
		return "Hysteria2 连接失败"
	}
	if runes := []rune(text); len(runes) > 24 {
		text = string(runes[:24]) + "…"
	}
	return text
}

// setProxyRoute 改「连接方式」并落盘；调用方不要持有 settingsMu。
func (engine *nativeEngine) setProxyRoute(mode, address string) error {
	engine.settingsMu.Lock()
	settings := engine.settings
	if settings.ProxyMode == "" {
		settings = defaultResourceSettings()
	}
	settings.ProxyMode, settings.ProxyURL = mode, address
	data, err := json.Marshal(settings)
	if err == nil {
		err = nativeDownloadWrite(filepath.Join(engine.directory, "resource-settings.json"), data)
	}
	if err == nil {
		engine.settings = settings
		engine.applyResourceSettings(settings)
	}
	engine.settingsMu.Unlock()
	if err != nil {
		return errors.New("未能保存代理开关")
	}
	engine.resetNetwork()
	return nil
}

// ---- 本地混合端口（SOCKS5 + HTTP）----

type proxyLocalServer struct {
	agent    *proxyAgent
	listener net.Listener
}

func (server *proxyLocalServer) serve() {
	for {
		conn, err := server.listener.Accept()
		if err != nil {
			return
		}
		go server.handle(conn)
	}
}

func (server *proxyLocalServer) handle(conn net.Conn) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(90 * time.Second))
	reader := bufio.NewReader(conn)
	first, err := reader.Peek(1)
	if err != nil {
		return
	}
	if first[0] == 0x05 {
		server.handleSOCKS5(conn, reader)
		return
	}
	server.handleHTTP(conn, reader)
}

func (server *proxyLocalServer) handleSOCKS5(conn net.Conn, reader *bufio.Reader) {
	header := make([]byte, 2)
	if _, err := io.ReadFull(reader, header); err != nil {
		return
	}
	methods := make([]byte, int(header[1]))
	if _, err := io.ReadFull(reader, methods); err != nil {
		return
	}
	if _, err := conn.Write([]byte{0x05, 0x00}); err != nil {
		return
	}
	request := make([]byte, 4)
	if _, err := io.ReadFull(reader, request); err != nil {
		return
	}
	if request[1] != 0x01 {
		_, _ = conn.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	host, port, err := proxyReadSocksAddr(reader, request[3])
	if err != nil {
		_, _ = conn.Write([]byte{0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	upstream, err := server.agent.dial(net.JoinHostPort(host, strconv.Itoa(port)))
	if err != nil {
		server.agent.mu.Lock()
		server.agent.lastError = err.Error()
		server.agent.mu.Unlock()
		_, _ = conn.Write([]byte{0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	defer upstream.Close()
	if _, err := conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}
	_ = conn.SetDeadline(time.Time{})
	proxyPipe(conn, reader, upstream)
}

func proxyReadSocksAddr(reader *bufio.Reader, atyp byte) (string, int, error) {
	var host string
	switch atyp {
	case 0x01:
		buffer := make([]byte, 4)
		if _, err := io.ReadFull(reader, buffer); err != nil {
			return "", 0, err
		}
		host = net.IP(buffer).String()
	case 0x03:
		length, err := reader.ReadByte()
		if err != nil {
			return "", 0, err
		}
		buffer := make([]byte, int(length))
		if _, err := io.ReadFull(reader, buffer); err != nil {
			return "", 0, err
		}
		host = string(buffer)
	case 0x04:
		buffer := make([]byte, 16)
		if _, err := io.ReadFull(reader, buffer); err != nil {
			return "", 0, err
		}
		host = net.IP(buffer).String()
	default:
		return "", 0, errors.New("地址类型不支持")
	}
	portBytes := make([]byte, 2)
	if _, err := io.ReadFull(reader, portBytes); err != nil {
		return "", 0, err
	}
	port := int(portBytes[0])<<8 | int(portBytes[1])
	return host, port, nil
}

func (server *proxyLocalServer) handleHTTP(conn net.Conn, reader *bufio.Reader) {
	line, err := reader.ReadString('\n')
	if err != nil {
		return
	}
	fields := strings.Fields(line)
	if len(fields) < 3 {
		return
	}
	method, target := fields[0], fields[1]
	headers := make([]string, 0, 16)
	for {
		header, err := reader.ReadString('\n')
		if err != nil {
			return
		}
		trimmed := strings.TrimRight(header, "\r\n")
		if trimmed == "" {
			break
		}
		if strings.HasPrefix(strings.ToLower(trimmed), "proxy-connection:") {
			continue
		}
		headers = append(headers, trimmed)
	}
	if strings.EqualFold(method, "CONNECT") {
		upstream, err := server.agent.dial(target)
		if err != nil {
			_, _ = io.WriteString(conn, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
			return
		}
		defer upstream.Close()
		if _, err := io.WriteString(conn, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
			return
		}
		_ = conn.SetDeadline(time.Time{})
		proxyPipe(conn, reader, upstream)
		return
	}
	parsed, err := url.Parse(target)
	if err != nil || parsed.Host == "" {
		_, _ = io.WriteString(conn, "HTTP/1.1 400 Bad Request\r\n\r\n")
		return
	}
	address := parsed.Host
	if parsed.Port() == "" {
		if parsed.Scheme == "https" {
			address += ":443"
		} else {
			address += ":80"
		}
	}
	upstream, err := server.agent.dial(address)
	if err != nil {
		_, _ = io.WriteString(conn, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
		return
	}
	defer upstream.Close()
	request := method + " " + parsed.RequestURI() + " HTTP/1.1\r\n"
	if !proxyHasHeader(headers, "host") {
		request += "Host: " + parsed.Host + "\r\n"
	}
	request += strings.Join(headers, "\r\n") + "\r\n\r\n"
	if _, err := io.WriteString(upstream, request); err != nil {
		return
	}
	_ = conn.SetDeadline(time.Time{})
	proxyPipe(conn, reader, upstream)
}

func proxyHasHeader(headers []string, name string) bool {
	for _, header := range headers {
		if strings.HasPrefix(strings.ToLower(header), name+":") {
			return true
		}
	}
	return false
}

// proxyCopyBuffer 用 128KB 复用缓冲转发，比 io.Copy 的 32KB 少系统调用，
// 弱网/长流批量搬运更顺；缓冲由 sync.Pool 复用，不会每条连接单独占内存。
var proxyCopyPool = sync.Pool{New: func() any {
	buffer := make([]byte, 128*1024)
	return &buffer
}}

func proxyCopyBuffer(dst io.Writer, src io.Reader) (int64, error) {
	buffer := proxyCopyPool.Get().(*[]byte)
	defer proxyCopyPool.Put(buffer)
	return io.CopyBuffer(dst, src, *buffer)
}

// proxyPipe 双向转发，任一方向结束就收工。
func proxyPipe(client net.Conn, clientReader io.Reader, upstream net.Conn) {
	done := make(chan struct{}, 2)
	go func() {
		_, _ = proxyCopyBuffer(upstream, clientReader)
		if closer, ok := upstream.(interface{ CloseWrite() error }); ok {
			_ = closer.CloseWrite()
		}
		done <- struct{}{}
	}()
	go func() {
		_, _ = proxyCopyBuffer(client, upstream)
		if closer, ok := client.(interface{ CloseWrite() error }); ok {
			_ = closer.CloseWrite()
		}
		done <- struct{}{}
	}()
	select {
	case <-done:
	case <-time.After(10 * time.Minute):
	}
}

// ---- 运行时入口 ----

func (engine *nativeEngine) proxyAgentAction(input nativeInput) (any, error) {
	agent := engine.proxyAgent()
	// 注意：前端命令名是驼峰（applySubscription/deleteSubscription/sceneSave…），
	// 这里必须按原样精确匹配，不能再 ToLower，否则含大写的命令会全部落到
	// default「未知的代理操作」（订阅删除/切换、场景、日志开关等失灵）。
	switch strings.TrimSpace(input.Command) {
	case "", "status":
		return agent.status(), nil
	case "import":
		return agent.importSubscription(input.URL)
	case "refresh":
		agent.mu.Lock()
		address := strings.TrimSpace(agent.settings.ActiveSubscription)
		if address == "" {
			address = strings.TrimSpace(agent.settings.SubscriptionURL)
		}
		agent.mu.Unlock()
		if address == "" {
			return agent.status(), errors.New("还没有订阅地址")
		}
		return agent.importSubscription(address)
	case "applySubscription":
		return agent.applySubscription(input.Source)
	case "deleteSubscription":
		return agent.deleteSubscription(input.Source)
	case "select":
		return agent.selectNode(input.Source)
	case "enable":
		return agent.toggle(true)
	case "disable":
		return agent.toggle(false)
	case "recover":
		return agent.recoverIfDown(), nil
	case "speedtest":
		return agent.speedTest(input.JobIDs), nil
	case "clear":
		return agent.clear(), nil
	case "trafficReset", "trafficreset":
		return agent.resetTraffic(), nil
	case "mode":
		return agent.setMode(input.Source)
	case "autoSwitch", "autoswitch":
		return agent.setAutoSwitch(input.Source == "on" || input.Source == "true" || input.Source == "1")
	case "proxyLogOn", "proxylogon":
		return agent.setProxyLogOn(input.Source == "on" || input.Source == "true" || input.Source == "1")
	case "rules":
		return agent.setRules(input.ProxyDirect, input.ProxyProxy)
	case "measure", "measureMethod", "measureUrl":
		return agent.setMeasure(input.Command, input.Source, input.URL)
	case "sceneSave":
		return agent.saveScene(input.ProxyScene)
	case "sceneApply":
		return agent.applyScene(input.ProxyScene)
	case "sceneDelete":
		return agent.deleteScene(input.ProxyScene)
	}
	return agent.status(), errors.New("未知的代理操作")
}
