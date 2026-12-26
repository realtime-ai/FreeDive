import Foundation
import Testing
@testable import DiveCore

struct DisplayLayoutTests {
    @Test func normalizesVerticalAndHorizontalMultiDisplayLabels() {
        let primary = DisplayInfo(id: 1, index: 0, isPrimary: true, frame: CropBox(x: 0, y: 0, width: 2056, height: 1329))
        let topExternal = DisplayInfo(id: 2, index: 0, isPrimary: false, frame: CropBox(x: -156, y: -1440, width: 2560, height: 1440), topWindows: ["企业微信「企业微信」"])
        let rightExternal = DisplayInfo(id: 3, index: 0, isPrimary: false, frame: CropBox(x: 2056, y: 0, width: 1920, height: 1080))

        let normalized = DisplayLayout.normalize([rightExternal, topExternal, primary])
        #expect(normalized.count == 3)
        #expect(normalized[0].id == 1)
        #expect(normalized[0].index == 1)
        #expect(normalized[0].spatialLabel == "主屏")
        #expect(normalized.first(where: { $0.id == 2 })?.spatialLabel == "上屏")
        #expect(normalized.first(where: { $0.id == 3 })?.spatialLabel == "右屏")
    }

    @Test func picksDisplayWithLargestWindowOverlap() {
        let displays = DisplayLayout.normalize([
            DisplayInfo(id: 1, index: 0, isPrimary: true, frame: CropBox(x: 0, y: 0, width: 2056, height: 1329)),
            DisplayInfo(id: 2, index: 0, isPrimary: false, frame: CropBox(x: -156, y: -1440, width: 2560, height: 1440))
        ])
        // Window mostly on upper external display (700pt height above y=0, 100pt spilling onto primary)
        let straddling = CropBox(x: 200, y: -700, width: 1000, height: 800)
        #expect(DisplayLayout.displayContaining(window: straddling, in: displays)?.id == 2)

        // Window on primary display
        let onPrimary = CropBox(x: 100, y: 120, width: 1200, height: 800)
        #expect(DisplayLayout.displayContaining(window: onPrimary, in: displays)?.id == 1)
    }

    @Test func convertsQuartzAndAppKitCoordinatesBidirectionally() {
        let primaryHeight = 1329.0
        // Upper display in Quartz: y = -1440, height = 1440 (maxY = 0)
        let upperQuartz = CropBox(x: -156, y: -1440, width: 2560, height: 1440)
        let upperAppKit = DisplayLayout.quartzToAppKit(rect: upperQuartz, primaryHeight: primaryHeight)
        #expect(upperAppKit == CropBox(x: -156, y: 1329, width: 2560, height: 1440))
        #expect(DisplayLayout.appKitToQuartz(rect: upperAppKit, primaryHeight: primaryHeight) == upperQuartz)

        // Window inside primary display
        let winQuartz = CropBox(x: 100, y: 200, width: 800, height: 600)
        let winAppKit = DisplayLayout.quartzToAppKit(rect: winQuartz, primaryHeight: primaryHeight)
        #expect(winAppKit == CropBox(x: 100, y: 529, width: 800, height: 600))
        #expect(DisplayLayout.appKitToQuartz(rect: winAppKit, primaryHeight: primaryHeight) == winQuartz)
    }

    @Test func formatsInventoryOnlyWhenMultipleDisplaysExistAndParsesSwitchDisplay() throws {
        let single = DisplayLayout.normalize([
            DisplayInfo(id: 1, index: 0, isPrimary: true, frame: CropBox(x: 0, y: 0, width: 2056, height: 1329))
        ])
        #expect(DisplayLayout.formatInventory(displays: single, currentDisplayID: 1).isEmpty)

        let dual = DisplayLayout.normalize([
            DisplayInfo(id: 1, index: 0, isPrimary: true, frame: CropBox(x: 0, y: 0, width: 2056, height: 1329), topWindows: ["Google Chrome「Home / X」"]),
            DisplayInfo(id: 2, index: 0, isPrimary: false, frame: CropBox(x: -156, y: -1440, width: 2560, height: 1440), topWindows: ["企业微信「企业微信」"])
        ])
        let inv = DisplayLayout.formatInventory(displays: dual, currentDisplayID: 1)
        #expect(inv.contains("屏幕 1"))
        #expect(inv.contains("屏幕 2"))
        #expect(inv.contains("上屏"))
        #expect(inv.contains("企业微信"))

        #expect(StreamedPlanner.parseLine("switch_display 2") == .action(.switchDisplay(index: 2), endsStep: true))
        #expect(StreamedPlanner.parseLine("switch_display #1") == .action(.switchDisplay(index: 1), endsStep: true))
        #expect(StreamedPlanner.parseLine("switch_display 0") == nil)
    }
}
