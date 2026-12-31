struct ContentsPage {
    private(set) var grid = false
    private var listSize = 10
    private var gridSize = 50
    private var pinned = false
    var page = 0
    var size: Int { grid ? gridSize : listSize }

    mutating func load(text: Bool, count: Int) {
        if !pinned {
            grid = !text
        }
        page = min(page, max(0, count - 1) / size)
    }

    mutating func toggle() {
        pinned = true
        grid.toggle()
        page = 0
    }

    mutating func resize(_ value: Int) {
        let limit = min(500, max(1, value))
        if grid {
            gridSize = limit
        } else {
            listSize = limit
        }
        page = 0
    }

    func numbers(count: Int, reverse: Bool) -> [Int] {
        let start = page * size
        guard start < count else { return [] }
        return (start..<min(count, start + size)).map { reverse ? count - $0 : $0 + 1 }
    }
}
