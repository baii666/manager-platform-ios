import SwiftUI

// MARK: - 照片浏览状态（懒加载分页）
final class PhotoBrowserViewModel: ObservableObject {
    @Published var photos: [Photo] = []
    @Published var isLoading = false

    private let provider: DataProviding
    private let pageSize = 60

    init(provider: DataProviding? = nil) {
        self.provider = provider ?? AppSession.shared.client ?? MockDataProvider()
    }

    @MainActor
    func loadInitial() async {
        guard photos.isEmpty else { return }
        await loadMore()
    }

    @MainActor
    func loadMore() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            // ⚠️ 随机照片接口本身随机，`offset` 无意义；翻页去重靠 exclude 把已加载的
            // 照片 id 传给后端排除，否则每次请求都是「全新随机一批」，和已加载大量重叠。
            let batch = try await provider.fetchPhotos(limit: pageSize, offset: 0, exclude: photos.map(\.id))
            photos.append(contentsOf: batch)
        } catch {
            // 忽略：保留已加载内容即可
        }
    }
}

// MARK: - 照片浏览页（瀑布流 + 懒加载 + 大图查看）
struct PhotoBrowserView: View {
    /// 看图器走哪条路。默认全局 overlay（PhotoViewerPresenter，退出丝滑）；
    /// ⚠️ 但本页若被装在 **sheet** 里（「我的 → 照片」），全局 overlay 会被 sheet
    /// 盖在下面看不见 —— 此时传 false，退回本页自己的 fullScreenCover。
    var useGlobalViewer = true
    @State private var localViewerIndex: Int?

    @StateObject private var viewModel = PhotoBrowserViewModel()
    /// 瀑布流列数：双指捏合缩放，按「照片浏览页」记忆
    @State private var columns = PhotoGridPrefs.load("photoBrowser", fallback: 4)

    var body: some View {
        PhotoGrid(
            photos: viewModel.photos,
            columns: columns,
            onColumnsChange: { columns = $0; PhotoGridPrefs.save("photoBrowser", $0) },
            onSelect: { photo in
                guard let i = viewModel.photos.firstIndex(where: { $0.id == photo.id }) else { return }
                if useGlobalViewer {
                    PhotoViewerPresenter.shared.show(viewModel.photos, index: i, hasMore: true, onLoadMore: {
                        Task {
                            await viewModel.loadMore()
                            PhotoViewerPresenter.shared.updatePhotos(viewModel.photos)
                        }
                    })
                } else {
                    localViewerIndex = i
                }
            },
            onReachEnd: {
                Task { await viewModel.loadMore() }
            }
        )
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle("相册")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if viewModel.photos.isEmpty {
                ProgressView("加载照片…")
            }
        }
        .task { await viewModel.loadInitial() }
        .fullScreenCover(isPresented: Binding(
            get: { localViewerIndex != nil },
            set: { if !$0 { localViewerIndex = nil } }
        )) {
            if let index = localViewerIndex {
                PhotoViewerView(
                    photos: viewModel.photos,
                    index: index,
                    hasMore: true,
                    onLoadMore: { Task { await viewModel.loadMore() } },
                    onClose: { localViewerIndex = nil }
                )
            }
        }
        // ⚠️ 每个 tab / 每个 push 进来的页面都要自己垫一层背景：
        // NavigationStack 只渲染栈顶那一层，App 根的背景透不进来。
        .appBackground()
    }
}

// MARK: - 云端浏览器首页（目录卡片网格，对齐网页版目录首页）
/// 进入云 tab 第一屏：GET /api/cloudlib/sets 的「目录卡片」网格 ——
/// 每张卡 = 左主图 + 右侧竖排 5 小图（共 6 张内容预览）+ 底部渐变标题 + 图/视频数徽章，
/// 与网页版 CloudSetCard 同构。点卡片 push CloudBrowserView(dir:) 看该目录的瀑布流。
/// 顶部保留 root 筛选 chips（全部 + 各配置目录，对齐网页版目录首页的筛选行）。
/// 🔴 放在本文件（不新建 .swift）：Windows 无 xcodegen，新建文件要重新 generate 且冲掉手选 Team。
struct CloudRootListView: View {
    /// 是否处于云 tab。RootView 的 ZStack 一次性创建全部 tab，
    /// 本页的 .task 必须等真正切到云 tab 才加载，别在 App 启动瞬间发请求。
    var active: Bool = true
    @StateObject private var vm = CloudRootListViewModel()
    /// 手机 2 列（卡片 3:2，6 图预览需要足够宽度）；iPad 自适应更多列
    private let homeColumns = [GridItem(.adaptive(minimum: 170), spacing: 10)]

    var body: some View {
        Group {
            if vm.isLoading && vm.sets.isEmpty {
                ProgressView("加载目录…")
            } else if !vm.error.isEmpty, vm.sets.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
                    Text(vm.error).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("重试") { Task { await vm.load() } }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        rootChips
                        LazyVGrid(columns: homeColumns, spacing: 10) {
                            // 🔴 过滤后端把「文件」误判成目录的卡片（如 V (1).mp4 /
                            // Ed2k LinkCreator.exe）：image_count=0 且 video_count=0，
                            // 点进去 items 里只有 other，两个 tab 都是空的。
                            ForEach(vm.sets.filter { $0.imageCount > 0 || $0.videoCount > 0 }) { set in
                                NavigationLink {
                                    // dir= 完整目录路径（hItems dir 前缀递归）；
                                    // 同时传 root_key（对齐网页版 openSet：setRoot + setDir）。
                                    // 顶栏标题取路径最后一段 = set.name
                                    CloudBrowserView(rootKey: set.rootKey, dir: set.dir)
                                        // 🔴 必须给不同目录不同 identity：NavigationStack 里
                                        // destination 视图类型相同，SwiftUI 会复用同一个实例，
                                        // 导致 @StateObject 的 vm 保留上一个目录的 items →
                                        // loadInitial 的 guard(items.isEmpty) 直接 return，
                                        // 点新目录永远不加载、显示空白。.id 强制重建。
                                        .id("dir:\(set.dir)")
                                } label: {
                                    CloudSetCard(set: set)
                                }
                                .buttonStyle(.plain)
                            }
                            // 触底自动翻页（60/页，与网页版同页大小）
                            if vm.hasMore && !vm.sets.isEmpty {
                                Color.clear.frame(height: 1)
                                    .onAppear { Task { await vm.loadMore() } }
                            } else if !vm.hasMore && !vm.sets.isEmpty {
                                Text("已全部加载 · 共 \(vm.setsTotal) 个目录")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                        }
                        .padding(.horizontal, 10)

                        // 🔴 空列表且请求失败时必须显示错误 + 重试：
                        // 之前的错误提示带了 `!vm.sets.isEmpty` 条件，解码整页失败时
                        // 列表为空、错误被藏起来，只显示「还没有入库内容」，根本看不出是请求挂了。
                        if vm.sets.isEmpty && !vm.setsLoading {
                            if vm.setsError.isEmpty {
                                Text("还没有入库内容——在网页端点「同步目录树」后即可在此浏览")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 60)
                            } else {
                                VStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle")
                                        .font(.title2).foregroundStyle(.orange)
                                    Text("目录卡片加载失败：\(vm.setsError)")
                                        .font(.caption).foregroundStyle(.orange)
                                        .multilineTextAlignment(.center)
                                    Button("重试") { Task { await vm.reloadSets() } }
                                        .buttonStyle(.plain).foregroundStyle(Theme.brand)
                                }
                                .frame(maxWidth: .infinity).padding(.top, 60)
                            }
                        }
                        if !vm.setsError.isEmpty && !vm.sets.isEmpty {
                            Text("\(vm.setsError) · 下拉重试")
                                .font(.caption).foregroundStyle(.orange)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                }
                .refreshable { await vm.load() }
            }
        }
        .navigationTitle("云端浏览器")
        .navigationBarTitleDisplayMode(.inline)
        // 🔴 只在云 tab 激活时首次加载；切到别的 tab 不发请求。
        .task(id: active) {
            if active { await vm.load() }
        }
        .bottomBarClearance()
        .appBackground()
    }

    /// root 筛选 chips（对齐网页版目录首页筛选行）：全部 + 各配置目录。
    private var rootChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                rootChip("全部", count: vm.totalItems, key: "")
                ForEach(vm.roots) { r in
                    // 🔴 r.key = Trim(netPath, "/") 只去首尾斜杠（DB 实证 root_key 形如 r18/sehuatang），
                    // 内部斜杠保留——与后端 root_key 口径一致，别用 replacingOccurrences 去掉所有斜杠。
                    rootChip(r.netPath.isEmpty ? "（未命名目录）" : r.netPath,
                             count: r.activeItems, key: r.key)
                }
            }
            .padding(.horizontal, 10)
        }
    }

    private func rootChip(_ title: String, count: Int, key: String) -> some View {
        Button {
            guard vm.selectedRootKey != key else { return }
            Task { await vm.selectRoot(key) }
        } label: {
            HStack(spacing: 4) {
                Text(title).lineLimit(1)
                Text("\(count)").font(.caption2).monospacedDigit().opacity(0.6)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(vm.selectedRootKey == key ? .white : Color.secondary)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(vm.selectedRootKey == key ? Theme.brand : Color.secondary.opacity(0.15),
                        in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 目录卡片：左主图(60%) + 右侧竖排小图列(40%)，合计最多 6 张（后端 preview_paths 均匀采样）。
/// 纯视频目录无图片预览 → 主图退回 /api/cloudlib/video-cover 的视频首帧；都没有 → 渐变占位。
/// 🔴 预览图走 /thumb 缩略图（对齐网页版 CloudSetCard；后端预热已落缓存，命中即出）。
/// 看图器/图片浏览仍走 /raw 原图红线不变 —— 这里是目录内容预览，跟随网页版形态。
struct CloudSetCard: View {
    let set: CloudSet

    /// 主图优先级：目录内第一张图片 → 纯视频目录的视频首帧 → 渐变占位（与网页版一致）
    private var mainURL: URL? {
        let mainPath = set.previewPaths.first ?? set.coverPath
        if !mainPath.isEmpty { return AppSession.shared.client?.cloudThumbURL(path: mainPath) }
        if set.coverKind == "video", set.coverItemID > 0 {
            return AppSession.shared.client?.cloudVideoCoverURL(itemId: set.coverItemID)
        }
        return nil
    }
    /// 右侧最多 5 张小图，合计 6 张
    private var sidePaths: [String] { Array(set.previewPaths.dropFirst().prefix(5)) }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack(alignment: .topLeading) {
                previewLayer(width: w, height: h)
                // 左上角：图/视频数徽章（黑底白字胶囊，任何封面颜色上都清晰）
                VStack(alignment: .leading, spacing: 4) {
                    if set.imageCount > 0 { badge("photo", set.imageCount) }
                    if set.videoCount > 0 { badge("play.circle", set.videoCount) }
                }
                .padding(8)
            }
            .frame(width: w, height: h)
            .overlay(alignment: .bottom) { titleOverlay }
        }
        .aspectRatio(3 / 2, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1)
        )
    }

    /// 预览层：主图占 60% 宽，右侧小图列占 40% 均分 5 行；无小图时主图占满。
    /// GeometryReader 拿到外层 aspectRatio(3/2) 给的确定尺寸 → imageFilled 能正确裁切。
    private func previewLayer(width w: CGFloat, height h: CGFloat) -> some View {
        HStack(spacing: 1) {
            thumb(mainURL, video: set.videoCount > 0)
                .frame(width: sidePaths.isEmpty ? w : w * 0.6, height: h)
            if !sidePaths.isEmpty {
                VStack(spacing: 1) {
                    ForEach(Array(sidePaths.enumerated()), id: \.offset) { _, p in
                        thumb(AppSession.shared.client?.cloudThumbURL(path: p), video: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: w * 0.4 - 1, height: h)
            }
        }
        .frame(width: w, height: h)
    }

    /// 缩略图：加载失败 RemoteImage 自动退回渐变 + 图标占位，不会出现破图
    private func thumb(_ url: URL?, video: Bool) -> some View {
        RemoteImage(url: url,
                    fallbackIcon: video ? "film" : "folder",
                    fallbackColors: [Color.secondary.opacity(0.28), Color.secondary.opacity(0.12)])
            .imageFilled()
    }

    private func badge(_ icon: String, _ count: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9))
            Text("\(count)").font(.system(size: 11, weight: .medium)).monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.black.opacity(0.55), in: Capsule())
    }

    /// 底部渐变 + 标题 + 入库时间/相对路径（对齐网页版底部标题叠层）
    private var titleOverlay: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [.clear, .black.opacity(0.85)],
                           startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 2) {
                Text(set.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(set.lastSeen.isEmpty ? set.relDir : set.lastSeen)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .allowsHitTesting(false)
    }
}

@MainActor
final class CloudRootListViewModel: ObservableObject {
    @Published var roots: [CloudRoot] = []
    @Published var totalItems: Int = 0
    @Published var isLoading = false
    @Published var error: String = ""

    // MARK: 目录卡片网格（/api/cloudlib/sets）
    @Published var sets: [CloudSet] = []
    @Published var setsTotal = 0
    @Published var setsLoading = false
    @Published var setsError: String = ""
    @Published var hasMore = true
    /// 当前 root 筛选（"" = 全部），root_key 格式 = netPath 去斜杠
    @Published var selectedRootKey: String = ""
    private var loaded = 0
    /// 🔴 请求代次：切 root/下拉刷新都 +1，旧响应直接丢弃（与 CloudBrowserViewModel 同套路）
    private var epoch = 0
    private let pageSize = 60

    /// 首次进入 / 下拉刷新：目录 roots + 卡片网格一起刷
    func load() async {
        isLoading = true
        error = ""
        defer { isLoading = false }
        if let client = AppSession.shared.client {
            do {
                let resp = try await client.fetchCloudStatus()
                roots = resp.roots
                totalItems = resp.activeItems
            } catch {
                self.error = error.localizedDescription
            }
        } else {
            error = "未连接服务器"
        }
        await reloadSets()
    }

    /// 切换 root 筛选：清空列表、从头拉
    func selectRoot(_ key: String) {
        selectedRootKey = key
        Task { await reloadSets() }
    }

    func reloadSets() async {
        epoch += 1
        await loadSetsPage(replace: true)
    }

    /// 触底翻页（60/页）
    func loadMore() async {
        guard hasMore, !setsLoading, !sets.isEmpty else { return }
        await loadSetsPage(replace: false)
    }

    private func loadSetsPage(replace: Bool) async {
        // 触底追加时若已有请求在飞则跳过；替换请求必须放行并作废旧请求
        if !replace && setsLoading { return }
        guard let client = AppSession.shared.client else {
            setsError = "未连接服务器"
            return
        }
        let myEpoch = epoch
        setsLoading = true
        setsError = ""
        defer { setsLoading = false }
        do {
            let offset = replace ? 0 : loaded
            let resp = try await client.fetchCloudSets(
                root: selectedRootKey.isEmpty ? nil : selectedRootKey,
                limit: pageSize, offset: offset)
            guard myEpoch == epoch else { return }   // 代次已变：丢弃过期响应
            if replace { sets = resp.sets } else { sets += resp.sets }
            setsTotal = resp.total
            loaded = (replace ? 0 : loaded) + resp.sets.count
            hasMore = loaded < resp.total
        } catch {
            if myEpoch == epoch { setsError = error.localizedDescription }
        }
    }
}

// MARK: - 云端浏览器（cloudlib 本地入库轻表：图片瀑布流 + 视频卡片）
// 数据源 = GET /api/cloudlib/items（读本地 cloud_items，零 115、零 X 盘 stat）。
// 图片缩略图走 /thumb、原图走 /raw（都免认证）；视频点开进上下滑刷流页（与短视频同模式）。
// 🔴 放在本文件（不新建 .swift）：Windows 无 xcodegen，新建文件要重新 generate 且冲掉手选 Team。
struct CloudBrowserView: View {
    /// 选中的配置目录；nil = 全部。目录列表页点进来时传入。
    var root: CloudRoot? = nil
    /// 🔴 目录卡片的 root_key（网页版 openSet 同时传 root + dir）。dir 模式下一起带上，
    /// 后端 root_key / dir_path 是 AND 关系，能进一步缩小范围、防止跨根同名目录串数据。
    var rootKey: String? = nil
    /// 🔴 目录路径筛选（看图器「打开所在文件夹」用）。非 nil 时按 dir_path 精确列该目录。
    /// 复用本视图 = 图片+视频都能显示、都能继续点开（点图看图、点视频播放）。
    var dir: String? = nil
    @StateObject private var vm: CloudBrowserViewModel
    /// 🔴 视频走上下滑刷流页（与短视频同模式）：点卡片带上整批视频 + 起始下标。
    @State private var feedRequest: CloudFeedRequest?
    /// 刷流页需要一个 ShortsViewModel 提供 client（externalItems 模式下不拉它的数据）。
    @StateObject private var feedVM = ShortsViewModel()
    /// 瀑布流列数：捏合缩放 + 各页记忆（与相册/搜索/人物页同一套 PhotoGrid）。
    @State private var columns = PhotoGridPrefs.load("cloudBrowser", fallback: 3)
    /// 视频卡片用固定网格（条数少，不需要捏合缩放）
    /// 视频卡片 16:9，列宽太小会让卡片只有几十像素高、封面和标题挤成一团。
    /// 提到 200 → 高度约 112pt，iPad 上一屏 4~6 列，观感接近图片网格。
    private let videoColumns = [GridItem(.adaptive(minimum: 200), spacing: 10)]
    /// 复制网盘路径的轻提示（对齐网页版 setCopyMsg「已复制网盘路径」）
    @State private var copyToast: String?

    init(root: CloudRoot? = nil, rootKey: String? = nil, dir: String? = nil) {
        self.root = root
        self.rootKey = rootKey
        self.dir = dir
        _vm = StateObject(wrappedValue: CloudBrowserViewModel(root: root, rootKey: rootKey, dir: dir))
    }

    /// 顶栏标题：文件夹模式取目录名，全部=「全部目录」，单目录取路径最后一段。
    private var navTitle: String {
        if let dir, !dir.isEmpty {
            return dir.split(separator: "/").map(String.init).last ?? dir
        }
        guard let r = root else { return "全部目录" }
        let parts = r.netPath.split(separator: "/").map(String.init)
        return parts.last ?? r.netPath
    }

    var body: some View {
        Group {
            if vm.filter == "image" {
                cloudImageGrid
            } else {
                cloudVideoGrid
            }
        }
        .navigationTitle(navTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // 🔴 与相册详情页一致：图片/视频 tab 放系统顶栏正中（principal），
            // 不是下拉框，也不占内容区一条高度。切换仍是纯本地过滤、零请求。
            ToolbarItem(placement: .principal) {
                cloudTabBar
            }
            .withoutGlass()
        }
        .searchable(text: $vm.query, prompt: "搜索云端文件名")
        .onChange(of: vm.query) { _ in Task { await vm.reload() } }
        .bottomBarClearance()
        .appBackground()
        .overlay(alignment: .bottom) { copyToastCapsule }
        .fullScreenCover(item: $feedRequest) { request in
            ShortFeedView(viewModel: feedVM,
                          startIndex: request.startIndex,
                          externalItems: request.items,
                          onClose: { feedRequest = nil })
        }
        // 🔴 id 绑定目录：换目录/重新进入时强制重新执行，不要用 loadInitial 的
        // guard(items.isEmpty)（视图复用时 items 非空会直接 return，永远不加载）。
        .task(id: "\(dir ?? "")|\(rootKey ?? "")|\(root?.key ?? "")") {
            await vm.reload()
        }
    }

    /// 🔴 图片走项目现成的瀑布流组件 PhotoGrid（MasonryLayout 按图片真实宽高比排版），
    /// fitsContent=false 让它自己滚 —— willDisplay 只在 cell 进入可视区时触发，
    /// 底部 onReachEnd 自动翻页是全 App（相册/搜索/人物页）验证过的标准路径，不会连锁。
    /// 下拉刷新用 PhotoGrid 原生 UIRefreshControl（onRefresh），不再靠 SwiftUI .refreshable
    /// （后者必须套外层 ScrollView，正是 fitsContent=true 连锁翻页的根源）。
    private var cloudImageGrid: some View {
        PhotoGrid(
            photos: vm.imagePhotos,
            columns: columns,
            onColumnsChange: { columns = $0; PhotoGridPrefs.save("cloudBrowser", $0) },
            onSelect: openImage,
            onReachEnd: { Task { await vm.loadMore() } },
            onRefresh: { await vm.reload() },
            // 🔴 缓存策略与相册完全一致：不传 gridThumbPixel（=0），
            // 网格走 ImageCache.load 原图档（内存+磁盘+ETag 300s），不再用云端专属降采样档。
            // 🔴 卡片信息条 = 网页版图片卡 hover overlay 的移动端形态：
            // 底部渐变常显「文件名 + 网盘路径」，点路径复制（轻提示反馈）。
            captionProvider: { photo in
                guard let rel = photo.cloudRelPath, !rel.isEmpty else { return nil }
                return PhotoGridCaption(fileName: photo.fileName ?? "", relPath: rel)
            },
            onCopyCaption: { copyRelPath($0) }
        )
        .overlay {
            // 🔴 判断必须与「实际显示的列表」一致：这里渲染的是 imagePhotos，
            // 不能用 vm.items（含 video/other）。否则目录里只有视频或 .rar 时
            // items 非空 → 空状态不触发 → 一片空白网格，看起来像「没有数据」。
            if vm.imageItems.isEmpty && vm.isLoading {
                ProgressView("加载中…")
            } else if vm.imageItems.isEmpty {
                emptyState(kind: "图片")
            } else if !vm.error.isEmpty && !vm.isLoading {
                VStack { errorBanner; Spacer() }
            }
        }
        // 翻页加载提示：悬浮在底部，不进 VStack、不占布局高度 ——
        // PhotoGrid 自己滚，不能再塞 footer 进内容（那会走回 fitsContent 连锁老路）。
        .overlay(alignment: .bottom) {
            if vm.isLoading && !vm.items.isEmpty {
                loadingMoreIndicator
            } else if !vm.hasMore && !vm.items.isEmpty {
                // 对齐网页版触底状态「已全部加载 · 共 N 项」
                Text("已全部加载 · 共 \(vm.total) 项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
            }
        }
    }

    /// 自动翻页时的转圈提示，悬浮胶囊，只在真正加载中显示。
    private var loadingMoreIndicator: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text("加载更多…")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .padding(.bottom, 16)
    }

    /// 视频条数少，用普通 ScrollView + LazyVGrid（保留 SwiftUI 原生下拉刷新）。
    private var cloudVideoGrid: some View {
        ScrollView {
            videoSection
                .padding(.horizontal, 10)
                .padding(.top, 8)
        }
        .refreshable { await vm.reload() }
        .overlay {
            if vm.videoItems.isEmpty && vm.isLoading {
                ProgressView("加载中…")
            } else if vm.videoItems.isEmpty {
                emptyState(kind: "视频")
            }
        }
    }

    // 🔴 下面这些视图/闭包单独拆出来：body 里内联太多复杂表达式会让 Swift 类型检查器
    // 直接超时（"unable to type-check this expression"，报在 ViewBuilder 的某个 if 行上）。
    // 拆成具名计算属性后编译器分块检查，body 就轻了。

    private func openImage(_ photo: Photo) {
        guard let idx = vm.imagePhotos.firstIndex(where: { $0.id == photo.id }) else { return }
        PhotoViewerPresenter.shared.show(vm.imagePhotos, index: idx, hasMore: true) {
            Task {
                await vm.loadMore()
                PhotoViewerPresenter.shared.updatePhotos(vm.imagePhotos)
            }
        }
    }

    @ViewBuilder
    private var errorBanner: some View {
        if !vm.error.isEmpty && !vm.isLoading {
            Button {
                Task { await vm.retry() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("\(vm.error) · 点击重试")
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 8)
        }
    }

    /// 顶栏正中的分段胶囊，样式对齐相册详情页（品牌色淡底 + 图标 + 数量）。
    /// 🔴 字重恒定，避免切换时中文字重变化让胶囊宽度跳动。
    private var cloudTabBar: some View {
        HStack(spacing: 8) {
            ForEach([
                ("image", "图片", "photo", vm.imageItems.count),
                ("video", "视频", "film", vm.videoItems.count),
            ], id: \.0) { key, label, icon, count in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { vm.setFilter(key) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: icon)
                            .font(.system(size: 12, weight: .semibold))
                        Text(label)
                        Text("\(count)")
                            .font(.caption2).monospacedDigit()
                            .foregroundStyle(vm.filter == key ? Theme.brand : Color.secondary)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(vm.filter == key ? Theme.brand : Color.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(vm.filter == key ? Theme.brand.opacity(0.15) : Color.clear,
                                in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var videoSection: some View {
        // 封面映射只构建一次（vm.videoCoverURLs 是计算属性，别在 ForEach 里反复算）
        let covers = vm.videoCoverURLs
        return VStack(alignment: .leading, spacing: 8) {
            Text("视频 · \(vm.videoItems.count)").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: videoColumns, spacing: 10) {
                ForEach(vm.videoItems) { item in
                    // 🔴 不再用 Button 包整卡：卡片内有复制路径的热区，
                    // 嵌套 Button 会让外层点击（播放）整个失效。改用卡片自带 onTapGesture。
                    CloudVideoCard(item: item, coverURL: covers[item.id],
                                   onPlay: { startPlay(item) },
                                   onCopyPath: { copyRelPath($0) })
                }
            }
            if !vm.hasMore && !vm.videoItems.isEmpty {
                // 对齐网页版触底状态
                Text("已全部加载 · 共 \(vm.total) 项")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 4)
            }
        }
    }

    /// 空状态：区分「请求失败」和「这个目录确实没有该类型的内容」。
    /// 🔴 诊断信息显示实际拉到的条目数 —— 目录里只有视频/只有 .rar 时，
    /// 图片 tab 会是空但「共 N 项」不为 0，用户能一眼看懂，不再误以为没数据。
    @ViewBuilder
    private func emptyState(kind: String = "") -> some View {
        VStack(spacing: 10) {
            Image(systemName: "cloud").font(.system(size: 44)).foregroundStyle(.secondary)
            if !vm.error.isEmpty {
                Text(vm.error)
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button {
                    Task { await vm.retry() }
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                        .font(.subheadline).foregroundStyle(Theme.brand)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            } else if vm.total > 0 {
                // 拉到了内容但没有目标类型：明确告诉用户去另一个 tab 看
                Image(systemName: kind == "图片" ? "film" : "photo")
                    .font(.title2).foregroundStyle(.orange)
                Text("此目录没有\(kind)")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text("共 \(vm.total) 项（图片 \(vm.imageItems.count) · 视频 \(vm.videoItems.count)），试试顶部另一个标签")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            } else {
                Text("云端库为空或尚未同步")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Text("在网页端点「同步目录树」后即可在此浏览")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }

    /// 🔴 点视频进上下滑刷流页（与短视频同模式）：把当前目录的全部视频转成 ShortVideo，
    /// 带上配对封面，定位到被点的那条。整批一次拉全，刷流页不再翻页。
    private func startPlay(_ item: CloudItem) {
        let covers = vm.videoCoverURLs
        let videos = vm.videoItems.map { $0.asShortVideo(coverURL: covers[$0.id]) }
        guard let start = videos.firstIndex(where: { $0.id == item.id }) else { return }
        feedRequest = CloudFeedRequest(items: videos, startIndex: start)
    }

    /// 复制网盘路径 + 底部轻提示（图片信息条 / 视频卡片共用，对齐网页版 setCopyMsg）。
    private func copyRelPath(_ rel: String) {
        UIPasteboard.general.string = rel
        withAnimation(.easeInOut(duration: 0.15)) { copyToast = "已复制网盘路径" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if copyToast == "已复制网盘路径" { copyToast = nil }
            }
        }
    }

    /// 复制反馈胶囊（悬浮底部，1.5s 自动消失）
    @ViewBuilder
    private var copyToastCapsule: some View {
        if let msg = copyToast {
            Text(msg)
                .font(.caption)
                .foregroundStyle(.primary)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 48)
        }
    }
}

/// 云视频刷流请求：整批视频 + 点中的起始下标。Identifiable 供 fullScreenCover(item:) 用。
private struct CloudFeedRequest: Identifiable {
    let id = UUID()
    let items: [ShortVideo]
    let startIndex: Int
}

/// 取视频/图片文件名的「配对键」：去扩展名 + 剥掉常见分辨率/序号/转码标记并小写。
/// `1271v_hi.avi` / `1271v_lg.jpg` → `1271v`；`IMG_2725.mp4` / `IMG_2725_01.gif` → `img_2725`；
/// `[23-09-12] 1701562504676307380_p0.emby_converted.mp4` → `[23-09-12] 1701562504676307380`。
private func cloudCoverKey(_ name: String) -> String {
    var s = (name as NSString).deletingPathExtension.lowercased()
    // 剥掉 .emby_converted 之类的多段转码后缀（此时 deletingPathExtension 只去了 .mp4）
    while let dot = s.lastIndex(of: ".") { s = String(s[..<dot]) }
    for marker in ["_hi", "_lg", "_sd", "_hd", "_th", "_p0", "_p1", "_p2", "_p3"] {
        if s.hasSuffix(marker) { s = String(s.dropLast(marker.count)); break }
    }
    // 剥掉尾部序号（IMG_2725_01 → IMG_2725），只剥 1~3 位纯数字段
    let parts = s.split(separator: "_", omittingEmptySubsequences: false)
    if let last = parts.last, !last.isEmpty, last.count <= 3, last.allSatisfy({ $0.isNumber }), parts.count > 1 {
        s = parts.dropLast().joined(separator: "_")
    }
    return s.trimmingCharacters(in: .whitespaces)
}

/// 云端视频卡片：对齐网页版 CloudVideoCard 展示形式 ——
/// 16:9 封面在上（播放角标左上角品牌色）+ 下方文件名 + 网盘路径（点按复制，独立于封面）。
/// 无封面/加载失败时 RemoteImage 自动降级到渐变 + 胶片图标占位，不会开天窗。
/// 🔴 布局与网页版一致：信息在卡片主体内、不覆盖在封面上（旧版渐变覆盖已废弃）。
private struct CloudVideoCard: View {
    let item: CloudItem
    let coverURL: URL?
    var onPlay: () -> Void = {}
    var onCopyPath: ((String) -> Void)? = nil

    var body: some View {
        VStack(spacing: 6) {
            // 🔴 封面 16:9：aspectRatio 定死宽高比，RemoteImage 铺满裁切；
            // 必须显式比例 —— scaledToFill 拿不到确定尺寸时会按原图像素撑破布局。
            ZStack(alignment: .topLeading) {
                RemoteImage(url: coverURL, fallbackIcon: "film",
                            fallbackColors: [Color.purple.opacity(0.35), Color.blue.opacity(0.18)])
                    .imageFilled()
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.brand)
                    .padding(6)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 7))

            // 文件名（居中单行截断，同网页版 text-xs truncate）
            Text(item.displayName)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 4)

            // 网盘路径（等宽小字，点按复制；子视图手势优先、不冒泡到卡片播放）
            if !item.relPath.isEmpty {
                HStack(alignment: .top, spacing: 3) {
                    Text(item.relPath)
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
                .onTapGesture { onCopyPath?(item.relPath) }
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1)
        )
        .onTapGesture { onPlay() }
    }
}

@MainActor
final class CloudBrowserViewModel: ObservableObject {
    @Published var items: [CloudItem] = []
    @Published var isLoading = false
    @Published var hasMore = true
    /// 只有图片/视频两个 tab（无「全部」）：🔴 纯本地过滤，切换不发任何请求
    @Published var filter: String = "image"
    @Published var query: String = ""
    @Published var error: String = ""

    private let client: APIClient?
    /// 当前选中的配置目录（nil = 全部目录）。作为 root_key 筛选传给 items 接口。
    let root: CloudRoot?
    /// 🔴 目录卡片的 root_key：dir 模式下用它做 root 筛选（对齐网页版 setRoot+setDir）。
    let rootKey: String?
    /// 🔴 目录路径筛选（看图器「打开所在文件夹」）。非 nil 时按 dir_path 列该目录。
    let dir: String?
    /// 一次拉混合数据本地分组：视频占比小，页大一点减少「加载更多」点击
    private let pageSize = 200
    /// 服务端过滤后的总数（触底提示「已全部加载 · 共 N 项」用）
    @Published private(set) var total = 0
    /// 🔴 请求代次：下拉刷新/搜索都 +1。旧请求返回时若代次已变直接丢弃，
    /// 避免残页 append 进新列表造成排序错乱。
    private var epoch = 0

    init(root: CloudRoot? = nil, rootKey: String? = nil, dir: String? = nil, client: APIClient? = nil) {
        self.root = root
        self.rootKey = rootKey
        self.dir = dir
        self.client = client ?? AppSession.shared.client
    }

    var imageItems: [CloudItem] { items.filter { $0.isImage } }
    var videoItems: [CloudItem] { items.filter { $0.isVideo } }
    var visibleItems: [CloudItem] { filter == "video" ? videoItems : imageItems }

    /// 图片转瀑布流 Photo：thumb/full URL 由 APIClient 拼（带 token 兼容收紧认证）
    var imagePhotos: [Photo] {
        imageItems.map { item in
            // 🔴 云端一律原图 /raw，不生成也不使用缩略图（用户明确要求）。
            // 云端是入库的压缩快照，原图体积可控（实测 jpg 97KB / png 457KB / gif 3MB）。
            // 动图走 /raw 才能保住动画（thumb 出来的 webp 会被压成静态第一帧）。
            let u = client?.cloudRawURL(path: item.localPath)
            return item.asPhoto(thumb: u, full: u)
        }
    }

    /// 视频卡片封面：按文件名配对同批次的预览图，配对不到就 nil（渐变占位）。
    /// 🔴 之前只按目录取第一张 → 同目录所有视频共用一张图（用户反馈「封面都显示成一个」）。
    /// 命名规律（实测）：`1271v_hi.avi` ↔ `1271v_lg.jpg`、`IMG_2725.mp4` ↔ `IMG_2725_01.gif`，
    /// 即去扩展名后剥掉 `_hi`/`_lg`/`_01` 等标记，基础名相同。图片/视频本就同一批 items，零额外请求。
    /// 挂载盘在线显示真实预览图，离线 RemoteImage 自动降级到渐变占位。
    var videoCoverURLs: [Int: URL] {
        var imagesByKey: [String: String] = [:]
        for item in items where item.isImage && !item.localPath.isEmpty {
            let key = cloudCoverKey(item.fileName)
            if imagesByKey[key] == nil { imagesByKey[key] = item.localPath }
        }
        var result: [Int: URL] = [:]
        for item in items where item.isVideo {
            // 🔴 只按文件名配对，配对不到就 nil（卡片走渐变+胶片占位）。
            // 不再用「同目录第一张图」兜底：大目录里上千视频会全显示同一张图。
            if let p = imagesByKey[cloudCoverKey(item.fileName)], let u = client?.cloudRawURL(path: p) {
                result[item.id] = u
            }
        }
        return result
    }

    func loadInitial() async {
        // 🔴 不再被 error 挡住：超时后 error 非空，切 tab 回来必须能自动重试首屏
        guard items.isEmpty, !isLoading else { return }
        await load(offset: 0, replace: true)
    }

    /// 下拉刷新 / 搜索：重新从 0 拉。🔴 不清空 items、成功后整体替换，
    /// 这样刷新/搜索期间旧列表还在，不会白屏闪烁（refreshable 红线）。
    func reload() async {
        await load(offset: 0, replace: true)
    }

    /// 🔴 切 tab 纯本地过滤：不发任何请求，不动 items/epoch。
    func setFilter(_ key: String) {
        guard key != filter else { return }
        filter = key
    }

    func loadMore() async {
        guard hasMore, !isLoading else { return }
        await load(offset: items.count, replace: false)
    }

    /// 错误后的显式重试：清掉 error 再从 0 拉一次。
    /// 🔴 不清空 items（保留旧列表不白屏），靠 replace 整体替换；
    /// error 一清，底部哨兵重新出现，又能继续自动翻页。
    func retry() async {
        error = ""
        await load(offset: 0, replace: true)
    }

    /// offset=0+replace=true → 刷新（保留旧数据直到新数据到）；否则翻页 append。
    /// type 恒为 nil：一次拉混合数据，图片/视频本地分组，切 tab 才零请求。
    private func load(offset: Int, replace: Bool) async {
        if replace {
            epoch += 1
            isLoading = false   // 放开：上一轮请求还在飞也不挡新一轮
        }
        let myEpoch = epoch
        if !replace && isLoading { return }
        guard let client else { error = "未连接服务器"; return }
        isLoading = true
        defer { if myEpoch == epoch { isLoading = false } }
        do {
            // 🔴 dir 模式下 root 用 set 带来的 rootKey（对齐网页版）；
            // 看图器「打开所在文件夹」进来时没有 rootKey，才退回 nil（dir 已唯一）。
            let resolvedRoot: String? = dir != nil ? (rootKey ?? root?.key) : root?.key
            let resp = try await client.fetchCloudItems(
                type: nil, dir: dir, root: resolvedRoot,
                q: query.isEmpty ? nil : query,
                limit: pageSize, offset: offset)
            guard myEpoch == epoch else { return }   // 代次已变：丢弃过期结果
            // 🔴 诊断：把实际请求参数和返回写进文件日志，空数据时可一眼定位
            AppFileLogger.shared.log("CLOUD", "items dir=\(dir ?? "nil") root=\(resolvedRoot ?? "nil") offset=\(offset) ok=\(resp.ok) total=\(resp.total) got=\(resp.items.count) err=\(resp.error ?? "")")
            if resp.ok || !resp.items.isEmpty {
                total = resp.total
                if replace {
                    items = resp.items               // 整体替换，不清空
                } else {
                    items.append(contentsOf: resp.items)
                }
                hasMore = (replace ? resp.items.count : items.count) < total
                error = ""
            } else {
                // 真的查完了才知道到底有没有下一页；这里仍有数据，保持 hasMore 不动
                error = resp.error ?? "查询失败"
            }
        } catch {
            guard myEpoch == epoch else { return }
            // 🔴 超时/网络失败 ≠ 数据加载完：绝不能动 hasMore，否则底部哨兵消失，
            // 之后下拉刷新就算成功也只有一页、再也没法自动翻页。只记错误，留重试入口。
            self.error = error.localizedDescription
        }
    }
}
