package core

// FongMi 爬虫兼容（runtime: "catvod-js"）：JS 爬虫 + type4 JSON 接口站，
// 全端在 Go 核心内置 JS 引擎运行。Python（.py）爬虫由 Dart 侧
// AndroidSpiderService 交壳内内置引擎执行（安卓 Chaquopy、
// PC 内置离线包、iOS 内嵌 CPython）。
// Java jar（csp_*）爬虫与 CatVod index.js 形态接口已不支持，
// 分类/导入时明确报错，不静默丢站。Go 核心只负责配置分类，
// 不下载不执行 Python 爬虫。配置顶层 spider/jar、wallpaper、
// danmaku 等字段不读取。
// 爬虫原文存 main.js，加载时做 import/export 轻量变换并注入 catvod_shim.js，
// 适配成糖果标准模块函数，复用 jsProvider 实例池与 Provider 接口。
// 网络策略：爬虫域名事先未知，放开域名白名单，但只许公网标准端口
// （清单声明接口同源的非标准端口除外，见 catvodAddressFor），
// 禁内网/环回/本地服务端口（PublicNetworkOnly 在拨号层再验一遍）。

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	goruntime "runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/dop251/goja"
)

const (
	moduleRuntimeCatvod = "catvod-js"
	catvodConfigBytes   = 4 << 20
	catvodAsyncLimit    = 8
	catvodTimerLimit    = 64
)

//go:embed catvod_shim.js
var catvodShim string

// type4 适配器由糖果内置生成为模块 main.js，不下载第三方代码。
//
//go:embed catvod_type4.js
var catvodType4Adapter string

type ModuleCatvod struct {
	SiteKey     string          `json:"siteKey"`
	Type        int             `json:"type,omitempty"`
	PlayURL     string          `json:"playUrl,omitempty"`
	Categories  []string        `json:"categories,omitempty"`
	Ext         json.RawMessage `json:"ext,omitempty"`
	Searchable  int             `json:"searchable,omitempty"`
	QuickSearch int             `json:"quickSearch,omitempty"`
	Filterable  int             `json:"filterable,omitempty"`
	ConfigURL   string          `json:"configUrl,omitempty"`
	APIURL      string          `json:"apiUrl,omitempty"`
	CodeHash    string          `json:"codeHash,omitempty"`
	UpdatedAt   string          `json:"updatedAt,omitempty"`
}

var (
	catvodImportPattern  = regexp.MustCompile(`(?m)^[ \t]*import\s+(?:\{([^}]*)\}|\*\s+as\s+([A-Za-z_$][\w$]*)|([A-Za-z_$][\w$]*))\s+from\s+["']catvod["'];?[ \t]*$`)
	catvodSideImport     = regexp.MustCompile(`(?m)^[ \t]*import\s+["'][^"']+["'];?[ \t]*$`)
	catvodAssetsImport   = regexp.MustCompile(`(?m)^[ \t]*import\s+(?:\{([^}]*)\}|\*\s+as\s+([A-Za-z_$][\w$]*)|([A-Za-z_$][\w$]*))\s+from\s+["']assets://[^"']*["'];?[ \t]*$`)
	catvodAnyImport      = regexp.MustCompile(`(?m)^[ \t]*import\s+.*\sfrom\s+["'][^"']+["']`)
	catvodExportDefault  = regexp.MustCompile(`(?m)^([ \t]*)export\s+default\s+`)
	catvodExportNamed    = regexp.MustCompile(`(?m)^([ \t]*)export\s+((?:async\s+)?(?:class|function|const|let|var)\s)`)
	catvodExportList     = regexp.MustCompile(`(?m)^[ \t]*export\s*\{([^}]*)\};?[ \t]*$`)
	catvodAsyncGenerator = regexp.MustCompile(`\basync\s*\*\s*`)
	catvodYield          = regexp.MustCompile(`(^|[^.\w$])yield\s+`)
)

// transformCatvodSpider 把 ESM 形态的爬虫改写成可在 goja 里求值的代码：
// import {...} from "catvod" 改为从 shim 取值，export default 改为赋值。
// 变换后仍有外部 import 说明是多文件爬虫，安装阶段直接报错。
func transformCatvodSpider(code string) (string, error) {
	// FongMi 内置库以 assets:// 引入（如 crypto-js），shim 已提供等价全局
	// （CryptoJS/req），副作用 import 直接去掉，具名/默认 import 绑到全局。
	code = catvodAssetsImport.ReplaceAllStringFunc(code, func(line string) string {
		parts := catvodAssetsImport.FindStringSubmatch(line)
		if parts[1] != "" {
			// 具名 import：绑到 shim 已提供的同名全局（CryptoJS/req 等），
			// 缺失时退到 CryptoJS 成员，避免名字未定义直接抛错。
			statements := []string{}
			for _, name := range strings.Split(parts[1], ",") {
				name = strings.TrimSpace(name)
				if name == "" {
					continue
				}
				source, local := name, name
				if alias := strings.Split(name, " as "); len(alias) == 2 {
					source = strings.TrimSpace(alias[0])
					local = strings.TrimSpace(alias[1])
				}
				statements = append(statements, "const "+local+
					" = globalThis["+strconv.Quote(source)+
					"] !== undefined ? globalThis["+strconv.Quote(source)+
					"] : (globalThis.CryptoJS || {})["+strconv.Quote(source)+"];")
			}
			return strings.Join(statements, "\n")
		}
		name := parts[2]
		if name == "" {
			name = parts[3]
		}
		if name != "" {
			return "const " + name + " = globalThis.CryptoJS;"
		}
		return ""
	})
	code = catvodSideImport.ReplaceAllString(code, "")
	code = catvodImportPattern.ReplaceAllStringFunc(code, func(line string) string {
		parts := catvodImportPattern.FindStringSubmatch(line)
		switch {
		case parts[1] != "":
			names := []string{}
			for _, name := range strings.Split(parts[1], ",") {
				name = strings.TrimSpace(name)
				if name == "" {
					continue
				}
				if alias := strings.Split(name, " as "); len(alias) == 2 {
					names = append(names, strings.TrimSpace(alias[0])+": "+strings.TrimSpace(alias[1]))
				} else {
					names = append(names, name)
				}
			}
			return "const {" + strings.Join(names, ", ") + "} = __catvod;"
		case parts[2] != "":
			return "const " + parts[2] + " = __catvod;"
		default:
			return "const " + parts[3] + " = __catvod.Spider;"
		}
	})
	if catvodAnyImport.MatchString(code) {
		return "", errors.New("该爬虫引用了外部文件，暂不支持多文件爬虫")
	}
	code = catvodExportList.ReplaceAllStringFunc(code, func(line string) string {
		parts := catvodExportList.FindStringSubmatch(line)
		statements := []string{}
		for _, name := range strings.Split(parts[1], ",") {
			name = strings.TrimSpace(name)
			if alias := strings.Split(name, " as "); len(alias) == 2 &&
				strings.TrimSpace(alias[1]) == "default" {
				statements = append(statements,
					"__catvodExports.default = "+strings.TrimSpace(alias[0])+";")
			}
		}
		return strings.Join(statements, "\n")
	})
	hasDefault := catvodExportDefault.MatchString(code)
	code = catvodExportDefault.ReplaceAllString(code, "${1}__catvodExports.default = ")
	// 旧式爬虫无默认导出，靠 export function __jsEvalReturn() 返回五入口对象。
	if !hasDefault && strings.Contains(code, "__jsEvalReturn") {
		code += "\n__catvodExports.default = __jsEvalReturn;\n"
	}
	code = catvodExportNamed.ReplaceAllString(code, "${1}${2}")
	// goja 不支持 async generator：降级为普通 async 函数，yield 改 await。
	// 流式读取本就不在 MVP 范围，降级只保证其余入口能加载运行。
	if catvodAsyncGenerator.MatchString(code) {
		code = catvodAsyncGenerator.ReplaceAllString(code, "async ")
		code = catvodYield.ReplaceAllString(code, "${1}await ")
	}
	// .wv.js / 旧式顶层函数形态：无默认导出时，在同一作用域捕获
	// homeContent 等入口与 routes/baseUrl，交给 shim 适配器。
	// typeof 对未声明名字安全；已声明的 const/let 到文件尾已初始化。
	code += `
if (!__catvodExports.default) {
  var __cvCaptured = {};
  if (typeof init === "function") __cvCaptured.init = init;
  if (typeof homeContent === "function") __cvCaptured.homeContent = homeContent;
  if (typeof homeVideoContent === "function") __cvCaptured.homeVideoContent = homeVideoContent;
  if (typeof categoryContent === "function") __cvCaptured.categoryContent = categoryContent;
  if (typeof detailContent === "function") __cvCaptured.detailContent = detailContent;
  if (typeof searchContent === "function") __cvCaptured.searchContent = searchContent;
  if (typeof playerContent === "function") __cvCaptured.playerContent = playerContent;
  if (typeof recommendContent === "function") __cvCaptured.recommendContent = recommendContent;
  if (typeof home === "function") __cvCaptured.home = home;
  if (typeof homeVod === "function") __cvCaptured.homeVod = homeVod;
  if (typeof category === "function") __cvCaptured.category = category;
  if (typeof detail === "function") __cvCaptured.detail = detail;
  if (typeof search === "function") __cvCaptured.search = search;
  if (typeof play === "function") __cvCaptured.play = play;
  if (typeof proxy === "function") __cvCaptured.proxy = proxy;
  if (typeof proxy2 === "function") __cvCaptured.proxy2 = proxy2;
  if (typeof localProxy === "function") __cvCaptured.localProxy = localProxy;
  if (typeof routes !== "undefined" && routes && typeof routes === "object") __cvCaptured.routes = routes;
  if (typeof baseUrl === "string") __cvCaptured.baseUrl = baseUrl;
  if (Object.keys(__cvCaptured).length > 0) __catvodExports.default = __cvCaptured;
}
`
	return code, nil
}

func catvodProgram(manifest ModuleManifest, code []byte) (*goja.Program, error) {
	transformed, err := transformCatvodSpider(string(code))
	if err != nil {
		return nil, err
	}
	// FongMi 的 init(extend) 永远收到字符串：配置里 ext 是对象时序列化为 JSON 文本。
	extend := `""`
	if manifest.Catvod != nil && manifest.Catvod.Type == 4 {
		// type4：接口地址与站点配置一并注入适配器 init。
		payload := map[string]any{
			"api": manifest.Catvod.APIURL, "playUrl": manifest.Catvod.PlayURL,
			"categories": manifest.Catvod.Categories,
			"filterable": manifest.Catvod.Filterable,
		}
		if len(manifest.Catvod.Ext) > 0 {
			var ext any
			if json.Unmarshal(manifest.Catvod.Ext, &ext) == nil {
				payload["ext"] = ext
			}
		}
		if raw, err := json.Marshal(payload); err == nil {
			if quoted, err := json.Marshal(string(raw)); err == nil {
				extend = string(quoted)
			}
		}
	} else if manifest.Catvod != nil && len(manifest.Catvod.Ext) > 0 {
		raw := strings.TrimSpace(string(manifest.Catvod.Ext))
		if strings.HasPrefix(raw, `"`) {
			extend = raw
		} else if quoted, err := json.Marshal(raw); err == nil {
			extend = string(quoted)
		}
	}
	siteKey := ""
	if manifest.Catvod != nil {
		siteKey = manifest.Catvod.SiteKey
	}
	siteKeyJSON, _ := json.Marshal(siteKey)
	wrapped := "(function(module, exports, host) {\nvar __cvSiteKey = " +
		string(siteKeyJSON) + ";\n" + catvodShim +
		"\nvar __catvodExports = {};\n(function() {\n" + transformed +
		"\n})();\nvar __cvDefault = __catvodExports.default;\n" +
		// CommonJS 形态：爬虫直接写 module.exports/exports 五入口。
		"if (!__cvDefault) {\n" +
		"  var __cvCandidates = [module.exports, exports];\n" +
		"  for (var __cvI = 0; __cvI < __cvCandidates.length; __cvI++) {\n" +
		"    var __cvCandidate = __cvCandidates[__cvI];\n" +
		"    if (__cvCandidate && (typeof __cvCandidate.homeContent === \"function\" ||\n" +
		"        typeof __cvCandidate.home === \"function\" ||\n" +
		"        typeof __cvCandidate.categoryContent === \"function\" ||\n" +
		"        typeof __cvCandidate.category === \"function\")) {\n" +
		"      __cvDefault = __cvCandidate; break;\n" +
		"    }\n" +
		"  }\n" +
		"}\nmodule.exports = __catvodAdapt(__cvDefault, " + extend + ");\n})"
	return goja.Compile(manifest.ID+"/"+moduleEntry, wrapped, true)
}

func (module *jsModule) isCatvod() bool {
	return module.manifest.Runtime == moduleRuntimeCatvod
}

// catvodAddress 是 catvod 模块的网络策略：任意公网域名，但禁内网/环回/
// 本地服务端口与认证信息。返回 dynamic=true 让拨号层走 PublicNetworkOnly，
// 防 DNS 解析到内网地址（重绑定）。
func catvodAddress(raw string) (bool, error) {
	return catvodAddressFor(raw, "")
}

// catvodAddressFor 在 catvodAddress 基础上放行站点清单声明的接口同源
// （scheme+host+port 完全一致）的非标准端口：FongMi/type4 接口常把
// api 放在自建服务器的非标准端口上，用户导入配置即明确声明该端点；
// 只放行这一个同源，其余任意端口仍拒绝，内网/环回判定不放宽。
func catvodAddressFor(raw, declaredAPI string) (bool, error) {
	address, err := url.Parse(raw)
	if err != nil || address.Scheme != "https" && address.Scheme != "http" ||
		address.Hostname() == "" {
		return false, errors.New("请求地址无效")
	}
	if address.User != nil {
		return false, errors.New("爬虫请求不能包含认证信息")
	}
	if !isStandardPort(strings.ToLower(address.Scheme), address.Port()) &&
		!sameDeclaredOrigin(address, declaredAPI) {
		return false, fmt.Errorf("爬虫仅允许访问标准端口，%s 已拒绝", address.Host)
	}
	hostname := strings.ToLower(address.Hostname())
	if hostname == "localhost" || strings.HasSuffix(hostname, ".local") ||
		strings.HasSuffix(hostname, ".internal") || strings.HasSuffix(hostname, ".lan") ||
		strings.HasSuffix(hostname, ".home") {
		return false, fmt.Errorf("爬虫不能访问本地地址 %s", hostname)
	}
	if ip := net.ParseIP(hostname); ip != nil &&
		(ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
			ip.IsLinkLocalMulticast() || ip.IsUnspecified() || ip.IsMulticast()) {
		return false, fmt.Errorf("爬虫不能访问内网地址 %s", hostname)
	}
	return true, nil
}

// sameDeclaredOrigin 请求地址与清单声明接口是否同源（scheme/host/port）。
func sameDeclaredOrigin(address *url.URL, declaredAPI string) bool {
	declared, err := url.Parse(strings.TrimSpace(declaredAPI))
	if err != nil || declared.Host == "" {
		return false
	}
	return strings.EqualFold(address.Scheme, declared.Scheme) &&
		strings.EqualFold(address.Host, declared.Host)
}

// ---- Promise 泵与异步宿主原语 ----

type catvodCompletion struct {
	deliver func()
}

type catvodTimer struct {
	id       int64
	deadline time.Time
	interval time.Duration
	fire     goja.Callable
}

type catvodRuntime struct {
	completions chan catvodCompletion
	semaphore   chan struct{}
	timers      map[int64]*catvodTimer
	nextTimer   int64
	// WebSocket 持续连接（net.connect），事件经 completions 投递。
	wsMu      sync.Mutex
	wsSockets map[int64]*catvodWSSocket
	nextWS    int64
}

func newCatvodRuntime() *catvodRuntime {
	return &catvodRuntime{
		completions: make(chan catvodCompletion, 64),
		semaphore:   make(chan struct{}, catvodAsyncLimit),
		timers:      map[int64]*catvodTimer{},
	}
}

var catvodAsyncInvoker = goja.MustCompile("catvod-invoker", `(function(exports) {
	return function(name, encoded, done) {
		var target = exports[name];
		if (typeof target !== "function") {
			done(JSON.stringify({error: "模块未导出函数 " + name}));
			return;
		}
		var result;
		try {
			result = target.apply(exports, JSON.parse(encoded));
		} catch (error) {
			done(JSON.stringify({error: String(error && error.message || error)}));
			return;
		}
		Promise.resolve(result).then(function(value) {
			done(JSON.stringify({value: value === undefined ? null : value}));
		}, function(error) {
			done(JSON.stringify({error: String(error && error.message || error)}));
		});
	};
})`, true)

type catvodCallResult struct {
	Value json.RawMessage `json:"value"`
	Error string          `json:"error"`
}

func (p *jsProvider) callAsync(ctx context.Context, instance *jsInstance,
	function string, result any, arguments ...any) error {
	return pumpAsync(ctx, instance, function, result, arguments...)
}

// pumpAsync 在 VM 线程上跑 Promise 泵：异步 fetch 在 goroutine 执行，
// 完成回调与定时器都回到泵里执行，保证 goja 只被单线程触碰。
// catvod 爬虫与落雪音源共用。
func pumpAsync(ctx context.Context, instance *jsInstance,
	function string, result any, arguments ...any) error {
	encoded, err := json.Marshal(arguments)
	if err != nil {
		return err
	}
	if instance.catvod == nil {
		instance.catvod = newCatvodRuntime()
	}
	runtime := instance.catvod
	settled := false
	var outcome catvodCallResult
	done := func(payload string) {
		if settled {
			return
		}
		settled = true
		_ = json.Unmarshal([]byte(payload), &outcome)
	}
	noop, _ := goja.AssertFunction(instance.vm.Get("__catvodNoop"))
	if noop == nil {
		noopValue, err := instance.vm.RunString("(function() {})")
		if err != nil {
			return err
		}
		noop, _ = goja.AssertFunction(noopValue)
		_ = instance.vm.Set("__catvodNoop", noopValue)
	}
	interrupted := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		instance.vm.Interrupt(ctx.Err())
		close(interrupted)
	})
	defer func() {
		if !stop() {
			<-interrupted
			instance.vm.ClearInterrupt()
		}
	}()
	if _, err := instance.invokeAsync(goja.Undefined(),
		instance.vm.ToValue(function), instance.vm.ToValue(string(encoded)),
		instance.vm.ToValue(done)); err != nil {
		return moduleError(ctx, err)
	}
	for !settled {
		// 先排空已完成回调与到期定时器，并借 noop 调用触发 goja 微任务队列。
		progressed := false
		for {
			select {
			case completion := <-runtime.completions:
				completion.deliver()
				progressed = true
			default:
				goto drained
			}
		}
	drained:
		now := time.Now()
		for id, timer := range runtime.timers {
			if !timer.deadline.After(now) {
				if timer.interval > 0 {
					timer.deadline = now.Add(timer.interval)
				} else {
					delete(runtime.timers, id)
				}
				if _, err := timer.fire(goja.Undefined()); err != nil {
					return moduleError(ctx, err)
				}
				progressed = true
			}
		}
		if _, err := noop(goja.Undefined()); err != nil {
			return moduleError(ctx, err)
		}
		if settled {
			break
		}
		if ctx.Err() != nil {
			instance.broken = true
			return ctx.Err()
		}
		var wait <-chan time.Time
		if len(runtime.timers) > 0 {
			nearest := time.Hour
			for _, timer := range runtime.timers {
				if remaining := time.Until(timer.deadline); remaining < nearest {
					nearest = remaining
				}
			}
			if nearest < 0 {
				nearest = 0
			}
			wait = time.After(nearest)
		}
		runtime.wsMu.Lock()
		wsActive := len(runtime.wsSockets)
		runtime.wsMu.Unlock()
		if !progressed && len(runtime.semaphore) == 0 &&
			len(runtime.timers) == 0 && wsActive == 0 {
			instance.broken = true
			return errors.New("脚本异步任务无进展（等待的 Promise 永不落定）")
		}
		select {
		case completion := <-runtime.completions:
			completion.deliver()
		case <-wait:
		case <-ctx.Done():
			instance.broken = true
			return ctx.Err()
		}
	}
	if outcome.Error != "" {
		return errors.New(outcome.Error)
	}
	if len(outcome.Value) == 0 {
		outcome.Value = json.RawMessage("null")
	}
	return json.Unmarshal(outcome.Value, result)
}

// catvodHostMembers 是 shim 需要的异步原语，只注入 catvod 模块。
func (p *jsProvider) catvodHostMembers(instance *jsInstance) map[string]any {
	members := p.catvodWSHostMembers(instance)
	for key, value := range map[string]any{
		// __proxyPort 懒启动本地代理服务（proxyUrl/getPort 用）。
		"__proxyPort": func() int {
			port, err := p.ensureCatvodProxyServer()
			if err != nil {
				panic(instance.vm.NewGoError(err))
			}
			return port
		},
		// __cacheKeys/__cacheDeletePrefix 供 shim 的 local.keys 与
		// host.cache.keys/clear 真枚举底层缓存（含落盘的 catvod: 键）。
		"__cacheKeys": func(prefix string) []string {
			p.cacheMu.Lock()
			defer p.cacheMu.Unlock()
			p.loadPersistentCacheLocked()
			keys := []string{}
			now := time.Now()
			for key, entry := range p.cache {
				if !strings.HasPrefix(key, prefix) {
					continue
				}
				if !entry.expires.IsZero() && !now.Before(entry.expires) {
					continue
				}
				keys = append(keys, strings.TrimPrefix(key, prefix))
			}
			return keys
		},
		"__cacheDeletePrefix": func(prefix string) int {
			p.cacheMu.Lock()
			defer p.cacheMu.Unlock()
			p.loadPersistentCacheLocked()
			removed := 0
			for key := range p.cache {
				if strings.HasPrefix(key, prefix) {
					delete(p.cache, key)
					removed++
				}
			}
			if removed > 0 {
				// savePersistentCacheLocked 只认 catvod: 前缀的变更键。
				p.savePersistentCacheLocked("catvod:__clear")
			}
			return removed
		},
		"__asyncFetch": func(request jsFetchRequest, resolve goja.Callable) {
			if instance.catvod == nil {
				instance.catvod = newCatvodRuntime()
			}
			runtime := instance.catvod
			ctx := instance.ctx
			var body []byte
			if request.Body != nil && !goja.IsUndefined(request.Body) &&
				!goja.IsNull(request.Body) {
				body = instance.bytesOf(request.Body)
			}
			select {
			case runtime.semaphore <- struct{}{}:
			case <-ctx.Done():
				return
			}
			go func() {
				defer func() { <-runtime.semaphore }()
				response, err := p.fetch(ctx, request, body)
				result := jsFetchResponse{Status: response.Status,
					Headers: response.Header, URL: response.URL,
					Blocked: response.Blocked, Oversized: response.Oversized}
				body := response.Body
				payload := map[string]any{
					"status": result.Status, "headers": result.Headers,
					"url":     result.URL,
					"blocked": result.Blocked, "oversized": result.Oversized,
				}
				if err != nil {
					payload["error"] = err.Error()
				}
				runtime.completions <- catvodCompletion{deliver: func() {
					payload["body"] = instance.bytesValue(body)
					_, _ = resolve(goja.Undefined(), instance.vm.ToValue(payload))
				}}
			}()
		},
		"__setTimer": func(delayMS int64, interval bool, fire goja.Callable) int64 {
			if instance.catvod == nil {
				instance.catvod = newCatvodRuntime()
			}
			runtime := instance.catvod
			if len(runtime.timers) >= catvodTimerLimit {
				panic(instance.vm.NewTypeError("定时器数量超过上限"))
			}
			runtime.nextTimer++
			id := runtime.nextTimer
			timer := &catvodTimer{id: id, fire: fire,
				deadline: time.Now().Add(time.Duration(delayMS) * time.Millisecond)}
			if interval {
				timer.interval = time.Duration(delayMS) * time.Millisecond
			}
			runtime.timers[id] = timer
			return id
		},
		"__clearTimer": func(id int64) {
			if instance.catvod != nil {
				delete(instance.catvod.timers, id)
			}
		},
	} {
		members[key] = value
	}
	// __proxyBase(local)：local=true 回环基址，false 局域网基址+令牌
	// （投屏电视可达，只绑私网 IP，见 module_catvod_proxy.go）。
	members["__proxyBase"] = func(local bool) map[string]any {
		base, token, err := p.catvodProxyBase(local)
		if err != nil {
			panic(instance.vm.NewGoError(err))
		}
		return map[string]any{"base": base, "token": token}
	}
	return members
}

// ---- 配置 JSON 导入 ----

type catvodSite struct {
	Key         string          `json:"key"`
	Name        string          `json:"name"`
	Type        int             `json:"type"`
	API         string          `json:"api"`
	Ext         json.RawMessage `json:"ext,omitempty"`
	Searchable  *int            `json:"searchable,omitempty"`
	QuickSearch *int            `json:"quickSearch,omitempty"`
	Filterable  *int            `json:"filterable,omitempty"`
	PlayURL     string          `json:"playUrl,omitempty"`
	Categories  []string        `json:"categories,omitempty"`
	Supported   bool            `json:"supported"`
	Reason      string          `json:"reason,omitempty"`
	ConfigURL   string          `json:"configUrl,omitempty"`
}

type catvodConfig struct {
	// 顶层 spider（jar 地址）/wallpaper/danmaku 等字段不读取，
	// 未知字段忽略；只认 sites。
	Sites []catvodSite `json:"sites"`
}


// UnmarshalJSON 容忍社区配置把数字写成字符串（如 "type": "3"）：
// 严格 int 解码会让整份配置（266 站）因一个站点字段类型不规范
// 全部导入失败。type/searchable/quickSearch/filterable 接受
// 数字、数字字符串与布尔，其余字段照常。
func (site *catvodSite) UnmarshalJSON(raw []byte) error {
	type plain catvodSite
	var decoded struct {
		plain
		Type        json.RawMessage `json:"type"`
		Searchable  json.RawMessage `json:"searchable"`
		QuickSearch json.RawMessage `json:"quickSearch"`
		Filterable  json.RawMessage `json:"filterable"`
	}
	if err := json.Unmarshal(raw, &decoded); err != nil {
		return err
	}
	*site = catvodSite(decoded.plain)
	site.Type = catvodFlexibleInt(decoded.Type, 0)
	site.Searchable = catvodFlexibleIntPointer(decoded.Searchable)
	site.QuickSearch = catvodFlexibleIntPointer(decoded.QuickSearch)
	site.Filterable = catvodFlexibleIntPointer(decoded.Filterable)
	return nil
}

func catvodFlexibleInt(raw json.RawMessage, fallback int) int {
	if value := catvodFlexibleIntPointer(raw); value != nil {
		return *value
	}
	return fallback
}

func catvodFlexibleIntPointer(raw json.RawMessage) *int {
	text := strings.TrimSpace(string(raw))
	if text == "" || text == "null" {
		return nil
	}
	if text == "true" {
		return intPointer(1)
	}
	if text == "false" {
		return intPointer(0)
	}
	var number float64
	if json.Unmarshal(raw, &number) == nil {
		return intPointer(int(number))
	}
	var quoted string
	if json.Unmarshal(raw, &quoted) == nil {
		if parsed, err := strconv.Atoi(strings.TrimSpace(quoted)); err == nil {
			return intPointer(parsed)
		}
	}
	return nil
}

// searchableValue 归一化 searchable：JS 爬虫缺省不可搜（与旧行为一致），
// type4 JSON 接口缺省可搜（CMS wd 搜索为标准协议面）。
func (site catvodSite) searchableValue() int {
	if site.Searchable != nil {
		return *site.Searchable
	}
	if site.Type == 4 {
		return 1
	}
	return 0
}

// filterableValue 同理：type4 缺省可筛选，显式 0 才关闭。
func (site catvodSite) filterableValue() int {
	if site.Filterable != nil {
		return *site.Filterable
	}
	if site.Type == 4 {
		return 1
	}
	return 0
}

func intValue(value *int) int {
	if value == nil {
		return 0
	}
	return *value
}

func intPointer(value int) *int { return &value }

// catvodSiteKind 判定站点爬虫种类，与平台无关：java（csp_*，
// 已不支持，仅分类标注）、python（.py）、js（type3 + .js）、
// type4，其余为空串。
func catvodSiteKind(site catvodSite) string {
	api := strings.TrimSpace(site.API)
	switch {
	case strings.HasPrefix(api, "csp_"):
		return "java"
	case strings.HasSuffix(strings.ToLower(strings.Split(api, "?")[0]), ".py"),
		(strings.Contains(strings.ToLower(api), "/py/") ||
			strings.HasPrefix(strings.ToLower(api), "py/")) &&
			(strings.HasSuffix(strings.ToLower(strings.Split(api, "?")[0]), ".txt") ||
				strings.HasSuffix(strings.ToLower(strings.Split(api, "?")[0]), "py")):
		// 在线仓库 py/*.txt 多为 Python 爬虫（加密形态安装时报错）；
		// /py/ 下缺点号的 ...py（实测 py.json）同样认，下载侧补点。
		return "python"
	case site.Type == 4:
		return "type4"
	case site.Type == 3 &&
		strings.HasSuffix(strings.ToLower(strings.Split(api, "?")[0]), ".js"):
		return "js"
	default:
		return ""
	}
}

// resolveCatvodExt 把相对路径形态的 ext 字符串补全为绝对地址，
// 爬虫 init 后自行拉取；其余 ext 原样透传。
//
// ext 多数不是地址：加密串（摸鱼等接口大量站点）、token、域名、
// JSON 文本、纯数字都直接喂给爬虫 init 解密/解析。旧实现把一切
// 非 URL 字符串都当相对路径拼上配置域名，加密串被改坏、站点全挂。
// 与 FongMi 一致：只有明确的相对路径才补全——./ ../ / 开头，
// 或无特殊字符的 .json/.txt/.xml/.php 文件路径。
// resolveCatvodRelative 以配置地址为基准解析相对引用（./ ../ /
// 裸路径、中文与括号文件名均可）；绝对 http(s)/file 地址原样返回。
// 本地配置（file 基准）解析出 file:// 地址，供内部读取脚本。
func resolveCatvodRelative(base *url.URL, ref string) string {
	text := strings.TrimSpace(ref)
	if base == nil || text == "" {
		return text
	}
	if resolved, err := base.Parse(text); err == nil {
		return resolved.String()
	}
	// 含非法 URL 字符时逐段转义再解析（保留 ./ ../ 结构与查询串）。
	path, query, _ := strings.Cut(text, "?")
	segments := strings.Split(path, "/")
	for index, segment := range segments {
		if segment != "." && segment != ".." {
			segments[index] = url.PathEscape(segment)
		}
	}
	escaped := strings.Join(segments, "/")
	if query != "" {
		escaped += "?" + query
	}
	if resolved, err := base.Parse(escaped); err == nil {
		return resolved.String()
	}
	return text
}

// resolveCatvodExtValue 解析 ext 里单个字符串值：本地基准返回
// 文件系统绝对路径（爬虫 init 后可直接 open），远程基准返回 URL。
func resolveCatvodExtValue(base *url.URL, text string) string {
	resolved := resolveCatvodRelative(base, text)
	if base != nil && base.Scheme == "file" &&
		strings.HasPrefix(resolved, "file://") {
		if parsed, err := url.Parse(resolved); err == nil {
			return parsed.Path
		}
	}
	return resolved
}

func resolveCatvodExt(site *catvodSite, base *url.URL) {
	if base == nil || len(site.Ext) == 0 {
		return
	}
	var extText string
	if json.Unmarshal(site.Ext, &extText) == nil {
		if isRelativeCatvodExtPath(extText) {
			site.Ext, _ = json.Marshal(
				resolveCatvodExtValue(base, strings.TrimSpace(extText)))
		}
		return
	}
	// ext 是对象/数组时递归解析其中明确的相对路径字符串
	// （./ ../ / 开头）；其余字符串（token、域名、加密串）不动，
	// 防把业务参数改坏。
	var value any
	if json.Unmarshal(site.Ext, &value) != nil {
		return
	}
	resolved, changed := resolveCatvodExtNode(value, base)
	if changed {
		if raw, err := json.Marshal(resolved); err == nil {
			site.Ext = raw
		}
	}
}

func resolveCatvodExtNode(value any, base *url.URL) (any, bool) {
	switch node := value.(type) {
	case string:
		text := strings.TrimSpace(node)
		if strings.HasPrefix(text, "./") || strings.HasPrefix(text, "../") ||
			strings.HasPrefix(text, "/") && !strings.HasPrefix(text, "//") {
			return resolveCatvodExtValue(base, text), true
		}
		return value, false
	case map[string]any:
		changed := false
		for key, item := range node {
			if next, itemChanged := resolveCatvodExtNode(item, base); itemChanged {
				node[key] = next
				changed = true
			}
		}
		return node, changed
	case []any:
		changed := false
		for index, item := range node {
			if next, itemChanged := resolveCatvodExtNode(item, base); itemChanged {
				node[index] = next
				changed = true
			}
		}
		return node, changed
	}
	return value, false
}

func isRelativeCatvodExtPath(ext string) bool {
	text := strings.TrimSpace(ext)
	if text == "" || strings.Contains(text, "://") {
		return false
	}
	if strings.HasPrefix(text, "./") || strings.HasPrefix(text, "../") ||
		strings.HasPrefix(text, "/") {
		return true
	}
	// 裸文件路径（如 json/ext.json）：不含加密串/参数串的特殊字符，
	// 且以配置文件后缀结尾（可带查询串）。
	if strings.ContainsAny(text, " \t\r\n+=&;:@#\" '<>\\{}[](),|^`") {
		return false
	}
	path := text
	if index := strings.IndexByte(path, '?'); index >= 0 {
		path = path[:index]
	}
	lower := strings.ToLower(path)
	for _, suffix := range []string{".json", ".txt", ".xml", ".php"} {
		if strings.HasSuffix(lower, suffix) && len(path) > len(suffix) {
			return true
		}
	}
	return false
}

// catvodAPIAddressSupported 判断爬虫地址可否安装：http(s) 恒可；
// file:// 只许来自本地文件配置（基准为 file），远程配置塞
// file:// 读本机文件一律拒绝。
func catvodAPIAddressSupported(api string, base *url.URL) bool {
	if strings.HasPrefix(api, "https://") || strings.HasPrefix(api, "http://") {
		return true
	}
	return strings.HasPrefix(api, "file://") && base != nil &&
		base.Scheme == "file"
}

func classifyCatvodSite(site *catvodSite, base *url.URL) {
	classifyCatvodSiteFor(site, base, goruntime.GOOS)
}

// classifyCatvodSiteFor 是可注入平台的分类实现（测试机非安卓，
// 靠它覆盖各平台分支）。JS/type4 全端可装；Python 安卓与 PC
// （windows/linux/darwin）内置引擎可装，iOS 明确标注跳过；
// Java（csp_）全平台不支持，明确标注。
func classifyCatvodSiteFor(site *catvodSite, base *url.URL, goos string) {
	site.API = strings.TrimSpace(site.API)
	site.PlayURL = strings.TrimSpace(site.PlayURL)
	site.Supported = false
	site.Reason = ""
	if site.Name == "" {
		site.Name = site.Key
	}
	switch catvodSiteKind(*site) {
	case "java":
		resolveCatvodExt(site, base)
		site.Reason = "Java 爬虫（csp_）已不支持，已跳过该站点（JS/Python/type4 可用）"
		return
	case "python":
		// 先解析相对 api/ext 再判平台：不支持的平台置灰也要给
		// 解析后地址，方便看清站点来源。
		if base != nil {
			site.API = resolveCatvodRelative(base, site.API)
		}
		resolveCatvodExt(site, base)
		switch goos {
		case "android", "windows", "linux", "darwin", "ios":
			// 安卓 Chaquopy / PC 内置离线包 / iOS 内嵌 CPython，引擎随包内置。
		default:
			site.Reason = "本机不支持 Python 爬虫，已跳过该站点（JS 与 type4 可用）"
			return
		}
		if !catvodAPIAddressSupported(site.API, base) {
			site.Reason = "Python 爬虫地址不是 http(s) 链接（相对路径需从接口地址或本地文件导入）"
			return
		}
		site.Supported = true
		return
	}
	// JS 爬虫（type 3 + .js）与 type4 JSON 接口站全端可装，其余跳过并说明。
	switch {
	case site.Type == 4:
		// type4：api 为 CMS JSON 接口地址，相对地址按配置地址补全。
	case site.Type == 3:
		if !strings.HasSuffix(strings.ToLower(strings.Split(site.API, "?")[0]), ".js") {
			site.Reason = "不是 JS 爬虫，暂不支持"
			return
		}
	case site.Type == 0:
		site.Reason = "type0 XML 接口站，暂不支持"
		return
	case site.Type == 1:
		site.Reason = "type1 CMS 站，暂不支持"
		return
	default:
		site.Reason = fmt.Sprintf("type%d 站点，暂不支持", site.Type)
		return
	}
	if base != nil {
		site.API = resolveCatvodRelative(base, site.API)
		if site.PlayURL != "" && !strings.Contains(site.PlayURL, "://") {
			site.PlayURL = resolveCatvodRelative(base, site.PlayURL)
		}
	}
	resolveCatvodExt(site, base)
	if site.Type == 4 {
		// type4 是远程 JSON 接口，本地文件地址无意义。
		if !strings.HasPrefix(site.API, "https://") &&
			!strings.HasPrefix(site.API, "http://") {
			site.Reason = "type4 接口地址不是 http(s) 链接"
			return
		}
	} else if !catvodAPIAddressSupported(site.API, base) {
		site.Reason = "爬虫地址不是 http(s) 链接（相对路径需从接口地址或本地文件导入）"
		return
	}
	site.Supported = true
}

// catvodUserAgents 接口导入 UA 轮换表。饭太硬/摸鱼/爸爸等接口只对影视类
// 客户端下发配置：FongMi/TVBox 基于 OkHttp，默认 UA 为 okhttp/x.y.z，
// 服务端多以此识别（实测摸鱼接口 okhttp UA 返回 JSON、浏览器 UA 返回
// 落地页；饭太硬返回图片尾部藏 base64 的配置）。依次尝试：老 TVBox 的 OkHttp 3.12.11（服务端
// 识别最严、兼容最广，首选）、新版 OkHttp、旧版 OkHttp、Dalvik（安卓原生）、浏览器 UA（个别站反之）。
var catvodUserAgents = []string{
	"okhttp/3.12.11",
	"okhttp/4.12.0",
	"okhttp/3.12.13",
	"Dalvik/2.1.0 (Linux; U; Android 13; TV Build/TQ3A.230901.001)",
	"Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36",
}

var catvodBase64Run = regexp.MustCompile(`[A-Za-z0-9+/=_-]{200,}`)

// decodeCatvodConfig 把接口返回体还原成配置 JSON：支持明文 JSON、
// 整段 base64、图片尾部拼接 base64（饭太硬式伪装）。无法识别返回 nil。
func decodeCatvodConfig(raw []byte) []byte {
	trimmed := bytes.TrimSpace(bytes.TrimPrefix(raw, []byte{0xEF, 0xBB, 0xBF}))
	if config := parseCatvodConfigJSON(trimmed); config != nil {
		return config
	}
	// 明文 JSON 前可能有垃圾字节/注释行，截取首个 { 起再试。
	if index := bytes.IndexByte(trimmed, '{'); index > 0 {
		if config := parseCatvodConfigJSON(trimmed[index:]); config != nil {
			return config
		}
	}
	// AES 型 TVBox 配置（2423/2324 前缀）：先还原再按明文解析。
	if decrypted := decryptCatvod2423(trimmed); decrypted != nil {
		if config := decodeCatvodConfig(decrypted); config != nil {
			return config
		}
	}
	// base64：取最长连续段（图片伪装时配置在尾部），解码后须是带 sites 的 JSON。
	var longest []byte
	for _, run := range catvodBase64Run.FindAll(raw, -1) {
		if len(run) > len(longest) {
			longest = run
		}
	}
	if len(longest) == 0 {
		return nil
	}
	text := strings.NewReplacer("-", "+", "_", "/").Replace(string(longest))
	if remainder := len(text) % 4; remainder != 0 {
		text += strings.Repeat("=", 4-remainder)
	}
	decoded, err := base64.StdEncoding.DecodeString(text)
	if err != nil {
		return nil
	}
	return parseCatvodConfigJSON(bytes.TrimSpace(decoded))
}

func parseCatvodConfigJSON(raw []byte) []byte {
	var config catvodConfig
	if json.Unmarshal(raw, &config) == nil && len(config.Sites) > 0 {
		return raw
	}
	// 参考服务器 FixJson：去掉整行 // 注释再试（社区配置常带注释）。
	lines := strings.Split(string(raw), "\n")
	kept := lines[:0]
	for _, line := range lines {
		if strings.HasPrefix(strings.TrimSpace(line), "//") {
			continue
		}
		kept = append(kept, line)
	}
	cleaned := []byte(strings.Join(kept, "\n"))
	if json.Unmarshal(cleaned, &config) != nil || len(config.Sites) == 0 {
		return nil
	}
	return cleaned
}

var catvodBsPrefix = regexp.MustCompile(`[A-Za-z0-9]{8}\*\*(.*)`)

// decryptCatvod2423 还原 AES 型 TVBox 配置（自写实现，格式为社区通用约定）：
// 可选 "[8位字母数字]**" + base64 外层；内层以 2423 开头、2324 分隔：
// 2423 与 2324 之间是密钥 hex，2324 后是密文 hex，末尾 26 位 hex 是 IV；
// 密钥/IV hex 解码后不足 16 字节以 '0' 右补。AES-128-CBC + PKCS7。
// 不是该格式或解密失败返回 nil。
func decryptCatvod2423(raw []byte) []byte {
	text := strings.ReplaceAll(string(raw), "\n", "")
	if match := catvodBsPrefix.FindStringSubmatch(text); match != nil {
		if decoded, err := base64.StdEncoding.DecodeString(
			strings.TrimSpace(match[1])); err == nil {
			text = string(decoded)
		}
	}
	text = strings.TrimSpace(text)
	if !strings.HasPrefix(text, "2423") {
		return nil
	}
	parts := strings.SplitN(text, "2324", 2)
	if len(parts) < 2 || len(parts[1]) <= 26 {
		return nil
	}
	cipherHex := parts[1][:len(parts[1])-26]
	data, err := hex.DecodeString(cipherHex)
	if err != nil || len(data) == 0 || len(data)%aes.BlockSize != 0 {
		return nil
	}
	ivHex := text[len(text)-26:]
	iv, err := hex.DecodeString(ivHex)
	if err != nil {
		return nil
	}
	iv = padCatvodKey(iv)
	keyHex := parts[0][strings.LastIndex(parts[0], "2423")+4:]
	key, err := hex.DecodeString(keyHex)
	if err != nil {
		return nil
	}
	key = padCatvodKey(key)
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil
	}
	plain := make([]byte, len(data))
	cipher.NewCBCDecrypter(block, iv).CryptBlocks(plain, data)
	// PKCS7 去填充。
	if len(plain) == 0 {
		return nil
	}
	padding := int(plain[len(plain)-1])
	if padding == 0 || padding > aes.BlockSize || padding > len(plain) {
		return nil
	}
	for _, value := range plain[len(plain)-padding:] {
		if int(value) != padding {
			return nil
		}
	}
	return plain[:len(plain)-padding]
}

func padCatvodKey(value []byte) []byte {
	if len(value) >= 16 {
		return value[:16]
	}
	padded := make([]byte, 16)
	copy(padded, value)
	for index := len(value); index < 16; index++ {
		padded[index] = '0'
	}
	return padded
}

// normalizeCatvodURL 中文 URL 逐段编码：路径每段单独 percent-encode，
// 已编码的 %XX 原样保留防双重编码；查询串同样处理。无法解析原样返回。
func normalizeCatvodURL(address string) string {
	// 参考服务器 cleanUrl：先去掉 URL 内全部空白。
	address = strings.Join(strings.Fields(address), "")
	parsed, err := url.Parse(address)
	if err != nil || parsed.Host == "" {
		return address
	}
	segments := strings.Split(parsed.EscapedPath(), "/")
	for index, segment := range segments {
		segments[index] = escapeCatvodSegment(segment)
	}
	parsed.RawPath = strings.Join(segments, "/")
	if decoded, err := url.PathUnescape(parsed.RawPath); err == nil {
		parsed.Path = decoded
	}
	if parsed.RawQuery != "" {
		parsed.RawQuery = escapeCatvodSegment(parsed.RawQuery)
	}
	return parsed.String()
}

func escapeCatvodSegment(segment string) string {
	var builder strings.Builder
	for index := 0; index < len(segment); index++ {
		char := segment[index]
		// 已有 %XX 编码原样保留，避免 %E4%B8%AD 变 %25E4%25B8%25AD。
		if char == '%' && index+2 < len(segment) &&
			isHexDigit(segment[index+1]) && isHexDigit(segment[index+2]) {
			builder.WriteString(segment[index : index+3])
			index += 2
			continue
		}
		if char < 128 {
			builder.WriteByte(char)
			continue
		}
		// 非 ASCII 字节逐个 percent-encode（UTF-8 字节流）。
		builder.WriteString(fmt.Sprintf("%%%02X", char))
	}
	return builder.String()
}

func isHexDigit(char byte) bool {
	return char >= '0' && char <= '9' || char >= 'a' && char <= 'f' ||
		char >= 'A' && char <= 'F'
}

// fetchCatvodConfig 拉取接口配置：多 UA 轮换，直到拿到可解析的配置。
// 全部失败时返回最后一次错误；拿到响应但不是配置（如落地页）也换 UA 重试。
func (engine *nativeEngine) fetchCatvodConfig(ctx context.Context, address string) ([]byte, error) {
	var lastErr error
	for _, userAgent := range catvodUserAgents {
		raw, err := engine.fetchLimitedUA(ctx, normalizeCatvodURL(address), catvodConfigBytes, userAgent)
		if err != nil {
			lastErr = err
			if ctx.Err() != nil {
				break
			}
			continue
		}
		if config := decodeCatvodConfig(raw); config != nil {
			return config, nil
		}
		lastErr = errors.New("接口未下发配置（可能需要影视类客户端标识）")
	}
	return nil, lastErr
}

// fetchCatvodCode 下载爬虫代码（JS）：同样多 UA 轮换，HTTP 失败换 UA 重试，
// 拿到疑似 HTML 落地页也换 UA（代码文件不应是网页）。
func (engine *nativeEngine) fetchCatvodCode(ctx context.Context, address string) ([]byte, error) {
	if strings.HasPrefix(address, "file://") {
		// 本地配置的相对 JS 爬虫：直接读配置文件同目录脚本。
		path, _, isLocal := catvodLocalConfigPath(address)
		if !isLocal {
			return nil, errors.New("本地爬虫路径无效")
		}
		return readCatvodLocalFile(path, moduleEntryBytes)
	}
	var lastErr error
	for _, userAgent := range catvodUserAgents {
		raw, err := engine.fetchLimitedUA(ctx, normalizeCatvodURL(address), moduleEntryBytes, userAgent)
		if err != nil {
			lastErr = err
			if ctx.Err() != nil {
				break
			}
			continue
		}
		trimmed := bytes.TrimSpace(raw)
		if len(trimmed) > 0 && trimmed[0] != '<' {
			return raw, nil
		}
		lastErr = errors.New("接口未下发爬虫代码（可能需要影视类客户端标识）")
	}
	return nil, lastErr
}

// catvodLocalConfigPath 判断地址是否为本地配置文件：file:// URL
// 或本机路径（/ 开头、./ ../、Windows 盘符）。返回文件路径与
// 以配置文件为基准的 file:// URL（相对 api/ext 按所在目录解析）。
func catvodLocalConfigPath(address string) (string, *url.URL, bool) {
	text := strings.TrimSpace(address)
	if text == "" {
		return "", nil, false
	}
	var path string
	if strings.HasPrefix(text, "file://") {
		parsed, err := url.Parse(text)
		if err != nil || parsed.Path == "" {
			return "", nil, false
		}
		path = parsed.Path
		// Windows file:///C:/... 去掉盘符前斜杠。
		if len(path) > 2 && path[2] == ':' {
			path = path[1:]
		}
	} else if strings.HasPrefix(text, "/") || strings.HasPrefix(text, "./") ||
		strings.HasPrefix(text, "../") ||
		len(text) > 2 && text[1] == ':' && (text[2] == '\\' || text[2] == '/') {
		path = text
	} else {
		return "", nil, false
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		return "", nil, false
	}
	base := &url.URL{Scheme: "file", Path: filepath.ToSlash(absolute)}
	return absolute, base, true
}

// readCatvodLocalFile 读取本地配置/脚本文件（限大小，防超大文件）。
func readCatvodLocalFile(path string, limit int64) ([]byte, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if info.IsDir() {
		return nil, errors.New("是目录，不是文件")
	}
	if info.Size() > limit {
		return nil, fmt.Errorf("文件超过 %d MB", limit>>20)
	}
	return os.ReadFile(path)
}

// isCatvodJSConfigPath 判断地址是否为 CatVod index.js /
// index.js.md5 形态接口：该形态已删除，导入时明确报错，
// 不再拉取 index.js 求值提取 sites（JS 爬虫 API 本身保留）。
func isCatvodJSConfigPath(path string) bool {
	lower := strings.ToLower(strings.TrimSpace(path))
	return strings.HasSuffix(lower, "/index.js") ||
		strings.HasSuffix(lower, "/index.js.md5") ||
		lower == "index.js" || lower == "index.js.md5"
}

// catvodSites 解析 FongMi/TVBox 配置（地址、本地文件或粘贴文本），列出站点与支持情况。
func (engine *nativeEngine) catvodSites(ctx context.Context, address, text string) (map[string]any, error) {
	raw := []byte(strings.TrimSpace(text))
	var base *url.URL
	if len(raw) == 0 {
		if localPath, localBase, isLocal := catvodLocalConfigPath(address); isLocal {
			if isCatvodJSConfigPath(localPath) {
				return nil, errors.New("CatVod index.js 形态接口已不支持，请改用 JSON 接口")
			}
			// 本地文件导入：相对 api/ext 以配置文件所在目录为基准。
			base = localBase
			content, err := readCatvodLocalFile(localPath, catvodConfigBytes)
			if err != nil {
				return nil, fmt.Errorf("读取本地配置失败：%w", err)
			}
			if decoded := decodeCatvodConfig(content); decoded != nil {
				raw = decoded
			} else {
				raw = content
			}
		} else {
			parsed, err := url.Parse(strings.TrimSpace(address))
			if err != nil || parsed.Scheme != "https" && parsed.Scheme != "http" ||
				parsed.Host == "" {
				return nil, errors.New("请填写配置地址、本地文件路径，或粘贴配置 JSON")
			}
			base = parsed
			if isCatvodJSConfigPath(parsed.Path) {
				return nil, errors.New("CatVod index.js 形态接口已不支持，请改用 JSON 接口")
			}
			raw, err = engine.fetchCatvodConfig(ctx, parsed.String())
			if err != nil {
				return nil, fmt.Errorf("下载配置失败：%w", err)
			}
		}
	} else if decoded := decodeCatvodConfig(raw); decoded != nil {
		// 粘贴的也可能是 base64/图片伪装配置，统一还原。
		raw = decoded
	}
	var config catvodConfig
	if err := json.Unmarshal(raw, &config); err != nil {
		return nil, errors.New("配置不是有效的 JSON（带注释的配置请先去掉注释）")
	}
	if len(config.Sites) == 0 {
		return nil, errors.New("配置里没有 sites 站点列表")
	}
	for index := range config.Sites {
		classifyCatvodSite(&config.Sites[index], base)
		// configUrl 只能由导入来源决定，绝不信任配置内容自带值：
		// 粘贴配置塞 configUrl=file:///… 会伪装成本地文件导入，
		// 让相对 api 解析到本机 JS/py 并被读取执行。粘贴文本
		// 无基准，一律清空；地址/本地文件导入以实际来源覆盖。
		if base != nil {
			config.Sites[index].ConfigURL = base.String()
		} else {
			config.Sites[index].ConfigURL = ""
		}
	}
	return map[string]any{"sites": config.Sites}, nil
}

// catvodModuleID 与 Dart androidSpiderSiteId 同规则：纯 ASCII 且不
// 超长的 key 保持旧 id；归一有损（非 ASCII 中文 key 全变 '-'、超长
// 截断、归一为空）时追加原 key 的 FNV-1a 哈希后缀，避免摸鱼等配置
// 里大量中文 key 全部撞成 catvod-site 互相覆盖。
func catvodModuleID(siteKey string) string {
	if siteKey == "" {
		return "catvod-site"
	}
	var builder strings.Builder
	builder.WriteString("catvod-")
	lossy := false
	for _, char := range strings.ToLower(siteKey) {
		if char > 0x7f {
			lossy = true
		}
		if char >= 'a' && char <= 'z' || char >= '0' && char <= '9' ||
			char == '_' || char == '-' {
			builder.WriteRune(char)
		} else {
			builder.WriteByte('-')
		}
	}
	id := strings.Trim(builder.String(), "-")
	if len(id) > 32 {
		lossy = true
	}
	if !lossy && id != "catvod" {
		return id
	}
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(siteKey))
	base := id
	if base == "catvod" {
		base = "catvod-site"
	}
	if len(base) > 23 {
		base = strings.Trim(base[:23], "-")
	}
	return fmt.Sprintf("%s-%08x", base, hash.Sum32())
}

// prepareCatvodSite 安装单个站点：JS 爬虫下载代码，type4 用内置适配器生成，
// 生成 manifest 并走现有暂存→确认→安装链。Python 爬虫不在 Go
// 核心执行，走 Dart 内置引擎通道（AndroidSpiderService）；
// Java（csp_）已不支持。两者误入直接报错说明，不静默丢站。
func (engine *nativeEngine) prepareCatvodSite(ctx context.Context, raw json.RawMessage) (nativeModuleInfo, error) {
	var site catvodSite
	if err := json.Unmarshal(raw, &site); err != nil {
		return nativeModuleInfo{}, errors.New("站点信息无效")
	}
	switch catvodSiteKind(site) {
	case "java":
		return nativeModuleInfo{}, errors.New(
			"Java 爬虫（csp_）已不支持，已跳过该站点")
	case "python":
		return nativeModuleInfo{}, errors.New(
			"Python 爬虫须走内置引擎通道安装（安卓/PC），Go 核心不执行 .py")
	}
	var prepareBase *url.URL
	if site.ConfigURL != "" {
		prepareBase, _ = url.Parse(site.ConfigURL)
	}
	classifyCatvodSite(&site, prepareBase)
	if !site.Supported {
		return nativeModuleInfo{}, errors.New(site.Reason)
	}
	var code []byte
	description := "FongMi JS 爬虫（catvod 兼容层）。该模块可访问任意公网网站，请只安装你信任的来源。"
	if site.Type == 4 {
		code = []byte(catvodType4Adapter)
		description = "type4 JSON 接口站（CMS JSON 协议，内置适配器）。该模块会访问该接口及播放地址，请只安装你信任的来源。"
	} else {
		// 脚本缓存（FongMi 级别）：同站同 api 已装时复用本地代码，
		// 重载接口不重下载 JS（更新走 catvodRefresh 哈希比对链）。
		installedDir := filepath.Join(
			engine.downloader.moduleRoot(), catvodModuleID(site.Key))
		if installed, err := readModuleManifest(installedDir); err == nil &&
			installed.manifest.Catvod != nil &&
			installed.manifest.Catvod.Type == site.Type &&
			installed.manifest.Catvod.APIURL == site.API {
			if cached, err := os.ReadFile(
				filepath.Join(installedDir, moduleEntry)); err == nil &&
				len(cached) > 0 {
				code = cached
			}
		}
		if len(code) == 0 {
			var err error
			code, err = engine.fetchCatvodCode(ctx, site.API)
			if err != nil {
				return nativeModuleInfo{}, fmt.Errorf("下载爬虫失败：%w", err)
			}
		}
	}
	adult := false
	manifest := ModuleManifest{
		ID:                catvodModuleID(site.Key),
		Name:              site.Name,
		Version:           "1.0.0",
		Description:       description,
		Runtime:           moduleRuntimeCatvod,
		API:               1,
		Hosts:             []string{},
		Capabilities:      []string{},
		Adult:             &adult,
		AllowEmptyCatalog: true,
		Catvod: &ModuleCatvod{
			SiteKey: site.Key, Type: site.Type, Ext: site.Ext,
			PlayURL: site.PlayURL, Categories: site.Categories,
			Searchable: site.searchableValue(), QuickSearch: intValue(site.QuickSearch),
			Filterable: site.filterableValue(), ConfigURL: site.ConfigURL,
			APIURL: site.API, CodeHash: catvodCodeHash(code),
			UpdatedAt: time.Now().UTC().Format(time.RFC3339),
		},
	}
	if site.searchableValue() != 0 {
		manifest.Capabilities = append(manifest.Capabilities, "search")
	}
	manifestRaw, err := json.Marshal(manifest)
	if err != nil {
		return nativeModuleInfo{}, err
	}
	module, err := parseModule(manifestRaw, code)
	if err != nil {
		return nativeModuleInfo{}, fmt.Errorf("站点无法加载：%w", err)
	}
	if err := moduleConflict(module.manifest); err != nil {
		return nativeModuleInfo{}, err
	}
	var packed bytes.Buffer
	archive := zip.NewWriter(&packed)
	for name, content := range map[string][]byte{
		moduleManifest: manifestRaw, moduleEntry: code,
	} {
		writer, err := archive.Create(name)
		if err != nil {
			return nativeModuleInfo{}, err
		}
		if _, err := writer.Write(content); err != nil {
			return nativeModuleInfo{}, err
		}
	}
	if err := archive.Close(); err != nil {
		return nativeModuleInfo{}, err
	}
	folder := filepath.Join(engine.cacheDirectory, modulePackageFolder)
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return nativeModuleInfo{}, err
	}
	tokenBytes := make([]byte, 16)
	if _, err := rand.Read(tokenBytes); err != nil {
		return nativeModuleInfo{}, err
	}
	info := moduleInfo(module.manifest)
	info.Token = hex.EncodeToString(tokenBytes)
	if err := os.WriteFile(filepath.Join(folder, info.Token+".zip"),
		packed.Bytes(), 0o600); err != nil {
		return nativeModuleInfo{}, err
	}
	if installed, err := readModule(filepath.Join(
		engine.downloader.moduleRoot(), module.manifest.ID)); err == nil {
		info.Installed, info.Previous = true, installed.manifest.Version
	}
	return info, nil
}

// ---- 配置订阅刷新 / 爬虫更新检查 ----

func catvodCodeHash(code []byte) string {
	sum := sha256.Sum256(code)
	return hex.EncodeToString(sum[:])
}

type catvodRefreshResult struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Updated bool   `json:"updated"`
	Skipped bool   `json:"skipped,omitempty"`
	Error   string `json:"error,omitempty"`
}

const catvodCheckInterval = 24 * time.Hour

// catvodRefresh 刷新一个已装爬虫：有订阅地址先拉配置更新 ext/api，
// 再下载爬虫代码比对哈希，有变化才写入并热重载。force=false 时
// 24 小时内检查过直接跳过（定期自动检查用）。
func (engine *nativeEngine) catvodRefresh(ctx context.Context, id string, force bool) (catvodRefreshResult, error) {
	directory := filepath.Join(engine.downloader.moduleRoot(), id)
	module, err := readModule(directory)
	if err != nil {
		return catvodRefreshResult{}, err
	}
	manifest := module.manifest
	result := catvodRefreshResult{ID: id, Name: manifest.Name}
	if manifest.Runtime != moduleRuntimeCatvod || manifest.Catvod == nil {
		return result, errors.New("不是 catvod 爬虫模块")
	}
	stamp := filepath.Join(directory, ".catvod-checked")
	if !force {
		if info, err := os.Stat(stamp); err == nil &&
			time.Since(info.ModTime()) < catvodCheckInterval {
			result.Skipped = true
			return result, nil
		}
	}
	_ = os.WriteFile(stamp, []byte(time.Now().UTC().Format(time.RFC3339)), 0o600)
	siteType := manifest.Catvod.Type
	if siteType == 0 {
		siteType = 3 // 旧版 manifest 未记录类型，按 JS 爬虫处理。
	}
	site := catvodSite{
		Key: manifest.Catvod.SiteKey, Name: manifest.Name, Type: siteType,
		API: manifest.Catvod.APIURL, Ext: manifest.Catvod.Ext,
		Searchable:  intPointer(manifest.Catvod.Searchable),
		QuickSearch: intPointer(manifest.Catvod.QuickSearch),
		Filterable:  intPointer(manifest.Catvod.Filterable),
		PlayURL:     manifest.Catvod.PlayURL,
		Categories:  manifest.Catvod.Categories,
		ConfigURL:   manifest.Catvod.ConfigURL,
	}
	if site.ConfigURL != "" {
		var raw []byte
		var err error
		if localPath, _, isLocal := catvodLocalConfigPath(site.ConfigURL); isLocal {
			raw, err = readCatvodLocalFile(localPath, catvodConfigBytes)
			if err == nil {
				if decoded := decodeCatvodConfig(raw); decoded != nil {
					raw = decoded
				}
			}
		} else {
			raw, err = engine.fetchCatvodConfig(ctx, site.ConfigURL)
		}
		if err != nil {
			return result, fmt.Errorf("拉取订阅配置失败：%w", err)
		}
		var config catvodConfig
		if json.Unmarshal(raw, &config) != nil {
			return result, errors.New("订阅配置不是有效的 JSON")
		}
		base, _ := url.Parse(site.ConfigURL)
		found := false
		for index := range config.Sites {
			if config.Sites[index].Key != site.Key {
				continue
			}
			candidate := config.Sites[index]
			classifyCatvodSite(&candidate, base)
			if kind := catvodSiteKind(candidate); kind == "java" || kind == "python" {
				// Python 由 Dart 内置引擎通道刷新；Java 已不支持。
				// 两者 Go 核心都不下载执行，保留现有版本。
				return result, errors.New("订阅里该站点已变为 Java/Python 爬虫，保留现有版本")
			}
			if !candidate.Supported {
				return result, errors.New("订阅里该站点已变为不支持的类型：" + candidate.Reason)
			}
			site = candidate
			site.ConfigURL = manifest.Catvod.ConfigURL
			found = true
			break
		}
		if !found {
			return result, errors.New("订阅配置里已没有该站点，保留现有版本")
		}
	}
	if site.API == "" {
		return result, errors.New("站点没有记录来源地址，无法检查更新")
	}
	var code []byte
	if site.Type == 4 {
		// type4 无第三方代码：适配器随应用内置，刷新只同步接口配置。
		code = []byte(catvodType4Adapter)
	} else {
		var err error
		code, err = engine.fetchCatvodCode(ctx, site.API)
		if err != nil {
			return result, fmt.Errorf("下载爬虫失败：%w", err)
		}
	}
	hash := catvodCodeHash(code)
	extChanged := string(site.Ext) != string(manifest.Catvod.Ext)
	if hash == manifest.Catvod.CodeHash && !extChanged &&
		site.API == manifest.Catvod.APIURL && site.Type == siteType &&
		site.PlayURL == manifest.Catvod.PlayURL &&
		strings.Join(site.Categories, "\x00") == strings.Join(manifest.Catvod.Categories, "\x00") {
		return result, nil
	}
	manifest.Name = site.Name
	manifest.Catvod.Type = site.Type
	manifest.Catvod.Ext = site.Ext
	manifest.Catvod.APIURL = site.API
	manifest.Catvod.PlayURL = site.PlayURL
	manifest.Catvod.Categories = site.Categories
	manifest.Catvod.Searchable = site.searchableValue()
	manifest.Catvod.QuickSearch = intValue(site.QuickSearch)
	manifest.Catvod.Filterable = site.filterableValue()
	manifest.Catvod.CodeHash = hash
	manifest.Catvod.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	manifest.Capabilities = []string{}
	if site.searchableValue() != 0 {
		manifest.Capabilities = append(manifest.Capabilities, "search")
	}
	manifestRaw, err := json.Marshal(manifest)
	if err != nil {
		return result, err
	}
	updated, err := parseModule(manifestRaw, code)
	if err != nil {
		return result, fmt.Errorf("新版站点无法加载，保留旧版：%w", err)
	}
	localRaw, _ := os.ReadFile(filepath.Join(directory, catvodLocalFile))
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := d.writeModuleLocked(id, manifestRaw, code); err != nil {
		return result, err
	}
	if len(localRaw) > 0 {
		_ = os.WriteFile(filepath.Join(directory, catvodLocalFile), localRaw, 0o600)
	}
	_ = os.WriteFile(stamp, []byte(time.Now().UTC().Format(time.RFC3339)), 0o600)
	d.replaceModuleLocked(updated)
	result.Updated = true
	result.Name = manifest.Name
	return result, nil
}

// catvodRefreshAll 批量检查全部已装爬虫，单个失败不影响其他。
func (engine *nativeEngine) catvodRefreshAll(ctx context.Context, force bool) (map[string]any, error) {
	entries, err := os.ReadDir(engine.downloader.moduleRoot())
	if errors.Is(err, os.ErrNotExist) {
		return map[string]any{"items": []catvodRefreshResult{}}, nil
	}
	if err != nil {
		return nil, err
	}
	items := []catvodRefreshResult{}
	for _, entry := range entries {
		if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		module, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), entry.Name()))
		if err != nil || module.manifest.Runtime != moduleRuntimeCatvod {
			continue
		}
		result, err := engine.catvodRefresh(ctx, entry.Name(), force)
		if err != nil {
			result.Error = err.Error()
		}
		items = append(items, result)
	}
	return map[string]any{"items": items, "sources": engine.sourceList()}, nil
}
