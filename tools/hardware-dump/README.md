# Hardware fixture capture

## Moonport Lens

Build and check the transfer ZIP from the `MacDashboard` directory on Apple Silicon with macOS 26 or later and Xcode Swift 6:

```sh
CLANG_MODULE_CACHE_PATH=/private/tmp/clang-cache SWIFTPM_MODULECACHE_OVERRIDE=/private/tmp/swiftpm-cache \
  /bin/sh tools/hardware-dump/package-app check
```

Send only the `Moonport Lens.zip` at the printed path. The build compiles `MoonportLens.icon` into the app bundle before applying its ad hoc signature.

1. На Mac с Apple Silicon и macOS 26 или новее распакуйте `Moonport Lens.zip`. Дважды нажмите `Moonport Lens.app` в Finder. Следующая инструкция подходит только для сборки из доверенного источника. Подписи Apple пока нет. Если macOS не даёт открыть приложение: Системные настройки → Конфиденциальность и безопасность → „Всё равно открыть“. Если происхождение сборки вызывает сомнения или этой кнопки нет, остановитесь.
2. В окне «Moonport Lens» нажмите «Собрать». «Отмена» закрывает окно до сбора. macOS может запросить доступ к Рабочему столу. Приложение ничего не отправляет. Если синхронизация Рабочего стола уже включена, macOS может синхронизировать папку.
3. При полном и частичном сборе проверенные данные сохраняются на Рабочем столе в папке `Moonport Lens yyyy-MM-dd HH-mm-ss`. Если такое имя уже занято, к нему добавится уникальный суффикс. «Готово» означает, что сбор завершён. При частичном сборе окно перечислит источники, из которых получены не все данные. Под результатом могут появиться примечания об ожидаемых пропусках. Если сбор или проверка папки завершится ошибкой, окно не покажет путь.
4. Finder выделит проверенную папку. Если папка не выделена, скопируйте путь из окна и вставьте его в «Переход к папке» в Finder (⇧⌘G). Перед передачей проверьте `manifest.json` и каждый файл. Передайте проверенную папку разработчику вручную.

## Capture from a checkout

Run this tool from a Moonport source checkout on macOS 26 or later, as a regular user with the local Xcode Swift 6 toolchain selected. From the MacDashboard directory:

```sh
CLANG_MODULE_CACHE_PATH=/private/tmp/clang-cache SWIFTPM_MODULECACHE_OVERRIDE=/private/tmp/swiftpm-cache \
  /bin/sh tools/hardware-dump/run capture
```

The command builds a standalone tool in a private temporary directory, then removes those build files. Capture prints the path of a new private folder under `/private/tmp` and its status and counts. The OS may clear this temporary folder. Inspect or manually copy it before it disappears.

| Exit | Meaning |
| --- | --- |
| 0 | Complete capture, with notes for any expected omissions |
| 2 | Usable partial capture |
| 1 | Fatal error, including a failed publication or no usable inputs |
| 64 | Invalid invocation, including root or an ungated live check |

The tool works offline. It reads fixed hardware sources locally using ordinary user permissions. It never installs anything or writes to hardware, application settings, or the checkout. Missing battery hardware, unsupported private APIs, denied reads and an absent or unsafe SMART tool are recorded in the manifest. A missing SMART tool can accompany a complete result. An unsafe tool or a failed SMART read makes the result partial. Independent reads can still produce usable files.

## Review before sharing

Open `manifest.json` first and confirm that `schemaVersion` is 1. A folder missing its manifest is incomplete and unusable. In a partial capture, use the source rows and their subread issues to identify unavailable fields, failed commands and discarded payloads. Only rows with a relative path reference a published payload. Check a command's exit status even when it has a payload. SMART can return usable NVMe data on a nonzero exit.

Source-row `notes` explain expected omissions. The manifest still records each issue and its index. Usable IOReport names, recognized power lines and valid enumerated SMC readings can accompany a note about withheld peers. Missing adapter watts on a battery root with a confirmed disconnection also produces a note. Other failures still affect the result.

Review the manifest and **every payload** before manually sharing the folder with the developer. The tool drops serials, device identifiers, personal names and paths, process data, logs, raw errors and unrelated data. The remaining hardware model, OS version, topology, power and storage data can still describe the machine. Output stays local until you share it.

## Replay an input

Binary replay includes only validated CPU tables and SMC readings. CPU tables contain complete little-endian pairs of strictly increasing whole-MHz frequencies in Hz and nondecreasing voltage words in 250…2,000. SMC replay preserves exact bytes for a valid big-endian `ui32` key count, a valid little-endian `flt ` power reading, and valid `flt ` or `ioft` temperature readings from recognized keys.

Check the source issues for `invalid/length` (wrong width or incomplete pair), `unsupported/decoder` (unrecognized SMC key/type combination), `invalid/count` (out-of-range key count, so enumeration is skipped), or `invalid/withheld` (failed numeric or privacy checks). Malformed, unknown or unsafe inputs carry no replay bytes. A `sensors-omitted` note records omitted readings when validated enumerated peers remain available.

IOReport preserves row order and duplicates. The group ordinals and the separate hidden subgroup and channel ordinals link repeated names only within one inventory. Use these anonymous ordinals to replay relationships within the file. Each capture assigns fresh ordinals in order of first occurrence.

For a hardware-profile regression, load the command payload in a focused app test and call the parser used by Moonport. For example, with the reviewed capture folder bound to `folder`:

```swift
let bytes = try Data(contentsOf: folder.appendingPathComponent("commands/sp-hardware.txt"))
let profile = Parsers.hardwareProfile(json: bytes)
#expect(profile?.modelId == "Mac16,1") // Use the expected model for the test input.
```

For a CPU table regression, find the affected table in `cpu.json`. Convert its hex to bytes and place the focused test beside `Tests/MoonportTests/CPUFrequencyReaderTests.swift`. Assert the reader behavior that reproduces the reported problem:

```swift
let data = try Data(contentsOf: folder.appendingPathComponent("cpu.json"))
let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
let tables = try #require(root["tables"] as? [String: [String: Any]])
let record = try #require(tables["voltage-states1-sram"])
let hex = try #require(record["hex"] as? String)
let chars = Array(hex)
#expect(chars.count.isMultiple(of: 2))
let bytes = try stride(from: 0, to: chars.count - 1, by: 2).map { offset in
    try #require(UInt8(String(chars[offset...offset + 1]), radix: 16))
}
#expect(bytes.count == record["byteLength"] as? Int)
let frequencies = CPUFrequencyReader.parseTable(Data(bytes))
// For a healthy one-pair fixture with hex 00286beee8030000:
#expect(frequencies == [4_000])
```

Set the expected MHz array for the selected test input. For a regression using a malformed tail, append an incomplete pair to the synthetic input and expect the reader to return `nil`.

To promote an input to a public regression, follow the scrub rules in [Tests/Fixtures/README.md](../../Tests/Fixtures/README.md). Fully synthesize identifiers, including any remaining suffix, and preserve the required JSON, plist or text syntax. Use `Tests/Fixtures/<ParsedCommand.rawValue>/<rawValue>-macos<major.minor>[-<variant>].txt` for a positive verified against the actual parser. Use `neg-<what>.txt` for an intentional rejection in an existing command category. Reconstruct native inputs and noncatalog command inputs in focused reader tests. Keep the tester's capture out of the repository.

## Checks

```sh
CLANG_MODULE_CACHE_PATH=/private/tmp/clang-cache SWIFTPM_MODULECACHE_OVERRIDE=/private/tmp/swiftpm-cache \
  /bin/sh tools/hardware-dump/run test

MACDASH_LIVE=1 CLANG_MODULE_CACHE_PATH=/private/tmp/clang-cache SWIFTPM_MODULECACHE_OVERRIDE=/private/tmp/swiftpm-cache \
  /bin/sh tools/hardware-dump/run liveCanary
```

The offline checks use synthetic inputs. The explicitly gated live canary reads this Mac, reopens its own capture, prints safe counts and values, and removes the temporary canary folder. It returns 0 when its checks pass, including when an optional source makes the capture partial, or 1 on a failed check.

## Credits

rdskcm is the author, maintainer and final decision maker. OpenAI Codex assisted with design, implementation, review and verification.
