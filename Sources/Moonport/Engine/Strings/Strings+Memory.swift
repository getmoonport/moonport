// Engine/Strings/Strings+Memory.swift
// Memory page and Memory card: the `MemoryStrings` protocol, then the English table (`StringsEN`, the reference),
// then the Russian table (`StringsRU`, the translation). A new key goes into all three.
import Foundation

protocol MemoryStrings {
    // MARK: Memory page (REDESIGN-MEMORY)
    func memUsageCaption(_ total: String) -> String
    var memCompTitle: String { get }
    func memCompCaption(_ total: String) -> String
    var memProcsTitle: String { get }
    func memProcsTop(_ n: Int) -> String
    var memUsed: String { get }
    func memHeroNote(_ total: String, _ pct: String) -> String
    var memPurgeable: String { get }
    var memSwap: String { get }
    func memSwapOf(_ pct: String, _ total: String) -> String
    var memFileCache: String { get }
    var memOtherShort: String { get }
    var memTagLow: String { get }
    var memTagMedium: String { get }
    var memTagHigh: String { get }
    var memTagUnknown: String { get }
    var memTagReadFailed: String { get }
    func memUpdatesEvery(_ seconds: Int) -> String
    var memFailTimedOut: String { get }
    var memFailNoReading: String { get }

    // MARK: Memory card
    var memoryLegendActive: String { get }
    var memoryLegendWired: String { get }
    var memoryLegendOther: String { get }
    var memoryLegendInactive: String { get }
    var memoryLegendSpeculative: String { get }
    var memoryLegendFree: String { get }

    // MARK: Memory page v34 (MEMORY-PAGE-DESIGN)
    var memOverviewTitle: String { get }
    var memPressureTitle: String { get }
    var memPressureLow: String { get }
    var memPressureMedium: String { get }
    var memPressureHigh: String { get }
    var memPressureUnknown: String { get }
    var memPressureNoteLow: String { get }
    var memPressureNoteMedium: String { get }
    var memPressureNoteHigh: String { get }
    var memPressureNoteUnknown: String { get }
    func memPressureA11y(_ word: String) -> String
    func memUsedA11y(_ pct: String) -> String
    var memGraphModeA11y: String { get }
    var memGraphRing: String { get }
    var memGraphSpectrum: String { get }
    var memRingOrder: String { get }
    var memSpectrumCaption: String { get }
    var memTotalMemory: String { get }
    var memInspectDefault: String { get }
    func memTypesCount(_ total: String) -> String
    var memExploreHint: String { get }
    var memPinned: String { get }
    func memPartA11y(_ label: String, _ value: String, _ pct: String) -> String
    func memSelectedA11y(_ label: String, _ value: String, _ pct: String, _ note: String) -> String
    var memSelectionCleared: String { get }
    var memPinHintA11y: String { get }
    var memCompInvalid: String { get }
    var memCategoryNoteActive: String { get }
    var memCategoryNoteWired: String { get }
    var memCategoryNoteOther: String { get }
    var memCategoryNoteInactive: String { get }
    var memCategoryNoteSpeculative: String { get }
    var memCategoryNoteFree: String { get }
    var memAuxTitle: String { get }
    func memAuxScale(_ ram: String, _ swap: String) -> String
    func memAuxScaleRAMOnly(_ ram: String) -> String
    var memAuxNote: String { get }
    func memAuxRailA11y(_ label: String, _ value: String, _ base: String) -> String
    var memRankColProcess: String { get }
    var memRankColScale: String { get }
    var memRankColCPU: String { get }
    var memRankColMemory: String { get }
    func memRankCPUA11y(_ cpu: String) -> String
    func memRankRowA11y(_ rank: Int, _ name: String, _ mem: String, _ cpu: String) -> String
    var memRankEmpty: String { get }
}

extension StringsEN: MemoryStrings {
    // MARK: Memory page (REDESIGN-MEMORY)
    // REDESIGN-MEMORY
    func memUsageCaption(_ total: String) -> String { "\(total) total · live snapshot" }
    var memCompTitle: String { "Memory composition" }
    func memCompCaption(_ total: String) -> String { "\(total) · by page type" }
    var memProcsTitle: String { "Processes by memory" }
    func memProcsTop(_ n: Int) -> String { "top \(n)" }
    var memUsed: String { "Used" }
    func memHeroNote(_ total: String, _ pct: String) -> String { "of \(total) · \(pct)" }
    var memPurgeable: String { "Purgeable" }
    var memSwap: String { "Swap" }
    func memSwapOf(_ pct: String, _ total: String) -> String { "\(pct) of \(total)" }
    var memFileCache: String { "File cache" }
    var memOtherShort: String { "Other" }
    var memTagLow: String { "Pressure: low" }
    var memTagMedium: String { "Pressure: medium" }
    var memTagHigh: String { "Pressure: high" }
    var memTagUnknown: String { "Pressure: unknown" }
    var memTagReadFailed: String { "Read failed" }
    func memUpdatesEvery(_ seconds: Int) -> String { "updates every \(seconds) s" }
    var memFailTimedOut: String { "Couldn’t read memory statistics: no response within 5 s." }
    var memFailNoReading: String { "Couldn’t read memory statistics: the system returned no data." }

    // MARK: Memory card
    var memoryLegendActive: String { "Active" }
    var memoryLegendWired: String { "Wired (kernel)" }
    var memoryLegendOther: String { "Other (incl. compressed)" }
    var memoryLegendInactive: String { "Inactive" }
    var memoryLegendSpeculative: String { "Speculative" }
    var memoryLegendFree: String { "Free" }

    // MARK: Memory page v34 (MEMORY-PAGE-DESIGN)
    var memOverviewTitle: String { "Memory overview" }
    var memPressureTitle: String { "Memory pressure" }
    var memPressureLow: String { "Low" }
    var memPressureMedium: String { "Medium" }
    var memPressureHigh: String { "High" }
    var memPressureUnknown: String { "Unknown" }
    var memPressureNoteLow: String { "macOS reports normal pressure." }
    var memPressureNoteMedium: String { "macOS reports elevated pressure." }
    var memPressureNoteHigh: String { "macOS reports critical pressure." }
    var memPressureNoteUnknown: String { "Pressure reading unavailable." }
    func memPressureA11y(_ word: String) -> String { "Memory pressure: \(word)" }
    func memUsedA11y(_ pct: String) -> String { "Used \(pct)" }
    var memGraphModeA11y: String { "Graph mode" }
    var memGraphRing: String { "Ring" }
    var memGraphSpectrum: String { "Spectrum" }
    var memRingOrder: String { "clockwise from 12 o’clock" }
    var memSpectrumCaption: String { "Share of total physical memory" }
    var memTotalMemory: String { "Total memory" }
    var memInspectDefault: String { "Physical memory composition" }
    func memTypesCount(_ total: String) -> String { "6 page types · \(total)" }
    var memExploreHint: String { "Point to a region for details. Click to pin the selection." }
    var memPinned: String { "Pinned" }
    func memPartA11y(_ label: String, _ value: String, _ pct: String) -> String { "\(label), \(value), \(pct)" }
    func memSelectedA11y(_ label: String, _ value: String, _ pct: String, _ note: String) -> String { "Selected: \(label), \(value), \(pct). \(note)" }
    var memSelectionCleared: String { "Selection cleared" }
    var memPinHintA11y: String { "Pins or unpins this memory type." }
    var memCompInvalid: String { "Memory categories do not reconcile with physical memory. Chart unavailable." }
    var memCategoryNoteActive: String { "Memory currently or recently used by apps." }
    var memCategoryNoteWired: String { "Held by macOS kernel and drivers. It cannot be swapped out." }
    var memCategoryNoteOther: String { "Mostly compressed memory. It also includes other residual memory." }
    var memCategoryNoteInactive: String { "Not recently used and can be reclaimed when needed." }
    var memCategoryNoteSpeculative: String { "Read ahead from disk. Reclaimed first." }
    var memCategoryNoteFree: String { "Completely unused memory. A small value here is normal." }
    var memAuxTitle: String { "Additional readings" }
    func memAuxScale(_ ram: String, _ swap: String) -> String { "Scales: \(ram) RAM. Swap: \(swap) currently allocated." }
    func memAuxScaleRAMOnly(_ ram: String) -> String { "Scale: \(ram) RAM." }
    var memAuxNote: String { "Supplementary readings can overlap memory composition and must not be added together." }
    func memAuxRailA11y(_ label: String, _ value: String, _ base: String) -> String { "\(label): \(value) / \(base)" }
    var memRankColProcess: String { "Process" }
    var memRankColScale: String { "Relative to leader" }
    var memRankColCPU: String { "CPU" }
    var memRankColMemory: String { "Memory" }
    func memRankCPUA11y(_ cpu: String) -> String { "CPU: \(cpu)" }
    func memRankRowA11y(_ rank: Int, _ name: String, _ mem: String, _ cpu: String) -> String { "Rank \(rank), \(name), \(mem), CPU \(cpu)" }
    var memRankEmpty: String { "No process readings available." }
}

extension StringsRU: MemoryStrings {
    // MARK: Memory page (REDESIGN-MEMORY)
    // REDESIGN-MEMORY
    func memUsageCaption(_ total: String) -> String { "всего \(total) · живой срез" }
    var memCompTitle: String { "Состав памяти" }
    func memCompCaption(_ total: String) -> String { "\(total) · по типам страниц" }
    var memProcsTitle: String { "Процессы по памяти" }
    func memProcsTop(_ n: Int) -> String { "топ-\(n)" }
    var memUsed: String { "Использовано" }
    func memHeroNote(_ total: String, _ pct: String) -> String { "из \(total) · \(pct)" }
    var memPurgeable: String { "Очищаемая" }
    var memSwap: String { "Своп" }
    func memSwapOf(_ pct: String, _ total: String) -> String { "\(pct) из \(total)" }
    var memFileCache: String { "Файловый кэш" }
    var memOtherShort: String { "Прочее" }
    var memTagLow: String { "Давление: низкое" }
    var memTagMedium: String { "Давление: среднее" }
    var memTagHigh: String { "Давление: высокое" }
    var memTagUnknown: String { "Давление: неизвестно" }
    var memTagReadFailed: String { "Ошибка чтения" }
    func memUpdatesEvery(_ seconds: Int) -> String { "обновляется каждые \(seconds) с" }
    var memFailTimedOut: String { "Не удалось прочитать статистику памяти: нет ответа за 5 с." }
    var memFailNoReading: String { "Не удалось прочитать статистику памяти: система не вернула данных." }

    // MARK: Memory card
    var memoryLegendActive: String { "Активная" }
    var memoryLegendWired: String { "Связанная (ядро)" }
    var memoryLegendOther: String { "Прочее (вкл. сжатую)" }
    var memoryLegendInactive: String { "Неактивная" }
    var memoryLegendSpeculative: String { "Спекулятивная" }
    var memoryLegendFree: String { "Свободно" }

    // MARK: Memory page v34 (MEMORY-PAGE-DESIGN)
    var memOverviewTitle: String { "Обзор памяти" }
    var memPressureTitle: String { "Давление на память" }
    var memPressureLow: String { "Низкое" }
    var memPressureMedium: String { "Среднее" }
    var memPressureHigh: String { "Высокое" }
    var memPressureUnknown: String { "Неизвестно" }
    var memPressureNoteLow: String { "macOS сообщает нормальное давление." }
    var memPressureNoteMedium: String { "macOS сообщает повышенное давление." }
    var memPressureNoteHigh: String { "macOS сообщает критическое давление." }
    var memPressureNoteUnknown: String { "Показание давления недоступно." }
    func memPressureA11y(_ word: String) -> String { "Давление на память: \(word)" }
    func memUsedA11y(_ pct: String) -> String { "Использовано \(pct)" }
    var memGraphModeA11y: String { "Вид графика" }
    var memGraphRing: String { "Кольцо" }
    var memGraphSpectrum: String { "Спектр" }
    var memRingOrder: String { "по часовой стрелке от 12 ч" }
    var memSpectrumCaption: String { "Доля от всей физической памяти" }
    var memTotalMemory: String { "Всего памяти" }
    var memInspectDefault: String { "Структура физической памяти" }
    func memTypesCount(_ total: String) -> String { "6 типов страниц · \(total)" }
    var memExploreHint: String { "Наведите на область, чтобы узнать больше. Нажмите, чтобы закрепить выбор." }
    var memPinned: String { "Закреплено" }
    func memPartA11y(_ label: String, _ value: String, _ pct: String) -> String { "\(label), \(value), \(pct)" }
    func memSelectedA11y(_ label: String, _ value: String, _ pct: String, _ note: String) -> String { "Выбрано: \(label), \(value), \(pct). \(note)" }
    var memSelectionCleared: String { "Выбор сброшен" }
    var memPinHintA11y: String { "Закрепляет или открепляет этот тип памяти." }
    var memCompInvalid: String { "Состав памяти не сходится с физическим объёмом. Диаграмма недоступна." }
    var memCategoryNoteActive: String { "Память, которую программы используют сейчас или недавно использовали." }
    var memCategoryNoteWired: String { "Занята ядром macOS и драйверами. Не выгружается в swap." }
    var memCategoryNoteOther: String { "В основном сжатая память. Включает и прочий остаток." }
    var memCategoryNoteInactive: String { "Давно не использовалась и может быть освобождена при нехватке." }
    var memCategoryNoteSpeculative: String { "Прочитано с диска впрок. Освобождается в первую очередь." }
    var memCategoryNoteFree: String { "Совсем не занятая память. Малое значение само по себе — норма." }
    var memAuxTitle: String { "Дополнительные показатели" }
    func memAuxScale(_ ram: String, _ swap: String) -> String { "Шкалы от \(ram) RAM. Своп — от \(swap) выделенного объёма." }
    func memAuxScaleRAMOnly(_ ram: String) -> String { "Шкала от \(ram) RAM." }
    var memAuxNote: String { "Дополнительные показатели могут пересекаться с составом памяти и не суммируются." }
    func memAuxRailA11y(_ label: String, _ value: String, _ base: String) -> String { "\(label): \(value) / \(base)" }
    var memRankColProcess: String { "Процесс" }
    var memRankColScale: String { "Относительно лидера" }
    var memRankColCPU: String { "CPU" }
    var memRankColMemory: String { "Память" }
    func memRankCPUA11y(_ cpu: String) -> String { "CPU: \(cpu)" }
    func memRankRowA11y(_ rank: Int, _ name: String, _ mem: String, _ cpu: String) -> String { "Место \(rank), \(name), \(mem), CPU \(cpu)" }
    var memRankEmpty: String { "Нет данных о процессах." }
}
