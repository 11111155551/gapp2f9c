package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Config struct {
	dataDir         string
	cacheDir        string
	MaxPagesPerSort int
	PageSize        int
	Retries         int
	InsecureTLS     bool
}

type Downloader struct {
	rankings           rankingCache
	cfg                Config
	client             *http.Client
	reserveMu          sync.Mutex
	reserveNext        uint64
	reservations       map[uint64]reservation
	providerMu         sync.Mutex
	providerHosts      map[string]string
	providersMu        sync.Mutex
	providers          map[string]Provider
	providerRevisions  map[string]uint64
	limiter            *requestLimiter
	proxyRouter        *proxyRouter
	directMu           sync.Mutex
	direct             *http.Client
	diagnostics        *diagnosticLog
	disableHLSAdFilter atomic.Bool
	incognito          atomic.Value
	// 出站被站点风控（403/CF 挑战/重置）时回调代理内核记账、退出优选队首。
	// 由 engine 装配时绑到 proxyAgent.reportOutboundBlocked；为空表示不记。
	onOutboundBlocked func(host string)
	// 直连被重置/超时的元信息 GET（非 /api/ 端点）负缓存：短时间内跳过重复重拉。
	failCacheMu sync.Mutex
	failCache   map[string]time.Time
	// 诊断/代理日志总开关，默认开；关闭后不写 app.log、不记代理内存日志。
	loggingEnabled atomic.Bool
}

func (d *Downloader) filterHLSAdsEnabled() bool {
	return d == nil || !d.disableHLSAdFilter.Load()
}

func (d *Downloader) loggingOn() bool {
	return d == nil || d.loggingEnabled.Load()
}

func (d *Downloader) setLogging(on bool) {
	if d == nil {
		return
	}
	d.loggingEnabled.Store(on)
}

func DefaultConfig() Config { return Config{MaxPagesPerSort: 50, PageSize: 30, Retries: 2} }

type LibraryDrama struct {
	MetadataSchema int      `json:"metadataSchema"`
	ID             string   `json:"id"`
	Source         string   `json:"source"`
	SourceID       string   `json:"sourceId"`
	Title          string   `json:"title"`
	Description    string   `json:"description"`
	Cover          string   `json:"cover"`
	Episodes       int      `json:"episodes"`
	Category       string   `json:"category"`
	VIP            *bool    `json:"vip"`
	Heat           string   `json:"heat,omitempty"`
	Views          string   `json:"views,omitempty"`
	OnlineDate     string   `json:"onlineDate,omitempty"`
	Score          string   `json:"score,omitempty"`
	Tags           []string `json:"tags,omitempty"`
	ReleaseStatus  string   `json:"releaseStatus,omitempty"`
	Badge          string   `json:"badge,omitempty"`
}

type nativeInput struct {
	Message         string                  `json:"message"`
	SystemProxy     nativeSystemProxy       `json:"systemProxy"`
	Settings        nativeResourceSettings  `json:"settings"`
	JobIDs          []string                `json:"jobIds"`
	PlaybackSession string                  `json:"playbackSession"`
	StartMS         int64                   `json:"startMs"`
	DurationMS      int64                   `json:"durationMs"`
	Board           string                  `json:"board"`
	Entries         []nativeDownloadEpisode `json:"entries"`
	JobID           string                  `json:"jobId"`
	Command         string                  `json:"command"`
	Action          string                  `json:"action"`
	Directory       string                  `json:"directory"`
	Cache           string                  `json:"cache"`
	Downloads       string                  `json:"downloads"`
	Source          string                  `json:"source"`
	Page            int                     `json:"page"`
	Query           string                  `json:"query"`
	Category        string                  `json:"category"`
	Drama           LibraryDrama            `json:"drama"`
	Chapter         Chapter                 `json:"chapter"`
	Index           int                     `json:"index"`
	Quality         int                     `json:"quality"`
	Session         string                  `json:"session"`
	Sequence        int64                   `json:"sequence"`
	Force           bool                    `json:"force"`
	Bundled         bool                    `json:"bundled"`
	Version         string                  `json:"version"`
	Since           string                  `json:"since"`
	Account         json.RawMessage         `json:"account"`
	Music           json.RawMessage         `json:"music"`
	// External 承载外部（Python/JS 爬虫）直接给出的直链 + 分段密钥 + 播放头，
	// 不经内置 provider 解析，复用原生 streamServer 起本地代理（openExternalCenc）。
	External        json.RawMessage         `json:"external"`
	Device          string                  `json:"device"`
	File            string                  `json:"file"`
	URL             string                  `json:"url"`
	Token           string                  `json:"token"`
	Incognito       string                  `json:"incognito"`
	Logging         *bool                   `json:"logging"`
	ProxyDirect     []string                `json:"proxyDirect"`
	ProxyProxy      []string                `json:"proxyProxy"`
	ProxyScene      string                  `json:"proxyScene"`
	Clear           bool                    `json:"clear"`
	Mihomo          mihomoSettings          `json:"mihomo"`
}

type nativeCatalogResult struct {
	Items       []LibraryDrama    `json:"items"`
	HasMore     bool              `json:"hasMore"`
	Page        int               `json:"page"`
	Warning     string            `json:"warning,omitempty"`
	LocalSearch bool              `json:"localSearch"`
	Fresh       bool              `json:"fresh"`
	CoverPaths  map[string]string `json:"coverPaths,omitempty"`
	saveError   error
}

type nativeEnvelope struct {
	OK      bool       `json:"ok"`
	Data    any        `json:"data,omitempty"`
	Error   string     `json:"error,omitempty"`
	Code    string     `json:"code,omitempty"`
	RetryAt *time.Time `json:"retryAt,omitempty"`
}

type nativePlan struct {
	ExpiresAt       int64             `json:"expiresAt,omitempty"`
	PrefetchedBytes int64             `json:"prefetchedBytes,omitempty"`
	DanmakuID       string            `json:"danmakuId,omitempty"`
	DanmakuLocal    bool              `json:"danmakuLocal,omitempty"`
	Local           bool              `json:"local"`
	Live            bool              `json:"live,omitempty"`
	URL             string            `json:"url"`
	RawURL          string            `json:"rawUrl,omitempty"`
	DecryptedURL    string            `json:"decryptedUrl,omitempty"`
	// LanURL 是局域网起源的喂流地址（投影可达），供 AvPlayer 走 AirPlay 外部拉流；
	// 为空表示本机无可达 LAN 地址，退回本机回环喂流。
	LanURL          string            `json:"lanUrl,omitempty"`
	Headers         map[string]string `json:"headers"`
	Key             string            `json:"decryptionKey,omitempty"`
	Quality         int               `json:"quality"`
	Qualities       []int             `json:"qualities"`
	Session         string            `json:"session,omitempty"`
	RouteIndex      int               `json:"routeIndex"`
	RouteCount      int               `json:"routeCount"`
}

type nativeSearchEntry struct {
	title string
	desc  string
	tags  []string
	text  string
}

type nativeEngine struct {
	settingsMu            sync.Mutex
	settings              nativeResourceSettings
	readMu                sync.Mutex
	reads                 map[string]nativeReadRequest
	readCount             int
	work                  map[string]bool
	downloads             *nativeDownloads
	downloader            *Downloader
	directory             string
	cacheDirectory        string
	defaultDownloads      string
	mu                    sync.Mutex
	installIDMu           sync.Mutex
	catalogs              map[string][]LibraryDrama
	catalogIndex          map[string]map[string]int
	catalogStates         map[string]nativeCatalogState
	categoryOptions       map[string][]Category
	categoryVersions      map[string]string
	providerStates        map[string]json.RawMessage
	providerStatesSaved   []byte
	recommendations       map[string]nativeRecommendationState
	incognitoSources      map[string]bool
	catalogSaveError      error
	catalogSaveErrVersion uint64
	catalogDiskVersion    uint64
	catalogWrittenVersion uint64
	catalogWriteMu        sync.Mutex
	catalogFlushMu        sync.Mutex
	catalogFlushToken     uint64
	catalogFlushTimer     *time.Timer
	searchCacheMu         sync.RWMutex
	searchCache           map[string]nativeSearchEntry
	covers                *nativeCoverCache
	stream                *nativeStreamServer
	cast                  nativeCast
	playbacks             map[string]nativePlaybackChoice
	playbackMu            sync.Mutex
	playbackSequence      int64
	playbackCancel        context.CancelFunc
	sourceCatalogMu       sync.Mutex
	sourceCatalogs        map[string]chan struct{}
	mihomoOnce            sync.Once
	mihomoManager         *mihomoManager
	proxyAgentOnce        sync.Once
	proxyAgentManager     *proxyAgent
}

var nativeState struct {
	sync.Mutex
	engine *nativeEngine
}

func NativeText(value any) string {
	switch v := value.(type) {
	case string:
		return strings.TrimSpace(v)
	case map[string]any:
		for _, key := range []string{"url", "src", "cover", "image", "pic"} {
			if text := NativeText(v[key]); text != "" {
				return text
			}
		}
	case []any:
		for _, entry := range v {
			if text := NativeText(entry); text != "" {
				return text
			}
		}
	case json.Number:
		return string(v)
	case float64:
		return strconv.Itoa(int(v))
	case int:
		return strconv.Itoa(v)
	}
	return ""
}

func NativeNormalize(drama Drama) LibraryDrama {
	cover := ""
	for _, value := range []any{drama.Cover, drama.CoverURL, drama.CoverURLSnake, drama.Image, drama.ImageURL, drama.ImageURLSnake, drama.Img, drama.Pic, drama.Picture, drama.Poster, drama.Thumb, drama.Thumbnail} {
		candidate := NativeText(value)
		if strings.HasPrefix(candidate, "//") {
			candidate = "https:" + candidate
		}
		if IsProviderHTTPMediaURL(candidate) {
			cover = candidate
			break
		}
	}
	episodes := 0
	for _, value := range []any{drama.TotalEpisode, drama.TotalEpisodeSnake, drama.EpisodeCount, drama.EpisodeCountSnake, drama.ChapterCount, drama.ChapterCountSnake, drama.Total, drama.Episodes} {
		if count, _ := strconv.Atoi(NativeText(value)); count > episodes {
			episodes = count
		}
	}
	source, sourceID, _ := SplitProviderDramaID(drama.ID)
	return LibraryDrama{MetadataSchema: 1, ID: drama.ID, Source: source, SourceID: sourceID, Title: drama.DisplayTitle(),
		Description: FirstNonEmpty(drama.Desc, drama.Intro), Cover: cover, Episodes: episodes,
		Category: nativeDramaCategory(drama), VIP: drama.VIP,
		Heat: drama.Heat, Views: drama.Views, OnlineDate: ProviderReleaseDate(drama.OnlineDate), Score: NativeDramaScore(drama.Score),
		Tags: append([]string(nil), drama.Tags...), ReleaseStatus: drama.ReleaseStatus, Badge: drama.Badge}
}

func NativeDramaScore(score string) string {
	score = strings.TrimSpace(strings.TrimSuffix(strings.TrimPrefix(strings.TrimSpace(score), "评分"), "分"))
	value, err := strconv.ParseFloat(score, 64)
	if err != nil || !(value > 0 && value <= 10) {
		return ""
	}
	return strconv.FormatFloat(value, 'f', 1, 64)
}

func nativeDramaCategory(drama Drama) string {
	category := FirstNonEmpty(drama.CategoryName, drama.CategoryNameSnake, drama.TypeName, drama.TypeNameSnake, drama.SortName, drama.SortNameSnake, drama.Category)
	if category != "" {
		return category
	}
	switch drama.ChannelName {
	case "真人剧", "短剧", "漫剧", "AI 剧", "AI剧", "AI 短剧", "AI 漫剧", "AI 换脸", "AI 魔改":
		return drama.ChannelName
	}
	return ""
}

func newNativeEngine(directory, cache, downloads string) (*nativeEngine, error) {
	if !filepath.IsAbs(directory) {
		return nil, errors.New("应用数据目录无效")
	}
	if !filepath.IsAbs(cache) {
		return nil, errors.New("应用缓存目录无效")
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(cache, 0700); err != nil {
		return nil, err
	}
	moveLegacyNativeCache(directory, cache)
	cfg := DefaultConfig()
	cfg.dataDir = directory
	cfg.cacheDir = cache
	router := &proxyRouter{}
	d := &Downloader{cfg: cfg, providerHosts: map[string]string{}, proxyRouter: router,
		limiter: newRequestLimiter(3, 0), diagnostics: newDiagnosticLog(directory),
		failCache: map[string]time.Time{}}
	d.loggingEnabled.Store(true)
	router.record = d.recordDiagnostic
	transport := newCoreTransport(router.proxy, cfg.InsecureTLS)
	cdn := newCDNTransport(transport, newDNSResolver(transport))
	d.client = &http.Client{Transport: newHuangguoBrowserTransport(cdn, d), Timeout: 45 * time.Second,
		CheckRedirect: func(request *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return errors.New("站源重定向次数过多")
			}
			if len(via) > 0 && !strings.EqualFold(request.URL.Host, via[0].URL.Host) {
				request.Header.Del("X-Preview-Token")
			}
			return nil
		}}
	engine := &nativeEngine{downloader: d, directory: directory, cacheDirectory: cache, defaultDownloads: nativeDefaultDownloads(directory), catalogs: map[string][]LibraryDrama{}, catalogStates: map[string]nativeCatalogState{}}
	if filepath.IsAbs(downloads) {
		engine.defaultDownloads = filepath.Clean(downloads)
	}
	router.mihomo = engine.mihomo().proxyURL
	// 模块请求被站点 CF 风控时，回调代理内核给当前节点记一次风控、退出优选队首。
	d.onOutboundBlocked = func(host string) {
		engine.proxyAgent().reportOutboundBlocked(host)
	}
	d.loadModules()
	engine.loadResourceSettings()
	engine.mihomoAutoStart()
	// 启动快照：记下持久化的连接方式、代理地址和代理状态，方便在调试日记里
	// 判断是不是残留了死本地代理路由（旧版本被后台杀掉后容易留下 manual 死端口）。
	if agent := engine.proxyAgent(); agent != nil {
		agent.mu.Lock()
		enabled := agent.settings.Enabled
		port := agent.settings.Port
		nodeCount := len(agent.settings.Nodes)
		agent.mu.Unlock()
		d.recordDiagnostic(diagnosticEvent{
			Level: "info", Event: "proxy.boot",
			Message: fmt.Sprintf("连接方式=%s 代理地址=%s 代理开关=%v 端口=%d 节点数=%d",
				engine.settings.ProxyMode, engine.settings.ProxyURL, enabled, port, nodeCount),
		})
	}
	go engine.resumeProxyAgent()
	engine.covers = newNativeCoverCache(cache, d)
	var initGroup sync.WaitGroup
	initGroup.Add(3)
	go func() {
		defer initGroup.Done()
		d.loadRankingCache()
	}()
	go func() {
		defer initGroup.Done()
		engine.loadCatalogCache()
	}()
	go func() {
		defer initGroup.Done()
		engine.downloads = newNativeDownloads(engine)
	}()
	initGroup.Wait()
	go engine.covers.scan()
	return engine, nil
}

// saveNativeCrash 把 Go 核心 panic 按与 Dart 层相同的格式落盘到
// <数据目录>/crash/，由 Dart 层下次启动统一静默上报。失败静默。
func saveNativeCrash(recovered any) {
	defer func() { _ = recover() }()
	nativeState.Lock()
	engine := nativeState.engine
	nativeState.Unlock()
	if engine == nil || engine.directory == "" {
		return
	}
	dir := filepath.Join(engine.directory, "crash")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return
	}
	lines := strings.Split(string(debug.Stack()), "\n")
	if len(lines) > 30 {
		lines = lines[:30]
	}
	stack := strings.Join(lines, "\n")
	head := stack
	if len(lines) > 5 {
		head = strings.Join(lines[:5], "\n")
	}
	sum := sha256.Sum256([]byte("go-panic\n" + head))
	fingerprint := hex.EncodeToString(sum[:])
	name := fmt.Sprintf("pending-%d-%s.json", time.Now().UnixMilli(), fingerprint[:12])
	if _, err := os.Stat(filepath.Join(dir, name)); err == nil {
		return
	}
	payload := map[string]any{
		"version":     "",
		"platform":    runtime.GOOS,
		"osVersion":   runtime.GOARCH,
		"source":      "go-core",
		"type":        "panic",
		"message":     fmt.Sprint(recovered),
		"stack":       stack,
		"fingerprint": fingerprint,
		"time":        time.Now().UTC().Format(time.RFC3339),
	}
	data, err := json.Marshal(payload)
	if err != nil {
		return
	}
	_ = os.WriteFile(filepath.Join(dir, name), data, 0600)
}

func NativeRequest(raw string) (result string) {
	defer func() {
		if recovered := recover(); recovered != nil {
			saveNativeCrash(recovered)
			result = `{"ok":false,"error":"本地核心处理失败，请重试"}`
		}
	}()
	input := nativeInput{Settings: defaultResourceSettings()}
	if len(raw) > 1<<20 || json.Unmarshal([]byte(raw), &input) != nil {
		return `{"ok":false,"error":"请求格式无效"}`
	}
	data, err := nativeDispatch(input)
	envelope := nativeEnvelope{OK: err == nil}
	if err != nil {
		envelope.Error = PublicError(err).Error()
		if errors.Is(err, errNativeLocalFile) {
			envelope.Code = "local_media"
		}
		if errors.Is(err, ErrSourceLogin) {
			envelope.Code = "source_login"
		}
		if errors.Is(err, ErrSourceUnavailable) {
			envelope.Code = "source_unavailable"
		}
		var backoff *RequestBackoff
		if errors.As(err, &backoff) {
			envelope.Code = "source_blocked"
			until := backoff.until
			envelope.RetryAt = &until
		}
	} else {
		envelope.Data = data
	}
	body, marshalErr := json.Marshal(envelope)
	if marshalErr != nil {
		return `{"ok":false,"error":"无法读取站源返回的数据"}`
	}
	return string(body)
}

func nativeDispatch(input nativeInput) (any, error) {
	if err := nativeAuthorizeInput(input); err != nil {
		return nil, err
	}
	nativeState.Lock()
	if input.Action == "initialize" {
		if nativeState.engine == nil {
			engine, err := newNativeEngine(input.Directory, input.Cache, input.Downloads)
			if err != nil {
				nativeState.Unlock()
				return nil, err
			}
			nativeState.engine = engine
		}
		engine := nativeState.engine
		nativeState.Unlock()
		return map[string]any{"version": "0.2.17", "standalone": true, "sources": engine.sourceList()}, nil
	}
	engine := nativeState.engine
	nativeState.Unlock()
	if engine == nil {
		return nil, errors.New("应用核心尚未就绪，请重新打开应用")
	}
	if validIncognitoMode(input.Incognito) {
		engine.syncIncognito(input.Incognito, input.Action == "setIncognito" && input.Clear)
	}
	if engine.downloader != nil && input.Logging != nil {
		engine.downloader.setLogging(*input.Logging)
	}
	if input.Action == "setIncognito" {
		if !validIncognitoMode(input.Incognito) {
			return nil, errors.New("无痕模式无效")
		}
		return true, nil
	}
	if input.Action == "setLogging" {
		return true, nil
	}
	duration := 60 * time.Second
	if input.Action == "mihomoDownload" {
		duration = 5 * time.Minute
	} else if input.Action == "moveDownloads" || input.Action == "deleteAllData" {
		duration = 10 * time.Minute
	} else if input.Action == "cacheDownloadDanmaku" {
		duration = 2 * time.Minute
	} else if input.Action == "danmaku" {
		duration = 10 * time.Second
	} else if input.Action == "preload" {
		duration = 15 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), duration)
	defer cancel()
	if input.Action == "danmaku" || input.Action == "preload" || input.Session != "" && (input.Action == "catalog" || input.Action == "categories" || input.Action == "suggestions" || input.Action == "recommendations" || input.Action == "metadata") {
		work, finish, err := engine.beginRead(ctx, input)
		if err != nil {
			return nil, err
		}
		defer finish()
		ctx = work
	}
	switch input.Action {
	case "recordVideoDiagnostic":
		if engine.downloader == nil || engine.downloader.diagnostics == nil ||
			!engine.downloader.loggingOn() ||
			engine.downloader.incognitoMode() == "all" ||
			(input.Source != "" && engine.downloader.isIncognito(input.Source)) {
			return true, nil
		}
		message := Truncate(redactErrorString(input.Message), 4096)
		return true, engine.downloader.diagnostics.write(diagnosticEvent{
			Event: "video.decoder", Level: "info", Source: input.Source, Message: message,
		})
	case "updateSystemProxy":
		return true, engine.updateSystemProxy(input.SystemProxy)
	case "resetNetwork":
		engine.resetNetwork()
		return true, nil
	case "resourceSettings":
		return engine.resourceSettings(), nil
	case "saveResourceSettings":
		return engine.saveResourceSettings(input.Settings)
	case "proxyAgent":
		return engine.proxyAgentAction(input)
	case "mihomoStatus":
		return engine.mihomo().status(ctx), nil
	case "mihomoDownload":
		if err := engine.mihomo().downloadKernel(ctx); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoDeleteKernel":
		if err := engine.mihomo().deleteKernel(); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoSaveSettings":
		if err := engine.mihomo().saveSettings(input.Mihomo); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoUpdateSubscription":
		if err := engine.mihomo().updateSubscription(ctx); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoLocalConfig":
		return map[string]any{"text": engine.mihomo().localConfigText()}, nil
	case "mihomoSaveLocalConfig":
		if err := engine.mihomo().saveLocalConfig(ctx, input.Message); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoStart":
		if err := engine.mihomo().start(ctx); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoStop":
		if err := engine.mihomo().stop(); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoGroups":
		groups, err := engine.mihomo().groups(ctx)
		return map[string]any{"items": groups}, err
	case "mihomoSelect":
		if err := engine.mihomo().selectNode(ctx, input.Source, input.Query); err != nil {
			return nil, err
		}
		return engine.mihomo().status(ctx), nil
	case "mihomoDelay":
		delays, err := engine.mihomo().delayTest(ctx, input.Source)
		return map[string]any{"delays": delays}, err
	case "controlDownloadBatch":
		return engine.downloads.controlBatch(ctx, input.JobIDs, input.Command)
	case "preload":
		return engine.nativePreload(ctx, input)
	case "danmaku":
		return engine.nativeDanmaku(ctx, input)
	case "cancelRead":
		engine.cancelRead(input)
		return true, nil
	case "recommendations":
		return engine.nativeRecommendations(ctx, input)
	case "cachedRecommendations":
		return engine.cachedRecommendations(nativeActionSource(input), input.Category)
	case "modules":
		items, err := engine.modules()
		return map[string]any{"items": items}, err
	case "moduleIndex":
		return engine.moduleStore(ctx, input.URL)
	case "prepareModule":
		return engine.prepareModule(ctx, input.File, input.URL, input.Source, input.Bundled)
	case "installModule":
		return engine.installModule(input.Token)
	case "catvodSites":
		return engine.catvodSites(ctx, input.URL, input.Message)
	case "prepareCatvod":
		return engine.prepareCatvodSite(ctx, input.Account)
	case "catvodRefresh":
		if input.Source != "" {
			result, err := engine.catvodRefresh(ctx, input.Source, input.Force)
			return map[string]any{"items": []catvodRefreshResult{result},
				"sources": engine.sourceList()}, err
		}
		return engine.catvodRefreshAll(ctx, input.Force)
	case "lxInit":
		return engine.nativeLxInit(ctx, input.Music)
	case "lxRequest":
		return engine.nativeLxRequest(ctx, input.Music)
	case "exportModule":
		return engine.exportModule(input.Source)
	case "exportModulePackage":
		return engine.exportModulePackage(input.Token)
	case "uninstallModule":
		return engine.uninstallModule(input.Source)
	case "updateBundledModules":
		return engine.updateBundledModules(ctx)
	case "sourceDevices":
		return engine.sourceDevices(ctx, nativeActionSource(input), input.Command == "register")
	case "soraniAccount", "sourceAccount":
		return engine.sourceAccount(ctx, nativeActionSource(input), input.Command, input.Account)
	case "moduleCookies":
		if input.Clear {
			sharedModuleCookies.replace(nil)
			return sharedModuleCookies.snapshot(), nil
		}
		if len(input.Account) > 0 {
			var entries map[string]string
			if err := json.Unmarshal(input.Account, &entries); err != nil {
				return nil, err
			}
			sharedModuleCookies.replace(entries)
		}
		return sharedModuleCookies.snapshot(), nil
	case "moduleUserAgents":
		if input.Clear {
			sharedModuleUserAgents.replace(nil)
			return sharedModuleUserAgents.snapshot(), nil
		}
		if len(input.Account) > 0 {
			var entries map[string]string
			if err := json.Unmarshal(input.Account, &entries); err != nil {
				return nil, err
			}
			sharedModuleUserAgents.replace(entries)
		}
		return sharedModuleUserAgents.snapshot(), nil
	case "rankingBoards":
		boards := []RankingBoard{}
		for _, board := range allRankingBoards() {
			if nativeSourceAvailable(board.Source) {
				boards = append(boards, board)
			}
		}
		return map[string]any{"items": boards}, nil
	case "rankings":
		return engine.nativeRanking(ctx, input)
	case "suggestions":
		items, err := engine.suggestions(ctx, nativeActionSource(input), input.Query)
		return map[string]any{"items": items}, err
	case "downloadDirectory":
		engine.downloads.mu.Lock()
		root := engine.downloads.root
		engine.downloads.mu.Unlock()
		return map[string]string{"directory": root}, nil
	case "storage":
		return engine.storage()
	case "installId":
		id, err := engine.installID()
		return map[string]string{"id": id}, err
	case "cache":
		return map[string]int64{"bytes": engine.cacheBytes()}, nil
	case "clearCache":
		return true, engine.clearCache()
	case "deleteAllData":
		leftover, err := engine.deleteAllData()
		return map[string]any{"leftover": leftover}, err
	case "moveDownloads":
		leftover, reason, err := engine.moveDownloads(ctx, input.Directory)
		return map[string]string{"leftover": leftover, "leftoverReason": reason}, err
	case "workLease":
		count, err := engine.workLease(input.JobID, input.Command)
		return map[string]int{"count": count}, err
	case "downloads":
		return engine.downloads.snapshotSince(input.Since)
	case "enqueueDownloads":
		added, err := engine.downloads.enqueueContext(ctx, input)
		return map[string]int{"added": added}, err
	case "controlDownloads":
		return true, engine.downloads.control(input.JobID, input.Command)
	case "beginConversion":
		return engine.downloads.beginConversion(input.JobID)
	case "finishConversion":
		return true, engine.downloads.finishConversion(input.JobID, input.Command, input.DurationMS)
	case "cacheDownloadDanmaku":
		return engine.cacheDownloadDanmaku(ctx, input.JobID, input.DurationMS)
	case "localPlayback":
		plan, _, err := engine.downloads.localPlan(input.Drama.ID, input.Index)
		if err == nil {
			plan = engine.attachLocalPlayback(ctx, plan, input.Drama.ID, input.Index)
		}
		return plan, err
	case "catalog":
		return engine.nativeCatalog(ctx, input)
	case "cached":
		if !ValidNativeCategory(canonicalProviderSource(input.Source), input.Category) {
			return nil, errors.New("内容分类无效")
		}
		return engine.nativeCached(nativeCatalogKey(input.Source, input.Category)), nil
	case "categories":
		items, err := engine.nativeCategories(ctx, input.Source, input.Force)
		return map[string]any{"items": items}, err
	case "cover":
		return engine.loadCover(ctx, input.Drama, input.Force)
	case "prepareCover":
		return engine.prepareCover(ctx, input.Drama)
	case "detail":
		return engine.nativeDetail(ctx, input.Drama)
	case "seasons":
		return engine.nativeSeasons(ctx, input.Drama)
	case "metadata":
		return engine.nativeMetadata(ctx, input.Drama)
	case "followCheck":
		return engine.nativeFollowCheck(ctx, input.Drama, input.Force)
	case "followSeasons":
		return engine.nativeFollowSeasons(ctx, input.Drama, input.Force)
	case "resolve", "fallback":
		playback, finish, err := engine.nativeBeginPlayback(ctx, input.Sequence)
		if err != nil {
			return nil, err
		}
		defer finish()
		if input.Action == "fallback" {
			return engine.nativeNextPlayback(playback, input.Session)
		}
		return engine.nativeResolve(playback, input)
	case "openExternalCenc":
		return engine.nativeOpenExternalPlayback(ctx, input)
	case "cancelPlayback":
		engine.nativeCancelPlayback(input.Sequence)
		return true, nil
	case "release":
		engine.nativeReleasePlayback(input.Session)
		return true, nil
	case "cast":
		return engine.nativeCast(ctx, input)
	case "checkUpdate":
		return engine.checkUpdate(ctx, input.Version)
	case "resolveUpdateDownload":
		resolved, err := engine.resolveUpdateDownload(ctx, input.URL)
		if err != nil {
			return nil, err
		}
		return map[string]string{"url": resolved}, nil
	case "reportUsage":
		return true, engine.reportUsage(ctx, input.Version)
	default:
		return nil, errors.New("不支持的应用操作")
	}
}

func (engine *nativeEngine) nativeCatalog(ctx context.Context, input nativeInput) (nativeCatalogResult, error) {
	source := canonicalProviderSource(input.Source)
	if !registeredProviderSource(source) {
		return nativeCatalogResult{}, errors.New("请选择有效站源")
	}
	category := strings.TrimSpace(input.Category)
	if !ValidNativeCategory(source, category) {
		return nativeCatalogResult{}, errors.New("内容分类无效")
	}
	cacheKey := nativeCatalogKey(source, category)
	if err := ctx.Err(); err != nil {
		return nativeCatalogResult{}, err
	}
	page := max(1, input.Page)
	query := strings.TrimSpace(input.Query)
	if query == "" && !engine.downloader.isIncognito(source) {
		if retried, err := engine.retryCatalogSave(); retried {
			cached := engine.nativeCached(cacheKey)
			if err != nil || len(cached.Items) > 0 {
				return cached, nil
			}
		}
	}
	if query == "" && page == 1 && !input.Force {
		if cached := engine.nativeCached(cacheKey); cached.Fresh {
			return cached, nil
		}
	}
	d := engine.downloader
	result := nativeCatalogResult{Items: []LibraryDrama{}, Page: page}
	registered, hasProvider := d.provider(source)
	if searcher, ok := providerAs[WarningSearcher](registered); ok && query != "" {
		items, more, warning, err := searcher.SearchWithWarning(ctx, page, query)
		if err != nil {
			return result, err
		}
		for _, drama := range items {
			result.Items = append(result.Items, NativeNormalize(drama))
		}
		result.Warning, result.HasMore = warning, more
		result.CoverPaths = engine.covers.cachedPaths(result.Items)
		return result, nil
	}
	if searcher, ok := providerAs[Searcher](registered); ok && query != "" {
		items, more, err := searcher.Search(ctx, page, query)
		if err != nil {
			return result, err
		}
		for _, drama := range items {
			result.Items = append(result.Items, NativeNormalize(drama))
		}
		result.HasMore = more
		result.CoverPaths = engine.covers.cachedPaths(result.Items)
		return result, nil
	}
	if query != "" {
		engine.mu.Lock()
		items := append([]LibraryDrama{}, engine.catalogs[source]...)
		engine.mu.Unlock()
		fields := strings.Fields(query)
		words := make([]string, len(fields))
		for index, word := range fields {
			words[index] = NativeSearchText(word)
		}
		for _, item := range items {
			text := engine.dramaSearchText(item)
			matches := true
			for _, word := range words {
				if !strings.Contains(text, word) {
					matches = false
					break
				}
			}
			if matches {
				result.Items = append(result.Items, item)
			}
		}
		result.LocalSearch = true
		result.CoverPaths = engine.covers.cachedPaths(result.Items)
		return result, nil
	}
	unlock, lockErr := engine.lockSourceCatalog(ctx, source)
	if lockErr != nil {
		return nativeCatalogResult{}, lockErr
	}
	defer unlock()
	if err := ctx.Err(); err != nil {
		return result, err
	}
	var items []Drama
	var err error
	if !hasProvider {
		return result, errors.New("请选择有效站源")
	}
	descriptor := registered.Descriptor()
	allowEmptyCatalog := descriptor.AllowEmptyCatalog
	if descriptor.ContinuousFeed {
		engine.mu.Lock()
		known := make(map[string]bool, len(engine.catalogs[cacheKey]))
		for _, drama := range engine.catalogs[cacheKey] {
			known[drama.ID] = true
		}
		engine.mu.Unlock()
		ctx = context.WithValue(ctx, LibraryKnownKey{}, known)
		if page > 1 {
			ctx = context.WithValue(ctx, LibraryMoreKey{}, true)
		}
	}
	items, result.HasMore, err = registered.CatalogPage(ctx, page, category)
	if err != nil && len(items) == 0 {
		return result, err
	}
	if len(items) == 0 && page == 1 && !allowEmptyCatalog {
		return result, errors.New("站源暂未返回剧集，请稍后刷新")
	}
	if err != nil {
		result.Warning = PublicError(err).Error()
	}
	seen := map[string]bool{}
	for _, drama := range items {
		if drama.ID == "" || seen[drama.ID] {
			continue
		}
		seen[drama.ID] = true
		result.Items = append(result.Items, NativeNormalize(drama))
	}
	engine.saveCatalogCache(cacheKey, &result)
	result.CoverPaths = engine.covers.cachedPaths(result.Items)
	return result, nil
}

func (engine *nativeEngine) nativeDetail(ctx context.Context, drama LibraryDrama) (any, error) {
	source, sourceID, valid := SplitProviderDramaID(drama.ID)
	if !valid {
		return nil, errors.New("剧集信息无效，请刷新剧库")
	}
	p, ok := engine.downloader.provider(source)
	if !ok {
		return nil, errors.New("请选择有效站源")
	}
	var raw Drama
	var chapters []Chapter
	var playLines []PlayLine
	if detailer, ok := providerAs[LineDetailer](p); ok {
		var err error
		raw, playLines, err = detailer.DetailLines(ctx, sourceID)
		if err != nil {
			return nil, err
		}
		if len(playLines) > 0 {
			chapters = playLines[0].Chapters
		}
	} else {
		var err error
		raw, chapters, err = p.Detail(ctx, sourceID)
		if err != nil {
			return nil, err
		}
	}
	if len(chapters) == 0 {
		return nil, errors.New("该剧暂时没有可播放的分集")
	}
	if raw.ID == drama.ID {
		drama = MergeNativeDrama(drama, NativeNormalize(raw))
	}
	drama.Source, drama.SourceID, drama.Episodes = source, sourceID, len(chapters)
	if p.Descriptor().KeepDetailEpisodes {
		drama.Episodes = max(drama.Episodes, NativeNormalize(raw).Episodes)
	}
	warning := ""
	if err := engine.saveDetailMetadata(drama); err != nil {
		warning = err.Error()
	}
	result := map[string]any{"drama": drama, "chapters": chapters, "warning": warning}
	if len(playLines) > 1 {
		result["playLines"] = playLines
	}
	return result, nil
}

func (engine *nativeEngine) nativeResolve(ctx context.Context, input nativeInput) (nativePlan, error) {
	if _, _, valid := SplitProviderDramaID(input.Drama.ID); !valid {
		return nativePlan{}, errors.New("剧集信息无效")
	}
	if !input.Force && engine.downloads != nil {
		if plan, found, err := engine.downloads.localPlan(input.Drama.ID, input.Index); found || err != nil {
			if err == nil {
				plan = engine.attachLocalPlayback(ctx, plan, input.Drama.ID, input.Index)
			}
			return plan, err
		}
	}
	task := Task{DramaID: input.Drama.ID, DramaTitle: input.Drama.Title, Chapter: input.Chapter, Index: input.Index}
	media, err := engine.downloader.resolveProviderMedia(ctx, task)
	if err != nil {
		return nativePlan{}, err
	}
	choice := nativePlaybackChoices(media, input.Quality)
	choice.source = SourceFromDramaID(task.DramaID)
	if p, ok := engine.downloader.provider(choice.source); ok {
		if danmaku, ok := providerAs[DanmakuProvider](p); ok {
			if series, video, valid := danmaku.DanmakuIDs(task); valid {
				choice.danmakuSource, choice.danmakuSeries, choice.danmakuVideo = p.Descriptor().ID, series, video
			}
		}
	}
	return engine.nativeOpenPlayback(ctx, choice)
}
