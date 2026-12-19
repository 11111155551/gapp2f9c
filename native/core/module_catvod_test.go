package core

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const catvodTestManifest = `{"id":"catvod-demo","name":"演示爬虫","version":"1.0.0",` +
	`"runtime":"catvod-js","api":1,"adult":false,"hosts":[],` +
	`"capabilities":["search"],"allowEmptyCatalog":true,` +
	`"catvod":{"siteKey":"demo","ext":{"media_url":"https://media.example.invalid/play.m3u8"},"searchable":1}}`

const catvodTestSpider = `
import {Spider, aesX, htmlQuery, page, sha256X} from "catvod";

export default class Demo extends Spider {
  async init(extend) {
    this.extend = JSON.parse(extend);
    if (this.siteKey !== "demo") throw new Error("siteKey 未注入");
    if (typeof this.dialog !== "function") throw new Error("dialog 不可调用");
    if ((await this.dialog({title: "t"})) !== null) throw new Error("dialog 应取消");
    this.local.set("seen", {count: 1});
  }
  homeContent(filter) {
    return {class: [{type_id: "movie", type_name: "电影"}],
      filters: filter ? {movie: [{key: "area", name: "地区",
        value: [{n: "全部", v: ""}, {n: "大陆", v: "cn"}]}]} : undefined};
  }
  async categoryContent(tid, pg, filter, extend) {
    await this.net.sleep(1);
    const data = await this.net.json("https://api.example.invalid/list");
    const rows = htmlQuery(data.html, {queries: {videos: {
      selector: "article.video",
      fields: {id: {attribute: "data-id"}, title: {selector: "h2"}},
    }}}).videos;
    const plain = aesX("GCM", false,
      "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf",
      false, "00000000000000000000000000000000",
      "000000000000000000000000", true);
    if (plain !== "AAAAAAAAAAAAAAAAAAAAAA==") throw new Error("aesX 异常");
    if (sha256X("abc") !==
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") {
      throw new Error("sha256X 异常");
    }
    return page(rows.map((row) => ({
      vod_id: row.id, vod_name: row.title.trim() + (extend.area || ""), vod_pic: "",
      vod_remarks: "更新至 2 集",
    })), pg, 20);
  }
  searchContent(key, quick, pg) {
    return page([{vod_id: "demo-01", vod_name: key + "之作"}], pg, 20);
  }
  detailContent(ids) {
    return {list: [{
      vod_id: ids[0], vod_name: "演示剧", vod_content: "<p>简介</p>",
      vod_play_from: "主要线$$$备用线",
      vod_play_url: "第1集$play/1$$$第1集$play/backup-1",
    }]};
  }
  playerContent(flag, id, vipFlags) {
    if (!Array.isArray(vipFlags) || vipFlags.length !== 2) {
      return {parse: 0, msg: "vipFlags 不完整"};
    }
    if (!((flag === "主要线" && id === "play/1") ||
        (flag === "备用线" && id === "play/backup-1"))) {
      return {parse: 0, msg: "参数异常"};
    }
    return {parse: 0, url: this.extend.media_url,
      header: {Referer: "https://example.invalid/", "User-Agent": "DemoUA",
        Authorization: "Bearer demo-token", "X-Play-Token": "abc123",
        Host: "evil.example.invalid", Range: "bytes=0-1"}};
  }
}
`

type catvodTestHost struct {
	moduleTestHost
}

func (host *catvodTestHost) Fetch(_ context.Context, request HTTPRequest) (HTTPResponse, error) {
	host.requests = append(host.requests, request)
	body := `{"html":"<article class=\"video\" data-id=\"demo-01\"><h2> 演示剧 </h2></article>"}`
	return HTTPResponse{Status: 200, Header: map[string][]string{},
		Body: []byte(body), URL: request.URL}, nil
}

func TestCatvodSpiderFiveEntries(t *testing.T) {
	directory := writeTestModule(t, catvodTestManifest, catvodTestSpider)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()

	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 1 || categories[0].ID != "movie" {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, more, err := p.CatalogPage(ctx, 1, "movie")
	if err != nil || more || len(dramas) != 1 || dramas[0].Title != "演示剧" ||
		dramas[0].ID != "catvod-demo:demo-01" {
		t.Fatalf("catalog = %+v, more %v, %v", dramas, more, err)
	}
	if len(host.requests) != 1 || !host.requests[0].PublicNetworkOnly {
		t.Fatalf("catvod 请求应走公网校验：%+v", host.requests)
	}
	searcher, ok := providerAs[Searcher](p)
	if !ok {
		t.Fatal("search capability missing")
	}
	found, _, err := searcher.Search(ctx, 1, "演示")
	if err != nil || len(found) != 1 || found[0].Title != "演示之作" {
		t.Fatalf("search = %+v, %v", found, err)
	}
	drama, chapters, err := p.Detail(ctx, "demo-01")
	if err != nil || drama.Title != "演示剧" || len(chapters) != 1 ||
		chapters[0].Title != "第1集" {
		t.Fatalf("detail = %+v, %+v, %v", drama, chapters, err)
	}
	detailer, ok := providerAs[LineDetailer](p)
	if !ok {
		t.Fatal("line detailer capability missing")
	}
	_, lines, err := detailer.DetailLines(ctx, "demo-01")
	if err != nil || len(lines) != 2 || lines[0].Name != "主要线" ||
		lines[1].Name != "备用线" || len(lines[1].Chapters) != 1 {
		t.Fatalf("lines = %+v, %v", lines, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: lines[1].Chapters[0]})
	if err != nil || media.URL != "https://media.example.invalid/play.m3u8" {
		t.Fatalf("backup line media = %+v, %v", media, err)
	}
	media, err = p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || media.URL != "https://media.example.invalid/play.m3u8" ||
		media.Referer != "https://example.invalid/" ||
		media.Credentials == nil || media.Credentials.UserAgent != "DemoUA" {
		t.Fatalf("media = %+v, %v", media, err)
	}
	// 播放头全量透传：Authorization/自定义 token 保留，
	// Host/Range 等逐跳/播放器管理头剔除。
	if media.Credentials.Headers["Authorization"] != "Bearer demo-token" ||
		media.Credentials.Headers["X-Play-Token"] != "abc123" {
		t.Fatalf("自定义播放头丢失：%+v", media.Credentials.Headers)
	}
	if _, ok := media.Credentials.Headers["Host"]; ok {
		t.Fatalf("Host 不应透传：%+v", media.Credentials.Headers)
	}
	if _, ok := media.Credentials.Headers["Range"]; ok {
		t.Fatalf("Range 不应透传：%+v", media.Credentials.Headers)
	}
}

func TestCatvodAddressPolicy(t *testing.T) {
	for _, raw := range []string{
		"https://example.com/a.js",
		"http://cdn.example.com:80/x",
	} {
		if _, err := catvodAddress(raw); err != nil {
			t.Fatalf("%s 应放行：%v", raw, err)
		}
	}
	for _, raw := range []string{
		"http://127.0.0.1/x",
		"http://192.168.1.1/x",
		"http://10.0.0.5:8080/x",
		"https://localhost/x",
		"https://nas.local/x",
		"https://example.com:8443/x",
		"https://user:pass@example.com/x",
		"file:///etc/passwd",
	} {
		if _, err := catvodAddress(raw); err == nil {
			t.Fatalf("%s 应拒绝", raw)
		}
	}
}

func TestCatvodDeclaredOriginPort(t *testing.T) {
	// 清单声明接口同源的非标准端口放行（自建 type4 接口常见形态），
	// 其它主机/端口仍拒绝，内网同源也不放宽。
	declared := "http://203.0.113.10:18080/vod/site"
	if _, err := catvodAddressFor(
		"http://203.0.113.10:18080/vod/site?ac=list&pg=1", declared); err != nil {
		t.Fatalf("声明同源非标准端口应放行：%v", err)
	}
	for _, raw := range []string{
		"http://203.0.113.10:9999/vod/site",
		"http://other.example.com:18080/vod/site",
		"https://203.0.113.10:18080/vod/site",
	} {
		if _, err := catvodAddressFor(raw, declared); err == nil {
			t.Fatalf("%s 非声明同源应拒绝", raw)
		}
	}
	if _, err := catvodAddressFor("http://192.168.1.1:18080/vod",
		"http://192.168.1.1:18080/vod"); err == nil {
		t.Fatal("内网地址即使声明同源也应拒绝")
	}
}

func TestCatvodConfigClassify(t *testing.T) {
	base, _ := url.Parse("https://example.com/config.json")
	sites := []catvodSite{
		{Key: "js", Name: "JS站", Type: 3, API: "./spider.js"},
		{Key: "java", Name: "Java站", Type: 3, API: "csp_Demo"},
		{Key: "py", Name: "Py站", Type: 3, API: "https://example.com/spider.py"},
		{Key: "cms", Name: "CMS站", Type: 1, API: "https://example.com/api.php"},
	}
	// PC（linux）：JS/Python 内置引擎可装，Java 已不支持置灰，
	// type1 置灰说明。
	for index := range sites {
		classifyCatvodSiteFor(&sites[index], base, "linux")
	}
	if !sites[0].Supported || sites[0].API != "https://example.com/spider.js" {
		t.Fatalf("js site = %+v", sites[0])
	}
	if sites[1].Supported || !strings.Contains(sites[1].Reason, "已不支持") {
		t.Fatalf("Java 应标注不支持：%+v", sites[1])
	}
	if !sites[2].Supported {
		t.Fatalf("PC Python 内置引擎应可装：%+v", sites[2])
	}
	if sites[3].Supported || sites[3].Reason == "" {
		t.Fatalf("type1 应置灰：%+v", sites[3])
	}
	// iOS：内嵌 CPython，Python 可装（走 Dart 侧桥接通道），JS 仍可装。
	iosPy := catvodSite{Key: "py", Name: "Py站", Type: 3,
		API: "https://example.com/spider.py"}
	classifyCatvodSiteFor(&iosPy, base, "ios")
	if !iosPy.Supported {
		t.Fatalf("iOS Python 内嵌引擎应可装：%+v", iosPy)
	}
	if id := catvodModuleID("My Site!"); id != "catvod-my-site" {
		t.Fatalf("module id = %s", id)
	}
	// 中文 key 归一有损，哈希后缀与 Dart androidSpiderSiteId 对齐，
	// 不再全部撞成 catvod-site。
	if id := catvodModuleID("凝光"); id != "catvod-site-4fd5ed2d" {
		t.Fatalf("chinese module id = %s", id)
	}
	if catvodModuleID("凝光") == catvodModuleID("素笺") {
		t.Fatal("chinese keys collide")
	}
	if catvodModuleID("") != "catvod-site" {
		t.Fatal("empty key id changed")
	}
}

func TestResolveCatvodExt(t *testing.T) {
	base, _ := url.Parse("https://example.com/dir/config.json")
	cases := []struct{ ext, want string }{
		{`"./ext.json"`, `"https://example.com/dir/ext.json"`},
		{`"../ext.json"`, `"https://example.com/ext.json"`},
		{`"/ext.json"`, `"https://example.com/ext.json"`},
		{`"json/ext.json"`, `"https://example.com/dir/json/ext.json"`},
		// 加密串/token/域名/JSON 文本/纯数字原样透传，不拼配置域名。
		{`"Acf4n+FgSJlps29/o2jh4T6D4bOxYn8j=="`, `"Acf4n+FgSJlps29/o2jh4T6D4bOxYn8j=="`},
		{`"7lj763gg0939791h1l3888jig44gi291li"`, `"7lj763gg0939791h1l3888jig44gi291li"`},
		{`"1"`, `"1"`},
		{`"www.example.com"`, `"www.example.com"`},
		{`" {\"a\":1}"`, `" {\"a\":1}"`},
		{`{"a":1}`, `{"a":1}`},
		{`"https://x.com/ext.json"`, `"https://x.com/ext.json"`},
	}
	for _, item := range cases {
		site := catvodSite{Ext: json.RawMessage(item.ext)}
		resolveCatvodExt(&site, base)
		if string(site.Ext) != item.want {
			t.Fatalf("ext %s -> %s, want %s", item.ext, site.Ext, item.want)
		}
	}
}

func TestCatvodConfigClassifyAndroid(t *testing.T) {
	base, _ := url.Parse("https://example.com/dir/config.json")
	sites := []catvodSite{
		{Key: "java", Name: "Java站", Type: 3, API: "csp_Demo",
			Ext: json.RawMessage(`"./ext.json"`)},
		{Key: "java2", Name: "Java站2", Type: 3, API: "csp_Own"},
		{Key: "java3", Name: "Java站3", Type: 3, API: "csp_None"},
		{Key: "py", Name: "Py站", Type: 3, API: "./spider.py"},
		{Key: "pylocal", Name: "本地Py站", Type: 3, API: "spider.py"},
		{Key: "js", Name: "JS站", Type: 3, API: "./spider.js"},
		{Key: "cms4", Name: "type4站", Type: 4, API: "https://example.com/api.php"},
	}
	for index := range sites {
		classifyCatvodSiteFor(&sites[index], base, "android")
	}
	// Java（csp_）安卓同样已不支持：全部置灰明确标注，不装 jar。
	for _, site := range sites[:3] {
		if site.Supported || !strings.Contains(site.Reason, "已不支持") {
			t.Fatalf("android java site 应置灰：%+v", site)
		}
	}
	if !sites[3].Supported || sites[3].API != "https://example.com/dir/spider.py" {
		t.Fatalf("android py site = %+v", sites[3])
	}
	if !sites[4].Supported {
		t.Fatalf("有配置地址时相对 py 应补全可装：%+v", sites[4])
	}
	// 粘贴配置（无 base）时相对 .py 不是 http(s) 链接，置灰。
	local := catvodSite{Key: "py", Type: 3, API: "spider.py"}
	classifyCatvodSiteFor(&local, nil, "android")
	if local.Supported || local.Reason == "" {
		t.Fatalf("相对 py 应置灰：%+v", local)
	}
	if !sites[5].Supported || !sites[6].Supported {
		t.Fatalf("JS/type4 安卓同样可装：%+v %+v", sites[5], sites[6])
	}
}

func TestCatvodSitesIgnoresLegacyTopLevelFields(t *testing.T) {
	engine := &nativeEngine{}
	// 顶层 spider（jar 地址）/wallpaper/danmaku 不读取、不崩；
	// Java 站标注已不支持，JS 站照常可装。
	result, err := engine.catvodSites(context.Background(), "", `{
		"spider": "https://example.com/spider.bin;abc123",
		"wallpaper": "http://127.0.0.1:1234/proxy?do=wallpaper",
		"danmaku": "http://127.0.0.1:1234/proxy?do=danmaku",
		"sites": [
			{"key": "a", "name": "甲站", "type": 3, "api": "csp_A"},
			{"key": "c", "name": "丙站", "type": 3,
			 "api": "https://example.com/spider.js"}
		]}`)
	if err != nil {
		t.Fatal(err)
	}
	sites, ok := result["sites"].([]catvodSite)
	if !ok || len(sites) != 2 {
		t.Fatalf("sites = %+v", result["sites"])
	}
	if sites[0].Supported || !strings.Contains(sites[0].Reason, "已不支持") {
		t.Fatalf("Java 站应标注已不支持：%+v", sites[0])
	}
	if !sites[1].Supported {
		t.Fatalf("JS 站应可装：%+v", sites[1])
	}
}

func TestPrepareCatvodSiteRejectsJavaAndPythonKinds(t *testing.T) {
	engine := &nativeEngine{}
	cases := []struct{ raw, want string }{
		{`{"key":"a","name":"甲站","type":3,"api":"csp_A"}`, "已不支持"},
		{`{"key":"b","name":"乙站","type":3,"api":"https://example.com/spider.py"}`, "内置引擎通道"},
	}
	for _, item := range cases {
		if _, err := engine.prepareCatvodSite(
			context.Background(), json.RawMessage(item.raw)); err == nil ||
			!strings.Contains(err.Error(), item.want) {
			t.Fatalf("Java/Python 误入 Go prepare 应明确报错：%v", err)
		}
	}
}

// CatVod index.js / index.js.md5 形态接口已删除：导入明确报错，
// 不拉取、不求值；普通 JSON 接口地址不受影响（见其它用例）。
func TestCatvodJSConfigRejected(t *testing.T) {
	engine := &nativeEngine{}
	for _, address := range []string{
		"https://example.com/cat/index.js",
		"https://example.com/cat/index.js.md5",
		"/tmp/cat/index.js",
	} {
		if _, err := engine.catvodSites(
			context.Background(), address, ""); err == nil ||
			!strings.Contains(err.Error(), "index.js") {
			t.Fatalf("%s 应明确拒绝 index.js 形态：%v", address, err)
		}
	}
	if isCatvodJSConfigPath("/cat/tv.json") ||
		isCatvodJSConfigPath("/cat/spider.js") {
		t.Fatal("普通 JSON/JS 爬虫地址不应误判为 index.js 接口")
	}
}

// TestCatvodDemoSpider 用 FongMi 官方 Demo 验证五入口；仓库外文件不存在时跳过。
func TestCatvodDemoSpider(t *testing.T) {
	path := filepath.Join("..", "..", "..", "fongmi-spider",
		"examples", "javascript", "spider.js")
	code, err := os.ReadFile(path)
	if err != nil {
		t.Skip("未找到 FongMi Demo spider.js")
	}
	directory := writeTestModule(t, catvodTestManifest, string(code))
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) == 0 {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, _, err := p.CatalogPage(ctx, 1, "vod_portrait")
	if err != nil || len(dramas) == 0 {
		t.Fatalf("catalog = %+v, %v", dramas, err)
	}
	drama, chapters, err := p.Detail(ctx, dramas[0].SourceID)
	if err != nil || len(chapters) == 0 || drama.Title == "" {
		t.Fatalf("detail = %+v, %d chapters, %v", drama, len(chapters), err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || media.URL != "https://media.example.invalid/play.m3u8" {
		t.Fatalf("media = %+v, %v", media, err)
	}
}

func TestCatvodFiltersAndLegacyEncoding(t *testing.T) {
	directory := writeTestModule(t, catvodTestManifest, catvodTestSpider)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 1 || len(categories[0].Filters) != 1 ||
		categories[0].Filters[0].Key != "area" ||
		len(categories[0].Filters[0].Values) != 2 {
		t.Fatalf("filters = %+v, %v", categories, err)
	}
	selection, _ := json.Marshal(map[string]string{"area": "cn"})
	encoded := "movie~f~" + base64.RawURLEncoding.EncodeToString(selection)
	dramas, _, err := p.CatalogPage(ctx, 1, encoded)
	if err != nil || len(dramas) != 1 || dramas[0].Title != "演示剧cn" {
		t.Fatalf("filtered catalog = %+v, %v", dramas, err)
	}
	if got := decodeLegacyText(encodeLegacyText("中文测试", "gbk"), "gbk"); got != "中文测试" {
		t.Fatalf("gbk roundtrip = %q", got)
	}
	if got := decodeLegacyText(encodeLegacyText("繁體測試", "big5"), "big5"); got != "繁體測試" {
		t.Fatalf("big5 roundtrip = %q", got)
	}
	// local 持久化：新 provider 实例应读到落盘的 catvod: 键。
	if err := p.(*jsProvider).storeCache("catvod:seen", `{"count":2}`, 0); err != nil {
		t.Fatal(err)
	}
	reloaded := module.provider(host)
	if value, found := reloaded.(*jsProvider).cached("catvod:seen"); !found || value != `{"count":2}` {
		t.Fatalf("persistent local = %q, %v", value, found)
	}
}

func TestCatvodRefreshFromSubscription(t *testing.T) {
	spiderV2 := strings.Replace(catvodTestSpider, "演示剧", "新版剧", 1)
	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/config.json":
			fmt.Fprintf(w, `{"sites":[{"key":"demo","name":"演示站","type":3,`+
				`"api":"%s/spider.js","searchable":1}]}`, server.URL)
		case "/spider.js":
			fmt.Fprint(w, spiderV2)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	dataDir := t.TempDir()
	engine := &nativeEngine{downloader: &Downloader{
		cfg: Config{dataDir: dataDir}, client: server.Client(),
	}}
	root := engine.downloader.moduleRoot()
	directory := filepath.Join(root, "catvod-demo")
	if err := os.MkdirAll(directory, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := strings.Replace(catvodTestManifest,
		`"searchable":1}}`,
		fmt.Sprintf(`"searchable":1,"configUrl":"%s/config.json",`+
			`"apiUrl":"%s/spider.js","codeHash":"old"}}`, server.URL, server.URL), 1)
	for name, content := range map[string]string{
		moduleManifest: manifest, moduleEntry: catvodTestSpider,
		catvodLocalFile: `{"catvod:keep":"1"}`,
	} {
		if err := os.WriteFile(filepath.Join(directory, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	result, err := engine.catvodRefresh(context.Background(), "catvod-demo", true)
	if err != nil || !result.Updated {
		t.Fatalf("refresh = %+v, %v", result, err)
	}
	code, _ := os.ReadFile(filepath.Join(directory, moduleEntry))
	if !strings.Contains(string(code), "新版剧") {
		t.Fatal("spider code not updated")
	}
	if raw, _ := os.ReadFile(filepath.Join(directory, catvodLocalFile)); string(raw) != `{"catvod:keep":"1"}` {
		t.Fatalf("local data lost: %s", raw)
	}
	again, err := engine.catvodRefresh(context.Background(), "catvod-demo", false)
	if err != nil || !again.Skipped {
		t.Fatalf("throttled refresh = %+v, %v", again, err)
	}
}

// 接口 UA 伪装：服务端只对 okhttp UA 下发配置（摸鱼式），
// 且配置藏在图片尾部 base64（饭太硬式），导入应轮换 UA 并还原。
func TestCatvodConfigUserAgentRotation(t *testing.T) {
	config := `{"spider":"https://example.invalid/spider.bin;md5;abc","sites":[` +
		`{"key":"demo","name":"演示站","type":3,"api":"https://example.invalid/spider.js","searchable":1}]}`
	disguised := append([]byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00},
		[]byte(base64.StdEncoding.EncodeToString([]byte(config)))...)
	var seen []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = append(seen, r.UserAgent())
		if !strings.HasPrefix(r.UserAgent(), "okhttp/") {
			fmt.Fprint(w, "<!doctype html><html>落地页</html>")
			return
		}
		_, _ = w.Write(disguised)
	}))
	defer server.Close()
	engine := &nativeEngine{downloader: &Downloader{
		cfg: Config{dataDir: t.TempDir()}, client: server.Client(),
	}}
	result, err := engine.catvodSites(context.Background(), server.URL+"/tv", "")
	if err != nil {
		t.Fatalf("catvodSites = %v (seen UA %v)", err, seen)
	}
	sites, _ := result["sites"].([]catvodSite)
	if len(sites) != 1 || sites[0].Key != "demo" || !sites[0].Supported {
		t.Fatalf("sites = %+v", sites)
	}
	if len(seen) == 0 || seen[0] != "okhttp/3.12.11" {
		t.Fatalf("first UA = %v, want okhttp/3.12.11 first", seen)
	}
	// 粘贴 base64 配置同样还原。
	pasted, err := engine.catvodSites(context.Background(), "",
		base64.StdEncoding.EncodeToString([]byte(config)))
	if err != nil {
		t.Fatalf("pasted base64 = %v", err)
	}
	if sites, _ := pasted["sites"].([]catvodSite); len(sites) != 1 {
		t.Fatalf("pasted sites = %+v", pasted)
	}
	// 落地页/空配置不误判。
	if decodeCatvodConfig([]byte("<html>hi</html>")) != nil {
		t.Fatal("landing page decoded as config")
	}
}

// AES 型 TVBox 配置（2423/2324）+ 中文 URL 逐段编码防双重编码。
func TestCatvod2423AndChineseURL(t *testing.T) {
	config := `{"sites":[{"key":"demo","name":"演示站","type":3,` +
		`"api":"https://example.invalid/spider.js","searchable":1}]}`
	// 按社区格式自造加密样本：密钥/IV hex 不足 16 字节以 '0' 右补。
	key := padCatvodKey([]byte("abcdef"))
	iv := padCatvodKey([]byte("iv45678901234"))
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	plain := []byte(config)
	padding := aes.BlockSize - len(plain)%aes.BlockSize
	for index := 0; index < padding; index++ {
		plain = append(plain, byte(padding))
	}
	cipherText := make([]byte, len(plain))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(cipherText, plain)
	encoded := "2423" + hex.EncodeToString([]byte("abcdef")) + "2324" +
		hex.EncodeToString(cipherText) + hex.EncodeToString([]byte("iv45678901234"))
	if got := decodeCatvodConfig([]byte(encoded)); string(got) != config {
		t.Fatalf("2423 decode = %s", got)
	}
	// 带 [8位]**base64 外层同样还原。
	wrapped := "abcd1234**" + base64.StdEncoding.EncodeToString([]byte(encoded))
	if got := decodeCatvodConfig([]byte(wrapped)); string(got) != config {
		t.Fatalf("wrapped 2423 decode = %s", got)
	}
	// 中文路径逐段编码，已编码段不双重编码。
	if got := normalizeCatvodURL("http://example.com/中文/剧.js?名=值"); got !=
		"http://example.com/%E4%B8%AD%E6%96%87/%E5%89%A7.js?%E5%90%8D=%E5%80%BC" {
		t.Fatalf("normalize = %s", got)
	}
	already := "http://example.com/%E4%B8%AD%E6%96%87/a.js"
	if got := normalizeCatvodURL(already); got != already {
		t.Fatalf("double encode = %s", got)
	}
}

// 旧式爬虫：assets 副作用 import + CryptoJS/req 全局 + __jsEvalReturn，
// 真机聚合短剧站即此形态，曾报 SyntaxError: Unexpected reserved word。
func TestCatvodLegacyJsEvalReturn(t *testing.T) {
	spider := "import 'assets://js/lib/crypto-js.js';\n" +
		"async function init(cfg) {}\n" +
		"async function home(filter) {\n" +
		"  return JSON.stringify({class: [{type_id: 'a', type_name: '聚合'}]});\n}\n" +
		"async function category(tid, pg, filter, extend) {\n" +
		"  const sign = CryptoJS.MD5('abc').toString(CryptoJS.enc.Hex);\n" +
		"  if (sign !== '900150983cd24fb0d6963f7d28e17f72') throw new Error('md5 ' + sign);\n" +
		"  const enc = CryptoJS.enc.Base64.stringify(CryptoJS.enc.Utf8.parse('hi'));\n" +
		"  if (CryptoJS.enc.Utf8.stringify(CryptoJS.enc.Base64.parse(enc)) !== 'hi') throw new Error('b64');\n" +
		"  if (typeof req !== 'function') throw new Error('req 缺失');\n" +
		"  return JSON.stringify({list: [{vod_id: '1', vod_name: '旧式剧'}], page: 1, pagecount: 1, limit: 20, total: 1});\n}\n" +
		"async function detail(id) { return JSON.stringify({list: [{vod_id: id, vod_name: '旧式剧', vod_play_from: '线', vod_play_url: '第1集$p1'}]}); }\n" +
		"async function play(flag, id) { return JSON.stringify({parse: 0, url: 'https://example.invalid/v.m3u8'}); }\n" +
		"async function search(wd, quick, pg) { return JSON.stringify({list: [], page: 1, pagecount: 1}); }\n" +
		"export function __jsEvalReturn() { return {init, home, category, detail, play, search}; }\n"
	directory := writeTestModule(t, catvodTestManifest, spider)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 1 || categories[0].ID != "a" {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, _, err := p.CatalogPage(ctx, 1, "a")
	if err != nil || len(dramas) != 1 || dramas[0].Title != "旧式剧" {
		t.Fatalf("catalog = %+v, %v", dramas, err)
	}
}

// ---- host.* 兼容面（.wv.js）与新旧 catvod 面 ----

type catvodWvTestHost struct {
	moduleTestHost
}

func (host *catvodWvTestHost) Fetch(_ context.Context, request HTTPRequest) (HTTPResponse, error) {
	host.requests = append(host.requests, request)
	switch {
	case strings.Contains(request.URL, ".invalid/api"):
		return HTTPResponse{Status: 200, URL: request.URL,
			Header: map[string][]string{
				"Content-Type": {"application/json"},
				"Set-Cookie":   {"token=xyz; Path=/"},
				"X-Test":       {"yes"},
			},
			Body: []byte(`{"title":"接口剧"}`)}, nil
	case strings.Contains(request.URL, ".invalid/play"):
		return HTTPResponse{Status: 200, URL: request.URL,
			Header: map[string][]string{"Content-Type": {"text/html"}},
			Body: []byte(`<html><head><title>播放页</title></head><body>` +
				`<script>var u="https:\/\/cdn.example.invalid\/v.m3u8?t=1";</script>` +
				`</body></html>`)}, nil
	case strings.Contains(request.URL, ".invalid/frame"):
		return HTTPResponse{Status: 200, URL: request.URL,
			Header: map[string][]string{"Content-Type": {"text/html"}},
			Body:   []byte(`<html><body><iframe src="/play"></iframe></body></html>`)}, nil
	default:
		return HTTPResponse{Status: 200, URL: request.URL,
			Header: map[string][]string{"Content-Type": {"text/html; charset=utf-8"}},
			Body: []byte(`<html><head><title>列表页</title></head><body>` +
				`<article class="video" data-id="wv-01"><h2> 网页剧 </h2>` +
				`<a href="/detail/1">详情</a></article>` +
				`<article class="video" data-id="wv-02"><h2>第二部</h2></article>` +
				`</body></html>`)}, nil
	}
}

func TestCatvodHostNamespace(t *testing.T) {
	spider := `
import {Spider, net, local, dialog, js} from "catvod";
function check(cond, msg) { if (!cond) throw new Error(msg); }
export default class Wv extends Spider {
  async init(extend) {
    // host.cache 真做：fallback/has/keys/remove/clear
    check(host.cache.get("missing", "fb") === "fb", "cache fallback");
    check(host.cache.get("missing") === null, "cache miss null");
    host.cache.set("k1", {n: 1});
    host.cache.set("k2", "v2");
    check(host.cache.get("k1").n === 1, "cache object");
    check(host.cache.has("k2") && !host.cache.has("nope"), "cache has");
    check(host.cache.keys().sort().join(",") === "k1,k2", "cache keys " + host.cache.keys());
    check(host.cache.remove("k1") === true && !host.cache.has("k1"), "cache remove");
    host.cache.clear();
    check(host.cache.keys().length === 0, "cache clear");
    host.cache.set("keep", "yes");
    // dialog 取消语义（同步，await 亦可）
    check(host.dialog.input("t", "m", "d") === "", "dialog input cancel");
    check(host.dialog.password("t", "m") === "", "dialog password cancel");
    check(host.dialog.confirm("t", "m") === false, "dialog confirm cancel");
    check(host.dialog.select("t", "m", ["a", "b"]) === -1, "dialog select cancel");
    const custom = host.dialog.custom("t", "m", "", "确定", "取消", "", false);
    check(custom.button === "" && custom.input === "", "dialog custom cancel");
    host.dialog.alert("t", "m");
    host.toast.show("提示", "short");
    host.toast("提示2", "long");
    check((await dialog.show({title: "x"})) === null, "catvod dialog.show");
    check(dialog.input("t", "m") === "", "dialog 同面");
    // window 可见状态
    check(host.window.visible() === false && host.window.isVisible() === false, "window hidden");
    host.window.show();
    check(host.window.visible() === true, "window show");
    host.window.hide();
    check(host.window.isVisible() === false, "window hide");
    host.window.show("https://api.example.invalid/home");
    check(host.window.visible() === true, "window show url");
    host.window.close();
    check(host.window.visible() === false, "window close");
    // local 新面 + js 面
    local.set("a", 1);
    check(local.has("a") && local.keys().includes("a"), "local has/keys");
    local.remove("a");
    check(!local.has("a"), "local remove");
    local.set("b", 2);
    local.clear();
    check(!local.has("b") && host.cache.get("keep") === "yes",
      "local clear 不误删 host.cache");
    check((await js.eval("1 + 2")) === 3, "js.eval");
    check((await js.run("'x'")) === "x", "js.run");
    host.log("日志", {a: 1});
    check(typeof net.req === "function" && typeof net.fetch === "function", "net 面");
    check(this.host === host && this.cache === host.cache, "Spider host 面");
  }
  homeContent(filter) {
    return {class: [{type_id: "movie", type_name: "电影"}]};
  }
  async categoryContent(tid, pg, filter, extend) {
    // host.fetch 真请求 + res 面
    const res = await host.fetch("https://api.example.invalid/api", {
      method: "POST", headers: {"Referer": "https://api.example.invalid/"},
      body: JSON.stringify({password: "x"}),
    });
    check(res.ok && res.status === 200, "host.fetch status");
    check(res.headers.get("x-test") === "yes", "host.fetch headers.get");
    check((await res.json()).title === "接口剧", "host.fetch json");
    check(res.body.includes("接口剧") && (await res.text()) === res.body, "host.fetch body/text");
    // Set-Cookie 已入 jar；手动 set/get/remove
    check(host.cookies.get("https://api.example.invalid/").includes("token=xyz"),
      "cookies from set-cookie: " + host.cookies.get("https://api.example.invalid/"));
    host.cookies.set("https://api.example.invalid/", "sid=abc; Path=/");
    check(host.cookies.get("https://api.example.invalid/x").includes("sid=abc"), "cookies set/get");
    host.cookies.set("extra=1");
    check(host.cookies.get("https://api.example.invalid/").includes("extra=1"),
      "cookies set 省略 url");
    check(host.cookies.remove("https://api.example.invalid/", "extra") === true, "cookies remove url+name");
    check(!host.cookies.get("https://api.example.invalid/").includes("extra=1"), "cookies removed");
    // 全局 fetch + res.doc DOM 面
    const pageRes = await fetch("https://api.example.invalid/list");
    check(pageRes.doc.querySelector("article.video h2").textContent.trim() === "网页剧",
      "res.doc querySelector");
    check(pageRes.doc.querySelectorAll("article.video").length === 2, "res.doc querySelectorAll");
    check(pageRes.doc.querySelector("article.video a").href ===
      "https://api.example.invalid/detail/1", "res.doc href 补全");
    check(pageRes.doc.fixUrl("/x") === "https://api.example.invalid/x", "res.doc fixUrl");
    check(pageRes.doc.title === "列表页", "res.doc title");
    // 旧全局 req + net.get/post/fetch
    const viaReq = await req("https://api.example.invalid/api");
    check(viaReq.code === 200 && viaReq.status === 200 && viaReq.ok, "req 全局");
    check((await net.get("https://api.example.invalid/api")).code === 200, "net.get");
    check((await net.post("https://api.example.invalid/api", {a: 1})).code === 200, "net.post");
    check((await net.fetch("https://api.example.invalid/api")).ok, "net.fetch");
    // host.page / document / location
    const opened = await host.page.open("https://api.example.invalid/list");
    check(opened.url === "https://api.example.invalid/list" && opened.title === "列表页",
      "host.page.open");
    check(host.page.url === opened.url && host.page().title === "列表页", "host.page 状态");
    check(document.querySelector("article.video h2").textContent.trim() === "网页剧",
      "document 当前页");
    check(location.hostname === "api.example.invalid", "location 当前页");
    check(document.cookie.includes("sid=abc"), "document.cookie");
    // sniff 同步真抓（含 iframe 一层），无媒体返回 null
    const sniffed = sniff("https://api.example.invalid/play", "", ".m3u8|.mp4", 15,
      {"Referer": "https://api.example.invalid/"});
    check(sniffed && sniffed.url === "https://cdn.example.invalid/v.m3u8?t=1",
      "sniff 直链 " + JSON.stringify(sniffed));
    const framed = host.sniff("https://api.example.invalid/frame");
    check(framed && framed.url.includes(".m3u8"), "host.sniff iframe");
    check(host.sniff("https://api.example.invalid/list") === null, "sniff 无媒体 null");
    check(host.cache.get("keep") === "yes", "cache 跨入口保留");
    return {list: [{vod_id: "wv-01", vod_name: "网页剧"}], page: 1, pagecount: 1, limit: 20, total: 1};
  }
  detailContent(ids) {
    return {list: [{vod_id: ids[0], vod_name: "网页剧",
      vod_play_from: "线一$$$线二", vod_play_url: "第1集$p1$$$第1集$p2"}]};
  }
  playerContent(flag, id, vipFlags) {
    if (id === "p1") {
      // 只调 player.open 不回 url，resolveMedia 应接住。
      host.player.open({url: "https://cdn.example.invalid/open.m3u8",
        header: {"Referer": "https://api.example.invalid/"}});
      return {};
    }
    return {type: "wvplayer", url: "https://api.example.invalid/play",
      headers: {"Referer": "https://api.example.invalid/"}, playerSelector: "#player"};
  }
}
`
	directory := writeTestModule(t, catvodTestManifest, spider)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodWvTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 1 {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, _, err := p.CatalogPage(ctx, 1, "movie")
	if err != nil || len(dramas) != 1 || dramas[0].Title != "网页剧" {
		t.Fatalf("catalog = %+v, %v", dramas, err)
	}
	// cookie jar 真带上请求头（sid 手动写入后后续请求应携带）。
	sawCookie := false
	for _, request := range host.requests {
		if strings.Contains(request.Header["Cookie"], "sid=abc") {
			sawCookie = true
		}
	}
	if !sawCookie {
		t.Fatalf("请求未携带 jar cookie：%+v", host.requests)
	}
	detailer, ok := providerAs[LineDetailer](p)
	if !ok {
		t.Fatal("line detailer capability missing")
	}
	_, lines, err := detailer.DetailLines(ctx, "wv-01")
	if err != nil || len(lines) != 2 {
		t.Fatalf("lines = %+v, %v", lines, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: lines[0].Chapters[0]})
	if err != nil || media.URL != "https://cdn.example.invalid/open.m3u8" ||
		media.Referer != "https://api.example.invalid/" {
		t.Fatalf("player.open media = %+v, %v", media, err)
	}
	media, err = p.ResolveMedia(ctx, Task{Chapter: lines[1].Chapters[0]})
	if err != nil || media.URL != "https://api.example.invalid/play" ||
		!media.Parse || media.Referer != "https://api.example.invalid/" {
		t.Fatalf("wvplayer media = %+v, %v", media, err)
	}
}

// .wv.js 形态：顶层 baseUrl/routes/六方法，无 import/export，
// routes 导航抓页后方法读 document，fetch 走 host.fetch。
func TestCatvodWvTopLevelRoutes(t *testing.T) {
	spider := `
const baseUrl = 'https://api.example.invalid';
var routes = {
  homeContent: function (filter) { return baseUrl + '/list'; },
  categoryContent: function (tid, pg, filter, extend) {
    return baseUrl + '/list?page=' + pg;
  },
  detailContent: function (ids) { return baseUrl + '/list'; },
  searchContent: function (key, quick, pg) { return false; },
  playerContent: function (flag, id, vipFlags) { return false; }
};
async function homeContent(filter) {
  if (!document.querySelector('article.video')) throw new Error('routes 未导航');
  host.cache.set('from', 'wv');
  return {class: [{type_id: 'movie', type_name: '电影'}], filters: {movie: []}};
}
async function categoryContent(tid, pg, filter, extend) {
  var cards = document.querySelectorAll('article.video');
  var list = [];
  cards.forEach(function (card) {
    list.push({vod_id: card.getAttribute('data-id'),
      vod_name: card.querySelector('h2').textContent.trim()});
  });
  if (host.cache.get('from') !== 'wv') throw new Error('cache 丢失');
  return {page: 1, pagecount: 1, limit: 20, total: list.length, list: list};
}
async function detailContent(ids) {
  return {list: [{vod_id: ids[0], vod_name: '网页剧',
    vod_play_from: '线', vod_play_url: '第1集$p1'}]};
}
async function searchContent(key, quick, pg) {
  var res = await host.fetch(baseUrl + '/api');
  var data = await res.json();
  return {list: [{vod_id: 'wv-01', vod_name: data.title}], page: 1, pagecount: 1};
}
async function playerContent(flag, id, vipFlags) {
  var result = sniff(baseUrl + '/play', '', '.m3u8', 15, {});
  if (result && result.url) return result;
  return {type: 'wvplayer', url: baseUrl + '/play'};
}
`
	directory := writeTestModule(t, catvodTestManifest, spider)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodWvTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 1 || categories[0].ID != "movie" {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, _, err := p.CatalogPage(ctx, 1, "movie")
	if err != nil || len(dramas) != 2 || dramas[0].Title != "网页剧" {
		t.Fatalf("catalog = %+v, %v", dramas, err)
	}
	searcher, ok := providerAs[Searcher](p)
	if !ok {
		t.Fatal("search capability missing")
	}
	found, _, err := searcher.Search(ctx, 1, "网页")
	if err != nil || len(found) != 1 || found[0].Title != "接口剧" {
		t.Fatalf("search = %+v, %v", found, err)
	}
	_, chapters, err := p.Detail(ctx, "wv-01")
	if err != nil || len(chapters) != 1 {
		t.Fatalf("detail chapters = %+v, %v", chapters, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || media.URL != "https://cdn.example.invalid/v.m3u8?t=1" {
		t.Fatalf("media = %+v, %v", media, err)
	}
}

// 旧式顶层五入口（无 __jsEvalReturn）与 module.exports 形态。
func TestCatvodLegacyTopLevelAndCommonJS(t *testing.T) {
	legacy := `
import {CryptoJS as CJ} from 'assets://js/lib/crypto-js.js';
async function init(cfg) {
  if (CJ.MD5('abc').toString() !== '900150983cd24fb0d6963f7d28e17f72') {
    throw new Error('assets 具名 import 未绑定');
  }
}
async function home(filter) {
  return JSON.stringify({class: [{type_id: 'a', type_name: '聚合'}]});
}
async function category(tid, pg, filter, extend) {
  return JSON.stringify({list: [{vod_id: '1', vod_name: '旧式剧'}],
    page: 1, pagecount: 1, limit: 20, total: 1});
}
async function detail(id) {
  return JSON.stringify({list: [{vod_id: id, vod_name: '旧式剧',
    vod_play_from: '线', vod_play_url: '第1集$p1'}]});
}
async function play(flag, id) {
  return JSON.stringify({parse: 0, url: 'https://example.invalid/v.m3u8'});
}
async function search(wd, quick, pg) {
  return JSON.stringify({list: [], page: 1, pagecount: 1});
}
`
	commonJS := `
module.exports = {
  homeContent: function () { return {class: [{type_id: 'b', type_name: '丙站'}]}; },
  categoryContent: function () {
    return {list: [{vod_id: '2', vod_name: '丙剧'}], page: 1, pagecount: 1};
  },
  detailContent: function (ids) {
    return {list: [{vod_id: ids[0], vod_name: '丙剧',
      vod_play_from: '线', vod_play_url: '第1集$p1'}]};
  },
  playerContent: function () {
    return {parse: 0, url: 'https://example.invalid/c.m3u8'};
  }
};
`
	for name, code := range map[string]string{"legacy": legacy, "commonjs": commonJS} {
		directory := writeTestModule(t, catvodTestManifest, code)
		module, err := readModule(directory)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		host := &catvodWvTestHost{}
		host.state = map[string][]byte{}
		p := module.provider(host)
		ctx := context.Background()
		categories, err := p.Categories(ctx, false)
		if err != nil || len(categories) != 1 {
			t.Fatalf("%s categories = %v, %v", name, categories, err)
		}
		dramas, _, err := p.CatalogPage(ctx, 1, categories[0].ID)
		if err != nil || len(dramas) != 1 {
			t.Fatalf("%s catalog = %+v, %v", name, dramas, err)
		}
	}
}

// redirect:false 回归：catvod 清单 API 写死 1，noRedirect 不得被
// API>=2 门控丢弃；爬虫应拿到 302 与 Location 自行提直链。
type catvodRedirectHost struct {
	catvodTestHost
}

func (host *catvodRedirectHost) Fetch(_ context.Context,
	request HTTPRequest) (HTTPResponse, error) {
	host.requests = append(host.requests, request)
	if request.NoRedirect {
		return HTTPResponse{Status: 302, URL: request.URL,
			Header: map[string][]string{
				"Location": {"https://media.example.invalid/direct.m3u8"},
			}}, nil
	}
	return HTTPResponse{Status: 200, URL: "https://media.example.invalid/direct.m3u8",
		Header: map[string][]string{}, Body: []byte("followed")}, nil
}

func TestCatvodRedirectFalseReturnsLocation(t *testing.T) {
	spider := `
import {Spider} from "catvod";
export default class Demo extends Spider {
  async homeContent() {
    const res = await this.net.req("https://api.example.invalid/go", {
      redirect: false,
    });
    return {class: [{
      type_id: String(res.code),
      type_name: res.headers.location || "",
    }]};
  }
}`
	directory := writeTestModule(t, catvodTestManifest, spider)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodRedirectHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	categories, err := p.Categories(context.Background(), false)
	if err != nil || len(categories) != 1 ||
		categories[0].ID != "302" ||
		categories[0].Name != "https://media.example.invalid/direct.m3u8" {
		t.Fatalf("redirect:false 应返回 302 Location：%+v, %v", categories, err)
	}
	if len(host.requests) != 1 || !host.requests[0].NoRedirect ||
		host.requests[0].FollowRedirects {
		t.Fatalf("宿主请求应带 NoRedirect：%+v", host.requests)
	}
}
