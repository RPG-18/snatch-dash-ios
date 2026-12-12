#if DEBUG
    import Foundation

    enum AcceptanceCriterion: String, CaseIterable, Identifiable, Sendable {
        case signing = "networking/1.2"
        case link = "networking/4.2"
        case permissions = "networking/4.5"
        case control = "networking/8.2"
        case fixture = "networking/8.3"
        case recovery = "networking/8.4"
        case lockNetwork = "networking/8.5"
        case encoding = "video-pipeline/6.1"
        case live = "video-pipeline/6.2"
        case lockLive = "video-pipeline/6.3"

        var id: String { rawValue }
        var change: String { rawValue.hasPrefix("networking/") ? "networking" : "video-pipeline" }
        var isLock: Bool { self == .lockNetwork || self == .lockLive }

        func resultTitle(_ status: AcceptanceStatus) -> String {
            isLock && status == .passed ? "Наблюдение записано" : status.title
        }

        var title: String {
            switch self {
            case .signing: "Подпись установленной сборки"
            case .link: "Целевой Wi-Fi без интернета"
            case .permissions: "Системное подключение и разрешения"
            case .control: "Handshake, кнопки и обложки"
            case .fixture: "Четыре цвета эталона через RTP"
            case .recovery: "Восстановление и отдельная WAN-проба"
            case .lockNetwork: "Связь при блокировке"
            case .encoding: "Параметры нового кодирования"
            case .live: "Живое видео, управление и восстановление"
            case .lockLive: "Живой поток при блокировке"
            }
        }

        var instruction: String {
            switch self {
            case .signing:
                "На Mac назначьте APP — путь к подписанной сборке iPhone. Сверьте три возможности в подписи и embedded profile, проверьте описание Local Network. Установите именно проверенную сборку. Не вставляйте подпись или профиль в отчёт."
            case .link:
                "На другой или неизвестной сети начните подключение и отметьте состояние до принятия join. На целевой точке без WAN проверьте продолжающийся K1G RX. Смените Wi-Fi и проверьте завершение старой сессии."
            case .permissions:
                "Введите точный SSID в штатной форме. Подтвердите Wi-Fi. Проверьте отказ Local Network и восстановите доступ через Настройки → Конфиденциальность → Локальная сеть. Дождитесь ready, отключитесь и проверьте сохранённую сеть. Вернитесь с домашнего экрана и начните новый запрос. Не выдавайте уже выданное разрешение за повторный prompt; EPERM сам по себе не доказывает отсутствие entitlement."
            case .control:
                "Подключитесь, запустите проекцию, нажмите кнопку на дэше. После каждого результата по очереди выберите A, B и «Очистить». Отключитесь и подключитесь снова. Запишите код, реакцию и вид обложек."
            case .fixture:
                "Подключитесь и запустите «Эталон H.264». Не меняя сессию и поток, проверьте все четыре цвета, нажмите кнопку и дождитесь появления обложки."
            case .recovery:
                "На живом потоке потеряйте и верните Wi-Fi, затем быстро нажмите Отключить → Подключить и вручную запустите видео. Сверьте поток до и после. Отдельно оставьте точку доступной при недоступном K1G до исчерпания бюджета. При SIM выполните HTTPS-пробу на работающем локальном соединении. HTTP не определяет интерфейс."
            case .lockNetwork, .lockLive:
                "Откройте приложение с домашнего экрана без отладчика и начните новую попытку. Выберите «Начать поездку» и дождитесь данных геопозиции и меняющегося счётчика на дэше. Если измерения нет, укажите это в наблюдении. Нажмите «Блокирую», заблокируйте iPhone и наблюдайте дэш. После разблокировки обновите показания и запишите отдельно Wi-Fi, исполнение/контроль/RX, кадр и восстановление. Для ненаблюдаемого периода отметьте «не удалось установить». Для сравнения запустите «Живой поток» без геопозиции в отдельной попытке."
            case .encoding:
                "Проверьте подпись в networking/1.2. Запустите живой поток; дождитесь измерений на idle и moving. Выберите детализированную сцену и наблюдайте номер, счётчик и артефакты на дэше."
            case .live:
                "На живом потоке проверьте одновременно кнопку, control и обложку. Повторите Stop/Start, Disconnect/Reconnect и потерю/возврат Wi-Fi. Для каждого перехода запишите старый и новый номер/счётчик, зависание и наличие устаревших кадров."
            }
        }

        // Individually attested outcomes; an overall free-text note cannot replace one of these.
        var observations: [String] {
            switch self {
            case .signing: []
            case .link:
                [
                    "В другой/неизвестной сети ready не было", "Точка дэша не имела WAN, локальный обмен продолжался",
                    "Смена Wi-Fi завершила прежнюю сессию",
                ]
            case .permissions:
                [
                    "Точный SSID и системный join проверены",
                    "Отказ и возврат Local Network проверены (запишите, что реально показала iOS)",
                    "После Disconnect сеть сохранена", "Новый запрос сделан в foreground",
                ]
            case .control:
                [
                    "Кнопка вызвала видимую реакцию", "На дисплее видны A, B, затем очистка",
                    "Disconnect/Reconnect проверен",
                ]
            case .fixture:
                [
                    "На дисплее видны все четыре цвета", "Кнопка вызвала реакцию во время видео",
                    "Обложка отображалась во время видео",
                ]
            case .recovery:
                [
                    "Потеря/возврат Wi-Fi и новый номер сверены", "Быстрый Disconnect → Connect, без старого кадра",
                    "Wi-Fi доступен, пока K1G недоступен", "Локальный обмен проверен независимо от WAN",
                ]
            case .lockNetwork, .lockLive:
                [
                    "Запуск с иконки без debugger", "Wi-Fi: во время и после",
                    "Исполнение / K1G RX и control: во время и после", "Кадр / RTP: во время и после",
                    "Восстановление после unlock",
                ]
            case .encoding:
                [
                    "Кадры и счётчик менялись на дэше", "Idle и moving наблюдались",
                    "Детализированная сцена и артефакты проверены",
                ]
            case .live:
                [
                    "Кнопка и JPEG работали во время живого видео", "Stop/Start: номер, счётчик, нет зависания",
                    "Disconnect/Reconnect: новый кадр без старого", "Потеря/возврат Wi-Fi: новый кадр без старого",
                ]
            }
        }
    }

    enum AcceptanceStatus: String, Sendable {
        case notRun, incomplete, passed, failed, blocked

        var title: String {
            switch self {
            case .notRun: "Не начато"
            case .incomplete: "Недостаточно данных"
            case .passed: "Подтверждено"
            case .failed: "Не прошло"
            case .blocked: "Заблокировано"
            }
        }
    }

    enum AcceptanceMark: String, CaseIterable, Identifiable, Sendable {
        case unset, confirmed, negative, unknown
        var id: Self { self }
        var title: String {
            switch self {
            case .unset: "Не отмечено"
            case .confirmed: "Наблюдалось"
            case .negative: "Не наблюдалось"
            case .unknown: "Не удалось установить"
            }
        }
    }
#endif
