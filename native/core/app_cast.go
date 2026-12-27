package core

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/huin/goupnp"
	"github.com/huin/goupnp/httpu"
	"github.com/huin/goupnp/ssdp"
	"golang.org/x/net/html/charset"
)

type castDevice struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	control string
	service string
	// RenderingControl（音量/静音），部分设备没有，缺失时为空。
	renderingControl string
	renderingService string
}

type nativeCast struct {
	mu      sync.Mutex
	devices map[string]castDevice
	device  castDevice
	token   string
	active  bool
	// 上次成功设置的设备音量，GetVolume 不可用时作增减基准；-1 为未知。
	volume int
	// 最近一次推送（SetAVTransportURI/Play）的过程诊断，供发现页回传定位。
	pushInfo string
	// GENA 事件订阅句柄：SUBSCRIBE 拿到的 SID 与回调地址；空表示未订阅。
	eventSID      string
	eventCallback string
}

type castDescriptionDevice struct {
	Name     string `xml:"friendlyName"`
	Services []struct {
		Type    string `xml:"serviceType"`
		Control string `xml:"controlURL"`
	} `xml:"serviceList>service"`
	Devices []castDescriptionDevice `xml:"deviceList>device"`
}

type castDescription struct {
	URLBase string                `xml:"URLBase"`
	Device  castDescriptionDevice `xml:"device"`
}

var castClient = &http.Client{
	Timeout: 6 * time.Second,
	Transport: &http.Transport{
		DialContext:           (&net.Dialer{Timeout: 4 * time.Second, KeepAlive: coreDialKeepAlive}).DialContext,
		ResponseHeaderTimeout: 5 * time.Second,
		IdleConnTimeout:       coreIdleConnTimeout,
	},
}

// castDiscoverDiag 记录一轮 SSDP 发现的各环节计数，用于在 App 弹层回显，
// 区分：本机没取到网卡、组播没发出（本地网络权限/隔离）、设备无应答（DLNA 未开）、
// 应答了但描述解析失败。
type castDiscoverDiag struct {
	LocalIPs     []string `json:"localIps"`
	BindCount    int      `json:"bindCount"`
	Answers      int      `json:"answers"`
	Locations    int      `json:"locations"`
	DescribeOK   int      `json:"describeOk"`
	DescribeFail []string `json:"describeFail"`
	Skipped      []string `json:"skipped"`
	SelfLoop     int      `json:"selfLoop"`
	// 单播网段兜底：组播出站在裁剪栈无法指定组播接口、iOS 多接口下可能
	// no route to host，退化为对本网段逐 IP 单播 M-SEARCH 收集设备描述地址。
	UnicastTried  int `json:"unicastTried"`
	UnicastFound  int `json:"unicastFound"`
	// 最近一次推送过程诊断（控制地址/媒体地址/SOAP 结果）。
	Push string `json:"push"`
}

var castSearchTargets = []string{
	"urn:schemas-upnp-org:service:AVTransport:1",
	"urn:schemas-upnp-org:device:MediaRenderer:1",
	"upnp:rootdevice",
	"ssdp:all",
}

func castSearch(target string) []byte {
	return []byte("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: " + target + "\r\n\r\n")
}

func castLocation(packet []byte) string {
	for line := range strings.Lines(string(packet)) {
		name, value, found := strings.Cut(line, ":")
		if found && strings.EqualFold(strings.TrimSpace(name), "location") {
			value = strings.TrimSpace(value)
			if parsed, err := url.Parse(value); err == nil && parsed.Scheme == "http" && parsed.Host != "" {
				return value
			}
		}
	}
	return ""
}

// castUnicastSearchMessage 构造单播 M-SEARCH 报文，HOST 头填目的设备地址
// （组播报文里 HOST 固定为 239.255.255.250:1900，单播时按规范替换）。
func castUnicastSearchMessage(target, host string) []byte {
	return []byte("M-SEARCH * HTTP/1.1\r\nHOST: " + host + ":1900\r\n" +
		"MAN: \"ssdp:discover\"\r\nMX: 2\r\nST: " + target + "\r\n\r\n")
}

// castUnicastSearch 对本机所在 /24 网段逐 IP 单播发 M-SEARCH，收 SSDP 应答里的
// LOCATION 描述地址。组播在裁剪栈无法指定组播出接口、iOS 多接口下可能
// no route to host，单播到直连网段走 Wi-Fi 口更可靠。返回去重后的描述地址。
func castUnicastSearch(ctx context.Context, lanIPs []string) ([]string, castDiscoverDiag) {
	var diag castDiscoverDiag
	if len(lanIPs) == 0 {
		return nil, diag
	}
	our := net.ParseIP(lanIPs[0]).To4()
	if our == nil {
		return nil, diag
	}
	prefix := fmt.Sprintf("%d.%d.%d", our[0], our[1], our[2])

	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero})
	if err != nil {
		diag.DescribeFail = append(diag.DescribeFail, "单播扫描开UDP失败: "+strings.TrimSpace(err.Error()))
		return nil, diag
	}
	defer conn.Close()

	searchCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	defer cancel()
	_ = conn.SetReadDeadline(time.Now().Add(2500 * time.Millisecond))

	var mu sync.Mutex
	found := map[string]bool{}
	var wg sync.WaitGroup

	go func() {
		buf := make([]byte, 4096)
		for {
			n, _, readErr := conn.ReadFromUDP(buf)
			if readErr != nil {
				return
			}
			if loc := castLocation(buf[:n]); loc != "" {
				mu.Lock()
				if !found[loc] {
					found[loc] = true
				}
				mu.Unlock()
			}
		}
	}()

	for i := 1; i <= 254; i++ {
		addr := fmt.Sprintf("%s.%d", prefix, i)
		if addr == our.String() {
			continue
		}
		diag.UnicastTried++
		wg.Add(1)
		go func(host string) {
			defer wg.Done()
			select {
			case <-searchCtx.Done():
				return
			default:
			}
			dst := &net.UDPAddr{IP: net.ParseIP(host), Port: 1900}
			for _, target := range castSearchTargets {
				_, _ = conn.WriteToUDP(castUnicastSearchMessage(target, host), dst)
			}
		}(addr)
	}
	wg.Wait()

	// 留出少量时间让最后一批应答落库，再统一汇总。
	select {
	case <-searchCtx.Done():
	case <-time.After(400 * time.Millisecond):
	}

	diag.UnicastFound = len(found)
	locations := make([]string, 0, len(found))
	for loc := range found {
		locations = append(locations, loc)
	}
	return locations, diag
}

// castLanIPs 枚举可对外发包的真实局域网 IPv4（跳过 VPN/隧道、环回、未起接口）。
// goupnp 顶层发现会把所有组播口聚合，VPN 隧道口发组播会 no route to host，
// 这里只取 LAN 口，绑给 httpu 客户端出口。
func castLanIPs() []string {
	var ips []string
	ifaces, err := net.Interfaces()
	if err != nil {
		return ips
	}
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 || ifc.Flags&net.FlagPointToPoint != 0 {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok {
				if ip := n.IP.To4(); ip != nil && !ip.IsLoopback() {
					ips = append(ips, ip.String())
				}
			}
		}
	}
	return ips
}

// castLocalNetDiag 枚举本机非 VPN/隧道 IPv4 口并做 UDP 自环自检，
// 填充诊断回显字段（LocalIPs/Skipped/SelfLoop/BindCount），与对端发现无关。
func castLocalNetDiag() castDiscoverDiag {
	d := castDiscoverDiag{}
	type bindTarget struct {
		ip    net.IP
		label string
	}
	var lan, skipped []bindTarget

	if ifaces, err := net.Interfaces(); err == nil {
		for _, ifc := range ifaces {
			if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
				continue
			}
			addrs, _ := ifc.Addrs()
			for _, a := range addrs {
				if n, ok := a.(*net.IPNet); ok {
					ip := n.IP.To4()
					if ip == nil || ip.IsLoopback() {
						continue
					}
					label := fmt.Sprintf("%s=%s", ifc.Name, ip)
					t := bindTarget{ip: ip, label: label}
					if ifc.Flags&net.FlagPointToPoint != 0 {
						skipped = append(skipped, t)
						d.Skipped = append(d.Skipped, fmt.Sprintf("%s(vpn)=%s", ifc.Name, ip))
					} else {
						lan = append(lan, t)
						d.LocalIPs = append(d.LocalIPs, label)
					}
				}
			}
		}
	} else {
		if addresses, err := net.InterfaceAddrs(); err == nil {
			for _, address := range addresses {
				if network, ok := address.(*net.IPNet); ok {
					if ip := network.IP.To4(); ip != nil && !ip.IsLoopback() {
						lan = append(lan, bindTarget{ip: ip, label: ip.String()})
						d.LocalIPs = append(d.LocalIPs, ip.String())
					}
				}
			}
		}
	}
	if len(lan) == 0 && len(skipped) > 0 {
		lan = skipped
		d.Skipped = nil
	}
	d.BindCount = len(lan)

	// 本机 UDP 自环自检：自环=0 说明 socket 收发在本机就不通；自环=1 栈正常，
	// 应答=0 是组播出口/对端（投影 DLNA、网络隔离）问题。
	if selfConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}); err == nil {
		_ = selfConn.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
		if local, ok := selfConn.LocalAddr().(*net.UDPAddr); ok {
			probe := []byte("SELFLOOP")
			if _, werr := selfConn.WriteToUDP(probe, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: local.Port}); werr == nil {
				buf := make([]byte, 64)
				if n, _, rerr := selfConn.ReadFromUDP(buf); rerr == nil && n > 0 {
					d.SelfLoop = 1
				}
			}
		}
		_ = selfConn.Close()
	}
	return d
}

func castSearchLocations(ctx context.Context) ([]string, castDiscoverDiag) {
	d := castLocalNetDiag()
	type bindTarget struct {
		ip    net.IP
		label string
	}
	var lan []bindTarget
	for _, ipStr := range d.LocalIPs {
		if parsed := net.ParseIP(strings.Split(ipStr, "=")[1]); parsed != nil {
			lan = append(lan, bindTarget{ip: parsed, label: ipStr})
		}
	}

	deadline := time.Now().Add(3 * time.Second)
	group := &net.UDPAddr{IP: net.IPv4(239, 255, 255, 250), Port: 1900}
	var mu sync.Mutex
	var wg sync.WaitGroup
	found := map[string]bool{}
	for _, t := range lan {
		conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: t.ip})
		if err != nil {
			continue
		}
		d.BindCount++
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer conn.Close()
			stop := context.AfterFunc(ctx, func() { _ = conn.SetReadDeadline(time.Now()) })
			defer stop()
			_ = conn.SetReadDeadline(deadline)
			burst := func() {
				for _, search := range castSearchTargets {
					_, _ = conn.WriteToUDP(castSearch(search), group)
				}
			}
			burst()
			// 错峰再发一轮：刚唤醒或组播丢包的设备靠第二轮补上。
			time.AfterFunc(900*time.Millisecond, burst)
			buffer := make([]byte, 4096)
			for {
				size, _, err := conn.ReadFromUDP(buffer)
				if err != nil {
					return
				}
				if location := castLocation(buffer[:size]); location != "" {
					mu.Lock()
					d.Answers++
					found[location] = true
					mu.Unlock()
				}
			}
		}()
	}
	wg.Wait()
	locations := make([]string, 0, len(found))
	for location := range found {
		locations = append(locations, location)
	}
	d.Locations = len(locations)
	return locations, d
}

func castFindService(device castDescriptionDevice, kind string) (string, string, bool) {
	for _, service := range device.Services {
		if strings.Contains(service.Type, ":service:"+kind+":") {
			return strings.TrimSpace(service.Type), strings.TrimSpace(service.Control), true
		}
	}
	for _, child := range device.Devices {
		if service, control, found := castFindService(child, kind); found {
			return service, control, true
		}
	}
	return "", "", false
}

func castDescribe(ctx context.Context, location string) (castDevice, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, location, nil)
	if err != nil {
		return castDevice{}, err
	}
	response, err := castClient.Do(request)
	if err != nil {
		return castDevice{}, err
	}
	defer response.Body.Close()
	var description castDescription
	decoder := xml.NewDecoder(io.LimitReader(response.Body, 1<<20))
	decoder.CharsetReader = charset.NewReaderLabel
	if err := decoder.Decode(&description); err != nil {
		return castDevice{}, err
	}
	service, control, found := castFindService(description.Device, "AVTransport")
	if !found {
		return castDevice{}, errors.New("设备不支持视频投屏")
	}
	renderingService, renderingControl, _ := castFindService(description.Device, "RenderingControl")
	base, err := url.Parse(location)
	if err != nil {
		return castDevice{}, err
	}
	if declared, err := url.Parse(strings.TrimSpace(description.URLBase)); err == nil && declared.Host != "" {
		base = declared
	}
	reference, err := url.Parse(control)
	if err != nil {
		return castDevice{}, err
	}
	name := strings.TrimSpace(description.Device.Name)
	if name == "" {
		name = base.Hostname()
	}
	device := castDevice{ID: location, Name: name, control: base.ResolveReference(reference).String(), service: service}
	if renderingControl != "" {
		if renderingReference, err := url.Parse(renderingControl); err == nil {
			device.renderingControl = base.ResolveReference(renderingReference).String()
			device.renderingService = renderingService
		}
	}
	return device, nil
}

// castDeviceFromRoot 从 goupnp 解析出的 UPnP 根设备提取投屏所需的
// AVTransport / RenderingControl 控制地址，填充既有 castDevice。
func castDeviceFromRoot(root *goupnp.RootDevice, loc *url.URL) (castDevice, bool) {
	av := root.Device.FindService("urn:schemas-upnp-org:service:AVTransport:1")
	if len(av) == 0 || !av[0].ControlURL.Ok {
		return castDevice{}, false
	}
	avSvc := av[0]
	name := strings.TrimSpace(root.Device.FriendlyName)
	if name == "" {
		name = loc.Hostname()
	}
	dev := castDevice{
		ID:      loc.String(),
		Name:    name,
		control: avSvc.ControlURL.URL.String(),
		service: avSvc.ServiceType,
	}
	if rc := root.Device.FindService("urn:schemas-upnp-org:service:RenderingControl:1"); len(rc) > 0 && rc[0].ControlURL.Ok {
		dev.renderingControl = rc[0].ControlURL.URL.String()
		dev.renderingService = rc[0].ServiceType
	}
	return dev, true
}

func (engine *nativeEngine) castDiscover(ctx context.Context) ([]castDevice, castDiscoverDiag) {
	diag := castLocalNetDiag()
	lanIPs := castLanIPs()

	searchCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()

	// 组播：goupnp 客户端绑全网 :0，让内核按组播路由选出接口。裁剪栈导出不了
	// SetMulticastInterface，绑单播 IP 在 iOS 多接口下反而可能 no route to host。
	var multicastLocs []*url.URL
	var clients []httpu.ClientInterfaceCtx
	var closers []func()
	if len(lanIPs) > 0 {
		c, err := httpu.NewHTTPUClient()
		if err == nil {
			clients = append(clients, c)
			closers = append(closers, func() { _ = c.Close() })
		}
	}
	defer func() {
		for _, closeFn := range closers {
			closeFn()
		}
	}()

	if len(clients) == 0 {
		diag.DescribeFail = append(diag.DescribeFail, "未取到可用局域网网卡（已跳过 VPN/隧道口）")
	} else {
		client := httpu.NewMultiClientCtx(clients)
		res, err := ssdp.RawSearch(searchCtx, client, "ssdp:all", 3)
		if err != nil && len(res) == 0 {
			reason := strings.TrimSpace(err.Error())
			if len(reason) > 120 {
				reason = reason[:120]
			}
			diag.DescribeFail = append(diag.DescribeFail, "发现失败: "+reason)
		}
		for _, resp := range res {
			if loc, locErr := resp.Location(); locErr == nil && loc != nil {
				multicastLocs = append(multicastLocs, loc)
			}
		}
	}

	// 单播网段兜底：组播出站受限时，对本网段逐 IP 单播 M-SEARCH 收集描述地址。
	uniLocs, uniDiag := castUnicastSearch(searchCtx, lanIPs)
	diag.UnicastTried = uniDiag.UnicastTried
	diag.UnicastFound = uniDiag.UnicastFound
	allLocs := make([]*url.URL, 0, len(multicastLocs)+len(uniLocs))
	allLocs = append(allLocs, multicastLocs...)
	for _, raw := range uniLocs {
		if loc, err := url.Parse(raw); err == nil && loc != nil && loc.Scheme == "http" {
			allLocs = append(allLocs, loc)
		}
	}

	known := map[string]castDevice{}
	items := []castDevice{}
	seenControls := map[string]bool{}
	for _, loc := range allLocs {
		diag.Answers++
		root, err := goupnp.DeviceByURLCtx(searchCtx, loc)
		if err != nil || root == nil {
			reason := "描述解析失败"
			if err != nil {
				reason = strings.TrimSpace(err.Error())
			}
			if len(reason) > 120 {
				reason = reason[:120]
			}
			diag.DescribeFail = append(diag.DescribeFail, loc.String()+" → "+reason)
			continue
		}
		device, ok := castDeviceFromRoot(root, loc)
		if !ok {
			continue
		}
		// 同一设备会以多个描述地址应答 ssdp:all，按控制地址去重。
		if device.ID == "" || seenControls[device.control] {
			continue
		}
		seenControls[device.control] = true
		known[device.ID] = device
		items = append(items, device)
		diag.DescribeOK++
	}
	diag.Locations = len(items)
	sort.Slice(items, func(i, j int) bool { return items[i].Name < items[j].Name })
	if len(diag.DescribeFail) > 3 {
		diag.DescribeFail = diag.DescribeFail[:3]
	}
	engine.cast.mu.Lock()
	if engine.cast.active {
		known[engine.cast.device.ID] = engine.cast.device
	}
	engine.cast.devices = known
	diag.Push = engine.cast.pushInfo
	engine.cast.mu.Unlock()
	if st, err := engine.streamServer(); err == nil && st != nil {
		if h, last := st.lanFeedStats(); h > 0 || last != "" {
			diag.Push += fmt.Sprintf(" | LAN入站=%d 最后=%s", h, last)
		}
	}
	return items, diag
}

func castEscape(value string) string {
	var buffer bytes.Buffer
	_ = xml.EscapeText(&buffer, []byte(value))
	return buffer.String()
}

func castInvoke(ctx context.Context, device castDevice, action string, arguments ...string) (map[string]string, error) {
	return castInvokeService(ctx, device, device.control, device.service, action, arguments...)
}

func castInvokeService(ctx context.Context, device castDevice, control, service, action string, arguments ...string) (map[string]string, error) {
	var body strings.Builder
	body.WriteString(`<?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>`)
	fmt.Fprintf(&body, `<u:%s xmlns:u="%s"><InstanceID>0</InstanceID>`, action, castEscape(service))
	for index := 0; index+1 < len(arguments); index += 2 {
		fmt.Fprintf(&body, "<%s>%s</%s>", arguments[index], castEscape(arguments[index+1]), arguments[index])
	}
	fmt.Fprintf(&body, `</u:%s></s:Body></s:Envelope>`, action)
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, control, strings.NewReader(body.String()))
	if err != nil {
		return nil, err
	}
	request.Header.Set("Content-Type", `text/xml; charset="utf-8"`)
	request.Header["SOAPACTION"] = []string{`"` + service + "#" + action + `"`}
	response, err := castClient.Do(request)
	if err != nil {
		return nil, fmt.Errorf("连接不上投屏设备「%s」：%w", device.Name, err)
	}
	defer response.Body.Close()
	values := map[string]string{}
	decoder := xml.NewDecoder(io.LimitReader(response.Body, 1<<20))
	name := ""
	for {
		token, err := decoder.Token()
		if err != nil {
			break
		}
		switch element := token.(type) {
		case xml.StartElement:
			name = element.Name.Local
		case xml.CharData:
			if text := strings.TrimSpace(string(element)); text != "" && name != "" {
				values[name] += text
			}
		case xml.EndElement:
			name = ""
		}
	}
	if response.StatusCode != http.StatusOK {
		detail := "HTTP " + strconv.Itoa(response.StatusCode)
		if code := values["errorCode"]; code != "" {
			detail = "错误码 " + code + " " + values["errorDescription"]
		}
		return nil, fmt.Errorf("投屏设备「%s」拒绝了 %s 操作（%s）", device.Name, action, strings.TrimSpace(detail))
	}
	return values, nil
}

func castClock(milliseconds int64) string {
	seconds := max(0, milliseconds) / 1000
	return fmt.Sprintf("%d:%02d:%02d", seconds/3600, seconds/60%60, seconds%60)
}

func castMilliseconds(clock string) int64 {
	parts := strings.Split(strings.TrimSpace(clock), ":")
	if len(parts) != 3 {
		return 0
	}
	hours, hourErr := strconv.Atoi(parts[0])
	minutes, minuteErr := strconv.Atoi(parts[1])
	seconds, secondErr := strconv.ParseFloat(parts[2], 64)
	if hourErr != nil || minuteErr != nil || secondErr != nil {
		return 0
	}
	return int64(hours)*3600000 + int64(minutes)*60000 + int64(seconds*1000)
}

func castState(transport string) string {
	switch transport {
	case "PLAYING":
		return "playing"
	case "PAUSED_PLAYBACK":
		return "paused"
	case "TRANSITIONING":
		return "loading"
	default:
		return "stopped"
	}
}

func (engine *nativeEngine) castStatus(ctx context.Context, device castDevice) (map[string]any, error) {
	transport, err := castInvoke(ctx, device, "GetTransportInfo")
	if err != nil {
		return nil, err
	}
	// 个别设备在停止/切换瞬间拒绝 GetPositionInfo（701），此时只报
	// 播放状态、进度归零，不要让整次轮询失败触发重连提示。
	position, _ := castInvoke(ctx, device, "GetPositionInfo")
	engine.cast.mu.Lock()
	push := engine.cast.pushInfo
	engine.cast.mu.Unlock()
	// 实时回读中转喂流入站计数（不靠起播后一次性追加），避免轮询时看不到。
	if st, err := engine.streamServer(); err == nil && st != nil {
		if h, last := st.lanFeedStats(); h > 0 || last != "" {
			push += fmt.Sprintf(" | LAN入站=%d 最后=%s", h, last)
		}
		if event := st.castEventSnapshot(); event != "" {
			push += " | 事件=" + event
		}
	}
	return map[string]any{
		"state":      castState(transport["CurrentTransportState"]),
		"positionMs": castMilliseconds(position["RelTime"]),
		"durationMs": castMilliseconds(position["TrackDuration"]),
		"push":       push,
	}, nil
}

// castMetadata 生成 DIDL-Lite。带上封面、时长与 DLNA protocolInfo
// 标志：不少电视没有 albumArtURI 就显示黑屏占位，没有 DLNA.ORG_OP
// 就禁用拖动进度。字幕暂无来源（Go 侧解析出的媒体不带字幕轨），
// 不在此伪造 sec:CaptionInfoEx。
func castMetadata(title, address, contentType, cover string, duration time.Duration) string {
	var metadata strings.Builder
	metadata.WriteString(`<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:dlna="urn:schemas-dlna-org:metadata-1-0/"><item id="0" parentID="-1" restricted="1"><dc:title>`)
	metadata.WriteString(castEscape(title))
	metadata.WriteString(`</dc:title><upnp:class>object.item.videoItem</upnp:class>`)
	if parsed, err := url.Parse(strings.TrimSpace(cover)); err == nil &&
		(parsed.Scheme == "http" || parsed.Scheme == "https") && parsed.Host != "" {
		metadata.WriteString(`<upnp:albumArtURI dlna:profileID="JPEG_TN">` + castEscape(cover) + `</upnp:albumArtURI>`)
	}
	metadata.WriteString(`<res protocolInfo="http-get:*:` + contentType +
		`:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"`)
	if duration > 0 {
		metadata.WriteString(` duration="` + castClock(duration.Milliseconds()) + `"`)
	}
	metadata.WriteString(`>` + castEscape(address) + `</res></item></DIDL-Lite>`)
	return metadata.String()
}

// castDirectURL 判断该媒体能否直推给投影仪：投影仪自己直连片源，不经手机
// 中转。满足明文无密钥、非待嗅探网页、无防盗签头、公网 http/https；代理开启
// 时只放行国内域名。不可直推返回 ""，走本机中转喂流。
func (engine *nativeEngine) castDirectURL(media *ProviderMedia, proxyOn bool) string {
	if media == nil || media.Parse {
		return ""
	}
	if len(media.CENCKey) > 0 || len(media.HLSKey) > 0 {
		return ""
	}
	if !IsProviderHTTPMediaURL(media.URL) {
		return ""
	}
	parsed, err := url.Parse(media.URL)
	if err != nil {
		return ""
	}
	host := strings.ToLower(parsed.Hostname())
	if host == "" || host == "localhost" || host == "127.0.0.1" || host == "::1" {
		return ""
	}
	if media.Referer != "" {
		return ""
	}
	if c := media.Credentials; c != nil {
		if c.Cookie != "" || c.Origin != "" || c.Referer != "" ||
			c.UserAgent != "" || len(c.Headers) > 0 {
			return ""
		}
	}
	if proxyOn {
		if china, known := lookupChinaHost(host); !known || !china {
			return ""
		}
	}
	return media.URL
}

func (engine *nativeEngine) castPlay(ctx context.Context, input nativeInput) (any, error) {
	engine.cast.mu.Lock()
	device, known := engine.cast.devices[input.Device]
	previous, previousToken, wasActive := engine.cast.device, engine.cast.token, engine.cast.active
	engine.cast.mu.Unlock()
	if !known {
		return nil, errors.New("投屏设备已失效，请重新搜索")
	}
	if _, _, valid := SplitProviderDramaID(input.Drama.ID); !valid {
		return nil, errors.New("剧集信息无效")
	}
	task := Task{DramaID: input.Drama.ID, DramaTitle: input.Drama.Title, Chapter: input.Chapter, Index: input.Index}
	resolved, err := engine.downloader.resolveProviderMedia(ctx, task)
	if err != nil {
		return nil, err
	}
	var media *ProviderMedia
	for _, option := range nativePlaybackChoices(resolved, input.Quality).media {
		if IsProviderHTTPMediaURL(option.URL) {
			media = &option
			break
		}
	}
	if media == nil {
		return nil, errors.New("站源未返回有效的播放地址")
	}
	// 代理开启且本地端口在监听时，境外片需经节点才能取到，投影仪直连不通，
	// 这类片走手机中转；代理关闭、或明文国内直链才允许直推给投影仪。
	proxyOn := false
	if st := engine.proxyAgent().status(); st.Enabled && st.Running && st.Port > 0 {
		proxyOn = true
	}
	direct := engine.castDirectURL(media, proxyOn)

	stream, err := engine.streamServer()
	if err != nil {
		return nil, err
	}
	var token string
	address := direct
	contentType := "video/mp4"
	streamMode := "直推"
	if direct == "" {
		// 中转：本机起明文会话喂给投影仪。
		streamMode = "本机中转"
		control, err := url.Parse(device.control)
		if err != nil {
			return nil, err
		}
		origin, err := stream.lanOrigin(control.Host)
		if err != nil {
			return nil, err
		}
		local, tok := stream.nativeOpen(SourceFromDramaID(input.Drama.ID), *media)
		token = tok
		localURL, err := url.Parse(local)
		if err != nil {
			stream.nativeRelease(token)
			return nil, err
		}
		if len(media.CENCKey) > 0 {
			if err := stream.nativeDecrypt(ctx, token, *media); err != nil {
				stream.nativeRelease(token)
				return nil, err
			}
		}
		address = origin + localURL.EscapedPath()
		stream.lanMu.Lock()
		stream.lanHits = 0
		stream.lanLast = ""
		stream.lanCountPlaylist = 0
		stream.lanCountSegment = 0
		stream.lanCountKey = 0
		stream.lanMu.Unlock()
		if strings.HasSuffix(local, ".m3u8") {
			contentType = "application/vnd.apple.mpegurl"
		}
	} else if strings.HasSuffix(direct, ".m3u8") {
		contentType = "application/vnd.apple.mpegurl"
	}
	engine.cast.mu.Lock()
	engine.cast.pushInfo = fmt.Sprintf("build=lanhit2 控制地址=%s 模式=%s 媒体=%s 类型=%s", device.control, streamMode, address, contentType)
	engine.cast.mu.Unlock()
	if wasActive {
		_, _ = castInvoke(ctx, previous, "Stop")
		stream.nativeRelease(previousToken)
	}
	engine.cast.mu.Lock()
	engine.cast.device, engine.cast.token, engine.cast.active = device, token, true
	engine.cast.volume = -1
	engine.cast.mu.Unlock()
	title := strings.TrimSpace(input.Drama.Title + " 第 " + strconv.Itoa(input.Index) + " 集")
	metadata := castMetadata(title, address, contentType, input.Drama.Cover, media.Duration)
	if _, err := castInvoke(ctx, device, "SetAVTransportURI", "CurrentURI", address, "CurrentURIMetaData", metadata); err != nil {
		// 设备还停在上一条媒体的异常状态时先 Stop 再重试一次。
		_, _ = castInvoke(ctx, device, "Stop")
		if _, err := castInvoke(ctx, device, "SetAVTransportURI", "CurrentURI", address, "CurrentURIMetaData", metadata); err != nil {
			engine.cast.mu.Lock()
			engine.cast.pushInfo += " | SetAVTransportURI 失败: " + strings.TrimSpace(err.Error())
			engine.cast.mu.Unlock()
			engine.castRelease()
			return nil, err
		}
	}
	if _, err := castInvoke(ctx, device, "Play", "Speed", "1"); err != nil {
		select {
		case <-ctx.Done():
			engine.castRelease()
			return nil, err
		case <-time.After(600 * time.Millisecond):
		}
		if _, err := castInvoke(ctx, device, "Play", "Speed", "1"); err != nil {
			engine.cast.mu.Lock()
			engine.cast.pushInfo += " | Play 失败: " + strings.TrimSpace(err.Error())
			engine.cast.mu.Unlock()
			engine.castRelease()
			return nil, err
		}
	}
	engine.cast.mu.Lock()
	engine.cast.pushInfo += " | Play 已下发"
	engine.cast.mu.Unlock()
	if stream != nil {
		engine.castSubscribe(ctx, device, stream)
	}
	if input.StartMS > 0 {
		engine.castResume(ctx, device, input.StartMS)
	}
	return map[string]string{"name": device.Name}, nil
}

// castSubscribe 向渲染器 AVTransport 服务发起 GENA 事件订阅，回调地址指向本机
// 局域网喂流服务。订阅结果（SID / 失败原因）写进 pushInfo 供真机观测设备是否
// 支持事件上报。订阅是观测手段：第二阶段再据事件内容闭合遥控器切集。
func (engine *nativeEngine) castSubscribe(ctx context.Context, device castDevice, stream *nativeStreamServer) {
	origin, err := stream.lanOrigin(device.control)
	if err != nil {
		engine.cast.mu.Lock()
		engine.cast.pushInfo += " | 事件订阅失败: " + strings.TrimSpace(err.Error())
		engine.cast.mu.Unlock()
		return
	}
	callback := origin + "/cast/event"
	request, err := http.NewRequest("SUBSCRIBE", device.control, nil)
	if err != nil {
		engine.cast.mu.Lock()
		engine.cast.pushInfo += " | 事件订阅请求构造失败"
		engine.cast.mu.Unlock()
		return
	}
	request.Header.Set("CALLBACK", "<"+callback+">")
	request.Header.Set("NT", "upnp:event")
	request.Header.Set("TIMEOUT", "Seconds=1800")
	response, err := castClient.Do(request)
	if err != nil {
		engine.cast.mu.Lock()
		engine.cast.pushInfo += " | 事件订阅连接失败: " + strings.TrimSpace(err.Error())
		engine.cast.mu.Unlock()
		return
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		engine.cast.mu.Lock()
		engine.cast.pushInfo += fmt.Sprintf(" | 事件订阅被拒: HTTP %d", response.StatusCode)
		engine.cast.mu.Unlock()
		return
	}
	sid := strings.TrimSpace(response.Header.Get("SID"))
	engine.cast.mu.Lock()
	engine.cast.eventSID = sid
	engine.cast.eventCallback = callback
	engine.cast.mu.Unlock()
}

func (engine *nativeEngine) castResume(ctx context.Context, device castDevice, startMS int64) {
	seeks := 0
	started := false
	for range 30 {
		transport, err := castInvoke(ctx, device, "GetTransportInfo")
		if err != nil {
			return
		}
		switch transport["CurrentTransportState"] {
		case "TRANSITIONING":
			started = true
		case "PLAYING", "PAUSED_PLAYBACK":
			started = true
			// 刚起播时 Seek 常被拒（701/710），隔一轮再试，最多三次。
			if _, err := castInvoke(ctx, device, "Seek", "Unit", "REL_TIME", "Target", castClock(startMS)); err == nil {
				return
			}
			seeks++
			if seeks >= 3 {
				return
			}
		case "STOPPED", "NO_MEDIA_PRESENT":
			// 起播前短暂 STOPPED 是正常的；已经转过 TRANSITIONING
			// 又停下说明设备没播起来，别再空等。
			if started {
				return
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(500 * time.Millisecond):
		}
	}
}

func (engine *nativeEngine) castRelease() {
	engine.cast.mu.Lock()
	token := engine.cast.token
	engine.cast.token, engine.cast.active = "", false
	engine.cast.eventSID, engine.cast.eventCallback = "", ""
	engine.cast.mu.Unlock()
	engine.mu.Lock()
	stream := engine.stream
	engine.mu.Unlock()
	if stream != nil {
		stream.nativeRelease(token)
		stream.lanClose()
	}
}

// castVolumeStep 通过 RenderingControl 增减电视音量。桥接层没有
// 回传音量值的通道，所以只做相对增减；GetVolume 不可用时以上次
// 成功设置的值（未知则 50）为基准。
func (engine *nativeEngine) castVolumeStep(ctx context.Context, device castDevice, delta int) error {
	if device.renderingControl == "" {
		return errors.New("这台设备不支持远程调音量")
	}
	current := -1
	if values, err := castInvokeService(ctx, device, device.renderingControl, device.renderingService, "GetVolume", "Channel", "Master"); err == nil {
		current, _ = strconv.Atoi(strings.TrimSpace(values["CurrentVolume"]))
		if values["CurrentVolume"] == "" {
			current = -1
		}
	}
	if current < 0 {
		engine.cast.mu.Lock()
		current = engine.cast.volume
		engine.cast.mu.Unlock()
	}
	if current < 0 {
		current = 50
	}
	next := min(100, max(0, current+delta))
	if _, err := castInvokeService(ctx, device, device.renderingControl, device.renderingService, "SetVolume", "Channel", "Master", "DesiredVolume", strconv.Itoa(next)); err != nil {
		return err
	}
	engine.cast.mu.Lock()
	engine.cast.volume = next
	engine.cast.mu.Unlock()
	return nil
}

func (engine *nativeEngine) nativeCast(ctx context.Context, input nativeInput) (any, error) {
	if input.Command == "discover" {
		items, diag := engine.castDiscover(ctx)
		return map[string]any{"items": items, "diag": diag}, nil
	}
	if input.Command == "play" {
		return engine.castPlay(ctx, input)
	}
	engine.cast.mu.Lock()
	device, active := engine.cast.device, engine.cast.active
	engine.cast.mu.Unlock()
	if !active {
		if input.Command == "stop" {
			return true, nil
		}
		return nil, errors.New("当前没有正在进行的投屏")
	}
	switch input.Command {
	case "status":
		return engine.castStatus(ctx, device)
	case "pause":
		_, err := castInvoke(ctx, device, "Pause")
		if err != nil {
			// 切换/缓冲瞬间 Pause 常被拒（701），稍等重试一次。
			select {
			case <-ctx.Done():
			case <-time.After(600 * time.Millisecond):
				_, err = castInvoke(ctx, device, "Pause")
			}
		}
		return true, err
	case "resume":
		_, err := castInvoke(ctx, device, "Play", "Speed", "1")
		if err != nil {
			select {
			case <-ctx.Done():
			case <-time.After(600 * time.Millisecond):
				_, err = castInvoke(ctx, device, "Play", "Speed", "1")
			}
		}
		return true, err
	case "volumeUp":
		return true, engine.castVolumeStep(ctx, device, 5)
	case "volumeDown":
		return true, engine.castVolumeStep(ctx, device, -5)
	case "seek":
		_, err := castInvoke(ctx, device, "Seek", "Unit", "REL_TIME", "Target", castClock(input.StartMS))
		return true, err
	case "stop":
		_, err := castInvoke(ctx, device, "Stop")
		engine.castRelease()
		return true, err
	default:
		return nil, errors.New("不支持的投屏操作")
	}
}
