"use strict";
// VidHub影视 vidhub.tv：分类浏览、搜索、在线播放。
// 链路：
//   首页/全部   GET /
//   分类       GET /vodshow/{cat}--------{page}---.html
//   搜索       GET /vodsearch/{关键词}-------------.html
//   详情       GET /voddetail/{vid}.html
//   播放页     GET /vodplay/{vid}-{sid}-{nid}.html
//   播放器入口 iframe /player/?u=<token>，解析 /player/api/resolve.php?u=<token> 返回 m3u8。
// 接口版本 1（api=1），请求头带桌面 UA 与 Referer。

var HOST = "https://vidhub.tv";
var UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";

var CATEGORIES = [
  { id: "1", name: "电影" },
  { id: "2", name: "电视剧" },
  { id: "3", name: "综艺" },
  { id: "4", name: "动漫" },
  { id: "29", name: "短剧" },
  { id: "30", name: "纪录片" }
];

function clean(s) {
  return String(s || "")
    .replace(/<[^>]+>/g, " ")
    .replace(/&nbsp;/g, " ")
    .replace(/&amp;/g, "&")
    .replace(/&quot;/g, '"')
    .replace(/&#0?39;|&apos;/g, "'")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/\s+/g, " ")
    .trim();
}

function fetchHtml(path, referer) {
  var resp = host.fetch({
    url: HOST + path,
    followRedirects: true,
    anyStatus: true,
    timeoutMs: 12000,
    headers: {
      "User-Agent": UA,
      "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
      "Referer": referer || (HOST + "/")
    }
  });
  var body = resp && resp.body;
  if (typeof body !== "string") body = host.utf8Decode(body);
  return String(body || "");
}

function toDrama(id, title, cover, remark) {
  title = clean(title);
  return {
    id: host.dramaId(String(id)),
    source: host.source,
    sourceId: String(id),
    title: title,
    name: title,
    desc: "",
    intro: "",
    cover: cover || "",
    coverUrl: cover || "",
    totalEpisode: 0,
    remark: clean(remark || ""),
    tags: []
  };
}

// 片单：优先 <div class="module-item"> 分块，回退 module-line-list 段内全局匹配。
function parseList(html) {
  var out = [], seen = {}, src = String(html || "");
  var blocks = [];
  var reItem = /<div class="module-item">/g;
  var starts = [], m;
  while ((m = reItem.exec(src)) !== null) starts.push(m.index);
  if (starts.length) {
    for (var i = 0; i < starts.length; i++) {
      var end = starts[i + 1] || starts[i] + 4000;
      blocks.push(src.slice(starts[i], end));
    }
  } else {
    var lineM = /<div class="module-list module-line-list"[^>]*>([\s\S]*?)<\/div>\s*<\/div>/.exec(src);
    blocks.push(lineM ? lineM[1] : src);
  }
  blocks.forEach(function (blk0) {
    var blk = blk0.slice(0, 2000);
    var idM = /href="\/voddetail\/(\d+)\.html"[^>]*title="([^"]*)"/.exec(blk);
    if (!idM) return;
    var vid = idM[1], title = clean(idM[2]);
    if (!vid || seen[vid] || !title) return;
    var img = /(?:data-src|data-original|src)="(https?:\/\/[^"]+\.(?:jpg|jpeg|png|webp))"/i.exec(blk);
    var cover = img ? img[1] : "";
    var rm = /class="[^"]*module-item-note[^"]*"[^>]*>([^<]+)</.exec(blk) ||
      /class="[^"]*module-item-text[^"]*"[^>]*>([^<]+)</.exec(blk);
    var remark = rm ? clean(rm[1]) : "";
    seen[vid] = true;
    out.push(toDrama(vid, title, cover, remark));
  });
  return out;
}

function categoryPath(cat, page) {
  if (!cat || cat === "latest" || cat === "all" || cat === "0") return "/";
  return "/vodshow/" + cat + "--------" + page + "---.html";
}

function validCategory(category) {
  var cat = String(category || "").trim();
  return cat === "" || cat === "all" || cat === "0" ||
    CATEGORIES.some(function (c) { return c.id === cat; });
}

module.exports = {
  validCategory: validCategory,
  categories: function () { return CATEGORIES; },
  catalogPage: function (page, category) {
    page = Math.max(1, Number(page) || 1);
    var cat = String(category || "").trim();
    if (!validCategory(cat)) throw new Error("VidHub影视没有分类 " + cat);
    var html = fetchHtml(categoryPath(cat, page), HOST + "/");
    var items = parseList(html);
    var more = false;
    var pm = /\/vodshow\/\d+--------(\d+)---\.html/.exec(html);
    if (pm) more = parseInt(pm[1], 10) > page;
    return { items: items, hasMore: more };
  },
  search: function (page, query) {
    query = String(query || "").trim();
    if (!query) return { items: [], hasMore: false };
    var path = "/vodsearch/" + encodeURIComponent(query) + "-------------.html";
    var html = fetchHtml(path, HOST + "/");
    return { items: parseList(html), hasMore: false };
  },
  detail: function (sourceId) {
    var m = /(\d+)/.exec(String(sourceId || ""));
    if (!m) throw new Error("VidHub影视剧集 ID 无效");
    var vid = m[1];
    var html = fetchHtml("/voddetail/" + vid + ".html", HOST + "/");

    var title = "";
    var tm = /<h1[^>]*>([\s\S]*?)<\/h1>/.exec(html);
    if (tm) {
      title = clean(tm[1]);
    } else {
      var tt = /<title>([^<]*)<\/title>/.exec(html);
      if (tt) title = clean(tt[1].split("-")[0]);
    }
    var coverM = /<img[^>]*data-src="(https?:\/\/[^"]+\.(?:jpg|jpeg|png|webp))"/i.exec(html) ||
      /property="og:image"[^>]*content="([^"]+)"/.exec(html);
    var cover = coverM ? coverM[1] : "";
    if (cover.indexOf("//") === 0) cover = "https:" + cover;
    var descM = /<meta[^>]+name="description"[^>]*content="([^"]*)"/.exec(html);
    var desc = descM ? clean(descM[1]) : "";

    // 线路名（data-dropdown-value），顺序与播放器块一一对应。
    var lines = [], lm;
    var reLine = /data-dropdown-value="([^"]+)"/g;
    while ((lm = reLine.exec(html)) !== null) lines.push(clean(lm[1]));

    // 按播放器块切段，每段内取该线路的选集。
    var segs = html.split("module-list module-player-list");
    var playLines = [];
    for (var i = 1; i < segs.length; i++) {
      var seg = segs[i].slice(0, 6000);
      var eps = [], em;
      var reEp = /href="\/vodplay\/(\d+)-(\d+)-(\d+)\.html"[^>]*title="([^"]*)"/g;
      while ((em = reEp.exec(seg)) !== null) eps.push(em);
      if (!eps.length) continue;
      var lineName = lines[playLines.length] || ("线路" + (playLines.length + 1));
      var chapters = eps.map(function (e) {
        var epTitle = clean(e[4]).replace(/^播放/, "");
        var key = e[1] + "-" + e[2] + "-" + e[3];
        return {
          id: host.chapterId(vid, key),
          source: host.source,
          title: epTitle,
          currentEpisode: parseInt(e[3], 10),
          videoUrl: key,
          pageUrl: HOST + "/vodplay/" + key + ".html",
          referer: HOST + "/"
        };
      });
      playLines.push({ id: lineName, name: lineName, chapters: chapters });
    }

    var drama = toDrama(vid, title || ("剧集 " + vid), cover, "");
    drama.desc = desc;
    drama.intro = desc;
    return { drama: drama, chapters: [], playLines: playLines };
  },
  resolveMedia: function (task) {
    var chapter = (task && task.chapter) || {};
    var raw = String(chapter.videoUrl || "");
    var m = /^(\d+)-(\d+)-(\d+)$/.exec(raw);
    if (!m) throw new Error("播放地址无效，请重新打开详情页");
    var vid = m[1], sid = m[2], nid = m[3];
    var playPath = "/vodplay/" + vid + "-" + sid + "-" + nid + ".html";
    var html = fetchHtml(playPath, HOST + "/voddetail/" + vid + ".html");

    var iframeM = /<iframe[^>]*src="([^"]+)"/.exec(html) ||
      /src="(https?:\/\/[^"]*player[^"]*\?u=[^"]+)"/.exec(html);
    if (!iframeM) throw new Error("播放器入口未找到");
    var pu = iframeM[1];
    if (pu.indexOf("/") === 0) pu = HOST + pu;
    var um = /u=([^&]+)/.exec(pu);
    if (!um) throw new Error("播放器参数未找到");
    var u = um[1];

    var resp = host.fetch({
      url: HOST + "/player/api/resolve.php?u=" + u,
      followRedirects: true,
      anyStatus: true,
      timeoutMs: 12000,
      headers: {
        "User-Agent": UA,
        "Accept": "application/json, text/javascript, */*;q=0.8",
        "Referer": pu,
        "X-Requested-With": "XMLHttpRequest"
      }
    });
    var body = resp && resp.body;
    if (typeof body !== "string") body = host.utf8Decode(body);
    var json;
    try { json = JSON.parse(String(body || "")); } catch (e) { throw new Error("播放解析返回无效"); }
    if (json.code != 200 || !json.url) throw new Error("播放解析失败：" + (json.code || "未知"));
    var url = String(json.url);
    if (url.indexOf("//") === 0) url = "https:" + url;

    return {
      url: url,
      referer: HOST + "/",
      parse: false,
      credentials: {
        cookie: "",
        referer: HOST + "/",
        origin: HOST,
        userAgent: UA,
        omitFetchMetadata: true
      }
    };
  }
};
