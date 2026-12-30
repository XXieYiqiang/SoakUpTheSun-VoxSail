import Foundation

/// Only operations on the assistant's own drawings. In particular, "clear
/// the screen", quoted instructions and questions are not overlay commands.
public struct VoiceMarkRequest: Equatable, Sendable {
    enum Operation: String, Sendable { case erase, restore }
    let operation: Operation
    let name: String?

    /// Only offer a parallel shortcut if an existing drawing could be
    /// hidden or restored. A visual request still sees every visible mark
    /// and retains the full edit toolset, including for unexpected wording.
    static func mayChangeVisibility(_ goal:String) -> Bool {
        let words = RequestContinuity.latest(goal)
        guard !LiveRevision.literal(words) else { return false }
        if VoiceMarkRequest(words) != nil { return true }
        if let cue = ConversationCue.recognize(words), cue == .dismiss || cue == .recall { return true }
        let key = words.normalized
        // A request can name the old drawing before the verb. Offer the
        // immutable menu only. Selection, lifetime and display are checked
        // against the original revision when the tool actually returns.
        if key.hasAny(["标注","标记","圈","框","下划线","箭头","高亮","画的","画过","划的","画线","标的","标过","那条线","标签文字"]),
           !key.hasAny(["不要","别再","不用","假设","如果","举例","比如"]),
           (key.hasAny(["放回","拿回","变回","画回","加回","调回","换回","复原","调出来","找出来","再画一次","再画一遍"]) ||
            (key.hasAny(["上次","刚刚","刚才","之前","原来","先前","先头","上一","那一","那个","那条"]) &&
             key.hasAny(["回来","回去","再画","再标","重新出现","显示出来"]))) { return true }
        return key.hasAny(["擦","抹","清掉","清除","去掉","清空","去除","取消","删除","删掉","移除",
                           "隐藏","消失","收起","拿掉","撤掉","撤销","恢复","还原","找回","重现","重看",
                           "再显示","再看","重新显示","显示刚","显示原","显示上","重新标","重新画",
                           "erase","remove","hide","clear","restore","showagain","bringback","redisplay"])
    }

    init(_ operation:Operation, name:String?) {
        self.operation = operation
        self.name = name
    }

    public init?(_ phrase: String) {
        guard phrase.utf8.count <= 320, !phrase.contains("?"), !phrase.contains("？") else { return nil }
        let phrase = phrase.trimmed.trimmingCharacters(in:CharacterSet(charactersIn:"。！!，,. ")).trimmed
        guard (2...80).contains(phrase.count),
              let parts = phrase.captures(#"(?:(?:请你|请|麻烦你|帮我|声帆|你|先)[，, ]*){0,4}(.+?)(?:一下|吧)?"#)
        else { return nil }
        let command = parts[1]
        switch command {
        case "擦掉", "擦掉标记", "擦掉标注", "清空标注", "清除标注", "清除标记", "去掉标注", "清除全部标注", "清掉标注", "全部擦掉", "把刚才的标注去掉", "去掉刚才的标注", "把标注擦掉":
            operation = .erase
            name = nil
        case "再显示一次", "恢复标注", "重看标注", "显示刚才的标注", "再显示标注", "再显示刚才的标注", "把刚才的标注再显示一遍", "把标注恢复", "再显示刚才的标记":
            operation = .restore
            name = nil
        default:
            guard let match = command.captures(#"(擦掉|清除|去掉|恢复|再显示|重看)(?:标注|标记)\s*([a-zA-Z0-9_\u4e00-\u9fff-]{1,48})"#)
                    ?? command.captures(#"(擦掉|清除|去掉|恢复|再显示|重看)「([^「」\r\n]{1,48})」(?:的)?(?:标注|标记)"#)
            else { return nil }
            guard !Boundary.sensitive(match[2]), !match[2].hasAny(["然后","并且","不对","不要","不用","如果","还是"]) else { return nil }
            operation = ["擦掉","清除","去掉"].contains(match[1]) ? .erase : .restore
            name = match[2]
        }
    }
}

/// Only small descriptions of the proposed targets reach the text classifier.
/// No absolute positions, internal identifiers, archive or alternate display.
public struct VoiceMarkHint: Sendable, Equatable, Encodable {
    public let operation: String
    public let count: Int
    public let labels: [String]
}

/// Immutable view at the start of speech. A reused ID, an edit, an expiry,
/// a new drawing, or a switch of monitor invalidates a previous selection.
public struct VoiceMarks: Equatable, Sendable {
    let display: Monitor
    private let present: [OverlayItem]
    private let previous: [[OverlayItem]]
    private let eligible: Set<UUID>

    init(_ ink: InkBoard, on display: Monitor, eligible: Set<UUID>) {
        self.display = display
        self.present = ink.visible
        self.previous = ink.archived
        self.eligible = eligible
    }

    struct Selection {
        let id: String?
        let items: [OverlayItem]
    }

    private func select(_ request: VoiceMarkRequest, now: Date) -> Selection? {
        let erase = request.operation == .erase
        let groups = erase ? [present] : previous
        guard let group = groups.last(where: { entries in
            guard let name = request.name else { return true }
            return entries.contains { $0.id == name || $0.pin.caption == name }
        }), !group.isEmpty else { return nil }
        var selected = group
        var key: String?
        if let name = request.name {
            let matches = group.filter { $0.id == name || $0.pin.caption == name }
            guard matches.count == 1, let match = matches.first else { return nil }
            key = match.id
            let root = match.pin.attachedTo ?? match.id
            selected = group.filter { $0.id == root || $0.pin.attachedTo == root }
            // A repeated ID can designate a newer archived item than the
            // one selected by caption. InkBoard restores by ID, newest first.
            if !erase, previous.last(where: { $0.contains { $0.id == match.id } }) != group { return nil }
        }
        guard !selected.isEmpty, selected.allSatisfy({
            eligible.contains($0.revision) && $0.monitor == display &&
                (erase ? (!$0.hidden && ($0.until ?? .distantFuture) > now) : $0.inArchiveUntil > now)
        }) else { return nil }
        if !erase {
            let ids = Set(selected.map(\.id))
            guard present.count + selected.count <= 32,
                  !present.contains(where: { ids.contains($0.id) }) else { return nil }
        }
        return Selection(id:key,items:selected)
    }

    // Tokens exist only in this immutable offer. They do not expose an
    // archive, window IDs, model-supplied IDs, coordinates or other displays.
    struct Menu: Sendable {
        struct Entry: Sendable {
            let request: VoiceMarkRequest
            let label: String
        }
        var entries = [String:Entry]()
        var canErase: Bool { entries.values.contains { $0.request.operation == .erase } }
        var canRestore: Bool { entries.values.contains { $0.request.operation == .restore } }
        var descriptions: [[String:String]] {
            entries.keys.sorted().compactMap { token in
                guard let item = entries[token] else { return nil }
                return ["ref":token,"source":item.request.operation == .erase ? "visible" : "past","label":item.label]
            }
        }
        func resolve(_ payload:String) -> (VoiceMarkRequest,Bool)? {
            guard payload.utf8.count <= 1800, let row = try? ToolAssembly.object(payload),
                  let choice = EntryRoute.OverlayChoice(row), let entry = entries[choice.ref],
                  choice.change == (entry.request.operation == .erase ? .hide : .restore) else { return nil }
            return (entry.request, choice.after == .complete)
        }
    }

    func menu(now:Date = Date()) -> Menu {
        var menu = Menu()
        let all = VoiceMarkRequest(.erase,name:nil)
        if select(all,now:now) != nil {
            menu.entries["all"] = .init(request:all,label:"所有可见标注")
        }
        func add(_ items:[OverlayItem], _ op:VoiceMarkRequest.Operation, prefix:String) {
            var seen = Set<String>()
            for (index,item) in items.enumerated() {
                let name = item.id
                let request = VoiceMarkRequest(op,name:name)
                guard seen.insert(name).inserted, let selected = select(request,now:now),
                      selected.items.contains(item) else { continue }
                let text = item.pin.caption.trimmed
                let label = text.isEmpty || ConversationHistory.isSensitive(text) ? item.pin.style.rawValue :
                    String(text.unicodeScalars.prefix(48))
                menu.entries[prefix + String(index)] = .init(request:request,label:label)
            }
        }
        add(Array(present),.erase,prefix:"m")
        add(Array(previous.joined()),.restore,prefix:"p")
        return menu
    }

    func hint(_ request: VoiceMarkRequest, now: Date = Date()) -> VoiceMarkHint? {
        guard let selection = select(request, now:now) else { return nil }
        let labels = selection.items.suffix(8).map {
            let caption = $0.pin.caption.trimmed
            return caption.isEmpty || Boundary.sensitive(caption) ? $0.pin.style.rawValue :
                String(caption.unicodeScalars.prefix(48))
        }
        return VoiceMarkHint(operation:request.operation.rawValue,count:selection.items.count,labels:labels)
    }

    /// Apply transactionally and verify the exact affected group, including
    /// dependent labels. Never evict a different drawing to make room.
    func apply(_ request: VoiceMarkRequest, to ink: inout InkBoard, eligible: inout Set<UUID>,
               now: Date = Date()) throws {
        let changed = SailError("标注已变化或不在本次共享范围，未改动。")
        guard self == VoiceMarks(ink,on:display,eligible:eligible),
              let selection = select(request,now:now) else { throw changed }
        var trial = ink
        let target = Set(selection.items.map(\.revision))
        if request.operation == .erase {
            trial.clear(selection.id,now:now)
            guard Set(present.map(\.revision)).subtracting(trial.visible.map(\.revision)) == target else { throw changed }
        } else {
            try trial.restore(on:[display],id:selection.id,now:now)
            let kept = trial.archived.joined().map(\.revision)
            guard Set(previous.joined().map(\.revision)).subtracting(kept) == target else { throw changed }
            eligible.formUnion(trial.visible.map(\.revision).filter { rev in !present.contains { $0.revision == rev } })
        }
        ink = trial
    }
}
