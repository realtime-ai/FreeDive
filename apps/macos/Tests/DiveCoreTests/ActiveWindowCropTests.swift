import Testing
@testable import DiveCore

struct ActiveWindowCropTests {
    private let display = CropBox(x: 0, y: 0, width: 2056, height: 1329)

    @Test func cropsNonFullscreenWindowWithMarginClampedToDisplay() {
        // WeCom-sized window in the middle of a 2056x1329 Retina display (~27% area)
        let wecom = CropBox(x: 120, y: 80, width: 1000, height: 740)
        let crop = ActiveWindowCrop.compute(display: display, window: wecom)
        #expect(crop == CropBox(x: 96, y: 56, width: 1048, height: 788))

        // Window flush against top-left corner: margin clamps cleanly to display bounds (0, 0)
        let corner = CropBox(x: 0, y: 0, width: 900, height: 700)
        let cornerCrop = ActiveWindowCrop.compute(display: display, window: corner)
        #expect(cornerCrop == CropBox(x: 0, y: 0, width: 924, height: 724))
    }

    @Test func skipsFullscreenTinyPopupAndOtherDisplayWindows() {
        // Nearly fullscreen Chrome window (>82% area) -> keep full display
        let maximized = CropBox(x: 0, y: 37, width: 2056, height: 1292)
        #expect(ActiveWindowCrop.compute(display: display, window: maximized) == nil)

        // Tiny dropdown / tooltip (<320x240) -> do not crop down to a tiny box
        let tooltip = CropBox(x: 200, y: 150, width: 260, height: 180)
        #expect(ActiveWindowCrop.compute(display: display, window: tooltip) == nil)

        // Window on a second monitor stacked above Display 1 (negative Y)
        let externalDisplayWindow = CropBox(x: 100, y: -1200, width: 1200, height: 800)
        #expect(ActiveWindowCrop.compute(display: display, window: externalDisplayWindow) == nil)
    }

    @Test func supportsNegativeOriginExternalDisplay() {
        let externalDisplay = CropBox(x: -156, y: -1440, width: 2560, height: 1440)
        let win = CropBox(x: 100, y: -1200, width: 1100, height: 760)
        let crop = ActiveWindowCrop.compute(display: externalDisplay, window: win)
        #expect(crop == CropBox(x: 76, y: -1224, width: 1148, height: 808))
    }

    @Test func cropsCompactUtilityWindowLikeCalculator() {
        // macOS Basic Calculator (~232x322) should be cropped for crisp digits & sensitive change detection.
        let calculator = CropBox(x: 400, y: 200, width: 232, height: 322)
        let crop = ActiveWindowCrop.compute(display: display, window: calculator)
        #expect(crop == CropBox(x: 376, y: 176, width: 280, height: 370))
    }
}
