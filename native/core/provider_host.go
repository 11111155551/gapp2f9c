package core

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

type TextRequest struct {
	URL       string
	Referer   string
	UserAgent string
	Cookie    string
	NoCache   bool
	Body      []byte
	Mirrors   []string
}

type TextResponse struct {
	Body string
	URL  string
}

type HTTPRequest struct {
	Label   string
	Method  string
	URL     string
	Header  map[string]string
	Body    []byte
	Limit   int64
	Timeout time.Duration

	AcceptJSONStatus  []int
	FollowRedirects   bool
	NoRedirect        bool
	AnyStatus         bool
	Direct            bool
	PublicNetworkOnly bool
	Ticket            uint64
	ValidateRedirect  func(*http.Request, []*http.Request) error
}

type HTTPResponse struct {
	Status    int
	Header    map[string][]string
	Body      []byte
	URL       string
	Blocked   bool
	Oversized bool
}

func (d *Downloader) ResolveRedirect(ctx context.Context, raw string) (string, error) {
	if !IsProviderHTTPMediaURL(raw) {
		return "", errors.New("请求地址无效")
	}
	client := *d.directClient()
	client.Timeout = 8 * time.Second
	client.Jar = nil
	client.CheckRedirect = func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}
	current := raw
	for hop := 0; hop < 5; hop++ {
		request, err := http.NewRequestWithContext(ctx, http.MethodHead, current, nil)
		if err != nil {
			return "", err
		}
		request.Header.Set("User-Agent", UserAgent)
		response, err := client.Do(request)
		if err != nil {
			if response != nil && response.Body != nil {
				response.Body.Close()
			}
			if shouldResetOnTransportError(ctx, err) {
				d.resetClientConnections(&client)
			}
			return "", err
		}
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 4096))
		response.Body.Close()
		switch response.StatusCode {
		case http.StatusMovedPermanently, http.StatusFound, http.StatusSeeOther, http.StatusTemporaryRedirect, http.StatusPermanentRedirect:
			location := strings.TrimSpace(response.Header.Get("Location"))
			if location == "" {
				return "", errors.New("重定向缺少目标地址")
			}
			next, err := request.URL.Parse(location)
			if err != nil || !IsProviderHTTPMediaURL(next.String()) {
				return "", errors.New("重定向目标地址无效")
			}
			target := next.String()
			if !strings.EqualFold(next.Host, request.URL.Host) {
				return target, nil
			}
			current = target
		default:
			if response.StatusCode >= 200 && response.StatusCode < 300 {
				return current, nil
			}
			return "", fmt.Errorf("HTTP %d", response.StatusCode)
		}
	}
	return "", errors.New("重定向次数过多")
}

type PlaylistError struct{ Body []byte }

func (*PlaylistError) Error() string {
	return "站源未返回有效的播放列表，链接可能已失效"
}

type Host interface {
	Reserve(ctx context.Context, address, lane string) (ticket uint64, err error)
	Retries() int
	MaxPages() int
	Fetch(ctx context.Context, request HTTPRequest) (HTTPResponse, error)
	ResolveRedirect(ctx context.Context, raw string) (string, error)
	BaseURL(source string) string
	PreferredSite(source string) string
	RememberSite(source, site string)
	FetchText(ctx context.Context, request TextRequest) (TextResponse, error)
	FetchPlaylist(ctx context.Context, address, referer string, credentials *MediaCredentials) (playlist, finalURL string, err error)
	LoadState(name string) ([]byte, error)
	SaveState(name string, data []byte) error
	PrepareWebMedia(ctx context.Context, media ProviderMedia, sourceName string) (ProviderMedia, error)
	FinishMedia(ctx context.Context, media ProviderMedia, source string) (ProviderMedia, error)
}

func (d *Downloader) FetchText(ctx context.Context, request TextRequest) (TextResponse, error) {
	responses := &playbackResponseURLs{}
	ctx = context.WithValue(ctx, playbackResponseURLsKey{}, responses)
	if request.UserAgent != "" {
		ctx = context.WithValue(ctx, providerTextUserAgentKey{}, request.UserAgent)
	}
	if cookie := moduleCookieHeader(request.URL, request.Cookie); cookie != "" {
		ctx = context.WithValue(ctx, providerTextCookieKey{}, cookie)
	}
	if request.NoCache {
		ctx = context.WithValue(ctx, providerTextNoCacheKey{}, true)
	}
	if len(request.Mirrors) > 0 {
		ctx = context.WithValue(ctx, providerTextMirrorsKey{}, request.Mirrors)
	}
	body, err := d.fetchProviderRequest(ctx, request.URL, request.Referer, request.Body)
	if err != nil {
		d.recordDiagnostic(diagnosticEvent{
			Level:   "error",
			Event:   "fetch.text",
			Message: PublicError(err).Error(),
		})
		return TextResponse{}, err
	}
	address := request.URL
	if actual, found := responses.values.Load(request.URL); found {
		address = actual.(string)
	}
	return TextResponse{Body: body, URL: address}, nil
}

func (d *Downloader) PrepareWebMedia(ctx context.Context, media ProviderMedia, sourceName string) (ProviderMedia, error) {
	return d.prepareWebProviderMedia(ctx, media, sourceName)
}

func (d *Downloader) FinishMedia(ctx context.Context, media ProviderMedia, source string) (ProviderMedia, error) {
	return d.finishProviderMedia(ctx, media, source)
}

func (d *Downloader) FetchPlaylist(ctx context.Context, address, referer string, credentials *MediaCredentials) (string, string, error) {
	if credentials != nil {
		ctx = providerMediaContext(ctx, credentials)
	}
	return d.fetchMediaPlaylist(ctx, address, referer)
}

// Fetch 执行站源 HTTP 请求，并统一记一条耗时打点（fetch.http）：
// 用于定位“解析慢”到底是哪条模块请求、哪个域名吃掉了时间（对全部模块生效）。
func (d *Downloader) Fetch(ctx context.Context, input HTTPRequest) (HTTPResponse, error) {
	started := time.Now()
	// 直播直链探活短路：模块对 .flv / wssecret 直链发 GET 探活，
	// 真能不能播由后面播放器开流校验，探活失败以前也没挡住过播放；
	// 壳层直接合成 200，不再发网络请求，避免冷连接/死连接白等超时。
	if input.Method != http.MethodPost && isLiveStreamProbeURL(input.URL) {
		response := HTTPResponse{Status: http.StatusOK, URL: input.URL}
		d.recordFetchTiming(input, response, nil, time.Since(started))
		return response, nil
	}
	key := failCacheKey(input)
	if d.failCacheHit(key) {
		err := errors.New("近期请求失败，已跳过重试")
		d.recordFetchTiming(input, HTTPResponse{}, err, time.Since(started))
		return HTTPResponse{}, fmt.Errorf("%s连接失败：%w", input.Label, err)
	}
	response, err := d.fetchHTTP(ctx, input)
	if err != nil {
		d.failCacheNote(key, input, err)
	} else {
		d.failCacheClear(key)
	}
	d.recordFetchTiming(input, response, err, time.Since(started))
	return response, err
}

// isLiveStreamProbeURL 判断是不是模块拿来"探活"的直播直链。
// 只认 .flv 后缀或 wssecret；不能用 /live/ 子串——API 路径 /api/live/room/list
// 也含 /live/，会被误短路成空 200，导致模块列表接口解码失败并反复重试。
func isLiveStreamProbeURL(raw string) bool {
	u := strings.ToLower(strings.TrimSpace(raw))
	if strings.Contains(u, "/api/") {
		return false
	}
	if strings.HasSuffix(u, ".flv") {
		return true
	}
	return strings.Contains(u, "wssecret")
}

// failCacheTTL 内，同一个非 /api/ 的 GET 直连失败后跳过重复重拉。
const failCacheTTL = 30 * time.Second

func failCacheKey(input HTTPRequest) string {
	return strings.ToUpper(input.Method) + " " + input.URL
}

func (d *Downloader) failCacheHit(key string) bool {
	d.failCacheMu.Lock()
	defer d.failCacheMu.Unlock()
	if d.failCache == nil {
		return false
	}
	t, ok := d.failCache[key]
	if !ok {
		return false
	}
	if time.Since(t) > failCacheTTL {
		delete(d.failCache, key)
		return false
	}
	return true
}

func (d *Downloader) failCacheNote(key string, input HTTPRequest, err error) {
	if input.Method != "" && input.Method != http.MethodGet {
		return
	}
	if strings.Contains(strings.ToLower(input.URL), "/api/") {
		return
	}
	// 超时/取消属于瞬时状态，不进负缓存：否则下一次同地址请求被短路，
	// 传输层就没机会重置/重建空闲连接池。只缓存连接被重置/拒绝类故障。
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		return
	}
	d.failCacheMu.Lock()
	defer d.failCacheMu.Unlock()
	if d.failCache == nil {
		return
	}
	now := time.Now()
	for k, t := range d.failCache {
		if now.Sub(t) > failCacheTTL {
			delete(d.failCache, k)
		}
	}
	d.failCache[key] = now
}

func (d *Downloader) failCacheClear(key string) {
	d.failCacheMu.Lock()
	defer d.failCacheMu.Unlock()
	if d.failCache != nil {
		delete(d.failCache, key)
	}
}

func (d *Downloader) recordFetchTiming(input HTTPRequest, response HTTPResponse, err error, elapsed time.Duration) {
	host, target := "", input.URL
	if parsed, parseErr := url.Parse(input.URL); parseErr == nil {
		host = parsed.Hostname()
		target = parsed.Scheme + "://" + parsed.Host + parsed.Path
	}
	var b strings.Builder
	fmt.Fprintf(&b, "%s %s 耗时=%dms", input.Method, target, elapsed.Milliseconds())
	if input.Direct {
		b.WriteString(" direct=1")
	}
	status := 0
	if err != nil {
		b.WriteString(" 结果=失败 错误=" + PublicError(err).Error())
	} else {
		status = response.Status
		if final, parseErr := url.Parse(response.URL); parseErr == nil && final.Hostname() != "" && final.Hostname() != host {
			fmt.Fprintf(&b, " 落到=%s", final.Hostname())
		}
	}
	d.recordDiagnostic(diagnosticEvent{
		Level: "info", Event: "fetch.http", Source: input.Label, Host: host,
		HTTPStatus: status, Message: b.String(),
	})
}

// isEndlessFLVResponse 判断响应是不是一路不停的 FLV 直播流（读不到结尾）。
func isEndlessFLVResponse(path string, response *http.Response) bool {
	if strings.HasSuffix(strings.ToLower(path), ".flv") {
		return true
	}
	contentType := strings.ToLower(response.Header.Get("Content-Type"))
	return strings.Contains(contentType, "flv")
}

func responseURLOr(response *http.Response, request *http.Request) string {
	if response.Request != nil && response.Request.URL != nil {
		return response.Request.URL.String()
	}
	return request.URL.String()
}

func (d *Downloader) fetchHTTP(ctx context.Context, input HTTPRequest) (HTTPResponse, error) {
	if input.Ticket != 0 {
		release, reserved := d.takeReservation(input.Ticket)
		if !reserved {
			return HTTPResponse{}, errors.New("站源请求名额已失效")
		}
		defer release()
	}
	limit, timeout := input.Limit, input.Timeout
	if limit <= 0 {
		limit = 4 << 20
	}
	if background, _ := ctx.Value(BackgroundCatalogKey{}).(bool); background && (timeout <= 0 || timeout > 8*time.Second) {
		timeout = 8 * time.Second
	}
	if timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	if input.PublicNetworkOnly {
		ctx = withPublicNetworkOnly(ctx)
	}
	var payload io.Reader
	if input.Body != nil {
		payload = bytes.NewReader(input.Body)
	}
	request, err := http.NewRequestWithContext(ctx, input.Method, input.URL, payload)
	if err != nil {
		return HTTPResponse{}, fmt.Errorf("无法创建%s请求", input.Label)
	}
	for name, value := range input.Header {
		request.Header.Set(name, value)
	}
	// 内嵌浏览器过完登录/人机验证拿到的 Cookie 按域名补进来：
	// 模块自带的 Cookie 优先，缺的键（如 cf_clearance）由这里的 jar 补。
	if cookie := moduleCookieHeader(input.URL, request.Header.Get("Cookie")); cookie != "" {
		request.Header.Set("Cookie", cookie)
		// 这个 Cookie 里很可能有 cf_clearance：它跟 UA 绑死，
		// 必须用回验证时那套 UA，否则等于没验证。
		if ua := sharedModuleUserAgents.userAgentFor(input.URL); ua != "" {
			request.Header.Set("User-Agent", ua)
		}
	}
	if input.Ticket == 0 && d.limiter != nil {
		release, err := d.limiter.acquire(ctx, request)
		if err != nil {
			return HTTPResponse{}, err
		}
		defer release()
	}
	base := d.client
	if input.Direct {
		base = d.directClient()
	}
	transport := *base
	switch {
	case input.NoRedirect:
		transport.Jar = nil
		transport.CheckRedirect = func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}
	case !input.FollowRedirects:
		origin := ProviderMediaOrigin(request.URL)
		transport.Jar = nil
		previousRedirect := transport.CheckRedirect
		transport.CheckRedirect = func(next *http.Request, via []*http.Request) error {
			if len(via) >= 5 || ProviderMediaOrigin(next.URL) != origin {
				return fmt.Errorf("%s接口重定向地址异常", input.Label)
			}
			if previousRedirect != nil {
				return previousRedirect(next, via)
			}
			return nil
		}
	case input.ValidateRedirect != nil:
		previousRedirect := transport.CheckRedirect
		transport.CheckRedirect = func(next *http.Request, via []*http.Request) error {
			stripSensitiveCrossHostHeaders(next, via)
			if err := input.ValidateRedirect(next, via); err != nil {
				return err
			}
			if previousRedirect != nil {
				return previousRedirect(next, via)
			}
			return nil
		}
	}
	response, err := transport.Do(request)
	if err != nil {
		if shouldResetOnTransportError(ctx, err) {
			d.resetClientConnections(base)
		}
		d.recordDiagnostic(diagnosticEvent{
			Level:   "error",
			Event:   "fetch.err",
			Source:  input.Label,
			Host:    request.URL.Host,
			Message: PublicError(err).Error(),
		})
		return HTTPResponse{}, fmt.Errorf("%s连接失败：%w", input.Label, PublicError(err))
	}
	defer response.Body.Close()
	// FLV 直播流是无限流，读不到结尾：模块拿 host.fetch 对 .flv 直链做探活时，
	// 照常读到超时会白等满整个超时（真机日志：3s×2 次 = 6s，解析全耗在这上面）。
	// 对 2xx 的 FLV/直播响应只取首块数据就按成功返回，不再读完。
	if request.Method == http.MethodGet && isEndlessFLVResponse(request.URL.Path, response) &&
		response.StatusCode >= 200 && response.StatusCode < 300 {
		buf := make([]byte, 8<<10)
		n, readErr := io.ReadAtLeast(response.Body, buf, 1)
		if readErr != nil {
			if shouldResetOnTransportError(ctx, readErr) {
				d.resetClientConnections(base)
			}
			d.recordDiagnostic(diagnosticEvent{
				Level:   "error",
				Event:   "fetch.err",
				Source:  input.Label,
				Host:    request.URL.Host,
				Message: PublicError(readErr).Error(),
			})
			return HTTPResponse{}, fmt.Errorf("%s连接失败：%w", input.Label, PublicError(readErr))
		}
		return HTTPResponse{Status: response.StatusCode, Header: response.Header.Clone(),
			URL: responseURLOr(response, request), Body: buf[:n]}, nil
	}
	data, readErr := io.ReadAll(io.LimitReader(response.Body, limit+1))
	if readErr != nil && shouldResetOnTransportError(ctx, readErr) {
		d.resetClientConnections(base)
	}
	oversized := readErr != nil || int64(len(data)) > limit
	blocked := catalogResponseBlockReason(response, data) != ""
	result := HTTPResponse{Status: response.StatusCode, Header: response.Header.Clone(), Blocked: blocked, URL: request.URL.String()}
	if response.Request != nil && response.Request.URL != nil {
		result.URL = response.Request.URL.String()
	}
	if !oversized {
		result.Body = data
	}
	if slices.Contains(input.AcceptJSONStatus, response.StatusCode) && !oversized && !blocked && json.Valid(data) {
		return result, nil
	}
	if d.limiter != nil {
		d.limiter.observe(request, response)
	}
	// 隧道通但被站点 CF 风控（挑战/拒绝）：通知代理内核给当前节点记一次风控，
	// 连续几次就退出优选队首、换一条出口。直连请求没有节点，不记。
	if blocked && !input.Direct && d.onOutboundBlocked != nil {
		d.onOutboundBlocked(request.URL.Hostname())
	}
	isRedirect := input.NoRedirect && response.StatusCode >= 300 && response.StatusCode < 400
	if !input.AnyStatus && !isRedirect && (response.StatusCode < 200 || response.StatusCode >= 300 || blocked) {
		failure := d.catalogResponseError(request, response, data)
		d.recordDiagnostic(diagnosticEvent{
			Level:        "error",
			Event:        "fetch.status",
			Source:       input.Label,
			Host:         request.URL.Host,
			HTTPStatus:   response.StatusCode,
			CFRay:        response.Header.Get("cf-ray"),
			ResponseType: response.Header.Get("content-type"),
			Message:      PublicError(failure).Error(),
		})
		return result, failure
	}
	if oversized {
		return HTTPResponse{Oversized: true}, fmt.Errorf("%s返回的数据过大或读取失败", input.Label)
	}
	return result, nil
}

func (d *Downloader) statePath(name string) (string, error) {
	if name == "" || name == "." || name == ".." || name != filepath.Base(name) {
		return "", errors.New("站源状态名无效")
	}
	return filepath.Join(d.cfg.dataDir, name), nil
}

func (d *Downloader) LoadState(name string) ([]byte, error) {
	path, err := d.statePath(name)
	if err != nil {
		return nil, err
	}
	if d.cfg.dataDir == "" {
		return nil, nil
	}
	file, err := os.Open(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	return io.ReadAll(io.LimitReader(file, 1<<20))
}

func (d *Downloader) SaveState(name string, data []byte) error {
	path, err := d.statePath(name)
	if err != nil {
		return err
	}
	if d.cfg.dataDir == "" {
		return errors.New("应用数据目录无效")
	}
	if len(data) == 0 {
		if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		return nil
	}
	if err := os.MkdirAll(d.cfg.dataDir, 0o700); err != nil {
		return err
	}
	return nativeDownloadWrite(path, data)
}

type reservation struct {
	release func()
	timer   *time.Timer
	stop    func() bool
}

func (d *Downloader) directClient() *http.Client {
	d.directMu.Lock()
	defer d.directMu.Unlock()
	if d.direct != nil {
		return d.direct
	}
	if d.client != nil && d.client.Transport != nil {
		if _, production := d.client.Transport.(*huangguoBrowserTransport); !production {
			d.direct = &http.Client{Transport: d.client.Transport, Timeout: 45 * time.Second}
			return d.direct
		}
	}
	var proxy func(*http.Request) (*url.URL, error)
	if d.proxyRouter != nil {
		proxy = d.proxyRouter.proxy
	}
	transport := newCoreTransport(proxy, d.cfg.InsecureTLS)
	d.direct = &http.Client{
		Transport: transport,
		Timeout:   45 * time.Second,
		CheckRedirect: func(request *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return errors.New("站源接口重定向次数过多")
			}
			return nil
		},
	}
	return d.direct
}

const ProviderMaxBodyBytes = 20 * 1024 * 1024

const ProviderTimeout = 12 * time.Second

const reservationLifetime = time.Minute

func (d *Downloader) Retries() int { return d.cfg.Retries }

func (d *Downloader) MaxPages() int { return d.cfg.MaxPagesPerSort }

func (d *Downloader) Reserve(ctx context.Context, address, lane string) (uint64, error) {
	release := func() {}
	if lane != "" {
		ctx = context.WithValue(ctx, requestLaneKey{}, lane)
	}
	if d.limiter != nil {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
		if err != nil {
			return 0, err
		}
		if release, err = d.limiter.acquire(ctx, request); err != nil {
			return 0, err
		}
	}
	d.reserveMu.Lock()
	d.reserveNext++
	ticket := d.reserveNext
	if d.reservations == nil {
		d.reservations = map[uint64]reservation{}
	}
	d.reservations[ticket] = reservation{release: release}
	d.reserveMu.Unlock()

	expire := func() {
		d.ReleaseReservation(ticket)
	}
	timer := time.AfterFunc(reservationLifetime, expire)
	stop := context.AfterFunc(ctx, expire)

	d.reserveMu.Lock()
	if current, exists := d.reservations[ticket]; exists {
		current.timer = timer
		current.stop = stop
		d.reservations[ticket] = current
	} else {
		timer.Stop()
		stop()
	}
	d.reserveMu.Unlock()
	return ticket, nil
}

func (d *Downloader) ReleaseReservation(ticket uint64) {
	if ticket == 0 {
		return
	}
	if release, reserved := d.takeReservation(ticket); reserved {
		release()
	}
}

func (d *Downloader) takeReservation(ticket uint64) (func(), bool) {
	d.reserveMu.Lock()
	entry, reserved := d.reservations[ticket]
	delete(d.reservations, ticket)
	d.reserveMu.Unlock()
	if !reserved {
		return nil, false
	}
	if entry.timer != nil {
		entry.timer.Stop()
	}
	if entry.stop != nil {
		entry.stop()
	}
	return entry.release, true
}

func (d *Downloader) PreferredSite(source string) string {
	d.providerMu.Lock()
	defer d.providerMu.Unlock()
	return d.providerHosts[source]
}

func (d *Downloader) RememberSite(source, site string) {
	d.providerMu.Lock()
	defer d.providerMu.Unlock()
	if d.providerHosts == nil {
		d.providerHosts = map[string]string{}
	}
	d.providerHosts[source] = site
}

func (d *Downloader) BaseURL(source string) string { return d.providerBaseURL(source) }
