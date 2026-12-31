enum ReaderBack: Equatable {
    case guide, panel, selection, speech, tools, exit

    static func next(guide: Bool, panel: Bool, selection: Bool, speech: Bool, tools: Bool) -> Self {
        if guide { return .guide }
        if panel { return .panel }
        if selection { return .selection }
        if speech { return .speech }
        return tools ? .tools : .exit
    }
}
