#if DEBUG
    import Foundation

    enum AcceptanceReport {
        static func render(_ snapshot: AcceptanceJournal.Snapshot) -> String {
            let evaluation = AcceptanceEvaluation(snapshot: snapshot)
            let status =
                switch snapshot.status {
                case .active: "активен, снимок до указанного seq"
                case .finished: "завершён"
                case .interrupted: "прерван"
                }
            var lines = [
                "# Аппаратная приёмка Snatch Dash", "",
                "Прогон `\(snapshot.runID)`; \(status). Последняя запись: **seq \(snapshot.lastSeq)**.",
                "Материал для ревью. Локальная отправка не доказывает доставку или изображение на дэше. Чекбоксы OpenSpec не изменены.",
            ]
            if let env = evaluation.environment {
                lines += [
                    "", "## Окружение (seq \(snapshot.events.first?.seq ?? 0))",
                    "- Приложение: \(env.appVersion) (\(env.build)), \(env.bundleID)",
                    "- \(env.isSimulator ? "Симулятор — аппаратный pass недоступен" : "Физическое устройство"): \(env.hardwareModel), iOS \(env.osVersion)",
                    "- Дэш: \(safe(env.dashModel)); прошивка: \(safe(env.dashFirmware))",
                    "- SIM: \(safe(env.sim)); условия: \(safe(env.conditions))",
                ]
            }
            if evaluation.environment?.isStand == true {
                lines.append(
                    "- Локальный стенд: без дэша, Wi-Fi/K1G и внешнего дисплея. Аппаратный результат недоступен.")
            }
            if snapshot.hasEvidenceLoss { lines.append("- Потеря свидетельств: положительный вердикт недоступен.") }
            for criterion in AcceptanceCriterion.allCases {
                let attempts = evaluation.attempts(for: criterion)
                lines += ["", "## \(criterion.rawValue) — \(criterion.title)", "Ожидаемое: \(criterion.instruction)"]
                if attempts.isEmpty { lines.append("Результат: \(AcceptanceStatus.notRun.title).") }
                for attempt in attempts { append(attempt, to: &lines) }
            }
            return lines.joined(separator: "\n") + "\n"
        }

        private static func append(_ attempt: AcceptanceEvaluation.Attempt, to lines: inout [String]) {
            guard let first = attempt.rows.first, let last = attempt.rows.last else { return }
            let title = attempt.criterion.resultTitle(attempt.result)
            lines += [
                "", "### Попытка `\(attempt.id)` — \(title) (`\(attempt.result.rawValue)`)",
                "Интервал: \(utc(first.utc)) — \(utc(last.utc)); \(first.elapsedMs)–\(last.elapsedMs) мс процесса; seq \(first.seq)–\(last.seq).",
            ]
            if !attempt.missing.isEmpty { lines.append("Не хватает: \(attempt.missing.joined(separator: "; ")).") }
            if let summary = rideSummary(attempt) { lines.append(summary) }
            lines.append("\n**Факты приложения:**")
            let machine = attempt.rows.filter {
                $0.source == .app && $0.event != AcceptanceFact.sceneRequested.rawValue
            }
            lines += machine.isEmpty ? ["- Не записаны."] : machine.map { "- \(describe($0))" }
            lines.append("\n**Оператор / внешний источник:**")
            let operatorRows = attempt.rows.filter {
                $0.source != .app || $0.event == AcceptanceFact.sceneRequested.rawValue
            }
            lines += operatorRows.map { "- \(describe($0, criterion: attempt.criterion))" }
            if attempt.criterion == .lockLive {
                lines += ["", "**Абзац для README (действие ревьюера: перенести после сверки):**"]
                let notes = attempt.rows.compactMap { $0.details.observation?.note }.map(safe)
                lines.append(
                    "Блокировка iPhone без отладчика, живой поток. Итог наблюдения: \(title). "
                        + (notes.isEmpty ? "Наблюдения не записаны. " : notes.joined(separator: "; ") + ". ")
                        + "Записи seq \(first.seq)–\(last.seq). Непрерывное фоновое исполнение не подтверждено этим экспериментом."
                )
            }
        }

        static func rideSummary(_ attempt: AcceptanceEvaluation.Attempt) -> String? {
            let rows = attempt.rows
            let requested = AcceptanceFact.rideRequested.rawValue
            guard attempt.criterion.isLock, rows.contains(where: { $0.event == requested }) else { return nil }
            let incomplete = "Нет полного интервала проверки поездки"
            guard let marker = rows.lastIndex(where: { $0.event == AcceptanceFact.locking.rawValue }),
                let request = rows[..<marker].lastIndex(where: { $0.event == requested }),
                let background = rows[(marker + 1)...].firstIndex(where: {
                    $0.event == AcceptanceFact.background.rawValue
                }),
                let foreground = rows[(background + 1)...].firstIndex(where: {
                    $0.event == AcceptanceFact.foreground.rawValue
                })
            else { return incomplete }
            let startup = rows[(request + 1)..<marker]
            guard let location = startup.firstIndex(where: { $0.event == AcceptanceFact.rideLocationStarted.rawValue }),
                let live = startup[(location + 1)...].last(where: { $0.event == AcceptanceFact.liveStarted.rawValue }),
                let session = live.sessionID, let stream = live.streamID,
                !startup.contains(where: {
                    $0.event == AcceptanceFact.rideStopped.rawValue
                        || ($0.seq > live.seq && disrupted($0, session: session, stream: stream))
                })
            else { return incomplete }
            let begin = Int64(rows[background].elapsedMs)
            let end = Int64(rows[foreground].elapsedMs)
            guard end >= begin else { return incomplete }

            let fix = startup[(location + 1)...].contains { $0.event == AcceptanceFact.rideFirstFix.rawValue }
            let changed = rows[(marker + 1)..<foreground].contains { disrupted($0, session: session, stream: stream) }
            let exchange = rideExchange(rows, session: session, stream: stream, from: begin, until: end)
            return "Фон: \(end - begin) мс. Замер геопозиции до маркера: \(fix ? "есть" : "нет"). "
                + "\(exchange). "
                + (changed ? "Записан разрыв или смена потока. " : "Разрыв или смена потока не записаны. ")
                + "Локальные данные, не подтверждение изображения"
        }

        private static func disrupted(_ row: AcceptanceEvent, session: UUID, stream: UUID) -> Bool {
            switch AcceptanceFact(rawValue: row.event) {
            case .rideStopped: return true
            case .liveStarted: return row.sessionID != session || row.streamID != stream
            case .sessionFailure, .sessionEnded, .sessionClosing, .sessionClosed, .liveStopped, .liveFailed,
                .videoFailure,
                .rtpSendFailed:
                return row.sessionID == session
            default: return false
            }
        }

        private static func rideExchange(
            _ rows: [AcceptanceEvent], session: UUID, stream: UUID, from begin: Int64, until end: Int64
        ) -> String {
            var windows = 0
            var rtpWindows = 0
            var tx: Int64 = 0
            var rx: Int64 = 0
            var rtp: Int64 = 0
            for row in rows
            where row.event == AcceptanceFact.traffic.rawValue
                && row.sessionID == session && row.streamID == stream && row.details.flags["partial"] == false
            {
                let counts = row.details.counts
                guard let first = counts["firstMs"], let last = counts["lastMs"],
                    first >= begin, last >= first, last < end
                else { continue }
                windows += 1
                tx += counts["controlTX", default: 0]
                rx += counts["controlRX", default: 0]
                let packets = counts["rtpTX", default: 0]
                rtp += packets
                if packets > 0 { rtpWindows += 1 }
            }
            guard windows > 0 else { return "Нет полных окон обмена в фоне" }
            return "controlTX \(tx), controlRX \(rx), rtpTX \(rtp); секундных окон с RTP: \(rtpWindows) из \(windows)"
        }

        private static func backgroundDescription(_ row: AcceptanceEvent) -> String {
            let counts = row.details.counts
            let status = row.details.flags["complete"] == true ? "до возврата" : "неполный интервал"
            let duration = counts["durationMs", default: 0]
            var lines = ["seq \(row.seq) — Фоновая диагностика\(lockWindowLabel(row)): \(duration) мс (\(status))."]
            if let start = counts["startMs"] {
                lines.append("Начало окна: +\(start) мс процесса.")
            }
            if let delay = counts["maxTickDelayMs"] {
                lines.append("Макс. опоздание кадрового тика: \(delay) мс.")
            }
            for stage in AcceptanceBackgroundStage.allCases {
                let key = stage.rawValue
                guard let count = counts[key] else { continue }
                guard count > 0 else {
                    lines.append("\(stage.title): нет зарегистрированных событий.")
                    continue
                }
                var line = "\(stage.title): \(count)"
                if let last = counts[key + "LastMs"], let start = counts["startMs"] {
                    line += "; последнее +\(last - start) мс"
                }
                if let gap = counts[key + "MaxGapMs"] { line += "; макс. интервал \(gap) мс" }
                if let silence = counts[key + "MaxSilenceMs"] { line += "; макс. тишина с учётом границ \(silence) мс" }
                lines.append(line + ".")
            }
            lines.append("Суммарно по сессиям. UDP TX — локальная отправка, не доставка. Тишина не доказывает suspend.")
            return lines.joined(separator: "\n")
        }

        private static func lockWindowLabel(_ row: AcceptanceEvent) -> String {
            row.details.counts["window"].map { " · Блокировка №\($0)" } ?? ""
        }

        static func describe(_ row: AcceptanceEvent, criterion: AcceptanceCriterion? = nil) -> String {
            if row.event == AcceptanceFact.backgroundDiagnostics.rawValue { return backgroundDescription(row) }
            var fields: [String] = []
            if let id = row.sessionID { fields.append("сессия \(id.uuidString.prefix(8))") }
            if let id = row.streamID { fields.append("поток \(id.uuidString.prefix(8))") }
            if let observation = row.details.observation {
                if let note = observation.note, !note.isEmpty { fields.append("наблюдение: \(safe(note))") }
                if let reason = observation.reason, !reason.isEmpty { fields.append("блокер: \(safe(reason))") }
            }
            if let criterion, let index = row.details.counts["check"],
                criterion.observations.indices.contains(Int(index)),
                let code = row.details.codes["mark"], let mark = AcceptanceMark(rawValue: code)
            {
                fields.append("\(criterion.observations[Int(index)]): \(mark.title)")
            }
            fields += row.details.flags.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
            fields += row.details.counts.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
            fields += row.details.measurements.sorted(by: { $0.key < $1.key }).map {
                "\($0.key)=\(String(format: "%.2f", $0.value))"
            }
            fields += row.details.codes.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
            if let signing = row.details.signing { fields.append(signingDescription(signing)) }
            if let wan = row.details.wan { fields.append(wanDescription(wan)) }
            let label =
                switch AcceptanceFact(rawValue: row.event) {
                case .traffic: "Обмен (локальные UDP)"
                case .mapDiagnostics: "Сводка карты (локальные стадии)\(lockWindowLabel(row))"
                case .codecRecovery: "Локальное восстановление VideoToolbox"
                default: row.event
                }
            return "seq \(row.seq), +\(row.elapsedMs) мс — \(label)"
                + (fields.isEmpty ? "" : ": " + fields.joined(separator: "; "))
        }

        private static func signingDescription(_ value: AcceptanceSigning) -> String {
            func present(_ found: Bool?) -> String { found.map { $0 ? "да" : "нет" } ?? "не проверено" }
            func pair(_ value: AcceptanceSigning.EntitlementPair) -> String {
                "\(present(value.signature))/\(present(value.profile))"
            }
            return "подпись/профиль: Hotspot \(pair(value.hotspotConfiguration)), Wi-Fi \(pair(value.wifiInfo)), "
                + "multicast \(pair(value.multicast)); Local Network \(present(value.usageDescriptionPresent)); "
                + "артефакт \(value.artifactID?.rawValue ?? "не указан"), установка \(present(value.installedArtifactConfirmed))"
        }

        private static func wanDescription(_ value: AcceptanceWAN.Result) -> String {
            switch value {
            case .simUnavailable: "SIM недоступна, WAN не запрошен"
            case .success(let status, let ms): "HTTPS \(status), \(ms) мс; интерфейс не установлен этой пробой"
            case .failure(let code, let status, let ms):
                "HTTPS: \(code.rawValue), статус \(status.map(String.init) ?? "нет"), \(ms) мс"
            }
        }

        private static func safe(_ input: String) -> String {
            input.split(whereSeparator: \.isNewline).joined(separator: " ")
        }

        private static func utc(_ timestamp: Date) -> String { timestamp.ISO8601Format() }
    }
#endif
