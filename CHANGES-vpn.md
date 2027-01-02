# 小果影视 2.2.0+357（versionCode 2357）改动说明

## 版本号改 2.2.0（用户要求）
- 显示版本名由 2.0.0 改为 2.2.0，内外显示一致、界面不露构建号；
  内部 versionCode 按规则 2000+357=2357 递增，可覆盖 2.0.0 版保留数据。
- 除版本号外无功能代码改动，以下为 2.0.0+356 的改动说明。

## 120Hz 原生 + 流畅度轮（用户追加）
- 120Hz：原有 preferHighRefreshRate 请求同分辨率最高显示模式
  （preferredDisplayModeId + 反射 min/max preferred refresh
  rate，onCreate/onResume 调用）；本轮补 Surface.setFrameRate
  双路投票（MIUI 忽略其一时另一条生效）、配置变化（旋转等）
  后重新请求。代码内无 60Hz 锁帧/限帧（全仓核查）；Impeller
  默认开启（兼容渲染开关才关，保留）；播放页/小窗/转场无单独
  限帧。真机实际刷新率未经验证，需用户真机确认。
- 不重叠：2.2.7 转场快照冻结保持（SnapshotWidget）；被盖页
  冻结守卫、迷你条转场不叠动画、流量推送只刷新状态卡等既有
  措施核查在位，本轮未发现新的重叠/重影实证，未改。
- 不相互占用：预取并发 2+FIFO、封面队列限并发、追更/订阅
  更新仅前台、健康检查 lazy、播放时预加载让路等既有措施
  核查在位；图片缓存 192MB/1200、封面按显示宽解码。本轮无
  新实证卡顿点，不为改而改。
- 无用代码：analyze 无 unused/dead_code（105 条既有 info 弃用
  提示）；lib 无未引用文件；删除功能残留整链清理（Dart+Go
  更新/统计/云更新，游客账号设备号保留）。Go 导出/平台通道/
  动态模块无法证明无用，保留。

## 删除死功能（用户确认清单）
- 删：检查更新、启动时检查更新、匿名使用统计、GitHub 重建版/
  Telegram 群组与频道死条目、老板键。UI 与后台整链删除：
  启动流程不再上报统计、不再查 App 更新、不再调内置模块云
  更新；首次启动协议页统计说明句同步删；设置存储三键
  （checkUpdates/shareUsage/ignoredUpdate）一并移除。
- 站源模块更新提醒解耦保留：不再受已删的检查更新开关控制，
  启动照常提醒（管理员/未锁定时）。
- 「感谢赞助 · mnyyds」改名「作者 · mnyyds」，链接不变；
  GitHub · 原作者、播放调试日记、兼容渲染、翻译站源内容、
  语言切换及多用户/封面模糊/无痕/局域网扫码/备份清理/手动
  代理/首次启动协议页全部保留。小窗贴边隐藏/贴边自动暂停
  保留不动。老板键桌面端原生热键处理代码未删（无 Dart 调用
  后不会注册，属惰性死代码），移动端本无入口。
- 播放/预加载/转场代码路径未触碰。

## 模块导出（用户追加）
- 入口：我的 → 模块 → 已安装：每张卡片「导出」按钮（详情弹窗、
  电视菜单同有），页眉「导出全部」。
- 导出格式与导入完全一致：已装模块（手动/在线仓库/内置同一存储
  moduleRoot/<id>/manifest.json+main.js）原样打成根目录 zip，
  文件名「模块名-版本.zip」；经系统保存对话框存到用户选的位置，
  取消不报错。导出的文件用「手动 → 选择本地文件」多选即可装回，
  名称/版本/脚本/配置往返无损（Go 测试覆盖）。
- 全部导出为一个「小果影视模块导出-日期.zip」，内含每个模块一个
  zip（重名加序号不覆盖）；导入端识别 zip 套 zip 自动展开逐个
  安装，普通模块 zip 不受影响。
- 失败明确提示：模块文件不完整/已损坏单导报错，全部导出时跳过
  并在结果里列出；内置模块与普通模块同存储可正常导出，磁盘
  副本缺失时回退内置嵌入原版。

## 版本号改 2.0.0（用户要求）
- 显示版本名改 2.0.0：系统应用信息与 app 内设置/关于等
  所有可见处只显示 2.0.0，不显示构建号。
- 内部 versionCode 保持递增规则 2000+356=2356 不变，
  可覆盖 2.2.7（2355）；更新检查以构建号比较为准，
  版本名回退不误判更新。

## 继续观看能进但慢（2.2.7 真机反馈）提速
- 慢在哪（代码证据）：①继续观看大卡片的剧不在预取名单
  （预取只覆盖网格前 6 部），且预取并发 1、无队列、超出
  直接丢弃；②详情缓存纯内存 10 分钟，划掉后台/进程重启
  全失，每次点进去等完整详情往返（模块内串行多请求）；
  ③过期缓存 seed 了选集仍等网络才通知起播，缓存没省
  串行段；④新鲜缓存+autoplay 有永不起播 bug（构造后才
  挂监听、load 直接 return 不通知），幕布转满 8 秒；
  ⑤系列/补充元数据在详情回来同刻与 resolve 抢核心限流
  名额（默认 3）和模块实例，拖慢首帧。
- 怎么改：详情+选集落盘缓存（每用户一份、最多 24 部、
  7 天内可先行），点进去立即用缓存渲染选集并起播，后台
  刷新无感替换（SWR），失败保留缓存；新鲜缓存补发通知
  修 autoplay；继续观看大卡片进预取名单排队首，预取改
  并发 2+FIFO 队列不丢弃；走订阅代理的模块跳过预取
  （不播放不耗订阅流量，只靠落盘缓存+点击后并行）；
  系列/补充延后 3 秒再发，让 resolve 先行。普通列表进
  详情同链路受益；2.2.7 超时/重试/幕布逻辑不动。
- 播放页退出箭头与主页图标统一：头部图标统一 24px
  rounded 规范，向下箭头改自绘同等线宽圆头 chevron
  （原 Material 细线 32px 与实心主页粗细不一致）；
  竖屏/横屏/音频/详情返回与主页图标逐页核对同尺寸。


## 2.2.7 转场真根因 + 继续观看转圈（用户录屏追加）
- 转场根因（录屏约 1 秒、重影叠字，设定 350ms 本身没问题）：
  转场中两页都是活页面，下层详情被覆盖时仍整页重建（冻结守卫
  只看本页 animation、没看 secondaryAnimation）、壳层玻璃
  （dock 液态玻璃/迷你条 sigma24/页眉）每帧对移动 backdrop
  重采样、整页 RepaintBoundary 多压一层全屏图层且页内更新即
  整页重栅格、变暗层 FadeTransition 全屏离屏、迷你条返回时
  再叠 380ms 入场、壳层任何导航通知都 setState 整壳。
- 修复：转场整页快照冻结（TransitionFreeze，官方 Cupertino
  同款 SnapshotWidget permissive，平台视图自动回退活渲染，
  动漫/漫画自定义路由同套）；去掉整页 RepaintBoundary；变暗
  改色值动画；详情冻结守卫扩到 secondaryAnimation；迷你条
  转场中出现/消失不叠动画、静止 260ms；壳层只在覆盖状态
  真变化时重建；音频封面 ShaderMask 加 RepaintBoundary 隔离。
  静止画面与视觉风格不变。
- 继续观看/记录入口转圈：autoplay 幕布页无超时，详情桥接
  超时 40 秒，慢/挂起时无限转圈（很多模块都这样；划掉后台
  能好的是进程内排队/僵死连接，好不了的是记录 id 过期）。
  修复：幕布最多 8 秒落幕显示详情加载态（失败有提示+重试，
  数据回来仍自动起播）；详情单次等待 15 秒超时自动重试一次
  （新 worker/新连接绕开僵死状态）；系列/补充元数据等详情
  回来再发、不抢核心 HTTP 并发名额；主页预取并发 2→1。
- 选集等底部弹窗双横杠：主题 showDragHandle 与自定义手柄
  叠加。playback_sheets 与 detent sheet 关主题手柄只留
  自定义；其余弹窗（choice_panel/漫画登录等）只有一个。
- 切模块回来封面重新加载：短剧封面缓存键是 id+完整 URL，
  模块每次拉目录封面带新签名/随机参数就次次未命中。键改
  id+scheme://host/path（去 query），查不到再按 id 前缀
  兜底（换 CDN 域名也命中已落盘图）；动漫/漫画封面此前
  已是规范键+磁盘缓存。

## 节点测速超时变多（2.2.5 真机回归修复）
- 根因一（https 升级）：2.2.5 把已知 generate_204 主机的 http
  测速地址升级 https 保 unified-delay，但 https 经节点多一层
  TLS 握手，弱节点/移动网络下更容易 8s 超时。FlClash 默认
  testUrl 虽为 https://www.gstatic.com/generate_204（源码
  constant.dart），但分组自带 http 地址原样使用、不升级
  （compute.dart takeFirstValid），我方升级与之不一致。
- 根因二（复测改写分类）：异常复测只有原成功值受保护，原
  「失败」复测成「超时」会改写展示，超时计数虚增。
- 根因三（并发 8 整批拖长）：64 节点批次时长近翻倍，尾部
  节点更易撞网络波动/连接池回收。
- 修复（双轨）：https 首测保延迟收敛（无 1000 尾部），超时/
  失败自动用同主机 http 地址复测一次判活，成功展示该真实
  值，超时数不高于 http 口径；自定义测速地址不回退。复测
  只有成功才替换原值，失败/超时分类不互相改写。并发 8→12
  （2.2.3 验证值；32 打尖峰、8 拖长）。超时仍 8000ms，无
  人为扣减毫秒。

## 转场动画卡顿 + 暂停图标语义（用户录屏/截图追加）
- 录屏逐帧：列表→详情中间帧极少近乎跳切，详情→播放页整幅
  滑入掉帧。根因：播放 session.start 在 push 前同步触发，
  解析/引擎准备与滑入同帧抢主线程；详情页转场期间选集/季
  数据通知整页重建；选集 PageView 相邻组预建增加首帧成本。
- 修复：start/setPlaying 延后到播放页转场完成（中途返回不
  启动），先滑入封面/骨架；详情转场期间复用上一帧页面、
  完成后补重建；选集相邻组不预建（allowImplicitScrolling
  关闭）。全屏封面解码宽 380 与详情同缓存复用不重解码；
  背景模糊为 160x90 小图+RepaintBoundary，不参与逐帧重绘。
  Impeller 默认开启无需 SkSL 预热，底栏 shader 已缓存复用。
- 暂停图标：中央只显示一个三角（点它继续），去掉双竖线；
  竖屏/横屏播放页统一，播放中不显示中央图标。

# 小果影视 2.2.5+353（versionCode 2353）改动说明

## 延迟仍高 + 新增 1000ms 级节点（2.2.4 真机回归修复）
- 真机证据优先于纸面「对齐 FlClash」：2.2.4 并发 12→32 且去掉
  失败串行重试后，出现上一版没有的 1000ms 级延迟、整体仍高
  （新加坡 FlClash <200ms、我方 300-400ms）。1000ms 不是核心
  上限/取整（核心 delay 为 u16 毫秒、无 1000 档位，UI 也不把
  超时映射成 1000），是 32 路探针同时与机场入口建连（VLESS+
  REALITY 多 RTT 握手）+ app 自身流量经同一节点，在移动网络
  上自相拥塞打出的尾部尖峰，且无重试直接展示。
- 并发 32→8：低拥塞测节点本身延迟。FlClash 的 32 并发在其
  TUN 全流量与连接状态下成立，我方条件不同，不盲从。
- 异常样本串行复测：批次测完后，失败/超时或 >500ms 的样本
  逐个串行（零并发）复测一次，复测成功取复测值，复测失败
  保留原成功值。真实复测样本，非人为扣减毫秒。
- http 测速地址升级 https：订阅分组 testUrl 常用
  http://www.gstatic.com/generate_204，其响应带
  `connection: close`（实测），核心 unified-delay 的同连接
  第二发 HEAD 必然失败，计时退回建连握手+首发全程，系统性
  高 150-200ms。已知 generate_204 主机（gstatic/cloudflare）
  的 http 地址在测速前升级为 https（keep-alive，第二发只计
  单 RTT）；订阅自定义测速地址不动。核心探针代码与 FlClash
  锁定版逐字一致（urltest.rs/download 两版无 diff），差异在
  测速条件不在核心版本，故不升级核心。
- 订阅卡片进度条溢出修复：GroupCard 把每个 child 做成独立
  胶囊，流量进度条原为独立 child，变成卡片下方一条细胶囊
  突出圆角外。现与 ListTile 同属一个 Column child，进度条
  与标题文字左对齐、圆角裁剪，完整收在卡片内；长文本换行
  时卡片高度随内容、进度条位置不错位。
- 非播放不耗订阅流量（封面提前加载除外）：预加载下一集改为
  必须正在播放（暂停在片尾也不预开）、动漫邻集预取暂停即停；
  追更后台检查（原每 30 分钟经站源请求）只在 app 前台跑、
  回前台补查；订阅自动更新只在前台跑（拉取本身强制直连）。
  核心健康检查已强制 lazy，退出/后台零周期测速；手动测速、
  用户主动下载保留。封面队列只由前台浏览触发，属允许范围。
- 全软件转场流畅：页面进入/返回统一 350ms（原 400ms 高刷屏
  尾段拖尾发卡），easeOutCubic 进出镜像、手势返回跟手不变。
  审计确认既有优化在位：整页 RepaintBoundary 图层缓存、变暗层
  FadeTransition、左缘细线代替全高阴影模糊、每 tab 独立
  Navigator 保活+离屏冻结（返回不重建/滚动位置保留）、封面
  按显示宽解码+192MB 图片缓存、原生请求最高刷新率。
- 后台播放迷你条重做（Apple Music 式）：悬浮圆角卡片（左右
  12 留边、20 圆角、毛玻璃半透明跟随浅深色、轻阴影），封面
  圆角 9、图标统一尺寸；进度线移到卡片底部并收在圆角内
  （修左侧溢出）；出现/消失 380ms 滑入滑出+淡入。点条身回
  播放页、关闭停播不变；条在布局流内不遮挡列表。
- 双击暂停图标精简：竖屏播放页双击暂停原出现三个图标（中央
  播放三角 + 瞬时闪现暂停图标 + 控制栏按钮），现暂停时中央
  只显示一个暂停图标（点它继续），播放三角与瞬时闪现图标
  去掉；双击暂停/继续、单击唤出控制栏不变。

# 小果影视 2.2.4+352（versionCode 2352）改动说明

## 延迟与 FlClash 不一致、数值一直变（真机：新加坡 FlClash <200ms、我方 300-400ms）
- 根因一（存储口径）：延迟以前只按节点名存，同一节点在不同分组
  用不同 testUrl 测得的值互相覆盖；嵌套分组卡直接测分组名，
  核心按当时自动挑的成员测，健康检查换成员数值就变。现对齐
  FlClash：解析到叶子节点、按 (testUrl, 叶子) 分开存，testUrl
  取最内层分组；同叶子去重只测一次。
- 根因二（展示跳动）：测速开始把全部旧值清空成「测试中」再逐个
  跳回，按延迟排序时卡片实时重排。现保留旧值展示（旁加小转圈），
  排序用批次开始快照、整批测完才换序（同 FlClash）。
- 根因三（并发干扰）：订阅分组/provider 显式 lazy:false 时核心
  保活期间每 interval 全节点健康检查，与手动测速并发抢节点，
  退出 app 后也周期耗流量。注入时强制 lazy:true（核心默认本就
  true，只改显式 false，含锚点模板）；lazy 为分组被流量触达后
  才周期检查，app 使用时自动选择照常，空闲退出后不周期测速。
  注：核心启动时仍会跑一轮健康检查（FlClash 同核心同行为），
  刚开启代理立刻测速仍可能与首轮重叠。
- 参数对齐：并发 12→32（同 FlClash）、去掉失败串行重试
  （FlClash 不重试，低拥塞复测值与 FlClash 对不上；长按可手动
  重测）、原生 log.watch 由每探针一份改为测速期间共享一份。
- unified-delay 自检：启动 patch 后读回 config.general 确认
  unifiedDelay 真生效，为 false 时再 patch 并记日志。
- 核心未升级：FlClash 锁 08d5aa5 比我方 597a1da 领先 570 提交
  且含破坏性 API 变更，但 delay 探针与健康检查调度代码两版
  一致，升级无实证收益、风险大，故不升。

## 播放卡顿（红果直连案例定性：模块/CDN 选线为主，app 放大）
- 红果选线无测速：Go 侧按清晰度排序后取返回顺序第一个，同画质
  多线路不探活选优，每次解析分到的 CDN 不同速度就随机；CENC
  单文件单连接串行解密拷贝，节点差全程卡。直连已核实真生效
  （Go/Exo/mpv 三路径显式直连，无残留代理），与节点代理无关。
- app 侧修复：预加载节流（缓冲领先 ≥8s 才预加载、再缓冲取消
  在途、动漫邻集预取受开关控制且串行）、Exo/mpv 缓冲加大、
  持续缓冲 10s 看门狗提前换线且备用线路优先于换引擎、解析
  失败自动重试 1 次、下一集请求头延后到切集才应用。
- 设置新增（设置→播放）：「播放缓冲」标准/大缓冲（默认标准，
  作用于 Exo LoadControl 与 mpv cache）、「解析失败自动重试」
  默认开。均持久化、旧数据兼容。
- 未改 Go 选线测速（改核心选线需真机多线路样本验证，本版先用
  看门狗换线兜底），后续可在 nativePlaybackChoices 后做同画质
  多线路并行探活按 TTFB 排序，根治随机慢线。

# 小果影视 2.2.3+351（versionCode 2351）改动说明（节点订阅代理）

- 流畅度一轮（全 app 审计，不改视觉/功能）：
  - 短剧海报墙每格加 RepaintBoundary（drama_grid.dart）：滚动/按压
    缩放/封面淡入只重绘本格，不牵连整面墙；翻页预取阈值
    600px→1600px，滑到底前约两屏提前拉下一页，不断档。
  - 全局搜索批次合并上屏（search_page.dart）：多源同时返回时
    150ms 内合并 setState，避免结果网格连环重建；首批与最终
    结果立即上屏，进度与结果不变。
  - 漫画发现页翻页预取 600px→1600px（section_page.dart）；
    动漫/漫画内层列表原已 1400px。
  - 节点网格每卡 RepaintBoundary + scrollCacheExtent 1200px
    （vpn_page.dart）：快滑预建、延迟刷新只重绘本卡。
  - 审计确认已到位不重复改：短剧封面 CoverLoader 并发 6+LIFO
    可见优先+150ms 防飞滑+取消+内存/磁盘缓存+cacheWidth 380；
    动漫封面内存 LRU+磁盘 256MB+去重+预热队列+连接池
    maxConnectionsPerHost 8 复用长连接（含经本地代理）；漫画封面
    预热+磁盘缓存；图片解码缓存 192MB/1200 张；Impeller 默认；
    最高刷新率已请求；订阅解析在 compute；流量推送只刷状态卡；
    BackdropFilter 仅底栏/页眉小面积保留原设计。

- 代码清理（有证据才删）：全量 analyze 无 unused/dead_code，
  仅 4 处 unnecessary_import（explore/follow/history/search 页
  的 rendering.dart 重复导入）已删；lib 顶层 74 个文件逐个引用
  搜索无未引用文件；pubspec 16 个直接依赖逐个有 package 引用；
  无旧订阅代理残留、无大段注释死代码。保留未删：旧按源代理
  设置（sourceProxies 是节点代理模块分流的实际路由机制且为
  用户可见手动代理功能，开关时快照恢复不冲突）、Go 核心导出/
  平台通道/模块动态加载相关代码（静态搜索无法确证无用）。

## 2.2.3 修复（选中的节点退出重进变成「自动选择」+ 延迟口径对齐）
- 根因：同步核心分组时用 group.now 覆盖并持久化用户选择。核心
  刚启动时 now 是订阅默认成员（自动选择）；且恢复选择在同步
  分组之前执行、按本地节点名单判存在，provider 节点不在本地
  名单里，恢复被跳过，随后同步把自动选择写回持久化。
- 修复：同步分组不再覆盖选择；恢复顺序改为先同步核心分组再
  恢复；恢复按分组+节点持久化决策（节点还在就绝不换，分组
  改名跟随节点，节点彻底消失才回退并提示）；应用选择时从根
  分组逐级 proxy.select 到目标节点（含 GLOBAL），流量真走
  用户节点；原生侧持久化选择链，保活/开机恢复核心时先指回
  用户节点；卡片选中标记与状态卡以用户选择为准，不用核心
  默认 now。模式切换同步持久化到原生，保活恢复不回退旧模式。
  当前订阅、模块勾选持久化核查无同类覆盖问题。
- 延迟口径对齐 FlClash：unified-delay/tcp-concurrent/ipv6 在
  recipe 与 config.patch 再强制一遍（Dart 注入头原本已写
  unified-delay:true，此为防旧 profile 漏过）；测延迟改用
  分组自带 testUrl（核心 proxy.groups 的 testUrl，FlClash 按
  分组 testUrl 测），无则默认 https gstatic。计时取核心
  delay.test 返回值，不含排队；失败重试只重测失败/超时节点，
  不污染成功值；log.watch 为 warning 级订阅、探测前建立，
  不计入核心计时。

# 小果影视 2.2.2+350（versionCode 2350）改动说明（节点订阅代理）

## 2.2.2 修复（美国 Vless 节点延迟全「失败」、FlClash 正常）
- 根因：YAML 订阅注入时剥掉了订阅自带 dns，换成自备 dns，且
  proxy-server-nameserver 用明文 UDP（223.5.5.5）解析节点域名；
  机场节点域名明文解析被污染/劫持时整批某地区节点解析到错误
  地址，延迟测试快速失败。FlClash 对订阅已启用的 dns 原样保留，
  无 dns 时 baseline 用 DoH（doh.pub/alidns）解析。
- 修复：订阅 dns enable:true 时原样保留不注入（dns.listen 由
  recipe inbounds:false 关闭）；无/未启用 dns 时注入自备 dns，
  且 proxy-server-nameserver 改 DoH（alidns/doh.pub）；recipe 的
  兜底 dns nameserver 同步改 DoH。
- 测速对齐 FlClash：超时 5000→8000ms（FlClash 默认），并发保持
  12（FlClash 32，我方更保守）；失败/超时节点串行重试一次再判死。
- 失败原因透传：核心 delay.test 结果不带错误文本，原生在探测期间
  订阅 log.watch 抓含节点名的核心日志行随结果返回；单节点重测
  失败弹窗显示原因，点按失败卡片也可看原因（可仍然选中）。
- 「走代理的模块」展开区加「全选/取消全选」：一键勾选/清空全部
  模块，走现有持久化与运行中即时分流；零勾选拒绝开启规则不变。
- 「我的 → 模块 → 手动 → 选择本地文件」多选无数量上限（原上限
  5 个）：逐个顺序安装、单个失败不中断，显示第 N/共 M 个进度，
  装完汇总成功/失败及文件名与原因；单选行为与原来一致。
- 保活（取代「退出 app 代理就停」）：手动打开后一直保持，只有
  手动关开关才停并恢复原连接设置。期望状态双份持久化（Dart
  vpn.desiredRunning + 原生 SharedPreferences）；Android 前台服务
  （specialUse、START_STICKY、stopWithTask=false）保活核心，通知
  为最低重要性且不为它申请通知权限，通知栏不展示（系统任务管理
  里可能仍列出前台服务，属系统强制、无法消除）；划掉任务不停止，
  进程被杀靠 START_STICKY + 保存的 profile.yaml 自动恢复，开机
  BOOT_COMPLETED 自动拉起，app 启动自动恢复并按新端口重写分流；
  核心异常退出限次退避自动重启。强行停止后 Android 不允许自启，
  需用户重新打开 app（系统限制）。仍只代理本 app 勾选模块，
  不走系统 VPN/TUN，不影响其他软件。
- 短剧全局搜索：搜索页加「全局搜索」开关（持久化、默认关），
  打开后并发查全部短剧站源（每源 15s 超时、单源失败不影响其他、
  结果陆续上屏并显示已查 N/共 M 源、新搜索取消旧搜索），同名剧
  不同源并列保留并标注来源站名，点开走对应站源链路；各站源请求
  仍按节点代理模块勾选分流。关闭时与原来完全一致。
- 核心版本：FlClash 锁定 concord 子模块 08d5aa5，我方构建为
  597a1da（同为 0.1.0）；本次未升级核心，先修 dns 差异验证。

# 小果影视 2.2.1+349（versionCode 2349）改动说明（节点订阅代理）

## 内部版本号修正（覆盖安装，与原版同规则）
- 首发 2.2.1 的 versionCode 为 349，用户真机安装报 -25 无法降级：
  原版包 versionCode 带 2000 架构偏移（2.0.0+308 → 2308），已装
  2.0.27 为 23xx，高于 349 被系统判降级，与签名无关。
- 修正为与原版完全一致的规则：pubspec 保持 `2.2.1+349`，
  android/app/build.gradle.kts 里
  `versionCode = 2000 + flutter.versionCode`，最终 versionCode
  =2349，可直接覆盖已装原版且保留数据。
- 以后递增规则：只递增 pubspec 的 build 号（+350、+351…），
  versionCode 自动为 2000+build 号；在其他地方按同规则打的包
  （同签名、build 号更高）可覆盖本版，本版也可覆盖 build 号
  更低的同规则包，互相覆盖都通。打包保持
  `force-version-code-ignoring-abi=true`，避免 Flutter 再叠加
  架构偏移导致 versionCode 跳变。app 内更新检查对 build number
  做 %1000 归一化（lib/app_update.dart baseBuildNumber），2349
  显示/比较仍为 +349，不会误判更新。

## 2.2.1 修复（真机反馈）
- 修复开启代理时报「配置校验失败：open validate.yaml: no such file
  or directory」：给核心 config.validate / config.apply 传的
  validate.yaml、recipe.yaml 及 recipe 内 source 的 profile.yaml
  原为相对文件名，非特权 app 进程里核心按进程工作目录打开而非
  核心 home，真机找不到；三处统一改绝对路径（home 内）。
- 校验通道自身的文件/权限类错误不再阻断开启，真正的配置问题由
  config.apply 拒绝并报错，避免已导入订阅卡死无法使用。
- 节点列表改一排两个卡片（两列网格）：节点名最多两行、左下类型
  （Vless/URLTest 等）、右下延迟，选中卡右上角橙色对勾徽标；
  顶部横向滚动分组胶囊切换分组，嵌套分组（如自动选择）也可点选。
- 核心启动后节点/分组以核心 proxy.groups() 为准刷新（含
  proxy-providers 拉取的节点）；provider 型订阅未启动时不再显示
  本地误导计数，改为提示开启后显示。
- 「走代理的模块」默认折叠为一行，展开后模块一排两个勾选。
- 流畅度：流量推送只局部刷新状态卡、测速重绘节流、订阅解析
  移到 isolate；geo 数据全量保留、R8 keep 规则保守，包大小让位于
  稳定流畅。核心库保留上一轮已验证构建（构建机内存不足以恢复
  fat LTO，不冒构建不稳定的险）。
- 签名：2.2.1 改用用户自己的密钥签名，证书与原版 2.0.0 一致，
  可覆盖原版；与 2.2.0 证书不同，已装 2.2.0 的需先卸载再装
  （本地数据清除，卸载前先备份，订阅与勾选需重设）。

# 小果影视 2.2.0+348 改动说明（节点订阅代理）

## 功能
- 节点订阅：Clash/Mihomo YAML、Base64 URI 列表、明文 URI 列表三种订阅格式；
  多订阅添加/删除/切换、手动更新、自动更新间隔、subscription-userinfo
  流量与到期显示；更新失败保留旧节点；订阅拉取强制直连。
- 协议（URI 解析）：ss（含插件）、ssr、vmess、vless（含 REALITY/多传输）、
  trojan、hysteria、hysteria2/hy2、tuic、wireguard、socks/socks5、
  http/https、anytls、snell、naive。Clash YAML 订阅的节点由核心直接支持，
  含 proxy-groups/rules/proxy-providers 透传。
- 真实延迟：核心 delay 测试经节点向 generate_204 发真实请求计时，
  显示 ms，区分未测/测试中/超时/失败；测全部并发 12、超时 5s、可取消、
  可按延迟排序。
- 入口：「我的」页与设置→网络「节点代理」。

## 只在 app 内 + 按模块分流
- 代理只在 app 内生效：Concord 核心进程内运行，只监听 127.0.0.1 本地
  mixed/socks 端口；无系统 VPN、无授权弹窗，退出 app 即停，
  不影响其他 app、不改系统代理。
- 模块逐个勾选：动漫、漫画、短剧各站源可单独勾选是否走代理，
  默认勾选动漫+漫画，勾选持久化；一个都没勾时拒绝开启。
- 勾选模块的接口、封面、播放（ExoPlayer/mpv 按次代理）、下载、弹幕
  走所选节点；未勾选模块显式直连。节点不可用时报错提示换节点，
  不静默直连兜底。关闭代理或核心意外停止时恢复开启前的原连接设置。
- WebDAV 与订阅拉取强制直连，不受勾选影响。

## 核心与构建
- 核心：Concord 0.1.0，commit 597a1daa411e65fbe7f4f1d2610ea8c276a20956，
  GPL-3.0-or-later，LICENSE 见 third_party/concord/LICENSE；
  嵌入方式参考 FlClash（commit 75e06dad8d33cb9967868e1c9e45e313b7fc7b99，
  GPL-3.0），JNI 胶水为本 app 自行实现，未复制 FlClash 源码。
- libconcord.so：Rust 1.100.0 + NDK 28.2.13676358，
  cargo build -j2 --release --locked -p concord-android
  --target aarch64-linux-android，NDK clang 接法见
  third_party/concord/README.md。因构建机内存约 1GiB 可用，
  以 CARGO_PROFILE_RELEASE_LTO=false 关闭 fat LTO（其余 release
  优化保留），库体积约 34MiB；内存宽裕时可去掉该覆盖重编瘦身。
- libguo_concord_jni.so：third_party/concord/build_glue.sh 构建。
- libduanju_core.so：scripts/build_native.py --platform android
  --abi arm64-v8a 重构建（必须先于打包，漏掉会报本地核心加载失败）。
- APK：flutter build apk --release --split-per-abi
  --target-platform android-arm64，PACKAGE_NAME=com.guoapp.app2，
  签名经 ANDROID_KEYSTORE_PATH/ANDROID_KEY_ALIAS/
  ANDROID_KEYSTORE_PASSWORD/ANDROID_KEY_PASSWORD 环境变量注入
  （签名文件不随源码包分发）。
- geodata：assets/geo/GEOIP.metadb + GEOSITE.dat 随包内置，
  核心 init 前复制到核心 home，geo-auto-update 关闭。

## 已知限制
- tailscale 节点预期不可用（未构建 tsnet 库）。
- YAML 订阅文本级覆盖顶层键：被移除块内 anchor 被引用时极少数会失效。
- 流畅度取决于节点与网络，无法承诺「保证不卡」；
  已做测速限并发、节点列表懒加载、无高频轮询。
- 未真机验证：核心启动、模块分流实际生效、播放代理、核心被杀恢复；
  桌面版核心已用样例配置通过 `concord -t` 与 `-t --android` 校验。

## 回退方法（试用不行就删）
- 旧版 APK（2.1.x）文件保留不动，不要删除；原始 2.1.0 源码包也保留。
- 2.2.0 与 2.1.0~2.1.2 同签名、版本号更高，可直接覆盖安装试用；
  app 内数据保留。
- 若试用不行要装回旧版：Android 不允许降级覆盖安装，必须先卸载
  2.2.0 再安装旧版 APK；卸载会清除 app 本地数据（收藏/历史/设置/
  已下载内容等），装回前请先用 app 内备份/WebDAV 同步（如有）导出。
- 源码整体移除节点代理：删除 lib/vpn/、android/app/src/main/kotlin/
  com/guoapp/vpn/、android/app/src/main/cpp/guo_concord_jni.c、
  jniLibs 里的 libconcord.so 与 libguo_concord_jni.so、
  assets/geo/、third_party/concord/，并还原「我的」/设置入口、
  main.dart 启动恢复、section_page/module_install/webdav 分流、
  ExoPlayer proxy 参数与 media3-datasource-okhttp 依赖、
  native/core/app_preload.go 的 withProxySource 改动；
  或直接使用保留的原始 2.1.0 源码包重新打包。
