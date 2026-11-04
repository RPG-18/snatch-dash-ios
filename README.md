# Snatch Dash для iOS

Нативный iOS-проект на **Swift 6 и SwiftUI**, без Flutter и сторонних зависимостей. Минимальная версия системы — **iOS 17**, поддерживаются iPhone и iPad.

Добавлены сетевые компоненты [Android-приложения](https://github.com/RPG-18/snatch-dash): Wi-Fi-подключение, управляющая K1G-сессия, передача готовых JPEG и RTP для готового H.264. Стартовый экран заменён формой подключения. Карта, видеокодер, поставщики системных медиа/звонков и длительное фоновое исполнение пока не подключены. Совместимость с физическим дэшем требует отдельной аппаратной приёмки.

## Запуск в Xcode

1. Установить Xcode 16 или новее с iOS SDK.
2. Открыть `SnatchDash.xcodeproj` и выбрать схему `SnatchDash`.
3. Для симулятора установить iOS runtime через **Xcode → Settings → Components** (в некоторых версиях — **Platforms**), затем выбрать iPhone или iPad в списке устройств запуска.
4. Нажать **Run** (`⌘R`).

Для запуска на физическом устройстве выбрать свою **Team** в **SnatchDash → Signing & Capabilities**, при необходимости изменить Bundle Identifier и включить Developer Mode на устройстве. Текущий Bundle Identifier: `io.github.rpg18.snatchdash`. Команда разработчика и профили подписи не привязаны к репозиторию.

## Сборка из терминала

Debug для iOS Simulator, без подписи и без запуска:

```sh
xcodebuild -project SnatchDash.xcodeproj \
  -scheme SnatchDash \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO build
```

Release для iOS, без подписи и установки на устройство:

```sh
xcodebuild -project SnatchDash.xcodeproj \
  -scheme SnatchDash \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO build
```

Проект использует Xcode 27.2 для закреплённого форматтера и Swift Testing. Тесты протокола и lifecycle находятся в target `SnatchDashTests`; системное Wi-Fi-подключение, разрешения Local Network и отображение видео на дэше нельзя подтвердить симулятором.

## Подключение к дэшу

1. На физическом iPhone включить Wi-Fi и открыть приложение.
2. Ввести **полный SSID** точки доступа дэша и её пароль. Для открытой сети оставить пароль пустым.
3. Нажать **Подключить**, подтвердить системный запрос Wi-Fi и разрешить доступ к локальной сети.
4. Дождаться **K1G готов**. Это означает завершение handshake и nav-entry, **не** подтверждение отображаемого видео.
5. **Отключить** завершает сессию и автоповторы, но не удаляет сохранённую системную Wi-Fi-конфигурацию и не обещает переключить телефон на другую сеть.

Пароль очищается из формы после начала подключения и не сохраняется приложением. Точный SSID нужен для handshake; автоматического сканирования и подстановки префикса нет. Используется `joinOnce = false`: временная join-once конфигурация отключается iOS при сне устройства или после 15 секунд в фоне.

### Подпись и разрешения

В `SnatchDash/SnatchDash.entitlements` запрашиваются:
- Hotspot Configuration — `com.apple.developer.networking.HotspotConfiguration`;
- Access Wi-Fi Information — `com.apple.developer.networking.wifi-info`;
- Multicast Networking — `com.apple.developer.networking.multicast`.

Последний entitlement нужен **и для UDP broadcast**. [Apple требует отдельного разрешения](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.multicast); ключа в файле недостаточно — entitlement должен быть разрешён в provisioning profile и присутствовать в фактической подписи. Team, сертификаты и profiles в репозиторий не включены. Нельзя обходить ограничение заменой K1G broadcast на unicast.

Если локальный обмен отклонён, проверить **Настройки → Конфиденциальность и безопасность → Локальная сеть → Snatch Dash**, а также подпись. `EPERM`/`EACCES` сами по себе не отличают отказ privacy от отсутствующего entitlement. Первый запрос доступа следует выполнять с открытым приложением; [симулятор не поддерживает Local Network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

### Сетевой контракт

| Канал | Локальный UDP-порт | Получатель |
| --- | --- | --- |
| K1G control TX | `2000` | Directed broadcast выбранной Wi-Fi-подсети, `2000` |
| K1G control RX | `2002` | Ответы, кнопки, телеметрия и handshake дэша |
| H.264/RTP | Динамический | Unicast принятому K1G peer, `5000` |

RX открывается до первого TX. Адреса вычисляются по IPv4/маске выбранного Wi-Fi-интерфейса, без зашитого `en0` и fallback на `192.168.1.*`. Восстановление заново проверяет сеть и адреса. Отсутствие интернета у точки дэша не означает потерю локальной связи; остальные интернет-запросы не привязываются приложением к этой точке. Одновременный WAN-доступ зависит от системной маршрутизации и требует проверки на iPhone с мобильной передачей данных.

Один последовательный control writer сохраняет seq и completion отправки. ACK кнопки передаётся локальному сокету до публикации действия. Готовые JPEG идут порциями через K1G `05 58`/`05 40`, не через видеоканал; смена/очистка media отменяет неотправленный остаток старой обложки. При replay playback передаётся после последнего chunk обложки.

Heartbeat — 1 Гц, timeSync — раз в 30 секунд с начала сессии. Во время проекции projectionFrame — 4 Гц, route/nav/media/call — 1 Гц; эта периодика не является частотой видеокадров и не зависит от GPS, движения или видимости UI. Auth timeout — 15 секунд после initial burst; RX-тишина после авторизации более 10 секунд завершает сессию. На доступном Wi-Fi — до четырёх повторов K1G через 1,5 секунды; 20 секунд устойчивой проекции сбрасывают бюджет. Ожидание сети/восстановление ограничено 120 секундами. Новый системный запрос Wi-Fi требует foreground; отказ пользователя не запускает повторные диалоги.

**Сохранённая Wi-Fi-конфигурация не удерживает процесс в фоне.** При возвращении проверяется актуальный link; общий барьер задерживает каждую фактическую control/RTP-отправку, включая повтор после `EAGAIN`, до завершения проверки. Отмена и закрытие сокетов работают и при закрытом барьере. Блокировка сама по себе не является командой отключения. Непрерывный видеопоток на стоянке и в мультимедиа при заблокированном iPhone остаётся отдельным обязательным продуктовым критерием, а не доказанным свойством этого переноса.

### Протокол и вход видеоканала

Wire-эталоны перенесены из Android `K1GGoldenTest`, `K1GMediaGoldenTest`, `K1GDisplayTextTest` и `spec/k1g_protocol.md`; Android-исходники не меняются. K1G использует RSA-1024 PKCS#1 v1.5 и AES-256-CBC для совместимости. RSA public key и plaintext `07 01 01` получены из локальной сети: это **не криптографически подтверждённая идентичность** устройства.

AES-CBC расшифровывается через CommonCrypto с явной строгой проверкой PKCS7: нулевая/слишком большая длина и несовпадающие padding-байты отклоняются. Валидный padding не делает CBC аутентифицированным шифрованием.

Auth success допускается только для попытки, ключевой ответ которой уже был отправлен до приёма датаграммы. Отправка нового RSA-ответа при разборе TLV не делает success из той же датаграммы допустимым, в том числе после reset авторизации.

Внутренний API `K1GSession` принимает typed route/nav/media/call snapshots, готовый JPEG, codec configuration и `EncodedAccessUnit` с Annex-B H.264/PTS, включая срезы `Data` с ненулевым `startIndex`. `run()` завершает handshake/nav-entry; `startProjection()` отдельно открывает RTP, `enqueue()` передаёт готовый AU, `stopProjection()` завершает проекцию и отменяет незавершённый запуск. `close()` освобождает сессию и дожидается закрытия RTP transport, в том числе после ошибки отправки. Собственный энкодер и доступ к системным медиаплеерам здесь не реализованы.

RTP: PT `96`, часы `90 кГц`, payload до `1380` байт, FU-A, без STAP-A, marker только на последнем пакете AU. Сохраняется Android-упаковка SPS/PPS/IDR. Очередь допускает один отправляемый AU и четыре ожидающих; новый AU при заполнении отклоняется целиком, PTS последующих кадров не перенумеровывается. `.accepted` означает приём в очередь, не получение кадра дэшем. Ошибка RTP завершает текущую сессию; старые кадры не переносятся через reconnect.

Проверочный источник — `SnatchDashTests/Video/ChangingFrames.h264` и metadata рядом: четыре меняющихся кадра 526×300, 4 fps, Baseline 2.1, CC0, с AU/PTS и происхождением. Для аппаратной проверки передавать их через production API и наблюдать смену изображения **на дэше**, одновременно проверяя кнопки и JPEG. Разовые `09 06/04 55` не являются обязательными per-frame ACK; их отсутствие не доказывает остановку видео.

### Локальная проверка

Swift Testing проверяет wire-эталоны, malformed datagrams, RSA/AES, порядок отправок, отмену, media revisions, восстановление и границы таймеров. Регрессии дополнительно покрывают auth success в одной датаграмме с ключом/reset, остановку во время RTP factory/projectionOn, порядок artwork/playback, срезы Annex-B и барьер закрытия failed RTP. Шесть session-регрессий воспроизведены на исходной реализации и проходят после исправлений. Отказы всех этапов открытия BSD-сокета и `EINTR`/`EAGAIN` инжектируются только в Debug; Release не хранит тестовые callbacks. Реальные loopback-тесты отдельно проверяют приём до первого TX, отмену RX, close/reopen и блокировку повторной отправки после `EAGAIN` до resume.

Directed broadcast проверяется независимым BSD peer на фактическом интерфейсе с broadcast: синтетический `127.0.0.3` на Darwin `lo0` не доставляется получателю и не используется как доказательство broadcast. RTP smoke восстанавливает четыре AU из реальных UDP-пакетов, проверяя точные VCL NAL bytes, sliced input и переполнение seq/timestamp; независимый VideoToolbox decoder ранее подтвердил четыре разных кадра проверочного источника.

В симуляторе визуально проверены форма, ошибка системного Wi-Fi API и возврат в приложение. Connect → Disconnect → Connect с состоянием ожидания проверен через тот же UI/model/coordinator с задержанным тестовым Wi-Fi-адаптером вне приложения; это не проверка реального association или системного диалога на iPhone.

### Статус аппаратной приёмки

Физический iPhone и дэш не были доступны; Team не задана, локальные provisioning profiles не найдены. Не подтверждены: multicast в физической подписи, реальное Wi-Fi association, разрешения, JPEG/H.264 на дисплее, Wi-Fi recovery/WAN и работа при блокировке без debugger. Эти проверки остаются незавершёнными задачами `networking`, а не заменяются результатами unit-тестов или симулятора.


## Линтинг, форматирование и диагностика

Команды выполняются из корня проекта на macOS:

| Команда | Действие |
| --- | --- |
| `make tools` | Устанавливает локальный SwiftLint из официального релиза с проверкой SHA-256 |
| `make lint` | Проверяет качество кода через SwiftLint; нарушения завершают команду с ошибкой |
| `make format-check` | Проверяет форматирование, не изменяя файлы |
| `make format` | Применяет форматирование к Swift-исходникам |
| `make check` | Запускает обе проверки без сборки |
| `make build` | Собирает Debug для симулятора, считая предупреждения Swift ошибками |
| `make test` | Запускает Swift Testing на выбранном симуляторе |
| `make ci` | Последовательно выполняет проверки, сборку и тесты |

По умолчанию `make test` использует iPhone 17. Другой установленный симулятор выбирается, например: `make test TEST_DESTINATION='platform=iOS Simulator,name=iPhone 18 Pro'`; тот же параметр передаётся через `make ci`. Аппаратные проверки не включены в автоматический suite.

SwiftLint **0.65.1** закреплён вместе с SHA-256 архива в `Makefile`. Бинарник находится в игнорируемом `.build/tools/`; глобальная установка и Homebrew не нужны. `make lint` при первом запуске устанавливает его автоматически. Для первоначальной загрузки нужен доступ к GitHub; последующие проверки используют локальную копию.

Форматирование выполняет встроенный `swift-format` **6.4.4** из Xcode **27.2**. Версия проверяется перед запуском, чтобы разные toolchain не создавали разные изменения. При нескольких Xcode выбрать нужный через `DEVELOPER_DIR`. Обновлять версии инструментов и ожидаемый SHA-256 следует явно, после проверки изменений.

- `.swift-format` задаёт отступ в четыре пробела и длину строки 120; сохраняет несколько trailing closures, используемых SwiftUI.
- `.swiftlint.yml` содержит небольшой список правил корректности и сложности, без дублирования форматирования и лимита длины SwiftUI `body`.
- Проверяются `SnatchDash/` и `SnatchDashTests/`; `SnatchDashUITests/` также включён в конфигурацию на случай его добавления. Skills, сборки и прочие каталоги не обходятся.
- Проверки не включены в Xcode Build Phases и не исправляют файлы при сборке. GitHub Actions workflow `iOS CI` запускает `make ci` на push, pull request и вручную на Xcode 27.2 и iPhone 17 / iOS 27.0; журнал и результаты тестов сохраняются как диагностический artifact на 7 дней.

В общей схеме `SnatchDash` для Debug-запуска явно включён **Main Thread Checker** с остановкой отладчика при нарушении. Swift 6 language mode сохранён. Параметры схемы применяются при запуске из Xcode; прямой `simctl launch` сам по себе диагностическую библиотеку не подключает.

Address Sanitizer и Thread Sanitizer по умолчанию выключены: включать их отдельно в **Product → Scheme → Edit Scheme → Run → Diagnostics** для целевого сценария. Thread Sanitizer для iOS использовать в симуляторе. Память и производительность измерять отдельно в Memory Graph/Instruments; итоговые измерения делать без sanitizer-инструментации.

Sanitizer-прогоны не выполнялись. Результаты обычных тестов и аппаратные ограничения нужно учитывать раздельно: successful local send не доказывает доставку или декодирование.

## Структура

- `SnatchDash/SnatchDashApp.swift` — точка входа приложения.
- `SnatchDash/ContentView.swift`, `DashConnectionModel.swift` — форма и состояние подключения.
- `SnatchDash.xcodeproj` — проект с общей схемой запуска, Debug и Release.
- `SnatchDash/Networking/` — Wi-Fi/lifecycle, протокол, transport, session/media и RTP.
- `SnatchDashTests/` — Swift Testing: wire-эталоны, crypto, границы, конкурентность и тестовый H.264.

Каталог `SnatchDash/` синхронизируется с Xcode: новые Swift-файлы внутри него автоматически входят в target. `Info.plist`, описание сцены и launch screen генерируются настройками сборки. Разрешения и background modes следует добавлять при реализации соответствующих функций, а не заранее.

## Skills для AI-ассистента

Локально в `.agents/skills/` установлены три skill от Antoine van der Lee:

| Skill | Назначение | Источник |
| --- | --- | --- |
| `swiftui-expert-skill` | SwiftUI, состояние, навигация, accessibility и производительность | [SwiftUI-Agent-Skill](https://github.com/AvdLee/SwiftUI-Agent-Skill) |
| `swift-concurrency` | Swift Concurrency, actors, Sendable и отмена задач | [Swift-Concurrency-Agent-Skill](https://github.com/AvdLee/Swift-Concurrency-Agent-Skill) |
| `swift-testing-expert` | Swift Testing, параметризация и изоляция тестов | [Swift-Testing-Agent-Skill](https://github.com/AvdLee/Swift-Testing-Agent-Skill) |

Каталоги содержат локальные копии skills и сопутствующих файлов. `skills-lock.json` фиксирует upstream commit SHA, пути и хеши содержимого. Эти файлы следует хранить в репозитории вместе: после клонирования повторная установка не нужна. Общая MIT-лицензия всех трёх исходников сохранена в `.agents/skills/LICENSE`.

OMP обнаруживает `.agents/skills/<name>/SKILL.md` при запуске. После установки перезапустить текущую сессию. Проверка загрузки из корня проекта:

```sh
omp read skill://swiftui-expert-skill
omp read skill://swift-concurrency
omp read skill://swift-testing-expert
```

В чате omp можно явно вызвать `/skill:swiftui-expert-skill`, `/skill:swift-concurrency` или `/skill:swift-testing-expert`. Автоматический выбор зависит от задачи; правила применения описаны в `Claude.md`.

Установка выполнена через Skills CLI в проектную директорию `.agents/skills/` с выбором клиента `codex`; этот формат также поддерживается omp. Для осознанного обновления одного skill использовать закреплённый URL вида `https://github.com/<owner>/<repo>/tree/<commit>/<skill-directory>`:

```sh
npx skills@latest add <pinned-url> --skill <name> --agent codex --yes
```

Перед обновлением проверить upstream-изменения; после него — загрузку в omp и изменение lock-файла. Поставляемые Python-скрипты профилирования при установке не запускались; перед их использованием нужен отдельный просмотр. MCP-серверы, hooks и глобальные настройки ассистента этим подключением не добавляются. Код и зависимости iOS-приложения не изменяются.
