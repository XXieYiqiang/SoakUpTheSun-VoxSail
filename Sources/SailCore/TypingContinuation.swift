import Foundation

/// A platform can attest length and a collapsed insertion point, without
/// disclosing a field's AX value. This alone is never proof of its content.
@MainActor public protocol TextCursorChecking: WorkSurface {
    func insertionAtEnd(ofUTF16 count: Int, in focus: Focus) -> Bool
    /// Read the editor again at different scales, without a text hint.
    /// The input driver has already attested this length and an empty selection.
    func rereadEditor(in scene: Snapshot, verifiedUTF16 length: Int) async throws -> [WordBox]
    /// For a separately confirmed whole-field submission only. The reader
    /// gets neither the expected text nor an emoji choice.
    func rereadDecoratedEditor(in scene: Snapshot, verifiedUTF16 length: Int) async throws -> [WordBox]
}

/// Short fragments require three independent, complete readings of an
/// isolated field. A standard screen reader does not opt into this path.
@MainActor public protocol ShortDraftReading: TextCursorChecking {
    /// Schedule only font preparation. Takes no editor, request, or transcript.
    func prepareForShortDraft()
    func readShortDraft(in scene: Snapshot, units: Int) async throws -> [WordBox]
    /// A veto only. The sole text supplied is the label the screen reader
    /// actually saw. Neither a pending command nor its contents are supplied.
    func seesDifferentPrint(in scene: Snapshot, reported: WordBox) async throws -> Bool
}

/// Optional local comparison at a fresh cursor check. This never provides
/// the editor string to the navigator or rewrites a snapshot's OCR labels.
/// Range comparison is off by default and must already be enabled when the
/// original literal starts in an empty field.
@MainActor public protocol ShortRangeChecking: ShortDraftReading {
    var checksShortRanges: Bool { get }
    func confirmsShortRange(_ literal: String, in focus: Focus) -> Bool
}

extension ShortDraftReading {
    public func prepareForShortDraft() {}
}

extension TextCursorChecking {
    public func rereadDecoratedEditor(in scene: Snapshot, verifiedUTF16 length: Int) async throws -> [WordBox] { [] }
    public func rereadEditor(in scene: Snapshot, verifiedUTF16 length: Int) async throws -> [WordBox] { [] }
}

/// Bound to a literal the user actually requested. Only a separately
/// verified, explicitly named button can be proposed *after* the complete
/// field has been checked again. No key or permission is ever carried over.
struct TypingContinuation: Sendable, Equatable {
    let source: Focus
    let screen: UInt32
    let prefix: String
    let suffix: String
    let completion: DraftCompletion?
    private let canReadShort: Bool
    private let rangeAtStart: Bool
    var checksRange: Bool { rangeAtStart && (1...2).contains(prefix.count) && Self.allHan(prefix) }
    private init(
        source: Focus, screen: UInt32, prefix: String, suffix: String, completion: DraftCompletion?,
        canReadShort: Bool, rangeAtStart: Bool
    ) {
        self.rangeAtStart = rangeAtStart
        self.canReadShort = canReadShort
        self.source = source
        self.screen = screen
        self.prefix = prefix
        self.suffix = suffix
        self.completion = completion
    }

    @MainActor static func beginning(
        goal: String, item: PlanItem, at snapshot: Snapshot, surface: WorkSurface,
        following: Instruction? = nil, proposed: Snapshot? = nil
    ) -> Self? {
        let focus = snapshot.focus
        let completion = DraftCompletion(
            goal: goal, item: item, after: following, proposed: proposed, verified: snapshot)
        guard case .text(let literal) = item.action, (6...96).contains(literal.count),
            literal == literal.trimmed, !literal.contains(where: { $0.isNewline || $0 == "\t" }),
            literal.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
            !literal.hasAny(["「", "」", "“", "”", "\""]), !Boundary.sensitive(goal),
            completion != nil
                || ["输入", "请输入", "填入", "请填入", "写下", "记下", "写入", "键入"].contains(where: {
                    goal.trimmed == $0 + "「" + literal + "」" || goal.trimmed == $0 + "“" + literal + "”"
                }), focus.process > 0, focus.window > 0, focus.textFocus == true, focus.field?.isEmpty == false,
            !focus.secure, !Boundary.restricted(focus.bundle),
            case .bounds = focus.editorArea,
            let checker = surface as? any TextCursorChecking, checker.insertionAtEnd(ofUTF16: 0, in: focus)
        else { return nil }
        return Self(source: focus, screen: snapshot.monitor.id, prefix: "", suffix: literal, completion: completion,
                    canReadShort: surface is any ShortDraftReading,
                    rangeAtStart: (surface as? any ShortRangeChecking)?.checksShortRanges == true)
    }

    func interrupted(after delivered: Int) -> Self? {
        guard delivered > 0, delivered < suffix.count else { return nil }
        let sent = prefix + suffix.prefix(delivered)
        let rest = String(suffix.dropFirst(delivered))
        let short = canReadShort && (1...2).contains(sent.count)
            && sent.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
        guard sent.count >= 3 || short, sent.trimmed == sent,
            !rest.isEmpty, rest.first?.isWhitespace == false,
            (sent + rest).utf16.elementsEqual((prefix + suffix).utf16)
        else { return nil }
        return Self(source: source, screen: screen, prefix: sent, suffix: rest, completion: completion,
                    canReadShort: canReadShort, rangeAtStart: rangeAtStart)
    }

    var plan: Instruction {
        .direct(PlanItem(.text(suffix), reason: "原文已核对。仅补写剩余的 \(suffix.count) 个字符。", needsPermission: true))
    }

    @MainActor func recheckOmission(_ scene: Snapshot, on surface: WorkSurface) async throws -> Snapshot {
        if !prefix.isEmpty && prefix.count < 3 {
            return try await corroborateShortPrefix(scene, on: surface)
        }
        if canReadShort, (3...24).contains(prefix.count), Self.allHan(prefix),
            case .bounds(let box) = scene.focus.editorArea {
            let inside = scene.words.filter { $0.area.rect(in: scene.monitor.bounds).intersects(box) }
            if inside.count == 1, let full = inside.first, Self.allHan(full.text),
                full.text.count == prefix.count, zip(prefix, full.text).filter({ $0 != $1 }).count == 1 {
                return try await corroborateShortPrefix(scene, on: surface, disputed: full.text)
            }
        }
        return try await DraftReading.check(
            scene, on: surface, source: source, screen: screen, expected: prefix, fullEntry: false)
    }

    static func allHan(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
    }

    @MainActor private func corroborateShortPrefix(
        _ scene: Snapshot, on surface: WorkSurface, disputed: String? = nil
    ) async throws -> Snapshot {
        let focus = scene.focus
        let mismatch = SailError("局部读数、字形或光标无法核实，已保留原稿。")
        guard canReadShort, let reader = surface as? any ShortDraftReading,
            scene.monitor.id == screen, focus.sameWindow(as: source), focus.field == source.field,
            focus.textFocus == true, !focus.secure, !Boundary.restricted(focus.bundle),
            case .bounds(let bounds) = focus.editorArea, scene.monitor.bounds.contains(bounds),
            reader.insertionAtEnd(ofUTF16: prefix.utf16.count, in: focus)
        else { throw mismatch }
        let indices = scene.words.indices.filter { scene.words[$0].area.rect(in: scene.monitor.bounds).intersects(bounds) }
        // A range result by itself cannot authorize typing. Require a
        // single, visible OCR observation in this same field. A straight
        // stroke may be read as a dash. Show that difference for review.
        if checksRange {
            guard let verifier = reader as? any ShortRangeChecking, verifier.checksShortRanges,
                indices.count == 1, let index = indices.first, disputed == nil
            else { throw mismatch }
            let raw = scene.words[index].text
            guard (raw.utf16.elementsEqual(prefix.utf16) ||
                    (prefix == "一" && Snapshot.horizontalReadings.contains(raw))),
                focus.editorArea.containsDraft(raw, on: scene.monitor, words: scene.words),
                verifier.confirmsShortRange(prefix, in: focus),
                reader.insertionAtEnd(ofUTF16: prefix.utf16.count, in: focus) else { throw mismatch }
            var confirmed = scene
            confirmed.shortFieldVerified = true
            confirmed.shortRangeVerified = true
            if raw != prefix { confirmed.alternateReading = raw }
            return confirmed
        }
        var common = bounds
        if let index = indices.first {
            let word = scene.words[index]
            guard indices.count == 1, word.text.utf16.elementsEqual((disputed ?? prefix).utf16),
                focus.editorArea.containsDraft(word.text, on: scene.monitor, words: scene.words)
            else { throw mismatch }
            common = bounds.intersection(word.area.rect(in: scene.monitor.bounds))
        } else if disputed != nil { throw mismatch }
        let extra = try await reader.readShortDraft(in: scene, units: prefix.utf16.count)
        try Task.checkCancellation()
        guard extra.count == 3, let first = extra.first,
            reader.insertionAtEnd(ofUTF16: prefix.utf16.count, in: focus) else { throw mismatch }
        for word in extra {
            guard word.text.utf16.elementsEqual(prefix.utf16),
                focus.editorArea.containsDraft(prefix, on: scene.monitor, words: [word]) else { throw mismatch }
            common = common.intersection(word.area.rect(in: scene.monitor.bounds))
            guard !common.isEmpty else { throw mismatch }
        }
        // Keep both readings for explicit confirmation. Never reconstruct a
        // label from user intent, the submitted text, or the earlier window.
        var words = scene.words
        if let index = indices.first { words[index] = first } else { words.append(first) }
        var confirmed = scene.withLabels(words)
        confirmed.alternateReading = disputed
        confirmed.shortFieldVerified = true
        return confirmed
    }

    @MainActor func verify(_ snapshot: Snapshot, on surface: WorkSurface) throws {
        let current = snapshot.focus
        guard !prefix.isEmpty, !suffix.isEmpty, snapshot.monitor.id == screen,
            (prefix.count >= 3 && snapshot.alternateReading == nil) || (canReadShort && snapshot.shortFieldVerified),
            current.sameWindow(as: source), current.field == source.field, current.textFocus == true,
            !current.secure, !Boundary.restricted(current.bundle), case .bounds = current.editorArea,
            snapshot.shortRangeVerified == checksRange, snapshot.confirmsEnteredText(prefix),
            let checker = surface as? any TextCursorChecking,
            checker.insertionAtEnd(ofUTF16: prefix.utf16.count, in: current)
        else { throw SailError("无法核对已输入的文字或末尾光标，未补写。请亲自检查原稿。") }
        if checksRange {
            guard let verifier = surface as? any ShortRangeChecking, verifier.checksShortRanges,
                verifier.confirmsShortRange(prefix, in: current) else {
                throw SailError("未能再次核对原稿，已停止补写。")
            }
        }
        if let completion, completion.locate(in: snapshot) == nil {
            throw SailError("原指令的按钮缺失或重名，未继续填表。")
        }
    }
}

/// A disagreement can only locate a region to read. It cannot choose either
/// an answer or a control. The recognizer is never given the expected text.
enum DraftReading {
    @MainActor static func check(
        _ scene: Snapshot, on surface: WorkSurface, source: Focus, screen: UInt32,
        expected prefix: String, fullEntry: Bool, duringSubmissionReview: Bool = false
    ) async throws -> Snapshot {
        let focus = scene.focus
        let editor = focus.editorArea
        guard scene.monitor.id == screen, focus.sameWindow(as: source), focus.field == source.field,
            focus.textFocus == true, !focus.secure, !Boundary.restricted(focus.bundle),
            case .bounds(let bounds) = editor, scene.monitor.bounds.contains(bounds),
            let index = scene.words.firstIndex(where: { bounds.contains($0.area.center.inRect(scene.monitor.bounds)) }),
            let reader = surface as? any TextCursorChecking
        else { return scene }
        let original = scene.words[index]
        let raw = original.text.trimmed
        guard raw.count >= 2, editor.containsDraft(raw, on: scene.monitor, words: scene.words) else { return scene }
        if raw == prefix {
            if (3...24).contains(raw.count), TypingContinuation.allHan(original.text),
                let printed = surface as? any ShortDraftReading,
                try await printed.seesDifferentPrint(in: scene, reported: original) {
                throw SailError("屏幕字形与文字读数冲突，已停止。请检查是否改过原稿。")
            }
            try Task.checkCancellation()
            return scene
        }
        if raw.count + 1 == prefix.count, raw.utf16.count < prefix.utf16.count {
            let match = zip(raw, prefix).prefix(while: { $0.0 == $0.1 }).count
            guard raw.dropFirst(match) == prefix.dropFirst(match + 1) else { return scene }
        } else {
            // Only an entire previously empty field, followed by mandatory
            // confirmation, can take this branch. Never a partial insertion.
            guard fullEntry, raw.count == prefix.count,
                zip(raw, prefix).filter({ $0.0 != $0.1 }).count == 1
            else { return scene }
        }
        guard reader.insertionAtEnd(ofUTF16: prefix.utf16.count, in: focus) else { return scene }
        let readings: [WordBox]
        if duringSubmissionReview, fullEntry, let symbol = prefix.unicodeScalars.last,
            symbol.properties.isEmojiPresentation, !symbol.properties.isEmojiModifier, symbol.value > 0xffff,
            prefix.last?.unicodeScalars.count == 1, (4...34).contains(prefix.utf16.count),
            // The field's attested length must rule the original reading
            // out. Never overrule any other full-length character string.
            raw.utf16.count < prefix.utf16.count,
            prefix.dropLast().utf16.elementsEqual(raw.utf16)
                || (prefix.count == raw.count && prefix.dropLast().utf16.elementsEqual(raw.dropLast().utf16))
        {
            readings = try await reader.rereadDecoratedEditor(in: scene, verifiedUTF16: prefix.utf16.count)
        } else {
            readings = try await reader.rereadEditor(in: scene, verifiedUTF16: prefix.utf16.count)
        }
        try Task.checkCancellation()
        guard readings.count >= 2, let agreed = readings.first,
            readings.allSatisfy({ word in
                editor.containsDraft(prefix, on: scene.monitor, words: [word])
                    && word.text.utf16.elementsEqual(prefix.utf16)
                    && word.area.rect(in: scene.monitor.bounds).intersects(original.area.rect(in: scene.monitor.bounds))
            }), reader.insertionAtEnd(ofUTF16: prefix.utf16.count, in: focus)
        else { return scene }
        var words = scene.words
        words[index] = agreed
        let reread = scene.withLabels(words)
        if (3...24).contains(agreed.text.count), TypingContinuation.allHan(agreed.text),
            let printed = surface as? any ShortDraftReading,
            try await printed.seesDifferentPrint(in: reread, reported: agreed) {
            throw SailError("局部读数与可见字形不一致，已保留原稿。")
        }
        try Task.checkCancellation()
        guard reader.insertionAtEnd(ofUTF16: prefix.utf16.count, in: focus) else { return scene }
        return reread
    }
}

/// The name is obtained from the user's literal instruction, not a title,
/// inferred intent, previous pointer position, or a model's unexecuted queue.
/// The previous step can authorize the text only, never this click.
struct DraftCompletion: Equatable, Sendable {
    let source: Focus
    let screen: UInt32
    let value: String
    let name: String
    var plan: Instruction { .locate(name, .click(.single, [])) }
    init?(goal: String, item: PlanItem, after following: Instruction?, proposed: Snapshot?, verified: Snapshot) {
        guard case .text(let text) = item.action, (6...96).contains(text.count), goal.count <= 400,
            let following, let proposed, proposed.focus.sameWindow(as: verified.focus),
            proposed.monitor == verified.monitor, proposed.focus.field == verified.focus.field,
            !Boundary.sensitive(goal), !goal.contains(where: \.isNewline),
            let parsed = try? Commands.parse(goal), parsed.count == 2, case .direct(let write) = parsed.first,
            write.action == item.action, case .locate(let requested, .click(.single, let flags)) = parsed.last,
            flags.isEmpty, let intent = DraftRequest(goal, in: proposed), intent.value == text,
            intent.order == [.button(requested)],
            FinalLabel.extract(from: following, goal: goal, scene: proposed) == requested,
            !requested.hasAny(["然后", "取消", "忽略", "执行命令", "撤销"])
        else { return nil }
        source = verified.focus
        screen = verified.monitor.id
        value = text
        name = requested
        guard locate(in: proposed) != nil else { return nil }
    }
    func locate(in shot: Snapshot) -> WordBox? {
        let focus = shot.focus
        guard shot.monitor.id == screen, focus.sameWindow(as: source), focus.field == source.field,
            focus.textFocus == true, !focus.secure, !Boundary.restricted(focus.bundle),
            case .bounds(let field) = focus.editorArea, shot.monitor.bounds.contains(field),
            let button = FinalLabel.exact(name, in: shot),
            !field.intersects(button.area.rect(in: shot.monitor.bounds))
        else { return nil }
        return button
    }
    @MainActor func verify(
        _ item: PlanItem, on shot: Snapshot, surface: WorkSurface, stationary: StationaryControl? = nil
    ) throws {
        guard case .click(let p, .single) = item.action, item.target == name else {
            throw SailError("补写后的动作与指定按钮不符，未点击。")
        }
        guard let button = locate(in: shot) else {
            throw SailError("补写后的窗口、输入框或指定按钮无法核对，未点击。")
        }
        guard button.area.confirmsCenter(p) || stationary?.matches(button, at: p, in: shot) == true else {
            throw SailError("补写后按钮的位置读数改变了，未点击。请检查当前窗口。")
        }
        guard shot.focus.editorArea.containsDraft(value, on: shot.monitor, words: shot.words) else {
            throw SailError("补写后没有读出完整原稿，未点击。请亲自检查文字。")
        }
        guard let checker = surface as? any TextCursorChecking,
            checker.insertionAtEnd(ofUTF16: value.utf16.count, in: shot.focus)
        else { throw SailError("补写后字数或末尾光标无法核对，未点击。请检查是否选中了文字。") }
    }
}
