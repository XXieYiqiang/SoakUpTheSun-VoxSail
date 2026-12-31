import CoreGraphics
import Foundation

/// Integer dimensions are shared by the encoder, mark compositor and framePixels.
/// Round once from the source aspect ratio, including on portrait displays.
struct PictureRaster: Equatable {
    let width: Int
    let height: Int
    var longSide: Int { max(width, height) }
    var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }

    init(_ source: CGImage, limit: Int) {
        let factor = min(1, Double(max(1, limit)) / Double(max(source.width, source.height)))
        width = max(1, Int((Double(source.width) * factor).rounded()))
        height = max(1, Int((Double(source.height) * factor).rounded()))
    }

    /// A continuation has its own upload allowance. Fit the *encoded*
    /// dimensions, including the short edge's integer rounding, inside it.
    /// A panoramic image also has a side limit independent of its area.
    static func session(_ source: CGImage, standalone: Bool) -> Self {
        fit(source, allowance:standalone ? 2_073_600 : 640_000)
    }

    fileprivate static func fit(_ source:CGImage, allowance:Int) -> Self {
        var low = 1, high = min(2560, max(source.width, source.height))
        while low < high {
            let middle = low + (high - low + 1) / 2
            let test = Self(source, limit: middle)
            if test.width * test.height <= allowance { low = middle }
            else { high = middle - 1 }
        }
        return Self(source, limit: low)
    }
}

/// Select only the full-screen JPEG. Evidence, OCR and every detail crop
/// continue to use the original snapshot. No extra model round trip or tile.
enum PictureSampling {
    struct Encoding: Equatable, Sendable {
        let raster: PictureRaster
        let quality: Double
    }

    /// One denser *replacement* for the small opening image. Never append
    /// a second reference grid or increase retries, drafts and receipts.
    private static func readingRaster(_ image:CGImage, base:PictureRaster, context:PlanningContext,
                                      locating:Bool) -> PictureRaster? {
        let scene = context.scene
        let points = scene.monitor.bounds.size
        guard !context.duringSpeech, !context.retryingPlan, !context.resumingElsewhere,
              context.trip.steps.isEmpty, context.canAct, context.automaticOperation,
              context.trip.mode == .automatic, !context.verifyReceiptOnly, context.markReview == nil,
              !context.trip.inspectionOnly, !context.trip.checkingPosition, context.missedAt == nil,
              context.markup.isEmpty, context.historyFrames.isEmpty, context.returnView == nil,
              context.comparison.isEmpty, context.recalled == nil, scene.alternateReading == nil,
              points.width.isFinite, points.height.isFinite, points.width >= 1, points.height >= 1,
              Double(base.height)*14 / points.height < 9.5, base.longSide < max(image.width,image.height),
              let contrast = scene.sample, contrast.width >= 32, contrast.height >= 32 else { return nil }
        let sx = Double(image.width)/points.width, sy = Double(image.height)/points.height
        guard abs(sx-sy) <= 0.02*max(sx,sy) else { return nil }
        let command = RequestContinuity.latest(context.trip.goal)
        guard (1...600).contains(command.utf8.count), !LiveRevision.literal(command),
              !Boundary.sensitive(command), !LocalIntent.isAsideOrRefusal(command) else { return nil }
        // Intent only affects resolution. It is never used to choose a
        // control or authorize an action. Ordinary search and typing stay small.
        let toggle = command.hasAny(["模式","开关","选项","按钮","复选框","菜单","工具栏"]) &&
            command.hasAny(["切换","勾选","启用","禁用","关掉","关闭","打开","点按","点击","开启"])
        guard locating || toggle || ClickAlignment.exactControl(command) != nil ||
                SpokenContinuation.suppliesSelection(command) else { return nil }
        let textRows = scene.words.lazy.filter {
            !$0.requiresReview && $0.area.valid && $0.area.h * Double(base.height) < 11
        }.prefix(6)
        guard textRows.count == 6 || edgePressure(contrast) >= 1 else { return nil }

        // Target three samples per four points (10.5 px for a 14 pt
        // label). The area cap bounds cost on wide and rotated displays.
        let area = min(1_166_400, points.width*points.height*0.75*0.75)
        let raster = PictureRaster.fit(image, allowance:Int(area))
        guard raster.longSide > base.longSide else { return nil }
        return raster
    }

    // Readability margins for the presets calibrated in this app.
    static func glyphFloor(for model: String) -> Double? {
        switch model {
        case LivePlannerAPI.model: 13
        case "gpt-4.1-mini": 16
        default: nil
        }
    }

    static func frame(_ image: CGImage, context: PlanningContext, settings: ModelSettings,
                      standalone: Bool, preserveDetail: Bool, visualModel: String?,
                      slowLink: Bool) -> PictureRaster {
        encoding(image, context: context, settings: settings, standalone: standalone,
                 preserveDetail: preserveDetail, visualModel: visualModel, slowLink: slowLink).raster
    }

    static func encoding(_ image: CGImage, context: PlanningContext, settings: ModelSettings,
                         standalone: Bool, preserveDetail: Bool, visualModel: String?,
                         slowLink: Bool, locating:Bool = false) -> Encoding {
        let sharp = context.crop == .full
        let ceiling: PictureRaster
        if settings.privateSession {
            ceiling = .session(image, standalone: sharp || standalone)
        } else {
            ceiling = PictureRaster(image, limit: sharp ? max(settings.maxSide, 2400) : settings.maxSide)
        }
        let tuning = settings.tuning
        let baseline = Encoding(raster: ceiling, quality: Double(tuning.quality) / 100)
        if settings.privateSession, !standalone, !slowLink, !preserveDetail || locating,
           tuning.adaptiveJPEG, !tuning.halves, tuning.quality >= 75, context.crop == nil,
           let visualModel, glyphFloor(for:visualModel) != nil,
           let target = readingRaster(image,base:ceiling,context:context,locating:locating) {
            return Encoding(raster:target,quality:max(0.85,baseline.quality))
        }
        // A smaller JPEG must never free up space for an extra history frame.
        guard !sharp, !preserveDetail, !context.trip.checkingPosition, context.missedAt == nil,
              context.markup.isEmpty, context.historyFrames.isEmpty, context.returnView == nil,
              context.comparison.isEmpty, context.recalled == nil, tuning.quality >= 75
        else { return baseline }
        return adaptive(image,scene:context.scene,settings:settings,baseline:baseline,
                        visualModel:visualModel,slowLink:slowLink,crop:context.crop,
                        allowAdjustment:!context.verifyReceiptOnly && !context.trip.inspectionOnly && context.markReview == nil)
    }

    /// Only immutable image and transport settings belong in this hint.
    /// When the goal requires a crop, inspection or a denser raster, the
    /// packet builder will still require an exact encoding match.
    struct Profile:Sendable, Equatable {
        let settings:ModelSettings
        let standalone:Bool
        let visualModel:String?
        let slowLink:Bool

        func opening(_ frame:Snapshot, image:CGImage) -> Encoding {
            let base = Encoding(raster:.session(image,standalone:standalone),
                                quality:Double(settings.tuning.quality)/100)
            guard settings.tuning.quality >= 75 else { return base }
            return adaptive(image,scene:frame,settings:settings,baseline:base,
                            visualModel:visualModel,slowLink:slowLink,crop:nil,allowAdjustment:true)
        }
    }

    private static func adaptive(_ image:CGImage, scene:Snapshot, settings:ModelSettings,
                                 baseline:Encoding, visualModel:String?, slowLink:Bool,
                                 crop:Patch?, allowAdjustment:Bool) -> Encoding {
        let tuning = settings.tuning, ceiling = baseline.raster
        // These are local readability margins for the shipped presets. An
        // unfamiliar model keeps the complete budget, including custom APIs.
        let model = visualModel ?? settings.model
        let localFloor: Double? = settings.onDevice && model == "vl" ? 16 : nil
        guard let glyphFloor = glyphFloor(for: model) ?? localFloor else { return baseline }

        let points = scene.monitor.bounds.size
        // Both adaptive paths need a usable contrast plane. A smaller
        // sample cannot justify either rescaling or changing JPEG quality.
        guard points.width >= 1, points.height >= 1, points.width.isFinite, points.height.isFinite,
              let sample = scene.sample, sample.width >= 32, sample.height >= 32 else { return baseline }
        let xScale = Double(image.width) / points.width, yScale = Double(image.height) / points.height
        // A rotated or stale monitor description cannot support a point-size estimate.
        guard abs(xScale - yScale) <= 0.02 * max(xScale, yScale) else { return baseline }
        let boxesPerMillion = Double(scene.words.count) * 1_000_000 / (points.width * points.height)
        let automatic = tuning.adaptiveJPEG && !tuning.halves && crop == nil && allowAdjustment
            && (settings.privateSession || settings.supportsAdaptiveJPEG)
        guard boxesPerMillion < 55 || automatic else { return baseline }
        let projected = min(Double(ceiling.height) / Double(image.height),
                            Double(ceiling.width) / Double(image.width))
        // Never infer large text from a heading. Protect even one tiny control.
        var glyphPixels = 14 * min(xScale, yScale) * projected
        var coverage = 0.0
        for word in scene.words {
            guard word.area.valid, !word.requiresReview else { return baseline }
            glyphPixels = min(glyphPixels, word.area.h * Double(ceiling.height))
            coverage += word.area.w * word.area.h
        }
        // Without OCR only a constrained link may use the reserved margin.
        // An automatic quality boost can still protect an ineligible frame.
        let canResize = glyphPixels > glyphFloor + 1 && coverage < 0.14 && (slowLink || !scene.words.isEmpty)
        guard automatic || canResize else { return baseline }
        let fine = (glyphFloor + 2 - glyphPixels) / (glyphFloor / 2)
        let labels = max(coverage / 0.14, boxesPerMillion / 55)
        // Once the text evidence alone saturates the protection margin,
        // skip the luma scan entirely.
        let density = fine >= 1 || labels >= 1.75 ? labels : max(labels, edgePressure(sample))
        if automatic {
            // Protect the high-frequency edges that distinguish small type.
            // A constrained link limits the boost, never lowering the base
            // quality of a dense frame or one already reduced to its budget.
            let pressure = min(1, max(0, fine, density - 0.75))
            if pressure > 0 {
                let lift = Int(((slowLink ? 3.0 : 6.0) * pressure).rounded(.up))
                let adjusted = max(tuning.quality, min(94, tuning.quality + lift))
                return Encoding(raster: ceiling, quality: Double(adjusted) / 100)
            }
            // Use one lossy lever per frame. Only a native-size, verified
            // large-print frame may trade JPEG quality for intact geometry.
            if slowLink, !scene.words.isEmpty, ceiling.width == image.width, ceiling.height == image.height {
                let area = Double(ceiling.width) * Double(ceiling.height)
                let small = 640.0 * 360, hd = 1280.0 * 720
                let size = min(1, max(0, (area - small) / (hd - small)))
                let headroom = min(1, max(0, (glyphPixels - glyphFloor - 3) / 8))
                let sparse = min(1, max(0, (0.9 - density) / 0.7))
                let reserve = Double(min(10, tuning.quality - 75))
                let reduction = Int((reserve * size * headroom * sparse).rounded())
                if reduction > 0 {
                    return Encoding(raster: ceiling, quality: Double(tuning.quality - reduction) / 100)
                }
            }
        }
        guard canResize, density < 1 else { return baseline }
        let saving = (slowLink ? 0.20 : 0.11) * (1 - density)
        var keep = max(1 - saving, (glyphFloor + 1) / glyphPixels)
        // On a long strip, even a sparse heading can leave room for a
        // narrow tool panel. Keep 32 readable glyphs on the short axis.
        let short = Double(min(ceiling.width, ceiling.height))
        keep = max(keep, 32 * (glyphFloor + 1) / short)
        if scene.words.isEmpty { keep = max(keep, 0.94) }
        if let target = crop {
            guard target.valid else { return baseline }
            let width = target.w * Double(ceiling.width), height = target.h * Double(ceiling.height)
            // Keep the target identifiable on the sole positioning reference,
            // even when its full-resolution crop is also sent for reading.
            keep = max(keep, 64 / min(width, height), 144 / sqrt(width * height))
        }
        guard keep < 0.99 else { return baseline }
        let raster = PictureRaster(image, limit: Int(ceil(Double(ceiling.longSide) * keep)))
        return Encoding(raster: raster, quality: baseline.quality)
    }

    /// A dense floating menu can occupy very little of an ultrawide
    /// display. Measure both local and global contrast, using square-ish
    /// tiles and no more than 128² sites from the existing luminance plane.
    private static func edgePressure(_ luma: Luma) -> Double {
        let columns = min(8, max(1, luma.width / 48))
        let rows = min(8, max(1, luma.height / 48))
        let nx = min(128, luma.width - 1), ny = min(128, luma.height - 1)
        var hits = [Int](repeating: 0, count: columns * rows)
        var count = hits
        for row in 0..<ny {
            let y = 1 + (2 * row + 1) * (luma.height - 1) / (2 * ny)
            let base = row * rows / ny * columns
            for column in 0..<nx {
                let x = 1 + (2 * column + 1) * (luma.width - 1) / (2 * nx)
                let tile = base + column * columns / nx
                let i = y * luma.width + x, value = Int(luma.pixels[i])
                count[tile] += 1
                if abs(value - Int(luma.pixels[i - 1])) > 20 ||
                    abs(value - Int(luma.pixels[i - luma.width])) > 20 { hits[tile] += 1 }
            }
        }
        let global = Double(hits.reduce(0, +)) / Double(nx * ny)
        let local = hits.indices.reduce(0.0) { max($0, Double(hits[$1]) / Double(count[$1])) }
        return max(global / 0.12, local / 0.38)
    }
}
