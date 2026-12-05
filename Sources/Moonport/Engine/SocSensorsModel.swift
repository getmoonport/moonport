// Engine/SocSensorsModel.swift
// TEMP-SENSORS-DETAIL: what the Sensors card draws, from `SensorsState` rows. Pure (strings via L), tested by
// SocSensorsModelTests. SENSORS-CARD-DESIGN: the display model is cells in two rows (chip: P, E, GPU / other parts);
// the D-numbers below refer to that spec.

import Foundation

enum SocSensorsModel {
    static let chipKinds: Set<SensorKind> = Set(chipOrder)

    /// Chip-row order, P before E as in the CPU cores card (user 2026-12-06). A later core kind is added here, first.
    static let chipOrder: [SensorKind] = [.pCores, .eCores, .gpu]
    /// The chip row never has fewer columns, so a missing chip sensor leaves an empty slot instead of wider cells.
    static let minChipColumns = 3
    /// The other-parts row always has four columns: Battery, Wi-Fi and Bluetooth, SSD, Charger.
    static let otherColumns = 4

    struct Cell: Equatable {
        var kind: SensorKind
        var name: String
        var celsius: Int?
        /// "58" with a value; `L.socSensorIdle` for a GPU without one; "—" otherwise.
        var figure: String
        /// Hover text when there is no value; nil with a value.
        var noValueHelp: String?
        /// VoiceOver: "Performance cores, 58 °C", "GPU, Idle", "SSD, —".
        var accessibilityText: String
        var hasValue: Bool { celsius != nil }
    }

    struct CardRows: Equatable {
        var chip: [Cell]
        var other: [Cell]
        var chipColumns: Int { max(SocSensorsModel.minChipColumns, chip.count) }
    }

    /// Chip cells in `chipOrder`, other cells in `SensorKind` case order; either may be empty.
    @MainActor static func cardRows(_ readings: [SensorReading]) -> CardRows {
        let chip = chipOrder.compactMap { kind in readings.first { $0.kind == kind } }.map(cell)
        let other = readings.filter { !chipKinds.contains($0.kind) }.sorted { $0.kind.rawValue < $1.kind.rawValue }.map(cell)
        return CardRows(chip: chip, other: other)
    }

    @MainActor static func cell(_ r: SensorReading) -> Cell {
        let n = name(r.kind)
        if let c = r.celsius {
            return Cell(kind: r.kind, name: n, celsius: c, figure: "\(c)", noValueHelp: nil, accessibilityText: "\(n), \(c) °C")
        }
        let word = r.kind == .gpu ? L.socSensorIdle : "—"
        let help = r.kind == .gpu ? L.socSensorIdleHelp : L.socSensorNoReading
        return Cell(kind: r.kind, name: n, celsius: nil, figure: word, noValueHelp: help, accessibilityText: "\(n), \(word)")
    }

    /// Bar length on the shared axis: celsius / scaleMax, clamped to 0...1, linear; nil without a value.
    static func fraction(_ celsius: Int?, scaleMax: Double) -> Double? {
        guard let celsius, scaleMax > 0 else { return nil }
        return min(1, max(0, Double(celsius) / scaleMax))
    }

    /// The CPU cores card's hue index for a core kind (`SocCoresCardModel.hue(forName:)`, by the macOS type name); nil for
    /// GPU and the other parts, which have their own colours.
    static func coreHueIndex(_ kind: SensorKind) -> Int? {
        switch kind {
        case .pCores: return SocCoresCardModel.hue(forName: "Performance")
        case .eCores: return SocCoresCardModel.hue(forName: "Efficiency")
        default: return nil
        }
    }

    @MainActor static func name(_ kind: SensorKind) -> String {
        switch kind {
        case .eCores: return L.socSensorECores
        case .pCores: return L.socSensorPCores
        case .gpu: return L.commonGPU
        case .battery: return L.commonBattery
        case .wireless: return L.socSensorWireless
        case .ssd: return L.socSensorSSD
        case .charger: return L.socSensorCharger
        }
    }
}
