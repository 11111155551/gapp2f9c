package core

// mihomo 代理内核（MetaCubeX/mihomo，Clash.Meta 后继）。
//
// 设置「网络与代理」里管理：下载内核、订阅地址、本地配置、
// 开启/停止、测速、选节点、状态与运行日志、自启开关。
// 与手动代理形成闭环：全局连接方式与站源单独代理都新增
// 「mihomo 内核」选项（mode=mihomo），选中后该范围的请求
// （站源请求、模块 JS/type4、播放流、下载、封面，均走 Go
// 核心 proxyRouter）经内核 mixed 端口出去；未开启时触发
// 一次懒启动并明确报错，不悄悄直连。
//
// 全端：安卓/Windows/macOS/Linux 由 Go 核心下载对应架构
// 内核并以子进程运行。安卓 targetSdk>=29 起 W^X 策略禁止
// 直接 exec 应用数据目录里的下载文件（permission denied），
// 改经系统 linker（/system/bin/linker64，32 位 linker）加载
// 执行内核，保留下载/更新内核能力且不把 60MB 内核塞进
// APK；linker 不可用时回退直接执行。iOS 沙盒禁止执行
// 下载的二进制，明确标注不支持，选 mihomo 同样报错提示。

import (
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	mihomoDefaultMixedPort      = 31600
	mihomoDefaultControllerPort = 19090
	mihomoMaxConfigBytes        = 8 << 20
	mihomoMaxKernelBytes        = 128 << 20
)

type mihomoSettings struct {
	SubscriptionURL string `json:"subscriptionUrl,omitempty"`
	AutoStart       bool   `json:"autoStart,omitempty"`
	MixedPort       int    `json:"mixedPort,omitempty"`
	ControllerPort  int    `json:"controllerPort,omitempty"`
	Secret          string `json:"secret,omitempty"`
	ConfigSource    string `json:"configSource,omitempty"` // subscription | local
}

type mihomoManager struct {
	mu          sync.Mutex
	engine      *nativeEngine
	settings    mihomoSettings
	loaded      bool
	cmd         *exec.Cmd
	running     bool
	startedAt   time.Time
	downloading bool
	lastError   string
	logs        []string
	lazyTried   time.Time
}

func (engine *nativeEngine) mihomo() *mihomoManager {
	engine.mihomoOnce.Do(func() {
		engine.mihomoManager = &mihomoManager{engine: engine}
		engine.mihomoManager.load()
	})
	return engine.mihomoManager
}

func mihomoSupported() bool { return runtime.GOOS != "ios" }

func (m *mihomoManager) dir() string {
	return filepath.Join(m.engine.directory, "mihomo")
}

func (m *mihomoManager) kernelPath() string {
	name := "mihomo"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	return filepath.Join(m.dir(), name)
}

func (m *mihomoManager) load() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.loaded {
		return
	}
	m.loaded = true
	data, err := os.ReadFile(filepath.Join(m.dir(), "settings.json"))
	if err == nil {
		_ = json.Unmarshal(data, &m.settings)
	}
	if m.settings.MixedPort == 0 {
		m.settings.MixedPort = mihomoDefaultMixedPort
	}
	if m.settings.ControllerPort == 0 {
		m.settings.ControllerPort = mihomoDefaultControllerPort
	}
	if m.settings.Secret == "" {
		raw := make([]byte, 16)
		if _, err := rand.Read(raw); err == nil {
			m.settings.Secret = hex.EncodeToString(raw)
		}
	}
}

func (m *mihomoManager) saveLocked() error {
	if err := os.MkdirAll(m.dir(), 0700); err != nil {
		return err
	}
	data, err := json.Marshal(m.settings)
	if err != nil {
		return err
	}
	return nativeDownloadWrite(filepath.Join(m.dir(), "settings.json"), data)
}

func (m *mihomoManager) logLocked(line string) {
	line = strings.TrimRight(line, "\r\n")
	if line == "" {
		return
	}
	if len(line) > 512 {
		line = line[:512]
	}
	m.logs = append(m.logs, proxyLogStamp()+" "+line)
	if len(m.logs) > 200 {
		m.logs = m.logs[len(m.logs)-200:]
	}
}

func (m *mihomoManager) logf(format string, args ...any) {
	m.mu.Lock()
	m.logLocked(fmt.Sprintf(format, args...))
	m.mu.Unlock()
}

// proxyURL 供 proxyRouter：内核运行中才返回 mixed 端口地址；
// 未运行但已装内核且有配置时触发一次懒启动（自启/选了
// mihomo 的站源首次请求），本次请求仍报错提示稍后重试。
func (m *mihomoManager) proxyURL() (*url.URL, error) {
	if !mihomoSupported() {
		return nil, errors.New("iOS 不支持运行 mihomo 内核，请改用手动代理")
	}
	m.mu.Lock()
	running, port := m.running, m.settings.MixedPort
	ready := m.kernelInstalledLocked() && m.configReadyLocked()
	lazy := !running && ready && time.Since(m.lazyTried) > 30*time.Second
	if lazy {
		m.lazyTried = time.Now()
	}
	m.mu.Unlock()
	if running {
		return &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(port))}, nil
	}
	if lazy {
		go func() { _ = m.start(context.Background()) }()
		return nil, errors.New("mihomo 内核正在启动，请稍后重试")
	}
	if !ready {
		return nil, errors.New("mihomo 内核未就绪：请在设置「网络与代理」下载内核并填写订阅或本地配置")
	}
	return nil, errors.New("mihomo 内核未开启：请在设置「网络与代理」开启")
}

func (m *mihomoManager) kernelInstalledLocked() bool {
	info, err := os.Stat(m.kernelPath())
	return err == nil && info.Mode().IsRegular() && info.Size() > 1<<20
}

func (m *mihomoManager) configReadyLocked() bool {
	info, err := os.Stat(filepath.Join(m.dir(), "config.yaml"))
	return err == nil && info.Mode().IsRegular() && info.Size() > 0
}

func (m *mihomoManager) kernelVersionLocked() string {
	data, err := os.ReadFile(filepath.Join(m.dir(), "kernel.version"))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

type mihomoStatus struct {
	Supported        bool     `json:"supported"`
	Platform         string   `json:"platform"`
	Arch             string   `json:"arch"`
	KernelInstalled  bool     `json:"kernelInstalled"`
	KernelVersion    string   `json:"kernelVersion,omitempty"`
	KernelSize       int64    `json:"kernelSize,omitempty"`
	Downloading      bool     `json:"downloading,omitempty"`
	Running          bool     `json:"running"`
	MixedPort        int      `json:"mixedPort"`
	ControllerPort   int      `json:"controllerPort"`
	AutoStart        bool     `json:"autoStart"`
	HasSubscription  bool     `json:"hasSubscription"`
	SubscriptionHost string   `json:"subscriptionHost,omitempty"`
	ConfigReady      bool     `json:"configReady"`
	ConfigSource     string   `json:"configSource,omitempty"`
	Node             string   `json:"node,omitempty"`
	LastError        string   `json:"lastError,omitempty"`
	Logs             []string `json:"logs,omitempty"`
}

func (m *mihomoManager) status(ctx context.Context) mihomoStatus {
	m.mu.Lock()
	status := mihomoStatus{
		Supported:       mihomoSupported(),
		Platform:        runtime.GOOS,
		Arch:            runtime.GOARCH,
		KernelInstalled: m.kernelInstalledLocked(),
		KernelVersion:   m.kernelVersionLocked(),
		Downloading:     m.downloading,
		Running:         m.running,
		MixedPort:       m.settings.MixedPort,
		ControllerPort:  m.settings.ControllerPort,
		AutoStart:       m.settings.AutoStart,
		HasSubscription: m.settings.SubscriptionURL != "",
		ConfigReady:     m.configReadyLocked(),
		ConfigSource:    m.settings.ConfigSource,
		LastError:       m.lastError,
		Logs:            append([]string(nil), m.logs...),
	}
	if parsed, err := url.Parse(m.settings.SubscriptionURL); err == nil {
		status.SubscriptionHost = parsed.Host
	}
	m.mu.Unlock()
	if info, err := os.Stat(m.kernelPath()); err == nil {
		status.KernelSize = info.Size()
	}
	if status.Running {
		if groups, err := m.groups(ctx); err == nil {
			for _, group := range groups {
				if group.Name == "GLOBAL" || status.Node == "" {
					status.Node = group.Now
				}
				if group.Name == "GLOBAL" {
					break
				}
			}
		}
	}
	if len(status.Logs) > 80 {
		status.Logs = status.Logs[len(status.Logs)-80:]
	}
	return status
}

func (m *mihomoManager) saveSettings(input mihomoSettings) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	subscription := strings.TrimSpace(input.SubscriptionURL)
	if subscription != "" {
		parsed, err := url.Parse(subscription)
		if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Hostname() == "" {
			return errors.New("订阅地址无效，请输入 http/https 地址")
		}
		m.settings.SubscriptionURL = subscription
	}
	m.settings.AutoStart = input.AutoStart
	if input.MixedPort != 0 {
		if input.MixedPort < 1024 || input.MixedPort > 65535 {
			return errors.New("代理端口应在 1024 至 65535")
		}
		m.settings.MixedPort = input.MixedPort
	}
	if input.ControllerPort != 0 {
		if input.ControllerPort < 1024 || input.ControllerPort > 65535 ||
			input.ControllerPort == m.settings.MixedPort {
			return errors.New("控制端口无效或与代理端口相同")
		}
		m.settings.ControllerPort = input.ControllerPort
	}
	return m.saveLocked()
}

// assetPrefixes 当前平台内核资产名前缀（按优先级）。
func mihomoAssetPrefixes() []string {
	switch runtime.GOOS {
	case "android":
		switch runtime.GOARCH {
		case "arm64":
			return []string{"mihomo-android-arm64-v8-"}
		case "arm":
			return []string{"mihomo-android-armv7-"}
		case "amd64":
			return []string{"mihomo-android-amd64-"}
		}
	case "linux":
		switch runtime.GOARCH {
		case "amd64":
			return []string{"mihomo-linux-amd64-compatible-", "mihomo-linux-amd64-"}
		case "arm64":
			return []string{"mihomo-linux-arm64-"}
		case "arm":
			return []string{"mihomo-linux-armv7-"}
		}
	case "darwin":
		return []string{"mihomo-darwin-" + runtime.GOARCH + "-"}
	case "windows":
		return []string{"mihomo-windows-" + runtime.GOARCH + "-"}
	}
	return nil
}

func mihomoPickAsset(names []string, prefixes []string) string {
	for _, prefix := range prefixes {
		for _, name := range names {
			if strings.HasPrefix(name, prefix) &&
				(strings.HasSuffix(name, ".gz") || strings.HasSuffix(name, ".zip")) {
				return name
			}
		}
	}
	return ""
}

var mihomoDownloadMirrors = []string{"", "https://gh-proxy.org/", "https://gh-proxy.com/", "https://edgeone.gh-proxy.org/"}

func (m *mihomoManager) downloadKernel(ctx context.Context) error {
	if !mihomoSupported() {
		return errors.New("iOS 不支持运行 mihomo 内核")
	}
	prefixes := mihomoAssetPrefixes()
	if len(prefixes) == 0 {
		return fmt.Errorf("当前平台 %s/%s 没有可用的 mihomo 内核", runtime.GOOS, runtime.GOARCH)
	}
	m.mu.Lock()
	if m.downloading {
		m.mu.Unlock()
		return errors.New("内核正在下载")
	}
	m.downloading = true
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		m.downloading = false
		m.mu.Unlock()
	}()

	client := &http.Client{Timeout: 120 * time.Second}
	fetch := func(address string) ([]byte, error) {
		var lastErr error
		for _, mirror := range mihomoDownloadMirrors {
			request, err := http.NewRequestWithContext(ctx, http.MethodGet, mirror+address, nil)
			if err != nil {
				return nil, err
			}
			request.Header.Set("User-Agent", "Candy/mihomo")
			response, err := client.Do(request)
			if err != nil {
				lastErr = err
				continue
			}
			data, readErr := io.ReadAll(io.LimitReader(response.Body, mihomoMaxKernelBytes+1))
			response.Body.Close()
			if readErr != nil || response.StatusCode != http.StatusOK {
				lastErr = fmt.Errorf("下载失败（%d）", response.StatusCode)
				continue
			}
			if len(data) > mihomoMaxKernelBytes {
				return nil, errors.New("内核文件过大")
			}
			return data, nil
		}
		return nil, lastErr
	}

	// GitHub API 取最新版资产清单；API 不通时镜像同样重试。
	releaseData, err := fetch("https://api.github.com/repos/MetaCubeX/mihomo/releases/latest")
	if err != nil {
		return fmt.Errorf("获取 mihomo 最新版本失败：%v", err)
	}
	var release struct {
		TagName string `json:"tag_name"`
		Assets  []struct {
			Name string `json:"name"`
			URL  string `json:"browser_download_url"`
		} `json:"assets"`
	}
	if json.Unmarshal(releaseData, &release) != nil || len(release.Assets) == 0 {
		return errors.New("mihomo 版本信息无效")
	}
	names := make([]string, 0, len(release.Assets))
	urls := map[string]string{}
	for _, asset := range release.Assets {
		names = append(names, asset.Name)
		urls[asset.Name] = asset.URL
	}
	name := mihomoPickAsset(names, prefixes)
	if name == "" {
		return fmt.Errorf("mihomo %s 没有 %s/%s 的内核包", release.TagName, runtime.GOOS, runtime.GOARCH)
	}
	m.logf("下载内核 %s（%s）", name, release.TagName)
	archive, err := fetch(urls[name])
	if err != nil {
		return fmt.Errorf("下载 mihomo 内核失败：%v", err)
	}
	binary, err := mihomoExtractKernel(name, archive)
	if err != nil {
		return err
	}
	if len(binary) < 1<<20 {
		return errors.New("mihomo 内核文件异常")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := os.MkdirAll(m.dir(), 0700); err != nil {
		return err
	}
	temporary := m.kernelPath() + ".tmp"
	if err := os.WriteFile(temporary, binary, 0755); err != nil {
		return err
	}
	if err := os.Rename(temporary, m.kernelPath()); err != nil {
		_ = os.Remove(temporary)
		return err
	}
	_ = os.Chmod(m.kernelPath(), 0755)
	_ = os.WriteFile(filepath.Join(m.dir(), "kernel.version"), []byte(release.TagName), 0600)
	m.lastError = ""
	m.logLocked("内核已安装 " + release.TagName)
	return nil
}

func mihomoExtractKernel(name string, archive []byte) ([]byte, error) {
	if strings.HasSuffix(name, ".gz") {
		reader, err := gzip.NewReader(bytes.NewReader(archive))
		if err != nil {
			return nil, errors.New("mihomo 内核包损坏")
		}
		defer reader.Close()
		return io.ReadAll(io.LimitReader(reader, mihomoMaxKernelBytes+1))
	}
	if strings.HasSuffix(name, ".zip") {
		reader, err := zip.NewReader(bytes.NewReader(archive), int64(len(archive)))
		if err != nil {
			return nil, errors.New("mihomo 内核包损坏")
		}
		for _, file := range reader.File {
			base := filepath.Base(file.Name)
			if strings.HasPrefix(base, "mihomo") && (strings.HasSuffix(base, ".exe") || !strings.Contains(base, ".")) {
				opened, err := file.Open()
				if err != nil {
					return nil, err
				}
				defer opened.Close()
				return io.ReadAll(io.LimitReader(opened, mihomoMaxKernelBytes+1))
			}
		}
		return nil, errors.New("mihomo 内核包里没有可执行文件")
	}
	return nil, errors.New("mihomo 内核包格式不支持")
}

func (m *mihomoManager) deleteKernel() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.running {
		return errors.New("请先停止内核再删除")
	}
	_ = os.Remove(m.kernelPath())
	_ = os.Remove(filepath.Join(m.dir(), "kernel.version"))
	m.logLocked("内核已删除")
	return nil
}

// buildConfig 把订阅/本地 YAML 与糖果的端口、控制面设置合并：
// 剥掉顶层冲突键后在文件头写入我们的设置，节点与规则原样保留。
func (m *mihomoManager) buildConfigLocked(base []byte) []byte {
	strip := map[string]bool{
		"mixed-port": true, "port": true, "socks-port": true, "redir-port": true,
		"tproxy-port": true, "external-controller": true, "external-ui": true,
		"secret": true, "allow-lan": true, "bind-address": true, "tun": true,
	}
	var kept []string
	skipping := false
	for _, line := range strings.Split(string(base), "\n") {
		if line != "" && line[0] != ' ' && line[0] != '\t' && line[0] != '#' {
			key := strings.TrimSpace(strings.SplitN(line, ":", 2)[0])
			skipping = strip[key]
			if skipping {
				continue
			}
		} else if skipping && line != "" {
			continue // 被剥键的缩进子行
		} else {
			skipping = false
		}
		kept = append(kept, line)
	}
	header := fmt.Sprintf("mixed-port: %d\nexternal-controller: 127.0.0.1:%d\nsecret: %s\nallow-lan: false\nmode: rule\nlog-level: info\n",
		m.settings.MixedPort, m.settings.ControllerPort, m.settings.Secret)
	return []byte(header + strings.Join(kept, "\n"))
}

func mihomoValidConfig(data []byte) bool {
	text := string(data)
	return strings.Contains(text, "proxies:") || strings.Contains(text, "proxy-providers:")
}

func (m *mihomoManager) applyConfigLocked(base []byte, source string) error {
	if len(base) == 0 || len(base) > mihomoMaxConfigBytes {
		return errors.New("配置为空或过大")
	}
	if !mihomoValidConfig(base) {
		return errors.New("配置里没有 proxies 节点，不是有效的 Clash/mihomo 配置")
	}
	if err := os.MkdirAll(m.dir(), 0700); err != nil {
		return err
	}
	if err := nativeDownloadWrite(filepath.Join(m.dir(), source+".yaml"), base); err != nil {
		return err
	}
	if err := nativeDownloadWrite(filepath.Join(m.dir(), "config.yaml"), m.buildConfigLocked(base)); err != nil {
		return err
	}
	m.settings.ConfigSource = source
	return m.saveLocked()
}

func (m *mihomoManager) updateSubscription(ctx context.Context) error {
	m.mu.Lock()
	address := m.settings.SubscriptionURL
	m.mu.Unlock()
	if address == "" {
		return errors.New("请先填写订阅地址")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return errors.New("订阅地址无效")
	}
	// 订阅服务按 UA 下发 Clash 配置，必须伪装 Clash 客户端。
	request.Header.Set("User-Agent", "clash.meta")
	client := &http.Client{Timeout: 60 * time.Second}
	response, err := client.Do(request)
	if err != nil {
		return fmt.Errorf("订阅下载失败：%v", err)
	}
	defer response.Body.Close()
	data, err := io.ReadAll(io.LimitReader(response.Body, mihomoMaxConfigBytes+1))
	if err != nil || response.StatusCode != http.StatusOK {
		return fmt.Errorf("订阅下载失败（%d）", response.StatusCode)
	}
	m.mu.Lock()
	err = m.applyConfigLocked(data, "subscription")
	running := m.running
	m.mu.Unlock()
	if err != nil {
		return err
	}
	m.logf("订阅已更新（%d 字节）", len(data))
	if running {
		return m.reload(ctx)
	}
	return nil
}

func (m *mihomoManager) saveLocalConfig(ctx context.Context, text string) error {
	m.mu.Lock()
	err := m.applyConfigLocked([]byte(text), "local")
	running := m.running
	m.mu.Unlock()
	if err != nil {
		return err
	}
	m.logf("本地配置已保存")
	if running {
		return m.reload(ctx)
	}
	return nil
}

func (m *mihomoManager) localConfigText() string {
	m.mu.Lock()
	source := m.settings.ConfigSource
	m.mu.Unlock()
	if source != "local" {
		return ""
	}
	data, err := os.ReadFile(filepath.Join(m.dir(), "local.yaml"))
	if err != nil || len(data) > mihomoMaxConfigBytes {
		return ""
	}
	return string(data)
}

func (m *mihomoManager) controller(ctx context.Context, method, path string, body any) ([]byte, error) {
	m.mu.Lock()
	port, secret := m.settings.ControllerPort, m.settings.Secret
	m.mu.Unlock()
	var reader io.Reader
	if body != nil {
		data, _ := json.Marshal(body)
		reader = bytes.NewReader(data)
	}
	request, err := http.NewRequestWithContext(ctx, method,
		"http://127.0.0.1:"+strconv.Itoa(port)+path, reader)
	if err != nil {
		return nil, err
	}
	if secret != "" {
		request.Header.Set("Authorization", "Bearer "+secret)
	}
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	client := &http.Client{Timeout: 15 * time.Second}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(response.Body, 4<<20))
	if response.StatusCode >= 300 {
		return nil, fmt.Errorf("内核控制接口返回 %d", response.StatusCode)
	}
	return data, nil
}

func (m *mihomoManager) reload(ctx context.Context) error {
	path := filepath.Join(m.dir(), "config.yaml")
	if _, err := m.controller(ctx, http.MethodPut, "/configs?force=true",
		map[string]string{"path": path}); err != nil {
		m.logf("配置热重载失败，重启内核：%v", err)
		if err := m.stop(); err != nil {
			return err
		}
		return m.start(ctx)
	}
	m.logf("配置已热重载")
	return nil
}

type mihomoLogWriter struct{ manager *mihomoManager }

func (writer mihomoLogWriter) Write(data []byte) (int, error) {
	for _, line := range strings.Split(string(data), "\n") {
		writer.manager.mu.Lock()
		writer.manager.logLocked(line)
		writer.manager.mu.Unlock()
	}
	return len(data), nil
}

func (m *mihomoManager) start(ctx context.Context) error {
	if !mihomoSupported() {
		return errors.New("iOS 不支持运行 mihomo 内核")
	}
	m.mu.Lock()
	if m.running {
		m.mu.Unlock()
		return nil
	}
	if !m.kernelInstalledLocked() {
		m.mu.Unlock()
		return errors.New("请先下载 mihomo 内核")
	}
	if !m.configReadyLocked() {
		m.mu.Unlock()
		return errors.New("请先填写订阅地址更新，或保存本地配置")
	}
	// 端口被占时顺延，避免与其它代理软件冲突后假死。
	for _, port := range []*int{&m.settings.MixedPort, &m.settings.ControllerPort} {
		for tries := 0; tries < 20; tries++ {
			listener, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(*port)))
			if err == nil {
				listener.Close()
				break
			}
			*port++
		}
	}
	// 端口可能顺延，按当前设置重建 config.yaml 头部。
	source := m.settings.ConfigSource
	if source == "" {
		source = "subscription"
	}
	if base, err := os.ReadFile(filepath.Join(m.dir(), source+".yaml")); err == nil {
		_ = nativeDownloadWrite(filepath.Join(m.dir(), "config.yaml"), m.buildConfigLocked(base))
	}
	_ = m.saveLocked()
	kernel, dir := m.kernelPath(), m.dir()
	mixedPort := m.settings.MixedPort
	m.mu.Unlock()

	_ = os.Chmod(kernel, 0755)
	_ = os.MkdirAll(filepath.Join(dir, "tmp"), 0700)
	var lastErr error
	for _, args := range mihomoLaunchCommands(kernel, dir) {
		if err := m.launch(ctx, args, dir, mixedPort); err != nil {
			lastErr = err
			m.logf("内核启动方式 %s 失败：%v", args[0], err)
			continue
		}
		return nil
	}
	m.mu.Lock()
	m.lastError = "内核启动失败：" + lastErr.Error()
	m.logLocked(m.lastError)
	m.mu.Unlock()
	return errors.New(m.lastError)
}

// mihomoLaunchCommands 内核启动命令候选（按优先级）。
// 安卓经系统 linker 执行：直接 exec 数据目录文件会被 W^X
// 拦截报 permission denied，linker 加载 PIE 内核不受此限
// （与 FongMi 类壳子下载运行内核同一机制）；linker 缺失
// 或加载失败再回退直接执行。其它平台直接执行。
func mihomoLaunchCommands(kernel, dir string) [][]string {
	return mihomoLaunchCommandsFor(runtime.GOOS, runtime.GOARCH, kernel, dir,
		func(path string) bool {
			info, err := os.Stat(path)
			return err == nil && !info.IsDir()
		})
}

func mihomoLaunchCommandsFor(goos, goarch, kernel, dir string, exists func(string) bool) [][]string {
	args := []string{"-d", dir, "-f", filepath.Join(dir, "config.yaml")}
	direct := append([]string{kernel}, args...)
	if goos != "android" {
		return [][]string{direct}
	}
	linker := "/system/bin/linker64"
	if goarch == "arm" || goarch == "386" {
		linker = "/system/bin/linker"
	}
	if !exists(linker) {
		return [][]string{direct}
	}
	viaLinker := append([]string{linker, kernel}, args...)
	return [][]string{viaLinker, direct}
}

// launch 以一种方式启动内核并等控制面就绪；进程秒退或
// 控制面超时则杀掉清理，返回错误供上层换下一种方式。
func (m *mihomoManager) launch(ctx context.Context, args []string, dir string, mixedPort int) error {
	command := exec.Command(args[0], args[1:]...)
	command.Stdout = mihomoLogWriter{m}
	command.Stderr = mihomoLogWriter{m}
	// 安卓没有 /tmp，内核临时文件落数据目录。
	command.Env = append(os.Environ(), "TMPDIR="+filepath.Join(dir, "tmp"), "HOME="+dir)
	if err := command.Start(); err != nil {
		return err
	}
	m.mu.Lock()
	m.cmd = command
	m.running = true
	m.startedAt = time.Now()
	m.lastError = ""
	m.mu.Unlock()
	done := make(chan error, 1)
	go func() { done <- command.Wait() }()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case err := <-done:
			m.mu.Lock()
			if m.cmd == command {
				m.cmd = nil
				m.running = false
			}
			m.mu.Unlock()
			if err != nil {
				return fmt.Errorf("内核启动后立即退出：%v", err)
			}
			return errors.New("内核启动后立即退出，见运行日志")
		default:
		}
		probeCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		_, err := m.controller(probeCtx, http.MethodGet, "/version", nil)
		cancel()
		if err == nil {
			m.mu.Lock()
			m.logLocked(fmt.Sprintf("内核已开启，代理端口 %d", mixedPort))
			m.mu.Unlock()
			go func() {
				err := <-done
				m.mu.Lock()
				if m.cmd == command {
					m.cmd = nil
					m.running = false
					if err != nil {
						m.lastError = "内核已退出：" + err.Error()
						m.logLocked(m.lastError)
					} else {
						m.logLocked("内核已停止")
					}
				}
				m.mu.Unlock()
			}()
			m.engine.resetNetwork()
			return nil
		}
		time.Sleep(250 * time.Millisecond)
	}
	_ = command.Process.Kill()
	<-done
	m.mu.Lock()
	if m.cmd == command {
		m.cmd = nil
		m.running = false
	}
	m.mu.Unlock()
	return errors.New("内核已启动但控制面未就绪，见运行日志")
}

func (m *mihomoManager) stop() error {
	m.mu.Lock()
	command := m.cmd
	m.cmd = nil
	m.running = false
	m.mu.Unlock()
	if command == nil || command.Process == nil {
		return nil
	}
	_ = command.Process.Kill()
	m.logf("内核已停止")
	m.engine.resetNetwork()
	return nil
}

type mihomoNode struct {
	Name  string `json:"name"`
	Type  string `json:"type"`
	Delay int    `json:"delay,omitempty"` // ms，0=未测/超时
}

type mihomoGroup struct {
	Name    string       `json:"name"`
	Type    string       `json:"type"`
	Now     string       `json:"now"`
	Options []mihomoNode `json:"options"`
}

func (m *mihomoManager) groups(ctx context.Context) ([]mihomoGroup, error) {
	data, err := m.controller(ctx, http.MethodGet, "/proxies", nil)
	if err != nil {
		return nil, errors.New("内核未运行或控制面不可达")
	}
	var payload struct {
		Proxies map[string]struct {
			Type    string   `json:"type"`
			Now     string   `json:"now"`
			All     []string `json:"all"`
			History []struct {
				Delay int `json:"delay"`
			} `json:"history"`
		} `json:"proxies"`
	}
	if json.Unmarshal(data, &payload) != nil {
		return nil, errors.New("内核节点数据无效")
	}
	delayOf := func(name string) int {
		entry, ok := payload.Proxies[name]
		if !ok || len(entry.History) == 0 {
			return 0
		}
		return entry.History[len(entry.History)-1].Delay
	}
	groups := []mihomoGroup{}
	for name, entry := range payload.Proxies {
		if len(entry.All) == 0 {
			continue
		}
		group := mihomoGroup{Name: name, Type: entry.Type, Now: entry.Now}
		for _, option := range entry.All {
			group.Options = append(group.Options, mihomoNode{
				Name: option, Type: payload.Proxies[option].Type, Delay: delayOf(option),
			})
		}
		groups = append(groups, group)
	}
	sort.Slice(groups, func(i, j int) bool {
		if (groups[i].Name == "GLOBAL") != (groups[j].Name == "GLOBAL") {
			return groups[i].Name == "GLOBAL"
		}
		return groups[i].Name < groups[j].Name
	})
	return groups, nil
}

func (m *mihomoManager) selectNode(ctx context.Context, group, node string) error {
	if group == "" || node == "" {
		return errors.New("请选择节点")
	}
	if _, err := m.controller(ctx, http.MethodPut,
		"/proxies/"+url.PathEscape(group), map[string]string{"name": node}); err != nil {
		return fmt.Errorf("切换节点失败：%v", err)
	}
	m.logf("节点切换：%s → %s", group, node)
	m.engine.resetNetwork()
	return nil
}

// delayTest 对一个策略组全部节点测速，返回节点→延迟 ms。
func (m *mihomoManager) delayTest(ctx context.Context, group string) (map[string]int, error) {
	if group == "" {
		group = "GLOBAL"
	}
	testURL := url.QueryEscape("https://www.gstatic.com/generate_204")
	data, err := m.controller(ctx, http.MethodGet,
		"/group/"+url.PathEscape(group)+"/delay?url="+testURL+"&timeout=5000", nil)
	if err != nil {
		return nil, fmt.Errorf("测速失败：%v", err)
	}
	result := map[string]int{}
	if json.Unmarshal(data, &result) != nil {
		return nil, errors.New("测速结果无效")
	}
	m.logf("测速完成：%s 共 %d 个节点有响应", group, len(result))
	return result, nil
}

// autoStartIfEnabled 引擎初始化后调用：自启开且内核与配置
// 就绪才后台启动，失败只进日志不挡应用启动。
func (engine *nativeEngine) mihomoAutoStart() {
	manager := engine.mihomo()
	manager.mu.Lock()
	enabled := manager.settings.AutoStart && manager.kernelInstalledLocked() &&
		manager.configReadyLocked()
	manager.mu.Unlock()
	if enabled && mihomoSupported() {
		go func() {
			if err := manager.start(context.Background()); err != nil {
				manager.logf("自启失败：%v", err)
			}
		}()
	}
}
