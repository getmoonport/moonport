// Engine/Strings/Strings+Storage.swift
// Storage folders, disks (SMART) and Storage page: the `StorageStrings` protocol, then the English table (`StringsEN`, the reference),
// then the Russian table (`StringsRU`, the translation). A new key goes into all three.
import Foundation

protocol StorageStrings {
    // MARK: Storage — shared folder labels
    var storageTrashLabel: String { get }

    // MARK: Storage — folders that could not be read (V2-FDA-DEGRADE)
    func storageFoldersNoFDA(_ folders: String) -> String
    /// Name of the app a protected location belongs to (Storage FDA note).
    func storageProtectedAppName(_ app: ProtectedApp) -> String

    // MARK: Storage — folders the count did not reach before its deadline (SERVICE-DIRS-TIMEOUT)
    func storageFoldersNotMeasured(_ folders: String) -> String

    // MARK: Storage — Disks (SMART)
    func storageSmartUpdatedCaption(_ time: String) -> String

    // MARK: Storage page (REDESIGN-STORAGE)
    var groupingSeparator: String { get }
    var storageTagDriveFailing: String { get }
    var storageTagAlmostFull: String { get }
    var storageTagDriveWorn: String { get }
    var storageTagLowSpace: String { get }
    var storageWearUnknown: String { get }
    var storageUnavailable: String { get }
    var storageInternalDrive: String { get }
    var storageGoDisk: String { get }
    var storageGoSmart: String { get }
    var storageAvailable: String { get }
    var storageUsed: String { get }
    var storageIncluded: String { get }
    var storageOther: String { get }
    var storageAvailableHelp: String { get }
    var storageDataHelp: String { get }
    var storageSystemHelp: String { get }
    var storageOtherHelp: String { get }
    var storageRelative: String { get }
    var storageNested: String { get }
    var storageFinder: String { get }
    var storageEntire: String { get }
    var storagePermanent: String { get }
    var storageStale: String { get }
    var storageInternal: String { get }
    var storageExternal: String { get }
    var storageLink: String { get }
    func storageLinkGbitPerSecond(_ value: UInt64) -> String
    func storageLinkMbitPerSecond(_ value: UInt64) -> String
    var storageLinkLowSpeedUSB: String { get }
    var storageFailing: String { get }
    var storageWorn: String { get }
    func storageFailureCount(_ count: Int) -> String
    func storageWornCount(_ count: Int) -> String
    func storageNoDataCount(_ count: Int) -> String
    var storageNoData: String { get }
    var storageVerified: String { get }
    var storagePartial: String { get }
    var storageTempWarning: String { get }
    var storageAllDrives: String { get }
    var storageExpanded: String { get }
    var storageCollapsed: String { get }
    var storageCondition: String { get }
    var storageReliability: String { get }
    var storageLifetime: String { get }
    var storageInstalling: String { get }
    func storageOf(_ total: String) -> String
    func storageItemCount(_ count: Int) -> String
    func storageHigh(_ value: String) -> String
    func storageWarning(_ value: String) -> String
    func storageThreshold(_ value: String) -> String
    var storageTagOK: String { get }
    var storageDiskTitle: String { get }
    var storageFree: String { get }
    func storageHeroNote(_ size: String, _ pct: String) -> String
    var storageData: String { get }
    var storageSystem: String { get }
    var storagePurgeable: String { get }
    var storageNVMeTemp: String { get }
    var storageTempNormal: String { get }
    var storageTempHigh: String { get }
    func storageCelsius(_ t: Int) -> String
    var storageDownloads: String { get }
    var storageCaches: String { get }
    func storageFreeItem(_ name: String, _ size: String) -> String
    func storageNoteLow(_ pct: String) -> String
    func storageNoteLowItems(_ pct: String, _ list: String) -> String
    func storageNoteCritical(_ pct: String) -> String
    func storageNoteCriticalItems(_ pct: String, _ list: String) -> String
    var storageSettingsButton: String { get }
    var storageSettingsA11y: String { get }
    var storageFoldersTitle: String { get }
    var storageSegHome: String { get }
    var storageSegSystem: String { get }
    var storageSegA11y: String { get }
    var storageCaptionTop: String { get }
    func storageCaptionCounted(_ age: String) -> String
    func storageAgo(_ m: Int) -> String
    var storageJustNow: String { get }
    var storageCaptionCounting: String { get }
    var storageCaptionCountFailed: String { get }
    func storageCaptionTrashEmptied(_ size: String) -> String
    var storageCaptionSomeHidden: String { get }
    var storageCounting: String { get }
    var storageCountTimedOut: String { get }
    var storageCountNoResult: String { get }
    var storageCountTryAgainA11y: String { get }
    var storageNoFolders: String { get }
    func storageShowA11y(_ name: String) -> String
    var storageEmptyTrashButton: String { get }
    var storageEmptyTrashA11y: String { get }
    var storageConfirmTitle: String { get }
    func storageConfirmText(_ n: Int, _ size: String) -> String
    func storageConfirmTextNoCount(_ size: String) -> String
    var storageConfirmEmpty: String { get }
    var storageConfirmCancel: String { get }
    func storageFDANote(_ names: String) -> String
    func storageFDANoteMore(_ names: String, _ n: Int) -> String
    var storageFDAButtonA11y: String { get }
    var storageSmartCardTitle: String { get }
    var storageSubInternalOK: String { get }
    var storageSubExternalOK: String { get }
    var storageSubInternalNoData: String { get }
    var storageSubExternalNoData: String { get }
    var storageSubInternalFailing: String { get }
    var storageSubExternalFailing: String { get }
    func storageSubInternalWorn(_ pct: String) -> String
    func storageSubExternalWorn(_ pct: String) -> String
    var storageStatusUnavailable: String { get }
    var storageStatusFailing: String { get }
    func storageWearNote(_ pct: String) -> String
    var storageKVTemp: String { get }
    var storageKVUsed: String { get }
    var storageKVSpare: String { get }
    var storageKVSpareThreshold: String { get }
    var storageKVHours: String { get }
    var storageKVCycles: String { get }
    var storageKVUnsafe: String { get }
    var storageKVRead: String { get }
    var storageKVWritten: String { get }
    var storageKVMediaErrors: String { get }
    var storageKVErrorLog: String { get }
    var storageKVCritical: String { get }
    var storageYes: String { get }
    var storageNo: String { get }
    var storageToolsInstallable: String { get }
    var storageToolsNeedsBrew: String { get }
    var storageToolsInstall: String { get }
    var storageToolsInstallA11y: String { get }
    var storageToolsHowToBrew: String { get }
    var storageToolsHowToBrewA11y: String { get }
    func storageInstallFailedCode(_ c: Int32) -> String
    var storageInstallTimedOut: String { get }
    var storageInstallNoBrew: String { get }
    var storageInstallRetryA11y: String { get }
    var storageRefreshA11y: String { get }

    // MARK: SMART attribute/status render-time localization (smartctl output is
    // always raw English; these translate known labels for display without touching
    // the collected `SmartDisk` model — see `smartLocalizedLabel(_:)`).
    var smartAttrCriticalWarning: String { get }
    var smartAttrTemperature: String { get }
    var smartAttrAvailableSpare: String { get }
    var smartAttrPercentageUsed: String { get }
    var smartAttrPowerCycles: String { get }
    var smartAttrPowerOnHours: String { get }
    var smartAttrUnsafeShutdowns: String { get }
    var smartAttrMediaAndDataIntegrityErrors: String { get }
    var smartAttrErrorInformationLogEntries: String { get }
    var reportSmartStatusOk: String { get }
}

extension StringsEN: StorageStrings {
    // MARK: Storage — shared folder labels
    var storageTrashLabel: String { "Trash" }

    // MARK: Storage — folders that could not be read (V2-FDA-DEGRADE)
    func storageFoldersNoFDA(_ folders: String) -> String { "Not shown here: \(folders) — the app doesn't have Full Disk Access." }
    func storageProtectedAppName(_ app: ProtectedApp) -> String {
        switch app {
        case .mail: "Mail"
        case .messages: "Messages"
        case .safari: "Safari"
        case .contacts: "Contacts"
        case .calendar: "Calendar"
        case .notes: "Notes"
        case .home: "Home"
        }
    }

    // MARK: Storage — folders the count did not reach before its deadline (SERVICE-DIRS-TIMEOUT)
    func storageFoldersNotMeasured(_ folders: String) -> String { "Not measured in time: \(folders)." }

    // MARK: Storage — Disks (SMART)
    func storageSmartUpdatedCaption(_ time: String) -> String { "updated \(time)" }

    // MARK: Storage page (REDESIGN-STORAGE)
    // REDESIGN-STORAGE
    var groupingSeparator: String { "," }
    var storageTagDriveFailing: String { "drive failing" }
    var storageTagAlmostFull: String { "almost out of space" }
    var storageTagDriveWorn: String { "drive worn" }
    var storageTagLowSpace: String { "low on space" }
    var storageWearUnknown: String { "The drive shows high wear. Back up regularly and plan a replacement." }
    var storageUnavailable: String { "Unavailable" }
    var storageInternalDrive: String { "Internal drive" }
    var storageGoDisk: String { "Go to Disk" }
    var storageGoSmart: String { "Go to SMART" }
    var storageAvailable: String { "Available" }
    var storageUsed: String { "Used" }
    var storageIncluded: String { "Incl. purgeable" }
    var storageOther: String { "Other" }
    var storageAvailableHelp: String { "Space available for important files, including purgeable space." }
    var storageDataHelp: String { "Space used on the APFS Data volume." }
    var storageSystemHelp: String { "Space used on the System volume." }
    var storageOtherHelp: String { "Used space outside the measured Data and System totals." }
    var storageRelative: String { "relative to the largest listed folder" }
    var storageNested: String { "included in ~/Library" }
    var storageFinder: String { "Show in Finder" }
    var storageEntire: String { "All contents" }
    var storagePermanent: String { "Deletion is permanent" }
    var storageStale: String { "Last measurement" }
    var storageInternal: String { "Internal" }
    var storageExternal: String { "External" }
    var storageLink: String { "Link —" }
    func storageLinkGbitPerSecond(_ value: UInt64) -> String { "Link \(value) Gbit/s" }
    func storageLinkMbitPerSecond(_ value: UInt64) -> String { "Link \(value) Mbit/s" }
    var storageLinkLowSpeedUSB: String { "Link 1.5 Mbit/s" }
    var storageFailing: String { "Failing" }
    var storageWorn: String { "Worn" }
    func storageFailureCount(_ count: Int) -> String { "\(count) failing" }
    func storageWornCount(_ count: Int) -> String { "\(count) worn" }
    func storageNoDataCount(_ count: Int) -> String { "\(count) no data" }
    var storageNoData: String { "No data" }
    var storageVerified: String { "Verified" }
    var storagePartial: String { "Partial data" }
    var storageTempWarning: String { "Temperature warning" }
    var storageAllDrives: String { "All drives" }
    var storageExpanded: String { "Expanded" }
    var storageCollapsed: String { "Collapsed" }
    var storageCondition: String { "Drive condition" }
    var storageReliability: String { "Reliability" }
    var storageLifetime: String { "Lifetime statistics" }
    var storageInstalling: String { "Installing…" }
    func storageOf(_ total: String) -> String { "of \(total)" }
    func storageItemCount(_ count: Int) -> String { "\(fmtGrouped(count, language: .en)) \(count == 1 ? "item" : "items")" }
    func storageHigh(_ value: String) -> String { "High ≥\(value)" }
    func storageWarning(_ value: String) -> String { "Warning at \(value)" }
    func storageThreshold(_ value: String) -> String { "Threshold \(value)" }
    var storageTagOK: String { "OK" }
    var storageDiskTitle: String { "Disk" }
    var storageFree: String { "Free" }
    func storageHeroNote(_ size: String, _ pct: String) -> String { "of \(size) · \(pct) used" }
    var storageData: String { "Data" }
    var storageSystem: String { "System" }
    var storagePurgeable: String { "Purgeable" }
    var storageNVMeTemp: String { "NVMe temperature" }
    var storageTempNormal: String { "normal" }
    var storageTempHigh: String { "high" }
    func storageCelsius(_ t: Int) -> String { "\(t) °C" }
    var storageDownloads: String { "Downloads" }
    var storageCaches: String { "Caches" }
    func storageFreeItem(_ name: String, _ size: String) -> String { "\(name) \(size)" }
    func storageNoteLow(_ pct: String) -> String { "Less than \(pct) free." }
    func storageNoteLowItems(_ pct: String, _ list: String) -> String { "Less than \(pct) free. What you can free up: \(list)." }
    func storageNoteCritical(_ pct: String) -> String { "Less than \(pct) free. macOS may stop saving files and growing swap." }
    func storageNoteCriticalItems(_ pct: String, _ list: String) -> String { "Less than \(pct) free. macOS may stop saving files and growing swap. Free up space: \(list)." }
    var storageSettingsButton: String { "Storage settings" }
    var storageSettingsA11y: String { "Open Storage settings in System Settings" }
    var storageFoldersTitle: String { "Folders" }
    var storageSegHome: String { "Home" }
    var storageSegSystem: String { "System" }
    var storageSegA11y: String { "Folder group" }
    var storageCaptionTop: String { "top by size" }
    func storageCaptionCounted(_ age: String) -> String { "top by size · counted \(age)" }
    func storageAgo(_ m: Int) -> String { "\(m) min ago" }
    var storageJustNow: String { "just now" }
    var storageCaptionCounting: String { "counting folder sizes…" }
    var storageCaptionCountFailed: String { "counting didn’t finish" }
    func storageCaptionTrashEmptied(_ size: String) -> String { "top by size · Trash emptied, \(size) freed" }
    var storageCaptionSomeHidden: String { "top by size · some folders hidden" }
    var storageCounting: String { "Counting…" }
    var storageCountTimedOut: String { "Couldn’t count folder sizes: du didn’t respond within 10 s." }
    var storageCountNoResult: String { "Couldn’t count folder sizes: du returned no result." }
    var storageCountTryAgainA11y: String { "Count folder sizes again" }
    var storageNoFolders: String { "No folders to show" }
    func storageShowA11y(_ name: String) -> String { "Show \(name) in Finder" }
    var storageEmptyTrashButton: String { "Empty Trash…" }
    var storageEmptyTrashA11y: String { "Empty the Trash" }
    var storageConfirmTitle: String { "Empty Trash?" }
    func storageConfirmText(_ n: Int, _ size: String) -> String { "\(fmtGrouped(n, language: .en)) \(n == 1 ? "item" : "items") (\(size)) will be deleted permanently. You can’t undo this." }
    func storageConfirmTextNoCount(_ size: String) -> String { "Everything in the Trash (\(size)) will be deleted permanently. You can’t undo this." }
    var storageConfirmEmpty: String { "Empty Trash" }
    var storageConfirmCancel: String { "Cancel" }
    func storageFDANote(_ names: String) -> String { "Not shown here: \(names) — Moonport couldn’t access these folders." }
    func storageFDANoteMore(_ names: String, _ n: Int) -> String { "Not shown here: \(names) and \(n) more — Moonport couldn’t access these folders." }
    var storageFDAButtonA11y: String { "Open Full Disk Access in Privacy & Security settings" }
    var storageSmartCardTitle: String { "Disks (SMART)" }
    var storageSubInternalOK: String { "INTERNAL · OK" }
    var storageSubExternalOK: String { "EXTERNAL · OK" }
    var storageSubInternalNoData: String { "INTERNAL · no data" }
    var storageSubExternalNoData: String { "EXTERNAL · no data" }
    var storageSubInternalFailing: String { "INTERNAL · failing" }
    var storageSubExternalFailing: String { "EXTERNAL · failing" }
    func storageSubInternalWorn(_ pct: String) -> String { "INTERNAL · worn \(pct)" }
    func storageSubExternalWorn(_ pct: String) -> String { "EXTERNAL · worn \(pct)" }
    var storageStatusUnavailable: String { "SMART unavailable: this drive’s USB bridge doesn’t pass the data through." }
    var storageStatusFailing: String { "Drive is failing. Copy your data off and replace it." }
    func storageWearNote(_ pct: String) -> String { "The drive has used \(pct) of its rated write endurance. Back up regularly and plan a replacement." }
    var storageKVTemp: String { "Temperature" }
    var storageKVUsed: String { "Endurance used" }
    var storageKVSpare: String { "Available spare" }
    var storageKVSpareThreshold: String { "Spare threshold" }
    var storageKVHours: String { "Power-on hours" }
    var storageKVCycles: String { "Power cycles" }
    var storageKVUnsafe: String { "Unsafe shutdowns" }
    var storageKVRead: String { "Data read" }
    var storageKVWritten: String { "Data written" }
    var storageKVMediaErrors: String { "Media errors" }
    var storageKVErrorLog: String { "Error log entries" }
    var storageKVCritical: String { "Critical warning" }
    var storageYes: String { "yes" }
    var storageNo: String { "no" }
    var storageToolsInstallable: String { "SMART data needs smartmontools, a free command-line tool installed with Homebrew." }
    var storageToolsNeedsBrew: String { "SMART data needs Homebrew and smartmontools." }
    var storageToolsInstall: String { "Install smartmontools" }
    var storageToolsInstallA11y: String { "Install smartmontools with Homebrew" }
    var storageToolsHowToBrew: String { "Homebrew instructions" }
    var storageToolsHowToBrewA11y: String { "Open brew.sh in your browser" }
    func storageInstallFailedCode(_ c: Int32) -> String { "Couldn’t install smartmontools: brew exited with code \(c)." }
    var storageInstallTimedOut: String { "Couldn’t install smartmontools: brew didn’t finish within 5 min." }
    var storageInstallNoBrew: String { "Couldn’t install smartmontools: Homebrew wasn’t found." }
    var storageInstallRetryA11y: String { "Try installing smartmontools again" }
    var storageRefreshA11y: String { "Count folder sizes again" }

    // MARK: SMART attribute/status render-time localization (smartctl output is
    var smartAttrCriticalWarning: String { "Critical Warning" }
    var smartAttrTemperature: String { "Temperature" }
    var smartAttrAvailableSpare: String { "Available Spare" }
    var smartAttrPercentageUsed: String { "Percentage Used" }
    var smartAttrPowerCycles: String { "Power Cycles" }
    var smartAttrPowerOnHours: String { "Power On Hours" }
    var smartAttrUnsafeShutdowns: String { "Unsafe Shutdowns" }
    var smartAttrMediaAndDataIntegrityErrors: String { "Media and Data Integrity Errors" }
    var smartAttrErrorInformationLogEntries: String { "Error Information Log Entries" }
    var reportSmartStatusOk: String { "SMART: OK" }
}

extension StringsRU: StorageStrings {
    // MARK: Storage — shared folder labels
    var storageTrashLabel: String { "Корзина" }

    // MARK: Storage — folders that could not be read (V2-FDA-DEGRADE)
    func storageFoldersNoFDA(_ folders: String) -> String { "Здесь не показаны: \(folders) — у приложения нет полного доступа к диску." }
    func storageProtectedAppName(_ app: ProtectedApp) -> String {
        switch app {
        case .mail: "Почта"
        case .messages: "Сообщения"
        case .safari: "Safari"
        case .contacts: "Контакты"
        case .calendar: "Календарь"
        case .notes: "Заметки"
        case .home: "Дом"
        }
    }

    // MARK: Storage — folders the count did not reach before its deadline (SERVICE-DIRS-TIMEOUT)
    func storageFoldersNotMeasured(_ folders: String) -> String { "Не успели измерить: \(folders)." }

    // MARK: Storage — Disks (SMART)
    func storageSmartUpdatedCaption(_ time: String) -> String { "обновлено \(time)" }

    // MARK: Storage page (REDESIGN-STORAGE)
    // REDESIGN-STORAGE
    var groupingSeparator: String { "\u{2009}" }
    var storageTagDriveFailing: String { "Сбой диска" }
    var storageTagAlmostFull: String { "Диск почти заполнен" }
    var storageTagDriveWorn: String { "Износ диска" }
    var storageTagLowSpace: String { "Мало места" }
    var storageWearUnknown: String { "Накопитель сильно изношен. Регулярно делайте резервные копии и запланируйте замену." }
    var storageUnavailable: String { "Недоступно" }
    var storageInternalDrive: String { "Внутренний диск" }
    var storageGoDisk: String { "Перейти к диску" }
    var storageGoSmart: String { "Перейти к SMART" }
    var storageAvailable: String { "Доступно" }
    var storageUsed: String { "Занято" }
    var storageIncluded: String { "В т. ч. очищаемое" }
    var storageOther: String { "Прочее" }
    var storageAvailableHelp: String { "Место для важных файлов, включая очищаемое пространство." }
    var storageDataHelp: String { "Занято на томе данных APFS." }
    var storageSystemHelp: String { "Занято на системном томе." }
    var storageOtherHelp: String { "Занятое место за вычетом данных и системы." }
    var storageRelative: String { "относительно крупнейшей папки" }
    var storageNested: String { "входит в ~/Library" }
    var storageFinder: String { "Показать в Finder" }
    var storageEntire: String { "Всё содержимое" }
    var storagePermanent: String { "Удаление необратимо" }
    var storageStale: String { "Последнее измерение" }
    var storageInternal: String { "Внутренний" }
    var storageExternal: String { "Внешний" }
    var storageLink: String { "Соединение —" }
    func storageLinkGbitPerSecond(_ value: UInt64) -> String { "Соединение \(value) Гбит/с" }
    func storageLinkMbitPerSecond(_ value: UInt64) -> String { "Соединение \(value) Мбит/с" }
    var storageLinkLowSpeedUSB: String { "Соединение 1,5 Мбит/с" }
    var storageFailing: String { "Сбой" }
    var storageWorn: String { "Износ" }
    func storageFailureCount(_ count: Int) -> String { "\(count) \(ruPlural(count, "сбой", "сбоя", "сбоев"))" }
    func storageWornCount(_ count: Int) -> String { "\(count) \(ruPlural(count, "износ", "износа", "износов"))" }
    func storageNoDataCount(_ count: Int) -> String { "\(count) нет данных" }
    var storageNoData: String { "Нет данных" }
    var storageVerified: String { "Проверено" }
    var storagePartial: String { "Неполные данные" }
    var storageTempWarning: String { "Предупреждение о температуре" }
    var storageAllDrives: String { "Все диски" }
    var storageExpanded: String { "Развёрнуто" }
    var storageCollapsed: String { "Свёрнуто" }
    var storageCondition: String { "Состояние накопителя" }
    var storageReliability: String { "Надёжность" }
    var storageLifetime: String { "Статистика эксплуатации" }
    var storageInstalling: String { "Установка…" }
    func storageOf(_ total: String) -> String { "из \(total)" }
    func storageItemCount(_ count: Int) -> String { "\(fmtGrouped(count, language: .ru)) \(ruPlural(count, "объект", "объекта", "объектов"))" }
    func storageHigh(_ value: String) -> String { "Высокая ≥\(value)" }
    func storageWarning(_ value: String) -> String { "Предупреждение от \(value)" }
    func storageThreshold(_ value: String) -> String { "Порог \(value)" }
    var storageTagOK: String { "В норме" }
    var storageDiskTitle: String { "Диск" }
    var storageFree: String { "Свободно" }
    func storageHeroNote(_ size: String, _ pct: String) -> String { "из \(size) · занято \(pct)" }
    var storageData: String { "Данные" }
    var storageSystem: String { "Система" }
    var storagePurgeable: String { "Очищаемое" }
    var storageNVMeTemp: String { "Температура NVMe" }
    var storageTempNormal: String { "норма" }
    var storageTempHigh: String { "высокая" }
    func storageCelsius(_ t: Int) -> String { "\(t) °C" }
    var storageDownloads: String { "Загрузки" }
    var storageCaches: String { "Кэши" }
    func storageFreeItem(_ name: String, _ size: String) -> String { "«\(name)» \(size)" }
    func storageNoteLow(_ pct: String) -> String { "Свободно меньше \(pct)." }
    func storageNoteLowItems(_ pct: String, _ list: String) -> String { "Свободно меньше \(pct). Что можно освободить: \(list)." }
    func storageNoteCritical(_ pct: String) -> String { "Свободно меньше \(pct). macOS может перестать сохранять файлы и расширять своп." }
    func storageNoteCriticalItems(_ pct: String, _ list: String) -> String { "Свободно меньше \(pct). macOS может перестать сохранять файлы и расширять своп. Освободите место: \(list)." }
    var storageSettingsButton: String { "Настройки хранилища" }
    var storageSettingsA11y: String { "Открыть настройки хранилища в Системных настройках" }
    var storageFoldersTitle: String { "Папки" }
    var storageSegHome: String { "Домашняя" }
    var storageSegSystem: String { "Служебные" }
    var storageSegA11y: String { "Группа папок" }
    var storageCaptionTop: String { "топ по размеру" }
    func storageCaptionCounted(_ age: String) -> String { "топ по размеру · подсчитано \(age)" }
    func storageAgo(_ m: Int) -> String { "\(m) мин назад" }
    var storageJustNow: String { "только что" }
    var storageCaptionCounting: String { "подсчёт размеров папок…" }
    var storageCaptionCountFailed: String { "подсчёт не завершён" }
    func storageCaptionTrashEmptied(_ size: String) -> String { "топ по размеру · корзина очищена, освобождено \(size)" }
    var storageCaptionSomeHidden: String { "топ по размеру · часть папок скрыта" }
    var storageCounting: String { "Подсчёт…" }
    var storageCountTimedOut: String { "Не удалось подсчитать размеры папок: du не ответил за 10 с." }
    var storageCountNoResult: String { "Не удалось подсчитать размеры папок: du не вернул результат." }
    var storageCountTryAgainA11y: String { "Подсчитать размеры папок заново" }
    var storageNoFolders: String { "Нет папок для отображения" }
    func storageShowA11y(_ name: String) -> String { "Показать \(name) в Finder" }
    var storageEmptyTrashButton: String { "Очистить корзину…" }
    var storageEmptyTrashA11y: String { "Очистить корзину" }
    var storageConfirmTitle: String { "Очистить корзину?" }
    func storageConfirmText(_ n: Int, _ size: String) -> String { "\(fmtGrouped(n, language: .ru)) \(ruPlural(n, "объект", "объекта", "объектов")) (\(size)) будут удалены без возможности восстановления." }
    func storageConfirmTextNoCount(_ size: String) -> String { "Всё содержимое корзины (\(size)) будет удалено без возможности восстановления." }
    var storageConfirmEmpty: String { "Очистить" }
    var storageConfirmCancel: String { "Отмена" }
    func storageFDANote(_ names: String) -> String { "Здесь не показаны: \(names) — приложению не удалось получить доступ к этим папкам." }
    func storageFDANoteMore(_ names: String, _ n: Int) -> String { "Здесь не показаны: \(names) и ещё \(n) — приложению не удалось получить доступ к этим папкам." }
    var storageFDAButtonA11y: String { "Открыть «Полный доступ к диску» в настройках конфиденциальности" }
    var storageSmartCardTitle: String { "Диски (SMART)" }
    var storageSubInternalOK: String { "ВНУТРЕННИЙ · в норме" }
    var storageSubExternalOK: String { "ВНЕШНИЙ · в норме" }
    var storageSubInternalNoData: String { "ВНУТРЕННИЙ · нет данных" }
    var storageSubExternalNoData: String { "ВНЕШНИЙ · нет данных" }
    var storageSubInternalFailing: String { "ВНУТРЕННИЙ · сбой" }
    var storageSubExternalFailing: String { "ВНЕШНИЙ · сбой" }
    func storageSubInternalWorn(_ pct: String) -> String { "ВНУТРЕННИЙ · износ \(pct)" }
    func storageSubExternalWorn(_ pct: String) -> String { "ВНЕШНИЙ · износ \(pct)" }
    var storageStatusUnavailable: String { "SMART недоступен: USB-адаптер диска не передаёт эти данные." }
    var storageStatusFailing: String { "Диск выходит из строя. Скопируйте данные и замените диск." }
    func storageWearNote(_ pct: String) -> String { "Диск израсходовал \(pct) ресурса записи. Регулярно делайте резервные копии и запланируйте замену." }
    var storageKVTemp: String { "Температура" }
    var storageKVUsed: String { "Израсходованный ресурс" }
    var storageKVSpare: String { "Резерв" }
    var storageKVSpareThreshold: String { "Порог резерва" }
    var storageKVHours: String { "Часы работы" }
    var storageKVCycles: String { "Циклы питания" }
    var storageKVUnsafe: String { "Небезопасные выключения" }
    var storageKVRead: String { "Прочитано" }
    var storageKVWritten: String { "Записано" }
    var storageKVMediaErrors: String { "Ошибки носителя" }
    var storageKVErrorLog: String { "Записи журнала ошибок" }
    var storageKVCritical: String { "Критическое предупреждение" }
    var storageYes: String { "да" }
    var storageNo: String { "нет" }
    var storageToolsInstallable: String { "Для данных SMART нужна smartmontools — бесплатная утилита, ставится через Homebrew." }
    var storageToolsNeedsBrew: String { "Для данных SMART нужны Homebrew и smartmontools." }
    var storageToolsInstall: String { "Установить smartmontools" }
    var storageToolsInstallA11y: String { "Установить smartmontools через Homebrew" }
    var storageToolsHowToBrew: String { "Инструкция Homebrew" }
    var storageToolsHowToBrewA11y: String { "Открыть brew.sh в браузере" }
    func storageInstallFailedCode(_ c: Int32) -> String { "Не удалось установить smartmontools: brew завершился с кодом \(c)." }
    var storageInstallTimedOut: String { "Не удалось установить smartmontools: brew не завершился за 5 мин." }
    var storageInstallNoBrew: String { "Не удалось установить smartmontools: Homebrew не найден." }
    var storageInstallRetryA11y: String { "Повторить установку smartmontools" }
    var storageRefreshA11y: String { "Подсчитать размеры папок заново" }

    // MARK: SMART attribute/status render-time localization (smartctl output is
    var smartAttrCriticalWarning: String { "Критическое предупреждение" }
    var smartAttrTemperature: String { "Температура" }
    var smartAttrAvailableSpare: String { "Резервная ёмкость" }
    var smartAttrPercentageUsed: String { "Процент износа" }
    var smartAttrPowerCycles: String { "Циклов включения" }
    var smartAttrPowerOnHours: String { "Часов наработки" }
    var smartAttrUnsafeShutdowns: String { "Некорректных выключений" }
    var smartAttrMediaAndDataIntegrityErrors: String { "Ошибок целостности данных" }
    var smartAttrErrorInformationLogEntries: String { "Записей в журнале ошибок" }
    var reportSmartStatusOk: String { "SMART: в норме" }
}
