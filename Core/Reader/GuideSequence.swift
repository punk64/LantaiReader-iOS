enum GuideStep: String, CaseIterable {
    case back = "返回"
    case chapter = "书名与章节"
    case guide = "阅读引导"
    case toolbar = "功能栏"
    case contents = "目录"
    case filter = "搜索目录"
    case chapters = "章节列表"
    case closeContents = "关闭目录"
    case search = "全书搜索"
    case searchField = "搜索正文"
    case annotations = "标注与笔记"
    case categories = "目录与批注"
    case bookmark = "加入书签"
    case speak = "长按朗读键，从当前可见句开始。"
    case preferences = "阅读偏好"
    case theme = "主题"
    case layout = "排版"
    case columns = "翻页"
    case voice = "朗读设置"
    case awake = "屏幕常亮"
    case replay = "重看引导"
    case position = "阅读位置"
    case slider = "拖动进度条预览页码，松手跳转。"
    case collapsed = "收起工具栏后显示进度"
    case zones = "轻点两侧翻页，轻点中间切换工具栏。"
    case selection = "长按正文可标注、复制或朗读选区。"
    case nextChapter = "下一章"
    case title = "书名与页码"
    case page = "页码"
    case percentage = "全书进度"
    case previous = "上一页"
    case next = "下一页"
    case thumbs = "缩略图"
    case strip = "缩略图预览"
    case qualityPanel = "画质与版式"
    case mode = "阅读模式"
    case crop = "裁白边"
    case enhance = "校色"
    case quality = "画质"
    case gestures = "点按两侧翻页，点中央切换工具栏。双指缩放，分页模式可左右滑动。"
    case hide = "自动隐藏工具栏"
}

enum GuideSequence {
    static let text: [GuideStep] = [
        .back, .chapter, .guide, .toolbar, .contents, .filter, .chapters, .closeContents,
        .search, .searchField, .annotations, .categories, .bookmark, .speak, .preferences,
        .theme, .layout, .columns, .voice, .awake, .replay, .position, .slider, .collapsed,
        .zones, .selection, .nextChapter,
    ]
    static let comic: [GuideStep] = [
        .back, .title, .page, .slider, .percentage, .previous, .next, .thumbs, .strip,
        .qualityPanel, .mode, .crop, .enhance, .quality, .replay, .bookmark, .zones, .gestures, .hide,
    ]

    static func current(text isText: Bool, index: Int, visible: Bool) -> GuideStep? {
        let steps = isText ? text : comic
        guard visible && steps.indices.contains(index) else { return nil }
        return steps[index]
    }
}
