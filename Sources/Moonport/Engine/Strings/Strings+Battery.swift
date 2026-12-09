// Engine/Strings/Strings+Battery.swift
// Battery page: the `BatteryStrings` protocol, then the English table (`StringsEN`, the reference),
// then the Russian table (`StringsRU`, the translation). A new key goes into all three.
import Foundation

protocol BatteryStrings {
    // MARK: Battery page (REDESIGN-BATTERY; strings.json › Battery + 06-battery.md)
    var batteryLoadingText: String { get }
    func batteryMinutes(_ m: Int) -> String
    func batteryHoursMinutes(_ h: Int, _ m: Int) -> String
    var batterySectionNow: String { get }
    var batteryLabelPower: String { get }
    func batteryWatts(_ v: String) -> String
    var batteryLabelCurrent: String { get }
    var batteryLabelVoltage: String { get }
    func batteryVolts(_ v: String) -> String
    var batteryLabelTemperature: String { get }
    func batteryCelsius(_ v: String) -> String
    var batteryCapMax: String { get }
    func batteryMAh(_ n: Int) -> String
    var batteryCapCondition: String { get }
    func batteryAdapterUsbC(_ watts: Int) -> String
    func batteryLifetimeTempValue(_ min: Int, _ avg: String, _ max: Int) -> String
    func batteryLifetimeVoltageRange(_ min: String, _ max: String) -> String
    var batteryDetailSerial: String { get }
    var batteryDetailMfgDate: String { get }
    func batSub(_ cycles: Int?) -> String
    var batTagReadFailed: String { get }
    func batNowCaption(_ time: String) -> String
    var batBatterySettings: String { get }
    var batBatterySettingsA11y: String { get }
    func batHours(_ s: String) -> String
    func batCode(_ code: String) -> String
    func batHistoryDelta(_ signedPct: String, months: Int) -> String
    var batHistoryNotEnough: String { get }
    var batHistoryFootA11y: String { get }
    // MARK: Battery page redesign (BATTERY-PAGE-DESIGN)
    var batInternal: String { get }
    var batHealthUnknown: String { get }
    var batGoToCapacity: String { get }
    func batLastReading(_ t: String) -> String
    var batRefreshFailed: String { get }
    var batRetrying: String { get }
    var batReadFailed: String { get }
    var batNoReadingYet: String { get }
    var batChargeLevel: String { get }
    var batUntilFull: String { get }
    var batRemainingTime: String { get }
    var batTimeEstimate: String { get }
    var batUnavailableEstimate: String { get }
    var batBatteryPower: String { get }
    var batPowerInto: String { get }
    var batPowerOut: String { get }
    var batPowerIdle: String { get }
    var batPowerUnknown: String { get }
    var batAdapterLamp: String { get }
    var batChargeLamp: String { get }
    var batAdapterOn: String { get }
    var batAdapterOff: String { get }
    var batPackActive: String { get }
    var batPackInactive: String { get }
    var batPackComplete: String { get }
    var batAdapterPanel: String { get }
    var batPDProfiles: String { get }
    var batPDSelected: String { get }
    func batAmps(_ v: String) -> String
    func batCell(_ n: Int) -> String
    var batNoCells: String { get }
    var batUsbPD: String { get }
    var batLowPowerMode: String { get }
    var batModeOn: String { get }
    var batModeOff: String { get }
    var batCapacityTitle: String { get }
    var batHealth: String { get }
    var batReducedCapacity: String { get }
    var batSourceMacOS: String { get }
    var batSourceController: String { get }
    var batCycles: String { get }
    func batCyclesOf(_ n: String) -> String
    var batCurrentMaximum: String { get }
    var batScaleDesign: String { get }
    var batChargeNow: String { get }
    func batChargeAt(_ t: String) -> String
    var batChargeSaved: String { get }
    var batConditionUnknown: String { get }
    var batMacOSPrefix: String { get }
    func batScaleA11y(_ m: String, _ d: String, _ c: String) -> String
    var batUseTitle: String { get }
    var batCapacityHistory: String { get }
    var batMonthlyAverages: String { get }
    var batOpenHistory: String { get }
    var batTrendKeyboard: String { get }
    var batPP: String { get }
    func batOverMonths(_ n: Int) -> String
    var batTechnicalDetails: String { get }
    var batExpanded: String { get }
    var batCollapsed: String { get }
    var batControllerCurrent: String { get }
    var batLifetimeReadings: String { get }
    var batBatteryController: String { get }
    var batRecordedTemp: String { get }
    var batLifeMin: String { get }
    var batLifeAvg: String { get }
    var batLifeMax: String { get }
    var batPeakCurrent: String { get }
    var batLifeCharge: String { get }
    var batLifeDischarge: String { get }
    var batRecordedVoltage: String { get }
    var batOperatingHours: String { get }
    var batEstimateWord: String { get }
    var batPassport: String { get }
    var batManufacturer: String { get }
    var batCopyError: String { get }
    var privilegedTimedOut: String { get }   // REDESIGN-SECURITY step 2
    var secGatekeeperError: String { get }
    var secRestartRequired: String { get }   // REDESIGN-SECURITY (step 1 minimum; the rest of the table lands in step 3)
}

extension StringsEN: BatteryStrings {
    // MARK: Battery page (REDESIGN-BATTERY; strings.json › Battery + 06-battery.md)
    var batteryLoadingText: String { "Reading battery data…" }
    func batteryMinutes(_ m: Int) -> String { "\(m) min" }
    func batteryHoursMinutes(_ h: Int, _ m: Int) -> String { "\(h) h \(m) min" }
    var batterySectionNow: String { "Now" }
    var batteryLabelPower: String { "Power" }
    func batteryWatts(_ v: String) -> String { "\(v) W" }
    var batteryLabelCurrent: String { "Current" }
    var batteryLabelVoltage: String { "Voltage" }
    func batteryVolts(_ v: String) -> String { "\(v) V" }
    var batteryLabelTemperature: String { "Temperature" }
    func batteryCelsius(_ v: String) -> String { "\(v) °C" }
    var batteryCapMax: String { "Maximum" }
    func batteryMAh(_ n: Int) -> String { "\(n) mAh" }
    var batteryCapCondition: String { "Condition" }
    func batteryAdapterUsbC(_ watts: Int) -> String { "USB-C · \(watts) W" }
    func batteryLifetimeTempValue(_ min: Int, _ avg: String, _ max: Int) -> String { "\(min) / \(avg) / \(max) °C" }
    func batteryLifetimeVoltageRange(_ min: String, _ max: String) -> String { "\(min)–\(max) V" }
    var batteryDetailSerial: String { "Serial number" }
    var batteryDetailMfgDate: String { "Manufacture date" }
    func batSub(_ cycles: Int?) -> String { cycles.map { "internal · \(fmtGrouped($0, language: .en)) " + ($0 == 1 ? "cycle" : "cycles") } ?? "internal" }
    var batTagReadFailed: String { "Read failed" }
    func batNowCaption(_ time: String) -> String { "updated \(time) · every 3 s" }
    var batBatterySettings: String { "Battery Settings" }
    var batBatterySettingsA11y: String { "Open the system Battery settings" }
    func batHours(_ s: String) -> String { "\(s) h" }
    func batCode(_ code: String) -> String { "code \(code)" }
    func batHistoryDelta(_ signedPct: String, months: Int) -> String { "\(signedPct) over \(months) " + (months == 1 ? "month" : "months") }
    var batHistoryNotEnough: String { "not enough data for a trend yet" }
    var batHistoryFootA11y: String { "Open History with the Battery chart" }
    // MARK: Battery page redesign (BATTERY-PAGE-DESIGN)
    var batInternal: String { "internal" }
    var batHealthUnknown: String { "health unknown" }
    var batGoToCapacity: String { "Go to Capacity and health" }
    func batLastReading(_ t: String) -> String { "Last reading — \(t)" }
    var batRefreshFailed: String { "Could not refresh battery data" }
    var batRetrying: String { "Retrying automatically." }
    var batReadFailed: String { "Could not read battery data" }
    var batNoReadingYet: String { "No successful reading yet. Retrying automatically." }
    var batChargeLevel: String { "Charge" }
    var batUntilFull: String { "Until full" }
    var batRemainingTime: String { "Remaining time" }
    var batTimeEstimate: String { "Time estimate" }
    var batUnavailableEstimate: String { "Unavailable" }
    var batBatteryPower: String { "Battery power" }
    var batPowerInto: String { "Into the battery" }
    var batPowerOut: String { "From the battery" }
    var batPowerIdle: String { "No transfer" }
    var batPowerUnknown: String { "Unavailable" }
    var batAdapterLamp: String { "Adapter" }
    var batChargeLamp: String { "Charging" }
    var batAdapterOn: String { "Connected" }
    var batAdapterOff: String { "Disconnected" }
    var batPackActive: String { "Active" }
    var batPackInactive: String { "Inactive" }
    var batPackComplete: String { "Complete" }
    var batAdapterPanel: String { "Power adapter" }
    var batPDProfiles: String { "USB Power Delivery profiles" }
    var batPDSelected: String { "Selected" }
    func batAmps(_ v: String) -> String { "\(v) A" }
    func batCell(_ n: Int) -> String { "Cell \(n)" }
    var batNoCells: String { "No cell readings" }
    var batUsbPD: String { "USB PD" }
    var batLowPowerMode: String { "Low Power Mode" }
    var batModeOn: String { "On" }
    var batModeOff: String { "Off" }
    var batCapacityTitle: String { "Capacity and health" }
    var batHealth: String { "Health" }
    var batReducedCapacity: String { "Reduced capacity" }
    var batSourceMacOS: String { "From macOS" }
    var batSourceController: String { "Battery controller" }
    var batCycles: String { "Cycles" }
    func batCyclesOf(_ n: String) -> String { "of \(n)" }
    var batCurrentMaximum: String { "Current maximum" }
    var batScaleDesign: String { "Design" }
    var batChargeNow: String { "Charge now" }
    func batChargeAt(_ t: String) -> String { "Charge at \(t)" }
    var batChargeSaved: String { "Saved charge" }
    var batConditionUnknown: String { "unknown" }
    var batMacOSPrefix: String { "macOS ·" }
    func batScaleA11y(_ m: String, _ d: String, _ c: String) -> String { "Maximum \(m), design \(d), charge \(c)" }
    var batUseTitle: String { "Battery in use" }
    var batCapacityHistory: String { "Capacity history" }
    var batMonthlyAverages: String { "Monthly averages" }
    var batOpenHistory: String { "Open History" }
    var batTrendKeyboard: String { "Use arrow keys, Home or End to inspect months." }
    var batPP: String { "pp" }
    func batOverMonths(_ n: Int) -> String { "over \(n) mo." }
    var batTechnicalDetails: String { "Technical details" }
    var batExpanded: String { "expanded" }
    var batCollapsed: String { "collapsed" }
    var batControllerCurrent: String { "Charging controller current" }
    var batLifetimeReadings: String { "Lifetime readings" }
    var batBatteryController: String { "Battery controller" }
    var batRecordedTemp: String { "Recorded temperature" }
    var batLifeMin: String { "Min" }
    var batLifeAvg: String { "Avg" }
    var batLifeMax: String { "Max" }
    var batPeakCurrent: String { "Peak current" }
    var batLifeCharge: String { "Charge" }
    var batLifeDischarge: String { "Discharge" }
    var batRecordedVoltage: String { "Recorded voltage" }
    var batOperatingHours: String { "Operating hours" }
    var batEstimateWord: String { "estimate" }
    var batPassport: String { "Passport" }
    var batManufacturer: String { "Manufacturer" }
    var batCopyError: String { "Clipboard unavailable. Select the serial number to copy." }
    var privilegedTimedOut: String { "Touch ID didn’t respond within 30 s" }
    var secGatekeeperError: String { "Could not turn on Gatekeeper" }
    var secRestartRequired: String { "restart required" }
}

extension StringsRU: BatteryStrings {
    // MARK: Battery page (REDESIGN-BATTERY; strings.json › Battery + 06-battery.md)
    var batteryLoadingText: String { "Читаем данные батареи…" }
    func batteryMinutes(_ m: Int) -> String { "\(m) мин" }
    func batteryHoursMinutes(_ h: Int, _ m: Int) -> String { "\(h) ч \(m) мин" }
    var batterySectionNow: String { "Сейчас" }
    var batteryLabelPower: String { "Мощность" }
    func batteryWatts(_ v: String) -> String { "\(v) Вт" }
    var batteryLabelCurrent: String { "Ток" }
    var batteryLabelVoltage: String { "Напряжение" }
    func batteryVolts(_ v: String) -> String { "\(v) В" }
    var batteryLabelTemperature: String { "Температура" }
    func batteryCelsius(_ v: String) -> String { "\(v) °C" }
    var batteryCapMax: String { "Максимальная" }
    func batteryMAh(_ n: Int) -> String { "\(n) мАч" }
    var batteryCapCondition: String { "Состояние" }
    func batteryAdapterUsbC(_ watts: Int) -> String { "USB-C · \(watts) Вт" }
    func batteryLifetimeTempValue(_ min: Int, _ avg: String, _ max: Int) -> String { "\(min) / \(avg) / \(max) °C" }
    func batteryLifetimeVoltageRange(_ min: String, _ max: String) -> String { "\(min)–\(max) В" }
    var batteryDetailSerial: String { "Серийный номер" }
    var batteryDetailMfgDate: String { "Дата изготовления" }
    func batSub(_ cycles: Int?) -> String { cycles.map { "встроенная · \(fmtGrouped($0, language: .ru)) " + ruPlural($0, "цикл", "цикла", "циклов") } ?? "встроенная" }
    var batTagReadFailed: String { "Ошибка чтения" }
    func batNowCaption(_ time: String) -> String { "обновлено \(time) · каждые 3 с" }
    var batBatterySettings: String { "Настройки батареи" }
    var batBatterySettingsA11y: String { "Открыть системные настройки батареи" }
    func batHours(_ s: String) -> String { "\(s) ч" }
    func batCode(_ code: String) -> String { "код \(code)" }
    func batHistoryDelta(_ signedPct: String, months: Int) -> String { "\(signedPct) за \(months) " + ruPlural(months, "месяц", "месяца", "месяцев") }
    var batHistoryNotEnough: String { "данных для тренда пока мало" }
    var batHistoryFootA11y: String { "Открыть «Историю» с графиком батареи" }
    // MARK: Battery page redesign (BATTERY-PAGE-DESIGN)
    var batInternal: String { "встроенная" }
    var batHealthUnknown: String { "здоровье неизвестно" }
    var batGoToCapacity: String { "К разделу «Емкость и здоровье»" }
    func batLastReading(_ t: String) -> String { "Последний замер — \(t)" }
    var batRefreshFailed: String { "Не удалось обновить данные" }
    var batRetrying: String { "Повторяем попытки автоматически." }
    var batReadFailed: String { "Не удалось получить данные батареи" }
    var batNoReadingYet: String { "Первого замера еще нет. Повторяем попытки автоматически." }
    var batChargeLevel: String { "Заряд" }
    var batUntilFull: String { "До полного заряда" }
    var batRemainingTime: String { "Осталось" }
    var batTimeEstimate: String { "Оценка времени" }
    var batUnavailableEstimate: String { "Недоступна" }
    var batBatteryPower: String { "Мощность батареи" }
    var batPowerInto: String { "В батарею" }
    var batPowerOut: String { "Из батареи" }
    var batPowerIdle: String { "Нет потока" }
    var batPowerUnknown: String { "Нет данных" }
    var batAdapterLamp: String { "Адаптер" }
    var batChargeLamp: String { "Зарядка" }
    var batAdapterOn: String { "Подключен" }
    var batAdapterOff: String { "Отключен" }
    var batPackActive: String { "Идет" }
    var batPackInactive: String { "Не идет" }
    var batPackComplete: String { "Завершена" }
    var batAdapterPanel: String { "Адаптер питания" }
    var batPDProfiles: String { "Профили USB Power Delivery" }
    var batPDSelected: String { "Выбран" }
    func batAmps(_ v: String) -> String { "\(v) А" }
    func batCell(_ n: Int) -> String { "Ячейка \(n)" }
    var batNoCells: String { "Нет данных по ячейкам" }
    var batUsbPD: String { "USB PD" }
    var batLowPowerMode: String { "Энергосбережение" }
    var batModeOn: String { "Включено" }
    var batModeOff: String { "Выключено" }
    var batCapacityTitle: String { "Емкость и здоровье" }
    var batHealth: String { "Здоровье" }
    var batReducedCapacity: String { "Емкость снижена" }
    var batSourceMacOS: String { "По данным macOS" }
    var batSourceController: String { "Контроллер батареи" }
    var batCycles: String { "Циклы" }
    func batCyclesOf(_ n: String) -> String { "из \(n)" }
    var batCurrentMaximum: String { "Текущий максимум" }
    var batScaleDesign: String { "По проекту" }
    var batChargeNow: String { "Заряд сейчас" }
    func batChargeAt(_ t: String) -> String { "Заряд в \(t)" }
    var batChargeSaved: String { "Сохраненный заряд" }
    var batConditionUnknown: String { "неизвестно" }
    var batMacOSPrefix: String { "macOS ·" }
    func batScaleA11y(_ m: String, _ d: String, _ c: String) -> String { "Максимум \(m), по проекту \(d), заряд \(c)" }
    var batUseTitle: String { "Эксплуатация" }
    var batCapacityHistory: String { "История емкости" }
    var batMonthlyAverages: String { "Среднее за месяц" }
    var batOpenHistory: String { "Открыть «Историю»" }
    var batTrendKeyboard: String { "Стрелки, Home и End выбирают месяц." }
    var batPP: String { "п. п." }
    func batOverMonths(_ n: Int) -> String { "за \(n) мес." }
    var batTechnicalDetails: String { "Технические данные" }
    var batExpanded: String { "развернуто" }
    var batCollapsed: String { "свернуто" }
    var batControllerCurrent: String { "Ток зарядного контроллера" }
    var batLifetimeReadings: String { "За все время" }
    var batBatteryController: String { "Контроллер батареи" }
    var batRecordedTemp: String { "Температура" }
    var batLifeMin: String { "Мин." }
    var batLifeAvg: String { "Сред." }
    var batLifeMax: String { "Макс." }
    var batPeakCurrent: String { "Пиковый ток" }
    var batLifeCharge: String { "Заряд" }
    var batLifeDischarge: String { "Разряд" }
    var batRecordedVoltage: String { "Напряжение" }
    var batOperatingHours: String { "Наработка" }
    var batEstimateWord: String { "оценка" }
    var batPassport: String { "Паспорт" }
    var batManufacturer: String { "Производитель" }
    var batCopyError: String { "Буфер обмена недоступен. Выделите серийный номер, чтобы его скопировать." }
    var privilegedTimedOut: String { "Touch ID не ответил за 30 с" }
    var secGatekeeperError: String { "Не удалось включить Gatekeeper" }
    var secRestartRequired: String { "нужна перезагрузка" }
}
