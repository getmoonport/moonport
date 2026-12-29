import AppKit
import Testing
@testable import Moonport

extension SerialTests {
    @MainActor
    @Test func historyPinnedSurfaceFrame() throws {
        let aqua = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        let black = CGColor(gray: 0, alpha: 1)
        let white = CGColor(gray: 1, alpha: 1)
        let palette = HistoryHoverArt.ResolvedPalette(accent: black, overlay: white, ink: black,
                                                       muted: black, rimMid: white, lineStrong: black)
        let changedPalette = HistoryHoverArt.ResolvedPalette(accent: black, overlay: white, ink: black,
                                                              muted: black, rimMid: white, lineStrong: white)
        func key(appearance: NSAppearance? = nil, palette requestedPalette: HistoryHoverArt.ResolvedPalette? = nil,
                 shadows: [CGColor]? = nil, width: CGFloat = 168, scale: CGFloat = 2)
            -> HistoryTooltipSurfaceFrame.Key {
            .init(appearance: appearance ?? aqua, palette: requestedPalette ?? palette, shadows: shadows ?? [black, white],
                  width: width, height: 62, pad: 72, scale: scale)
        }
        func image(gray: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                 space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            return try #require(context.makeImage())
        }
        let original = try image(gray: 0)
        let different = try image(gray: 1)
        var renderCount = 0
        let frame = HistoryTooltipSurfaceFrame()
        var donor: HistoryTooltipSurfaceFrame.Owner? = .init()
        let borrower = HistoryTooltipSurfaceFrame.Owner()
        let third = HistoryTooltipSurfaceFrame.Owner()
        let unchanged = key()

        func request(_ key: HistoryTooltipSurfaceFrame.Key, owner: HistoryTooltipSurfaceFrame.Owner,
                     in frame: HistoryTooltipSurfaceFrame, drawing image: CGImage?) -> CGImage? {
            frame.image(for: key, owner: owner) {
                renderCount += 1
                return image
            }
        }

        do {
            let source = try #require(donor)
            #expect(request(unchanged, owner: source, in: frame, drawing: original) === original)
        }
        let borrowed = try #require(request(key(), owner: borrower, in: frame, drawing: different))
        #expect(borrowed === original)
        #expect(request(key(), owner: third, in: frame, drawing: different) === original)
        #expect(renderCount == 1)

        let otherFrame = HistoryTooltipSurfaceFrame()
        let otherOwner = HistoryTooltipSurfaceFrame.Owner()
        #expect(request(unchanged, owner: otherOwner, in: otherFrame, drawing: different) === different)
        let widthChange = key(width: 167)
        let scaleChange = key(scale: 1)
        let variants = [key(appearance: dark), widthChange, scaleChange,
                        key(palette: changedPalette), key(shadows: [white, black])]
        for variant in variants {
            let owner = HistoryTooltipSurfaceFrame.Owner()
            #expect(request(variant, owner: owner, in: frame, drawing: different) === different)
        }
        #expect(renderCount == 2 + variants.count)

        #expect(frame.isCurrent(unchanged, owner: borrower, image: borrowed))
        #expect(!otherFrame.isCurrent(unchanged, owner: borrower, image: borrowed))
        donor = nil
        #expect(!frame.isCurrent(unchanged, owner: borrower, image: borrowed))
        let replacementOwner = HistoryTooltipSurfaceFrame.Owner()
        let fresh = try #require(request(unchanged, owner: replacementOwner, in: frame, drawing: different))
        #expect(fresh === different)
        #expect(borrowed === original)
        #expect(request(widthChange, owner: replacementOwner, in: frame, drawing: original) === original)
        let oldKeyOwner = HistoryTooltipSurfaceFrame.Owner()
        #expect(request(unchanged, owner: oldKeyOwner, in: frame, drawing: original) === original)
        #expect(renderCount == 5 + variants.count)
        #expect(!frame.isCurrent(unchanged, owner: borrower, image: borrowed))

        #expect(request(scaleChange, owner: replacementOwner, in: frame, drawing: nil) == nil)
        let afterFailure = HistoryTooltipSurfaceFrame.Owner()
        #expect(request(widthChange, owner: afterFailure, in: frame, drawing: different) === different)
        #expect(request(scaleChange, owner: afterFailure, in: frame, drawing: different) === different)
        #expect(renderCount == 8 + variants.count)

        frame.finish()
        let afterFinish = HistoryTooltipSurfaceFrame.Owner()
        #expect(request(unchanged, owner: afterFinish, in: frame, drawing: different) == nil)
        #expect(request(scaleChange, owner: afterFinish, in: frame, drawing: different) == nil)
        #expect(renderCount == 8 + variants.count)
        let newFrame = HistoryTooltipSurfaceFrame()
        #expect(request(unchanged, owner: afterFinish, in: newFrame, drawing: different) === different)
        #expect(renderCount == 9 + variants.count)
    }
}
